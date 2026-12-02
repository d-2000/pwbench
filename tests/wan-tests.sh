#!/bin/sh
# WAN library and admission tests (2.5). Mock curl/nft/sysfs; no router or network needed.
set -eu
unset PWB_WAN_CONF PWB_WAN_MIN_SECS
PKG=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/pwbench-wan.XXXXXX"); trap 'rm -rf "$T"' EXIT
N=0; ok() { N=$((N + 1)); echo "ok wan-$N - $*"; }
bad() { echo "FAIL: wan: $*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || bad "expected '$2', got '$1' ($3)"; }
mkdir -p "$T/bin" "$T/sys/wan/statistics"
echo 1000 > "$T/sys/wan/statistics/rx_bytes"; echo 1000 > "$T/sys/wan/statistics/tx_bytes"
cat > "$T/bin/curl" <<'M'
#!/bin/sh
url=""; for a; do url=$a; done
W=$MOCK_SYS/wan/statistics
bump() { while ! mkdir "$W/lock" 2>/dev/null; do sleep 0.01; done; echo $(( $(cat "$W/$1") + $2 )) > "$W/$1"; rmdir "$W/lock"; }
case "$*" in
 *"-X POST"*) cat >/dev/null; sleep 1; b=6250000; echo "${MOCK_UPCODE:-200} $b 4.000"; bump tx_bytes $b; exit 28 ;;
 *"%{http_code} %{size_download}"*) sleep 1; b=12500000; echo "${MOCK_DOWNCODE:-200} $b 4.000"; bump rx_bytes $(( b + ${MOCK_EXTRA:-0} )); exit 28 ;;
 *"%{http_code} %{size_upload}"*) cat >/dev/null; sleep 1; b=6250000; echo "${MOCK_UPCODE:-200} $b 4.000"; bump tx_bytes $b; exit 28 ;;
 *"%{http_code}"*) [ "${MOCK_PROBE_FAIL:-0}" = 0 ] || { echo 000; exit 7; }; echo 200; exit 0 ;;
 *"%{time_connect}"*) echo "0.020"; exit 0 ;;
esac
case "$url" in
 *__down?bytes=0|*/empty.php|*/) exit 0 ;;
esac
exit 1
M
cat > "$T/bin/nft" <<'M'
#!/bin/sh
cat <<'RULES'
table inet passwall2 {
  chain mangle_output {
    type route hook output priority mangle - 1; policy accept;
    meta skgid 9912 counter return comment "PSW2_DIRECT"
  }
}
RULES
if [ "${MOCK_NFT_FW4:-0}" = 1 ]; then
cat <<'RULES'
table inet fw4 {
 chain output {
  type filter hook output priority filter; policy accept;
  oif "lo" accept
  ct state vmap { established : accept, related : accept }
  oifname "br-lan" jump output_lan
  oifname "wan" jump output_wan
 }
 chain output_lan { jump accept_to_lan }
 chain output_wan { jump accept_to_wan }
 chain accept_to_lan { accept }
 chain accept_to_wan {
RULES
    if [ "${MOCK_NFT_NESTED_BAD:-0}" = 1 ]; then echo '  meta oif set "lo"'; else echo '  accept'; fi
    echo ' }'
    echo '}'
fi
[ -z "${MOCK_HIJACK:-}" ] || echo 'table inet x {
 chain out {
  type route hook output priority mangle - 1;
  jump PSW2_OUTPUT_MANGLE
 }
}'
[ "${MOCK_NFT_MARK_HOOK:-0}" != 1 ] || echo 'table inet x {
 chain extra_out { type route hook output priority mangle; meta mark set 0x1; }
}'
[ "${MOCK_NFT_OIFNAME_SET:-0}" != 1 ] || echo 'table inet x {
 chain extra_oif_out { type route hook output priority mangle; meta oifname set "lo"; }
}'
[ "${MOCK_NFT_UNKNOWN_DOT:-0}" != 1 ] || echo 'table inet x {
 chain extra_unknown_out { type route hook output priority mangle; jump chain.with.dot; }
}'
[ "${MOCK_NFT_VMAP_NAMED:-0}" != 1 ] || echo 'table inet x {
 chain extra_vmap_out { type route hook output priority mangle; meta l4proto vmap @output_verdicts; }
}'
if [ "${MOCK_NFT_ROUTER_LAYOUT:-0}" = 1 ]; then
cat <<'RULES'
table inet fw4 {
 chain output { type filter hook output priority filter; policy accept;
  oif "lo" accept
  ct state vmap { established : accept, related : accept }
  oifname "br-lan" jump output_lan
  oifname "wan" jump output_wan
 }
 chain output_lan { jump accept_to_lan }
 chain output_wan { jump accept_to_wan }
 chain accept_to_lan { accept }
 chain accept_to_wan { oifname "wan" accept }
}
table inet passwall2 {
 chain mangle_output { type route hook output priority mangle - 1; policy accept;
  meta skgid 9912 return comment "PSW2_DIRECT"
 }
 chain nat_output { type nat hook output priority filter - 1; policy accept;
  meta skgid 9912 return comment "PSW2_DIRECT"
 }
 chain PSW2_OUTPUT_MANGLE { meta mark set 0x50535732 }
 chain PSW2_OUTPUT_NAT { tcp dport 80 redirect to :2001 }
 chain mangle_prerouting { type filter hook prerouting priority mangle - 1; policy accept;
  jump PSW2_MANGLE
 }
 chain dstnat { type nat hook prerouting priority dstnat - 1; policy accept;
  jump PSW2_NAT
 }
 chain PSW2_MANGLE { meta mark set 0x50535732; tproxy to :2001 }
 chain PSW2_NAT { tcp dport 80 redirect to :2001 }
}
RULES
if [ "${MOCK_NFT_REACHABLE_PSW2_HELPER:-0}" = 1 ]; then
cat <<'RULES'
table inet extra {
 chain output_extra { type route hook output priority mangle; jump PSW2_OUTPUT_MANGLE }
}
RULES
fi
fi
M
cat > "$T/bin/iptables-save" <<'M'
#!/bin/sh
case "${MOCK_IPT_MODE:-safe}" in
 safe)
