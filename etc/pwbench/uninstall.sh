#!/bin/sh
# pwbench uninstaller: stop the engine, remove managed files and preserve unrelated /tmp data.
umask 077

ROOT=${PWB_ROOT:-}
case "$ROOT" in
    '') ;;
    /*) while [ "$ROOT" != / ] && [ "${ROOT%/}" != "$ROOT" ]; do ROOT=${ROOT%/}; done ;;
    *) echo "ERROR: PWB_ROOT must be absolute" >&2; exit 1 ;;
esac
pwb_path() {
    _path=$1
    case "$_path" in
        /*)
            if [ -n "$ROOT" ] && [ "$ROOT" != / ]; then
                case "$_path" in "$ROOT"|"$ROOT"/*) ;; *) _path=$ROOT$_path ;; esac
            fi
            ;;
        *) _path=${ROOT%/}/$_path ;;
    esac
    printf '%s\n' "$_path"
}
BASE=$(pwb_path "${PWB_BASE:-/etc/pwbench}"); BASE=${BASE%/}
CTRL=$(pwb_path "${PWB_CTRL:-/usr/lib/lua/luci/controller}"); CTRL=${CTRL%/}
VIEW=$(pwb_path "${PWB_VIEW:-/usr/lib/lua/luci/view/pwbench}"); VIEW=${VIEW%/}
CRON=$(pwb_path "${PWB_CRON:-/etc/crontabs/root}")
SYSUPGRADE=$(pwb_path "${PWB_SYSUPGRADE:-/etc/sysupgrade.conf}")
INIT_CRON=$(pwb_path "${PWB_INIT_CRON:-/etc/init.d/cron}")
CACHE=$(pwb_path "${PWB_CACHE_DIR:-/tmp}"); CACHE=${CACHE%/}
RUN=$(pwb_path "${PWB_RUN:-/tmp/pwbench}"); RUN=${RUN%/}
OLD=$(pwb_path "${PWB_OLD:-/root/pwbench}"); OLD=${OLD%/}
LOCK=$(pwb_path "${PWB_LIFECYCLE_LOCK:-/var/lock/pwbench.lock}")
STOP_TIMEOUT=${PWB_STOP_TIMEOUT:-15}
STOP_POLL=${PWB_STOP_POLL:-1}
WORK_FILE=''

die() { echo "ERROR: $*" >&2; exit 1; }
path_present() { [ -e "$1" ] || [ -L "$1" ]; }
[ "$(id -u)" = 0 ] || die "Run as root"
[ "$BASE" != / ] && [ "$BASE" != "$ROOT" ] && [ "$RUN" != / ] && [ "$LOCK" != / ] || die "Refusing an empty managed root path"
[ "$RUN" != "$BASE" ] || die "PWB_RUN must not be PWB_BASE"
case "$STOP_TIMEOUT" in ''|*[!0-9]*|0) die "PWB_STOP_TIMEOUT must be a positive integer" ;; esac
case "$STOP_POLL" in ''|*[!0-9]*|0) die "PWB_STOP_POLL must be a positive integer" ;; esac
# --- pwbench file helpers (stat-free) ---
# `stat` is not part of the default OpenWrt busybox; use it when present, else fall back to ls/date.
file_uid() {
    _u=$(stat -c '%u' "$1" 2>/dev/null) && [ -n "$_u" ] && { printf '%s\n' "$_u"; return 0; }
    ls -ldn "$1" 2>/dev/null | awk '{ print $3; exit }'
}
file_mode() {
    _m=$(stat -c '%a' "$1" 2>/dev/null) && [ -n "$_m" ] && { printf '%s\n' "$_m"; return 0; }
    ls -ld "$1" 2>/dev/null | awk '{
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
file_mtime() {
    _t=$(stat -c '%Y' "$1" 2>/dev/null) && [ -n "$_t" ] && { printf '%s\n' "$_t"; return 0; }
    date -r "$1" +%s 2>/dev/null
}
# --- end pwbench file helpers ---

for cmd in id grep tr cat sleep kill mktemp cp mv rm mkdir chmod flock rmdir ls awk; do
    command -v "$cmd" >/dev/null 2>&1 || die "Missing command: $cmd"
done

engine_running() {
    _engine_base=$1
    _running=1
    if [ -s "$RUN/engine.pid" ]; then
        _pid=$(cat "$RUN/engine.pid" 2>/dev/null)
        case "$_pid" in
            ''|*[!0-9]*) ;;
            *)
                if kill -0 "$_pid" 2>/dev/null; then
                    _cmd=$(tr '\000' ' ' < "/proc/$_pid/cmdline" 2>/dev/null) || _cmd=""
                    case "$_cmd" in
                        "$_engine_base/engine.sh"|"$_engine_base/engine.sh "*|\
                        "/bin/sh $_engine_base/engine.sh"|"/bin/sh $_engine_base/engine.sh "*|\
                        "sh $_engine_base/engine.sh"|"sh $_engine_base/engine.sh "*) _running=0 ;;
                    esac
                fi
                ;;
        esac
    fi
    for _proc in /proc/[0-9]*; do
        [ -r "$_proc/cmdline" ] || continue
        _cmd=$(tr '\000' ' ' < "$_proc/cmdline" 2>/dev/null) || continue
        case "$_cmd" in
            "$_engine_base/engine.sh"|"$_engine_base/engine.sh "*|\
            "/bin/sh $_engine_base/engine.sh"|"/bin/sh $_engine_base/engine.sh "*|\
            "sh $_engine_base/engine.sh"|"sh $_engine_base/engine.sh "*)
                [ "${_proc#/proc/}" = "$$" ] || _running=0 ;;
        esac
    done
    [ "$_running" -eq 0 ]
}
stop_benchmark() {
    _runner=$1; _engine_base=$2
    if [ -x "$_runner" ]; then
        PWB_BASE="$_engine_base" PWB_RUN="$RUN" PWB_LIFECYCLE_LOCK="$LOCK" \
            "$_runner" stop >/dev/null 2>&1 || die "Benchmark stop failed: $_runner"
    elif engine_running "$_engine_base"; then
        die "Benchmark is running but runner is unavailable: $_runner"
    fi
    _waited=0
    while engine_running "$_engine_base"; do
        [ "$_waited" -lt "$STOP_TIMEOUT" ] || die "Benchmark did not stop within ${STOP_TIMEOUT}s"
        sleep "$STOP_POLL"
        _waited=$((_waited + 1))
    done
}
prepare_lock() {
    _lock_dir=${LOCK%/*}; [ "$_lock_dir" != "$LOCK" ] || _lock_dir=.
    mkdir -p "$_lock_dir" || die "Cannot create lock directory"
    [ ! -L "$LOCK" ] || die "Refusing symlink lock: $LOCK"
    if path_present "$LOCK"; then
        [ -f "$LOCK" ] && [ "$(file_uid "$LOCK")" = 0 ] || die "Lock is not a root-owned regular file"
    else
        (umask 077; set -C; : > "$LOCK") 2>/dev/null || [ -f "$LOCK" ] || die "Cannot create lock"
    fi
    chmod 600 "$LOCK" || die "Cannot secure lock"
    exec 9>>"$LOCK" || die "Cannot open lock"
    [ "$(file_uid "$LOCK")" = 0 ] || die "Lock owner changed"
    flock -n 9 || die "Another pwbench lifecycle operation is active"
}
cleanup() { [ -z "$WORK_FILE" ] || rm -f "$WORK_FILE"; }
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

filter_status=0
remove_line() {
    _file=$1; _line=$2
    [ -f "$_file" ] || return 0
    grep -Fqx "$_line" "$_file" || return 0
    _dir=${_file%/*}; [ "$_dir" != "$_file" ] || _dir=.
    WORK_FILE=$(mktemp "$_dir/.pwbench-remove.XXXXXX") || die "Cannot create temporary file"
    cp -p "$_file" "$WORK_FILE" || die "Cannot preserve mode for $_file"
    filter_status=0
    grep -Fvx "$_line" "$_file" > "$WORK_FILE" || filter_status=$?
    [ "$filter_status" -le 1 ] || die "Cannot remove managed entry from $_file"
    grep -Fqx "$_line" "$WORK_FILE" && die "Managed entry remains in $_file"
    mv -f "$WORK_FILE" "$_file" || die "Cannot replace $_file"
    WORK_FILE=''
}

echo "== pwbench uninstaller =="
# Stop and wait for current and legacy engines before removing managed files.
stop_benchmark "$BASE/runner.sh" "$BASE"
stop_benchmark "$OLD/runner.sh" "$OLD"
prepare_lock

remove_line "$CRON" "* * * * * $BASE/schedule.sh >/dev/null 2>&1"
remove_line "$SYSUPGRADE" "$BASE/"

rm -f "$CTRL/pwbench.lua" || die "Cannot remove LuCI controller"
rm -f "$VIEW/main.htm" || die "Cannot remove LuCI view"
rmdir "$VIEW" 2>/dev/null || true

[ "$BASE" != / ] || die "Refusing to remove /"
rm -rf "$BASE" || die "Cannot remove $BASE"

# Remove only pwbench-owned runtime names; leave unrelated files and directories alone.
for f in engine.pid state engine.out cancel progress live.tsv run.log schedule.log \
         applying apply.log apply.rc apply.message last_activate apply.id stopping wan.state router.tsv; do
    rm -f "$RUN/$f"
done
for d in "$RUN"/pwbench-work.* "$RUN"/slots.* "$RUN"/tmp "$RUN"/cache; do
    [ -d "$d" ] && [ ! -L "$d" ] && rm -rf "$d"
done
for f in "$RUN"/state.[0-9]* "$RUN"/progress.[0-9]* "$RUN"/bloat.[0-9]* "$RUN"/bloat_pid.[0-9]* \
         "$RUN"/.pwbench-activate.* "$RUN"/.apply.log.*; do
    [ ! -e "$f" ] && [ ! -L "$f" ] || rm -f "$f"
done
rmdir "$RUN" 2>/dev/null || true

# Known temporary names created by the controller/notifier, not a broad /tmp glob.
rm -f "$CACHE/pwbench_action.log" \
    "$CACHE"/pwbench_notify_msg.[0-9]* "$CACHE"/pwbench_notify_curl.[0-9]* \
    "$CACHE"/pwbench_export_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz \
    "$CACHE"/pwbench_geo_*.json "$CACHE"/pwbench_iprisk_*.json 2>/dev/null || true
for d in "$CACHE"/pwbench_import.*; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    rm -rf "$d"
done

rm -f "$CACHE/luci-indexcache" "$CACHE"/luci-indexcache.* 2>/dev/null || true
rm -rf "$CACHE/luci-modulecache" 2>/dev/null || true
[ ! -x "$INIT_CRON" ] || "$INIT_CRON" reload 9>&- >/dev/null 2>&1 || true
# $OLD is intentionally retained: it may contain results from an older installation.
echo "OK - pwbench removed"
