-- lookout installed on an access point (Round E): the access point's side (lib/lookout/feeder.lua:
-- the ring of joins and leaves, the document, the token's hash, the gate, the feeder role in
-- lookoutd), the main router's side (lib/lookout/feedc.lua: the checks on what comes back, the
-- conversation, the commands; ap-poll.lua with via "lookout" against a small server), the actions
-- behind the Access points page (ap_pair, ap_check's via, feed_pair), the joins and leaves in
-- roaming (apfeed.lua), and the node (nodes.lua: one source a node).
local T = ...
local sys = require "lookout.sys"
local json = sys.json
local FD = require "lookout.feeder"
local FC = require "lookout.feedc"
local SHA = require "lookout.sync.sha256"

local function fresh(name) package.loaded[name] = nil; return require(name) end
local function mode(p) return require("nixio.fs").stat(p, "modedec") end
local ID, ID2 = "0a0b0c0d", "0e0f1011"
local APMAC, APMAC2 = "02:00:5e:00:00:0a", "02:00:5e:00:00:0b"
local PHONE, LAPTOP = "02:00:5e:00:00:77", "02:00:5e:00:00:78"
local TOKEN = "00112233445566778899aabbccddeeff"
local CODE = SHA.hex(TOKEN)

------------------------------------------------------------------ the access point's side
local function sta(o)
  local s = { ifname = "phy1-ap0", radio = "phy1", ssid = "Home", band = "5", channel = 44, signal = -58, connected_s = 30, inactive_ms = 500 }
  for k, v in pairs(o or {}) do s[k] = v end
  return s
end

T.test("feeder: joins at the association time, leaves at the last time heard; a reassociation is a leave and a join", function()
  local f = FD.new({ boot = "0badf00d" })
  local d = f:step({ t = 1000, up = 100, stations = { [PHONE] = sta({ connected_s = 30 }) } })
  T.eq(d.v, 1); T.eq(d.boot, "0badf00d"); T.eq(d.seq, 1); T.eq(d.up, 100)
  T.same(f.ring[1], { seq = 1, mac = PHONE, ev = "join", up = 70, band = "5", radio = "phy1" }, "joined 30 s before this step")
  f:step({ t = 1002, up = 102, stations = { [PHONE] = sta({ connected_s = 32, inactive_ms = 1000 }) } })
  T.eq(f.seq, 1, "still there: nothing new")
  f:step({ t = 1004, up = 104, stations = {} })
  T.eq(f.seq, 1, "missing from one read: not gone yet")
  f:step({ t = 1005, up = 105, stations = {} })
  T.same(f.ring[2], { seq = 2, mac = PHONE, ev = "leave", up = 101, band = "5", radio = "phy1" }, "left when it was last heard")
  -- between two steps it left and came back: its association is new
  f:step({ t = 1006, up = 106, stations = { [PHONE] = sta({ connected_s = 100 }) } })
  f:step({ t = 1008, up = 108, stations = { [PHONE] = sta({ connected_s = 1 }) } })
  T.eq(f.ring[4].ev, "leave"); T.eq(f.ring[5].ev, "join"); T.eq(f.ring[5].up, 107)
  -- the other radio of this box: a leave and a join
  f:step({ t = 1010, up = 110, stations = { [PHONE] = sta({ radio = "phy0", band = "2.4", connected_s = 0 }) } })
  T.eq(f.ring[6].ev, "leave"); T.eq(f.ring[6].radio, "phy1"); T.eq(f.ring[7].ev, "join"); T.eq(f.ring[7].band, "2.4")
end)

T.test("feeder: a read that failed (nil) or came back short once is no leave; nobody leaves and rejoins", function()
  local f = FD.new({ boot = "0badf00d" })
  local two = { [PHONE] = sta({ connected_s = 30 }), [LAPTOP] = sta({ connected_s = 40 }) }
  f:step({ t = 1000, up = 100, stations = two })
  T.eq(f.seq, 2)
  local d = f:step({ t = 1005, up = 105, stations = nil })
  T.eq(f.seq, 2, "a failed read: nothing happened"); T.ok(d.stations[PHONE] and d.stations[LAPTOP], "the document keeps them")
  f:step({ t = 1010, up = 110, stations = {} })
  T.eq(f.seq, 2, "an empty read once: nobody left")
  f:step({ t = 1015, up = 115, stations = { [PHONE] = sta({ connected_s = 45 }), [LAPTOP] = sta({ connected_s = 55 }) } })
  T.eq(f.seq, 2, "back with the same association: no leave, no join")
  -- one gone for two reads in a row: it left, once
  f:step({ t = 1020, up = 120, stations = { [PHONE] = sta({ connected_s = 50 }) } })
  f:step({ t = 1025, up = 125, stations = { [PHONE] = sta({ connected_s = 55 }) } })
  T.eq(f.seq, 3); T.eq(f.ring[3].ev, "leave"); T.eq(f.ring[3].mac, LAPTOP)
end)

T.test("feeder: more than 256 stations: the document carries 256, the ring follows them all (no false joins and leaves)", function()
  local f = FD.new({ boot = "0badf00d" })
  local function many(shift, up)
    local st = {}
    for i = 1, 300 do st[string.format("02:00:5e:01:%02x:%02x", math.floor(i / 256), i % 256)] = sta({ inactive_ms = (i + shift) % 300, connected_s = up - 400 }) end
    return st
  end
  local d = f:step({ t = 1, up = 500, stations = many(0, 500) })
  local seq = f.seq
  T.eq(seq, 300, "a join each")
  local n = 0; for _ in pairs(d.stations) do n = n + 1 end; T.eq(n, FD.MAX_STATIONS)
  -- the most recently heard change places: none of them left or joined
  f:step({ t = 6, up = 505, stations = many(150, 505) }); f:step({ t = 11, up = 510, stations = many(75, 510) })
  T.eq(f.seq, seq)
end)

T.test("feeder: the ring keeps the last 256 with their numbers; since and boot pick what one request gets", function()
  local f = FD.new({ boot = "0badf00d" })
  for i = 1, 300 do f:push({ mac = PHONE, ev = i % 2 == 1 and "join" or "leave", up = i }) end
  f:step({ t = 1, up = 400, stations = {} })
  T.eq(#f.ring, FD.RING); T.eq(f.seq, 300); T.eq(f.ring[1].seq, 45)
  local a = FD.answer(f.doc, f.ring, 280, "0badf00d")
  T.eq(#a.events, 20, "after 280 only"); T.eq(a.events[1].seq, 281); T.eq(a.seq_lo, 45); T.eq(a.seq, 300)
  T.eq(#FD.answer(f.doc, f.ring, 280, "ffffffff").events, FD.RING, "another boot: all of them")
  T.eq(#FD.answer(f.doc, f.ring, 300, "0badf00d").events, 0)
  local e = FD.new({ boot = "01020304" })
  e:step({ t = 1, up = 1, stations = {} })
  local b = FD.answer(e.doc, e.ring, 0, "01020304")
  T.eq(b.seq, 0); T.eq(b.seq_lo, 1, "empty: seq + 1"); T.same(b.events, {})
  T.eq(a.ring, nil, "never the ring itself")
end)

T.test("feeder: a repeater (WDS) read by this box's own Wi-Fi probe is its uplink, not a device", function()
  -- the probe as the feeder role runs it, on the access point fixture's answers (phy1-ap0 has a WDS station)
  local WH = fresh("lookout.probes.wifi_hostapd")
  local clients, status = json.parse(T.readf(T.fixture("aps/hostapd-get-clients.json"))), json.parse(T.readf(T.fixture("aps/hostapd-get-status.json")))
  local sh, ubus, readf = sys.sh, sys.ubus, sys.readf
  sys.sh = function(c) if c == "ubus list" then return "hostapd.phy0-ap0\nhostapd.phy1-ap0\nhostapd.phy1-ap1\nnetwork.wireless\n" end; return "" end
  sys.ubus = function(obj, method)
    local ifn = obj:match("^hostapd%.(.+)$")
    if ifn and method == "get_clients" then return clients[ifn] end
    if ifn and method == "get_status" then return status[ifn] end
    return nil
  end
  sys.readf = function(p) if p == "/etc/openwrt_release" then return "DISTRIB_ID='OpenWrt'\nDISTRIB_RELEASE='25.12.6'\n" end; return readf(p) end
  local ok, err = pcall(function()
    local W = WH.new({})
    local f = FD.new({ boot = "0badf00d" })
    local d = f:step({ t = 1000, up = 100, stations = W:stations(), radios = W:radios() })
    T.eq(d.stations["02:00:5e:30:00:04"] and d.stations["02:00:5e:30:00:04"].uplink, true, "the repeater is marked")
    T.eq(d.stations["02:00:5e:30:00:03"].uplink, nil, "a phone is not")
  end)
  sys.sh, sys.ubus, sys.readf = sh, ubus, readf
  if not ok then error(err, 0) end
end)

T.test("feeder: feed.json is written when something changed or 10 s passed, also when the clock went back", function()
  T.eq(FD.write_due(true, 1000, 999), true); T.eq(FD.write_due(false, 1005, 1000), false); T.eq(FD.write_due(false, 1010, 1000), true)
  T.eq(FD.write_due(false, 1000, nil), true, "never written")
  T.eq(FD.write_due(false, 1000, 5000), true, "the clock stepped back an hour: written now, not in an hour")
end)

T.test("feeder: at most 256 stations (the most recently heard), only the shared fields", function()
  local f = FD.new({ boot = "0badf00d" })
  local st = {}
  for i = 1, 300 do st[string.format("02:00:5e:01:%02x:%02x", math.floor(i / 256), i % 256)] = sta({ inactive_ms = i, secret = "x", password = "y" }) end
  local d = f:step({ t = 1, up = 500, stations = st })
  local n, worst = 0, 0
  for _, s in pairs(d.stations) do n = n + 1; worst = math.max(worst, s.inactive_ms); T.eq(s.secret, nil); T.eq(s.password, nil) end
  T.eq(n, FD.MAX_STATIONS); T.eq(worst, 256)
  T.eq(#f.ring, FD.RING, "256 joins")
end)

T.test("feeder: wired ports from the bridge's table; the uplink lists none; Wi-Fi is not a port; caps", function()
  local map = { [LAPTOP] = "lan2", ["02:00:5e:00:00:01"] = "lan1", [PHONE] = "phy1-ap0" }
  for i = 1, 70 do map[string.format("02:00:5e:02:00:%02x", i)] = "lan3" end
  local meta = { bridges = { "br-lan" }, wifi = { ["phy1-ap0"] = true } }
  local devs = { ["br-lan"] = { ["bridge-members"] = { "lan1", "lan2", "lan3", "lan4", "phy1-ap0" } },
                 lan1 = { carrier = true, speed = "1000F" }, lan2 = { carrier = true, speed = "100H" }, lan3 = { carrier = true, speed = 2500 },
                 lan4 = { carrier = false, speed = "-1" }, ["phy1-ap0"] = { devtype = "wlan" } }
  local p = FD.ports_of(map, meta, devs, "02:00:5e:00:00:01")
  T.eq(#p, 4)
  T.same(p[1], { name = "lan1", up = true, speed_mbps = 1000, uplink = true, n = 1, macs = {} })
  T.same(p[2], { name = "lan2", up = true, speed_mbps = 100, n = 1, macs = { LAPTOP } })
  T.eq(p[3].n, 70); T.eq(#p[3].macs, FD.MAX_PORT_MACS); T.eq(p[3].speed_mbps, 2500)
  T.same(p[4], { name = "lan4", up = false, n = 0, macs = {} })
  T.eq(FD.speed("garbage"), nil); T.eq(FD.speed(0), nil)
end)

T.test("feeder: ports on a swconfig switch (one port) and on DSA with the main router not in ARP; the caller's MAC", function()
  -- swconfig (an ath79 board): the switch is one port, eth0.1, in the bridge with the radio: it tells nothing
  local sw = FD.ports_of({ [LAPTOP] = "eth0.1", ["02:00:5e:00:00:01"] = "eth0.1", [PHONE] = "wlan0" },
    { bridges = { "br-lan" }, wifi = { wlan0 = true } },
    { ["br-lan"] = { ["bridge-members"] = { "eth0.1", "wlan0" } }, ["eth0.1"] = { carrier = true, speed = "1000F" }, wlan0 = { devtype = "wlan" } },
    "02:00:5e:00:00:01")
  T.same(sw, {}, "one wired port: no list")
  -- DSA, the main router's MAC unknown (not in ARP yet): links and counts only. A list would put the
  -- main router and everything on its side behind lan1 of this box
  local dsa = FD.ports_of({ [LAPTOP] = "lan2", ["02:00:5e:00:00:01"] = "lan1" }, { bridges = { "br-lan" } },
    { ["br-lan"] = { ["bridge-members"] = { "lan1", "lan2" } }, lan1 = { carrier = true, speed = "1000F" }, lan2 = { carrier = true, speed = "1000F" } }, nil)
  T.eq(#dsa, 2); T.eq(dsa[1].uplink, nil); T.eq(dsa[2].uplink, nil)
  T.same(dsa[1].macs, {}); T.same(dsa[2].macs, {}); T.eq(dsa[1].n, 1); T.eq(dsa[2].n, 1)
  -- the caller's MAC: the address that last asked (seen.json) in ARP, complete entries only
  local tmp = T.tmpdir()
  os.execute("mkdir -p " .. tmp .. "/feed")
  local ARP = "IP address       HW type     Flags       HW address            Mask     Device\n" ..
              "192.168.1.1      0x1         0x2         02:00:5E:00:00:01     *        br-lan\n" ..
              "192.168.1.9      0x1         0x0         00:00:00:00:00:00     *        br-lan\n"
  T.eq(FD.caller_mac(tmp, ARP), nil, "nobody asked yet")
  T.writef(tmp .. "/feed/seen.json", '{"ip":"192.168.1.1","t":1}')
  T.eq(FD.caller_mac(tmp, ARP), "02:00:5e:00:00:01")
  T.writef(tmp .. "/feed/seen.json", '{"ip":"192.168.1.9","t":1}')
  T.eq(FD.caller_mac(tmp, ARP), nil, "an incomplete entry")
  T.writef(tmp .. "/feed/seen.json", '{"ip":"192.168.1.7","t":1}')
  T.eq(FD.caller_mac(tmp, ARP), nil, "not in ARP")
  os.execute("rm -rf " .. tmp)
end)

T.test("feeder: the hash is root's (and the web group's), the token is compared by its SHA-256", function()
  local tmp = T.tmpdir()
  local p = tmp .. "/etc/feed.hash"
  T.same({ FD.store(p, "nothex") }, { nil, "code" })
  T.same({ FD.store(tmp .. "/x'y", CODE) }, { nil, "code" }, "a path with a quote")
  T.ok(FD.store(p, CODE:upper()))
  T.eq(T.readf(p), CODE .. "\n"); T.eq(mode(p), 600); T.eq(FD.read_hash(p), CODE)
  T.ok(FD.store(p, CODE, "root")); T.eq(mode(p), 640, "with a group: it can read, no one else")
  T.eq(FD.check("Bearer " .. TOKEN, CODE), true)
  T.eq(FD.check("bearer " .. TOKEN:upper(), CODE), true)
  T.eq(FD.check("Bearer " .. TOKEN:gsub("f$", "e"), CODE), false, "one digit off")
  T.eq(FD.check("Bearer " .. CODE, CODE), false, "the hash itself is no token")
  T.eq(FD.check("Bearer " .. TOKEN .. "00", CODE), false)
  T.eq(FD.check(TOKEN, CODE), false); T.eq(FD.check(nil, CODE), false); T.eq(FD.check("Bearer " .. TOKEN, nil), false)
  T.ok(T.readf(T.ROOT .. "/router/lib/lookout/feeder.lua"):find("SHA.equal(SHA.hex(tok:lower()), want)", 1, true), "constant time")
  T.eq(FD.hash_path({ key_file = "/etc/lookout/key", data_dir = tmp }), "/etc/lookout/feed.hash", "next to the access key")
  os.execute("rm -rf " .. tmp)
end)

-- /proc/net/route of an access point: br-lan 192.168.1.0/24, a management VLAN 10.20.0.0/16, the
-- default route through the main router 192.168.1.1, a public address on a stray port
local ROUTE = "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n"
  .. "br-lan\t00000000\t0101A8C0\t0003\t0\t0\t0\t00000000\t0\t0\t0\n"
  .. "br-lan\t0001A8C0\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n"
  .. "br-lan.10\t0000140A\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n"
  .. "eth9\t00710CCB\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n"
  .. "lo\t0000007F\t00000000\t0001\t0\t0\t0\t000000FF\t0\t0\t0\n"
T.test("feeder: who may ask: a private address inside one of this box's own networks (IPv4-mapped too)", function()
  T.same(FD.nets(ROUTE), { { "192.168.1.0", 24 }, { "10.20.0.0", 16 }, { "203.12.113.0", 24 } })
  T.eq(FD.caller_ok("192.168.1.10", ROUTE), "192.168.1.10")
  T.eq(FD.caller_ok("::ffff:192.168.1.10", ROUTE), "192.168.1.10", "uhttpd on a dual-stack socket")
  T.eq(FD.caller_ok("10.20.3.4", ROUTE), "10.20.3.4", "the management VLAN")
  T.eq(FD.caller_ok("192.168.2.10", ROUTE), nil, "private, but not one of its networks")
  T.eq(FD.caller_ok("203.12.113.5", ROUTE), nil, "its network, but not private")
  T.eq(FD.caller_ok("127.0.0.1", ROUTE), nil, "remote access arrives from here")
  T.eq(FD.caller_ok("8.8.8.8", ROUTE), nil); T.eq(FD.caller_ok("::1", ROUTE), nil); T.eq(FD.caller_ok(nil, ROUTE), nil)
  T.eq(FD.caller_ok("192.168.1.10", ""), nil, "no route table: nobody")
  T.eq(FD.default_gw(ROUTE), "192.168.1.1")
end)

T.test("feeder: wrong tokens are counted, never a lockout; past the cap nothing more is written", function()
  local g, over = {}, nil
  for _ = 1, FD.FAIL_N do over, g = FD.fail(g, 100); T.eq(over, false) end
  over, g = FD.fail(g, 105); T.eq(over, true, "past FAIL_N in FAIL_S")
  over = FD.fail(g, 100 + FD.FAIL_S); T.eq(over, false, "a new window")
  T.eq((FD.fail({ w = 1e12, n = 999 }, 100)), false, "a window in the future (a clock that jumped) starts again")
  T.eq(FD.admit, nil, "no gate in front of the right token"); T.eq(FD.LOCK_S, nil, "no lockout")
end)

T.test("feeder: a swconfig switch's address table names the port each wired device is on", function()
  local arl = "address resolution table\nPort 0: MAC 60:32:b1:70:93:89\nPort 2: MAC 00:11:22:33:44:55\nPort 3: MAC AA:BB:CC:00:00:01\n"
           .. "port 4 mac 01:00:5e:00:00:01\nPort 3: MAC 00:00:00:00:00:00\ngarbage\n"
  T.same(FD.parse_arl(arl), { ["60:32:b1:70:93:89"] = 0, ["00:11:22:33:44:55"] = 2, ["aa:bb:cc:00:00:01"] = 3 })
  T.same(FD.parse_link("port:2 link:up speed:1000baseT full-duplex auto"), { up = true, speed = 1000 })
  T.same(FD.parse_link("port:4 link:down"), { up = false })
  T.eq(FD.parse_link(""), nil)
  local board = '{"switch":{"switch0":{"ports":[{"num":0,"device":"eth0"},{"num":1,"role":"wan"},{"num":2,"role":"lan","index":1},{"num":3,"role":"lan","index":2},{"num":4,"role":"lan","index":3}]}}}'
  local links = { [1] = "port:1 link:down", [2] = "port:2 link:up speed:1000baseT", [3] = "port:3 link:up speed:100baseT", [4] = "port:4 link:down" }
  local ps = FD.switch_ports({ arl = arl, links = links, board = board }, "00:11:22:33:44:55")
  T.same(ps, { { name = "lan1", up = true, speed_mbps = 1000, n = 1, uplink = true, macs = {} },
               { name = "lan2", up = true, speed_mbps = 100, n = 1, macs = { "aa:bb:cc:00:00:01" } },
               { name = "lan3", up = false, n = 0, macs = {} }, { name = "wan", up = false, n = 0, macs = {} } }, "the CPU port left out")
  -- no board.json: ports by number, the CPU port from `swconfig help`
  local p2 = FD.switch_ports({ arl = arl, links = links, cpu = 0 }, "00:11:22:33:44:55")
  T.eq(p2[1].name, "port1"); T.eq(p2[3].name, "port3"); T.same(p2[3].macs, { "aa:bb:cc:00:00:01" })
  T.eq(FD.switch_ports({ arl = "", links = links }), nil, "no table: nothing")
end)

------------------------------------------------------------------ the main router's side
local function feeddoc(o)
  o = o or {}
  local d = { v = 1, t = 1000, up = 500, boot = "0badf00d", seq = 3, seq_lo = 1, node = { hostname = "ap", model = "Example AP", firmware = "OpenWrt 24.10.4", uptime_s = 500, load1 = 0.1, mem_total_bytes = 256e6, mem_avail_bytes = 100e6 },
              radios = { { id = "phy1", phy = "phy1", band = "5", channel = 44, bss = { { ifname = "phy1-ap0", ssid = "Home", bssid = "02:00:5e:00:10:01" } } } },
              stations = { [PHONE] = sta({ connected_s = 20, inactive_ms = 300 }) },
              ports = { { name = "lan1", up = true, speed_mbps = 1000, uplink = true, n = 0, macs = {} }, { name = "lan2", up = true, n = 1, macs = { LAPTOP } } },
              events = { { seq = 1, mac = LAPTOP, ev = "leave", up = 400 }, { seq = 2, mac = PHONE, ev = "leave", up = 470, band = "5" }, { seq = 3, mac = PHONE, ev = "join", up = 480, band = "5", radio = "phy1" } } }
  for k, v in pairs(o) do d[k] = v end
  return d
end

T.test("feeder: its own interfaces' MACs go in the document (the main router never lists them); the main router checks them", function()
  local devs = { ["br-lan"] = { macaddr = "60:32:B1:70:93:89" }, lan1 = { macaddr = "60:32:b1:70:93:89" }, wan = { macaddr = "60:32:b1:70:93:8a" },
                 lo = { macaddr = "00:00:00:00:00:00" }, ["phy1-ap0"] = { macaddr = "60:32:b1:70:93:88" }, bad = { macaddr = "01:00:5e:00:00:01" }, x = "junk" }
  T.same(FD.own_macs(devs), { "60:32:b1:70:93:88", "60:32:b1:70:93:89", "60:32:b1:70:93:8a" })
  T.eq(FD.own_macs({}), nil)
  local F = FD.new({})
  local d = F:step({ t = 1000, up = 500, stations = {}, radios = {}, board = {}, sample = {}, devs = devs })
  T.same(d.node.macs, { "60:32:b1:70:93:88", "60:32:b1:70:93:89", "60:32:b1:70:93:8a" })
  local nd = feeddoc().node; nd.macs = { "60:32:B1:70:93:8A", "nope", 5 }
  T.same(assert(FC.check(feeddoc({ node = nd }), 2000, 0, "0badf00d")).node.macs, { "60:32:b1:70:93:8a" })
end)

T.test("feeder: mesh status survives the feed, not a string pretending to be a flag", function()
  local rs = feeddoc().radios
  rs[1].mesh = true
  local d = FD.new({ boot = "0badf00d" }):step({ t = 1000, up = 500, stations = {}, radios = rs })
  T.eq(assert(FC.check(d, 2000, 0, "0badf00d")).radios[1].mesh, true)
  d.radios[1].mesh = "false"
  T.eq(assert(FC.check(d, 2000, 0, "0badf00d")).radios[1].mesh, nil)
end)

T.test("feedc: a good answer; events on this router's clock; since; no cursor, no events", function()
  local d = assert(FC.check(feeddoc(), 2000, 0, "0badf00d"))
  T.eq(d.stations[PHONE].assoc_at, 1980); T.eq(d.stations[PHONE].seen_at, 1999.7); T.eq(d.stations[PHONE].assoc_id, 480)
  T.eq(d.node.stations, 1); T.eq(#d.ports, 2); T.eq(d.ports[2].macs[1], LAPTOP); T.eq(d.ports[1].uplink, true)
  T.eq(#d.events, 3); T.eq(d.events[3].at, 1980, "480 on its clock is 20 s before its answer"); T.eq(d.events[3].radio, "phy1")
  T.eq(d.boot, "0badf00d"); T.eq(d.seq, 3)
  d = FC.check(feeddoc(), 2000, 2, "0badf00d")
  T.eq(#d.events, 1, "only after since"); T.eq(d.events[1].seq, 3)
  d = FC.check(feeddoc(), 2000, 99, "ffffffff")
  T.eq(#d.events, 3, "another boot (it started again): since does not count")
  -- no cursor (this router started again, or changed its way of asking): the ring may be a day old
  -- and its events taken before; none are replayed
  d = FC.check(feeddoc(), 2000, nil, nil)
  T.same(d.events, {}); T.eq(d.seq, 3, "where it stands: the next cursor")
  -- an event can be no later than the answer and no earlier than a day before it
  d = FC.check(feeddoc({ events = { { seq = 1, mac = PHONE, ev = "join", up = 2e6 }, { seq = 2, mac = LAPTOP, ev = "join", up = 0 } }, up = 1e6 }), 1e5, 0, "0badf00d")
  T.eq(d.events[1].at, 1e5); T.eq(d.events[2].at, 1e5 - 86400)
end)

T.test("feedc: an answer from a 10 s old document is timed by when it answered (now), not when it was written", function()
  -- feed.json written at its uptime 500; api.lua answered at 510; this router got it at its 2000
  local d = assert(FC.check(feeddoc({ now = 510 }), 2000, 0, "0badf00d"))
  T.eq(d.events[3].at, 1970, "480 is 30 s before the answer, not 20")
  local p = d.stations[PHONE]
  T.eq(p.connected_s, 30, "connected 20 s when written, 30 s by the answer"); T.eq(p.inactive_ms, 10300)
  T.eq(p.assoc_at, 1970); T.eq(p.seen_at, 1989.7); T.eq(p.assoc_id, 480, "the same association: the same id")
  -- two feeders written at different moments agree on one event
  local a = FC.check(feeddoc({ up = 500, now = 501, events = { { seq = 1, mac = PHONE, ev = "join", up = 495 } } }), 2000, 0, "0badf00d")
  local b = FC.check(feeddoc({ up = 300, now = 309, events = { { seq = 1, mac = PHONE, ev = "join", up = 303 } } }), 2000, 0, "0badf00d")
  T.eq(a.events[1].at, 1994); T.eq(b.events[1].at, 1994)
  -- a now before the document, or far after it, is not trusted: the document's own time
  T.eq(FC.check(feeddoc({ now = 400 }), 2000, 0, "0badf00d").events[3].at, 1980)
  T.eq(FC.check(feeddoc({ now = 500 + FC.LAG_S + 1 }), 2000, 0, "0badf00d").events[3].at, 1980)
end)

T.test("feedc: hostile answers are dropped field by field, capped, or refused", function()
  T.same({ FC.check("x", 1) }, { nil, "invalid", "not a feed document" })
  T.same({ FC.check({ v = 2 }, 1) }, { nil, "newer", "it speaks a newer version (2)" })
  T.same({ FC.check({ v = 0 }, 1) }, { nil, "invalid", "not a feed document" })
  T.same({ FC.check({ v = "1" }, 1) }, { nil, "invalid", "not a feed document" })
  T.same({ FC.check(feeddoc({ up = "soon" }), 1) }, { nil, "invalid", "feed document without its clock" })
  T.same({ FC.check(feeddoc({ boot = "../x" }), 1) }, { nil, "invalid", "feed document without its clock" })
  local st = { ["not-a-mac"] = sta(), ["02:00:5E:00:00:99"] = sta(), [PHONE] = sta({ signal = 40, ssid = ("x"):rep(200), ifname = "../../etc", band = "7" }) }
  local d = FC.check(feeddoc({ stations = st }), 10)
  local keys = {}; for k in pairs(d.stations) do keys[#keys + 1] = k end
  T.same(keys, { PHONE }, "a MAC in its one spelling only")
  T.eq(d.stations[PHONE].signal, nil); T.eq(d.stations[PHONE].ssid, nil); T.eq(d.stations[PHONE].ifname, nil); T.eq(d.stations[PHONE].band, nil)
  local ports = {}
  for i = 1, 40 do ports[i] = { name = i == 1 and "bad name;" or ("lan" .. i), up = "yes", n = -5, macs = { "zz", PHONE, PHONE } } end
  d = FC.check(feeddoc({ ports = ports, node = { hostname = "<script>", model = ("m"):rep(100), mem_total_bytes = 10, mem_avail_bytes = 20 } }), 10)
  T.eq(#d.ports, FD.MAX_PORTS); T.eq(d.ports[1].name, "lan2"); T.eq(d.ports[1].up, false); T.same(d.ports[1].macs, { PHONE }); T.eq(d.ports[1].n, 1)
  T.eq(d.node.model, nil); T.eq(d.node.mem_avail_bytes, 10, "no more free than there is")
  -- events: in order, each once, no later than its seq, at most EVENTS_MAC a device
  local ev = { { seq = 3, mac = PHONE, ev = "join", up = 1 }, { seq = 2, mac = PHONE, ev = "leave", up = 1 }, { seq = 9, mac = PHONE, ev = "join", up = 1 },
               { seq = 1, mac = PHONE, ev = "explode", up = 1 }, { seq = 4, mac = "nope", ev = "join", up = 1 } }
  for i = 10, 40 do ev[#ev + 1] = { seq = i, mac = LAPTOP, ev = "join", up = 1 } end
  d = FC.check(feeddoc({ events = ev, seq = 40 }), 10, 0, "0badf00d")
  T.eq(d.events[1].seq, 3); T.eq(d.events[2].seq, 9, "out of order and unknown kinds dropped")
  T.eq(#d.events, 2 + FC.EVENTS_MAC)
  d = FC.check(feeddoc({ events = { { seq = 4, mac = PHONE, ev = "join", up = 1 } }, seq = 3 }), 10, 0, "0badf00d")
  T.eq(#d.events, 0, "an event past the document's seq")
  local many = {}
  for i = 1, 300 do many[string.format("02:00:5e:01:%02x:%02x", math.floor(i / 256), i % 256)] = sta({ inactive_ms = i }) end
  d = FC.check(feeddoc({ stations = many }), 10)
  local n = 0; for _ in pairs(d.stations) do n = n + 1 end
  T.eq(n, require("lookout.aps").MAX_STATIONS); T.same(d.truncated, { stations = 300 })
  -- a link rate 100 times too high (a hostapd unit gone wrong) is past 50 Gbit/s: dropped
  d = FC.check(feeddoc({ stations = { [PHONE] = sta({ tx_rate = 86670000000, rx_rate = 866700000 }) } }), 10)
  T.eq(d.stations[PHONE].tx_rate, nil); T.eq(d.stations[PHONE].rx_rate, 866700000)
end)

local function conv(o)
  o = o or {}
  local c = FC.poll({ cache = o.cache, mac = APMAC, addr = "10.0.0.2", password = function() return o.token or TOKEN end, cursor = o.cursor, dash = o.dash })
  return c
end
local function http(status, body) return { status = status, body = type(body) == "table" and json.stringify(body) or body, up = 2000, t = 1000 } end

T.test("feedc: one request with the token as a bearer, since and boot from the cursor the collector hands over; the token kept nowhere", function()
  local c = conv({ dash = 8099 })
  T.same({ c:request() }, { "", true })
  local w = c:wire("10.0.0.2", 8080)
  T.match(w, "^GET /api/x%?op=feed&since=0&dash=8099 HTTP/1%.0\r\nHost: 10%.0%.0%.2:8080\r\n")
  T.ok(w:find("\r\nAuthorization: Bearer " .. TOKEN .. "\r\n", 1, true))
  T.eq(c.token, nil, "dropped once on the wire")
  c:answer(http(200, feeddoc()))
  local doc, cache = c:result()
  T.eq(doc.state, "ok"); T.eq(doc.via, "lookout"); T.eq(#doc.events, 0, "no cursor: no events"); T.eq(doc.last_ok, 2000)
  T.eq(doc.boot, "0badf00d"); T.eq(doc.seq, 3, "the next cursor, for the collector to keep once it has read this")
  T.same(cache, { mac = APMAC, addr = "10.0.0.2", via = "lookout" }, "no cursor in the helper's own file")
  T.eq(json.stringify(doc):find(TOKEN, 1, true), nil); T.eq(json.stringify(cache):find(TOKEN, 1, true), nil)
  local c2 = conv({ cache = cache, cursor = { boot = "0badf00d", seq = 1 } }); c2:request()
  T.match(c2:wire("10.0.0.2", 8080), "^GET /api/x%?op=feed&since=1&boot=0badf00d ")
  c2:answer(http(200, feeddoc()))
  T.eq(#(c2:result()).events, 2, "the ones after the cursor")
  T.eq(FC.cursor({ boot = "../x", seq = 1 }), nil); T.eq(FC.cursor({ boot = "0badf00d", seq = -1 }), nil)
  local bad = conv({ token = "pw" })
  T.eq(bad:request(), nil); T.eq((bad:result()).state, "auth"); T.eq((bad:result()).why, "no token stored")
end)

T.test("feedc: each refusal is a state the page has a sentence for", function()
  local cases = {
    { http(401, { error = "token" }), "auth", "token refused" },
    { http(403, { error = "unpaired" }), "auth", "not paired yet" },
    { http(429, { error = "busy" }), "down" },
    { http(503, { error = "collector" }), "down" },
    { http(401, { error = "key" }), "old" }, { http(400, { error = "op" }), "old" }, { http(403, { error = "setup" }), "old" },
    { http(403, { error = "feeder" }), "unsupported" },
    { http(404, { error = "not found" }), "unsupported" },
    { http(200, { v = 7 }), "newer" },
    { http(200, "{" .. ("[1],"):rep(10) .. "}"), "invalid" },
    { http(200, '"' .. ("x"):rep(require("lookout.aps").MAX_ANSWER + 10) .. '"'), "invalid" },
  }
  for i, k in ipairs(cases) do
    local c = conv(); c:request(); c:wire("10.0.0.2", 8080); c:answer(k[1])
    local d = c:result()
    T.eq(d.state, k[2], "case " .. i .. ": " .. tostring(d.why)); if k[3] then T.eq(d.why, k[3]) end
    T.eq(d.stations, nil, "no devices from a refusal")
  end
end)

T.test("feedc: the command checks OpenWrt, then a lookout that can pair, then room before any download; pins only a release that can pair", function()
  T.eq(FC.setup_command({ code = "x" }), nil)
  local c = FC.setup_command({ code = CODE:upper(), version = "1.0.0" })
  -- a script for `sh -e` in a here-document, on short lines (OpenWrt's shell keeps 511 characters
  -- of a pasted line): nothing runs before the last line is in, the first failure stops it
  T.eq(c:sub(1, 14), "sh -e <<'EOF'\n"); T.eq(c:sub(-4), "\nEOF")
  local n = 0; for l in (c .. "\n"):gmatch("([^\n]*)\n") do if l == "EOF" then n = n + 1 end end; T.eq(n, 1, "one EOF line, the last")
  local function at(s) return assert(c:find(s, 1, true), s) end
  T.ok(at("[ -f /etc/openwrt_release ]") < at("for p in /usr/bin/lookout /opt/lookout/lookout"), "OpenWrt first")
  T.ok(at("grep -q 'feeder <code>'") < at("df -kP /overlay"), "a lookout that can pair needs nothing more")
  T.ok(at("-ge " .. FC.NEED_KB) < at("wget -q"), "room is checked before anything is downloaded")
  T.ok(at("wget -q -T 30 -O \"$T/install.sh\" " .. FC.INSTALL) < at("sh \"$T/install.sh\" --no-luci --version 1.0.0 </dev/null"), "downloaded to a file, checked, then run")
  T.ok(at("tail -n 1 \"$T/install.sh\" | grep -qx 'main \"$@\"'"), "a cut-off download never runs")
  T.match(c, "\n\"%$L\" feeder " .. CODE .. " </dev/null\nEOF$", "pairing is the last step; nothing reads the script's input")
  T.eq(c:find(TOKEN, 1, true), nil, "never the token")
  T.eq(c:find("--force", 1, true), nil, "never forces past the wrong-box check")
  T.eq(c:find("[\t\r]"), nil, "no tab (the line editor completes on it) or carriage return")
  -- a development build (0.9.7 is the release before pairing) or none: no pin, the newest
  T.eq(FC.setup_command({ code = CODE, version = "0.9.7" }):find("--version", 1, true), nil)
  T.eq(FC.setup_command({ code = CODE }):find("--version", 1, true), nil)
  T.ok(FC.setup_command({ code = CODE, version = "1.0.0" }):find("--version 1.0.0", 1, true))
  T.eq(FC.setup_command({ code = CODE, version = "1.0; reboot" }):find("reboot", 1, true), nil)
  T.eq(FC.at_least("1.0.10", "1.0.0"), true); T.eq(FC.at_least("1.0.0", "0.10.0"), true); T.eq(FC.at_least("0.9.7", "1.0.0"), false, "0.9.7 has no lookout feeder")
  local rm = FC.removal_command()
  T.eq(rm:sub(1, 14), "sh -e <<'EOF'\n"); T.match(rm, "\n\"%$L\" feeder off </dev/null\nEOF$")
  T.ok(rm:find("grep -qx 'paired: yes' || { echo '" .. FC.NOT_PAIRED .. "' >&2; exit 1; }", 1, true), "only on a paired box")
end)

T.test("feedc: every line of the pairing and unpairing commands fits OpenWrt's shell", function()
  local A = require "lookout.aps"
  for _, v in ipairs({ "1.0.0", "0.9.7", "10.20.30", false }) do
    for _, c in ipairs({ FC.setup_command({ code = CODE, version = v or nil }), FC.removal_command() }) do
      for l in (c .. "\n"):gmatch("([^\n]*)\n") do T.ok(#l <= A.MAX_LINE, #l .. ": " .. l) end
    end
  end
end)

-- The pasted command, run as root in the test image (OpenWrt 25.12 with apk, 24.10 with opkg) with
-- df, wget and the installer stood in for: what it says and what it leaves behind in each case.
local FAKE_LOOKOUT = [[#!/bin/sh
case "$1" in
  help) echo "lookout: usage"; [ -n "%s" ] && echo "  feeder <code> | off    share this access point's devices" ;;
  feeder) if [ -z "$2" ]; then [ -f @S@/paired ] && echo "paired: yes" || echo "paired: no"
    elif [ "$2" = off ]; then rm -f @S@/paired; echo "$*" > @S@/off.args; echo "lookout: this access point no longer shares its devices"
    else echo "$*" > "@S@/feeder.args"; touch @S@/paired; echo "lookout: access point ready"; fi ;;
esac
]]
local function fake(flag, S) return (FAKE_LOOKOUT:format(flag):gsub("@S@", S)) end
local function shims(S, o)
  os.execute("mkdir -p " .. S)
  T.writef(S .. "/df", "#!/bin/sh\necho 'Filesystem 1024-blocks Used Available Capacity Mounted on'\necho '/dev/root 384 240 " .. o.free .. " 63% /overlay'\n")
  -- wget -q -T 30 -O <file> <url>
  T.writef(S .. "/wget", "#!/bin/sh\necho \"$*\" >> " .. S .. "/wget.log\nout=$5\n"
    .. (o.wget == "fail" and "exit 4\n" or o.wget == "cut" and "head -n 3 " .. S .. "/install.sh > \"$out\"\n" or "cp " .. S .. "/install.sh \"$out\"\n"))
  -- the installer: records its options, puts a lookout in place (new enough to pair, or not), or fails
  T.writef(S .. "/install.sh", "#!/bin/sh\n# lookout: install or upgrade with one command, run on the router as root:\n"
    .. "main() {\necho \"$*\" > " .. S .. "/install.args\n"
    .. (o.install == "fail" and "echo 'lookout: not enough flash; nothing was changed' >&2; exit 1\n"
        or ("cat > " .. (o.into or "/usr/bin/lookout") .. " <<'EOF'\n" .. fake(o.install == "old" and "" or "x", S) .. "EOF\nchmod 755 " .. (o.into or "/usr/bin/lookout") .. "\n"))
    .. "}\nmain \"$@\"\n")
  os.execute("chmod 755 " .. S .. "/df " .. S .. "/wget")
end
local function paste(S, cmd)
  T.writef(S .. "/cmd.sh", cmd)
  local out = T.sh("PATH=" .. S .. ":$PATH sh " .. S .. "/cmd.sh 2>&1; echo \"rc=$?\"")
  return (out:gsub("rc=%d+%s*$", "")), tonumber(out:match("rc=(%d+)%s*$"))
end
T.test("the pasted command in the test image: no room, no download, a cut-off download, a failed install, a dev build, an upgrade, standalone, already there", function()
  if not T.readf("/.dockerenv") or T.sh("id -u"):match("^%d+") ~= "0" or not T.readf("/etc/openwrt_release") then T.skip("needs root in the OpenWrt test image") end
  if sys.stat("/usr/bin/lookout") or sys.stat("/opt/lookout") then T.skip("lookout is installed in this image") end
  local function clean(S) os.execute("rm -rf " .. S .. " /usr/bin/lookout /opt/lookout /tmp/lookout-pair.*") end
  local function pairdirs() return T.sh("ls -d /tmp/lookout-pair.* 2>/dev/null") end
  local REL = FC.setup_command({ code = CODE, version = "1.0.0" })
  local DEV = FC.setup_command({ code = CODE, version = "0.9.7" })
  local S = T.tmpdir() .. "/s"
  -- 1. an 8 MB-flash access point (the Archer C6 v2: 144 KB free): one sentence, nothing downloaded or changed
  shims(S, { free = 144 })
  local out, rc = paste(S, REL)
  T.eq(rc, 1); T.match(out, "does not have room for lookout %(it needs about 2 MB of free storage and has 144 KB%)%. Nothing was changed%.")
  T.eq(select(2, out:gsub("\n", "")), 1, "one line: " .. out)
  T.eq(T.readf(S .. "/wget.log"), nil, "nothing downloaded"); T.eq(sys.stat("/usr/bin/lookout"), nil); T.eq(pairdirs(), "")
  clean(S)
  -- 2. no internet (no gateway, no DNS, no TLS): one sentence, the installer never runs
  shims(S, { free = 50000, wget = "fail" })
  out, rc = paste(S, REL)
  T.eq(rc, 1); T.match(out, "could not download the installer"); T.eq(T.readf(S .. "/install.args"), nil); T.eq(pairdirs(), "")
  T.eq(out:find("not found", 1, true), nil, "no 'lookout: not found' after a failed download")
  clean(S)
  -- 3. a download cut off halfway: never run
  shims(S, { free = 50000, wget = "cut" })
  out, rc = paste(S, REL)
  T.eq(rc, 1); T.match(out, "could not download the installer"); T.eq(T.readf(S .. "/install.args"), nil)
  clean(S)
  -- 4. the installer's own checks stop it: its line, nothing paired
  shims(S, { free = 50000, install = "fail" })
  out, rc = paste(S, REL)
  T.eq(rc, 1); T.match(out, "not enough flash"); T.eq(T.readf(S .. "/feeder.args"), nil); T.eq(pairdirs(), "")
  clean(S)
  -- 5. a development build (0.9.7 has no pairing): no pin; the newest it gets is checked after the install
  shims(S, { free = 50000, install = "old" })
  out, rc = paste(S, DEV)
  T.eq(T.readf(S .. "/install.args"), "--no-luci\n", "no --version for a release that cannot pair")
  T.eq(rc, 1); T.match(out, "cannot pair yet%. It needs release " .. FC.FEEDER_MIN:gsub("%.", "%%.") .. " or newer"); T.eq(T.readf(S .. "/feeder.args"), nil)
  clean(S)
  -- 6. an older lookout already installed (it cannot pair): upgraded, then paired
  shims(S, { free = 50000 })
  T.writef("/usr/bin/lookout", fake("", S)); os.execute("chmod 755 /usr/bin/lookout")
  out, rc = paste(S, REL)
  T.eq(rc, 0, out); T.eq(T.readf(S .. "/install.args"), "--no-luci --version 1.0.0\n"); T.eq(T.readf(S .. "/feeder.args"), "feeder " .. CODE .. "\n")
  T.eq(pairdirs(), "", "the download is removed")
  clean(S)
  -- 7. a lookout that can pair is there: nothing checked or downloaded, just paired
  shims(S, { free = 144 })
  T.writef("/usr/bin/lookout", fake("x", S)); os.execute("chmod 755 /usr/bin/lookout")
  out, rc = paste(S, REL)
  T.eq(rc, 0, out); T.eq(T.readf(S .. "/wget.log"), nil); T.eq(T.readf(S .. "/feeder.args"), "feeder " .. CODE .. "\n")
  clean(S)
  -- 8. a standalone install (OpenWrt before 24.10: /opt/lookout, not on PATH): found and used
  shims(S, { free = 50000, into = "/opt/lookout/lookout" })
  os.execute("mkdir -p /opt/lookout")
  out, rc = paste(S, REL)
  T.eq(rc, 0, out); T.eq(T.readf(S .. "/feeder.args"), "feeder " .. CODE .. "\n", "installed standalone, then found there")
  out, rc = paste(S, REL)
  T.eq(rc, 0); T.eq(select(2, (T.readf(S .. "/wget.log") or ""):gsub("\n", "")), 1, "the second time: not installed again")
  clean(S)
end)

-- The same commands pasted the way the owner pastes them over SSH: into root's interactive shell
-- on a terminal (busybox ash -i, whose line editor keeps 511 characters of a line), the stand-ins
-- first on PATH; `echo rc=$?` and `exit` typed after.
local P = require "pty"
T.test("the pairing and unpairing commands pasted into the access point's shell on a terminal", function()
  if not T.readf("/.dockerenv") or T.sh("id -u"):match("^%d+") ~= "0" or not T.readf("/etc/openwrt_release") then T.skip("needs root in the OpenWrt test image") end
  if sys.stat("/usr/bin/lookout") or sys.stat("/opt/lookout") then T.skip("lookout is installed in this image") end
  local ok, why = P.available(); if not ok then T.skip(why) end
  local S = T.tmpdir() .. "/p"
  local function term(cmd)
    local out = assert(P.paste(cmd .. "\necho rc=$?\nexit\n", { secs = 20, env = { PATH = S .. ":/usr/sbin:/usr/bin:/sbin:/bin" } }))
    if os.getenv("LOOKOUT_SHOW_PASTE") then io.stderr:write(out, "\n-----\n") end
    return out
  end
  local function said(out, line) return ("\n" .. out):find("\n" .. line .. "\n", 1, true) ~= nil end
  local function clean() os.execute("rm -rf " .. S .. " /usr/bin/lookout /opt/lookout /tmp/lookout-pair.*") end
  local REL = FC.setup_command({ code = CODE, version = "1.0.0" })
  local READY = "lookout: access point ready"
  -- the wrong box (not OpenWrt): it says so, exits 1, nothing downloaded or installed
  shims(S, { free = 50000 })
  os.rename("/etc/openwrt_release", "/etc/openwrt_release.away")
  local got = term(REL)
  os.rename("/etc/openwrt_release.away", "/etc/openwrt_release")
  T.ok(said(got, FC.NOT_HERE), got); T.ok(said(got, "rc=1"), got); T.ok(not said(got, READY), got)
  T.eq(T.readf(S .. "/wget.log"), nil, "nothing downloaded"); T.eq(sys.stat("/usr/bin/lookout"), nil)
  clean()
  -- no room: one sentence, nothing downloaded
  shims(S, { free = 144 })
  got = term(REL)
  T.ok(got:find("does not have room for lookout", 1, true), got); T.ok(said(got, "rc=1"), got); T.ok(not said(got, READY), got)
  T.eq(T.readf(S .. "/wget.log"), nil, "nothing downloaded")
  clean()
  -- the installer stops: the first failure ends it, nothing paired
  shims(S, { free = 50000, install = "fail" })
  got = term(REL)
  T.ok(got:find("not enough flash", 1, true), got); T.ok(said(got, "rc=1"), got); T.ok(not said(got, READY), got)
  T.eq(T.readf(S .. "/feeder.args"), nil)
  clean()
  -- room and internet: installed, paired, the one success line; pasted again, paired again without a download
  shims(S, { free = 50000 })
  for i = 1, 2 do
    got = term(REL)
    T.ok(said(got, READY), got); T.ok(said(got, "rc=0"), got)
    T.eq(T.readf(S .. "/feeder.args"), "feeder " .. CODE .. "\n")
  end
  T.eq(select(2, (T.readf(S .. "/wget.log") or ""):gsub("\n", "")), 1, "downloaded once")
  -- unpairing: on a paired box it turns sharing off; on a box that is not paired it changes nothing
  got = term(FC.removal_command())
  T.ok(said(got, "rc=0"), got); T.eq(T.readf(S .. "/off.args"), "feeder off\n")
  os.remove(S .. "/off.args")
  got = term(FC.removal_command())
  T.ok(said(got, FC.NOT_PAIRED), got); T.ok(said(got, "rc=1"), got); T.eq(T.readf(S .. "/off.args"), nil, "nothing turned off")
  clean()
end)

------------------------------------------------------------------ ap-poll.lua with via lookout, against a small server
local nixio = require "nixio"
local function sleep(s) nixio.nanosleep(math.floor(s), math.floor((s % 1) * 1e9)) end
local function wait(cond, secs) for _ = 1, (secs or 5) * 10 do if cond() then return true end; sleep(0.1) end; return false end
local function port() return 30000 + (os.time() * 17 + math.random(0, 9999)) % 20000 end
-- answers each connection with ANSWER; logs each request's head (to the blank line) on LOG, separated by a line "--"
local SERVER = [[
local nixio = require "nixio"
pcall(nixio.signal, nixio.const.SIGPIPE, "ign")
local s = nixio.socket("inet", "stream"); s:setopt("socket", "reuseaddr", 1)
assert(s:bind("127.0.0.1", tonumber(os.getenv("P")))); s:listen(8)
s:setopt("socket", "rcvtimeo", 15)
local f = io.open(os.getenv("READY"), "w"); f:write("x"); f:close()
local a = io.open(os.getenv("ANSWER"), "rb"); local d = a:read("*a"); a:close()
for _ = 1, tonumber(os.getenv("N") or "2") do
  local c = s:accept()
  if not c then break end
  c:setopt("socket", "rcvtimeo", 2)
  local got = c:recv(8192) or ""
  local l = io.open(os.getenv("LOG"), "a"); l:write(got, "\n--\n"); l:close()
  local at = 1
  while at <= #d do local n = c:send(d, at - 1, 65536); if not n then break end; at = at + n end
  c:close()
end
]]
local function server(answer, n)
  local tmp = T.tmpdir()
  local p = port()
  T.writef(tmp .. "/server.lua", SERVER); T.writef(tmp .. "/answer", answer)
  os.execute("P=" .. p .. " N=" .. (n or 2) .. " READY=" .. tmp .. "/ready ANSWER=" .. tmp .. "/answer LOG=" .. tmp .. "/log lua " .. tmp .. "/server.lua >/dev/null 2>&1 &")
  wait(function() return T.readf(tmp .. "/ready") end)
  return p, tmp
end
local function poll(tmp, p, token, cursor)
  os.execute("mkdir -p " .. tmp .. "/pass " .. tmp .. "/run")
  T.writef(tmp .. "/pass/ap-" .. ID .. ".token", (token or TOKEN) .. "\n"); os.execute("chmod 600 " .. tmp .. "/pass/ap-" .. ID .. ".token")
  T.writef(tmp .. "/job.json", json.stringify({ run = tmp .. "/run", pass_dir = tmp .. "/pass", deadline_s = 5,
    aps = { { id = ID, addr = "127.0.0.1", port = p, mac = APMAC, via = "lookout", cursor = cursor, dash = 8080 } }, neigh = { ["127.0.0.1"] = APMAC } }))
  local out = T.sh("lua " .. T.ROOT .. "/router/ap-poll.lua " .. tmp .. "/job.json 2>&1")
  return json.parse(T.readf(tmp .. "/run/ap/" .. ID .. ".json") or "null"), out
end

T.test("ap-poll.lua (via lookout): GET op=feed with the bearer from ap-<id>.token; ports and events; since from the job's cursor", function()
  if not T.readf("/.dockerenv") or T.sh("id -u"):match("^%d+") ~= "0" then T.skip("needs root in the test image (the token file is root's)") end
  local p, tmp = server("HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n" .. json.stringify(feeddoc()))
  local d, out = poll(tmp, p)
  T.ok(d, out); T.eq(d.state, "ok", tostring(d and d.why)); T.eq(d.via, "lookout"); T.eq(#d.ports, 2); T.eq(#d.events, 0, "no cursor yet")
  T.eq(d.boot, "0badf00d"); T.eq(d.seq, 3)
  T.ok(d.stations[PHONE], "its stations")
  local log = T.readf(tmp .. "/log") or ""
  T.match(log, "^GET /api/x%?op=feed&since=0&dash=8080 HTTP/1%.0\r\n")
  T.ok(log:find("Authorization: Bearer " .. TOKEN, 1, true), "the bearer")
  T.eq(out:find(TOKEN, 1, true), nil, "never printed")
  for _, f in ipairs({ ".json", ".session" }) do T.eq((T.readf(tmp .. "/run/ap/" .. ID .. f) or ""):find(TOKEN, 1, true), nil, "never written: " .. f) end
  -- (the collector took the events up to 1 before it lost the rest: it hands that cursor back)
  local d2 = poll(tmp, p, nil, { boot = "0badf00d", seq = 1 })
  T.eq(d2.state, "ok"); T.eq(#d2.events, 2)
  local second = (T.readf(tmp .. "/log") or ""):match("\n%-%-\n(GET [^\r]+)")
  T.eq(second, "GET /api/x?op=feed&since=1&boot=0badf00d&dash=8080 HTTP/1.0", "asks from the collector's cursor")
  os.execute("rm -rf " .. tmp)
end)

T.test("ap-poll.lua (via lookout): a refused token, a lookout without op=feed, a token file that is not 32 hex digits", function()
  if not T.readf("/.dockerenv") or T.sh("id -u"):match("^%d+") ~= "0" then T.skip("needs root in the test image") end
  local p, tmp = server('HTTP/1.0 401 Unauthorized\r\nContent-Type: application/json\r\n\r\n{"error":"token"}')
  local d = poll(tmp, p); T.eq(d.state, "auth"); T.eq(d.why, "token refused")
  os.execute("rm -rf " .. tmp)
  p, tmp = server('HTTP/1.0 401 Unauthorized\r\nContent-Type: application/json\r\n\r\n{"error":"key"}')
  d = poll(tmp, p); T.eq(d.state, "old")
  os.execute("rm -rf " .. tmp)
  p, tmp = server("HTTP/1.0 200 OK\r\n\r\n{}")
  d = poll(tmp, p, "a ubus password!")
  T.eq(d.state, "auth"); T.eq(d.why, "no token stored")
  T.eq(T.readf(tmp .. "/log"), nil, "nothing sent")
  os.execute("rm -rf " .. tmp)
end)

------------------------------------------------------------------ the actions
local function site(conf, o)
  o = o or {}
  local tmp = T.tmpdir()
  T.writef(tmp .. "/lookout.conf", conf)
  T.writef(tmp .. "/VERSION", "1.0.0\n")
  local H = require("lookout.actions").new({ cfg = { base = tmp, data_dir = tmp, run_dir = tmp, lan_ip = "10.0.0.1", lan_mask = "24", topology = o.topology, key_file = tmp .. "/etc/key" },
    base = tmp, data = tmp, run = tmp, pass_dir = tmp .. "/pass", ssh = false })
  return H, tmp
end
local UPSTAIRS = "config lookout 'main'\n\nconfig ap 'ap_0a0b0c0d'\n\toption id '0a0b0c0d'\n\toption name 'Upstairs'\n\toption mac '02:00:5e:00:00:0a'\n\toption address '10.0.0.2'\n\toption source 'none'\n"

T.test("ap actions (Round E): arguments checked", function()
  local C = require "lookout.commands"
  T.same({ C.validate("ap_pair", { id = "../../x" }) }, { nil, "id" }); T.eq(C.LIST.ap_pair, "lookout.actions")
  T.same({ C.validate("ap_check", { id = ID, via = "ssh" }) }, { nil, "via" })
  T.same({ C.validate("ap_check", { id = ID, via = "lookout", port = 70000 }) }, { nil, "port" })
  T.same(C.validate("ap_check", { id = ID, via = "lookout", port = 8081 }), { id = ID, via = "lookout", port = 8081 })
  T.same({ C.validate("feed_pair", { code = "$(reboot)" }) }, { nil, "code" })
  T.same(C.validate("feed_pair", { code = " " .. CODE:upper() .. "\n" }), { code = CODE })
  T.same(C.validate("feed_unpair", {}), {})
end)

T.test("ap actions (Round E): pairing keeps a 128-bit token only root reads; the command carries its hash; kept when shown again", function()
  local H, tmp = site(UPSTAIRS)
  local r = assert(H.ap_pair({ id = ID }))
  local pf = tmp .. "/pass/ap-" .. ID .. ".token"
  local tok = T.readf(pf):match("^(%x+)\n$")
  T.eq(#tok, 32); T.eq(mode(pf), 600)
  T.eq(r.code, SHA.hex(tok)); T.match(r.command, "\n\"%$L\" feeder " .. r.code .. " </dev/null\nEOF$"); T.ok(r.command:find("--version 1.0.0", 1, true))
  T.eq(r.command:find(tok, 1, true), nil, "the token is never shown")
  T.eq(T.readf(tmp .. "/lookout.conf"), UPSTAIRS, "nothing changes until Check")
  local again = H.ap_pair({ id = ID })
  T.eq(again.code, r.code, "the same pairing"); T.eq(T.readf(pf), tok .. "\n")
  -- Connect again: a new token; the old one stops working at once
  local renew = assert(H.ap_pair({ id = ID, renew = true }))
  T.ok(renew.code ~= r.code); T.eq(renew.renewed, true); T.eq(SHA.hex(T.readf(pf):match("^(%x+)")), renew.code)
  T.same({ H.ap_pair({ id = "ffffffff" }) }, { nil, "gone" })
  local H2, tmp2 = site(UPSTAIRS, { topology = "ap" })
  local r2, why = H2.ap_pair({ id = ID }); T.eq(r2, nil); T.match(why, "access point")
  os.execute("rm -rf " .. tmp .. " " .. tmp2)
end)

T.test("ap actions (Round E): Check with via switches the way cleanly (one node, the session goes); stop gives lookout's removal", function()
  local H, tmp = site(UPSTAIRS)
  T.ok(H.ap_setup({ id = ID }))
  T.ok(H.ap_check({ id = ID }))
  T.match(T.readf(tmp .. "/lookout.conf"), "option source 'ubus'")
  T.writef(tmp .. "/ap/" .. ID .. ".session", "ubus session")
  local pw = T.readf(tmp .. "/pass/ap-" .. ID .. ".pass")
  local pr = assert(H.ap_pair({ id = ID }))
  T.ok(pr.code ~= SHA.hex(pw:match("^(%x+)")), "a token of its own: never the sign-in's password")
  T.eq(T.readf(tmp .. "/pass/ap-" .. ID .. ".pass"), pw, "the sign-in's password stays (switching back keeps working)")
  local r = assert(H.ap_check({ id = ID, via = "lookout" }))
  local conf = T.readf(tmp .. "/lookout.conf")
  T.match(conf, "option source 'lookout'"); T.match(conf, "option port '8080'"); T.eq(conf:find("option user", 1, true), nil)
  T.eq(select(2, conf:gsub("config ap ", "")), 1, "the same section: one node")
  T.eq(sys.stat(tmp .. "/ap/" .. ID .. ".session"), nil, "the ubus session goes")
  local N = fresh("lookout.nodes")
  local S = require "lookout.settings"
  T.same(N.read_aps(S.sections(S.load(tmp, { backend = "file" }), "ap")),
         { { id = ID, name = "Upstairs", mac = APMAC, address = "10.0.0.2", source = "lookout", port = 8080, transport = "http" } })
  local u = assert(H.ap_unlink({ id = ID }))
  T.eq(u.removal, FC.removal_command())
  T.match(T.readf(tmp .. "/lookout.conf"), "option source 'none'"); T.eq(sys.stat(tmp .. "/pass/ap-" .. ID .. ".pass"), nil)
  T.eq(sys.stat(tmp .. "/pass/ap-" .. ID .. ".token"), nil, "the token goes too")
  T.ok(r.asked)
  os.execute("rm -rf " .. tmp)
end)

T.test("ap actions (Round E): an access point with its own dashboard pairs from its Settings; a main router refuses", function()
  local H, tmp = site("config lookout 'main'\n", { topology = "ap" })
  local r = assert(H.feed_pair({ code = CODE }))
  T.eq(r.paired, true); T.eq(T.readf(tmp .. "/etc/feed.hash"), CODE .. "\n"); T.eq(mode(tmp .. "/etc/feed.hash"), 600)
  T.ok(H.feed_unpair({})); T.eq(sys.stat(tmp .. "/etc/feed.hash"), nil)
  local H2, tmp2 = site("config lookout 'main'\n")
  T.same({ H2.feed_pair({ code = CODE }) }, { nil, "router_mode" })
  os.execute("rm -rf " .. tmp .. " " .. tmp2)
end)

------------------------------------------------------------------ joins and leaves in roaming
local function rig()
  local F = fresh("lookout.apfeed")
  local tmp = T.tmpdir()
  local R = { tmp = tmp, events = {}, clock = 0, F = F }
  F.init({ cfg = { run_dir = tmp, base = tmp } }, { on = true, run = tmp, base = tmp, pass_dir = tmp .. "/pass",
    mono = function() return R.clock end, exec = function() end,
    event = function(who, kind, text) R.events[#R.events + 1] = { who, kind, text } end })
  return R
end
local function have(F, id, name, up, stations, events)
  local a = F.state.aps[id] or {}
  F.state.aps[id] = a
  a.name, a.fails, a.polled, a.ever, a.via = name, 0, os.time(), true, "lookout"
  a.doc = { v = 1, id = id, t = os.time(), up = up, state = "ok", last_ok = up, via = "lookout", node = { uptime_s = 100 }, radios = {}, stations = stations or {} }
  a.evq = events
end
local function asta(o) local s = sta(o); s.assoc_id = 1; return s end

T.test("feeder speeds: the access point says when it read its stations; the main router measures between two answers", function()
  local f = FD.new({ boot = "0badf00d" })
  local function bytes(rx, tx, cs) return { [PHONE] = sta({ connected_s = cs or 30, rx_bytes = rx, tx_bytes = tx, tx_rate = 866e6, rx_rate = 650e6 }) } end
  local d = f:step({ t = 1000, up = 100, stations = bytes(1e6, 5e6) })
  T.eq(d.st_up, 100); T.eq(d.stations[PHONE].tx_bytes, 5e6, "its counters are shared")
  d = f:step({ t = 1005, up = 105, stations = nil })
  T.eq(d.st_up, 100, "a failed read keeps the stations and when they were read"); T.eq(d.up, 105)
  -- the main router: answers at its uptime 2000 and 2012, the access point's 100 and 112 (read at 110)
  local g = FD.new({ boot = "0badf00d" })
  local a1 = assert(FC.check(FD.answer(g:step({ t = 1000, up = 100, stations = bytes(1e6, 5e6) }), {}, 0, "0badf00d", 100), 2000, 0, "0badf00d"))
  T.eq(a1.stations[PHONE].read_at, 2000); T.eq(a1.stations[PHONE].read_ap, 100)
  local a2 = assert(FC.check(FD.answer(g:step({ t = 1010, up = 110, stations = bytes(1e6 + 1.25e6, 5e6 + 2.5e7, 40) }), {}, 0, "0badf00d", 112), 2012, 0, "0badf00d"))
  T.eq(a2.stations[PHONE].read_at, 2010, "read 2 s before it answered"); T.eq(a2.stations[PHONE].read_ap, 110)
  T.eq(a2.stations[PHONE].assoc_id, a1.stations[PHONE].assoc_id)
  local R = rig()
  local F = R.F
  local out
  for _, x in ipairs({ { a1, 2000 }, { a2, 2012 } }) do
    have(F, ID, "Upstairs", x[2], x[1].stations)
    out = F.merge(x[2], {}, { now = 3000, mac2ip = { [PHONE] = "10.0.0.77" } })
  end
  T.eq(out[PHONE].ap_down, 20e6, "25 MB in 10 s"); T.eq(out[PHONE].ap_up, 1e6)
  -- the next answer comes from the same document (written every 10 s, read every 10 s): the same
  -- reading, though it arrived a little later on this router's clock; the speed stays
  local a3 = assert(FC.check(FD.answer(g.doc, {}, 0, "0badf00d", 119), 2019.03, 0, "0badf00d"))
  T.ok(a3.stations[PHONE].read_at ~= a2.stations[PHONE].read_at); T.eq(a3.stations[PHONE].read_ap, 110)
  have(F, ID, "Upstairs", 2019.03, a3.stations)
  out = F.merge(2019.03, {}, { now = 3007, mac2ip = { [PHONE] = "10.0.0.77" } })
  T.eq(out[PHONE].ap_down, 20e6, "one reading: one sample"); T.eq(F.state.rate[ID][PHONE].ap, 110)
  -- an access point that does not say (an older lookout): the document's time; one after it is not believed
  local doc = feeddoc({ stations = { [PHONE] = sta({ rx_bytes = 1, tx_bytes = 2 }) } })
  T.eq(FC.check(doc, 2000, 0, "0badf00d").stations[PHONE].read_ap, 500)
  doc.st_up = 501
  T.eq(FC.check(doc, 2000, 0, "0badf00d").stations[PHONE].read_at, nil)
  doc.st_up = 450
  local s = FC.check(doc, 2000, 0, "0badf00d").stations[PHONE]
  T.eq(s.read_ap, 450); T.eq(s.read_at, 1950)
  T.eq(FC.check(feeddoc(), 2000, 0, "0badf00d").stations[PHONE].read_at, nil, "no counters: no read time")
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: a feeder's joins and leaves are moves at their exact times, through a hop no poll saw, and A to B and back", function()
  local R = rig()
  local F = R.F
  local IP = { [PHONE] = "10.0.0.77" }
  have(F, ID, "Upstairs", 100); have(F, ID2, "Garage", 100)
  local mine = { [PHONE] = { ifname = "wlan0", band = "5", signal = -70, connected_s = 500, inactive_ms = 100 } }
  F.merge(100, mine, { now = 1000, mac2ip = IP })
  -- off this router; onto Upstairs at 120, off it at 150, onto Garage at 152: the answers at 200 show only Garage
  have(F, ID, "Upstairs", 200, {}, { { seq = 1, mac = PHONE, ev = "join", at = 120, band = "5" }, { seq = 2, mac = PHONE, ev = "leave", at = 150, band = "5" } })
  have(F, ID2, "Garage", 200, { [PHONE] = asta({ assoc_at = 152, seen_at = 200, signal = -58 }) }, { { seq = 7, mac = PHONE, ev = "join", at = 152, band = "5" } })
  local out = F.merge(200, {}, { now = 1100, mac2ip = IP })
  T.eq(out[PHONE].node, ID2)
  local r = F.roams(PHONE)
  T.eq(#r, 2, "two moves, not one")
  T.same({ r[1][1], r[1][2], r[1][3] }, { 1020, "self", ID }, "onto Upstairs when it joined")
  T.same({ r[2][1], r[2][2], r[2][3], r[2][5] }, { 1052, ID, ID2, -58 }, "onto Garage when it joined, with its signal there")
  T.eq(F.state.aps[ID].evq, nil, "each event taken once")
  -- Garage to Upstairs and back between two polls: both answers list it on Garage again
  have(F, ID, "Upstairs", 240, {}, { { seq = 3, mac = PHONE, ev = "join", at = 212 }, { seq = 4, mac = PHONE, ev = "leave", at = 230 } })
  have(F, ID2, "Garage", 240, { [PHONE] = asta({ assoc_at = 231, seen_at = 240 }) }, { { seq = 8, mac = PHONE, ev = "leave", at = 210 }, { seq = 9, mac = PHONE, ev = "join", at = 231 } })
  F.merge(240, {}, { now = 1140, mac2ip = IP })
  r = F.roams(PHONE)
  T.eq(#r, 4, "there and back")
  T.same({ r[3][1], r[3][2], r[3][3] }, { 1112, ID2, ID }); T.same({ r[4][1], r[4][2], r[4][3] }, { 1131, ID, ID2 })
  -- a device with no address here: its events are not taken (an access point could name any MAC)
  have(F, ID, "Upstairs", 260, {}, { { seq = 5, mac = LAPTOP, ev = "join", at = 255 } })
  F.merge(260, {}, { now = 1160, mac2ip = IP })
  T.eq(F.roams(LAPTOP), nil)
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: a feeder's leave is the floor for a move to this router; a change of way drops the cursor and queue", function()
  local R = rig()
  local F = R.F
  local IP = { [PHONE] = "10.0.0.77" }
  have(F, ID, "Upstairs", 100, { [PHONE] = asta({ assoc_at = 50, seen_at = 100 }) })
  F.merge(100, {}, { now = 1000, mac2ip = IP })
  -- it left Upstairs at 140 and this router lists it with an older association (a stale count)
  have(F, ID, "Upstairs", 150, {}, { { seq = 1, mac = PHONE, ev = "leave", at = 140 } })
  F.merge(150, { [PHONE] = { ifname = "wlan0", band = "5", signal = -66, connected_s = 100, inactive_ms = 100 } }, { now = 1050, mac2ip = IP })
  local r = F.roams(PHONE)
  T.same({ r[1][1], r[1][2], r[1][3] }, { 1040, ID, "self" }, "no earlier than it left Upstairs")
  T.eq(F.node(ID, os.time()).live, nil, "a feeder sends its own joins and leaves: no live field")
  -- Check switched Upstairs to ubus: the session goes with what was queued
  os.execute("mkdir -p " .. R.tmp .. "/ap"); T.writef(R.tmp .. "/ap/" .. ID .. ".session", "{}")
  F.state.aps[ID].evq = { { seq = 2, mac = PHONE, ev = "join", at = 160 } }
  F.tick(os.time(), true, { { id = ID, name = "Upstairs", mac = APMAC, addr = "10.0.0.2", via = "ubus", user = "lookout", port = 80 } })
  T.eq(sys.stat(R.tmp .. "/ap/" .. ID .. ".session"), nil); T.eq(F.state.aps[ID].evq, nil); T.eq(F.node(ID, os.time()).via, "ubus")
  T.eq(F.node(ID, os.time()).live, "off", "read over ubus: its feed's state")
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: the feed's cursor is the collector's: kept once taken, handed to each job; none after this router restarts or the way changes", function()
  local R = rig()
  local F = R.F
  local list = { { id = ID, name = "Upstairs", mac = APMAC, addr = "10.0.0.2", how = "neigh", via = "lookout", port = 8080 } }
  local function job() return json.parse(T.readf(R.tmp .. "/ap/job.json")) end
  local n = 0
  local function answer(boot, seq)
    n = n + 1
    T.writef(R.tmp .. "/ap/" .. ID .. ".json", json.stringify({ v = 1, id = ID, state = "ok", via = "lookout", up = R.clock + 0.5, t = os.time(), last_ok = R.clock + 0.5,
      boot = boot, seq = seq, node = {}, radios = {}, stations = {}, events = {} }))
    T.writef(R.tmp .. "/ap/round." .. n, ID .. " ok\n")
  end
  R.clock = 100; F.tick(os.time(), true, list)
  T.eq(job().aps[1].cursor, nil, "none yet: its events are not taken"); T.eq(job().aps[1].dash, 8080)
  answer("0badf00d", 7)
  R.clock = 101; F.tick(os.time(), true, list)
  T.same(F.state.aps[ID].cursor, { boot = "0badf00d", seq = 7 }, "taken: the cursor moves")
  T.same(json.parse(T.readf(R.tmp .. "/ap/" .. ID .. ".cursor")), { mac = APMAC, boot = "0badf00d", seq = 7 })
  R.clock = 120; F.tick(os.time(), true, list)
  T.same(job().aps[1].cursor, { boot = "0badf00d", seq = 7 }, "the next job asks from there")
  -- the collector restarts (the run directory stays): the cursor is read back
  local F2 = fresh("lookout.apfeed")
  F2.init({ cfg = { run_dir = R.tmp, base = R.tmp } }, { on = true, run = R.tmp, base = R.tmp, pass_dir = R.tmp .. "/pass", mono = function() return R.clock end, exec = function() end })
  R.clock = 200; F2.tick(os.time(), true, list)
  T.same(job().aps[1].cursor, { boot = "0badf00d", seq = 7 }, "a collector restart loses nothing")
  -- a cursor written for another box at that id is not used
  T.writef(R.tmp .. "/ap/" .. ID .. ".cursor", json.stringify({ mac = APMAC2, boot = "0badf00d", seq = 7 }))
  local F3 = fresh("lookout.apfeed")
  F3.init({ cfg = { run_dir = R.tmp, base = R.tmp } }, { on = true, run = R.tmp, base = R.tmp, pass_dir = R.tmp .. "/pass", mono = function() return R.clock end, exec = function() end })
  R.clock = 300; F3.tick(os.time(), true, list)
  T.eq(job().aps[1].cursor, nil)
  -- the way changes and back: the cursor goes with the first change
  T.writef(R.tmp .. "/ap/" .. ID .. ".cursor", json.stringify({ mac = APMAC, boot = "0badf00d", seq = 7 }))
  local F4 = fresh("lookout.apfeed")
  F4.init({ cfg = { run_dir = R.tmp, base = R.tmp } }, { on = true, run = R.tmp, base = R.tmp, pass_dir = R.tmp .. "/pass", mono = function() return R.clock end, exec = function() end })
  R.clock = 400; F4.tick(os.time(), true, list); T.ok(job().aps[1].cursor)
  local ubus = { { id = ID, name = "Upstairs", mac = APMAC, addr = "10.0.0.2", how = "neigh", via = "ubus", user = "lookout", port = 80 } }
  F4.state.round = nil
  R.clock = 500; F4.tick(os.time(), true, ubus)
  T.eq(sys.stat(R.tmp .. "/ap/" .. ID .. ".cursor"), nil)
  F4.state.round = nil
  R.clock = 600; F4.tick(os.time(), true, list)
  T.eq(job().aps[1].cursor, nil, "back on lookout's way: no cursor, nothing replayed")
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: events at or before a device's last recorded move make no move (a replayed ring, a router that lost its cursor)", function()
  local R = rig()
  local F = R.F
  local IP = { [PHONE] = "10.0.0.77" }
  have(F, ID, "Upstairs", 100); have(F, ID2, "Garage", 100)
  F.merge(100, { [PHONE] = { ifname = "wlan0", band = "5", signal = -70, connected_s = 500, inactive_ms = 100 } }, { now = 1000, mac2ip = IP })
  have(F, ID, "Upstairs", 150, { [PHONE] = asta({ assoc_at = 150, seen_at = 150 }) }, { { seq = 1, mac = PHONE, ev = "join", at = 150 } })
  F.merge(150, {}, { now = 1050, mac2ip = IP })
  T.eq(#F.roams(PHONE), 1); T.eq(F.roams(PHONE)[1][1], 1050)
  -- Garage's ring, read again from the start: a join and leave from before that move
  have(F, ID2, "Garage", 160, {}, { { seq = 1, mac = PHONE, ev = "join", at = 120 }, { seq = 2, mac = PHONE, ev = "leave", at = 130 } })
  have(F, ID, "Upstairs", 160, { [PHONE] = asta({ assoc_at = 150, seen_at = 160 }) })
  F.merge(160, {}, { now = 1060, mac2ip = IP })
  T.eq(#F.roams(PHONE), 1, "no move back in time, no duplicate")
  os.execute("rm -rf " .. R.tmp)
end)

------------------------------------------------------------------ the endpoint, end to end (api.lua as uhttpd runs it)
local function feeder_site(o)
  o = o or {}
  local tmp = T.tmpdir()
  local base, run = tmp .. "/base", tmp .. "/run"
  os.execute("mkdir -p " .. base .. "/data " .. run .. "/feed")
  T.writef(base .. "/lookout.conf", "config lookout 'main'\n\toption profile 'generic'\n\toption role 'feeder'\n\toption run_dir '" .. run .. "'\n"
    .. (o.gateway and ("\toption gateway '" .. o.gateway .. "'\n") or ""))
  T.writef(base .. "/data/key", "k3y\n")
  T.writef(base .. "/data/feed.hash", CODE .. "\n")
  T.writef(tmp .. "/route", ROUTE)
  local f = FD.new({ boot = "0badf00d" })
  f:step({ t = os.time(), up = 100, stations = { [PHONE] = sta() } })
  T.writef(run .. "/feed.json", json.stringify(f:file()))
  return tmp, base, run
end
local function cgi(tmp, base, env)
  local e = { "LOOKOUT_BASE=" .. base, "LOOKOUT_ROUTE_FILE=" .. tmp .. "/route", "REQUEST_METHOD=GET" }
  for k, v in pairs(env) do e[#e + 1] = k .. "='" .. v .. "'" end
  local out = T.sh("env -i PATH=$PATH " .. table.concat(e, " ") .. " lua " .. T.ROOT .. "/router/api.lua 2>&1")
  return out, (out:match("^Status: (%d+)")), json.parse(out:match("\r\n\r\n(.*)$") or "null")
end

T.test("api op=feed: the right token is always answered, strangers' wrong ones never lock it out or hold a slot", function()
  local tmp, base, run = feeder_site()
  local good = { QUERY_STRING = "op=feed&since=0&dash=8099", REMOTE_ADDR = "192.168.1.1", HTTP_AUTHORIZATION = "Bearer " .. TOKEN }
  local _, st, v = cgi(tmp, base, good)
  T.eq(st, "200"); T.eq(v.v, 1); T.eq(v.boot, "0badf00d"); T.ok(v.now and v.now >= v.up, "its uptime as it answered")
  T.same(json.parse(T.readf(run .. "/feed/seen.json")).dash, 8099)
  -- a stranger on the LAN tries wrong tokens as fast as it can
  local t0 = os.time()
  local codes = {}
  for i = 1, FD.FAIL_N + 5 do
    local _, s2 = cgi(tmp, base, { QUERY_STRING = "op=feed", REMOTE_ADDR = "192.168.1.66", HTTP_AUTHORIZATION = "Bearer " .. ("%032x"):format(i) })
    codes[s2] = (codes[s2] or 0) + 1
  end
  T.eq(codes["401"], FD.FAIL_N); T.eq(codes["429"], 5, "past the cap: refused, nothing written")
  T.ok(os.time() - t0 < FD.FAIL_N, "no sleep for a wrong token")
  -- ... and the main router is still answered, at once
  _, st = cgi(tmp, base, good); T.eq(st, "200", "a valid token while strangers are over the cap")
  -- uhttpd on a dual-stack socket gives an IPv4-mapped address
  _, st = cgi(tmp, base, { QUERY_STRING = "op=feed", REMOTE_ADDR = "::ffff:192.168.1.1", HTTP_AUTHORIZATION = "Bearer " .. TOKEN }); T.eq(st, "200")
  -- not one of its networks, or a tunnel from 127.0.0.1: nothing, the token not even looked at
  _, st = cgi(tmp, base, { QUERY_STRING = "op=feed", REMOTE_ADDR = "192.168.9.1", HTTP_AUTHORIZATION = "Bearer " .. TOKEN }); T.eq(st, "404")
  _, st = cgi(tmp, base, { QUERY_STRING = "op=feed", REMOTE_ADDR = "127.0.0.1", HTTP_AUTHORIZATION = "Bearer " .. TOKEN }); T.eq(st, "404")
  -- unpaired
  os.remove(base .. "/data/feed.hash")
  _, st, v = cgi(tmp, base, good); T.eq(st, "403"); T.eq(v.error, "unpaired")
  os.execute("rm -rf " .. tmp)
end)

T.test("api in the feeder role: the one-line page's link is the main router from this box's own route and the port it named, only for the LAN", function()
  local tmp, base = feeder_site()
  cgi(tmp, base, { QUERY_STRING = "op=feed&dash=8099", REMOTE_ADDR = "192.168.1.1", HTTP_AUTHORIZATION = "Bearer " .. TOKEN })
  local _, st, v = cgi(tmp, base, { QUERY_STRING = "op=state", REMOTE_ADDR = "192.168.1.50" })
  T.eq(st, "403"); T.same(v, { error = "feeder", main = "192.168.1.1", port = 8099 })
  -- whoever read the feed last does not become the link (a copied token gives no say in it)
  cgi(tmp, base, { QUERY_STRING = "op=feed", REMOTE_ADDR = "192.168.1.66", HTTP_AUTHORIZATION = "Bearer " .. TOKEN })
  _, st, v = cgi(tmp, base, { QUERY_STRING = "op=state", REMOTE_ADDR = "192.168.1.50" })
  T.eq(v.main, "192.168.1.1")
  -- a caller from outside its networks learns nothing
  _, st, v = cgi(tmp, base, { QUERY_STRING = "op=state", REMOTE_ADDR = "127.0.0.1" })
  T.same(v, { error = "feeder" })
  os.execute("rm -rf " .. tmp)
  tmp, base = feeder_site({ gateway = "192.168.1.254" })
  _, st, v = cgi(tmp, base, { QUERY_STRING = "op=state", REMOTE_ADDR = "192.168.1.50" })
  T.eq(v.main, "192.168.1.254", "the address in its own settings first")
  os.execute("rm -rf " .. tmp)
end)

------------------------------------------------------------------ lookout feeder <code> on the wrong box
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function cli_site(conf)
  local d = T.tmpdir()
  os.execute("cp -R " .. q(T.ROOT .. "/router/lib") .. " " .. q(d .. "/lib") .. " && mkdir -p " .. q(d .. "/run") .. " " .. q(d .. "/data"))
  T.writef(d .. "/lookout.conf", conf:gsub("RUN", d .. "/run"):gsub("DATA", d .. "/data"))
  return d
end
local function cli(d, args)
  local o = T.sh("cd " .. q(d) .. " && LOOKOUT_BASE=" .. q(d) .. " lua " .. q(T.ROOT .. "/router/cli.lua") .. " " .. args .. " 2>&1; echo \"rc=$?\"")
  return (o:gsub("rc=%d+%s*$", "")), tonumber(o:match("rc=(%d+)%s*$"))
end
local MAINCONF = "config lookout 'main'\n\toption profile 'generic'\n\toption topology '%s'\n\toption run_dir 'RUN'\n\toption data_dir 'DATA'\n\nconfig setup 'setup'\n\toption state '%s'\n"
T.test("cli: lookout feeder <code> refuses a box set up as a router or with access points of its own; --force; an access point keeps its dashboard; off says how to remove it", function()
  -- the main router, set up: nothing changes
  local d = cli_site(MAINCONF:format("router", "complete"))
  local before = T.readf(d .. "/lookout.conf")
  local out, rc = cli(d, "feeder " .. CODE)
  T.eq(rc, 1, out); T.match(out, "runs lookout as a router"); T.match(out, "nothing was changed"); T.match(out, "%-%-force")
  T.eq(T.readf(d .. "/lookout.conf"), before); T.eq(sys.stat(d .. "/data/feed.hash"), nil)
  out, rc = cli(d, "feeder " .. CODE .. " --force")
  T.eq(rc, 0, out); T.match(T.readf(d .. "/lookout.conf"), "option role 'feeder'")
  os.execute("rm -rf " .. d)
  -- not set up yet, but it reads access points of its own: the main router just installed
  d = cli_site(MAINCONF:format("router", "new") .. "\nconfig ap 'ap_0a0b0c0d'\n\toption id '0a0b0c0d'\n\toption name 'Upstairs'\n\toption mac '02:00:5e:00:00:0a'\n")
  out, rc = cli(d, "feeder " .. CODE)
  T.eq(rc, 1, out); T.match(out, "1 access point of its own"); T.eq(sys.stat(d .. "/data/feed.hash"), nil)
  os.execute("rm -rf " .. d)
  -- an access point set up with its dashboard: it keeps it and also shares
  d = cli_site(MAINCONF:format("ap", "complete"))
  out, rc = cli(d, "feeder " .. CODE)
  T.eq(rc, 0, out); T.match(out, "its own dashboard stays"); T.eq(T.readf(d .. "/lookout.conf"):find("role", 1, true), nil)
  T.eq(T.readf(d .. "/data/feed.hash"), CODE .. "\n")
  os.execute("rm -rf " .. d)
  -- a fresh install on the access point (the pasted command): the feeder role
  d = cli_site(MAINCONF:format("router", "new"))
  out, rc = cli(d, "feeder " .. CODE)
  T.eq(rc, 0, out); T.match(T.readf(d .. "/lookout.conf"), "option role 'feeder'")
  out, rc = cli(d, "feeder off")
  T.eq(rc, 0, out); T.match(out, "no longer shares"); T.match(out, "%-%-uninstall")
  T.eq(T.readf(d .. "/lookout.conf"):find("role", 1, true), nil); T.eq(sys.stat(d .. "/data/feed.hash"), nil)
  os.execute("rm -rf " .. d)
end)

T.test("cli: lookout feeder <code> also refuses a box not set up yet that has an internet link of its own", function()
  T.eq(FD.wrong_box({ setup = "new", aps = 0, seen = "router" }), "wan", "the main router, just installed")
  T.eq(FD.wrong_box({ setup = "new", aps = 0, seen = "ap" }), nil, "an access point (its way out is the LAN)")
  T.eq(FD.wrong_box({ setup = "new", aps = 0 }), nil, "nothing to go by (no default route)")
  T.eq(FD.wrong_box({ setup = "complete", aps = 0, seen = "ap" }), "setup")
  T.eq(FD.wrong_box({ setup = "new", aps = 2, seen = "ap" }), "aps")
  T.eq(FD.wrong_box({ role = "feeder", setup = "new", seen = "router" }), nil, "already one")
  T.eq(FD.wrong_box({ keep = true, setup = "complete", seen = "router" }), nil, "an access point with its own dashboard")
end)

------------------------------------------------------------------ one source a node
T.test("nodes: a feeder wins over the lookout it is (one node, via lookout, its ports); a ping-only one says so", function()
  local N = fresh("lookout.nodes")
  local self = { id = "self", kind = "router", name = "gateway", self = true, source = "self", state = "ok" }
  local aps = { { id = ID, name = "Upstairs", mac = APMAC, ip4 = "10.0.0.2", state = "ok", source = "lookout", latency_ms = 2 },
                { id = ID2, name = "Garage", mac = APMAC2, ip4 = "10.0.0.3", state = "ok", source = "none" } }
  local feed = { [ID] = { state = "ok", via = "lookout", last_poll = 1000, stations = 2, radios = 1, last_ok = 999,
                          ports = { { name = "lan2", up = true, n = 1, macs = { LAPTOP } } } } }
  local out = N.merge(self, aps, {}, { t = 1000, feed = function(id) return feed[id] end })
  T.eq(#out, 3)
  T.eq(out[2].source, "feed"); T.eq(out[2].via, "lookout"); T.eq(out[2].stations, 2); T.same(out[2].ports, feed[ID].ports)
  T.eq(out[3].source, "manual"); T.eq(out[3].via, "ping")
  feed[ID] = { state = "old", via = "lookout", last_poll = 1000, why = "its lookout does not share devices yet" }
  out = N.merge(self, aps, {}, { t = 1000, feed = function(id) return feed[id] end })
  T.eq(out[2].state, "old"); T.eq(N.ubus_state("ok", { state = "old" }), "old")
end)

------------------------------------------------------------------ the feeder role
T.test("feeder role: lookoutd runs the access point probes only, writes the feed in RAM and nothing to flash", function()
  local G = require "golden"
  local fx = T.ROOT .. "/tests/fixtures/generic/jio-ap"
  local before
  local r = G.run("native", "loop", fx, { env = { LOOKOUT_TICKS = "6" }, setup = function(base, run)
    T.writef(base .. "/lookout.conf", "config lookout 'main'\n\toption profile 'generic'\n\toption role 'feeder'\n\toption run_dir '" .. run .. "'\n")
    before = T.sh("cd " .. base .. " && find . -type f | sort | xargs md5sum")
  end })
  local after = T.sh("cd " .. r.base .. " && find . -type f | sort | xargs md5sum")
  T.eq(after, before, "the base directory (flash) is untouched: " .. r.stderr)
  local f = json.parse(T.readf(r.run .. "/feed.json") or "null")
  T.ok(f and f.doc, "the feed is in RAM: " .. r.stderr)
  T.eq(f.doc.v, 1); T.eq(type(f.doc.stations), "table"); T.eq(type(f.ring), "table"); T.eq(type(f.doc.ports), "table")
  T.eq(sys.stat(r.run .. "/state.json"), nil, "no dashboard document")
  T.eq(sys.stat(r.run .. "/collector.pid"), nil, "stopped cleanly")
  for _, x in ipairs({ "hist.json", "names.json", "peers.json" }) do T.eq(sys.stat(r.base .. "/data/" .. x), nil, x) end
  G.cleanup(r)
end)
