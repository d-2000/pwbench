#!/bin/sh
pwb_sum() { ( cksum 2>/dev/null || md5sum 2>/dev/null || sha256sum 2>/dev/null ) | awk 'NR==1{if($1~/^[0-9]+$/&&$2~/^[0-9]+$/)print $1":"$2;else print $1;exit}'; } # BusyBox on some OpenWrt builds has no cksum applet
# pwbench optional daily scheduler; called once per minute by root crond.
PATH=${PWB_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}
umask 077

BASE=${PWB_BASE:-/etc/pwbench}
CONFIG="$BASE/config"
RUN=${PWB_RUN:-/tmp/pwbench}
RUNNER="$BASE/runner.sh"
LAST="$BASE/schedule.last"
HISTORY="$BASE/schedule-history.log"
STATE="$RUN/state"
SCHEDULE_LOG="$RUN/schedule.log"

log_event() {
    _now=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
    validate_managed "$HISTORY"
    if ! path_present "$HISTORY"; then
        (umask 077; set -C; : > "$HISTORY") 2>/dev/null || [ -f "$HISTORY" ] || return 1
    fi
    [ ! -L "$HISTORY" ] && [ -f "$HISTORY" ] && [ "$(file_uid "$HISTORY")" = 0 ] || return 1
    chmod 600 "$HISTORY" || return 1
    printf '%s status=%s reason=%s details=%s\n' "${_now:-unknown-time}" "$1" "$2" "${3:-}" >> "$HISTORY" || return 1
    _size=$(wc -c < "$HISTORY" 2>/dev/null | tr -d ' ')
    case "$_size" in ''|*[!0-9]*) _size=0 ;; esac
    if [ "$_size" -gt 65536 ]; then
        _history_tmp=$(mktemp "$BASE/.schedule-history.XXXXXX") || return 1
        if tail -n 200 "$HISTORY" > "$_history_tmp" && chmod 600 "$_history_tmp" &&
            mv -f "$_history_tmp" "$HISTORY"; then
            :
        else
            rm -f "$_history_tmp"
            return 1
        fi
    fi
    return 0
}

getv() { sed -n "s/^$1=//p" "$CONFIG" | head -n 1; }
count_valid_nodes() {
    uci show passwall2 2>/dev/null |
        sed -n 's/^passwall2\.\([^.=]*\)\.protocol=.*/\1/p' |
        while IFS= read -r id; do
            [ -n "$id" ] || continue
            [ "$id" = examplenode ] && continue
            proto=$(uci -q get "passwall2.$id.protocol" 2>/dev/null)
            eng=$(uci -q get "passwall2.$id.type" 2>/dev/null | tr 'A-Z' 'a-z')
            case "$proto" in ''|_shunt|_balancing|_iface|_urltest) continue ;; esac
            case "$eng" in xray|sing-box) printf '%s\n' "$id" ;; esac
        done | wc -l | tr -d ' '
}
normalize_int() {
    _value=$1
    _min=$2
    _max=$3
    _default=$4
    case "$_value" in ''|*[!0-9]*) _value=$_default ;; esac
    while [ "${_value#0}" != "$_value" ] && [ "${#_value}" -gt 1 ]; do _value=${_value#0}; done
    case "$_value" in
        *[!0-9]*) _value=$_default ;;
    esac
    [ "${#_value}" -le 9 ] || _value=$_max
    [ "$_value" -ge "$_min" ] || _value=$_default
    [ "$_value" -gt "$_max" ] && _value=$_max
    printf '%s\n' "$_value"
}
validate_node_streams() {
    [ -n "$1" ] || return 0
    printf '%s\n' "$1" | awk -F, '
        {
            if (NF == 0 || $0 ~ /[[:space:]]/) exit 1
            for (i = 1; i <= NF; i++) {
                n = split($i, a, "=")
                if (n != 2 || a[1] !~ /^[A-Za-z0-9_-]+$/ || a[2] !~ /^[0-9]+$/) exit 1
                if (a[2] + 0 < 1 || a[2] + 0 > 8 || seen[a[1]]++) exit 1
            }
        }'
}

