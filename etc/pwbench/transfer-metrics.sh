#!/bin/sh
# Bounded validation for curl transfer metrics. Sourced by worker.sh.
# A partial response is usable only when it transferred at least half the
# requested chunk, returned a 2xx HTTP status (checked by the caller), and
# completed cleanly (curl exit code checked by the caller).
pwb_transfer_sample_valid() {
    _pwb_got=$1
    _pwb_batch=$2
    _pwb_total=$3

    case "$_pwb_got" in ''|*[!0-9]*) return 1 ;; esac
    case "$_pwb_batch" in ''|*[!0-9]*) return 1 ;; esac
    case "$_pwb_total" in ''|*[!0-9.]*) return 1 ;; esac
    case "$_pwb_total" in *.*.*) return 1 ;; esac
    [ "${#_pwb_got}" -le 7 ] || return 1
    [ "${#_pwb_batch}" -le 7 ] || return 1
    [ "$_pwb_batch" -gt 0 ] 2>/dev/null || return 1
    [ "$_pwb_got" -gt 0 ] 2>/dev/null || return 1
    [ "$_pwb_got" -le "$_pwb_batch" ] 2>/dev/null || return 1
    # Reject tiny fragments: at least 50% of the requested chunk is required.
    awk -v n="$_pwb_got" -v b="$_pwb_batch" -v t="$_pwb_total" '
        BEGIN {
            if (t > 0 && t <= 41 && n >= b*0.5 && n <= b && n/t <= 1000000000) exit 0
            exit 1
        }
    '
}

pwb_transfer_bps() {
    _pwb_got=$1
    _pwb_total=$2
    awk -v n="$_pwb_got" -v t="$_pwb_total"         'BEGIN { if (n > 0 && t > 0) printf "%.0f", n/t; else exit 1 }'
}

# Run-level speed validity. A transfer that failed because the NODE is slow, unreachable or never answered
# (reasons http, curl_exit, incomplete, upload_unconfirmed) is a valid result about that node, not a broken
# measurement. Only failures without such a cause (spawn_missing, wait_rc, aggregate_failed, sample_invalid, ...)
# count against the run. speed_file_count is derived from the others and never counts on its own.
# Input: transfer-diagnostics.tsv (header + one row per node/stage/kind). Output: "<rows> <measurement_bad> <node_side>".
pwb_speed_invalid_summary() {
    [ -s "$1" ] || { printf '0 0 0\n'; return 0; }
    awk -F '\t' '
        NR == 1 { next }
        $2 != "mid" && $2 != "full" { next }
        {
            total++
            reason = $15
            if (!(($8 + 0 > 0) || (reason != "none" && reason != ""))) next
            n = split(reason, a, ",")
            nodeside = 0; other = 0
            for (i = 1; i <= n; i++) {
                t = a[i]
                if (t == "http" || t == "curl_exit" || t == "incomplete" || t == "upload_unconfirmed") nodeside = 1
                else if (t == "speed_file_count" || t == "none" || t == "") continue
                else other = 1
            }
            if (other || !nodeside) bad++; else ns++
        }
        END { printf "%d %d %d\n", total + 0, bad + 0, ns + 0 }
    ' "$1"
}

# Penalty (0..35) proportional to the share of measurement-invalid transfers; reaches 35 at 25% or more.
pwb_speed_penalty() {
    awk -v t="$1" -v b="$2" 'BEGIN {
        if (t + 0 <= 0 || b + 0 <= 0) { print 0; exit }
        p = 35 * (b / t) / 0.25; if (p > 35) p = 35
        q = int(p); if (p > q) q++
        if (q < 1) q = 1
        print q
    }'
}
