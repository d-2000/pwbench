-- Exercise the exact settings transaction helpers embedded in the LuCI controller.
-- This is a host-side fault-injection test; it does not require OpenWrt services.
local controller_path = assert(arg[1], "controller path required")
local source_file = assert(io.open(controller_path, "rb"))
local source = source_file:read("*a")
source_file:close()
local first = assert(source:find('local SETTINGS_TXN = BASE .. "/.settings%-txn"'))
local last = assert(source:find("\nlocal function read_profile", first))
local helper_source = source:sub(first, last - 1) ..
    "\nreturn { commit = commit_settings_pair, recover = recover_settings_transaction }\n"

local root = os.tmpname()
os.remove(root)
local function quote(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end
local function trim(v) return (tostring(v or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function command_status(cmd)
    local a, b, c = os.execute(cmd)
    if a == true then return 0 end
    if type(a) == "number" then return a end
    return tonumber(c) or 1
end
assert(command_status("mkdir -m 700 " .. quote(root)) == 0)
assert(command_status("mkdir -m 700 " .. quote(root .. "/profiles")) == 0)
local BASE = root
local CONFIG = root .. "/config"
local PROFILES = root .. "/profiles"
local sys = { call = command_status }
local function path_present(path)
    return command_status("test -e " .. quote(path) .. " -o -L " .. quote(path)) == 0
end
local function secure_directory(path, strict)
    return command_status("test -d " .. quote(path) .. " && test ! -L " .. quote(path)) == 0
end
local function read_file(path, limit)
    if command_status("test -f " .. quote(path) .. " && test ! -L " .. quote(path)) ~= 0 then return nil end
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    if limit and #data > limit then return nil end
    return data
end
local function read_kv(path, limit)
    local data = read_file(path, limit)
    local out = {}
    if not data then return out end
    for line in data:gmatch("[^\r\n]+") do
        local k, v = line:match("^([%w_]+)=(.*)$")
        if k then out[k] = v end
    end
    return out
end
local fs = {}
local real_os = {}
for k, v in pairs(os) do real_os[k] = v end
local fail_config_rename = false
real_os.rename = function(src, dst)
    if fail_config_rename and dst == CONFIG then
        fail_config_rename = false
        return nil, "injected config rename failure"
    end
    return os.rename(src, dst)
end
local io_proxy = {}
for k, v in pairs(io) do io_proxy[k] = v end
local injected_io_failure = nil
local injected_io_path = nil
io_proxy.open = function(path, mode)
    local path_matches = not injected_io_path or tostring(path):find(injected_io_path, 1, true)
    if injected_io_failure and path_matches and tostring(path):find(".pwbench%-tmp") then
        local kind = injected_io_failure
        injected_io_failure = nil
        injected_io_path = nil
        if kind == "open" then return nil, "injected open failure" end
        return {
            write = function() if kind == "write" then return nil, "injected write failure" end return true end,
            flush = function() if kind == "flush" then return nil, "injected flush failure" end return true end,
            close = function() if kind == "close" then return nil, "injected close failure" end return true end
        }
    end
    return io.open(path, mode)
end
local env = {
    BASE = BASE, CONFIG = CONFIG, PROFILES = PROFILES, fs = fs, sys = sys,
    os = real_os, io = io_proxy, math = math, tostring = tostring, tonumber = tonumber,
    type = type, pairs = pairs, ipairs = ipairs, next = next,
    shell_quote = quote, trim = trim, path_present = path_present,
    secure_directory = secure_directory, read_file = read_file, read_kv = read_kv
}
setmetatable(env, { __index = _G })
local chunk, compile_error
if setfenv and loadstring then
    chunk, compile_error = loadstring(helper_source, "settings-transaction-test")
    if chunk then setfenv(chunk, env) end
else
    chunk, compile_error = load(helper_source, "settings-transaction-test", "t", env)
end
assert(chunk, compile_error)
local helpers = chunk()
local function put(path, data)
    local f = assert(io.open(path, "wb")); assert(f:write(data)); assert(f:flush()); assert(f:close())
end
local function get(path)
    local f = assert(io.open(path, "rb")); local d = f:read("*a"); f:close(); return d
end

put(CONFIG, "old_config=1\n")
put(PROFILES .. "/shop.conf", "old_profile=1\n")
assert(helpers.commit("new_config=1\n", "new_profile=1\n", "shop", "old_config=1\n"))
assert(get(CONFIG) == "new_config=1\n", "successful commit did not replace config")
assert(get(PROFILES .. "/shop.conf") == "new_profile=1\n", "successful commit did not replace profile")

-- Fail the second rename after the profile has been replaced; both originals
-- must be restored and the transaction journal must be removed.
fail_config_rename = true
local ok = helpers.commit("bad_config=1\n", "bad_profile=1\n", "shop", "new_config=1\n")
assert(not ok, "injected config rename failure was accepted")
assert(get(CONFIG) == "new_config=1\n", "config was not rolled back")
assert(get(PROFILES .. "/shop.conf") == "new_profile=1\n", "profile was not rolled back")
assert(not path_present(root .. "/.settings-txn"), "rollback left transaction directory behind")

-- Fail the actual config temporary-file write after the profile rename. The
-- transaction must roll the already-replaced profile back as well.
injected_io_path = "/config.pwbench-tmp"
injected_io_failure = "write"
local config_write_ok = helpers.commit("failed_config_write=1\n", "failed_profile_write=1\n", "shop", "new_config=1\n")
assert(not config_write_ok, "config write failure after profile replacement was accepted")
assert(get(CONFIG) == "new_config=1\n", "config write failure changed config")
assert(get(PROFILES .. "/shop.conf") == "new_profile=1\n", "config write failure did not roll profile back")
assert(not path_present(root .. "/.settings-txn"), "config write failure left transaction directory")

-- Write/flush/close/open failures must abort before either live file changes.
for _, failure in ipairs({ "open", "write", "flush", "close" }) do
    injected_io_failure = failure
    local saved = helpers.commit("failed_config=1\n", "failed_profile=1\n", "shop", "new_config=1\n")
    assert(not saved, failure .. " failure was accepted")
    assert(get(CONFIG) == "new_config=1\n", failure .. " failure changed config")
    assert(get(PROFILES .. "/shop.conf") == "new_profile=1\n", failure .. " failure changed profile")
    assert(not path_present(root .. "/.settings-txn"), failure .. " failure left transaction directory")
end

-- A stale POST that read the config before another save must not overwrite it.
local stale_snapshot = get(CONFIG)
put(CONFIG, "concurrent_save=1\n")
local stale_saved = helpers.commit("stale_config=1\n", "stale_profile=1\n", "shop", stale_snapshot)
assert(not stale_saved, "stale concurrent settings save was accepted")
assert(get(CONFIG) == "concurrent_save=1\n", "stale save overwrote newer config")
assert(get(PROFILES .. "/shop.conf") == "new_profile=1\n", "stale save changed profile")
put(CONFIG, "new_config=1\n")

-- A concurrent reader must not delete an active transaction directory.
assert(command_status("mkdir -m 700 " .. quote(root .. "/.settings-txn")) == 0)
put(root .. "/.settings-txn/active", tostring(os.time()) .. "\n")
local concurrent_ok = helpers.recover()
assert(not concurrent_ok, "concurrent recovery removed an active transaction")
assert(path_present(root .. "/.settings-txn/active"), "active transaction marker was removed")
put(root .. "/.settings-txn/active", tostring(os.time() - 301) .. "\n")
local abandoned_ok = helpers.recover()
assert(abandoned_ok, "stale pre-journal staging directory was not cleaned")
assert(not path_present(root .. "/.settings-txn"), "stale staging directory was retained")

-- Simulate power loss after profile replacement but before config replacement.
assert(command_status("mkdir -m 700 " .. quote(root .. "/.settings-txn")) == 0)
put(root .. "/.settings-txn/active", tostring(os.time() - 301) .. "\n")
put(root .. "/.settings-txn/config.old", "new_config=1\n")
put(root .. "/.settings-txn/profile.old", "new_profile=1\n")
put(root .. "/.settings-txn/journal", "profile=shop\nconfig_exists=1\nprofile_exists=1\n")
put(PROFILES .. "/shop.conf", "half_committed_profile=1\n")
local recovered, recovery_error = helpers.recover()
assert(recovered, recovery_error)
assert(get(CONFIG) == "new_config=1\n", "crash recovery changed config incorrectly")
assert(get(PROFILES .. "/shop.conf") == "new_profile=1\n", "crash recovery did not restore profile")
assert(not path_present(root .. "/.settings-txn"), "crash recovery left journal behind")

-- A present but malformed journal must fail closed and preserve its backups.
assert(command_status("mkdir -m 700 " .. quote(root .. "/.settings-txn")) == 0)
put(root .. "/.settings-txn/active", tostring(os.time() - 301) .. "\n")
put(root .. "/.settings-txn/config.old", "preserve_me=1\n")
put(root .. "/.settings-txn/journal", "corrupt journal content\n")
local corrupt_ok = helpers.recover()
assert(not corrupt_ok, "corrupt recovery journal was silently discarded")
assert(path_present(root .. "/.settings-txn/config.old"), "corrupt journal recovery deleted backup data")

os.execute("rm -rf " .. quote(root))
print("settings transaction: commit, rollback, and crash recovery passed")
