#!/bin/sh
# Safely activate a PassWall2 node while holding the benchmark lifecycle lock.
# Usage: activate.sh <uci-base> <new-node> <previous-node> [activation-id]
PATH=${PWB_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}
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
RUN=$(pwb_path "${PWB_RUN:-/tmp/pwbench}"); RUN=${RUN%/}
LOCK=$(pwb_path "${PWB_LIFECYCLE_LOCK:-/var/lock/pwbench.lock}")
INIT=$(pwb_path "${PWB_PASSWALL_INIT:-/etc/init.d/passwall2}")
ACTIVATE_TIMEOUT=${PWB_ACTIVATE_TIMEOUT:-45}
ATOMIC_TMP=''

die() { echo "ERROR: $*" >&2; exit 1; }
usage() { echo "Usage: $0 <uci-base> <new-node> <previous-node> [activation-id]" >&2; exit 2; }
[ "$#" -ge 3 ] && [ "$#" -le 4 ] || usage
UCI_BASE=$1
NEW_NODE=$2
PREVIOUS_NODE=$3
case "$NEW_NODE" in ''|*[!A-Za-z0-9_-]*) usage ;; esac
case "$PREVIOUS_NODE" in ''|*[!A-Za-z0-9_-]*) usage ;; esac
case "$UCI_BASE" in
    passwall2.@global\[0\].node) MODE=global ;;
    passwall2.*.default_node)
        SHUNT=${UCI_BASE#passwall2.}
        SHUNT=${SHUNT%.default_node}
        case "$SHUNT" in ''|*[!A-Za-z0-9_-]*) usage ;; esac
        MODE=shunt
        ;;
    *) usage ;;
esac
if [ "$#" = 4 ]; then
    APPLY_ID=$4
    case "$APPLY_ID" in ''|*[!A-Za-z0-9_-]*) usage ;; esac
else
    APPLY_ID="$(date +%s)_$$"
fi
[ "$RUN" != / ] && [ "$LOCK" != / ] || die "Refusing an empty runtime or lock path"
[ -z "$ROOT" ] || [ "$RUN" != "$ROOT" ] || die "PWB_RUN must not be PWB_ROOT itself"
case "$ACTIVATE_TIMEOUT" in ''|*[!0-9]*|0) die "PWB_ACTIVATE_TIMEOUT must be a positive integer" ;; esac
[ "$(id -u)" = 0 ] || die "Run as root"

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

for cmd in id uci flock mktemp timeout pidof grep date mkdir chmod mv rm ls awk cat sed head tr; do
    command -v "$cmd" >/dev/null 2>&1 || die "Missing command: $cmd"
done

