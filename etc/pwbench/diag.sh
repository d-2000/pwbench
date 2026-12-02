#!/bin/sh
# pwbench diag — read-only, redacted diagnostic report written to stdout.
# Usage: diag.sh
# Collects router, PassWall2 and pwbench state so a problem can be reported
# without running dozens of SSH commands. It never changes any setting, never
# starts a benchmark, and removes URLs, tokens, passwords, UUIDs and public IPs.
PATH=${PWB_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}
umask 077

BASE=${PWB_BASE:-/etc/pwbench}
RUN=${PWB_RUN:-/tmp/pwbench}
LOCK=${PWB_LIFECYCLE_LOCK:-/var/lock/pwbench.lock}
PWLOG=${PWB_PASSWALL_LOG:-/tmp/log/passwall2.log}
PROC=${PWB_PROC:-/proc}
CRON=${PWB_CRON:-/etc/crontabs/root}
CTRL=${PWB_CTRL:-/usr/lib/lua/luci/controller}
VIEW=${PWB_VIEW:-/usr/lib/lua/luci/view/pwbench}
APPSH=${PWB_APPSH:-/usr/share/passwall2/app.sh}
INIT=${PWB_PASSWALL_INIT:-/etc/init.d/passwall2}
NETTEST=${PWB_NETTEST:-1}
SCRIPTS='engine.sh worker.sh transfer-metrics.sh wan.sh runner.sh exitip.sh schedule.sh notify.sh rollback.sh uninstall.sh activate.sh subupdate.sh diag.sh'

WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/pwbench-diag.XXXXXX") || { echo "ERROR: cannot create work directory" >&2; exit 1; }
BODY="$WORKDIR/body"; CHECKS="$WORKDIR/checks"
: > "$BODY"; : > "$CHECKS"
cleanup() { rm -rf "$WORKDIR"; }
trap cleanup EXIT
trap 'exit 143' HUP INT TERM

have() { command -v "$1" >/dev/null 2>&1; }
# timeout wrapper that still works if the applet is missing
tmo() { _s=$1; shift; if have timeout; then timeout "$_s" "$@"; else "$@"; fi; }

mask_ip() {
    awk '
    function priv(a, b) { return (a == 10) || (a == 127) || (a == 0) || (a == 192 && b == 168) || (a == 172 && b >= 16 && b <= 31) || (a == 169 && b == 254) || (a == 100 && b >= 64 && b <= 127) }
    {
        line = $0; out = ""
        # Mask IPv6 literals first. Match contiguous hexadecimal/colon runs and
        # replace only candidates containing at least two colons.
        while (match(line, /[[:xdigit:]:]+/)) {
            ip6 = substr(line, RSTART, RLENGTH)
            colons = gsub(/:/, ":", ip6)
            if (colons >= 2 && ip6 ~ /[[:xdigit:]]/) rep6 = "[ipv6]"
            else rep6 = ip6
            out = out substr(line, 1, RSTART - 1) rep6
            line = substr(line, RSTART + RLENGTH)
        }
        line = out line; out = ""
        while (match(line, /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/)) {
            ip = substr(line, RSTART, RLENGTH); split(ip, p, ".")
            if (p[1] > 255 || p[2] > 255 || p[3] > 255 || p[4] > 255 || priv(p[1] + 0, p[2] + 0)) rep = ip
            else rep = p[1] "." p[2] ".x.x"
            out = out substr(line, 1, RSTART - 1) rep
            line = substr(line, RSTART + RLENGTH)
        }
        print out line
    }'
}
redact() {
    sed -E \
        -e 's#[A-Za-z][A-Za-z0-9+.-]*://[^[:space:]"'"'"')]+#[url]#g' \
        -e 's/([Tt]oken|[Pp]assword|[Pp]asswd|[Ss]ecret|[Pp]rivate_?[Kk]ey|[Uu]uid|[Cc]hat_?[Ii][Dd]|[Aa]pi_?[Kk]ey)([=: "]+)[^[:space:],"]+/\1\2[redacted]/g' \
        -e 's/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/[uuid]/g' | mask_ip
}

