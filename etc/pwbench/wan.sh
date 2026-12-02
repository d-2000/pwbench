#!/bin/sh
# pwbench 2.5 WAN library (sourced by engine.sh).
#   - 5 providers: cloudflare | hetzner | ovh | cachefly | custom
#   - time-based baseline, 35s total budget, label-only contaminated (still lower-bound cap, medium)
#   - temp 5-min override is the only manual capacity input
# Needs from caller: BASE, WORK, QUICK, WAN_PROBE_IP, TRACE_URL, WAN_DEVICE,
# WAN_HEADROOM, now_ms, detect_wan_device, log.
WAN_CONF=${PWB_WAN_CONF:-$BASE/wan.conf}
WAN_HISTORY=${PWB_WAN_HISTORY:-$BASE/wan-history.tsv}
WAN_SYS=${PWB_SYS_NET:-/sys/class/net}
WAN_HISTORY_DAYS=90
WAN_HISTORY_MAX_LINES=2000
WAN_OVERRIDE_FILE=${PWB_WAN_OVERRIDE:-/tmp/pwbench/wan-override}
wanconf() { [ -f "$WAN_CONF" ] || return 0; sed -n "s/^$1=//p" "$WAN_CONF" | head -n 1; }
pwb_sum() { ( cksum 2>/dev/null || md5sum 2>/dev/null || sha256sum 2>/dev/null ) | awk 'NR==1{if($1~/^[0-9]+$/&&$2~/^[0-9]+$/)print $1":"$2;else print $1;exit}'; } # BusyBox on some OpenWrt builds has no cksum applet
WAN_DIAG=${PWB_WAN_DIAG:-/tmp/pwbench-wan-baseline.diag}
wan_int() { case "$1" in ''|*[!0-9]*) echo "$4"; return ;; esac; [ "$1" -ge "$2" ] 2>/dev/null && [ "$1" -le "$3" ] 2>/dev/null && echo "$1" || echo "$4"; }
wan_load_conf() {
    WAN_PROVIDER=$(wanconf provider)
    case "$WAN_PROVIDER" in cloudflare|hetzner|ovh|cachefly|librespeed|custom) ;; *) WAN_PROVIDER=cloudflare ;; esac
    WAN_BASE_SECS=$(wan_int "$(wanconf duration_s)" "${PWB_WAN_MIN_SECS:-5}" 15 10)
    WAN_BASE_RETRIES=0 # no automatic repeat: contamination is a label only
    WAN_PING_N=$(wan_int "$(wanconf ping_count)" 1 10 5)
    WAN_BASE_STREAMS=$(wan_int "$(wanconf streams)" 1 4 4)
    WAN_BASE_MAXMB=$(wan_int "$(wanconf max_mb_per_stream)" 10 200 99)
    WAN_BASE_MAX_S=$(wan_int "$(wanconf max_total_s)" 20 35 30)
    WAN_C_DOWN=$(wanconf custom_down_url); WAN_C_UP=$(wanconf custom_up_url); WAN_C_PING=$(wanconf custom_ping_url)
    WAN_LS_DOWN=$(wanconf librespeed_down_url); WAN_LS_UP=$(wanconf librespeed_up_url); WAN_LS_PING=$(wanconf librespeed_ping_url)
    for _u in WAN_C_DOWN WAN_C_UP WAN_C_PING WAN_LS_DOWN WAN_LS_UP WAN_LS_PING; do eval "_v=\$$_u"
        case "$_v" in http://*|https://*) ;; *) eval "$_u=" ;; esac
        case "$_v" in *@*|*[!A-Za-z0-9_.:/?=\&%{}+,~-]*) eval "$_u=" ;; esac
    done
}
wan_provider_urls() {
    _bytes=$((WAN_BASE_MAXMB * 1000000))
    [ "$WAN_PROVIDER" != cloudflare ] || [ "$_bytes" -le 99000000 ] || _bytes=99000000
    case "$WAN_PROVIDER" in
        librespeed)
            WAN_URL_DOWN=$(printf '%s' "$WAN_LS_DOWN" | sed -e "s/{MB}/$WAN_BASE_MAXMB/g" -e "s/{BYTES}/$_bytes/g")
            WAN_URL_UP=$WAN_LS_UP; WAN_URL_PING=$WAN_LS_PING
            WAN_BASE_SERVER=$(printf '%s\n' "$WAN_LS_DOWN" "$WAN_LS_UP" "$WAN_LS_PING" | sed -n 's#^[a-z]*://\([^/:?]*\).*#\1#p' | head -n 1)
            [ -n "$WAN_BASE_SERVER" ] || WAN_BASE_SERVER=librespeed ;;
        custom)
            WAN_URL_DOWN=$(printf '%s' "$WAN_C_DOWN" | sed "s/{BYTES}/$_bytes/")
            WAN_URL_UP=$WAN_C_UP; WAN_URL_PING=$WAN_C_PING
            WAN_BASE_SERVER=$(printf '%s' "$WAN_C_DOWN$WAN_C_UP$WAN_C_PING" | sed -n 's#^[a-z]*://\([^/:?]*\).*#\1#p' | head -n 1)
            [ -n "$WAN_BASE_SERVER" ] || WAN_BASE_SERVER=custom ;;
        hetzner) WAN_URL_DOWN="https://speed.hetzner.de/100MB.bin"; WAN_URL_UP=""; WAN_URL_PING="https://speed.hetzner.de/"; WAN_BASE_SERVER=speed.hetzner.de ;;
        ovh) WAN_URL_DOWN="https://proof.ovh.net/files/10Gb.dat"; WAN_URL_UP=""; WAN_URL_PING="https://proof.ovh.net/"; WAN_BASE_SERVER=proof.ovh.net ;;
        cachefly) WAN_URL_DOWN="https://cachefly.cachefly.net/100mb.test"; WAN_URL_UP=""; WAN_URL_PING="https://cachefly.cachefly.net/"; WAN_BASE_SERVER=cachefly.cachefly.net ;;
        *) WAN_URL_DOWN="https://speed.cloudflare.com/__down?bytes=$_bytes"; WAN_URL_UP="https://speed.cloudflare.com/__up"; WAN_URL_PING="https://speed.cloudflare.com/__down?bytes=0"; WAN_BASE_SERVER=speed.cloudflare.com ;;
    esac
    _first=${WAN_URL_DOWN:-$WAN_URL_UP}; [ -n "$_first" ] || _first=$WAN_URL_PING
    WAN_BASE_SERVER=$(printf '%s' "$_first" | sed -n 's#^[a-zA-Z]*://\([^/:?]*\).*#\1#p')
    WAN_BASE_PORT=$(printf '%s' "$_first" | sed -n 's#^[a-zA-Z]*://[^/:?]*:\([0-9][0-9]*\).*#\1#p')
    case "$_first" in http://*) [ -n "$WAN_BASE_PORT" ] || WAN_BASE_PORT=80 ;; *) [ -n "$WAN_BASE_PORT" ] || WAN_BASE_PORT=443 ;; esac
    WAN_BASE_AUTH="$WAN_BASE_SERVER:$WAN_BASE_PORT"; WAN_ENDPOINTS_MATCH=1
    for _endpoint in "$WAN_URL_DOWN" "$WAN_URL_UP" "$WAN_URL_PING"; do
        [ -n "$_endpoint" ] || continue
        _host=$(printf '%s' "$_endpoint" | sed -n 's#^[a-zA-Z]*://\([^/:?]*\).*#\1#p')
        _port=$(printf '%s' "$_endpoint" | sed -n 's#^[a-zA-Z]*://[^/:?]*:\([0-9][0-9]*\).*#\1#p')
        case "$_endpoint" in http://*) [ -n "$_port" ] || _port=80 ;; *) [ -n "$_port" ] || _port=443 ;; esac
        _auth="$_host:$_port"
        [ "$(printf '%s' "$_auth" | tr '[:upper:]' '[:lower:]')" = "$(printf '%s' "$WAN_BASE_AUTH" | tr '[:upper:]' '[:lower:]')" ] || WAN_ENDPOINTS_MATCH=0
    done
}
wan_counters_read() { [ -n "$1" ] || return 1; _rx=$(cat "$WAN_SYS/$1/statistics/rx_bytes" 2>/dev/null) || return 1; _tx=$(cat "$WAN_SYS/$1/statistics/tx_bytes" 2>/dev/null) || return 1; case "$_rx$_tx" in ''|*[!0-9]*) return 1 ;; esac; echo "$_rx $_tx"; }
wan_deadline_remaining() {
    _want=${1:-60}
    [ -n "${WAN_DEADLINE_MS:-}" ] || { echo "$_want"; return 0; }
    _now=$(now_ms); _left=$(( (WAN_DEADLINE_MS - _now + 999) / 1000 ))
    [ "$_left" -gt 0 ] || return 1
    [ "$_left" -le "$_want" ] || _left=$_want
    echo "$_left"
}
wan_curl_bound() {
    _to=$(wan_deadline_remaining "${1:-5}") || return 28
    ( unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
      curl -4 -sS --interface "$WAN_DEVICE" --noproxy '*' --connect-timeout "$_to" --max-time "$_to" "$2" )
}
# Inspect every output-hook chain and recursively follow only the chains it
# can reach. Ordinary fw4 dispatch jumps are safe when their destination chains
# contain no route/mark/NAT diversion. Unknown targets fail closed.
wan_nft_output_unsafe() {
    awk '
    function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
    function add_rule(k, s) { s=trim(s); if (s != "") rules[k]=rules[k] " " s }
    function unsafe(s) {
        return s ~ /(meta[[:space:]]+mark[[:space:]]+set|ct[[:space:]]+mark[[:space:]]+set|meta[[:space:]]+(oif|iif|oifname|iifname)[[:space:]]+set|ip6?[[:space:]]+(saddr|daddr)[[:space:]]+set|tproxy|redirect[[:space:]]+to|dnat[[:space:]]+to|snat[[:space:]]+to|masquerade|notrack|flow[[:space:]]+add|queue|dup|fwd|vmap[[:space:]]+@)/
    }
    function visit(k, depth,    txt, token, target, parts, n, pos, len, rest) {
        if (depth > 64) return 1
        if (!(k in declared)) return 1
        if (visiting[k]) return 0
        visiting[k]=1
        txt=rules[k]
        if (unsafe(txt)) { visiting[k]=0; return 1 }
        while (match(txt, /(jump|goto)[[:space:]]+[[:alnum:]_.-]+/)) {
            pos=RSTART; len=RLENGTH
            token=substr(txt, pos, len)
            sub(/^(jump|goto)[[:space:]]+/, "", token)
            n=split(k, parts, SUBSEP)
            target=parts[1] SUBSEP token
            rest=substr(txt, pos+len)
            if (!(target in declared) || visit(target, depth+1)) { visiting[k]=0; return 1 }
            txt=rest
        }
        visiting[k]=0
        return 0
    }
    {
        line=$0
        if (!in_chain) {
            if (line ~ /^[[:space:]]*table[[:space:]]+/) {
                split(line, a, /[[:space:]]+/)
                table=a[2] "/" a[3]
            }
            if (line ~ /^[[:space:]]*chain[[:space:]]+/) {
                rest=line
                sub(/^[[:space:]]*chain[[:space:]]+/, "", rest)
                split(rest, a, /[[:space:]]+/)
                current=table SUBSEP a[1]
                declared[current]=1
                body=line
                sub(/^[^{]*[{]/, "", body)
                if (body != line) {
                    if (body ~ /hook[[:space:]]+output/) output[current]=1
                    if (body ~ /}[[:space:]]*$/) {
                        sub(/[[:space:]]*}[[:space:]]*$/, "", body)
                        add_rule(current, body)
                        current=""
                    } else {
                        add_rule(current, body)
                        in_chain=1
                    }
                }
            }
        } else {
            if (line ~ /^[[:space:]]*}[[:space:]]*$/) { in_chain=0; current="" }
            else {
                if (line ~ /hook[[:space:]]+output/) output[current]=1
                add_rule(current, line)
            }
        }
    }
    END {
        bad=0; hooks=0
        for (k in output) { hooks++; if (visit(k, 0)) bad=1 }
        if (hooks == 0) bad=1
        print bad+0
    }
    '
}
# Legacy iptables-save can contain OUTPUT jumps into user chains. Inspect the
# complete reachable graph instead of grepping only direct OUTPUT rules.
wan_iptables_output_unsafe() {
    awk '
    function unsafe_target(t) {
        t=toupper(t)
        return t ~ /^(MARK|CONNMARK|IPMARK|HMARK|TPROXY|REDIRECT|DNAT|SNAT|NETMAP|SAME|MASQUERADE|NOTRACK|CT|SET|ROUTE|FLOWOFFLOAD|NFQUEUE|QUEUE|TEE|MIRROR|BPF)$/
    }
    function safe_builtin(t) {
        t=toupper(t)
        return t ~ /^(ACCEPT|DROP|RETURN|REJECT|LOG|ULOG|NFLOG|TRACE|TCPMSS|CHECKSUM|CLASSIFY|DSCP|ECN|TTL|HL|AUDIT|SYNPROXY|CLUSTERIP|REPEAT|RATEEST|CONNSECMARK|SECMARK)$/
    }
    function visit(k, depth,    txt, token, target, parts, n, pos, len, rest) {
        if (depth > 64) return 1
        if (!(k in declared)) return 1
        if (visiting[k]) return 0
        visiting[k]=1
        txt=rules[k]
        while (match(txt, /(-j|--jump|-g|--goto)[[:space:]]+[[:alnum:]_.-]+/)) {
            pos=RSTART; len=RLENGTH
            token=substr(txt, pos, len)
            sub(/^(-j|--jump|-g|--goto)[[:space:]]+/, "", token)
            target=table_of[k] SUBSEP token
            rest=substr(txt, pos+len)
            if (unsafe_target(token)) { visiting[k]=0; return 1 }
            if (target in declared) {
                if (visit(target, depth+1)) { visiting[k]=0; return 1 }
            } else if (!safe_builtin(token)) { visiting[k]=0; return 1 }
            txt=rest
        }
        visiting[k]=0
        return 0
    }
    /^\*/ { table=substr($0,2); next }
    /^:[[:alnum:]_.-]+[[:space:]]/ {
        chain=substr($0,2); sub(/[[:space:]].*$/, "", chain)
        k=table SUBSEP chain; declared[k]=1; table_of[k]=table
        if (chain == "OUTPUT") output[k]=1
        next
    }
    /^-A[[:space:]]+/ {
        line=$0; sub(/^-A[[:space:]]+/, "", line)
        split(line, a, /[[:space:]]+/); chain=a[1]
        k=table SUBSEP chain; declared[k]=1; table_of[k]=table
        if (chain == "OUTPUT") output[k]=1
        sub(/^[^[:space:]]+[[:space:]]*/, "", line)
        rules[k]=rules[k] " " line
    }
    END {
        bad=0; hooks=0
        for (k in output) { hooks++; if (visit(k, 0)) bad=1 }
        # No OUTPUT chain at all (empty output on nft-only routers, or only a legacy
        # warning comment) means iptables has no OUTPUT rules: nothing can divert.
        print bad+0
    }
    '
}
wan_verify_path() {
    WAN_PATH=unverified; WAN_PATH_NOTE=""; WAN_EXIT_IP=""; WAN_PROBE_OK=0; WAN_CURL_RESOLVE=""
    if [ -z "$WAN_DEVICE" ]; then WAN_PATH_NOTE=no_wan_device; return 0; fi
    [ -n "$WAN_BASE_SERVER" ] || { WAN_PATH_NOTE=provider_host_missing; return 0; }
    [ "${WAN_ENDPOINTS_MATCH:-0}" = 1 ] || { WAN_PATH_NOTE=provider_endpoints_different_hosts; return 0; }
    if command -v nslookup >/dev/null 2>&1; then
        _dns_to=$(wan_deadline_remaining 3) || { WAN_PATH_NOTE=timeout; return 0; }
        if command -v timeout >/dev/null 2>&1; then
            _dns=$(timeout "$_dns_to" nslookup "$WAN_BASE_SERVER" 2>/dev/null) || _dns=""
        else
            _dns=$(nslookup -timeout=1 -retry=1 "$WAN_BASE_SERVER" 2>/dev/null) || _dns=""
        fi
        WAN_ROUTE_IP=$(printf '%s\n' "$_dns" | awk '/^Address [0-9]+: /{print $3} /^Address: /{print $2}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
    else WAN_PATH_NOTE=dns_resolver_unavailable; return 0; fi
    case "$WAN_ROUTE_IP" in ''|*[!0-9.]*) WAN_PATH_NOTE=provider_dns_unresolved; return 0 ;; esac
    if ! command -v ip >/dev/null 2>&1; then WAN_PATH_NOTE=iproute2_unavailable; return 0; fi
    _route=$(ip -4 route get "$WAN_ROUTE_IP" 2>/dev/null); _irc=$?
    [ "$_irc" -eq 0 ] && [ -n "$_route" ] || { WAN_PATH_NOTE=route_lookup_unavailable; return 0; }
    _rdev=$(printf '%s\n' "$_route" | awk '{for(i=1;i<=NF;i++)if($i=="dev"&&(i+1)<=NF){print $(i+1);exit}}')
    [ -n "$_rdev" ] || { WAN_PATH_NOTE=route_device_missing; return 0; }
    if [ "$_rdev" != "$WAN_DEVICE" ]; then WAN_PATH=failed; WAN_PATH_NOTE=route_device_mismatch; return 0; fi
    _rules=$(ip -4 rule show 2>/dev/null); _irc=$?
    [ "$_irc" -eq 0 ] && [ -n "$_rules" ] || { WAN_PATH_NOTE=policy_rules_unavailable; return 0; }
    _rule_state=$(printf '%s\n' "$_rules" | awk '
        NF {
            line=$0; gsub(/[[:space:]]+/, " ", line); sub(/^ /, "", line); sub(/ $/, "", line)
            if (line == "0: from all lookup local" || line == "32766: from all lookup main" || line == "32767: from all lookup default") next
            if (line == "999: from all fwmark 0x50535732 lookup 999") { passwall++; next }
            extra++
        }
        END { if (extra || passwall > 1) print "bad"; else if (passwall == 1) print "passwall"; else print "standard" }
    ')
    [ "$_rule_state" != bad ] || { WAN_PATH_NOTE=additional_policy_rules; return 0; }
    _tables=$(ip -4 route show table all 2>/dev/null); _irc=$?
    [ "$_irc" -eq 0 ] && [ -n "$_tables" ] || { WAN_PATH_NOTE=route_tables_unavailable; return 0; }
    _table_999=$(printf '%s\n' "$_tables" | awk '
        /(^|[[:space:]])table[[:space:]]+999([[:space:]]|$)/ {
            line=$0; gsub(/[[:space:]]+/, " ", line); sub(/^ /, "", line); sub(/ $/, "", line)
            if (line == "local default dev lo table 999 scope host") good++; else bad++
        }
        END { if (bad || good > 1) print "bad"; else if (good == 1) print "sink"; else print "none" }
    ')
    if { [ "$_rule_state" = passwall ] && [ "$_table_999" != sink ]; } || { [ "$_rule_state" = standard ] && [ "$_table_999" != none ]; }; then
        WAN_PATH_NOTE=passwall_policy_table_unverified; return 0
    fi
    _fw_checked=0
    if command -v nft >/dev/null 2>&1; then
        _nft=$(nft list ruleset 2>/dev/null); _nrc=$?
        [ "$_nrc" -eq 0 ] && [ -n "$_nft" ] || { WAN_PATH_NOTE=nft_inspection_failed; return 0; }
        _sus=$(printf '%s\n' "$_nft" | wan_nft_output_unsafe)
        if [ "${_sus:-1}" != 0 ]; then WAN_PATH_NOTE=nft_output_policy_present; return 0; fi
        _fw_checked=1
    fi
    if command -v iptables-save >/dev/null 2>&1; then
        _ipt=$(iptables-save 2>/dev/null); _irc=$?
        [ "$_irc" -eq 0 ] || { WAN_PATH_NOTE=iptables_inspection_failed; return 0; }
        _sus=$(printf '%s\n' "$_ipt" | wan_iptables_output_unsafe)
        if [ "${_sus:-1}" != 0 ]; then WAN_PATH_NOTE=iptables_output_policy_present; return 0; fi
        _fw_checked=1
    fi
    [ "$_fw_checked" = 1 ] || { WAN_PATH_NOTE=firewall_inspection_unavailable; return 0; }
    WAN_CURL_RESOLVE="--resolve $WAN_BASE_SERVER:$WAN_BASE_PORT:$WAN_ROUTE_IP"
    _probe=$(wan_probe_server 5 2>/dev/null || true)
    case "$_probe" in 2??) WAN_PROBE_OK=1 ;; *) WAN_PROBE_OK=0; WAN_PATH_NOTE=provider_probe_failed ;; esac
    # Probe success is informational and independent: a failed HTTP probe does not
    # invalidate complete route/policy/firewall evidence or imply tunnel diversion.
    WAN_PATH=verified
    [ -n "$WAN_PATH_NOTE" ] || WAN_PATH_NOTE=route_policy_firewall_checked
    return 0
}
wan_probe_server() {
    _to=$(wan_deadline_remaining "${1:-5}") || return 28
    _url=$WAN_URL_PING
    [ -n "$_url" ] || return 1
    ( unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
      curl -4 -sS -o /dev/null --interface "$WAN_DEVICE" --noproxy '*' $WAN_CURL_RESOLVE --connect-timeout "$_to" --max-time "$_to" -w '%{http_code}' "$_url" )
}

