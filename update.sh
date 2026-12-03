#!/bin/sh
# pwbench updater - installs or updates pwbench on the router straight from GitHub.
#
#   sh update.sh                 check GitHub, show what changes, ask, then install
#   sh update.sh --check         only report whether an update is available
#   sh update.sh --yes           no question (needed when not run from a terminal)
#   sh update.sh --ref <ref>     branch, tag or full commit id (default: the repository's default branch)
#   sh update.sh --file <tar.gz> install from a tarball you copied to the router yourself
#   sh update.sh --proxy <url>   curl proxy, e.g. socks5h://127.0.0.1:1080
#   sh update.sh --force         reinstall even if this exact version is already installed
#
# It only downloads and unpacks the repository, checks it, and then runs the package's own install.sh, which
# stops a running benchmark, backs up every file it replaces (rollback.sh restores them) and keeps config,
# wan.conf, notify.conf and profiles. Nothing is started and the cron schedule is unchanged.
set -eu
umask 022
PATH=${PWB_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}

REPO=${PWB_UPDATE_REPO:-d-2000/pwbench}
REF=${PWB_UPDATE_REF:-HEAD}
BASE=${PWB_BASE:-/etc/pwbench}
PROXY=${PWB_UPDATE_PROXY:-}
FILE=''
CHECK=0; YES=0; FORCE=0
WORK=''

say() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
cleanup() { [ -z "$WORK" ] || rm -rf "$WORK"; }
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Accept y/yes in any case. Terminals and SSH clients may append CR or spaces to the line, so keep letters only.
is_yes() {
    _a=$(printf '%s' "$1" | tr -cd 'A-Za-z' | tr 'A-Z' 'a-z')
    [ "$_a" = y ] || [ "$_a" = yes ]
}

usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; }

while [ "$#" -gt 0 ]; do
    case "$1" in
        --check) CHECK=1 ;;
        --yes|-y) YES=1 ;;
        --force) FORCE=1 ;;
        --ref) [ "$#" -ge 2 ] || die "--ref needs a value"; REF=$2; shift ;;
        --file) [ "$#" -ge 2 ] || die "--file needs a path"; FILE=$2; shift ;;
        --proxy) [ "$#" -ge 2 ] || die "--proxy needs a URL"; PROXY=$2; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1 (try --help)" ;;
    esac
    shift
done

case "$REF" in ''|*[!A-Za-z0-9._/-]*|-*) die "invalid --ref (letters, digits, . _ - / only)" ;; esac
case "$REPO" in */*) ;; *) die "invalid repository: $REPO" ;; esac
case "$REPO" in *[!A-Za-z0-9._/-]*) die "invalid repository: $REPO" ;; esac
case "$BASE" in /*) ;; *) die "PWB_BASE must be an absolute path" ;; esac

[ "$(id -u)" = 0 ] || die "run as root"
for cmd in tar mktemp awk sed grep sh cat cp mv rm mkdir chmod wc head ls date; do
    command -v "$cmd" >/dev/null 2>&1 || die "missing command: $cmd"
done
[ -n "$FILE" ] || command -v curl >/dev/null 2>&1 || die "curl is required (opkg/apk: curl ca-bundle)"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pwbench-update.XXXXXX") || die "cannot create a temporary directory"
chmod 700 "$WORK"
SRC="$WORK/src"; mkdir "$SRC"
TARBALL="$WORK/pwbench.tar.gz"

fetch() { # url output  (stdout of curl is the body when output is -)
    if [ -n "$PROXY" ]; then
        curl -fsSL --connect-timeout 15 --max-time 180 --retry 2 --max-filesize 20000000 -x "$PROXY" -o "$2" "$1"
    else
        curl -fsSL --connect-timeout 15 --max-time 180 --retry 2 --max-filesize 20000000 -o "$2" "$1"
    fi
}

read_kv() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }

CUR_VERSION=none
[ ! -s "$BASE/VERSION" ] || CUR_VERSION=$(head -n 1 "$BASE/VERSION")
LAST_SHA=$(read_kv "$BASE/update.last" sha)
[ -n "$LAST_SHA" ] || LAST_SHA=unknown

# ---- get the package ---------------------------------------------------------------------------------------
NEW_SHA=unknown
if [ -n "$FILE" ]; then
    [ -f "$FILE" ] || die "file not found: $FILE"
    cp "$FILE" "$TARBALL"
    say "Source: local file $FILE"
else
    URL="https://codeload.github.com/$REPO/tar.gz/$REF"
    say "Source: https://github.com/$REPO ($REF)"
    # Best effort: the commit id lets us tell "same version, newer commit" apart. Failure is not an error.
    SHA_FILE="$WORK/sha.txt"
    if fetch "https://api.github.com/repos/$REPO/commits/$REF" "$SHA_FILE.json" 2>/dev/null; then
        NEW_SHA=$(sed -n 's/^  "sha": "\([0-9a-f]\{40\}\)".*/\1/p' "$SHA_FILE.json" | head -n 1)
        [ -n "$NEW_SHA" ] || NEW_SHA=unknown
    fi
    fetch "$URL" "$TARBALL" || die "download failed. Check the router's internet access to github.com / codeload.github.com, install ca-bundle, or pass --proxy. You can also copy the tarball to the router and use --file."
