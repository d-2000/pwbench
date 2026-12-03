#!/bin/sh
set -eu

PKG=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pwbench-tests.XXXXXX")
BIN="$ROOT/bin"
APP="$ROOT/app.sh"
INIT="$ROOT/passwall2"
CRON_INIT="$ROOT/cron-init"
STATE="$ROOT/uci.state"
MOCK_LOG="$ROOT/mock.log"
export MOCK_UCI_STATE="$STATE" MOCK_LOG="$MOCK_LOG" MOCK_HEALTH=1 MOCK_PIDOF=1 MOCK_TEST_ROOT="$ROOT"
export MOCK_FAIL_NEW=0 MOCK_COMMIT_FAIL=0 MOCK_NODE=0 MOCK_XRAY="$BIN/xray"
PASS=0
NODE=${NODE:-$(command -v node 2>/dev/null || true)}

cleanup() { rm -rf "$ROOT"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$BIN"
# keep the WAN baseline fast and deterministic inside the test sandbox
printf 'provider=cloudflare\nduration_s=1\nretries=0\nstreams=1\nping_count=1\n' > "$ROOT/wan-test.conf"
export PWB_WAN_MIN_SECS=1 PWB_WAN_CONF="$ROOT/wan-test.conf"

# a defunct (zombie) process is stopped; plain "kill -0" reports it as alive when init does not reap
alive() { [ -r "/proc/$1/stat" ] || return 1; st=$(sed "s/^.*) //; s/ .*//" "/proc/$1/stat" 2>/dev/null) || return 1; [ -n "$st" ] && [ "$st" != Z ]; }
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { PASS=$((PASS + 1)); echo "ok $PASS - $*"; }
assert_file() { [ -f "$1" ] || fail "missing file: $1"; }
assert_absent() { [ ! -e "$1" ] && [ ! -L "$1" ] || fail "unexpected path: $1"; }
assert_eq() { [ "$1" = "$2" ] || fail "expected '$2', got '$1'"; }

# Regression: OpenWrt may expose /var/lock through a symlinked parent.
mkdir -p "$ROOT/lock-real"
ln -s "$ROOT/lock-real" "$ROOT/lock-alias"
: > "$ROOT/lock-real/pwbench.lock"
exec 7>>"$ROOT/lock-alias/pwbench.lock"
HELD_LOCK=$(readlink -f "/proc/$$/fd/7")
EXPECTED_LOCK=$(readlink -f "$ROOT/lock-alias/pwbench.lock")
exec 7>&-
assert_eq "$HELD_LOCK" "$EXPECTED_LOCK"
grep -Fq 'readlink -f "/proc/$$/fd/7"' "$PKG/etc/pwbench/engine.sh" || fail "engine does not canonicalize inherited lifecycle lock"
pass "lifecycle lock validation resolves symlinked parent paths"

# Transfer metrics accept bounded partial chunks but reject tiny fragments,
# impossible byte counts and invalid timings.
. "$PKG/etc/pwbench/transfer-metrics.sh"
pwb_transfer_sample_valid 4000000 4000000 1.25 || fail "valid download sample rejected"
pwb_transfer_sample_valid 2000000 2000000 2.50 || fail "valid upload sample rejected"
if pwb_transfer_sample_valid 6957158871846809600 4000000 1.25; then fail "oversized curl byte count accepted"; fi
pwb_transfer_sample_valid 3999999 4000000 1.25 || fail "bounded partial transfer rejected"
if pwb_transfer_sample_valid 1000000 4000000 1.25; then fail "tiny partial transfer accepted"; fi
if pwb_transfer_sample_valid 4000001 4000000 1.25; then fail "oversized partial transfer accepted"; fi
if pwb_transfer_sample_valid 4000000 4000000 0; then fail "zero transfer time accepted"; fi
if pwb_transfer_sample_valid 4000000 4000000 0.000000001; then fail "impossible transfer rate accepted"; fi
pass "transfer metrics accept bounded partials and reject oversized, tiny, zero-time and impossible-rate samples"
if ! grep -Fq -- "-w '%{http_code} %{size_download} %{time_total}'" "$PKG/etc/pwbench/worker.sh"; then fail "download uses an unexpected curl timing/size tuple"; fi
if ! grep -Fq -- "-w '%{http_code} %{size_upload} %{time_total}'" "$PKG/etc/pwbench/worker.sh"; then fail "upload uses an unexpected curl timing/size tuple"; fi
grep -Fq 'add_node_flag speed' "$PKG/etc/pwbench/worker.sh" || fail "invalid transfer flag is not propagated"
grep -Fq 'SPEED_INVALID_CNT=' "$PKG/etc/pwbench/engine.sh" || fail "run-level speed validity is not calculated"
grep -Fq 'transfer-summary.tsv' "$PKG/etc/pwbench/worker.sh" || fail "worker transfer diagnostics are not persisted"
grep -Fq 'transfer_diag_rows=' "$PKG/etc/pwbench/engine.sh" || fail "run metadata does not preserve transfer diagnostics"
grep -Fq 'local function read_kv(path, limit, max_lines)' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "KV reader does not support a separate line budget"
grep -Fq 'if lines > line_limit or #line > 8192 then return {} end' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "KV reader line/length bounds are missing"
[ "$(grep -Fc 'read_kv(path, 65536, 512)' "$PKG/usr/lib/lua/luci/controller/pwbench.lua")" -eq 1 ] || fail "run-list metadata reader does not use the 512-line budget"
[ "$(grep -Fc 'read_kv(RESULTS .. "/" .. run .. ".meta", 65536, 512)' "$PKG/usr/lib/lua/luci/controller/pwbench.lua")" -eq 1 ] || fail "run-detail metadata reader does not use the 512-line budget"
[ "$(grep -Fc 'read_kv(RESULTS .. "/" .. runs[1].run .. ".meta", 65536, 512)' "$PKG/usr/lib/lua/luci/controller/pwbench.lua")" -eq 1 ] || fail "settings-hint metadata reader does not use the 512-line budget"
grep -Fq 'selected node validation failed' "$PKG/etc/pwbench/engine.sh" || fail "engine does not fail closed on stale selected nodes"
grep -Fq 'invalid_nodes' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "controller does not report invalid selected nodes"
pass "worker diagnostics persist and bounded metadata parsing preserves legacy limits"

# Stage node counts must no longer be clipped at 50/100, and aggregate traffic
# must be confirmed in the UI rather than rejected by a fixed 2 GB server cap.
grep -Fq '[ "$TOPN" -gt 100000 ] && TOPN=100000' "$PKG/etc/pwbench/engine.sh" || fail "engine full-stage count validation ceiling missing"
grep -Fq '[ "$MID_TOP" -gt 100000 ] && MID_TOP=100000' "$PKG/etc/pwbench/engine.sh" || fail "engine mid-stage count validation ceiling missing"
grep -Fq '[ "$TOPN" -le "$TOTAL" ] || TOPN=$TOTAL' "$PKG/etc/pwbench/engine.sh" || fail "full-stage count is not bounded by available nodes"
grep -Fq '[ "$MID_TOP" -le "$TOTAL" ] || MID_TOP=$TOTAL' "$PKG/etc/pwbench/engine.sh" || fail "mid-stage count is not bounded by available nodes"
grep -Fq 'top = { 1, 100000, true }, full_top = { 1, 100000, true }' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "controller metadata still restricts full-stage counts"
grep -Fq 'mid_top = { 1, 100000, true }' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "controller metadata still restricts mid-stage counts"
if grep -Fq 'estimated traffic exceeds 2 GB' "$PKG/usr/lib/lua/luci/controller/pwbench.lua"; then fail "fixed 2 GB traffic rejection remains"; fi
grep -Fq 'TOP=$(normalize_int "$TOP_VALUE" 1 100000 25)' "$PKG/etc/pwbench/schedule.sh" || fail "scheduler still clips full-stage counts"
grep -Fq 'MID_TOP=$(normalize_int "$(getv mid_top)" 1 100000 50)' "$PKG/etc/pwbench/schedule.sh" || fail "scheduler still clips mid-stage counts"
if grep -Fq 'traffic_cap' "$PKG/etc/pwbench/schedule.sh"; then fail "scheduled runs still have a fixed aggregate traffic cap"; fi
grep -Fq 'برآورد برای تأیید نمایش داده می‌شود' "$PKG/usr/lib/lua/luci/view/pwbench/main.htm" || fail "UI does not explain estimate confirmation"
if grep -Fq 'حداکثر ۴۰ نود' "$PKG/usr/lib/lua/luci/view/pwbench/main.htm"; then fail "manual selection still advertises a 40-node ceiling"; fi
pass "large stage counts, manual selection, and confirmation-based traffic handling are enabled"

run_install() {
    PWB_ROOT="$ROOT" PWB_BASE="$ROOT/etc/pwbench" PWB_CTRL="$ROOT/usr/controller" \
    PWB_VIEW="$ROOT/usr/view" PWB_CRON="$ROOT/etc/crontabs/root" \
    PWB_SYSUPGRADE="$ROOT/etc/sysupgrade.conf" PWB_INIT_CRON="$CRON_INIT" \
    PWB_CACHE_DIR="$ROOT/cache" PWB_APPSH="$APP" PWB_RUN="$ROOT/run" \
    PWB_LIFECYCLE_LOCK="$ROOT/lock/pwbench.lock" PWB_PATH="$BIN:/usr/bin:/bin" \
        sh "$PKG/install.sh" > "$ROOT/install.out" 2>&1
}
run_rollback() {
    PWB_ROOT="$ROOT" PWB_BASE="$ROOT/etc/pwbench" PWB_CTRL="$ROOT/usr/controller" \
    PWB_VIEW="$ROOT/usr/view" PWB_CRON="$ROOT/etc/crontabs/root" \
    PWB_SYSUPGRADE="$ROOT/etc/sysupgrade.conf" PWB_INIT_CRON="$CRON_INIT" \
    PWB_CACHE_DIR="$ROOT/cache" PWB_RUN="$ROOT/run" \
    PWB_LIFECYCLE_LOCK="$ROOT/lock/pwbench.lock" PWB_PATH="$BIN:/usr/bin:/bin" \
        sh "$ROOT/etc/pwbench/rollback.sh" "$@" > "$ROOT/rollback.out" 2>&1
}
run_uninstall() {
    PWB_ROOT="$ROOT" PWB_BASE="$ROOT/etc/pwbench" PWB_CTRL="$ROOT/usr/controller" \
    PWB_VIEW="$ROOT/usr/view" PWB_CRON="$ROOT/etc/crontabs/root" \
    PWB_SYSUPGRADE="$ROOT/etc/sysupgrade.conf" PWB_INIT_CRON="$CRON_INIT" \
    PWB_CACHE_DIR="$ROOT/cache" PWB_RUN="$ROOT/run" PWB_OLD="$ROOT/legacy" \
    PWB_LIFECYCLE_LOCK="$ROOT/lock/pwbench.lock" PWB_PATH="$BIN:/usr/bin:/bin" \
        sh "$ROOT/etc/pwbench/uninstall.sh" > "$ROOT/uninstall.out" 2>&1
}
run_runner() {
    PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" \
    PWB_LIFECYCLE_LOCK="$ROOT/lock/pwbench.lock" PWB_PATH="$BIN:/usr/bin:/bin" \
        sh "$ROOT/etc/pwbench/runner.sh" "$@"
}
run_engine() {
    PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" PWB_APPSH="$APP" PWB_TMP="$ROOT/passwall" \
    PWB_LOCK="$ROOT/passwall.lock" PWB_LIFECYCLE_LOCK="$ROOT/lock/pwbench.lock" PWB_PATH="${PWB_TEST_PATH:-$BIN:/usr/bin:/bin}" \
        sh "$PKG/etc/pwbench/engine.sh" "$@"
}
run_activate() {
    PWB_ROOT="$ROOT" PWB_RUN="$ROOT/run" PWB_LIFECYCLE_LOCK="$ROOT/lock/pwbench.lock" \
    PWB_PASSWALL_INIT="$INIT" PWB_ACTIVATE_TIMEOUT=3 PWB_PATH="$BIN:/usr/bin:/bin" \
        sh "$ROOT/etc/pwbench/activate.sh" "$@" > "$ROOT/activate.out" 2>&1
}
current_node() { sed -n 's/^passwall2\.@global\[0\]\.node=//p' "$STATE"; }
set_node() {
    grep -Fv 'passwall2.@global[0].node=' "$STATE" > "$STATE.tmp" || true
    printf 'passwall2.@global[0].node=%s\n' "$1" >> "$STATE.tmp"
    mv "$STATE.tmp" "$STATE"
}

cat > "$BIN/id" <<'EOF'
#!/bin/sh
if [ "$1" = "-u" ]; then echo 0; else exec /usr/bin/id "$@"; fi
EOF
cat > "$BIN/stat" <<'EOF'
#!/bin/sh
# MOCK_NO_STAT=1: behave like OpenWrt busybox without the stat applet (scripts must fall back to ls/date)
if [ "${MOCK_NO_STAT:-0}" = 1 ]; then echo "stat: not found" >&2; exit 127; fi
if [ "$1" = "-c" ] && [ "$2" = "%u" ]; then echo 0
elif [ "$1" = "-c" ] && [ "$2" = "%a" ]; then
    case "$3" in "$MOCK_TEST_ROOT"/run|"$MOCK_TEST_ROOT"/run/*) echo 700 ;; *) exec /usr/bin/stat "$@" ;; esac
else exec /usr/bin/stat "$@"; fi
EOF
cat > "$BIN/ls" <<'EOF'
#!/bin/sh
[ "${MOCK_NO_STAT:-0}" = 1 ] || exec /usr/bin/ls "$@"
case "$1" in
    -ld|-ldn)
        numeric=0; [ "$1" = -ldn ] && numeric=1
        shift
        for path do
            case "$path" in
                "$MOCK_TEST_ROOT"/run|"$MOCK_TEST_ROOT"/run/*) perms=drwx------ ;;
                "$MOCK_TEST_ROOT"/etc/pwbench/results|"$MOCK_TEST_ROOT"/etc/pwbench/results/*) perms=drwx------ ;;
                "$MOCK_TEST_ROOT"/etc/pwbench/schedule-history.log|"$MOCK_TEST_ROOT"/etc/pwbench/schedule.last) perms=-rw------- ;;
                "$MOCK_TEST_ROOT"/lock/pwbench.lock|"$MOCK_TEST_ROOT"/passwall.lock) perms=-rw------- ;;
                *) if [ "$numeric" = 1 ]; then exec /usr/bin/ls -ldn "$path"; else exec /usr/bin/ls -ld "$path"; fi ;;
            esac
            if [ "$numeric" = 1 ]; then owner='0 0'; else owner='root root'; fi
            printf '%s 1 %s 0 %s\n' "$perms" "$owner" "${path##*/}"
        done
        ;;
    *) exec /usr/bin/ls "$@" ;;
esac
EOF
cat > "$BIN/flock" <<'EOF'
#!/bin/sh
fd=''
for arg do fd=$arg; done
case "$fd" in ''|*[!0-9]*) exit 2 ;; esac
target=$(readlink "/proc/$$/fd/$fd") || exit 2
lock="$target.lock"
n=0
while [ "$n" -lt 20 ]; do
    if mkdir "$lock" 2>/dev/null; then
        printf '%s\n' "$PPID" > "$lock/owner"
        exit 0
    fi
    owner=$(cat "$lock/owner" 2>/dev/null || true)
    case "$owner" in ''|*[!0-9]*) exit 1 ;; esac
    if kill -0 "$owner" 2>/dev/null; then exit 1; fi
    rm -rf "$lock"
    n=$((n + 1))
