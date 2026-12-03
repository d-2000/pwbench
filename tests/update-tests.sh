#!/bin/sh
# Tests for update.sh (GitHub installer/updater). No network: curl is mocked and the package's install.sh is a stub.
set -eu
PKG=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/pwbench-updtest.XXXXXX"); trap 'rm -rf "$T"' EXIT
n=0
ok() { n=$((n + 1)); echo "ok update-$n - $1"; }
bad() { echo "FAIL: update: $*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || bad "expected '$2', got '$1' ($3)"; }
UPD="$PKG/update.sh"
[ -f "$UPD" ] || bad "update.sh missing"
sh -n "$UPD" || bad "update.sh syntax"

BIN="$T/bin"; mkdir -p "$BIN" "$T/tmp"
printf '#!/bin/sh\n[ "${1:-}" = -u ] && echo 0 || /usr/bin/id "$@"\n' > "$BIN/id"; chmod 755 "$BIN/id"
cat > "$BIN/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MOCK_CURL_LOG"
out=''; url=''
while [ "$#" -gt 0 ]; do
    case "$1" in -o) out=$2; shift 2 ;; -x|--connect-timeout|--max-time|--retry|--max-filesize) shift 2 ;; -*) shift ;; *) url=$1; shift ;; esac
done
[ "${MOCK_CURL_FAIL:-0}" = 0 ] || exit 22
case "$url" in
    https://api.github.com/*)
        [ "${MOCK_NO_SHA:-0}" = 0 ] || exit 22
        printf '{\n  "sha": "%s",\n  "node_id": "x",\n  "commit": {\n    "tree": {\n      "sha": "ffffffffffffffffffffffffffffffffffffffff"\n    }\n  }\n}\n' "$MOCK_SHA" > "$out" ;;
    https://codeload.github.com/*) cp "$MOCK_TARBALL" "$out" ;;
    *) exit 6 ;;
esac
EOF
chmod 755 "$BIN/curl"

# a minimal fake package whose installer only leaves a marker
mkpkg() { # version outfile [omit-file]
    d="$T/build.$$"; rm -rf "$d"; mkdir -p "$d/pwbench-main/etc/pwbench" "$d/pwbench-main/usr/lib/lua/luci/controller"
    printf '%s\n' "$1" > "$d/pwbench-main/VERSION"
    printf '#!/bin/sh\nprintf "%%s\\n" "$(cat "$(dirname "$0")/VERSION")" >> "$PWB_TEST_MARK"\n[ "${MOCK_INSTALL_FAIL:-0}" = 0 ]\n' > "$d/pwbench-main/install.sh"
    : > "$d/pwbench-main/etc/pwbench/engine.sh"; : > "$d/pwbench-main/etc/pwbench/worker.sh"
    : > "$d/pwbench-main/usr/lib/lua/luci/controller/pwbench.lua"
    cp "$UPD" "$d/pwbench-main/update.sh"
    [ -z "${3:-}" ] || rm -f "$d/pwbench-main/$3"
    tar -czf "$2" -C "$d" pwbench-main
}
mkpkg 2.5.3-r5 "$T/v5.tar.gz"
mkpkg 2.5.3-r6 "$T/v6.tar.gz"

export MOCK_CURL_LOG="$T/curl.log" PWB_TEST_MARK="$T/marks" TMPDIR="$T/tmp" PWB_BASE="$T/etc/pwbench"
mkdir -p "$PWB_BASE"; : > "$PWB_TEST_MARK"
upd() { PATH="$BIN:/usr/bin:/bin" PWB_PATH="$BIN:/usr/bin:/bin" sh "$UPD" "$@"; }
leftovers() { ls "$T/tmp" | wc -l | tr -d ' '; }