wan_measure_dir() {
    _kind=$1; _secs=$(wan_deadline_remaining "$WAN_BASE_SECS") || return 1; _d="$WORK/wanb.$_kind"; rm -rf "$_d"; mkdir -p "$_d" || return 1
    [ "$_kind" = down ] && _url=$WAN_URL_DOWN || _url=$WAN_URL_UP; [ -n "$_url" ] || return 1
    _pids=""; _i=1
    while [ "$_i" -le "$WAN_BASE_STREAMS" ]; do
        if [ "$_kind" = down ]; then ( unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY; curl -4 -sS -o /dev/null --interface "$WAN_DEVICE" --noproxy '*' $WAN_CURL_RESOLVE --connect-timeout "$_secs" --max-time "$_secs" -w '%{http_code} %{size_download} %{time_total}' "$_url" > "$_d/$_i.out" 2> "$_d/$_i.err"; echo $? > "$_d/$_i.rc" ) 7>&- 8>&- 9>&- &
        else ( unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY; head -c $((WAN_BASE_MAXMB * 1000000)) /dev/zero | curl -4 -sS -o /dev/null --interface "$WAN_DEVICE" --noproxy '*' $WAN_CURL_RESOLVE --connect-timeout "$_secs" --max-time "$_secs" -X POST -T - -w '%{http_code} %{size_upload} %{time_total}' "$_url" > "$_d/$_i.out" 2> "$_d/$_i.err"; echo $? > "$_d/$_i.rc" ) 7>&- 8>&- 9>&- & fi
        _pids="$_pids $!"; _i=$((_i + 1))
    done
    _c0=$(wan_counters_read "$WAN_DEVICE" 2>/dev/null || true); _t0=$(now_ms)
    for _p in $_pids; do wait "$_p" 2>/dev/null; done
    _t1=$(now_ms); _c1=$(wan_counters_read "$WAN_DEVICE" 2>/dev/null || true)
    # Upload cut off by --max-time counts as measured: code 000, or 100 when only "100 Continue" arrived before the timeout.
    _sum=0; _bytes=0; _good=0; _capped=0; _full=0; _i=1
    while [ "$_i" -le "$WAN_BASE_STREAMS" ]; do set -- $(cat "$_d/$_i.out" 2>/dev/null); _code=${1:-0}; _got=${2:-0}; _tt=${3:-0}; _rc=$(cat "$_d/$_i.rc" 2>/dev/null); _okc=0; case "$_code" in 2??) _okc=1 ;; esac; [ "$_kind" = up ] && { [ "$_code" = 000 ] || [ "$_code" = 100 ]; } && [ "$_rc" = 28 ] && _okc=1; [ "$_okc" = 1 ] || { _i=$((_i + 1)); continue; }; case "$_got:$_tt" in *[!0-9.:]*|'') _i=$((_i + 1)); continue ;; esac
        if awk -v t="$_tt" -v n="$_got" 'BEGIN{exit !(t>=1 && n>0)}'; then _sum=$(awk -v s="$_sum" -v n="$_got" -v t="$_tt" 'BEGIN{printf "%.4f", s+n*8/t/1000000}'); _bytes=$(awk -v a="$_bytes" -v b="$_got" 'BEGIN{printf "%.0f", a+b}'); _good=$((_good + 1)); [ "$_rc" = 0 ] && _full=$((_full + 1)); fi; _i=$((_i + 1))
    done
    if [ "$_good" -lt 1 ]; then
        # Failure evidence for the last run (RAM only): per-stream HTTP code, bytes, seconds, curl exit code and stderr.
        _i=1; while [ "$_i" -le "$WAN_BASE_STREAMS" ]; do printf '%s stream=%s out="%s" rc=%s err="%s"\n' "$_kind" "$_i" "$(cat "$_d/$_i.out" 2>/dev/null)" "$(cat "$_d/$_i.rc" 2>/dev/null)" "$(head -c 200 "$_d/$_i.err" 2>/dev/null | tr '\n' ' ')" >> "$WAN_DIAG" 2>/dev/null; _i=$((_i + 1)); done
        return 1
    fi
    [ "$_full" -eq "$_good" ] && _capped=1
    _other=unknown
    if [ -n "$_c0" ] && [ -n "$_c1" ]; then _other=$(awk -v c0="$_c0" -v c1="$_c1" -v k="$_kind" -v b="$_bytes" -v a="$_t0" -v z="$_t1" 'BEGIN{split(c0,x," "); split(c1,y," "); dt=(z-a)/1000; if(dt<=0){print "unknown";exit} d=(k=="down")?y[1]-x[1]:y[2]-x[2]; if(d<0){print "unknown";exit} o=(d-b*1.05)*8/dt/1000000; if(o<0)o=0; printf "%.2f",o}'); fi
    echo "$_sum $_bytes $_capped $_other"
}
wan_measure_ping() {
    [ -n "$WAN_URL_PING" ] || { echo 0; return 0; }
    _p="$WORK/wanb.ping"; : > "$_p"; _i=0
    while [ "$_i" -lt "$WAN_PING_N" ]; do
        _pt=$(wan_deadline_remaining 3) || break
        ( unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY; curl -4 -sS -o /dev/null --interface "$WAN_DEVICE" --noproxy '*' $WAN_CURL_RESOLVE --connect-timeout "$_pt" --max-time "$_pt" -w '%{time_connect}\n' "$WAN_URL_PING" 2>/dev/null ) >> "$_p"; _i=$((_i + 1))
    done
    awk '$1+0>0 {print $1*1000}' "$_p" | sort -n | awk '{a[NR]=$1} END{if(NR==0)exit 1; printf "%.1f", a[int((NR+1)/2)]}'
}
wan_attempt() {
    : > "$WAN_DIAG" 2>/dev/null
    M_DOWN=0; M_UP=0; M_PING=0; M_OTHER_DOWN=unknown; M_OTHER_UP=unknown; M_CAPPED=0; M_CONT=0
    M_PING=$(wan_measure_ping 2>/dev/null || echo 0)
    r=$(wan_measure_dir down 2>/dev/null || true); if [ -n "$r" ]; then set -- $r; M_DOWN=$1; M_CAPPED=$3; M_OTHER_DOWN=$4; fi
    if [ -n "$WAN_URL_UP" ]; then r=$(wan_measure_dir up 2>/dev/null || true); if [ -n "$r" ]; then set -- $r; M_UP=$1; [ "$3" = 1 ] && M_CAPPED=1; M_OTHER_UP=$4; fi; fi
    for pair in "$M_DOWN:$M_OTHER_DOWN" "$M_UP:$M_OTHER_UP"; do v=${pair%%:*}; o=${pair#*:}; [ "$o" = unknown ] && continue; awk -v v="$v" -v o="$o" 'BEGIN{exit !(v>0 && o>3 && o>v*0.08)}' && M_CONT=1; done
    return 0
}


WAN_BASELINE_CACHE=${PWB_WAN_BASELINE_CACHE:-$BASE/wan-baseline.last}
wan_cache_signature() {
    wan_load_conf; wan_provider_urls
    { printf '%s\n' "$WAN_PROVIDER" "$WAN_BASE_SECS" "$WAN_BASE_STREAMS" "$WAN_BASE_MAXMB" "$WAN_BASE_MAX_S" "$WAN_PING_N" "$WAN_URL_DOWN" "$WAN_URL_UP" "$WAN_URL_PING"; } | pwb_sum
}
wan_cache_load() {
    [ "${PWB_WAN_FORCE:-0}" != 1 ] || return 1
    [ -f "$WAN_BASELINE_CACHE" ] || return 1
    _now=$(date +%s); _at=$(sed -n 's/^epoch=//p' "$WAN_BASELINE_CACHE" | head -n1)
    case "$_at" in ''|*[!0-9]*) return 1 ;; esac
    [ $((_now - _at)) -ge 0 ] && [ $((_now - _at)) -le 1800 ] || return 1
    _sig=$(wan_cache_signature); _saved=$(sed -n 's/^signature=//p' "$WAN_BASELINE_CACHE" | head -n1)
    [ -n "$_sig" ] && [ "$_sig" = "$_saved" ] || return 1
    _conf_sum=$({ pwb_sum < "$WAN_CONF"; } 2>/dev/null)
    _saved_conf=$(sed -n 's/^config_checksum=//p' "$WAN_BASELINE_CACHE" | head -n1)
    [ -n "$_conf_sum" ] && [ "$_conf_sum" = "$_saved_conf" ] || return 1
    WAN_BASE_STATE=$(sed -n 's/^base_state=//p' "$WAN_BASELINE_CACHE" | head -n1)
    WAN_PATH=$(sed -n 's/^path=//p' "$WAN_BASELINE_CACHE" | head -n1)
    [ "$WAN_BASE_STATE" = measured ] && [ "$WAN_PATH" = verified ] || return 1
    WAN_BASE_DOWN=$(sed -n 's/^down_mbps=//p' "$WAN_BASELINE_CACHE" | head -n1); WAN_BASE_UP=$(sed -n 's/^up_mbps=//p' "$WAN_BASELINE_CACHE" | head -n1)
    WAN_BASE_PING=$(sed -n 's/^ping_ms=//p' "$WAN_BASELINE_CACHE" | head -n1)
    WAN_BASE_CONT=$(sed -n 's/^contaminated=//p' "$WAN_BASELINE_CACHE" | head -n1); WAN_BASE_CAPPED=$(sed -n 's/^capped=//p' "$WAN_BASELINE_CACHE" | head -n1)
    WAN_BASE_TIMEOUT=$(sed -n 's/^timeout=//p' "$WAN_BASELINE_CACHE" | head -n1); WAN_BASE_MS=$(sed -n 's/^duration_ms=//p' "$WAN_BASELINE_CACHE" | head -n1)
    WAN_BASE_ATTEMPTS=$(sed -n 's/^attempts=//p' "$WAN_BASELINE_CACHE" | head -n1)
    WAN_BASE_PROVIDER=$(sed -n 's/^provider=//p' "$WAN_BASELINE_CACHE" | head -n1)
    _cached_server=$(sed -n 's/^server=//p' "$WAN_BASELINE_CACHE" | head -n1)
    # Rebuild provider globals in this shell (signature calculation runs in a subshell).
    wan_load_conf; wan_provider_urls
    [ "$WAN_BASE_PROVIDER" = "$WAN_PROVIDER" ] && [ "$WAN_BASE_SERVER" = "$_cached_server" ] || return 1
    _cached_device=$(sed -n 's/^device=//p' "$WAN_BASELINE_CACHE" | head -n1)
    WAN_DEVICE=$(detect_wan_device 2>/dev/null || true)
    [ -n "$WAN_DEVICE" ] && [ "$WAN_DEVICE" = "$_cached_device" ] || return 1
    WAN_PATH_NOTE=recent_verified_baseline
    WAN_PROBE_OK=$(sed -n 's/^probe_ok=//p' "$WAN_BASELINE_CACHE" | head -n1)
    # Cached throughput is reusable only after a fresh route/policy/firewall proof.
    wan_verify_path
    [ "$WAN_PATH" = verified ] || return 1
    WAN_BASE_CACHED=1; return 0
}
wan_cache_save() {
    [ "$WAN_BASE_STATE" = measured ] && [ "$WAN_PATH" = verified ] || return 0
    _sig=$(wan_cache_signature); _tmp="$WAN_BASELINE_CACHE.tmp.$$"
    _conf_sum=$({ pwb_sum < "$WAN_CONF"; } 2>/dev/null)
    { echo "epoch=$(date +%s)"; echo "signature=$_sig"; echo "config_checksum=$_conf_sum"; echo "base_state=$WAN_BASE_STATE"; echo "path=$WAN_PATH"; echo "down_mbps=$WAN_BASE_DOWN"; echo "up_mbps=$WAN_BASE_UP"; echo "ping_ms=$WAN_BASE_PING"; echo "contaminated=$WAN_BASE_CONT"; echo "capped=$WAN_BASE_CAPPED"; echo "timeout=$WAN_BASE_TIMEOUT"; echo "duration_ms=$WAN_BASE_MS"; echo "attempts=$WAN_BASE_ATTEMPTS"; echo "provider=$WAN_BASE_PROVIDER"; echo "server=$WAN_BASE_SERVER"; echo "device=$WAN_DEVICE"; echo "probe_ok=$WAN_PROBE_OK"; } > "$_tmp" && chmod 600 "$_tmp" && mv -f "$_tmp" "$WAN_BASELINE_CACHE"
}

