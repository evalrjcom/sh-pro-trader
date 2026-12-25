#!/usr/bin/env bash
set -uo pipefail
export LC_ALL=C TZ=UTC0

# Market-data feeds and exchange benchmark.
venues=(coinbase kraken bitstamp)

# A failed request leaves the previous validated chart in place.
fetch() {
    local venue=$1 output=$2 error=$3 url filter pair seconds result
    local payload=$output.json pending=$output.new allow_missing_volume=false
    case $venue in
        yahoo)
            pair=${symbol//^/%5E}
            url="https://query1.finance.yahoo.com/v8/finance/chart/$pair?interval=$interval&range=$range"
            allow_missing_volume=true
            # shellcheck disable=SC2016 # These variables belong to jq.
            filter='.chart | select(.error == null) | .result[0] as $r |
                $r.indicators.quote[0] as $q |
                [$r.timestamp | arrays | keys[] as $i | [ .[$i], $q.open[$i], $q.high[$i],
                 $q.low[$i], $q.close[$i], $q.volume[$i] ]]' ;;
        coinbase)
            seconds=$((minutes * 60))
            url="https://api.exchange.coinbase.com/products/$symbol/candles?granularity=$seconds"
            # jq map also accepts objects. Require the documented candle array.
            filter='arrays | map(arrays | [.[0], .[3], .[2], .[1], .[4], .[5]])' ;;
        kraken)
            pair=${symbol/-/}
            url="https://api.kraken.com/0/public/OHLC?pair=$pair&interval=$minutes"
            filter='select(.error == []) | .result | del(.last) | to_entries |
                select(length == 1) | .[0].value | arrays |
                map(arrays | [.[0], .[1], .[2], .[3], .[4], .[6]])' ;;
        bitstamp)
            pair=$(printf '%s' "${symbol/-/}" | tr '[:upper:]' '[:lower:]')
            seconds=$((minutes * 60))
            url="https://www.bitstamp.net/api/v2/ohlc/$pair/?step=$seconds&limit=300"
            filter='.data.ohlc | arrays | map(objects | [.timestamp, .open, .high, .low, .close, .volume])' ;;
        *) printf 'unknown exchange\n' > "$error"; return 1 ;;
    esac

    # Ignore per-user curl defaults so the endpoint, output and timing stay predictable.
    if ! result=$(curl -q --fail --silent --show-error --compressed --connect-timeout 4 \
        --max-time 10 --user-agent 'sh-pro-trader/1.0' --output "$payload" \
        --write-out '%{http_code} %{time_total}' "$url" 2>"$error"); then
        return 1
    fi
    if [[ ! $result =~ ^2[0-9]{2}\ ([0-9]+\.[0-9]+)$ ]]; then
        printf 'unexpected HTTP status or timing\n' > "$error"
        return 1
    fi
    local elapsed=${BASH_REMATCH[1]}

    # Validate exactly one document before publishing any rows. The numeric bound
    # leaves room for the renderer's range, volume and moving-average arithmetic.
    # Yahoo can provide OHLC for an index without reporting its trading volume.
    if ! jq -esr --argjson allow_missing_volume "$allow_missing_volume" '
        def number: try tonumber catch null;
        def valid_number: type == "number" and (isnan | not) and . >= -1e300 and . <= 1e300;
        select(length == 1) | .[0] | '"$filter"' |
        map(.[0:5] as $ohlc |
            ($ohlc | map(number)) +
            [if .[5] == null and $allow_missing_volume then "-" else (.[5] | number) end]) |
        map(select((.[0:5] | all(.[]; valid_number)) and
            .[0] > 0 and .[0] <= 253402300799 and (.[0] | floor) == .[0] and
            .[2] >= .[1] and .[2] >= .[4] and .[3] <= .[1] and .[3] <= .[4] and
            (.[5] == "-" or (.[5] | valid_number and . >= 0)))) |
        map(.[0] |= floor) | unique_by(.[0]) | .[-300:][] | @tsv' "$payload" > "$pending" 2>"$error"; then
        printf 'empty or invalid candle response\n' > "$error"
        return 1
    fi
    if ! mv -- "$pending" "$output" 2>"$error"; then
        return 1
    fi
    printf '%s\n' "$elapsed"
}

