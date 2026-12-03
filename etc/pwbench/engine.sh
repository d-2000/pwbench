#!/bin/sh
# pwbench 2.1 coordinated node scheduler, WAN controller and resource reporter.
PATH=${PWB_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}
umask 022

BASE=${PWB_BASE:-/etc/pwbench}
RUN=${PWB_RUN:-/tmp/pwbench}
TMP=${PWB_TMP:-/tmp/etc/passwall2}
APPSH=${PWB_APPSH:-/usr/share/passwall2/app.sh}
LOCK=${PWB_LOCK:-/var/lock/passwall2_socks_auto_switch_test.lock}
LIFECYCLE_LOCK=${PWB_LIFECYCLE_LOCK:-/var/lock/pwbench.lock}
PROBE_URL=${PWB_PROBE_URL:-https://www.gstatic.com/generate_204}
TRACE_URL=${PWB_TRACE_URL:-https://www.cloudflare.com/cdn-cgi/trace}
WAN_PROBE_URL=${PWB_WAN_PROBE_URL:-https://speed.cloudflare.com/__down?bytes=1000000}
WAN_PROBE_IP=${PWB_WAN_PROBE_IP:-1.1.1.1}
PROC=${PWB_PROC_ROOT:-/proc}
SYSFS=${PWB_SYSFS_ROOT:-/sys}
OUT="$BASE/results"
. "$BASE/wan.sh" || { echo "ERROR: wan library missing" >&2; exit 2; }
. "$BASE/transfer-metrics.sh" || { echo "ERROR: transfer metrics helper missing" >&2; exit 2; }

file_uid() {
    _u=$(stat -c '%u' "$1" 2>/dev/null) && [ -n "$_u" ] && { printf '%s\n' "$_u"; return 0; }
    ls -ldn "$1" 2>/dev/null | awk '{ print $3; exit }'
}
file_mode() {
    _m=$(stat -c '%a' "$1" 2>/dev/null) && [ -n "$_m" ] && { printf '%s\n' "$_m"; return 0; }
    ls -ld "$1" 2>/dev/null | awk '{
        s=$1; out=""
        for(g=0;g<3;g++){
            d=0
            if(substr(s,2+g*3,1)=="r")d+=4
            if(substr(s,3+g*3,1)=="w")d+=2
            c=substr(s,4+g*3,1)
            if(c=="x"||c=="s"||c=="t")d+=1
            out=out d
        }
        sp=0
        if(substr(s,4,1)=="s"||substr(s,4,1)=="S")sp+=4
        if(substr(s,7,1)=="s"||substr(s,7,1)=="S")sp+=2
        if(substr(s,10,1)=="t"||substr(s,10,1)=="T")sp+=1
        if(sp>0)out=sp out
        print out+0; exit
    }'
}
file_mtime() {
    _t=$(stat -c '%Y' "$1" 2>/dev/null) && [ -n "$_t" ] && { printf '%s\n' "$_t"; return 0; }
    date -r "$1" +%s 2>/dev/null
}
path_present() { [ -e "$1" ] || [ -L "$1" ]; }
die() { echo "ERROR: $*" >&2; exit "${2:-2}"; }

config_value() {
    [ -f "$BASE/config" ] || return 0
    sed -n "s/^$1=//p" "$BASE/config" | head -n 1
}

secure_runtime() {
    [ "$RUN" != / ] || die "PWB_RUN must not be /" 3
    if path_present "$RUN"; then
        [ -d "$RUN" ] && [ ! -L "$RUN" ] || die "runtime is not a real directory: $RUN" 3
        [ "$(file_uid "$RUN")" = 0 ] || die "runtime is not root-owned: $RUN" 3
        chmod 700 "$RUN" || die "cannot secure runtime: $RUN" 3
    else
        (umask 077; mkdir -p "$RUN") || die "cannot create runtime: $RUN" 3
    fi
    [ "$(file_uid "$RUN")" = 0 ] && [ "$(file_mode "$RUN")" = 700 ] || die "unsafe runtime permissions: $RUN uid=$(file_uid "$RUN") mode=$(file_mode "$RUN")" 3
    for sub in tmp cache; do
        if path_present "$RUN/$sub"; then
            [ -d "$RUN/$sub" ] && [ ! -L "$RUN/$sub" ] || die "unsafe runtime subdirectory: $RUN/$sub" 3
            [ "$(file_uid "$RUN/$sub")" = 0 ] || die "runtime subdirectory is not root-owned" 3
        else
            mkdir "$RUN/$sub" || die "cannot create runtime subdirectory" 3
        fi
        chmod 700 "$RUN/$sub" || die "cannot secure runtime subdirectory" 3
    done
}

secure_lock() {
    _lf=$1; _fd=$2
    _dir=${_lf%/*}; [ "$_dir" != "$_lf" ] || _dir=.
    mkdir -p "$_dir" || die "cannot create lock directory" 4
    if path_present "$_lf"; then
        [ -f "$_lf" ] && [ ! -L "$_lf" ] && [ "$(file_uid "$_lf")" = 0 ] || die "unsafe lifecycle lock: $_lf" 4
    else
        (umask 077; set -C; : > "$_lf") 2>/dev/null || [ -f "$_lf" ] || die "cannot create lifecycle lock" 4
    fi
    chmod 600 "$_lf" || die "cannot secure lifecycle lock" 4
    case "$_fd" in 7) exec 7>>"$_lf" ;; 8) exec 8>>"$_lf" ;; *) die "invalid lock descriptor" 4 ;; esac
    flock -n "$_fd" || die "benchmark lifecycle lock is busy" 4
}

[ "$(id -u)" = 0 ] || die "Run as root"
secure_runtime
if [ "${PWB_LIFECYCLE_HELD:-0}" = 1 ]; then
    # OpenWrt commonly exposes /var/lock through a symlink (for example
    # /var/lock -> /tmp/lock). Compare canonical paths, not their aliases.
    held=$(readlink -f "/proc/$$/fd/7" 2>/dev/null)
    expected=$(readlink -f "$LIFECYCLE_LOCK" 2>/dev/null)
    [ -n "$held" ] && [ -n "$expected" ] && [ "$held" = "$expected" ] ||
        die "inherited FD7 is not the lifecycle lock" 4
else
    secure_lock "$LIFECYCLE_LOCK" 8
fi

RUN_ID=""; RUN_ID_EXPLICIT=0
MODE=$(config_value mode); [ -n "$MODE" ] || MODE=normal
TOPN=$(config_value full_top); [ -n "$TOPN" ] || TOPN=25
MID_TOP=$(config_value mid_top); [ -n "$MID_TOP" ] || MID_TOP=50
MID_STREAMS=$(config_value mid_streams); [ -n "$MID_STREAMS" ] || MID_STREAMS=4
MID_MB=$(config_value mid_mb); [ -n "$MID_MB" ] || MID_MB=2
NODES_ARG=""
SAMPLES=$(config_value samples); [ -n "$SAMPLES" ] || SAMPLES=6
TRANSFER_TIMEOUT=$(config_value transfer_timeout_sec); case "$TRANSFER_TIMEOUT" in ''|*[!0-9]*) TRANSFER_TIMEOUT=30 ;; esac
{ [ "$TRANSFER_TIMEOUT" -ge 10 ] && [ "$TRANSFER_TIMEOUT" -le 60 ]; } || TRANSFER_TIMEOUT=30
STREAMS=$(config_value streams); [ -n "$STREAMS" ] || STREAMS=4
DL_MB=$(config_value dl_mb); case "$DL_MB" in ''|*[!0-9]*) DL_MB=8 ;; esac
UP_MB=$(config_value up_mb); case "$UP_MB" in ''|*[!0-9]*) UP_MB=2 ;; esac
DLB=$((DL_MB * 1000000)); UPB=$((UP_MB * 1000000))
SITES=$(config_value sites); [ -n "$SITES" ] || SITES=g,yt,cg,tg,ig
DREF=$(config_value dref); [ -n "$DREF" ] || DREF=100
BLOAT_ENABLED=$(config_value bufferbloat); [ -n "$BLOAT_ENABLED" ] || BLOAT_ENABLED=0
ROUTER_ID=$(config_value profile)
PARALLEL_MODE=$(config_value parallel_mode); [ -n "$PARALLEL_MODE" ] || PARALLEL_MODE=auto
PARALLEL_NODES=$(config_value parallel_nodes); [ -n "$PARALLEL_NODES" ] || PARALLEL_NODES=2
MAX_TOTAL_STREAMS=$(config_value max_total_streams); [ -n "$MAX_TOTAL_STREAMS" ] || MAX_TOTAL_STREAMS=8
WAN_AWARE=$(config_value wan_aware); [ -n "$WAN_AWARE" ] || WAN_AWARE=1
BASELINE=$(config_value baseline); [ -n "$BASELINE" ] || BASELINE=0
WAN_TARGET=$(config_value wan_target_mbps); [ -n "$WAN_TARGET" ] || WAN_TARGET=225
WAN_HEADROOM=$(config_value wan_headroom_pct); [ -n "$WAN_HEADROOM" ] || WAN_HEADROOM=20
WAN_KNOWN=0 # legacy persistent values are deliberately ignored; use the 5-minute override
WAN_OVERRIDE_MBPS=0; LINE_MBPS=0; LINE_SOURCE=none; DREF_EFF=0; WAN_BASE_TIMEOUT=0
WAN_DIRECTION=$(config_value wan_direction); [ -n "$WAN_DIRECTION" ] || WAN_DIRECTION=both
WAN_DOWN_LIMIT=$(config_value wan_down_limit_mbps); [ -n "$WAN_DOWN_LIMIT" ] || WAN_DOWN_LIMIT=0
WAN_UP_LIMIT=$(config_value wan_up_limit_mbps); [ -n "$WAN_UP_LIMIT" ] || WAN_UP_LIMIT=0
NODE_STREAMS=$(config_value node_streams)

need_value() {
    [ "$#" -ge 2 ] && [ -n "${2:-}" ] || die "$1 requires a value"
    case "$2" in --*) die "$1 requires a value" ;; esac
}
while [ $# -gt 0 ]; do
    case "$1" in
        --run) need_value "$@"; RUN_ID=$2; RUN_ID_EXPLICIT=1; shift 2 ;;
        --mode) need_value "$@"; MODE=$2; shift 2 ;;
        --top) need_value "$@"; TOPN=$2; shift 2 ;;
        --mid-top) need_value "$@"; MID_TOP=$2; shift 2 ;;
        --mid-streams) need_value "$@"; MID_STREAMS=$2; shift 2 ;;
        --mid-mb) need_value "$@"; MID_MB=$2; shift 2 ;;
        --nodes) need_value "$@"; NODES_ARG=$2; shift 2 ;;
        --samples) need_value "$@"; SAMPLES=$2; shift 2 ;;
        --streams) need_value "$@"; STREAMS=$2; shift 2 ;;
        --dl) need_value "$@"; DLB=$2; shift 2 ;;
        --up) need_value "$@"; UPB=$2; shift 2 ;;
        --sites) need_value "$@"; SITES=$2; shift 2 ;;
        --dref) need_value "$@"; DREF=$2; shift 2 ;;
        --bufferbloat) need_value "$@"; BLOAT_ENABLED=$2; shift 2 ;;
        --router) need_value "$@"; ROUTER_ID=$2; shift 2 ;;
        --parallel) need_value "$@"; PARALLEL_NODES=$2; shift 2 ;;
        --parallel-mode) need_value "$@"; PARALLEL_MODE=$2; shift 2 ;;
        --max-total-streams) need_value "$@"; MAX_TOTAL_STREAMS=$2; shift 2 ;;
        --wan-aware) need_value "$@"; WAN_AWARE=$2; shift 2 ;;
        --baseline) need_value "$@"; BASELINE=$2; shift 2 ;;
        --wan-target) need_value "$@"; WAN_TARGET=$2; shift 2 ;;
        --wan-headroom) need_value "$@"; WAN_HEADROOM=$2; shift 2 ;;
        --wan-known) need_value "$@"; WAN_KNOWN=0; shift 2 ;; # accepted only for old callers; never trusted
        --wan-direction) need_value "$@"; WAN_DIRECTION=$2; shift 2 ;;
        --wan-down-limit) need_value "$@"; WAN_DOWN_LIMIT=$2; shift 2 ;;
        --wan-up-limit) need_value "$@"; WAN_UP_LIMIT=$2; shift 2 ;;
        --node-streams) need_value "$@"; NODE_STREAMS=$2; shift 2 ;;
        *) die "unknown argument $1" ;;
    esac
done
case "$BLOAT_ENABLED" in 1) ;; *) BLOAT_ENABLED=0 ;; esac
case "$WAN_AWARE" in 1) ;; *) WAN_AWARE=0 ;; esac
case "$BASELINE" in 1) ;; *) BASELINE=0 ;; esac
# Apply the WAN-aware requirement after CLI overrides have been parsed. Doing
# this earlier makes --wan-aware 0 ineffective when config enables it.
[ "$WAN_AWARE" = 1 ] && BASELINE=1
case "$PARALLEL_MODE" in auto|manual) ;; *) PARALLEL_MODE=auto ;; esac
case "$WAN_DIRECTION" in both|download|upload) ;; *) die "WAN direction must be both|download|upload" ;; esac
case "$MODE" in quick|normal|full) ;; *) die "mode must be quick|normal|full" ;; esac
case "$RUN_ID" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]) ;; *) RUN_ID=$(date +%Y%m%d_%H%M%S); RUN_ID_EXPLICIT=0 ;; esac
for v in "$TOPN" "$MID_TOP" "$MID_STREAMS" "$MID_MB" "$SAMPLES" "$STREAMS" "$DLB" "$UPB" "$DREF" "$PARALLEL_NODES" "$MAX_TOTAL_STREAMS" "$WAN_TARGET" "$WAN_HEADROOM" "$WAN_DOWN_LIMIT" "$WAN_UP_LIMIT"; do
    case "$v" in ''|*[!0-9]*) die "numeric option expected" ;; esac
done
[ "$TOPN" -ge 1 ] || TOPN=25; [ "$TOPN" -gt 100000 ] && TOPN=100000
[ "$MID_TOP" -ge 1 ] || MID_TOP=50; [ "$MID_TOP" -gt 100000 ] && MID_TOP=100000
[ "$MID_STREAMS" -ge 1 ] || MID_STREAMS=4; [ "$MID_STREAMS" -gt 4 ] && MID_STREAMS=4
[ "$MID_MB" -ge 1 ] || MID_MB=2; [ "$MID_MB" -gt 4 ] && MID_MB=4
[ "$SAMPLES" -ge 3 ] || SAMPLES=6; [ "$SAMPLES" -gt 20 ] && SAMPLES=20
[ "$STREAMS" -ge 1 ] || STREAMS=4; [ "$STREAMS" -gt 8 ] && STREAMS=8
[ "$DLB" -ge 1000000 ] || DLB=8000000; [ "$DLB" -gt 20000000 ] && DLB=20000000
[ "$UPB" -gt 10000000 ] && UPB=10000000
[ "$DREF" -ge 10 ] || DREF=10; [ "$DREF" -gt 1000 ] && DREF=1000
[ "$PARALLEL_NODES" -ge 1 ] || PARALLEL_NODES=2; [ "$PARALLEL_NODES" -gt 4 ] && PARALLEL_NODES=4
[ "$MAX_TOTAL_STREAMS" -ge 4 ] || MAX_TOTAL_STREAMS=8; [ "$MAX_TOTAL_STREAMS" -gt 16 ] && MAX_TOTAL_STREAMS=16
[ "$WAN_TARGET" -ge 50 ] || WAN_TARGET=225; [ "$WAN_TARGET" -gt 1000 ] && WAN_TARGET=1000
[ "$WAN_HEADROOM" -ge 10 ] || WAN_HEADROOM=20; [ "$WAN_HEADROOM" -gt 40 ] && WAN_HEADROOM=40
[ "$WAN_DOWN_LIMIT" -gt 1000 ] && WAN_DOWN_LIMIT=1000
[ "$WAN_UP_LIMIT" -gt 1000 ] && WAN_UP_LIMIT=1000
MIDB=$((MID_MB * 1000000 ))
case "$ROUTER_ID" in home|shop) ;; *) ROUTER_ID=unknown ;; esac
if [ -n "$NODE_STREAMS" ]; then
    printf '%s\n' "$NODE_STREAMS" | tr ',' '\n' | while IFS= read -r pair; do
        case "$pair" in ''|*=) continue ;; esac
        key=${pair%%=*}; val=${pair#*=}
        case "$key" in ''|*[!A-Za-z0-9_-]*) die "invalid node stream override" ;; esac
        case "$val" in ''|*[!0-9]*) die "invalid node stream override" ;; esac
        [ "$val" -ge 1 ] && [ "$val" -le 8 ] || die "node stream override must be 1..8"
    done || die "invalid node stream override"
fi

for suffix in quick.tsv mid.tsv full.tsv meta; do
    if path_present "$OUT/$RUN_ID.$suffix"; then
        [ "$RUN_ID_EXPLICIT" -eq 1 ] && die "requested run $RUN_ID already exists" 9
        die "generated run $RUN_ID already exists" 9
    fi
done
if path_present "$OUT"; then [ -d "$OUT" ] && [ ! -L "$OUT" ] || die "unsafe results directory" 3; else mkdir -p "$OUT" || die "cannot create results directory" 3; fi
chmod 700 "$OUT" || die "cannot secure results directory" 3
WORK=$(mktemp -d "$RUN/pwbench-work.XXXXXX") || die "cannot create workspace" 3
STAGE=$(mktemp -d "$OUT/.pwbench-stage.XXXXXX") || die "cannot create result staging directory" 3
chmod 700 "$WORK" "$STAGE"
printf 'node\tstage\tkind\trequested_bytes\tactual_bytes\tsamples\tpartial_samples\tinvalid_samples\tstreams_expected\tstreams_created\tspeed_files\twait_failures\tspawn_missing\taggregate_rc\tinvalid_reason\tspeed_values\taggregate_output\taggregate_error\n' > "$WORK/transfer-diagnostics.tsv"
printf 'node\tstage\tkind\tstream\trequested_bytes\thttp_code\tactual_bytes\ttotal_seconds\n' > "$WORK/transfer-errors.tsv"
STATE="$RUN/state"; PROG="$RUN/progress"; LIVE="$RUN/live.tsv"; CANCEL="$RUN/cancel"; LOG="$RUN/run.log"
QUICK="$STAGE/$RUN_ID.quick.tsv"; MID="$STAGE/$RUN_ID.mid.tsv"; FULL="$STAGE/$RUN_ID.full.tsv"; META="$STAGE/$RUN_ID.meta"
HEADER='node	remarks	proto	engine	stage	status	score	ok	probes	loss	lat_min	lat_avg	lat_max	jitter	cold	down	up	ip	cc	s_g	s_yt	s_cg	s_tg	s_ig	series	bloat_avg	bloat_delta	streams_requested	streams_peak	wan_paused_ms	started_epoch	finished_epoch	elapsed_ms	validity_flags	s_gm'
CANCELLED=0; FATAL_MSG=""; ACTIVE_SLOTS=""; WAN_PID=""
START_TS=$(date +%s)
T_PROBE_MS=0; T_WAN_MS=0; T_MID_MS=0; T_FULL_MS=0; T_PUBLISH_MS=0

write_state() {
    tmp="$WORK/state.tmp"
    {
        echo "status=$1"; echo "run=$2"; echo "mode=$3"; echo "total=$4"; echo "done=$5"; echo "ok=$6"; echo "dead=$7"; echo "unstable=$8"; echo "phase=$9"; shift 9; echo "message=$*"
        echo "parallel_mode=$PARALLEL_MODE"; echo "parallel_nodes=$PARALLEL_NODES"; echo "parallel_effective=$active"; echo "max_total_streams=$MAX_TOTAL_STREAMS"; echo "owner_pid=$$"; echo "updated=$(date +%s)"
        echo "streams_effective=${STREAMS_USED:-0}"; echo "mid_streams_effective=${MID_STREAMS_USED:-0}"; echo "wan_cap_mbps=${WAN_CAP:-0}"
        echo "t_probe_ms=$T_PROBE_MS"; echo "t_wan_ms=$T_WAN_MS"; echo "t_mid_ms=$T_MID_MS"; echo "t_full_ms=$T_FULL_MS"; echo "t_publish_ms=$T_PUBLISH_MS"
    } > "$tmp"
    mv "$tmp" "$STATE"
}
PHASE_NAME=""; PHASE_START=0
write_progress() {
    [ "$1" != "$PHASE_NAME" ] && { PHASE_NAME=$1; PHASE_START=$(date +%s); }
    tmp="$WORK/progress.tmp"
    {
        echo "phase=$1"; echo "done=$2"; echo "total=$3"; echo "ok=$4"; echo "dead=$5"; echo "unstable=$6"; echo "current=$7"; echo "top=$8"; active=${9:-0}; shift 8; echo "current_id=${1:-}"
        echo "phase_started=$PHASE_START"; echo "parallel_nodes=$PARALLEL_NODES"; echo "active_nodes=$active"; echo "wan_admission_waiting=${WAN_ADMISSION_WAITING:-0}"; echo "updated=$(date +%s)"
    } > "$tmp"
    mv "$tmp" "$PROG"
}
log() { printf '%s\n' "$*" >> "$LOG"; }
proc_alive() {
    case "$1" in ''|*[!0-9]*|0) return 1 ;; esac
    kill -0 "$1" 2>/dev/null || return 1
    IFS= read -r pa_stat 2>/dev/null < "/proc/$1/stat" || return 1
    pa_stat=${pa_stat##*) }
    set -- $pa_stat
    [ "$1" = Z ] && return 1
    return 0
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
now_ms() {
    if [ -r "$PROC/uptime" ]; then awk '{printf "%.0f",$1*1000}' "$PROC/uptime"; else echo $(( $(date +%s) * 1000 )); fi
}
count_status() { [ -f "$1" ] || { echo 0; return; }; awk -F '\t' -v s="$2" 'NR>1 && $6==s {n++} END {print n+0}' "$1"; }
count_rows() { [ -f "$1" ] || { echo 0; return; }; awk 'END {print (NR>0 ? NR-1 : 0)}' "$1"; }

MEM_AVAIL_KB=0; DISK_AVAIL_KB=0; CPU_PCT=unsupported; CPU_PREV_TOTAL=0; CPU_PREV_IDLE=0
CPU_MAX=0; CPU_SUM=0; CPU_OVER85=0; CPU_SAMPLES=0; MEM_MIN=unsupported; TEMP_MAX=unsupported; TEMP_CURRENT=unsupported; TEMP_FOUND=0
FREQ_SUM=0; FREQ_SAMPLES=0; LOAD1=unsupported; RESOURCE_ACTION=none
resource_snapshot() {
    MEM_AVAIL_KB=$(awk '/^MemAvailable:/{a=$2;f=1}/^MemFree:/{m=$2}/^Buffers:/{b=$2}/^Cached:/{c=$2}END{if(f)print a;else print m+b+c}' "$PROC/meminfo" 2>/dev/null)
    case "$MEM_AVAIL_KB" in ''|*[!0-9]*) MEM_AVAIL_KB=0 ;; esac
    if [ "$MEM_AVAIL_KB" -gt 0 ]; then [ "$MEM_MIN" = unsupported ] || [ "$MEM_AVAIL_KB" -lt "$MEM_MIN" ] && MEM_MIN=$MEM_AVAIL_KB; [ "$MEM_MIN" = unsupported ] && MEM_MIN=$MEM_AVAIL_KB; fi
    DISK_AVAIL_KB=$(df -Pk "$OUT" 2>/dev/null | awk 'END {if(NF>=4)print $4;else print 0}')
    case "$DISK_AVAIL_KB" in ''|*[!0-9]*) DISK_AVAIL_KB=0 ;; esac
    CPU_PCT=unsupported
    if [ -r "$PROC/stat" ]; then
        read ct user nice system idle iowait irq softirq steal rest < "$PROC/stat"
        case "$ct:$user:$idle" in *[!0-9:]*|'') ;; *)
            total=$((user + nice + system + idle + iowait + irq + softirq + steal))
            if [ "$CPU_PREV_TOTAL" -gt 0 ] && [ "$total" -gt "$CPU_PREV_TOTAL" ]; then
                dt=$((total - CPU_PREV_TOTAL)); di=$((idle - CPU_PREV_IDLE))
                CPU_PCT=$(awk -v d="$dt" -v i="$di" 'BEGIN {v=100*(d-i)/d;if(v<0)v=0;if(v>100)v=100;printf "%.1f",v}')
                CPU_SAMPLES=$((CPU_SAMPLES + 1)); CPU_SUM=$(awk -v a="$CPU_SUM" -v b="$CPU_PCT" 'BEGIN {printf "%.1f",a+b}')
                awk -v a="$CPU_PCT" -v b="$CPU_MAX" 'BEGIN {exit !(a>b)}' && CPU_MAX=$CPU_PCT
                awk -v a="$CPU_PCT" 'BEGIN {exit !(a>=85)}' && CPU_OVER85=$((CPU_OVER85 + 1))
            fi
            CPU_PREV_TOTAL=$total; CPU_PREV_IDLE=$idle
        ;; esac
    fi
    temp=""; TEMP_FOUND=0; TEMP_CURRENT=unsupported
    for f in "$SYSFS"/class/thermal/thermal_zone*/temp "$SYSFS"/class/hwmon/hwmon*/temp*_input; do
        [ -r "$f" ] || continue
        v=$(cat "$f" 2>/dev/null)
        case "$v" in ''|*[!0-9-]*) continue ;; esac
        v=$(awk -v x="$v" 'BEGIN {if(x>1000)x/=1000;if(x>=-40&&x<=125)printf "%.1f",x;else print ""}')
        [ -n "$v" ] || continue
        TEMP_FOUND=1
        if [ -z "$temp" ] || awk -v a="$v" -v b="$temp" 'BEGIN {exit !(a>b)}'; then temp=$v; fi
    done
    if [ "$TEMP_FOUND" -eq 1 ]; then
        TEMP_CURRENT=$temp
        if [ "$TEMP_MAX" = unsupported ] || awk -v a="$temp" -v b="$TEMP_MAX" 'BEGIN {exit !(a>b)}'; then TEMP_MAX=$temp; fi
    fi
    freq=""; cur=""
    for f in "$SYSFS"/devices/system/cpu/cpufreq/policy*/scaling_cur_freq "$SYSFS"/devices/system/cpu/cpufreq/policy*/cpuinfo_cur_freq; do
        [ -r "$f" ] || continue
        v=$(cat "$f" 2>/dev/null)
        case "$v" in ''|*[!0-9]*) continue ;; esac
        [ "$v" -gt 100000 ] && [ "$v" -lt 3000000 ] || continue
        freq="$freq $v"
    done
    if [ -n "$freq" ]; then
        cur=$(printf '%s\n' $freq | awk '{s+=$1;n++}END{printf "%.0f",s/n}')
        FREQ_SUM=$((FREQ_SUM + cur)); FREQ_SAMPLES=$((FREQ_SAMPLES + 1))
    fi
    LOAD1=$(awk '{print $1}' "$PROC/loadavg" 2>/dev/null); case "$LOAD1" in ''|*[!0-9.]*) LOAD1=unsupported ;; esac
    if [ "$FREQ_SAMPLES" -gt 0 ]; then freq_avg=$((FREQ_SUM / FREQ_SAMPLES)); else freq_avg=unsupported; fi
    if [ "$CPU_SAMPLES" -gt 0 ]; then cpu_avg=$(awk -v s="$CPU_SUM" -v n="$CPU_SAMPLES" 'BEGIN {printf "%.1f",s/n}'); else cpu_avg=unsupported; fi
    tmp="$WORK/router.tmp"
    {
        echo "cpu_pct=$CPU_PCT"; echo "cpu_max_pct=$CPU_MAX"; echo "cpu_avg_pct=$cpu_avg"; echo "mem_available_kb=$MEM_AVAIL_KB"; echo "mem_min_kb=$MEM_MIN"
        echo "temp_c=$TEMP_CURRENT"; echo "temp_max_c=$TEMP_MAX"; echo "freq_khz=${cur:-unsupported}"; echo "freq_avg_khz=$freq_avg"; echo "load1=$LOAD1"; echo "updated=$(date +%s)"
    } > "$tmp"
    mv "$tmp" "$RUN/router.tsv"
}
AUTO_PARALLEL=2; AUTO_GOOD_TICKS=0; AUTO_GOOD_LEVEL=0; PARALLEL_EFFECTIVE_PEAK=0
adaptive_parallel_limit() {
    [ "$PARALLEL_MODE" = manual ] && { echo "$PARALLEL_NODES"; return 0; }
    cores=$(awk '/^processor[[:space:]]*:/ {n++} END {print n+0}' "$PROC/cpuinfo" 2>/dev/null)
    [ "$cores" -ge 1 ] 2>/dev/null || cores=4
    [ "$cores" -gt 4 ] && cores=4
    load_bad=$(awk -v l="$LOAD1" -v c="$cores" 'BEGIN {if(l=="unsupported")exit 1; exit !(l>=c*0.9)}' 2>/dev/null; echo $?)
    load_good=$(awk -v l="$LOAD1" -v c="$cores" 'BEGIN {if(l=="unsupported")exit 1; exit !(l<c*0.6)}' 2>/dev/null; echo $?)
    if [ "$MEM_AVAIL_KB" -gt 0 ] && [ "$MEM_AVAIL_KB" -lt 12288 ]; then
        AUTO_PARALLEL=0; AUTO_GOOD_TICKS=0
    elif { [ "$CPU_PCT" != unsupported ] && awk -v c="$CPU_PCT" 'BEGIN {exit !(c>=85)}'; } ||          { [ "$MEM_AVAIL_KB" -gt 0 ] && [ "$MEM_AVAIL_KB" -lt 32768 ]; } || [ "$load_bad" -eq 0 ]; then
        AUTO_PARALLEL=1; AUTO_GOOD_TICKS=0
    else
        good=0
        if [ "$CPU_PCT" != unsupported ] && awk -v c="$CPU_PCT" 'BEGIN {exit !(c<30)}' &&
           [ "$MEM_AVAIL_KB" -ge 131072 ] && [ "$load_good" -eq 0 ] &&
           awk -v l="$LOAD1" -v c="$cores" 'BEGIN {exit !(l<c*0.3)}'; then good=2
        elif [ "$CPU_PCT" != unsupported ] && awk -v c="$CPU_PCT" 'BEGIN {exit !(c<55)}' &&
             [ "$MEM_AVAIL_KB" -ge 65536 ] && [ "$load_good" -eq 0 ]; then good=1
        fi
        if [ "$good" -gt 0 ]; then
            if [ "$good" -ne "$AUTO_GOOD_LEVEL" ]; then AUTO_GOOD_TICKS=0; AUTO_GOOD_LEVEL=$good; fi
            AUTO_GOOD_TICKS=$((AUTO_GOOD_TICKS + 1))
            if { [ "$good" -eq 1 ] && [ "$AUTO_GOOD_TICKS" -ge 3 ]; } ||
               { [ "$good" -eq 2 ] && [ "$AUTO_GOOD_TICKS" -ge 6 ]; }; then
                if [ "$good" -eq 2 ]; then
                    if [ "$AUTO_PARALLEL" -lt 2 ]; then AUTO_PARALLEL=2
                    elif [ "$AUTO_PARALLEL" -lt 4 ]; then AUTO_PARALLEL=$((AUTO_PARALLEL + 1)); fi
                else
                    if [ "$AUTO_PARALLEL" -lt 2 ]; then AUTO_PARALLEL=2
                    elif [ "$AUTO_PARALLEL" -lt 3 ]; then AUTO_PARALLEL=3; fi
                fi
                AUTO_GOOD_TICKS=0
            fi
        else
            AUTO_GOOD_TICKS=0; AUTO_GOOD_LEVEL=0
            if [ "$CPU_PCT" != unsupported ] && awk -v c="$CPU_PCT" 'BEGIN {exit !(c>=70)}' && [ "$AUTO_PARALLEL" -gt 2 ]; then AUTO_PARALLEL=2; fi
        fi
    fi
    [ "$AUTO_PARALLEL" -gt 4 ] && AUTO_PARALLEL=4
    echo "$AUTO_PARALLEL"
}

