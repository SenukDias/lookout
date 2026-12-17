#!/usr/bin/env lua
-- Microbenchmarks for Lookout's Lua hot paths (run under Lua 5.1).
-- Modes:
--   lua dev/bench-optimisation.lua cpu <repo>
--   lua dev/bench-optimisation.lua replay <repo> <fixture> <active|idle>
--   lua dev/bench-optimisation.lua viewer <repo>
--   lua dev/bench-optimisation.lua json <repo>  (OpenWrt, encode only)

local mode = arg[1]
local repo = arg[2] or "."
package.path = repo .. "/router/lib/?.lua;" .. repo .. "/router/?.lua;" .. package.path

local function median_p95(samples)
  table.sort(samples)
  local n = #samples
  local med = (n % 2 == 1) and samples[(n + 1) / 2] or (samples[n / 2] + samples[n / 2 + 1]) / 2
  local p95 = samples[math.max(1, math.ceil(n * 0.95))]
  return med, p95
end

local function full6(s)
  local l, r = s:match("^(.*)::(.*)$")
  local g = {}
  if l then
    local a, b = {}, {}
    for x in l:gmatch("%x+") do a[#a + 1] = x end
    for x in r:gmatch("%x+") do b[#b + 1] = x end
    for _, x in ipairs(a) do g[#g + 1] = x end
    for _ = 1, 8 - #a - #b do g[#g + 1] = "0" end
    for _, x in ipairs(b) do g[#g + 1] = x end
  else
    for x in s:gmatch("%x+") do g[#g + 1] = x end
  end
  if #g ~= 8 then return s:lower() end
  for i = 1, 8 do g[i] = string.format("%04x", tonumber(g[i], 16) or 0) end
  return table.concat(g, ":")
end

if mode == "cpu" then
  -- Minimal sys/dns/sync/coverage/apps stubs so this runs on host Lua 5.1 without nixio/jsonc.
  local tnow = 1700000000
  local fake_lines = {}
  local sys_stub = {
    now = function() return tnow end,
    time = function() return math.floor(tnow) end,
    readf = function(p)
      if p:find("nf_conntrack_max", 1, true) then return "65536\n" end
      if p:find("nf_conntrack_count", 1, true) then return tostring(#fake_lines) .. "\n" end
      return nil
    end,
    open = function(p)
      if p == "/proc/net/nf_conntrack" then
        local i = 0
        return {
          lines = function()
            return function()
              i = i + 1
              return fake_lines[i]
            end
          end,
          close = function() end
        }
      end
      return nil
    end,
    json = { parse = function() return {} end, stringify = function() return "{}" end }
  }
  package.loaded["lookout.sys"] = sys_stub
  package.loaded["lookout.sync.queue"] = { uprow = function() end }
  package.loaded["lookout.analytics.coverage"] = { flows = function() end, good = function() return true end }
  local dns_names = {}
  for i = 1, 100 do
    dns_names[string.format("198.51.100.%d", i)] = (i % 2 == 0)
      and string.format("edge-%d.googlevideo.com", i)
      or string.format("cdn-%d.example.org", i)
  end
  package.loaded["lookout.analytics.dnsstate"] = {
    dns = {
      name = function(ip) return dns_names[ip] end,
      recent = {},
      recentfg = {}
    }
  }

  local FMOD = require "lookout.probes.flows_procfs"
  local US = require "lookout.analytics.using"
  local LANS = require "lookout.lans"

  local ip2mac = {}
  for c = 1, 50 do
    local ip = "192.168.1." .. (10 + c)
    ip2mac[ip] = string.format("aa:bb:cc:dd:ee:%02x", c)
  end
  local cfg = { lan4 = "^192%.168%.", lan_ip = "192.168.1.1", quirks = {} }
  local fp = FMOD.new({ cfg = cfg })
  US.init({ cfg = cfg, probes = { flows = fp }, ip2mac = ip2mac })

  local function build_lines(n)
    local out = {}
    for i = 1, n do
      local c = ((i - 1) % 50) + 1
      local d = ((i - 1) % 100) + 1
      local sport = 10000 + i
      local dport = (i % 5 == 0) and 80 or 443
      local bo = (i * 131) % 500000 + 100
      local bi = (i * 257) % 2000000 + 200
      out[i] = string.format(
        "ipv4     2 tcp      6 431999 ESTABLISHED src=192.168.1.%d dst=198.51.100.%d sport=%d dport=%d packets=10 bytes=%d src=198.51.100.%d dst=192.168.1.%d sport=%d dport=%d packets=12 bytes=%d [ASSURED] mark=0 use=2",
        10 + c, d, sport, dport, bo, d, 10 + c, dport, sport, bi
      )
    end
    return out
  end

  for _, count in ipairs({ 1000, 5000, 20000 }) do
    fake_lines = build_lines(count)
    -- warm-up
    US.scan({})
    local times = {}
    local peak_kb = 0
    for r = 1, 25 do
      tnow = tnow + 10
      collectgarbage("collect")
      local before_kb = collectgarbage("count")
      local t0 = os.clock()
      US.scan({})
      local dt = (os.clock() - t0) * 1000
      local after_kb = collectgarbage("count")
      if after_kb - before_kb > peak_kb then peak_kb = after_kb - before_kb end
      assert(US.ct.count == count, "ct.count mismatch: " .. tostring(US.ct.count))
      times[r] = dt
    end
    local med, p95 = median_p95(times)
    io.write(string.format("conntrack_%d %.3f %.3f %.1f\n", count, med, p95, peak_kb))
  end

  -- DHCP IPv6 name join benchmark (200 IPv4 names x 200 IPv6 names, 40 joins per sample)
  local v6map, ip2name = {}, {}
  for i = 1, 200 do
    local name = "host-" .. i
    ip2name["192.168.1." .. i] = name
    v6map[string.format("fd00::%x", i)] = name
  end
  local join_fn = LANS.v6_by_name or function(vm, i2n, f6)
    local out = {}
    for v6, n in pairs(vm) do
      for ip, n4 in pairs(i2n) do
        if n4 == n then out[f6(v6)] = ip end
      end
    end
    return out
  end
  -- warm-up
  local chk = join_fn(v6map, ip2name, full6)
  assert(chk["fd00:0000:0000:0000:0000:0000:0000:0001"] == "192.168.1.1", "v6 join sanity failed")
  local jtimes = {}
  for r = 1, 25 do
    local t0 = os.clock()
    for _ = 1, 40 do join_fn(v6map, ip2name, full6) end
    jtimes[r] = (os.clock() - t0) * 1000
  end
  local jmed, jp95 = median_p95(jtimes)
  io.write(string.format("dhcp_join %.3f %.3f 0.0\n", jmed, jp95))

elseif mode == "json" then
  local sys = require "lookout.sys"
  local encode = require("lookout.live_state").encode
  local state = assert(sys.loadjson(repo .. "/tests/golden/airtel-real/loop/run/state.json"))
  local function measure(label)
    local times = {}
    for r = 1, 7 do
      local cache, revision = {}, 0
      collectgarbage("collect")
      local start = os.clock()
      for t = 1, 200 do
        state.ts, state.history.totals.rx = 1000 + t, t
        for i, d in ipairs(state.devices) do d.down_bps, d.up_bps = t * 124 + i, t * 343 - i end
        if t % 30 == 0 and #state.history.h1.d > 0 then
          revision = revision + 1
          state.history.h1.d[1] = t
        end
        local full, slim = encode(cache, state, revision, 0)
        assert(full and slim)
      end
      times[r] = (os.clock() - start) * 1000
    end
    local med, p95 = median_p95(times)
    io.write(string.format("live_json_%s_200 %.3f %.3f %d\n", label, med, p95, #sys.json.stringify(state)))
  end
  measure("fresh")
  for key, n in pairs({ h1 = 60, d1 = 144, w1 = 168, m1 = 120 }) do
    for _, field in ipairs({ "d", "u", "c", "w" }) do
      local values = {}
      for i = 1, n do values[i] = field == "c" and i or i % 34 + 0.5 end
      state.history[key][field] = values
    end
  end
  measure("full")
  while #state.devices > 5 do table.remove(state.devices) end
  measure("full_5_devices")

elseif mode == "replay" then
  local fx = assert(arg[3], "missing fixture path")
  local active = (arg[4] == "active")
  local run = assert(os.getenv("LOOKOUT_RUN"), "missing LOOKOUT_RUN")
  local sys = require "lookout.sys"

  -- Wrap sys.sh to count every command invocation
  local total, uci_fw_dhcp, wifi_sta = 0, 0, 0
  local orig_sh = sys.sh
  sys.sh = function(c)
    total = total + 1
    if c:match("^uci %-q show firewall") or c:match("^uci %-q show dhcp") then
      uci_fw_dhcp = uci_fw_dhcp + 1
    end
    if c:match("^iw dev .* station dump") or c:match("^ubus call hostapd%..* get_clients") then
      wifi_sta = wifi_sta + 1
    end
    return orig_sh(c)
  end

  local target_ticks = active and 30 or 6
  local tick = 0
  local orig_setup = sys.setup
  sys.setup = function(o)
    local r = orig_setup(o)
    if active then sys.touch(run .. "/viewer") end
    sys.on_sleep(function()
      if active then sys.touch(run .. "/viewer") end
      tick = tick + 1
      if tick >= target_ticks then
        error("__BENCH_DONE__")
      end
    end)
    return r
  end

  local old_arg = arg
  arg = { [0] = repo .. "/router/lookoutd.lua" }
  local ok, err = pcall(dofile, repo .. "/router/lookoutd.lua")
  arg = old_arg
  if not ok and not tostring(err):find("__BENCH_DONE__", 1, true) then
    io.stderr:write("replay error: " .. tostring(err) .. "\n")
    os.exit(1)
  end
  io.write(string.format("replay %d %d %d\n", total, uci_fw_dhcp, wifi_sta))

elseif mode == "viewer" then
  local sys = require "lookout.sys"
  local tmp = os.getenv("BENCH_TMP") or "/tmp/lookout-bench-viewer"
  os.execute("rm -rf '" .. tmp .. "' && mkdir -p '" .. tmp .. "/base/data' '" .. tmp .. "/run'")
  local base, run = tmp .. "/base", tmp .. "/run"
  local cf = io.open(base .. "/lookout.conf", "wb")
  cf:write("config lookout 'main'\n\toption profile 'airtel-aot5222zy'\n\toption run_dir '" .. run .. "'\n")
  cf:close()
  local kf = io.open(base .. "/data/key", "wb"); kf:write("testkey\n"); kf:close()
  local sf = io.open(run .. "/state.json", "wb"); sf:write('{"schema":2,"ts":1700000000,"devices":[]}'); sf:close()

  local now_s = 1700000000
  local touches = 0
  local viewer_mtime = nil
  local orig_touch, orig_stat, orig_time, orig_now = sys.touch, sys.stat, sys.time, sys.now
  sys.time = function() return now_s end
  sys.now = function() return now_s end
  sys.touch = function(p)
    if p:sub(-7) == "/viewer" then
      touches = touches + 1
      viewer_mtime = now_s
    end
    return orig_touch(p)
  end
  sys.stat = function(p)
    if p:sub(-7) == "/viewer" then
      return viewer_mtime and { mtime = viewer_mtime, size = 0 } or nil
    end
    if p:sub(-11) == "/state.json" then
      return { mtime = now_s, size = 40 }
    end
    return orig_stat(p)
  end

  local EDGE = require "lookout.edge"
  local handler = assert(loadfile(repo .. "/router/api.lua"))("module", { base = base })
  local env = {
    REQUEST_METHOD = "GET",
    SCRIPT_NAME = "/api/x",
    QUERY_STRING = "op=state",
    HTTP_COOKIE = "lookout_key=testkey",
    REMOTE_ADDR = "192.168.1.50",
  }
  local req = EDGE.request(function(k) return env[k] end, function() return "" end)
  for _ = 1, 30 do
    local res = handler(req)
    assert(res and res.status == "200 OK", "unexpected status: " .. tostring(res and res.status))
    now_s = now_s + 2
  end
  sys.touch, sys.stat, sys.time, sys.now = orig_touch, orig_stat, orig_time, orig_now
  io.write(string.format("viewer_writes %d\n", touches))
else
  io.stderr:write("usage: bench-optimisation.lua <cpu|replay|viewer|json> <repo> ...\n")
  os.exit(1)
end
