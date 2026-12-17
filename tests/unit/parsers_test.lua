-- Parsers and small pure pieces of the split collector: the probes (on inline text and on the
-- Airtel replay fixture), apps, the DNS answer map, mDNS answers, crash dumps, the Airtel
-- vendor parsers, and the history bar roll-over. The golden test covers the whole collector;
-- these pin each parser on its own so phase 3 can move them without guessing.
local T = ...
local sys = require "lookout.sys"

-- run fn against the Airtel fixture (sys in replay mode), then switch replay off again
local function replay(fn)
  local tmp = T.tmpdir()
  os.execute("mkdir -p " .. tmp .. "/base/data " .. tmp .. "/run")
  sys.setup({ replay = T.fixture("airtel"), own = { BASE = tmp .. "/base", RUN = tmp .. "/run" } })
  local ok, err = pcall(fn, tmp)
  sys.setup({})
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end

------------------------------------------------------------------ util
T.test("util: full6, ring, rounding", function()
  local U = require "lookout.util"
  T.eq(U.full6("2404:6800::5c"), "2404:6800:0000:0000:0000:0000:0000:005c")
  T.eq(U.full6("::1"), "0000:0000:0000:0000:0000:0000:0000:0001")
  T.eq(U.full6("fe80::"), "fe80:0000:0000:0000:0000:0000:0000:0000")
  T.eq(U.full6("2001:db8:1:2:3:4:5:6"), "2001:0db8:0001:0002:0003:0004:0005:0006")
  T.eq(U.full6("192.0.2.1"), "192.0.2.1")
  local r = {}; for i = 1, 5 do U.ring(r, i, 3) end
  T.same(r, { 3, 4, 5 })
  T.eq(U.r1(1.25), 1.3); T.eq(U.r1(-0.04), 0); T.eq(U.r2(0.125), 0.13)
end)

------------------------------------------------------------------ wifi_iw
T.test("wifi_iw: iw dev info", function()
  local W = require "lookout.probes.wifi_iw"
  local info = "Interface phy1-ap0\n\tifindex 12\n\twdev 0x100000002\n\taddr 02:00:5e:00:00:01\n\tssid Example Net\n\ttype AP\n" ..
               "\twiphy 1\n\tchannel 36 (5180 MHz), width: 80 MHz, center1: 5210 MHz\n\ttxpower 23.00 dBm\n"
  T.same(W.parse_info("phy1-ap0", info), { ifname = "phy1-ap0", ssid = "Example Net", channel = 36, band = 5, width = 80, txpower = 23 })
  local i24 = "Interface wl0\n\tssid x\n\tchannel 6 (2437 MHz), width: 20 MHz, center1: 2437 MHz\n"
  T.eq(W.parse_info("wl0", i24).band, 2.4)
  T.eq(W.parse_info("wl0", i24).txpower, nil, "no txpower line")
  T.eq(W.parse_info("wl0", "Interface wl0\n\ttype managed\n"), nil, "not an AP with a channel")
end)

T.test("wifi_iw: station dump (stock iw, with connected time)", function()
  local W = require "lookout.probes.wifi_iw"
  local dump = [[
Station 02:00:5e:00:00:0a (on phy0-ap0)
	inactive time:	350 ms
	rx bytes:	1234567
	rx packets:	2000
	tx bytes:	7654321
	tx packets:	3000
	tx retries:	120
	tx failed:	2
	signal:  	-61 [-63, -64] dBm
	tx bitrate:	866.7 MBit/s VHT-MCS 9 80MHz short GI VHT-NSS 2
	rx bitrate:	650.0 MBit/s VHT-MCS 7 80MHz short GI VHT-NSS 2
	connected time:	5025 seconds
Station 02:00:5e:00:00:0b (on phy0-ap0)
	signal:  	-80 dBm
]]
  local r = { ifname = "phy0-ap0", band = 5, channel = 36, ssid = "Example Net" }
  local st = W.parse_stations(r, dump, {})
  T.same(st["02:00:5e:00:00:0a"], { mac = "02:00:5e:00:00:0a", band = 5, ifname = "phy0-ap0", channel = 36, ssid = "Example Net",
    inactive = 350, rxb = 1234567, txb = 7654321, txp = 3000, txr = 120, txf = 2, sig = -61, link_tx = 866.7, link_rx = 650, conn = 5025,
    std = "ac", nss = 2 })
  T.eq(st["02:00:5e:00:00:0b"].sig, -80)
  T.eq(st["02:00:5e:00:00:0b"].txb, nil)
end)

