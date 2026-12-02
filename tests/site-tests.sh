#!/bin/sh
# Unit tests for the Gemini reachability classifier (site_gemini in worker.sh) with a mocked curl.
set -eu
PKG=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/pwbench-site.XXXXXX"); trap 'rm -rf "$T"' EXIT
n=0
ok() { n=$((n + 1)); echo "ok site-$n - $1"; }
bad() { echo "FAIL: site: $*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || bad "expected '$2', got '$1' ($3)"; }

sed -n '/^site_gemini() {/,/^}/p' "$PKG/etc/pwbench/worker.sh" > "$T/fn.sh"
[ -s "$T/fn.sh" ] || bad "site_gemini not found in worker.sh"
mkdir -p "$T/slot"
run() { # curl-status-line body
    ( SLOT="$T/slot"; PORT=1; NODE=node1; GEMINI_DIAG="$T/gemini.diag"; MOCK_OUT=$1; MOCK_BODY=$2
      curl() {
          while [ "$#" -gt 0 ]; do case "$1" in -o) of=$2; shift 2 ;; *) shift ;; esac; done
          printf '%s' "$MOCK_BODY" > "$of"; printf '%s' "$MOCK_OUT"
      }
      . "$T/fn.sh"; site_gemini )
}
: > "$T/gemini.diag"
eq "$(run '200 0.321 https://gemini.google.com/app' '<html>Gemini app shell</html>')" 321 "reachable"; ok "a normal 200 page counts as reachable and returns milliseconds"
eq "$(run '302 0.250 https://accounts.google.com/v3/signin' '<html>Sign in</html>')" 250 "login redirect"; ok "a final sign-in page counts as reachable"
eq "$(run '403 0.100 https://gemini.google.com/' 'Your client does not have permission to get URL / from this server.')" -1 "403"; ok "HTTP 403 is blocked"
grep -q 'node1	http_403' "$T/gemini.diag" || bad "403 reason not recorded"
eq "$(run '200 0.400 https://gemini.google.com/' 'Gemini isn’t available in your country right now')" -1 "curly apostrophe"; ok "a 200 region page with a curly apostrophe is blocked"
eq "$(run '200 0.400 https://gemini.google.com/' "Gemini isn't supported in your country yet")" -1 "straight apostrophe"; ok "a 200 region page with a straight apostrophe is blocked"
eq "$(run '200 0.400 https://ai.google.dev/gemini-api/docs/available-regions' 'Available regions')" -1 "regions url"; ok "a redirect to the available-regions page is blocked"
eq "$(run '000 0.000 ' '')" -1 "connect fail"; ok "a failed connection is blocked"
grep -q 'region_page' "$T/gemini.diag" && grep -q 'redirect' "$T/gemini.diag" || bad "reasons not recorded"
ok "reasons are recorded in the RAM diagnostic file"
echo "site tests passed: $n"