done
exit 1
EOF
cat > "$BIN/uci" <<'EOF'
#!/bin/sh
case "$1" in
    set)
        arg=$2; key=${arg%%=*}; value=${arg#*=}
        [ "$MOCK_COMMIT_FAIL" = 0 ] || exit 1
        grep -Fv "$key=" "$MOCK_UCI_STATE" > "$MOCK_UCI_STATE.tmp" || true
        printf '%s=%s\n' "$key" "$value" >> "$MOCK_UCI_STATE.tmp"
        mv "$MOCK_UCI_STATE.tmp" "$MOCK_UCI_STATE"
        ;;
    commit)
        printf 'commit\n' >> "$MOCK_LOG"
        [ "$MOCK_COMMIT_FAIL" = 0 ]
        ;;
    -q)
        key=$3
        case "$key" in
            system.@system[0].hostname) echo test-router; exit 0 ;;
            passwall2.*.remarks) echo "Node ${key#passwall2.}"; exit 0 ;;
        esac
        n=${key#passwall2.node}; n=${n%%.*}
        case "$n" in ''|*[!0-9]*) ;; *)
            case "$key" in *.protocol) echo vless; exit 0 ;; *.type) echo xray; exit 0 ;; esac
            ;;
        esac
        line=$(grep -F "$key=" "$MOCK_UCI_STATE" | head -n 1 || true)
        printf '%s\n' "${line#*=}"
        ;;
    show)
        [ "$MOCK_NODE" != 0 ] || exit 0
        i=1
        while [ "$i" -le "${MOCK_NODE_COUNT:-1}" ]; do printf 'passwall2.node%s.protocol=vless\n' "$i"; i=$((i + 1)); done
        ;;
    *) exit 2 ;;
esac
EOF
cat > "$BIN/pidof" <<'EOF'
#!/bin/sh
[ "$MOCK_PIDOF" = 1 ]
EOF
cat > "$BIN/ubus" <<'EOF'
#!/bin/sh
[ "$1" = call ] || exit 2
[ "$2" = network.interface.wan ] || exit 2
[ "${MOCK_NO_WAN:-0}" = 0 ] || exit 1
printf '{"up":true,"l3_device":"eth0","device":"eth0"}\n'
EOF
cat > "$BIN/ip" <<'EOF'
#!/bin/sh
[ "${MOCK_NO_WAN:-0}" = 0 ] || exit 1
case "$*" in
    *"route get"*) printf '192.0.2.55 dev eth0 src 192.0.2.2\n' ;;
    *"rule show"*) printf '0: from all lookup local\n32766: from all lookup main\n32767: from all lookup default\n' ;;
    *"route show table all"*) printf 'default via 192.0.2.1 dev eth0 table main\n192.0.2.0/24 dev eth0 table main\n' ;;
    *) exit 1 ;;
esac
EOF
cat > "$BIN/nslookup" <<'EOF'
#!/bin/sh
printf 'Name: %s\nAddress: 192.0.2.55\n' "$1"
EOF
cat > "$BIN/nft" <<'EOF'
#!/bin/sh
[ "$1" = list ] && [ "$2" = ruleset ] || exit 2
printf 'table inet filter {\n chain output {\n  type filter hook output priority filter; policy accept;\n }\n}\n'
EOF
cat > "$BIN/netstat" <<'EOF'
#!/bin/sh
if [ -n "${MOCK_OCCUPIED_PORT:-}" ]; then
    echo "tcp 0 0 0.0.0.0:${MOCK_OCCUPIED_PORT} 0.0.0.0:* LISTEN"
    echo "tcp 0 0 :::${MOCK_OCCUPIED_PORT} :::* LISTEN"
fi
if [ "${MOCK_ALL_PORTS_OCCUPIED:-0}" = 1 ]; then
    p=49000
    while [ "$p" -le 49009 ]; do
        echo "tcp 0 0 0.0.0.0:$p 0.0.0.0:* LISTEN"
        p=$((p + 1))
    done
fi
if [ "${MOCK_NODE:-0}" = 1 ]; then
    for cfg in "${PWB_TMP:-/tmp}/"pwbench_*.json; do
        [ -f "$cfg" ] || continue
        port=$(sed -n 's/.*"port"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$cfg" | head -n 1)
        [ -n "$port" ] || continue
        if [ "${MOCK_STICKY_PORT:-0}" = 1 ]; then
            case "$*" in *p*) echo "tcp 0 0 127.0.0.1:$port 0.0.0.0:* LISTEN 999999/xray" ;; *) echo "tcp 0 0 127.0.0.1:$port 0.0.0.0:* LISTEN" ;; esac
        else
            echo "tcp 0 0 127.0.0.1:$port 0.0.0.0:* LISTEN"
        fi
    done
fi
exit 0
EOF
cat > "$BIN/ss" <<'EOF'
#!/bin/sh
# Deterministic listener fixture for both engine port allocation and worker readiness.
if [ -n "${MOCK_OCCUPIED_PORT:-}" ]; then
    echo "LISTEN 0 128 0.0.0.0:${MOCK_OCCUPIED_PORT} 0.0.0.0:*"
    echo "LISTEN 0 128 [::]:${MOCK_OCCUPIED_PORT} [::]:*"
fi
if [ "${MOCK_ALL_PORTS_OCCUPIED:-0}" = 1 ]; then
    p=49000
    while [ "$p" -le 49009 ]; do echo "LISTEN 0 128 0.0.0.0:$p 0.0.0.0:*"; p=$((p + 1)); done
fi
for cfg in "${PWB_TMP:-/tmp}/"pwbench_*.json; do
    [ -f "$cfg" ] || continue
    # Report a listener only while the matching mock proxy process exists;
    # cleanup removes the process before it removes the config file.
    alive=0
    for proc in /proc/[0-9]*; do
        [ -r "$proc/cmdline" ] || continue
        cmdline=$(tr '\000' ' ' < "$proc/cmdline" 2>/dev/null)
        case "$cmdline" in *"$cfg"*) alive=1; break ;; esac
    done
    [ "$alive" -eq 1 ] || continue
    port=$(sed -n 's/.*"port"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$cfg" | head -n 1)
    [ -n "$port" ] || continue
    echo "LISTEN 0 128 127.0.0.1:$port 0.0.0.0:*"
done
EOF
cat > "$BIN/curl" <<'EOF'
#!/bin/sh
[ -z "${MOCK_CURL_LOG:-}" ] || printf '%s\n' "$*" >> "$MOCK_CURL_LOG"
[ -z "${MOCK_REMOVE_SENSOR:-}" ] || rm -f "$MOCK_REMOVE_SENSOR"
if [ "${MOCK_SLOW_CURL:-0}" != 0 ]; then
    case "$*" in
        *generate_204*) /bin/sleep "${MOCK_SLOW_PROBE_SECONDS:-${MOCK_SLOW_SECONDS:-0.2}}" ;;
        *__down*|*__up*) /bin/sleep "${MOCK_SLOW_TRANSFER_SECONDS:-${MOCK_SLOW_SECONDS:-0.2}}" ;;
        *) /bin/sleep "${MOCK_SLOW_SECONDS:-0.2}" ;;
    esac
fi
case "$*" in
    # Direct WAN Baseline requests use distinct curl write-out tuples and
    # require at least one second of measured transfer time. Keep these cases
    # ahead of the generic Cloudflare worker mock below.
    *--interface*%{http_code}*%{size_download}*) printf '200 1000000 1.000'; exit 0 ;;
    *--interface*%{http_code}*%{size_upload}*) cat >/dev/null; printf '200 1000000 1.000'; exit 0 ;;
    *--interface*%{time_connect}*) printf '0.020'; exit 0 ;;
    *--interface*%{http_code}*) printf '204'; exit 0 ;;
    *__down*)
        [ "${MOCK_SPEED_OK:-0}" = 1 ] || exit 7
        if [ "${MOCK_PARTIAL_ONCE:-0}" = 1 ]; then
            req=$(printf '%s\n' "$*" | sed -n 's/.*bytes=\([0-9][0-9]*\).*/\1/p')
            case "$req" in ''|*[!0-9]*) req=1000000 ;; esac
            if [ ! -f "$MOCK_PARTIAL_MARK" ]; then
                : > "$MOCK_PARTIAL_MARK"
                got=$((req * 3 / 4))
            else got=$req; fi
            printf '204 %s 0.100' "$got"; exit 0
        fi
        # a real transfer returns exactly the requested chunk (2.1.7+ rejects fragments below 50%)
        req=$(printf '%s\n' "$*" | sed -n 's/.*bytes=\([0-9][0-9]*\).*/\1/p')
        case "$req" in ''|*[!0-9]*) req=1000000 ;; esac
        printf '204 %s %s' "$req" "${MOCK_TRANSFER_TIME:-0.100}"; exit 0 ;;
    *"%{http_code} %{size_download}"*)
        [ "${MOCK_SPEED_OK:-0}" = 1 ] || exit 7
        printf '200 1000000 0.100'; exit 0 ;;
    *"%{http_code} %{size_upload}"*)
        [ "${MOCK_SPEED_OK:-0}" = 1 ] || exit 7
        cat >/dev/null; printf '200 1000000 0.100'; exit 0 ;;
    *"%{time_connect}"*)
        if [ "${MOCK_CURL_OK:-0}" = 1 ] || [ "${MOCK_SPEED_OK:-0}" = 1 ]; then printf '204 0.100 0.020'; exit 0; fi
        exit 7 ;;
    *"%{http_code}"*)
        [ "${MOCK_SPEED_OK:-0}" = 1 ] || exit 7
        printf '200'; exit 0 ;;
    *--interface*)
        [ "${MOCK_SPEED_OK:-0}" = 1 ] || exit 7
        printf '1000000 0.100'; exit 0 ;;
    *__up*)
        [ "${MOCK_SPEED_OK:-0}" = 1 ] || exit 7
        printf '204 1000000 0.100'; exit 0 ;;
    *cdn-cgi/trace*)
        [ "${MOCK_SPEED_OK:-0}" = 1 ] || exit 7
        printf 'ip=203.0.113.10\nloc=DE\n'; exit 0 ;;
    *)
        if [ "${MOCK_CURL_OK:-0}" = 1 ] || [ "${MOCK_SPEED_OK:-0}" = 1 ]; then printf '204 0.100 0.020'; exit 0; fi
        exit 7 ;;
esac
EOF
cat > "$BIN/xray" <<'EOF'
#!/bin/sh
cfg=$3
if [ "${MOCK_STICKY_PORT:-0}" = 1 ]; then trap '' TERM; else trap 'rm -f "$cfg"; exit 0' TERM INT; fi
while :; do /bin/sleep 1; done
EOF
cat > "$APP" <<'EOF'
#!/bin/sh
for arg do
    case "$arg" in config_file=*) cfg=${arg#config_file=} ;; node=*) node=${arg#node=} ;; socks_port=*) port=${arg#socks_port=} ;; esac
done
[ "${MOCK_APP_FAIL:-0}" = 0 ] || exit 1
[ -z "${MOCK_APP_LOG:-}" ] || printf '%s\t%s\t%s\n' "$node" "$port" "$(/bin/date +%s%N)" >> "$MOCK_APP_LOG"
[ -z "${cfg:-}" ] || printf '{"port":%s}\n' "$port" > "$PWB_TMP/$cfg"
[ -z "${MOCK_XRAY:-}" ] || "$MOCK_XRAY" run -c "$PWB_TMP/$cfg" &
EOF
cat > "$INIT" <<'EOF'
#!/bin/sh
case "$1" in
    restart)
        printf 'restart\n' >> "$MOCK_LOG"
        current=$(sed -n 's/^passwall2\.@global\[0\]\.node=//p' "$MOCK_UCI_STATE")
        if [ "$MOCK_FAIL_NEW" = 1 ] && [ "$current" = node1 ]; then exit 1; fi
        ;;
    running) [ "$MOCK_HEALTH" = 1 ] ;;
    *) exit 2 ;;
esac
EOF
cat > "$CRON_INIT" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod 755 "$BIN"/* "$APP" "$INIT" "$CRON_INIT"
export PATH="$BIN:/usr/bin:/bin"
: > "$STATE"
printf 'passwall2.@global[0].node=old\n' >> "$STATE"

for script in "$PKG/install.sh" "$PKG"/etc/pwbench/*.sh "$PKG/tests/run.sh"; do
    dash -n "$script" || fail "dash syntax: $script"
done
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -s sh "$PKG/install.sh" "$PKG"/etc/pwbench/*.sh "$PKG/tests/run.sh" "$PKG/tests/wan-baseline-runner.sh" || fail "shellcheck"
fi
pass "all shell scripts pass dash syntax"

if [ -n "${NODE:-}" ] && command -v "$NODE" >/dev/null 2>&1; then
    "$NODE" -e 'const fs=require("fs");const s=fs.readFileSync(process.argv[1],"utf8").match(/<script>([\s\S]*?)<\/script>/)[1].replace(/<%=[^%]+%>/g,"test");new Function(s);' \
        "$PKG/usr/lib/lua/luci/view/pwbench/main.htm" || fail "JavaScript syntax"
    pass "inline JavaScript syntax"
else
    echo "skip - JavaScript syntax (set NODE to a Node executable)"
fi

if [ -n "${LUAC:-}" ] && command -v "$LUAC" >/dev/null 2>&1; then
    "$LUAC" -p "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "controller Lua syntax"
    pass "controller Lua syntax"
elif [ -n "${LUA:-}" ] && command -v "$LUA" >/dev/null 2>&1; then
    LUA_FILE="$PKG/usr/lib/lua/luci/controller/pwbench.lua" "$LUA" -e '
        local fn, err = loadfile(os.getenv("LUA_FILE"))
        if not fn then io.stderr:write(err, "\\n"); os.exit(1) end
    ' || fail "controller Lua syntax"
    pass "controller Lua syntax (loadfile)"
elif [ -n "${LUA_CHECK:-}" ] && command -v "$LUA_CHECK" >/dev/null 2>&1; then
    cat > "$ROOT/check-lua.lua" <<'LUAEOF'
local f, e = loadfile(arg[1])
if not f then io.stderr:write(e, "\\n"); os.exit(1) end
LUAEOF
    "$LUA_CHECK" --luaonly "$ROOT/check-lua.lua" "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "controller Lua syntax"
    pass "controller Lua syntax"
else
    echo "skip - controller Lua syntax (set LUAC or LUA_CHECK)"
fi
if [ -n "${LUA:-}" ] && command -v "$LUA" >/dev/null 2>&1; then
    "$LUA" "$PKG/tests/settings-transaction.lua" "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "settings transaction fault-injection tests"
    pass "config/profile transaction restores both files after commit failure and simulated interruption"
else
    echo "skip - settings transaction fault-injection tests (set LUA to lua5.1/texlua)"
fi

mkdir -p "$ROOT/etc/crontabs" "$ROOT/cache"
printf '# keep this cron entry\n0 5 * * * /bin/true\n' > "$ROOT/etc/crontabs/root"
printf '# keep this sysupgrade entry\n/etc/keepme\n' > "$ROOT/etc/sysupgrade.conf"
printf 'unrelated\n' > "$ROOT/cache/keep.txt"
run_install || { cat "$ROOT/install.out" >&2; fail "first install"; }
assert_file "$ROOT/etc/pwbench/activate.sh"
assert_file "$ROOT/etc/pwbench/worker.sh"
assert_file "$ROOT/etc/pwbench/transfer-metrics.sh"
assert_eq "$(cat "$ROOT/etc/pwbench/VERSION")" "$(cat "$PKG/VERSION")"
assert_eq "$(grep -c '^[DF]' "$ROOT/etc/pwbench/backup/"*/manifest)" 27
assert_file "$ROOT/etc/pwbench/subupdate.sh"
assert_file "$ROOT/etc/pwbench/diag.sh"
assert_file "$ROOT/etc/pwbench/wan-baseline.sh"
[ -x "$ROOT/etc/pwbench/wan-baseline.sh" ] || fail "wan-baseline.sh is not executable after install"
[ -x "$ROOT/etc/pwbench/diag.sh" ] || fail "diag.sh is not executable after install"
[ -x "$ROOT/etc/pwbench/subupdate.sh" ] || fail "subupdate.sh is not executable after install"
assert_eq "$(grep -c '^results_quota_mb=64$' "$ROOT/etc/pwbench/config")" 1
grep -Fqx '# keep this cron entry' "$ROOT/etc/crontabs/root" || fail "cron content lost"
grep -Fqx '# keep this sysupgrade entry' "$ROOT/etc/sysupgrade.conf" || fail "sysupgrade content lost"
pass "first install creates a complete manifest and preserves unrelated entries"