section() { printf '\n== %s ==\n' "$1" >> "$BODY"; }
emit() { cat >> "$BODY"; }
ok()   { printf '[OK]   %s\n' "$1" >> "$CHECKS"; }
warn() { printf '[WARN] %s\n' "$1" >> "$CHECKS"; }
fail() { printf '[FAIL] %s\n' "$1" >> "$CHECKS"; }

num() { case "$1" in ''|*[!0-9]*) echo 0 ;; *) echo "$1" ;; esac; }
kv() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }

# ------------------------------------------------------------------ system
section "SYSTEM"
{
    echo "generated: $(date '+%F %T %z') (epoch $(date +%s))"
    echo "hostname: $(uci -q get system.@system[0].hostname 2>/dev/null)"
    echo "model: $(cat /tmp/sysinfo/model 2>/dev/null)"
    [ -r /etc/openwrt_release ] && sed -n "s/^DISTRIB_DESCRIPTION=//p" /etc/openwrt_release | tr -d "'"
    echo "kernel: $(uname -srm 2>/dev/null)"
    echo "uptime: $(cut -d' ' -f1 "$PROC/uptime" 2>/dev/null)s  load: $(cut -d' ' -f1-3 "$PROC/loadavg" 2>/dev/null)"
} | redact | emit

CORES=$(grep -c '^processor' "$PROC/cpuinfo" 2>/dev/null); CORES=$(num "$CORES"); [ "$CORES" -gt 0 ] || CORES=1
MEM_TOTAL=$(num "$(sed -n 's/^MemTotal:[[:space:]]*\([0-9]*\).*/\1/p' "$PROC/meminfo" 2>/dev/null)")
MEM_AVAIL=$(num "$(sed -n 's/^MemAvailable:[[:space:]]*\([0-9]*\).*/\1/p' "$PROC/meminfo" 2>/dev/null)")
if [ "$MEM_AVAIL" -eq 0 ]; then
    _f=$(num "$(sed -n 's/^MemFree:[[:space:]]*\([0-9]*\).*/\1/p' "$PROC/meminfo" 2>/dev/null)")
    _b=$(num "$(sed -n 's/^Buffers:[[:space:]]*\([0-9]*\).*/\1/p' "$PROC/meminfo" 2>/dev/null)")
    _c=$(num "$(sed -n 's/^Cached:[[:space:]]*\([0-9]*\).*/\1/p' "$PROC/meminfo" 2>/dev/null)")
    MEM_AVAIL=$((_f + _b + _c))
fi
{
    echo "cpu cores: $CORES"
    echo "ram: total $((MEM_TOTAL / 1024)) MB, available $((MEM_AVAIL / 1024)) MB"
    for z in /sys/class/thermal/thermal_zone*/temp; do
        [ -r "$z" ] || continue
        t=$(num "$(cat "$z" 2>/dev/null)"); echo "temp ${z#/sys/class/thermal/}: $((t / 1000)) C"
    done 2>/dev/null | head -n 3
    [ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq ] &&
        echo "cpu0 freq: $(($(num "$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq)") / 1000)) MHz"
    echo "-- df (KB) --"
    tmo 5 df -k /overlay /tmp "$BASE" 2>/dev/null | sort -u
} | emit

[ "$MEM_AVAIL" -ge 65536 ] && ok "available RAM $((MEM_AVAIL / 1024)) MB" || {
    [ "$MEM_AVAIL" -ge 32768 ] && warn "low available RAM: $((MEM_AVAIL / 1024)) MB" || fail "very low available RAM: $((MEM_AVAIL / 1024)) MB"; }
