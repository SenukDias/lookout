-- Network standards and the fallback probes, exercised without a live router.
local T = ...
local sys = require "lookout.sys"
local U = require "lookout.probes.putil"
local mac = "02:00:5e:00:00:01"

-- Give one module its own dependencies, including functions captured at load time.
-- Leave the test runner's package.loaded and sys untouched.
local function load_with(path, modules, ...)
  local chunk = assert(loadfile(T.ROOT .. "/router/" .. path .. ".lua"))
  local function resolve(name) return modules[name] or require(name) end
  setfenv(chunk, setmetatable({ require = resolve }, { __index = _G }))
  return chunk(...)
end
local function probe(name, stub)
  return load_with("lib/lookout/probes/" .. name, { ["lookout.sys"] = stub,
    ["lookout.config"] = setmetatable({}, { __index = function() error("probe depends on config") end }) })
end

T.test("uci: named and anonymous sections, lists, quoting and config exports", function()
  local uci, config = require "lookout.uci", require "lookout.config"
  T.eq(config.parse_uci_show, uci.parse_uci_show)
  T.eq(config.parse_proc_route, uci.parse_proc_route)
  local text = [[
wireless.missing.option='ignored'
wireless.main=wifi-device
wireless.main.band='6g'
wireless.main.channel=2
wireless.@wifi-iface[0]=wifi-iface
wireless.@wifi-iface[0].ssid='Bob'\''s WiFi'
wireless.@wifi-iface[0].network='lan' 'guest'
]]
  T.same(probe("putil", {}).uci(text), {
    { name = "main", type = "wifi-device", o = { band = "6g", channel = "2" } },
    { type = "wifi-iface", o = { ssid = "Bob's WiFi", network = { "lan", "guest" } } },
  })
  T.same(U.uci(nil), {})
  T.same(uci.parse_proc_route("wan 00000000 010200C0 0003 0 0 20 00000000\nbr-lan 00000000 0100000A 0003 0 0 5 00000000"),
         { ifname = "br-lan", gateway = "10.0.0.1", metric = 5 })
end)

T.test("Wi-Fi bands, including the special 6 GHz channel 2", function()
  local env = require "lookout.wifienv"
  for f, band in pairs({ [2400] = "2.4", [2500] = "2.4", [4900] = "5", [5924] = "5",
      [5925] = "6", [5935] = "6", [7200] = "6", [57000] = "60", [60480] = "60" }) do
    T.eq(U.band(f), band); T.eq(U.band(tostring(f)), band)
  end
  T.eq(U.band(7201), nil); T.eq(U.band(2399), nil)
  T.same({ env.freq_ch("5935") }, { 2, "6" })
  T.same({ env.freq_ch(5955) }, { 1, "6" })
end)

T.test("iw bitrate: EHT, HE, VHT, HT streams, legacy and missing rates", function()
  T.same({ U.parse_bitrate("5764.8 MBit/s 320MHz EHT-MCS 13 EHT-NSS 2") }, { 5764800000, "be", 2 })
  T.same({ U.parse_bitrate("600.4 MBit/s HE-MCS 11 HE-NSS 1") }, { 600400000, "ax", 1 })
  T.same({ U.parse_bitrate("866.7 MBit/s VHT-MCS 9 VHT-NSS 2") }, { 866700000, "ac", 2 })
  T.same({ U.parse_bitrate("65.0 MBit/s MCS 7") }, { 65000000, "n", 1 })
  T.same({ U.parse_bitrate("130 MBit/s 40MHz MCS 15") }, { 130000000, "n", 2 })
  T.same({ U.parse_bitrate("6.0 MBit/s 40MHz MCS 32") }, { 6000000, "n", 1 })
  T.same({ U.parse_bitrate("6.0 MBit/s") }, { 6000000 })
  T.same({ U.parse_bitrate(nil) }, {})
end)

T.test("wifi_iw: numeric raw band, string probe bands, TX priority and RX fallback", function()
  local info = "Interface phy2-ap0\n ssid Test\n channel 5 (5975 MHz), width: 320 MHz\n"
  local dump = "Station " .. mac .. " (on phy2-ap0)\n signal: -46 dBm\n rx bitrate: 600.4 MBit/s HE-MCS 11 HE-NSS 1\n" ..
               " tx bitrate: 5764.8 MBit/s EHT-MCS 13 EHT-NSS 2\n"
  local iw = probe("wifi_iw", { sh = function(cmd) return cmd:match(" info$") and info or dump end })
  local p = iw.new({ cfg = { wifi = { "phy2-ap0" } } })
  T.eq(p:radios()[1].band, "6"); T.eq(p:raw()[1].band, 6)
  local h = require("lookout.probes.wifi_hostapd").parse_iw_stations(dump)[mac]
  for _, s in ipairs({ p:stations()[mac], p:station(mac) }) do
    T.eq(s.band, "6"); T.eq(s.standard, "be"); T.eq(s.nss, 2)
    T.eq(s.tx_rate, 5764800000); T.eq(s.rx_rate, 600400000)
    T.eq(s.tx_rate, h.tx_rate); T.eq(s.standard, h.standard)
  end
  dump = "Station " .. mac .. "\n rx bitrate: 130.0 MBit/s MCS 15\n"
  local s = p:stations()[mac]
  T.eq(s.standard, "n"); T.eq(s.nss, 2)
end)