benchmark() {
    local samples=$1 round venue pid elapsed probe saved
    local -a pids
    for venue in "${venues[@]}"; do : > "$tmp/$venue.times" || return 1; done
    for ((round=1; round<=samples; round++)); do
        pids=()
        for venue in "${venues[@]}"; do
            (
                probe=$tmp/$venue.probe
                saved=$tmp/$venue.candles
                if elapsed=$(fetch "$venue" "$probe" "$tmp/$venue.error"); then
                    # Count all successful timings, but start the chart from
                    # the probe with the newest candle timestamp.
                    if [[ ! -s $saved ]] || awk -F '\t' '
                        NR==FNR { saved=$1+0; next }
                        { probe=$1+0 }
                        END { exit (probe<saved) }
                    ' "$saved" "$probe"; then
                        mv -- "$probe" "$saved" || exit 1
                        date -u '+%H:%M:%S UTC' > "$tmp/$venue.fetched"
                    fi
                    printf '%s\n' "$elapsed" >> "$tmp/$venue.times"
                fi
            ) &
            pids+=("$!")
        done
        for pid in "${pids[@]}"; do wait "$pid" || :; done
    done
    # Retain zero-success venues for diagnostics. A majority ranks ahead of
    # partial success, then median latency ranks each group.
    for venue in "${venues[@]}"; do
        sort -n "$tmp/$venue.times" | awk -v venue="$venue" -v samples="$samples" '
            { times[NR]=$1 }
            END {
                if (NR) {
                    middle=int((NR+1)/2)
                    median=NR%2 ? times[middle] : (times[middle]+times[middle+1])/2
                    printf "%.6f %d %s %d\n", median, NR <= samples/2, venue, NR
                } else {
                    printf "0 2 %s 0\n", venue
                }
            }' || return 1
    done | sort -k2,2n -k1,1n -k3,3 > "$tmp/ranked"
}