resource_adjust() {
    resource_snapshot
    EFFECTIVE_MID_STREAMS=$MID_STREAMS; EFFECTIVE_STREAMS=$STREAMS; RESOURCE_ACTION=none
    if [ "$MEM_AVAIL_KB" -gt 0 ]; then
        if [ "$MEM_AVAIL_KB" -lt 12288 ]; then EFFECTIVE_MID_STREAMS=0; EFFECTIVE_STREAMS=0; RESOURCE_ACTION=skip-heavy-low-ram
        elif [ "$MEM_AVAIL_KB" -lt 16384 ]; then EFFECTIVE_MID_STREAMS=1; EFFECTIVE_STREAMS=1; RESOURCE_ACTION=streams-1-low-ram
        elif [ "$MEM_AVAIL_KB" -lt 24576 ]; then [ "$EFFECTIVE_MID_STREAMS" -gt 2 ] && EFFECTIVE_MID_STREAMS=2; [ "$EFFECTIVE_STREAMS" -gt 2 ] && EFFECTIVE_STREAMS=2; RESOURCE_ACTION=streams-2-low-ram
        elif [ "$MEM_AVAIL_KB" -lt 32768 ]; then [ "$EFFECTIVE_MID_STREAMS" -gt 3 ] && EFFECTIVE_MID_STREAMS=3; [ "$EFFECTIVE_STREAMS" -gt 3 ] && EFFECTIVE_STREAMS=3; RESOURCE_ACTION=streams-3-low-ram; fi
    fi
    if [ "$CPU_PCT" != unsupported ] && awk -v c="$CPU_PCT" 'BEGIN {exit !(c>=85)}'; then RESOURCE_ACTION=cpu-pressure; EFFECTIVE_MID_STREAMS=1; EFFECTIVE_STREAMS=1; fi
}
resource_snapshot
[ "$DISK_AVAIL_KB" -eq 0 ] || [ "$DISK_AVAIL_KB" -ge 4096 ] || { write_state error "$RUN_ID" "$MODE" 0 0 0 0 0 resources "less than 4 MB free"; exit 10; }
: > "$LOG"; rm -f "$CANCEL" "$LIVE" "$PROG" "$RUN/wan.state"; : > "$LIVE"