wan_no_baseline() {
    WAN_BASE_ATTEMPTED=0; WAN_BASE_CACHED=0
    WAN_BASE_STATE=not_run; WAN_BASE_DOWN=0; WAN_BASE_UP=0; WAN_BASE_PING=0; WAN_BASE_CONT=0; WAN_BASE_CAPPED=0; WAN_BASE_TIMEOUT=0
    WAN_BASE_ATTEMPTS=0; WAN_BASE_OTHER_DOWN=0; WAN_BASE_OTHER_UP=0; WAN_BASE_SERVER=""; WAN_BASE_PROVIDER=""; WAN_OTHER_PEAK=0; WAN_BASE_MS=0
    WAN_PATH=unverified; WAN_PATH_NOTE=not_run; WAN_EXIT_IP=""; WAN_PROBE_OK=0; WAN_DEVICE=$(detect_wan_device 2>/dev/null || true)
}
wan_baseline() {
    WAN_BASE_ATTEMPTED=1
    WAN_BASE_CACHED=0
    if wan_cache_load; then return 0; fi
    WAN_BASE_STATE=failed; WAN_BASE_DOWN=0; WAN_BASE_UP=0; WAN_BASE_PING=0; WAN_BASE_CONT=0; WAN_BASE_CAPPED=0; WAN_BASE_TIMEOUT=0
    WAN_BASE_ATTEMPTS=0; WAN_BASE_OTHER_DOWN=0; WAN_BASE_OTHER_UP=0; WAN_BASE_SERVER=""; WAN_OTHER_PEAK=0; WAN_PROBE_OK=0
    wan_load_conf; wan_provider_urls; WAN_BASE_PROVIDER=$WAN_PROVIDER
    WAN_BASE_RETRIES=0  # contamination is a label, never an automatic retry trigger
    bt0=$(now_ms); WAN_BASE_MAX_MS=$((WAN_BASE_MAX_S * 1000)); WAN_DEADLINE_MS=$((bt0 + WAN_BASE_MAX_MS))
    WAN_DEVICE=$(detect_wan_device 2>/dev/null || true); wan_verify_path
    if [ "$WAN_PATH" != verified ]; then
        WAN_BASE_STATE=not_run; WAN_BASE_MS=$(( $(now_ms) - bt0 )); [ "$WAN_BASE_MS" -ge "$WAN_BASE_MAX_MS" ] && WAN_BASE_TIMEOUT=1
        WAN_BASE_TIMEOUT=${WAN_BASE_TIMEOUT:-0}; WAN_BASE_CAPPED=$WAN_BASE_TIMEOUT; WAN_DEADLINE_MS=; return 0
    fi
    [ -n "$WAN_URL_DOWN$WAN_URL_UP" ] || { WAN_PATH_NOTE=provider_not_configured; WAN_BASE_STATE=not_run; WAN_BASE_MS=$(( $(now_ms) - bt0 )); WAN_DEADLINE_MS=; return 0; }
    WAN_BASE_ATTEMPTS=1; wan_attempt
    WAN_BASE_DOWN=$M_DOWN; WAN_BASE_UP=$M_UP; WAN_BASE_PING=$M_PING; WAN_BASE_CONT=$M_CONT; WAN_BASE_CAPPED=$M_CAPPED
    WAN_BASE_OTHER_DOWN=$M_OTHER_DOWN; WAN_BASE_OTHER_UP=$M_OTHER_UP
    WAN_BASE_MS=$(( $(now_ms) - bt0 ))
    if [ "$WAN_BASE_MS" -ge "$WAN_BASE_MAX_MS" ]; then WAN_BASE_TIMEOUT=1; WAN_BASE_CAPPED=1; fi
    for v in WAN_BASE_OTHER_DOWN WAN_BASE_OTHER_UP; do eval "x=\$$v"; [ "$x" = unknown ] && eval "$v=0"; done
    WAN_OTHER_PEAK=$(awk -v a="$WAN_BASE_OTHER_DOWN" -v b="$WAN_BASE_OTHER_UP" 'BEGIN{printf "%.2f",(a>b)?a:b}')
    if awk -v d="$WAN_BASE_DOWN" -v u="$WAN_BASE_UP" 'BEGIN{exit !(d>0||u>0)}'; then WAN_BASE_STATE=measured; else WAN_BASE_STATE=failed; fi
    WAN_DEADLINE_MS=
    wan_cache_save
    return 0
}

