#!/bin/sh
# pwbench runner — start / stop / status of the benchmark engine
# The engine itself writes state, progress, live.tsv and results.

PATH=${PWB_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}
umask 077

BASE=${PWB_BASE:-/etc/pwbench}
RUN=${PWB_RUN:-/tmp/pwbench}
ENGINE="$BASE/engine.sh"
WORKER="$BASE/worker.sh"
EXITIP="$BASE/exitip.sh"
PIDF="$RUN/engine.pid"
STATE="$RUN/state"
LOG="$RUN/engine.out"
CANCEL="$RUN/cancel"
STOPPING="$RUN/stopping"
LIFECYCLE_LOCK=${PWB_LIFECYCLE_LOCK:-/var/lock/pwbench.lock}
START_TIMEOUT=${PWB_START_TIMEOUT:-15}
STOP_TIMEOUT=${PWB_STOP_TIMEOUT:-30}
KILL_TIMEOUT=${PWB_KILL_TIMEOUT:-5}
ATOMIC_TMP=''

die() { echo "ERROR: $*" >&2; exit 1; }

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

for cmd in id flock mktemp chmod mv rm mkdir ls awk cat sed head date sleep kill tail tr; do
    command -v "$cmd" >/dev/null 2>&1 || die "Missing command: $cmd"
done
for value in "$START_TIMEOUT" "$STOP_TIMEOUT" "$KILL_TIMEOUT"; do
    case "$value" in ''|*[!0-9]*|0) die "Lifecycle timeouts must be positive integers" ;; esac
done
case "$RUN" in
    ''|/) die "Refusing an empty runtime path" ;;
esac
while [ "$RUN" != / ] && [ "${RUN%/}" != "$RUN" ]; do RUN=${RUN%/}; done
case "$LIFECYCLE_LOCK" in
    ''|/) die "Refusing an empty lifecycle lock path" ;;
esac

path_present() { [ -e "$1" ] || [ -L "$1" ]; }
validate_managed() {
    [ ! -L "$1" ] || { echo "ERROR: refusing symlink: $1" >&2; return 1; }
    if path_present "$1"; then
        [ -f "$1" ] || { echo "ERROR: not a regular file: $1" >&2; return 1; }
        [ "$(file_uid "$1")" = 0 ] || { echo "ERROR: file is not root-owned: $1" >&2; return 1; }
    fi
    return 0
}
remove_managed() {
    validate_managed "$1" || return 1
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
open_lifecycle_lock() {
    _lock_dir=${LIFECYCLE_LOCK%/*}
    [ "$_lock_dir" != "$LIFECYCLE_LOCK" ] || _lock_dir=.
    [ -n "$_lock_dir" ] || _lock_dir=/
    mkdir -p "$_lock_dir" || die "Cannot create lifecycle lock directory"
    [ ! -L "$LIFECYCLE_LOCK" ] || die "Refusing symlink lifecycle lock: $LIFECYCLE_LOCK"
    if path_present "$LIFECYCLE_LOCK"; then
        [ -f "$LIFECYCLE_LOCK" ] || die "Lifecycle lock is not a regular file"
        [ "$(file_uid "$LIFECYCLE_LOCK")" = 0 ] || die "Lifecycle lock is not root-owned"
    else
        (umask 077; set -C; : > "$LIFECYCLE_LOCK") 2>/dev/null ||
            [ -f "$LIFECYCLE_LOCK" ] || die "Cannot create lifecycle lock"
    fi
    [ ! -L "$LIFECYCLE_LOCK" ] && [ -f "$LIFECYCLE_LOCK" ] ||
        die "Lifecycle lock changed while securing it"
    [ "$(file_uid "$LIFECYCLE_LOCK")" = 0 ] || die "Lifecycle lock is not root-owned"
    chmod 600 "$LIFECYCLE_LOCK" || die "Cannot secure lifecycle lock"
    [ "$(file_mode "$LIFECYCLE_LOCK")" = 600 ] || die "Lifecycle lock mode is not 0600"
    exec 7>>"$LIFECYCLE_LOCK" || die "Cannot open lifecycle lock: $LIFECYCLE_LOCK"
    [ ! -L "$LIFECYCLE_LOCK" ] && [ "$(file_uid "$LIFECYCLE_LOCK")" = 0 ] ||
        die "Lifecycle lock owner or type changed"
}
atomic_write() {
    _name=$1
    _content=$2
    validate_managed "$RUN/$_name" || return 1
    ATOMIC_TMP=$(mktemp "$RUN/.$_name.XXXXXX") || { ATOMIC_TMP=''; return 1; }
    printf '%s\n' "$_content" > "$ATOMIC_TMP" || return 1
    chmod 600 "$ATOMIC_TMP" || return 1
    mv -f "$ATOMIC_TMP" "$RUN/$_name" || return 1
    ATOMIC_TMP=''
}
prepare_log() {
    validate_managed "$LOG" || return 1
    if ! path_present "$LOG"; then
        (umask 077; set -C; : > "$LOG") 2>/dev/null || [ -f "$LOG" ] || return 1
    fi
    [ ! -L "$LOG" ] && [ -f "$LOG" ] && [ "$(file_uid "$LOG")" = 0 ] || return 1
    chmod 600 "$LOG" || return 1
    : > "$LOG"
}

proc_alive() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$1" 2>/dev/null || return 1
    stat=""
    IFS= read -r stat 2>/dev/null < "/proc/$1/stat" || return 1
    rest=${stat##*) }
    set -- $rest
    [ "$1" = Z ] && return 1
    return 0
}

proc_is_script() (
    script=$1
    pid=$2
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    first=""; second=""; third=""; argc=0
    while IFS= read -r arg; do
        argc=$((argc + 1))
        case "$argc" in
            1) first=$arg ;;
            2) second=$arg ;;
            3) third=$arg ;;
        esac
    done <<EOF
$(tr '\000' '\n' 2>/dev/null < "/proc/$pid/cmdline")
EOF
    [ "$first" = "$script" ] && return 0
    case "$first" in
        sh|*/sh|ash|*/ash)
            [ "$second" = "$script" ] && return 0
            ;;
        busybox|*/busybox)
            case "$second" in
                sh|ash) [ "$third" = "$script" ] && return 0 ;;
            esac
            ;;
    esac
    return 1
)