# Embed the awk program so the script can run without a source directory.
render_chart() {
    local program
    # A NUL-delimited read reaches EOF after capturing the entire literal here-document.
    IFS= read -r -d '' program <<'TRADER_AWK' || :
BEGIN {
    status=ENVIRON["TRADER_CHART_STATUS"]
    alert=ENVIRON["TRADER_REPLAY_ALERT"]
    # Keep diagnostic text from changing terminal state.
    gsub(/[[:cntrl:]]/, " ", status)
    ascii=ENVIRON["TRADER_ASCII"]=="1"
    rising=ascii ? "#" : "█"
    falling=ascii ? "x" : "▓"
    wick=ascii ? "|" : "│"
    sma_mark=ascii ? "*" : "•"
    grid_mark=ascii ? "-" : "┄"
    guide=ascii ? "." : "·"
    split(ascii ? ". : - = + * # @" : "▁ ▂ ▃ ▄ ▅ ▆ ▇ █",blocks," ")
    if (color) {
        up="\033[38;5;43m"
        down="\033[38;5;203m"
        average="\033[38;5;221m"
        muted="\033[38;5;245m"
        reset="\033[0m"
        highlight="\033[1;36m"
    }
}
{
    timestamp[NR]=$1
    open[NR]=$2
    high[NR]=$3
    low[NR]=$4
    closing[NR]=$5
    vol[NR]=$6
    # Sum the actual window to avoid cancellation from much older prices.
    if (NR>=20) {
        total=0
        for (i=NR-19; i<=NR; i++) total+=closing[i]
        ma[NR]=total/20
    }
}
function level(price) {
    return int((ceiling-price)/(ceiling-floor)*(height-1)+0.5)
}
function clocklabel(n, format) {
    format=interval=="1d" ? "%Y-%m-%d" : "%m-%d %H:%M"
    return strftime(format,timestamp[n])
}
# Some awk implementations reject printf's dynamic width and precision.
function spaces(count, padding) {
    while (count-- > 0) padding=padding " "
    return padding
}
function axis(price, label) {
    label=sprintf("%.8g",price)
    if (length(label)>14) label=sprintf("%.7g",price)
    return sprintf("%14s",label)
}
END {
    if (NR==0) exit 1
    if (cols<34 || rows<12) {
        print substr("Resize terminal to 34x12.",1,cols-1)
        exit
    }
    # Leave a spare column so drawing the final cell cannot wrap the frame.
    cols--
    last=NR-offset
    if (last<1) last=1
    count=bars
    if (count>cols-16) count=cols-16
    if (count>last) count=last
    first=last-count+1
    height=rows-8
    if (height>32) height=32
    ceiling=high[first]
    floor=low[first]
    for (n=first; n<=last; n++) {
        if (high[n]>ceiling) ceiling=high[n]
        if (low[n]<floor) floor=low[n]
        if (sma && (n in ma)) {
            if (ma[n]>ceiling) ceiling=ma[n]
            if (ma[n]<floor) floor=ma[n]
        }
        if (vol[n]!="-") {
            volume_known++
            if (vol[n]+0>maxvol) maxvol=vol[n]+0
        }
    }
    margin=(ceiling-floor)*0.05
    if (!margin) margin=(ceiling<0 ? -ceiling : ceiling)*0.001+0.00000001
    ceiling+=margin
    floor-=margin
    change=last>1 ? closing[last]-closing[last-1] : 0
    direction=change<0 ? down : up
    price_label=sprintf("%.8g",closing[last])
    title=sprintf("%s  %s  %s  %s",symbol,interval,exchange,price_label)
    # Keep the latest price visible when the full title cannot fit.
    if (length(title)>cols)
        title=substr(symbol,1,cols-length(price_label)-2) "  " price_label
    printf "%s%s%s\n",direction,substr(title,1,cols),reset
    details=sprintf("O %.8g  H %.8g  L %.8g  C %.8g",open[last],high[last],low[last],closing[last])
    # A percentage off a nonpositive close misstates the direction or is undefined.
    if (last>1 && closing[last-1]>0) {
        percent=(change/closing[last-1])*100
        if (percent>=-1e6 && percent<=1e6) details=details sprintf("  %+.2f%%",percent)
        else if (percent>=-1e308 && percent<=1e308) details=details sprintf("  %+.2g%%",percent)
    }
    print substr(details,1,cols)
    details=status (offset ? " | History" : " | Latest") (sma ? " | SMA 20" : "")
    # Truncate status to the terminal width.
    if (alert!="" && last>1 &&
        ((closing[last-1]<alert+0 && closing[last]>=alert+0) ||
         (closing[last-1]>alert+0 && closing[last]<=alert+0)))
        details="Alert: crossed " alert " | " details
    print substr(details,1,cols)
    for (n=first; n<=last; n++) {
        top[n]=level(high[n]); bottom[n]=level(low[n])
        a=level(open[n]); b=level(closing[n])
        bodytop[n]=a<b ? a : b
        bodybottom[n]=a>b ? a : b
        ink[n]=closing[n]>=open[n] ? up : down
        if (sma && (n in ma)) maline[n]=level(ma[n])
    }
    # Give the selected close its own axis label and reference row.
    selected_row=level(closing[last])
    tick=int((height-1)/4)
    if (tick<1) tick=1
    for (r=0; r<height; r++) {
        grid=r%tick==0 || r==height-1
        if (r==selected_row) printf "%s%s >%s",highlight,axis(closing[last]),reset
        else printf "%s%s %s%s",muted,grid ? axis(ceiling-r*(ceiling-floor)/(height-1)) : sprintf("%14s",""), grid ? "+" : "|",reset
        for (n=first; n<=last; n++) {
            if (r>=bodytop[n] && r<=bodybottom[n])
                printf "%s%s%s",ink[n],(closing[n]>=open[n] ? rising : falling),reset
            else if (r>=top[n] && r<=bottom[n]) printf "%s%s%s",ink[n],wick,reset
            else if ((n in maline) && r==maline[n]) printf "%s%s%s",average,sma_mark,reset
            else if (r==selected_row) printf "%s%s%s",highlight,guide,reset
            else printf "%s%s%s",muted,grid ? grid_mark : " ",reset
        }
        printf "\n"
    }
    if (volume) {
        # Unknown volume gets a marker instead of being shown as zero.
        printf "%14s  ",volume_known ? "Volume" : "Volume n/a"
        for (n=first; n<=last; n++) {
            v=maxvol && vol[n]+0>0 ? int(7*vol[n]/maxvol)+1 : 0
            printf "%s%s%s",ink[n],vol[n]=="-" ? "?" : (v ? blocks[v] : " "),reset
        }
        printf "\n"
    }
    left=clocklabel(first); right=clocklabel(last)
    if (count>=length(left)+length(right)+1)
        printf "%16s%s%s%s\n","",left,spaces(count-length(left)-length(right)),right
    else
        printf "%16s%s\n","",right
    printf "%16s%s\n","","UTC"
}
TRADER_AWK
    # Pass status as data so awk does not interpret backslash escapes in errors.
    TRADER_REPLAY_ALERT="$replay_alert" TRADER_CHART_STATUS="$status" awk -v cols="$cols" -v rows="$rows" \
        -v bars="$bars" -v offset="$offset" -v sma="$sma" -v volume="$volume" \
        -v color="$color" -v symbol="$symbol" -v interval="$interval" -v exchange="$exchange" \
        "$program" "$tmp/chart"
}