cat <<'RULES'
*filter
:OUTPUT ACCEPT [0:0]
:pwbench_out - [0:0]
-A OUTPUT -j pwbench_out
-A pwbench_out -j ACCEPT
COMMIT
RULES
;;
direct_mark)
cat <<'RULES'
*mangle
:OUTPUT ACCEPT [0:0]
-A OUTPUT -j MARK --set-xmark 0x1/0xffffffff
COMMIT
RULES
;;
nested_mark)
cat <<'RULES'
*mangle
:OUTPUT ACCEPT [0:0]
:route_helper - [0:0]
-A OUTPUT -j route_helper
-A route_helper -j CONNMARK --set-mark 0x1
COMMIT
RULES
;;
flowoffload)
cat <<'RULES'
*filter
:OUTPUT ACCEPT [0:0]
-A OUTPUT -j FLOWOFFLOAD
COMMIT
RULES
;;
unknown_jump)
cat <<'RULES'
*filter
:OUTPUT ACCEPT [0:0]
-A OUTPUT -j missing_output_chain
COMMIT
RULES
;;
empty)
;;
legacy_warning)
echo '# Warning: iptables-legacy tables present, use iptables-legacy-save to see them'
;;
no_output)
cat <<'RULES'
*filter
:INPUT ACCEPT [0:0]
:FORWARD ACCEPT [0:0]
COMMIT
RULES
;;
esac
M
# route lookup: own mock, so the result never depends on an "ip" found elsewhere in PATH
cat > "$T/bin/ip" <<'M'
#!/bin/sh
case "$*" in
 *"route get"*)
   [ -z "${MOCK_ROUTE_EMPTY:-}" ] || exit 1
   echo "1.1.1.1 dev ${MOCK_ROUTE_DEV:-wan} src 192.0.2.2 uid 0" ;;
 *"rule show"*)
   echo '0: from all lookup local'
   [ -z "${MOCK_RULE_EXTRA:-}" ] || echo '100: from all fwmark 0x1 lookup 100'
   [ "${MOCK_PASSWALL_RULE:-0}" != 1 ] || echo '999: from all fwmark 0x50535732 lookup 999'
   [ "${MOCK_RULE_BAD_PRIORITY:-0}" != 1 ] || echo '0: from all fwmark 0x1 lookup 100'
   [ "${MOCK_RULE_REUSE_PRIORITY:-0}" != 1 ] || echo '999: from all lookup main'
   echo '32766: from all lookup main'
   echo '32767: from all lookup default' ;;
 *"route show table all"*)
   echo 'default via 192.0.2.1 dev wan table main'
   echo '192.0.2.0/24 dev wan table main'
   if [ "${MOCK_PASSWALL_RULE:-0}" = 1 ] && [ "${MOCK_PASSWALL_BAD_TABLE:-0}" != 1 ]; then
       echo 'local default dev lo table 999 scope host'
   fi
   [ "${MOCK_PASSWALL_BAD_TABLE:-0}" != 1 ] || echo 'default via 127.0.0.1 dev lo table 999'
   ;;
 *) exit 1 ;;
