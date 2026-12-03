#!/bin/sh
# One isolated pwbench node worker. The parent engine owns all lifecycle locks.
umask 077
PATH=${PWB_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}

BASE=${PWB_BASE:-/etc/pwbench}
RUN=${PWB_RUN:-/tmp/pwbench}
. "$BASE/transfer-metrics.sh" || { echo "ERROR: transfer metrics helper missing" >&2; exit 2; }
TMP=${PWB_TMP:-/tmp/etc/passwall2}
APPSH=${PWB_APPSH:-/usr/share/passwall2/app.sh}
PROBE_URL=${PWB_PROBE_URL:-https://www.gstatic.com/generate_204}
TRACE_URL=${PWB_TRACE_URL:-https://www.cloudflare.com/cdn-cgi/trace}
SAMPLES=${PWB_SAMPLES:-6}
DREF=${PWB_DREF:-0}
SITES=${PWB_SITES:-g,yt,cg,tg,ig}
# Per-request time limit of one speed-test transfer (seconds). Slow or dead nodes stop waiting after this.
TRANSFER_TIMEOUT=${PWB_TRANSFER_TIMEOUT:-30}
case "$TRANSFER_TIMEOUT" in ''|*[!0-9]*) TRANSFER_TIMEOUT=30 ;; esac
{ [ "$TRANSFER_TIMEOUT" -ge 10 ] && [ "$TRANSFER_TIMEOUT" -le 60 ]; } || TRANSFER_TIMEOUT=30
GEMINI_DIAG=${PWB_GEMINI_DIAG:-/tmp/pwbench-gemini.diag}
CANCEL=${PWB_CANCEL:-$RUN/cancel}
# hard limits so that a single node can never keep a run waiting forever
PROXY_START_TIMEOUT=${PWB_PROXY_START_TIMEOUT:-25}      # app.sh run_socks (it can block on DNS/locks)
TRANSFER_MAX_SEC=${PWB_TRANSFER_MAX_SEC:-200}           # whole download or upload phase of one node
TRANSFER_SPAWN_GRACE=${PWB_TRANSFER_SPAWN_GRACE:-20}    # a stream that never appears is given up after this
PAUSE_MAX_SEC=${PWB_PAUSE_MAX_SEC:-60}                  # a stale "pause" marker must not freeze a stream
SLOT=$1
NODE=$2
STAGE=$3
PORT=$4
LIMIT=$5
REQUESTED=$(cat "$SLOT/requested_streams" 2>/dev/null)
case "$REQUESTED" in ''|*[!0-9]*) REQUESTED=$LIMIT ;; esac
DOWN_BYTES=${6:-0}
UP_BYTES=${7:-0}

[ "$#" -eq 7 ] || { echo "ERROR: worker arguments" >&2; exit 2; }
case "$NODE" in ''|*[!A-Za-z0-9_-]*) echo "ERROR: unsafe node id" >&2; exit 2 ;; esac
case "$STAGE" in probe|mid|full|wan) ;; *) echo "ERROR: unsafe worker stage" >&2; exit 2 ;; esac
case "$PORT:$LIMIT" in *[!0-9:]*|'') echo "ERROR: unsafe worker limits" >&2; exit 2 ;; esac
[ -d "$SLOT" ] && [ ! -L "$SLOT" ] || { echo "ERROR: unsafe worker slot" >&2; exit 2; }

STATUS="$SLOT/status"
PROGRESS="$SLOT/progress"
ROW="$SLOT/row.tsv"
DONE="$SLOT/done"
CLEANUP_RC="$SLOT/cleanup.rc"
CFG=""
FLAG=""
TRANSFER_PIDS=""
BLOAT_PID=""
BLOAT_FILE=""
BLOAT_PID_FILE=""
BLOAT_AVG=-1
BLOAT_DELTA=-1
W_PEAK=0
W_PAUSED_MS=0
W_STARTED=0
W_FINISHED=0

status_write() {
    st="$SLOT/status.tmp.$$"
    {
        echo "node=$NODE"
        echo "stage=$STAGE"
        echo "port=$PORT"
        echo "streams_requested=$REQUESTED"
        echo "streams_peak=0"
        echo "active_mbps=0"
        echo "active_down_mbps=0"
        echo "active_up_mbps=0"
        echo "direction=idle"
        echo "state=$1"
        echo "updated=$(date +%s)"
    } > "$st"
    mv "$st" "$STATUS"
}

progress_write() {
    pr="$SLOT/progress.tmp.$$"
    pdir=${3:-idle}; pdown=0; pup=0
    case "$pdir" in down) pdown=$1 ;; up) pup=$1 ;; esac
    {
        echo "node=$NODE"
        echo "stage=$STAGE"
        echo "active_mbps=$1"
        echo "active_down_mbps=$pdown"
        echo "active_up_mbps=$pup"
        echo "direction=$pdir"
        echo "streams_peak=$2"
        echo "wan_paused_ms=$W_PAUSED_MS"
        echo "updated=$(date +%s)"
    } > "$pr"
    mv "$pr" "$PROGRESS"
}

log() { printf '%s\n' "$*" >> "$SLOT/job.log"; }

port_listening() {
    ph=$(printf '%04X' "$PORT")
    for pf in /proc/net/tcp /proc/net/tcp6; do
        [ -r "$pf" ] || continue
        awk -v p="$ph" 'NR>1 { split($2,a,":"); if (toupper(a[2])==p && $4=="0A" && a[1]=="0100007F") found=1 } END { exit !found }' "$pf" && return 0
    done
    if command -v ss >/dev/null 2>&1; then
        ss -H -ltn 2>/dev/null | awk -v p="$PORT" '$4 ~ ("127\.0\.0\.1:" p "$" ) {found=1} END {exit !found}' && return 0
    fi
    if command -v netstat >/dev/null 2>&1; then
        netstat -lnt 2>/dev/null | awk -v p="$PORT" '$4 ~ ("127\.0\.0\.1:" p "$" ) {found=1} END {exit !found}' && return 0
    fi
    return 1
}