usage() {
    cat <<'HELP'
Usage:
  ./trader.sh stock SYMBOL [INTERVAL] [--once]
  ./trader.sh crypto SYMBOL [INTERVAL] [EXCHANGE|auto] [--once]
  ./trader.sh benchmark [BASE-QUOTE] [INTERVAL]
  ./trader.sh compare [BASE-QUOTE] [INTERVAL]
  ./trader.sh replay FILE SYMBOL [INTERVAL] [--once]
Set TRADER_EXPORT=1 to write normalized candles as TSV instead of a chart.
Set TRADER_WATCHLIST=SYMBOL:INTERVAL,... and use [ / ] to switch charts.
Set TRADER_REPLAY_ALERT to a price to mark crossings during replay.

Stock intervals: 1m 5m 15m 1h 1d (default 1d)
Crypto intervals: 1m 5m 15m 1h 1d (default 5m)
Crypto symbols: BTC, BTCUSD or BTC-USD. Use BASE-QUOTE for other quotes.
Exchanges: coinbase, kraken, bitstamp, auto (default)
Benchmark defaults: BTC-USD, 5m; five requests per exchange
Chart keys: h/l older/newer, +/- zoom, i SMA, v volume, 0 latest, r refresh, q quit
Set NO_COLOR=1 for monochrome or TRADER_ASCII=1 for ASCII glyphs.
Charts refresh every 30 seconds.
HELP
}