esac
M
cat > "$T/bin/nslookup" <<'M'
#!/bin/sh
echo "Name: $1"
echo 'Address: 192.0.2.55'
M
chmod +x "$T/bin/curl" "$T/bin/nft" "$T/bin/iptables-save" "$T/bin/ip" "$T/bin/nslookup"
cat > "$T/env.sh" <<M
set +e   # the engine does not run under errexit; keep the library faithful to production
BASE=$T; WORK=$T; QUICK=$T/q.tsv; CANCEL=$T/cancel; WAN_PROBE_IP=1.1.1.1; WAN_AWARE=1
TRACE_URL=https://example.invalid/cdn-cgi/trace; WAN_HEADROOM=20; WAN_KNOWN=\${KNOWN:-0}
PWB_SYS_NET=$T/sys; MOCK_SYS=$T/sys; export MOCK_SYS; PATH=$T/bin:\$PATH
now_ms() { awk '{printf "%.0f",\$1*1000}' /proc/uptime; }
log() { :; }
detect_wan_device() { [ -z "\${MOCK_NO_WAN:-}" ] || return 1; echo "\${MOCK_WAN_DEVICE:-wan}"; }
. $PKG/etc/pwbench/wan.sh
M
printf 'node\n' > "$T/q.tsv"; printf 'provider=cloudflare\nduration_s=5\nstreams=3\nretries=1\n' > "$T/wan.conf"
run() { ( . "$T/env.sh"; PWB_WAN_FORCE=1; wan_baseline;  wan_compute_caps; echo "$WAN_BASE_STATE $WAN_PATH $WAN_BASE_CONT $WAN_BASE_ATTEMPTS $WAN_DOWN_CAP $WAN_UP_CAP $WAN_SOURCE $WAN_CONFIDENCE" ); }

runx() { ( export "$@"; run ); }
run_probe() { ( export "$@"; . "$T/env.sh"; wan_baseline; echo "$WAN_BASE_STATE $WAN_PATH $WAN_PROBE_OK $WAN_PATH_NOTE" ); }
eq "$(run)" "measured verified 0 1 60.00 30.00 baseline high" "clean verified baseline: caps = measured x (1-headroom), per direction"; ok "verified baseline gives separate download/upload caps"
eq "$(runx MOCK_EXTRA=8000000 | cut -d' ' -f1-4)" "measured verified 1 1" "contaminated"; ok "other traffic marks the baseline contaminated without automatic retry"
eq "$(runx MOCK_HIJACK=1 | cut -d' ' -f1-2,5-7)" "not_run unverified 0 0 none" "hijack"; ok "possible output-hook diversion leaves the path unverified and gives no cap"
eq "$(runx MOCK_HIJACK=1 KNOWN=100 | cut -d' ' -f5-7)" "0 0 none" "legacy known ignored"; ok "legacy persistent wan_known_mbps is ignored; only run-scoped override is accepted"

