#!/bin/sh
# pwbench subupdate — refresh PassWall2 subscriptions while holding the pwbench lifecycle lock.
# Usage: subupdate.sh <all|id[,id...]> [update-id]
#
# This helper only calls PassWall2's own subscribe.lua (the same command its
# "Update" button runs). It never edits /etc/config/passwall2 itself, and it
# refuses to run while a benchmark or a node activation holds the lifecycle lock.
PATH=${PWB_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}
umask 077

BASE=${PWB_BASE:-/etc/pwbench}
RUN=${PWB_RUN:-/tmp/pwbench}
LOCK=${PWB_LIFECYCLE_LOCK:-/var/lock/pwbench.lock}
SUBLUA=${PWB_SUBSCRIBE_LUA:-/usr/share/passwall2/subscribe.lua}
LUA=${PWB_LUA:-lua}
PWLOG=${PWB_PASSWALL_LOG:-/tmp/log/passwall2.log}
SUB_TIMEOUT=${PWB_SUB_TIMEOUT:-180}
SETTLE_TIMEOUT=${PWB_SETTLE_TIMEOUT:-60}
STATE="$RUN/subupdate.state"
LOGF="$RUN/subupdate.log"
HISTORY="$BASE/subupdate-history.log"
BACKUPDIR="$BASE/backup/subupdate"
UCI_FILE=${PWB_UCI_FILE:-/etc/config/passwall2}
STATE_TMP=''
BACKUP_TMP=''
UPD_ID=''
IDS=''
BEFORE=''
STARTED=0

die() { echo "ERROR: $*" >&2; exit 1; }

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
        print out + 0; exit
    }'
}

usage() { echo "Usage: $0 <all|id[,id...]> [update-id]" >&2; exit 2; }
[ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage
TARGET=$1
case "$TARGET" in ''|*[!A-Za-z0-9_,-]*) usage ;; esac
if [ "$#" = 2 ]; then
    UPD_ID=$2
    case "$UPD_ID" in ''|*[!A-Za-z0-9_-]*) usage ;; esac
else
    UPD_ID="$(date +%s)_$$"
fi
case "$RUN" in ''|/) die "Refusing an empty runtime path" ;; esac
case "$LOCK" in ''|/) die "Refusing an empty lifecycle lock path" ;; esac
case "$SUB_TIMEOUT" in ''|*[!0-9]*|0) die "PWB_SUB_TIMEOUT must be a positive integer" ;; esac
case "$SETTLE_TIMEOUT" in ''|*[!0-9]*) die "PWB_SETTLE_TIMEOUT must be a non-negative integer" ;; esac
[ "$(id -u)" = 0 ] || die "Run as root"
for cmd in uci flock timeout awk sed grep tr cut date mkdir chmod mv rm cp cat head tail sort ls mktemp cmp; do
    command -v "$cmd" >/dev/null 2>&1 || die "Missing command: $cmd"
done

[ ! -L "$RUN" ] || die "Refusing symlink runtime directory: $RUN"
mkdir -p "$RUN" || die "Cannot create runtime directory"
[ -d "$RUN" ] && [ "$(file_uid "$RUN")" = 0 ] || die "Runtime directory is not root-owned"
chmod 700 "$RUN" || die "Cannot secure runtime directory"

write_state() {
    # write_state <status> <rc> <detail> [after]
    _after=${4:-}
    STATE_TMP=$(mktemp "$RUN/.subupdate.XXXXXX") || return 1
    {
        printf 'id=%s\n' "$UPD_ID"
        printf 'pid=%s\n' "$$"
        printf 'status=%s\n' "$1"
        printf 'rc=%s\n' "$2"
        printf 'ids=%s\n' "$IDS"
        printf 'started=%s\n' "$STARTED"
        case "$1" in running|starting) printf 'finished=0\n' ;; *) printf 'finished=%s\n' "$(date +%s)" ;; esac
        printf 'nodes_before=%s\n' "$BEFORE"
        printf 'nodes_after=%s\n' "$_after"
        printf 'detail=%s\n' "$(printf '%s' "$3" | tr '\n\t' '  ' | cut -c1-200)"
    } > "$STATE_TMP" && chmod 600 "$STATE_TMP" && mv -f "$STATE_TMP" "$STATE"
    _rc=$?
    STATE_TMP=''
    return "$_rc"
}
cleanup() { [ -z "$STATE_TMP" ] || rm -f "$STATE_TMP"; [ -z "$BACKUP_TMP" ] || rm -f "$BACKUP_TMP"; }
on_signal() {
    write_state failed 143 "interrupted" "" 2>/dev/null
    exit 143
}
trap cleanup EXIT
trap on_signal HUP INT TERM