die() { printf '%s\n' "$*" >&2; exit 1; }
[[ ${1:-} != --help && ${1:-} != -h && $# != 0 ]] || { usage; exit; }
mode=$1
shift
once=0
# Strip the flag only when an argument remains after the subcommand.
if (( $# )) && [[ ${!#} == --once ]]; then
    once=1
    set -- "${@:1:$#-1}"
fi
case $mode in
    replay) (( $# >= 2 && $# <= 3 )) || die "$(usage)"
        replay_file=$1 symbol=$2 interval=${3-1d} exchange=replay
        [[ -f $replay_file && -r $replay_file ]] || die 'Cannot read replay file.' ;;
    stock) (( $# >= 1 && $# <= 2 )) || die "$(usage)"
        symbol=$1 interval=${2-1d} exchange=yahoo ;;
    crypto) (( $# >= 1 && $# <= 3 )) || die "$(usage)"
        symbol=$1 interval=${2-5m} exchange=${3-auto}
        case $exchange in
            auto|coinbase|kraken|bitstamp) ;;
            *) die 'Choose coinbase, kraken, bitstamp or auto.' ;;
        esac ;;
    benchmark|compare) (( $# <= 2 && once == 0 )) || die "$(usage)"
        symbol=${1-BTC-USD} interval=${2-5m} ;;
    *) die "$(usage)" ;;
esac
# Validate before case conversion so command substitution cannot hide a trailing newline.
if [[ $mode == stock || $mode == replay ]]; then
    [[ $symbol =~ ^[A-Za-z0-9^][A-Za-z0-9.^=-]{0,23}$ ]] || die 'Invalid stock symbol.'
else
    [[ $symbol =~ ^[A-Za-z0-9]{1,12}-[A-Za-z0-9]{1,12}$ ||
        $symbol =~ ^[A-Za-z0-9]{1,12}$ ||
        $symbol =~ ^[A-Za-z0-9]{2,12}[Uu][Ss][Dd]$ ]] || die 'Use a crypto symbol such as BTC or BTC-USD.'
fi
case $interval in
    1m) minutes=1 range=1d ;;
    5m) minutes=5 range=5d ;;
    15m) minutes=15 range=5d ;;
    1h) minutes=60 range=1mo ;;
    1d) minutes=1440 range=1y ;;
    *) die 'Unsupported interval. Choose 1m, 5m, 15m, 1h or 1d.' ;;
esac
for dependency in curl jq awk sort mktemp mv date rm tr; do
    command -v "$dependency" >/dev/null || die "Missing dependency: $dependency"
done
symbol=$(printf '%s' "$symbol" | tr '[:lower:]' '[:upper:]') || die 'Cannot normalize symbol.'
if [[ $mode != stock && $mode != replay && $symbol != *-* ]]; then
    # A compact USD pair takes precedence. Use BASE-QUOTE for ambiguous symbols.
    if [[ $symbol =~ ^([A-Z0-9]{2,12})USD$ ]]; then
        symbol=${BASH_REMATCH[1]}-USD
    else
        symbol=$symbol-USD
    fi
fi
[[ -t 0 && -t 1 && ${TERM:-dumb} != dumb ]] || once=1
if [[ $mode != benchmark ]]; then
    awk 'BEGIN { exit (strftime("%Y", 0) != "1970") }' </dev/null 2>/dev/null ||
        die 'An awk with strftime support is required.'