proxy_for_config() (
    case "$1" in ''|*[!0-9]*) exit 1 ;; esac
    _config=$2
    tr '\000' '\n' < "/proc/$1/cmdline" 2>/dev/null | {
        _argc=0; _exe=""; _a2=""; _a3=""; _a4=""; _a5=""; _a6=""
        while IFS= read -r _arg; do
            _argc=$((_argc + 1)); [ "$_argc" -le 6 ] || break
            case "$_argc" in
                1) _exe=$_arg ;; 2) _a2=$_arg ;; 3) _a3=$_arg ;;
                4) _a4=$_arg ;; 5) _a5=$_arg ;; 6) _a6=$_arg ;;
            esac
        done
        case "$_exe" in
            xray|*/xray|sing-box|*/sing-box)
                [ "$_a2" = run ] && [ "$_a3" = -c ] && [ "$_a4" = "$_config" ] ;;
            sh|*/sh|ash|*/ash)
                case "$_a2" in
                    */xray|*/sing-box) [ "$_a3" = run ] && [ "$_a4" = -c ] && [ "$_a5" = "$_config" ] ;;
                    *) exit 1 ;;
                esac ;;
            busybox|*/busybox)
                case "$_a2:$_a3" in
                    sh:*/xray|sh:*/sing-box|ash:*/xray|ash:*/sing-box)
                        [ "$_a4" = run ] && [ "$_a5" = -c ] && [ "$_a6" = "$_config" ] ;;
                    *) exit 1 ;;
                esac ;;
            *) exit 1 ;;
        esac
    }
)

proxy_pids() {
    pp=""
    [ -n "$CFG" ] || return 0
    cfgpath="$TMP/$CFG"
    for proc in /proc/[0-9]*; do
        [ -r "$proc/cmdline" ] || continue
        grep -Fq "$cfgpath" "$proc/cmdline" 2>/dev/null || continue
        pid=${proc#/proc/}
        proxy_for_config "$pid" "$cfgpath" && pp="$pp $pid"
    done
    printf '%s\n' "$pp"
}

proc_alive() {
    [ -r "/proc/$1/stat" ] || return 1
    pst=$(sed 's/^.*) //; s/ .*//' "/proc/$1/stat" 2>/dev/null) || return 1
    [ -n "$pst" ] && [ "$pst" != Z ]
}

cleanup_proxy() {
    cr=0
    if [ -n "$CFG" ]; then
        cfgpath="$TMP/$CFG"
        pids=$(proxy_pids)
        for pid in $pids; do proc_alive "$pid" && kill -TERM "$pid" 2>/dev/null; done
        n=0
        while [ "$n" -lt 4 ]; do
            alive=0
            for pid in $pids; do proc_alive "$pid" && alive=1; done
            port_listening && alive=1
            [ "$alive" -eq 0 ] && break
            sleep 1
            n=$((n + 1))
        done
        if [ "$alive" -ne 0 ]; then
            for pid in $pids; do proc_alive "$pid" && kill -KILL "$pid" 2>/dev/null; done
            n=0
            while [ "$n" -lt 2 ] && { port_listening || [ -n "$(proxy_pids)" ]; }; do
                sleep 1
                n=$((n + 1))
            done
        fi
        if port_listening; then
            port_pid=$(netstat -lntp 2>/dev/null | awk -v p=":$PORT" '$6 == "LISTEN" && $4 ~ (p "$") { split($7,a,"/"); print a[1]; exit }')
            log "cleanup port still listening $PORT pid=$port_pid"
            cr=1
        fi
        if [ -n "$(proxy_pids)" ]; then log "cleanup proxy process still alive"; cr=1; fi
        if [ "$cr" -eq 0 ]; then
            case "$FLAG" in pwbench_*) rm -f "$cfgpath" "$TMP/$FLAG"* || cr=1 ;; *) cr=1 ;; esac
        fi
    fi
    printf '%s\n' "$cr" > "$CLEANUP_RC"
    [ "$cr" -eq 0 ]
}

stop_transfers() {
    # Stop stream shells first: each stream owns its curl child and has a TERM
    # trap that forwards the signal even if curl.pid has not been published yet.
    for pid in $TRANSFER_PIDS; do kill -TERM "$pid" 2>/dev/null; done
    # Also signal explicitly registered curl PIDs. This covers shells whose
    # signal delivery is delayed while they are blocked in wait.
    for pf in "$SLOT"/transfer.*/curl.pid; do
        [ -f "$pf" ] && [ ! -L "$pf" ] || continue
        cp=$(cat "$pf" 2>/dev/null)
        case "$cp" in ''|*[!0-9]*) continue ;; esac
        kill -TERM "$cp" 2>/dev/null
    done
    n=0
    while [ "$n" -lt 3 ]; do
        alive=0
        for pid in $TRANSFER_PIDS; do proc_alive "$pid" && alive=1; done
        [ "$alive" -eq 0 ] && break
        sleep 1; n=$((n + 1))
    done
    if [ "$alive" -ne 0 ]; then
        for pf in "$SLOT"/transfer.*/curl.pid; do
            [ -f "$pf" ] && [ ! -L "$pf" ] || continue
            cp=$(cat "$pf" 2>/dev/null)
            case "$cp" in ''|*[!0-9]*) continue ;; esac
            kill -KILL "$cp" 2>/dev/null
        done
        for pid in $TRANSFER_PIDS; do proc_alive "$pid" && kill -KILL "$pid" 2>/dev/null; done
    fi
    for pid in $TRANSFER_PIDS; do wait "$pid" 2>/dev/null || true; done
    # PID records are only valid while their owning stream shell is alive.
    # Remove them after all stream shells have been reaped, including TERM exits.
    for dir in "$SLOT"/transfer.*; do
        [ -d "$dir" ] || continue
        rm -f "$dir/curl.pid" "$dir/curl.pid.tmp"
    done
    TRANSFER_PIDS=""
    stop_bloat
}