proc_references_worker() (
    pid=$1
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    while IFS= read -r arg; do
        [ "$arg" = "$WORKER" ] && return 0
    done <<EOF
$(tr '\000' '\n' 2>/dev/null < "/proc/$pid/cmdline")
EOF
    return 1
)

proc_is_target() {
    proc_is_script "$ENGINE" "$1" || proc_is_script "$EXITIP" "$1" ||
        proc_is_script "$WORKER" "$1" || proc_references_worker "$1"
}

add_target() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "$1" = "$$" ] && return 1
    case " $targets " in *" $1 "*) return 0 ;; esac
    targets="$targets $1"
}
collect_targets() {
    for proc in /proc/[0-9]*; do
        [ -r "$proc/cmdline" ] || continue
        p=${proc#/proc/}
        proc_is_target "$p" && add_target "$p"
    done
}
targets_alive() {
    for target in $targets; do
        if proc_is_target "$target" && proc_alive "$target"; then
            return 0
        fi
    done
    return 1
}
signal_targets() {
    _signal=$1
    for target in $targets; do
        if proc_is_target "$target" && proc_alive "$target"; then
            kill "-$_signal" "$target" 2>/dev/null
        fi
    done
}
wait_for_targets() {
    _limit=$1
    _i=0
    while [ "$_i" -lt "$_limit" ]; do
        collect_targets
        targets_alive || return 0
        sleep 1
        _i=$((_i + 1))
    done
    collect_targets
    ! targets_alive
}
terminate_targets() {
    _term_limit=$1
    targets=""
    collect_targets
    signal_targets TERM
    if wait_for_targets "$_term_limit"; then return 0; fi
    signal_targets KILL
    wait_for_targets "$KILL_TIMEOUT"
}

state_matches() {
    [ -f "$STATE" ] && [ ! -L "$STATE" ] || return 1
    _run=$(sed -n 's/^run=//p' "$STATE" 2>/dev/null | head -n 1)
    case "$_run" in
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]) ;;
        *) return 1 ;;
    esac
    [ -z "$EXPECTED_RUN" ] || [ "$_run" = "$EXPECTED_RUN" ] || return 1
    _owner=$(sed -n 's/^owner_pid=//p' "$STATE" 2>/dev/null | head -n 1)
    [ -z "$_owner" ] || [ "$_owner" = "$pid" ] || return 1
    _status=$(sed -n 's/^status=//p' "$STATE" 2>/dev/null | head -n 1)
    case "$_status" in
        error|cancelled) return 2 ;;
        '') return 1 ;;
    esac
    return 0
}
remove_pid_if() {
    _expected=$1
    validate_managed "$PIDF" || return 1
    [ -f "$PIDF" ] || return 0
    _current=$(cat "$PIDF" 2>/dev/null)
    [ "$_current" = "$_expected" ] || return 1
    rm -f "$PIDF"
}
startup_failed() {
    echo "ERROR: $1" >&2
    tail -n 6 "$LOG" 2>/dev/null >&2
    if proc_alive "$pid"; then
        targets="$pid"
        terminate_targets 5 || true
    fi
    remove_pid_if "$pid" 2>/dev/null || true
    exit 1
}

