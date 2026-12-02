#!/bin/sh
set -e
umask 022
PATH=${PWB_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}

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
APPSH=$(pwb_path "${PWB_APPSH:-/usr/share/passwall2/app.sh}")
RUN=$(pwb_path "${PWB_RUN:-/tmp/pwbench}"); RUN=${RUN%/}
LOCK=$(pwb_path "${PWB_LIFECYCLE_LOCK:-/var/lock/pwbench.lock}")
STOP_TIMEOUT=${PWB_STOP_TIMEOUT:-15}
STOP_POLL=${PWB_STOP_POLL:-1}
SCRIPTS='engine.sh worker.sh transfer-metrics.sh wan.sh wan-baseline.sh runner.sh exitip.sh schedule.sh notify.sh rollback.sh uninstall.sh activate.sh subupdate.sh diag.sh'
PKG=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
WORK_FILE=''

for path in "$BASE" "$CTRL" "$VIEW" "$CRON" "$SYSUPGRADE" "$INIT_CRON" "$CACHE" "$APPSH" "$RUN" "$LOCK"; do
    case "$path" in
        *'
'*|*'	'*) echo "ERROR: Invalid installation path" >&2; exit 1 ;;
    esac
done
[ "$BASE" != / ] && [ "$RUN" != / ] && [ "$LOCK" != / ] || {
    echo "ERROR: Refusing an empty managed root path" >&2; exit 1;
}
[ -z "$ROOT" ] || [ "$BASE" != "$ROOT" ] || {
    echo "ERROR: PWB_BASE must not be PWB_ROOT itself" >&2; exit 1;
}
case "$STOP_TIMEOUT" in ''|*[!0-9]*|0) echo "ERROR: PWB_STOP_TIMEOUT must be a positive integer" >&2; exit 1 ;; esac
case "$STOP_POLL" in ''|*[!0-9]*|0) echo "ERROR: PWB_STOP_POLL must be a positive integer" >&2; exit 1 ;; esac
[ "$(id -u)" = 0 ] || { echo "ERROR: Run as root" >&2; exit 1; }

for f in $SCRIPTS; do
    [ -f "$PKG/etc/pwbench/$f" ] || { echo "ERROR: Missing $f" >&2; exit 1; }
    sh -n "$PKG/etc/pwbench/$f" || { echo "ERROR: Syntax error in $f" >&2; exit 1; }
done
for f in config.default notify.conf.default wan.conf.default profiles/home.conf profiles/shop.conf; do
    [ -f "$PKG/etc/pwbench/$f" ] || { echo "ERROR: Missing $f" >&2; exit 1; }
done
[ -f "$PKG/usr/lib/lua/luci/controller/pwbench.lua" ] || { echo "ERROR: Missing LuCI controller" >&2; exit 1; }
[ -s "$PKG/VERSION" ] || { echo "ERROR: Missing package VERSION" >&2; exit 1; }
[ -f "$PKG/usr/lib/lua/luci/view/pwbench/main.htm" ] || { echo "ERROR: Missing LuCI view" >&2; exit 1; }

MISSING=''
# These are used by the installer/lifecycle scripts or the installed engine/UI.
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

for cmd in id dirname sh uci curl flock mktemp timeout netstat pidof tar awk sed grep tr \
 sort tail head ls cp mv rm mkdir chmod touch date sleep kill cat ; do
    command -v "$cmd" >/dev/null 2>&1 || MISSING="$MISSING $cmd"
done
[ -f "$APPSH" ] || MISSING="$MISSING PassWall2 ($APPSH)"
[ -z "$MISSING" ] || { echo "ERROR: Missing requirements:$MISSING" >&2; exit 1; }