on_term() {
    touch "$CANCEL" 2>/dev/null
    stop_transfers
    cleanup_proxy || true
    status_write cancelled
    exit 143
}
trap on_term INT TERM
trap 'stop_transfers; cleanup_proxy || true' EXIT

start_proxy() {
    FLAG="pwbench_${NODE}_${PWB_RUN_ID}_${SLOT##*/}"
    CFG="$FLAG.json"
    [ ! -L "$TMP/$CFG" ] || return 2
    NO_REC_PROCESS=1 timeout "$PROXY_START_TIMEOUT" "$APPSH" run_socks flag="$FLAG" node="$NODE" bind=127.0.0.1 \
        socks_port="$PORT" config_file="$CFG" 7>&- 8>&- 9>&- >/dev/null 2>&1
    _src=$?
    [ "$_src" -eq 124 ] && log "node=$NODE proxy start timed out after ${PROXY_START_TIMEOUT}s"
    [ -s "$TMP/$CFG" ] && [ ! -L "$TMP/$CFG" ] || return 2
    n=0
    while [ "$n" -lt 12 ]; do
        if port_listening && [ -n "$(proxy_pids)" ]; then return 0; fi
        [ -f "$CANCEL" ] && return 3
        sleep 1
        n=$((n + 1))
    done
    return 1
}

quick_metrics() {
    Q_OK=0; Q_N=0; Q_LOSS=100; Q_MIN=0; Q_AVG=0; Q_MAX=0; Q_JIT=0; Q_COLD=0; Q_SER="-"; Q_STATUS=OK
    [ -n "${PWB_QUICK_FILE:-}" ] && [ -f "$PWB_QUICK_FILE" ] || return 0
    qrow=$(awk -F '\t' -v id="$NODE" 'NR > 1 && $1 == id { print; exit }' "$PWB_QUICK_FILE")
    [ -n "$qrow" ] || return 0
    Q_STATUS=$(printf '%s\n' "$qrow" | cut -f6)
    Q_OK=$(printf '%s\n' "$qrow" | cut -f8)
    Q_N=$(printf '%s\n' "$qrow" | cut -f9)
    Q_LOSS=$(printf '%s\n' "$qrow" | cut -f10)
    Q_MIN=$(printf '%s\n' "$qrow" | cut -f11)
    Q_AVG=$(printf '%s\n' "$qrow" | cut -f12)
    Q_MAX=$(printf '%s\n' "$qrow" | cut -f13)
    Q_JIT=$(printf '%s\n' "$qrow" | cut -f14)
    Q_COLD=$(printf '%s\n' "$qrow" | cut -f15)
    Q_SER=$(printf '%s\n' "$qrow" | cut -f25)
}

probe_node() {
    PF="$SLOT/probe"
    [ "${PROBE_ATTEMPT:-1}" = 1 ] && : > "$PF"
    pi=1
    while [ "$pi" -le "$SAMPLES" ]; do
        out="$SLOT/sample.out"
        curl -sS -o /dev/null --connect-timeout 3 --max-time 4 \
            -w '%{http_code} %{time_total} %{time_connect}' \
            -x "socks5h://127.0.0.1:$PORT" "$PROBE_URL" 7>&- 8>&- 9>&- > "$out" 2>/dev/null
        rc=$?
        line=$(cat "$out" 2>/dev/null)
        set -- $line
        code=${1:-000}; total=${2:-0}; connect=${3:-0}
        case "$total" in *[!0-9.]*|'') total=0 ;; esac
        case "$connect" in *[!0-9.]*|'') connect=0 ;; esac
        printf '%s %s %s %s\n' "$code" "$total" "$connect" "$rc" >> "$PF"
        pi=$((pi + 1))
    done
    pres=$(awk '
        { n++; ms=$2*1000; rc=$4; if (NR==1) cold=ms }
        ($1==204 || $1==200) && rc==0 { ok++; wn++; wsum+=ms; if (wmin=="" || ms<wmin) wmin=ms; if (ms>wmax) wmax=ms; ser=(ser=="" ? sprintf("%.2f",ms) : ser "," sprintf("%.2f",ms)); if (whave) { d=ms-wprev; if(d<0)d=-d; js+=d; jn++ } wprev=ms; whave=1 }
        !(($1==204 || $1==200) && rc==0) { ser=(ser=="" ? "-1" : ser ",-1") }
        END { avg=wn?wsum/wn:0; loss=n?(n-ok)*100/n:100; if(ser=="")ser="-"; printf "%d %d %.0f %.0f %.0f %.0f %.0f %.0f %s",n,ok+0,loss,wmin+0,avg+0,wmax+0,(jn?js/jn:0)+0,cold+0,ser }
    ' "$PF")
    set -- $pres
    P_N=$1; P_OK=$2; P_LOSS=$3; P_MIN=$4; P_AVG=$5; P_MAX=$6; P_JIT=$7; P_COLD=$8; P_SER=$9
}

start_bloat() {
    [ "${PWB_BLOAT:-0}" = 1 ] || return 0
    BLOAT_FILE="$SLOT/bloat"
    BLOAT_PID_FILE="$SLOT/bloat.pid"
    : > "$BLOAT_FILE"
    (
        set -- -sS
        bi=1
        while [ "$bi" -le 12 ]; do set -- "$@" -o /dev/null "$PROBE_URL"; bi=$((bi + 1)); done
        curl "$@" --connect-timeout 3 --max-time 20 -w '%{time_total}\n' \
            -x "socks5h://127.0.0.1:$PORT" > "$BLOAT_FILE" 2>/dev/null 7>&- 8>&- 9>&- &
        echo "$!" > "$BLOAT_PID_FILE"
        wait "$!"
    ) 7>&- 8>&- 9>&- &
    BLOAT_PID=$!
}