# Detect a TCP listener on any local address, including wildcard and IPv6.
# Loopback-only checks miss 0.0.0.0 and [::] listeners and can cause a worker
# to mistake another service for its own SOCKS endpoint.
port_in_use() {
    pi_port=$1
    case "$pi_port" in ''|*[!0-9]*) return 1 ;; esac
    [ "$pi_port" -ge 1 ] && [ "$pi_port" -le 65535 ] || return 1
    pi_hex=$(printf '%04X' "$pi_port")
    for pi_file in "$PROC/net/tcp" "$PROC/net/tcp6"; do
        [ -r "$pi_file" ] || continue
        awk -v p="$pi_hex" 'NR>1 { split($2,a,":"); if (toupper(a[2])==p && $4=="0A") found=1 } END { exit !found }' "$pi_file" && return 0
    done
    if command -v ss >/dev/null 2>&1; then
        ss -H -ltn 2>/dev/null | awk -v p="$pi_port" '$4 ~ (":" p "$" ) {found=1} END {exit !found}' && return 0
    fi
    if command -v netstat >/dev/null 2>&1; then
        netstat -lnt 2>/dev/null | awk -v p="$pi_port" '$4 ~ (":" p "$" ) {found=1} END {exit !found}' && return 0
    fi
    return 1
}
port_listening() { port_in_use "$1"; }
free_port() {
    reserved=""
    if [ -n "$ACTIVE_SLOTS" ]; then
        for pf in "$ACTIVE_SLOTS"/*/port; do
            [ -f "$pf" ] || continue
            # A port belongs to a slot only while its worker has not been
            # reaped. Historical slot directories remain for diagnostics,
            # but must not reserve ports for the rest of a long queue.
            slot_dir=${pf%/port}
            [ -f "$slot_dir/pid" ] && [ ! -f "$slot_dir/reaped" ] || continue
            rp=$(cat "$pf" 2>/dev/null)
            case "$rp" in ''|*[!0-9]*) ;; *) reserved="$reserved $rp" ;; esac
        done
    fi
    p=49000
    while [ "$p" -le 49009 ]; do
        case " $reserved " in *" $p "*) p=$((p + 1)); continue ;; esac
        port_in_use "$p" || { echo "$p"; return 0; }
        p=$((p + 1))
    done
    return 1
}
cleanup_stale_configs() {
    for cfgpath in "$TMP"/pwbench_*.json; do
        [ -f "$cfgpath" ] && [ ! -L "$cfgpath" ] || continue
        grep -Eq '"port"[[:space:]]*:[[:space:]]*(48993|48994|4900[0-9]|49010)' "$cfgpath" || continue
        pids=""
        for proc in /proc/[0-9]*; do
            [ -r "$proc/cmdline" ] || continue; pid=${proc#/proc/}
            grep -Fq "$cfgpath" "$proc/cmdline" 2>/dev/null || continue
            proxy_for_config "$pid" "$cfgpath" && pids="$pids $pid"
        done
        for pid in $pids; do kill -TERM "$pid" 2>/dev/null; done
        n=0; alive=0
        while [ "$n" -lt 4 ] && [ -n "$pids" ]; do alive=0; for pid in $pids; do proc_alive "$pid" && alive=1; done; [ "$alive" -eq 0 ] && break; sleep 1; n=$((n + 1)); done
        if [ "$alive" -ne 0 ]; then
            for pid in $pids; do proc_alive "$pid" && kill -KILL "$pid" 2>/dev/null; done
            n=0; alive=0
            while [ "$n" -lt 5 ]; do alive=0; for pid in $pids; do proc_alive "$pid" && alive=1; done; [ "$alive" -eq 0 ] && break; sleep 1; n=$((n + 1)); done
        fi
        [ "$alive" -eq 0 ] || { log "stale cleanup still alive: $cfgpath"; continue; }
        flag=${cfgpath##*/}; flag=${flag%.json}; rm -f "$cfgpath" "$TMP/$flag"*
    done
}
terminate_workers() {
    [ -n "$ACTIVE_SLOTS" ] && [ -d "$ACTIVE_SLOTS" ] || return 0
    worker_pids=""
    for pf in "$ACTIVE_SLOTS"/*/pid; do
        [ -f "$pf" ] || continue; pid=$(cat "$pf" 2>/dev/null)
        case "$pid" in ''|*[!0-9]*) continue ;; esac
        worker_pids="$worker_pids $pid"; kill -TERM "$pid" 2>/dev/null
    done
    n=0; alive=0
    while [ "$n" -lt 8 ]; do
        alive=0; for pid in $worker_pids; do proc_alive "$pid" && alive=1; done
        [ "$alive" -eq 0 ] && break; sleep 1; n=$((n + 1))
    done
    if [ "$alive" -ne 0 ]; then
        for pid in $worker_pids; do proc_alive "$pid" && kill -KILL "$pid" 2>/dev/null; done
        n=0
        while [ "$n" -lt 5 ]; do
            alive=0; for pid in $worker_pids; do proc_alive "$pid" && alive=1; done
            [ "$alive" -eq 0 ] && break; sleep 1; n=$((n + 1))
        done
    fi
    for pid in $worker_pids; do wait "$pid" 2>/dev/null || true; done
    cleanup_stale_configs
    [ "$alive" -eq 0 ]
}
cleanup_workspaces() { terminate_workers; [ -n "${WAN_PID:-}" ] && kill -TERM "$WAN_PID" 2>/dev/null; [ -z "$WORK" ] || rm -rf "$WORK"; [ -z "$STAGE" ] || rm -rf "$STAGE"; }
on_term() { CANCELLED=1; touch "$CANCEL"; terminate_workers; write_state cancelled "$RUN_ID" "$MODE" 0 0 0 0 0 cancelled "cancelled by user"; cleanup_workspaces; exit 143; }
trap cleanup_workspaces EXIT
trap on_term INT TERM

command -v flock >/dev/null 2>&1 || die "flock is required" 4
if path_present "$LOCK"; then
    [ -f "$LOCK" ] && [ ! -L "$LOCK" ] && [ "$(file_uid "$LOCK")" = 0 ] || die "unsafe PassWall lock" 4
else
    (umask 077; set -C; : > "$LOCK") 2>/dev/null || [ -f "$LOCK" ] || die "cannot create PassWall lock" 4
fi
if ! exec 9>"$LOCK"; then die "cannot open PassWall lock" 4; fi
flock -n 9 || { write_state error "$RUN_ID" "$MODE" 0 0 0 0 0 lock "PassWall test lock is busy"; exit 4; }
cleanup_stale_configs

list_nodes() {
    if [ -n "$NODES_ARG" ]; then printf '%s\n' "$NODES_ARG" | tr ',' '\n'; else
        uci show passwall2 2>/dev/null | sed -n 's/^passwall2\.\([^.=]*\)\.protocol=.*/\1/p' | while IFS= read -r id; do
            proto=$(uci -q get "passwall2.$id.protocol"); eng=$(uci -q get "passwall2.$id.type" | tr 'A-Z' 'a-z')
            case "$proto" in ''|_shunt|_balancing|_iface|_urltest) continue ;; esac
            case "$eng" in xray|sing-box) ;; *) continue ;; esac
            [ "$id" = examplenode ] && continue; printf '%s\n' "$id"
        done
    fi
}
NL="$WORK/nodes"; NLF="$WORK/nodes.full"; list_nodes > "$NL"
if [ -n "$NODES_ARG" ]; then SELECTED_COUNT=$(wc -l < "$NL" | tr -d ' '); else SELECTED_COUNT=0; fi
EXCLUDED_COUNT=0
: > "$NL.ok"; : > "$WORK/node-validation.tsv"
while IFS= read -r id; do
    reason=""
    case "$id" in ''|*[!A-Za-z0-9_-]*) reason=invalid_id ;; esac
    if [ -z "$reason" ]; then
        proto=$(uci -q get "passwall2.$id.protocol"); eng=$(uci -q get "passwall2.$id.type" | tr 'A-Z' 'a-z')
        if [ -z "$proto" ]; then reason=not_found_or_missing_protocol
        else
            case "$proto" in _shunt|_balancing|_iface|_urltest) reason=unsupported_protocol ;; esac
        fi
        if [ -z "$reason" ]; then case "$eng" in xray|sing-box) ;; *) reason=unsupported_engine ;; esac; fi
    fi
    if [ -n "$reason" ]; then
        printf '%s\t%s\n' "$id" "$reason" >> "$WORK/node-validation.tsv"
        log "node excluded id=$id reason=$reason"
        [ -z "$NODES_ARG" ] || EXCLUDED_COUNT=$((EXCLUDED_COUNT + 1))
        continue
    fi
    printf '%s\n' "$id" >> "$NL.ok"