# --- pwbench file helpers (stat-free) ---
# `stat` is not part of the default OpenWrt busybox; use it when present, else fall back to ls/date.
file_uid() {
    _u=$(stat -c '%u' "$1" 2>/dev/null) && [ -n "$_u" ] && { printf '%s\n' "$_u"; return 0; }
    ls -ldn "$1" 2>/dev/null | awk '{ print $3; exit }'
}
file_mode() {
    _m=$(stat -c '%a' "$1" 2>/dev/null) && [ -n "$_m" ] && { printf '%s\n' "$_m"; return 0; }
    ls -ld "$1" 2>/dev/null | awk '
        {
            s = $1; out = ""
            for (g = 0; g < 3; g++) {
                d = 0
                if (substr(s, 2 + g * 3, 1) == "r") d += 4
                if (substr(s, 3 + g * 3, 1) == "w") d += 2
                c = substr(s, 4 + g * 3, 1)
                if (c == "x" || c == "s" || c == "t") d += 1
                out = out d
            }
            sp = 0
            if (substr(s, 4, 1) == "s" || substr(s, 4, 1) == "S") sp += 4
            if (substr(s, 7, 1) == "s" || substr(s, 7, 1) == "S") sp += 2
            if (substr(s, 10, 1) == "t" || substr(s, 10, 1) == "T") sp += 1
            if (sp > 0) out = sp out
            print out + 0; exit
        }'
}
# --- end pwbench file helpers ---

for cmd in id awk sed head grep tail wc tr cut date sleep mkdir chmod mv rm mktemp ls cat; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: Missing command: $cmd" >&2; exit 1; }
done
case "$RUN" in ''|/) echo "ERROR: Refusing an empty runtime path" >&2; exit 1 ;; esac
while [ "$RUN" != / ] && [ "${RUN%/}" != "$RUN" ]; do RUN=${RUN%/}; done

path_present() { [ -e "$1" ] || [ -L "$1" ]; }
validate_managed() {
    [ ! -L "$1" ] || { echo "ERROR: refusing symlink: $1" >&2; return 1; }
    if path_present "$1"; then
        [ -f "$1" ] || { echo "ERROR: not a regular file: $1" >&2; return 1; }
        [ "$(file_uid "$1")" = 0 ] || { echo "ERROR: file is not root-owned: $1" >&2; return 1; }
    fi
    return 0
}
ensure_runtime() {
    [ ! -L "$RUN" ] || { echo "ERROR: Refusing symlink runtime directory: $RUN" >&2; return 1; }
    if path_present "$RUN"; then
        [ -d "$RUN" ] || { echo "ERROR: Runtime path is not a directory: $RUN" >&2; return 1; }
    else
        mkdir -p "$RUN" || { echo "ERROR: Cannot create runtime directory: $RUN" >&2; return 1; }
    fi
    [ ! -L "$RUN" ] && [ -d "$RUN" ] || { echo "ERROR: Runtime directory changed while securing it" >&2; return 1; }
    [ "$(file_uid "$RUN")" = 0 ] || { echo "ERROR: Runtime directory is not root-owned: $RUN" >&2; return 1; }
    chmod 700 "$RUN" || { echo "ERROR: Cannot secure runtime directory: $RUN" >&2; return 1; }
    [ "$(file_mode "$RUN")" = 700 ] || { echo "ERROR: Runtime directory mode is not 0700: $RUN" >&2; return 1; }
    return 0
}
prepare_schedule_log() {
    validate_managed "$SCHEDULE_LOG" || return 1
    if ! path_present "$SCHEDULE_LOG"; then
        (umask 077; set -C; : > "$SCHEDULE_LOG") 2>/dev/null || [ -f "$SCHEDULE_LOG" ] || return 1
    fi
    [ ! -L "$SCHEDULE_LOG" ] && [ -f "$SCHEDULE_LOG" ] && [ "$(file_uid "$SCHEDULE_LOG")" = 0 ] || return 1
    chmod 600 "$SCHEDULE_LOG" || return 1
    : > "$SCHEDULE_LOG"
}
write_last() {
    validate_managed "$LAST" || return 1
    _last_tmp=$(mktemp "$BASE/.schedule.last.XXXXXX") || return 1
    printf '%s\n' "$TODAY" > "$_last_tmp" && chmod 600 "$_last_tmp" && mv -f "$_last_tmp" "$LAST" || {
        rm -f "$_last_tmp"
        return 1
    }
}

