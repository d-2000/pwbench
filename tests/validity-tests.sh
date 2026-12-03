#!/bin/sh
# Tests for run-level validity (D-021, D-022) and the node upload handling (D-023).
# No router, proxy or network needed: curl is mocked and the engine's validity block is evaluated in isolation.
set -eu
PKG=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/pwbench-validity.XXXXXX"); trap 'rm -rf "$T"' EXIT
n=0
ok() { n=$((n + 1)); echo "ok validity-$n - $1"; }
bad() { echo "FAIL: validity: $*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || bad "expected '$2', got '$1' ($3)"; }

. "$PKG/etc/pwbench/transfer-metrics.sh"
TAB=$(printf '\t')
HDR=$(printf 'node\tstage\tkind\trequested_bytes\tactual_bytes\tsamples\tpartial_samples\tinvalid_samples\tstreams_expected\tstreams_created\tspeed_files\twait_failures\tspawn_missing\taggregate_rc\treason\tvalues\taggregate_out\taggregate_err')
# row <node> <stage> <kind> <invalid_samples> <reason>
row() { printf '%s\t%s\t%s\t1000000\t2000000\t2\t0\t%s\t2\t2\t2\t0\t0\t0\t%s\t500000,500000\t8.00\tnone\n' "$1" "$2" "$3" "$4" "$5"; }

# ---- 1. classification of failed transfers --------------------------------------------------------------
D="$T/diag.tsv"
{
    echo "$HDR"
    row n1 mid down 0 none
    row n2 mid down 0 none
    row n3 mid down 1 curl_exit,speed_file_count          # slow node: timeout with partial bytes
    row n4 mid down 2 http,speed_file_count               # node answered with an error
    row n5 full up 3 upload_unconfirmed,speed_file_count  # whole payload sent, no final answer
    row n6 full down 1 wait_rc,speed_file_count           # a stream process died: measurement problem
    row n7 full down 1 spawn_missing,speed_file_count     # measurement problem
    row n8 full up 0 speed_file_count                     # unexplained: counted as measurement problem
    row n9 full down 2 curl_exit,sample_invalid           # sample_invalid is not a node-only cause
    row n10 quick down 1 curl_exit                        # not a transfer stage: ignored
} > "$D"
set -- $(pwb_speed_invalid_summary "$D")
eq "$1 $2 $3" "9 4 3" "rows measurement-bad node-side"
ok "node-side failures (curl_exit, http, upload_unconfirmed) are separated from measurement failures"

: > "$T/empty.tsv"
eq "$(pwb_speed_invalid_summary "$T/empty.tsv")" "0 0 0" "empty file"
eq "$(pwb_speed_invalid_summary "$T/missing.tsv")" "0 0 0" "missing file"
ok "an empty or missing diagnostics file yields zero counts"

# ---- 2. proportional penalty ----------------------------------------------------------------------------
eq "$(pwb_speed_penalty 100 0)" 0 "none bad"
eq "$(pwb_speed_penalty 0 0)" 0 "no rows"
eq "$(pwb_speed_penalty 100 1)" 2 "1 of 100"
eq "$(pwb_speed_penalty 75 2)" 4 "2 of 75"
eq "$(pwb_speed_penalty 1000 1)" 1 "minimum 1 when anything is bad"
eq "$(pwb_speed_penalty 40 10)" 35 "25% reaches the old maximum"
eq "$(pwb_speed_penalty 40 40)" 35 "capped at 35"
ok "the speed penalty grows with the share of broken measurements and is capped at 35"

# ---- 3. engine validity block (extracted from engine.sh and evaluated) ----------------------------------
awk '/^VALIDITY_FLAGS=""; SCORE=100/{p=1} p{print} /^if \[ "\$SCORE" -ge 80 \]/{exit}' "$PKG/etc/pwbench/engine.sh" > "$T/validity-block.sh"
[ -s "$T/validity-block.sh" ] || bad "validity block not found in engine.sh"
grep -Fq 'VALIDITY_CLASS=inconclusive' "$T/validity-block.sh" || bad "validity block extraction is incomplete"
printf 'node\tremarks\tproto\tengine\tstage\tstatus\tscore\tok\tprobes\tloss\tlat_min\tlat_avg\tlat_max\tjitter\tcold\tdown\n' > "$T/full.tsv"
printf 'a\t-\tvless\txray\tfull\tOK\t30.0\t3\t3\t0\t1\t1\t1\t0\t1\t20.0\n' >> "$T/full.tsv"
cp "$T/full.tsv" "$T/mid.tsv"

validity() { # tested dead unstable [mode]; diagnostics in $T/diag-use.tsv unless NODIAG=1
    ( WORK="$T/work"; mkdir -p "$WORK"
      if [ "${NODIAG:-0}" = 1 ]; then rm -f "$WORK/transfer-diagnostics.tsv"; else cp "$T/diag-use.tsv" "$WORK/transfer-diagnostics.tsv"; fi
      MODE=${4:-full}; TESTED=$1; C_DEAD=$2; C_UNST=$3; FULL_CNT=25; MID="${MID_FILE:-$T/mid.tsv}"; FULL="${FULL_FILE:-$T/full.tsv}"
      WAN_PAUSE_EVENTS=0; WAN_LIMITED_NODES=0; CPU_OVER85=0; CPU_SAMPLES=0; MEM_MIN=111404; TEMP_MAX=62.0
      RESOURCE_ACTION=none; WAN_CONFIDENCE=high; WAN_AWARE=1
      . "$T/validity-block.sh"
      printf '%s %s %s %s\n' "$VALIDITY_FLAGS" "$SCORE" "$VALIDITY_CLASS" "$VALIDITY_SCOPE" )
}

# the real 2.5.3-r4 home-router run: 100 nodes, 27 dead + 4 unstable, 6 slow mid downloads, 2 stalled full uploads
{
    echo "$HDR"
    i=0; while [ "$i" -lt 44 ]; do row ok$i mid down 0 none; i=$((i + 1)); done
    i=0; while [ "$i" -lt 6 ]; do row slow$i mid down 1 curl_exit,speed_file_count; i=$((i + 1)); done
    i=0; while [ "$i" -lt 23 ]; do row f$i full down 0 none; row f$i full up 0 none; i=$((i + 1)); done
    row s1 full down 0 none; row s1 full up 3 upload_unconfirmed,speed_file_count
    row s2 full down 0 none; row s2 full up 3 upload_unconfirmed,speed_file_count
} > "$T/diag-use.tsv"
set -- $(pwb_speed_invalid_summary "$T/diag-use.tsv")
eq "$1 $2 $3" "100 0 8" "real-run fixture counts"
eq "$(validity 100 27 4)" "none 100 valid comparative" "real run"
ok "the real r4 run (31% dead nodes, 6 slow downloads, 2 stalled uploads) is now valid instead of impaired (was 50)"

# dead/unstable nodes alone never lower validity and never raise the node flag
eq "$(validity 100 40 20)" "none 100 valid comparative" "60% dead"
case "$(validity 100 40 20)" in *node*) bad "node flag still reported" ;; esac
ok "dead or unstable nodes no longer set the node flag or deduct from the score"

