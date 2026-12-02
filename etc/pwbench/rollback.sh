#!/bin/sh
# Restore a timestamped install manifest. The manifest is parsed as data, never sourced.
#   sh /etc/pwbench/rollback.sh
#   sh /etc/pwbench/rollback.sh 20261124_101500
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
LOCK=$(pwb_path "${PWB_LIFECYCLE_LOCK:-/var/lock/pwbench.lock}")
STOP_TIMEOUT=${PWB_STOP_TIMEOUT:-15}
STOP_POLL=${PWB_STOP_POLL:-1}
TAB=$(printf '\t')
WORK_FILE=''

die() { echo "ERROR: $*" >&2; exit 1; }
path_present() { [ -e "$1" ] || [ -L "$1" ]; }
[ "$#" -le 1 ] || die "Usage: $0 [YYYYMMDD_HHMMSS]"
[ "$BASE" != / ] && [ "$RUN" != / ] && [ "$LOCK" != / ] || die "Refusing an empty managed root path"
[ -z "$ROOT" ] || [ "$BASE" != "$ROOT" ] || die "PWB_BASE must not be PWB_ROOT itself"
case "$STOP_TIMEOUT" in ''|*[!0-9]*|0) die "PWB_STOP_TIMEOUT must be a positive integer" ;; esac
case "$STOP_POLL" in ''|*[!0-9]*|0) die "PWB_STOP_POLL must be a positive integer" ;; esac
[ "$(id -u)" = 0 ] || die "Run as root"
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

for cmd in id grep tr cat sleep kill mktemp cp mv rm mkdir chmod flock sort head date ls awk; do
    command -v "$cmd" >/dev/null 2>&1 || die "Missing command: $cmd"
done

if [ "$#" = 1 ]; then
    case "$1" in
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]) BK=$BASE/backup/$1 ;;
        *) die "Invalid backup ID (expected YYYYMMDD_HHMMSS)" ;;
    esac
else
    BK=$(
        for d in "$BASE"/backup/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]; do
            [ -d "$d" ] && [ -f "$d/manifest" ] && printf '%s\n' "$d"
        done | sort -r | head -n 1
    )
    [ -n "$BK" ] || die "No manifest backup found in $BASE/backup"
fi
[ -d "$BK" ] || die "Backup not found: $BK"
BASE_REAL=$(CDPATH= cd "$BASE" 2>/dev/null && pwd -P) || die "Cannot resolve $BASE"
BK_REAL=$(CDPATH= cd "$BK" 2>/dev/null && pwd -P) || die "Cannot resolve $BK"
BK_NAME=${BK_REAL##*/}
case "$BK_NAME" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]) ;;
    *) die "Invalid backup directory name" ;;
esac
[ "${BK_REAL%/*}" = "$BASE_REAL/backup" ] || die "Backup is outside $BASE/backup"
MANIFEST=$BK_REAL/manifest
[ -f "$MANIFEST" ] && [ ! -L "$MANIFEST" ] || die "Missing or unsafe manifest"

manifest_value() {
    while IFS='=' read -r _key _value; do
        if [ "$_key" = "#$1" ]; then printf '%s\n' "$_value"; return 0; fi
    done < "$MANIFEST"
    return 1
}
M_VERSION=$(manifest_value version) || die "Manifest has no version"
M_BASE=$(manifest_value base) || die "Manifest has no base"
M_BASE_EXISTED=$(manifest_value base_existed) || die "Manifest has no base state"
M_CRON=$(manifest_value cron) || die "Manifest has no cron path"
M_CRON_EXISTED=$(manifest_value cron_existed) || die "Manifest has no cron state"
M_SYSUPGRADE=$(manifest_value sysupgrade) || die "Manifest has no sysupgrade path"
M_SYSUPGRADE_EXISTED=$(manifest_value sysupgrade_existed) || die "Manifest has no sysupgrade state"
[ "$M_VERSION" = 1 ] || die "Unsupported manifest version"
[ "$M_BASE" = "$BASE" ] || die "Manifest belongs to $M_BASE, not $BASE"
[ "$M_CRON" = "$CRON" ] || die "Manifest cron path does not match PWB_CRON"
[ "$M_SYSUPGRADE" = "$SYSUPGRADE" ] || die "Manifest sysupgrade path does not match PWB_SYSUPGRADE"
case "$M_BASE_EXISTED:$M_CRON_EXISTED:$M_SYSUPGRADE_EXISTED" in
    0:0:0|0:0:1|0:1:0|0:1:1|1:0:0|1:0:1|1:1:0|1:1:1) ;;
    *) die "Invalid existence state in manifest" ;;