done < "$NL"
sort -u "$NL.ok" > "$NL"; rm -f "$NL.ok"
TOTAL=$(wc -l < "$NL" | tr -d ' ')
EXCLUDED_COUNT=${EXCLUDED_COUNT:-0}
if [ -n "$NODES_ARG" ] && [ "$EXCLUDED_COUNT" -gt 0 ]; then
    die "selected node validation failed: selected=$SELECTED_COUNT valid=$TOTAL excluded=$EXCLUDED_COUNT; see run log for node IDs and reasons" 7
fi
[ "$TOTAL" -gt 0 ] || { write_state error "$RUN_ID" "$MODE" 0 0 0 0 0 list "no valid nodes"; exit 7; }
# Stage limits are bounded by the actual valid node count, not fixed 50/100 ceilings.
[ "$MID_TOP" -le "$TOTAL" ] || MID_TOP=$TOTAL
[ "$TOPN" -le "$TOTAL" ] || TOPN=$TOTAL
DIRECT=0; [ -n "$NODES_ARG" ] && [ "$MODE" != quick ] && DIRECT=1
ROUTER_LABEL=$(uci -q get 'system.@system[0].hostname' 2>/dev/null); [ -n "$ROUTER_LABEL" ] || ROUTER_LABEL=OpenWrt

export PWB_BASE="$BASE" PWB_RUN="$RUN" PWB_TMP="$TMP" PWB_APPSH="$APPSH" PWB_PROBE_URL="$PROBE_URL" PWB_TRACE_URL="$TRACE_URL"
export PWB_TRANSFER_TIMEOUT="$TRANSFER_TIMEOUT" PWB_SAMPLES="$SAMPLES" PWB_DREF="$DREF" PWB_SITES="$SITES" PWB_CANCEL="$CANCEL" PWB_RUN_ID="$RUN_ID" PWB_BLOAT="$BLOAT_ENABLED" PWB_PATH="$PATH"

requested_streams() {
    id=$1; fallback=$2
    if [ -n "$NODE_STREAMS" ]; then
        val=$(printf '%s' "$NODE_STREAMS" | awk -F, -v id="$id" '{for(i=1;i<=NF;i++){split($i,a,"=");if(a[1]==id){print a[2];exit}}}')
        case "$val" in ''|*[!0-9]*) ;; *) [ "$val" -ge 1 ] && [ "$val" -le 8 ] && { echo "$val"; return 0; } ;; esac
    fi
    echo "$fallback"
}

# ---------- per-node wall-clock deadline ----------
# Every curl/worker phase has its own limit, but a hung helper (e.g. app.sh waiting on DNS or a lock)
# must still never keep the whole run waiting. A node that exceeds its deadline is killed from outside
# (a worker TERM would cancel the entire run), its proxy is removed and a terminal row is written.
NODE_TIMEOUTS=0
NODE_DEADLINE_CFG=$(sed -n 's/^node_timeout_sec=//p' "$BASE/config" 2>/dev/null | head -n 1)
case "$NODE_DEADLINE_CFG" in ''|*[!0-9]*) NODE_DEADLINE_CFG=0 ;; esac
if [ "$NODE_DEADLINE_CFG" -ne 0 ] && { [ "$NODE_DEADLINE_CFG" -lt 30 ] || [ "$NODE_DEADLINE_CFG" -gt 3600 ]; }; then NODE_DEADLINE_CFG=0; fi

node_deadline() {
    # explicit environment overrides first (tests), then node_timeout_sec from config, then defaults
    case "$1" in
        probe) _nd=${PWB_NODE_DEADLINE_PROBE:-}; _def=120 ;;
        mid)   _nd=${PWB_NODE_DEADLINE_MID:-};   _def=300 ;;
        full)  _nd=${PWB_NODE_DEADLINE_FULL:-};  _def=600 ;;
        *)     _nd=""; _def=600 ;;
    esac
    case "$_nd" in ''|*[!0-9]*) _nd="" ;; esac
    if [ -z "$_nd" ]; then
        if [ "$NODE_DEADLINE_CFG" -gt 0 ]; then _nd=$NODE_DEADLINE_CFG; else _nd=$_def; fi
    fi
    printf '%s\n' "$_nd"
}

descendants() {
    # all descendant PIDs of $1 (children, grandchildren, ...) from /proc
    _frontier=$1; _all=""
    while [ -n "$_frontier" ]; do
        _next=""
        for _st in /proc/[0-9]*/stat; do
            _line=$(sed 's/^.*) //' "$_st" 2>/dev/null) || continue
            set -- $_line
            _pp=$2
            [ -n "$_pp" ] || continue
            for _f in $_frontier; do
                if [ "$_pp" = "$_f" ]; then
                    _cp=${_st#/proc/}; _cp=${_cp%/stat}
                    _next="$_next $_cp"
                    break
                fi
            done
        done
        _all="$_all $_next"; _frontier=$_next
    done
    printf '%s\n' $_all
}

kill_tree() {
    _root=$1
    case "$_root" in ''|*[!0-9]*) return 0 ;; esac
    _kids=$(descendants "$_root")
    for _k in $_kids; do kill -KILL "$_k" 2>/dev/null; done
    kill -KILL "$_root" 2>/dev/null
    return 0
}

timeout_slot() {
    td=$1
    tid=$(cat "$td/id" 2>/dev/null); tpid=$(cat "$td/pid" 2>/dev/null)
    tstage=$(cat "$td/stage" 2>/dev/null); tport=$(cat "$td/port" 2>/dev/null)
    tlim=$(cat "$td/stream_limit" 2>/dev/null)
    case "$tpid" in ''|*[!0-9]*) return 1 ;; esac
    : > "$td/timed_out"
    log "deadline: node $tid ($tstage) exceeded $(node_deadline "$tstage")s - killing worker $tpid and its children"
    kill_tree "$tpid"
    wait "$tpid" 2>/dev/null || true
    NODE_TIMEOUTS=$((NODE_TIMEOUTS + 1))
    PWB_WORKER_MODE=deadline "$BASE/worker.sh" "$td" "$tid" "$tstage" "$tport" "$tlim" "$RS_DOWN" "$RS_UP" >> "$LOG" 2>&1 || log "deadline cleanup for node $tid returned $?"
    return 0
}