# widespread failure still reports WAN trouble
eq "$(validity 100 80 0)" "wan 70 usable_with_caveats comparative" "wide failure"
ok "widespread failure (75% or more) still reports wan"

# one broken measurement: small proportional penalty
{ cat "$T/diag-use.tsv"; row bad1 full down 1 wait_rc,speed_file_count; } > "$T/diag-1.tsv"; cp "$T/diag-1.tsv" "$T/diag-use.tsv"
eq "$(validity 100 27 4)" "speed 98 valid comparative" "one of 101"
ok "a single broken measurement costs 2 points instead of the old flat 35"

# a quarter of the transfers broken reaches the full penalty
{ echo "$HDR"; i=0; while [ "$i" -lt 30 ]; do row g$i mid down 0 none; i=$((i + 1)); done
  i=0; while [ "$i" -lt 10 ]; do row h$i mid down 1 wait_rc,speed_file_count; i=$((i + 1)); done; } > "$T/diag-use.tsv"
eq "$(validity 50 0 0)" "speed 65 usable_with_caveats comparative" "25% broken"
ok "25% broken measurements still reach the full 35 point penalty"

# runs without a diagnostics file (older engines) fall back to counting speed-flagged rows
awk 'BEGIN { OFS = "\t"; for (i = 1; i <= 33; i++) f[i] = "0"; f[1] = "x"; f[34] = "speed"; for (i = 1; i <= 34; i++) printf "%s%s", f[i], (i < 34 ? OFS : "\n") }' > "$T/legacy.row"
{ cat "$T/mid.tsv"; cat "$T/legacy.row"; cat "$T/legacy.row"; cat "$T/legacy.row"; } > "$T/mid-legacy.tsv"
{ cat "$T/full.tsv"; } > "$T/full-legacy.tsv"
MID_FILE="$T/mid-legacy.tsv" FULL_FILE="$T/full-legacy.tsv" NODIAG=1 validity 10 0 0 > "$T/legacy.out"
eq "$(cat "$T/legacy.out")" "speed 65 usable_with_caveats comparative" "legacy fallback (3 of 5 rows flagged)"
ok "without diagnostics the old per-row speed flags are still counted (proportionally)"

