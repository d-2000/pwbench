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