enforce_deadlines() {
    case "$1" in probe|mid|full) ;; *) return 0 ;; esac
    ed_limit=$(node_deadline "$1"); ed_now=$(date +%s)
    for d in "$ACTIVE_SLOTS"/*; do
        [ -d "$d" ] || continue
        slot_busy "$d" || continue
        [ -f "$d/done" ] && continue
        [ -f "$d/timed_out" ] && continue
        ed_start=$(cat "$d/started_at" 2>/dev/null)
        case "$ed_start" in ''|*[!0-9]*) continue ;; esac
        if [ $((ed_now - ed_start)) -ge "$ed_limit" ]; then timeout_slot "$d"; fi
    done
    return 0
}

slot_busy() {
    [ -f "$1/pid" ] && [ ! -f "$1/reaped" ]
}
active_count() {
    n=0; for d in "$ACTIVE_SLOTS"/*; do [ -d "$d" ] || continue; slot_busy "$d" && n=$((n + 1)); done; echo "$n"
}
active_stream_sum() {
    s=0; for d in "$ACTIVE_SLOTS"/*; do [ -d "$d" ] || continue; slot_busy "$d" || continue; v=$(cat "$d/stream_limit" 2>/dev/null); case "$v" in ''|*[!0-9]*) v=0 ;; esac; s=$((s + v)); done; echo "$s"
}
reap_slots() {
    for d in "$ACTIVE_SLOTS"/*; do
        [ -d "$d" ] || continue; slot_busy "$d" || continue
        pid=$(cat "$d/pid" 2>/dev/null)
        if [ -f "$d/done" ]; then
            # the worker writes done just before it exits; never block the scheduler on it
            rt=0; while proc_alive "$pid" && [ "$rt" -lt 20 ]; do sleep 0.1 2>/dev/null || sleep 1; rt=$((rt + 1)); done
            if proc_alive "$pid"; then
                dw=$(cat "$d/done_wait" 2>/dev/null); case "$dw" in ''|*[!0-9]*) dw=0 ;; esac
                dw=$((dw + 1)); echo "$dw" > "$d/done_wait"
                [ "$dw" -lt 30 ] || kill -KILL "$pid" 2>/dev/null
                continue
            fi
            wait "$pid" 2>/dev/null; rc=$?
            [ ! -f "$d/timed_out" ] || rc=0
            cr=$(cat "$d/cleanup.rc" 2>/dev/null)
            if [ "$rc" -ne 0 ] || [ "$cr" != 0 ] || [ ! -s "$d/row.tsv" ]; then FATAL_MSG="worker cleanup or completion failed for $(cat "$d/id")"; return 1; fi
            cat "$d/row.tsv" >> "$RS_RESULT"
            [ ! -s "$d/transfer-summary.tsv" ] || cat "$d/transfer-summary.tsv" >> "$WORK/transfer-diagnostics.tsv"
            for tf in "$d"/transfer-errors.*.tsv; do
                [ -s "$tf" ] || continue
                while IFS="$(printf '\t')" read -r tk ts tb tc tg tt; do
                    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(cat "$d/id")" "$RS_STAGE" "$tk" "$ts" "$tb" "$tc" "$tg" "$tt" >> "$WORK/transfer-errors.tsv"
                done < "$tf"
            done
            awk -F '\t' '{printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n",$1,$7,$12,$14,$6,$2,$5}' "$d/row.tsv" >> "$LIVE"
            : > "$d/reaped"
        elif ! proc_alive "$pid"; then
            wait "$pid" 2>/dev/null || true
            FATAL_MSG="worker exited without a terminal row for $(cat "$d/id")"; return 1
        fi
    done
    return 0
}
wan_snapshot_write() {
    obs=${1:-0}; active=${2:-0}; waiting=${3:-0}
    tmp="$WORK/wan.tmp"
    {
        echo "estimate_mbps=$WAN_ESTIMATE"; echo "cap_mbps=$WAN_CAP"; echo "down_cap_mbps=$WAN_DOWN_CAP"; echo "up_cap_mbps=$WAN_UP_CAP"
        echo "observed_mbps=$obs"
        echo "observed_down_mbps=${WAN_ACTIVE_DOWN:-0}"; echo "observed_up_mbps=${WAN_ACTIVE_UP:-0}"
        echo "total_down_mbps=${WAN_TOTAL_DOWN:-0}"; echo "total_up_mbps=${WAN_TOTAL_UP:-0}"
        echo "other_down_mbps=${WAN_OTHER_DOWN:-0}"; echo "other_up_mbps=${WAN_OTHER_UP:-0}"
        echo "source=$WAN_SOURCE"; echo "confidence=$WAN_CONFIDENCE"; echo "observer=$WAN_OBSERVER"; echo "path=$WAN_PATH"
        echo "wan_device=${WAN_DEVICE:-}"; echo "active_nodes=$active"; echo "admission_waiting=$waiting"
        echo "direction=$WAN_DIRECTION"; echo "updated=$(date +%s)"
    } > "$tmp"; mv "$tmp" "$RUN/wan.state"
}

# Observer: real WAN device byte counters. total = everything on the WAN device,
# other = total minus what pwbench workers report. Never stops anything by itself.
wan_observe() {
    [ "$WAN_OBSERVER" = sysfs-counters ] && [ -n "$WAN_DEVICE" ] || return 0
    oc=$(wan_counters_read "$WAN_DEVICE" 2>/dev/null) || { WAN_OBSERVER=unsupported; return 0; }
    ot=$(now_ms)
    if [ "$WAN_OBS_T" -gt 0 ] && [ $((ot - WAN_OBS_T)) -ge 800 ]; then
        set -- $oc
        r=$(awk -v t="$ot" -v t0="$WAN_OBS_T" -v rx="$1" -v tx="$2" -v rx0="$WAN_OBS_RX" -v tx0="$WAN_OBS_TX" \
            'BEGIN{dt=(t-t0)/1000; if(dt<=0||rx<rx0||tx<tx0){print "x";exit} printf "%.2f %.2f",(rx-rx0)*8/dt/1e6,(tx-tx0)*8/dt/1e6}')
        if [ "$r" != x ]; then set -- $r; WAN_TOTAL_DOWN=$1; WAN_TOTAL_UP=$2; fi
        set -- $oc; WAN_OBS_T=$ot; WAN_OBS_RX=$1; WAN_OBS_TX=$2
    elif [ "$WAN_OBS_T" -eq 0 ]; then
        set -- $oc; WAN_OBS_T=$ot; WAN_OBS_RX=$1; WAN_OBS_TX=$2
    fi
}

# A worker without a current rate always reserves its fair share of the cap. It additionally blocks the next
# admission only during its first WAN_UNKNOWN_GRACE seconds (proxy start-up and the first transfer), so a slow
# or stalled node can no longer serialize the whole queue for the length of its transfer timeout.
WAN_UNKNOWN_GRACE=${PWB_WAN_UNKNOWN_GRACE:-8}
wan_mark_unknown() {
    RES_DOWN=$(awk -v a="$RES_DOWN" -v b="$RES_UNIT_DOWN" 'BEGIN {printf "%.2f",a+b}')
    RES_UP=$(awk -v a="$RES_UP" -v b="$RES_UNIT_UP" 'BEGIN {printf "%.2f",a+b}')
    wu_st=$(cat "$d/started_at" 2>/dev/null); case "$wu_st" in ''|*[!0-9]*) wu_st=$sample_now ;; esac
    if [ $((sample_now - wu_st)) -lt "$WAN_UNKNOWN_GRACE" ]; then unknown=1; fi
}

wan_admission_allowed() {
    [ "$RS_STAGE" != probe ] || return 0
    wan_observe
    [ "$WAN_AWARE" = 1 ] || return 0
    # Effective per-direction limits: explicit user limit, else the baseline/user cap.
    WAN_DOWN_EFFECTIVE=$WAN_DOWN_LIMIT; awk -v c="$WAN_DOWN_EFFECTIVE" 'BEGIN {exit !(c>0)}' || WAN_DOWN_EFFECTIVE=$WAN_DOWN_CAP
    WAN_UP_EFFECTIVE=$WAN_UP_LIMIT; awk -v c="$WAN_UP_EFFECTIVE" 'BEGIN {exit !(c>0)}' || WAN_UP_EFFECTIVE=$WAN_UP_CAP
    # Unknown capacity: admission stays open; CPU, RAM and worker limits still apply.
    awk -v d="$WAN_DOWN_EFFECTIVE" -v u="$WAN_UP_EFFECTIVE" 'BEGIN {exit !(d>0||u>0)}' || return 0
    WAN_ACTIVE_DOWN=0; WAN_ACTIVE_UP=0; WAN_ACTIVE_COUNT=0; unknown=0; RES_DOWN=0; RES_UP=0
    # Workers without a current rate reserve a fair share of the effective cap (see wan_mark_unknown).
    mp=${max_parallel:-1}; [ "$mp" -ge 1 ] 2>/dev/null || mp=1
    RES_UNIT_DOWN=$(awk -v e="$WAN_DOWN_EFFECTIVE" -v s="$WAN_SHARE" -v m="$mp" 'BEGIN {printf "%.2f",e*s/m}')
    RES_UNIT_UP=$(awk -v e="$WAN_UP_EFFECTIVE" -v s="$WAN_SHARE" -v m="$mp" 'BEGIN {printf "%.2f",e*s/m}')
    sample_now=$(date +%s)
    for d in "$ACTIVE_SLOTS"/*; do
        [ -d "$d" ] || continue; slot_busy "$d" || continue
        [ -f "$d/done" ] && continue
        WAN_ACTIVE_COUNT=$((WAN_ACTIVE_COUNT + 1))
        direction=$(sed -n 's/^direction=//p' "$d/progress" 2>/dev/null | head -n 1)
        stamp=$(sed -n 's/^updated=//p' "$d/progress" 2>/dev/null | head -n 1)
        case "$stamp" in ''|*[!0-9]*) wan_mark_unknown; continue ;; esac
        [ $((sample_now - stamp)) -le 5 ] || { wan_mark_unknown; continue; }
        case "$direction" in down)
            speed=$(sed -n 's/^active_down_mbps=//p' "$d/progress" 2>/dev/null | head -n 1)
            case "$speed" in ''|*[!0-9.]*)
                [ "$WAN_DIRECTION" = upload ] || wan_mark_unknown ;;
            *)
                if [ "$WAN_DIRECTION" != upload ]; then
                    awk -v v="$speed" 'BEGIN {exit !(v>0)}' || wan_mark_unknown
                fi
                WAN_ACTIVE_DOWN=$(awk -v a="$WAN_ACTIVE_DOWN" -v b="$speed" 'BEGIN {printf "%.2f",a+b}') ;;
            esac ;;
        up)
            speed=$(sed -n 's/^active_up_mbps=//p' "$d/progress" 2>/dev/null | head -n 1)
            case "$speed" in ''|*[!0-9.]*)
                [ "$WAN_DIRECTION" = download ] || wan_mark_unknown ;;
            *)
                if [ "$WAN_DIRECTION" != download ]; then
                    awk -v v="$speed" 'BEGIN {exit !(v>0)}' || wan_mark_unknown
                fi
                WAN_ACTIVE_UP=$(awk -v a="$WAN_ACTIVE_UP" -v b="$speed" 'BEGIN {printf "%.2f",a+b}') ;;
            esac ;;
        *)
            # A stage with no traffic in the selected direction has nothing to
            # protect; opposite-direction activity must not serialize its queue.
            case "$WAN_DIRECTION:$RS_DOWN:$RS_UP" in
                upload:*:0|download:0:*) ;;
                *) wan_mark_unknown ;;
            esac ;;
        esac
    done
    total=$(awk -v d="$WAN_ACTIVE_DOWN" -v u="$WAN_ACTIVE_UP" 'BEGIN {printf "%.2f",d+u}')
    if awk -v a="$total" -v b="$WAN_PEAK" 'BEGIN {exit !(a>b)}'; then WAN_PEAK=$total; fi
    # other traffic = everything on the WAN device that is not a pwbench worker
    WAN_OTHER_DOWN=0; WAN_OTHER_UP=0
    if [ "$WAN_OBSERVER" = sysfs-counters ]; then
        WAN_OTHER_DOWN=$(awk -v t="$WAN_TOTAL_DOWN" -v b="$WAN_ACTIVE_DOWN" 'BEGIN {o=t-b*1.05; if(o<0)o=0; printf "%.2f",o}')
        WAN_OTHER_UP=$(awk -v t="$WAN_TOTAL_UP" -v b="$WAN_ACTIVE_UP" 'BEGIN {o=t-b*1.05; if(o<0)o=0; printf "%.2f",o}')
        awk -v a="$WAN_OTHER_DOWN" -v b="$WAN_OTHER_UP" -v p="$WAN_OTHER_PEAK" 'BEGIN {exit !(a>p||b>p)}' && \
            WAN_OTHER_PEAK=$(awk -v a="$WAN_OTHER_DOWN" -v b="$WAN_OTHER_UP" 'BEGIN {printf "%.2f",(a>b)?a:b}')
    fi
    # pwbench may use WAN_SHARE (90%) of what is left after other traffic.
    over=0
    case "$WAN_DIRECTION" in both|download)
        awk -v a="$WAN_ACTIVE_DOWN" -v r="$RES_DOWN" -v e="$WAN_DOWN_EFFECTIVE" -v o="$WAN_OTHER_DOWN" -v s="$WAN_SHARE" 'BEGIN {f=e-o; exit !(e>0 && a+r>=f*s)}' && over=1 ;;
    esac
    case "$WAN_DIRECTION" in both|upload)
        awk -v a="$WAN_ACTIVE_UP" -v r="$RES_UP" -v e="$WAN_UP_EFFECTIVE" -v o="$WAN_OTHER_UP" -v s="$WAN_SHARE" 'BEGIN {f=e-o; exit !(e>0 && a+r>=f*s)}' && over=1 ;;
    esac
    # With nothing running there is nothing to wait for.
    [ "$WAN_ACTIVE_COUNT" -gt 0 ] || over=0
    WAN_ADMISSION_WAITING=0
    can_admit=0
    if [ "${active:-0}" -lt "${max_parallel:-0}" ] && [ "$RS_NEXT" -le "$RS_TOTAL" ]; then can_admit=1; fi
    # An active worker without a current direction/rate is still in its startup,
    # probe, or cleanup phase. Wait for its state instead of admitting blindly.
    direction_has_traffic=1
    case "$WAN_DIRECTION:$RS_DOWN:$RS_UP" in
        upload:*:0|download:0:*) direction_has_traffic=0 ;;
    esac
    if [ "$can_admit" -eq 1 ] && [ "$direction_has_traffic" -eq 1 ]; then
        if [ "$WAN_ACTIVE_COUNT" -gt 0 ] && [ "$unknown" -eq 1 ]; then WAN_ADMISSION_WAITING=1
        elif [ "$over" -eq 1 ]; then WAN_ADMISSION_WAITING=1
        fi
    fi
    # A wait never lasts more than WAN_WAIT_TIMEOUT seconds: admit and record it.
    if [ "$WAN_ADMISSION_WAITING" -eq 1 ]; then
        wnow=$(date +%s)
        [ "$WAN_WAIT_T0" -gt 0 ] || WAN_WAIT_T0=$wnow
        if [ $((wnow - WAN_WAIT_T0)) -ge "$WAN_WAIT_TIMEOUT" ]; then
            WAN_ADMISSION_WAITING=0; WAN_ADMISSION_TIMEOUTS=$((WAN_ADMISSION_TIMEOUTS + 1)); WAN_WAIT_T0=0
            log "wan admission wait exceeded ${WAN_WAIT_TIMEOUT}s; admitting next node"
        fi
    else
        WAN_WAIT_T0=0
    fi
    wan_snapshot_write "$total" "$WAN_ACTIVE_COUNT" "$WAN_ADMISSION_WAITING"
    [ "$WAN_ADMISSION_WAITING" -eq 0 ]
}

run_stage() {
    RS_STAGE=$1; RS_QUEUE=$2; RS_RESULT=$3; RS_TOTAL=$4
    RS_DEFAULT=1; RS_DOWN=0; RS_UP=0; RS_STAGE_CAP=1
    case "$RS_STAGE" in mid) RS_DEFAULT=$EFFECTIVE_MID_STREAMS; RS_STAGE_CAP=$EFFECTIVE_MID_STREAMS; RS_DOWN=$MIDB ;; full) RS_DEFAULT=$EFFECTIVE_STREAMS; RS_STAGE_CAP=$EFFECTIVE_STREAMS; RS_DOWN=$DLB; [ "$MODE" = full ] && RS_UP=$UPB ;; esac
    printf '%s\n' "$HEADER" > "$RS_RESULT"
    ACTIVE_SLOTS="$WORK/slots.$RS_STAGE"; rm -rf "$ACTIVE_SLOTS"; mkdir "$ACTIVE_SLOTS"
    RS_NEXT=1; RS_SLOT=0; RS_FATAL=0
    while :; do
        reap_slots || { RS_FATAL=1; break; }
        [ -f "$CANCEL" ] && break
        enforce_deadlines "$RS_STAGE"
        active=$(active_count); used=$(active_stream_sum)
        WAN_ADMISSION_WAITING=0
        resource_snapshot
        max_parallel=$(adaptive_parallel_limit)
        # A worker always needs at least one stream. Never admit more workers
        # than the aggregate stream budget can support.
        [ "$max_parallel" -gt "$MAX_TOTAL_STREAMS" ] && max_parallel=$MAX_TOTAL_STREAMS
        if [ "$CPU_PCT" != unsupported ] && awk -v c="$CPU_PCT" 'BEGIN {exit !(c>=85)}'; then RS_STAGE_CAP=1; fi
        if [ "$RS_STAGE" != probe ] && [ "$MEM_AVAIL_KB" -gt 0 ] && [ "$MEM_AVAIL_KB" -lt 12288 ]; then max_parallel=0; fi
        # Low memory pauses admission while existing workers drain. If none
        # remain and memory is still below the hard floor, fail this stage
        # explicitly instead of spinning forever with a zero worker limit.
        if [ "$max_parallel" -eq 0 ] && [ "$active" -eq 0 ] && [ "$RS_NEXT" -le "$RS_TOTAL" ]; then
            FATAL_MSG="router memory below safe admission floor; stage stopped"
            RS_FATAL=1
            break
        fi
        wan_admission_allowed >/dev/null 2>&1; wan_gate_rc=$?
        if [ "$active" -lt "$max_parallel" ] && [ "$RS_NEXT" -le "$RS_TOTAL" ]; then
            fair_cap=$((MAX_TOTAL_STREAMS / max_parallel)); [ "$fair_cap" -lt 1 ] && fair_cap=1
            while [ "$active" -lt "$max_parallel" ] && [ "$RS_NEXT" -le "$RS_TOTAL" ]; do
                [ "$wan_gate_rc" -eq 0 ] || break
                id=$(sed -n "${RS_NEXT}p" "$RS_QUEUE")
                requested=$(requested_streams "$id" "$RS_DEFAULT")
                [ "$RS_STAGE" = probe ] && requested=1
                [ "$requested" -gt "$RS_STAGE_CAP" ] && requested=$RS_STAGE_CAP
                used=$(active_stream_sum); budget=$((MAX_TOTAL_STREAMS - used)); limit=$requested
                [ "$limit" -gt "$fair_cap" ] && limit=$fair_cap
                [ "$limit" -gt "$RS_STAGE_CAP" ] && limit=$RS_STAGE_CAP
                [ "$limit" -gt "$budget" ] && limit=$budget
                # A zero budget means no worker can be admitted right now.
                # Do not silently promote it to one stream: wait for an active
                # worker to finish and release its reservation.
                [ "$limit" -ge 1 ] || break
                port=$(free_port) || { FATAL_MSG="no free worker port"; RS_FATAL=1; break; }
                RS_SLOT=$((RS_SLOT + 1)); d="$ACTIVE_SLOTS/s$RS_SLOT"; mkdir "$d"
                printf '%s\n' "$id" > "$d/id"; printf '%s\n' "$requested" > "$d/requested_streams"; printf '%s\n' "$limit" > "$d/stream_limit"
                printf '%s\n' "$port" > "$d/port"; printf '%s\n' "$RS_STAGE" > "$d/stage"
                printf '%s\n' "$(date +%s)" > "$d/started_at"
                "$BASE/worker.sh" "$d" "$id" "$RS_STAGE" "$port" "$limit" "$RS_DOWN" "$RS_UP" >> "$LOG" 2>&1 &
                pid=$!; printf '%s\n' "$pid" > "$d/pid"
                RS_NEXT=$((RS_NEXT + 1)); active=$((active + 1))
                [ "$active" -gt "$PARALLEL_EFFECTIVE_PEAK" ] && PARALLEL_EFFECTIVE_PEAK=$active
                wan_admission_allowed >/dev/null 2>&1; wan_gate_rc=$?
            done
            # A fatal admission error (for example, all worker ports are
            # occupied) must leave the scheduler loop immediately. Without
            # this propagation the engine can keep publishing "running"
            # forever with zero active workers and no queue progress.
            [ "$RS_FATAL" -eq 0 ] || break
        fi
        if [ "${WAN_ADMISSION_WAITING:-0}" -eq 1 ]; then
            [ "${WAN_ADMISSION_PREV_WAITING:-0}" -eq 1 ] || WAN_ADMISSION_WAITS=$((WAN_ADMISSION_WAITS + 1))
            wn=$(date +%s); [ "$WAN_ADMISSION_PREV_WAITING" -eq 1 ] && [ "$WAN_WAIT_LAST" -gt 0 ] && WAN_ADMISSION_WAIT_MS=$((WAN_ADMISSION_WAIT_MS + (wn - WAN_WAIT_LAST) * 1000))
            WAN_WAIT_LAST=$wn; WAN_ADMISSION_PREV_WAITING=1
        else
            WAN_ADMISSION_PREV_WAITING=0; WAN_WAIT_LAST=0
        fi
        done_n=$(count_rows "$RS_RESULT"); ok_n=$(count_status "$RS_RESULT" OK); dead_n=$(( $(count_status "$RS_RESULT" DEAD) + $(count_status "$RS_RESULT" START_FAIL) )); unst_n=$(count_status "$RS_RESULT" UNSTABLE)
        current=$(sed -n 's/^remarks=//p' "$RUN/live.tsv" 2>/dev/null | tail -n 1)
        if [ "${WAN_ADMISSION_WAITING:-0}" -eq 1 ]; then state_message="waiting for WAN sample/capacity before admitting next node"; else state_message="testing nodes concurrently"; fi
        write_state running "$RUN_ID" "$MODE" "$TOTAL" "$done_n" "$ok_n" "$dead_n" "$unst_n" "$RS_STAGE" "$state_message"
        write_progress "$RS_STAGE" "$done_n" "$RS_TOTAL" "$ok_n" "$dead_n" "$unst_n" "$current" "$RS_TOTAL" "$(active_count)"
        active=$(active_count)
        [ "$RS_NEXT" -gt "$RS_TOTAL" ] && [ "$active" -eq 0 ] && break
        sleep 1
    done
    reap_slots || RS_FATAL=1
    if [ "$RS_FATAL" -eq 1 ]; then terminate_workers; return 1; fi
    return 0
}

detect_wan_device() {
    command -v ubus >/dev/null 2>&1 || return 1
    wj=$(ubus call network.interface.wan status 2>/dev/null) || return 1
    [ -n "$wj" ] || return 1
    printf '%s\n' "$wj" | grep -Eq '"up"[[:space:]]*:[[:space:]]*true' || return 1
    wd=""
    if command -v jsonfilter >/dev/null 2>&1; then
        wd=$(printf '%s\n' "$wj" | jsonfilter -e '@.l3_device' 2>/dev/null | head -n 1)
    else
        wd=$(printf '%s\n' "$wj" | sed -n 's/.*"l3_device"[[:space:]]*:[[:space:]]*"\([^" ]*\)".*/\1/p' | head -n 1)
    fi
    case "$wd" in ''|lo|*[!A-Za-z0-9_.:@-]*) return 1 ;; esac
    printf '%s\n' "$wd"
}

