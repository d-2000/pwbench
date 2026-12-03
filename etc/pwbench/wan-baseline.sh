#!/bin/sh
# pwbench 2.5.3-r5 — standalone WAN Baseline runner (no node benchmark)
PATH=${PWB_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}
umask 077
BASE=${PWB_BASE:-/etc/pwbench}; RUN=${PWB_RUN:-/tmp/pwbench}
STATE="$BASE/wan-baseline-report"; LOG="$RUN/wan-baseline.log"
LOCK=${PWB_LIFECYCLE_LOCK:-/var/lock/pwbench.lock}
[ "$(id -u)" = 0 ] || exit 2
mkdir -p "$RUN" || exit 2; chmod 700 "$RUN"
[ ! -L "$LOCK" ] || exit 3
mkdir -p "${LOCK%/*}" 2>/dev/null || true
exec 7>>"$LOCK" || exit 3
flock -n 7 || { printf 'state=busy\nupdated=%s\nreason=benchmark_running\n' "$(date +%s)" > "$STATE"; exit 4; }
now_ms() { if [ -r /proc/uptime ]; then awk '{printf "%.0f",$1*1000}' /proc/uptime; else echo $(( $(date +%s)*1000 )); fi; }
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG"; }
detect_wan_device() {
  command -v ubus >/dev/null 2>&1 || return 1
  _j=$(ubus call network.interface.wan status 2>/dev/null) || return 1
  case "$_j" in *'"up": true'*) ;; *) return 1 ;; esac
  if command -v jsonfilter >/dev/null 2>&1; then printf '%s\n' "$_j" | jsonfilter -e '@.l3_device' 2>/dev/null | head -n1
  else printf '%s\n' "$_j" | sed -n 's/.*"l3_device"[[:space:]]*:[[:space:]]*"\([^" ]*\)".*/\1/p' | head -n1; fi
}
write_state() {
  _tmp="$STATE.tmp.$$"
  { echo "state=$1"; echo "updated=$(date +%s)"; echo "started=$STARTED"; echo "finished=$(date +%s)"; echo "provider=${WAN_BASE_PROVIDER:-none}"; echo "server=${WAN_BASE_SERVER:-none}"; echo "device=${WAN_DEVICE:-none}"; echo "path=${WAN_PATH:-unverified}"; echo "path_note=${WAN_PATH_NOTE:-unknown}"; echo "probe_ok=${WAN_PROBE_OK:-0}"; echo "base_state=${WAN_BASE_STATE:-failed}"; echo "down_mbps=${WAN_BASE_DOWN:-0}"; echo "up_mbps=${WAN_BASE_UP:-0}"; echo "ping_ms=${WAN_BASE_PING:-0}"; echo "contaminated=${WAN_BASE_CONT:-0}"; echo "capped=${WAN_BASE_CAPPED:-0}"; echo "timeout=${WAN_BASE_TIMEOUT:-0}"; echo "duration_ms=${WAN_BASE_MS:-0}"; echo "attempts=${WAN_BASE_ATTEMPTS:-0}"; echo "reason=${WAN_PATH_NOTE:-unknown}"; echo "cached=${WAN_BASE_CACHED:-0}"; } > "$_tmp" && chmod 600 "$_tmp" && mv -f "$_tmp" "$STATE"
}
STARTED=$(date +%s); : > "$LOG"
printf 'state=running\nupdated=%s\nstarted=%s\nphase=direct-proof\n' "$STARTED" "$STARTED" > "$STATE.tmp.$$"; chmod 600 "$STATE.tmp.$$"; mv -f "$STATE.tmp.$$" "$STATE"
BASE="$BASE" WORK="$RUN/wan-baseline-work.$$" QUICK="$RUN" WAN_PROBE_IP=1.1.1.1 TRACE_URL=https://www.cloudflare.com/cdn-cgi/trace WAN_DEVICE= WAN_HEADROOM=20 WAN_SYS=/sys/class/net
mkdir -m 700 "$WORK" || exit 3
. "$BASE/wan.sh" || { echo 'state=failed' > "$STATE"; exit 5; }
WAN_HEADROOM=$(sed -n 's/^wan_headroom_pct=//p' "$BASE/config" 2>/dev/null | head -n1); [ -n "$WAN_HEADROOM" ] || WAN_HEADROOM=20
PWB_WAN_FORCE=${PWB_WAN_FORCE:-1}
export PWB_WAN_FORCE
wan_baseline
wan_compute_caps
wan_history_append "manual-$(date +%Y%m%d_%H%M%S)"
if [ "$WAN_BASE_STATE" = measured ] && [ "$WAN_PATH" = verified ]; then write_state complete
else write_state failed; fi
rm -rf "$WORK"
exit 0
