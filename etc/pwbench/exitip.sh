#!/bin/sh
# pwbench exitip — resolve the real exit IP of one node through its own socks
# usage: exitip.sh NODE_ID   ->  {"status":"ok","ip":"1.2.3.4"}  or error code
PATH=${PWB_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}
umask 077

NODE=${1:-}
PORT=${PWB_EXIT_PORT:-48994}
RUNDIR=${PWB_RUN:-/tmp/pwbench}
TMP=${PWB_TMP:-/tmp/etc/passwall2}
LOCK=${PWB_LOCK:-/var/lock/passwall2_socks_auto_switch_test.lock}
APPSH=${PWB_APPSH:-/usr/share/passwall2/app.sh}
WORK=""
CFGPATH=""

case "$NODE" in
    ""|*[!A-Za-z0-9_-]*) exit 2 ;;
esac
case "$PORT" in
    ''|*[!0-9]*) echo "ERROR: PWB_EXIT_PORT must be a numeric port below 49000" >&2; exit 3 ;;
esac
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] && [ "$PORT" -lt 49000 ] || {
    echo "ERROR: PWB_EXIT_PORT must be 1..48999 (49000+ is reserved for engine workers)" >&2
    exit 3
}

PROTO=$(uci -q get "passwall2.${NODE}.protocol")
ENGINE=$(uci -q get "passwall2.${NODE}.type")
case "$PROTO" in
    ""|_shunt|_balancing|_iface|_urltest) exit 2 ;;
esac
case "$(echo "$ENGINE" | tr 'A-Z' 'a-z')" in
    xray|sing-box) ;;
    *) exit 2 ;;
esac

for cmd in id uci flock mktemp netstat grep awk tr chmod mkdir rm sleep kill cat; do
    command -v "$cmd" >/dev/null 2>&1 || exit 3
done
[ "$(id -u)" = 0 ] || { echo "ERROR: Run as root" >&2; exit 1; }
case "$RUNDIR" in ''|/) echo "ERROR: Refusing an empty runtime path" >&2; exit 1 ;; esac
while [ "$RUNDIR" != / ] && [ "${RUNDIR%/}" != "$RUNDIR" ]; do RUNDIR=${RUNDIR%/}; done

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