# 2.4: the WAN baseline is time-based, bound to the physical WAN device, proven direct
# (wan_verify_path) and independent of wan_aware. See wan.sh.
wan_meta_num() { awk -v v="$1" 'BEGIN{ if (v+0>0) printf "%.2f", v; else printf "unsupported" }'; }
estimate_wan() {
    if [ "$WAN_AWARE" = 1 ] || [ "$BASELINE" = 1 ]; then wan_baseline; else wan_no_baseline; fi
    wan_compute_caps
    WAN_BASE_TIMEOUT=${WAN_BASE_TIMEOUT:-0}
    # Scoring reference is exclusively a verified direct Baseline. Temporary
    # overrides and configured target/dref values are admission-only, never scores.
    if [ "$WAN_BASE_STATE" = measured ] && [ "$WAN_PATH" = verified ] && awk -v v="${WAN_BASE_DOWN:-0}" 'BEGIN{exit !(v>=10 && v<=1000)}'; then
        LINE_MBPS=$WAN_BASE_DOWN; LINE_SOURCE=baseline
        DREF_EFF=$(awk -v v="$LINE_MBPS" 'BEGIN{printf "%d", (v+0.5)}')
    else
        LINE_MBPS=0; LINE_SOURCE=none; DREF_EFF=0
    fi
    export PWB_DREF="$DREF_EFF"
    wan_history_append "$RUN_ID"
    log "wan baseline state=$WAN_BASE_STATE path=$WAN_PATH($WAN_PATH_NOTE) down=$WAN_BASE_DOWN up=$WAN_BASE_UP ping=$WAN_BASE_PING cont=$WAN_BASE_CONT capped=$WAN_BASE_CAPPED timeout=${WAN_BASE_TIMEOUT:-0} cap_down=$WAN_DOWN_CAP cap_up=$WAN_UP_CAP source=$WAN_SOURCE line=$LINE_MBPS($LINE_SOURCE) dref_eff=$DREF_EFF"
    wan_snapshot_write 0 0 0
    return 0
}

WAN_OVERRIDE_MBPS=0; WAN_OVERRIDE_DOWN_MBPS=0; WAN_OVERRIDE_UP_MBPS=0; WAN_ESTIMATE=0; WAN_CAP=0; WAN_DOWN_CAP=0; WAN_UP_CAP=0; WAN_SOURCE=none; WAN_CONFIDENCE=low; WAN_OBSERVER=unsupported; WAN_DEVICE=; WAN_PROBE_OK=0
WAN_PATH=unverified; WAN_PATH_NOTE=not_run; WAN_EXIT_IP=; WAN_BASE_STATE=not_run; WAN_BASE_DOWN=0; WAN_BASE_UP=0; WAN_BASE_PING=0; WAN_BASE_PROVIDER=; WAN_BASE_SERVER=; WAN_BASE_CONT=0; WAN_BASE_CAPPED=0; WAN_BASE_TIMEOUT=0; WAN_BASE_ATTEMPTS=0; WAN_BASE_MS=0; WAN_OTHER_PEAK=0; LINE_MBPS=0; LINE_SOURCE=none; DREF_EFF=0; WAN_OVERRIDE_MBPS=0
WAN_ADMISSION_TIMEOUTS=0; WAN_WAIT_T0=0; WAN_WAIT_LAST=0; WAN_WAIT_TIMEOUT=${PWB_WAN_WAIT_TIMEOUT:-300}; WAN_SHARE=0.9
WAN_OBS_T=0; WAN_OBS_RX=0; WAN_OBS_TX=0; WAN_TOTAL_DOWN=0; WAN_TOTAL_UP=0; WAN_OTHER_DOWN=0; WAN_OTHER_UP=0
WAN_PAUSE_EVENTS=0; WAN_PAUSED_MS=0; WAN_LIMITED_NODES=0; WAN_ADMISSION_WAITS=0; WAN_ADMISSION_WAIT_MS=0; WAN_ADMISSION_WAITING=0; WAN_ADMISSION_PREV_WAITING=0; WAN_ACTIVE_DOWN=0; WAN_ACTIVE_UP=0; WAN_LOW_TICKS=0; WAN_LAST_CHANGE=$(date +%s); WAN_ESTIMATED=0
: > "$WORK/wan-limited"
WAN_PEAK=0; MID_RESOURCE_ACTION=none; FULL_RESOURCE_ACTION=none; MID_STREAMS_USED=0; STREAMS_USED=0

# Real WAN byte counters at start/end (all traffic on the WAN device, not only pwbench) and a fresh Gemini diagnostic file.
CNT_DEV=$(detect_wan_device 2>/dev/null || true); CNT0=$(wan_counters_read "$CNT_DEV" 2>/dev/null || true)
: > "${PWB_GEMINI_DIAG:-/tmp/pwbench-gemini.diag}" 2>/dev/null
log "pwbench start run=$RUN_ID mode=$MODE nodes=$TOTAL samples=$SAMPLES streams=$STREAMS parallel=$PARALLEL_NODES max_streams=$MAX_TOTAL_STREAMS"
if [ "$DIRECT" -eq 0 ]; then
    t0=$(now_ms); write_state running "$RUN_ID" "$MODE" "$TOTAL" 0 0 0 0 probe "probing nodes concurrently"; write_progress probe 0 "$TOTAL" 0 0 0 "" 0
    run_stage probe "$NL" "$QUICK" "$TOTAL" || { echo "ERROR: $FATAL_MSG" >&2; write_state error "$RUN_ID" "$MODE" "$TOTAL" 0 0 0 0 cleanup "$FATAL_MSG"; exit 12; }
    T_PROBE_MS=$(( $(now_ms) - t0 ))
fi
if [ -f "$CANCEL" ]; then on_term; fi