# Direct proof must fail closed on missing WAN, missing route output, or extra policy rules.
eq "$(runx MOCK_NO_WAN=1 | cut -d' ' -f1-2,5-7)" "not_run unverified 0 0 none" "no WAN"; ok "missing logical WAN is unverified and does not probe"
eq "$(runx MOCK_ROUTE_EMPTY=1 | cut -d' ' -f1-2,5-7)" "not_run unverified 0 0 none" "route empty"; ok "empty/failed route lookup cannot become verified"
eq "$(runx MOCK_RULE_EXTRA=1 | cut -d' ' -f1-2,5-7)" "not_run unverified 0 0 none" "policy rule"; ok "additional policy routing rule keeps direct proof unverified"
eq "$(runx MOCK_PASSWALL_RULE=1 | cut -d' ' -f1-2,5-7)" "measured verified 60.00 30.00 baseline" "PassWall2 exact rule"; ok "exact PassWall2 fwmark rule is allowed only with its loopback sink route"
eq "$(runx MOCK_PASSWALL_RULE=1 MOCK_PASSWALL_BAD_TABLE=1 | cut -d' ' -f1-2,5-7)" "not_run unverified 0 0 none" "PassWall2 wrong table"; ok "PassWall2 fwmark rule with a mismatched or extra table-999 route fails closed"
eq "$(runx MOCK_RULE_REUSE_PRIORITY=1 | cut -d' ' -f1-2,5-7)" "not_run unverified 0 0 none" "priority reuse"; ok "an unrelated rule reusing the PassWall2 priority is rejected"
eq "$(runx MOCK_NFT_FW4=1 | cut -d' ' -f1-2,5-7)" "measured verified 60.00 30.00 baseline" "fw4 dispatch"; ok "ordinary fw4 output dispatch and safe nested chains are accepted"
eq "$(runx MOCK_NFT_ROUTER_LAYOUT=1 | cut -d' ' -f1-2,5-7)" "measured verified 60.00 30.00 baseline" "router output layout"; ok "router layout accepts active fw4 dispatch while ignoring unreferenced PassWall2 helpers and prerouting rules"
eq "$(runx MOCK_NFT_ROUTER_LAYOUT=1 MOCK_NFT_REACHABLE_PSW2_HELPER=1 | cut -d' ' -f1-2,5-7)" "not_run unverified 0 0 none" "reachable PSW2 helper"; ok "PassWall2 helper with mark/redirect is rejected if it becomes reachable from output"
eq "$(runx MOCK_NFT_FW4=1 MOCK_NFT_NESTED_BAD=1 | cut -d' ' -f1-2,5-7)" "not_run unverified 0 0 none" "nested diversion"; ok "a diversion nested below fw4 output_wan is rejected"
eq "$(runx MOCK_NFT_MARK_HOOK=1 | cut -d' ' -f1-2,5-7)" "not_run unverified 0 0 none" "second output hook"; ok "a separate output-hook chain that sets a mark is rejected"
eq "$(runx MOCK_NFT_OIFNAME_SET=1 | cut -d' ' -f1-2,5-7)" "not_run unverified 0 0 none" "output oifname write"; ok "nft output hook cannot rewrite oifname and evade Direct Proof"
eq "$(runx MOCK_NFT_UNKNOWN_DOT=1 | cut -d' ' -f1-2,5-7)" "not_run unverified 0 0 none" "dotted unknown chain"; ok "unknown nft chain names with punctuation fail closed"
eq "$(runx MOCK_NFT_VMAP_NAMED=1 | cut -d' ' -f1-2,5-7)" "not_run unverified 0 0 none" "named verdict map"; ok "named nft verdict maps in output hooks fail closed until their targets can be resolved"
eq "$(runx MOCK_ROUTE_DEV=tun0 | cut -d' ' -f1-2,5-7)" "not_run failed 0 0 none" "route diverted"; ok "positive route-device mismatch is failed, not merely unverified"
eq "$(run_probe MOCK_PROBE_FAIL=1 | cut -d' ' -f1-3)" "measured verified 0" "probe fail"; ok "a failed HTTP probe does not downgrade independently verified routing evidence"
eq "$(run_probe MOCK_IPT_MODE=direct_mark | cut -d' ' -f1-2,4)" "not_run unverified iptables_output_policy_present" "iptables direct mark"; ok "legacy iptables OUTPUT mark target is rejected"
eq "$(run_probe MOCK_IPT_MODE=nested_mark | cut -d' ' -f1-2,4)" "not_run unverified iptables_output_policy_present" "iptables nested mark"; ok "legacy iptables OUTPUT jump to nested CONNMARK chain is rejected"
eq "$(run_probe MOCK_IPT_MODE=flowoffload | cut -d' ' -f1-2,4)" "not_run unverified iptables_output_policy_present" "iptables flowoffload"; ok "legacy iptables OUTPUT flow-offload target is rejected"
eq "$(run_probe MOCK_IPT_MODE=unknown_jump | cut -d' ' -f1-2,4)" "not_run unverified iptables_output_policy_present" "iptables unknown chain"; ok "unknown legacy iptables OUTPUT jump target fails closed"
eq "$(run_probe MOCK_IPT_MODE=safe | cut -d' ' -f1-2,4)" "measured verified route_policy_firewall_checked" "iptables safe nested"; ok "safe legacy iptables OUTPUT dispatch to ACCEPT remains allowed"
eq "$(run_probe MOCK_IPT_MODE=empty | cut -d' ' -f1-2,4)" "measured verified route_policy_firewall_checked" "iptables empty"; ok "empty iptables-save output (nft-only router) does not reject Direct Proof"
eq "$(run_probe MOCK_IPT_MODE=legacy_warning | cut -d' ' -f1-2,4)" "measured verified route_policy_firewall_checked" "iptables legacy_warning"; ok "iptables-save with only a legacy warning comment does not reject Direct Proof"
eq "$(run_probe MOCK_IPT_MODE=no_output | cut -d' ' -f1-2,4)" "measured verified route_policy_firewall_checked" "iptables no_output"; ok "iptables-save without any OUTPUT chain does not reject Direct Proof"

# LibreSpeed-compatible endpoints are configurable, pinned to the resolved WAN destination.
printf 'provider=librespeed\nduration_s=5\nstreams=2\nmax_mb_per_stream=10\nlibrespeed_down_url=https://ls.example/backend/garbage.php?ckSize={MB}&test=1\nlibrespeed_up_url=https://ls.example/backend/empty.php\nlibrespeed_ping_url=https://ls.example/backend/empty.php\n' > "$T/wan.conf"
eq "$(run | cut -d' ' -f1-2,5-7)" "measured verified 40.00 20.00 baseline" "librespeed"; ok "LibreSpeed-compatible download/upload endpoints work with bounded provider selection"
printf 'provider=cloudflare\nduration_s=5\nstreams=3\nretries=1\n' > "$T/wan.conf"