stop_bloat() {
    [ -n "$BLOAT_PID" ] || return 0
    if [ -s "$BLOAT_PID_FILE" ]; then bp=$(cat "$BLOAT_PID_FILE" 2>/dev/null); [ -n "$bp" ] && kill "$bp" 2>/dev/null; fi
    kill "$BLOAT_PID" 2>/dev/null
    wait "$BLOAT_PID" 2>/dev/null
    BLOAT_PID=""
    if [ -s "$BLOAT_FILE" ]; then
        BLOAT_AVG=$(awk '($1+0)>0 {s+=$1*1000;n++} END {if(n)printf "%.1f",s/n; else print -1}' "$BLOAT_FILE")
        [ "$BLOAT_AVG" != -1 ] && BLOAT_DELTA=$(awk -v a="$BLOAT_AVG" -v b="$P_AVG" 'BEGIN {printf "%.1f",a-b}')
    fi
    rm -f "$BLOAT_FILE" "$BLOAT_PID_FILE"
    BLOAT_FILE=""; BLOAT_PID_FILE=""
}

mark_speed_invalid() {
    W_SPEED_INVALID=1
    _msr=$1
    case ",$W_SPEED_REASON," in *",$_msr,"*) ;; *)
        if [ -n "$W_SPEED_REASON" ]; then W_SPEED_REASON="$W_SPEED_REASON,$_msr"; else W_SPEED_REASON=$_msr; fi ;;
    esac
}

stream_run() {
    sn=$1; skind=$2; sbytes=$3
    sd="$SLOT/transfer.$skind.$sn"
    mkdir "$sd" || exit 1
    curl_pid=""
    stream_reason=none
    stream_curl_rc=0
    stream_term() {
        [ -z "$curl_pid" ] || kill -TERM "$curl_pid" 2>/dev/null
        [ -z "$curl_pid" ] || wait "$curl_pid" 2>/dev/null
        rm -f "$sd/curl.pid" "$sd/curl.pid.tmp"
        exit 143
    }
    trap stream_term INT TERM
    remaining=$sbytes
    total_bytes=0
    time_sum=0
    batches=0
    partials=0
    last_bps=0
    payload=""
    if [ "$skind" = up ]; then
        payload="$sd/payload"
        payload_bytes=$sbytes
        [ "$payload_bytes" -gt 2000000 ] && payload_bytes=2000000
        head -c "$payload_bytes" /dev/zero > "$payload" || exit 1
    fi
    while [ "$remaining" -gt 0 ]; do
        _pw=0
        while [ -f "$SLOT/pause" ] && [ "$_pw" -lt "$PAUSE_MAX_SEC" ]; do
            [ -f "$CANCEL" ] && break 2
            sleep 1
            _pw=$((_pw + 1))
        done
        [ -f "$CANCEL" ] && break
        slimit=$(cat "$SLOT/stream_limit" 2>/dev/null)
        case "$slimit" in ''|*[!0-9]*) slimit=$LIMIT ;; esac
        [ "$sn" -le "$slimit" ] || break
        batch=$remaining
        [ "$batch" -gt 4000000 ] && batch=4000000
        [ "$skind" = up ] && { batch=$remaining; [ "$batch" -gt "$payload_bytes" ] && batch=$payload_bytes; }
        out="$sd/out"
        upload_payload="$payload"
        if [ "$skind" = up ] && [ "$batch" -lt "$payload_bytes" ]; then
            upload_payload="$sd/payload.part"
            head -c "$batch" /dev/zero > "$upload_payload" || exit 1
        fi
        if [ "$skind" = down ]; then
            curl -sS -o /dev/null --connect-timeout 8 --max-time "$TRANSFER_TIMEOUT" \
                -w '%{http_code} %{size_download} %{time_total}' \
                -x "socks5h://127.0.0.1:$PORT" "https://speed.cloudflare.com/__down?bytes=$batch" \
                7>&- 8>&- 9>&- > "$out" 2>/dev/null &
        else
            curl -sS -o /dev/null --connect-timeout 8 --max-time "$TRANSFER_TIMEOUT" \
                -w '%{http_code} %{size_upload} %{time_total}' -H 'Expect:' \
                -x "socks5h://127.0.0.1:$PORT" --data-binary "@$upload_payload" \
                "https://speed.cloudflare.com/__up" 7>&- 8>&- 9>&- > "$out" 2>/dev/null &
        fi
        curl_pid=$!
        printf '%s\n' "$curl_pid" > "$sd/curl.pid.tmp"
        mv "$sd/curl.pid.tmp" "$sd/curl.pid"
        wait "$curl_pid"; rc=$?
        stream_curl_rc=$rc
        printf '%s\n' "$rc" > "$sd/curl.rc"
        curl_pid=""
        rm -f "$sd/curl.pid"
        line=$(cat "$out" 2>/dev/null)
        set -- $line
        code=${1:-000}; got=${2:-0}; total=${3:-0}
        case "$code" in 2??) ;; *) : > "$sd/invalid"; stream_reason=http ;; esac
        if [ "$rc" -ne 0 ]; then : > "$sd/invalid"; stream_reason=curl_exit; fi
        # Upload cut off by the timeout after the whole payload was sent (code 100 or 000): the node never
        # answered, so the upload time is unknown. Record it as unconfirmed, never as a guessed speed.
        if [ "$skind" = up ] && [ "$rc" -eq 28 ] && { [ "$code" = 100 ] || [ "$code" = 000 ]; } \
            && [ "$got" -eq "$batch" ] 2>/dev/null; then stream_reason=upload_unconfirmed; fi
        if [ ! -f "$sd/invalid" ] && pwb_transfer_sample_valid "$got" "$batch" "$total"; then
            bps=$(pwb_transfer_bps "$got" "$total") || { : > "$sd/invalid"; stream_reason=bps_calc; bps=0; }
        else
            : > "$sd/invalid"
            [ "$stream_reason" != none ] || stream_reason=sample_invalid
            bps=0
        fi
        if [ -f "$sd/invalid" ]; then
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$skind" "$sn" "$batch" "$code" "$got" "$total" >> "$SLOT/transfer-errors.$skind.tsv"
            break
        fi
        last_bps=$bps
        total_bytes=$((total_bytes + got))
        time_sum=$(awk -v a="$time_sum" -v b="$total" 'BEGIN {printf "%.6f",a+b}')
        [ "$got" -lt "$batch" ] && partials=$((partials + 1))
        remaining=$((remaining - got))
        batches=$((batches + 1))
        st="$sd/state.tmp"
        printf '%s\t%s\t%s\t%s\t%s\n' "$total_bytes" "$got" "$last_bps" "$batches" 0 > "$st"
        mv "$st" "$sd/state"
    done
    if [ "$remaining" -gt 0 ]; then : > "$sd/invalid"; [ "$stream_reason" != none ] || stream_reason=incomplete; fi
    st="$sd/state.tmp"
    printf '%s\t%s\t%s\t%s\t%s\n' "$total_bytes" 0 "$last_bps" "$batches" 1 > "$st"
    mv "$st" "$sd/state"
    if [ ! -f "$sd/invalid" ]; then
        awk -v n="$total_bytes" -v t="$time_sum" 'BEGIN {if(t>0 && n>0)printf "%.0f\n",n/t;else exit 1}' > "$sd/speed" || { : > "$sd/invalid"; stream_reason=speed_calc; }
    fi
    [ ! -f "$sd/invalid" ] || { [ "$stream_reason" != none ] || stream_reason=invalid; printf '%s\n' "$stream_reason" > "$sd/reason"; }
    printf '%s\t%s\t%s\t%s\n' "$total_bytes" "$batches" "$partials" "$( [ -f "$sd/invalid" ] && echo 1 || echo 0 )" > "$sd/summary"
}