[ -f "$CONFIG" ] || exit 0
[ "$(getv schedule_enabled)" = "1" ] || exit 0

SCHEDULE=$(getv schedule_time)
case "$SCHEDULE" in
    [0-2][0-9]:[0-5][0-9]) ;;
    *) exit 0 ;;
esac
# Strip leading zeros before any arithmetic: BusyBox ash (and dash) treat "08"
# and "09" as invalid octal numbers, which would silently disable schedules at
# minutes 08/09 and make the retry window crash.
SH=$(normalize_int "$(printf '%s' "$SCHEDULE" | cut -d: -f1)" 0 99 99)
SM=$(normalize_int "$(printf '%s' "$SCHEDULE" | cut -d: -f2)" 0 99 99)
[ "$SH" -lt 24 ] && [ "$SM" -lt 60 ] || exit 0

NOW=$(date +%H:%M)
NH=$(normalize_int "$(printf '%s' "$NOW" | cut -d: -f1)" 0 99 0)
NM=$(normalize_int "$(printf '%s' "$NOW" | cut -d: -f2)" 0 99 0)
CUR_MIN=$((NH * 60 + NM))
TARGET_MIN=$((SH * 60 + SM))
DELTA=$((CUR_MIN - TARGET_MIN))
# Retry for up to ten minutes if the router is temporarily busy.
[ "$DELTA" -ge 0 ] && [ "$DELTA" -le 10 ] || exit 0

TODAY=$(date +%Y%m%d)
validate_managed "$LAST" || exit 1
[ "$(cat "$LAST" 2>/dev/null)" = "$TODAY" ] && exit 0
[ "$(id -u)" = 0 ] || { echo "ERROR: Run as root" >&2; exit 1; }

MODE=$(getv mode)
case "$MODE" in quick|normal|full|custom) ;; *) MODE=normal ;; esac
ENGINE_MODE="$MODE"
UP_MB=$(normalize_int "$(getv up_mb)" 0 10 2)
if [ "$MODE" = custom ]; then
    if [ "$UP_MB" -gt 0 ]; then ENGINE_MODE=full; else ENGINE_MODE=normal; fi
fi
if [ "$MODE" = quick ] || [ "$MODE" = normal ]; then UP_MB=0; fi

TOP_VALUE=$(getv full_top); [ -n "$TOP_VALUE" ] || TOP_VALUE=$(getv top)
TOP=$(normalize_int "$TOP_VALUE" 1 100000 25)
MID_TOP=$(normalize_int "$(getv mid_top)" 1 100000 50)
MID_STREAMS=$(normalize_int "$(getv mid_streams)" 1 4 4)
MID_MB=$(normalize_int "$(getv mid_mb)" 1 4 2)
SAMPLES=$(normalize_int "$(getv samples)" 3 20 6)
STREAMS=$(normalize_int "$(getv streams)" 1 8 4)
DL_MB=$(normalize_int "$(getv dl_mb)" 1 20 8)
DREF=$(normalize_int "$(getv dref)" 10 1000 100)
PARALLEL_MODE=$(getv parallel_mode); [ "$PARALLEL_MODE" = manual ] || PARALLEL_MODE=auto
PARALLEL_NODES=$(normalize_int "$(getv parallel_nodes)" 1 4 2)
MAX_TOTAL_STREAMS=$(normalize_int "$(getv max_total_streams)" 4 16 8)
WAN_AWARE=$(getv wan_aware); [ -n "$WAN_AWARE" ] || WAN_AWARE=1; [ "$WAN_AWARE" = 1 ] || WAN_AWARE=0
BASELINE=$(getv baseline); [ "$BASELINE" = 1 ] || BASELINE=0
# WAN-aware scheduled runs must have a direct Baseline; never substitute target speed.
[ "$WAN_AWARE" = 1 ] && BASELINE=1
WAN_TARGET=$(normalize_int "$(getv wan_target_mbps)" 50 1000 225)
WAN_HEADROOM=$(normalize_int "$(getv wan_headroom_pct)" 10 40 20)
WAN_DIRECTION=$(getv wan_direction); case "$WAN_DIRECTION" in both|download|upload) ;; *) WAN_DIRECTION=both ;; esac
WAN_DOWN_LIMIT=$(normalize_int "$(getv wan_down_limit_mbps)" 0 1000 0)
WAN_UP_LIMIT=$(normalize_int "$(getv wan_up_limit_mbps)" 0 1000 0)
NODE_STREAMS=$(getv node_streams)
SITES=$(getv sites); [ -n "$SITES" ] || SITES=g,yt,cg,tg,ig
BLOAT=$(getv bufferbloat); [ "$BLOAT" = 1 ] || BLOAT=0