if [ "$MODE" != quick ]; then
    resource_adjust; MID_RESOURCE_ACTION=$RESOURCE_ACTION; MID_STREAMS_USED=$EFFECTIVE_MID_STREAMS; STREAMS_USED=$EFFECTIVE_STREAMS
    if [ "$DIRECT" -eq 1 ]; then cp "$NL" "$NLF"
    else awk -F '\t' 'NR>1 && $6=="OK" {printf "%08.1f\t%s\n",$7,$1}' "$QUICK" | sort -r | head -n "$MID_TOP" | cut -f2 > "$NLF"; fi
    mid_total=$(wc -l < "$NLF" | tr -d ' ')
    if [ "$WAN_ESTIMATED" -eq 0 ] && [ "$mid_total" -gt 0 ]; then
        t0=$(now_ms); estimate_wan; wrc=$?
        if [ "$wrc" -eq 2 ]; then write_state error "$RUN_ID" "$MODE" "$TOTAL" 0 0 0 0 cleanup "WAN probe cleanup failed"; exit 12; fi
        if [ "$WAN_AWARE" = 1 ]; then
            # Require capacity only for directions that this run will actually
            # transfer. In particular, a zero-byte upload must not make an
            # otherwise valid download-only run fail closed in direction=both.
            _need_down=0; _need_up=0
            if [ "$WAN_DIRECTION" != upload ] && { [ "${EFFECTIVE_MID_STREAMS:-0}" -gt 0 ] || { [ "${EFFECTIVE_STREAMS:-0}" -gt 0 ] && [ "$DLB" -gt 0 ]; }; }; then
                _need_down=1
            fi
            if [ "$WAN_DIRECTION" != download ] && [ "$MODE" = full ] && [ "${EFFECTIVE_STREAMS:-0}" -gt 0 ] && [ "$UPB" -gt 0 ]; then
                _need_up=1
            fi
            _have_down=0; _have_up=0
            awk -v x="$WAN_DOWN_CAP" -v y="$WAN_DOWN_LIMIT" 'BEGIN{exit !((x+0)>0||(y+0)>0)}' && _have_down=1
            awk -v x="$WAN_UP_CAP" -v y="$WAN_UP_LIMIT" 'BEGIN{exit !((x+0)>0||(y+0)>0)}' && _have_up=1
            if { [ "$_need_down" = 1 ] && [ "$_have_down" = 0 ]; } || { [ "$_need_up" = 1 ] && [ "$_have_up" = 0 ]; }; then
                log "WAN admission blocked: no valid Baseline or temporary manual capacity for required direction(s)"
                write_state error "$RUN_ID" "$MODE" "$TOTAL" 0 0 0 0 wan "ظرفیت معتبر WAN موجود نیست؛ Baseline ناموفق بود. مقدار موقت دستی وارد کنید یا مسیر مستقیم را اصلاح کنید."
                exit 12
            fi
        fi
        T_WAN_MS=$(( $(now_ms) - t0 )); WAN_ESTIMATED=1
    fi
    if [ "$EFFECTIVE_MID_STREAMS" -gt 0 ] && [ "$mid_total" -gt 0 ] && [ "$DIRECT" -eq 0 ]; then
        export PWB_QUICK_FILE="$QUICK"
        t0=$(now_ms); run_stage mid "$NLF" "$MID" "$mid_total" || { echo "ERROR: $FATAL_MSG" >&2; write_state error "$RUN_ID" "$MODE" "$TOTAL" 0 0 0 0 cleanup "$FATAL_MSG"; exit 12; }; T_MID_MS=$(( $(now_ms) - t0 ))
    fi
    if [ "$DIRECT" -eq 1 ]; then cp "$NL" "$NLF"
    elif [ -f "$MID" ]; then awk -F '\t' 'NR>1 && $6=="OK" && $16+0>0 && $34 !~ /(^|,)speed(,|$)/ {printf "%012.2f\t%012.2f\t%s\n",$16+0,-$12,$1}' "$MID" | sort -r | head -n "$TOPN" | cut -f3 > "$NLF.full"; mv "$NLF.full" "$NLF"
    else : > "$NLF"; fi
    resource_adjust; FULL_RESOURCE_ACTION=$RESOURCE_ACTION; STREAMS_USED=$EFFECTIVE_STREAMS
    [ "$EFFECTIVE_STREAMS" -eq 0 ] && { : > "$NLF"; log "resource guard: full stage skipped"; }
    full_total=$(wc -l < "$NLF" | tr -d ' ')
    if [ "$full_total" -gt 0 ]; then
        t0=$(now_ms); run_stage full "$NLF" "$FULL" "$full_total" || { echo "ERROR: $FATAL_MSG" >&2; write_state error "$RUN_ID" "$MODE" "$TOTAL" 0 0 0 0 cleanup "$FATAL_MSG"; exit 12; }; T_FULL_MS=$(( $(now_ms) - t0 ))
        for measured in "$MID" "$FULL"; do
            [ -f "$measured" ] || continue
            paused_ms=$(awk -F '\t' 'FNR>1{s+=$30}END{printf "%.0f",s}' "$measured")
            WAN_PAUSED_MS=$((WAN_PAUSED_MS + paused_ms))
        done
    fi
fi
[ -f "$CANCEL" ] && on_term

FINAL="$WORK/final.tsv"; : > "$FINAL"
if [ -f "$QUICK" ]; then ids="$QUICK"; else ids="$NL"; fi
while IFS= read -r line; do
    [ "$line" = "$HEADER" ] && continue
    id=$(printf '%s\n' "$line" | cut -f1); [ -n "$id" ] || continue
    row=""
    for f in "$FULL" "$MID" "$QUICK"; do [ -f "$f" ] && row=$(awk -F '\t' -v id="$id" 'NR>1&&$1==id{print;exit}' "$f") && [ -n "$row" ] && break; done
    [ -n "$row" ] || continue
    printf '%s\t%s\n' "$id" "$(printf '%s\n' "$row" | cut -f6)" >> "$FINAL"
done < "$ids"
TESTED=$(wc -l < "$FINAL" | tr -d ' '); C_OK=$(awk -F '\t' '$2=="OK"{n++}END{print n+0}' "$FINAL"); C_UNST=$(awk -F '\t' '$2=="UNSTABLE"{n++}END{print n+0}' "$FINAL"); C_DEAD=$((TESTED - C_OK - C_UNST))
FULL_CNT=$(count_rows "$FULL"); MID_CNT=$(count_rows "$MID")
BEST=$(awk -F '\t' 'NR>1&&$6=="OK"&&$34 !~ /(^|,)speed(,|$)/&&$7+0>m{m=$7;b=$1}END{print b}' "$FULL" 2>/dev/null); BEST_SCORE=$(awk -F '\t' 'NR>1&&$6=="OK"&&$34 !~ /(^|,)speed(,|$)/&&$7+0>m{m=$7}END{printf "%.1f",m+0}' "$FULL" 2>/dev/null)

VALIDITY_FLAGS=""; SCORE=100; WAN_WIDE_FAILURE=0; FAILURE_RATIO=0
# Run-level speed validity counts only transfers whose MEASUREMENT failed. A node that is too slow, never
# connects or never answers an upload keeps its own per-node `speed` flag (it is not ranked) but does not make
# the whole run less trustworthy. Older runs without diagnostics fall back to counting flagged rows.
SPEED_ROWS=0; SPEED_INVALID_CNT=0; SPEED_NODESIDE_CNT=0
if [ -s "$WORK/transfer-diagnostics.tsv" ]; then
    set -- $(pwb_speed_invalid_summary "$WORK/transfer-diagnostics.tsv")
    SPEED_ROWS=${1:-0}; SPEED_INVALID_CNT=${2:-0}; SPEED_NODESIDE_CNT=${3:-0}
else
    for speed_file in "$MID" "$FULL"; do
        [ -f "$speed_file" ] || continue
        speed_rows=$(awk -F '\t' 'NR>1 {n++} END {print n+0}' "$speed_file")
        speed_bad=$(awk -F '\t' 'NR>1 && $34 ~ /(^|,)speed(,|$)/ {n++} END {print n+0}' "$speed_file")
        SPEED_ROWS=$((SPEED_ROWS + speed_rows)); SPEED_INVALID_CNT=$((SPEED_INVALID_CNT + speed_bad))
    done
fi
if [ "$MODE" = quick ]; then VALIDITY_SCOPE=connection_only; else VALIDITY_SCOPE=speed; [ "$FULL_CNT" -gt 1 ] && VALIDITY_SCOPE=comparative; fi
if [ "$TESTED" -gt 0 ]; then
    FAILURE_RATIO=$(awk -v a="$((C_DEAD + C_UNST))" -v n="$TESTED" 'BEGIN {printf "%.2f",a/n}')
fi
if [ "$TESTED" -ge 2 ] && [ $((C_DEAD + C_UNST)) -ge 2 ] && awk -v r="$FAILURE_RATIO" 'BEGIN {exit !(r>=0.75)}'; then WAN_WIDE_FAILURE=1; fi
if [ "$WAN_WIDE_FAILURE" -eq 1 ] || [ "$WAN_PAUSE_EVENTS" -gt 0 ] || [ "$WAN_LIMITED_NODES" -ge 2 ]; then VALIDITY_FLAGS="${VALIDITY_FLAGS}wan,"; SCORE=$((SCORE - 30)); fi
if [ "$SPEED_INVALID_CNT" -gt 0 ]; then VALIDITY_FLAGS="${VALIDITY_FLAGS}speed,"; SCORE=$((SCORE - $(pwb_speed_penalty "$SPEED_ROWS" "$SPEED_INVALID_CNT"))); fi
if { [ "$CPU_OVER85" -ge 3 ] && [ "$CPU_SAMPLES" -gt 0 ]; } || { [ "$MEM_MIN" != unsupported ] && [ "$MEM_MIN" -lt 12288 ]; } || { [ "$TEMP_MAX" != unsupported ] && awk -v t="$TEMP_MAX" 'BEGIN {exit !(t>=80)}'; } || [ "$RESOURCE_ACTION" != none ]; then VALIDITY_FLAGS="${VALIDITY_FLAGS}router,"; SCORE=$((SCORE - 30)); fi
if [ "$MODE" != quick ] && { [ "$FULL_CNT" -eq 0 ] || [ "$(awk -F '\t' 'NR>1&&$16+0>0{n++}END{print n+0}' "$FULL")" -eq 0 ]; }; then VALIDITY_FLAGS="${VALIDITY_FLAGS}insufficient,"; SCORE=$((SCORE - 35)); fi
[ "$WAN_CONFIDENCE" = low ] && [ "$WAN_AWARE" = 1 ] && [ "$MODE" != quick ] && { VALIDITY_FLAGS="${VALIDITY_FLAGS}low_confidence,"; SCORE=$((SCORE - 10)); }
# Dead or unstable nodes are expected with public configs and say nothing about whether the other nodes were
# measured correctly, so they no longer lower the run validity (D-021). Widespread failure still sets `wan`.
case "$VALIDITY_FLAGS" in *wan*router*|*router*wan*) SCORE=$((SCORE - 10)) ;; esac
VALIDITY_FLAGS=${VALIDITY_FLAGS%,}; [ -n "$VALIDITY_FLAGS" ] || VALIDITY_FLAGS=none
[ "$SCORE" -lt 0 ] && SCORE=0
if [ "$SCORE" -ge 80 ]; then VALIDITY_CLASS=valid; elif [ "$SCORE" -ge 60 ]; then VALIDITY_CLASS=usable_with_caveats; elif [ "$SCORE" -ge 40 ]; then VALIDITY_CLASS=impaired; else VALIDITY_CLASS=inconclusive; fi
if [ "$MID_RESOURCE_ACTION" = skip-heavy-low-ram ] || [ "$FULL_RESOURCE_ACTION" = skip-heavy-low-ram ]; then RESOURCE_SUMMARY=skip-heavy-low-ram
elif [ "$MID_RESOURCE_ACTION" = none ] && [ "$FULL_RESOURCE_ACTION" = none ]; then RESOURCE_SUMMARY=none
else RESOURCE_SUMMARY="mid:$MID_RESOURCE_ACTION,full:$FULL_RESOURCE_ACTION"; fi
if [ "$FREQ_SAMPLES" -gt 0 ]; then FREQ_AVG=$((FREQ_SUM / FREQ_SAMPLES)); else FREQ_AVG=unsupported; fi
if [ "$CPU_SAMPLES" -gt 0 ]; then CPU_AVG=$(awk -v s="$CPU_SUM" -v n="$CPU_SAMPLES" 'BEGIN {printf "%.1f",s/n}'); else CPU_AVG=unsupported; fi
CNT_RX=0; CNT_TX=0
if [ -n "$CNT0" ]; then
    CNT1=$(wan_counters_read "$CNT_DEV" 2>/dev/null || true)
    if [ -n "$CNT1" ]; then
        set -- $CNT0 $CNT1
        CNT_RX=$(awk -v a="$1" -v b="$3" 'BEGIN {d=b-a; if(d<0)d=0; printf "%.0f",d}'); CNT_TX=$(awk -v a="$2" -v b="$4" 'BEGIN {d=b-a; if(d<0)d=0; printf "%.0f",d}')
    fi