eq "$(sed -n 2p "$T/wan-history.tsv" 2>/dev/null || true)" "" "history is only written by the engine call"; ok "history file is not written by measurement itself"
( . "$T/env.sh"; WAN_DEVICE=wan; WAN_BASE_DOWN=10; WAN_BASE_UP=5; WAN_BASE_PING=9; WAN_BASE_PROVIDER=cloudflare; WAN_BASE_STATE=measured; WAN_PATH=verified; WAN_BASE_CONT=0; WAN_BASE_CAPPED=0
  old=$(( $(date +%s) - 100 * 86400 )); printf 'epoch\trun\n%s\told\n' "$old" > "$WAN_HISTORY"
  wan_history_append R2 )
eq "$(grep -c 'old' "$T/wan-history.tsv")" 0 "pruned"; eq "$(grep -c R2 "$T/wan-history.tsv")" 1 "kept"; ok "WAN history keeps 90 days and drops older rows"

# --- admission function extracted from engine.sh
ENG="$PKG/etc/pwbench/engine.sh"
{ sed -n '/^WAN_UNKNOWN_GRACE=/,/^}/p' "$ENG"; sed -n '/^wan_admission_allowed() {/,/^}/p' "$ENG"; } > "$T/adm.sh"
[ -s "$T/adm.sh" ] || bad "admission function not found"
adm() { # down_cap up_cap active_down other_total wait_t0_offset
    ( slot="$T/slots"; rm -rf "$slot"; mkdir -p "$slot/s1"; echo 1 > "$slot/s1/pid"; [ -z "${AGE:-}" ] || echo $(( $(date +%s) - AGE )) > "$slot/s1/started_at"
      [ "$3" = none ] || { printf 'direction=down\nactive_down_mbps=%s\nupdated=%s\n' "$3" "$(date +%s)" > "$slot/s1/progress"; }
      ACTIVE_SLOTS=$slot; RS_STAGE=full; WAN_AWARE=1; WAN_DOWN_LIMIT=0; WAN_UP_LIMIT=0; WAN_DOWN_CAP=$1; WAN_UP_CAP=$2
      WAN_DIRECTION=download; RS_DOWN=8000000; RS_UP=0; RS_NEXT=2; RS_TOTAL=5; active=1; max_parallel=3
      WAN_PEAK=0; WAN_OBSERVER=sysfs-counters; WAN_TOTAL_DOWN=$4; WAN_TOTAL_UP=0; WAN_SHARE=0.9; WAN_OTHER_PEAK=0
      WAN_WAIT_T0=$5; WAN_ADMISSION_TIMEOUTS=0; WAN_WAIT_TIMEOUT=300
      slot_busy() { [ -f "$1/pid" ]; }; wan_observe() { :; }; wan_snapshot_write() { :; }; log() { :; }
      . "$T/adm.sh"
      if wan_admission_allowed; then echo "admit t=$WAN_ADMISSION_TIMEOUTS"; else echo "wait t=$WAN_ADMISSION_TIMEOUTS"; fi ) 
}
eq "$(adm 0 0 50 0 0)" "admit t=0" "unknown capacity"; ok "unknown capacity keeps admission open (CPU/RAM limits still apply)"
eq "$(adm 100 100 50 0 0)" "admit t=0" "below"; ok "admits while pwbench uses less than 90% of the free capacity"
eq "$(adm 100 100 95 0 0)" "wait t=0" "above"; ok "waits when pwbench reaches 90% of the cap"
eq "$(adm 100 100 50 112 0)" "wait t=0" "other"; ok "other traffic shrinks the free capacity (about 60 other leaves 40; 50 used waits)"
eq "$(adm 0.5 0.5 0.6 0 0)" "wait t=0" "decimal cap"; ok "fractional caps are honoured (no integer truncation to 0)"
eq "$(adm 100 100 95 0 $(( $(date +%s) - 400 )))" "admit t=1" "timeout"; ok "a wait longer than five minutes admits the next node and is counted"
eq "$(adm 100 100 none 0 0)" "wait t=0" "unknown rate"; ok "a worker without a rate yet is waited for"
eq "$(AGE=30 adm 100 100 none 0 0)" "admit t=0" "stalled worker"; ok "a worker still without a rate after the start-up grace only reserves its share and no longer blocks the queue"
eq "$(AGE=30 adm 100 100 none 112 0)" "wait t=0" "stalled worker busy line"; ok "the reserved share of a rate-less worker still counts when other traffic fills the line"