if run_rollback '../../etc/passwd' 2>/dev/null; then fail "invalid backup ID accepted"; fi
pass "rollback rejects path traversal backup IDs"

FIRST=$(for d in "$ROOT/etc/pwbench/backup/"*; do printf '%s\n' "$d"; done | sort -r | head -n 1)
# Simulate a backup manifest created by 1.7.x, before VERSION was a managed file.
sed '/^F[[:space:]]version[[:space:]]/d' "$FIRST/manifest" > "$FIRST/manifest.old"
mv "$FIRST/manifest.old" "$FIRST/manifest"
mkdir -p "$ROOT/etc/pwbench/results"
printf 'later result\n' > "$ROOT/etc/pwbench/results/20261125_110000.meta"
printf 'user data\n' > "$ROOT/etc/pwbench/user.data"
run_rollback "${FIRST##*/}" || { cat "$ROOT/rollback.out" >&2; fail "first-install rollback"; }
assert_file "$ROOT/etc/pwbench/results/20261125_110000.meta"
assert_file "$ROOT/etc/pwbench/user.data"
assert_absent "$ROOT/etc/pwbench/engine.sh"
assert_absent "$ROOT/usr/view"
grep -Fqx '# keep this cron entry' "$ROOT/etc/crontabs/root" || fail "first rollback lost cron"
grep -Fqx '# keep this sysupgrade entry' "$ROOT/etc/sysupgrade.conf" || fail "first rollback lost sysupgrade"
pass "rollback accepts legacy manifests and preserves later results and user files"

run_install || { cat "$ROOT/install.out" >&2; fail "reinstall after rollback"; }
printf '1.7.2\n' > "$ROOT/etc/pwbench/VERSION"
printf 'custom=value\n' >> "$ROOT/etc/pwbench/config"
mkdir -p "$ROOT/etc/pwbench/results"
printf 'preserved result\n' > "$ROOT/etc/pwbench/results/20261125_120000.meta"
run_install || { cat "$ROOT/install.out" >&2; fail "update install"; }
assert_eq "$(cat "$ROOT/etc/pwbench/VERSION")" "$(cat "$PKG/VERSION")"
assert_eq "$(grep -c '^custom=value$' "$ROOT/etc/pwbench/config")" 1
assert_file "$ROOT/etc/pwbench/results/20261125_120000.meta"
LATEST=$(for d in "$ROOT/etc/pwbench/backup/"*; do printf '%s\n' "$d"; done | sort -r | head -n 1)
run_rollback "${LATEST##*/}" || { cat "$ROOT/rollback.out" >&2; fail "update rollback"; }
assert_eq "$(cat "$ROOT/etc/pwbench/VERSION")" 1.7.2
assert_file "$ROOT/etc/pwbench/results/20261125_120000.meta"
assert_eq "$(grep -c '^custom=value$' "$ROOT/etc/pwbench/config")" 1
assert_eq "$(grep -c '^\* \* \* \* \* .*schedule.sh' "$ROOT/etc/crontabs/root")" 1
pass "update rollback restores files without deleting results or duplicating cron"

cp "$ROOT/etc/pwbench/engine.sh" "$ROOT/engine.real"
cat > "$ROOT/etc/pwbench/engine.sh" <<'EOF'
#!/bin/sh
trap 'exit 143' INT TERM
run=20261125_999999
while [ $# -gt 0 ]; do [ "$1" = --run ] && run=$2; shift; done
printf 'status=running\nrun=%s\nmode=quick\nowner_pid=%s\n' "$run" "$$" > "$PWB_RUN/state"
while :; do sleep 1; done
EOF
chmod 755 "$ROOT/etc/pwbench/engine.sh"
run_runner start --mode quick > "$ROOT/runner-start.out" 2>&1 || { cat "$ROOT/runner-start.out" >&2; fail "runner start"; }
ENGINE_PID=$(sed -n 's/^OK: started pid=//p' "$ROOT/runner-start.out")
case "$ENGINE_PID" in ''|*[!0-9]*) fail "runner did not publish a PID" ;; esac
if run_runner start --mode quick > "$ROOT/runner-second.out" 2>&1; then fail "concurrent start accepted"; fi
grep -Fq 'already running' "$ROOT/runner-second.out" || fail "concurrent start diagnostic"
run_install || { cat "$ROOT/install.out" >&2; fail "install during execution"; }
if alive "$ENGINE_PID"; then fail "install left the old engine running"; fi
assert_absent "$ROOT/run/engine.pid"
grep -Fq 'coordinated node scheduler' "$ROOT/etc/pwbench/engine.sh" || fail "install did not replace the engine"
pass "concurrent start is rejected and install stops a running engine"

run_activate 'passwall2.@global[0].node' node1 old || { cat "$ROOT/activate.out" >&2; fail "successful activation"; }
assert_eq "$(current_node)" node1
assert_eq "$(sed -n 's/.*rc=//p' "$ROOT/run/apply.rc")" 0
assert_absent "$ROOT/run/applying"
pass "activation commits the selected node and publishes success"

set_node other
if run_activate 'passwall2.@global[0].node' node1 old; then fail "stale activation snapshot accepted"; fi
assert_eq "$(current_node)" other
pass "activation rejects a stale previous-node snapshot without changing UCI"

set_node old
export MOCK_FAIL_NEW=1
if run_activate 'passwall2.@global[0].node' node1 old; then fail "failed activation returned success"; fi
assert_eq "$(current_node)" old
assert_eq "$(sed -n 's/.*rc=//p' "$ROOT/run/apply.rc")" 1
grep -Fq 'rollback succeeded' "$ROOT/run/apply.message" || fail "rollback status missing"
export MOCK_FAIL_NEW=0
pass "failed PassWall restart automatically restores the previous node"

export MOCK_HEALTH=0 MOCK_PIDOF=0
if run_activate 'passwall2.@global[0].node' node1 old; then fail "unhealthy activation returned success"; fi
assert_eq "$(current_node)" old
grep -Fq 'health check failed' "$ROOT/run/apply.message" || fail "health failure missing"
export MOCK_HEALTH=1 MOCK_PIDOF=1
pass "service health failure triggers rollback"

set_node old
export MOCK_COMMIT_FAIL=1
if run_activate 'passwall2.@global[0].node' node1 old; then fail "failed commit returned success"; fi
assert_eq "$(current_node)" old
assert_eq "$(sed -n 's/.*rc=//p' "$ROOT/run/apply.rc")" 2
export MOCK_COMMIT_FAIL=0
pass "failed UCI commit is reported with rollback failure"

export MOCK_NODE=1 PWB_PATH="$BIN:/usr/bin:/bin"
export PWB_TMP="$ROOT/passwall" PWB_LOCK="$ROOT/passwall.lock" MOCK_CURL_LOG="$ROOT/curl.log"
mkdir -p "$PWB_TMP"
PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" PWB_APPSH="$APP" \
PWB_LIFECYCLE_LOCK="$ROOT/lock/pwbench.lock" \
    sh "$PKG/etc/pwbench/engine.sh" --run 20261125_130000 --mode quick --dref 0 \
    > "$ROOT/engine.out" 2>&1 || { cat "$ROOT/engine.out" >&2; fail "quick engine run"; }
assert_file "$ROOT/etc/pwbench/results/20261125_130000.meta"
assert_eq "$(sed -n 's/^dref=//p' "$ROOT/etc/pwbench/results/20261125_130000.meta")" 10
assert_eq "$(sed -n 's/^tested=//p' "$ROOT/etc/pwbench/results/20261125_130000.meta")" 1
assert_eq "$(sed -n 's/^dead=//p' "$ROOT/etc/pwbench/results/20261125_130000.meta")" 1
assert_eq "$(wc -l < "$ROOT/curl.log" | tr -d ' ')" 12
assert_eq "$(sed -n '2p' "$ROOT/etc/pwbench/results/20261125_130000.quick.tsv" | cut -f25)" '-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1'
assert_absent "$ROOT/run/applying"
pass "quick engine clamps dref and runs each latency sample as an independent curl"

: > "$ROOT/curl.log"
rm -f "$PWB_TMP"/pwbench_*.json "$PWB_TMP/mock-listener-seen"
MOCK_CURL_OK=1 MOCK_SPEED_OK=1 PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" PWB_APPSH="$APP" \
PWB_LIFECYCLE_LOCK="$ROOT/lock/pwbench.lock" PWB_PATH="$BIN:/usr/bin:/bin" \
    sh "$PKG/etc/pwbench/engine.sh" --run 20261125_130001 --mode quick --dref 100 \
    > "$ROOT/engine-success.out" 2>&1 || { cat "$ROOT/engine-success.out" >&2; fail "successful independent probe run"; }
assert_eq "$(wc -l < "$ROOT/curl.log" | tr -d ' ')" 6
assert_eq "$(sed -n '2p' "$ROOT/etc/pwbench/results/20261125_130001.quick.tsv" | cut -f25)" '100.00,100.00,100.00,100.00,100.00,100.00'
assert_eq "$(sed -n 's/^ok=//p' "$ROOT/etc/pwbench/results/20261125_130001.meta")" 1
pass "successful independent samples are saved with raw millisecond precision"

# Scheduled runs must honor the large stage counts, calculate the estimate
# against valid nodes, and rely on the saved warning acknowledgment rather than
# rejecting a run at a fixed 2 GB aggregate ceiling. Use a deterministic successful
# Baseline fixture here; the separate WAN mock suite exercises real path/provider logic.
cat > "$ROOT/etc/pwbench/wan-baseline.sh" <<'EOF'
#!/bin/sh
printf 'state=complete\nupdated=%s\nfinished=%s\nprovider=cloudflare\nserver=speed.cloudflare.com\ndevice=wan\npath=verified\npath_note=mock_verified\nprobe_ok=1\nbase_state=measured\ndown_mbps=300\nup_mbps=100\nping_ms=20\nreason=ok\n' "$(date +%s)" "$(date +%s)" > "$PWB_BASE/wan-baseline-report"
exit 0
EOF
chmod 755 "$ROOT/etc/pwbench/wan-baseline.sh"
mkdir -p "$ROOT/schedule-bin"
cat > "$ROOT/schedule-bin/date" <<'EOF'
#!/bin/sh
case "$1" in
    +%H:%M) echo 00:05 ;;
    +%Y%m%d) echo 20261125 ;;
    +%Y%m%d_%H%M%S) echo 20261125_000500 ;;
    *) echo '2026-11-25 00:05:00' ;;
esac
EOF
chmod 755 "$ROOT/schedule-bin/date"
cat > "$ROOT/etc/pwbench/config" <<'EOF'
schedule_enabled=1
schedule_time=00:00
mode=full
full_top=500
top=500
mid_top=1000
mid_streams=4
mid_mb=4
streams=8
dl_mb=20
up_mb=10
samples=6
dref=100
sites=g,yt,cg,tg,ig
schedule_warning_ack=1
parallel_nodes=2
max_total_streams=8
wan_aware=1
wan_target_mbps=225
wan_headroom_pct=20
wan_known_mbps=0
node_streams=
schedule_warning_ack_signature=v2|mode=full|top=500|mid_top=1000|mid_streams=4|mid_mb=4|streams=8|dl_mb=20|up_mb=10|samples=6|dref=100|sites=g,yt,cg,tg,ig|wan_aware=1|wan=cloudflare,10,4,99,0,5,30,endpoints=3068624128:5|bufferbloat=0|node_streams=|nodes=10|baseline=1
EOF
sed -i 's/^schedule_warning_ack=1$/schedule_warning_ack=0/' "$ROOT/etc/pwbench/config"
PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" PWB_PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" \
    PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" sh "$PKG/etc/pwbench/schedule.sh"
sed -i 's/^schedule_warning_ack=0$/schedule_warning_ack=1/' "$ROOT/etc/pwbench/config"
# Any change to acknowledged traffic inputs must invalidate scheduled consent.
sed -i 's/^mid_top=1000$/mid_top=999/' "$ROOT/etc/pwbench/config"
MOCK_NODE_COUNT=10 MOCK_NODE=1 PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" PWB_PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" \
    PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" sh "$PKG/etc/pwbench/schedule.sh"
grep -Fq 'reason=warning_ack_stale' "$ROOT/etc/pwbench/schedule-history.log" || fail "scheduler accepted a stale traffic acknowledgment"
sed -i 's/^mid_top=999$/mid_top=1000/' "$ROOT/etc/pwbench/config"
# A subscription update that changes the eligible node count also expires consent.
MOCK_NODE_COUNT=11 MOCK_NODE=1 PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" PWB_PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" \
    PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" sh "$PKG/etc/pwbench/schedule.sh"
grep -Fq 'reason=warning_ack_stale' "$ROOT/etc/pwbench/schedule-history.log" || fail "scheduler accepted an acknowledgment for an older node count"
cat > "$ROOT/etc/pwbench/runner.sh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" > "$MOCK_TEST_ROOT/scheduled-run.args"
run=
while [ "$#" -gt 0 ]; do
    case "$1" in
        --run) run=$2; shift 2 ;;
        *) shift ;;
    esac
done
printf 'status=running\nrun=%s\n' "$run" > "$PWB_RUN/state"
exit 0
EOF
chmod 755 "$ROOT/etc/pwbench/runner.sh"
MOCK_NODE_COUNT=10 MOCK_NODE=1 PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" PWB_PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" \
    PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" sh "$PKG/etc/pwbench/schedule.sh"
grep -Fq 'status=started reason=accepted' "$ROOT/etc/pwbench/schedule-history.log" || fail "scheduler did not accept a run above the old 2 GB ceiling"
grep -Fq 'estimate_mb=3353' "$ROOT/etc/pwbench/schedule-history.log" || fail "scheduler did not include required WAN Baseline traffic in estimate"
grep -Fq -- '--top 500' "$ROOT/scheduled-run.args" || fail "scheduler still clips full-stage count to 50"
grep -Fq -- '--baseline 1' "$ROOT/scheduled-run.args" || fail "scheduler did not force Baseline for WAN-aware run"
# WAN-aware itself makes Baseline mandatory even if the legacy baseline toggle is off.
stale0=$(grep -c 'reason=warning_ack_stale' "$ROOT/etc/pwbench/schedule-history.log" || true)
printf 'baseline=1\n' >> "$ROOT/etc/pwbench/config"
rm -f "$ROOT/run/state" "$ROOT/run/schedule.lock" "$ROOT/etc/pwbench/schedule.last" 2>/dev/null || true
MOCK_NODE_COUNT=10 MOCK_NODE=1 PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" PWB_PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" \
    PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" sh "$PKG/etc/pwbench/schedule.sh"