esac

managed_path() {
    case "$1" in
        base) printf '%s\n' "$BASE" ;;
        profiles) printf '%s\n' "$BASE/profiles" ;;
        ctrl) printf '%s\n' "$CTRL" ;;
        view) printf '%s\n' "$VIEW" ;;
        engine.sh|worker.sh|transfer-metrics.sh|wan.sh|wan-baseline.sh|runner.sh|exitip.sh|schedule.sh|notify.sh|rollback.sh|uninstall.sh|activate.sh|subupdate.sh|diag.sh|config|notify.conf)
            printf '%s\n' "$BASE/$1" ;;
        version) printf '%s\n' "$BASE/VERSION" ;;
        profiles/home.conf) printf '%s\n' "$BASE/profiles/home.conf" ;;
        profiles/shop.conf) printf '%s\n' "$BASE/profiles/shop.conf" ;;
        ctrl_file) printf '%s\n' "$CTRL/pwbench.lua" ;;
        view_file) printf '%s\n' "$VIEW/main.htm" ;;
        cron) printf '%s\n' "$CRON" ;;
        sysupgrade) printf '%s\n' "$SYSUPGRADE" ;;
        *) return 1 ;;
    esac
}
managed_backup() {
    case "$1" in
        engine.sh|worker.sh|transfer-metrics.sh|wan.sh|wan-baseline.sh|runner.sh|exitip.sh|schedule.sh|notify.sh|rollback.sh|uninstall.sh|activate.sh|subupdate.sh|diag.sh|config|notify.conf) printf '%s\n' "$1" ;;
        version) printf 'VERSION\n' ;;
        profiles/home.conf|profiles/shop.conf) printf '%s\n' "$1" ;;
        ctrl_file) printf 'pwbench.lua\n' ;;
        view_file) printf 'view/main.htm\n' ;;
        cron) printf 'cron/root\n' ;;
        sysupgrade) printf 'sysupgrade.conf\n' ;;
        *) return 1 ;;
    esac
}

SEEN=''
ENTRY_BASE_EXISTED=''
ENTRY_CRON_EXISTED=''
ENTRY_SYSUPGRADE_EXISTED=''
while IFS="$TAB" read -r kind key path state mode rel; do
    case "$kind" in
        ''|\#*) continue ;;
        D|F) ;;
        *) die "Invalid manifest record: $kind" ;;
    esac
    case " $SEEN " in *" $key "*) die "Duplicate manifest key: $key" ;; esac
    expected=$(managed_path "$key") || die "Unknown manifest key: $key"
    [ "$path" = "$expected" ] || die "Manifest path mismatch for $key"
    case "$state" in 0|1) ;; *) die "Invalid existence state for $key" ;; esac
    case "$mode" in ''|*[!0-9]*) die "Invalid mode for $key" ;; esac
    if [ "$kind" = D ]; then
        [ "$rel" = - ] || die "Invalid directory record for $key"
    else
        expected_rel=$(managed_backup "$key") || die "Unknown file key: $key"
        if [ "$state" = 1 ]; then
            [ "$rel" = "$expected_rel" ] || die "Invalid backup path for $key"
            [ -f "$BK_REAL/$rel" ] && [ ! -L "$BK_REAL/$rel" ] || die "Missing backup for $key"
        else
            [ "$rel" = - ] || die "Absent file has a backup for $key"
        fi
    fi
    SEEN="$SEEN $key"
    case "$key" in
        base) ENTRY_BASE_EXISTED=$state ;;
        cron) ENTRY_CRON_EXISTED=$state ;;
        sysupgrade) ENTRY_SYSUPGRADE_EXISTED=$state ;;
    esac
done < "$MANIFEST"
set -- $SEEN
case "$#" in 20|21|22|23|24|25|26|27) ;; *) die "Incomplete manifest (expected 20 to 27 managed entries)" ;; esac
[ "$ENTRY_BASE_EXISTED" = "$M_BASE_EXISTED" ] || die "Manifest base states disagree"
[ "$ENTRY_CRON_EXISTED" = "$M_CRON_EXISTED" ] || die "Manifest cron states disagree"
[ "$ENTRY_SYSUPGRADE_EXISTED" = "$M_SYSUPGRADE_EXISTED" ] || die "Manifest sysupgrade states disagree"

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

echo "Restoring manifest backup: $BK_REAL"
stop_benchmark "$BASE/runner.sh" "$BASE"
prepare_lock