wan_override_read() {
    WAN_OVERRIDE_MBPS=0; WAN_OVERRIDE_DOWN_MBPS=0; WAN_OVERRIDE_UP_MBPS=0
    [ "${PWB_SCHEDULED:-0}" != 1 ] || return 1
    [ -f "$WAN_OVERRIDE_FILE" ] || return 1
    _claim="$WAN_OVERRIDE_FILE.claim.$$"
    mv "$WAN_OVERRIDE_FILE" "$_claim" 2>/dev/null || return 1
    _omd=$(sed -n 's/^down_mbps=//p' "$_claim" 2>/dev/null | head -n 1)
    _omu=$(sed -n 's/^up_mbps=//p' "$_claim" 2>/dev/null | head -n 1)
    _om=$(sed -n 's/^mbps=//p' "$_claim" 2>/dev/null | head -n 1)
    _oe=$(sed -n 's/^expiry=//p' "$_claim" 2>/dev/null | head -n 1)
    rm -f "$_claim"
    [ -n "$_omd" ] || _omd=$_om  # old single-value file = download-only
    case "$_omd:$_omu:$_oe" in *[!0-9.:]*|'') return 1 ;; esac
    _now=$(date +%s 2>/dev/null); case "$_now" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_oe" -gt "$_now" ] 2>/dev/null || return 1
    [ -n "$_omd" ] && awk -v v="$_omd" 'BEGIN{exit !(v>=10 && v<=1000)}' || [ -z "$_omd" ] || return 1
    [ -n "$_omu" ] && awk -v v="$_omu" 'BEGIN{exit !(v>=10 && v<=1000)}' || [ -z "$_omu" ] || return 1
    WAN_OVERRIDE_DOWN_MBPS=${_omd:-0}; WAN_OVERRIDE_UP_MBPS=${_omu:-0}
    WAN_OVERRIDE_MBPS=$(awk -v d="$WAN_OVERRIDE_DOWN_MBPS" -v u="$WAN_OVERRIDE_UP_MBPS" 'BEGIN{if(d>0&&u>0)printf "%.2f",(d<u?d:u);else if(d>0)printf "%.2f",d;else printf "%.2f",u}')
    [ "$(awk -v d="$WAN_OVERRIDE_DOWN_MBPS" -v u="$WAN_OVERRIDE_UP_MBPS" 'BEGIN{print (d>0||u>0)?1:0}')" = 1 ] || return 1
    return 0
}

