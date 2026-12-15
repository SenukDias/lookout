-- switch.lua + wired device daily usage accounting
local T = ...
local SW = require "lookout.switch"
local sys = require "lookout.sys"

local BOARD_A7 = [[{
  "model": { "id": "tplink,archer-a7-v5", "name": "TP-Link Archer A7 v5" },
  "switch": {
    "switch0": {
      "enable": true,
      "reset": true,
      "ports": [
        { "num": 0, "device": "eth0", "need_tag": false, "want_untag": false },
        { "num": 1, "role": "wan" },
        { "num": 2, "role": "lan", "index": 1 },
        { "num": 3, "role": "lan", "index": 2 },
        { "num": 4, "role": "lan", "index": 3 },
        { "num": 5, "role": "lan", "index": 4 }
      ]
    }
  }
}]]

local MIB_P2_T1 = [[
Port 2 MIB counters
RxBroad     : 10
RxGoodByte  : 1000000
TxByte      : 2000000
]]

local MIB_P2_T2 = [[
Port 2 MIB counters
RxBroad     : 12
RxGoodByte  : 1500000
TxByte      : 4000000
]]

T.test("switch: pure parsers (arl, mib, delta, board, specs)", function()
  local arl = SW.parse_arl("Port 2: MAC AA:BB:CC:DD:EE:01\nPort 3: MAC 01:00:5e:00:00:01\nPort 4: MAC 00:00:00:00:00:00\nMAC 02:11:22:33:44:55 port 5\n")
  T.same(arl, { ["aa:bb:cc:dd:ee:01"] = 2, ["02:11:22:33:44:55"] = 5 })

  T.same(SW.parse_mib(MIB_P2_T1), { rx = 1000000, tx = 2000000 })
  T.same(SW.parse_mib("RxOctets: 123\nTxOctets: 456\n"), { rx = 123, tx = 456 })
  T.same(SW.parse_mib("MIB counters\nRxGoodByte : 142801579826 (132.9 GiB)\nTxByte : 12169709114 (11.3 GiB)\n"),
         { rx = 142801579826, tx = 12169709114 })
  T.eq(SW.parse_mib("no counters here"), nil)

  -- normal delta, safe 32-bit wrap, and reset/spike guard (ar8xxx u64 resets must NOT inject ~4 GB)
  T.eq(SW.delta(4000, 1000, 2, false), 3000)
  T.eq(SW.delta(500, 4294967000, 2, false), 796, "32-bit unsigned MIB wrap")
  T.eq(SW.delta(0, 1000000000, 10, false), 0, "mid-range counter reset at 10 s returns 0, not 3.3 GB")
  T.eq(SW.delta(500, 4294967000, 2, true), 0, "u64 counter drop is a reset, never a 32-bit wrap")
  T.eq(SW.delta(100, 5000000000, 2, true), 0, "64-bit reset returns 0")
  T.eq(SW.delta(3000000000, 0, 1, false), 0, "> 10 Gbps spike rejected")

  local meta = SW.parse_board_ports(BOARD_A7, "switch0", nil)
  T.eq(meta.cpu, 0); T.eq(meta.wan, 1)
  T.eq(meta.names[2], "lan1"); T.eq(meta.names[5], "lan4")

  local sw, p = SW.parse_port_spec("switch0:1")
  T.eq(sw, "switch0"); T.eq(p, 1)
  sw, p = SW.parse_port_spec("port1")
  T.eq(sw, nil); T.eq(p, 1)
  sw, p = SW.parse_port_spec("1")
  T.eq(sw, nil); T.eq(p, 1)

  local dp = SW.parse_device_ports("AA:BB:CC:DD:EE:01=lan2, 02:11:22:33:44:55=port5")
  T.same(dp, { ["aa:bb:cc:dd:ee:01"] = "lan2", ["02:11:22:33:44:55"] = "port5" })
  local pn, nm = SW.resolve_port("lan2", meta)
  T.eq(pn, 3); T.eq(nm, "lan2")
end)