count_nodes() {
    uci -q show passwall2 2>/dev/null | grep -c '^passwall2\.[^.=]*=nodes$' || true
}

# ---- lifecycle lock (acquired before any shared state is touched)
_lock_dir=${LOCK%/*}; [ "$_lock_dir" != "$LOCK" ] || _lock_dir=.
mkdir -p "$_lock_dir" || die "Cannot create lock directory: $_lock_dir"
[ ! -L "$LOCK" ] || die "Refusing symlink lock: $LOCK"
if [ -e "$LOCK" ]; then
    [ -f "$LOCK" ] && [ "$(file_uid "$LOCK")" = 0 ] || die "Lock is not a root-owned regular file: $LOCK"
else
    (set -C; : > "$LOCK") 2>/dev/null || [ -f "$LOCK" ] || die "Cannot create lock: $LOCK"
fi
chmod 600 "$LOCK" || die "Cannot secure lock: $LOCK"
exec 9>>"$LOCK" || die "Cannot open lock: $LOCK"
if ! flock -n 9; then
    # Never overwrite the active operation's shared subupdate.state.
    echo "ERROR: another pwbench operation holds the lifecycle lock" >&2
    exit 75
fi

# ---- resolve and validate subscription ids (now protected by the lifecycle lock)
VALID=''
valid_sub() {
    [ "$(uci -q get "passwall2.$1" 2>/dev/null)" = "subscribe_list" ] &&
        [ -n "$(uci -q get "passwall2.$1.url" 2>/dev/null)" ]
}
if [ "$TARGET" = all ]; then
    for _id in $(uci -q show passwall2 2>/dev/null | sed -n 's/^passwall2\.\([^.=]*\)=subscribe_list$/\1/p'); do
        case "$_id" in ''|*[!A-Za-z0-9_-]*) continue ;; esac
        valid_sub "$_id" && VALID="${VALID:+$VALID,}$_id"
    done
else
    _old_ifs=$IFS; IFS=,
    _n=0
    for _id in $TARGET; do
        [ -n "$_id" ] || continue
        _n=$((_n + 1))
        [ "$_n" -le 64 ] || { IFS=$_old_ifs; IDS=$TARGET; write_state failed 3 "too many subscriptions"; die "Too many subscriptions"; }
        valid_sub "$_id" || { IFS=$_old_ifs; IDS=$TARGET; STARTED=$(date +%s); write_state failed 3 "unknown subscription or empty URL: $_id"; die "Unknown subscription or empty URL: $_id"; }
        VALID="${VALID:+$VALID,}$_id"
    done
    IFS=$_old_ifs
fi
IDS=$VALID
STARTED=$(date +%s)
BEFORE=$(count_nodes)
[ -n "$IDS" ] || { write_state failed 3 "no subscription with a URL was found" ""; die "No subscription with a URL found"; }
[ -f "$SUBLUA" ] || { write_state failed 4 "PassWall2 subscribe.lua not found" ""; die "PassWall2 subscribe.lua not found: $SUBLUA"; }
command -v "$LUA" >/dev/null 2>&1 || { write_state failed 4 "lua interpreter not found" ""; die "lua not found"; }

write_state running 0 "preparing update" ""

# ---- mandatory atomic safety copy of the PassWall2 config (credentials inside: keep 0600)
BACKUP_TMP=''
if [ ! -f "$UCI_FILE" ] || [ -L "$UCI_FILE" ] || [ ! -r "$UCI_FILE" ]; then
    write_state failed 5 "PassWall2 config is missing, unreadable, or not a regular file" ""
    die "Cannot create safety copy: PassWall2 config is missing or unreadable"
fi
if ! mkdir -p "$BACKUPDIR" || [ -L "$BACKUPDIR" ] || [ ! -d "$BACKUPDIR" ] ||
   [ "$(file_uid "$BACKUPDIR")" != 0 ] || ! chmod 700 "$BACKUPDIR"; then
    write_state failed 5 "cannot prepare secure backup directory" ""
    die "Cannot prepare secure backup directory: $BACKUPDIR"
fi
BACKUP_NAME="passwall2.$(date +%Y%m%d_%H%M%S).$$"
BACKUP_TMP="$BACKUPDIR/.$BACKUP_NAME.tmp"
BACKUP_FILE="$BACKUPDIR/$BACKUP_NAME"
if ! cp -p "$UCI_FILE" "$BACKUP_TMP" 2>/dev/null ||
   ! chmod 600 "$BACKUP_TMP" 2>/dev/null ||
   [ ! -s "$BACKUP_TMP" ] ||
   ! cmp -s "$UCI_FILE" "$BACKUP_TMP" ||
   ! mv -f "$BACKUP_TMP" "$BACKUP_FILE"; then
    rm -f "$BACKUP_TMP" 2>/dev/null
    write_state failed 5 "PassWall2 config backup failed; update was not started" ""
    die "Safety backup failed; refusing to update subscriptions"
fi
BACKUP_TMP=''
[ "$(file_uid "$BACKUP_FILE")" = 0 ] && [ "$(file_mode "$BACKUP_FILE")" = 600 ] || {
    rm -f "$BACKUP_FILE" 2>/dev/null
    write_state failed 5 "PassWall2 config backup permissions could not be verified" ""
    die "Cannot verify safety backup ownership and permissions"
}
ls -1 "$BACKUPDIR" 2>/dev/null | grep '^passwall2\.' | sort -r | tail -n +4 | while IFS= read -r _old; do
    rm -f "$BACKUPDIR/$_old"
done

# ---- run PassWall2's own updater (same call as its "Update" button)
: > "$LOGF"; chmod 600 "$LOGF"
echo "[$(date '+%F %T')] pwbench: updating subscriptions: $IDS" >> "$LOGF"
# fd 9 (lifecycle lock) is closed for the child: PassWall2 restarts its daemons from inside
# subscribe.lua, and a daemon that inherited the lock would hold it forever.
timeout "$SUB_TIMEOUT" "$LUA" "$SUBLUA" start "$IDS" manual >> "$LOGF" 2>&1 </dev/null 9>&-
RC=$?
STATUS=done
[ "$RC" = 0 ] || STATUS=failed
[ "$RC" != 124 ] || STATUS=timeout

# ---- PassWall2 may restart asynchronously. Keep the lifecycle lock while waiting,
# even when subscribe.lua timed out or returned an error.
SETTLE_DETAIL=''
restart_busy() {
    _busy=0
    for _proc in /proc/[0-9]*; do
        [ "${_proc#/proc/}" != "$$" ] || continue
        [ -r "$_proc/cmdline" ] || continue
        _cmd=$(tr '\000' ' ' < "$_proc/cmdline" 2>/dev/null) || continue
        case "$_cmd" in
            *"init.d/passwall2 restart"*|*"init.d/passwall2 start"*|*"init.d/passwall2 stop"*|*"passwall2/app.sh start"*|*"passwall2/app.sh stop"*) _busy=1; break ;;
        esac
    done
    [ "$_busy" = 1 ]
}
if [ "$SETTLE_TIMEOUT" -gt 0 ]; then
    write_state running 0 "waiting for PassWall2 to settle" ""
    sleep 3
    _waited=0
    while [ "$_waited" -lt "$SETTLE_TIMEOUT" ]; do
        restart_busy || break
        sleep 2
        _waited=$((_waited + 2))
    done
    if restart_busy; then
        # The configured interval is an alert threshold, not permission to
        # release the lock while PassWall2 is still restarting. Keep waiting
        # (and keep publishing a running state) until the restart exits.
        SETTLE_DETAIL="PassWall2 restart exceeded ${SETTLE_TIMEOUT}s; lifecycle lock retained until it settled"
        write_state running 0 "$SETTLE_DETAIL" ""
        echo "[$(date '+%F %T')] $SETTLE_DETAIL" >> "$LOGF"
        while restart_busy; do
            sleep 5
        done
    fi
fi

AFTER=$(count_nodes)
if [ -r "$PWLOG" ]; then
    {
        echo "---- passwall2 log (tail) ----"
        tail -n 40 "$PWLOG" 2>/dev/null | cut -c1-300
    } >> "$LOGF"
fi

DETAIL="exit $RC"
[ "$STATUS" != done ] || DETAIL="nodes $BEFORE -> $AFTER"
[ -z "$SETTLE_DETAIL" ] || DETAIL="$DETAIL; $SETTLE_DETAIL"
write_state "$STATUS" "$RC" "$DETAIL" "$AFTER"

# bounded per-subscription history (time, status, ids, node counts)
mkdir -p "$BASE" 2>/dev/null
{
    [ ! -f "$HISTORY" ] || tail -n 199 "$HISTORY"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$UPD_ID" "$STATUS" "$IDS" "$BEFORE" "$AFTER"
} > "$HISTORY.tmp" 2>/dev/null && mv -f "$HISTORY.tmp" "$HISTORY" 2>/dev/null
rm -f "$HISTORY.tmp" 2>/dev/null

[ "$STATUS" = done ]