run_transfer() {
    kind=$1; limit=$2; bytes=$3
    W_PEAK=0; W_PAUSED_MS=0; W_SPEED_INVALID=0; W_SPEED_REASON=""
    W_SPEED_WAIT_FAIL=0; W_SPEED_SPAWN_MISSING=0; W_SPEED_STREAM_DIRS=0
    W_SPEED_FILES=0; W_SPEED_AGG_RC=0; W_SPEED_VALUES=""; W_SPEED_AGG_OUT="none"; W_SPEED_AGG_ERR="none"
    [ "$bytes" -gt 0 ] && [ "$limit" -gt 0 ] || { W_SUM_MBPS=0; return 0; }
    [ "$kind" = down ] && start_bloat
    rm -f "$SLOT"/transfer.$kind.*/state "$SLOT"/transfer.$kind.*/finished "$SLOT"/transfer.$kind.*/speed "$SLOT"/transfer.$kind.*/invalid
    rm -f "$SLOT/transfer-errors.$kind.tsv"
    TRANSFER_PIDS=""
    i=1
    while [ "$i" -le "$limit" ]; do
        stream_run "$i" "$kind" "$bytes" &
        TRANSFER_PIDS="$TRANSFER_PIDS $!"
        i=$((i + 1))
    done
    # Fast transfers can finish before the first progress sample.
    W_PEAK=$limit
    tw=0
    while :; do
        unfinished=0; active=0; mbps=0; seen=0
        for dir in "$SLOT"/transfer.$kind.*; do
            [ -d "$dir" ] || continue
            seen=$((seen + 1))
            if [ ! -f "$dir/state" ]; then unfinished=1; active=$((active + 1)); continue; fi
            fin=$(cut -f5 "$dir/state")
            got=$(cut -f2 "$dir/state")
            bps=$(cut -f3 "$dir/state")
            case "$fin" in 1) ;; *) unfinished=1; active=$((active + 1)) ;; esac
            case "$got" in ''|*[!0-9]*) got=0 ;; esac
            case "$bps" in ''|*[!0-9]*) bps=0 ;; esac
            mbps=$(awk -v a="$mbps" -v b="$bps" 'BEGIN {printf "%.2f",a+b*8/1000000}')
        done
        if [ "$seen" -lt "$limit" ]; then
            # a stream whose shell died before creating its directory would otherwise be waited for forever
            if [ "$tw" -le "$TRANSFER_SPAWN_GRACE" ]; then unfinished=1; else
                W_SPEED_SPAWN_MISSING=1; mark_speed_invalid spawn_missing
            fi
        fi
        [ "$active" -gt "$W_PEAK" ] && W_PEAK=$active
        if [ -f "$SLOT/pause" ]; then W_PAUSED_MS=$((W_PAUSED_MS + 1000)); fi
        progress_write "$mbps" "$W_PEAK" "$kind"
        [ "$unfinished" -eq 0 ] && break
        [ -f "$CANCEL" ] && break
        tw=$((tw + 1))
        if [ "$tw" -ge "$TRANSFER_MAX_SEC" ]; then
            log "node=$NODE $kind transfer exceeded ${TRANSFER_MAX_SEC}s, stopping its streams"
            W_SPEED_INVALID=1
            stop_transfers
            break
        fi
        sleep 1
    done
    for pid in $TRANSFER_PIDS; do
        wait "$pid" 2>/dev/null; wait_rc=$?
        if [ "$wait_rc" -ne 0 ]; then W_SPEED_WAIT_FAIL=$((W_SPEED_WAIT_FAIL + 1)); mark_speed_invalid wait_rc; fi
    done
    TRANSFER_PIDS=""
    [ "$kind" = down ] && stop_bloat
    speed_files=0; W_SPEED_STREAM_DIRS=0; W_SPEED_VALUES=""
    for dir in "$SLOT"/transfer.$kind.*; do
        [ -d "$dir" ] || continue
        W_SPEED_STREAM_DIRS=$((W_SPEED_STREAM_DIRS + 1))
        if [ -f "$dir/invalid" ]; then
            stream_reason=$(cat "$dir/reason" 2>/dev/null); [ -n "$stream_reason" ] || stream_reason=stream_invalid
            mark_speed_invalid "$stream_reason"
        fi
        if [ -s "$dir/speed" ]; then
            speed_files=$((speed_files + 1)); sv=$(cat "$dir/speed" 2>/dev/null)
            case "$sv" in ''|*[!0-9]*) mark_speed_invalid speed_file_bad ;; *)
                if [ -n "$W_SPEED_VALUES" ]; then W_SPEED_VALUES="$W_SPEED_VALUES,$sv"; else W_SPEED_VALUES=$sv; fi ;;
            esac
        fi
    done
    W_SPEED_FILES=$speed_files
    [ "$speed_files" -eq "$limit" ] || mark_speed_invalid speed_file_count
    if [ "$W_SPEED_INVALID" -eq 1 ]; then
        W_SUM_MBPS=0
    else
        agg_input="$SLOT/aggregate.$kind.input"; agg_err="$SLOT/aggregate.$kind.err"
        : > "$agg_input"
        for f in "$SLOT"/transfer.$kind.*/speed; do [ -s "$f" ] && cat "$f" >> "$agg_input"; done
        W_SUM_MBPS=$(awk '
            { if ($1 !~ /^[0-9]+$/ || $1 > 1000000000) bad=1; s += $1 }
            END { if (bad || s <= 0 || s > 125000000) exit 1; printf "%.2f",s*8/1000000 }
        ' "$agg_input" 2>"$agg_err"); agg_rc=$?
        W_SPEED_AGG_OUT=${W_SUM_MBPS:-none}
        W_SPEED_AGG_ERR=$(head -n 1 "$agg_err" 2>/dev/null | tr '\t\r\n,' '    ' | cut -c1-120)
        [ -n "$W_SPEED_AGG_ERR" ] || W_SPEED_AGG_ERR=none
        if [ "$agg_rc" -ne 0 ]; then W_SPEED_AGG_RC=$agg_rc; mark_speed_invalid aggregate_failed; W_SUM_MBPS=0; fi
    fi
    [ -n "$W_SUM_MBPS" ] || W_SUM_MBPS=0
    # Persist a compact per-worker diagnostic row before its temporary slot is removed.
    diag_bytes=0; diag_samples=0; diag_partials=0; diag_invalid=0
    for dir in "$SLOT"/transfer."$kind".*; do
        [ -d "$dir" ] || continue
        if [ -s "$dir/summary" ]; then
            IFS="$(printf '\t')" read -r db ds dp di < "$dir/summary"
            case "$db:$ds:$dp:$di" in *[!0-9:]*) db=0; ds=0; dp=0; di=1 ;; esac
            diag_bytes=$((diag_bytes + db)); diag_samples=$((diag_samples + ds)); diag_partials=$((diag_partials + dp)); diag_invalid=$((diag_invalid + di))
        else
            [ -f "$dir/invalid" ] && diag_invalid=$((diag_invalid + 1))
        fi
    done
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$NODE" "$STAGE" "$kind" "$bytes" "$diag_bytes" "$diag_samples" "$diag_partials" "$diag_invalid" \
        "$limit" "$W_SPEED_STREAM_DIRS" "$W_SPEED_FILES" "$W_SPEED_WAIT_FAIL" "$W_SPEED_SPAWN_MISSING" \
        "$W_SPEED_AGG_RC" "${W_SPEED_REASON:-none}" "${W_SPEED_VALUES:-none}" \
        "${W_SPEED_AGG_OUT:-none}" "${W_SPEED_AGG_ERR:-none}" >> "$SLOT/transfer-summary.tsv"
    progress_write 0 "$W_PEAK" transition
}