wan_compute_caps() {
    WAN_DOWN_CAP=0; WAN_UP_CAP=0; WAN_CAP=0; WAN_SOURCE=none; WAN_CONFIDENCE=low; WAN_ESTIMATE=0
    _f=$(awk -v h="$WAN_HEADROOM" 'BEGIN{printf "%.4f",1-h/100}')
    if [ "$WAN_BASE_STATE" = measured ] && [ "$WAN_PATH" = verified ]; then
        WAN_DOWN_CAP=$(awk -v v="$WAN_BASE_DOWN" -v f="$_f" 'BEGIN{printf "%.2f",v*f}'); WAN_UP_CAP=$(awk -v v="$WAN_BASE_UP" -v f="$_f" 'BEGIN{printf "%.2f",v*f}')
        WAN_SOURCE=baseline; WAN_CONFIDENCE=high
        if [ "$WAN_BASE_CONT" = 1 ] || [ "$WAN_BASE_CAPPED" = 1 ] || [ "${WAN_BASE_TIMEOUT:-0}" = 1 ]; then WAN_CONFIDENCE=medium; fi
    fi
    WAN_OVERRIDE_MBPS=0; WAN_OVERRIDE_DOWN_MBPS=0; WAN_OVERRIDE_UP_MBPS=0
    if [ "${WAN_AWARE:-0}" = 1 ]; then
        # Claim a valid manual override on the next manual WAN-aware run even when
        # the Baseline later proves sufficient; it must never leak into a later run.
        wan_override_read 2>/dev/null || true
    fi
    _used=0
    if awk -v c="$WAN_DOWN_CAP" -v v="$WAN_OVERRIDE_DOWN_MBPS" 'BEGIN{exit !(c<=0&&v>0)}'; then
        WAN_DOWN_CAP=$(awk -v v="$WAN_OVERRIDE_DOWN_MBPS" -v f="$_f" 'BEGIN{printf "%.2f",v*f}'); _used=1
    fi
    if awk -v c="$WAN_UP_CAP" -v v="$WAN_OVERRIDE_UP_MBPS" 'BEGIN{exit !(c<=0&&v>0)}'; then
        WAN_UP_CAP=$(awk -v v="$WAN_OVERRIDE_UP_MBPS" -v f="$_f" 'BEGIN{printf "%.2f",v*f}'); _used=1
    fi
    if [ "$_used" = 1 ]; then
        [ "$WAN_SOURCE" = baseline ] && WAN_SOURCE=baseline+user-temp || WAN_SOURCE=user-temp
        WAN_CONFIDENCE=medium
    fi
    WAN_CAP=$(awk -v d="$WAN_DOWN_CAP" -v u="$WAN_UP_CAP" 'BEGIN{m=0; if(d>0)m=d; if(u>0&&(m==0||u<m))m=u; printf "%.2f",m}')
    WAN_ESTIMATE=$(awk -v d="$WAN_BASE_DOWN" -v u="$WAN_BASE_UP" -v k="$WAN_OVERRIDE_MBPS" 'BEGIN{m=0; if(d>0)m=d; if(u>0&&(m==0||u<m))m=u; if(m==0)m=k; printf "%.2f",m}')
    if [ -n "$WAN_DEVICE" ] && wan_counters_read "$WAN_DEVICE" >/dev/null 2>&1; then WAN_OBSERVER=sysfs-counters; else WAN_OBSERVER=unsupported; if [ "$WAN_SOURCE" = baseline ] && [ "$WAN_CONFIDENCE" = high ]; then WAN_CONFIDENCE=medium; fi; fi
}
wan_estimate_mb() {
    wan_load_conf 2>/dev/null || true; wan_provider_urls 2>/dev/null || true
    _dirs=0; [ -n "$WAN_URL_DOWN" ] && _dirs=$((_dirs + 1)); [ -n "$WAN_URL_UP" ] && _dirs=$((_dirs + 1)); _att=1
    echo $((WAN_BASE_STREAMS * WAN_BASE_MAXMB * _dirs * _att))
}
wan_history_append() { [ "${WAN_BASE_CACHED:-0}" != 1 ] || return 0; { [ "${WAN_BASE_STATE:-not_run}" != not_run ] || [ "${WAN_BASE_ATTEMPTED:-0}" = 1 ]; } || return 0; [ -n "$WAN_DEVICE$WAN_BASE_PROVIDER" ] || return 0; _now=$(date +%s); _tmp="$WAN_HISTORY.tmp.$$"; [ -f "$WAN_HISTORY" ] || printf 'epoch\trun\tdown_mbps\tup_mbps\tping_ms\tprovider\tserver\tstate\tpath\tcontaminated\tcapped\tdevice\texit_ip\n' > "$WAN_HISTORY" 2>/dev/null || return 0; printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$_now" "$1" "$WAN_BASE_DOWN" "$WAN_BASE_UP" "$WAN_BASE_PING" "$WAN_BASE_PROVIDER" "${WAN_BASE_SERVER:--}" "$WAN_BASE_STATE" "$WAN_PATH" "$WAN_BASE_CONT" "$WAN_BASE_CAPPED" "${WAN_DEVICE:--}" "${WAN_EXIT_IP:--}" >> "$WAN_HISTORY"; awk -F '\t' -v now="$_now" -v keep="$WAN_HISTORY_DAYS" -v max="$WAN_HISTORY_MAX_LINES" 'NR==1{print;next} $1+0 >= now-keep*86400 {l[++n]=$0} END{s=(n>max)?n-max+1:1; for(i=s;i<=n;i++)print l[i]}' "$WAN_HISTORY" > "$_tmp" 2>/dev/null && mv "$_tmp" "$WAN_HISTORY" || rm -f "$_tmp"; return 0; }