# 1. first install from GitHub
export MOCK_TARBALL="$T/v5.tar.gz" MOCK_SHA=1111111111111111111111111111111111111111
: > "$MOCK_CURL_LOG"
upd --yes > "$T/out1" 2>&1 || { cat "$T/out1" >&2; bad "first install failed"; }
eq "$(cat "$PWB_TEST_MARK")" "2.5.3-r5" "installer ran once"
[ -x "$PWB_BASE/update.sh" ] || bad "updater was not kept in the base directory"
eq "$(sed -n 's/^sha=//p' "$PWB_BASE/update.last")" "$MOCK_SHA" "sha recorded"
eq "$(sed -n 's/^version=//p' "$PWB_BASE/update.last")" "2.5.3-r5" "version recorded"
grep -q 'codeload.github.com/d-2000/pwbench/tar.gz/HEAD' "$MOCK_CURL_LOG" || bad "default repository/ref not used"
eq "$(leftovers)" 0 "temp dir removed"
ok "first install downloads the default branch, runs the package installer and records what was installed"

# the installed pwbench VERSION would normally come from install.sh; emulate it for the next comparisons
printf '2.5.3-r5\n' > "$PWB_BASE/VERSION"

# 2. same version and same commit: nothing to do
: > "$PWB_TEST_MARK"
upd --yes > "$T/out2" 2>&1 || bad "up-to-date run failed"
grep -q 'UPDATE_AVAILABLE=no' "$T/out2" || bad "not reported as up to date"
eq "$(cat "$PWB_TEST_MARK")" "" "installer must not run"
ok "an identical version and commit is reported as up to date and not reinstalled"

# 3. same version, newer commit: update
export MOCK_SHA=2222222222222222222222222222222222222222
upd --yes > "$T/out3" 2>&1 || bad "same-version newer-commit run failed"
eq "$(cat "$PWB_TEST_MARK")" "2.5.3-r5" "installer ran for a newer commit"
eq "$(sed -n 's/^sha=//p' "$PWB_BASE/update.last")" "$MOCK_SHA" "sha updated"
ok "a newer commit with the same VERSION is installed"

# 4. --check never installs
export MOCK_TARBALL="$T/v6.tar.gz"; : > "$PWB_TEST_MARK"
upd --check > "$T/out4" 2>&1 || bad "--check failed"
grep -q 'UPDATE_AVAILABLE=yes' "$T/out4" || bad "--check did not report the update"
eq "$(cat "$PWB_TEST_MARK")" "" "--check must not install"
eq "$(sed -n 's/^version=//p' "$PWB_BASE/update.last")" "2.5.3-r5" "--check must not touch update.last"
ok "--check reports an available update without installing"

# 5. a new version installs and --ref / --proxy are passed through
: > "$MOCK_CURL_LOG"
upd --yes --ref v2.6.0 --proxy socks5h://127.0.0.1:1080 > "$T/out5" 2>&1 || { cat "$T/out5" >&2; bad "ref/proxy run failed"; }
eq "$(cat "$PWB_TEST_MARK")" "2.5.3-r6" "new version installed"
grep -q 'tar.gz/v2.6.0' "$MOCK_CURL_LOG" || bad "--ref not used"
grep -q -- '-x socks5h://127.0.0.1:1080' "$MOCK_CURL_LOG" || bad "--proxy not used"
ok "--ref and --proxy are honoured"
printf '2.5.3-r6\n' > "$PWB_BASE/VERSION"

# 6. no terminal and no --yes: refuse
printf '2.5.3-r5\n' > "$PWB_BASE/VERSION"; : > "$PWB_TEST_MARK"
if upd < /dev/null > "$T/out6" 2>&1; then bad "installed without --yes on a non-terminal"; fi
grep -q 'add --yes' "$T/out6" || bad "missing --yes hint"
eq "$(cat "$PWB_TEST_MARK")" "" "no install without confirmation"
ok "without a terminal the updater refuses to install unless --yes is given"

# 7. failures leave everything untouched
before=$(cat "$PWB_BASE/update.last")
MOCK_CURL_FAIL=1 upd --yes > "$T/out7" 2>&1 && bad "download failure was ignored"
grep -q 'download failed' "$T/out7" || bad "download failure not explained"
eq "$(cat "$PWB_BASE/update.last")" "$before" "update.last unchanged after download failure"
eq "$(leftovers)" 0 "temp dir removed after failure"
ok "a failed download changes nothing and leaves no temporary files"