T.test("switch: step_lan attributes single-MAC ports, skips multi-MAC AP ports, and uses MIB for ports missing from ubus", function()
  local orig_sh, orig_readf, orig_ubus = sys.sh, sys.readf, sys.ubus
  local mib_p2 = MIB_P2_T1
  local calls = 0
  sys.readf = function(path)
    if path == "/etc/board.json" then return BOARD_A7 end
    return orig_readf(path)
  end
  sys.sh = function(cmd)
    if cmd:find("swconfig list", 1, true) then return "Found: switch0 - QCA8337\n" end
    if cmd:find("swconfig dev switch0 help", 1, true) then return "switch0: mdio(QCA8337), ports: 7 (cpu @ 0), vlans: 128\n" end
    if cmd:find("get arl_table", 1, true) then
      -- port 2: single wired PC; port 3: AP + Wi-Fi client behind it (2 MACs -> must NOT attribute!)
      return "Port 2: MAC aa:bb:cc:dd:ee:01\nPort 3: MAC aa:bb:cc:dd:ee:02\nPort 3: MAC aa:bb:cc:dd:ee:03\n"
    end
    if cmd:find("port 2 get mib", 1, true) then return mib_p2 end
    if cmd:find("port 1 get mib", 1, true) then error("unnecessary WAN MIB read") end
    return ""
  end
  sys.ubus = function(obj, method)
    if obj == "switch" and method == "stats" then
      calls = calls + 1
      return { port1 = { rx_bytes = 999000, tx_bytes = 111000 } }
    end
    return orig_ubus(obj, method)
  end

  local ok, err = pcall(function()
    local s = SW.new({ wan_port = "1" })
    local tick = { t = 0 }
    s:scan_arl()
    local w = s:sample_wan(tick)
    T.eq(w.rx, 999000); T.eq(w.tx, 111000); T.eq(w.wrap32, true)
    local stations = { ["aa:bb:cc:dd:ee:03"] = { node = "ap1" } }
    local prates = {}
    local ports = s:step_lan(2, { ["aa:bb:cc:dd:ee:01"] = "eth0.1", ["aa:bb:cc:dd:ee:02"] = "eth0.1" }, stations, prates, nil, tick)
    T.eq(ports["aa:bb:cc:dd:ee:01"], "lan1", "single-MAC ARL overrides shared eth0.1")
    T.eq(prates["lan1"], nil, "first sample primes counters")
    T.eq(prates["lan2"], nil, "multi-MAC port (AP + client) never attributed")

    T.eq(calls, 1, "WAN and LAN share one stats request")
    -- second tick (dt=2, < 3.5s throttle): still returns cached empty rate without extra fork
    prates = {}
    ports = s:step_lan(2, { ["aa:bb:cc:dd:ee:01"] = "eth0.1", ["aa:bb:cc:dd:ee:02"] = "eth0.1" }, stations, prates)
    T.eq(prates["lan1"], nil, "throttled intermediate tick skips extra swconfig fork")

    T.eq(calls, 1, "throttled LAN tick without a WAN sample does no work")
    -- third tick (accumulated span = 4 s): 2 MB tx (down), 0.5 MB rx (up) over 4 s -> 4 Mbps down, 1 Mbps up
    mib_p2 = MIB_P2_T2
    prates = {}
    ports = s:step_lan(2, { ["aa:bb:cc:dd:ee:01"] = "eth0.1", ["aa:bb:cc:dd:ee:02"] = "eth0.1" }, stations, prates)
    T.ok(prates["lan1"] ~= nil, "single-MAC port gets rate")
    T.eq(prates["lan1"].down, 4000000)
    T.eq(prates["lan1"].up, 1000000)
    T.eq(prates["lan2"], nil, "multi-MAC port still excluded")

    -- skip_macs excludes a paired AP MAC even if it is currently the sole ARL entry on its port
    prates = {}
    ports = s:step_lan(4, { ["aa:bb:cc:dd:ee:01"] = "eth0.1" }, stations, prates, { ["aa:bb:cc:dd:ee:01"] = true })
    T.eq(prates["lan1"], nil, "paired AP MAC excluded from single-MAC port attribution")
  end)
  sys.sh, sys.readf, sys.ubus = orig_sh, orig_readf, orig_ubus
  if not ok then error(err, 0) end
end)