stale1=$(grep -c 'reason=warning_ack_stale' "$ROOT/etc/pwbench/schedule-history.log" || true)
assert_eq "$stale1" "$stale0"
grep -Fq 'estimate_mb=3353' "$ROOT/etc/pwbench/schedule-history.log" || fail "scheduler did not include Baseline traffic"
grep -Fq -- '--baseline 1' "$ROOT/scheduled-run.args" || fail "scheduler did not pass mandatory Baseline"
sed -i '/^baseline=1$/d' "$ROOT/etc/pwbench/config"
pass "WAN-aware scheduling always includes and requires direct Baseline capacity"
# If a scheduled direct Baseline fails or lacks a required direction, skip cleanly.
cat > "$ROOT/etc/pwbench/wan-baseline.sh" <<'EOF'
#!/bin/sh
printf 'state=failed\nupdated=%s\nfinished=%s\nprovider=cloudflare\nserver=speed.cloudflare.com\ndevice=wan\npath=unverified\npath_note=mock_route_unverified\nprobe_ok=0\nbase_state=not_run\ndown_mbps=0\nup_mbps=0\nping_ms=0\nreason=mock_route_unverified\n' "$(date +%s)" "$(date +%s)" > "$PWB_BASE/wan-baseline-report"
exit 0
EOF
chmod 755 "$ROOT/etc/pwbench/wan-baseline.sh"
rm -f "$ROOT/run/state" "$ROOT/run/schedule.lock" "$ROOT/etc/pwbench/schedule.last" "$ROOT/scheduled-run.args" 2>/dev/null || true
MOCK_NODE_COUNT=10 MOCK_NODE=1 PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" PWB_PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" \
    PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" sh "$PKG/etc/pwbench/schedule.sh"
grep -Fq 'reason=wan_baseline_unavailable' "$ROOT/etc/pwbench/schedule-history.log" || fail "scheduler did not record Baseline skip reason"
assert_absent "$ROOT/scheduled-run.args"
pass "scheduled run skips and records reason when direct Baseline is unavailable"
pass "scheduler binds consent to traffic settings and node count while allowing acknowledged runs above 2 GB"

# Regression (2.3.8): minutes 08/09 are invalid octal in BusyBox ash/dash. The
# scheduler must parse them as decimal both for the saved time and for "now".
cat > "$ROOT/schedule-bin/date" <<'EOF'
#!/bin/sh
case "$1" in
    +%H:%M) echo 00:09 ;;
    +%Y%m%d) echo 20261126 ;;
    +%Y%m%d_%H%M%S) echo 20261126_000900 ;;
    *) echo '2026-11-26 00:09:00' ;;
esac
EOF
sed -i 's/^schedule_time=.*/schedule_time=00:08/' "$ROOT/etc/pwbench/config"
oct_before=$(grep -c 'reason=warning_ack_stale' "$ROOT/etc/pwbench/schedule-history.log" || true)
MOCK_NODE_COUNT=11 MOCK_NODE=1 PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" PWB_PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" \
    PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" sh "$PKG/etc/pwbench/schedule.sh" 2>"$ROOT/octal.err" || true
oct_after=$(grep -c 'reason=warning_ack_stale' "$ROOT/etc/pwbench/schedule-history.log" || true)
if grep -qi 'illegal number\|arithmetic syntax' "$ROOT/octal.err"; then fail "scheduler still treats minutes 08/09 as octal"; fi
[ "$oct_after" -gt "$oct_before" ] || fail "scheduler did not reach the consent check at minute 08/09"
sed -i 's/^schedule_time=.*/schedule_time=23:55/' "$ROOT/etc/pwbench/config"
cat > "$ROOT/schedule-bin/date" <<'EOF'
#!/bin/sh
case "$1" in
    +%H:%M) echo 00:00 ;;
    +%Y%m%d) echo 20261127 ;;
    +%Y%m%d_%H%M%S) echo 20261127_000000 ;;
    *) echo '2026-11-27 00:00:00' ;;
esac
EOF
history_before=$(wc -l < "$ROOT/etc/pwbench/schedule-history.log" | tr -d ' ')
PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" PWB_PATH="$ROOT/schedule-bin:$BIN:/usr/bin:/bin" \
    PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" sh "$PKG/etc/pwbench/schedule.sh" 2>"$ROOT/midnight.err" || true
history_after=$(wc -l < "$ROOT/etc/pwbench/schedule-history.log" | tr -d ' ')
assert_eq "$history_after" "$history_before"
if grep -qi 'illegal number\|arithmetic syntax' "$ROOT/midnight.err"; then fail "scheduler arithmetic failed at midnight boundary"; fi
sed -i 's/^schedule_time=.*/schedule_time=00:00/' "$ROOT/etc/pwbench/config"
pass "scheduler parses minutes 08 and 09 as decimal and rejects retry windows crossing midnight"

# A stale raw acknowledgment must not be reinterpreted as a fresh user action
# when the browser resubmits its still-checked checkbox after config drift.
CTRL="$PKG/usr/lib/lua/luci/controller/pwbench.lua"
VIEW="$PKG/usr/lib/lua/luci/view/pwbench/main.htm"
grep -Fq 'local previous_ack_raw = previous_config.schedule_warning_ack == "1"' "$CTRL" || fail "controller does not preserve raw persisted acknowledgment state"
grep -Fq 'local ack_explicit = http.formvalue("schedule_warning_ack_explicit") == "1"' "$CTRL" || fail "controller does not require an explicit fresh acknowledgment action"
grep -Fq 'if not same_valid_ack and not ack_explicit then' "$CTRL" || fail "controller may accept a stale checked acknowledgment as fresh consent"
grep -Fq 'schedule_warning_ack_explicit:' "$VIEW" || fail "UI does not distinguish a fresh checkbox acknowledgment from a carried-over value"
grep -Fq 'trafficSettingsChanged' "$VIEW" || fail "UI does not detect changes that invalidate scheduled traffic consent"
grep -Fq 'تأیید مجدد لازم است' "$VIEW" || fail "UI does not warn that scheduled traffic consent must be renewed"
grep -Fq 'fillSettings();' "$VIEW" || fail "successful config save does not reconcile settings controls from server response"
# Ensure the reconciliation occurs in the successful POST response handler.
"$NODE" - "$VIEW" <<'NODE'
const fs=require('fs');
const s=fs.readFileSync(process.argv[2],'utf8');
const start=s.indexOf('function saveSettings(){');
const end=s.indexOf('/* ---------------- dashboard summary',start);
if(start<0||end<0) throw new Error('saveSettings function not found');
const f=s.slice(start,end);
const ok=f.indexOf('if(r.ok){');
const fill=f.indexOf('fillSettings();',ok);
const theme=f.indexOf('applyTheme(',ok);
if(ok<0||fill<ok||theme<fill) throw new Error('server response does not refresh form controls before rendering');
if(!f.slice(ok,fill).includes('App.config = r.config;')) throw new Error('server config is not assigned before form refresh');
NODE
grep -Fq 'local function commit_settings_pair' "$CTRL" || fail "config/profile pair is not committed through a transaction"
grep -Fq 'recover_settings_transaction()' "$CTRL" || fail "settings transaction recovery is missing"
grep -Fq 'fh:write(data)' "$CTRL" || fail "atomic writer does not write through checked file handles"
grep -Fq 'fh:flush()' "$CTRL" || fail "atomic writer does not flush before rename"
grep -Fq 'atomic_write_file(BASE .. "/notify.conf", notify_data, "600")' "$CTRL" || fail "notification config is not saved atomically"
if grep -Fq 'io.open(BASE .. "/notify.conf", "w")' "$CTRL"; then fail "notification config still uses direct truncating write"; fi
pass "stale schedule consent cannot be silently re-acknowledged and UI controls follow authoritative server state"
if PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" PWB_LIFECYCLE_LOCK="$ROOT/lock/pwbench.lock" PWB_PATH="$BIN:/usr/bin:/bin" \
    sh "$PKG/etc/pwbench/engine.sh" --top > "$ROOT/cli.out" 2>&1; then
    fail "missing CLI value accepted"
fi
grep -Fq 'requires a value' "$ROOT/cli.out" || { cat "$ROOT/cli.out" >&2; fail "missing CLI value diagnostic"; }
pass "engine rejects a missing option value"

if PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" PWB_LIFECYCLE_LOCK="$ROOT/lock/pwbench.lock" PWB_PATH="$BIN:/usr/bin:/bin" \
    sh "$PKG/etc/pwbench/engine.sh" --run 20261125_140011 --node-streams '../bad=2' > "$ROOT/stream-map.out" 2>&1; then
    fail "unsafe per-node stream map accepted"
fi
grep -Fq 'invalid node stream override' "$ROOT/stream-map.out" || fail "unsafe stream map diagnostic missing"
pass "engine rejects an unsafe per-node stream map"

assert_eq "$(grep -Fc 'item:match("^([A-Za-z0-9_-]+)=([1-8])$")' "$PKG/usr/lib/lua/luci/controller/pwbench.lua")" 2
grep -Fq 'var pair=items[i].match(/^([A-Za-z0-9_-]+)=([1-8])$/);' "$PKG/usr/lib/lua/luci/view/pwbench/main.htm" || fail "view stream override pattern mismatch"
grep -Fq '"parallel_mode", "parallel_nodes", "max_total_streams", "wan_aware"' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "global scheduler setting precedence missing"
if grep -Eq '^(parallel_mode|parallel_nodes|max_total_streams|wan_aware|wan_target_mbps|wan_direction|wan_down_limit_mbps|wan_up_limit_mbps)=' "$PKG/etc/pwbench/profiles/"*.conf; then fail "router-wide scheduler settings leaked into profiles"; fi
pass "controller and view accept safe node IDs and keep hardware controls global"

if sh "$PKG/etc/pwbench/exitip.sh" '../bad' > "$ROOT/exitip.out" 2>&1; then fail "unsafe exit-IP node accepted"; fi
if sh "$PKG/etc/pwbench/notify.sh" '../bad' > "$ROOT/notify.out" 2>&1; then fail "unsafe notification run accepted"; fi
pass "exit-IP and notifier reject unsafe identifiers"

for script in worker.sh engine.sh exitip.sh; do
    grep -Fq 'proxy_for_config() (' "$PKG/etc/pwbench/$script" || fail "exact proxy matcher missing: $script"
    if grep -Fq '*"xray run -c $' "$PKG/etc/pwbench/$script"; then fail "prefix proxy match remains: $script"; fi
done
pass "proxy cleanup matches exact executable and config arguments"

export MOCK_NODE=1 MOCK_NODE_COUNT=1 MOCK_SPEED_OK=0 MOCK_CURL_OK=0
export MOCK_STICKY_PORT=0 MOCK_APP_FAIL=0 MOCK_SLOW_CURL=0
rm -f "$ROOT/passwall"/pwbench_* "$ROOT/run/state"

mkdir -p "$ROOT/symlink-target"
ln -s "$ROOT/symlink-target" "$ROOT/symlink-run"
if PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/symlink-run" PWB_APPSH="$APP" \
    PWB_LIFECYCLE_LOCK="$ROOT/lock/pwbench.lock" PWB_PATH="$BIN:/usr/bin:/bin" \
    sh "$PKG/etc/pwbench/engine.sh" --run 20261125_140000 --mode quick > "$ROOT/symlink.out" 2>&1; then
    fail "symlinked runtime accepted"
fi
assert_absent "$ROOT/symlink-target/state"
pass "engine rejects a symlinked runtime before writing state"

export MOCK_CURL_OK=1 PWB_TEST_PATH="$BIN:/usr/bin:/bin"
mkdir -p "$ROOT/sys/class/thermal/thermal_zone0" "$ROOT/sys/devices/system/cpu/cpufreq/policy0"
printf '85000\n' > "$ROOT/sys/class/thermal/thermal_zone0/temp"
printf '1200000\n' > "$ROOT/sys/devices/system/cpu/cpufreq/policy0/scaling_cur_freq"
export MOCK_REMOVE_SENSOR="$ROOT/sys/class/thermal/thermal_zone0/temp"
PWB_SYSFS_ROOT="$ROOT/sys" run_engine --run 20261125_140001 --mode quick --samples 3 > "$ROOT/sensors.out" 2>&1 || { cat "$ROOT/sensors.out" >&2; fail "sensor fixture run"; }
unset MOCK_REMOVE_SENSOR
assert_eq "$(sed -n 's/^router_temp_max_c=//p' "$ROOT/etc/pwbench/results/20261125_140001.meta")" 85.0
assert_eq "$(sed -n 's/^temp_c=//p' "$ROOT/run/router.tsv")" unsupported
assert_eq "$(sed -n 's/^temp_max_c=//p' "$ROOT/run/router.tsv")" 85.0
assert_eq "$(sed -n 's/^router_freq_avg_khz=//p' "$ROOT/etc/pwbench/results/20261125_140001.meta")" 1200000
assert_eq "$(sed -n 's/^result_schema=//p' "$ROOT/etc/pwbench/results/20261125_140001.meta")" 2
pass "resource sampler separates live unsupported temperature from historical maximum"

mkdir -p "$ROOT/empty-sys"
PWB_SYSFS_ROOT="$ROOT/empty-sys" run_engine --run 20261125_140002 --mode quick --samples 3 > "$ROOT/unsupported.out" 2>&1 || { cat "$ROOT/unsupported.out" >&2; fail "unsupported sensor run"; }
assert_eq "$(sed -n 's/^router_temp_max_c=//p' "$ROOT/etc/pwbench/results/20261125_140002.meta")" unsupported
assert_eq "$(sed -n 's/^router_freq_avg_khz=//p' "$ROOT/etc/pwbench/results/20261125_140002.meta")" unsupported
pass "unsupported sensors are recorded as unsupported rather than fabricated zero"

export MOCK_NODE_COUNT=2 MOCK_SPEED_OK=0 MOCK_CURL_OK=0
PWB_PROC_ROOT=/proc PWB_SYSFS_ROOT=/sys PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140012 --mode quick --samples 3 > "$ROOT/wan-failure.out" 2>&1 || { cat "$ROOT/wan-failure.out" >&2; fail "wide node-failure run"; }
wide_flags=$(sed -n 's/^validity_flags=//p' "$ROOT/etc/pwbench/results/20261125_140012.meta")
case ",$wide_flags," in *,wan,*) ;; *) fail "widespread failure was not flagged as possible WAN impairment" ;; esac
case ",$wide_flags," in *,node,*) fail "widespread failure was mislabeled as node-only impairment" ;; esac
export MOCK_NODE_COUNT=1 MOCK_CURL_OK=1 MOCK_SPEED_OK=1
pass "widespread simultaneous node failure is distinguished from node-only loss"

export MOCK_PARTIAL_ONCE=1 MOCK_PARTIAL_MARK="$ROOT/partial.once" MOCK_APP_LOG="$ROOT/app-partial.log" MOCK_SLOW_CURL=0
PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140018 --mode full --nodes node1 \
    --parallel 1 --parallel-mode manual --streams 1 --dl 1 --up 0 --wan-aware 0 --samples 3 --sites g \
    > "$ROOT/partial-transfer.out" 2>&1 || { cat "$ROOT/partial-transfer.out" >&2; fail "bounded partial transfer run"; }
unset MOCK_PARTIAL_ONCE MOCK_PARTIAL_MARK
assert_eq "$(sed -n 's/^transfer_partial_samples=//p' "$ROOT/etc/pwbench/results/20261125_140018.meta")" 1
assert_eq "$(sed -n 's/^transfer_invalid_samples=//p' "$ROOT/etc/pwbench/results/20261125_140018.meta")" 0
awk -F '\t' 'NR>1 && $16+0>0 {ok=1} END {exit !ok}' "$ROOT/etc/pwbench/results/20261125_140018.full.tsv" || fail "bounded partial transfer did not produce a valid speed"
pass "worker completes a partial chunk from actual transferred bytes and records it as valid"