path_present() { [ -e "$1" ] || [ -L "$1" ]; }
path_mode() {
    if path_present "$1"; then file_mode "$1"; else printf '0\n'; fi
}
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
    _runner=$1
    _engine_base=$2
    if [ -x "$_runner" ]; then
        PWB_BASE="$_engine_base" PWB_RUN="$RUN" PWB_LIFECYCLE_LOCK="$LOCK" \
            "$_runner" stop >/dev/null 2>&1 || {
            echo "ERROR: Benchmark stop failed: $_runner" >&2; return 1;
        }
    elif engine_running "$_engine_base"; then
        echo "ERROR: Benchmark is running but runner is unavailable: $_runner" >&2; return 1
    fi
    _waited=0
    while engine_running "$_engine_base"; do
        if [ "$_waited" -ge "$STOP_TIMEOUT" ]; then
            echo "ERROR: Benchmark did not stop within ${STOP_TIMEOUT}s" >&2; return 1
        fi
        sleep "$STOP_POLL"
        _waited=$((_waited + 1))
    done
}
prepare_lock() {
    _lock_dir=${LOCK%/*}
    [ "$_lock_dir" != "$LOCK" ] || _lock_dir=.
    mkdir -p "$_lock_dir"
    [ ! -L "$LOCK" ] || { echo "ERROR: Refusing symlink lock: $LOCK" >&2; return 1; }
    if path_present "$LOCK"; then
        [ -f "$LOCK" ] && [ "$(file_uid "$LOCK")" = 0 ] || {
            echo "ERROR: Lock is not a root-owned regular file: $LOCK" >&2; return 1;
        }
    else
        (umask 077; set -C; : > "$LOCK") 2>/dev/null || {
            [ -f "$LOCK" ] || { echo "ERROR: Cannot create lock: $LOCK" >&2; return 1; }
        }
    fi
    chmod 600 "$LOCK"
    exec 9>>"$LOCK"
    [ "$(file_uid "$LOCK")" = 0 ] || { echo "ERROR: Lock owner changed" >&2; return 1; }
    flock -n 9 || { echo "ERROR: Another pwbench lifecycle operation is active" >&2; return 1; }
}
cleanup() { [ -z "$WORK_FILE" ] || rm -f "$WORK_FILE"; }
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Stop and wait before replacing scripts underneath a live engine.
stop_benchmark "$BASE/runner.sh" "$BASE"
prepare_lock

STAMP=$(date +%Y%m%d_%H%M%S)
BACKUP=$BASE/backup/$STAMP
_tries=0
while path_present "$BACKUP"; do
    [ "$_tries" -lt 3 ] || { echo "ERROR: Backup ID already exists: $STAMP" >&2; exit 1; }
    sleep "$STOP_POLL"
    STAMP=$(date +%Y%m%d_%H%M%S)
    BACKUP=$BASE/backup/$STAMP
    _tries=$((_tries + 1))
done

BASE_EXISTED=0; path_present "$BASE" && BASE_EXISTED=1
PROFILES_EXISTED=0; path_present "$BASE/profiles" && PROFILES_EXISTED=1
CTRL_EXISTED=0; path_present "$CTRL" && CTRL_EXISTED=1
VIEW_EXISTED=0; path_present "$VIEW" && VIEW_EXISTED=1
CRON_EXISTED=0; path_present "$CRON" && CRON_EXISTED=1
SYSUPGRADE_EXISTED=0; path_present "$SYSUPGRADE" && SYSUPGRADE_EXISTED=1
BACKUP_EXISTED=0; path_present "$BASE/backup" && BACKUP_EXISTED=1
MANIFEST="#version=1
#base=$BASE
#base_existed=$BASE_EXISTED
#cron=$CRON
#cron_existed=$CRON_EXISTED
#sysupgrade=$SYSUPGRADE
#sysupgrade_existed=$SYSUPGRADE_EXISTED
#backup_existed=$BACKUP_EXISTED"

record_dir() {
    _state=0; path_present "$2" && _state=1
    MANIFEST="$MANIFEST
D	$1	$2	$_state	$(path_mode "$2")	-"
}
record_file() {
    _state=0; path_present "$2" && _state=1
    _rel=-; [ "$_state" = 0 ] || _rel=$3
    MANIFEST="$MANIFEST
F	$1	$2	$_state	$(path_mode "$2")	$_rel"
}
record_dir base "$BASE"
record_dir profiles "$BASE/profiles"
record_dir ctrl "$CTRL"
record_dir view "$VIEW"
for f in $SCRIPTS config notify.conf; do record_file "$f" "$BASE/$f" "$f"; done
record_file version "$BASE/VERSION" VERSION
record_file profiles/home.conf "$BASE/profiles/home.conf" profiles/home.conf
record_file profiles/shop.conf "$BASE/profiles/shop.conf" profiles/shop.conf
record_file ctrl_file "$CTRL/pwbench.lua" pwbench.lua
record_file view_file "$VIEW/main.htm" view/main.htm
record_file cron "$CRON" cron/root
record_file sysupgrade "$SYSUPGRADE" sysupgrade.conf

mkdir -p "$BASE" "$BACKUP" "$BASE/profiles" "$CTRL" "$VIEW"
chmod 700 "$BACKUP"
printf '%s\n' "$MANIFEST" > "$BACKUP/manifest"
chmod 600 "$BACKUP/manifest"

# Keep the historical backup layout, including the corrected view/main.htm path.
for f in $SCRIPTS config notify.conf; do
    if path_present "$BASE/$f"; then cp -p "$BASE/$f" "$BACKUP/$f"; fi
done
if path_present "$BASE/VERSION"; then cp -p "$BASE/VERSION" "$BACKUP/VERSION"; fi
for f in home.conf shop.conf; do
    if path_present "$BASE/profiles/$f"; then
        mkdir -p "$BACKUP/profiles"
        cp -p "$BASE/profiles/$f" "$BACKUP/profiles/$f"
    fi
done
if path_present "$CTRL/pwbench.lua"; then cp -p "$CTRL/pwbench.lua" "$BACKUP/pwbench.lua"; fi
if path_present "$VIEW/main.htm"; then
    mkdir -p "$BACKUP/view"
    cp -p "$VIEW/main.htm" "$BACKUP/view/main.htm"
fi
if [ "$CRON_EXISTED" = 1 ]; then
    mkdir -p "$BACKUP/cron"
    cp -p "$CRON" "$BACKUP/cron/root"
fi
if [ "$SYSUPGRADE_EXISTED" = 1 ]; then cp -p "$SYSUPGRADE" "$BACKUP/sysupgrade.conf"; fi

install_file() {
    _dest_dir=${2%/*}; [ "$_dest_dir" != "$2" ] || _dest_dir=.
    WORK_FILE=$(mktemp "$_dest_dir/.pwbench-install.XXXXXX")
    cp "$1" "$WORK_FILE"
    chmod "$3" "$WORK_FILE"
    mv -f "$WORK_FILE" "$2"
    WORK_FILE=''
}
for f in $SCRIPTS; do install_file "$PKG/etc/pwbench/$f" "$BASE/$f" 755; done
if ! path_present "$BASE/config"; then install_file "$PKG/etc/pwbench/config.default" "$BASE/config" 644; fi
if ! path_present "$BASE/notify.conf"; then install_file "$PKG/etc/pwbench/notify.conf.default" "$BASE/notify.conf" 600; fi
for f in home.conf shop.conf; do
    if ! path_present "$BASE/profiles/$f"; then
        install_file "$PKG/etc/pwbench/profiles/$f" "$BASE/profiles/$f" 644
    fi
done
install_file "$PKG/VERSION" "$BASE/VERSION" 644
if ! path_present "$BASE/wan.conf"; then install_file "$PKG/etc/pwbench/wan.conf.default" "$BASE/wan.conf" 644; fi

# 2.5.0: merge new wan.conf keys without overwriting user values; clamp provider.
migrate_wan_conf() {
    [ -f "$BASE/wan.conf" ] || return 0
    _changed=0
    grep -q '^provider=' "$BASE/wan.conf" || { printf '%s\n' "provider=cloudflare" >> "$BASE/wan.conf"; _changed=1; }
    grep -q '^duration_s=' "$BASE/wan.conf" || { printf '%s\n' "duration_s=10" >> "$BASE/wan.conf"; _changed=1; }
    grep -q '^retries=' "$BASE/wan.conf" || { printf '%s\n' "retries=0" >> "$BASE/wan.conf"; _changed=1; }
    grep -q '^streams=' "$BASE/wan.conf" || { printf '%s\n' "streams=4" >> "$BASE/wan.conf"; _changed=1; }
    grep -q '^max_mb_per_stream=' "$BASE/wan.conf" || { printf '%s\n' "max_mb_per_stream=99" >> "$BASE/wan.conf"; _changed=1; }
    grep -q '^max_total_s=' "$BASE/wan.conf" || { printf '%s\n' "max_total_s=35" >> "$BASE/wan.conf"; _changed=1; }
    grep -q '^custom_down_url=' "$BASE/wan.conf" || { printf '%s\n' "custom_down_url=" >> "$BASE/wan.conf"; _changed=1; }
    grep -q '^custom_up_url=' "$BASE/wan.conf" || { printf '%s\n' "custom_up_url=" >> "$BASE/wan.conf"; _changed=1; }
    grep -q '^custom_ping_url=' "$BASE/wan.conf" || { printf '%s\n' "custom_ping_url=" >> "$BASE/wan.conf"; _changed=1; }
    grep -q '^librespeed_down_url=' "$BASE/wan.conf" || { printf '%s\n' "librespeed_down_url=" >> "$BASE/wan.conf"; _changed=1; }
    grep -q '^librespeed_up_url=' "$BASE/wan.conf" || { printf '%s\n' "librespeed_up_url=" >> "$BASE/wan.conf"; _changed=1; }
    grep -q '^librespeed_ping_url=' "$BASE/wan.conf" || { printf '%s\n' "librespeed_ping_url=" >> "$BASE/wan.conf"; _changed=1; }
    grep -q '^ping_count=' "$BASE/wan.conf" || { printf '%s\n' "ping_count=5" >> "$BASE/wan.conf"; _changed=1; }
    _p=$(sed -n 's/^provider=//p' "$BASE/wan.conf" | head -n 1)
    case "$_p" in cloudflare|hetzner|ovh|cachefly|librespeed|custom) ;; *)
        sed -i 's/^provider=.*/provider=cloudflare/' "$BASE/wan.conf"; _changed=1 ;; esac
    if grep -q "^retries=" "$BASE/wan.conf" && ! grep -q "^retries=0$" "$BASE/wan.conf"; then sed -i "s/^retries=.*/retries=0/" "$BASE/wan.conf"; _changed=1; fi
    _mt=$(sed -n 's/^max_total_s=//p' "$BASE/wan.conf" | head -n 1)
    case "$_mt" in ''|*[!0-9]*) sed -i 's/^max_total_s=.*/max_total_s=30/' "$BASE/wan.conf"; _changed=1 ;;
        *) if [ "$_mt" -lt 20 ]; then sed -i 's/^max_total_s=.*/max_total_s=30/' "$BASE/wan.conf"; _changed=1
           elif [ "$_mt" -gt 35 ]; then sed -i 's/^max_total_s=.*/max_total_s=35/' "$BASE/wan.conf"; _changed=1; fi ;;
    esac
    [ "$_changed" = 1 ] && echo "wan.conf merged with 2.5.3 keys (existing values preserved; retries disabled; Baseline capped at 35s)"
    return 0
}
migrate_wan_conf