T.test("switch: one fresh snapshot per tick, fallback backoff and safe source changes", function()
  local orig_sh, orig_ubus = sys.sh, sys.ubus
  local calls, forks, stats = 0, 0
  sys.ubus = function(obj, method)
    T.eq(obj, "switch"); T.eq(method, "stats")
    calls = calls + 1
    return stats
  end
  sys.sh = function(cmd)
    if cmd:find("get mib", 1, true) then forks = forks + 1; return MIB_P2_T1 end
    error(cmd)
  end
  local ok, err = pcall(function()
    local s = SW.new({ wan_port = "switch0:1" })
    s.probed, s.sw, s.meta = true, "switch0", SW.parse_board_ports(BOARD_A7, "switch0")
    s.arl = { ["aa:bb:cc:dd:ee:01"] = 2, ["aa:bb:cc:dd:ee:02"] = 3 }
    local function sample(t)
      local tick = { t = t }
      local w, rates = s:sample_wan(tick), {}
      s:step_lan(15, {}, {}, rates, nil, tick)
      return w, rates, tick
    end
    stats = { port1 = { rx_bytes = "100", tx_bytes = "200" }, port2 = { rx_bytes = 5, tx_bytes = 10 },
              port3 = { rx_bytes = 30, tx_bytes = 40 } }
    local w = sample(0)
    T.eq(w.rx, 100); T.eq(w.tx, 200); T.eq(calls, 1); T.eq(forks, 0)
    stats.port1.rx_bytes, stats.port2.tx_bytes = 115, 1510
    local w2, rates = sample(15)
    T.eq(w2.rx, 115); T.eq(rates.lan1.down, 800); T.eq(calls, 2); T.eq(forks, 0)

    stats = { port1 = { rx_bytes = -1, tx_bytes = 200 }, port2 = { tx_bytes = 999 } }
    local fallback, changed, tick = sample(30)
    T.eq(fallback.rx, 1000000); T.ok(fallback.src ~= w.src, "WAN must rebaseline")
    T.eq(changed.lan1, nil, "no cross-source spike"); T.eq(calls, 3); T.eq(forks, 3)
    s:sample_wan(tick)
    T.eq(forks, 3, "MIB read cached within the tick")
    stats = { port1 = { rx_bytes = 300, tx_bytes = 400 } }
    T.eq(sample(45).rx, 300, "retry a working service on the next tick")
    T.eq(calls, 4); T.eq(forks, 5)
    s.cfg.wan_port = "switch1:1"
    T.eq(s:sample_wan().rx, 1000000, "never use switch0's ubus for switch1")
    T.eq(calls, 4)
    s.mib_poll_off = true
    s.cfg.wan_port = "switch0:2"
    T.eq(s:sample_wan(), nil); T.eq(calls, 5); T.eq(forks, 6, "disabled MIB is never read")
  end)
  sys.sh, sys.ubus = orig_sh, orig_ubus
  if not ok then error(err, 0) end
end)

T.test("switch: retry ubus on the next tick when MIB is also unavailable", function()
  local orig_sh, orig_ubus = sys.sh, sys.ubus
  local calls, forks = 0, 0
  sys.sh = function() forks = forks + 1; return "" end
  sys.ubus = function()
    calls = calls + 1
    if calls > 1 then return { port1 = { rx_bytes = 0, tx_bytes = 50 } } end
  end
  local ok, err = pcall(function()
    local s = SW.new({ wan_port = "switch0:1" })
    s.probed, s.sw = true, "switch0"
    local tick = { t = 0 }
    T.eq(s:sample_wan(tick), nil); T.eq(s:sample_wan(tick), nil)
    T.eq(calls, 1); T.eq(forks, 1)
    T.eq(s:sample_wan().tx, 50); T.eq(calls, 2); T.eq(forks, 1)
    s.multiple = true
    T.eq(s:sample_wan(), nil); T.eq(calls, 2, "flat stats ambiguous on multiple switches")
  end)
  sys.sh, sys.ubus = orig_sh, orig_ubus
  if not ok then error(err, 0) end
end)