export MOCK_NODE_COUNT=3 MOCK_SPEED_OK=1 MOCK_APP_LOG="$ROOT/app-concurrent.log" MOCK_SLOW_CURL=1 MOCK_SLOW_SECONDS=0.5
: > "$MOCK_APP_LOG"
mkdir -p "$ROOT/proc-concurrent"
printf 'MemAvailable: 65536 kB\nMemFree: 32768 kB\nBuffers: 0 kB\nCached: 0 kB\n' > "$ROOT/proc-concurrent/meminfo"
printf '0.10 0.10 0.10 1/100 100\n' > "$ROOT/proc-concurrent/loadavg"
printf '1000.00 1000.00\n' > "$ROOT/proc-concurrent/uptime"
export PWB_PROC_ROOT="$ROOT/proc-concurrent" PWB_SYSFS_ROOT="$ROOT/empty-sys" PWB_TEST_PATH="$BIN:/usr/bin:/bin"
run_engine --run 20261125_140003 --mode full --nodes node1,node2,node3 \
    --parallel 3 --parallel-mode manual --max-total-streams 8 --streams 2 --dl 1 --up 0 --wan-aware 0 --samples 3 --sites g \
    > "$ROOT/concurrent.out" 2>&1 || { cat "$ROOT/concurrent.out" >&2; fail "concurrent full run"; }
assert_eq "$(sed -n 's/^tested=//p' "$ROOT/etc/pwbench/results/20261125_140003.meta")" 3
assert_eq "$(sed -n 's/^ok=//p' "$ROOT/etc/pwbench/results/20261125_140003.meta")" 3
assert_eq "$(cut -f2 "$ROOT/etc/pwbench/results/20261125_140003.full.tsv" | sort -u | wc -l | tr -d ' ')" 4
assert_eq "$(awk -F '\t' 'NR>1{if($28!=2)bad=1}END{print bad+0}' "$ROOT/etc/pwbench/results/20261125_140003.full.tsv")" 0
assert_eq "$(cut -f2 "$MOCK_APP_LOG" | sort -u | wc -l | tr -d ' ')" 3
assert_eq "$(sed -n 's/^t_full_ms=//p' "$ROOT/etc/pwbench/results/20261125_140003.meta")" "$(sed -n 's/^t_full_ms=//p' "$ROOT/run/state")"
case "$(sed -n 's/^t_full_ms=//p' "$ROOT/run/state")" in ''|*[!0-9]*) fail "live full-stage timing missing" ;; esac
span=$(awk -F '\t' 'NR==1{first=$3;last=$3}{last=$3}END{printf "%.3f",(last-first)/1000000000}' "$MOCK_APP_LOG")
awk -v s="$span" 'BEGIN {exit !(s<10)}' || fail "node workers did not overlap (span=$span)"
assert_eq "$(sed -n 's/^selected_nodes=//p' "$ROOT/etc/pwbench/results/20261125_140003.meta")" 3
assert_eq "$(sed -n 's/^valid_nodes=//p' "$ROOT/etc/pwbench/results/20261125_140003.meta")" 3
transfer_diag_rows=$(sed -n 's/^transfer_diag_rows=//p' "$ROOT/etc/pwbench/results/20261125_140003.meta")
[ "${transfer_diag_rows:-0}" -gt 0 ] || fail "worker transfer diagnostics were not retained in run metadata"
grep -q '^transfer_diag_1=' "$ROOT/etc/pwbench/results/20261125_140003.meta" || fail "per-worker transfer details missing from run metadata"
pass "three nodes overlap on unique ports with two independent streams each and retain transfer diagnostics"
for key in transfer_wait_failures transfer_spawn_missing_rows transfer_aggregate_failures transfer_reason_rows; do
    grep -Eq "^${key}=[0-9]+$" "$ROOT/etc/pwbench/results/20261125_140003.meta" || fail "missing transfer diagnostic metadata key: $key"
done
assert_eq "$(sed -n 's/^transfer_aggregate_failures=//p' "$ROOT/etc/pwbench/results/20261125_140003.meta")" 0
assert_eq "$(sed -n 's/^transfer_reason_rows=//p' "$ROOT/etc/pwbench/results/20261125_140003.meta")" 0
grep -Eq '^transfer_diag_1=[^,]+,[^,]+,[^,]+,[0-9]+,[0-9]+,[0-9]+,[0-9]+,[0-9]+,[0-9]+,[0-9]+,[0-9]+,[0-9]+,[0-9]+,0,none,[0-9,]+,[0-9]+\.[0-9][0-9],none$' "$ROOT/etc/pwbench/results/20261125_140003.meta" || fail "multi-stream speed aggregation produced an invalid result"
pass "multi-stream speed aggregation preserves per-stream record boundaries and does not create false speed flags"

# Four simultaneous streams reproduce the router's normal Mid-stage stream count.
export MOCK_NODE_COUNT=1 MOCK_SPEED_OK=1 MOCK_APP_LOG="$ROOT/app-four-stream.log" MOCK_SLOW_CURL=0 MOCK_TRANSFER_TIME=0.200
: > "$MOCK_APP_LOG"
PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140019 --mode full --nodes node1 \
    --parallel 1 --parallel-mode manual --max-total-streams 8 --streams 4 --dl 1 --up 0 --wan-aware 0 --samples 3 --sites g \
    > "$ROOT/four-stream.out" 2>&1 || { cat "$ROOT/four-stream.out" >&2; fail "four-stream aggregation run"; }
assert_eq "$(sed -n 's/^transfer_aggregate_failures=//p' "$ROOT/etc/pwbench/results/20261125_140019.meta")" 0
assert_eq "$(sed -n 's/^transfer_reason_rows=//p' "$ROOT/etc/pwbench/results/20261125_140019.meta")" 0
awk -F '\t' 'NR>1 && $16+0>0 && $34 !~ /speed/ {ok=1} END {exit !ok}' "$ROOT/etc/pwbench/results/20261125_140019.full.tsv" || fail "four-stream transfer was marked speed-invalid or produced zero throughput"
pass "four-stream aggregation produces positive throughput without a false speed flag"

if run_engine --run 20261125_140017 --mode full --nodes node1,missingnode \
    --parallel 1 --parallel-mode manual --streams 1 --dl 1 --up 0 --wan-aware 0 --samples 3 --sites g \
    > "$ROOT/stale-node.out" 2>&1; then
    fail "engine silently accepted a missing selected node"
fi
grep -Fq 'selected node validation failed' "$ROOT/stale-node.out" || fail "stale selected node reason missing"
grep -Fq 'missingnode' "$ROOT/run/run.log" || fail "stale selected node ID missing from run log"
pass "engine refuses stale selected nodes instead of silently reducing the selection"

export MOCK_NODE_COUNT=1 MOCK_APP_LOG="$ROOT/app-normal.log" MOCK_SLOW_CURL=0
: > "$MOCK_APP_LOG"
PWB_PROC_ROOT="$ROOT/proc-concurrent" PWB_SYSFS_ROOT="$ROOT/empty-sys" PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140014 --mode normal \
    --top 1 --mid-top 1 --mid-streams 1 --mid-mb 1 --streams 1 --wan-aware 0 --samples 3 --sites g \
    > "$ROOT/normal-queue.out" 2>&1 || { cat "$ROOT/normal-queue.out" >&2; fail "normal full-stage queue run"; }
assert_eq "$(sed -n 's/^tested=//p' "$ROOT/etc/pwbench/results/20261125_140014.meta")" 1
assert_eq "$(sed -n 's/^full=//p' "$ROOT/etc/pwbench/results/20261125_140014.meta")" 1
assert_eq "$(sed -n 's/^ok=//p' "$ROOT/etc/pwbench/results/20261125_140014.meta")" 1
pass "normal full-stage queue is initialized from discovered nodes"

mkdir -p "$ROOT/proc-high-load"
printf 'MemAvailable: 65536 kB\nMemFree: 32768 kB\nBuffers: 0 kB\nCached: 0 kB\n' > "$ROOT/proc-high-load/meminfo"
printf 'cpu 100 0 100 100 0 0 0 0 0 0\n' > "$ROOT/proc-high-load/stat"
printf '100.00 100.00 100.00 1/100 100\n' > "$ROOT/proc-high-load/loadavg"
printf 'processor : 0\nprocessor : 1\nprocessor : 2\nprocessor : 3\n' > "$ROOT/proc-high-load/cpuinfo"
export MOCK_NODE_COUNT=2 MOCK_APP_LOG="$ROOT/app-adaptive.log" MOCK_SLOW_CURL=0
: > "$MOCK_APP_LOG"
PWB_PROC_ROOT="$ROOT/proc-high-load" PWB_SYSFS_ROOT="$ROOT/empty-sys" PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140013 --mode full --nodes node1,node2 \
    --parallel 4 --parallel-mode auto --max-total-streams 8 --streams 1 --dl 1 --up 0 --wan-aware 0 --samples 3 --sites g \
    > "$ROOT/adaptive.out" 2>&1 || { cat "$ROOT/adaptive.out" >&2; fail "adaptive high-load run"; }
assert_eq "$(sed -n 's/^parallel_mode=//p' "$ROOT/etc/pwbench/results/20261125_140013.meta")" auto
assert_eq "$(sed -n 's/^parallel_effective_peak=//p' "$ROOT/etc/pwbench/results/20261125_140013.meta")" 1
pass "adaptive scheduler reduces concurrency to one under high router load"

export MOCK_NODE_COUNT=4 MOCK_APP_LOG="$ROOT/app-cap.log" MOCK_SLOW_CURL=0
: > "$MOCK_APP_LOG"
PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140004 --mode full --nodes node1,node2,node3,node4 \
    --parallel 4 --parallel-mode manual --max-total-streams 4 --streams 4 --dl 1 --up 0 --wan-aware 0 --samples 3 --sites g \
    > "$ROOT/cap.out" 2>&1 || { cat "$ROOT/cap.out" >&2; fail "aggregate stream cap run"; }
assert_eq "$(awk -F '\t' 'NR>1{if($29!=1)bad=1}END{print bad+0}' "$ROOT/etc/pwbench/results/20261125_140004.full.tsv")" 0
assert_eq "$(cut -f2 "$MOCK_APP_LOG" | sort -u | wc -l | tr -d ' ')" 4
pass "aggregate stream cap is shared fairly across four concurrent nodes"

# Guard the adaptive transition edge: when existing workers already reserve
# the entire stream budget, the scheduler must wait rather than force one
# extra stream onto a newly admitted worker.
grep -Fq '[ "$max_parallel" -gt "$MAX_TOTAL_STREAMS" ] && max_parallel=$MAX_TOTAL_STREAMS' "$PKG/etc/pwbench/engine.sh" || fail "scheduler does not bound worker count by stream budget"
grep -Fq '[ "$limit" -ge 1 ] || break' "$PKG/etc/pwbench/engine.sh" || fail "scheduler does not reject zero-stream admission"
if grep -Fq '[ "$limit" -lt 1 ] && limit=1' "$PKG/etc/pwbench/engine.sh"; then fail "scheduler still promotes zero stream budget to one"; fi
grep -Fq '[ "$RS_NEXT" -le "$RS_TOTAL" ]' "$PKG/etc/pwbench/engine.sh" || fail "low-memory guard does not allow a fully drained stage to finish"
grep -Fq 'router memory below safe admission floor; stage stopped' "$PKG/etc/pwbench/engine.sh" || fail "low-memory zero-worker state can spin forever"
pass "adaptive scheduler enforces stream budget and exits safely on sustained low memory"

export MOCK_NODE_COUNT=1 MOCK_APP_LOG="$ROOT/app-port-collision.log" MOCK_OCCUPIED_PORT=49000 MOCK_SLOW_CURL=0
: > "$MOCK_APP_LOG"
PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140011 --mode full --nodes node1 \
    --parallel 1 --parallel-mode manual --max-total-streams 4 --streams 1 --dl 1 --up 0 --wan-aware 0 --samples 3 --sites g \
    > "$ROOT/port-collision.out" 2>&1 || { cat "$ROOT/port-collision.out" >&2; fail "wildcard port collision run"; }
assert_eq "$(cut -f2 "$MOCK_APP_LOG" | head -n 1)" 49001
unset MOCK_OCCUPIED_PORT
pass "port allocator skips wildcard IPv4 and IPv6 listeners"

# Regression: the allocator must recycle ports from completed/reaped slots.
# A queue longer than the ten-port range used to stall permanently at node 11.
export MOCK_NODE_COUNT=11 MOCK_NODE=1 MOCK_CURL_OK=1 MOCK_SPEED_OK=0
export MOCK_APP_LOG="$ROOT/app-port-reuse.log" MOCK_SLOW_CURL=0
: > "$MOCK_APP_LOG"
PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" PWB_APPSH="$APP" PWB_TMP="$ROOT/passwall" \
PWB_LOCK="$ROOT/passwall.lock" PWB_LIFECYCLE_LOCK="$ROOT/lock/pwbench.lock" PWB_PATH="$BIN:/usr/bin:/bin" \
    timeout 120 sh "$PKG/etc/pwbench/engine.sh" \
    --run 20261127_211101 --mode quick --nodes node1,node2,node3,node4,node5,node6,node7,node8,node9,node10,node11 \
    --parallel 2 --parallel-mode manual --max-total-streams 4 --wan-aware 0 --samples 3 --sites g \
    > "$ROOT/port-reuse.out" 2>&1 || { cat "$ROOT/port-reuse.out" >&2; fail "11-node quick run did not complete with a 10-port range"; }
assert_eq "$(sed -n 's/^tested=//p' "$ROOT/etc/pwbench/results/20261127_211101.meta")" 11
assert_eq "$(wc -l < "$MOCK_APP_LOG" | tr -d ' ')" 11
[ "$(cut -f2 "$MOCK_APP_LOG" | sort -u | wc -l | tr -d ' ')" -lt 11 ] || fail "no worker port was reused"
pass "worker ports are reused after slots are reaped; an 11-node queue completes"

# A genuine port exhaustion is fatal and must not leave the engine publishing
# a permanent running state with no active workers.
export MOCK_NODE_COUNT=1 MOCK_ALL_PORTS_OCCUPIED=1 MOCK_APP_LOG="$ROOT/app-port-exhaustion.log"
if PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" PWB_APPSH="$APP" PWB_TMP="$ROOT/passwall" \
   PWB_LOCK="$ROOT/passwall.lock" PWB_LIFECYCLE_LOCK="$ROOT/lock/pwbench.lock" PWB_PATH="$BIN:/usr/bin:/bin" \
   timeout 20 sh "$PKG/etc/pwbench/engine.sh" --run 20261127_211102 --mode quick --nodes node1 \
       --parallel 1 --parallel-mode manual --wan-aware 0 --samples 3 --sites g > "$ROOT/port-exhaustion.out" 2>&1; then
    fail "engine accepted a run with every worker port occupied"
fi
assert_eq "$(sed -n 's/^status=//p' "$ROOT/run/state")" error
grep -Fq 'no free worker port' "$ROOT/port-exhaustion.out" || fail "port exhaustion reason was not reported"
unset MOCK_ALL_PORTS_OCCUPIED
pass "fatal port exhaustion exits the scheduler and publishes an error instead of hanging"