MOCK_INSTALL_FAIL=1 upd --yes > "$T/out8" 2>&1 && bad "installer failure was ignored"
grep -q 'rollback.sh' "$T/out8" || bad "no rollback hint after installer failure"
eq "$(cat "$PWB_BASE/update.last")" "$before" "update.last unchanged after installer failure"
ok "an installer failure is reported with the rollback command and is not recorded as installed"

# 8. bad archives are rejected before anything runs
: > "$PWB_TEST_MARK"
mkpkg 2.5.3-r7 "$T/nover.tar.gz" VERSION
MOCK_TARBALL="$T/nover.tar.gz" upd --yes > "$T/out9" 2>&1 && bad "package without VERSION accepted"
printf 'not an archive' > "$T/junk.tar.gz"
MOCK_TARBALL="$T/junk.tar.gz" upd --yes > "$T/out10" 2>&1 && bad "junk archive accepted"
mkdir -p "$T/evil/x"; printf 'x' > "$T/evil/x/f"
tar -czf "$T/evil.tar.gz" -C "$T/evil" --transform 's,^x/,../,' x/f >/dev/null 2>&1 || tar -czf "$T/evil.tar.gz" -C "$T/evil" x >/dev/null 2>&1
if tar -tzf "$T/evil.tar.gz" 2>/dev/null | grep -q '\.\.'; then
    MOCK_TARBALL="$T/evil.tar.gz" upd --yes > "$T/out11" 2>&1 && bad "path traversal accepted"
    grep -q 'unsafe paths' "$T/out11" || bad "traversal not named"
fi
eq "$(cat "$PWB_TEST_MARK")" "" "no installer ran for bad archives"
eq "$(leftovers)" 0 "temp dir removed after rejection"
ok "archives without VERSION, junk files and path-traversal archives are rejected before anything is installed"

# 9. offline install from a local tarball (no curl needed)
: > "$MOCK_CURL_LOG"; : > "$PWB_TEST_MARK"; printf '2.5.3-r5\n' > "$PWB_BASE/VERSION"
upd --yes --file "$T/v6.tar.gz" > "$T/out12" 2>&1 || { cat "$T/out12" >&2; bad "--file install failed"; }
eq "$(cat "$PWB_TEST_MARK")" "2.5.3-r6" "installed from file"
eq "$(cat "$MOCK_CURL_LOG")" "" "no network used with --file"
eq "$(sed -n 's/^ref=//p' "$PWB_BASE/update.last")" "file" "ref recorded as file"
ok "--file installs a tarball copied to the router without any network access"

# 10. input validation
upd --ref 'main;rm' --yes > "$T/out13" 2>&1 && bad "unsafe ref accepted"
upd --bogus > "$T/out14" 2>&1 && bad "unknown option accepted"
ok "unsafe refs and unknown options are rejected"

# 11. no commit id available: fall back to comparing VERSION only
export MOCK_NO_SHA=1 MOCK_TARBALL="$T/v6.tar.gz"; printf '2.5.3-r6\n' > "$PWB_BASE/VERSION"; : > "$PWB_TEST_MARK"
upd --yes > "$T/out15" 2>&1 || bad "run without commit id failed"
grep -q 'UPDATE_AVAILABLE=no' "$T/out15" || bad "same version without commit id should be up to date"
unset MOCK_NO_SHA
ok "when the GitHub API is unreachable the updater still works and compares versions"

# 12. the confirmation answer tolerates CR, spaces and case (a real router rejected a plain "y")
sed -n '/^is_yes() {/,/^}/p' "$UPD" > "$T/is-yes.sh"; [ -s "$T/is-yes.sh" ] || bad "is_yes not found"
. "$T/is-yes.sh"
for a in y Y yes YES Yes " y " "$(printf 'y\r')" "$(printf 'yes\r')" "$(printf '\ty')"; do is_yes "$a" || bad "'$a' should be accepted"; done
for a in n N no "" " " "$(printf '\r')" yy yep nope "y n"; do ! is_yes "$a" || bad "'$a' should be refused"; done
ok "the confirmation accepts y/yes with stray CR, spaces or capitals and refuses everything else"

echo "update tests passed: $n"