T.test("switch: empty and malformed first replies retry immediately, independent reads stay fresh", function()
  local orig_sh, orig_ubus = sys.sh, sys.ubus
  local ok, err = pcall(function()
    for _, first in ipairs({ {}, { port1 = { rx_bytes = -1, tx_bytes = 3 } }, { port1 = {} } }) do
      local s = SW.new({ wan_port = "1" })
      s.probed, s.sw = true, "switch0"
      local calls, forks = 0, 0
      sys.sh = function() forks = forks + 1; return MIB_P2_T1 end
      sys.ubus = function()
        calls = calls + 1
        if calls == 1 then return first end
        return { port1 = { rx_bytes = calls, tx_bytes = 10 } }
      end
      local tick = { t = 0 }
      T.eq(s:sample_wan(tick).tx, 2000000)
      T.eq(s:sample_wan(tick).tx, 2000000)
      T.eq(s:sample_wan({ t = 15 }).rx, 2)
      T.eq(s:sample_wan().rx, 3, "an independent call cannot reuse the previous snapshot")
      T.eq(calls, 3); T.eq(forks, 1)
    end
  end)
  sys.sh, sys.ubus = orig_sh, orig_ubus
  if not ok then error(err, 0) end
end)

T.test("switch: one unreadable port cannot cancel or extend a switch-wide retry delay", function()
  local orig_sh, orig_ubus = sys.sh, sys.ubus
  local ok, err = pcall(function()
    for _, bad in ipairs({ 1, 2 }) do
      local s, calls = SW.new({ wan_port = "switch0:1" }), 0
      s.probed, s.sw = true, "switch0"
      s.arl = { ["aa:bb:cc:dd:ee:01"] = 2 }
      sys.sh = function(cmd)
        if cmd:find("port " .. bad .. " get mib", 1, true) then return "" end
        return MIB_P2_T1
      end
      sys.ubus = function() calls = calls + 1 end
      local function sample(t)
        local tick = { t = t }
        s:sample_wan(tick)
        s:step_lan(15, {}, {}, {}, nil, tick)
      end
      sample(0); sample(15); sample(299)
      T.eq(calls, 1, "port " .. bad .. " failed")
      sample(300)
      T.eq(calls, 2, "retry five minutes after the first probe")
    end
  end)
  sys.sh, sys.ubus = orig_sh, orig_ubus
  if not ok then error(err, 0) end
end)

T.test("switch: back off only for an absent service with working MIB counters", function()
  local orig_sh, orig_ubus = sys.sh, sys.ubus
  local calls, list = 0, "Found: switch0"
  sys.sh = function(cmd)
    if cmd:find("swconfig list", 1, true) then return list end
    if cmd:find("port 1 get mib", 1, true) then return MIB_P2_T1 end
    return ""
  end
  sys.ubus = function() calls = calls + 1 end
  local ok, err = pcall(function()
    local s = SW.new({ wan_port = "1" })
    for _, t in ipairs({0, 30, 299}) do
      T.eq(s:sample_wan({ t = t }).tx, 2000000)
    end
    T.eq(calls, 1)
    T.eq(s:sample_wan({ t = 300 }).tx, 2000000); T.eq(calls, 2)
    list = "Found: switch0\nFound: switch1"
    s = SW.new({ wan_port = "switch1:1" })
    T.eq(s:sample_wan().tx, 2000000); T.eq(calls, 2)
    list = ""
    s = SW.new({ wan_port = "1" })
    T.eq(s:sample_wan(), nil)
    sys.ubus = function() return { port1 = { rx_bytes = 1, tx_bytes = 2 } } end
    T.eq(s:sample_wan().tx, 2, "ubus-only service can recover immediately")
  end)
  sys.sh, sys.ubus = orig_sh, orig_ubus
  if not ok then error(err, 0) end
end)