site_one() {
    out=$(curl -sS -o /dev/null -L --connect-timeout 5 --max-time 9 -w '%{http_code} %{time_total}' \
        -x "socks5h://127.0.0.1:$PORT" "$1" 7>&- 8>&- 9>&- 2>/dev/null)
    code=${out%% *}; tm=${out##* }
    case "$code" in 2??|3??) awk -v t="$tm" 'BEGIN {printf "%.0f",t*1000}' ;; *) printf '%s' -1 ;; esac
}

# Gemini web: a plain HTTP status is not enough. Google answers some exits with a 2xx page that only says the
# country is not supported, or redirects to a regions page. Count it as reachable only when the final URL and
# the first 256 KB of the page show no such marker. The English Accept-Language keeps the markers stable.
site_gemini() {
    gb="$SLOT/gemini.body"; rm -f "$gb"
    out=$(curl -sS -o "$gb" -L --connect-timeout 5 --max-time 9 -H 'Accept-Language: en-US,en;q=0.9' \
        -w '%{http_code} %{time_total} %{url_effective}' -x "socks5h://127.0.0.1:$PORT" "https://gemini.google.com/" \
        7>&- 8>&- 9>&- 2>/dev/null)
    code=${out%% *}; rest=${out#* }; tm=${rest%% *}; eurl=${rest#* }
    why=ok
    case "$code" in 2??|3??) ;; *) why="http_$code" ;; esac
    if [ "$why" = ok ]; then
        case "$eurl" in *available-regions*|*unsupported*|*not-available*|*region-not*) why=redirect ;; esac
    fi
    if [ "$why" = ok ] && [ -s "$gb" ]; then
        head -c 262144 "$gb" 2>/dev/null | grep -Eiq "isn.{1,3}t (currently )?(available|supported) in (your|this) (country|region)|not (currently )?(available|supported) in (your|this) (country|region)|(country|region) (is|isn.{1,3}t) (not )?supported|available regions" && why=region_page
    fi
    rm -f "$gb"
    if [ "$why" != ok ]; then
        printf '%s\t%s\t%s\t%s\n' "$NODE" "$why" "$code" "$eurl" >> "$GEMINI_DIAG" 2>/dev/null
        printf '%s' -1; return 0
    fi
    awk -v t="$tm" 'BEGIN {printf "%.0f",t*1000}'
}

