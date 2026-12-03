-- pwbench â€” LuCI controller for the PassWall2 node speed-test panel
-- (c) local install, no external service required

module("luci.controller.pwbench", package.seeall)

local http = require "luci.http"
local sys = require "luci.sys"
local jsonc = require "luci.jsonc"
local fs = require "nixio.fs"
local uci = require "luci.model.uci"

local BASE = "/etc/pwbench"
local RUN = "/tmp/pwbench"
local RESULTS = BASE .. "/results"
local RUNNER = BASE .. "/runner.sh"
local EXITIP = BASE .. "/exitip.sh"
local ACTIVATE = BASE .. "/activate.sh"
local SUBUPDATE = BASE .. "/subupdate.sh"
local DIAG = BASE .. "/diag.sh"
local SUBUPDATE_STATE = RUN .. "/subupdate.state"
local SUBUPDATE_LOG = RUN .. "/subupdate.log"
local SUBUPDATE_HISTORY = BASE .. "/subupdate-history.log"
local STATE = RUN .. "/state"
local PROGRESS = RUN .. "/progress"
local LIVE = RUN .. "/live.tsv"
local WAN_STATE = RUN .. "/wan.state"
local ROUTER_STATE = RUN .. "/router.tsv"
local TMP = RUN .. "/tmp"
local CACHE = RUN .. "/cache"
local CONFIG = BASE .. "/config"
local PROFILES = BASE .. "/profiles"
local LOG = RUN .. "/run.log"
local PIDFILE = RUN .. "/engine.pid"
local RUNS_CACHE = CACHE .. "/runs.cache"
local APPLY_ID = RUN .. "/apply.id"
local APPLY_RC = RUN .. "/apply.rc"
local APPLYING = RUN .. "/applying"
local VERSION_FILE = BASE .. "/VERSION"
local SCHEDULE_LOG = BASE .. "/schedule-history.log"

local SITE_KEYS = { "g", "yt", "cg", "tg", "ig", "gm" }
local SITE_KEY_SET = { g = true, yt = true, cg = true, tg = true, ig = true, gm = true }
local IMPORT_PROTOCOLS = {
    vless = true, vmess = true, trojan = true, shadowsocks = true,
    shadowsocksr = true, ss = true, ssr = true, hysteria = true,
    hysteria2 = true, tuic = true, naive = true, socks = true, http = true,
    snell = true, anytls = true, juicity = true, mieru = true, sudoku = true,
    trusttunnel = true, ssh = true, wireguard = true
}
local RESOURCE_ACTIONS = {
    none = true, ["skip-heavy-low-ram"] = true,
    ["streams-1-low-ram"] = true, ["streams-2-low-ram"] = true,
    ["streams-3-low-ram"] = true
}

local RUNS_CACHE_TTL = 5
local runs_cache, runs_cache_at = nil, 0
local last_engine_alive = false
local last_completed_run = ""

-- ---------------------------------------------------------------- helpers
local function reply(data)
    http.header("Cache-Control", "no-store")
    http.prepare_content("application/json")
    http.write(jsonc.stringify(data))
end

-- helpers used by the file-security functions below must be declared first (Lua locals are only
-- visible after their declaration; an earlier use silently becomes a nil global)
local function trim(s)
    s = tostring(s or "")
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function shell_quote(value)
    return "'" .. tostring(value or ""):gsub("'", "'\"'\"'") .. "'"
end

local function octal_number(value)
    if type(value) ~= "string" or not value:match("^[0-7]+$") then return nil end
    local n = 0
    for i = 1, #value do n = n * 8 + tonumber(value:sub(i, i)) end
    return n
end

local function regular_file(path, maximum)
    local st = fs.stat(path)
    if not st or (st.type and st.type ~= "reg" and st.type ~= "file") then return false end
    if maximum and (not st.size or st.size < 0 or st.size > maximum) then return false end
    return sys.call("test -f " .. shell_quote(path) .. " && test ! -L " .. shell_quote(path)) == 0
end

local function secure_directory(path, strict)
    if sys.call("test -L " .. shell_quote(path)) == 0 then return false end
    local st = fs.stat(path)
    if not st or (st.type and st.type ~= "dir" and st.type ~= "directory") then return false end
    local owner, mode = tonumber(st.uid), tonumber(st.mode)
    if type(st.mode) == "string" then mode = octal_number(st.mode) or mode end
    local permissions_text
    if not owner or not mode then
        -- nixio.fs.stat() on some OpenWrt builds omits st_mode, and BusyBox may
        -- not provide the GNU `stat -c` applet. Parse BusyBox-compatible ls -ldn
        -- output instead; keep numeric owner/mode values from nixio when present.
        local raw = trim(sys.exec("ls -ldn " .. shell_quote(path) .. " 2>/dev/null") or "")
        local listed_permissions, numeric_owner = raw:match("^([^%s]+)%s+%d+%s+(%d+)")
        if not listed_permissions or #listed_permissions < 10 then return false end
        if not owner then owner = tonumber(numeric_owner) end
        if not mode then permissions_text = listed_permissions:sub(1, 10) end
    end
    if owner ~= 0 then return false end
    if mode then
        local permissions = mode % 4096
        if strict then return permissions == 448 end -- 0700
        return permissions % 2 == 0 and math.floor(permissions / 16) % 2 == 0 and
            math.floor(permissions / 2) % 2 == 0
    end
    if strict then return permissions_text == "drwx------" end
    return permissions_text:sub(6, 6) ~= "w" and permissions_text:sub(9, 9) ~= "w"
end

local function path_present(path)
    return fs.stat(path) ~= nil or sys.call("test -e " .. shell_quote(path) .. " -o -L " .. shell_quote(path)) == 0
end

local function ensure_runtime(create)
    if not secure_directory(RUN, true) then
        if not create or path_present(RUN) then return false end
        if sys.call("mkdir -m 700 " .. shell_quote(RUN) .. " 2>/dev/null") ~= 0 then return false end
    end
    if not secure_directory(RUN, true) then return false end
    for _, path in ipairs({ TMP, CACHE }) do
        if not secure_directory(path, true) then
            if path_present(path) then return false end
            if sys.call("mkdir -m 700 " .. shell_quote(path) .. " 2>/dev/null") ~= 0 then return false end
        end
        if not secure_directory(path, true) then return false end
    end
    return true
end

local function secure_temp(prefix, directory)
    if not ensure_runtime(true) then return nil end
    local stem = tostring(prefix or "tmp"):gsub("[^%w_%-]", "")
    if stem == "" then return nil end
    local option = directory and "-d " or ""
    local raw = trim(sys.exec("mktemp " .. option .. shell_quote(TMP .. "/" .. stem .. ".XXXXXX") ..
        " 2>/dev/null") or "")
    local expected = TMP:gsub("([^%w])", "%%%1") .. "/" .. stem:gsub("([^%w])", "%%%1") ..
        "%.[A-Za-z0-9]+$"
    if not raw:match("^" .. expected) then return nil end
    if directory then
        if not secure_directory(raw, true) then sys.call("rm -rf " .. shell_quote(raw)); return nil end
    else
        if not regular_file(raw) or sys.call("chmod 600 " .. shell_quote(raw) .. " 2>/dev/null") ~= 0 then
            os.remove(raw)
            return nil
        end
    end
    return raw
end

local function read_file(path, limit)
    if not regular_file(path, limit) then return nil end
    local f = io.open(path, "r")
    if not f then return nil end
    local data
    if limit then
        data = f:read(limit + 1)
        if data and #data > limit then f:close(); return nil end
    else
        data = f:read("*a")
    end
    f:close()
    return data or ""
end

local function read_kv(path, limit, max_lines)
    local result = {}
    local data = read_file(path, limit or 65536)
    if not data then return result end
    -- Keep the conservative 256-line default for config, profile, state and journal
    -- files. Result metadata may include up to 180 per-node transfer diagnostics.
    local line_limit = max_lines or 256
    if type(line_limit) ~= "number" or line_limit < 1 or line_limit > 512 or line_limit % 1 ~= 0 then
        return result
    end
    local lines = 0
    for line in data:gmatch("[^\r\n]+") do
        lines = lines + 1
        if lines > line_limit or #line > 8192 then return {} end
        local k, v = line:match("^([%w_]+)=(.*)$")
        if k then result[k] = v end
    end
    return result
end

local function read_runtime_kv(path)
    if not ensure_runtime(false) then return {} end
    return read_kv(path, 16384)
end

local function write_private_file(path, data)
    if not ensure_runtime(true) then return false end
    local tmp = secure_temp("cache", false)
    if not tmp then return false end
    local f = io.open(tmp, "w")
    if not f then os.remove(tmp); return false end
    local ok = pcall(f.write, f, data)
    f:close()
    if ok and sys.call("chmod 600 " .. shell_quote(tmp) .. " 2>/dev/null") == 0 and os.rename(tmp, path) then
        return true
    end
    os.remove(tmp)
    return false
end

local function read_json_cache(path, ip)
    if not ensure_runtime(false) or not regular_file(path, 65536) then return nil end
    local ok, value = pcall(jsonc.parse, read_file(path, 65536) or "")
    if not ok or type(value) ~= "table" or value.ip ~= ip then return nil end
    return value
end