T.test("devices: wired devices with port rates accumulate daily bytes, minute history, and sparklines", function()
  local tmp = T.tmpdir()
  package.loaded["lookout.analytics.devices"] = nil
  local Days = require "lookout.analytics.days"
  local H = require "lookout.analytics.history"
  local I = require "lookout.analytics.insights"
  local BX = require "lookout.analytics.blackbox"
  local DV = require "lookout.analytics.devices"
  local old_day = Days.DAY
  local ok, err = pcall(function()
    local MAC = "aa:bb:cc:dd:ee:01"
    local PRIV = "aa:bb:cc:dd:ee:99"
    local L = {
      cfg = { run_dir = tmp, data_dir = tmp, base = tmp, quirks = {} },
      P = { seen = {}, dev = {}, events = {}, today = { rx = 0, tx = 0 } },
      live = { present = {}, devspark = {}, retry = {}, lastip = {}, sigwarn = {}, heavy = {} },
      prev = {},
      names = {}, ip2name = {}, mac2ip = { [MAC] = "192.168.1.50", [PRIV] = "192.168.1.51" },
      blocked = {}, privacy = { [PRIV] = true },
    }
    Days.DAY = { d = "2026-04-20", dev = {} }
    H.minute = { dev = {}, cpu = 0, mem = 0, n = 0, clients = 0 }
    I.q = { bsince = {}, usince = {} }
    BX.init(L)
    require("lookout.analytics.events").init(L)
    DV.init(L)
    local ports = { [MAC] = "lan1", [PRIV] = "lan2" }
    local prates = { lan1 = { down = 8000000, up = 2000000 }, lan2 = { down = 8000000, up = 2000000 } }
    DV.step(1800000000, 2, {}, ports, prates, false)
    T.eq(#L.P.events, 1)
    T.eq(L.P.events[1][2], MAC)
    T.eq(L.P.events[1][3], "join")
    -- 8 Mbps down + 2 Mbps up over 2 s = (10e6 * 2 / 8) = 2,500,000 bytes
    T.eq(Days.DAY.dev[MAC].b, 2500000, "wired daily bytes accumulated")
    T.eq(H.minute.dev[MAC].d, 2000000, "wired minute down bytes")
    T.eq(H.minute.dev[MAC].u, 500000, "wired minute up bytes")
    T.eq(L.live.devspark[MAC][1], 8, "wired sparkline populated")
    T.eq(Days.DAY.dev[PRIV], nil, "private wired device excluded from daily bytes")
    T.eq(L.P.seen[MAC], nil, "wired device does not pollute Wi-Fi offline list")
    DV.step(1800000002, 2, {}, {}, {}, false)
    DV.step(1800000004, 2, {}, ports, prates, false)
    T.eq(#L.P.events, 2, "reconnecting on the same port logs a new join")
    -- wired P.dev entry is pruned after 24 h of inactivity
    L.mac2ip = {}
    DV.step(1800000004 + 86401, 2, {}, {}, {}, false)
    T.eq(L.P.dev[MAC], nil, "stale wired P.dev entry pruned after 24 h")
  end)
  Days.DAY = old_day
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

T.test("storage: router/normalize check free space on effective USB data_dir (ST.state.path), not router flash (cfg.base)", function()
  local ST = require "lookout.store"
  local RT = require "lookout.analytics.router"
  local H = require "lookout.analytics.history"
  local orig_state = ST.state
  local ok, err = pcall(function()
    local usb = "/mnt/sda1/lookout"
    local sampled = {}
    local L = {
      tickn = 1,
      cfg = { base = "/usr/lib/lookout", data_dir = usb, run_dir = "/tmp/lookout", quirks = {}, wifi = {} },
      probes = {
        system = {
          storage = function(_, paths)
            local out = {}
            for _, p in ipairs(paths) do
              sampled[p] = true
              out[p] = p == usb and { total = 16000000000, free = 14000000000, used = 2000000000, pct = 12, fstype = "ext4" }
                                  or { total = 16000000, free = 2000000, used = 14000000, pct = 88, fstype = "overlay" }
            end
            return out
          end,
        },
      },
      rsys = { storage = {}, cpuh = {}, memh = {} },
      prev = {},
    }
    H.minute = { dev = {}, cpu = 0, mem = 0, n = 0, clients = 0 }
    ST.state = { mode = "disk", path = usb, reason = "ok", target = usb, want = "disk" }
    RT.init(L)
    RT.step({}, 100, 50, 100, 50, 100)
    T.ok(sampled[usb], "sampled USB data path instead of cfg.base")
    T.eq(sampled["/usr/lib/lookout"], nil, "did not sample router flash cfg.base")
    T.eq(L.rsys.storage[usb].free, 14000000000)
    -- health check uses USB free bytes (14 GB -> ok, NOT low_space!)
    local items = require("lookout.health").items({ data_free = L.rsys.storage[usb].free, t = 1800000000 })
    local low = false
    for _, it in ipairs(items or {}) do if it.id == "low_space" then low = true end end
    T.eq(low, false, "14 GB free on USB produces no low_space warning")
  end)
  ST.state = orig_state
  if not ok then error(err, 0) end
end)