export MOCK_NODE_COUNT=2 MOCK_SPEED_OK=1 MOCK_APP_LOG="$ROOT/app-wan.log" MOCK_CURL_LOG="$ROOT/wan-curl.log" MOCK_SLOW_CURL=1 MOCK_SLOW_SECONDS=1.2
: > "$MOCK_APP_LOG"; : > "$MOCK_CURL_LOG"
# One-run, download-only manual capacity replaces the removed permanent wan_known_mbps.
export PWB_WAN_OVERRIDE="$ROOT/wan-override"
# This scenario specifically validates a temporary manual capacity when no
# WAN interface/Direct Proof is available; later tests enable the WAN mock.
export MOCK_NO_WAN=1
printf 'down_mbps=50\nup_mbps=\nexpiry=%s\n' $(( $(date +%s) + 300 )) > "$PWB_WAN_OVERRIDE"
PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140005 --mode full --nodes node1,node2 \
    --parallel 2 --parallel-mode manual --max-total-streams 4 --streams 1 --dl 20 --up 0 --wan-aware 1 --wan-known 50 --wan-headroom 20 --samples 3 --sites g \
    > "$ROOT/wan.out" 2>&1 || { cat "$ROOT/wan.out" >&2; fail "WAN-controlled run"; }
admission_waits=$(sed -n 's/^wan_admission_waits=//p' "$ROOT/etc/pwbench/results/20261125_140005.meta")
[ "${admission_waits:-0}" -gt 0 ] || fail "WAN admission controller did not defer a competing node"
assert_eq "$(sed -n 's/^wan_pause_events=//p' "$ROOT/etc/pwbench/results/20261125_140005.meta")" 0
assert_eq "$(sed -n 's/^wan_known_mbps=//p' "$ROOT/etc/pwbench/results/20261125_140005.meta")" 0
assert_eq "$(sed -n 's/^wan_estimate_mbps=//p' "$ROOT/etc/pwbench/results/20261125_140005.meta")" 50.00
assert_eq "$(sed -n 's/^wan_source=//p' "$ROOT/etc/pwbench/results/20261125_140005.meta")" user-temp
assert_eq "$(sed -n 's/^wan_down_cap_mbps=//p' "$ROOT/etc/pwbench/results/20261125_140005.meta")" 40.00
assert_absent "$PWB_WAN_OVERRIDE"
unset PWB_WAN_OVERRIDE MOCK_NO_WAN
wan_peak=$(sed -n 's/^wan_peak_mbps=//p' "$ROOT/etc/pwbench/results/20261125_140005.meta")
awk -v v="${wan_peak:-0}" 'BEGIN {exit !(v>0)}' || fail "WAN peak sample was not retained"
assert_eq "$(sed -n 's/^wan_limited_nodes=//p' "$ROOT/etc/pwbench/results/20261125_140005.meta")" 0
pass "WAN admission gate defers new nodes without pausing active transfers"
M25="$ROOT/etc/pwbench/results/20261125_140005"
assert_eq "$(sed -n 's/^transfer_timeout_sec=//p' "$M25.meta")" 30
awk -v v="$(sed -n 's/^data_total_bytes=//p' "$M25.meta")" 'BEGIN {exit !(v+0>0)}' || fail "run meta does not record the transferred data volume"
assert_eq "$(head -n 1 "$M25.full.tsv" | cut -f35)" s_gm
assert_eq "$(awk -F '\t' '{if (NF != 35) bad++} END {print bad+0}' "$M25.full.tsv")" 0
pass "run results carry the 35th s_gm column, the transferred data volume and the transfer timeout"

export MOCK_NODE_COUNT=3 MOCK_APP_LOG="$ROOT/app-upload-only.log" MOCK_CURL_LOG="$ROOT/upload-only-curl.log" MOCK_SLOW_CURL=1 MOCK_SLOW_SECONDS=0.1 MOCK_SLOW_PROBE_SECONDS=0.1 MOCK_SLOW_TRANSFER_SECONDS=1.2
: > "$MOCK_APP_LOG"; : > "$MOCK_CURL_LOG"
PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140016 --mode full --nodes node1,node2,node3 \
    --parallel 2 --parallel-mode manual --max-total-streams 4 --streams 1 --dl 20000000 --up 0 --wan-aware 1 \
    --wan-known 50 --wan-headroom 20 --wan-direction upload --wan-down-limit 1 --wan-up-limit 0 --samples 3 --sites g \
    > "$ROOT/upload-only.out" 2>&1 || { cat "$ROOT/upload-only.out" >&2; fail "upload-only admission run"; }
assert_eq "$(sed -n 's/^wan_direction=//p' "$ROOT/etc/pwbench/results/20261125_140016.meta")" upload
assert_eq "$(sed -n 's/^wan_known_mbps=//p' "$ROOT/etc/pwbench/results/20261125_140016.meta")" 0
upload_peak=$(sed -n 's/^wan_peak_mbps=//p' "$ROOT/etc/pwbench/results/20261125_140016.meta")
awk -v v="${upload_peak:-0}" 'BEGIN {exit !(v>100)}' || fail "upload-only mode incorrectly limited download traffic (peak=$upload_peak)"
assert_eq "$(sed -n 's/^wan_admission_waits=//p' "$ROOT/etc/pwbench/results/20261125_140016.meta")" 0
pass "WAN direction selector applies upload-only admission thresholds without serializing download-only stages"
unset MOCK_SLOW_PROBE_SECONDS MOCK_SLOW_TRANSFER_SECONDS

rm -f "$ROOT/etc/pwbench/results/20261125_140005.meta"
export MOCK_NODE_COUNT=1 MOCK_APP_LOG="$ROOT/app-light.log" MOCK_CURL_LOG="$ROOT/light-curl.log" MOCK_SLOW_CURL=0
: > "$MOCK_CURL_LOG"
PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140006 --mode full --nodes node1 \
    --parallel 1 --parallel-mode manual --streams 1 --dl 2 --up 0 --wan-aware 1 --baseline 1 --wan-known 0 --samples 3 --sites g \
    > "$ROOT/light.out" 2>&1 || { cat "$ROOT/light.out" >&2; fail "light WAN probe run"; }
if ! grep -q -- '--interface eth0' "$MOCK_CURL_LOG"; then fail "baseline did not bind to the WAN device"; fi
assert_eq "$(sed -n 's/^wan_device=//p' "$ROOT/etc/pwbench/results/20261125_140006.meta")" eth0
case "$(sed -n 's/^wan_base_state=//p' "$ROOT/etc/pwbench/results/20261125_140006.meta")" in measured|failed) ;; *) fail "baseline state missing from metadata" ;; esac
if grep -- '--interface eth0' "$MOCK_CURL_LOG" | grep -q 'socks5h'; then fail "WAN baseline used a node SOCKS proxy"; fi
pass "WAN baseline binds to the WAN interface and never uses a SOCKS node"

# 2.4.1: the baseline is opt-in. Without the switch no WAN transfer is made and the run says so.
: > "$MOCK_CURL_LOG"
PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140060 --mode full --nodes node1 \
    --parallel 1 --parallel-mode manual --streams 1 --dl 2 --up 0 --wan-aware 0 --wan-known 0 --samples 3 --sites g \
    > "$ROOT/nobase.out" 2>&1 || { cat "$ROOT/nobase.out" >&2; fail "run without baseline"; }
assert_eq "$(sed -n 's/^wan_base_state=//p' "$ROOT/etc/pwbench/results/20261125_140060.meta")" not_run
if grep -q -- '--interface eth0' "$MOCK_CURL_LOG"; then fail "baseline traffic was generated although the baseline switch is off"; fi
pass "baseline is off by default: no WAN transfer and the run records not_run"

for n in 999990 999991 999992 999993 999994; do
    printf 'wan_estimate_mbps=8.09\nwan_confidence=medium\nwan_source=prior\n' > "$ROOT/etc/pwbench/results/20261125_${n}.meta"
done
PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140010 --mode full --nodes node1 \
    --parallel 1 --parallel-mode manual --streams 1 --dl 1 --up 0 --wan-aware 1 --wan-known 0 --wan-target 225 --wan-headroom 20 --samples 3 --sites g \
    > "$ROOT/light-prior.out" 2>&1 || { cat "$ROOT/light-prior.out" >&2; fail "WAN history run"; }
assert_eq "$(sed -n 's/^wan_estimate_mbps=//p' "$ROOT/etc/pwbench/results/20261125_140010.meta" | grep -c '^8.09$')" 0
assert_eq "$(sed -n 's/^wan_estimate_mbps=//p' "$ROOT/etc/pwbench/results/20261125_140010.meta" | grep -c '^225')" 0
assert_eq "$(sed -n 's/^wan_cap_mbps=//p' "$ROOT/etc/pwbench/results/20261125_140010.meta" | grep -c '^180')" 0
for n in 999990 999991 999992 999993 999994; do rm -f "$ROOT/etc/pwbench/results/20261125_${n}.meta"; done
pass "previous WAN estimates and the wan_target_mbps hint never become a capacity"

# No synthetic floor and no estimate feedback in the engine.
if grep -Fq 'if(v<10)v=10' "$PKG/etc/pwbench/engine.sh" "$PKG/etc/pwbench/wan.sh"; then fail "artificial 10 Mbps capacity floor remains"; fi
if grep -Fq 'prior_wan_estimate' "$PKG/etc/pwbench/engine.sh"; then fail "capacity history feedback remains"; fi
pass "WAN capacity has no artificial floor"

export MOCK_NODE_COUNT=1 MOCK_APP_LOG="$ROOT/app-no-wan.log" MOCK_CURL_LOG="$ROOT/no-wan-curl.log" MOCK_NO_WAN=1 MOCK_SLOW_CURL=0
: > "$MOCK_CURL_LOG"
PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140015 --mode full --nodes node1 \
    --parallel 1 --parallel-mode manual --streams 1 --dl 1 --up 0 --wan-aware 0 --baseline 1 --wan-known 0 --samples 3 --sites g \
    > "$ROOT/no-wan.out" 2>&1 || { cat "$ROOT/no-wan.out" >&2; fail "WAN interface unavailable run"; }
assert_eq "$(sed -n 's/^wan_probe_ok=//p' "$ROOT/etc/pwbench/results/20261125_140015.meta")" 0
assert_eq "$(sed -n 's/^wan_observer=//p' "$ROOT/etc/pwbench/results/20261125_140015.meta")" unsupported
if grep -q -- '--interface' "$MOCK_CURL_LOG"; then fail "WAN probe attempted without a verified WAN interface"; fi
unset MOCK_NO_WAN
pass "missing WAN interface never falls back to measuring a proxy node"

grep -Fq 'result_schema = { 1, 2, true }' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "legacy schema allowlist missing"
grep -Fq 'if meta.result_schema == "1" then' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "schema-1 metadata migration missing"
pass "controller retains legacy schema-1 import migration"

export MOCK_APP_FAIL=1
PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140007 --mode full --nodes node1 \
    --parallel 1 --parallel-mode manual --streams 1 --dl 1 --up 0 --wan-aware 0 --samples 3 --sites g > "$ROOT/startfail.out" 2>&1 || { cat "$ROOT/startfail.out" >&2; fail "start-failure result run"; }
export MOCK_APP_FAIL=0
assert_eq "$(sed -n 's/^tested=//p' "$ROOT/etc/pwbench/results/20261125_140007.meta")" 1
assert_eq "$(sed -n 's/^ok=//p' "$ROOT/etc/pwbench/results/20261125_140007.meta")" 0
assert_eq "$(sed -n 's/^dead=//p' "$ROOT/etc/pwbench/results/20261125_140007.meta")" 1
pass "final counters classify a full-stage start failure exactly once"

export MOCK_STICKY_PORT=1
if PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140008 --mode quick --samples 3 > "$ROOT/sticky.out" 2>&1; then
    fail "cleanup failure returned success"
fi
export MOCK_STICKY_PORT=0
assert_absent "$ROOT/etc/pwbench/results/20261125_140008.meta"
assert_absent "$ROOT/etc/pwbench/results/20261125_140008.quick.tsv"
assert_eq "$(sed -n 's/^status=//p' "$ROOT/run/state")" error
pass "proxy cleanup failure is fatal and publishes no result"

mv "$ROOT/etc/pwbench/worker.sh" "$ROOT/worker.real"
printf '#!/bin/sh\nexit 17\n' > "$ROOT/etc/pwbench/worker.sh"; chmod 755 "$ROOT/etc/pwbench/worker.sh"
if PWB_TEST_PATH="$BIN:/usr/bin:/bin" run_engine --run 20261125_140009 --mode quick --samples 3 > "$ROOT/worker-exit.out" 2>&1; then
    fail "worker exit without a terminal row returned success"
fi
mv "$ROOT/worker.real" "$ROOT/etc/pwbench/worker.sh"
assert_eq "$(sed -n 's/^status=//p' "$ROOT/run/state")" error
assert_absent "$ROOT/etc/pwbench/results/20261125_140009.meta"
grep -Fq 'worker exited without a terminal row' "$ROOT/worker-exit.out" || fail "worker exit was not reported"
pass "exited worker is reaped without hanging and cannot publish a result"

# Exercise cancellation while curl is actively transferring. The mock curl
# execs sleep so its PID is the actual long-running process, just like curl's
# single-process behavior on the router.
CANCEL_BIN="$ROOT/cancel-bin"; CANCEL_SLOT="$ROOT/cancel-slot"; CANCEL_FILE="$ROOT/cancel.flag"
mkdir -p "$CANCEL_BIN" "$CANCEL_SLOT"
cat > "$CANCEL_BIN/curl" <<'EOF'
#!/bin/sh
case "$*" in
    *generate_204*) printf '204 0.010 0.005'; exit 0 ;;
    *__down*|*__up*) exec /bin/sleep 30 ;;
    *) exit 0 ;;
esac
EOF
chmod 755 "$CANCEL_BIN/curl"
printf '1\n' > "$CANCEL_SLOT/requested_streams"
rm -f "$CANCEL_FILE"
PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" PWB_TMP="$ROOT/passwall" \
PWB_APPSH="$APP" PWB_CANCEL="$CANCEL_FILE" PWB_SAMPLES=1 PWB_RUN_ID=canceltest \
PWB_PATH="$CANCEL_BIN:$BIN:/usr/bin:/bin" MOCK_NODE=1 MOCK_XRAY="$BIN/xray" \
    sh "$ROOT/etc/pwbench/worker.sh" "$CANCEL_SLOT" node1 full 49123 1 8000000 0 > "$ROOT/cancel-worker.out" 2>&1 &
CANCEL_WORKER=$!
waited=0
while [ "$waited" -lt 20 ] && [ ! -s "$CANCEL_SLOT/transfer.down.1/curl.pid" ]; do
    kill -0 "$CANCEL_WORKER" 2>/dev/null || break
    sleep 1; waited=$((waited + 1))
done
if [ ! -s "$CANCEL_SLOT/transfer.down.1/curl.pid" ]; then
    kill -TERM "$CANCEL_WORKER" 2>/dev/null || true
    wait "$CANCEL_WORKER" 2>/dev/null || true
    cat "$ROOT/cancel-worker.out" >&2
    fail "curl transfer did not enter cancellable state"
fi
CANCEL_CURL=$(cat "$CANCEL_SLOT/transfer.down.1/curl.pid")
touch "$CANCEL_FILE"
kill -TERM "$CANCEL_WORKER" 2>/dev/null || true
wait "$CANCEL_WORKER" 2>/dev/null || true
sleep 1
if alive "$CANCEL_CURL"; then fail "curl child survived worker cancellation (pid $CANCEL_CURL)"; fi
assert_absent "$CANCEL_SLOT/transfer.down.1/curl.pid"
pass "worker cancellation terminates the active curl child and clears its PID record"

# ---------- a single hung node must never keep a run waiting ----------
grep -Fq 'timeout "$PROXY_START_TIMEOUT" "$APPSH" run_socks' "$PKG/etc/pwbench/worker.sh" || fail "app.sh run_socks is not bounded by a timeout"
grep -Fq 'kill_tree "$tpid"' "$PKG/etc/pwbench/engine.sh" || fail "engine has no per-node deadline kill"

