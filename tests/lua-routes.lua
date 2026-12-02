-- Executes the real controller routes against stubbed LuCI modules.
-- usage: lua5.1 lua-routes.lua <controller.lua> <base-dir> <run-dir> <proc-fixture-root>
local ctrl, base, run, procroot = arg[1], arg[2], arg[3], arg[4]
local real_getenv = os.getenv
local CUR_PROC = procroot .. "/mid"
os.getenv = function(k) if k == "PWB_PROC" then return CUR_PROC end return real_getenv(k) end

local function sh(cmd) local p = io.popen(cmd); local o = p:read("*a"); p:close(); return o end
local LAST, PARAMS = nil, {}
local fs = {}
function fs.stat(path)
    local o = sh("stat -c '%F|%s|%Y|%u|%a' '" .. path .. "' 2>/dev/null")
    local t, sz, mt, uid, mode = o:match("^([^|]*)|(%d+)|(%d+)|(%d+)|(%d+)")
    if not t then return nil end
    local typ = t:find("directory") and "dir" or (t:find("regular") and "reg" or "other")
    return { type = typ, size = tonumber(sz), mtime = tonumber(mt), uid = tonumber(uid), mode = mode }
end
function fs.dir(path)
    local names = {}
    for l in sh("ls -1 '" .. path .. "' 2>/dev/null"):gmatch("[^\n]+") do names[#names + 1] = l end
    local i = 0
    return function() i = i + 1; return names[i] end
end
local sys = {
    call = function(cmd) local rc = os.execute(cmd); return (rc == 0 or rc == true) and 0 or 1 end,
    exec = function(cmd) return sh(cmd) end,
}
local ENVV = {}
local http = {
    getenv = function(k) return ENVV[k] end,
    formvalue = function(k) return PARAMS[k] end,
    header = function() end, prepare_content = function() end, write = function() end, status = function() end,
}
local jsonc = { stringify = function(t) LAST = t; return "{}" end, parse = function() return {} end }
package.preload["luci.http"] = function() return http end
package.preload["luci.sys"] = function() return sys end
package.preload["luci.jsonc"] = function() return jsonc end
package.preload["nixio.fs"] = function() return fs end
package.preload["luci.model.uci"] = function() return { cursor = function() return { foreach = function() end } end } end
luci = { dispatcher = { test_post_security = function() return true end } }
_G._ = function(s) return s end

local src = io.open(ctrl):read("*a")
src = src:gsub('local BASE = "/etc/pwbench"', function() return 'local BASE = "' .. base .. '"' end, 1)
src = src:gsub('local RUN = "/tmp/pwbench"', function() return 'local RUN = "' .. run .. '"' end, 1)
-- Expose the private KV reader only inside this test harness for boundary regression tests.
src = src:gsub('local function read_runtime_kv',
    'function pwbench_test_read_kv(path, limit, max_lines) return read_kv(path, limit, max_lines) end\n\nlocal function read_runtime_kv', 1)

local function load_controller()
    package.loaded["luci.controller.pwbench"] = nil
    local chunk = assert(loadstring(src, "controller"))
    chunk()
    return package.loaded["luci.controller.pwbench"]
end

local n = 0
local function check(cond, msg)
    if not cond then io.stderr:write("FAIL: " .. msg .. "\n"); os.exit(1) end
    n = n + 1
end
local function call(M, name, params)
    PARAMS = params or {}; LAST = nil
    M[name]()
    return LAST
end
local function suggestion(r, key)
    for _, s in ipairs(r.suggestions) do if s.key == key then return s.value end end
    return nil
end
local function write(path, data) local f = assert(io.open(path, "w")); f:write(data); f:close() end

-- ------------------------------------------------ fixtures
sh("mkdir -p '" .. base .. "/results' && chmod 755 '" .. base .. "' && chmod 700 '" .. base .. "/results'")
sh("mkdir -p '" .. run .. "' && chmod 700 '" .. run .. "'")
local HEADER = "node\tremarks\tproto\tengine\tstage\tstatus\tscore\tok\tprobes\tloss\tlat_min\tlat_avg\tlat_max\tjitter\tcold\tdown\tup\tip\tcc\ts_g\ts_yt\ts_cg\ts_tg\ts_ig\tseries\tbloat_avg\tbloat_delta\tstreams_requested\tstreams_peak\twan_paused_ms\tstarted_epoch\tfinished_epoch\telapsed_ms\tvalidity_flags"
local function row(node, remarks, stage, status, score)
    return table.concat({ node, remarks, "vless", "xray", stage, status, tostring(score), "6", "6", "0", "40", "55", "70", "3", "90",
        "28.5", "10", "1.2.3.4", "DE", "100", "100", "100", "100", "100", "50,55", "-1", "-1", "4", "4", "0", "1", "2", "5000", "" }, "\t")
end
local function make_run(id, meta, rows)
    write(base .. "/results/" .. id .. ".meta", meta)
    write(base .. "/results/" .. id .. ".quick.tsv", HEADER .. "\n" .. table.concat(rows, "\n") .. "\n")
end
make_run("20261101_030000", "run=20261101_030000\nmode=normal\nrouter=home\ntested=2\nok=2\n",
    { row("abc123", "Frankfurt-1", "quick", "OK", 70), row("def456", "Helsinki-2", "quick", "OK", 60) })
make_run("20261102_030000", "run=20261102_030000\nmode=full\nrouter=shop\ntested=1\nok=1\nwan_estimate_mbps=40\nwan_peak_mbps=210\nwan_base_state=measured\nwan_path=verified\nwan_base_down_mbps=180\nwan_base_up_mbps=0\n",
    { row("abc123", "Frankfurt-1", "quick", "OK", 75) })
write(base .. "/config", "mode=normal\nwan_known_mbps=0\nwan_target_mbps=225\n")
write(base .. "/wan.conf", "provider=librespeed\nduration_s=10\nstreams=2\nmax_mb_per_stream=10\nretries=2\nmax_total_s=30\nlibrespeed_down_url=https://ls.example/backend/garbage.php?ckSize={MB}&test=1\nlibrespeed_up_url=https://ls.example/backend/empty.php\nlibrespeed_ping_url=https://ls.example/backend/empty.php\n")
M = load_controller()
local wan_cfg = call(M, "wan_get")
check(wan_cfg and wan_cfg.ok and wan_cfg.wan.provider == "librespeed", "wan_get exposes LibreSpeed provider selection")
check(wan_cfg.wan.retries == 0 and wan_cfg.wan.max_total_s == 30, "WAN config forces no automatic retry and caps the total baseline at 30 seconds by default")
check(wan_cfg.estimate_mb == 40 and wan_cfg.labels.librespeed:find("LibreSpeed"), "LibreSpeed UI description and two-direction traffic estimate are returned")
local valid_ls = {
    provider = "librespeed", duration_s = "10", streams = "2", max_mb_per_stream = "10", max_total_s = "30", ping_count = "5",
    librespeed_down_url = "https://ls.example/backend/garbage.php?ckSize={MB}&test=1",
    librespeed_up_url = "https://ls.example/backend/empty.php", librespeed_ping_url = "https://ls.example/backend/empty.php"
}
local saved_ls = call(M, "wan_set", valid_ls)
check(saved_ls and saved_ls.ok and saved_ls.wan.provider == "librespeed", "wan_set persists a valid LibreSpeed provider")
local before_bad = assert(io.open(base .. "/wan.conf", "r")):read("*a")
valid_ls.librespeed_up_url = "https://different.example/backend/empty.php"
local rejected_ls = call(M, "wan_set", valid_ls)
local after_bad = assert(io.open(base .. "/wan.conf", "r")):read("*a")
check(rejected_ls and not rejected_ls.ok and before_bad == after_bad, "wan_set rejects mixed-host LibreSpeed endpoints without changing saved config")

local function proc(name, cores, mem_total_kb, mem_avail_kb, load)
    sh("mkdir -p '" .. procroot .. "/" .. name .. "'")
    local ci = {}
    for i = 0, cores - 1 do ci[#ci + 1] = "processor\t: " .. i .. "\nmodel name\t: test\n" end
    write(procroot .. "/" .. name .. "/cpuinfo", table.concat(ci, "\n"))
    write(procroot .. "/" .. name .. "/meminfo", "MemTotal:       " .. mem_total_kb .. " kB\nMemFree:        1000 kB\nMemAvailable:   " .. mem_avail_kb .. " kB\n")
    write(procroot .. "/" .. name .. "/loadavg", load .. " 0.10 0.05 1/100 123\n")
end
proc("low", 1, 131072, 90000, "0.50")
proc("mid", 2, 524288, 300000, "0.20")
proc("high", 4, 1048576, 700000, "0.10")
proc("lowavail", 4, 1048576, 60000, "0.10")

-- ------------------------------------------------ settings_hint
local M = load_controller()

-- read_kv keeps 256 lines by default; only callers explicitly requesting the
-- result-metadata budget may read up to 512 lines. Oversized input fails closed.
local kv_path = base .. "/kv-boundary.meta"
local function kv_fixture(count)
    local lines = {}
    for i = 1, count do lines[i] = "k" .. i .. "=v" .. i end
    write(kv_path, table.concat(lines, "\n") .. "\n")
end
kv_fixture(256)
local kv = M.pwbench_test_read_kv(kv_path, 65536)
check(kv.k256 == "v256" and kv.k257 == nil, "default KV reader accepts exactly 256 lines")
kv_fixture(257)
kv = M.pwbench_test_read_kv(kv_path, 65536)
check(next(kv) == nil, "default KV reader rejects 257 lines")
kv = M.pwbench_test_read_kv(kv_path, 65536, 512)
check(kv.k257 == "v257", "metadata KV reader accepts 257 lines")
kv_fixture(305)
kv = M.pwbench_test_read_kv(kv_path, 65536, 512)
check(kv.k305 == "v305", "metadata KV reader accepts 305 lines")
kv_fixture(512)
kv = M.pwbench_test_read_kv(kv_path, 65536, 512)
check(kv.k512 == "v512", "metadata KV reader accepts exactly 512 lines")
kv_fixture(513)
kv = M.pwbench_test_read_kv(kv_path, 65536, 512)
check(next(kv) == nil, "metadata KV reader rejects 513 lines")
os.remove(kv_path)

CUR_PROC = procroot .. "/mid"
local r = call(M, "settings_hint")
check(r and r.ok, "settings_hint replies ok")
check(r.hw.cores == 2 and r.hw.mem_total_mb == 512, "hardware probe reads cores and RAM")
check(r.line.source == "baseline" and r.line.mbps == 180, "line speed comes from the verified baseline, not from the old estimate (40) or peak (210)")
check(r.line.class == "fast" and r.hw_class == "mid", "mid hardware on a fast line is classified")
check(suggestion(r, "streams") == 4 and suggestion(r, "dl_mb") == 8, "mid/fast suggestions")
check(suggestion(r, "wan_target_mbps") == 180, "WAN target suggestion follows the measured line speed")
check(r.effective and r.effective.run == "20261102_030000", "effective values come from the latest stored run")

CUR_PROC = procroot .. "/high"; M = load_controller()
write(base .. "/config", "mode=normal\nwan_known_mbps=900\n")
r = call(M, "settings_hint")
check(r.line.source == "baseline" and r.line.mbps == 180, "a verified baseline of the last run outranks the user-known speed")
-- the same run without a baseline (old run, unverified or not measured): estimates and peaks are ignored
write(base .. "/results/20261102_030000.meta", "run=20261102_030000\nmode=full\nrouter=shop\ntested=1\nok=1\nwan_estimate_mbps=40\nwan_peak_mbps=210\nwan_base_state=measured\nwan_path=unverified\nwan_base_down_mbps=180\nwan_base_up_mbps=0\n")
M = load_controller()
r = call(M, "settings_hint")
check(r.line.source == "target" and r.line.mbps == 225, "an unverified baseline and legacy wan_known_mbps are both ignored; target hint is used")
check(r.hw_class == "high" and suggestion(r, "parallel_nodes") == 3, "strong hardware allows three parallel nodes")
check(suggestion(r, "streams") == 4 and suggestion(r, "dl_mb") == 8, "legacy permanent speed is ignored; target hint keeps moderate stream suggestions")
check(suggestion(r, "streams") * (suggestion(r, "dl_mb") + suggestion(r, "up_mb")) <= 120, "suggestion respects the 120 MB traffic cap")

CUR_PROC = procroot .. "/low"; M = load_controller()
write(base .. "/config", "mode=normal\nwan_known_mbps=30\nwan_target_mbps=225\n")
write(base .. "/results/20261102_030000.meta", "run=20261102_030000\nmode=full\nrouter=home\ntested=1\nok=1\nwan_base_state=measured\nwan_path=verified\nwan_base_down_mbps=30\nwan_base_up_mbps=30\n")
M = load_controller()
r = call(M, "settings_hint")
check(r.hw_class == "low" and r.line.class == "slow", "weak router on a verified slow baseline")
check(suggestion(r, "parallel_nodes") == 1 and suggestion(r, "max_total_streams") == 4, "weak router gets conservative concurrency")
check(suggestion(r, "streams") == 2 and suggestion(r, "dl_mb") == 4 and suggestion(r, "up_mb") == 1, "slow line gets small transfers")
check(suggestion(r, "dref") == nil, "score scale (dref) is never suggested")

CUR_PROC = procroot .. "/lowavail"; M = load_controller()
r = call(M, "settings_hint")
check(r.hw_class == "low", "very low free RAM forces the conservative class even on strong hardware")

-- Exercise the actual run-list parser with a 305-line metadata file.
local long_meta = { "run=20261103_030000", "mode=full", "router=home", "total=100",
    "tested=100", "ok=78", "dead=19", "unstable=3", "full=25" }
for i = #long_meta + 1, 305 do long_meta[i] = "transfer_diag_" .. (i - 8) .. "=sample" end
-- the baseline keys sit past line 256, so they are only found if the 512-line metadata cap works
long_meta[302], long_meta[303] = "wan_base_state=measured", "wan_path=verified"
long_meta[304], long_meta[305] = "wan_base_down_mbps=330", "wan_base_up_mbps=0"
make_run("20261103_030000", table.concat(long_meta, "\n") .. "\n",
    { row("abc123", "Frankfurt-1", "full", "OK", 88) })
local run_list = call(M, "runs")
local long_run
for _, item in ipairs(run_list.runs) do if item.run == "20261103_030000" then long_run = item end end
check(long_run and long_run.total == 100 and long_run.tested == 100 and long_run.ok == 78,
    "run-list metadata statistics survive 305-line diagnostics")
check(long_run and long_run.mode == "full" and long_run.router == "home",
    "run-list mode and router survive 305-line diagnostics")
r = call(M, "results", { run = "20261103_030000" })
check(r and r.ok and r.meta and r.meta.total == "100" and r.meta.tested == "100",
    "result-detail metadata survives 305-line diagnostics")
write(base .. "/config", "mode=normal\nwan_known_mbps=0\nwan_target_mbps=225\n")
M = load_controller(); CUR_PROC = procroot .. "/mid"
r = call(M, "settings_hint")
check(r.line.source == "baseline" and r.line.mbps == 330,
    "settings hint reads the verified baseline from 305-line metadata")

os.remove(base .. "/results/20261103_030000.meta")
os.remove(base .. "/results/20261103_030000.quick.tsv")

write(base .. "/config", "mode=normal\n")
os.execute("rm -f '" .. base .. "/results/20261102_030000.'*")
CUR_PROC = procroot .. "/mid"; M = load_controller()
r = call(M, "settings_hint")
check(r.line.source == "target" and suggestion(r, "wan_target_mbps") == nil, "without any measurement the configured target is used and not re-suggested")

-- restore second run for the history tests
make_run("20261102_030000", "run=20261102_030000\nmode=full\nrouter=shop\ntested=1\nok=1\n", { row("abc123", "Frankfurt-1", "quick", "OK", 75) })

-- ------------------------------------------------ history_search
M = load_controller()
r = call(M, "history_search", { q = "frank" })
check(r.ok and #r.matches == 2, "name search finds the node in every run")
check(#r.matched_runs == 2, "matched runs listed")
r = call(M, "history_search", { q = "ABC123" })
check(#r.matches == 2, "id search is case-insensitive")
r = call(M, "history_search", { q = "helsinki" })
check(#r.matches == 1 and r.matches[1].run == "20261101_030000", "node present in one run only")
r = call(M, "history_search", { q = "zzz-nothing" })
check(#r.matches == 0, "no match returns an empty list")
r = call(M, "history_search", { q = "" })
check(#r.matches == 0 and #r.runs == 2, "empty query returns just the filtered run list")
r = call(M, "history_search", { q = "frank", from = "2026-11-02" })
check(#r.matches == 1 and r.matches[1].run == "20261102_030000", "date filter (from) limits the search")
r = call(M, "history_search", { q = "frank", to = "20261101" })
check(#r.matches == 1 and r.matches[1].run == "20261101_030000", "date filter (to) limits the search")
r = call(M, "history_search", { mode = "full" })
check(#r.runs == 1 and r.runs[1] == "20261102_030000", "test-type filter")
r = call(M, "history_search", { router = "home" })
check(#r.runs == 1 and r.runs[1] == "20261101_030000", "router filter")
r = call(M, "history_search", { mode = "bogus" })
check(#r.runs == 2, "unknown test type is ignored")
r = call(M, "history_search", { q = "[(%" })
check(r.ok and #r.matches == 0, "pattern characters in the query are treated literally")

-- WAN Baseline report/cache endpoint validates age and the exact wan.conf checksum.
write(base .. "/wan.conf", "provider=cloudflare\nduration_s=10\nstreams=4\nmax_mb_per_stream=99\nmax_total_s=30\nping_count=5\n")
local cks = assert(io.popen("cksum '" .. base .. "/wan.conf'")):read("*l")
local crc, bytes = cks:match("^(%d+) (%d+)")
local epoch = os.time()
write(base .. "/wan-baseline-report", "state=complete\nupdated=" .. epoch .. "\nfinished=" .. epoch .. "\nprovider=cloudflare\npath=verified\n")
write(base .. "/wan-baseline.last", "epoch=" .. epoch .. "\nconfig_checksum=" .. crc .. ":" .. bytes .. "\nbase_state=measured\npath=verified\ndown_mbps=300\nup_mbps=100\nping_ms=20\nprovider=cloudflare\nserver=speed.cloudflare.com\ndevice=wan\n")
M = load_controller(); r = call(M, "wan_baseline_get")
check(r.ok and r.cache.valid and r.cache.down_mbps == "300", "WAN Baseline endpoint exposes a fresh checksum-matched cache")
write(base .. "/wan.conf", "provider=hetzner\nduration_s=10\nstreams=4\nmax_mb_per_stream=99\nmax_total_s=30\nping_count=5\n")
M = load_controller(); r = call(M, "wan_baseline_get")
check(r.ok and not r.cache.valid, "WAN Baseline endpoint invalidates cache when Provider settings change")

-- 2.5.3-r2+: Gemini column (35-column TSV), data-usage meta and the transfer timeout setting.
write(base .. "/results/20261104_030000.meta", "run=20261104_030000\nmode=full\nrouter=home\ntested=1\nok=1\nsites=g,gm\ndata_down_bytes=100000000\ndata_up_bytes=23456789\ndata_total_bytes=123456789\nwan_rx_bytes=130000000\nwan_tx_bytes=30000000\ntransfer_timeout_sec=25\n")
write(base .. "/results/20261104_030000.quick.tsv", HEADER .. "\ts_gm\n" .. row("gm1", "Gemini-1", "quick", "OK", 70) .. "\t222\n")
M = load_controller()
r = call(M, "results", { run = "20261104_030000" })
check(r and r.ok and r.nodes and r.nodes[1] and r.nodes[1].sites and r.nodes[1].sites.gm == 222, "35-column result exposes the Gemini site value")
check(r.meta.sites == "g,gm" and r.meta.data_total_bytes == "123456789" and r.meta.wan_rx_bytes == "130000000" and r.meta.transfer_timeout_sec == "25", "result meta keeps sites, data usage and transfer timeout")
write(base .. "/results/20261105_030000.meta", "run=20261105_030000\nmode=full\nrouter=home\ntested=1\nok=1\n")
write(base .. "/results/20261105_030000.quick.tsv", HEADER .. "\n" .. row("old1", "Old-1", "quick", "OK", 70) .. "\n")
M = load_controller()
r = call(M, "results", { run = "20261105_030000" })
check(r and r.ok and r.nodes[1].sites.gm == -1 and r.meta.data_total_bytes == "0", "34-column legacy result still loads: Gemini not tested, data usage defaults to 0")
-- Settings save round trip for the new transfer timeout and the Gemini site key.
sh("mkdir -p '" .. base .. "/profiles' && chmod 700 '" .. base .. "/profiles'")
write(base .. "/config", "mode=normal\n")
M = load_controller()
ENVV.REQUEST_METHOD = "POST"
r = call(M, "config", { transfer_timeout_sec = "45", sites = "g,gm" })
ENVV.REQUEST_METHOD = nil
local saved = io.open(base .. "/config"):read("*a")
check(r and r.ok, "config POST with transfer timeout and Gemini succeeds")
check(saved:find("transfer_timeout_sec=45", 1, true) and saved:find("sites=g,gm", 1, true), "saved config keeps transfer_timeout_sec and the Gemini site")
ENVV.REQUEST_METHOD = "POST"
r = call(M, "config", { transfer_timeout_sec = "5", sites = "g,gm" })
ENVV.REQUEST_METHOD = nil
saved = io.open(base .. "/config"):read("*a")
check(saved:find("transfer_timeout_sec=45", 1, true), "an out-of-range transfer timeout is ignored")

print(string.format("lua routes: %d checks passed", n))