fi
FIN_TS=$(date +%s)
{
    echo "run=$RUN_ID"; echo "router=$ROUTER_ID"; echo "host=$ROUTER_LABEL"; echo "source=local"; echo "mode=$MODE"; echo "result_schema=2"
    echo "total=$TOTAL"; echo "tested=$TESTED"; echo "ok=$C_OK"; echo "dead=$C_DEAD"; echo "unstable=$C_UNST"
    echo "selected_nodes=$SELECTED_COUNT"; echo "valid_nodes=$TOTAL"; echo "excluded_nodes=$EXCLUDED_COUNT"
    diag_rows=$(awk 'END {if (NR > 1) print NR-1; else print 0}' "$WORK/transfer-diagnostics.tsv")
    diag_errors=$(awk 'END {if (NR > 1) print NR-1; else print 0}' "$WORK/transfer-errors.tsv")
    diag_partials=$(awk -F '\t' 'NR>1{s+=$7}END{print s+0}' "$WORK/transfer-diagnostics.tsv")
    diag_invalid=$(awk -F '\t' 'NR>1{s+=$8}END{print s+0}' "$WORK/transfer-diagnostics.tsv")
    diag_wait=$(awk -F '\t' 'NR>1{s+=$12}END{print s+0}' "$WORK/transfer-diagnostics.tsv")
    diag_spawn=$(awk -F '\t' 'NR>1{s+=$13}END{print s+0}' "$WORK/transfer-diagnostics.tsv")
    diag_agg=$(awk -F '\t' 'NR>1{if($14+0!=0)n++}END{print n+0}' "$WORK/transfer-diagnostics.tsv")
    diag_reason=$(awk -F '\t' 'NR>1 && $15!="none"{n++}END{print n+0}' "$WORK/transfer-diagnostics.tsv")
    echo "transfer_diag_rows=$diag_rows"; echo "transfer_partial_samples=$diag_partials"; echo "transfer_invalid_samples=$diag_invalid"; echo "transfer_error_rows=$diag_errors"
    echo "transfer_wait_failures=$diag_wait"; echo "transfer_spawn_missing_rows=$diag_spawn"; echo "transfer_aggregate_failures=$diag_agg"; echo "transfer_reason_rows=$diag_reason"
    # Payload bytes the transfers really moved (completed samples plus the partial bytes of failed ones), per direction.
    dbd=$(awk -F '\t' 'NR>1 && $3=="down"{s+=$5}END{printf "%.0f",s}' "$WORK/transfer-diagnostics.tsv"); dbu=$(awk -F '\t' 'NR>1 && $3=="up"{s+=$5}END{printf "%.0f",s}' "$WORK/transfer-diagnostics.tsv")
    ebd=$(awk -F '\t' 'NR>1 && $3=="down"{s+=$7}END{printf "%.0f",s}' "$WORK/transfer-errors.tsv"); ebu=$(awk -F '\t' 'NR>1 && $3=="up"{s+=$7}END{printf "%.0f",s}' "$WORK/transfer-errors.tsv")
    echo "data_down_bytes=$((dbd + ebd))"; echo "data_up_bytes=$((dbu + ebu))"; echo "data_total_bytes=$((dbd + ebd + dbu + ebu))"
    echo "wan_rx_bytes=$CNT_RX"; echo "wan_tx_bytes=$CNT_TX"; echo "transfer_timeout_sec=$TRANSFER_TIMEOUT"
    diag_i=0
    while IFS="$(printf '\t')" read -r dn ds dk dr da dsa dp di de dc df dw dm dar dir dsv dao dae; do
        [ "$dn" = node ] && continue
        diag_i=$((diag_i + 1))
        echo "transfer_diag_$diag_i=$dn,$ds,$dk,$dr,$da,$dsa,$dp,$di,$de,$dc,$df,$dw,$dm,$dar,$dir,$dsv,$dao,$dae"
    done < "$WORK/transfer-diagnostics.tsv"
    err_i=0
    while IFS="$(printf '\t')" read -r en es ek ei er ec eg et; do
        [ "$en" = node ] && continue
        err_i=$((err_i + 1))
        echo "transfer_error_$err_i=$en,$es,$ek,$ei,$er,$ec,$eg,$et"
    done < "$WORK/transfer-errors.tsv"
    echo "quick_ok=$(count_status "$QUICK" OK)"; echo "quick_dead=$(count_status "$QUICK" DEAD)"; echo "quick_unstable=$(count_status "$QUICK" UNSTABLE)"; echo "quick_start_fail=$(count_status "$QUICK" START_FAIL)"
    echo "full=$FULL_CNT"; echo "full_ok=$(count_status "$FULL" OK)"; echo "full_dead=$(count_status "$FULL" DEAD)"; echo "full_unstable=$(count_status "$FULL" UNSTABLE)"; echo "full_start_fail=$(count_status "$FULL" START_FAIL)"
    echo "top=$TOPN"; echo "full_top=$TOPN"; echo "mid_top=$MID_TOP"; echo "mid_streams=$MID_STREAMS"; echo "mid_mb=$MID_MB"; echo "mid=$MID_CNT"
    echo "mid_ok=$(count_status "$MID" OK)"; echo "mid_dead=$(count_status "$MID" DEAD)"; echo "mid_unstable=$(count_status "$MID" UNSTABLE)"; echo "mid_start_fail=$(count_status "$MID" START_FAIL)"
    echo "node_timeouts=$NODE_TIMEOUTS"
    echo "parallel_nodes=$PARALLEL_NODES"; echo "max_total_streams=$MAX_TOTAL_STREAMS"; echo "node_streams=$NODE_STREAMS"
    echo "wan_aware=$WAN_AWARE"; echo "wan_target_mbps=$WAN_TARGET"; echo "wan_headroom_pct=$WAN_HEADROOM"; echo "wan_known_mbps=$WAN_KNOWN"; echo "wan_estimate_mbps=$(wan_meta_num "$WAN_ESTIMATE")"; echo "wan_source=$WAN_SOURCE"; echo "wan_confidence=$WAN_CONFIDENCE"; echo "wan_cap_mbps=$(wan_meta_num "$WAN_CAP")"; echo "wan_observer=$WAN_OBSERVER"; echo "wan_device=${WAN_DEVICE:-}"; echo "wan_probe_ok=${WAN_PROBE_OK:-0}"; echo "wan_direction=$WAN_DIRECTION"; echo "wan_down_limit_mbps=$WAN_DOWN_LIMIT"; echo "wan_up_limit_mbps=$WAN_UP_LIMIT"; echo "wan_admission_waits=$WAN_ADMISSION_WAITS"; echo "wan_admission_wait_ms=$WAN_ADMISSION_WAIT_MS"; echo "parallel_mode=$PARALLEL_MODE"; echo "parallel_effective_peak=$PARALLEL_EFFECTIVE_PEAK"; echo "wan_peak_mbps=$WAN_PEAK"; echo "wan_pause_events=$WAN_PAUSE_EVENTS"; echo "wan_paused_ms=$WAN_PAUSED_MS"; echo "wan_limited_nodes=$WAN_LIMITED_NODES"
    echo "config_version=4"; echo "wan_base_state=$WAN_BASE_STATE"; echo "wan_base_down_mbps=$(wan_meta_num "$WAN_BASE_DOWN")"; echo "wan_base_up_mbps=$(wan_meta_num "$WAN_BASE_UP")"; echo "wan_base_ping_ms=$(wan_meta_num "$WAN_BASE_PING")"
    echo "wan_base_cached=${WAN_BASE_CACHED:-0}"; echo "wan_base_provider=${WAN_BASE_PROVIDER:-none}"; echo "wan_base_server=${WAN_BASE_SERVER:-none}"; echo "wan_base_contaminated=$WAN_BASE_CONT"; echo "wan_base_capped=$WAN_BASE_CAPPED"; echo "wan_base_timeout=${WAN_BASE_TIMEOUT:-0}"; echo "wan_base_attempts=$WAN_BASE_ATTEMPTS"; echo "wan_base_ms=$WAN_BASE_MS"; echo "line_mbps=$(wan_meta_num "$LINE_MBPS")"; echo "line_source=$LINE_SOURCE"; echo "dref_effective=$DREF_EFF"; echo "score_method=$([ "$DREF_EFF" -gt 0 ] && echo baseline-normalized || echo latency-reliability-only)"; echo "wan_override_mbps=${WAN_OVERRIDE_MBPS:-0}"; echo "wan_override_down_mbps=${WAN_OVERRIDE_DOWN_MBPS:-0}"; echo "wan_override_up_mbps=${WAN_OVERRIDE_UP_MBPS:-0}"
    echo "wan_path=$WAN_PATH"; echo "wan_path_note=$WAN_PATH_NOTE"; echo "wan_down_cap_mbps=$(wan_meta_num "$WAN_DOWN_CAP")"; echo "wan_up_cap_mbps=$(wan_meta_num "$WAN_UP_CAP")"; echo "wan_other_peak_mbps=$WAN_OTHER_PEAK"; echo "wan_admission_timeouts=$WAN_ADMISSION_TIMEOUTS"
    echo "router_cpu_avg_pct=$CPU_AVG"; echo "router_cpu_max_pct=$CPU_MAX"; echo "router_cpu_over85_samples=$CPU_OVER85"; echo "router_mem_min_kb=$MEM_MIN"; echo "router_temp_max_c=$TEMP_MAX"; echo "router_freq_avg_khz=$FREQ_AVG"
    echo "t_probe_ms=$T_PROBE_MS"; echo "t_wan_ms=$T_WAN_MS"; echo "t_mid_ms=$T_MID_MS"; echo "t_full_ms=$T_FULL_MS"; echo "t_publish_ms=$T_PUBLISH_MS"; echo "clock_precision=milliseconds"
    echo "validity_score=$SCORE"; echo "validity_class=$VALIDITY_CLASS"; echo "validity_flags=$VALIDITY_FLAGS"; echo "validity_scope=$VALIDITY_SCOPE"
    echo "mem_available_kb=$MEM_AVAIL_KB"; echo "disk_available_kb=$DISK_AVAIL_KB"; echo "mid_streams_effective=$MID_STREAMS_USED"; echo "streams_effective=$STREAMS_USED"; echo "resource_action=$RESOURCE_SUMMARY"; echo "mid_resource_action=$MID_RESOURCE_ACTION"; echo "full_resource_action=$FULL_RESOURCE_ACTION"
    echo "bufferbloat=$BLOAT_ENABLED"; if [ "$MODE" = full ] && [ "$UPB" -gt 0 ]; then echo upload_enabled=1; else echo upload_enabled=0; fi
    echo "samples=$SAMPLES"; echo "dref=$DREF"; echo "streams=$STREAMS"; echo "dl_bytes=$DLB"; echo "sites=$SITES"; echo "best=$BEST"; echo "best_score=$BEST_SCORE"; echo "started=$START_TS"; echo "finished=$FIN_TS"; echo "elapsed=$((FIN_TS - START_TS))"
} > "$META.tmp"; mv "$META.tmp" "$META"

# Stable node identity: survives subscription updates that change the node id or name.
# Hash of type|protocol|address|port|transport|uuid-or-username (never the password).
update_fingerprints() {
    command -v uci >/dev/null 2>&1 && command -v md5sum >/dev/null 2>&1 || return 0
    [ -s "$FINAL" ] || return 0
    FPFILE=${PWB_FP_FILE:-$BASE/node-fp.tsv}; fpnew="$WORK/fp.new"; : > "$fpnew"; fpnow=$(date +%s)
    for fid in $(cut -f1 "$FINAL"); do
        case "$fid" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
        fpraw=$(uci -q show "passwall2.$fid" 2>/dev/null) || continue
        [ -n "$fpraw" ] || continue
        fpkv=$(printf '%s\n' "$fpraw" | awk -F"'" -v id="$fid" '{k=$1; sub(/^.*\./,"",k); sub(/=$/,"",k); if(k=="type"||k=="protocol"||k=="address"||k=="port"||k=="transport"||k=="uuid"||k=="username"||k=="remarks")v[k]=$2} END{printf "%s|%s|%s|%s|%s|%s\t%s\t%s", v["type"],v["protocol"],v["address"],v["port"],v["transport"],(v["uuid"]!=""?v["uuid"]:v["username"]),v["remarks"],v["protocol"]}')
        fpsrc=${fpkv%%$(printf '\t')*}; fprest=${fpkv#*$(printf '\t')}
        [ "$fpsrc" != "|||||" ] || continue
        fphash=$(printf '%s' "$fpsrc" | md5sum | cut -c1-16)
        printf '%s\t%s\t%s\t%s\n' "$fphash" "$fid" "$(printf '%s' "$fprest" | tr '\t\r\n' '   ')" "$fpnow" >> "$fpnew"
    done
    [ -s "$fpnew" ] || return 0
    { [ -f "$FPFILE" ] && awk -F '\t' 'NR==FNR{n[$1]=1;next} !($1 in n)' "$fpnew" "$FPFILE"; cat "$fpnew"; } | tail -n 5000 > "$WORK/fp.merged" 2>/dev/null && mv "$WORK/fp.merged" "$FPFILE"
    return 0
}

update_fingerprints || true
publish_start=$(now_ms); : > "$WORK/published"
for result in "$QUICK" "$MID" "$FULL"; do
    [ -f "$result" ] || continue
    mv "$result" "$OUT/" || { while IFS= read -r p; do rm -f "$p"; done < "$WORK/published"; write_state error "$RUN_ID" "$MODE" "$TOTAL" "$TESTED" "$C_OK" "$C_DEAD" "$C_UNST" publish "cannot publish TSV"; exit 11; }
    printf '%s\n' "$OUT/${result##*/}" >> "$WORK/published"
done
mv "$META" "$OUT/$RUN_ID.meta" || { while IFS= read -r p; do rm -f "$p"; done < "$WORK/published"; write_state error "$RUN_ID" "$MODE" "$TOTAL" "$TESTED" "$C_OK" "$C_DEAD" "$C_UNST" publish "cannot publish metadata"; exit 11; }
T_PUBLISH_MS=$(( $(now_ms) - publish_start ))
awk -F= -v t="$T_PUBLISH_MS" '$1 != "t_publish_ms" {print}' "$OUT/$RUN_ID.meta" > "$WORK/meta.timing"
printf 't_publish_ms=%s\n' "$T_PUBLISH_MS" >> "$WORK/meta.timing"
mv "$WORK/meta.timing" "$OUT/$RUN_ID.meta"
if [ -x "$BASE/notify.sh" ]; then "$BASE/notify.sh" "$RUN_ID" 7>&- 8>&- 9>&- >/dev/null 2>&1 & fi
write_state completed "$RUN_ID" "$MODE" "$TOTAL" "$TESTED" "$C_OK" "$C_DEAD" "$C_UNST" done "completed"; write_progress done "$TESTED" "$TOTAL" "$C_OK" "$C_DEAD" "$C_UNST" "" "$FULL_CNT"
log "finished ok=$C_OK dead=$C_DEAD unstable=$C_UNST full=$FULL_CNT best=$BEST validity=$VALIDITY_CLASS"

KEEP=$(config_value keep_runs); case "$KEEP" in ''|*[!0-9]*) KEEP=20 ;; esac; [ "$KEEP" -ge 1 ] || KEEP=20; [ "$KEEP" -gt 200 ] && KEEP=200
KEEP_DAYS=$(config_value keep_days); case "$KEEP_DAYS" in ''|*[!0-9]*) KEEP_DAYS=0 ;; esac
ls -1t "$OUT"/*.meta 2>/dev/null | tail -n +$((KEEP + 1)) | while IFS= read -r old; do tag=${old%.meta}; rm -f "$old" "$tag".quick.tsv "$tag".mid.tsv "$tag".full.tsv; done
if [ "$KEEP_DAYS" -gt 0 ]; then now=$(date +%s); limit=$((KEEP_DAYS * 86400)); for m in "$OUT"/*.meta; do [ -f "$m" ] || continue; mt=$(file_mtime "$m"); [ -n "$mt" ] || continue; [ $((now - mt)) -le "$limit" ] || { tag=${m%.meta}; rm -f "$m" "$tag".quick.tsv "$tag".mid.tsv "$tag".full.tsv; }; done; fi
exit 0