# Config schema versioning. The web UI rewrites "config", so the schema number lives in its
# own file. Each step only adds what is missing and never overwrites user values.
CONFIG_SCHEMA=4
migrate_config() {
    _cv=$(cat "$BASE/config.version" 2>/dev/null || true)
    case "$_cv" in ''|*[!0-9]*) _cv=1 ;; esac
    [ "$_cv" -lt "$CONFIG_SCHEMA" ] || return 0
    # v1 -> v2: WAN baseline settings moved to wan.conf; wan_target_mbps is now only a hint
    # (it no longer defines a capacity), nothing to rewrite in "config".
    if [ "$_cv" -lt 4 ]; then
        # v4: permanent wan_known_mbps is never a capacity source; use the one-run
        # directional 5-minute override only. Remove any stale config entry.
        if grep -q '^wan_known_mbps=' "$BASE/config" 2>/dev/null; then
            sed -i '/^wan_known_mbps=/d' "$BASE/config"
            echo "config migrated: permanent wan_known_mbps removed (use one-run directional override)"
        fi
    fi
    _tmp=$(mktemp "$BASE/.pwbench-install.XXXXXX") || return 0
    printf '%s\n' "$CONFIG_SCHEMA" > "$_tmp"; chmod 644 "$_tmp"; mv -f "$_tmp" "$BASE/config.version"
    echo "config schema migrated: $_cv -> $CONFIG_SCHEMA"
}
migrate_config
install_file "$PKG/usr/lib/lua/luci/controller/pwbench.lua" "$CTRL/pwbench.lua" 644
install_file "$PKG/usr/lib/lua/luci/view/pwbench/main.htm" "$VIEW/main.htm" 644
for f in $SCRIPTS; do chmod 755 "$BASE/$f"; done
[ ! -f "$BASE/notify.conf" ] || chmod 600 "$BASE/notify.conf"