restore_regular() {
    _key=$1; _path=$2; _state=$3; _mode=$4; _rel=$5
    if [ "$_state" = 0 ]; then
        if path_present "$_path"; then rm -f "$_path" || die "Cannot remove $_path"; fi
        return 0
    fi
    _dir=${_path%/*}; [ "$_dir" != "$_path" ] || _dir=.
    mkdir -p "$_dir" || die "Cannot create $_dir"
    WORK_FILE=$(mktemp "$_dir/.pwbench-rollback.XXXXXX") || die "Cannot create rollback temporary file"
    cp -p "$BK_REAL/$_rel" "$WORK_FILE" || die "Cannot read backup for $_key"
    chmod "$_mode" "$WORK_FILE" || die "Cannot restore mode for $_key"
    mv -f "$WORK_FILE" "$_path" || die "Cannot restore $_path"
    WORK_FILE=''
}
filter_status=0
grep_filter() {
    filter_status=0
    grep -Fvx "$2" "$1" > "$3" || filter_status=$?
    [ "$filter_status" -le 1 ] || die "Cannot filter managed entry from $1"
}
restore_entry_file() {
    _key=$1; _path=$2; _state=$3; _mode=$4; _rel=$5; _line=$6
    if [ "$_state" = 1 ] && ! path_present "$_path"; then
        restore_regular "$_key" "$_path" 1 "$_mode" "$_rel"
        return 0
    fi
    path_present "$_path" || return 0
    _dir=${_path%/*}; [ "$_dir" != "$_path" ] || _dir=.
    WORK_FILE=$(mktemp "$_dir/.pwbench-rollback.XXXXXX") || die "Cannot create rollback temporary file"
    if [ "$_state" = 1 ]; then
        cp -p "$BK_REAL/$_rel" "$WORK_FILE" || die "Cannot read backup for $_key"
    else
        cp -p "$_path" "$WORK_FILE" || die "Cannot preserve mode for $_path"
    fi
    grep_filter "$_path" "$_line" "$WORK_FILE"
    if [ "$_state" = 1 ]; then
        if grep -Fqx "$_line" "$BK_REAL/$_rel"; then grep -Fx "$_line" "$BK_REAL/$_rel" >> "$WORK_FILE"; fi
        mv -f "$WORK_FILE" "$_path" || die "Cannot restore $_path"
        WORK_FILE=''
    elif [ -s "$WORK_FILE" ]; then
        mv -f "$WORK_FILE" "$_path" || die "Cannot update $_path"
        WORK_FILE=''
    else
        rm -f "$WORK_FILE" "$_path" || die "Cannot remove $_path"
        WORK_FILE=''
    fi
}

# Files are restored/removed before their containing directories.
while IFS="$TAB" read -r kind key path state mode rel; do
    [ "$kind" = F ] || continue
    case "$key" in
        cron) restore_entry_file "$key" "$path" "$state" "$mode" "$rel" "* * * * * $BASE/schedule.sh >/dev/null 2>&1" ;;
        sysupgrade) restore_entry_file "$key" "$path" "$state" "$mode" "$rel" "$BASE/" ;;
        *) restore_regular "$key" "$path" "$state" "$mode" "$rel" ;;
    esac
done < "$MANIFEST"

# Backups created before pwbench 2.0 did not track the VERSION file.
# Remove the 2.0 marker when restoring one of those older manifests.
set -- $SEEN
if [ "$#" -eq 20 ]; then rm -f "$BASE/VERSION" || die "Cannot remove introduced VERSION file"; fi

while IFS="$TAB" read -r kind key path state mode rel; do
    [ "$kind" = D ] || continue
    if [ "$state" = 1 ]; then
        mkdir -p "$path" || die "Cannot restore directory $path"
        chmod "$mode" "$path" || die "Cannot restore directory mode for $path"
    else
        # Never remove a directory that now contains unrelated files.
        rmdir "$path" 2>/dev/null || true
    fi
done < "$MANIFEST"

if [ "$M_BASE_EXISTED" = 0 ]; then
    [ "$BASE" != / ] || die "Refusing to remove /"
    rm -rf "$BASE/backup" || die "Cannot remove first-install backups"
    rmdir "$BASE/profiles" 2>/dev/null || true
    rmdir "$BASE" 2>/dev/null || true
fi
rm -f "$CACHE/luci-indexcache" "$CACHE"/luci-indexcache.* 2>/dev/null || true
rm -rf "$CACHE/luci-modulecache" 2>/dev/null || true
[ ! -x "$INIT_CRON" ] || "$INIT_CRON" reload 9>&- >/dev/null 2>&1 || true
echo "OK - manifest state restored (results are untouched)"