if [ "$(getv schedule_warning_ack)" != 1 ]; then
    log_event rejected warning_not_acknowledged "mode=$MODE" || true
    exit 0
fi
if ! validate_node_streams "$NODE_STREAMS"; then
    log_event rejected invalid_node_streams "map=$NODE_STREAMS" || true
    exit 1
fi

NODE_COUNT=$(count_valid_nodes)
case "$NODE_COUNT" in ''|*[!0-9]*) NODE_COUNT=0 ;; esac
if [ "$MODE" != quick ]; then
    MID_COUNT=$MID_TOP
    [ "$MID_COUNT" -le "$NODE_COUNT" ] || MID_COUNT=$NODE_COUNT
    FULL_COUNT=$TOP
    [ "$FULL_COUNT" -le "$MID_COUNT" ] || FULL_COUNT=$MID_COUNT
    ESTIMATE=$((MID_COUNT * MID_STREAMS * MID_MB + FULL_COUNT * STREAMS * (DL_MB + UP_MB)))
else
    ESTIMATE=0
fi
wan_conf_val() { sed -n "s/^$1=//p" "$BASE/wan.conf" 2>/dev/null | head -n 1; }
wan_baseline_mb() {
  _p=$(wan_conf_val provider); case "$_p" in cloudflare|hetzner|ovh|cachefly|librespeed|custom) ;; *) _p=cloudflare ;; esac
  _s=$(wan_conf_val streams); case "$_s" in 1|2|3|4) ;; *) _s=4 ;; esac
  _m=$(wan_conf_val max_mb_per_stream); case "$_m" in ''|*[!0-9]*) _m=99 ;; esac; [ "$_m" -ge 10 ] || _m=99; [ "$_m" -gt 200 ] && _m=200
  _r=0 # automatic Baseline retry is disabled by design
  _dirs=2; case "$_p" in hetzner|ovh|cachefly) _dirs=1 ;; esac
  # custom without URLs contributes nothing
  if [ "$_p" = custom ] || [ "$_p" = librespeed ]; then
    if [ "$_p" = custom ]; then _du=$(wan_conf_val custom_down_url); _uu=$(wan_conf_val custom_up_url)
    else _du=$(wan_conf_val librespeed_down_url); _uu=$(wan_conf_val librespeed_up_url); fi
    _dirs=0; case "$_du" in http://*|https://*) _dirs=$((_dirs+1)) ;; esac
    case "$_uu" in http://*|https://*) _dirs=$((_dirs+1)) ;; esac
  fi
  echo $((_s * _m * _dirs * (_r + 1)))
}
wan_sig_fragment() {
  _p=$(wan_conf_val provider); case "$_p" in cloudflare|hetzner|ovh|cachefly|librespeed|custom) ;; *) _p=cloudflare ;; esac
  _d=$(wan_conf_val duration_s); case "$_d" in ''|*[!0-9]*) _d=10 ;; esac
  _s=$(wan_conf_val streams); case "$_s" in 1|2|3|4) ;; *) _s=4 ;; esac
  _m=$(wan_conf_val max_mb_per_stream); case "$_m" in ''|*[!0-9]*) _m=99 ;; esac
  _r=0 # automatic Baseline retry is disabled by design
  _pc=$(wan_conf_val ping_count); case "$_pc" in ''|*[!0-9]*) _pc=5 ;; esac
  _mt=$(wan_conf_val max_total_s); case "$_mt" in ''|*[!0-9]*) _mt=30 ;; esac
  _c1=$(wan_conf_val custom_down_url); _c2=$(wan_conf_val custom_up_url); _c3=$(wan_conf_val custom_ping_url)
  _c4=$(wan_conf_val librespeed_down_url); _c5=$(wan_conf_val librespeed_up_url); _c6=$(wan_conf_val librespeed_ping_url)
  _urls=$( { printf '%s\n' "$_c1" "$_c2" "$_c3" "$_c4" "$_c5"; printf '%s' "$_c6"; } | pwb_sum); _urls=${_urls:-0:0}
  printf 'wan=%s,%s,%s,%s,%s,%s,%s,endpoints=%s' "$_p" "$_d" "$_s" "$_m" "$_r" "$_pc" "$_mt" "$_urls"
}
# The optional WAN baseline adds a time-limited transfer; estimate comes from real wan.conf.
BASELINE_MB=$(wan_baseline_mb)
if [ "$BASELINE" = 1 ] && [ "$MODE" != quick ]; then ESTIMATE=$((ESTIMATE + BASELINE_MB)); fi
# WAN-aware observer sample is tiny (sysfs counters).
if [ "$WAN_AWARE" = 1 ]; then ESTIMATE=$((ESTIMATE + 1)); fi
# Bind consent to the exact estimate inputs and current eligible node count.
# This canonical string is intentionally shared with the LuCI controller.
WAN_SIG=$(wan_sig_fragment)
ACK_SIGNATURE="v2|mode=$MODE|top=$TOP|mid_top=$MID_TOP|mid_streams=$MID_STREAMS|mid_mb=$MID_MB|streams=$STREAMS|dl_mb=$DL_MB|up_mb=$UP_MB|samples=$SAMPLES|dref=$DREF|sites=$SITES|wan_aware=$WAN_AWARE|${WAN_SIG}|bufferbloat=$BLOAT|node_streams=$NODE_STREAMS|nodes=$NODE_COUNT"
# Appended only when enabled, so acknowledgments made while it was off stay valid.
[ "$BASELINE" != 1 ] || ACK_SIGNATURE="$ACK_SIGNATURE|baseline=1"
SAVED_ACK_SIGNATURE=$(getv schedule_warning_ack_signature)
if [ -z "$SAVED_ACK_SIGNATURE" ] || [ "$SAVED_ACK_SIGNATURE" != "$ACK_SIGNATURE" ]; then
    log_event rejected warning_ack_stale "estimate_mb=$ESTIMATE nodes=$NODE_COUNT" || true
    exit 0