fi
tmp=$(mktemp -d) || die 'Cannot create a temporary workspace.'
refresh_pid=
cleanup() {
    # Let a bounded curl request finish before deleting its working files.
    if [[ -n $refresh_pid ]]; then wait "$refresh_pid" || :; fi
    rm -rf -- "$tmp"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ $mode == benchmark || $mode == compare ]]; then
    benchmark 5 || die 'Could not complete the benchmark.'
    if [[ $mode == compare ]]; then
        printf '%-10s %9s %5s %14s %9s %8s\n' EXCHANGE MEDIAN_MS OK CLOSE AGE_MIN GAP_BARS
        now=$(date +%s)
        while read -r elapsed _ venue successes; do
            if (( successes )); then
                awk -v venue="$venue" -v elapsed="$elapsed" -v successes="$successes" \
                    -v now="$now" -v step="$((minutes*60))" '
                    NR>1 && $1-previous>step { gaps+=int(($1-previous)/step)-1 }
                    { previous=$1; close_price=$5 }
                    END { printf "%-10s %9.1f %3s/5 %14.8g %9.1f %8d\n",
                        venue,elapsed*1000,successes,close_price,(now-previous)/60,gaps }' "$tmp/$venue.candles"
            else
                printf '%-10s %9s %5s %14s %9s %8s\n' "$venue" -- 0/5 -- -- --
            fi
        done < "$tmp/ranked"
        read -r _ tier _ _ < "$tmp/ranked"
        (( tier < 2 )) || die 'No exchange returned usable candles.'
        exit
    fi
    printf '%-12s %10s %s\n' EXCHANGE MEDIAN_MS SUCCESS
    awk '{ median = $4 ? sprintf("%.1f", $1*1000) : "--"
           printf "%-12s %10s %s/5\n", $3, median, $4 }' "$tmp/ranked" ||
        die 'Could not read the benchmark results.'
    read -r _ tier winner _ < "$tmp/ranked" || die 'Missing benchmark results.'
    case $tier in
        0) printf '\nFastest eligible exchange from this connection: %s\n' "$winner" ;;
        1) printf '\nLowest median among partial results: %s\n' "$winner" ;;
        *) die 'No exchange returned usable candles for this pair and interval.' ;;
    esac
    exit
fi

candle_times=()
candle_count=0 offset=0
last_success=
install_chart() {
    local candidate=$1 timestamp index=0 selected=0 anchor=
    local -a next_times=()
    if (( offset )); then
        anchor=${candle_times[candle_count-offset-1]}
    fi
    while IFS=$'\t' read -r timestamp _; do
        next_times+=("$timestamp")
        # Keep the selected candle, or the closest older candle if it disappeared.
        if [[ -n $anchor ]] && (( timestamp <= anchor )); then
            selected=$index
        fi
        ((index+=1))
    done < "$candidate"
    if (( index == 0 )); then
        reason='empty chart'
        return 1
    fi
    # A delayed upstream response must not rewind a session already showing newer data.
    if (( candle_count && next_times[index-1] < candle_times[candle_count-1] )); then
        reason='feed returned older candles'
        return 1
    fi
    mv -- "$candidate" "$tmp/chart" || { reason='cannot replace chart data'; return 1; }
    candle_times=("${next_times[@]}")
    candle_count=$index
    if [[ -n $anchor ]]; then
        offset=$((candle_count-selected-1))
    fi
}

finish_refresh() {
    reason=
    if (( $1 == 0 )); then
        if install_chart "$tmp/current"; then
            last_success=$(date -u '+%H:%M:%S UTC') || last_success='unknown time'
            status="Fetched $last_success | REST"
            return
        fi
    else
        IFS= read -r reason < "$tmp/error" || :
        reason=${reason:-request failed}
    fi
    status="Stale (last fetch $last_success) | $reason"
    return 1
}

replay_alert=
if [[ $mode == replay ]]; then
    replay_alert=${TRADER_REPLAY_ALERT:-}
    [[ -z $replay_alert || $replay_alert =~ ^-?[0-9]{1,16}([.][0-9]{1,16})?$ ]] ||
        die 'Replay alert must be a decimal price.'
    # Accept the same six columns written by live export. Reject malformed rows
    # before they reach Bash timestamp arithmetic or the renderer.
    awk -F '\t' '
        function numeric(x) {
            return x ~ /^-?([0-9]+([.][0-9]*)?|[.][0-9]+)([Ee][+-]?[0-9]+)?$/ &&
                   x+0 >= -1e300 && x+0 <= 1e300
        }
        NF!=6 || $1 !~ /^[1-9][0-9]*$/ || $1+0<=previous ||
        $1+0>253402300799 || !numeric($2) || !numeric($3) ||
        !numeric($4) || !numeric($5) || ($6!="-" && (!numeric($6) || $6+0<0)) ||
        $3+0<$2+0 || $3+0<$5+0 || $4+0>$2+0 || $4+0>$5+0 || NR>300 { exit 1 }
        { previous=$1+0; print }
    ' < "$replay_file" > "$tmp/replay" || die 'Invalid replay file.'
    install_chart "$tmp/replay" || die "Invalid replay file: $reason"
    (( once )) || offset=$((candle_count-1))
    status='Replay | Offline'