# --- 2.5: download-only provider (hetzner) never guesses upload
printf 'provider=hetzner\nduration_s=5\nstreams=2\nretries=0\n' > "$T/wan.conf"
eq "$(run | cut -d' ' -f1-8)" "measured verified 0 1 40.00 0.00 baseline high" "hetzner down-only"; ok "hetzner measures download only; upload stays 0, never guessed"
printf 'provider=cloudflare\nduration_s=5\nstreams=3\nretries=1\n' > "$T/wan.conf"

# --- 2.5: unknown provider is clamped to cloudflare, not a failure
printf 'provider=ookla\nduration_s=5\nstreams=3\nretries=0\n' > "$T/wan.conf"
eq "$(run | cut -d' ' -f1-2)" "measured verified" "provider clamp"; ok "an unknown provider falls back to cloudflare instead of failing"
printf 'provider=cloudflare\nduration_s=5\nstreams=3\nretries=1\n' > "$T/wan.conf"

# --- 2.5: 5-minute temp override replaces the permanent wan_known_mbps
export PWB_WAN_OVERRIDE="$T/override"
printf 'mbps=100\nexpiry=%s\n' $(( $(date +%s) + 300 )) > "$T/override"
eq "$( ( KNOWN=0; . "$T/env.sh"; wan_no_baseline; wan_compute_caps; echo "$WAN_DOWN_CAP $WAN_UP_CAP $WAN_SOURCE" ) )" "80.00 0 user-temp" "override active"; ok "active temp override drives the download cap, labelled user-temp"
printf 'mbps=100\nexpiry=%s\n' $(( $(date +%s) - 10 )) > "$T/override"
eq "$( ( KNOWN=0; . "$T/env.sh"; wan_no_baseline; wan_compute_caps; echo "$WAN_DOWN_CAP $WAN_UP_CAP $WAN_SOURCE" ) )" "0 0 none" "override expired"; ok "an expired temp override is ignored and vanishes on its own"
rm -f "$T/override"; unset PWB_WAN_OVERRIDE

# --- 2.4.1: an upload cut by --max-time has no HTTP response (curl: 000, exit 28) and must still count
eq "$(runx MOCK_UPCODE=000)" "measured verified 0 1 60.00 30.00 baseline high" "timed-out upload"; ok "a timed-out upload (curl code 000, exit 28, bytes sent) is measured, not discarded"
eq "$(runx MOCK_UPCODE=100)" "measured verified 0 1 60.00 30.00 baseline high" "100-continue upload"; ok "an upload cut off after HTTP 100 Continue (exit 28, bytes sent) is measured, not discarded"
# a download that returns 000 is a real failure and stays rejected
eq "$(runx MOCK_DOWNCODE=000 | cut -d' ' -f5-6)" "0.00 30.00" "down 000"; ok "only uploads get the 000 allowance: a download without a response stays rejected"

# --- 2.4.1: baseline switched off generates no traffic and no history row
rm -f "$T/wan-history.tsv" "$T/curl.calls"
cat > "$T/bin/curl" <<'M'
#!/bin/sh
echo called >> "$MOCK_SYS/../curl.calls"; exit 1
M
chmod +x "$T/bin/curl"
eq "$( ( . "$T/env.sh"; wan_no_baseline; wan_compute_caps; echo "$WAN_BASE_STATE $WAN_PATH_NOTE $WAN_DOWN_CAP $WAN_UP_CAP $WAN_DEVICE" ) )" "not_run not_run 0 0 wan" "no baseline"; ok "baseline off: state not_run, device kept for the observer, no caps"
eq "$( ( KNOWN=100; WAN_KNOWN=100; . "$T/env.sh"; wan_no_baseline; wan_compute_caps; echo "$WAN_DOWN_CAP $WAN_UP_CAP $WAN_SOURCE" ) )" "0 0 none" "known"; ok "baseline off ignores legacy wan_known_mbps"
# Restore the normal mock after the baseline-off no-network assertion.
cat > "$T/bin/curl" <<'M'
#!/bin/sh
url=""; for a; do url=$a; done
W=$MOCK_SYS/wan/statistics
bump() { while ! mkdir "$W/lock" 2>/dev/null; do sleep 0.01; done; echo $(( $(cat "$W/$1") + $2 )) > "$W/$1"; rmdir "$W/lock"; }
case "$*" in
 *"-X POST"*) cat >/dev/null; sleep 1; b=6250000; echo "${MOCK_UPCODE:-200} $b 4.000"; bump tx_bytes $b; exit 28 ;;
 *"%{http_code} %{size_download}"*) sleep 1; b=12500000; echo "${MOCK_DOWNCODE:-200} $b 4.000"; bump rx_bytes $(( b + ${MOCK_EXTRA:-0} )); exit 28 ;;
 *"%{http_code} %{size_upload}"*) cat >/dev/null; sleep 1; b=6250000; echo "${MOCK_UPCODE:-200} $b 4.000"; bump tx_bytes $b; exit 28 ;;
 *"%{http_code}"*) [ "${MOCK_PROBE_FAIL:-0}" = 0 ] || { echo 000; exit 7; }; echo 200; exit 0 ;;
 *"%{time_connect}"*) echo "0.020"; exit 0 ;;