_load=$(cut -d' ' -f1 "$PROC/loadavg" 2>/dev/null | awk -F. '{print $1}'); _load=$(num "$_load")
[ "$_load" -le $((CORES * 2)) ] && ok "load average $(cut -d' ' -f1 "$PROC/loadavg" 2>/dev/null) on $CORES core(s)" || warn "high load average: $(cut -d' ' -f1 "$PROC/loadavg" 2>/dev/null) on $CORES core(s)"
_avail_kb=$(tmo 5 df -k "$BASE" 2>/dev/null | awk 'NR==2 {print $4}'); _avail_kb=$(num "$_avail_kb")
if [ "$_avail_kb" -gt 0 ]; then
    [ "$_avail_kb" -ge 8192 ] && ok "free space for pwbench $((_avail_kb / 1024)) MB" || {
        [ "$_avail_kb" -ge 2048 ] && warn "low free space for pwbench: $((_avail_kb / 1024)) MB" || fail "almost no free space for pwbench: $((_avail_kb / 1024)) MB"; }
fi
_year=$(date +%Y); _year=$(num "$_year")
[ "$_year" -ge 2024 ] && ok "system clock looks sane ($_year)" || warn "system clock looks wrong ($_year): scheduled runs and history times may be off"

# ------------------------------------------------------------------ PassWall2
section "PASSWALL2"
{
    [ -f "$APPSH" ] && echo "app.sh: present" || echo "app.sh: MISSING"
    [ -x "$INIT" ] && echo "init script: present" || echo "init script: MISSING"
    echo "enabled: $(uci -q get passwall2.@global[0].enabled 2>/dev/null)"
    _gn=$(uci -q get 'passwall2.@global[0].node' 2>/dev/null)
    echo "active node id: $_gn"
    [ -z "$_gn" ] || echo "active node name: $(uci -q get "passwall2.$_gn.remarks" 2>/dev/null)"
    echo "localhost_proxy: $(uci -q get passwall2.@global[0].localhost_proxy 2>/dev/null)"
    echo "-- node counts by protocol --"
    uci -q show passwall2 2>/dev/null | sed -n 's/^passwall2\.[^.=]*\.protocol=//p' | tr -d "'" | sort | uniq -c
    echo "-- subscriptions (names only, URLs never shown) --"
    uci -q show passwall2 2>/dev/null | sed -n "s/^passwall2\.\([^.=]*\)=subscribe_list\$/\1/p" | while IFS= read -r _s; do
        echo "$_s: $(uci -q get "passwall2.$_s.remark" 2>/dev/null) url=$([ -n "$(uci -q get "passwall2.$_s.url" 2>/dev/null)" ] && echo set || echo empty)"
    done
    echo "-- processes --"
    for p in xray sing-box dnsmasq crond uhttpd; do
        printf '%s: %s\n' "$p" "$(pidof "$p" 2>/dev/null | wc -w) process(es)"
    done
    echo "-- engines --"
    for b in xray sing-box; do
        have "$b" && printf '%s: %s\n' "$b" "$(tmo 3 "$b" version 2>&1 | head -n 1)" || printf '%s: not found\n' "$b"
    done
    echo "-- packages --"
    if have opkg; then tmo 8 opkg list-installed 2>/dev/null | grep -Ei 'passwall|xray|sing-box|luci-app|^curl|dnsmasq' | head -n 30
    elif have apk; then tmo 8 apk list -I 2>/dev/null | grep -Ei 'passwall|xray|sing-box|luci-app|^curl|dnsmasq' | head -n 30
    fi
} | redact | emit
[ -f "$APPSH" ] && ok "PassWall2 app.sh found" || fail "PassWall2 app.sh not found ($APPSH)"
[ -x "$INIT" ] && ok "PassWall2 init script found" || warn "PassWall2 init script not found ($INIT)"
_nodes=$(uci -q show passwall2 2>/dev/null | grep -c '=nodes$'); _nodes=$(num "$_nodes")
[ "$_nodes" -gt 0 ] && ok "$_nodes node(s) configured in PassWall2" || warn "no nodes configured in PassWall2"