T.test("FDB: reject every group address, preserve locally administered unicast and VLAN", function()
  local fdb = require "lookout.probes.hosts_fdb"
  local lines = {}
  for _, addr in ipairs({ mac, "01:80:c2:00:00:00", "01:80:c2:00:00:0e", "01:00:5e:00:00:01",
                          "33:33:00:00:00:01", "03:aa:bb:cc:dd:ee", "ff:ff:ff:ff:ff:ff" }) do
    lines[#lines + 1] = addr .. " dev lan1 vlan 9 master br-lan"
  end
  local ports, vlans = fdb.parse_bridge_fdb(table.concat(lines, "\n"), "br-lan")
  T.same(ports, { [mac] = "lan1" }); T.same(vlans, { [mac] = 9 })
  T.same(fdb.parse_showmacs("1 01:80:c2:00:00:00 no 0.0\n1 " .. mac .. " no 0.1"), { [mac] = 1 })
end)

T.test("FDB: cache per bridge and instance, retry other sources after an empty read", function()
  local calls, changed = {}, false
  local fdb = probe("hosts_fdb", {
    ubus = function() return { a = { type = "bridge" }, b = { type = "bridge" } } end,
    sh = function(cmd)
      calls[#calls + 1] = cmd
      if cmd == "brctl showmacs b" then return "2 02:00:5e:00:00:02 no 0.1" end
      if changed and cmd == "bridge fdb show br a" then return mac .. " dev lan1 vlan 8 master a" end
      return ""
    end,
    readf = function(path)
      if path:match("/bridge/vlan_filtering$") then return "0\n" end
      if path == "/sys/class/net/a/brforward" and not changed then
        return string.char(2, 0, 94, 0, 0, 1, 1) .. string.rep("\0", 9)
      end
      return nil
    end,
  })
  local p = fdb.new({})
  local ports, meta = p:ports()
  -- Bridge a uses zero-fork sysfs brforward first; bridge b falls back to bridge -> brctl (2 forks total).
  T.eq(ports[mac], "port1"); T.eq(meta.src, "sysfs"); T.eq(#calls, 2)
  calls = {}; p:ports(); T.same(calls, { "brctl showmacs b" })
  calls = {}; fdb.new({}):ports(); T.eq(#calls, 2)
  changed, calls = true, {}
  ports, meta = p:ports()
  T.eq(ports[mac], "lan1"); T.eq(meta.vlan[mac], 8)
  T.same(calls, { "bridge fdb show br a", "brctl showmacs b" })
  calls = {}; p:ports(); T.same(calls, { "bridge fdb show br a", "brctl showmacs b" })
end)

T.test("net_proc: BusyBox and net-tools 2.x, AP address fallback without config", function()
  local modern = "ppp0: flags=4305<UP,POINTOPOINT,RUNNING>\n inet 192.0.2.1  netmask 255.255.255.255  destination 192.0.2.2"
  local busy = "inet addr:192.0.2.1  P-t-P:192.0.2.2  Mask:255.255.255.255\n UP POINTOPOINT"
  local want = { ip4 = "192.0.2.1", peer = "192.0.2.2", mask = "255.255.255.255", up = true }
  local net = probe("net_proc", {
    sh = function(cmd)
      if cmd == "ifconfig ppp0" then return modern end
      if cmd == "ip -4 addr show dev br-lan" then return "inet 10.0.0.3/24" end
      return ""
    end,
    readf = function() return "br-lan 00000000 0100000A 0003 0 0 5 00000000" end,
    time = function() return 10 end,
  })
  T.same(net.parse_ifconfig(busy), want); T.same(net.parse_ifconfig(modern), want)
  T.same(net.parse_ifconfig("inet6 fe80::1 prefixlen 64"), { up = false })
  T.eq(net.peer("ppp0"), want.peer); T.eq(net.addr("ppp0"), want.ip4)
  local p = net.new({ cfg = { lan = "br-lan", uplink = "br-lan", topology = "ap" } })
  local uplink = p:topology().uplink
  T.eq(uplink.ip4, "10.0.0.3"); T.eq(uplink.gateway, "10.0.0.1")
end)

T.test("procfs WED: either radio can enable it, absent parameters stay unknown", function()
  local params = {}
  local p = probe("flows_procfs", {
    uci_show = function() return "" end,
    readf = function(path) return params[path] end,
  }).new({ cfg = {} })
  T.eq(p:offload().wed, nil)
  params["/sys/module/mt7915e/parameters/wed_enable"] = "N\n"
  T.eq(p:offload().wed, false)
  params["/sys/module/mt7996e/parameters/wed_enable"] = "1\n"
  T.eq(p:offload().wed, true)
end)

T.test("geo: promote hot pages and addresses, evict cold entries after two generations", function()
  local reads, finds = 0, 0
  local g = { pages = {}, npages = 0, cache = {}, nc = 0, cc = { "US" }, org = { "Example" } }
  g.f = {
    seek = function(self, _, off) self.off = off; return off end,
    read = function(self, n) reads = reads + 1; return string.rep(string.char(65 + self.off / n), n) end,
  }
  local geo = load_with("lib/lookout/analytics/geo", { ["lookout.analytics.insights"] = { q = { geo = g } } })
  geo.init({ cfg = {} })
  geo.PAGES, geo.CACHE = 2, 2
  geo.gfind = function() finds = finds + 1; return 1 end
  local function lookup(i)
    T.eq(geo.read_at(g, i * geo.PAGE, 1), string.char(65 + i))
    T.same({ geo.where("192.0.2." .. i) }, { "US", "Example" })
    T.ok(g.npages <= 2 and g.nc <= 2)
  end
  lookup(0); lookup(1); lookup(2)
  T.ok(g.pages_old[0] and g.cache_old["192.0.2.0"])
  lookup(0)
  T.ok(g.pages[0] and g.cache["192.0.2.0"])
  lookup(3); lookup(0)
  T.eq(reads, 4); T.eq(finds, 8)
  lookup(1)
  T.eq(reads, 5); T.eq(finds, 10)
end)

-- Use the real signed-in route, with the collector's files and neighbour table in memory.
local function state_api()
  local state, queries = nil, 0
  local rt = { cfg = { run_dir = "/run", data_dir = "/data" } }
  function rt:probe(domain)
    T.eq(domain, "hosts")
    return { neighbours = function(_, opts)
      queries = queries + 1
      T.same(opts, { family = 6 })
      return { { ip = "2001:db8::2", mac = "02:00:5e:00:00:02" },
               { ip = "2001:0DB8:0:0:0:0:0:1", mac = mac:upper() } }
    end }
  end
  local stub = setmetatable({
    stat = function() return { mtime = sys.time() } end,
    readf = function(path)
      if path == "/data/key" then return "test-key" end
      if path == "/run/state.json" then return state end
      if path == "/proc/net/arp" then return "IP address\n192.0.2.8 0x1 0x2 " .. mac .. " * br-lan\n" end
    end,
  }, { __index = sys })
  local serve = load_with("api", {
    ["lookout.sys"] = stub, ["lookout.runtime"] = { open = function() return rt end },
    ["lookout.store"] = { attach = function() end },
    ["lookout.settings"] = { load = function() return { secs = {} } end, setup_state = require("lookout.settings").setup_state },
  }, "module", { base = "/base", spool = true })
  return function(ip, doc, version)
    state = doc
    local res = serve({ method = "GET", route = "x", remote_addr = ip, cookie = function() return "test-key" end,
                        q = function(k) if k == "v" then return version end end })
    T.eq(res.status, "200 OK")
    return res.json, queries
  end
end

T.test("API: resolve compressed IPv6 via neighbours, use ARP for mapped IPv4", function()
  local state = state_api()
  local s, n = state("2001:db8::1", ' \n {"devices":[]}')
  T.same(sys.json.parse(s).you, { ip = "2001:db8::1", mac = mac }); T.eq(n, 1)
  s, n = state("::FFFF:192.0.2.8", "{}")
  T.same(sys.json.parse(s).you, { ip = "192.0.2.8", mac = mac }); T.eq(n, 1)
  s, n = state("0:0:0:0:0:ffff:c000:208", "{}")
  T.same(sys.json.parse(s).you, { ip = "192.0.2.8", mac = mac }); T.eq(n, 1)
  s, n = state("fe80::42", "{  }")
  T.same(sys.json.parse(s).you, { ip = "fe80::42" }); T.eq(n, 2)
  s, n = state("fe80::42", " \n { }", "1")
  T.eq(sys.json.parse(s).you, "fe80::42"); T.eq(n, 2)
  s, n = state("::1", " \n { }", "1")
  T.eq(sys.json.parse(s).you, nil); T.eq(n, 2)
  for _, ip in ipairs({ "2001::1::2", "2001:db8:12345::1", "1:2", "::ffff:300.0.0.1", '::1","x":1' }) do
    s, n = state(ip, "{}"); T.eq(s, "{}"); T.eq(n, 2)
  end
end)

T.test("API: preserve existing top-level you, nested keys and empty JSON containers", function()
  local state = state_api()
  for _, doc in ipairs({ '  {"you" : {"ip":"192.0.2.1"}}', '{"you":null}', '{"\\u0079ou":"saved"}', "[]" }) do
    T.eq(state("192.0.2.8", doc), doc)
  end
  local doc = '\n {"nested":{"you":true},"empty":{},"list":[]}'
  local s = state("192.0.2.8", doc)
  T.ok(s:find(doc:sub(4), 1, true))
  T.eq(sys.json.parse(s).you.mac, mac)
end)