HANG_BIN="$ROOT/hang-bin"; mkdir -p "$HANG_BIN"
cat > "$HANG_BIN/curl" <<'HANGEOF'
#!/bin/sh
case "$*" in
    *generate_204*) printf '204 0.010 0.005'; exit 0 ;;
    *__down*|*__up*) exec /bin/sleep 31 ;;
    *) exit 0 ;;
esac
HANGEOF
chmod 755 "$HANG_BIN/curl"
printf '#!/bin/sh\nexec /bin/sleep 32\n' > "$ROOT/hang-app.sh"; chmod 755 "$ROOT/hang-app.sh"

# A: an app.sh run_socks that never returns (DNS/lock hang) is cut off and becomes a normal START_FAIL
HSLOT="$ROOT/hang-slot-a"; mkdir -p "$HSLOT"; printf '1\n' > "$HSLOT/requested_streams"; date +%s > "$HSLOT/started_at"
T0=$(date +%s)
PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" PWB_TMP="$ROOT/passwall" PWB_APPSH="$ROOT/hang-app.sh" \
PWB_CANCEL="$ROOT/hang-a.cancel" PWB_SAMPLES=1 PWB_RUN_ID=hanga PWB_PROXY_START_TIMEOUT=2 \
PWB_PATH="$HANG_BIN:$BIN:/usr/bin:/bin" MOCK_NODE=1 MOCK_XRAY="$BIN/xray" \
    timeout 40 sh "$ROOT/etc/pwbench/worker.sh" "$HSLOT" node1 probe 49131 1 0 0 > "$ROOT/hang-a.out" 2>&1 || { cat "$ROOT/hang-a.out" >&2; fail "worker with a hung app.sh did not finish"; }
[ $(( $(date +%s) - T0 )) -lt 30 ] || fail "hung app.sh was not cut off quickly"
assert_eq "$(cut -f6 "$HSLOT/row.tsv")" START_FAIL
[ -f "$HSLOT/done" ] || fail "worker with a hung app.sh left no done marker"
pass "a hanging app.sh run_socks is cut off by the proxy start timeout and recorded as START_FAIL"

# B: a transfer that never completes is stopped after TRANSFER_MAX_SEC and marked invalid
HSLOT="$ROOT/hang-slot-b"; mkdir -p "$HSLOT"; printf '1\n' > "$HSLOT/requested_streams"; date +%s > "$HSLOT/started_at"
T0=$(date +%s)
PWB_BASE="$ROOT/etc/pwbench" PWB_RUN="$ROOT/run" PWB_TMP="$ROOT/passwall" PWB_APPSH="$APP" \
PWB_CANCEL="$ROOT/hang-b.cancel" PWB_SAMPLES=1 PWB_RUN_ID=hangb PWB_TRANSFER_MAX_SEC=4 PWB_SITES=g \
PWB_PATH="$HANG_BIN:$BIN:/usr/bin:/bin" MOCK_NODE=1 MOCK_XRAY="$BIN/xray" \
    timeout 60 sh "$ROOT/etc/pwbench/worker.sh" "$HSLOT" node1 full 49132 1 8000000 0 > "$ROOT/hang-b.out" 2>&1 || { cat "$ROOT/hang-b.out" >&2; fail "worker with a stuck transfer did not finish"; }
[ $(( $(date +%s) - T0 )) -lt 45 ] || fail "stuck transfer was not stopped by TRANSFER_MAX_SEC"
case "$(cut -f34 "$HSLOT/row.tsv")" in *speed*) ;; *) fail "stuck transfer was not flagged as invalid speed ($(cut -f34 "$HSLOT/row.tsv"))" ;; esac
[ -f "$HSLOT/done" ] || fail "worker with a stuck transfer left no done marker"
if pgrep -f "/bin/sleep 31" >/dev/null 2>&1; then fail "stuck transfer child survived"; fi
pass "a stuck transfer is stopped after the transfer limit and flagged instead of hanging the worker"

# C: engine-level deadline - the worker is killed from outside (a worker TERM would cancel the whole run),
#    its proxy removed, a terminal row written, and the run still finishes normally
export MOCK_NODE_COUNT=1 MOCK_APP_LOG="$ROOT/app-deadline.log" MOCK_SLOW_CURL=0
: > "$MOCK_APP_LOG"
T0=$(date +%s)
PWB_NODE_DEADLINE_FULL=8 PWB_TRANSFER_MAX_SEC=500 PWB_TEST_PATH="$HANG_BIN:$BIN:/usr/bin:/bin" \
    run_engine --run 20261125_140050 --mode full --nodes node1 --streams 1 --dl 8 --up 0 --wan-aware 0 --samples 1 --sites g \
    > "$ROOT/deadline.out" 2>&1 || { cat "$ROOT/deadline.out" >&2; fail "run with a hung node did not complete"; }
[ $(( $(date +%s) - T0 )) -lt 120 ] || fail "engine deadline did not release the hung node in time"
DM="$ROOT/etc/pwbench/results/20261125_140050.meta"
assert_eq "$(sed -n 's/^node_timeouts=//p' "$DM")" 1
FULLROW=$(awk -F '\t' 'NR==2' "$ROOT/etc/pwbench/results/20261125_140050.full.tsv")
assert_eq "$(printf '%s\n' "$FULLROW" | cut -f1)" node1
assert_eq "$(printf '%s\n' "$FULLROW" | cut -f6)" UNSTABLE
assert_eq "$(printf '%s\n' "$FULLROW" | cut -f34)" node,speed
if pgrep -f "/bin/sleep 31" >/dev/null 2>&1; then fail "hung transfer survived the engine deadline"; fi
pass "engine kills a worker that exceeds its node deadline, writes a terminal row and the run still completes"

# stat is missing from the default OpenWrt busybox: the ls/date fallbacks must agree with stat
REAL_STAT=$(PATH=/usr/bin:/bin:/usr/local/bin command -v stat 2>/dev/null || true)
if [ -n "$REAL_STAT" ]; then
    HELPERS=$(sed -n '/^# --- pwbench file helpers (stat-free) ---$/,/^# --- end pwbench file helpers ---$/p' "$PKG/install.sh")
    [ -n "$HELPERS" ] || fail "helper block not found in install.sh"
    NOSTAT="$ROOT/nostat"; HT="$ROOT/helpers"
    mkdir -p "$NOSTAT" "$HT"
    printf '#!/bin/sh\nexit 127\n' > "$NOSTAT/stat"; chmod 755 "$NOSTAT/stat"
    : > "$HT/a"; chmod 644 "$HT/a"; : > "$HT/b"; chmod 755 "$HT/b"; : > "$HT/c"; chmod 600 "$HT/c"
    : > "$HT/d"; chmod 4755 "$HT/d"; : > "$HT/f"; chmod 2755 "$HT/f"; : > "$HT/g"; chmod 000 "$HT/g"
    mkdir "$HT/e"; chmod 1777 "$HT/e"
    ENGINE_FILE_MODE=$(awk '/^file_mode\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$PKG/etc/pwbench/engine.sh")
    for f in a b c d e f g; do
        assert_eq "$(PATH="$NOSTAT:$PATH" sh -c "$HELPERS
file_mode \"\$1\"" sh "$HT/$f")" "$("$REAL_STAT" -c '%a' "$HT/$f")"
        assert_eq "$(PATH="$NOSTAT:$PATH" sh -c "$ENGINE_FILE_MODE
file_mode \"\$1\"" sh "$HT/$f")" "$("$REAL_STAT" -c '%a' "$HT/$f")"
        assert_eq "$(PATH="$NOSTAT:$PATH" sh -c "$HELPERS
file_uid \"\$1\"" sh "$HT/$f")" "$("$REAL_STAT" -c '%u' "$HT/$f")"
    done
    GOT=$(PATH="$NOSTAT:$PATH" sh -c "$HELPERS
file_mtime \"\$1\"" sh "$HT/a")
    case "$GOT" in ''|*[!0-9]*) fail "file_mtime fallback returned '$GOT'" ;; esac
    assert_eq "$GOT" "$("$REAL_STAT" -c '%Y' "$HT/a")"
    pass "stat-free helpers match stat for modes, owners and mtime (incl. setuid/setgid/sticky)"
else
    echo "skip - stat-free helper comparison (stat not available on this host)"
fi

run_uninstall || { cat "$ROOT/uninstall.out" >&2; fail "uninstall"; }
assert_absent "$ROOT/etc/pwbench"
assert_absent "$ROOT/usr/view"
assert_file "$ROOT/cache/keep.txt"
assert_file "$ROOT/etc/crontabs/root"
assert_file "$ROOT/etc/sysupgrade.conf"
grep -Fqx '# keep this cron entry' "$ROOT/etc/crontabs/root" || fail "uninstall removed unrelated cron"
pass "uninstall removes managed files and preserves unrelated data"

# Lua locals are only visible AFTER their declaration. A helper that is called by an earlier function
# silently becomes a nil global: the file still compiles, but every request that reaches it fails at
# runtime. Compare the globals the bytecode reads with the names declared "local function".
if [ -n "${LUAC:-}" ] && command -v "$LUAC" >/dev/null 2>&1; then
    CTRL="$PKG/usr/lib/lua/luci/controller/pwbench.lua"
    "$LUAC" -l -o /dev/null "$CTRL" |
        sed -n 's/.*\(GETGLOBAL\|SETGLOBAL\)[^;]*; \([A-Za-z_][A-Za-z0-9_]*\)[[:space:]]*$/\2/p; s/.*\(GETTABUP\|SETTABUP\).*_ENV "\([A-Za-z_][A-Za-z0-9_]*\)"[[:space:]]*$/\2/p' |
        sort -u > "$ROOT/lua_globals.txt"
    sed -n 's/^[[:space:]]*local function \([A-Za-z_][A-Za-z0-9_]*\).*/\1/p' "$CTRL" | sort -u > "$ROOT/lua_locals.txt"
    [ -s "$ROOT/lua_locals.txt" ] || fail "no local functions found (check script)"
    BAD=$(comm -12 "$ROOT/lua_globals.txt" "$ROOT/lua_locals.txt" | tr '\n' ' ')
    [ -z "$BAD" ] || fail "controller uses local function(s) before their declaration (nil globals at runtime): $BAD"
    pass "controller has no local function used before its declaration"
else
    echo "skip - Lua use-before-declaration check (set LUAC to luac5.1)"
fi

# LuCI history directory checks must work on BusyBox systems without GNU stat -c.
grep -Fq 'ls -ldn ' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "secure_directory lacks BusyBox ls permission fallback"
grep -Fq 'permissions == 448' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "strict runtime directory mode check missing"
grep -Fq 'permissions_text:sub(6, 6) ~= "w"' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "result directory write-permission check missing"
pass "LuCI secure_directory supports BusyBox stat-free permission checks"

# A transfer must expose the curl child PID and forward TERM from its stream shell.
grep -Fq 'curl.pid.tmp' "$PKG/etc/pwbench/worker.sh" || fail "curl child PID is not registered"
grep -Fq 'kill -TERM "$curl_pid"' "$PKG/etc/pwbench/worker.sh" || fail "stream TERM does not reach curl"
grep -Fq 'for pf in "$SLOT"/transfer.*/curl.pid' "$PKG/etc/pwbench/worker.sh" || fail "worker cancellation does not sweep curl PID files"
pass "transfer cancellation tracks curl children and forwards termination"

VIEW="$PKG/usr/lib/lua/luci/view/pwbench/main.htm"
grep -Fq 'id="pw-cpu-sparkline"' "$VIEW" || fail "live CPU sparkline is missing"
grep -Fq 'App.cpuHistory.length > 30' "$VIEW" || fail "CPU sparkline history is not bounded"
grep -Fq 'setAttribute("points",cpuPoints)' "$VIEW" || fail "CPU sparkline is not refreshed from live samples"
pass "live CPU sparkline is bounded and updated from sampled CPU usage"

# Validity-aware ranking must be consistent across history, result ordering, and trend.
CTRL="$PKG/usr/lib/lua/luci/controller/pwbench.lua"
grep -Fq 'row.status == "OK" and node_speed_valid(row)' "$CTRL" || fail "history Best includes speed-invalid Full rows"
grep -Fq 'if av ~= bv then return av end' "$CTRL" || fail "controller result ordering does not prioritize valid speed rows"
grep -Fq 'n.down > 0 and node_speed_valid(n)' "$CTRL" || fail "trend includes speed-invalid Full rows"
grep -Fq 'displayNodes().filter(isFullRankable)' "$VIEW" || fail "dashboard Full ranking does not use validity filter"
grep -Fq 'a.stage === "full" && !hasSpeedIssue(a) && !hasSpeedIssue(b)' "$VIEW" || fail "Full comparison does not reject speed-invalid rows"
grep -Fq 'var fullRankable = isFullRankable(n);' "$VIEW" || fail "detail view does not use validity-aware Full rank"
if [ -n "${NODE:-}" ] && command -v "$NODE" >/dev/null 2>&1; then
    awk '/^  function hasSpeedIssue\(n\)\{/{p=1} /^  function collapseStages\(source\)\{/{p=0} p{print}' "$VIEW" > "$ROOT/validity_helpers.js"
    cat >> "$ROOT/validity_helpers.js" <<'EOF'
function check(label, actual, expected) {
    if (actual !== expected) throw new Error(label + ": expected " + expected + ", got " + actual);
}
check("legacy missing flags", hasSpeedIssue({}), false);
check("empty flags", hasSpeedIssue({validity_flags:""}), false);
check("dash flags", hasSpeedIssue({validity_flags:"-"}), false);
check("exact speed flag", hasSpeedIssue({validity_flags:"node,speed"}), true);
check("speed token boundary", hasSpeedIssue({validity_flags:"speedtest,wan"}), false);
check("Full valid rank", isFullRankable({stage:"full",status:"OK",validity_flags:"",down:10}), true);
check("Full invalid rank", isFullRankable({stage:"full",status:"OK",validity_flags:"speed",down:10}), false);
check("non-OK rank", isFullRankable({stage:"full",status:"DEAD",validity_flags:"",down:10}), false);
check("speed positive", isSpeedRankable({status:"OK",validity_flags:"",down:1}), true);
check("speed zero", isSpeedRankable({status:"OK",validity_flags:"",down:0}), false);
check("speed flagged", isSpeedRankable({status:"OK",validity_flags:"speed",down:10}), false);
EOF
    "$NODE" "$ROOT/validity_helpers.js" || fail "validity ranking helper behavior failed"
    pass "validity helper handles legacy, exact flags, Full ranking and positive speed cases"
else
    echo "skip - validity helper behavior tests (node not available)"
fi

# The strict import validator rejects meta keys it does not know ("metadata contains an unsupported key"),
# so every key the engine writes into a run's meta must also be listed in the controller (otherwise
# exporting a run from one router and importing it on the other silently fails).
ENGINE_KEYS="$ROOT/engine_meta_keys.txt"; CTRL_KEYS="$ROOT/ctrl_meta_keys.txt"
awk '/^[[:space:]]*\{[[:space:]]*$/ { start = NR } { line[NR] = $0 } /\} > "\$META/ { stop = NR } END { for (i = start; i <= stop; i++) print line[i] }' \
    "$PKG/etc/pwbench/engine.sh" | grep -o 'echo "[a-z0-9_]*=' | sed 's/^echo "//; s/=$//' | sort -u > "$ENGINE_KEYS"