test_sites() {
    SG=-1; SYT=-1; SCG=-1; STG=-1; SIG=-1; SGM=-1
    list=" $(printf '%s' "$SITES" | tr ',' ' ') "
    case "$list" in *" g "*) SG=$(site_one https://www.google.com/generate_204) ;; esac
    case "$list" in *" yt "*) SYT=$(site_one https://www.youtube.com/) ;; esac
    case "$list" in *" cg "*) SCG=$(site_one https://chatgpt.com/) ;; esac
    case "$list" in *" tg "*) STG=$(site_one https://web.telegram.org/) ;; esac
    case "$list" in *" ig "*) SIG=$(site_one https://www.instagram.com/) ;; esac
    case "$list" in *" gm "*) SGM=$(site_gemini) ;; esac
}

test_exit_ip() {
    E_IP=""; E_CC=""
    trace=$(curl -sS --connect-timeout 5 --max-time 10 -x "socks5h://127.0.0.1:$PORT" "$TRACE_URL" 7>&- 8>&- 9>&- 2>/dev/null)
    [ -n "$trace" ] && { E_IP=$(printf '%s\n' "$trace" | sed -n 's/^ip=//p' | head -n 1); E_CC=$(printf '%s\n' "$trace" | sed -n 's/^loc=//p' | head -n 1); }
    printf '%s' "$E_IP" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' || E_IP=$(curl -4 -sS --connect-timeout 5 --max-time 8 -x "socks5h://127.0.0.1:$PORT" https://api.ipify.org 7>&- 8>&- 9>&- 2>/dev/null)
    printf '%s' "$E_IP" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' || E_IP=""
    case "$E_CC" in [A-Z][A-Z]) ;; *) E_CC="" ;; esac
}

add_node_flag() {
    _flag=$1
    case ",$N_FLAGS," in *",$_flag,"*) return 0 ;; esac
    if [ "$N_FLAGS" = none ] || [ -z "$N_FLAGS" ]; then N_FLAGS=$_flag
    else N_FLAGS="$N_FLAGS,$_flag"; fi
}

calc_score() {
    awk -v avg="$1" -v jit="$2" -v down="$3" -v loss="$4" -v acc="$5" -v stage="$6" -v dref="$DREF" '
        BEGIN { lat=1-avg/1200; if(lat<0)lat=0; j=1-jit/250; if(j<0)j=0; lp=1-loss/100; if(lp<0)lp=0; if(stage=="quick")s=100*lp*(0.55*lat+0.45*j); else if(dref>0){sp=down/dref; if(sp>1)sp=1; s=100*lp*(0.40*lat+0.25*j+0.25*sp+0.10*acc)} else {s=100*lp*((0.40/0.75)*lat+(0.25/0.75)*j+(0.10/0.75)*acc)}; printf "%.1f",s }
    '
}

emit_row() {
    ef=$1; shift
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$@" > "$ef"
}

N_REMARKS=$(uci -q get "passwall2.$NODE.remarks" 2>/dev/null)
[ -n "$N_REMARKS" ] || N_REMARKS=$NODE
N_REMARKS=$(printf '%s' "$N_REMARKS" | tr '\t\r\n' '   ')
N_PROTO=$(uci -q get "passwall2.$NODE.protocol" 2>/dev/null)
N_ENG=$(uci -q get "passwall2.$NODE.type" 2>/dev/null | tr 'A-Z' 'a-z')

# Deadline mode: the engine had to kill the previous worker of this slot because the node exceeded its
# wall-clock limit (worker TERM would cancel the whole run, so it kills from outside). This invocation
# only removes that worker's proxy and writes the terminal row, so the run can go on with the next node.
if [ "${PWB_WORKER_MODE:-run}" = deadline ]; then
    FLAG="pwbench_${NODE}_${PWB_RUN_ID}_${SLOT##*/}"; CFG="$FLAG.json"
    cleanup_proxy || exit 20
    quick_metrics
    DOWN=0; UP=0; E_IP=""; E_CC=""; SG=-1; SYT=-1; SCG=-1; STG=-1; SIG=-1; SGM=-1
    P_OK=$Q_OK; P_N=$Q_N; P_LOSS=$Q_LOSS; P_MIN=$Q_MIN; P_AVG=$Q_AVG; P_MAX=$Q_MAX; P_JIT=$Q_JIT; P_COLD=$Q_COLD; P_SER=$Q_SER
    N_STATUS=UNSTABLE
    if [ "$STAGE" = probe ]; then
        N_STATUS=START_FAIL
        P_OK=0; P_N=0; P_LOSS=100; P_MIN=0; P_AVG=0; P_MAX=0; P_JIT=0; P_COLD=0; P_SER="-"
    fi
    N_SCORE=0.0
    N_FLAGS="node,speed"
    W_PEAK=0; W_PAUSED_MS=0
    W_FINISHED=$(date +%s)
    W_STARTED=$(cat "$SLOT/started_at" 2>/dev/null)
    case "$W_STARTED" in ''|*[!0-9]*) W_STARTED=$W_FINISHED ;; esac
    ROW_STAGE=$STAGE
    [ "$STAGE" = probe ] && ROW_STAGE=quick
    emit_row "$ROW.tmp" "$NODE" "$N_REMARKS" "$N_PROTO" "$N_ENG" "$ROW_STAGE" "$N_STATUS" "$N_SCORE" \
        "$P_OK" "$P_N" "$P_LOSS" "$P_MIN" "$P_AVG" "$P_MAX" "$P_JIT" "$P_COLD" "$DOWN" "$UP" \
        "$E_IP" "$E_CC" "$SG" "$SYT" "$SCG" "$STG" "$SIG" "$P_SER" "$BLOAT_AVG" "$BLOAT_DELTA" \
        "$REQUESTED" "$W_PEAK" "$W_PAUSED_MS" "$W_STARTED" "$W_FINISHED" "$(((W_FINISHED - W_STARTED) * 1000))" "$N_FLAGS" "$SGM"
    mv "$ROW.tmp" "$ROW"
    status_write done
    printf '%s\n' "$W_FINISHED" > "$DONE"
    exit 0