elif [[ $exchange == auto ]]; then
    printf 'Measuring %s candle latency...\n' "$symbol" >&2
    benchmark 3 || die 'Could not complete exchange discovery.'
    read -r _ tier exchange _ < "$tmp/ranked" || die 'Missing exchange discovery results.'
    (( tier < 2 )) || die 'No exchange returned usable candles. Try another pair or check your connection.'
    # Use the winning probe even if the provider failed on a later probe.
    install_chart "$tmp/$exchange.candles" || die "Unable to load $exchange chart: $reason"
    IFS= read -r last_success < "$tmp/$exchange.fetched" || last_success='unknown time'
    status="Fetched $last_success | REST"
    (( tier == 0 )) || printf 'Using %s with partial benchmark results.\n' "$exchange" >&2
else
    fetch_result=0
    fetch "$exchange" "$tmp/current" "$tmp/error" >/dev/null || fetch_result=$?
    finish_refresh "$fetch_result" || die "Unable to fetch $symbol from $exchange: $reason"
fi

if [[ ${TRADER_EXPORT:-0} == 1 ]]; then
    cat "$tmp/chart"
    exit $?
fi

color=0
[[ -t 1 && -z ${NO_COLOR+x} && ${TERM:-dumb} != dumb ]] && color=1
bars=60 sma=1 volume=1
watch_symbols=("$symbol")
watch_intervals=("$interval")
watch_index=0
if [[ $mode != replay && -n ${TRADER_WATCHLIST:-} ]]; then
    IFS=',' read -r -a watch_entries <<< "$TRADER_WATCHLIST"
    for entry in "${watch_entries[@]}"; do
        [[ $entry =~ ^([A-Za-z0-9^][A-Za-z0-9.^=-]{0,23}):(1m|5m|15m|1h|1d)$ ]] ||
            die 'Watchlist entries must use SYMBOL:INTERVAL.'
        item=${BASH_REMATCH[1]} period=${BASH_REMATCH[2]}
        if [[ $mode == crypto && ! $item =~ ^[A-Za-z0-9]{1,12}-[A-Za-z0-9]{1,12}$ ]]; then
            die 'Crypto watchlist entries must use BASE-QUOTE:INTERVAL.'
        fi
        watch_symbols+=("$(printf '%s' "$item" | tr '[:lower:]' '[:upper:]')")
        watch_intervals+=("$period")
    done
fi