fi
[ -s "$TARBALL" ] || die "empty download"
[ "$(wc -c < "$TARBALL")" -le 20000000 ] || die "package is unexpectedly large"

# ---- check and unpack --------------------------------------------------------------------------------------
tar -tzf "$TARBALL" > "$WORK/list.txt" 2>/dev/null || die "not a valid .tar.gz archive"
[ -s "$WORK/list.txt" ] || die "archive is empty"
if grep -Eq '(^/|(^|/)\.\.(/|$))' "$WORK/list.txt"; then die "archive contains unsafe paths"; fi
tar -xzf "$TARBALL" -C "$SRC" || die "unpack failed"
set -- "$SRC"/*
[ "$#" -eq 1 ] && [ -d "$1" ] || die "unexpected archive layout (expected one top-level folder)"
PKG=$1
for f in VERSION install.sh etc/pwbench/engine.sh etc/pwbench/worker.sh usr/lib/lua/luci/controller/pwbench.lua; do
    [ -f "$PKG/$f" ] || die "this is not a pwbench package (missing $f)"
done
sh -n "$PKG/install.sh" || die "install.sh has a syntax error"
NEW_VERSION=$(head -n 1 "$PKG/VERSION")
case "$NEW_VERSION" in ''|*[!A-Za-z0-9._-]*) die "invalid VERSION in the package" ;; esac
[ "${#NEW_VERSION}" -le 64 ] || die "invalid VERSION in the package"

say "Installed version : $CUR_VERSION"
say "Available version : $NEW_VERSION"
[ "$NEW_SHA" = unknown ] || say "Available commit  : $(printf '%.12s' "$NEW_SHA")"

UP_TO_DATE=0
if [ "$NEW_VERSION" = "$CUR_VERSION" ]; then
    if [ "$NEW_SHA" != unknown ] && [ "$LAST_SHA" != unknown ]; then
        [ "$NEW_SHA" != "$LAST_SHA" ] || UP_TO_DATE=1
    else
        UP_TO_DATE=1
    fi
fi
if [ "$UP_TO_DATE" -eq 1 ] && [ "$FORCE" -eq 0 ]; then
    say "UPDATE_AVAILABLE=no"
    say "Already up to date (use --force to reinstall)."
    exit 0
fi
say "UPDATE_AVAILABLE=yes"
[ "$CHECK" -eq 0 ] || exit 0

# ---- confirm and install -----------------------------------------------------------------------------------
if [ "$YES" -eq 0 ]; then
    [ -t 0 ] || die "not a terminal: add --yes to install without asking"
    printf 'Install %s now? A running benchmark is stopped, replaced files are backed up. [y/N] ' "$NEW_VERSION"
    read -r answer || answer=n
    is_yes "$answer" || {
        shown=$(printf '%s' "$answer" | tr -c '[:print:]' '?')
        say "Cancelled (answer received: '$shown'). Nothing was changed. Use --yes to skip the question."
        exit 0
    }
fi

say "Running the package installer..."
if ! sh "$PKG/install.sh"; then
    say "The installer reported an error. Files it had already replaced can be restored with: sh $BASE/rollback.sh" >&2
    exit 1
fi

# Keep the updater itself on the router (inside /etc/pwbench it survives sysupgrade) and remember what was installed.
if [ -f "$PKG/update.sh" ]; then
    tmp=$(mktemp "$BASE/.pwbench-update.XXXXXX") || die "cannot write to $BASE"
    cp "$PKG/update.sh" "$tmp"; chmod 755 "$tmp"; mv -f "$tmp" "$BASE/update.sh"
fi
tmp=$(mktemp "$BASE/.pwbench-update.XXXXXX") || die "cannot write to $BASE"
{
    echo "repo=$REPO"
    if [ -n "$FILE" ]; then echo "ref=file"; else echo "ref=$REF"; fi
    echo "sha=$NEW_SHA"
    echo "version=$NEW_VERSION"
    echo "installed=$(date +%Y-%m-%dT%H:%M:%S)"
} > "$tmp"
chmod 644 "$tmp"; mv -f "$tmp" "$BASE/update.last"
say "Done: pwbench $NEW_VERSION installed. Next time run: sh $BASE/update.sh"