# ------------------------------------------------------------------ pwbench
section "PWBENCH"
{
    echo "version: $(cat "$BASE/VERSION" 2>/dev/null)"
    echo "-- installed files --"
    for f in $SCRIPTS config notify.conf VERSION; do
        if [ -e "$BASE/$f" ]; then ls -l "$BASE/$f" 2>/dev/null | awk '{printf "%s %s %s\n", $1, $5, $NF}'; else echo "MISSING $f"; fi
    done
    [ -f "$CTRL/pwbench.lua" ] && echo "controller: present" || echo "controller: MISSING"
    [ -f "$VIEW/main.htm" ] && echo "view: present" || echo "view: MISSING"
    echo "-- config (secrets removed) --"
    [ -r "$BASE/config" ] && cat "$BASE/config"
    echo "-- notify.conf (values hidden) --"
    [ -r "$BASE/notify.conf" ] && awk -F= 'NF >= 1 && $1 != "" {print $1 "_is_set=" (length($0) > length($1) + 1 ? "yes" : "no")}' "$BASE/notify.conf"
    echo "-- cron --"
    grep -n 'schedule.sh' "$CRON" 2>/dev/null || echo "schedule.sh entry: MISSING"
} | redact | emit

for f in $SCRIPTS; do
    if [ ! -f "$BASE/$f" ]; then fail "missing script $f"
    elif ! sh -n "$BASE/$f" 2>/dev/null; then fail "syntax error in $f"
    fi
done
[ -f "$CTRL/pwbench.lua" ] && [ -f "$VIEW/main.htm" ] && ok "LuCI controller and view are installed" || fail "LuCI controller or view is missing"
if grep -q 'schedule.sh' "$CRON" 2>/dev/null; then ok "cron entry for the scheduler is present"; else warn "cron entry for schedule.sh is missing"; fi
if have pidof && [ -n "$(pidof crond 2>/dev/null)" ]; then ok "cron daemon is running"; else warn "cron daemon not detected"; fi

# runtime state
section "RUNTIME STATE"
ENGINE_ALIVE=0
_pid=$(cat "$RUN/engine.pid" 2>/dev/null)
case "$_pid" in
    ''|*[!0-9]*) ;;
    *) if kill -0 "$_pid" 2>/dev/null && tr '\000' ' ' < "$PROC/$_pid/cmdline" 2>/dev/null | grep -q 'engine.sh'; then ENGINE_ALIVE=1; else warn "engine.pid exists but the process is not running (stale)"; fi ;;
esac
{
    echo "engine running: $ENGINE_ALIVE"
    echo "-- state --"; cat "$RUN/state" 2>/dev/null
    echo "-- progress --"; cat "$RUN/progress" 2>/dev/null
    echo "-- wan.state --"; cat "$RUN/wan.state" 2>/dev/null
    echo "-- router.tsv (tail) --"; tail -n 5 "$RUN/router.tsv" 2>/dev/null
    echo "-- subupdate.state --"; cat "$RUN/subupdate.state" 2>/dev/null
    echo "-- subupdate history (tail) --"; tail -n 5 "$BASE/subupdate-history.log" 2>/dev/null
    echo "-- schedule history (tail) --"; tail -n 20 "$BASE/schedule-history.log" 2>/dev/null
} | redact | emit
_st=$(kv "$RUN/state" status)
case "$_st" in
    error) warn "last engine state is error: $(kv "$RUN/state" message)" ;;
    stalled) warn "engine state is stalled" ;;
esac
OTHER_PROC=0
for _p in "$PROC"/[0-9]*; do
    [ -r "$_p/cmdline" ] || continue
    _c=$(tr '\000' ' ' < "$_p/cmdline" 2>/dev/null) || continue
    case "$_c" in *activate.sh*|*subupdate.sh*|*runner.sh*) OTHER_PROC=1 ;; esac
done
if have flock && [ -e "$LOCK" ]; then
    if ( exec 9>>"$LOCK"; flock -n 9 ) 2>/dev/null; then ok "lifecycle lock is free"
    elif [ "$ENGINE_ALIVE" = 1 ] || [ "$OTHER_PROC" = 1 ]; then ok "lifecycle lock is held by a running pwbench operation"
    else warn "lifecycle lock is held but no pwbench process was found"; fi