path_present() { [ -e "$1" ] || [ -L "$1" ]; }
validate_managed() {
    [ ! -L "$1" ] || die "Refusing symlink: $1"
    if path_present "$1"; then
        [ -f "$1" ] || die "Not a regular file: $1"
        [ "$(file_uid "$1")" = 0 ] || die "File is not root-owned: $1"
    fi
}
remove_managed() {
    validate_managed "$1"
    rm -f "$1"
}
ensure_runtime() {
    [ ! -L "$RUN" ] || die "Refusing symlink runtime directory: $RUN"
    if path_present "$RUN"; then
        [ -d "$RUN" ] || die "Runtime path is not a directory: $RUN"
    else
        mkdir -p "$RUN" || die "Cannot create runtime directory: $RUN"
    fi
    [ ! -L "$RUN" ] && [ -d "$RUN" ] || die "Runtime directory changed while securing it"
    [ "$(file_uid "$RUN")" = 0 ] || die "Runtime directory is not root-owned: $RUN"
    chmod 700 "$RUN" || die "Cannot secure runtime directory: $RUN"
    [ "$(file_mode "$RUN")" = 700 ] || die "Runtime directory mode is not 0700: $RUN"
}
prepare_lock() {
    _lock_dir=${LOCK%/*}
    [ "$_lock_dir" != "$LOCK" ] || _lock_dir=.
    [ -n "$_lock_dir" ] || _lock_dir=/
    mkdir -p "$_lock_dir" || die "Cannot create lock directory"
    [ ! -L "$LOCK" ] || die "Refusing symlink lock: $LOCK"
    if path_present "$LOCK"; then
        [ -f "$LOCK" ] && [ "$(file_uid "$LOCK")" = 0 ] || die "Lock is not a root-owned regular file"
    else
        (umask 077; set -C; : > "$LOCK") 2>/dev/null || [ -f "$LOCK" ] || die "Cannot create lock"
    fi
    [ ! -L "$LOCK" ] && [ -f "$LOCK" ] && [ "$(file_uid "$LOCK")" = 0 ] ||
        die "Lock owner or type changed"
    chmod 600 "$LOCK" || die "Cannot secure lock"
    [ "$(file_mode "$LOCK")" = 600 ] || die "Lock mode is not 0600"
    exec 9>>"$LOCK" || die "Cannot open lock"
    [ ! -L "$LOCK" ] && [ "$(file_uid "$LOCK")" = 0 ] || die "Lock owner or type changed"
    flock -n 9 || die "Another pwbench lifecycle operation is active"
}
atomic_write() {
    _name=$1; _content=$2
    validate_managed "$RUN/$_name"
    ATOMIC_TMP=$(mktemp "$RUN/.$_name.XXXXXX") || return 1
    printf '%s\n' "$_content" > "$ATOMIC_TMP" || return 1
    chmod 600 "$ATOMIC_TMP" || return 1
    mv -f "$ATOMIC_TMP" "$RUN/$_name" || return 1
    ATOMIC_TMP=''
}
clear_applying() {
    [ -f "$RUN/applying" ] && [ ! -L "$RUN/applying" ] || return 0
    _id=$(sed -n 's/^id=//p' "$RUN/applying" 2>/dev/null | head -n 1)
    _apply_id=$(sed -n 's/^apply_id=//p' "$RUN/applying" 2>/dev/null | head -n 1)
    [ "$_id" = "$APPLY_ID" ] || [ "$_apply_id" = "$APPLY_ID" ] || return 0
    validate_managed "$RUN/applying"
    rm -f "$RUN/applying"
}
record_result() {
    _result=$1
    atomic_write apply.rc "apply_id=$APPLY_ID rc=$_result"
}

ensure_runtime
prepare_lock
INTERRUPTED=0
trap 'INTERRUPTED=129' HUP
trap 'INTERRUPTED=130' INT
trap 'INTERRUPTED=143' TERM
cleanup() {
    [ -z "$ATOMIC_TMP" ] || rm -f "$ATOMIC_TMP"
    clear_applying
}
trap cleanup EXIT

[ -x "$INIT" ] || die "PassWall2 init script not executable: $INIT"
atomic_write apply.id "$APPLY_ID" || die "Cannot write activation ID"

# The caller's previous value is only a precondition. Re-read under FD9 and
# roll back to the value that is actually current at activation time.
if ! CURRENT_NODE=$(exec 9>&-; uci -q get "$UCI_BASE" 2>/dev/null); then
    record_result 1 || true
    atomic_write apply.message "activation failed: cannot read current UCI value" || true
    exit 1
fi
if [ "$CURRENT_NODE" != "$PREVIOUS_NODE" ]; then
    record_result 1 || true
    atomic_write apply.message "activation rejected: current node changed (expected $PREVIOUS_NODE, found $CURRENT_NODE)" || true
    exit 1
fi
PREVIOUS_NODE=$CURRENT_NODE

remove_managed "$RUN/apply.rc" || die "Cannot clear old apply status"
atomic_write apply.log "" || die "Cannot create apply log"
atomic_write applying "id=$APPLY_ID
apply_id=$APPLY_ID
pid=$$
node=$NEW_NODE
previous=$PREVIOUS_NODE
started=$(date +%s)" || die "Cannot create applying marker"
atomic_write apply.message "activation in progress" || die "Cannot write activation message"
atomic_write last_activate "$MODE
$UCI_BASE
$PREVIOUS_NODE
$NEW_NODE
$(date +%s)" || die "Cannot write activation history"
printf 'pwbench activation: %s -> %s (%s) id=%s pid=%s\n' \
    "$PREVIOUS_NODE" "$NEW_NODE" "$UCI_BASE" "$APPLY_ID" "$$" >> "$RUN/apply.log"

restart_passwall() {
    # Snapshot daemons so the health fallback cannot accept an old process.
    BEFORE_PIDS=$(exec 9>&-; pidof xray 2>/dev/null; pidof sing-box 2>/dev/null)
    # FD9 must not be inherited by timeout or the service child.
    ( exec 7>&- 8>&- 9>&-; timeout "$ACTIVATE_TIMEOUT" "$INIT" restart ) >> "$RUN/apply.log" 2>&1
}
service_healthy() {
    if ( exec 7>&- 8>&- 9>&-; timeout "$ACTIVATE_TIMEOUT" "$INIT" running ) >/dev/null 2>&1; then
        return 0
    fi
    # A bounded init health check is authoritative. As a fallback, accept only
    # a newly started Xray/sing-box daemon with a PassWall-specific config.
    for proc in /proc/[0-9]*; do
        [ -r "$proc/cmdline" ] || continue
        p=${proc#/proc/}
        case " $BEFORE_PIDS " in *" $p "*) continue ;; esac
        c=$(exec 9>&-; tr '\000' ' ' 2>/dev/null < "$proc/cmdline")
        case "$c" in *pwbench*|*PWBENCH*) continue ;; esac
        case "$c" in
            xray\ *|*/xray\ *|sing-box\ *|*/sing-box\ *|\
            busybox\ xray\ *|*/busybox\ xray\ *|busybox\ sing-box\ *|*/busybox\ sing-box\ *) ;;
            *) continue ;;
        esac
        case "$c" in
            *"/etc/passwall2/"*|*"/tmp/etc/passwall2/"*|*"/passwall2/"*|*passwall2_*) return 0 ;;
        esac
    done
    return 1
}
rollback_previous() {
    printf 'Rolling back to %s\n' "$PREVIOUS_NODE" >> "$RUN/apply.log"
    ( exec 9>&-; uci set "$UCI_BASE=$PREVIOUS_NODE" ) >> "$RUN/apply.log" 2>&1 || {
        printf 'Rollback uci set failed\n' >> "$RUN/apply.log"; return 1;
    }
    ( exec 9>&-; uci commit passwall2 ) >> "$RUN/apply.log" 2>&1 || {
        printf 'Rollback uci commit failed\n' >> "$RUN/apply.log"; return 1;
    }
    _now=$(exec 9>&-; uci -q get "$UCI_BASE" 2>/dev/null) || {
        printf 'Rollback UCI verification failed\n' >> "$RUN/apply.log"; return 1;
    }
    [ "$_now" = "$PREVIOUS_NODE" ] || {
        printf 'Rollback UCI value mismatch\n' >> "$RUN/apply.log"; return 1;
    }
    restart_passwall || { printf 'Rollback restart failed or timed out\n' >> "$RUN/apply.log"; return 1; }
    service_healthy || { printf 'Rollback service health check failed\n' >> "$RUN/apply.log"; return 1; }
    printf 'Rollback succeeded\n' >> "$RUN/apply.log"
    return 0
}
fail_activation() {
    _reason=$1; _code=$2
    [ "$_code" -ne 0 ] || _code=1
    printf 'Activation failed: %s\n' "$_reason" >> "$RUN/apply.log"
    if rollback_previous; then
        record_result "$_code" || true
        atomic_write apply.message "activation failed: $_reason; rollback succeeded" || true
        clear_applying
        exit "$_code"
    fi
    record_result 2 || true
    atomic_write apply.message "activation failed: $_reason; rollback failed" || true
    clear_applying
    exit 2
}