fi

ensure_runtime || { log_event error run_directory_unavailable "path=$RUN" || true; exit 1; }
prepare_schedule_log || { log_event error schedule_log_unavailable "path=$SCHEDULE_LOG" || true; exit 1; }
RUN_ID=$(date +%Y%m%d_%H%M%S)
case "$RUN_ID" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]) ;;
    *) log_event error invalid_run_id "run=$RUN_ID" || true; exit 1 ;;
esac

STATE_BEFORE=""
if [ -f "$STATE" ] && [ ! -L "$STATE" ]; then
    STATE_BEFORE=$(cat "$STATE" 2>/dev/null)
elif [ -L "$STATE" ]; then
    log_event error unsafe_state "path=$STATE" || true
    exit 1
fi

log_event warning acknowledged "run=$RUN_ID mode=$MODE estimate_mb=$ESTIMATE baseline_mb=$BASELINE_MB wan_aware=$WAN_AWARE $WAN_SIG" || exit 1
if [ "$WAN_AWARE" = 1 ] && [ "$MODE" != quick ]; then
    [ -x "$BASE/wan-baseline.sh" ] || { log_event skipped wan_baseline_runner_missing "run=$RUN_ID" || true; exit 0; }
    PWB_SCHEDULED=1 PWB_WAN_FORCE=0 "$BASE/wan-baseline.sh" >/dev/null 2>&1 || true
    _bs=$(sed -n 's/^state=//p' "$BASE/wan-baseline-report" 2>/dev/null | head -n1)
    _bd=$(sed -n 's/^down_mbps=//p' "$BASE/wan-baseline-report" 2>/dev/null | head -n1)
    _bu=$(sed -n 's/^up_mbps=//p' "$BASE/wan-baseline-report" 2>/dev/null | head -n1)
    _need_down=0; _need_up=0; [ "$WAN_DIRECTION" = upload ] || _need_down=1; [ "$WAN_DIRECTION" = download ] || _need_up=1
    _ok=1
    [ "$_bs" = complete ] || _ok=0
    if [ "$_need_down" = 1 ]; then awk -v x="$_bd" 'BEGIN{exit !(x+0>=10)}' || _ok=0; fi
    if [ "$_need_up" = 1 ]; then awk -v x="$_bu" 'BEGIN{exit !(x+0>=10)}' || _ok=0; fi
    if [ "$_ok" != 1 ]; then
        _why=$(sed -n 's/^reason=//p' "$BASE/wan-baseline-report" 2>/dev/null | head -n1)
        log_event skipped wan_baseline_unavailable "run=$RUN_ID state=${_bs:-missing} reason=${_why:-required_capacity_direction_missing}" || true
        exit 0
    fi