fi

# runs
section "RUNS"
{
    ls -l "$BASE/results" 2>/dev/null | awk 'NR > 1 {print $5, $NF}' | sort -k2 | tail -n 20
    _last=$(ls -1 "$BASE/results" 2>/dev/null | sed -n 's/^\([0-9]\{8\}_[0-9]\{6\}\)\.meta$/\1/p' | sort | tail -n 1)
    if [ -n "$_last" ]; then
        echo "-- latest run: $_last (meta) --"
        cat "$BASE/results/$_last.meta" 2>/dev/null
    else
        echo "no runs stored"
    fi
    echo "-- run.log (tail) --"; tail -n 60 "$RUN/run.log" 2>/dev/null
    echo "-- engine.out (tail) --"; tail -n 30 "$RUN/engine.out" 2>/dev/null
    echo "-- apply.log (tail) --"; tail -n 20 "$RUN/apply.log" 2>/dev/null
    echo "-- subupdate.log (tail) --"; tail -n 30 "$RUN/subupdate.log" 2>/dev/null
} | redact | emit

# ------------------------------------------------------------------ logs
section "PASSWALL2 LOG (tail)"
{ tail -n 60 "$PWLOG" 2>/dev/null || echo "no passwall2 log at $PWLOG"; } | redact | emit
section "SYSTEM LOG (filtered tail)"
if have logread; then
    tmo 5 logread 2>/dev/null | grep -Ei 'passwall|pwbench|xray|sing-box|out of memory|oom|killed process' | tail -n 60 | redact | emit
else
    echo "logread not available" | emit
fi
if have dmesg && tmo 5 dmesg 2>/dev/null | grep -Eiq 'out of memory|killed process'; then
    warn "kernel log mentions out-of-memory kills (see KERNEL OOM section)"
    section "KERNEL OOM"
    tmo 5 dmesg 2>/dev/null | grep -Ei 'out of memory|killed process' | tail -n 8 | redact | emit
fi

# ------------------------------------------------------------------ network
section "NETWORK"
{
    if have ip; then
        echo "-- addresses --"; ip -4 addr show 2>/dev/null | grep -E 'inet |^[0-9]+:' | head -n 20
        echo "-- routes --"; ip -4 route 2>/dev/null | head -n 12
    fi
    echo "-- resolvers --"
    cat /tmp/resolv.conf.auto /tmp/resolv.conf.d/resolv.conf.auto /etc/resolv.conf 2>/dev/null | grep -E '^nameserver' | sort -u | head -n 6
} | redact | emit
if [ "$NETTEST" = 1 ] && have curl; then
    _r=$(tmo 10 curl -sS -m 6 -o /dev/null -w '%{http_code} %{time_total}s' http://connectivitycheck.gstatic.com/generate_204 2>&1 | tail -n 1)
    { echo "-- direct connectivity check --"; echo "connectivitycheck.gstatic.com: $_r"; } | emit
    case "$_r" in 204*) ok "internet reachable from the router ($_r)" ;; *) warn "internet check from the router failed: $_r" ;; esac
fi

# ------------------------------------------------------------------ assemble
{
    echo "pwbench diagnostic report"
    echo "version: $(cat "$BASE/VERSION" 2>/dev/null)   generated: $(date '+%F %T %z')"
    echo "Secrets removed: URLs, tokens, passwords, UUIDs and public IP addresses are masked."
    echo
    echo "== SUMMARY =="
    _f=$(grep -c '^\[FAIL\]' "$CHECKS"); _w=$(grep -c '^\[WARN\]' "$CHECKS"); _o=$(grep -c '^\[OK\]' "$CHECKS")
    echo "failures: $_f  warnings: $_w  ok: $_o"
    { awk '/^\[FAIL\]/' "$CHECKS"; awk '/^\[WARN\]/' "$CHECKS"; awk '/^\[OK\]/' "$CHECKS"; } | redact
    cat "$BODY"
    echo
    echo "== END =="
}
exit 0