sed -n '/^local META_ORDER = {/,/^}/p' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" | grep -o '"[a-z0-9_]*"' | tr -d '"' | sort -u > "$CTRL_KEYS"
[ -s "$ENGINE_KEYS" ] && [ -s "$CTRL_KEYS" ] || fail "could not extract meta key lists"
MISSING_KEYS=$(comm -23 "$ENGINE_KEYS" "$CTRL_KEYS" | tr '\n' ' ')
[ -z "$MISSING_KEYS" ] || fail "engine writes meta keys the controller rejects on import: $MISSING_KEYS"
pass "every meta key written by the engine is accepted by the controller's strict import"


# ---------------------------------------------------------------- subscription update helper
SUBROOT="$ROOT/subtest"; SUBBIN="$SUBROOT/bin"; SUBRUN="$SUBROOT/run"; SUBBASE="$SUBROOT/base"
mkdir -p "$SUBBIN" "$SUBBASE" "$SUBROOT/lock"; mkdir -m 700 "$SUBRUN"
export MOCK_SUB_UCI="$SUBROOT/uci.data" MOCK_SUB_ARGS="$SUBROOT/lua.args" MOCK_SUB_CHILD="$SUBROOT/child.pid"
cat > "$SUBBIN/uci" <<'EOF'
#!/bin/sh
[ "$1" = -q ] && shift
case "$1" in
    show) cat "$MOCK_SUB_UCI" ;;
    get)
        v=$(grep "^$2=" "$MOCK_SUB_UCI" | head -n 1) || exit 1
        [ -n "$v" ] || exit 1
        printf '%s\n' "$v" | sed "s/^[^=]*=//; s/^'//; s/'\$//" ;;
    *) exit 1 ;;
esac
EOF
cat > "$SUBBIN/lua" <<'EOF'
#!/bin/sh
echo "$@" > "$MOCK_SUB_ARGS"
echo "Start subscribing..."
echo "fetching http://user:secret@example.invalid/sub?token=abc"
sleep 6 &
echo "$!" > "$MOCK_SUB_CHILD"
if [ "${MOCK_RESTART:-0}" = 1 ]; then
    ( sh -c 'sleep 5' "init.d/passwall2 restart" ) &
    echo "$!" > "$MOCK_SUB_RESTART_CHILD"
fi
[ -z "${MOCK_LUA_SLEEP:-}" ] || sleep "$MOCK_LUA_SLEEP"
if [ "${MOCK_LUA_RC:-0}" = 0 ]; then
    printf "passwall2.nodeX1=nodes\npasswall2.nodeX2=nodes\n" >> "$MOCK_SUB_UCI"
fi
exit "${MOCK_LUA_RC:-0}"
EOF
chmod 755 "$SUBBIN/uci" "$SUBBIN/lua"
printf '%s\n' \
    "passwall2.cfgA=subscribe_list" "passwall2.cfgA.remark='Alpha'" "passwall2.cfgA.url='https://example.invalid/a'" \
    "passwall2.cfgB=subscribe_list" "passwall2.cfgB.remark='NoUrl'" \
    "passwall2.cfgC=subscribe_list" "passwall2.cfgC.remark='Gamma'" "passwall2.cfgC.url='https://example.invalid/c'" \
    "passwall2.n1=nodes" > "$MOCK_SUB_UCI"
: > "$SUBROOT/fake-subscribe.lua"
run_subupdate() {
    PWB_BASE="$SUBBASE" PWB_RUN="$SUBRUN" PWB_LIFECYCLE_LOCK="$SUBROOT/lock/pwbench.lock" \
    PWB_SUBSCRIBE_LUA="$SUBROOT/fake-subscribe.lua" PWB_LUA="$SUBBIN/lua" \
    PWB_PASSWALL_LOG="$SUBROOT/none.log" PWB_UCI_FILE="${MOCK_SUB_CONFIG:-$SUBROOT/passwall2.cfg}" \
    PWB_SETTLE_TIMEOUT="${PWB_SETTLE_TIMEOUT:-0}" PWB_PATH="$SUBBIN:$BIN:/usr/bin:/bin" \
        sh "$PKG/etc/pwbench/subupdate.sh" "$@" > "$SUBROOT/out.txt" 2>&1
}
sub_state() { sed -n "s/^$1=//p" "$SUBRUN/subupdate.state"; }
printf 'config global\n' > "$SUBROOT/passwall2.cfg"

run_subupdate cfgA upd_one || fail "single subscription update failed: $(cat "$SUBROOT/out.txt")"
assert_eq "$(cat "$MOCK_SUB_ARGS")" "$SUBROOT/fake-subscribe.lua start cfgA manual"
assert_eq "$(sub_state status)" done
assert_eq "$(sub_state nodes_before)" 1
assert_eq "$(sub_state nodes_after)" 3
assert_eq "$(sub_state id)" upd_one
grep -q "Start subscribing" "$SUBRUN/subupdate.log" || fail "update log missing PassWall2 output"
assert_eq "$(cut -f3,4 "$SUBBASE/subupdate-history.log" | tail -n 1)" "$(printf 'done\tcfgA')"
ls "$SUBBASE/backup/subupdate/" | grep -q '^passwall2\.' || fail "no config safety copy was made"
BACKUP_FILE=$(ls -1 "$SUBBASE/backup/subupdate/"passwall2.* | head -n 1)
[ "$(stat -c '%a' "$BACKUP_FILE")" = 600 ] || fail "PassWall2 safety copy is not mode 600"
cmp -s "$SUBROOT/passwall2.cfg" "$BACKUP_FILE" || fail "PassWall2 safety copy differs from the source config"
pass "subscription update runs PassWall2's updater and verifies its private, exact config backup"

# The updater's background child (PassWall2 daemons) must not inherit the lifecycle lock fd.
CHILD_PID=$(cat "$MOCK_SUB_CHILD")
[ -d "/proc/$CHILD_PID" ] || fail "test child process is not running"
if ls -l "/proc/$CHILD_PID/fd" 2>/dev/null | grep -q 'pwbench\.lock'; then
    fail "a child of the updater inherited the lifecycle lock"
fi
pass "children started by PassWall2's updater do not inherit the lifecycle lock"

run_subupdate all upd_all || fail "update all failed: $(cat "$SUBROOT/out.txt")"
assert_eq "$(cat "$MOCK_SUB_ARGS")" "$SUBROOT/fake-subscribe.lua start cfgA,cfgC manual"
pass "update-all targets only subscriptions that have a URL"

rm -f "$MOCK_SUB_ARGS"
if run_subupdate cfgZ upd_bad; then fail "unknown subscription id was accepted"; fi
[ ! -e "$MOCK_SUB_ARGS" ] || fail "updater ran for an unknown subscription"
assert_eq "$(sub_state status)" failed
if run_subupdate cfgB upd_nourl; then fail "subscription without URL was accepted"; fi
if run_subupdate 'cfgA;touch_x' upd_inj; then fail "shell metacharacters were accepted"; fi
[ ! -e "$MOCK_SUB_ARGS" ] || fail "updater ran for invalid input"
pass "unknown ids, URL-less subscriptions and shell metacharacters are rejected before anything runs"

( exec 8>>"$SUBROOT/lock/pwbench.lock"; flock -n 8 && sleep 4 ) &
HOLD_PID=$!
sleep 1
rm -f "$MOCK_SUB_ARGS"
rc=0; run_subupdate cfgA upd_busy || rc=$?
kill "$HOLD_PID" 2>/dev/null || true; wait "$HOLD_PID" 2>/dev/null || true
assert_eq "$rc" 75
assert_eq "$(sub_state id)" upd_nourl
assert_eq "$(sub_state status)" failed
[ ! -e "$MOCK_SUB_ARGS" ] || fail "updater ran while the lifecycle lock was held"
pass "busy subscription request does not overwrite the active/shared update state"

rm -f "$MOCK_SUB_ARGS"
rc=0; MOCK_SUB_CONFIG="$SUBROOT/missing-passwall2.cfg" run_subupdate cfgA upd_nobackup || rc=$?
[ "$rc" != 0 ] || fail "update proceeded without a readable PassWall2 config backup"
[ ! -e "$MOCK_SUB_ARGS" ] || fail "updater ran although the safety backup failed"
assert_eq "$(sub_state status)" failed
grep -q 'backup failed' "$SUBRUN/subupdate.state" || grep -q 'backup' "$SUBRUN/subupdate.state" || fail "backup failure reason was not recorded"
pass "subscription update fails closed when the mandatory PassWall2 backup cannot be created"

rc=0; MOCK_LUA_RC=1 run_subupdate cfgA upd_fail || rc=$?
[ "$rc" != 0 ] || fail "failing updater reported success"
assert_eq "$(sub_state status)" failed
assert_eq "$(sub_state rc)" 1
pass "updater failure is reported as failed with its exit code"

t0=$(date +%s)
rc=0; MOCK_LUA_RC=1 MOCK_RESTART=1 PWB_SETTLE_TIMEOUT=30 run_subupdate cfgA upd_fail_restart || rc=$?
elapsed=$(( $(date +%s) - t0 ))
[ "$rc" != 0 ] || fail "failed updater with an active restart reported success"
[ "$elapsed" -ge 3 ] || fail "helper released lifecycle lock before a restart after updater failure settled"
assert_eq "$(sub_state status)" failed
pass "helper waits for PassWall2 restart even when subscribe.lua exits with an error"

rc=0; MOCK_LUA_SLEEP=5 PWB_SUB_TIMEOUT=1 run_subupdate cfgA upd_slow || rc=$?
[ "$rc" != 0 ] || fail "timed-out updater reported success"
assert_eq "$(sub_state status)" timeout
pass "a hung updater is stopped after the timeout"

( sh -c 'sleep 5' "init.d/passwall2 restart" ) &
SETTLE_PID=$!
sleep 1
t0=$(date +%s)
PWB_SETTLE_TIMEOUT=30 run_subupdate cfgA upd_settle || fail "settle run failed"
elapsed=$(( $(date +%s) - t0 ))
wait "$SETTLE_PID" 2>/dev/null || true
[ "$elapsed" -ge 3 ] || fail "helper did not wait for the PassWall2 restart to settle (${elapsed}s)"
pass "helper waits for an in-progress PassWall2 restart before releasing the lock"

( sh -c 'sleep 5' "init.d/passwall2 restart" ) &
SETTLE_LONG_PID=$!
sleep 1
t0=$(date +%s)
PWB_SETTLE_TIMEOUT=1 run_subupdate cfgA upd_settle_long || fail "extended settle run failed"
elapsed=$(( $(date +%s) - t0 ))
wait "$SETTLE_LONG_PID" 2>/dev/null || true
[ "$elapsed" -ge 5 ] || fail "helper released lifecycle lock at the settle warning threshold (${elapsed}s)"
grep -q 'status=done' "$SUBRUN/subupdate.state" || fail "settled update did not finish successfully"
pass "settle threshold is a warning only; lifecycle lock remains held until restart exits"

grep -Fq 'subs", "sub_update"' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "controller does not register the subscription routes"
grep -Fq 'has_url' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "controller does not expose has_url"
if sed -n '/^function subs()/,/^function sub_update()/p' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" | grep -q '\.url'; then
    fail "subscription list route may expose subscription URLs"
fi
pass "controller registers the subscription routes and never reads subscription URLs into the response"


# ---------------------------------------------------------------- diagnostic report
DGROOT="$ROOT/diagtest"; mkdir -p "$DGROOT/base/results" "$DGROOT/run"
printf '2.3.2\n' > "$DGROOT/base/VERSION"
printf 'mode=normal\nnotify_token=SECRET99\n' > "$DGROOT/base/config"
printf 'notify_token=SECRET99\nnotify_url=https://hooks.example.com/x?k=1\nnotify_chat_id=\n' > "$DGROOT/base/notify.conf"
printf 'status=error\nrun=20261101_030000\nmessage=boom token=abc123 password=hunter2\n' > "$DGROOT/run/state"
printf '12345678\n' > "$DGROOT/run/engine.pid"
printf 'srv 8.8.8.8 gw 192.168.1.1 v6 2001:4860:4860::8888 id 123e4567-e89b-12d3-a456-426614174000 link vless://abc@host:443?x=1 password=hunter2\n' > "$DGROOT/pw.log"
run_diag() {
    PWB_BASE="$DGROOT/base" PWB_RUN="$DGROOT/run" PWB_PASSWALL_LOG="$DGROOT/pw.log" PWB_NETTEST=0 \
    PWB_LIFECYCLE_LOCK="$DGROOT/lock" PWB_CRON="$DGROOT/cron" PWB_PATH=/usr/bin:/bin \
        sh "$PKG/etc/pwbench/diag.sh" > "$DGROOT/out.txt" 2> "$DGROOT/err.txt"
}
( cd "$DGROOT" && find base run -type f | sort | while read -r f; do cksum < "$f"; done ) > "$DGROOT/before.sum"
run_diag || fail "diagnostic report failed: $(cat "$DGROOT/err.txt")"
grep -Fq '== SUMMARY ==' "$DGROOT/out.txt" || fail "report has no summary"
grep -Fq '== PWBENCH ==' "$DGROOT/out.txt" || fail "report has no pwbench section"
grep -Fq 'notify_token_is_set=yes' "$DGROOT/out.txt" || fail "report does not show whether the token is set"
for leak in SECRET99 hooks.example.com 123e4567 8.8.8.8 2001:4860:4860::8888 hunter2 'vless://' abc123; do
    if grep -Fq -- "$leak" "$DGROOT/out.txt"; then fail "diagnostic report leaks: $leak"; fi
done
grep -Fq '8.8.x.x' "$DGROOT/out.txt" || fail "public IPv4 was not masked"
grep -Fq '[ipv6]' "$DGROOT/out.txt" || fail "public IPv6 was not masked"
grep -Fq '192.168.1.1' "$DGROOT/out.txt" || fail "private IP should stay readable"
grep -Fq 'engine.pid exists but the process is not running' "$DGROOT/out.txt" || fail "stale engine.pid was not flagged"
( cd "$DGROOT" && find base run -type f | sort | while read -r f; do cksum < "$f"; done ) > "$DGROOT/after.sum"
cmp -s "$DGROOT/before.sum" "$DGROOT/after.sum" || fail "diagnostic report modified files"
pass "diagnostic report is complete, redacts secrets and public IPs, flags stale state and changes nothing"

# ---------------------------------------------------------------- controller routes (stubbed LuCI)
if [ -n "${LUA:-}" ] && command -v "$LUA" >/dev/null 2>&1; then
    mkdir -p "$ROOT/luatest"
    "$LUA" "$PKG/tests/lua-routes.lua" "$PKG/usr/lib/lua/luci/controller/pwbench.lua" \
        "$ROOT/luatest/base" "$ROOT/luatest/run" "$ROOT/luatest/proc" || fail "controller route tests failed"
    pass "settings_hint and history_search behave correctly against real controller code"
else
    echo "skip - controller route tests (set LUA to lua5.1)"
fi

grep -Fq '"diag", "settings_hint", "history_search"' "$PKG/usr/lib/lua/luci/controller/pwbench.lua" || fail "new routes are not registered"
for id in pw-summary pw-hist-q pw-hist-from pw-hist-to pw-hist-mode pw-hist-router pw-hist-clear pw-hist-matches pw-smart pw-smart-apply pw-diff-table pw-diag-download; do
    grep -Fq "id=\"$id\"" "$PKG/usr/lib/lua/luci/view/pwbench/main.htm" || fail "view is missing element $id"
done
pass "new routes are registered and the view contains every new control"

sh "$PKG/tests/wan-tests.sh" || fail "WAN library tests"
sh "$PKG/tests/site-tests.sh" || fail "site check tests"
sh "$PKG/tests/validity-tests.sh" || fail "validity tests"
sh "$PKG/tests/update-tests.sh" || fail "updater tests"
sh "$PKG/tests/wan-baseline-runner.sh" || fail "WAN Baseline runner tests"
printf 'All %s tests passed.\n' "$PASS"