T.test("wifi_iw: Airtel fixture radios and stations", function()
  replay(function()
    local W = require "lookout.probes.wifi_iw"
    local rad = W.radios({ "wlan0", "wlan1", "wlan9" })
    T.eq(#rad, 2, "wlan9 does not answer")
    T.same(rad[1], { ifname = "wlan0", ssid = "ExampleNet-5G", channel = 36, band = 5, width = 160, txpower = 12 })
    T.eq(rad[2].band, 2.4)
    local st, n = W.stations(rad), 0
    for _, s in pairs(st) do n = n + 1; T.ok(s.sig and s.txb and s.rxb, "signal and byte counters"); T.eq(s.conn, nil, "Realtek iw: no connected time") end
    T.eq(n, 6)
  end)
end)

------------------------------------------------------------------ hosts_neigh
T.test("hosts_neigh: /etc/hosts, ARP filter, IPv6 neighbours", function()
  local HN = require "lookout.probes.hosts_neigh"
  local i2n, v6 = HN.parse_hosts("127.0.0.1 localhost\n# 192.168.1.9 old\n192.168.1.20 laptop laptop.lan\n2001:db8::20 laptop\n")
  T.same(i2n, { ["127.0.0.1"] = "localhost", ["192.168.1.20"] = "laptop" })
  T.same(v6, { ["2001:db8::20"] = "laptop" })
  local arp = "IP address       HW type     Flags       HW address            Mask     Device\n" ..
    "192.168.1.20     0x1         0x2         02:00:5e:00:00:20     *        br-lan\n" ..
    "192.168.1.21     0x1         0x0         00:00:00:00:00:00     *        br-lan\n" ..
    "10.0.0.5         0x1         0x2         02:00:5e:00:00:30     *        br-lan\n" ..
    "192.168.1.22     0x1         0x2         02:00:5e:00:00:22     *        eth1\n"
  local m2i, i2m = HN.parse_arp(arp, "br-lan", "^192%.168%.1%.")
  T.same(m2i, { ["02:00:5e:00:00:20"] = "192.168.1.20" }, "incomplete, off-LAN and other-interface entries dropped")
  T.same(i2m, { ["192.168.1.20"] = "02:00:5e:00:00:20" })
  local n6 = HN.parse_neigh6("2001:db8::20 lladdr 02:00:5e:00:00:20 REACHABLE\nfe80::1 FAILED\nfe80::20 lladdr 02:00:5e:00:00:20 router STALE\n")
  T.same(n6, { { "2001:db8::20", "02:00:5e:00:00:20" }, { "fe80::20", "02:00:5e:00:00:20" } })
end)

------------------------------------------------------------------ flows_procfs
T.test("flows_procfs: conntrack lines", function()
  local F = require "lookout.probes.flows_procfs"
  local l = "ipv4     2 tcp      6 7430 ESTABLISHED src=192.168.1.20 dst=203.0.113.5 sport=51000 dport=443 packets=10 bytes=1200 " ..
            "src=203.0.113.5 dst=198.51.100.7 sport=443 dport=51000 packets=12 bytes=34000 [ASSURED] mark=0 zone=0 use=2"
  T.same({ F.parse(l) }, { "tcp", "192.168.1.20", "203.0.113.5", "51000", "443", 35200 })
  local u = "ipv4     2 udp      17 20 src=192.168.1.20 dst=192.0.2.53 sport=5353 dport=53 [UNREPLIED] src=192.0.2.53 dst=192.168.1.20 sport=53 dport=5353 mark=0 use=1"
  local p, s, d, sp, dp, b = F.parse(u)
  T.eq(p, "udp"); T.eq(dp, "53"); T.eq(b, 0, "no byte counters (accounting off)")
  T.eq(select(2, F.parse("ipv4 2 unknown 0 garbage")), nil)
  replay(function()
    local n, k = 0, F.each(function() end)
    F.each(function(proto, src) n = n + 1; T.ok(proto and src) end)
    T.eq(k, 33, "lines in the fixture"); T.eq(n, 33); T.eq(F.max(), 30000)
  end)
  -- M.entry with reusable scratch table matches fresh-table parsing and clears stale fields
  local s = {}
  local e1 = F.entry(l, s)
  T.eq(e1, s)
  T.eq(e1.proto, "tcp"); T.eq(e1.src, "192.168.1.20"); T.eq(e1.dst, "203.0.113.5")
  T.eq(e1.sport, 51000); T.eq(e1.dport, 443); T.eq(e1.bytes_out, 1200); T.eq(e1.bytes_in, 34000); T.eq(e1.offloaded, false)
  local e2 = F.entry(u, s)
  T.eq(e2, s)
  T.eq(e2.proto, "udp"); T.eq(e2.dport, 53); T.eq(e2.bytes_out, nil); T.eq(e2.bytes_in, nil)
end)

------------------------------------------------------------------ net_proc / system_proc
T.test("net_proc and system_proc on the Airtel fixture", function()
  replay(function(tmp)
    local NP, SP = require "lookout.probes.net_proc", require "lookout.probes.system_proc"
    local nd = NP.netdev()
    T.same(nd.ppp111, { rx = 28210349199, tx = 9902047558, rxp = 21000101, txp = 9100221 })
    T.ok(nd.br0 and nd.wlan0 and nd.lo, "every interface")
    T.eq(NP.peer("ppp111"), "198.51.100.1"); T.eq(NP.addr("ppp111"), "100.64.0.77")
    T.eq(NP.ping("1.1.1.1"), 4.054); T.eq(NP.ping("192.0.2.99"), nil, "no answer")
    local tot, idle = SP.cpu(); T.eq(tot, 3613880); T.eq(idle, 2812402)
    local mt, ma = SP.meminfo(); T.eq(mt, 476624); T.eq(ma, 213904)
    T.eq(SP.uptime(), 400.12); T.eq(SP.loadavg(), "5.05")
    T.same(SP.df("/tmp"), { total = 238312, used = 9212, free = 229100 })
    T.same(SP.df("/nowhere"), { total = 0, used = 0, free = 0 })
    T.eq(SP.rss(nil), 0)
  end)
end)

------------------------------------------------------------------ crash_pstore
T.test("crash_pstore: panic location and signature", function()
  local CP = require "lookout.probes.crash_pstore"
  local d = "<6>[  1.0] boot\n<1>[ 4562.12] Unable to handle kernel paging request at virtual address 0000000000000010\n" ..
            "<4>[ 4562.13] pc : rtw_core_upd_txreq_ts+0x30/0x90 [rtk_wifi6]\n<0>[ 4562.20] Kernel panic - not syncing: Oops: Fatal exception\n"
  T.same(CP.last_crash(d), { fn = "rtw_core_upd_txreq_ts", module = "rtk_wifi6" })
  T.same(CP.last_crash("Internal error: Oops\npc : do_thing+0x1/0x2\n"), { fn = "do_thing", module = nil })
  T.eq(CP.last_crash("just a normal shutdown log"), nil)
  T.eq(CP.last_crash(nil), nil)
  T.eq(CP.signature(d), "[ 4562.12] Unable to handle kernel paging request at virtual address 0000000000000010" .. #d)
  T.ok(CP.signature(d) ~= CP.signature(d .. "x"), "a new dump has a new signature")
  replay(function() T.same(CP.last_crash(CP.dump()), { fn = "rtw_core_upd_txreq_ts", module = "rtk_wifi6" }) end)
end)

------------------------------------------------------------------ apps / dnsstate
T.test("apps: longest suffix wins; background hosts", function()
  local A = require "lookout.analytics.apps"
  T.eq(A.appof("tv.apple.com"), "Apple TV")
  T.eq(A.appof("www.apple.com"), "Apple")
  T.eq(A.appof("rr3---sn-abc.googlevideo.com"), "YouTube")
  T.eq(A.appof("yt3.ggpht.com"), "YouTube")
  T.eq(A.appof("mail.google.com"), "Gmail")
  T.eq(A.appof("api.netflix.net"), "Netflix")
  T.eq(A.appof("edge1.tb-cdn.pw"), "TorBox")
  T.eq(A.appof("ap.vg.ac.pvp.net"), "Riot Games")
  T.eq(A.appof("bridge.claudeusercontent.com"), "Claude")
  T.eq(A.appof("prod.t3coderelay.com"), "T3 Code")
  T.eq(A.appof("t.co"), "X")
  T.eq(A.appof("steampipe.akamaized.net"), "Steam")
  T.eq(A.appof("example.org"), nil)
  T.eq(A.is_media("ipv4-c001.oca.nflxvideo.net"), "Netflix")
  T.eq(A.is_media("www.netflix.com"), nil)
  T.eq(A.is_media("api.netflix.net"), nil)
  T.eq(A.is_media("rr3---sn-abc.googlevideo.com"), "YouTube")
  T.eq(A.is_media("eligibility-panelresearch.googlevideo.com"), nil, "non-stream googlevideo telemetry ignored")
  T.eq(A.is_media("vod-fa-aoc.tv.apple.com"), "Apple TV", "Apple TV VOD stream edge")
  T.eq(A.is_media("tv.apple.com"), nil, "bare Apple TV catalog not media")
  T.eq(A.is_media("uts-api.itunes.apple.com"), nil, "Apple TV API not media")
  T.eq(A.appof("on-hweudc-o.api.leiniao.com"), "TCL")
  T.ok(A.SYSTEM.TCL, "TCL TV telemetry is system")
  T.eq(A.is_media("www.youtube.com"), nil)
  T.eq(A.is_media("steampipe.akamaized.net"), "Steam")
  T.eq(A.is_media("edge1.tb-cdn.pw"), "TorBox")
  T.ok(A.has_media("Netflix") and A.has_media("YouTube") and A.has_media("TorBox") and not A.has_media("JioHotstar"))
  T.ok(A.background("logs.netflix.com")); T.ok(A.background("a.push.apple.com"))
  T.eq(A.background("www.netflix.com"), false)
  T.ok(A.SYSTEM.Apple and not A.SYSTEM.Netflix)
  for _, a in ipairs(A.APPMAP) do T.eq(type(a[1]), "string"); T.ok(#a[2] > 0, a[1] .. " has domains") end
end)

T.test("using + insights: live per-destination rates, media-CDN gating, and background Netflix ignored", function()
  local sys = require "lookout.sys"
  local US = require "lookout.analytics.using"
  local DNS = require "lookout.analytics.dnsstate"
  local COV = require "lookout.analytics.coverage"
  local I = require "lookout.analytics.insights"
  local dns = DNS.dns
  local saved_ip2dom, saved_old, saved_now = dns.ip2dom, dns.old, sys.now
  local tnow = 1000
  sys.now = function() return tnow end
  dns.ip2dom = {
    ["198.51.100.1"] = "www.netflix.com",
    ["198.51.100.2"] = "api.netflix.net",
    ["198.51.100.3"] = "edge.midnightignite.me",
    ["198.51.100.4"] = "cdn1.tb-cdn.pw",
    ["198.51.100.5"] = "ipv4-c001.oca.nflxvideo.net",
  }
  dns.old = {}
  local scan_rows = {}
  local fake_flows = {
    scan = function(_, fn) for _, r in ipairs(scan_rows) do fn(r) end; return #scan_rows end,
    limits = function() return { count = #scan_rows, max = 16384 } end,
  }
  local L = { cfg = { lan4 = "^192%.168%.", run_dir = "/tmp", data_dir = "/tmp", oneshot = true },
              probes = { flows = fake_flows }, mac2ip = { ["02:00:5e:00:00:99"] = "192.168.10.228" },
              ip2mac = { ["192.168.10.228"] = "02:00:5e:00:00:99" }, P = { today = {} } }
  local ok, err = pcall(function()
    COV.init(L)
    US.init(L)
    I.init(L)
    -- scan 1: baseline — Netflix control open + mirror site open
    scan_rows = {
      { proto = "tcp", src = "192.168.10.228", sport = 40001, dst = "198.51.100.1", dport = 443, bytes_out = 500, bytes_in = 1000 },
      { proto = "tcp", src = "192.168.10.228", sport = 40002, dst = "198.51.100.2", dport = 443, bytes_out = 500, bytes_in = 1000 },
    }
    US.scan({})
    local u1 = US.ct.using["192.168.10.228"]
    T.same(u1.apps, { { "Netflix", 2 } }, "netflix.net merges into Netflix")
    T.same(u1.media, {}, "control sockets do not count as media CDN")
    -- insights must NOT attribute heavy traffic to background Netflix without nflxvideo.net
    local s = { e = 4e6, sc = {}, pend = 0, gap = 0 }
    T.eq(I.pick(s, u1, {}, 990), nil, "background Netflix ignored by insights")

    -- scan 2 (+10 s): mirror pulls 40 MB while Netflix sits at 0 delta; TorBox media CDN opens
    tnow = 1010
    scan_rows = {
      { proto = "tcp", src = "192.168.10.228", sport = 40001, dst = "198.51.100.1", dport = 443, bytes_out = 500, bytes_in = 1000 },
      { proto = "tcp", src = "192.168.10.228", sport = 40002, dst = "198.51.100.2", dport = 443, bytes_out = 500, bytes_in = 1000 },
      { proto = "tcp", src = "192.168.10.228", sport = 40003, dst = "198.51.100.3", dport = 443, bytes_out = 100000, bytes_in = 40000000 },
      { proto = "tcp", src = "192.168.10.228", sport = 40004, dst = "198.51.100.4", dport = 443, bytes_out = 10000, bytes_in = 5000000 },
    }
    US.scan({})
    local u2 = US.ct.using["192.168.10.228"]
    T.same(u2.media, { "TorBox" }, "only TorBox has an open media CDN flow")
    T.same(u2.fresh, { { "TorBox", "app" }, { "midnightignite.me", "site" } }, "newly opened flows tracked")
    local r = US.ct.urates["192.168.10.228"]
    T.eq(r[1][1], "midnightignite.me"); T.eq(r[1][2], "site"); T.eq(r[1][3], 32000000)
    T.eq(r[2][1], "TorBox"); T.eq(r[2][2], "app"); T.eq(r[2][3], 4000000)
    T.eq(#r, 2, "idle Netflix (0 delta) omitted from live rates")

    -- scan 3: real Netflix media CDN opens -> media includes Netflix and insights accepts it
    tnow = 1020
    scan_rows = {
      { proto = "tcp", src = "192.168.10.228", sport = 40005, dst = "198.51.100.5", dport = 443, bytes_out = 5000, bytes_in = 10000000 },
      { proto = "tcp", src = "192.168.10.228", sport = 40001, dst = "198.51.100.1", dport = 443, bytes_out = 500, bytes_in = 1000 },
      { proto = "udp", src = "2401:4900:1c68:55d5:0000:0000:0000:0002", sport = 50000, dst = "fde3:361d:90e0:0000:0000:0000:0000:0001", dport = 53, bytes_out = 100, bytes_in = 200 },
    }
    US.scan({ ["2401:4900:1c68:55d5:0000:0000:0000:0002"] = "192.168.10.228" })
    local u3 = US.ct.using["192.168.10.228"]
    T.same(u3.media, { "Netflix" })
    T.eq(I.pick({ e = 2e6, sc = {}, pend = 0, gap = 0 }, u3, {}, 1010), "Netflix")
    for _, fl in ipairs(US.ct.byip["192.168.10.228"] or {}) do
      T.ok(not fl[1]:match("^fde3:"), "local ULA IPv6 destination excluded from internet flows")
    end

    -- scan 4: Netflix video ends (only control socket remains) while s.cur == "Netflix" -> insights drops sticky cur
    tnow = 1030
    scan_rows = {
      { proto = "tcp", src = "192.168.10.228", sport = 40001, dst = "198.51.100.1", dport = 443, bytes_out = 500, bytes_in = 1000 },
    }
    US.scan({})
    T.eq(#US.ct.dl["192.168.10.228"], 1, "no stale map entries when the list shrinks")
    local u4 = US.ct.using["192.168.10.228"]
    T.eq(I.pick({ e = 4e6, cur = "Netflix", sc = {}, pend = 0, gap = 0 }, u4, {}, 1020), nil, "sticky cur cleared when media CDN closes")

    -- scan 5: /proc/net/nf_conntrack seq_file skip: 40 MB mirror flow skipped on scan 3+4 reappears with 41 MB -> delta is 1 MB, not 41 MB
    tnow = 1040
    local feed_before = #US.ct.feed
    scan_rows = {
      { proto = "tcp", src = "192.168.10.228", sport = 40003, dst = "198.51.100.3", dport = 443, bytes_out = 100000, bytes_in = 41000000 },
    }
    US.scan({})
    T.eq(US.ct.dbytes["192.168.10.228"].down, 1000000, "skipped established flow does not re-count its lifetime bytes")
    T.eq(#US.ct.feed, feed_before, "skipped established flow does not spam live feed")
    -- The seen window expires before byte baselines. Keep a second
    -- flow active so this is not treated as the initial scan.
    local row = scan_rows[1]
    local control = { proto = "tcp", src = row.src, sport = 40006, dst = "198.51.100.1", dport = 443 }
    L.geo_enabled, scan_rows, tnow = false, { control }, 1101
    US.scan({})
    feed_before = #US.ct.feed
    tnow, row.bytes_in, scan_rows = 1102, 42000000, { row }
    US.scan({})
    T.eq(next(US.ct.dl), nil)
    T.eq(#US.ct.feed, feed_before + 1)
    T.eq(US.ct.dbytes[row.src].down, 1000000)
    tnow, scan_rows = 1223, {}
    US.scan({})
    T.eq(next(US.ct.seen), nil, "byte baselines expired")
    tnow, row.dst, scan_rows = 1224, "203.0.113.81", { row }
    US.scan({})
    T.eq(US.ct.using[row.src].ips, 1)
    L.geo_enabled = true
    US.scan({})
    T.same(US.ct.dl[row.src], { { row.dst, row.dst } }, "map enabled after a reload")
  end)
  dns.ip2dom, dns.old, sys.now = saved_ip2dom, saved_old, saved_now
  if not ok then error(err, 0) end
end)

T.test("dnsstate: answers name addresses through CNAME chains", function()
  local dns = require("lookout.analytics.dnsstate").dns
  local saved = { ip2dom = dns.ip2dom, old = dns.old, ndom = dns.ndom, cn = dns.cn, cnip = dns.cnip }
  dns.ip2dom, dns.old, dns.ndom, dns.cn, dns.cnip = {}, {}, 0, nil, false
  local ok, err = pcall(function()
    -- "reply www.netflix.com is <CNAME>" then the CDN name's addresses: they belong to netflix
    dns.put("www.netflix.com", "<CNAME>"); dns.put("cdn.example.net", "<CNAME>")
    dns.put("cdn.example.net", "203.0.113.10"); dns.put("cdn.example.net", "2001:db8::a")
    T.eq(dns.name("203.0.113.10"), "www.netflix.com")
    T.eq(dns.name("2001:0db8:0000:0000:0000:0000:0000:000a"), "www.netflix.com", "IPv6 stored in full form")
    -- an unknown name never takes an address that belongs to an app
    dns.cn = nil; dns.put("tracker.example.org", "203.0.113.10")
    T.eq(dns.name("203.0.113.10"), "www.netflix.com")
    dns.put("x.example.org", "NXDOMAIN"); T.eq(dns.name("NXDOMAIN"), nil, "not an address")
    -- the older generation still answers, and is promoted
    dns.old["198.51.100.9"] = "old.example.com"
    T.eq(dns.name("198.51.100.9"), "old.example.com"); T.eq(dns.ip2dom["198.51.100.9"], "old.example.com")
  end)
  for k, v in pairs(saved) do dns[k] = v end
  if not ok then error(err, 0) end
end)

------------------------------------------------------------------ mdns
T.test("mdns: AirPlay PTR + TXT answer", function()
  local MD = require "lookout.analytics.mdns"
  local function name(n) local o = {}; for p in n:gmatch("[^%.]+") do o[#o + 1] = string.char(#p) .. p end; return table.concat(o) .. "\0" end
  local function u16(v) return string.char(math.floor(v / 256), v % 256) end
  local function rr(nm, ty, rdata) return nm .. u16(ty) .. u16(1) .. "\0\0\0\120" .. u16(#rdata) .. rdata end
  local inst = name("Living Room._airplay._tcp.local")
  local txt = string.char(#"model=AppleTV14,1") .. "model=AppleTV14,1" .. string.char(#"srcvers=1") .. "srcvers=1"
  local function packet(...)
    return "\0\0\132\0" .. u16(0) .. u16(select("#", ...)) .. u16(0) .. u16(0) .. table.concat({ ... })
  end
  local service = rr(name("_airplay._tcp.local"), 12, inst)
  local model = rr(inst, 16, txt)
  local ip = "192.0.2.77"
  local ok, err = pcall(function()
    MD.parse(packet(service, model:sub(1, -2)), ip)
    T.same(MD.info(ip), { n = "Living Room", s = { "airplay" } }, "truncated record keeps earlier service")
    MD.state.byip[ip] = nil
    MD.parse(packet(service, rr(inst, 16, "\20fn=bad"), model), ip)
    T.same(MD.info(ip), { n = "Living Room", m = "AppleTV14,1", s = { "airplay" } }, "skip malformed TXT field and continue")
    MD.state.byip[ip] = nil
    MD.parse(packet(service, model), ip)
    T.same(MD.info(ip), { n = "Living Room", m = "AppleTV14,1", s = { "airplay" } })
    local hap = name("Desk._hap._tcp.local")
    MD.parse(packet(rr(name("_hap._tcp.local"), 12, hap), rr(hap, 16, "\4ci=5"), rr(inst, 16, "\5ci=17")), ip)
    T.eq(MD.info(ip).category, 5, "only an accessory's own service supplies its category")
    T.eq(MD.info("192.0.2.78"), nil)
    MD.parse("\0\0\132\0\0\0\0\1\0\0\0\0\192\12\0\12", "192.0.2.79")   -- pointer loop: ignored, no crash
    T.eq(MD.info("192.0.2.79"), nil)
  end)
  MD.state.byip[ip] = nil
  if not ok then error(err, 0) end
end)


T.test("mDNS: only matching local address records supply a name, never another host's records", function()
  local MD = require "lookout.analytics.mdns"
  local ID = require "lookout.analytics.identity"
  local mac, ip = "02:00:5e:00:00:77", "192.0.2.77"
  local L = { cfg = { data_dir = T.tmpdir(), lan = "br-lan" }, P = {}, ip2mac = { [ip] = mac } }
  local function name(n) return (n:gsub("([^.]+)%.?", function(p) return string.char(#p) .. p end)) .. "\0" end
  local function packet(n, ty, rdata)
    return "\0\0\132\0\0\0\0\1\0\0\0\0" .. name(n) .. string.char(0, ty) .. "\0\1\0\0\0\120" .. string.char(0, #rdata) .. rdata
  end
  MD.init(L)
  local function read()
    local d = { mac = mac }; ID.fill(L, d, 100); return d
  end
  MD.parse(packet("Other.local", 1, string.char(192, 0, 2, 78)), ip, mac, 100)
  MD.parse(packet("78.2.0.192.in-addr.arpa", 12, name("Other.local")), ip, mac, 100)
  MD.parse(packet("aabbee11bbcc.local", 1, string.char(192, 0, 2, 77)), ip, mac, 100)
  T.eq(read().host, nil)
  MD.parse(packet("Kitchen-iPad.local", 1, string.char(192, 0, 2, 77)), ip, mac, 100)
  T.eq(read().host, "Kitchen-iPad")
  MD.parse(packet("77.2.0.192.in-addr.arpa", 12, name("Kitchen-Tablet.local")), ip, mac, 100)
  T.eq(read().host, "Kitchen-Tablet")
  MD.parse(packet("_airplay._tcp.local", 12, name("Living Room._airplay._tcp.local")), ip, mac, 100)
  MD.parse(packet("Living Room._airplay._tcp.local", 16, "\14model=iPad14,3"), ip, mac, 100)
  T.eq(read().mdns.name, "Living Room")
  T.eq(read().mdns.model, "iPad14,3")
  MD.parse(packet("_hap._tcp.local", 12, name("Living Room._hap._tcp.local")), ip, mac, 100)
  MD.parse(packet("Living Room._hap._tcp.local", 16, "\4ci=5"), ip, mac, 100)
  T.eq(MD.info(ip).category, 5, "separate accessory PTR and TXT answers combine")
  T.eq(read().mdns.category, 5, "the MAC cache retains a separately announced category")
  local other = "02:00:5e:00:00:78"
  L.ip2mac[ip] = other
  local sock, last = MD.state.sock, MD.state.last
  MD.state.sock, MD.state.last = { recvfrom = function() end }, 101
  MD.tick(101)
  MD.state.sock, MD.state.last = sock, last
  T.eq(MD.info(ip), nil)
  local d = { mac = other, ip4 = ip }; ID.fill(L, d, 101)
  T.eq(d.mdns, nil); T.eq(d.host, nil)
  T.eq(read().mdns.name, "Living Room")
  MD.parse(packet("_ipp._tcp.local", 12, name("Office._ipp._tcp.local")), ip, mac, 102)
  T.same(MD.info(ip).s, { "printer" })
  MD.parse(packet("New._airplay._tcp.local", 16, "\16model=iPhone15,2"), ip, mac, 103)
  T.eq(MD.info(ip).m, "iPhone15,2")
  T.same(MD.info(ip).s, {}, "a model change cannot import services from the previous live record")
  ID.forget(L, mac)
end)

T.test("mDNS: bounded reverse questions rotate only through unnamed neighbours on the main LAN", function()
  local MD = require "lookout.analytics.mdns"
  local L = { cfg = { lan = "br-lan" }, ip2mac = {}, mac2ip = {}, mac2dev = {}, names = {}, privacy = {}, lease_names = {} }
  for i = 1, 14 do
    local ip = "192.0.2." .. i
    L.ip2mac[ip], L.mac2ip[i], L.mac2dev[i] = i, ip, "br-lan"
  end
  L.names[1], L.privacy[2], L.lease_names[3], L.mac2dev[4], L.ip2mac["192.0.2.5"] = "Manual", true, "Known", "guest", 20
  local first, cursor = MD.reverse_questions(L)
  local second = MD.reverse_questions(L, cursor)
  T.eq(#first, 8)
  local found = {}
  for _, list in ipairs({ first, second }) do for _, v in ipairs(list) do found[v] = true end end
  for i = 1, 14 do T.eq(not not found[i .. ".2.0.192.in-addr.arpa"], i > 5) end
end)

------------------------------------------------------------------ vendor/airtel parsers
T.test("airtel rebootlog and ccctest parsers", function()
  replay(function()
    local RL = require "lookout.vendor.airtel.rebootlog"
    local l = RL.reboots()
    T.ok(#l >= 5, "fixture restarts")
    local prev = 0
    for _, e in ipairs(l) do T.ok(type(e[1]) == "number" and e[1] >= prev, "times in order"); prev = e[1]; T.ok(e[2][1] and e[2][2]) end
    T.same(l[1][2], RL.REASONS.POWER_REBOOT)
    T.same(l[4][2], RL.REASONS.TR369_EVENT_REBOOT, "reason from the second column")
    local x = RL.parse("WEIRD_REBOOT N/A 2026-12-01T00:00:00\nnot a line\n")
    T.eq(#x, 1); T.same(x[1][2], { "reboot", "Router restarted (WEIRD_REBOOT)." })
    local SG = require "lookout.vendor.airtel.sshguard"
    local r = SG.parse_ccc(sys.run("ccctest -f " .. sys.own.RUN .. "/guard.ccc 2>&1"))
    T.eq(r.SoftwareVersion, "AOT5222ZY_V1.0.9")
    T.same(SG.parse_ccc("GET X: failed\n"), {})
  end)
  local K = require "lookout.vendor.airtel.klog"
  T.eq(K.disconnect_mac("RTW: OnDisassoc, ta=02:00:5e:10:00:06, reason: 8"), "02:00:5e:10:00:06")
  T.eq(K.disconnect_mac("RTW: setmib ok"), nil)
end)

------------------------------------------------------------------ blackbox
T.test("blackbox: the file from before a reboot is kept, whatever the reason", function()
  local tmp = T.tmpdir()
  local BX = require "lookout.analytics.blackbox"
  local ok, err = pcall(function()
    BX.init({ cfg = { data_dir = tmp }, P = {}, names = {} })
    T.eq(BX.keep_prev(1000), nil)   -- no file yet
    local raw = sys.json.stringify({ saved = 900, snaps = { { 890, { { "aa:bb:cc:dd:ee:01", "5", -82, 4000 } } } }, klog = {} })
    sys.writef(tmp .. "/blackbox.json", raw)
    T.eq(BX.keep_prev(800), nil)    -- written after this boot: a collector restart, not a reboot
    T.eq(sys.readf(tmp .. "/blackbox-prev.json"), nil)
    local bb = BX.keep_prev(1000)
    T.eq(bb.saved, 900)
    T.eq(sys.readf(tmp .. "/blackbox-prev.json"), raw)
    T.match(BX.summary(bb), "^ Just before: aa:bb:cc:dd:ee:01 at %-82 dBm, quiet for 4 s%.$")
  end)
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

------------------------------------------------------------------ history
T.test("history: a finished minute becomes a bar", function()
  local tmp = T.tmpdir()
  sys.setup({})
  local ok, err = pcall(function()
    local L = { cfg = { run_dir = tmp, data_dir = tmp, base = tmp, oneshot = true } }
    require("lookout.sync.queue").init(L)
    local H = require "lookout.analytics.history"
    L.P = H.load(tmp)
    require("lookout.analytics.insights").init(L)
    T.same(L.P.h1, { d = {}, u = {}, w = {}, c = {} }, "fresh history")
    local s = H.acc.h1.start
    H.tick(s + 10, 3.75e6, 0.75e6, 0, 4)
    H.tick(s + 20, 3.75e6, 0.75e6, 1.5e6, 6)
    T.eq(#L.P.h1.d, 0, "bar still filling")
    T.eq(H.totals(s + 20).h1.rx, 7.5e6, "the filling bar counts in the totals")
    H.tick(s + 70, 0, 0, 0, 0)
    T.same(L.P.h1.d, { 1 }, "7.5 MB in a minute = 1 Mbit/s")
    T.same(L.P.h1.u, { 0.2 }); T.same(L.P.h1.w, { 0.2 }); T.same(L.P.h1.c, { 5 }, "mean connection count")
    T.same(L.P.hb.h1.r, { 7500000 }); T.eq(H.acc.h1.start, s + 60)
    T.eq(H.totals(s + 70).h1.rx, 7.5e6)
  end)
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

T.test("history: restarts keep the in-progress 6h bar and flush finished ones", function()
  local tmp = T.tmpdir()
  local t0 = 1770000000 - (1770000000 % 21600) + 1800   -- 30 min into a 6 h bar
  local clock = t0
  sys.setup({})
  local orig_now = sys.now; sys.now = function() return clock end
  local ok, err = pcall(function()
    local L = { cfg = { run_dir = tmp, data_dir = tmp, base = tmp, oneshot = true } }
    require("lookout.sync.queue").init(L)
    local H = require "lookout.analytics.history"
    L.P = H.load(tmp)
    require("lookout.analytics.insights").init(L)
    -- 3 hours of traffic (3 finished w1 bars, 0 finished m1 bars yet)
    for hr = 0, 2 do
      clock = t0 + hr * 3600 + 60
      H.tick(clock, 1e9, 2e8, 5e8, 10)
    end
    clock = t0 + 3 * 3600 + 60
    H.tick(clock, 5e8, 1e8, 2e8, 8)
    sys.writef(tmp .. "/hist.json", sys.json.stringify(L.P))

    -- restart within the same 6 h bar: m1 must keep all 3.5 GB rx
    clock = clock + 120
    L.P = H.load(tmp)
    local tot = H.totals(clock)
    T.eq(tot.m1.rx, 3.5e9, "m1 keeps bytes across same-bucket restart")
    T.eq(tot.m1.tx, 7e8, "m1 keeps tx bytes across same-bucket restart")
    T.eq(tot.m1.rx, tot.w1.rx, "30-day total matches 7-day total")

    -- restart after the 6 h boundary passed while down: finished bar is flushed, not dropped
    sys.writef(tmp .. "/hist.json", sys.json.stringify(L.P))
    clock = t0 + 21600 + 300
    L.P = H.load(tmp)
    T.eq(#L.P.m1.d, 1, "finished 6 h bar flushed on startup")
    T.eq(L.P.hb.m1.r[1], 3.5e9, "flushed 6 h bar keeps exact bytes")
    T.eq(H.totals(clock).m1.rx, 3.5e9, "30-day total survives cross-boundary restart")
  end)
  sys.now = orig_now
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

T.test("history: upgrading an undercounted hist.json repairs m1 from w1 exact bytes", function()
  local tmp = T.tmpdir()
  local base = 1770000000 - (1770000000 % 21600)
  local clock = base + 2 * 3600 + 300   -- 2 hours into current 6 h bar
  sys.setup({})
  local orig_now = sys.now; sys.now = function() return clock end
  local ok, err = pcall(function()
    -- 14 hourly w1 bars (12 in two completed 6h windows + 2 in current 6h window),
    -- while legacy m1 lost half its bytes across restarts and has no P.acc
    local wd, wu, ww, wc, wr, wt, whw = {}, {}, {}, {}, {}, {}, {}
    for i = 1, 14 do
      wd[i], wu[i], ww[i], wc[i] = 2.2, 0.4, 1.0, 12
      wr[i], wt[i], whw[i] = 1e9, 2e8, 5e8
    end
    local legacy = {
      h1 = { d = {}, u = {}, w = {}, c = {} },
      d1 = { d = {}, u = {}, w = {}, c = {} },
      w1 = { d = wd, u = wu, w = ww, c = wc },
      m1 = { d = { 1.1, 1.1 }, u = { 0.2, 0.2 }, w = { 0.5, 0.5 }, c = { 12, 12 } },
      hb = {
        h1 = { r = {}, t = {}, w = {} },
        d1 = { r = {}, t = {}, w = {} },
        w1 = { r = wr, t = wt, w = whw },
        m1 = { r = { 3e9, 3e9 }, t = { 6e8, 6e8 }, w = { 1.5e9, 1.5e9 } },
      },
      -- file evidence that the legacy collector was alive in the hour just closed and in the
      -- current one: only then can w1's newest bar be anchored to the clock
      seen = { aa = base + 2 * 3600 + 10 },
      events = { { base + 2 * 3600 - 60, "aa:bb:cc:dd:ee:ff", "device", "seen" } },
    }
    sys.writef(tmp .. "/hist.json", sys.json.stringify(legacy))
    local L = { cfg = { run_dir = tmp, data_dir = tmp, base = tmp, oneshot = true } }
    require("lookout.sync.queue").init(L)
    local H = require "lookout.analytics.history"
    L.P = H.load(tmp)
    local tot = H.totals(clock)
    T.eq(tot.w1.rx, 14e9, "w1 has 14 GB")
    T.eq(tot.m1.rx, 14e9, "repaired m1 matches w1 exact bytes")
    T.eq(tot.m1.tx, 2.8e9, "repaired m1 tx matches w1 exact bytes")
    T.eq(#L.P.hb.m1.r, 2, "repaired m1 writes exact hb entries")
    T.eq(H.acc.m1.rx, 2e9, "current 6 h bar seeded from trailing 2 w1 hours")
  end)
  sys.now = orig_now
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

T.test("history: NTP clock jump on empty accumulator does not push a phantom bar", function()
  local tmp = T.tmpdir()
  local clock = 1700000000
  sys.setup({})
  local orig_now = sys.now; sys.now = function() return clock end
  local ok, err = pcall(function()
    local L = { cfg = { run_dir = tmp, data_dir = tmp, base = tmp, oneshot = true } }
    require("lookout.sync.queue").init(L)
    local H = require "lookout.analytics.history"
    L.P = H.load(tmp)
    require("lookout.analytics.insights").init(L)
    -- clock jumps forward by 1 year before any traffic ticks
    clock = 1770000100
    H.tick(clock, 1e6, 2e5, 0, 5)
    T.eq(#L.P.m1.d, 0, "no phantom empty 6 h bar")
    T.eq(#L.P.w1.d, 0, "no phantom empty 1 h bar")
    T.eq(H.totals(clock).m1.rx, 1e6, "real traffic still counted")
  end)
  sys.now = orig_now
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

T.test("history: an upgrade without clock evidence keeps saved m1 bars as they are", function()
  local tmp = T.tmpdir()
  local base = 1770000000 - (1770000000 % 21600)
  local clock = base + 2 * 3600 + 300
  sys.setup({})
  local orig_now = sys.now; sys.now = function() return clock end
  local ok, err = pcall(function()
    -- same undercounted legacy file but nothing in it proves when the old collector was last
    -- alive: w1's bars cannot be anchored, so no bytes may be moved or dropped
    local wd, wu, ww, wc, wr, wt, whw = {}, {}, {}, {}, {}, {}, {}
    for i = 1, 14 do
      wd[i], wu[i], ww[i], wc[i] = 2.2, 0.4, 1.0, 12
      wr[i], wt[i], whw[i] = 1e9, 2e8, 5e8
    end
    local legacy = {
      h1 = { d = {}, u = {}, w = {}, c = {} },
      d1 = { d = {}, u = {}, w = {}, c = {} },
      w1 = { d = wd, u = wu, w = ww, c = wc },
      m1 = { d = { 1.1, 1.1 }, u = { 0.2, 0.2 }, w = { 0.5, 0.5 }, c = { 12, 12 } },
      hb = {
        h1 = { r = {}, t = {}, w = {} },
        d1 = { r = {}, t = {}, w = {} },
        w1 = { r = wr, t = wt, w = whw },
        m1 = { r = { 3e9, 3e9 }, t = { 6e8, 6e8 }, w = { 1.5e9, 1.5e9 } },
      },
    }
    sys.writef(tmp .. "/hist.json", sys.json.stringify(legacy))
    local L = { cfg = { run_dir = tmp, data_dir = tmp, base = tmp, oneshot = true } }
    require("lookout.sync.queue").init(L)
    local H = require "lookout.analytics.history"
    L.P = H.load(tmp)
    T.same(L.P.hb.m1.r, { 3e9, 3e9 }, "m1 bars kept when w1 cannot be anchored")
    T.eq(#L.P.m1.d, 2, "no monthly bar dropped")
    T.eq(H.acc.m1.rx, 0, "the open 6 h bar is not seeded from unanchored hours")
  end)
  sys.now = orig_now
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

T.test("history: a rebuild never drops a saved monthly bar with more bytes", function()
  local tmp = T.tmpdir()
  local base = 1770000000 - (1770000000 % 21600)
  local clock = base + 2 * 3600 + 300
  sys.setup({})
  local orig_now = sys.now; sys.now = function() return clock end
  local ok, err = pcall(function()
    -- anchored w1 (evidence present), but its newest saved 6 h window holds more than w1's
    -- bars could rebuild, as after a gap: the saved bar keeps its bytes
    local wd, wu, ww, wc, wr, wt, whw = {}, {}, {}, {}, {}, {}, {}
    for i = 1, 14 do
      wd[i], wu[i], ww[i], wc[i] = 2.2, 0.4, 1.0, 12
      wr[i], wt[i], whw[i] = 1e9, 2e8, 5e8
    end
    local legacy = {
      h1 = { d = {}, u = {}, w = {}, c = {} },
      d1 = { d = {}, u = {}, w = {}, c = {} },
      w1 = { d = wd, u = wu, w = ww, c = wc },
      m1 = { d = { 1.1, 8.8 }, u = { 0.2, 1.6 }, w = { 0.5, 4.4 }, c = { 12, 12 } },
      hb = {
        h1 = { r = {}, t = {}, w = {} },
        d1 = { r = {}, t = {}, w = {} },
        w1 = { r = wr, t = wt, w = whw },
        m1 = { r = { 3e9, 9e9 }, t = { 6e8, 1.8e9 }, w = { 1.5e9, 4.5e9 } },
      },
      seen = { aa = base + 2 * 3600 + 10 },
      events = { { base + 2 * 3600 - 60, "aa:bb:cc:dd:ee:ff", "device", "seen" } },
    }
    sys.writef(tmp .. "/hist.json", sys.json.stringify(legacy))
    local L = { cfg = { run_dir = tmp, data_dir = tmp, base = tmp, oneshot = true } }
    require("lookout.sync.queue").init(L)
    local H = require "lookout.analytics.history"
    L.P = H.load(tmp)
    -- rebuilt 6 h bars hold 6 x (1e9 + 2e8) = 7.2e9 < the saved 9e9 + 1.8e9
    T.eq(L.P.hb.m1.r[2], 9e9, "fuller saved bar kept")
    T.eq(#L.P.m1.d, 2, "no bar dropped under the rebuilt tail")
    T.eq(H.acc.m1.rx, 2e9, "the open 6 h bar still picks up the trailing w1 hours")
  end)
  sys.now = orig_now
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

T.test("history: a saved bar that looks future-dated survives a clock-behind boot", function()
  local tmp = T.tmpdir()
  local base = 1770000000 - (1770000000 % 3600)
  local clock = base
  sys.setup({})
  local orig_now = sys.now; sys.now = function() return clock end
  local ok, err = pcall(function()
    -- saved on a clean stop; this boot's clock is an hour behind the saved 1 h bar
    sys.writef(tmp .. "/hist.json", sys.json.stringify({
      acc = { w1 = { start = base + 3600, rx = 4e9, tx = 5e8, w = 1e9, c = 30, cn = 3 } },
    }))
    local L = { cfg = { run_dir = tmp, data_dir = tmp, base = tmp, oneshot = true } }
    require("lookout.sync.queue").init(L)
    local H = require "lookout.analytics.history"
    L.P = H.load(tmp)
    T.eq(H.acc.w1.rx, 0, "live bar starts empty")
    T.eq(L.P.accf.w1.rx, 4e9, "the saved bar is held, not dropped")
    clock = base + 60
    H.tick(clock, 1e6, 0, 0, 5)
    T.eq(L.P.accf.w1.rx, 4e9, "still held while its window is future")
    -- the clock catches up into the saved window: the bytes merge instead of restarting at 0
    clock = base + 3600 + 30
    H.tick(clock, 1e6, 0, 0, 5)
    T.eq(H.acc.w1.rx, 4e9 + 1e6, "saved bytes merge once the clock reaches the window")
    T.eq(L.P.accf.w1, nil, "pending entry cleared")
  end)
  sys.now = orig_now
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

T.test("history: a rebuild that keeps half the saved bars adds only the bars it dropped", function()
  local tmp = T.tmpdir()
  local base = 1770000000 - (1770000000 % 21600)
  local clock = base + 300   -- at a 6 h boundary: nothing of the open bar to seed
  sys.setup({})
  local orig_now = sys.now; sys.now = function() return clock end
  local ok, err = pcall(function()
    -- saved m1 {1,5,1,1} GB vs rebuilt tail {4,3,3} GB: the two newest replacements pass,
    -- the 4 GB rebuilt bar fails against the saved 5 GB and must not be appended either
    local wd, wu, ww, wc, wr, wt, whw = {}, {}, {}, {}, {}, {}, {}
    for i = 1, 18 do wd[i], wu[i], ww[i], wc[i], wr[i], wt[i], whw[i] = 0, 0, 0, 0, 0, 0, 0 end
    wr[1], wr[7], wr[13] = 4e9, 3e9, 3e9
    local legacy = {
      h1 = { d = {}, u = {}, w = {}, c = {} },
      d1 = { d = {}, u = {}, w = {}, c = {} },
      w1 = { d = wd, u = wu, w = ww, c = wc },
      m1 = { d = { 1.1, 8.8, 1.1, 1.1 }, u = { 0.2, 1.6, 0.2, 0.2 }, w = { 0.5, 4.4, 0.5, 0.5 }, c = { 12, 12, 12, 12 } },
      hb = {
        h1 = { r = {}, t = {}, w = {} },
        d1 = { r = {}, t = {}, w = {} },
        w1 = { r = wr, t = wt, w = whw },
        m1 = { r = { 1e9, 5e9, 1e9, 1e9 }, t = { 0, 0, 0, 0 }, w = { 0, 0, 0, 0 } },
      },
      seen = { aa = base + 10 },
      events = { { base - 60, "aa:bb:cc:dd:ee:ff", "device", "seen" } },
    }
    sys.writef(tmp .. "/hist.json", sys.json.stringify(legacy))
    local L = { cfg = { run_dir = tmp, data_dir = tmp, base = tmp, oneshot = true } }
    require("lookout.sync.queue").init(L)
    local H = require "lookout.analytics.history"
    L.P = H.load(tmp)
    T.same(L.P.hb.m1.r, { 1e9, 5e9, 3e9, 3e9 }, "only the two newest rebuilt bars replace saved ones")
    T.eq(#L.P.m1.d, 4, "no extra rebuilt bar appended next to saved bars")
  end)
  sys.now = orig_now
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)