# ---- 4. node upload handling in stream_run -------------------------------------------------------------
sed -n '/^stream_run() {/,/^}/p' "$PKG/etc/pwbench/worker.sh" > "$T/stream-run.sh"
[ -s "$T/stream-run.sh" ] || bad "stream_run not found in worker.sh"
grep -Fq -- "-H 'Expect:'" "$T/stream-run.sh" || bad "node upload does not disable Expect: 100-continue"
[ "$(grep -c 'Expect' "$T/stream-run.sh")" -eq 1 ] || bad "Expect override must appear exactly once"
grep 'Expect' "$T/stream-run.sh" | grep -Fq 'size_upload' || bad "Expect override is not on the upload command"
ok "node uploads disable Expect: 100-continue and downloads are untouched"

stream() { # kind bytes curl-output curl-rc  -> prints "<reason or none> <speed or none>"
    ( SLOT="$T/slot.$$.$1"; rm -rf "$SLOT"; mkdir -p "$SLOT"; CANCEL="$SLOT/cancel"; LIMIT=1; PAUSE_MAX_SEC=0
      TRANSFER_TIMEOUT=20; PORT=1; MOCK_OUT=$3; MOCK_RC=$4
      curl() { printf '%s' "$MOCK_OUT"; return "$MOCK_RC"; }
      . "$PKG/etc/pwbench/transfer-metrics.sh"; . "$T/stream-run.sh"
      stream_run 1 "$1" "$2" > /dev/null 2>&1 || true
      sd="$SLOT/transfer.$1.1"
      r=none; [ ! -s "$sd/reason" ] || r=$(cat "$sd/reason")
      s=none; [ ! -s "$sd/speed" ] || s=$(cat "$sd/speed")
      printf '%s %s' "$r" "$s" )
}
eq "$(stream up 2000000 '100 2000000 20.004' 28)" "upload_unconfirmed none" "payload sent, no final answer"
eq "$(stream up 2000000 '000 2000000 20.004' 28)" "upload_unconfirmed none" "code 000, payload sent"
eq "$(stream up 2000000 '100 500000 20.004' 28)" "curl_exit none" "only part of the payload sent"
eq "$(stream up 2000000 '502 2000000 3.000' 22)" "curl_exit none" "gateway error is a plain failure"
eq "$(stream up 2000000 '200 2000000 1.000' 0)" "none 2000000" "normal upload"
eq "$(stream down 1000000 '200 351431 20.008' 28)" "curl_exit none" "slow download timeout stays curl_exit"
ok "a fully sent but unanswered upload is upload_unconfirmed; every other failure keeps its old reason and speeds are never invented"

echo "validity tests passed: $n"