esac
case "$url" in *__down?bytes=0|*/empty.php|*/) exit 0 ;; esac
exit 1
M
chmod +x "$T/bin/curl"

# Directional override: download and upload are independent, claimed once, and never used by cron.
printf 'down_mbps=200\nup_mbps=50\nexpiry=%s\n' $(( $(date +%s) + 300 )) > "$T/override"
export PWB_WAN_OVERRIDE="$T/override"
eq "$( ( . "$T/env.sh"; wan_no_baseline; wan_compute_caps; echo "$WAN_DOWN_CAP $WAN_UP_CAP $WAN_SOURCE $WAN_OVERRIDE_MBPS" ) )" "160.00 40.00 user-temp 50.00" "directional override"; ok "temporary down/up capacities are applied independently with headroom"
[ ! -f "$T/override" ] || bad "manual override was not consumed"
ok "manual override is atomically consumed by one manual run"
printf 'down_mbps=200\nup_mbps=50\nexpiry=%s\n' $(( $(date +%s) + 300 )) > "$T/override"
eq "$( ( PWB_SCHEDULED=1; . "$T/env.sh"; wan_no_baseline; wan_compute_caps; echo "$WAN_DOWN_CAP $WAN_UP_CAP $WAN_SOURCE" ) )" "0 0 none" "scheduled override"; ok "scheduled runs do not read manual override"
[ -f "$T/override" ] || bad "scheduled run consumed manual override"
ok "scheduled run leaves the one-run manual override untouched"
eq "$( ( . "$T/env.sh"; WAN_AWARE=0; wan_no_baseline; wan_compute_caps; echo "$WAN_DOWN_CAP $WAN_UP_CAP $WAN_SOURCE" ) )" "0 0 none" "wan disabled"; ok "manual override is not consumed when WAN admission is disabled"
[ -f "$T/override" ] || bad "WAN-disabled run consumed manual override"
rm -f "$T/override"; unset PWB_WAN_OVERRIDE

# An override is consumed by the next manual WAN-aware run even if a full baseline makes it unnecessary.
printf 'down_mbps=200\nup_mbps=50\nexpiry=%s\n' $(( $(date +%s) + 300 )) > "$T/override"
export PWB_WAN_OVERRIDE="$T/override"
eq "$( ( . "$T/env.sh"; WAN_BASE_STATE=measured; WAN_PATH=verified; WAN_BASE_DOWN=100; WAN_BASE_UP=50; WAN_BASE_CONT=0; WAN_BASE_CAPPED=0; WAN_DEVICE=wan; wan_compute_caps; echo "$WAN_DOWN_CAP $WAN_UP_CAP $WAN_SOURCE" ) )" "80.00 40.00 baseline" "baseline priority"; ok "verified baseline takes priority over manual input"
[ ! -f "$T/override" ] || bad "unused manual override survived the next manual run"
ok "manual override cannot leak into a later run when baseline was already sufficient"
rm -f "$T/override"; unset PWB_WAN_OVERRIDE

# A download-only provider may use a manual upload ceiling without fabricating a baseline upload.
printf 'provider=hetzner\nduration_s=5\nstreams=2\nretries=0\n' > "$T/wan.conf"
printf 'down_mbps=\nup_mbps=100\nexpiry=%s\n' $(( $(date +%s) + 300 )) > "$T/override"
export PWB_WAN_OVERRIDE="$T/override"
eq "$( ( . "$T/env.sh"; WAN_BASE_STATE=measured; WAN_PATH=verified; WAN_BASE_DOWN=50; WAN_BASE_UP=0; WAN_BASE_CONT=0; WAN_BASE_CAPPED=0; WAN_DEVICE=wan; wan_compute_caps; echo "$WAN_DOWN_CAP $WAN_UP_CAP $WAN_SOURCE" ) )" "40.00 80.00 baseline+user-temp" "partial baseline"; ok "manual upload fills only the missing direction of a download-only baseline"
rm -f "$T/override"; unset PWB_WAN_OVERRIDE

# Custom upload-only endpoints are valid when a small, same-host health endpoint is supplied.
printf 'provider=custom\nduration_s=5\nstreams=2\nmax_mb_per_stream=10\ncustom_down_url=\ncustom_up_url=https://custom.example/__up\ncustom_ping_url=https://custom.example/\n' > "$T/wan.conf"
eq "$(run | cut -d' ' -f1-2,5-7)" "measured verified 0.00 20.00 baseline" "custom upload only"; ok "custom upload-only baseline is measured without inventing download capacity"

