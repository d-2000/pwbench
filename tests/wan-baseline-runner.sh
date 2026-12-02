#!/bin/sh
# Standalone WAN Baseline runner integration tests; all network/system services are mocked.
set -eu
PKG=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/pwbench-wan-runner.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/base" "$T/run" "$T/bin" "$T/lock"
cp "$PKG/etc/pwbench/wan.sh" "$T/base/wan.sh"
cat > "$T/base/config" <<'CFG'
wan_headroom_pct=20
CFG
cat > "$T/base/wan.conf" <<'CFG'
provider=cloudflare
duration_s=5
retries=0
streams=2
max_mb_per_stream=10
max_total_s=30
ping_count=2
CFG
cat > "$T/bin/ubus" <<'MOCK'
#!/bin/sh
printf '{"up": true, "l3_device":"wan"}'
MOCK
cat > "$T/bin/jsonfilter" <<'MOCK'
#!/bin/sh
echo wan
MOCK
cat > "$T/bin/nslookup" <<'MOCK'
#!/bin/sh
echo 'Address: 192.0.2.55'
MOCK
cat > "$T/bin/ip" <<'MOCK'
#!/bin/sh
case "$*" in
  *'route get'*) [ "${MOCK_ROUTE_EMPTY:-0}" = 0 ] || exit 1; echo '192.0.2.55 dev wan src 192.0.2.2' ;;
  *'rule show'*) printf '0: from all lookup local\n32766: from all lookup main\n32767: from all lookup default\n' ;;
  *'route show table all'*) echo 'default via 192.0.2.1 dev wan' ;;
  *) exit 1 ;;
esac
MOCK
cat > "$T/bin/nft" <<'MOCK'
#!/bin/sh
cat <<'RULES'
table inet fw4 {
 chain output {
  type filter hook output priority filter; policy accept;
 }
}
RULES
MOCK
cat > "$T/bin/curl" <<'MOCK'
#!/bin/sh
case "$*" in
  *'%{time_connect}'*) echo 0.020 ;;
  *'%{http_code} %{size_download} %{time_total}'*) echo '200 10000000 5.0' ;;
  *'%{http_code} %{size_upload} %{time_total}'*) cat >/dev/null; echo '200 10000000 5.0' ;;
  *'%{http_code}'*) echo 200 ;;
  *) exit 7 ;;
esac
MOCK
chmod 755 "$T/bin"/*
run_baseline() {
  PWB_BASE="$T/base" PWB_RUN="$T/run" PWB_LIFECYCLE_LOCK="$T/lock/pwbench.lock" \
  PWB_PATH="$T/bin:/usr/bin:/bin" PATH="$T/bin:/usr/bin:/bin" \
    sh "$PKG/etc/pwbench/wan-baseline.sh" >/dev/null 2>&1
}
fail() { echo "FAIL: $*" >&2; exit 1; }
run_baseline || fail "standalone runner failed"
grep -Fqx 'state=complete' "$T/base/wan-baseline-report" || fail "success state missing"
grep -Fqx 'path=verified' "$T/base/wan-baseline-report" || fail "Direct Proof not reported"
grep -Eq '^down_mbps=[1-9]' "$T/base/wan-baseline-report" || fail "download result missing"
grep -Eq '^up_mbps=[1-9]' "$T/base/wan-baseline-report" || fail "upload result missing"
[ -s "$T/base/wan-baseline.last" ] || fail "verified cache missing"
grep -q 'manual-' "$T/base/wan-history.tsv" || fail "history row missing"
echo "ok - standalone Baseline creates report, verified cache, and history"
# Scheduler mode reuses a fresh cache after re-proving the route instead of transferring again.
rows_before=$(wc -l < "$T/base/wan-history.tsv" | tr -d ' ')
PWB_WAN_FORCE=0 run_baseline
grep -Fqx 'cached=1' "$T/base/wan-baseline-report" || fail "scheduler did not reuse fresh cache"
rows_after=$(wc -l < "$T/base/wan-history.tsv" | tr -d ' ')
[ "$rows_before" = "$rows_after" ] || fail "cache reuse created a duplicate history measurement"
echo "ok - scheduled Baseline reuses valid cache without duplicate measurement"
# Lifecycle lock must prevent a parallel standalone Baseline.
exec 8>>"$T/lock/pwbench.lock"
# Use the same real flock binary as the runner, not a parent test's mock.
PATH="$T/bin:/usr/bin:/bin" flock -n 8
run_baseline || true
grep -Fqx 'state=busy' "$T/base/wan-baseline-report" || fail "busy state not reported"
exec 8>&-
echo "ok - standalone Baseline respects shared lifecycle lock"
# A failed direct route is recorded rather than presented as a zero-speed success.
MOCK_ROUTE_EMPTY=1 run_baseline || true
grep -Fqx 'state=failed' "$T/base/wan-baseline-report" || fail "failed Baseline state missing"
grep -Fqx 'path=unverified' "$T/base/wan-baseline-report" || fail "failed Direct Proof missing"
echo "ok - failed Direct Proof is preserved in report"