switch_view() {
    local next=$(( (watch_index+$1+${#watch_symbols[@]}) % ${#watch_symbols[@]} ))
    (( next != watch_index )) || return 0
    local symbol=${watch_symbols[next]} interval=${watch_intervals[next]} minutes range
    case $interval in
        1m) minutes=1 range=1d ;;
        5m) minutes=5 range=5d ;;
        15m) minutes=15 range=5d ;;
        1h) minutes=60 range=1mo ;;
        1d) minutes=1440 range=1y ;;
    esac
    if [[ ! -s $tmp/view.$next ]] &&
        ! fetch "$exchange" "$tmp/view.$next" "$tmp/error" >/dev/null; then
        status="Watchlist unavailable | $symbol $interval"
        return 0
    fi
    # Save the current view only after the target has usable data.
    mv -- "$tmp/chart" "$tmp/view.$watch_index" || return 1
    watch_bars[watch_index]=$bars watch_offsets[watch_index]=$offset
    offset=0 candle_count=0
    install_chart "$tmp/view.$next" || return 1
    watch_index=$next
    bars=${watch_bars[next]:-60} offset=${watch_offsets[next]:-0}
    active_symbol=$symbol active_interval=$interval active_minutes=$minutes active_range=$range
}
next_refresh=$((SECONDS+30))
retry_delay=30
previous_view=
while :; do
    # The worker only writes temporary files. The UI thread publishes the chart.
    if [[ -n $refresh_pid ]] && ! kill -0 "$refresh_pid" 2>/dev/null; then
        fetch_result=0
        wait "$refresh_pid" || fetch_result=$?
        refresh_pid=
        if finish_refresh "$fetch_result"; then
            retry_delay=30
        else
            (( retry_delay < 240 )) && retry_delay=$((retry_delay*2))
        fi
        next_refresh=$((SECONDS+retry_delay))
        previous_view=
    fi
    cols=90 rows=32
    # Keep stty on the terminal input. The substitution captures stdout.
    if [[ -t 0 && -t 1 ]] && dimensions=$(stty size 2>/dev/null) &&
        [[ $dimensions =~ ^([1-9][0-9]*)\ ([1-9][0-9]*)$ ]]; then
        rows=${BASH_REMATCH[1]} cols=${BASH_REMATCH[2]}
    fi
    view=$cols:$rows:$bars:$offset:$sma:$volume:$status
    if [[ $view != "$previous_view" ]]; then
        frame=$(render_chart) || die 'Chart rendering failed.'
        if (( once )); then
            printf '%s\n' "$frame" || exit 1
            break
        fi
        printf '\033[H\033[2J%s\n' "$frame" || exit 1
        if (( cols >= 79 )); then
            printf '[h/l] History  [+/-] Zoom  [i] SMA  [v] Vol  [0] Latest  [r] Refresh  [q] Quit'
        elif (( cols >= 24 )); then
            printf 'h/l  +/-  i  v  0  r  q'
        fi
        previous_view=$view
    fi
    key=
    # Timeout keeps the refresh timer running. EOF or a lost TTY ends the loop.
    if IFS= read -rsn1 -t 1 key; then
        case $key in
            q|Q) break ;;
            0) offset=0 ;;
            '['|']')
                if [[ -z $refresh_pid ]] && (( ${#watch_symbols[@]} > 1 )); then
                    direction=1
                    [[ $key != '[' ]] || direction=-1
                    active_symbol=$symbol active_interval=$interval active_minutes=$minutes active_range=$range
                    old_view=$watch_index
                    switch_view "$direction" || die 'Cannot switch chart.'
                    symbol=$active_symbol interval=$active_interval minutes=$active_minutes range=$active_range
                    if (( old_view != watch_index )); then
                        last_success='watchlist snapshot'
                        status='Watchlist | Refreshing'
                        next_refresh=$SECONDS
                    fi
                    previous_view=
                fi ;;
            h) (( offset < candle_count - 1 )) && ((offset+=1)) ;;
            l) (( offset > 0 )) && ((offset-=1)) ;;
            +|=)
                visible=$bars
                (( visible <= cols - 17 )) || visible=$((cols-17))
                (( visible <= candle_count - offset )) || visible=$((candle_count-offset))
                if (( visible > 10 )); then
                    bars=$((visible-5))
                    (( bars >= 10 )) || bars=10
                fi ;;
            -) (( bars < 300 )) && ((bars+=5)) ;;
            i) ((sma=1-sma)) ;;
            v) ((volume=1-volume)) ;;
        esac
    elif (( $? <= 128 )); then
        break
    fi
    if [[ $mode != replay && -z $refresh_pid ]] && { [[ $key == r ]] || (( SECONDS >= next_refresh )); }; then
        fetch "$exchange" "$tmp/current" "$tmp/error" >/dev/null &
        refresh_pid=$!
    fi
done