fi

quick_metrics
W_STARTED=$(date +%s)
status_write starting
progress_write 0 0 probe
log "worker start node=$NODE stage=$STAGE port=$PORT streams=$LIMIT"

started=0
attempt=1
while [ "$attempt" -le 2 ]; do
    start_proxy; src=$?
    [ "$src" -eq 0 ] && { started=1; break; }
    [ "$src" -eq 3 ] && break
    cleanup_proxy || exit 20
    CFG=""; FLAG=""
    [ "$attempt" -eq 1 ] && sleep 1
    attempt=$((attempt + 1))
done

DOWN=0; UP=0; E_IP=""; E_CC=""; SG=-1; SYT=-1; SCG=-1; STG=-1; SIG=-1; SGM=-1
P_N=0; P_OK=0; P_LOSS=100; P_MIN=0; P_AVG=0; P_MAX=0; P_JIT=0; P_COLD=0; P_SER="-"
N_STATUS=START_FAIL
N_SCORE=0.0
N_FLAGS="node"
if [ "$started" -eq 1 ]; then
    status_write running
    if [ "$STAGE" = probe ] || [ "$STAGE" = full ]; then
        probe_node
        if [ "$P_OK" -eq 0 ] && [ ! -f "$CANCEL" ]; then sleep 1; PROBE_ATTEMPT=2; probe_node; fi
        if [ "$P_OK" -eq 0 ]; then N_STATUS=DEAD
        elif [ "$P_OK" -lt 3 ]; then N_STATUS=UNSTABLE
        else N_STATUS=OK; fi
    elif [ "$STAGE" = mid ]; then
        P_N=$Q_N; P_OK=$Q_OK; P_LOSS=$Q_LOSS; P_MIN=$Q_MIN; P_AVG=$Q_AVG; P_MAX=$Q_MAX; P_JIT=$Q_JIT; P_COLD=$Q_COLD; P_SER=$Q_SER
        N_STATUS=$Q_STATUS
    else
        N_STATUS=OK
    fi
    N_SPEED_INVALID=0
    if [ "$STAGE" = mid ] || [ "$STAGE" = full ] || [ "$STAGE" = wan ]; then
        [ "$N_STATUS" = DEAD ] || run_transfer down "$LIMIT" "$DOWN_BYTES"
        [ "$N_STATUS" != DEAD ] && { DOWN=$W_SUM_MBPS; [ "$W_SPEED_INVALID" -eq 1 ] && N_SPEED_INVALID=1; }
    fi
    if [ "$STAGE" = full ] && [ "$N_STATUS" != DEAD ] && [ "$UP_BYTES" -gt 0 ]; then
        run_transfer up "$LIMIT" "$UP_BYTES"; UP=$W_SUM_MBPS
        [ "$W_SPEED_INVALID" -eq 1 ] && N_SPEED_INVALID=1
    fi
    if [ "$STAGE" = full ] && [ "$N_STATUS" != DEAD ]; then test_sites; test_exit_ip; fi
    if [ "$STAGE" = wan ]; then printf '%s\n' "$DOWN" > "$SLOT/speed_mbps"; fi
    case "$N_STATUS" in OK) N_FLAGS=none ;; DEAD|UNSTABLE) N_FLAGS=node ;; esac
    [ "$N_SPEED_INVALID" -eq 1 ] && add_node_flag speed
    [ "$W_PAUSED_MS" -gt 0 ] && add_node_flag wan
    if [ "$STAGE" != wan ]; then
        s_ok=0
        for sv in "$SG" "$SYT" "$SCG" "$STG" "$SIG" "$SGM"; do [ "$sv" -gt 0 ] && s_ok=$((s_ok + 1)); done
        site_count=$(printf '%s\n' "$SITES" | awk -F, '{for(i=1;i<=NF;i++)if($i~/^(g|yt|cg|tg|ig|gm)$/)n++; print n+0}')
        acc=$(awk -v a="$s_ok" -v n="$site_count" 'BEGIN {printf "%.2f",n?a/n:0}')
        SCORE_STAGE=$STAGE
        [ "$STAGE" = probe ] && SCORE_STAGE=quick
        N_SCORE=$(calc_score "$P_AVG" "$P_JIT" "$DOWN" "$P_LOSS" "$acc" "$SCORE_STAGE")
        [ "$N_STATUS" = DEAD ] && N_SCORE=0.0
        [ "$N_STATUS" = UNSTABLE ] && N_SCORE=$(awk -v s="$N_SCORE" 'BEGIN {printf "%.1f",s/2}')
    fi
else
    N_FLAGS=node
fi
W_FINISHED=$(date +%s)
if [ "$STAGE" != wan ]; then
    ROW_STAGE=$STAGE
    [ "$STAGE" = probe ] && ROW_STAGE=quick
    emit_row "$ROW.tmp" "$NODE" "$N_REMARKS" "$N_PROTO" "$N_ENG" "$ROW_STAGE" "$N_STATUS" "$N_SCORE" \
        "$P_OK" "$P_N" "$P_LOSS" "$P_MIN" "$P_AVG" "$P_MAX" "$P_JIT" "$P_COLD" "$DOWN" "$UP" \
        "$E_IP" "$E_CC" "$SG" "$SYT" "$SCG" "$STG" "$SIG" "$P_SER" "$BLOAT_AVG" "$BLOAT_DELTA" \
        "$REQUESTED" "$W_PEAK" "$W_PAUSED_MS" "$W_STARTED" "$W_FINISHED" "$(((W_FINISHED - W_STARTED) * 1000))" "$N_FLAGS" "$SGM"
fi
status_write cleaning
cleanup_proxy || exit 20
[ "$STAGE" = wan ] || mv "$ROW.tmp" "$ROW"
status_write done
printf '%s\n' "$W_FINISHED" > "$DONE"
exit 0