local function split_tab(line)
    local out, pos = {}, 1
    while true do
        local i = line:find("\t", pos, true)
        if not i then
            out[#out + 1] = line:sub(pos)
            break
        end
        out[#out + 1] = line:sub(pos, i - 1)
        pos = i + 1
    end
    return out
end

local function num(v)
    local n = tonumber(v)
    if not n then return 0 end
    return n
end

local function valid_ipv4(value)
    if type(value) ~= "string" or not value:match("^%d+%.%d+%.%d+%.%d+$") then
        return false
    end
    for part in value:gmatch("%d+") do
        if #part > 3 or (#part > 1 and part:sub(1, 1) == "0") then return false end
        if tonumber(part) > 255 then return false end
    end
    return true
end

local function valid_cc(value)
    return type(value) == "string" and value:match("^[A-Z][A-Z]$") ~= nil
end

local function valid_run_id(value)
    if type(value) ~= "string" then return false end
    local y, m, d, hh, mm, ss = value:match(
        "^(%d%d%d%d)(%d%d)(%d%d)_(%d%d)(%d%d)(%d%d)$")
    if not y then return false end
    y, m, d, hh, mm, ss = tonumber(y), tonumber(m), tonumber(d),
        tonumber(hh), tonumber(mm), tonumber(ss)
    if m < 1 or m > 12 or hh > 23 or mm > 59 or ss > 59 then return false end
    local days = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    if y % 4 == 0 and (y % 100 ~= 0 or y % 400 == 0) then days[2] = 29 end
    return d >= 1 and d <= days[m]
end

local function number_in_range(value, minimum, maximum, integer)
    if type(value) ~= "string" or value == "" then return false end
    local pattern = integer and "^%-?%d+$" or "^%-?%d+%.?%d*$"
    if not value:match(pattern) then return false end
    local n = tonumber(value)
    return n ~= nil and n == n and n >= minimum and n <= maximum
end

local function clean_geo_text(value, maximum)
    if type(value) ~= "string" then return "" end
    local text = value:gsub("[%z\1-\31\127]", " ")
    text = text:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    text = text:gsub("%a[%w+.-]*://%S+", "[redacted]")
    if #text > maximum then text = text:sub(1, maximum) end
    return text
end

local function valid_node_streams(value)
    if type(value) ~= "string" or #value > 512 then return nil end
    if value == "" then return "" end
    if value ~= trim(value) then return nil end
    local seen, out = {}, {}
    for item in value:gmatch("[^,]+") do
        local node, streams = item:match("^([A-Za-z0-9_-]+)=([1-8])$")
        if not node or seen[node] then return nil end
        seen[node] = true
        out[#out + 1] = item
        if #out > 40 then return nil end
    end
    if #out == 0 or table.concat(out, ",") ~= value then return nil end
    return value
end

local function valid_flag_list(value)
    if type(value) ~= "string" or #value > 1024 then return nil end
    if value == "" or value == "-" then return value end
    local seen, out = {}, {}
    for flag in value:gmatch("[^,]+") do
        if not flag:match("^[a-z][a-z0-9_%-]*$") or seen[flag] then return nil end
        seen[flag] = true
        out[#out + 1] = flag
        if #out > 32 then return nil end
    end
    if #out == 0 or table.concat(out, ",") ~= value then return nil end
    return value
end

local function config_integer(values, key, default, minimum, maximum)
    local value = values[key]
    if value == nil then return default end
    if not number_in_range(value, minimum, maximum, true) then return default end
    return math.floor(tonumber(value))
end

local function snapshot_number(values, key, minimum, maximum, integer)
    local value = values[key]
    if value == nil or value == "unsupported" then return "unsupported" end
    if not number_in_range(value, minimum, maximum, integer) then return "unsupported" end
    local n = tonumber(value)
    return integer and tostring(math.floor(n)) or tostring(n)
end

local function snapshot_list(value)
    if type(value) ~= "string" or #value > 512 then return "" end
    if value == "" or value == "unsupported" then return value end
    if not value:match("^[A-Za-z0-9_,%s%-]+$") or value:find("[%z\1-\31\127]") then return "" end
    return value
end

local function parse_tsv(path)
    local data = read_file(path, 1024 * 1024)
    if not data or data == "" then return {} end
    local header
    local rows = {}

    for line in data:gmatch("[^\r\n]+") do
        if not header then
            header = split_tab(line)
        else
            local f = split_tab(line)
            local row = {}
            for i, key in ipairs(header) do
                row[key] = f[i] or ""
            end
            rows[#rows + 1] = row
        end
    end
    return rows, header
end

local function series_list(s)
    local out = {}
    if not s or s == "-" or s == "" then return out end
    for v in s:gmatch("[^,]+") do
        local n = tonumber(v)
        if n and n > 0 then out[#out + 1] = n end
    end
    return out
end

local function node_obj(row)
    local sites = {}
    for _, key in ipairs(SITE_KEYS) do
        sites[key] = num(row["s_" .. key] or "-1")
    end
    return {
        node = row.node or "",
        remarks = row.remarks or "",
        proto = row.proto or "",
        engine = row.engine or "",
        stage = row.stage or "quick",
        status = row.status or "",
        score = num(row.score),
        ok = num(row.ok),
        probes = num(row.probes),
        loss = num(row.loss),
        lat_min = num(row.lat_min),
        lat_avg = num(row.lat_avg),
        lat_max = num(row.lat_max),
        jitter = num(row.jitter),
        cold = num(row.cold),
        down = num(row.down),
        up = num(row.up),
        bloat_avg = num(row.bloat_avg or "-1"),
        bloat_delta = num(row.bloat_delta or "-1"),
        ip = row.ip or "",
        cc = row.cc or "",
        sites = sites,
        series = series_list(row.series),
        sample_series = row.series or "",
        streams_requested = num(row.streams_requested),
        streams_peak = num(row.streams_peak),
        wan_paused_ms = num(row.wan_paused_ms),
        started_epoch = num(row.started_epoch),
        finished_epoch = num(row.finished_epoch),
        elapsed_ms = num(row.elapsed_ms),
        validity_flags = row.validity_flags or ""
    }
end

local META_ORDER = {
    "run", "router", "host", "source", "mode", "total", "tested",
    "quick_ok", "quick_dead", "quick_unstable", "quick_start_fail",
    "ok", "dead", "unstable", "full", "full_ok", "full_dead",
    "full_unstable", "full_start_fail", "top", "full_top", "mid_top",
    "mid_streams", "mid_mb", "mid", "mid_ok", "mid_dead", "mid_unstable",
    "mid_start_fail", "mem_available_kb", "disk_available_kb",
    "mid_streams_effective", "streams_effective", "resource_action",
    "mid_resource_action", "full_resource_action", "bufferbloat",
    "upload_enabled", "samples", "dref", "streams", "dl_bytes", "sites", "best",
    "best_score", "started", "finished", "elapsed", "imported_at", "imported_from",
    "result_schema", "parallel_mode", "parallel_nodes", "parallel_effective_peak", "max_total_streams", "wan_aware",
    "wan_target_mbps", "wan_headroom_pct", "wan_estimate_mbps", "wan_source",
    "wan_confidence", "wan_cap_mbps", "wan_peak_mbps", "wan_pause_events",
    "wan_paused_ms", "router_cpu_avg_pct", "router_cpu_max_pct",
    "router_mem_min_kb", "router_temp_max_c", "router_freq_avg_khz",
    "t_probe_ms", "t_wan_ms", "t_mid_ms", "t_full_ms", "t_publish_ms",
    "clock_precision", "validity_score", "validity_class", "validity_flags",
    "validity_scope", "wan_known_mbps", "node_streams", "wan_observer", "wan_device", "wan_probe_ok",
    "wan_direction", "wan_down_limit_mbps", "wan_up_limit_mbps", "wan_admission_waits", "wan_admission_wait_ms",
    "selected_nodes", "valid_nodes", "excluded_nodes", "transfer_diag_rows",
    "transfer_partial_samples", "transfer_invalid_samples", "transfer_error_rows",
    "data_down_bytes", "data_up_bytes", "data_total_bytes", "wan_rx_bytes", "wan_tx_bytes", "transfer_timeout_sec",
    "transfer_wait_failures", "transfer_spawn_missing_rows", "transfer_aggregate_failures", "transfer_reason_rows", "node_timeouts",
    "wan_limited_nodes", "router_cpu_over85_samples",
    "config_version", "wan_base_state", "wan_base_down_mbps", "wan_base_up_mbps", "wan_base_ping_ms",
    "wan_base_provider", "wan_base_server", "wan_base_contaminated", "wan_base_capped", "wan_base_timeout", "wan_base_attempts",
    "wan_base_ms", "wan_path", "wan_path_note", "wan_down_cap_mbps", "wan_up_cap_mbps", "line_mbps", "line_source", "dref_effective", "wan_override_mbps", "wan_override_down_mbps", "wan_override_up_mbps",
    "wan_other_peak_mbps", "wan_admission_timeouts", "score_method", "wan_base_cached"
}
local META_KNOWN = {}
for _, key in ipairs(META_ORDER) do META_KNOWN[key] = true end

local META_NUMERIC = {
    total = { 0, 100000, true }, tested = { 0, 100000, true },
    quick_ok = { 0, 100000, true }, quick_dead = { 0, 100000, true },
    quick_unstable = { 0, 100000, true }, quick_start_fail = { 0, 100000, true },
    ok = { 0, 100000, true }, dead = { 0, 100000, true },
    unstable = { 0, 100000, true }, full = { 0, 100000, true },
    full_ok = { 0, 100000, true }, full_dead = { 0, 100000, true },
    full_unstable = { 0, 100000, true }, full_start_fail = { 0, 100000, true },
    top = { 1, 100000, true }, full_top = { 1, 100000, true },
    mid_top = { 1, 100000, true }, mid_streams = { 1, 4, true },
    mid_mb = { 1, 4, true }, mid = { 0, 100000, true },
    mid_ok = { 0, 100000, true }, mid_dead = { 0, 100000, true },
    mid_unstable = { 0, 100000, true }, mid_start_fail = { 0, 100000, true },
    mem_available_kb = { 0, 4294967295, true },
    disk_available_kb = { 0, 4294967295, true },
    mid_streams_effective = { 0, 4, true }, streams_effective = { 0, 8, true },
    samples = { 3, 20, true }, dref = { 10, 1000, true }, streams = { 1, 8, true },
    dl_bytes = { 0, 20000000, true }, best_score = { 0, 100, false, true },
    started = { 0, 4102444800, true }, finished = { 0, 4102444800, true },
    elapsed = { 0, 31536000, true }, imported_at = { 0, 4102444800, true },
    result_schema = { 1, 2, true }, parallel_nodes = { 1, 4, true },
    max_total_streams = { 4, 16, true }, wan_aware = { 0, 1, true },
    wan_target_mbps = { 50, 1000, true }, wan_headroom_pct = { 10, 40, true },
    wan_known_mbps = { 0, 1000, true }, wan_probe_ok = { 0, 1, true },
    parallel_effective_peak = { 0, 4, true }, wan_down_limit_mbps = { 0, 1000, true },
    wan_up_limit_mbps = { 0, 1000, true }, wan_admission_waits = { 0, 1000000000, true },
    wan_admission_wait_ms = { 0, 31536000000, true },
    wan_estimate_mbps = { 0, 1000000000, false, false, true },
    wan_cap_mbps = { 0, 1000000000, false, false, true },
    wan_peak_mbps = { 0, 1000000000, false, false, true },
    wan_pause_events = { 0, 1000000000, true }, wan_paused_ms = { 0, 31536000000, true },
    selected_nodes = { 0, 100000, true }, valid_nodes = { 0, 100000, true }, excluded_nodes = { 0, 100000, true },
    transfer_diag_rows = { 0, 1000000000, true }, transfer_partial_samples = { 0, 1000000000, true },
    data_down_bytes = { 0, 100000000000000, true }, data_up_bytes = { 0, 100000000000000, true },
    data_total_bytes = { 0, 100000000000000, true }, wan_rx_bytes = { 0, 100000000000000, true },
    wan_tx_bytes = { 0, 100000000000000, true }, transfer_timeout_sec = { 10, 60, true },
    transfer_invalid_samples = { 0, 1000000000, true }, transfer_error_rows = { 0, 1000000000, true },
    transfer_wait_failures = { 0, 1000000000, true }, transfer_spawn_missing_rows = { 0, 1000000000, true },
    transfer_aggregate_failures = { 0, 1000000000, true }, transfer_reason_rows = { 0, 1000000000, true },
    node_timeouts = { 0, 100000, true },
    wan_limited_nodes = { 0, 1000000000, true },
    config_version = { 1, 99, true },
    wan_base_down_mbps = { 0, 1000000000, false, false, true },
    wan_base_up_mbps = { 0, 1000000000, false, false, true },
    wan_base_ping_ms = { 0, 1000000, false, false, true },
    wan_base_contaminated = { 0, 1, true }, wan_base_capped = { 0, 1, true }, wan_base_timeout = { 0, 1, true },
    wan_base_attempts = { 0, 10, true }, wan_base_ms = { 0, 31536000000, true },
    wan_down_cap_mbps = { 0, 1000000000, false, false, true },
    wan_up_cap_mbps = { 0, 1000000000, false, false, true },
    wan_other_peak_mbps = { 0, 1000000000, false },
    line_mbps = { 0, 1000000000, false, false, true },
    dref_effective = { 0, 1000, true },
    wan_override_mbps = { 0, 1000, true }, wan_override_down_mbps = { 0, 1000, true }, wan_override_up_mbps = { 0, 1000, true },
    wan_admission_timeouts = { 0, 1000000, true },
    router_cpu_avg_pct = { 0, 100, false, false, true },
    router_cpu_max_pct = { 0, 100, false, false, true },
    router_cpu_over85_samples = { 0, 1000000000, true },
    router_mem_min_kb = { 0, 4294967295, true, false, true },
    router_temp_max_c = { -100, 300, false, false, true },
    router_freq_avg_khz = { 0, 10000000, true, false, true },
    t_probe_ms = { 0, 31536000000, true }, t_wan_ms = { 0, 31536000000, true },
    t_mid_ms = { 0, 31536000000, true }, t_full_ms = { 0, 31536000000, true },
    t_publish_ms = { 0, 31536000000, true }, validity_score = { 0, 100, false }
}
local META_ENUMS = {
    router = { home = true, shop = true, unknown = true },
    parallel_mode = { auto = true, manual = true },
    wan_direction = { both = true, download = true, upload = true },
    source = { ["local"] = true, import = true },
    mode = { quick = true, normal = true, full = true, custom = true },
    mid_resource_action = RESOURCE_ACTIONS,
    full_resource_action = RESOURCE_ACTIONS,
    bufferbloat = { ["0"] = true, ["1"] = true },
    upload_enabled = { ["0"] = true, ["1"] = true },
    imported_from = { home = true, shop = true, unknown = true },
    wan_base_state = { measured = true, failed = true, not_run = true },
    score_method = { ["baseline-normalized"] = true, ["latency-reliability-only"] = true, unsupported = true },
    wan_base_cached = { ["0"] = true, ["1"] = true },
    wan_path = { verified = true, unverified = true, failed = true },
    wan_path_note = { ok = true, no_wan_device = true, route_device_mismatch = true, output_hook_diversion_possible = true,
        nft_unavailable = true, exit_ip_unknown = true, exit_ip_equals_node = true, provider_not_configured = true, not_run = true, timeout = true,
        provider_host_missing = true, provider_endpoints_different_hosts = true, dns_resolver_unavailable = true,
        provider_dns_unresolved = true, iproute2_unavailable = true, route_lookup_unavailable = true,
        route_device_missing = true, additional_policy_rules = true, route_tables_unavailable = true,
        nft_inspection_failed = true, nft_output_policy_present = true, iptables_inspection_failed = true,
        iptables_output_policy_present = true, firewall_inspection_unavailable = true, provider_probe_failed = true,
        route_policy_firewall_checked = true },
    wan_base_provider = { cloudflare = true, hetzner = true, ovh = true, cachefly = true, librespeed = true, custom = true, none = true },
    wan_source = { none = true, baseline = true, ["baseline+user"] = true, ["baseline+user-temp"] = true, ["user-temp"] = true, prior = true, ["prior+direct-light"] = true, ["direct-light"] = true, light = true, user = true, default = true, unsupported = true },
    line_source = { none = true, baseline = true, ["user-temp"] = true, user = true, target = true, unsupported = true },
    wan_observer = { ["sysfs-counters"] = true, ["bound-interface"] = true, ["direct-bound-interface"] = true, ["user-known"] = true, worker = true, unsupported = true },
    wan_confidence = { high = true, medium = true, low = true, unsupported = true },
    clock_precision = { seconds = true, milliseconds = true, unsupported = true },
    validity_class = { valid = true, usable_with_caveats = true, impaired = true, inconclusive = true },
    validity_scope = { connection_only = true, speed = true, comparative = true }
}
local UNSUPPORTED_META_SENSORS = {
    "wan_estimate_mbps", "wan_cap_mbps", "wan_peak_mbps",
    "router_cpu_avg_pct", "router_cpu_max_pct", "router_mem_min_kb",
    "router_temp_max_c", "router_freq_avg_khz"
}

local function valid_meta_sites(value)
    if type(value) ~= "string" or value == "" then return nil end
    local seen, out = {}, {}
    for site in value:gmatch("[^,]+") do
        if not SITE_KEY_SET[site] or seen[site] then return nil end
        seen[site] = true
        out[#out + 1] = site
    end
    if #out == 0 or table.concat(out, ",") ~= value then return nil end
    return table.concat(out, ",")
end

local function valid_resource_summary(value)
    if type(value) ~= "string" then return false end
    if RESOURCE_ACTIONS[value] then return true end
    local mid, full = value:match("^mid:([^,]+),full:([^,]+)$")
    return mid ~= nil and RESOURCE_ACTIONS[mid] and RESOURCE_ACTIONS[full]
end

local function sanitize_meta(meta, run, strict)
    if strict and (not valid_run_id(run) or meta.run ~= run) then
        return nil, "metadata run ID does not match filenames"
    end
    local clean = { run = run }
    for key, value in pairs(meta) do
        if key == "run" then
            -- normalized below
        elseif not META_KNOWN[key] then
            if strict then return nil, "metadata contains an unsupported key" end
        else
            local rule = META_NUMERIC[key]
            if rule then
                if rule[5] and value == "unsupported" then
                    clean[key] = "unsupported"
                elseif number_in_range(value, rule[1], rule[2], rule[3]) then
                    local n = tonumber(value)
                    if rule[4] then clean[key] = string.format("%.1f", n)
                    elseif rule[3] then clean[key] = tostring(math.floor(n))
                    else clean[key] = tostring(n) end
                elseif strict then
                    return nil, "metadata numeric value is invalid"
                end
            elseif key == "wan_source" and value == "prior+light" then
                -- Early schema-2 engines used this combined label. Normalize it
                -- to the public enum while retaining the prior estimate source.
                clean.wan_source = "prior"
            elseif META_ENUMS[key] then
                if type(value) == "string" and META_ENUMS[key][value] then
                    clean[key] = value
                elseif strict then
                    return nil, "metadata enum value is invalid"
                end
            elseif key == "sites" then
                local sites = valid_meta_sites(value)
                if sites then clean.sites = sites
                elseif strict then return nil, "metadata sites value is invalid" end
            elseif key == "resource_action" then
                if valid_resource_summary(value) then clean.resource_action = value
                elseif strict then return nil, "metadata resource action is invalid" end
            elseif key == "node_streams" then
                local streams = valid_node_streams(value)
                if streams then clean.node_streams = streams
                elseif strict then return nil, "metadata node stream map is invalid" end
            elseif key == "validity_flags" then
                local flags = valid_flag_list(value)
                if flags then clean.validity_flags = flags
                elseif strict then return nil, "metadata validity flags are invalid" end
            elseif key == "wan_device" then
                if type(value) == "string" and #value <= 64 and (value == "" or value:match("^[A-Za-z0-9_.:@%-]+$")) then
                    clean.wan_device = value
                elseif strict then return nil, "metadata WAN device is invalid" end
            elseif key == "wan_base_server" then
                if type(value) == "string" and #value <= 255 and (value == "none" or value:match("^[A-Za-z0-9_.%-]+$")) then
                    clean.wan_base_server = value
                elseif strict then return nil, "metadata WAN server is invalid" end
            elseif key == "host" then
                if type(value) == "string" and not value:find("[%z\1-\31\127]") then
                    local host = trim(value)
                    if host ~= "" and #host <= 255 then clean.host = host
                    elseif strict then return nil, "metadata host is invalid" end
                elseif strict then
                    return nil, "metadata host is invalid"
                end
            elseif key == "best" then
                if type(value) == "string" and #value <= 128 and
                   (value == "" or value:match("^[A-Za-z0-9_%-]+$")) then
                    clean.best = value
                elseif strict then
                    return nil, "metadata best node is invalid"
                end
            end
        end
    end
    if clean.started and clean.finished and tonumber(clean.finished) < tonumber(clean.started) then
        if strict then return nil, "metadata timestamps are invalid" end
        clean.finished, clean.elapsed = nil, nil
    end
    for _, key in ipairs(UNSUPPORTED_META_SENSORS) do
        if clean[key] == nil then clean[key] = "unsupported" end
    end
    if clean.router_cpu_avg_pct == "unsupported" and clean.router_cpu_max_pct == "0" then
        clean.router_cpu_max_pct = "unsupported"
    end
    if clean.mode == "quick" and clean.wan_peak_mbps == "0" then
        clean.wan_peak_mbps = "unsupported"
    end
    local defaults = {
        parallel_nodes = "1", max_total_streams = "8", wan_aware = "0",
        wan_target_mbps = "225", wan_headroom_pct = "20", wan_known_mbps = "0",
        node_streams = "", wan_pause_events = "0", wan_paused_ms = "0",
        wan_observer = "unsupported", wan_limited_nodes = "0",
        wan_base_state = "not_run", wan_path = "unverified", wan_path_note = "not_run",
        wan_base_provider = "none", wan_base_server = "none", wan_base_contaminated = "0",
        wan_base_capped = "0", wan_admission_timeouts = "0",
        router_cpu_over85_samples = "0", t_probe_ms = "0", t_wan_ms = "0",
        data_down_bytes = "0", data_up_bytes = "0", data_total_bytes = "0", wan_rx_bytes = "0", wan_tx_bytes = "0",
        t_mid_ms = "0", t_full_ms = "0", t_publish_ms = "0",
        clock_precision = "milliseconds", validity_class = "inconclusive", validity_flags = ""
    }
    for key, value in pairs(defaults) do
        if clean[key] == nil then clean[key] = value end
    end
    if clean.wan_source == nil then clean.wan_source = "unsupported" end
    if clean.wan_confidence == nil then clean.wan_confidence = "unsupported" end
    if clean.validity_scope == nil then
        clean.validity_scope = (clean.mode == "quick") and "connection_only" or "comparative"
    end
    return clean
end

local function validate_result_files(run)
    if not valid_run_id(run) or not regular_file(RESULTS .. "/" .. run .. ".meta", 65536) then
        return false, 0
    end
    local total, has_tsv = 0, false
    for _, ext in ipairs({ ".meta", ".quick.tsv", ".mid.tsv", ".full.tsv" }) do
        local path = RESULTS .. "/" .. run .. ext
        if ext ~= ".meta" and fs.stat(path) then
            if not regular_file(path, 1024 * 1024) then return false, 0 end
            has_tsv = true
        end
        local st = fs.stat(path)
        if st and st.size then total = total + st.size end
        if total > 4 * 1024 * 1024 then return false, 0 end
    end
    return has_tsv, total
end

local function has_node_flag(flags, wanted)
    if type(flags) ~= "string" or flags == "" or flags == "-" then return false end
    for flag in flags:gmatch("[^,]+") do
        if flag == wanted then return true end
    end
    return false
end

local function node_speed_valid(row)
    -- Legacy result files without validity_flags remain compatible.
    return not has_node_flag(row and row.validity_flags, "speed")
end

local function list_runs()
    local runs = {}
    if not secure_directory(RESULTS, false) then return runs end
    for name in fs.dir(RESULTS) do
        local run = name:match("^(%d%d%d%d%d%d%d%d_%d%d%d%d%d%d)%.meta$")
        if run and validate_result_files(run) then
            local path = RESULTS .. "/" .. name
            local st = fs.stat(path)
            local meta = read_kv(path, 65536, 512)
            local size = 0
            for _, ext in ipairs({ ".meta", ".quick.tsv", ".mid.tsv", ".full.tsv" }) do
                local sf = fs.stat(RESULTS .. "/" .. run .. ext)
                if sf and sf.size then size = size + sf.size end
            end
            local full_best, full_best_score = nil, -1
            for _, row in ipairs(parse_tsv(RESULTS .. "/" .. run .. ".full.tsv")) do
                local score = tonumber(row.score) or 0
                if row.status == "OK" and node_speed_valid(row) and score > full_best_score then
                    full_best, full_best_score = row, score
                end
            end
            local best_label = full_best and (trim(full_best.remarks) ~= "" and trim(full_best.remarks) or full_best.node) or ""
            runs[#runs + 1] = {
                run = run,
                mode = meta.mode or "",
                router = meta.router or "unknown",
                source = meta.source or "local",
                total = num(meta.total),
                tested = num(meta.tested),
                ok = num(meta.ok),
                dead = num(meta.dead),
                unstable = num(meta.unstable),
                full = num(meta.full),
                best = best_label,
                best_score = full_best and full_best_score or 0,
                started = num(meta.started),
                finished = num(meta.finished),
                elapsed = num(meta.elapsed),
                mtime = (st and st.mtime) or 0,
                size = size,
                has_mid = fs.stat(RESULTS .. "/" .. run .. ".mid.tsv") and true or false,
                has_full = fs.stat(RESULTS .. "/" .. run .. ".full.tsv") and true or false
            }
        end
    end
    table.sort(runs, function(a, b) return a.run > b.run end)
    return runs
end

local function write_runs_cache(list, cached_at)
    local record = {
        at = cached_at, runs = list, completed_run = last_completed_run,
        engine_alive = last_engine_alive
    }
    local encoded_ok, encoded = pcall(jsonc.stringify, record)
    if not encoded_ok or type(encoded) ~= "string" then return end
    local tmp = secure_temp("runs-cache", false)
    if not tmp then return end
    local file = io.open(tmp, "w")
    if not file then os.remove(tmp); return end
    local written_ok = pcall(file.write, file, encoded)
    file:close()
    if written_ok and sys.call("chmod 600 " .. shell_quote(tmp) .. " 2>/dev/null") == 0 and
       os.rename(tmp, RUNS_CACHE) then
        return
    end
    os.remove(tmp)
end

local function invalidate_runs()
    runs_cache, runs_cache_at = nil, 0
    os.remove(RUNS_CACHE)
end

local function set_runs_cache(list)
    runs_cache = list
    runs_cache_at = os.time()
    write_runs_cache(list, runs_cache_at)
end

local function cached_runs(force)
    local now = os.time()
    if force or not runs_cache or runs_cache_at > now or now - runs_cache_at >= RUNS_CACHE_TTL then
        if not force and not runs_cache then
            local st = ensure_runtime(false) and fs.stat(RUNS_CACHE)
            if st and st.size and st.size > 0 and st.size <= 1024 * 1024 and regular_file(RUNS_CACHE, 1024 * 1024) then
                local parse_ok, cached = pcall(jsonc.parse, read_file(RUNS_CACHE) or "")
                if not parse_ok then cached = nil end
                local cached_at = (type(cached) == "table" and type(cached.at) == "number") and cached.at or nil
                if type(cached) == "table" and type(cached.runs) == "table" and
                   cached_at and cached_at <= now and now - cached_at < RUNS_CACHE_TTL then
                    local valid = true
                    for _, run in ipairs(cached.runs) do
                        if type(run) ~= "table" or not valid_run_id(run.run) then
                            valid = false
                            break
                        end
                    end
                    if valid then
                        runs_cache, runs_cache_at = cached.runs, cached_at
                        if type(cached.completed_run) == "string" then
                            last_completed_run = cached.completed_run
                        end
                        if type(cached.engine_alive) == "boolean" then
                            last_engine_alive = cached.engine_alive
                        end
                        return runs_cache
                    end
                end
            end
        end
        runs_cache = list_runs()
        runs_cache_at = now
        write_runs_cache(runs_cache, runs_cache_at)
    end
    return runs_cache
end

local function latest_run()
    local runs = cached_runs()
    if #runs == 0 then return nil end
    return runs[1].run
end

local function load_run(run)
    if not validate_result_files(run) then return nil end
    local raw_meta = read_kv(RESULTS .. "/" .. run .. ".meta", 65536, 512)
    local meta = sanitize_meta(raw_meta, run, false) or { run = run }
    local quick = parse_tsv(RESULTS .. "/" .. run .. ".quick.tsv")
    local mid = parse_tsv(RESULTS .. "/" .. run .. ".mid.tsv")
    local full = parse_tsv(RESULTS .. "/" .. run .. ".full.tsv")

    local by_node = {}
    for _, r in ipairs(quick) do
        by_node[r.node] = node_obj(r)
    end
    for _, r in ipairs(mid) do
        if r.node and r.node ~= "" then
            by_node[r.node] = node_obj(r)
        end
    end
    for _, r in ipairs(full) do
        if r.node and r.node ~= "" then
            by_node[r.node] = node_obj(r)
        end
    end

    local nodes = {}
    for _, n in pairs(by_node) do
        nodes[#nodes + 1] = n
    end
    local stage_order = { full = 1, mid = 2, quick = 3 }
    table.sort(nodes, function(a, b)
        local sa = stage_order[a.stage] or 9
        local sb = stage_order[b.stage] or 9
        if sa ~= sb then return sa < sb end
        local av = node_speed_valid(a)
        local bv = node_speed_valid(b)
        if av ~= bv then return av end
        if a.stage == "mid" and a.down ~= b.down then return a.down > b.down end
        if a.score == b.score then return a.node < b.node end
        return a.score > b.score
    end)

    return {
        run = run,
        meta = meta,
        nodes = nodes,
        updated = (function()
            local s = fs.stat(RESULTS .. "/" .. run .. ".quick.tsv")
            return (s and s.mtime) or 0
        end)()
    }
end

local function engine_alive()
    if not ensure_runtime(false) then return false end
    local pid = trim(read_file(PIDFILE, 64) or "")
    if not pid:match("^%d+$") then return false end
    if sys.call("kill -0 " .. pid .. " 2>/dev/null") ~= 0 then return false end
    local cmd = read_file("/proc/" .. pid .. "/cmdline", 4096)
    return cmd ~= nil and cmd:find("engine.sh", 1, true) ~= nil
end

local function valid_apply_id(value)
    return type(value) == "string" and #value >= 8 and #value <= 128 and
        value:match("^[A-Za-z0-9_%-]+$") ~= nil
end

local function activation_helper_alive(apply_id)
    for name in fs.dir("/proc") do
        if name:match("^%d+$") then
            local cmd = read_file("/proc/" .. name .. "/cmdline", 4096)
            if cmd and cmd:find("activate.sh", 1, true) and
               (not apply_id or cmd:find(apply_id, 1, true)) then
                return true
            end
        end
    end
    return false
end

local function parse_apply_rc(raw, apply_id)
    if not apply_id or raw == "" then return nil end
    local id, rc = raw:match("^([A-Za-z0-9_%-]+)%s+(-?%d+)$")
    if not id then id, rc = raw:match("^([A-Za-z0-9_%-]+)[:=](-?%d+)$") end
    if not id then id, rc = raw:match("^apply_id=([A-Za-z0-9_%-]+)%s+rc=(-?%d+)$") end
    if not id then id, rc = raw:match("^rc=(-?%d+)%s+apply_id=([A-Za-z0-9_%-]+)$")
        if id then id, rc = rc, id end
    end
    if id ~= apply_id or not rc then return nil end
    rc = tonumber(rc)
    if not rc or rc < 0 or rc > 255 then return nil end
    return tostring(rc)
end

local function apply_snapshot(requested)
    local result = { applying = false, apply_id = "", apply_rc = "" }
    if not ensure_runtime(false) then return result end
    local current = trim(read_file(APPLY_ID, 128) or "")
    if not valid_apply_id(current) then current = "" end
    result.apply_id = current
    if requested and requested ~= "" and (not valid_apply_id(requested) or requested ~= current) then
        result.apply_id = current
        return result
    end
    local marker = trim(read_file(APPLYING, 512) or "")
    local raw_rc = trim(read_file(APPLY_RC, 256) or "")
    result.apply_rc = parse_apply_rc(raw_rc, current) or ""
    if result.apply_rc ~= "" then result.applying = false; return result end
    if marker ~= "" and activation_helper_alive(current ~= "" and current or nil) then
        result.applying = true
    end
    return result
end

local function new_apply_id()
    local value = trim(read_file("/proc/sys/kernel/random/uuid", 128) or "")
    if valid_apply_id(value) then return value end
    local tmp = secure_temp("apply-id", false)
    if not tmp then return nil end
    value = tmp:match("([^/]+)$") or ""
    os.remove(tmp)
    return valid_apply_id(value) and value or nil
end

local function count_nodes()
    local cursor = uci.cursor()
    local n = 0
    cursor:foreach("passwall2", nil, function(s)
        local proto = s.protocol or ""
        local eng = string.lower(s.type or "")
        if s[".name"] ~= "examplenode" and proto ~= "" and proto ~= "_shunt"
            and proto ~= "_balancing" and proto ~= "_iface"
            and proto ~= "_urltest" and (eng == "xray" or eng == "sing-box") then
            n = n + 1
        end
    end)
    return n
end

local WAN_CONF = BASE .. "/wan.conf"
local WAN_OVERRIDE_FILE = "/tmp/pwbench/wan-override"
local WAN_PROVIDERS = { cloudflare = true, hetzner = true, ovh = true, cachefly = true, librespeed = true, custom = true }
local WAN_PROVIDER_LABEL = { cloudflare = "Cloudflare", hetzner = "Hetzner", ovh = "OVH", cachefly = "Cachefly", librespeed = "LibreSpeed", custom = "Custom" }
local function wan_read_conf()
    local kv = read_kv(WAN_CONF, 8192, 64)
    local c = {}
    c.provider = WAN_PROVIDERS[kv.provider] and kv.provider or "cloudflare"
    local function iv(key, mn, mx, df)
        local n = tonumber(kv[key]); if not n then return df end
        n = math.floor(n); if n < mn or n > mx then return df end; return n
    end
    c.duration_s = iv("duration_s", 5, 15, 10)
    c.retries = 0
    c.ping_count = iv("ping_count", 1, 10, 5)
    c.streams = iv("streams", 1, 4, 4)
    c.max_mb_per_stream = iv("max_mb_per_stream", 10, 200, 99)
    c.max_total_s = iv("max_total_s", 20, 35, 30)
    c.custom_down_url = tostring(kv.custom_down_url or "")
    c.custom_up_url = tostring(kv.custom_up_url or "")
    c.custom_ping_url = tostring(kv.custom_ping_url or "")
    c.librespeed_down_url = tostring(kv.librespeed_down_url or "")
    c.librespeed_up_url = tostring(kv.librespeed_up_url or "")
    c.librespeed_ping_url = tostring(kv.librespeed_ping_url or "")
    return c
end
local function wan_sig_fragment()
    local w = wan_read_conf()
    local raw = table.concat({ w.custom_down_url, w.custom_up_url, w.custom_ping_url,
        w.librespeed_down_url, w.librespeed_up_url, w.librespeed_ping_url }, "\n")
    local sum = trim(sys.exec("printf '%s' " .. shell_quote(raw) .. " | " .. "( cksum 2>/dev/null || md5sum 2>/dev/null || sha256sum 2>/dev/null ) | awk 'NR==1{if($1~/^[0-9]+$/&&$2~/^[0-9]+$/)print $1\":\"$2;else print $1;exit}'") or "")
    local digest = sum:match("^[%x:]+$") and sum or "0:0"
    return table.concat({"wan=" .. w.provider .. "," .. w.duration_s .. "," .. w.streams .. "," .. w.max_mb_per_stream .. ",0," .. w.ping_count .. "," .. w.max_total_s, "endpoints=" .. digest}, ",")
end
local function wan_estimate_mb()
    local w = wan_read_conf()
    local dirs = 2
    if w.provider == "hetzner" or w.provider == "ovh" or w.provider == "cachefly" then dirs = 1 end
    if w.provider == "custom" then
        dirs = 0
        if w.custom_down_url:match("^https?://") then dirs = dirs + 1 end
        if w.custom_up_url:match("^https?://") then dirs = dirs + 1 end
    elseif w.provider == "librespeed" then
        dirs = 0
        if w.librespeed_down_url:match("^https?://") then dirs = dirs + 1 end
        if w.librespeed_up_url:match("^https?://") then dirs = dirs + 1 end
    end
    return w.streams * w.max_mb_per_stream * dirs
end
local function wan_override_status()
    local kv = read_kv(WAN_OVERRIDE_FILE, 512, 16)
    local down = tonumber(kv.down_mbps or kv.mbps or "") or 0
    local up = tonumber(kv.up_mbps or "") or 0
    local expiry = tonumber(kv.expiry or "")
    local now = os.time()
    local valid_down = down >= 10 and down <= 1000
    local valid_up = up >= 10 and up <= 1000
    if not expiry or expiry <= now or (not valid_down and not valid_up) then
        return { active = false, mbps = 0, down_mbps = 0, up_mbps = 0, remaining = 0 }
    end
    if not valid_down then down = 0 end
    if not valid_up then up = 0 end
    local mbps = (down > 0 and up > 0) and math.min(down, up) or math.max(down, up)
    return { active = true, mbps = mbps, down_mbps = down, up_mbps = up, remaining = expiry - now, expiry = expiry }
end

-- A scheduled bandwidth acknowledgment is valid only for the exact traffic
-- estimate inputs and the current eligible PassWall2 node count.
local function schedule_ack_signature(c, node_count)
    local function bounded(value, minimum, maximum, default)
        local n = tonumber(value)
        if not n or n ~= n or n == math.huge or n == -math.huge then n = default end
        n = math.floor(n)
        if n < minimum then n = default end
        if n > maximum then n = maximum end
        return n
    end
    local mode = ({ quick = true, normal = true, full = true, custom = true })[c.mode] and c.mode or "normal"
    local top = bounded(c.top, 1, 100000, 25)
    local mid_top = bounded(c.mid_top, 1, 100000, 50)
    local mid_streams = bounded(c.mid_streams, 1, 4, 4)
    local mid_mb = bounded(c.mid_mb, 1, 4, 2)
    local streams = bounded(c.streams, 1, 8, 4)
    local dl_mb = bounded(c.dl_mb, 1, 20, 8)
    local up_mb = bounded(c.up_mb, 0, 10, 2)
    if mode == "quick" or mode == "normal" then up_mb = 0 end
    local samples = bounded(c.samples, 3, 20, 6)
    local dref = bounded(c.dref, 10, 1000, 100)
    local sites = valid_meta_sites(c.sites or "") or "g,yt,cg,tg,ig"
    local wan_aware = bounded(c.wan_aware, 0, 1, 1)
    local bloat = c.bufferbloat == "1" and "1" or "0"
    local nodes = bounded(node_count, 0, 1000000, 0)
    local node_streams = valid_node_streams(c.node_streams or "") or ""
    local wanfrag = wan_sig_fragment()
    return table.concat({
        "v2", "mode=" .. mode, "top=" .. top, "mid_top=" .. mid_top,
        "mid_streams=" .. mid_streams, "mid_mb=" .. mid_mb,
        "streams=" .. streams, "dl_mb=" .. dl_mb, "up_mb=" .. up_mb,
        "samples=" .. samples, "dref=" .. dref, "sites=" .. sites,
        "wan_aware=" .. wan_aware, wanfrag,
        "bufferbloat=" .. bloat, "node_streams=" .. node_streams,
        "nodes=" .. nodes
    }, "|") .. ((wan_aware == 1 or tonumber(c.baseline) == 1) and "|baseline=1" or "")
end

local function recent_rows(limit)
    local out = {}
    local data = read_file(LIVE, 1024 * 1024)
    if not data then return out end
    local all = {}
    for line in data:gmatch("[^\r\n]+") do
        all[#all + 1] = line
    end
    local start = #all - (limit or 8) + 1
    if start < 1 then start = 1 end
    for i = start, #all do
        local f = split_tab(all[i])
        if f[1] and f[1] ~= "" then
            out[#out + 1] = {
                node = f[1] or "",
                score = num(f[2]),
                lat = num(f[3]),
                jitter = num(f[4]),
                status = f[5] or "",
                remarks = f[6] or "",
                stage = f[7] or "quick"
            }
        end
    end
    return out
end

local function bounded_tail(path, limit, maximum_bytes)
    if not regular_file(path) then return {} end
    limit = math.max(1, math.min(50, math.floor(limit or 8)))
    maximum_bytes = maximum_bytes or 16384
    local data = sys.exec("timeout 3 tail -n " .. limit .. " " .. shell_quote(path) ..
        " 2>/dev/null | head -c " .. maximum_bytes) or ""
    local out = {}
    for line in data:gmatch("[^\r\n]+") do
        if #line > 4096 then line = line:sub(1, 4096) end
        out[#out + 1] = line
        if #out >= limit then break end
    end
    return out
end

local function log_tail(limit)
    return bounded_tail(LOG, limit or 5, 16384)
end

-- Settings saves use checked sibling-temp writes plus a small recovery journal.
-- The journal makes the config/profile pair recoverable if power is lost between
-- their two atomic renames; it does not claim hardware-level durability without fsync.
local SETTINGS_TXN = BASE .. "/.settings-txn"
local settings_txn_seq = 0

local function temp_sibling(path)
    settings_txn_seq = settings_txn_seq + 1
    local tmp = path .. ".pwbench-tmp." .. tostring(os.time()) .. "." ..
        tostring(math.floor((os.clock() or 0) * 1000000)) .. "." .. tostring(settings_txn_seq)
    if sys.call("umask 077; set -C; : > " .. shell_quote(tmp) .. " 2>/dev/null") ~= 0 then
        return nil
    end
    return tmp
end

local function write_temp_file(path, data, mode)
    local tmp = temp_sibling(path)
    if not tmp then return nil, "cannot create temporary file" end
    local fh, open_error = io.open(tmp, "wb")
    if not fh then os.remove(tmp); return nil, open_error or "cannot open temporary file" end
    local write_ok, write_result, write_error = pcall(function() return fh:write(data) end)
    local flush_ok, flush_result, flush_error = pcall(function() return fh:flush() end)
    local close_ok, close_result, close_error = pcall(function() return fh:close() end)
    if not write_ok or not write_result or not flush_ok or not flush_result or
       not close_ok or not close_result then
        os.remove(tmp)
        return nil, tostring(write_error or flush_error or close_error or "file write/flush/close failed")
    end
    if mode and sys.call("chmod " .. mode .. " " .. shell_quote(tmp) .. " 2>/dev/null") ~= 0 then
        os.remove(tmp)
        return nil, "cannot set temporary file permissions"
    end
    if sys.call("sync") ~= 0 then
        os.remove(tmp)
        return nil, "filesystem sync failed before rename"
    end
    return tmp
end

local function atomic_write_file(path, data, mode)
    local tmp, err = write_temp_file(path, data, mode)
    if not tmp then return false, err end
    local renamed, rename_error = os.rename(tmp, path)
    if not renamed then os.remove(tmp); return false, rename_error or "atomic rename failed" end
    if sys.call("sync") ~= 0 then return false, "filesystem sync failed after rename" end
    return true
end

local function txn_remove_tree()
    if sys.call("test -L " .. shell_quote(SETTINGS_TXN)) == 0 then return false end
    if path_present(SETTINGS_TXN) then
        return sys.call("rm -rf " .. shell_quote(SETTINGS_TXN)) == 0
    end
    return true
end

local function touch_settings_transaction()
    return atomic_write_file(SETTINGS_TXN .. "/active", tostring(os.time()) .. "\n", "600")
end

local function settings_transaction_is_active()
    local marker = read_file(SETTINGS_TXN .. "/active", 128)
    if not marker then return true end -- uncertain state: never race a possible writer
    local stamp = tonumber(trim(marker))
    if not stamp or stamp < 1 then return true end
    local age = os.time() - stamp
    return age < 300 or age < 0
end

local function restore_txn_file(target, backup, existed)
    if existed then
        local data = read_file(backup, 1024 * 1024)
        if data == nil then return false end
        return atomic_write_file(target, data, "644")
    end
    if path_present(target) then return os.remove(target) and true or false end
    return true
end

local function recover_settings_transaction(force)
    if sys.call("test -L " .. shell_quote(SETTINGS_TXN)) == 0 then
        return false, "unsafe settings transaction path"
    end
    if not path_present(SETTINGS_TXN) then return true end
    if not secure_directory(SETTINGS_TXN, true) then
        return false, "settings transaction directory is not secure"
    end
    if not force and settings_transaction_is_active() then
        return false, "settings save/recovery is in progress; retry shortly"
    end
    local journal_path = SETTINGS_TXN .. "/journal"
    local journal_exists = path_present(journal_path)
    local journal = read_kv(journal_path, 4096)
    if not journal_exists then
        -- No journal means the originals were never modified; discard abandoned staging.
        return txn_remove_tree(), "incomplete settings staging directory"
    end
    if next(journal) == nil then
        -- A present but unreadable/corrupt journal may describe a partially committed
        -- pair. Never delete its backups or guess which live file is authoritative.
        return false, "settings recovery journal is unreadable or corrupt"
    end
    local profile = journal.profile
    if (profile ~= "home" and profile ~= "shop") or
       (journal.config_exists ~= "0" and journal.config_exists ~= "1") or
       (journal.profile_exists ~= "0" and journal.profile_exists ~= "1") then
        return false, "invalid settings recovery journal"
    end
    local ok_config = restore_txn_file(CONFIG, SETTINGS_TXN .. "/config.old", journal.config_exists == "1")
    local ok_profile = restore_txn_file(PROFILES .. "/" .. profile .. ".conf",
        SETTINGS_TXN .. "/profile.old", journal.profile_exists == "1")
    if not ok_config or not ok_profile then
        return false, "could not restore previous config/profile; recovery journal retained"
    end
    if not txn_remove_tree() then return false, "restored settings but could not clear recovery journal" end
    return true
end

local function commit_settings_pair(config_data, profile_data, profile, expected_config_data)
    if profile ~= "home" and profile ~= "shop" then return false, "invalid profile" end
    local recovered, recovery_error = recover_settings_transaction()
    if not recovered then return false, recovery_error end
    if path_present(SETTINGS_TXN) then return false, "stale settings transaction directory" end
    local config_exists = path_present(CONFIG)
    local config_data_old = config_exists and read_file(CONFIG, 1024 * 1024) or nil
    if config_exists and config_data_old == nil then return false, "cannot safely read current config" end
    if config_data_old ~= expected_config_data then
        return false, "settings changed during this save; reload the page and retry"
    end
    if sys.call("mkdir -m 700 " .. shell_quote(SETTINGS_TXN) .. " 2>/dev/null") ~= 0 or
       not secure_directory(SETTINGS_TXN, true) then
        return false, "cannot create secure settings transaction directory"
    end
    local active_ok, active_error = touch_settings_transaction()
    if not active_ok then txn_remove_tree(); return false, active_error or "cannot mark settings transaction active" end
    -- Recheck after acquiring the transaction directory: another request may
    -- have committed between the optimistic comparison above and mkdir().
    local locked_config_exists = path_present(CONFIG)
    local locked_config_data = locked_config_exists and read_file(CONFIG, 1024 * 1024) or nil
    if locked_config_exists ~= config_exists or locked_config_data ~= expected_config_data then
        txn_remove_tree()
        return false, "settings changed during this save; reload the page and retry"
    end
    local profile_path = PROFILES .. "/" .. profile .. ".conf"
    local profile_exists = path_present(profile_path)
    local profile_data_old = profile_exists and read_file(profile_path, 1024 * 1024) or nil
    if (config_exists and config_data_old == nil) or (profile_exists and profile_data_old == nil) then
        txn_remove_tree()
        return false, "cannot safely snapshot existing settings"
    end
    local ok, err = true, nil
    if config_exists then ok, err = atomic_write_file(SETTINGS_TXN .. "/config.old", config_data_old, "600") end
    if ok then ok, err = touch_settings_transaction() end
    if ok and profile_exists then ok, err = atomic_write_file(SETTINGS_TXN .. "/profile.old", profile_data_old, "600") end
    if ok then ok, err = touch_settings_transaction() end
    local journal_data = "profile=" .. profile .. "\nconfig_exists=" .. (config_exists and "1" or "0") ..
        "\nprofile_exists=" .. (profile_exists and "1" or "0") .. "\n"
    if ok then ok, err = atomic_write_file(SETTINGS_TXN .. "/journal", journal_data, "600") end
    if ok then ok, err = touch_settings_transaction() end
    if not ok then txn_remove_tree(); return false, err or "cannot prepare settings transaction" end

    ok, err = touch_settings_transaction()
    if ok then ok, err = atomic_write_file(profile_path, profile_data, "644") end
    if ok then ok, err = touch_settings_transaction() end
    if ok then ok, err = atomic_write_file(CONFIG, config_data, "644") end
    if ok then ok, err = touch_settings_transaction() end
    if not ok then
        local restored, restore_error = recover_settings_transaction(true)
        if not restored then return false, (err or "settings commit failed") .. "; " .. (restore_error or "rollback failed") end
        return false, err or "settings commit failed; previous settings restored"
    end
    -- Removing the journal is the commit point. If it cannot be removed, recover
    -- rolls both files back on this request or the next controller request.
    if not os.remove(SETTINGS_TXN .. "/journal") then
        local restored, restore_error = recover_settings_transaction(true)
        return false, "cannot finalize settings transaction" .. (restored and "; previous settings restored" or ("; " .. tostring(restore_error)))
    end
    txn_remove_tree()
    return true
end

local function read_profile(profile)
    if profile ~= "home" and profile ~= "shop" then profile = "home" end
    return read_kv(PROFILES .. "/" .. profile .. ".conf")
end

local function serialize_profile(c)
    return "mode=" .. c.mode .. "\n" ..
        "theme=" .. c.theme .. "\n" ..
        "top=" .. c.top .. "\nfull_top=" .. c.top .. "\n" ..
        "mid_top=" .. c.mid_top .. "\nmid_streams=" .. c.mid_streams .. "\nmid_mb=" .. c.mid_mb .. "\n" ..
        "samples=" .. c.samples .. "\nstreams=" .. c.streams .. "\ndl_mb=" .. c.dl_mb .. "\nup_mb=" .. c.up_mb .. "\n" ..
        "dref=" .. c.dref .. "\nkeep_runs=" .. c.keep_runs .. "\nkeep_days=" .. c.keep_days .. "\ntransfer_timeout_sec=" .. c.transfer_timeout_sec .. "\nsites=" .. c.sites .. "\n" ..
        "schedule_enabled=" .. c.schedule_enabled .. "\nschedule_time=" .. c.schedule_time .. "\n" ..
        "bufferbloat=" .. c.bufferbloat .. "\n" ..
        "node_streams=" .. c.node_streams .. "\nschedule_warning_ack=" .. c.schedule_warning_ack .. "\n"
end

local function read_config()
    local recovered, recovery_error = recover_settings_transaction()
    if not recovered then
        return { settings_recovery_error = recovery_error or "settings recovery failed" }
    end
    local raw = read_kv(CONFIG)
    local base = raw
    local profile = (base.profile == "shop") and "shop" or "home"
    local p = read_profile(profile)
    if next(p) then base = p end
    local advanced = {}
    for key, value in pairs(raw) do advanced[key] = value end
    for key, value in pairs(p) do advanced[key] = value end
    -- Scheduler and WAN admission controls are router-wide hardware settings,
    -- not home/shop profile preferences. Prefer the global config for these.
    for _, key in ipairs({ "parallel_mode", "parallel_nodes", "max_total_streams", "wan_aware",
        "wan_target_mbps", "wan_headroom_pct", "wan_direction",
        "wan_down_limit_mbps", "wan_up_limit_mbps", "baseline" }) do
        if raw[key] ~= nil then advanced[key] = raw[key] end
    end
    local keep_runs = math.floor(num(base.keep_runs))
    if keep_runs < 1 then keep_runs = 20 end
    if keep_runs > 200 then keep_runs = 200 end
    local keep_days = math.floor(num(base.keep_days))
    if keep_days < 0 then keep_days = 0 end
    if keep_days > 365 then keep_days = 365 end
    local transfer_timeout = math.floor(num(base.transfer_timeout_sec))
    if transfer_timeout < 10 or transfer_timeout > 60 then transfer_timeout = 30 end
    local quota = tonumber(raw.results_quota_mb or "")
    if not quota or quota ~= quota or quota == math.huge or quota == -math.huge then quota = 64 end
    quota = math.floor(quota)
    if quota < 8 then quota = 8 end
    if quota > 256 then quota = 256 end
    local c = {
        profile = profile,
        mode = base.mode or "normal",
        theme = (base.theme == "dark" or base.theme == "light") and base.theme or "auto",
        top = math.min(100000, math.max(1, math.floor(num(base.full_top) > 0 and num(base.full_top) or (num(base.top) > 0 and num(base.top) or 15)))),
        mid_top = math.min(100000, math.max(1, math.floor(num(base.mid_top) > 0 and num(base.mid_top) or 50))),
        mid_streams = num(base.mid_streams) > 0 and num(base.mid_streams) or 4,
        mid_mb = num(base.mid_mb) > 0 and num(base.mid_mb) or 2,
        samples = num(base.samples) > 0 and num(base.samples) or 6,
        streams = num(base.streams) > 0 and num(base.streams) or 4,
        dl_mb = num(base.dl_mb) > 0 and num(base.dl_mb) or 8,
        up_mb = (base.up_mb ~= nil) and num(base.up_mb) or 2,
        dref = num(base.dref) > 0 and num(base.dref) or 100,
        keep_runs = keep_runs,
        keep_days = keep_days,
        transfer_timeout_sec = transfer_timeout,
        results_quota_mb = quota,
        sites = base.sites or "g,yt,cg,tg,ig",
        schedule_enabled = base.schedule_enabled == "1" and "1" or "0",
        schedule_time = base.schedule_time or "03:00",
        bufferbloat = base.bufferbloat == "1" and "1" or "0",
        parallel_mode = (advanced.parallel_mode == "manual") and "manual" or "auto",
        parallel_nodes = config_integer(advanced, "parallel_nodes", 2, 1, 4),
        max_total_streams = config_integer(advanced, "max_total_streams", 8, 4, 16),
        wan_aware = config_integer(advanced, "wan_aware", 1, 0, 1),
        wan_target_mbps = config_integer(advanced, "wan_target_mbps", 225, 50, 1000),
        wan_headroom_pct = config_integer(advanced, "wan_headroom_pct", 20, 10, 40),
        wan_known_mbps = 0, -- legacy values are ignored; manual capacity is temporary only
        wan_direction = ({ both = true, download = true, upload = true })[advanced.wan_direction] and advanced.wan_direction or "both",
        wan_down_limit_mbps = config_integer(advanced, "wan_down_limit_mbps", 0, 0, 1000),
        wan_up_limit_mbps = config_integer(advanced, "wan_up_limit_mbps", 0, 0, 1000),
        baseline = config_integer(advanced, "baseline", 0, 0, 1),
        node_streams = valid_node_streams(advanced.node_streams or "") or "",
        schedule_warning_ack = advanced.schedule_warning_ack == "1" and "1" or "0"
    }
    local saved_signature = advanced.schedule_warning_ack_signature or ""
    if c.schedule_warning_ack == "1" then
        local current_signature = schedule_ack_signature(c, count_nodes())
        if saved_signature == "" or saved_signature ~= current_signature then
            c.schedule_warning_ack = "0"
            c.schedule_warning_ack_stale = "1"
            -- Do not leave a stale schedule appearing enabled in the UI.
            c.schedule_enabled = "0"
        else
            c.schedule_warning_ack_stale = "0"
        end
    else
        c.schedule_warning_ack_stale = "0"
    end
    return c
end

local function remove_result_run(run)
    if type(run) ~= "string" or not valid_run_id(run) then return false end
    local meta = RESULTS .. "/" .. run .. ".meta"
    if not fs.stat(meta) then return false end
    os.remove(meta)
    os.remove(RESULTS .. "/" .. run .. ".quick.tsv")
    os.remove(RESULTS .. "/" .. run .. ".mid.tsv")
    os.remove(RESULTS .. "/" .. run .. ".full.tsv")
    return true
end

local function enforce_retention()
    invalidate_runs()
    local config = read_config()
    if config.settings_recovery_error then return 0, 0 end
    local ordered = list_runs()
    local removed, total = 0, 0
    for _, run in ipairs(ordered) do total = total + (run.size or 0) end
    table.sort(ordered, function(a, b)
        if a.mtime == b.mtime then return a.run > b.run end
        return (a.mtime or 0) > (b.mtime or 0)
    end)

    local function prune(run)
        if not run.removed and remove_result_run(run.run) then
            run.removed = true
            removed = removed + 1
            total = total - (run.size or 0)
        end
    end

    for i = config.keep_runs + 1, #ordered do prune(ordered[i]) end
    if config.keep_days > 0 then
        local cutoff = os.time() - config.keep_days * 86400
        for _, run in ipairs(ordered) do
            if (run.mtime or 0) < cutoff then prune(run) end
        end
    end
    local quota = config.results_quota_mb * 1024 * 1024
    for i = #ordered, 1, -1 do
        if total <= quota then break end
        prune(ordered[i])
    end

    local remaining = list_runs()
    total = 0
    for _, run in ipairs(remaining) do total = total + (run.size or 0) end
    set_runs_cache(remaining)
    return remaining, removed, total
end

-- read the whole passwall2 uci tree once (no per-node fork)
local function uci_info()
    local raw = sys.exec("uci show passwall2 2>/dev/null") or ""
    local secs, order = {}, {}

    local function touch(name)
        if not secs[name] then
            secs[name] = {}
            order[#order + 1] = name
        end
        return secs[name]
    end

    for line in raw:gmatch("[^\r\n]+") do
        local sec, opt, val = line:match("^passwall2%.([^.]+)%.([%w_%-]+)=(.*)$")
        if sec and opt then
            val = val:gsub("^'(.*)'$", "%1")
            touch(sec)[opt] = val
        else
            local s2, typ = line:match("^passwall2%.([^=]+)=(.*)$")
            if s2 and typ then
                typ = typ:gsub("^'(.*)'$", "%1")
                touch(s2).__type = typ
            end
        end
    end

    local subs, nodes, global = {}, {}, {}
    for _, name in ipairs(order) do
        local d = secs[name]
        if d.__type == "subscribe_list" then
            -- Subscription URLs commonly contain credentials; never send them to the browser.
            subs[#subs + 1] = { id = name, name = d.remark or name, group = d.group or "", has_url = ((d.url or "") ~= "") }
        elseif d.__type == "nodes" then
            nodes[name] = {
                group = d.group or "",
                remarks = d.remarks or "",
                protocol = d.protocol or "",
                type = d.type or "",
                default_node = d.default_node or "",
                add_mode = d.add_mode or ""
            }
        elseif d.__type == "global" and global.node == nil then
            global = {
                node = d.node or "",
                enabled = d.enabled or "0",
                localhost_proxy = d.localhost_proxy or "0"
            }
        end
    end

    return { subs = subs, nodes = nodes, global = global }
end

local function preflight(info)
    local cur = info.nodes[info.global.node] or {}
    return {
        localhost_proxy = (info.global.localhost_proxy == "1"),
        enabled = (info.global.enabled == "1"),
        node = info.global.node or "",
        shunt = (cur.protocol == "_shunt"),
        current_default = cur.default_node or ""
    }
end

-- ---------------------------------------------------------------- routes
function index()
    local e = entry({ "admin", "services", "passwall2", "pwbench" },
        template("pwbench/main"), _("Node Speed Test"), 90)
    e.dependent = true
    e.acl_depends = { "luci-app-passwall2" }

local routes = { "status", "results", "runs", "start", "stop", "nodeip", "iprisk", "activate", "delete_runs", "download", "export_run", "import_run", "config", "trend", "subs", "sub_update", "diag", "settings_hint", "history_search", "wan_get", "wan_set", "wan_override_set", "wan_override_clear", "wan_history", "wan_baseline_get", "wan_baseline_start" }
    for _, name in ipairs(routes) do
        local r = entry({ "admin", "services", "passwall2", "pwbench", name }, call(name))
        r.leaf = true
        r.dependent = true
        r.acl_depends = { "luci-app-passwall2" }
    end
end

local function cpu_snapshot()
    local line = read_file("/proc/stat") or ""
    local cpu = line:match("^cpu%s+([^\r\n]+)")
    if not cpu then return nil end
    local values = {}
    for value in cpu:gmatch("%d+") do values[#values + 1] = tonumber(value) or 0 end
    if #values < 4 then return nil end
    local total, idle = 0, values[4] + (values[5] or 0)
    -- Linux guest/guest_nice counters are already included in user/nice.
    for i = 1, math.min(#values, 8) do total = total + values[i] end
    local cores = 0
    for _ in (read_file("/proc/stat") or ""):gmatch("\ncpu%d+%s") do cores = cores + 1 end
    return { total = total, idle = idle, cores = cores }
end

local function schedule_log_tail(limit)
    return bounded_tail(SCHEDULE_LOG, limit or 8, 16384)
end

local function wan_snapshot()
    local values = read_runtime_kv(WAN_STATE)
    return {
        estimate_mbps = snapshot_number(values, "estimate_mbps", 0, 1000000000, false),
        cap_mbps = snapshot_number(values, "cap_mbps", 0, 1000000000, false),
        observed_mbps = snapshot_number(values, "observed_mbps", 0, 1000000000, false),
        observed_down_mbps = snapshot_number(values, "observed_down_mbps", 0, 1000000000, false),
        observed_up_mbps = snapshot_number(values, "observed_up_mbps", 0, 1000000000, false),
        down_cap_mbps = snapshot_number(values, "down_cap_mbps", 0, 1000000000, false),
        up_cap_mbps = snapshot_number(values, "up_cap_mbps", 0, 1000000000, false),
        total_down_mbps = snapshot_number(values, "total_down_mbps", 0, 1000000000, false),
        total_up_mbps = snapshot_number(values, "total_up_mbps", 0, 1000000000, false),
        other_down_mbps = snapshot_number(values, "other_down_mbps", 0, 1000000000, false),
        other_up_mbps = snapshot_number(values, "other_up_mbps", 0, 1000000000, false),
        path = META_ENUMS.wan_path[values.path or ""] and values.path or "unverified",
        source = META_ENUMS.wan_source[values.source or ""] and values.source or "unsupported",
        confidence = META_ENUMS.wan_confidence[values.confidence or ""] and values.confidence or "unsupported",
        observer = META_ENUMS.wan_observer[values.observer or ""] and values.observer or "unsupported",
        wan_device = (type(values.wan_device) == "string" and values.wan_device:match("^[A-Za-z0-9_.:@%-]*$") and values.wan_device) or "",
        direction = META_ENUMS.wan_direction[values.direction or ""] and values.direction or "both",
        active_nodes = snapshot_number(values, "active_nodes", 0, 4, true),
        admission_waiting = snapshot_number(values, "admission_waiting", 0, 1, true),
        updated = snapshot_number(values, "updated", 0, 4102444800, true)
    }
end

local function router_snapshot()
    local values = read_runtime_kv(ROUTER_STATE)
    local cpu_avg = snapshot_number(values, "cpu_avg_pct", 0, 100, false)
    local cpu_max = snapshot_number(values, "cpu_max_pct", 0, 100, false)
    -- The engine's max counter starts at zero before the first CPU sample. Do
    -- not expose that sentinel as a real measurement when no average exists.
    if cpu_avg == "unsupported" and cpu_max == "0" then cpu_max = "unsupported" end
    return {
        cpu_pct = snapshot_number(values, "cpu_pct", 0, 100, false),
        cpu_avg_pct = cpu_avg,
        cpu_max_pct = cpu_max,
        mem_available_kb = snapshot_number(values, "mem_available_kb", 0, 4294967295, true),
        mem_min_kb = snapshot_number(values, "mem_min_kb", 0, 4294967295, true),
        temp_c = snapshot_number(values, "temp_c", -100, 300, false),
        temp_max_c = snapshot_number(values, "temp_max_c", -100, 300, false),
        freq_khz = snapshot_number(values, "freq_khz", 0, 10000000, true),
        freq_avg_khz = snapshot_number(values, "freq_avg_khz", 0, 10000000, true),
        load1 = snapshot_number(values, "load1", 0, 1000000, false),
        updated = snapshot_number(values, "updated", 0, 4102444800, true)
    }
end

local function configured_streams(node_streams, node, default)
    for item in (node_streams or ""):gmatch("[^,]+") do
        local id, streams = item:match("^([A-Za-z0-9_-]+)=([1-8])$")
        if id == node then return tonumber(streams) end
    end
    return default
end

local function concurrency_snapshot(state, wan)
    local c = read_config()
    if c.settings_recovery_error then return nil end
    local configured = config_integer(state, "parallel_nodes", c.parallel_nodes, 1, 4)
    local parallel = config_integer(state, "parallel_effective", tonumber(wan.active_nodes) or 0, 0, 4)
    local maximum = config_integer(state, "max_total_streams", c.max_total_streams, 4, 16)
    local effective = nil
    if number_in_range(state.streams_effective or "", 0, 16, true) then
        effective = math.floor(tonumber(state.streams_effective))
    else
        local active = wan.active_nodes or ""
        if active:match("^%d+$") then
            effective = math.floor(tonumber(active)) * c.streams
        elseif active ~= "" and active ~= "unsupported" then
            effective = 0
            local seen = {}
            for node in active:gmatch("[A-Za-z0-9_%-]+") do
                if not seen[node] then
                    seen[node] = true
                    effective = effective + configured_streams(c.node_streams, node, c.streams)
                end
            end
        else
            effective = parallel * c.streams
        end
    end
    return {
        parallel_nodes = parallel,
        parallel_mode = c.parallel_mode,
        configured_parallel_nodes = configured,
        max_total_streams = maximum,
        effective_streams = math.max(0, math.min(maximum, effective or 0)),
        wan_cap_mbps = wan.cap_mbps,
        wan_down_cap_mbps = wan.down_cap_mbps,
        wan_up_cap_mbps = wan.up_cap_mbps,
        wan_total_down_mbps = wan.total_down_mbps,
        wan_total_up_mbps = wan.total_up_mbps,
        wan_other_down_mbps = wan.other_down_mbps,
        wan_other_up_mbps = wan.other_up_mbps,
        wan_path = wan.path,
        wan_observed_down_mbps = wan.observed_down_mbps,
        wan_observed_up_mbps = wan.observed_up_mbps,
        wan_direction = wan.direction,
        wan_observer = wan.observer,
        admission_waiting = wan.admission_waiting
    }
end

local function optional_state_number(state, key, maximum)
    if not number_in_range(state[key] or "", 0, maximum, true) then return nil end
    return math.floor(tonumber(state[key]))
end

function status()
    local st = read_runtime_kv(STATE)
    local pr = read_runtime_kv(PROGRESS)
    local alive = engine_alive()
    local runs = cached_runs()
    local cached_latest = (#runs > 0) and runs[1].run or ""
    local cache_changed = false
    if (last_engine_alive and not alive) or
       (st.status == "completed" and st.run ~= "" and
        st.run ~= last_completed_run and st.run ~= cached_latest) then
        invalidate_runs()
        cache_changed = true
    end
    if st.status == "completed" and st.run ~= "" and st.run ~= last_completed_run then
        last_completed_run = st.run
        cache_changed = true
    end
    if last_engine_alive ~= alive then cache_changed = true end
    last_engine_alive = alive
    if cache_changed then
        if runs_cache then set_runs_cache(runs_cache) else cached_runs() end
    end
    local latest = latest_run()
    local info = uci_info()
    local wan = wan_snapshot()
    local router = router_snapshot()
    local apply = apply_snapshot(http.formvalue("apply_id"))

    if st.status == "running" and not alive then
        st.status = "stalled"
    end

    reply({
        ok = true,
        running = alive,
        state = st,
        progress = pr,
        cpu = cpu_snapshot(),
        wan = wan,
        router = router,
        concurrency = concurrency_snapshot(st, wan),
        timings = {
            probe = optional_state_number(st, "t_probe_ms", 31536000000),
            wan = optional_state_number(st, "t_wan_ms", 31536000000),
            mid = optional_state_number(st, "t_mid_ms", 31536000000),
            full = optional_state_number(st, "t_full_ms", 31536000000),
            publish = optional_state_number(st, "t_publish_ms", 31536000000)
        },
        version = trim(read_file(VERSION_FILE) or "2.5.3-r5"),
        schedule_log = schedule_log_tail(8),
        node_count = count_nodes(),
        latest = latest or "",
        has_results = (latest ~= nil),
        current_time = os.time(),
        recent = recent_rows(8),
        log = log_tail(5),
        preflight = preflight(info),
        subs = info.subs,
        applying = apply.applying,
        apply_id = apply.apply_id,
        apply_rc = apply.apply_rc
    })
end

local function history_key(row)
    local name = trim(row.remarks or "")
    local node = tostring(row.node or "")
    local proto = tostring(row.proto or "")
    if name ~= "" and name ~= node then return name .. "|" .. proto end
    return node
end

local function attach_history_flags(data)
    local runs = cached_runs()
    if #runs == 0 then return end
    local latest_seen = {}
    for _, ext in ipairs({ ".quick.tsv", ".mid.tsv", ".full.tsv" }) do
        local latest_rows = parse_tsv(RESULTS .. "/" .. runs[1].run .. ext)
        for _, row in ipairs(latest_rows) do latest_seen[history_key(row)] = true end
    end

    local history = {}
    local max_runs = math.min(#runs, 20)
    local priority = { OK = 1, UNSTABLE = 2, DEAD = 3, START_FAIL = 4 }
    for i = 1, max_runs do
        local by_key = {}
        for _, ext in ipairs({ ".quick.tsv", ".mid.tsv", ".full.tsv" }) do
            local rows = parse_tsv(RESULTS .. "/" .. runs[i].run .. ext)
            for _, row in ipairs(rows) do
                local key = history_key(row)
                local status = row.status or ""
                local old = by_key[key]
                if not old or (priority[status] or 0) > (priority[old] or 0) then
                    by_key[key] = status
                end
            end
        end
        history[i] = by_key
    end

    for _, n in ipairs(data.nodes or {}) do
        local key = history_key(n)
        n.seen_latest = latest_seen[key] == true
        local streak = 0
        for i = 1, max_runs do
            local status = history[i][key]
            if not status then break end
            if status == "DEAD" or status == "START_FAIL" then
                streak = streak + 1
            else
                break
            end
        end
        n.dead_streak = streak
    end
end

function results()
    local run = http.formvalue("run") or ""
    if run ~= "" and not valid_run_id(run) then
        reply({ ok = false, error = "bad run id" })
        return
    end
    -- Explicit result requests bypass the polling cache.
    invalidate_runs()
    if run == "" then run = latest_run() or "" end
    if run == "" then
        reply({ ok = false, error = "no results yet" })
        return
    end

    local data = load_run(run)
    if not data then
        reply({ ok = false, error = "run not found or result files are unsafe" })
        return
    end
    attach_history_flags(data)
    local info = uci_info()
    for _, n in ipairs(data.nodes) do
        local u = info.nodes[n.node]
        if u then
            n.sub = u.group
        else
            n.sub = ""
        end
    end

    local dashboard_config = read_config()
    if dashboard_config.settings_recovery_error then
        reply({ ok = false, error = "settings recovery failed: " .. tostring(dashboard_config.settings_recovery_error) })
        return
    end
    reply({
        ok = true,
        run = run,
        meta = data.meta,
        nodes = data.nodes,
        updated = data.updated,
        config = dashboard_config,
        node_count = count_nodes(),
        subs = info.subs,
        preflight = preflight(info)
    })
end

function runs()
    local list = cached_runs(true)
    local total = 0
    for _, r in ipairs(list) do total = total + (r.size or 0) end
    reply({ ok = true, runs = list, total_size = total })
end

local function request_integer(name, default, minimum, maximum)
    local raw = http.formvalue(name)
    if raw == nil then return default end
    if not number_in_range(raw, minimum, maximum, true) then return nil end
    return math.floor(tonumber(raw))
end

function start()
    if not luci.dispatcher.test_post_security() then
        return
    end

    local defaults = read_config()
    if defaults.settings_recovery_error then
        reply({ ok = false, error = "settings recovery failed: " .. tostring(defaults.settings_recovery_error) })
        return
    end
    local mode = http.formvalue("mode") or "normal"
    if mode ~= "quick" and mode ~= "normal" and mode ~= "full" and mode ~= "custom" then
        mode = "normal"
    end

    local top = request_integer("top", defaults.top, 1, 100000)
    local mid_top = request_integer("mid_top", defaults.mid_top, 1, 100000)
    if not top or not mid_top then
        reply({ ok = false, error = "تعداد نودهای مرحله میانی و کامل باید عدد صحیح بین ۱ تا ۱۰۰۰۰۰ باشد" })
        return
    end
    local mid_streams = tonumber(http.formvalue("mid_streams") or "") or 4
    if mid_streams < 1 then mid_streams = 1 end
    if mid_streams > 4 then mid_streams = 4 end
    local mid_mb = tonumber(http.formvalue("mid_mb") or "") or 2
    if mid_mb < 1 then mid_mb = 1 end
    if mid_mb > 4 then mid_mb = 4 end

    local samples = tonumber(http.formvalue("samples") or "") or 6
    if samples < 3 then samples = 3 end
    if samples > 20 then samples = 20 end

    local streams = tonumber(http.formvalue("streams") or "") or 4
    if streams < 1 then streams = 1 end
    if streams > 8 then streams = 8 end

    local mb = tonumber(http.formvalue("mb") or "") or 8
    if mb < 1 then mb = 1 end
    if mb > 20 then mb = 20 end

    local up = tonumber(http.formvalue("up_mb") or "") or 2
    if up < 0 then up = 0 end
    if up > 10 then up = 10 end

    if mode == "quick" or mode == "normal" then
        up = 0
    end

    local total_mb = math.floor(streams) * (math.floor(mb) + math.floor(up))
    if total_mb > 120 then
        reply({ ok = false, error = "traffic cap: streams x (down + up) must stay under 120 MB" })
        return
    end

    local bufferbloat = (http.formvalue("bufferbloat") == "1") and 1 or 0
    local dref = tonumber(http.formvalue("dref") or "") or 100
    if dref < 10 then dref = 10 end
    if dref > 1000 then dref = 1000 end

    local parallel_nodes = request_integer("parallel_nodes", defaults.parallel_nodes, 1, 4)
    local parallel_mode = http.formvalue("parallel_mode") or defaults.parallel_mode
    if parallel_mode ~= "auto" and parallel_mode ~= "manual" then parallel_mode = defaults.parallel_mode end
    local max_total_streams = request_integer("max_total_streams", defaults.max_total_streams, 4, 16)
    local wan_aware = request_integer("wan_aware", defaults.wan_aware, 0, 1)
    local wan_target = request_integer("wan_target_mbps", defaults.wan_target_mbps, 50, 1000)
    local wan_headroom = request_integer("wan_headroom_pct", defaults.wan_headroom_pct, 10, 40)
    local wan_known = 0 -- legacy POST/config values are ignored
    local wan_direction = http.formvalue("wan_direction") or defaults.wan_direction
    if wan_direction ~= "both" and wan_direction ~= "download" and wan_direction ~= "upload" then wan_direction = defaults.wan_direction end
    local wan_down_limit = request_integer("wan_down_limit_mbps", defaults.wan_down_limit_mbps, 0, 1000)
    local wan_up_limit = request_integer("wan_up_limit_mbps", defaults.wan_up_limit_mbps, 0, 1000)
    local baseline_run = request_integer("baseline", defaults.baseline, 0, 1)
    if not parallel_nodes or not max_total_streams or not wan_aware or not wan_target or not wan_headroom or not wan_down_limit or not wan_up_limit then
        reply({ ok = false, error = "invalid concurrency or WAN settings" })
        return
    end
    local node_streams = http.formvalue("node_streams")
    if node_streams == nil then node_streams = defaults.node_streams end
    node_streams = valid_node_streams(node_streams)
    if not node_streams then
        reply({ ok = false, error = "invalid per-node stream map" })
        return
    end

    local sites = http.formvalue("sites") or ""
    local sites_ok = {}
    for s in sites:gmatch("[^,]+") do
        for _, k in ipairs(SITE_KEYS) do
            if s == k then
                sites_ok[#sites_ok + 1] = k
            end
        end
    end
    if #sites_ok == 0 then
        sites_ok = { "g", "yt", "cg", "tg", "ig" }
    end
    sites = table.concat(sites_ok, ",")

    local nodes = http.formvalue("nodes") or ""
    local node_list, node_seen = {}, {}
    local invalid_nodes = {}
    if nodes ~= "" then
        local cursor = uci.cursor()
        for id in nodes:gmatch("[^,]+") do
            if not id:match("^[A-Za-z0-9_%-]+$") then
                reply({ ok = false, error = "invalid node id" })
                return
            end
            if not node_seen[id] then
                node_seen[id] = true
                node_list[#node_list + 1] = id
                local section = cursor:get_all("passwall2", id)
                local proto = section and (section.protocol or "") or ""
                local engine = string.lower(section and (section.type or "") or "")
                local reason = nil
                if not section then reason = "not_found"
                elseif proto == "" then reason = "missing_protocol"
                elseif proto == "_shunt" or proto == "_balancing" or proto == "_iface" or proto == "_urltest" then reason = "unsupported_protocol"
                elseif engine ~= "xray" and engine ~= "sing-box" then reason = "unsupported_engine" end
                if reason then
                    invalid_nodes[#invalid_nodes + 1] = { id = id, reason = reason }
                end
            end
        end
        if #invalid_nodes > 0 then
            local labels = {}
            local reason_labels = {
                not_found = "در PassWall2 پیدا نشد",
                missing_protocol = "پروتکل تنظیم نشده",
                unsupported_protocol = "پروتکل پشتیبانی نمی‌شود",
                unsupported_engine = "موتور پشتیبانی نمی‌شود"
            }
            for _, item in ipairs(invalid_nodes) do
                labels[#labels + 1] = item.id .. " (" .. (reason_labels[item.reason] or item.reason) .. ")"
            end
            reply({
                ok = false,
                error = "بعضی نودهای انتخاب‌شده دیگر در PassWall2 وجود ندارند یا پشتیبانی نمی‌شوند. پیش از شروع، انتخاب‌ها را تازه‌سازی و نودهای نامعتبر را حذف کن: " .. table.concat(labels, "، "),
                selected_count = #node_list,
                valid_count = #node_list - #invalid_nodes,
                invalid_nodes = invalid_nodes
            })
            return
        end
    end

    local estimate_mb = 0
    if mode ~= "quick" then
        if #node_list > 0 then
            local requested = 0
            for _, node in ipairs(node_list) do
                requested = requested + configured_streams(node_streams, node, math.floor(streams))
            end
            estimate_mb = requested * (math.floor(mb) + math.floor(up))
        else
            local available_nodes = count_nodes()
            local mid_count = math.min(available_nodes, math.floor(mid_top))
            local full_count = math.min(math.floor(top), mid_count)
            estimate_mb = mid_count * math.floor(mid_streams) * math.floor(mid_mb) +
                full_count * math.floor(streams) * (math.floor(mb) + math.floor(up))
        end
    end
    -- No hard aggregate traffic ceiling: the UI displays this estimate and
    -- requires explicit user confirmation before the run is started.

    if apply_snapshot().applying then
        reply({ ok = false, error = "PassWall activation is still being applied" })
        return
    end
    if engine_alive() then
        reply({ ok = false, error = "a test is already running" })
        return
    end
    if not ensure_runtime(true) then
        reply({ ok = false, error = "secure runtime directory is unavailable" })
        return
    end
    local action_tmp = secure_temp("action", false)
    if not action_tmp then
        reply({ ok = false, error = "cannot create secure action log" })
        return
    end

    local run = os.date("%Y%m%d_%H%M%S")

    local engine_mode = mode
    if mode == "custom" then
        engine_mode = (up > 0) and "full" or "normal"
    end

    local cmd = string.format(
        "%s start --run %s --mode %s --top %d --mid-top %d --mid-streams %d --mid-mb %d --samples %d --streams %d --dl %d --up %d --dref %d --bufferbloat %d --sites %s --parallel %d --parallel-mode %s --max-total-streams %d --wan-aware %d --wan-target %d --wan-headroom %d --wan-direction %s --wan-down-limit %d --wan-up-limit %d",
        shell_quote(RUNNER), run, engine_mode, math.floor(top), math.floor(mid_top), math.floor(mid_streams), math.floor(mid_mb), math.floor(samples),
        math.floor(streams), math.floor(mb) * 1000000, math.floor(up) * 1000000,
        math.floor(dref), bufferbloat, shell_quote(sites), parallel_nodes, parallel_mode, max_total_streams,
        wan_aware, wan_target, wan_headroom, wan_direction, wan_down_limit, wan_up_limit)

    -- Per-node stream overrides are optional. Never emit an option with an empty value:
    -- the engine correctly rejects missing CLI values, and an empty map means defaults.
    cmd = cmd .. " --baseline " .. tostring(baseline_run or 0)
    if node_streams ~= "" then
        cmd = cmd .. " --node-streams " .. shell_quote(node_streams)
    end

    if #node_list > 0 then
        cmd = cmd .. " --nodes " .. shell_quote(table.concat(node_list, ","))
    end

    local rc = sys.call(cmd .. " > " .. shell_quote(action_tmp) .. " 2>&1")
    local out = read_file(action_tmp, 262144) or ""
    os.remove(action_tmp)
    invalidate_runs()
    last_completed_run = ""

    reply({
        ok = (rc == 0),
        output = out,
        state = read_kv(STATE),
        run = run,
        estimated_mb = estimate_mb
    })
end

function stop()
    if not luci.dispatcher.test_post_security() then
        return
    end
    if not ensure_runtime(true) then
        reply({ ok = false, error = "secure runtime directory is unavailable", state = {} })
        return
    end
    local action_tmp = secure_temp("action", false)
    if not action_tmp then
        reply({ ok = false, error = "cannot create secure action log", state = {} })
        return
    end
    local rc = sys.call(shell_quote(RUNNER) .. " stop > " .. shell_quote(action_tmp) .. " 2>&1")
    local out = read_file(action_tmp, 262144) or ""
    os.remove(action_tmp)
    invalidate_runs()
    reply({
        ok = (rc == 0),
        output = out,
        state = read_runtime_kv(STATE)
    })
end

function nodeip()
    if not luci.dispatcher.test_post_security() then
        return
    end

    local node = http.formvalue("node") or ""
    if not node:match("^[A-Za-z0-9_%-]+$") or node == "examplenode" then
        reply({ ok = false, error = "invalid node" })
        return
    end

    if engine_alive() then
        reply({ ok = false, error = "test is running; try again later" })
        return
    end

    local raw = sys.exec(shell_quote(EXITIP) .. " " .. shell_quote(node) .. " 2>/dev/null") or ""
    local res = jsonc.parse(raw)
    if not res or res.status ~= "ok" or not res.ip then
        reply({ ok = false, error = "exit ip check failed" })
        return
    end

    local ip = tostring(res.ip)
    if not valid_ipv4(ip) then
        reply({ ok = false, error = "invalid ip" })
        return
    end

    -- geo lookup (24h cache in the root-only runtime cache)
    local cache = CACHE .. "/geo_" .. ip .. ".json"
    local geo
    local st = ensure_runtime(false) and fs.stat(cache)
    if st and st.mtime and (os.time() - st.mtime) < 86400 then
        geo = read_json_cache(cache, ip)
    end
    if not geo then
        local g = sys.exec("curl -fsS --max-time 12 " .. shell_quote("https://ipwho.is/" .. ip) .. " 2>/dev/null") or ""
        geo = jsonc.parse(g)
        if geo and geo.success == true and geo.ip == ip then
            write_private_file(cache, g)
        end
    end

    local out = { ok = true, node = node, ip = ip, cc = "", country = "", city = "", org = "" }
    if geo and geo.success == true and geo.ip == ip then
        local cc = clean_geo_text(geo.country_code, 2)
        out.cc = valid_cc(cc) and cc or ""
        out.country = clean_geo_text(geo.country, 128)
        out.city = clean_geo_text(geo.city, 128)
        local conn = type(geo.connection) == "table" and geo.connection or {}
        out.org = clean_geo_text(conn.isp or conn.org, 256)
    end
    reply(out)
end

local function csv_cell(value, textual)
    local text = tostring(value == nil and "" or value)
    if textual and text:match("^%s*[=+%-@]") then text = "'" .. text end
    return '"' .. text:gsub('"', '""') .. '"'
end

function download()
    local kind = http.formvalue("type") or "csv"
    local run = http.formvalue("run") or ""
    if not valid_run_id(run) then
        reply({ ok = false, error = "bad run id" })
        return
    end
    if not validate_result_files(run) then
        reply({ ok = false, error = "run not found or result files are unsafe" })
        return
    end

    local data = load_run(run)
    if not data then
        reply({ ok = false, error = "run not found or result files are unsafe" })
        return
    end

    if kind == "json" then
        http.header("Content-Disposition", 'attachment; filename="pwbench_' .. run .. '.json"')
        http.prepare_content("application/json")
        http.write(jsonc.stringify({
            run = run,
            meta = data.meta,
            nodes = data.nodes
        }))
        return
    end

    local lines = { "node,remarks,proto,engine,stage,status,score,ok,probes,loss,lat_min,lat_avg,lat_max,jitter,cold,down_mbps,up_mbps,ip,cc,s_g,s_yt,s_cg,s_tg,s_ig,bloat_avg_ms,bloat_delta_ms,latency_samples_ms,streams_requested,streams_peak,wan_paused_ms,elapsed_ms,validity_flags,s_gm" }
    for _, n in ipairs(data.nodes) do
        local s = n.sites or {}
        local schema2 = data.meta.result_schema == "2" and n.streams_requested > 0
        local up_value = (data.meta.upload_enabled == "1" and n.stage == "full") and
            string.format("%.2f", n.up or 0) or ""
        lines[#lines + 1] = table.concat({
            csv_cell(n.node, true), csv_cell(n.remarks, true), csv_cell(n.proto, true),
            csv_cell(n.engine, true), csv_cell(n.stage, true), csv_cell(n.status, true),
            csv_cell(string.format("%.1f", n.score), false),
            csv_cell(math.floor(n.ok), false), csv_cell(math.floor(n.probes), false),
            csv_cell(string.format("%d", math.floor(n.loss)), false),
            csv_cell(math.floor(n.lat_min), false), csv_cell(math.floor(n.lat_avg), false),
            csv_cell(math.floor(n.lat_max), false),
            csv_cell(string.format("%.1f", n.jitter), false), csv_cell(math.floor(n.cold), false),
            csv_cell(string.format("%.2f", n.down), false), csv_cell(up_value, false),
            csv_cell(n.ip, true), csv_cell(n.cc, true),
            csv_cell(s.g or -1, false), csv_cell(s.yt or -1, false),
            csv_cell(s.cg or -1, false), csv_cell(s.tg or -1, false), csv_cell(s.ig or -1, false),
            csv_cell((n.bloat_avg and n.bloat_avg >= 0) and string.format("%.1f", n.bloat_avg) or "", false),
            csv_cell((n.bloat_avg and n.bloat_avg >= 0) and string.format("%.1f", n.bloat_delta or 0) or "", false),
            csv_cell(n.sample_series or "", true),
            csv_cell(schema2 and math.floor(n.streams_requested) or "", false),
            csv_cell(schema2 and math.floor(n.streams_peak) or "", false),
            csv_cell(schema2 and math.floor(n.wan_paused_ms) or "", false),
            csv_cell(schema2 and math.floor(n.elapsed_ms) or "", false),
            csv_cell(n.validity_flags or "", true),
            csv_cell(s.gm or -1, false)
        }, ",")
    end

    http.header("Content-Disposition", 'attachment; filename="pwbench_' .. run .. '.csv"')
    http.prepare_content("text/csv")
    http.write(table.concat(lines, "\n") .. "\n")
end

function export_run()
    local run = http.formvalue("run") or ""
    if not valid_run_id(run) then
        reply({ ok = false, error = "bad run id" })
        return
    end
    local valid = validate_result_files(run)
    if not valid then
        reply({ ok = false, error = "run not found or result files are unsafe" })
        return
    end
    local tmp = secure_temp("export", false)
    if not tmp then
        reply({ ok = false, error = "cannot create secure export workspace" })
        return
    end

    local files = { run .. ".meta" }
    for _, ext in ipairs({ ".quick.tsv", ".mid.tsv", ".full.tsv" }) do
        if fs.stat(RESULTS .. "/" .. run .. ext) then files[#files + 1] = run .. ext end
    end
    local quoted = {}
    for _, name in ipairs(files) do quoted[#quoted + 1] = shell_quote(name) end
    local rc = sys.call("timeout 20 tar -czf " .. shell_quote(tmp) .. " -C " .. shell_quote(RESULTS) ..
        " " .. table.concat(quoted, " ") .. " 2>/dev/null")
    local st = rc == 0 and fs.stat(tmp)
    if rc ~= 0 or not st or not st.size or st.size < 1 or st.size > 5 * 1024 * 1024 or
       not regular_file(tmp, 5 * 1024 * 1024) then
        os.remove(tmp)
        reply({ ok = false, error = "could not create export archive" })
        return
    end
    sys.call("chmod 600 " .. shell_quote(tmp) .. " 2>/dev/null")

    http.header("Content-Disposition", 'attachment; filename="pwbench_' .. run .. '.tar.gz"')
    http.header("Content-Length", tostring(st.size))
    http.prepare_content("application/gzip")
    local file = io.open(tmp, "rb")
    if not file then os.remove(tmp); return end
    pcall(function()
        while true do
            local chunk = file:read(65536)
            if not chunk then break end
            http.write(chunk)
        end
    end)
    file:close()
    os.remove(tmp)
end

local TSV_HEADER_25 = {
    "node", "remarks", "proto", "engine", "stage", "status", "score", "ok",
    "probes", "loss", "lat_min", "lat_avg", "lat_max", "jitter", "cold",
    "down", "up", "ip", "cc", "s_g", "s_yt", "s_cg", "s_tg", "s_ig", "series"
}
local TSV_HEADER_27 = {
    "node", "remarks", "proto", "engine", "stage", "status", "score", "ok",
    "probes", "loss", "lat_min", "lat_avg", "lat_max", "jitter", "cold",
    "down", "up", "ip", "cc", "s_g", "s_yt", "s_cg", "s_tg", "s_ig", "series",
    "bloat_avg", "bloat_delta"
}
local TSV_HEADER_34 = {
    "node", "remarks", "proto", "engine", "stage", "status", "score", "ok",
    "probes", "loss", "lat_min", "lat_avg", "lat_max", "jitter", "cold",
    "down", "up", "ip", "cc", "s_g", "s_yt", "s_cg", "s_tg", "s_ig", "series",
    "bloat_avg", "bloat_delta", "streams_requested", "streams_peak",
    "wan_paused_ms", "started_epoch", "finished_epoch", "elapsed_ms", "validity_flags"
}

local TSV_HEADER_35 = {
    "node", "remarks", "proto", "engine", "stage", "status", "score", "ok",
    "probes", "loss", "lat_min", "lat_avg", "lat_max", "jitter", "cold",
    "down", "up", "ip", "cc", "s_g", "s_yt", "s_cg", "s_tg", "s_ig", "series",
    "bloat_avg", "bloat_delta", "streams_requested", "streams_peak",
    "wan_paused_ms", "started_epoch", "finished_epoch", "elapsed_ms", "validity_flags", "s_gm"
}

local function tar_listing(path, verbose)
    local flag = verbose and "-tvzf" or "-tzf"
    -- A valid import has at most four files. head is the hard output sentinel;
    -- no archive-controlled amount of listing data is retained in Lua memory.
    return sys.exec("timeout 8 tar " .. flag .. " " .. shell_quote(path) ..
        " 2>/dev/null | head -n 5") or ""
end

local function archive_names(listing)
    local names, seen = {}, {}
    local run_id, has_meta, has_tsv = nil, false, false
    for name in listing:gmatch("[^\r\n]+") do
        if name:find("/", 1, true) or name:find("..", 1, true) or name:sub(1, 1) == "/" then
            return nil, "archive contains an unsafe path"
        end
        local rid, ext = name:match("^(%d%d%d%d%d%d%d%d_%d%d%d%d%d%d)%.([%w%.]+)$")
        if not rid or not valid_run_id(rid) or
           (ext ~= "meta" and ext ~= "quick.tsv" and ext ~= "mid.tsv" and ext ~= "full.tsv") then
            return nil, "archive contains an unsupported file"
        end
        if run_id and run_id ~= rid then
            return nil, "archive must contain one run only"
        end
        if seen[name] then return nil, "archive contains duplicate filenames" end
        seen[name] = true
        run_id = rid
        names[#names + 1] = name
        if ext == "meta" then has_meta = true else has_tsv = true end
    end
    if #names > 4 then return nil, "archive contains too many entries" end
    if #names < 2 or not has_meta or not has_tsv then
        return nil, "archive must contain one meta and at least one TSV file"
    end
    return { names = names, run_id = run_id }
end

local function archive_sizes(verbose, names)
    local lines = {}
    for line in verbose:gmatch("[^\r\n]+") do lines[#lines + 1] = line end
    if #lines ~= #names then return nil, "archive listing is unreadable" end
    local sizes, total = {}, 0
    for i, line in ipairs(lines) do
        -- BusyBox normally prints owner/group as one token (root/root); other
        -- builds may separate them or omit ownership entirely.
        local mode, expanded = line:match("^(%S+)%s+%S+/%S+%s+(%d+)%s+")
        if not mode then
            mode, expanded = line:match("^(%S+)%s+%S+%s+%S+%s+(%d+)%s+")
        end
        if not mode then
            mode, expanded = line:match("^(%S+)%s+(%d+)%s+")
        end
        if not mode or mode:sub(1, 1) ~= "-" then
            return nil, "archive may contain regular files only"
        end
        expanded = tonumber(expanded)
        if not expanded or expanded > 1024 * 1024 then
            return nil, "archive contains an oversized or unreadable file"
        end
        if names[i]:match("%.meta$") and expanded > 65536 then
            return nil, "metadata file is too large"
        end
        if line:sub(-#names[i]) ~= names[i] then return nil, "archive listing is unreadable" end
        total = total + expanded
        if total > 4 * 1024 * 1024 then return nil, "expanded archive exceeds 4 MB" end
        sizes[names[i]] = expanded
    end
    return sizes
end

local function valid_import_series(value)
    if value == "" or value == "-" then return true end
    if value:sub(1, 1) == "," or value:sub(-1) == "," or value:find(",,", 1, true) then
        return false
    end
    local count = 0
    for item in value:gmatch("[^,]+") do
        count = count + 1
        if count > 40 or not number_in_range(item, -1, 3600000, false) then return false end
    end
    return count > 0
end

local function valid_import_tsv(path)
    local st = fs.stat(path)
    if not st then return true, nil end
    if not st.size or st.size < 1 or st.size > 1024 * 1024 then return false end
    if not regular_file(path, 1024 * 1024) then return false end
    local data = read_file(path, 1024 * 1024)
    if not data or data:find("\0", 1, true) then return false end
    local columns, rows, seen_nodes = nil, 0, {}
    for line in data:gmatch("[^\r\n]+") do
        if #line > 8192 or line:find("[%z\1-\8\11\12\14-\31\127]") then return false end
        local fields = split_tab(line)
        if not columns then
            columns = #fields
            local header = columns == 35 and TSV_HEADER_35 or (columns == 34 and TSV_HEADER_34 or (columns == 27 and TSV_HEADER_27 or TSV_HEADER_25))
            if columns ~= 25 and columns ~= 27 and columns ~= 34 and columns ~= 35 then return false end
            for i = 1, columns do
                if fields[i] ~= header[i] then return false end
            end
        else
            rows = rows + 1
            if rows > 4096 or #fields ~= columns then return false end
            local node = fields[1]
            if #node > 128 or not node:match("^[A-Za-z0-9_%-]+$") or seen_nodes[node] then
                return false
            end
            seen_nodes[node] = true
            if #fields[2] > 512 or not IMPORT_PROTOCOLS[fields[3]] or
               (fields[4] ~= "xray" and fields[4] ~= "sing-box") or
               (fields[5] ~= "quick" and fields[5] ~= "mid" and fields[5] ~= "full") or
               (fields[6] ~= "OK" and fields[6] ~= "DEAD" and
                fields[6] ~= "UNSTABLE" and fields[6] ~= "START_FAIL") then
                return false
            end
            if not number_in_range(fields[7], 0, 100, false) or
               not number_in_range(fields[8], 0, 20, true) or
               not number_in_range(fields[9], 0, 20, true) or
               not number_in_range(fields[10], 0, 100, false) then
                return false
            end
            for i = 11, 15 do
                if not number_in_range(fields[i], 0, 3600000, false) then return false end
            end
            if not number_in_range(fields[16], 0, 1000000, false) or
               not number_in_range(fields[17], 0, 1000000, false) then
                return false
            end
            if fields[18] ~= "" and not valid_ipv4(fields[18]) then return false end
            if fields[19] ~= "" and not valid_cc(fields[19]) then return false end
            for i = 20, 24 do
                if not number_in_range(fields[i], -1, 86400000, true) then return false end
            end
            if not valid_import_series(fields[25]) then return false end
            if columns == 27 and
               (not number_in_range(fields[26], -1, 3600000, false) or
                not number_in_range(fields[27], -3600000, 3600000, false)) then
                return false
            end
            if columns == 34 then
                if not number_in_range(fields[28], 0, 8, true) or
                   not number_in_range(fields[29], 0, 8, true) or
                   not number_in_range(fields[30], 0, 31536000000, true) or
                   not number_in_range(fields[31], 0, 4102444800, true) or
                   not number_in_range(fields[32], 0, 4102444800, true) or
                   not number_in_range(fields[33], 0, 31536000000, true) or
                   not valid_flag_list(fields[34]) then
                    return false
                end
                if tonumber(fields[31]) > 0 and tonumber(fields[32]) > 0 and
                   tonumber(fields[32]) < tonumber(fields[31]) then
                    return false
                end
            end
        end
    end
    return columns ~= nil, columns
end

local function read_import_meta(path, run)
    local st = fs.stat(path)
    if not st or not st.size or st.size < 1 or st.size > 65536 then
        return nil, "metadata file is too large"
    end
    if sys.call("test -f " .. shell_quote(path) .. " && test ! -L " .. shell_quote(path)) ~= 0 then
        return nil, "metadata is not a regular file"
    end
    local data = read_file(path, 65536)
    if not data or data:find("\0", 1, true) then return nil, "metadata is unreadable" end
    local meta, lines = {}, 0
    for line in data:gmatch("[^\r\n]+") do
        lines = lines + 1
        if lines > 128 or #line > 4096 or line:find("[%z\1-\31\127]") then
            return nil, "metadata is invalid"
        end
        local key, value = line:match("^([%w_]+)=(.*)$")
        if not key or meta[key] ~= nil then return nil, "metadata is invalid" end
        meta[key] = value
    end
    return sanitize_meta(meta, run, true)
end

local function write_sanitized_meta(path, meta)
    local tmp = path .. ".sanitized"
    local file = io.open(tmp, "w")
    if not file then return false end
    for _, key in ipairs(META_ORDER) do
        if meta[key] ~= nil then file:write(key .. "=" .. tostring(meta[key]) .. "\n") end
    end
    file:close()
    if not os.rename(tmp, path) then
        os.remove(tmp)
        return false
    end
    return sys.call("chmod 600 " .. shell_quote(path)) == 0
end

function import_run()
    local workspace = secure_temp("import", true)
    if not workspace then
        reply({ ok = false, error = "cannot create temporary import workspace" })
        return
    end
    local staging = nil

    local upload_path = workspace .. "/archive.tar.gz"
    local upload_file, upload_size, upload_error = nil, 0, nil
    local handling_archive, archive_seen = false, false
    local function close_upload()
        if upload_file then
            pcall(upload_file.close, upload_file)
            upload_file = nil
        end
    end
    local function cleanup()
        close_upload()
        sys.call("rm -rf " .. shell_quote(workspace))
        if staging then sys.call("rm -rf " .. shell_quote(staging)); staging = nil end
    end

    local handler_ok = pcall(http.setfilehandler, function(meta, chunk, eof)
        if meta then
            handling_archive = (meta.name == "archive")
            if handling_archive then
                if archive_seen then
                    upload_error = "only one archive may be uploaded"
                    handling_archive = false
                    return
                end
                archive_seen = true
                local opened, file = pcall(io.open, upload_path, "wb")
                if opened and file then
                    upload_file = file
                    sys.call("chmod 600 " .. shell_quote(upload_path) .. " 2>/dev/null")
                else upload_error = "cannot create temporary upload" end
            end
        end
        if not handling_archive then return end
        if chunk and not upload_error then
            upload_size = upload_size + #chunk
            if upload_size > 5 * 1024 * 1024 then
                upload_error = "archive exceeds 5 MB limit"
                close_upload()
            else
                local written = pcall(upload_file.write, upload_file, chunk)
                if not written then
                    upload_error = "cannot write temporary upload"
                    close_upload()
                end
            end
        end
        if eof then
            close_upload()
            handling_archive = false
        end
    end)
    if not handler_ok then
        cleanup()
        reply({ ok = false, error = "cannot initialize upload handler" })
        return
    end

    local function process_import()
        if not luci.dispatcher.test_post_security() then return false end
        close_upload()
        if upload_error then return { ok = false, error = upload_error } end
        local upload_st = fs.stat(upload_path)
        if not upload_st or not upload_st.size or upload_st.size < 1 or
           upload_st.size ~= upload_size or upload_size > 5 * 1024 * 1024 or
           not regular_file(upload_path, 5 * 1024 * 1024) then
            return { ok = false, error = "no valid archive uploaded" }
        end
        if engine_alive() then
            return { ok = false, error = "cannot import while a benchmark is running" }
        end

        local info, err = archive_names(tar_listing(upload_path, false))
        if not info then return { ok = false, error = err } end
        local sizes, size_error = archive_sizes(tar_listing(upload_path, true), info.names)
        if not sizes then return { ok = false, error = size_error } end
        local run_id = info.run_id
        for _, ext in ipairs({ ".meta", ".quick.tsv", ".mid.tsv", ".full.tsv" }) do
            if fs.stat(RESULTS .. "/" .. run_id .. ext) then
                return { ok = false, error = "this run ID already exists on this router" }
            end
        end

        local extract_args = {}
        for _, name in ipairs(info.names) do extract_args[#extract_args + 1] = shell_quote(name) end
        if sys.call("timeout 12 tar -xzf " .. shell_quote(upload_path) .. " -C " .. shell_quote(workspace) ..
            " " .. table.concat(extract_args, " ") .. " 2>/dev/null") ~= 0 then
            return { ok = false, error = "archive extraction failed" }
        end
        local chmod_args = {}
        for _, name in ipairs(info.names) do
            local path = workspace .. "/" .. name
            chmod_args[#chmod_args + 1] = shell_quote(path)
            local st = fs.stat(path)
            if not st or st.size ~= sizes[name] or
               sys.call("test -f " .. shell_quote(path) .. " && test ! -L " .. shell_quote(path)) ~= 0 then
                return { ok = false, error = "extracted file does not match archive metadata" }
            end
        end
        if sys.call("chmod 600 " .. table.concat(chmod_args, " ") .. " 2>/dev/null") ~= 0 then
            return { ok = false, error = "cannot secure extracted files" }
        end

        local import_schema = nil
        for _, ext in ipairs({ ".quick.tsv", ".mid.tsv", ".full.tsv" }) do
            local valid, columns = valid_import_tsv(workspace .. "/" .. run_id .. ext)
            if not valid then return { ok = false, error = "TSV validation failed" } end
            if columns and (not import_schema or columns > import_schema) then import_schema = columns end
        end
        local meta_path = workspace .. "/" .. run_id .. ".meta"
        local meta, meta_error = read_import_meta(meta_path, run_id)
        if not meta then return { ok = false, error = meta_error } end
        if import_schema == 34 and meta.result_schema == nil then meta.result_schema = "2" end
        if meta.result_schema == "1" then meta.result_schema = "2" end
        local router = meta.router or "unknown"
        meta.source = "import"
        meta.imported_at = tostring(os.time())
        meta.imported_from = router
        if not write_sanitized_meta(meta_path, meta) then
            return { ok = false, error = "cannot write sanitized metadata" }
        end

        if not secure_directory(RESULTS, false) then
            if path_present(RESULTS) or sys.call("mkdir -m 700 " .. shell_quote(RESULTS) .. " 2>/dev/null") ~= 0 then
                return { ok = false, error = "cannot create secure results directory" }
            end
        end
        if not secure_directory(RESULTS, false) then
            return { ok = false, error = "results directory is not secure" }
        end
        local store_names = {}
        for _, ext in ipairs({ ".quick.tsv", ".mid.tsv", ".full.tsv" }) do
            local name = run_id .. ext
            if sizes[name] then store_names[#store_names + 1] = name end
        end
        -- Publish meta last so readers never observe a partially imported run.
        store_names[#store_names + 1] = run_id .. ".meta"

        local raw_stage = trim(sys.exec("mktemp -d " .. shell_quote(RESULTS .. "/.import.XXXXXX") ..
            " 2>/dev/null") or "")
        local stage_pattern = "^" .. RESULTS:gsub("([^%w])", "%%%1") .. "/%.import%.[A-Za-z0-9]+$"
        if not raw_stage:match(stage_pattern) then
            return { ok = false, error = "cannot create import staging directory" }
        end
        staging = raw_stage
        if not secure_directory(staging, true) then
            return { ok = false, error = "cannot secure import staging directory" }
        end
        for _, name in ipairs(store_names) do
            local source, target = workspace .. "/" .. name, staging .. "/" .. name
            if not regular_file(source, 1024 * 1024) or
               sys.call("cp " .. shell_quote(source) .. " " .. shell_quote(target) .. " 2>/dev/null") ~= 0 or
               sys.call("chmod 600 " .. shell_quote(target) .. " 2>/dev/null") ~= 0 or
               not regular_file(target, 1024 * 1024) then
                return { ok = false, error = "cannot stage imported result" }
            end
        end
        for _, name in ipairs(store_names) do
            if path_present(RESULTS .. "/" .. name) then
                return { ok = false, error = "this run ID already exists on this router" }
            end
        end

        invalidate_runs()
        local published = {}
        for _, name in ipairs(store_names) do
            -- Hard-link publication is atomic and never overwrites an existing name.
            if sys.call("ln " .. shell_quote(staging .. "/" .. name) .. " " ..
                shell_quote(RESULTS .. "/" .. name) .. " 2>/dev/null") ~= 0 then
                for _, stored in ipairs(published) do os.remove(RESULTS .. "/" .. stored) end
                return { ok = false, error = "could not publish imported result without clobbering" }
            end
            published[#published + 1] = name
        end
        if sys.call("rm -rf " .. shell_quote(staging) .. " 2>/dev/null") == 0 then staging = nil end
        local retention_ok, remaining, pruned, total = pcall(enforce_retention)
        if not retention_ok then
            -- The run is already published; report the partial success rather
            -- than claiming that the import itself failed.
            invalidate_runs()
            return { ok = true, run = run_id, router = router, imported = #info.names,
                warning = "import stored, but retention enforcement failed" }
        end
        return { ok = true, run = run_id, router = router, imported = #info.names,
            pruned = pruned, total_size = total, runs_remaining = #remaining }
    end

    local called, result = pcall(process_import)
    cleanup()
    if not called then
        reply({ ok = false, error = "import processing failed" })
    elseif result == false then
        return
    else
        reply(result)
    end
end

local function read_notify_config()
    local n = read_kv(BASE .. "/notify.conf")
    return {
        notify_enabled = n.enabled == "1" and "1" or "0",
        notify_type = n.type == "webhook" and "webhook" or "telegram",
        notify_url = n.url or "",
        notify_chat_id = n.chat_id or "",
        notify_proxy_port = num(n.proxy_port),
        notify_token_set = (n.token and n.token ~= "") and true or false
    }
end

local function save_notify_config(prepare_only)
    local old = read_kv(BASE .. "/notify.conf")
    local enabled = http.formvalue("notify_enabled") == "1" and "1" or "0"
    local typ = http.formvalue("notify_type") == "webhook" and "webhook" or "telegram"
    local url = http.formvalue("notify_url") or old.url or ""
    local token = http.formvalue("notify_token") or ""
    local chat = http.formvalue("notify_chat_id") or old.chat_id or ""
    local proxy = tonumber(http.formvalue("notify_proxy_port") or "") or num(old.proxy_port)
    local clear = http.formvalue("notify_clear") == "1"

    if clear then token = "" elseif token == "" then token = old.token or "" end
    if proxy < 0 or proxy > 65535 then return false, "invalid notification proxy port" end
    if url ~= "" and (not url:match("^https://[%w%._%-%?&=/%%:+]+$") or url:find('"', 1, true)) then
        return false, "webhook URL must be a valid HTTPS URL"
    end
    if token ~= "" and not token:match("^[%w%._~%+:/=-]+$") then
        return false, "notification token contains unsupported characters"
    end
    if chat ~= "" and not chat:match("^%-?%d+$") then
        return false, "Telegram chat ID must contain digits only"
    end
    if enabled == "1" then
        if typ == "telegram" and (token == "" or chat == "") then
            return false, "Telegram requires a bot token and chat ID"
        elseif typ == "webhook" and url == "" then
            return false, "Webhook requires an HTTPS URL"
        end
    end

    local notify_data = "enabled=" .. enabled .. "\ntype=" .. typ .. "\nurl=" .. url ..
        "\ntoken=" .. token .. "\nchat_id=" .. chat .. "\nproxy_port=" .. math.floor(proxy) .. "\n"
    if prepare_only then return true, notify_data end
    local saved, save_error = atomic_write_file(BASE .. "/notify.conf", notify_data, "600")
    if not saved then return false, "cannot safely write notification settings: " .. tostring(save_error) end
    return true
end

function config()
    if http.getenv("REQUEST_METHOD") == "POST" then
        if not luci.dispatcher.test_post_security() then
            return
        end
        local c = read_config()
        if c.settings_recovery_error then
            reply({ ok = false, error = "settings recovery failed: " .. tostring(c.settings_recovery_error) })
            return
        end
        local expected_config_data = read_file(CONFIG, 1024 * 1024)
        local previous_config = read_kv(CONFIG)
        -- Keep the raw persisted bit separate from read_config(): that helper
        -- intentionally masks stale consent to "0" for display. A stale raw
        -- "1" must not be mistaken for a fresh checkbox acknowledgment on POST.
        local previous_ack_raw = previous_config.schedule_warning_ack == "1"
        local previous_ack_valid = c.schedule_warning_ack == "1"
        local previous_signature = previous_config.schedule_warning_ack_signature or ""
        local requested_profile = http.formvalue("profile")
        if requested_profile == "home" or requested_profile == "shop" then
            if requested_profile ~= c.profile then
                local saved = read_profile(requested_profile)
                if next(saved) then
                    c = read_config()
                    if c.settings_recovery_error then
                        reply({ ok = false, error = "settings recovery failed: " .. tostring(c.settings_recovery_error) })
                        return
                    end
                    c.profile = requested_profile
                    c.mode = saved.mode or c.mode
                    c.theme = saved.theme or c.theme
                    c.top = num(saved.full_top) > 0 and num(saved.full_top) or (num(saved.top) > 0 and num(saved.top) or c.top)
                    c.mid_top = num(saved.mid_top) > 0 and num(saved.mid_top) or c.mid_top
                    c.mid_streams = num(saved.mid_streams) > 0 and num(saved.mid_streams) or c.mid_streams
                    c.mid_mb = num(saved.mid_mb) > 0 and num(saved.mid_mb) or c.mid_mb
                    c.samples = num(saved.samples) > 0 and num(saved.samples) or c.samples
                    c.streams = num(saved.streams) > 0 and num(saved.streams) or c.streams
                    c.dl_mb = num(saved.dl_mb) > 0 and num(saved.dl_mb) or c.dl_mb
                    c.up_mb = (saved.up_mb ~= nil) and num(saved.up_mb) or c.up_mb
                    c.dref = num(saved.dref) > 0 and num(saved.dref) or c.dref
                    c.keep_runs = math.floor(num(saved.keep_runs))
                    if c.keep_runs < 1 then c.keep_runs = 20 end
                    if c.keep_runs > 200 then c.keep_runs = 200 end
                    c.keep_days = math.floor(num(saved.keep_days))
                    if c.keep_days < 0 then c.keep_days = 0 end
                    if c.keep_days > 365 then c.keep_days = 365 end
                    c.transfer_timeout_sec = math.floor(num(saved.transfer_timeout_sec))
                    if c.transfer_timeout_sec < 10 or c.transfer_timeout_sec > 60 then c.transfer_timeout_sec = 30 end
                    c.sites = saved.sites or c.sites
                    c.schedule_enabled = saved.schedule_enabled == "1" and "1" or "0"
                    c.schedule_time = saved.schedule_time or "03:00"
                    c.bufferbloat = saved.bufferbloat == "1" and "1" or "0"
                    c.parallel_nodes = config_integer(saved, "parallel_nodes", c.parallel_nodes, 1, 4)
                    c.max_total_streams = config_integer(saved, "max_total_streams", c.max_total_streams, 4, 16)
                    c.wan_aware = config_integer(saved, "wan_aware", c.wan_aware, 0, 1)
                    c.wan_target_mbps = config_integer(saved, "wan_target_mbps", c.wan_target_mbps, 50, 1000)
                    c.wan_headroom_pct = config_integer(saved, "wan_headroom_pct", c.wan_headroom_pct, 10, 40)
                    c.wan_known_mbps = 0
                    c.node_streams = valid_node_streams(saved.node_streams or "") or c.node_streams or ""
                    c.schedule_warning_ack = "0"
                    c.schedule_warning_ack_stale = "0"
                    c.schedule_enabled = "0"
                else
                    c.profile = requested_profile
                end
            end
        end
        local mode = http.formvalue("mode")
        if mode == "quick" or mode == "normal" or mode == "full" or mode == "custom" then
            c.mode = mode
        end
        local theme = http.formvalue("theme")
        if theme == "auto" or theme == "dark" or theme == "light" then c.theme = theme end
        local sched = http.formvalue("schedule_enabled")
        if sched == "1" or sched == "0" then c.schedule_enabled = sched end
        local sched_time = http.formvalue("schedule_time") or ""
        local sh, sm = sched_time:match("^(%d%d):(%d%d)$")
        if sh and sm and tonumber(sh) < 24 and tonumber(sm) < 60 then c.schedule_time = sched_time end
        local bloat = http.formvalue("bufferbloat")
        if bloat == "1" or bloat == "0" then c.bufferbloat = bloat end

        local top = request_integer("top", c.top, 1, 100000)
        local mid_top = request_integer("mid_top", c.mid_top, 1, 100000)
        if not top or not mid_top then
            reply({ ok = false, error = "تعداد نودهای مرحله میانی و کامل باید عدد صحیح بین ۱ تا ۱۰۰۰۰۰ باشد" })
            return
        end
        c.top, c.mid_top = top, mid_top
        local mid_streams = tonumber(http.formvalue("mid_streams") or "")
        if mid_streams and mid_streams >= 1 and mid_streams <= 4 then c.mid_streams = math.floor(mid_streams) end
        local mid_mb = tonumber(http.formvalue("mid_mb") or "")
        if mid_mb and mid_mb >= 1 and mid_mb <= 4 then c.mid_mb = math.floor(mid_mb) end

        local samples = tonumber(http.formvalue("samples") or "")
        if samples and samples >= 3 and samples <= 20 then c.samples = math.floor(samples) end

        local streams = tonumber(http.formvalue("streams") or "")
        if streams and streams >= 1 and streams <= 8 then c.streams = math.floor(streams) end

        local mb = tonumber(http.formvalue("dl_mb") or "")
        if mb and mb >= 1 and mb <= 20 then c.dl_mb = math.floor(mb) end

        local up = tonumber(http.formvalue("up_mb") or "")
        if up and up >= 0 and up <= 10 then c.up_mb = math.floor(up) end

        local dref = tonumber(http.formvalue("dref") or "")
        if dref and dref >= 10 and dref <= 1000 then c.dref = math.floor(dref) end

        local keep = tonumber(http.formvalue("keep_runs") or "")
        if keep and keep >= 1 and keep <= 200 then c.keep_runs = math.floor(keep) end

        local keep_days = tonumber(http.formvalue("keep_days") or "")
        if keep_days and keep_days >= 0 and keep_days <= 365 then c.keep_days = math.floor(keep_days) end
        local transfer_timeout = tonumber(http.formvalue("transfer_timeout_sec") or "")
        if transfer_timeout and transfer_timeout >= 10 and transfer_timeout <= 60 then c.transfer_timeout_sec = math.floor(transfer_timeout) end

        local sites = http.formvalue("sites") or ""
        local ok = {}
        for s in sites:gmatch("[^,]+") do
            for _, k in ipairs(SITE_KEYS) do
                if s == k then ok[#ok + 1] = k end
            end
        end
        if #ok > 0 then c.sites = table.concat(ok, ",") end

        local parallel_nodes = request_integer("parallel_nodes", c.parallel_nodes, 1, 4)
        local parallel_mode = http.formvalue("parallel_mode") or c.parallel_mode
        if parallel_mode ~= "auto" and parallel_mode ~= "manual" then parallel_mode = c.parallel_mode end
        local max_total_streams = request_integer("max_total_streams", c.max_total_streams, 4, 16)
        local wan_aware = request_integer("wan_aware", c.wan_aware, 0, 1)
        local wan_target = request_integer("wan_target_mbps", c.wan_target_mbps, 50, 1000)
        local wan_headroom = request_integer("wan_headroom_pct", c.wan_headroom_pct, 10, 40)
        local wan_direction = http.formvalue("wan_direction") or c.wan_direction
        if wan_direction ~= "both" and wan_direction ~= "download" and wan_direction ~= "upload" then wan_direction = c.wan_direction end
        local wan_down_limit = request_integer("wan_down_limit_mbps", c.wan_down_limit_mbps, 0, 1000)
        local wan_up_limit = request_integer("wan_up_limit_mbps", c.wan_up_limit_mbps, 0, 1000)
        local baseline = request_integer("baseline", c.baseline, 0, 1)
        if not parallel_nodes or not max_total_streams or not wan_aware or not wan_target or
           not wan_headroom or not wan_down_limit or not wan_up_limit or not baseline then
            reply({ ok = false, error = "invalid concurrency or WAN settings" })
            return
        end
        c.parallel_mode, c.parallel_nodes, c.max_total_streams = parallel_mode, parallel_nodes, max_total_streams
        c.wan_aware, c.wan_target_mbps = wan_aware, wan_target
        c.wan_headroom_pct, c.wan_known_mbps = wan_headroom, 0
        c.wan_direction, c.wan_down_limit_mbps, c.wan_up_limit_mbps = wan_direction, wan_down_limit, wan_up_limit
        c.baseline = baseline
        if http.formvalue("node_streams") ~= nil then
            local node_streams = valid_node_streams(http.formvalue("node_streams"))
            if not node_streams then
                reply({ ok = false, error = "invalid per-node stream map" })
                return
            end
            c.node_streams = node_streams
        end
        if http.formvalue("schedule_warning_ack") ~= nil then
            local ack = http.formvalue("schedule_warning_ack")
            if ack ~= "0" and ack ~= "1" then
                reply({ ok = false, error = "invalid scheduled warning acknowledgment" })
                return
            end
            c.schedule_warning_ack = ack
        end
        local ack_explicit = http.formvalue("schedule_warning_ack_explicit") == "1"
        local current_ack_signature = schedule_ack_signature(c, count_nodes())
        local schedule_ack_signature_to_save = ""
        if c.schedule_warning_ack == "1" then
            local same_valid_ack = previous_ack_valid and previous_signature == current_ack_signature
            if not same_valid_ack and not ack_explicit then
                -- A checked box carried over from stale consent is not a new
                -- user action. The UI sends ack_explicit only when the server
                -- previously reported no valid acknowledgment and the user
                -- checks the box after seeing the current estimate.
                c.schedule_warning_ack = "0"
                c.schedule_warning_ack_stale = "1"
                c.schedule_enabled = "0"
            else
                schedule_ack_signature_to_save = current_ack_signature
                c.schedule_warning_ack_stale = "0"
            end
        end
        if c.schedule_enabled == "1" and c.schedule_warning_ack ~= "1" then
            reply({ ok = false, error = "scheduled runs require acknowledgment of the current bandwidth estimate" })
            return
        end

        local save_notify = http.formvalue("notify_enabled") ~= nil or http.formvalue("notify_type") ~= nil or
            http.formvalue("notify_url") ~= nil or http.formvalue("notify_token") ~= nil or
            http.formvalue("notify_chat_id") ~= nil or http.formvalue("notify_proxy_port") ~= nil or
            http.formvalue("notify_clear") ~= nil
        local notify_data = nil
        if save_notify then
            local notify_valid, prepared = save_notify_config(true)
            if not notify_valid then
                reply({ ok = false, error = prepared })
                return
            end
            notify_data = prepared
        end

        local existing_config = read_kv(CONFIG)
        local config_data = "profile=" .. c.profile .. "\n" ..
            "mode=" .. c.mode .. "\n" ..
            "theme=" .. c.theme .. "\n" ..
            "top=" .. c.top .. "\nfull_top=" .. c.top .. "\n" ..
            "mid_top=" .. c.mid_top .. "\nmid_streams=" .. c.mid_streams .. "\nmid_mb=" .. c.mid_mb .. "\n" ..
            "samples=" .. c.samples .. "\nstreams=" .. c.streams .. "\ndl_mb=" .. c.dl_mb .. "\nup_mb=" .. c.up_mb .. "\n" ..
            "dref=" .. c.dref .. "\nkeep_runs=" .. c.keep_runs .. "\nkeep_days=" .. c.keep_days .. "\ntransfer_timeout_sec=" .. c.transfer_timeout_sec .. "\nsites=" .. c.sites .. "\n" ..
            "schedule_enabled=" .. c.schedule_enabled .. "\nschedule_time=" .. c.schedule_time .. "\n" ..
            "bufferbloat=" .. c.bufferbloat .. "\n" ..
            "parallel_mode=" .. c.parallel_mode .. "\nparallel_nodes=" .. c.parallel_nodes .. "\nmax_total_streams=" .. c.max_total_streams .. "\n" ..
            "wan_aware=" .. c.wan_aware .. "\nwan_target_mbps=" .. c.wan_target_mbps .. "\n" ..
            "wan_headroom_pct=" .. c.wan_headroom_pct .. "\n" ..
            "wan_direction=" .. c.wan_direction .. "\nwan_down_limit_mbps=" .. c.wan_down_limit_mbps .. "\nwan_up_limit_mbps=" .. c.wan_up_limit_mbps .. "\n" ..
            "baseline=" .. c.baseline .. "\n" ..
            "node_streams=" .. c.node_streams .. "\nschedule_warning_ack=" .. c.schedule_warning_ack .. "\n" ..
            "schedule_warning_ack_signature=" .. schedule_ack_signature_to_save .. "\n"
        if existing_config.results_quota_mb ~= nil then
            config_data = config_data .. "results_quota_mb=" .. tostring(c.results_quota_mb) .. "\n"
        end
        local committed, commit_error = commit_settings_pair(config_data, serialize_profile(c), c.profile, expected_config_data)
        if not committed then
            reply({ ok = false, error = "settings were not saved: " .. tostring(commit_error) })
            return
        end
        if save_notify then
            local notify_ok, notify_error = atomic_write_file(BASE .. "/notify.conf", notify_data, "600")
            if not notify_ok then
                reply({ ok = false, error = "configuration and profile were saved, but notification settings were not saved: " .. tostring(notify_error) })
                return
            end
        end
        local n = read_notify_config()
        for k, v in pairs(n) do c[k] = v end

        reply({ ok = true, config = c })
        return
    end

    local c = read_config()
    if c.settings_recovery_error then
        reply({ ok = false, error = "settings recovery failed: " .. tostring(c.settings_recovery_error) })
        return
    end
    local n = read_notify_config()
    for k, v in pairs(n) do c[k] = v end
    reply({ ok = true, config = c })
end

function activate()
    if not luci.dispatcher.test_post_security() then
        return
    end

    local node = http.formvalue("node") or ""
    if not node:match("^[A-Za-z0-9_%-]+$") then
        reply({ ok = false, error = "invalid node" })
        return
    end
    if engine_alive() then
        reply({ ok = false, error = "a test is running" })
        return
    end
    if apply_snapshot().applying then
        reply({ ok = false, error = "another node activation is in progress" })
        return
    end

    local info = uci_info()
    if not info.nodes[node] then
        reply({ ok = false, error = "node not found" })
        return
    end

    if not fs.stat("/etc/init.d/passwall2") then
        reply({ ok = false, error = "passwall2 init script not found; cannot apply" })
        return
    end
    if not fs.stat(ACTIVATE) or sys.call("test -x " .. shell_quote(ACTIVATE)) ~= 0 then
        reply({ ok = false, error = "activation helper is missing or not executable" })
        return
    end

    local gnode = info.global.node or ""
    if gnode == "" then
        reply({ ok = false, error = "cannot detect the active node" })
        return
    end

    if not gnode:match("^[A-Za-z0-9_%-]+$") then
        reply({ ok = false, error = "unexpected active node id" })
        return
    end

    local ginfo = info.nodes[gnode] or {}
    local mode = (ginfo.protocol == "_shunt") and "shunt" or "global"
    local base

    if mode == "shunt" then
        base = "passwall2." .. gnode .. ".default_node"
    else
        base = "passwall2.@global[0].node"
    end

    local valid_base = (mode == "global" and base == "passwall2.@global[0].node") or
        (mode == "shunt" and base:match("^passwall2%.[A-Za-z0-9_%-]+%.default_node$"))
    if not valid_base then
        reply({ ok = false, error = "unexpected activation target" })
        return
    end

    local previous = trim(sys.exec("uci -q get " .. shell_quote(base) .. " 2>/dev/null") or "")
    if #previous > 128 or (previous ~= "" and not previous:match("^[A-Za-z0-9_%-]+$")) then
        reply({ ok = false, error = "unexpected previous node id" })
        return
    end

    if previous == node then
        reply({
            ok = true, previous = previous, current = node, mode = mode, applying = false,
            shunt = (mode == "shunt") and gnode or "",
            output = "already active"
        })
        return
    end

    if not ensure_runtime(true) then
        reply({ ok = false, error = "cannot create or validate secure runtime directory" })
        return
    end

    local apply_id = new_apply_id()
    if not apply_id then
        reply({ ok = false, error = "could not generate activation id" })
        return
    end
    -- Publish a fresh ID before launch so every status/rc read is scoped to this
    -- request. A stale numeric rc, or an rc belonging to an older activation,
    -- can therefore never be consumed as this activation's result.
    if not write_private_file(APPLY_ID, apply_id .. "\n") then
        reply({ ok = false, error = "could not record activation id" })
        return
    end

    local action_log = secure_temp("activate-log", false)
    if not action_log then
        reply({ ok = false, error = "could not create activation log", apply_id = apply_id })
        return
    end

    -- The helper owns the lifecycle lock, UCI changes and auto-rollback. The
    -- fourth argument is the controller-generated activation ID.
    local launch = "( " .. shell_quote(ACTIVATE) .. " " .. shell_quote(base) .. " " ..
        shell_quote(node) .. " " .. shell_quote(previous) .. " " .. shell_quote(apply_id) ..
        " > " .. shell_quote(action_log) .. " 2>&1 ) </dev/null >/dev/null 2>&1 &"
    if sys.call(launch) ~= 0 then
        os.remove(action_log)
        reply({ ok = false, error = "could not launch activation helper", apply_id = apply_id })
        return
    end

    -- Give the helper a bounded opportunity to acquire the lock and publish its
    -- matching handshake. Status never infers "applying" from a marker alone.
    local snapshot = apply_snapshot(apply_id)
    for _ = 1, 3 do
        if snapshot.apply_rc ~= "" or snapshot.applying then break end
        sys.call("sleep 1")
        snapshot = apply_snapshot(apply_id)
    end
    local output = read_file(action_log, 32768) or ""
    os.remove(action_log)
    if snapshot.apply_rc == "" and not snapshot.applying then
        reply({
            ok = false, error = "activation helper did not acknowledge the request",
            applying = false, apply_id = apply_id, apply_rc = "", output = output,
            mode = mode, previous = previous, current = node,
            shunt = (mode == "shunt") and gnode or ""
        })
        return
    end

    reply({
        ok = true,
        applying = snapshot.applying,
        apply_id = apply_id,
        apply_rc = snapshot.apply_rc,
        output = output,
        mode = mode,
        previous = previous,
        current = node,
        shunt = (mode == "shunt") and gnode or "",
        preflight = preflight(info)
    })
end

local function sanitize_iprisk_result(value, ip)
    if type(value) ~= "table" or value.ip ~= ip then return nil end
    local cc = clean_geo_text(value.cc, 2)
    local asn = clean_geo_text(value.asn, 64):match("^(AS%d+)") or ""
    local source = (value.source == "ip-api" or value.source == "ipwho.is") and value.source or "ip-api"
    return {
        ok = true, ip = ip, country = clean_geo_text(value.country, 128),
        cc = valid_cc(cc) and cc or "", city = clean_geo_text(value.city, 128),
        isp = clean_geo_text(value.isp, 256), org = clean_geo_text(value.org, 256),
        asn = asn, proxy = value.proxy == true, hosting = value.hosting == true,
        mobile = value.mobile == true, source = source
    }
end

function iprisk()
    local ip = http.formvalue("ip") or ""
    if not valid_ipv4(ip) then
        reply({ ok = false, error = "invalid ip" })
        return
    end

    local cache = CACHE .. "/iprisk_" .. ip .. ".json"
    local st = ensure_runtime(false) and regular_file(cache, 65536) and fs.stat(cache) or nil
    if st and st.mtime and (os.time() - st.mtime) < 21600 then
        local cached = sanitize_iprisk_result(read_json_cache(cache, ip), ip)
        if cached then
            reply(cached)
            return
        end
    end

    local result = {
        ok = true, ip = ip, country = "", cc = "", city = "",
        isp = "", org = "", asn = "", proxy = false, hosting = false,
        mobile = false, source = "ip-api"
    }

    local url = "https://ip-api.com/json/" .. ip ..
        "?fields=status,message,country,countryCode,city,isp,org,as,proxy,hosting,mobile,query"
    local raw = sys.exec("curl -fsS --max-time 6 " .. shell_quote(url) .. " 2>/dev/null") or ""
    local data = jsonc.parse(raw)

    if data and data.status == "success" and data.query == ip then
        result.country = clean_geo_text(data.country, 128)
        result.cc = clean_geo_text(data.countryCode, 2)
        result.city = clean_geo_text(data.city, 128)
        result.isp = clean_geo_text(data.isp, 256)
        result.org = clean_geo_text(data.org, 256)
        result.asn = clean_geo_text(data.as, 64)
        result.proxy = (data.proxy == true)
        result.hosting = (data.hosting == true)
        result.mobile = (data.mobile == true)
    else
        local g = sys.exec("curl -fsS --max-time 8 " ..
            shell_quote("https://ipwho.is/" .. ip) .. " 2>/dev/null") or ""
        local geo = jsonc.parse(g)
        if geo and geo.success == true and geo.ip == ip then
            local conn = type(geo.connection) == "table" and geo.connection or {}
            result.country = clean_geo_text(geo.country, 128)
            result.cc = clean_geo_text(geo.country_code, 2)
            result.city = clean_geo_text(geo.city, 128)
            result.isp = clean_geo_text(conn.isp or conn.org, 256)
            result.org = clean_geo_text(conn.org, 256)
            result.source = "ipwho.is"
        else
            reply({ ok = false, error = "lookup failed" })
            return
        end
    end

    result = sanitize_iprisk_result(result, ip)
    if result then write_private_file(cache, jsonc.stringify(result)) end
    reply(result or { ok = false, error = "lookup failed" })
end

function delete_runs()
    if not luci.dispatcher.test_post_security() then
        return
    end

    if engine_alive() then
        reply({ ok = false, error = "a test is running" })
        return
    end

    invalidate_runs()
    local deleted = 0

    if (http.formvalue("all") or "") == "1" then
        for _, r in ipairs(list_runs()) do
            if remove_result_run(r.run) then deleted = deleted + 1 end
        end
    else
        local ids = http.formvalue("runs") or ""
        for run in ids:gmatch("[^,]+") do
            if remove_result_run(run) then deleted = deleted + 1 end
        end
    end

    local list, pruned, total = enforce_retention()
    reply({ ok = true, deleted = deleted + pruned, deleted_selected = deleted,
        pruned = pruned, runs = list, total_size = total })
end

-- ---------------------------------------------------------------- subscriptions
-- Manual PassWall2 subscription refresh. The real work is done by subupdate.sh,
-- which calls PassWall2's own subscribe.lua under the pwbench lifecycle lock, so it
-- can never overlap a benchmark or a node activation. Subscription URLs are never
-- sent to the browser.
local function subupdate_alive()
    for name in fs.dir("/proc") do
        if name:match("^%d+$") then
            local cmd = read_file("/proc/" .. name .. "/cmdline", 4096)
            if cmd and cmd:find("subupdate.sh", 1, true) then return true end
        end
    end
    return false
end

local function subupdate_state()
    local st = read_runtime_kv(SUBUPDATE_STATE)
    local active = (st.status == "running" or st.status == "starting")
    local out = {
        id = st.id or "",
        status = st.status or "idle",
        rc = tonumber(st.rc) or 0,
        ids = (st.ids or ""):sub(1, 1024),
        started = tonumber(st.started) or 0,
        finished = tonumber(st.finished) or 0,
        nodes_before = tonumber(st.nodes_before),
        nodes_after = tonumber(st.nodes_after),
        detail = ((st.detail or ""):gsub("%c", " ")):sub(1, 200),
        running = false
    }
    if active then
        if subupdate_alive() then
            out.running = true
        else
            out.status = "failed"
            out.detail = "update helper stopped unexpectedly"
        end
    end
    return out
end

local function subupdate_history()
    local last = {}
    local data = read_file(SUBUPDATE_HISTORY, 65536)
    if not data then return last end
    for line in data:gmatch("[^\r\n]+") do
        local ts, _, status, ids, before, after = line:match("^(%d+)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)$")
        if ts and ids then
            for id in ids:gmatch("[^,]+") do
                if id:match("^[A-Za-z0-9_%-]+$") then
                    last[id] = { time = tonumber(ts), status = status,
                        before = tonumber(before), after = tonumber(after) }
                end
            end
        end
    end
    return last
end

local function subupdate_log_lines()
    local out = {}
    for _, line in ipairs(bounded_tail(SUBUPDATE_LOG, 14, 8192)) do
        -- keep credentials out of the browser even if a log line ever contains a URL
        line = line:gsub("https?://[^%s]+", "[url]")
        out[#out + 1] = line
    end
    return out
end

function subs()
    local info = uci_info()
    local counts = {}
    for _, n in pairs(info.nodes) do
        if n.add_mode == "2" and n.group ~= "" then
            local key = n.group:lower()
            counts[key] = (counts[key] or 0) + 1
        end
    end
    local history = subupdate_history()
    local list = {}
    for _, s in ipairs(info.subs) do
        list[#list + 1] = {
            id = s.id, name = s.name, has_url = s.has_url,
            nodes = counts[(s.name or ""):lower()] or 0,
            last = history[s.id]
        }
    end
    local ready = fs.stat(SUBUPDATE) ~= nil and sys.call("test -x " .. shell_quote(SUBUPDATE)) == 0 and
        fs.stat("/usr/share/passwall2/subscribe.lua") ~= nil
    reply({
        ok = true,
        subs = list,
        update = subupdate_state(),
        log = subupdate_log_lines(),
        engine_running = engine_alive(),
        applying = apply_snapshot().applying,
        ready = ready
    })
end

function sub_update()
    if not luci.dispatcher.test_post_security() then
        return
    end

    local target = http.formvalue("subs") or ""
    if #target == 0 or #target > 1024 or not target:match("^[A-Za-z0-9_,%-]+$") then
        reply({ ok = false, error = "invalid subscription list" })
        return
    end
    if engine_alive() then
        reply({ ok = false, error = "a test is running" })
        return
    end
    if apply_snapshot().applying then
        reply({ ok = false, error = "a node activation is in progress" })
        return
    end
    if subupdate_state().running then
        reply({ ok = false, error = "a subscription update is already running" })
        return
    end
    if not fs.stat("/usr/share/passwall2/subscribe.lua") then
        reply({ ok = false, error = "PassWall2 subscribe.lua not found" })
        return
    end
    if not fs.stat(SUBUPDATE) or sys.call("test -x " .. shell_quote(SUBUPDATE)) ~= 0 then
        reply({ ok = false, error = "subscription helper is missing or not executable" })
        return
    end

    local info = uci_info()
    local with_url = {}
    for _, s in ipairs(info.subs) do
        if s.has_url then with_url[s.id] = true end
    end
    if target == "all" then
        if next(with_url) == nil then
            reply({ ok = false, error = "no subscription with a URL was found" })
            return
        end
    else
        local count = 0
        for id in target:gmatch("[^,]+") do
            count = count + 1
            if count > 64 or not with_url[id] then
                reply({ ok = false, error = "unknown subscription or empty URL" })
                return
            end
        end
        if count == 0 then
            reply({ ok = false, error = "invalid subscription list" })
            return
        end
    end

    if not ensure_runtime(true) then
        reply({ ok = false, error = "cannot create or validate secure runtime directory" })
        return
    end

    math.randomseed(os.time() + math.floor(os.clock() * 1000))
    local update_id = string.format("%d_%d", os.time(), math.random(100000, 999999))
    local launch = "( " .. shell_quote(SUBUPDATE) .. " " .. shell_quote(target) .. " " ..
        shell_quote(update_id) .. " ) </dev/null >/dev/null 2>&1 &"
    if sys.call(launch) ~= 0 then
        reply({ ok = false, error = "could not launch subscription helper" })
        return
    end

    -- Wait briefly for the helper to publish a state carrying this request's id.
    local state = nil
    for _ = 1, 6 do
        sys.call("sleep 1")
        state = subupdate_state()
        if state.id == update_id then break end
    end
    if not state or state.id ~= update_id then
        -- A helper that loses the lifecycle-lock race must not overwrite the
        -- active operation's shared state. Detect that race from the current
        -- owner instead of requiring this request ID in subupdate.state.
        local current = subupdate_state()
        if engine_alive() or apply_snapshot().applying or current.running then
            reply({ ok = false, error = "another pwbench operation is running", update = current })
        else
            reply({ ok = false, error = "subscription helper did not acknowledge the request" })
        end
        return
    end
    if state.status == "busy" then
        reply({ ok = false, error = "another pwbench operation is running", update = state })
        return
    end
    if state.status == "failed" then
        reply({ ok = false, error = state.detail ~= "" and state.detail or "update failed", update = state })
        return
    end
    reply({ ok = true, update = state })
end

-- ---------------------------------------------------------------- diagnostics
-- Read-only, redacted report produced by diag.sh (never changes settings).
function diag()
    if fs.stat(DIAG) == nil or sys.call("test -x " .. shell_quote(DIAG)) ~= 0 then
        reply({ ok = false, error = "diagnostic helper is missing or not executable" })
        return
    end
    local pipe = io.popen("timeout 90 " .. shell_quote(DIAG) .. " 2>/dev/null", "r")
    if not pipe then
        reply({ ok = false, error = "could not start the diagnostic helper" })
        return
    end
    local data = pipe:read(2 * 1024 * 1024) or ""
    pipe:close()
    if data == "" then
        reply({ ok = false, error = "the diagnostic helper produced no output" })
        return
    end
    http.header("Cache-Control", "no-store")
    http.header("Content-Disposition", 'attachment; filename="pwbench-diag-' .. os.date("%Y%m%d_%H%M%S") .. '.txt"')
    http.prepare_content("text/plain; charset=utf-8")
    http.write(data)
end

-- ---------------------------------------------------------------- smart settings
-- Suggested values are derived from the router's real state (CPU cores, RAM,
-- load) and the line speed (user-known value, else the last measured estimate),
-- never from fixed numbers alone. Suggestions are advisory: nothing is saved
-- until the user presses Save. dref (score scale) is never suggested because
-- changing it would make new scores incomparable with stored history.
local PROC_ROOT = os.getenv("PWB_PROC") or "/proc"

local function hw_probe()
    local cpuinfo = read_file(PROC_ROOT .. "/cpuinfo", 1024 * 1024) or ""
    local cores = 0
    for _ in cpuinfo:gmatch("\nprocessor%s*:") do cores = cores + 1 end
    if cpuinfo:match("^processor%s*:") then cores = cores + 1 end
    if cores < 1 then cores = 1 end
    local meminfo = read_file(PROC_ROOT .. "/meminfo", 65536) or ""
    local function kb(name) return tonumber(meminfo:match(name .. ":%s*(%d+)")) or 0 end
    local total, avail = kb("MemTotal"), kb("MemAvailable")
    if avail == 0 then avail = kb("MemFree") + kb("Buffers") + kb("Cached") end
    local load1 = tonumber((read_file(PROC_ROOT .. "/loadavg", 256) or ""):match("^(%d+%.?%d*)")) or 0
    return {
        cores = cores,
        mem_total_mb = math.floor(total / 1024),
        mem_avail_mb = math.floor(avail / 1024),
        load1 = load1
    }
end

local function hw_class(hw)
    local cpu_pts = (hw.cores >= 4) and 2 or ((hw.cores >= 2) and 1 or 0)
    local ram_pts = (hw.mem_total_mb >= 900) and 2 or ((hw.mem_total_mb >= 450) and 1 or 0)
    local cls = "mid"
    if cpu_pts == 0 or ram_pts == 0 then cls = "low"
    elseif cpu_pts == 2 and ram_pts == 2 then cls = "high" end
    -- a router that is short of free memory right now must not get aggressive values
    if hw.mem_avail_mb > 0 and hw.mem_avail_mb < 128 then cls = "low" end
    return cls
end

local function line_class(mbps)
    if mbps < 50 then return "slow" end
    if mbps < 150 then return "medium" end
    if mbps < 400 then return "fast" end
    return "gigabit"
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function compute_hints(hw, line_mbps, line_source)
    local hc, lc = hw_class(hw), line_class(line_mbps)
    local function pick(low, mid, high) return (hc == "low") and low or ((hc == "high") and high or mid) end
    local by_line = { slow = 1, medium = 2, fast = 3, gigabit = 4 }
    local li = by_line[lc]

    local streams = ({ 2, 3, 4, 6 })[li]
    local dl_mb = ({ 4, 6, 8, 12 })[li]
    if hc == "low" then streams = math.min(streams, 3); dl_mb = math.min(dl_mb, 6) end
    local up_mb = (lc == "slow") and 1 or 2
    local parallel_nodes = pick(1, 2, 3)
    if lc == "slow" then parallel_nodes = math.min(parallel_nodes, 2) end
    local max_total = pick(4, 8, 12)
    if lc == "slow" then max_total = math.min(max_total, 8) end
    local mid_streams = (hc == "low" or lc == "slow") and 2 or 4
    local mid_mb = (lc == "slow") and 1 or 2
    local mid_top = pick(30, 50, 60)
    local top = pick(10, 25, 30)
    local samples = (hc == "low") and 5 or 6
    local headroom = (lc == "slow") and 30 or 20

    -- keep the suggestion inside the traffic cap enforced by the start route
    while streams * (dl_mb + up_mb) > 120 and dl_mb > 2 do dl_mb = dl_mb - 1 end

    local hw_text = (hc == "low") and "سخت‌افزار ضعیف یا حافظهٔ آزاد کم" or ((hc == "high") and "سخت‌افزار قوی" or "سخت‌افزار متوسط")
    local line_text = ({ slow = "خط کند", medium = "خط متوسط", fast = "خط سریع", gigabit = "خط بسیار سریع" })[lc]
    local list = {
        { key = "parallel_mode", value = "auto", reason = "حالت خودکار بر اساس منابع لحظه‌ای تنظیم می‌شود" },
        { key = "parallel_nodes", value = parallel_nodes, reason = hw_text .. " · " .. hw.cores .. " هسته، " .. hw.mem_total_mb .. " مگابایت RAM" },
        { key = "max_total_streams", value = clamp(max_total, 4, 16), reason = hw_text },
        { key = "streams", value = clamp(streams, 1, 8), reason = line_text .. " (حدود " .. math.floor(line_mbps) .. " Mbps)" },
        { key = "dl_mb", value = dl_mb, reason = line_text .. "؛ حجم کافی برای رسیدن به سرعت پایدار" },
        { key = "up_mb", value = up_mb, reason = line_text },
        { key = "mid_streams", value = mid_streams, reason = hw_text .. " · " .. line_text },
        { key = "mid_mb", value = mid_mb, reason = line_text },
        { key = "mid_top", value = mid_top, reason = hw_text },
        { key = "top", value = top, reason = hw_text },
        { key = "samples", value = samples, reason = hw_text },
        { key = "wan_aware", value = "1", reason = "جلوگیری از اشغال کامل پهنای باند" },
        { key = "wan_headroom_pct", value = headroom, reason = line_text },
    }
    if line_source ~= "target" then
        list[#list + 1] = { key = "wan_target_mbps", value = clamp(math.floor(line_mbps + 0.5), 50, 1000),
            reason = (line_source == "user-temp") and "سقف موقت ۵ دقیقه‌ای شما" or ((line_source == "known") and "سرعت اعلام‌شدهٔ شما" or "برآورد آخرین اجرا") }
    end
    return {
        hw_class = hc, line_class = lc, suggestions = list,
        preset = hw_text .. " · " .. line_text
    }
end


local function wan_url_valid(u)
    if type(u) ~= "string" or u == "" then return true end
    if #u > 512 then return false end
    if not (u:match("^https?://")) then return false end
    if u:find("[%z\1-\31\127%s@]") then return false end
    if not u:match("^[A-Za-z0-9_.:/?=%&%{}@+,~%-]+$") then return false end
    return true
end
local function wan_url_authority(u)
    if type(u) ~= "string" or u == "" then return nil end
    local host = u:match("^https?://([^/:?]+)")
    if not host then return nil end
    local port = u:match("^https?://[^/:?]+:(%d+)")
    if not port then port = u:match("^http://") and "80" or "443" end
    return host:lower() .. ":" .. port
end
local function wan_same_authority(urls)
    local authority
    for _, u in ipairs(urls) do
        if u ~= "" then
            local current = wan_url_authority(u)
            if not current or (authority and authority ~= current) then return false end
            authority = current
        end
    end
    return authority ~= nil
end

function wan_get()
    local w = wan_read_conf()
    local ov = wan_override_status()
    local hist_n = 0
    local hf = io.open(BASE .. "/wan-history.tsv", "r")
    if hf then
        hf:read("*l")
        for _ in hf:lines() do hist_n = hist_n + 1 end
        hf:close()
    end
    reply({ ok = true, wan = w, estimate_mb = wan_estimate_mb(),
        override = ov, history_rows = hist_n,
        labels = {
            cloudflare = "Cloudflare — پیش‌فرض بین‌المللی؛ دانلود+آپلود+پینگ کامل. نیازی به direct ندارد.",
            hetzner = "Hetzner آلمان — فقط دانلود+پینگ؛ اگر Cloudflare اختلال داشت. آپلود ثبت نمی‌شود.",
            ovh = "OVH فرانسه — فقط دانلود+پینگ؛ رزرو دوم دانلود. آپلود ثبت نمی‌شود.",
            cachefly = "Cachefly — فقط دانلود+پینگ؛ رزرو سوم. آپلود ثبت نمی‌شود.",
            librespeed = "LibreSpeed — سرور سازگار خودمیزبان؛ دانلود/آپلود/Ping با Endpointهای backend. سرور داخلی/ایرانی سازگار را هم می‌توانی وارد کنی.",
            custom = "Endpoint سفارشی HTTP(S)؛ هر سه URL سلامت/دانلود/آپلود باید روی یک Host و Port باشند؛ فقط پس از Direct Proof ظرفیت می‌دهد."
        }})
end

function wan_set()
    local provider = tostring(http.formvalue("provider") or "")
    if not WAN_PROVIDERS[provider] then
        reply({ ok = false, error = "provider must be cloudflare|hetzner|ovh|cachefly|librespeed|custom" })
        return
    end
    local function iv(name, mn, mx, df)
        local v = tonumber(http.formvalue(name) or "")
        if not v then return df end
        v = math.floor(v)
        if v < mn or v > mx then
            reply({ ok = false, error = name .. " out of range" })
            return nil
        end
        return v
    end
    local duration_s = iv("duration_s", 5, 15, 10); if not duration_s then return end
    local retries = 0 -- agreement: contaminated baseline is labelled, never retried automatically
    local ping_count = iv("ping_count", 1, 10, 5); if not ping_count then return end
    local streams = iv("streams", 1, 4, 4); if not streams then return end
    local max_mb = iv("max_mb_per_stream", 10, 200, 99); if not max_mb then return end
    local max_total = iv("max_total_s", 20, 35, 30); if not max_total then return end
    local cdown = tostring(http.formvalue("custom_down_url") or "")
    local cup = tostring(http.formvalue("custom_up_url") or "")
    local cping = tostring(http.formvalue("custom_ping_url") or "")
    local lsdown = tostring(http.formvalue("librespeed_down_url") or "")
    local lsup = tostring(http.formvalue("librespeed_up_url") or "")
    local lsping = tostring(http.formvalue("librespeed_ping_url") or "")
    if provider == "librespeed" then
        if lsdown ~= "" and not wan_url_valid(lsdown) then reply({ ok = false, error = "invalid librespeed_down_url" }); return end
        if lsup ~= "" and not wan_url_valid(lsup) then reply({ ok = false, error = "invalid librespeed_up_url" }); return end
        if lsping ~= "" and not wan_url_valid(lsping) then reply({ ok = false, error = "invalid librespeed_ping_url" }); return end
        if lsdown == "" and lsup == "" then reply({ ok = false, error = "LibreSpeed needs a download or upload endpoint" }); return end
        if lsping == "" then reply({ ok = false, error = "LibreSpeed needs a small ping/health endpoint (e.g. backend/empty.php)" }); return end
        if not wan_same_authority({ lsdown, lsup, lsping }) then reply({ ok = false, error = "all LibreSpeed endpoints must use the same host and port" }); return end
        cdown, cup, cping = "", "", ""
    elseif provider == "custom" then
        if cdown ~= "" and not wan_url_valid(cdown) then reply({ ok = false, error = "invalid custom_down_url" }); return end
        if cup ~= "" and not wan_url_valid(cup) then reply({ ok = false, error = "invalid custom_up_url" }); return end
        if cping ~= "" and not wan_url_valid(cping) then reply({ ok = false, error = "invalid custom_ping_url" }); return end
        if cdown == "" and cup == "" then reply({ ok = false, error = "custom needs at least a download or upload URL" }); return end
        if cping == "" then reply({ ok = false, error = "custom needs a small ping/health URL; do not use a large download endpoint for probing" }); return end
        if not wan_same_authority({ cdown, cup, cping }) then reply({ ok = false, error = "all custom endpoints must use the same host and port" }); return end
    else
        cdown, cup, cping = "", "", ""
        lsdown, lsup, lsping = "", "", ""
    end
    if provider ~= "librespeed" then lsdown, lsup, lsping = "", "", "" end
    local data = "provider=" .. provider .. "\n" ..
        "duration_s=" .. duration_s .. "\nretries=" .. retries .. "\n" ..
        "streams=" .. streams .. "\nmax_mb_per_stream=" .. max_mb .. "\n" ..
        "max_total_s=" .. max_total .. "\n" ..
        "custom_down_url=" .. cdown .. "\ncustom_up_url=" .. cup .. "\ncustom_ping_url=" .. cping .. "\n" ..
        "librespeed_down_url=" .. lsdown .. "\nlibrespeed_up_url=" .. lsup .. "\nlibrespeed_ping_url=" .. lsping .. "\n" ..
        "ping_count=" .. ping_count .. "\n"
    local ok, err = atomic_write_file(WAN_CONF, data, "644")
    if not ok then reply({ ok = false, error = "could not save wan.conf: " .. tostring(err) }); return end
    local w = wan_read_conf()
    reply({ ok = true, wan = w, estimate_mb = wan_estimate_mb(),
        note = "ذخیره شد. تغییر Provider رضایت قبلی اجرای زمان‌بندی‌شده را باطل می‌کند." })
end

function wan_override_set()
    if not ensure_runtime(true) then reply({ ok = false, error = "cannot secure runtime dir" }); return end
    local function cap(name)
        local raw = http.formvalue(name)
        if raw == nil or raw == "" then return 0 end
        local n = tonumber(raw)
        if not n or n < 10 or n > 1000 then return nil end
        return math.floor(n)
    end
    local down = cap("down_mbps")
    local up = cap("up_mbps")
    if down == nil or up == nil then reply({ ok = false, error = "each direction must be 10..1000 Mbps or empty" }); return end
    -- Backward-compatible single-field callers are treated as download-only.
    if down == 0 and up == 0 then
        local legacy = cap("mbps")
        if legacy == nil or legacy == 0 then reply({ ok = false, error = "enter download and/or upload capacity" }); return end
        down = legacy
    end
    local expiry = os.time() + 300
    local data = "down_mbps=" .. down .. "\nup_mbps=" .. up .. "\nexpiry=" .. expiry .. "\n"
    local ok, err = atomic_write_file(WAN_OVERRIDE_FILE, data, "600")
    if not ok then reply({ ok = false, error = "could not save override: " .. tostring(err) }); return end
    reply({ ok = true, down_mbps = down, up_mbps = up, expiry = expiry, remaining = 300 })
end

function wan_override_clear()
    os.remove(WAN_OVERRIDE_FILE)
    reply({ ok = true, cleared = true })
end

function wan_baseline_get()
    local report = read_kv(BASE .. "/wan-baseline-report", 16384, 80)
    local cache = read_kv(BASE .. "/wan-baseline.last", 16384, 80)
    local epoch = tonumber(cache.epoch or "") or 0
    local age = epoch > 0 and math.max(0, os.time() - epoch) or nil
    local current_sum = trim(sys.exec("cat " .. shell_quote(BASE .. "/wan.conf") .. " 2>/dev/null | " .. "( cksum 2>/dev/null || md5sum 2>/dev/null || sha256sum 2>/dev/null ) | awk 'NR==1{if($1~/^[0-9]+$/&&$2~/^[0-9]+$/)print $1\":\"$2;else print $1;exit}'") or "")
    local current_checksum = current_sum:match("^[%x:]+$") and current_sum or ""
    local saved_checksum = tostring(cache.config_checksum or "")
    reply({ ok = true, report = report, cache = {
        valid = (cache.base_state == "measured" and cache.path == "verified" and age ~= nil and age <= 1800 and current_checksum ~= "" and current_checksum == saved_checksum),
        age = age, epoch = epoch, down_mbps = cache.down_mbps or "", up_mbps = cache.up_mbps or "",
        ping_ms = cache.ping_ms or "", provider = cache.provider or "", server = cache.server or "",
        device = cache.device or "", path = cache.path or "unverified", contaminated = cache.contaminated or "0",
        capped = cache.capped or "0", duration_ms = cache.duration_ms or "0"
    }})
end

function wan_baseline_start()
    if not luci.dispatcher.test_post_security() then return end
    local current = read_kv(BASE .. "/wan-baseline-report", 16384, 80)
    if current.state == "running" and (os.time() - (tonumber(current.updated or "0") or 0)) < 120 then
        reply({ ok = false, error = "Baseline is already running" }); return
    end
    local st = read_kv(STATE, 4096, 40)
    if st.status == "running" then reply({ ok = false, error = "Benchmark is running; stop or wait before Baseline" }); return end
    if sys.call("test -x " .. shell_quote(BASE .. "/wan-baseline.sh")) ~= 0 then
        reply({ ok = false, error = "WAN Baseline runner is missing" }); return
    end
    local cmd = "( " .. shell_quote(BASE .. "/wan-baseline.sh") .. " >/dev/null 2>&1 ) </dev/null >/dev/null 2>&1 &"
    if sys.call(cmd) ~= 0 then reply({ ok = false, error = "Could not start WAN Baseline" }); return end
    reply({ ok = true, started = true })
end

function wan_history()
    local limit = tonumber(http.formvalue("limit") or "30") or 30
    limit = math.floor(limit)
    if limit < 1 then limit = 1 end
    if limit > 200 then limit = 200 end
    local rows = {}
    local data = read_file(BASE .. "/wan-history.tsv", 1024 * 1024)
    if data then
        local first = true
        for line in data:gmatch("[^\r\n]+") do
            if first then first = false
            else
                local f = {}
                local pos = 1
                while true do
                    local i = line:find("\t", pos, true)
                    if not i then f[#f + 1] = line:sub(pos); break end
                    f[#f + 1] = line:sub(pos, i - 1); pos = i + 1
                end
                rows[#rows + 1] = { epoch = f[1] or "", run = f[2] or "", down = f[3] or "",
                    up = f[4] or "", ping = f[5] or "", provider = f[6] or "", server = f[7] or "",
                    state = f[8] or "", path = f[9] or "", contaminated = f[10] or "",
                    capped = f[11] or "", device = f[12] or "", exit_ip = f[13] or "" }
            end
        end
    end
    local out = {}
    for i = math.max(1, #rows - limit + 1), #rows do out[#out + 1] = rows[i] end
    reply({ ok = true, rows = out, total = #rows })
end

function settings_hint()
    local cfg = read_config()
    if cfg.settings_recovery_error then
        reply({ ok = false, error = "settings recovery failed: " .. tostring(cfg.settings_recovery_error) })
        return
    end
    local hw = hw_probe()

    local run_meta = {}
    local runs = cached_runs()
    if runs[1] and valid_run_id(runs[1].run) then
        run_meta = read_kv(RESULTS .. "/" .. runs[1].run .. ".meta", 65536, 512)
    end

    -- Line speed for suggestions: verified baseline first (contaminated is still a lower
    -- bound), then the run-scoped temporary user override, then the target hint. Legacy
    -- permanent wan_known_mbps is never trusted. Estimates and peaks are never fed back.
    local line_mbps, source = 0, "target"
    local base_down = tonumber(run_meta.wan_base_down_mbps) or 0
    local base_up = tonumber(run_meta.wan_base_up_mbps) or 0
    local base = base_down
    if base_up > 0 and (base == 0 or base_up < base) then base = base_up end
    if run_meta.wan_base_state == "measured" and run_meta.wan_path == "verified" and base > 0 and base < 1000000 then
        line_mbps, source = base, "baseline"
    else
        local ov = wan_override_status()
        if ov.active then
            line_mbps, source = ov.mbps, "user-temp"
        end
    end
    if line_mbps <= 0 then line_mbps = cfg.wan_target_mbps or 225; source = "target" end

    local hints = compute_hints(hw, line_mbps, source)

    -- values the most recent stored run actually used (what is "effective", as opposed to
    -- what is currently selected in the form or saved in the config)
    local effective = nil
    if runs[1] then
        local m = run_meta
        local function n(key) local v = tonumber(m[key]); return v end
        effective = {
            run = runs[1].run,
            mode = m.mode,
            mid_top = n("mid_top"), mid_streams = n("mid_streams"), mid_mb = n("mid_mb"),
            top = n("full_top") or n("top"), samples = n("samples"),
            streams = n("streams"), parallel_mode = m.parallel_mode, parallel_nodes = n("parallel_nodes"),
            max_total_streams = n("max_total_streams"), wan_aware = m.wan_aware,
            wan_target_mbps = n("wan_target_mbps"), wan_headroom_pct = n("wan_headroom_pct"),
            wan_known_mbps = 0, wan_direction = m.wan_direction,
            wan_down_limit_mbps = n("wan_down_limit_mbps"), wan_up_limit_mbps = n("wan_up_limit_mbps"),
            bufferbloat = m.bufferbloat, dref = n("dref")
        }
    end

    reply({
        ok = true,
        hw = hw,
        hw_class = hints.hw_class,
        line = { mbps = math.floor(line_mbps * 10 + 0.5) / 10, source = source, class = hints.line_class },
        preset = hints.preset,
        suggestions = hints.suggestions,
        effective = effective
    })
end

-- ---------------------------------------------------------------- history search
local function date_to_number(value)
    local y, m, d = tostring(value or ""):match("^(%d%d%d%d)%-?(%d%d)%-?(%d%d)$")
    if not y then return nil end
    return tonumber(y .. m .. d)
end

function history_search()
    local q = trim(http.formvalue("q") or ""):lower()
    if #q > 64 then q = q:sub(1, 64) end
    local from_n = date_to_number(http.formvalue("from"))
    local to_n = date_to_number(http.formvalue("to"))
    local mode = http.formvalue("mode") or ""
    if mode ~= "" and mode ~= "quick" and mode ~= "normal" and mode ~= "full" and mode ~= "custom" then mode = "" end
    local router = http.formvalue("router") or ""
    if router ~= "" and router ~= "home" and router ~= "shop" then router = "" end

    local list = {}
    local run_ids = {}
    for _, r in ipairs(cached_runs()) do
        local day = tonumber((r.run or ""):sub(1, 8))
        local keep = day ~= nil
        if keep and from_n and day < from_n then keep = false end
        if keep and to_n and day > to_n then keep = false end
        if keep and mode ~= "" and r.mode ~= mode then keep = false end
        if keep and router ~= "" and r.router ~= router then keep = false end
        if keep then run_ids[#run_ids + 1] = r.run end
    end

    local matches, matched_runs, truncated = {}, {}, false
    if q ~= "" then
        local scanned = 0
        for _, run in ipairs(run_ids) do
            scanned = scanned + 1
            if scanned > 100 then truncated = true; break end
            local seen_in_run = false
            local by_node = {}
            for _, stage in ipairs({ "quick", "mid", "full" }) do
                for _, row in ipairs(parse_tsv(RESULTS .. "/" .. run .. "." .. stage .. ".tsv")) do
                    local id = (row.node or ""):lower()
                    local name = (row.remarks or ""):lower()
                    if id ~= "" and (id:find(q, 1, true) or name:find(q, 1, true)) then
                        by_node[row.node] = node_obj(row)   -- later stages overwrite earlier ones
                    end
                end
            end
            for _, n in pairs(by_node) do
                if #matches >= 300 then truncated = true; break end
                seen_in_run = true
                matches[#matches + 1] = {
                    run = run, stage = n.stage, node = n.node, remarks = n.remarks,
                    status = n.status, score = n.score, down = n.down, up = n.up,
                    lat_avg = n.lat_avg, cc = n.cc, speed_valid = node_speed_valid(n)
                }
            end
            if seen_in_run then matched_runs[#matched_runs + 1] = run end
            if #matches >= 300 then break end
        end
        table.sort(matches, function(a, b)
            if a.run ~= b.run then return a.run > b.run end
            return (a.remarks or a.node) < (b.remarks or b.node)
        end)
    end

    reply({ ok = true, runs = run_ids, matches = matches, matched_runs = matched_runs, truncated = truncated, query = q })
end

-- per-node trend over the last N runs (keyed by node name, so it survives
-- subscription updates that change node ids). Values: -1 = no data in that run.
local function r1(x)
    return math.floor((tonumber(x) or 0) * 10 + 0.5) / 10
end

function trend()
    local want = math.floor(tonumber(http.formvalue("n") or "") or 12)
    if want < 2 then want = 2 end
    if want > 30 then want = 30 end

    local picked = {}
    for _, r in ipairs(cached_runs(true)) do
        picked[#picked + 1] = r.run
        if #picked >= want then break end
    end

    local asc = {}
    for i = #picked, 1, -1 do asc[#asc + 1] = picked[i] end
    local nrun = #asc

    local function blank()
        local t = {}
        for i = 1, nrun do t[i] = -1 end
        return t
    end

    local entries, by_key, ids = {}, {}, {}
    for ri, run in ipairs(asc) do
        local data = load_run(run)
        for _, n in ipairs(data.nodes) do
            local name = trim(n.remarks or "")
            local key
            if name ~= "" and name ~= n.node then
                key = name .. "|" .. (n.proto or "")
            else
                key = n.node
            end

            local e = by_key[key]
            if not e then
                e = {
                    key = key,
                    name = (name ~= "" and name or n.node),
                    node = n.node,
                    s = blank(), d = blank(), u = blank(), l = blank(), ok = blank()
                }
                by_key[key] = e
                entries[#entries + 1] = e
            end

            e.node = n.node
            ids[n.node] = key
            e.ok[ri] = (n.status == "OK") and 1 or 0
            if n.lat_avg and n.lat_avg > 0 then e.l[ri] = r1(n.lat_avg) end
            if n.stage == "full" and n.status == "OK" and n.down > 0 and node_speed_valid(n) then
                e.s[ri] = r1(n.score)
                e.d[ri] = r1(n.down)
                e.u[ri] = r1(n.up)
            end
        end
    end

    reply({ ok = true, runs = asc, nodes = entries, ids = ids })
end