# Different endpoint hosts cannot share a single pinned route proof.
printf 'provider=librespeed\nduration_s=5\nstreams=1\nmax_mb_per_stream=10\nlibrespeed_down_url=https://ls.example/backend/garbage.php?ckSize={MB}&test=1\nlibrespeed_up_url=https://upload.example/backend/empty.php\nlibrespeed_ping_url=https://ls.example/backend/empty.php\n' > "$T/wan.conf"
eq "$(run | cut -d' ' -f1-2,5-7)" "not_run unverified 0 0 none" "provider host mismatch"; ok "different endpoint hosts are rejected before probing"

# Verified Baseline cache: max 30 minutes, matching Provider signature, and fresh Direct Proof.
printf 'provider=cloudflare\nduration_s=5\nstreams=2\nmax_mb_per_stream=10\nretries=0\n' > "$T/wan.conf"
export PWB_WAN_BASELINE_CACHE="$T/wan-baseline.last"
rm -f "$PWB_WAN_BASELINE_CACHE"
eq "$( ( . "$T/env.sh"; wan_baseline; echo "$WAN_BASE_STATE $WAN_BASE_CACHED" ) )" "measured 0" "cache seed"; ok "fresh Baseline writes a cache entry"
eq "$( ( . "$T/env.sh"; wan_baseline; echo "$WAN_BASE_STATE $WAN_BASE_CACHED" ) )" "measured 1" "cache reuse"; ok "recent matching Baseline is reused after Direct Proof"
eq "$( ( . "$T/env.sh"; MOCK_RULE_EXTRA=1; export MOCK_RULE_EXTRA; wan_baseline; echo "$WAN_BASE_STATE $WAN_PATH $WAN_BASE_CACHED" ) )" "not_run unverified 0" "cache route reproof"; ok "new policy-routing evidence rejects the cached Baseline"
unset MOCK_RULE_EXTRA
sed -i "s/^epoch=.*/epoch=$(( $(date +%s) - 1801 ))/" "$PWB_WAN_BASELINE_CACHE"
eq "$( ( . "$T/env.sh"; wan_baseline; echo "$WAN_BASE_STATE $WAN_BASE_CACHED" ) )" "measured 0" "cache expiry"; ok "expired Baseline cache is measured again"
printf 'provider=hetzner\nduration_s=5\nstreams=2\nmax_mb_per_stream=10\nretries=0\n' > "$T/wan.conf"
eq "$( ( . "$T/env.sh"; wan_baseline; echo "$WAN_BASE_STATE $WAN_BASE_CACHED" ) )" "measured 0" "cache signature mismatch"; ok "Provider change invalidates the Baseline cache"
rm -f "$PWB_WAN_BASELINE_CACHE"
eq "$( ( . "$T/env.sh"; cksum() { return 127; }; wan_baseline; echo "$WAN_BASE_STATE $WAN_BASE_CACHED" ) )" "measured 0" "no-cksum cache seed"
eq "$(grep -c '^signature=.' "$PWB_WAN_BASELINE_CACHE"; grep -c '^config_checksum=.' "$PWB_WAN_BASELINE_CACHE")" "1
1" "no-cksum cache has signature and config checksum"; ok "Baseline cache stores a signature even when BusyBox has no cksum applet"
eq "$( ( . "$T/env.sh"; cksum() { return 127; }; wan_baseline; echo "$WAN_BASE_STATE $WAN_BASE_CACHED" ) )" "measured 1" "no-cksum cache reuse"; ok "Baseline cache is reusable without the cksum applet"
cp "$T/wan.conf" "$T/wan.conf.keep"; printf 'provider=cloudflare\nduration_s=5\nstreams=2\nmax_mb_per_stream=10\n' > "$T/wan.conf"
rm -f "$PWB_WAN_BASELINE_CACHE" "$T/wan.diag"
eq "$( ( export MOCK_UPCODE=500 PWB_WAN_DIAG="$T/wan.diag"; . "$T/env.sh"; wan_baseline; echo "$WAN_BASE_STATE $WAN_BASE_UP" ) )" "measured 0" "upload failure"
eq "$(grep -c '^up stream=' "$T/wan.diag")" "2" "diag lines"; ok "a failed upload direction records per-stream evidence in the RAM diagnostic file"
mv -f "$T/wan.conf.keep" "$T/wan.conf"
unset PWB_WAN_BASELINE_CACHE
( . "$T/env.sh"; wan_no_baseline; wan_history_append R3 )
[ ! -f "$T/curl.calls" ] || bad "baseline-off path made a network call"
[ ! -f "$T/wan-history.tsv" ] || bad "baseline-off path wrote a history row"
ok "baseline off makes no network call and writes no history"
echo "wan tests passed: $N"
