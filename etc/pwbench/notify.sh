#!/bin/sh
# Optional end-of-run Telegram / generic HTTPS webhook notification.
# Secrets stay in /etc/pwbench/notify.conf (mode 600) and never enter logs.
PATH=${PWB_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}
umask 077

BASE=${PWB_BASE:-/etc/pwbench}
CFG="$BASE/notify.conf"
RUN_ID=${1:-}
RUNDIR=${PWB_RUN:-/tmp/pwbench}
RESULTS="$BASE/results"

case "$RUN_ID" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]) ;;
    *) exit 2 ;;
esac
[ -f "$CFG" ] && [ ! -L "$CFG" ] || exit 0
getv() { sed -n "s/^$1=//p" "$CFG" | head -n 1; }
[ "$(getv enabled)" = 1 ] || exit 0
TYPE=$(getv type)
TOKEN=$(getv token)
CHAT_ID=$(getv chat_id)
URL=$(getv url)
PROXY_PORT=$(getv proxy_port)

case "$TYPE" in telegram|webhook) ;; *) exit 0 ;; esac
case "$PROXY_PORT" in ''|0) PROXY_PORT=0 ;; *[!0-9]*) PROXY_PORT=0 ;; esac
[ "$PROXY_PORT" -le 65535 ] 2>/dev/null || PROXY_PORT=0

META="$RESULTS/$RUN_ID.meta"
QUICK="$RESULTS/$RUN_ID.quick.tsv"
FULL="$RESULTS/$RUN_ID.full.tsv"
[ -f "$META" ] && [ ! -L "$META" ] || exit 0
ROUTER=$(sed -n 's/^router=//p' "$META" | head -n 1)
BEST=$(sed -n 's/^best=//p' "$META" | head -n 1)
SCORE=$(sed -n 's/^best_score=//p' "$META" | head -n 1)
TESTED=$(sed -n 's/^tested=//p' "$META" | head -n 1)
[ -n "$ROUTER" ] || ROUTER=unknown
[ -n "$BEST" ] || BEST=—
[ -n "$SCORE" ] || SCORE=0
[ -n "$TESTED" ] || TESTED=0
DEAD=$(awk -F '\t' 'FNR>1 && ($6=="DEAD" || $6=="START_FAIL") {dead[$1]=1} END {for (id in dead) n++; print n+0}' \
    "$QUICK" "$RESULTS/$RUN_ID.mid.tsv" "$FULL" 2>/dev/null)
AVG_DOWN=0
if [ -f "$FULL" ]; then
    AVG_DOWN=$(awk -F '\t' 'NR>1 && $6=="OK" && $16+0>0 {s+=$16; n++} END {if(n) printf "%.1f", s/n; else print "0"}' "$FULL")
fi

for cmd in id mktemp chmod mkdir rm awk sed head grep; do
    command -v "$cmd" >/dev/null 2>&1 || exit 1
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

WORK=""
cleanup() {
    case "$WORK" in "$RUNDIR/tmp/pwbench-notify."*) rm -rf "$WORK" ;; esac
}
# The notifier does not use these locks. Close inherited descriptors before it
# can create any child, including when the engine launches it in the background.
exec 7>&- 8>&- 9>&-
trap 'cleanup' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

ensure_runtime || exit 1
WORK=$(mktemp -d "$RUNDIR/tmp/pwbench-notify.XXXXXX") || exit 1
chmod 700 "$WORK" || exit 1
[ ! -L "$WORK" ] && [ -d "$WORK" ] && [ "$(file_uid "$WORK")" = 0 ] &&
    [ "$(file_mode "$WORK")" = 700 ] || exit 1
MSGFILE=$(mktemp "$WORK/message.XXXXXX") || exit 1
CURLCFG=$(mktemp "$WORK/curl.XXXXXX") || exit 1
chmod 600 "$MSGFILE" "$CURLCFG" || exit 1
printf 'pwbench %s | run %s\nBest: %s (score %s)\nAverage full download: %s Mbps\nDead/START_FAIL: %s | Tested: %s\n' \
    "$ROUTER" "$RUN_ID" "$BEST" "$SCORE" "$AVG_DOWN" "$DEAD" "$TESTED" > "$MSGFILE"

case "$TYPE" in
    telegram)
        case "$TOKEN" in ''|*[!A-Za-z0-9:_-]*) exit 0 ;; esac
        case "$CHAT_ID" in ''|*[!0-9-]*) exit 0 ;; esac
        printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TOKEN" >> "$CURLCFG"
        printf 'data-urlencode = "chat_id=%s"\n' "$CHAT_ID" >> "$CURLCFG"
        printf 'data-urlencode = "text@%s"\n' "$MSGFILE" >> "$CURLCFG"
        ;;
    webhook)
        case "$URL" in https://*) ;; *) exit 0 ;; esac
        printf "%s" "$URL" | grep -Eq "^https://[A-Za-z0-9:/?&._%+=~-]+$" || exit 0
        printf 'url = "%s"\n' "$URL" >> "$CURLCFG"
        printf 'request = "POST"\nheader = "Content-Type: text/plain; charset=utf-8"\n' >> "$CURLCFG"
        printf 'data-binary = "@%s"\n' "$MSGFILE" >> "$CURLCFG"
        case "$TOKEN" in '' ) ;; *[!A-Za-z0-9._~+:/=-]*) ;; *) printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" >> "$CURLCFG" ;; esac
        ;;
esac

[ "$PROXY_PORT" -gt 0 ] && printf 'proxy = "socks5h://127.0.0.1:%s"\n' "$PROXY_PORT" >> "$CURLCFG"
curl --config "$CURLCFG" --silent --show-error --fail --max-time 8 >/dev/null 2>&1 7>&- 8>&- 9>&-
exit $?