if ! ( exec 9>&-; uci set "$UCI_BASE=$NEW_NODE" ) >> "$RUN/apply.log" 2>&1; then
    fail_activation "uci set failed" 1
fi
[ "$INTERRUPTED" -eq 0 ] || fail_activation "interrupted" "$INTERRUPTED"
if ! ( exec 9>&-; uci commit passwall2 ) >> "$RUN/apply.log" 2>&1; then
    fail_activation "uci commit failed" 1
fi
[ "$INTERRUPTED" -eq 0 ] || fail_activation "interrupted" "$INTERRUPTED"
_now=$(exec 9>&-; uci -q get "$UCI_BASE" 2>/dev/null) || fail_activation "UCI verification failed" 1
[ "$_now" = "$NEW_NODE" ] || fail_activation "UCI value mismatch" 1
if ! restart_passwall; then fail_activation "PassWall2 restart failed or timed out" 1; fi
[ "$INTERRUPTED" -eq 0 ] || fail_activation "interrupted" "$INTERRUPTED"
service_healthy || fail_activation "PassWall2 service health check failed" 1
[ "$INTERRUPTED" -eq 0 ] || fail_activation "interrupted" "$INTERRUPTED"
record_result 0 || die "Cannot write successful apply status"
atomic_write apply.message "activated $NEW_NODE (previous $PREVIOUS_NODE)" || die "Cannot write activation message"
clear_applying || die "Cannot clear applying marker"
exit 0