path_present() { [ -e "$1" ] || [ -L "$1" ]; }
ensure_runtime() {
    [ ! -L "$RUNDIR" ] || { echo "ERROR: Refusing symlink runtime directory: $RUNDIR" >&2; return 1; }
    if path_present "$RUNDIR"; then
        [ -d "$RUNDIR" ] || { echo "ERROR: Runtime path is not a directory: $RUNDIR" >&2; return 1; }
    else
        mkdir -p "$RUNDIR" || { echo "ERROR: Cannot create runtime directory: $RUNDIR" >&2; return 1; }
    fi
    [ ! -L "$RUNDIR" ] && [ -d "$RUNDIR" ] || { echo "ERROR: Runtime directory changed while securing it" >&2; return 1; }
    [ "$(file_uid "$RUNDIR")" = 0 ] || { echo "ERROR: Runtime directory is not root-owned: $RUNDIR" >&2; return 1; }
    chmod 700 "$RUNDIR" || { echo "ERROR: Cannot secure runtime directory: $RUNDIR" >&2; return 1; }
    [ "$(file_mode "$RUNDIR")" = 700 ] || { echo "ERROR: Runtime directory mode is not 0700: $RUNDIR" >&2; return 1; }

    WORKROOT="$RUNDIR/tmp"
    [ ! -L "$WORKROOT" ] || { echo "ERROR: Refusing symlink workspace directory: $WORKROOT" >&2; return 1; }
    if path_present "$WORKROOT"; then
        [ -d "$WORKROOT" ] || { echo "ERROR: Workspace path is not a directory: $WORKROOT" >&2; return 1; }
    else
        mkdir -p "$WORKROOT" || { echo "ERROR: Cannot create workspace directory: $WORKROOT" >&2; return 1; }
    fi
    [ ! -L "$WORKROOT" ] && [ -d "$WORKROOT" ] && [ "$(file_uid "$WORKROOT")" = 0 ] || {
        echo "ERROR: Workspace directory is not a root-owned real directory" >&2; return 1;
    }
    chmod 700 "$WORKROOT" || { echo "ERROR: Cannot secure workspace directory" >&2; return 1; }
    [ "$(file_mode "$WORKROOT")" = 700 ] || { echo "ERROR: Workspace directory mode is not 0700" >&2; return 1; }
}
prepare_lock() {
    _lock_dir=${LOCK%/*}
    [ "$_lock_dir" != "$LOCK" ] || _lock_dir=.
    [ -n "$_lock_dir" ] || _lock_dir=/
    mkdir -p "$_lock_dir" || return 1
    [ ! -L "$LOCK" ] || { echo "ERROR: Refusing symlink lock: $LOCK" >&2; return 1; }
    if path_present "$LOCK"; then
        [ -f "$LOCK" ] && [ "$(file_uid "$LOCK")" = 0 ] || {
            echo "ERROR: Lock is not a root-owned regular file" >&2; return 1;
        }
    else
        (umask 077; set -C; : > "$LOCK") 2>/dev/null || [ -f "$LOCK" ] || return 1
    fi
    [ ! -L "$LOCK" ] && [ -f "$LOCK" ] && [ "$(file_uid "$LOCK")" = 0 ] || return 1
    chmod 600 "$LOCK" || return 1
    [ "$(file_mode "$LOCK")" = 600 ] || return 1
    exec 9>>"$LOCK" || return 1
    [ ! -L "$LOCK" ] && [ "$(file_uid "$LOCK")" = 0 ] || return 1
    flock -n 9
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

port_busy() {
    netstat -lnt 2>/dev/null | grep -Fq ":$PORT " && return 0
    command -v ss >/dev/null 2>&1 && ss -lnt 2>/dev/null | grep -Fq ":$PORT " && return 0
    return 1
}

cleanup() {
    [ -n "$CFGPATH" ] || return 0
    used=0
    port_busy && used=1
    owner=""
    owner=$(netstat -lntp 2>/dev/null |
        awk -v p=":$PORT" '$6=="LISTEN" && $4 ~ (p "$") { split($7,a,"/"); print a[1]; exit }')

    found=""
    for p in /proc/[0-9]*; do
        [ -r "$p/cmdline" ] || continue
        grep -Fq "$CFGPATH" "$p/cmdline" 2>/dev/null || continue
        n=${p#/proc/}
        proxy_for_config "$n" "$CFGPATH" && found="$found $n"
    done

    if [ "$used" -eq 1 ]; then
        [ -n "$owner" ] || return 1
        case " $found " in
            *" $owner "*) ;;
            *) return 1 ;;
        esac
    fi

    for n in $found; do
        kill -TERM "$n" 2>/dev/null
    done

    i=0
    alive=0
    while [ "$i" -lt 8 ]; do
        alive=0
        for p in /proc/[0-9]*; do
            [ -r "$p/cmdline" ] || continue
            grep -Fq "$CFGPATH" "$p/cmdline" 2>/dev/null || continue
            n=${p#/proc/}
            proxy_for_config "$n" "$CFGPATH" && alive=1
        done
        used=0
        port_busy && used=1
        [ "$alive" -eq 0 ] && [ "$used" -eq 0 ] && break
        sleep 1
        i=$((i + 1))
    done

    if [ "$alive" -ne 0 ] || [ "$used" -ne 0 ]; then
        for n in $found; do kill -KILL "$n" 2>/dev/null; done
        i=0; alive=0; used=0
        while [ "$i" -lt 5 ]; do
            alive=0
            for p in /proc/[0-9]*; do
                [ -r "$p/cmdline" ] || continue
                n=${p#/proc/}
                proxy_for_config "$n" "$CFGPATH" && alive=1
            done
            used=0; port_busy && used=1
            [ "$alive" -eq 0 ] && [ "$used" -eq 0 ] && break
            sleep 1; i=$((i + 1))
        done
    fi
    [ "$alive" -eq 0 ] && [ "$used" -eq 0 ] || return 1
    [ -z "$CFGPATH" ] || rm -f "$CFGPATH" "$TMP/$FLAG"
}

on_exit() {
    cleanup >/dev/null 2>&1
    case "$WORK" in "$RUNDIR/tmp/pwbench-exit."*) rm -rf "$WORK" ;; esac
}
trap 'on_exit' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

ensure_runtime || exit 1
[ ! -L "$TMP" ] && [ -d "$TMP" ] && [ "$(file_uid "$TMP")" = 0 ] || {
    echo "ERROR: PassWall temporary directory is not a root-owned real directory: $TMP" >&2
    exit 5
}
prepare_lock || exit 3

WORK=$(mktemp -d "$RUNDIR/tmp/pwbench-exit.XXXXXX") || exit 5
chmod 700 "$WORK" || exit 5
[ ! -L "$WORK" ] && [ -d "$WORK" ] && [ "$(file_uid "$WORK")" = 0 ] &&
    [ "$(file_mode "$WORK")" = 700 ] || exit 5
FLAG="pwbench_exit_${NODE}_${WORK##*/}"
CFG="${FLAG}.json"
CFGPATH="${TMP}/${CFG}"
[ ! -L "$CFGPATH" ] || { echo "ERROR: Refusing symlink exit-IP config: $CFGPATH" >&2; exit 5; }
if path_present "$CFGPATH"; then
    [ -f "$CFGPATH" ] && [ "$(file_uid "$CFGPATH")" = 0 ] || exit 5
fi

port_busy && { echo "ERROR: exit-IP port $PORT is already in use" >&2; exit 4; }

# The service daemon must not inherit the lifecycle/PassWall lock descriptors.
( exec 7>&- 8>&- 9>&-; NO_REC_PROCESS=1 "$APPSH" run_socks \
    flag="$FLAG" node="$NODE" bind=127.0.0.1 \
    socks_port="$PORT" config_file="$CFG" ) >/dev/null 2>&1

[ -s "$CFGPATH" ] && [ ! -L "$CFGPATH" ] && [ -f "$CFGPATH" ] &&
    [ "$(file_uid "$CFGPATH")" = 0 ] || exit 5
chmod 600 "$CFGPATH" || exit 5

i=0
while [ "$i" -lt 10 ]; do
    port_busy && break
    sleep 1
    i=$((i + 1))
done
port_busy || exit 6

IP=$(curl -4 -fsS --connect-timeout 4 --max-time 12 \
    -x "socks5h://127.0.0.1:$PORT" https://api.ipify.org 2>/dev/null 7>&- 8>&- 9>&-)

printf '%s' "$IP" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' || exit 7
printf '%s' "$IP" | awk -F. '
    NF != 4 { exit 1 }
    { for (i = 1; i <= 4; i++) if ($i > 255) exit 1 }
    $1 == 0 || $1 == 10 || $1 == 127 || $1 >= 224 { exit 1 }
    $1 == 169 && $2 == 254 { exit 1 }
    $1 == 172 && $2 >= 16 && $2 <= 31 { exit 1 }
    $1 == 192 && $2 == 168 { exit 1 }
    $1 == 100 && $2 >= 64 && $2 <= 127 { exit 1 }
' || exit 7

cleanup || exit 8
rm -rf "$WORK"
WORK=""
trap - EXIT
printf '{"status":"ok","ip":"%s"}\n' "$IP"