case "$1" in
    start)
        shift
        [ "$(id -u)" = 0 ] || die "Run as root"
        ensure_runtime
        open_lifecycle_lock
        flock -n 7 || die "benchmark lifecycle lock is busy"

        validate_managed "$STOPPING" || die "Cannot validate stopping marker"
        [ ! -e "$STOPPING" ] || die "benchmark stop is in progress or incomplete"

        if [ -s "$PIDF" ]; then
            validate_managed "$PIDF" || die "Cannot validate engine.pid"
            pid=$(cat "$PIDF" 2>/dev/null)
            if proc_is_target "$pid" && proc_alive "$pid"; then
                die "benchmark already running (pid $pid)"
            fi
            remove_pid_if "$pid" || die "Cannot remove stale engine.pid"
        else
            validate_managed "$PIDF" || die "Cannot validate engine.pid"
        fi

        [ -x "$ENGINE" ] || die "engine not found"
        remove_managed "$CANCEL" || die "Cannot clear stale cancellation marker"
        remove_managed "$STATE" || die "Cannot clear stale state"
        prepare_log || die "Cannot secure engine log: $LOG"

        EXPECTED_RUN=""
        _need_run=0
        for arg in "$@"; do
            if [ "$_need_run" = 1 ]; then EXPECTED_RUN=$arg; _need_run=0; fi
            [ "$arg" = --run ] && _need_run=1
        done

        (
            trap '' HUP
            PWB_LIFECYCLE_HELD=1
            export PWB_LIFECYCLE_HELD
            exec "$ENGINE" "$@"
        ) >> "$LOG" 2>&1 < /dev/null &
        pid=$!
        atomic_write engine.pid "$pid" || {
            targets="$pid"
            terminate_targets 5 || true
            die "Cannot publish engine.pid"
        }

        i=0
        while [ "$i" -lt "$START_TIMEOUT" ]; do
            state_matches
            _state_rc=$?
            [ "$_state_rc" = 0 ] && { echo "OK: started pid=$pid"; exit 0; }
            [ "$_state_rc" = 2 ] && startup_failed "engine published an error state"
            proc_alive "$pid" || startup_failed "engine exited during startup"
            sleep 1
            i=$((i + 1))
        done
        startup_failed "engine did not publish matching state within ${START_TIMEOUT}s"
        ;;

    stop)
        [ "$(id -u)" = 0 ] || die "Run as root"
        ensure_runtime

        PIDF_EXISTED=0
        PIDF_VALUE=""
        validate_managed "$PIDF" || die "Cannot validate engine.pid"
        if [ -f "$PIDF" ]; then
            PIDF_EXISTED=1
            PIDF_VALUE=$(cat "$PIDF" 2>/dev/null)
        fi

        STOP_MARKER_TEXT="pid=$$
created=$(date +%s)
engine_pid=$PIDF_VALUE"
        validate_managed "$STOPPING" || die "Cannot validate stopping marker"
        if ! path_present "$STOPPING"; then
            (umask 077; set -C; printf '%s\n' "$STOP_MARKER_TEXT" > "$STOPPING") 2>/dev/null ||
                validate_managed "$STOPPING" || die "Cannot create stopping marker"
        fi
        chmod 600 "$STOPPING" || die "Cannot secure stopping marker"
        STOP_MARKER_BASELINE=$(cat "$STOPPING" 2>/dev/null)

        # A non-blocking lock attempt closes the start/stop race. If the engine
        # owns FD7 we deliberately continue without the lock and use the marker.
        open_lifecycle_lock
        flock -n 7 || :

        targets=""
        case "$PIDF_VALUE" in
            ''|*[!0-9]*) ;;
            *) proc_is_target "$PIDF_VALUE" && add_target "$PIDF_VALUE" ;;
        esac
        collect_targets
        terminate_targets "$STOP_TIMEOUT"

        if targets_alive; then
            echo "ERROR: benchmark processes did not stop; stopping marker and engine.pid were kept" >&2
            exit 1
        fi

        validate_managed "$STOPPING" || {
            echo "ERROR: stopping marker became unsafe; engine.pid was kept" >&2
            exit 1
        }
        if [ ! -f "$STOPPING" ] || [ "$(cat "$STOPPING" 2>/dev/null)" != "$STOP_MARKER_BASELINE" ]; then
            [ -e "$STOPPING" ] || printf '%s\n' "$STOP_MARKER_TEXT" > "$STOPPING" 2>/dev/null || true
            echo "ERROR: stopping marker changed during stop; engine.pid was kept" >&2
            exit 1
        fi
        remove_managed "$STOPPING" || {
            echo "ERROR: cannot clear stopping marker; engine.pid was kept" >&2
            exit 1
        }
        if [ "$PIDF_EXISTED" = 1 ]; then
            if ! remove_pid_if "$PIDF_VALUE"; then
                printf '%s\n' "$STOP_MARKER_TEXT" > "$STOPPING" 2>/dev/null || true
                chmod 600 "$STOPPING" 2>/dev/null || true
                echo "ERROR: engine.pid changed or cannot be removed; stopping marker was kept" >&2
                exit 1
            fi
        fi

        if [ -n "$targets" ]; then
            echo "OK: stopped"
        else
            echo "OK: nothing to stop"
        fi
        ;;

    status)
        if [ -f "$STATE" ] && [ ! -L "$STATE" ]; then
            cat "$STATE"
        else
            echo "status=idle"
        fi
        ;;

    *)
        echo "Usage: $0 start [engine options] | stop | status"
        exit 1
        ;;
esac