fi
set -- "$RUNNER" start --run "$RUN_ID" --mode "$ENGINE_MODE" --top "$TOP" \
    --parallel "$PARALLEL_NODES" --parallel-mode "$PARALLEL_MODE" --max-total-streams "$MAX_TOTAL_STREAMS" \
    --wan-aware "$WAN_AWARE" --baseline "$BASELINE" --wan-target "$WAN_TARGET" --wan-headroom "$WAN_HEADROOM" \
    --wan-direction "$WAN_DIRECTION" --wan-down-limit "$WAN_DOWN_LIMIT" --wan-up-limit "$WAN_UP_LIMIT" \
    --mid-top "$MID_TOP" --mid-streams "$MID_STREAMS" --mid-mb "$MID_MB" \
    --samples "$SAMPLES" --streams "$STREAMS" --dl "$((DL_MB * 1000000))" \
    --up "$((UP_MB * 1000000))" --dref "$DREF" --bufferbloat "$BLOAT" --sites "$SITES"
[ -z "$NODE_STREAMS" ] || set -- "$@" --node-streams "$NODE_STREAMS"
PWB_SCHEDULED=1 "$@" > "$SCHEDULE_LOG" 2>&1
RUN_RC=$?
if [ "$RUN_RC" -ne 0 ]; then
    DETAIL=$(tr '\n' ' ' < "$SCHEDULE_LOG" 2>/dev/null | cut -c1-240)
    log_event rejected runner_rejected "rc=$RUN_RC $DETAIL" || true
    exit 1
fi

# Wait for this run's newly published state; an old state file is not a handshake.
i=0
while [ "$i" -lt 6 ]; do
    if [ -f "$STATE" ] && [ ! -L "$STATE" ] && grep -Fqx "run=$RUN_ID" "$STATE" 2>/dev/null; then
        STATE_AFTER=$(cat "$STATE" 2>/dev/null)
        OWNER=$(sed -n 's/^owner_pid=//p' "$STATE" 2>/dev/null | head -n 1)
        ENGINE_PID=$(cat "$RUN/engine.pid" 2>/dev/null)
        HANDSHAKE=1
        [ "$STATE_AFTER" = "$STATE_BEFORE" ] && HANDSHAKE=0
        if [ -n "$OWNER" ]; then
            [ "$OWNER" = "$ENGINE_PID" ] || HANDSHAKE=0
        fi
        if [ "$HANDSHAKE" = 1 ]; then
            STATUS=$(sed -n 's/^status=//p' "$STATE" 2>/dev/null | head -n 1)
            case "$STATUS" in
                error)
                    DETAIL=$(sed -n 's/^message=//p' "$STATE" | head -n 1)
                    log_event rejected engine_error "run=$RUN_ID reason=${DETAIL:-unknown}" || true
                    exit 1
                    ;;
                cancelled|'')
                    log_event rejected engine_error "run=$RUN_ID reason=invalid_state_status" || true
                    exit 1
                    ;;
            esac
            write_last || { log_event error last_write_failed "run=$RUN_ID" || true; exit 1; }
            log_event started accepted "run=$RUN_ID mode=$MODE nodes_estimate=$ESTIMATE" || true
            exit 0
        fi
    fi
    sleep 1
    i=$((i + 1))
done
log_event error state_timeout "run=$RUN_ID no_matching_state_after=6s" || true
exit 1