append_line_once() {
    _file=$1; _line=$2; _mode=$3
    if [ -f "$_file" ] && grep -Fqx "$_line" "$_file"; then return 0; fi
    _dir=${_file%/*}; [ "$_dir" != "$_file" ] || _dir=.
    mkdir -p "$_dir"
    WORK_FILE=$(mktemp "$_dir/.pwbench-entry.XXXXXX")
    if path_present "$_file"; then
        cp -p "$_file" "$WORK_FILE"
        if [ -s "$WORK_FILE" ] && [ -n "$(tail -c 1 "$WORK_FILE")" ]; then printf '\n' >> "$WORK_FILE"; fi
    else
        chmod "$_mode" "$WORK_FILE"
    fi
    printf '%s\n' "$_line" >> "$WORK_FILE"
    mv -f "$WORK_FILE" "$_file"
    WORK_FILE=''
}
append_line_once "$CRON" "* * * * * $BASE/schedule.sh >/dev/null 2>&1" 600
append_line_once "$SYSUPGRADE" "$BASE/" 600

# Retain the five newest timestamped backups only.
for d in "$BASE"/backup/[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]; do
    [ -d "$d" ] && printf '%s\n' "$d"
done | sort -r | tail -n +6 | while IFS= read -r d; do rm -rf "$d"; done

rm -f "$CACHE/luci-indexcache" "$CACHE"/luci-indexcache.* 2>/dev/null || true
rm -rf "$CACHE/luci-modulecache" 2>/dev/null || true
[ ! -x "$INIT_CRON" ] || "$INIT_CRON" restart 9>&- >/dev/null 2>&1 || true

echo "================================"
echo "pwbench installed"
echo "Backup: $BACKUP"
echo "Existing settings preserved"
echo "No benchmark was started"
echo "================================"
