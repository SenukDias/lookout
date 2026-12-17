-- Phase 5 probes (stock OpenWrt): the pure parsers on fixture text, and each probe's detect()/new()
-- in replay against tests/fixtures/generic/ — jio-pppoe and jio-ap (synthetic, shaped like the
-- JioRouter JIDU6101 on 25.12.6), container-25.12.6 / container-24.10.4 (real netifd, fw4,
-- dnsmasq, odhcpd output from dev/fixtures/container-lab.sh), wan-kinds/ and text/.
local T = ...
local sys = require "lookout.sys"
local json = require "luci.jsonc"
local G = "generic/"

local function replay(fixture, fn)
  local tmp = T.tmpdir()
  sys.setup({ replay = T.fixture(fixture), own = { RUN = tmp } })
  local ok, err = pcall(fn, tmp)
  sys.setup({})
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end
local function text(rel) return assert(T.readf(T.fixture(G .. rel)), "fixture " .. rel) end
local function jfile(rel) return json.parse(text(rel)) end
local function find(list, k, v) for _, x in ipairs(list or {}) do if x[k] == v then return x end end end

------------------------------------------------------------------ putil
T.test("putil: cidr4, band, htmode, mac, list", function()
  local U = require "lookout.probes.putil"
  T.eq(U.cidr4("192.168.1.1", 24), "192.168.1.0/24")
  T.eq(U.cidr4("10.20.30.40", 12), "10.16.0.0/12")
  T.eq(U.cidr4("100.64.0.77", 32), "100.64.0.77/32")
  T.eq(U.cidr4("x", 24), nil)
  T.eq(U.band(2437), "2.4"); T.eq(U.band(5180), "5"); T.eq(U.band(5955), "6"); T.eq(U.band(5925), "6")
  T.eq(U.band("2g"), "2.4"); T.eq(U.band("5g"), "5"); T.eq(U.band("6g"), "6"); T.eq(U.band("60g"), "60"); T.eq(U.band(nil), nil)
  T.eq(U.htwidth("HE160"), 160); T.eq(U.htwidth("EHT320"), 320); T.eq(U.htwidth("NOHT"), 20)
  T.eq(U.htstandard("HE80"), "ax"); T.eq(U.htstandard("VHT80"), "ac"); T.eq(U.htstandard("HT40"), "n"); T.eq(U.htstandard("EHT160"), "be")
  T.eq(U.mac("02:00:5E:20:00:0A"), "02:00:5e:20:00:0a"); T.eq(U.mac("02-00-5e-20-00-0a"), nil)
  T.same(U.list("wan wan6"), { "wan", "wan6" }); T.same(U.list({ "a" }), { "a" }); T.same(U.list(nil), {})
end)

------------------------------------------------------------------ system_ubus
T.test("system_ubus: board and sample on the Jio fixture", function()
  local S = require "lookout.probes.system_ubus"
  replay(G .. "jio-pppoe", function()
    T.eq(S.detect(), 80)
    local p = S.new({})
    T.same(p:board(), { model = "JioRouter AX6000 JIDU6101", board_name = "jio,jidu6101", vendor = "jio",
      firmware = "OpenWrt 25.12.6 r33311-981c978eff", openwrt = "25.12.6", target = "mediatek/filogic",
      soc = "MediaTek MT7986A", kernel = "6.12.40", hostname = "OpenWrt", rootfs = "squashfs" })
    local s = p:sample()
    T.eq(s.mem_total, 520093696); T.eq(s.mem_avail, 401604608); T.eq(s.uptime, 86400)
    T.eq(s.load1, 0.08); T.eq(s.temp_c, 48.5)
    T.eq(s.cpu_total, 171622 + 88730 + 34102266 + 1200 + 38211); T.eq(s.cpu_idle, 34102266 + 1200)
    local st = p:storage({ "/tmp", "/nowhere" })
    T.eq(st["/tmp"].total, 253952 * 1024); T.eq(st["/tmp"].free, (253952 - 2952) * 1024); T.eq(st["/nowhere"], nil)
  end)
end)

T.test("system_ubus: real 25.12 container (no device tree: soc from `system`)", function()
  local S = require "lookout.probes.system_ubus"
  replay(G .. "container-25.12.6", function()
    T.eq(S.detect(), 80)
    local b = S.new({}):board()
    T.eq(b.openwrt, "25.12.6"); T.eq(b.target, "armsr/armv8"); T.match(b.soc, "^ARMv8")
    local s = S.new({}):sample()
    T.ok(s.mem_total > 0 and s.mem_avail > 0 and s.uptime > 0, "memory and uptime from system info")
    T.eq(s.temp_c, nil, "no thermal zone")
  end)
  replay("airtel", function() T.eq(S.detect(), 0) end)
end)

T.test("system_ubus: soc_name and temp", function()
  local S = require "lookout.probes.system_ubus"
  T.eq(S.soc_name("jio,jidu6101\0mediatek,mt7986a\0"), "MediaTek MT7986A")
  T.eq(S.soc_name("tplink,archer-c7-v5\0qca,qca9563\0"), "qca QCA9563")
  T.eq(S.soc_name("x86\0"), nil); T.eq(S.soc_name(nil), nil)
  T.eq(S.temp({ "48500\n", "52000\n", nil }), 52); T.eq(S.temp({}), nil)
end)

------------------------------------------------------------------ net_ubus
local NU = require "lookout.probes.net_ubus"
local U = require "lookout.probes.putil"

T.test("net_ubus: Jio PPPoE topology (wan_6 merged, guest segment, roles)", function()
  replay(G .. "jio-pppoe", function()
    T.eq(NU.detect(), 80)
    local t = NU.new({}):topology()
    T.eq(t.mode, "router"); T.eq(t.why, nil); T.eq(#t.wans, 1)
    local w = t.wan
    T.eq(w.id, "wan"); T.eq(w.ifname, "pppoe-wan"); T.eq(w.l3_ifname, "pppoe-wan"); T.eq(w.phys_ifname, "wan")
    T.eq(w.proto, "pppoe"); T.eq(w.kind, "pppoe"); T.eq(w.vlan, nil); T.eq(w.up, true)
    T.eq(w.ip4, "100.64.0.77"); T.eq(w.peer, "198.51.100.1"); T.eq(w.gateway, "198.51.100.1")
    T.eq(w.ip6, "2001:db8:ffff::77"); T.eq(w.prefix6, "2001:db8:aa::/56"); T.eq(w.gateway6, "fe80::1"); T.eq(w.id6, "wan_6")
    T.same(w.dns, { "198.51.100.53", "198.51.100.54", "2001:db8:ffff::53" })
    T.eq(w.since, 1796488850 - 86340); T.eq(w.zone, "wan"); T.eq(w.primary, true)
    T.ok(t.wan ~= t.wans[1], "wan is a copy (luci.jsonc writes a repeated table as null)")
    T.eq(#t.segments, 2)
    local lan, guest = t.segments[1], t.segments[2]
    T.eq(lan.id, "lan"); T.eq(lan.ifname, "br-lan"); T.eq(lan.role, "lan"); T.eq(lan.cidr4, "192.168.1.0/24")
    T.eq(lan.dhcp, true); T.eq(lan.bridge, true); T.same(lan.members, { "lan1", "lan2", "lan3", "phy0-ap0", "phy1-ap0" })
    T.same(lan.prefixes6, { "2001:db8:aa:10::/64", "fd12:3456:789a::/60" }); T.eq(lan.ip6, "2001:db8:aa:10::1")
    T.eq(guest.id, "guest"); T.eq(guest.role, "guest"); T.eq(guest.cidr4, "192.168.5.0/24"); T.eq(guest.dhcp, true)
    local c = NU.new({}):counters()
    T.same(c["pppoe-wan"], { rx_bytes = 9000000000, rx_packets = 7500000, tx_bytes = 800000000, tx_packets = 666666 })
    T.ok(c.wan and c["br-lan"] and c["phy1-ap1"], "every device has counters")
  end)
end)

T.test("net_ubus: access point (LAN is a DHCP client, no WAN)", function()
  replay(G .. "jio-ap", function()
    local t = NU.new({}):topology()
    T.eq(t.mode, "ap"); T.eq(t.why, "via_lan"); T.eq(t.wan, nil); T.eq(#t.wans, 0)
    T.eq(t.uplink.ifname, "br-lan"); T.eq(t.uplink.gateway, "192.168.1.1"); T.eq(t.uplink.kind, "dhcp")
    T.eq(t.segments[1].id, "lan"); T.eq(t.segments[1].ip4, "192.168.1.2"); T.eq(t.segments[1].dhcp, false)
  end)
end)

T.test("net_ubus: real netifd (25.12 and 24.10 containers): two WANs by metric, VLAN, guest", function()
  for _, v in ipairs({ "25.12.6", "24.10.4" }) do
    replay(G .. "container-" .. v, function()
      local t = NU.new({}):topology()
      T.eq(t.mode, "router", v)
      T.eq(#t.wans, 2, v)
      T.eq(t.wans[1].id, "wan"); T.eq(t.wans[1].metric, 10); T.eq(t.wans[1].kind, "static")
      T.eq(t.wans[1].prefix6, "2001:db8:aa::/56", v); T.eq(t.wans[1].gateway6, "2001:db8:ffff::1")
      T.eq(t.wans[2].id, "wanb"); T.eq(t.wans[2].metric, 20); T.eq(t.wans[2].kind, "vlan"); T.eq(t.wans[2].vlan, 100)
      T.eq(t.wans[2].ifname, "eth1.100"); T.eq(t.wans[2].phys_ifname, "eth1"); T.eq(t.wans[2].primary, false)
      local lan, guest = find(t.segments, "id", "lan"), find(t.segments, "id", "guest")
      T.eq(t.segments[1].id, "lan"); T.eq(lan.cidr4, "192.168.1.0/24"); T.eq(lan.dhcp, true); T.eq(lan.zone, "lan")
      T.same(lan.members, { "lan1", "lan2", "lan3", "lan4" }); T.eq(lan.prefixes6[1], "2001:db8:aa::/60")
      T.eq(guest.role, "guest"); T.eq(guest.dhcp, true); T.eq(guest.ifname, "br-guest")
    end)
  end
end)

T.test("net_ubus: WAN kinds", function()
  local function topo(name, fw)
    local dev = T.readf(T.fixture(G .. "wan-kinds/" .. name .. ".device.json"))
    local wl = T.readf(T.fixture(G .. "wan-kinds/" .. name .. ".wireless.json"))
    return NU.build(jfile("wan-kinds/" .. name .. ".dump.json"), dev and json.parse(dev), fw or {}, {},
                    wl and NU.sta_ifnames(json.parse(wl)), 1000)
  end
  local cases = {
    { "dhcp", "dhcp", "wan", "wan" }, { "static", "static", "eth1", "eth1" },
    { "pppoe-vlan", "pppoe", "pppoe-wan", "wan", 835 }, { "vlan-dhcp", "vlan", "eth1.10", "eth1", 10 },
    { "qmi", "mobile", "wwan0", "wwan0" }, { "mbim", "mobile", "wwan0", "wwan0" }, { "ncm", "mobile", "wwan0", "wwan0" },
    { "modemmanager", "mobile", "wwan0", "wwan0" }, { "usb-tether", "usb", "usb0", "usb0" },
    { "wifi-sta", "wifi", "phy0-sta0", "phy0-sta0" },
  }
  for _, c in ipairs(cases) do
    local t = topo(c[1])
    T.eq(t.mode, "router", c[1]); T.eq(#t.wans, 1, c[1] .. " wans")
    T.eq(t.wan.kind, c[2], c[1] .. " kind"); T.eq(t.wan.ifname, c[3], c[1] .. " ifname")
    T.eq(t.wan.phys_ifname, c[4], c[1] .. " phys"); T.eq(t.wan.vlan, c[5], c[1] .. " vlan")
  end
  T.eq(topo("qmi").wan.proto, "qmi", "dynamic child reports the parent's protocol")
  T.eq(topo("qmi").wan.id, "wwan_4")
  T.eq(#topo("qmi").segments, 1, "the modem's control interface is not a segment")
  -- multi-WAN: ranked by metric, the dynamic qmi child included
  local m = topo("multiwan")
  local got = {}; for _, w in ipairs(m.wans) do got[#got + 1] = w.id .. ":" .. w.kind .. ":" .. tostring(w.metric) end
  T.same(got, { "wan:pppoe:10", "wanb:dhcp:20", "wwan_4:mobile:30" })
  T.eq(m.wan.id, "wan"); T.eq(m.wans[1].primary, true); T.eq(m.wans[3].primary, false)
  -- a WireGuard default route with a lower metric is the primary uplink
  local wg = topo("wireguard")
  T.eq(wg.wans[1].id, "wg0"); T.eq(wg.wans[1].kind, "tunnel"); T.eq(wg.wans[2].kind, "dhcp")
  local ds = topo("dslite")
  T.eq(ds.wans[1].kind, "tunnel"); T.eq(ds.wans[1].ifname, "ds-wan_4"); T.eq(ds.wans[2].kind, "dhcpv6")
  -- WAN down: still a router, the WAN reported as down (not AP mode)
  local fw = U.uci("firewall.@zone[0]=zone\nfirewall.@zone[0].name='lan'\nfirewall.@zone[0].network='lan'\n" ..
                   "firewall.@zone[1]=zone\nfirewall.@zone[1].name='wan'\nfirewall.@zone[1].network='wan' 'wan6'\nfirewall.@zone[1].masq='1'\n")
  local d = topo("wan-down", fw)
  T.eq(d.mode, "router"); T.eq(d.why, "wan_down"); T.eq(d.wan.id, "wan"); T.eq(d.wan.up, false); T.eq(d.wan.kind, "pppoe")
  T.eq(topo("wan-down").why, "wan_down", "without firewall config: the interface named wan")
  local n = topo("no-wan", fw)
  T.eq(n.mode, "ap"); T.eq(n.why, "no_wan"); T.eq(n.wan, nil); T.eq(n.segments[1].id, "lan")
end)

T.test("net_ubus: classify and phys on their own", function()
  local byname = { wan = { interface = "wan", proto = "pppoe", device = "wan" } }
  T.eq((NU.phys({ device = "@wan", l3_device = "pppoe-wan" }, byname, {})), "wan")
  T.eq((NU.phys({ device = "/dev/cdc-wdm0", l3_device = "wwan0" }, {}, {})), "wwan0")
  local p, v = NU.phys({ device = "wan.835" }, {}, { ["wan.835"] = { type = "8021q", parent = "wan", vid = 835 } })
  T.eq(p, "wan"); T.eq(v, 835)
  T.eq((NU.classify({ proto = "6in4", l3_device = "6in4-henet" }, {}, {})), "tunnel")
  T.eq((NU.classify({ proto = "dhcp", l3_device = "eth1" }, {}, { eth1 = { devtype = "wlan" } })), "wifi")
  T.eq((NU.classify({ proto = "dhcp", l3_device = "eth2" }, {}, {}, { eth2 = true })), "wifi")
  T.eq((NU.classify({ proto = "hnet", l3_device = "eth3" }, {}, {})), "hnet")
end)

------------------------------------------------------------------ wifi_hostapd
T.test("wifi_iwinfo: local ubus wins over iw without hostapd and reports associated AP clients", function()
  local C = require "lookout.caps"
  replay(G .. "iwinfo-fallback", function()
    local ctx = { cfg = { wifi = { "phy0-ap0", "phy0-ap1", "phy0-sta0" } } }
    local p, _, names = C.select(ctx, { domains = { "wifi" } })
    T.eq(names.wifi, "wifi_iwinfo")
    local r = p.wifi:radios()
    T.eq(#r, 1); T.eq(r[1].id, "phy0"); T.eq(r[1].band, "6")
    T.eq(r[1].width_mhz, 160); T.eq(r[1].standard, "be")
    T.eq(#r[1].bss, 2); T.eq(r[1].bss[2].ssid, "ExampleNet-guest")
    local st = p.wifi:stations()
    local e = st["02:00:5e:30:00:01"]
    T.eq(e.signal, -58); T.eq(e.noise, -95); T.eq(e.band, "6")
    T.eq(e.rx_rate, 600500000); T.eq(e.tx_rate, 1201000000)
    T.eq(e.tx_retries, 40); T.eq(e.connected_s, 3600); T.eq(e.nss, 2)
    T.eq(st["02:00:5e:30:00:02"], nil)
    T.eq(p.wifi:station("02:00:5E:30:00:01").ifname, "phy0-ap0")
    T.eq(p.wifi:kick("invalid"), nil)
    T.eq(p.wifi:kick("02:00:5e:30:00:01"), true)
  end)
  replay("airtel", function()
    local _, _, names = C.select({ cfg = { wifi = { "wlan0" }, probe_wifi = "wifi_iw" } }, { domains = { "wifi" } })
    T.eq(names.wifi, "wifi_iw")
    T.eq(require("lookout.probes.wifi_iwinfo").detect(), 0)
  end)
end)

T.test("wifi_iwinfo: a mesh interface outside the AP list still pins the shared phy", function()
  local IWINFO = require "lookout.probes.wifi_iwinfo"
  local ubus = sys.ubus
  sys.ubus = function(_, method, args)
    if method == "devices" then return { devices = { "ap0", "mesh0", "ap1" } } end
    return { phy = "phy0", mode = args.device == "mesh0" and "Mesh Point" or "Master" }
  end
  local p = IWINFO.new({ cfg = { wifi = { "ap0" } } })
  local ok, radios = pcall(p.radios, p)
  sys.ubus = ubus
  T.ok(ok); T.eq(radios[1].mesh, true); T.eq(#radios[1].bss, 1)
end)

T.test("wifi_iwinfo: a configured AP list restricts detection, radios and stations", function()
  local IWINFO = require "lookout.probes.wifi_iwinfo"
  replay(G .. "iwinfo-fallback", function()
    local ctx = { cfg = { wifi = { "phy0-ap1" } } }
    local p = IWINFO.new(ctx)
    local r = p:radios()
    T.eq(#r, 1); T.eq(#r[1].bss, 1); T.eq(r[1].bss[1].ifname, "phy0-ap1")
    T.eq(p:stations()["02:00:5e:30:00:01"], nil)
    T.eq(IWINFO.detect({ cfg = { wifi = { "phy0-sta0" } } }), 0)
    T.eq(#IWINFO.new({ cfg = {} }):radios()[1].bss, 2, "discover both APs when no list is set")
  end)
end)

T.test("wifi_iwinfo: an empty auto-discovered AP list leaves the fallback unrestricted", function()
  local C = require "lookout.caps"
  local CFG = require "lookout.config"
  local IWINFO = require "lookout.probes.wifi_iwinfo"
  replay(G .. "iwinfo-fallback", function()
    local ctx = { cfg = { wifi = {} } }
    T.eq(#IWINFO.new(ctx):radios()[1].bss, 2)
    T.eq(IWINFO.detect(ctx), 40)
    local wifi = CFG.detect_wifi()
    T.same(wifi, {})
    local p, _, names = C.select({ cfg = { wifi = wifi } }, { domains = { "wifi" } })
    T.eq(names.wifi, "wifi_iwinfo")
    T.eq(#p.wifi:radios()[1].bss, 2)
    T.eq(p.wifi:stations()["02:00:5e:30:00:01"].ifname, "phy0-ap0")
  end)
end)

local WH = require "lookout.probes.wifi_hostapd"

T.test("wifi_hostapd: only active mesh interfaces pin their own radio, never count as an AP", function()
  local function mesh(disabled) return { ifname = "mesh0", config = { mode = "mesh", disabled = disabled } } end
  local r = WH.build_radios({
    radio0 = { up = true, interfaces = { mesh(), { ifname = "wlan0", config = { mode = "ap" } } } },
    radio1 = { up = true, interfaces = { mesh("1") } },
    radio2 = { up = false, interfaces = { mesh() } }
  })
  T.eq(r[1].mesh, true); T.eq(#r[1].bss, 1); T.eq(r[2].mesh, nil); T.eq(r[3].mesh, nil)
end)

T.test("wifi_hostapd: iw station dump (mt76), EHT rates, survey", function()
  replay(G .. "jio-pppoe", function()
    local st = WH.parse_iw_stations(sys.sh("iw dev phy1-ap0 station dump"))
    local a = st["02:00:5e:20:00:01"]
    T.eq(a.signal, -47); T.eq(a.signal_avg, -46); T.eq(a.tx_retries, 412); T.eq(a.tx_failed, 2)
    T.eq(a.inactive_ms, 210); T.eq(a.connected_s, 3600); T.eq(a.tx_rate, 2402000000); T.eq(a.rx_rate, 1729400000)
    T.eq(a.standard, "ax"); T.eq(a.nss, 2); T.ok(a.rx_bytes > 0 and a.tx_packets > 0, "byte and packet counters")
    local n = WH.parse_iw_stations(sys.sh("iw dev phy0-ap0 station dump"))["02:00:5e:20:00:03"]
    T.eq(n.standard, "n"); T.eq(n.nss, 1); T.eq(n.tx_rate, 72200000); T.eq(n.rx_rate, 1000000)
  end)
  local e = WH.parse_iw_stations(text("text/iw-station-dump-eht.txt"))["02:00:5e:20:00:41"]
  T.eq(e.standard, "be"); T.eq(e.nss, 2); T.eq(e.tx_rate, 5764700000); T.eq(e.signal_avg, -41)
  T.eq(WH.parse_survey(text("text/iw-survey-mt7915.txt")), -92)
  T.eq(WH.parse_survey(""), nil)
  local info = WH.parse_iw_info("Interface phy1-ap1\n\tssid Guest Net\n\ttype AP\n\twiphy 1\n\tchannel 36 (5180 MHz), width: 160 MHz, center1: 5250 MHz\n\ttxpower 23.00 dBm\n")
  T.same(info, { phy = "phy1", channel = 36, freq_mhz = 5180, width_mhz = 160, txpower_dbm = 23, ssid = "Guest Net", type = "AP" })
end)

T.test("wifi_hostapd: get_clients (rates kbit/s -> bit/s, MLO links)", function()
  local c = WH.parse_clients({ freq = 5180, clients = {
    ["02:00:5E:20:00:01"] = { he = true, vht = true, ht = true, bytes = { rx = 10, tx = 20 }, packets = { rx = 1, tx = 2 },
                              rate = { rx = 864800, tx = 1200900 }, signal = -50, airtime = { rx = 5, tx = 6 } },
    -- OpenWrt main's shape for a non-AP MLD (hostapd ubus.c, hostapd_ubus_sta_mld_add)
    ["02:00:5e:20:00:02"] = { eht = true, he = true, signal = -40, rate = { rx = 1, tx = 2 }, wds = false,
                              ap_mld_address = "02:00:5E:20:FF:A0", assoc_link_id = 1,
                              links = { { link_id = 0, address = "02:00:5e:20:00:12", bssid = "02:00:5e:20:ff:a1" },
                                        { link_id = 1, address = "02:00:5e:20:00:22", bssid = "02:00:5e:20:ff:a2" } } },
    ["bad"] = {} } })
  T.same(c["02:00:5e:20:00:01"], { rx_bytes = 10, tx_bytes = 20, rx_packets = 1, tx_packets = 2, rx_rate = 864800000,
    tx_rate = 1200900000, signal = -50, airtime_rx_us = 5, airtime_tx_us = 6, standard = "ax" })
  local m = c["02:00:5e:20:00:02"]
  T.eq(m.standard, "be"); T.eq(m.mld, "02:00:5e:20:ff:a0"); T.eq(m.assoc_link, 1); T.eq(m.wds, nil)
  T.same(m.links, { { id = 0, address = "02:00:5e:20:00:12", bssid = "02:00:5e:20:ff:a1" }, { id = 1, address = "02:00:5e:20:00:22", bssid = "02:00:5e:20:ff:a2" } })
  T.eq(WH.parse_clients({ clients = { ["02:00:5e:20:00:03"] = { wds = true } } })["02:00:5e:20:00:03"].wds, true)
  T.eq(c.bad, nil)
  T.same(WH.bss_objects("dhcp\nhostapd\nhostapd.phy1-ap0\nhostapd.phy0-ap0\nhostapd.wlan1\nnetwork\n"), { "phy0-ap0", "phy1-ap0", "wlan1" })
end)

T.test("wifi_hostapd: get_clients rates in 10 bit/s (hostapd on OpenWrt 23.05 / 24.10 / 25.12)", function()
  -- an Archer C6 v2 on 25.12.6: iwinfo said RX 260.0 / TX 263.3 MBit/s for this station
  local c = WH.parse_clients({ clients = {
    ["02:00:5e:20:00:31"] = { vht = true, rate = { rx = 26000000, tx = 26330000 }, signal = -61 },
    ["02:00:5e:20:00:32"] = { ht = true, rate = { rx = 65000, tx = 72200 }, signal = -70 } } })
  T.eq(c["02:00:5e:20:00:31"].rx_rate, 260000000); T.eq(c["02:00:5e:20:00:31"].tx_rate, 263300000)
  T.eq(c["02:00:5e:20:00:32"].tx_rate, 722000, "the same answer: the same unit")
  -- kbit/s builds (vendor firmware, older OpenWrt): unchanged
  T.eq(WH.parse_clients({ clients = { ["02:00:5e:20:00:33"] = { rate = { rx = 720600, tx = 864800 } } } })["02:00:5e:20:00:33"].tx_rate, 864800000)
  T.eq(WH.rate_scale({}), 1000)
  T.eq(WH.rate_scale({ x = { links = { { rate = { tx = 57647000 } } } } }), 10, "a link's rate counts too")
end)

T.test("wifi_hostapd: the rate unit from iw's rates, then the firmware, then the size", function()
  local ST = { distribution = "OpenWrt", version = "25.12.6" }
  -- 2.4 GHz only, one phone at 72.2 Mbit/s on stock 25.12 (10 bit/s): every number is small
  local phone = { clients = { ["02:00:5e:20:00:51"] = { ht = true, rate = { rx = 6500000, tx = 7220000 } } } }
  T.eq(WH.parse_clients(phone, nil, ST)["02:00:5e:20:00:51"].tx_rate, 72200000, "the firmware says 10 bit/s")
  T.eq(select(2, WH.rate_scale(phone.clients, nil, ST)), "fw")
  T.eq(WH.parse_clients(phone)["02:00:5e:20:00:51"].tx_rate, 7220000000, "nothing else known: the size rule misreads it (why it comes last)")
  -- the Archer C6 v2 on 25.12.6: hostapd tx 13000000 / rx 8670000 where iwinfo said 130.0 / 86.7 MBit/s; the ratio
  -- settles the unit for the station iw does not list too, whatever the firmware says
  local archer = { clients = { ["02:00:5e:20:00:52"] = { ht = true, rate = { rx = 8670000, tx = 13000000 } },
                               ["02:00:5e:20:00:53"] = { ht = true, rate = { rx = 600000, tx = 7220000 } } } }
  local iw = { ["02:00:5e:20:00:52"] = { rx_rate = 86700000, tx_rate = 130000000 } }
  for _, rel in ipairs({ ST, { distribution = "Vendor", version = "1.0" }, {} }) do
    local c, k = WH.parse_clients(archer, iw, rel)
    T.eq(k, 10); T.eq(c["02:00:5e:20:00:52"].tx_rate, 130000000); T.eq(c["02:00:5e:20:00:52"].rx_rate, 86700000)
    T.eq(c["02:00:5e:20:00:53"].tx_rate, 72200000, "not listed by iw: the same answer's unit")
  end
  -- a kbit/s answer on a release that says stock: iw's ratio (about 1000) wins over the firmware
  local kb = { clients = { ["02:00:5e:20:00:54"] = { rate = { rx = 65000, tx = 72200 } }, ["02:00:5e:20:00:55"] = { rate = { rx = 6000, tx = 433300 } } } }
  local c = WH.parse_clients(kb, { ["02:00:5e:20:00:54"] = { tx_rate = 72200000 } }, ST)
  T.eq(c["02:00:5e:20:00:54"].tx_rate, 72200000); T.eq(c["02:00:5e:20:00:55"].tx_rate, 433300000)
  -- a ratio near neither (rates moved between the two reads) does not decide
  T.eq(select(2, WH.rate_scale(kb.clients, { ["02:00:5e:20:00:54"] = { tx_rate = 72200 * 100 } }, ST)), "fw")
  -- the firmware's word
  T.eq(WH.fw_scale(ST), 10); T.eq(WH.fw_scale({ distribution = "OpenWrt", version = "23.05.0" }), 10); T.eq(WH.fw_scale({ version = "SNAPSHOT" }), 10)
  T.eq(WH.fw_scale({ distribution = "OpenWrt", version = "22.03.0" }), 1000, "older: kbit/s (the Airtel fixture's release)")
  T.eq(WH.fw_scale({ distribution = "OpenWrt", version = "21.02-SNAPSHOT" }), 1000)
  T.eq(WH.fw_scale({ distribution = "SomeVendorOS", version = "25.12" }), nil, "another distribution: says nothing")
  -- a fork built on 25.12 (10 bit/s) with no iw rates: the size decides, not a forced kbit/s
  local fork = { distribution = "SomeFork", version = "25.12.0" }
  local fast = { clients = { ["02:00:5e:20:00:56"] = { vht = true, rate = { rx = 26000000, tx = 26330000 } } } }
  local k, why = WH.rate_scale(fast.clients, nil, fork)
  T.eq(k, 10); T.eq(why, "size")
  T.eq(WH.parse_clients(fast, nil, fork)["02:00:5e:20:00:56"].tx_rate, 263300000)
  -- a vendor build in kbit/s: the size says kbit/s too
  T.same({ WH.rate_scale({ x = { rate = { rx = 65000, tx = 866700 } } }, nil, { distribution = "SomeVendorOS", version = "1.0" }) }, { 1000, "size" })
  T.eq(WH.fw_scale({}), nil); T.eq(WH.fw_scale(nil), nil); T.eq(WH.fw_scale({ version = "garbage" }), nil)
  T.same(WH.release_of("DISTRIB_ID='OpenWrt'\nDISTRIB_RELEASE='25.12.6'\nDISTRIB_REVISION='r1'\n"), ST)
  T.same(WH.release_of(nil), {})
end)

T.test("wifi_hostapd: radios and stations on the Jio fixture (two SSIDs on radio1)", function()
  replay(G .. "jio-pppoe", function()
    local s, why = WH.detect(); T.eq(s, 85); T.eq(why, "3 hostapd BSS on ubus")
    local p = WH.new({})
    local r = p:radios()
    T.eq(#r, 2)
    T.eq(r[1].id, "radio0"); T.eq(r[1].phy, "phy0"); T.eq(r[1].band, "2.4"); T.eq(r[1].channel, 6); T.eq(r[1].width_mhz, 20)
    T.eq(r[1].noise_dbm, -95); T.eq(r[1].txpower_dbm, 20); T.eq(r[1].standard, "ax")
    T.eq(r[2].id, "radio1"); T.eq(r[2].band, "5"); T.eq(r[2].freq_mhz, 5180); T.eq(r[2].width_mhz, 160); T.eq(#r[2].bss, 2)
    T.same(r[2].bss[2], { ifname = "phy1-ap1", ssid = "ExampleNet-guest", bssid = "02:00:5e:20:ff:03", segment = "guest" })
    local st = p:stations()
    local n = 0; for _ in pairs(st) do n = n + 1 end
    T.eq(n, 4)
    local g = st["02:00:5e:20:00:05"]
    T.eq(g.ifname, "phy1-ap1"); T.eq(g.radio, "radio1"); T.eq(g.ssid, "ExampleNet-guest"); T.eq(g.band, "5"); T.eq(g.noise, -92)
    T.eq(g.src, "hostapd+iw"); T.eq(g.standard, "ac"); T.eq(g.tx_rate, 866700000); T.eq(g.tx_retries, 21); T.eq(g.connected_s, 600)
    T.eq(st["02:00:5e:20:00:03"].band, "2.4")
    T.eq(p:station("02:00:5E:20:00:02").signal, -63)
    T.eq(p:kick("nope"), nil); T.eq(p:kick("02:00:5e:20:00:02"), true); T.eq(p:kick("02:00:5e:20:00:77"), nil)
  end)
  replay(G .. "container-25.12.6", function() T.eq(WH.detect(), 0) end)
end)

T.test("wifi_hostapd: radios without network.wireless (grouped by phy, wlanN names)", function()
  local r = WH.build_radios(nil, { wlan0 = { phy = "phy0", freq = 2412, channel = 1, ssid = "A", bssid = "02:00:5E:00:00:01" },
                                   wlan1 = { phy = "phy1", freq = 5745, channel = 149, ssid = "B" },
                                   ["wlan1-1"] = { phy = "phy1", freq = 5745, channel = 149, ssid = "B-guest" } },
                           { wlan1 = { width_mhz = 80, txpower_dbm = 24 } }, { wlan1 = -90 }, { "wlan0", "wlan1", "wlan1-1" })
  T.eq(#r, 2); T.eq(r[1].id, "phy0"); T.eq(r[1].band, "2.4"); T.eq(r[1].bss[1].bssid, "02:00:5e:00:00:01")
  T.eq(r[2].band, "5"); T.eq(#r[2].bss, 2); T.eq(r[2].width_mhz, 80); T.eq(r[2].noise_dbm, -90); T.eq(r[2].channel, 149)
  -- sta and mesh interfaces are not BSSes; an MLO interface is marked
  local w = { radio0 = { config = { band = "6g", htmode = "EHT320" }, interfaces = {
    { ifname = "phy0-ap0", config = { mode = "ap", ssid = "X", network = { "lan" }, mlo = true } },
    { ifname = "phy0-sta0", config = { mode = "sta" } }, { ifname = "phy0-mesh0", config = { mode = "mesh" } } } } }
  local r6 = WH.build_radios(w, {}, {}, {}, {})
  T.eq(#r6[1].bss, 1); T.eq(r6[1].band, "6"); T.eq(r6[1].width_mhz, 320); T.eq(r6[1].standard, "be"); T.eq(r6[1].bss[1].mld, true)
end)

------------------------------------------------------------------ hosts_leases
local HL = require "lookout.probes.hosts_leases"

T.test("hosts_leases: DUIDs, dnsmasq v4+v6 file, odhcpd state file, static hosts", function()
  T.eq(HL.duid_mac("0001000130a1b2c302005e200001"), "02:00:5e:20:00:01")
  T.eq(HL.duid_mac("00:03:00:01:02:00:5e:20:00:30"), "02:00:5e:20:00:30")
  T.eq(HL.duid_mac("00040123456789abcdef0123456789abcdef"), nil)
  local l = HL.parse_dnsmasq(text("text/dnsmasq-v6.leases"))
  T.eq(#l, 3)
  T.same(l[1], { expires = 1796528850, hostname = "Laptop-1", source = "dnsmasq", family = 4, ip = "192.168.1.21",
                 mac = "02:00:5e:20:00:01", clientid = "01:02:00:5e:20:00:01" })
  T.eq(l[2].family, 6); T.eq(l[2].ip, "2001:db8:aa:10::1d"); T.eq(l[2].mac, "02:00:5e:20:00:01"); T.eq(l[2].iaid, "1153")
  T.eq(l[3].expires, nil, "0 = infinite"); T.eq(l[3].hostname, nil); T.eq(l[3].mac, nil)
  local o = HL.parse_odhcpd(text("text/odhcpd.leases"), 1000000, 1000)
  T.eq(#o, 2); T.eq(o[1].ip, "2001:db8:aa:10::67b"); T.eq(o[1].hostname, "Laptop-1"); T.eq(o[1].mac, "02:00:5e:20:00:01")
  T.eq(o[1].expires, 1000000 - 1000 + 90000); T.eq(o[2].hostname, nil); T.eq(o[2].mac, nil)
  local st = HL.parse_static(U.uci("dhcp.@host[0]=host\ndhcp.@host[0].name='a'\ndhcp.@host[0].mac='02:00:5E:00:00:01' '02:00:5e:00:00:02'\n" ..
                                   "dhcp.@host[0].ip='192.168.1.9'\ndhcp.@host[1]=host\ndhcp.@host[1].name='b'\ndhcp.@host[1].duid='00030001020000000003'\n"))
  T.eq(#st, 3); T.eq(st[2].mac, "02:00:5e:00:00:02"); T.eq(st[3].family, 6); T.eq(st[3].mac, "02:00:00:00:00:03")
  local v4 = HL.parse_ipv4leases({ device = { ["br-lan"] = { leases = { { mac = "02005e000001", hostname = "x", address = "192.168.1.5", valid = 100 } } } } }, 10)
  T.same(v4[1], { mac = "02:00:5e:00:00:01", ip = "192.168.1.5", hostname = "x", family = 4, ifname = "br-lan", source = "odhcpd", expires = 110 })
end)

T.test("hosts_leases: real dnsmasq and odhcpd leases (25.12 and 24.10 containers)", function()
  for _, v in ipairs({ "25.12.6", "24.10.4" }) do
    replay(G .. "container-" .. v, function()
      local s, why = HL.detect(); T.eq(s, 70, v); T.eq(why, "dnsmasq leases /tmp/dhcp.leases")
      local l = HL.new({}):leases()
      local byip = {}; for _, e in ipairs(l) do if e.source == "dnsmasq" then byip[e.ip] = e end end
      T.eq(byip["192.168.1.30"].hostname, "Host-1", v); T.eq(byip["192.168.1.229"].mac, "02:00:5e:10:00:02")
      local six
      for _, e in ipairs(l) do if e.family == 6 and e.source == "odhcpd" then six = e; break end end
      T.ok(six, "odhcpd DHCPv6 lease " .. v)
      T.eq(six.mac, "02:00:5e:10:00:02", "DUID-LL -> MAC"); T.eq(six.ifname, "br-lan"); T.match(six.ip, "^2001:db8:aa:")
      T.eq(byip["192.168.1.30"].mac, "02:00:5e:10:00:03")
      local static; for _, e in ipairs(l) do if e.source == "static" then static = e end end
      T.eq(static.hostname, "Host-1", "redacted NAS-wired"); T.eq(static.ip, "192.168.1.30"); T.eq(static.mac, "02:00:5e:10:00:03")
    end)
  end
  replay("airtel", function() T.eq(HL.detect(), 0) end)
end)

T.test("hosts_leases: Jio fixture (DUID-LLT, UUID DUID, guest lease)", function()
  replay(G .. "jio-pppoe", function()
    local l = HL.new({}):leases()
    T.eq(#l, 10)
    local uuid = find(l, "hostname", "tv"); T.eq(uuid.mac, nil); T.eq(uuid.duid, "00040123456789abcdef0123456789abcdef")
    T.eq(find(l, "ip", "2001:db8:aa:10::67b").mac, "02:00:5e:20:00:01")
    T.eq(find(l, "ip", "192.168.5.120").hostname, "Guest-5")
    T.eq(find(l, "ip", "192.168.1.31").hostname, nil)
  end)
end)

------------------------------------------------------------------ hosts_fdb
local HF = require "lookout.probes.hosts_fdb"

T.test("hosts_fdb: bridge fdb show (iproute2, real and DSA) and brctl showmacs", function()
  T.same(HF.parse_bridge_fdb(text("text/bridge-fdb-show.lab-25.12.6.txt"), "br-lan"),
         { ["02:00:5e:30:00:03"] = "lan3", ["02:00:5e:30:00:04"] = "lan4" })
  T.same(HF.parse_bridge_fdb(text("text/bridge-fdb-show.txt"), "br-lan"),
         { ["02:00:5e:20:00:30"] = "lan1", ["02:00:5e:20:00:31"] = "lan2", ["02:00:5e:20:00:01"] = "phy1-ap0" })
  T.same(HF.parse_showmacs("port no\tmac addr\t\tis local?\tageing timer\n  3\t02:00:5E:10:00:02\tno\t\t   2.70\n  2\t02:00:5e:10:00:04\tyes\t\t   0.00\n"),
         { ["02:00:5e:10:00:02"] = 3 })
end)

T.test("hosts_fdb: ports on the Jio fixture (brctl + brport/port_no) and real containers", function()
  replay(G .. "jio-pppoe", function()
    T.eq((HF.detect({})), 60)
    local p, meta = HF.new({}):ports()
    T.same(p, { ["02:00:5e:20:00:30"] = "lan1", ["02:00:5e:20:00:31"] = "lan2", ["02:00:5e:20:00:01"] = "phy1-ap0",
                ["02:00:5e:20:00:02"] = "phy1-ap0", ["02:00:5e:20:00:03"] = "phy0-ap0", ["02:00:5e:20:00:05"] = "phy1-ap1" })
    T.same(meta.bridges, { "br-guest", "br-lan" }); T.eq(meta.src, "brctl"); T.eq(meta.dsa, true); T.eq(meta.wired_ports, 3)
    -- bridges from the chosen net probe
    local net = { topology = function() return { segments = { { ifname = "br-lan", bridge = true, members = { "lan1", "lan2" } } } } end }
    local q, m2 = HF.new({ probes = { net = net } }):ports()
    T.same(m2.bridges, { "br-lan" }); T.eq(q["02:00:5e:20:00:30"], "lan1"); T.eq(q["02:00:5e:20:00:01"], "port5", "member not named by net")
  end)
  for _, v in ipairs({ "25.12.6", "24.10.4" }) do
    replay(G .. "container-" .. v, function()
      local p = HF.new({}):ports()
      T.eq(p["02:00:5e:10:00:02"], "lan3", v); T.eq(p["02:00:5e:10:00:03"], "lan4", v)
    end)
  end
end)

------------------------------------------------------------------ fw_nft
local FN = require "lookout.probes.fw_nft"

T.test("fw_nft: the table script", function()
  local s = FN.script({ "02:00:5E:20:00:02", "02:00:5e:20:00:01", "bad", "02:00:5e:20:00:02" })
  T.match(s, "^table inet lookout\ndelete table inet lookout\ntable inet lookout {\n")
  T.match(s, "elements = { 02:00:5e:20:00:01, 02:00:5e:20:00:02 }\n", "sorted, de-duplicated, lower case")
  T.match(s, "type filter hook forward priority filter %- 10; policy accept;")
  T.match(s, "ether saddr @blocked counter drop")
  T.ok(not FN.script({}):find("elements", 1, true), "no empty elements list (nft rejects it)")
  T.match(FN.script({ ["02:00:5e:20:00:09"] = true, ["02:00:5e:20:00:0a"] = false }), "elements = { 02:00:5e:20:00:09 }")
end)

-- the per-device VPN part (vpn.lua spec): without one, the script is byte for byte what it was
-- before the VPN existed (the golden command traces depend on it)
local FN_BEFORE = "table inet lookout\ndelete table inet lookout\ntable inet lookout {\n\tset blocked {\n\t\ttype ether_addr\n%s\t}\n"
  .. "\tchain forward {\n\t\ttype filter hook forward priority filter - 10; policy accept;\n"
  .. "\t\tether saddr @blocked counter drop comment \"lookout device block\"\n\t}\n}\n"
local VSPEC = { lans = { "br-guest", "br-lan", "bad name" }, conns = {
  { slot = 2, dev = "lkvpn2", macs = { "02:00:5e:20:00:05" }, dns = {} },
  { slot = 1, dev = "lkvpn1", macs = { "02:00:5E:20:00:04", "02:00:5e:20:00:03" }, dns = { "02:00:5e:20:00:04" }, dns4 = "10.2.0.1" },
  { slot = 5, dev = "lkvpn5", macs = {} }, { slot = 3, dev = "bad dev", macs = {} } } }

T.test("fw_nft: no VPN part: the script is the one from before the VPN", function()
  local one = FN_BEFORE:format("\t\telements = { 02:00:5e:20:00:01, 02:00:5e:20:00:02 }\n")
  T.eq(FN.script({ "02:00:5e:20:00:02", "02:00:5e:20:00:01" }), one)
  T.eq(FN.script({ "02:00:5e:20:00:02", "02:00:5e:20:00:01" }, nil), one)
  T.eq(FN.script({}, nil), FN_BEFORE:format(""))
  T.eq(FN.script({}, { lans = { "br-lan" }, conns = {} }), FN_BEFORE:format(""), "a spec with no connection adds nothing")
end)

T.test("fw_nft: the VPN part: sets, guard, MSS clamp, marks, NAT, DNS (as written)", function()
  local s = FN.script({ "02:00:5e:20:00:01" }, VSPEC)
  local want = table.concat({
    "table inet lookout", "delete table inet lookout", "table inet lookout {",
    "\tset blocked {", "\t\ttype ether_addr", "\t\telements = { 02:00:5e:20:00:01 }", "\t}",
    "\tset vpn_1 {", "\t\ttype ether_addr", "\t\telements = { 02:00:5e:20:00:03, 02:00:5e:20:00:04 }", "\t}",
    "\tset vpn_1_dns {", "\t\ttype ether_addr", "\t\telements = { 02:00:5e:20:00:04 }", "\t}",
    "\tset vpn_2 {", "\t\ttype ether_addr", "\t\telements = { 02:00:5e:20:00:05 }", "\t}",
    "\tchain forward {", "\t\ttype filter hook forward priority filter - 10; policy accept;",
    "\t\tether saddr @blocked counter drop comment \"lookout device block\"",
    "\t\tether saddr @vpn_1 meta nfproto ipv6 oifname != { \"br-guest\", \"br-lan\" } counter reject with icmpx admin-prohibited comment \"lookout vpn guard (ipv6)\"",
    "\t\tether saddr @vpn_1 oifname != { \"lkvpn1\", \"br-guest\", \"br-lan\" } counter reject with icmpx admin-prohibited comment \"lookout vpn guard\"",
    "\t\tmeta mark & 0x0f000000 == 0x01000000 oifname \"lkvpn1\" tcp flags syn / syn,rst tcp option maxseg size set rt mtu",
    "\t\tiifname \"lkvpn1\" tcp flags syn / syn,rst tcp option maxseg size set rt mtu",
    "\t\tether saddr @vpn_2 meta nfproto ipv6 oifname != { \"br-guest\", \"br-lan\" } counter reject with icmpx admin-prohibited comment \"lookout vpn guard (ipv6)\"",
    "\t\tether saddr @vpn_2 oifname != { \"lkvpn2\", \"br-guest\", \"br-lan\" } counter reject with icmpx admin-prohibited comment \"lookout vpn guard\"",
    "\t\tmeta mark & 0x0f000000 == 0x02000000 oifname \"lkvpn2\" tcp flags syn / syn,rst tcp option maxseg size set rt mtu",
    "\t\tiifname \"lkvpn2\" tcp flags syn / syn,rst tcp option maxseg size set rt mtu",
    "\t}",
    "\tchain vpn_mark {", "\t\ttype filter hook prerouting priority mangle; policy accept;",
    "\t\tether saddr @vpn_1 meta mark set meta mark & 0xf0ffffff | 0x01000000",
    "\t\tether saddr @vpn_2 meta mark set meta mark & 0xf0ffffff | 0x02000000", "\t}",
    "\tchain vpn_nat {", "\t\ttype nat hook postrouting priority srcnat - 10; policy accept;",
    "\t\tmeta mark & 0x0f000000 == 0x01000000 oifname \"lkvpn1\" masquerade",
    "\t\tmeta mark & 0x0f000000 == 0x02000000 oifname \"lkvpn2\" masquerade", "\t}",
    "\tchain vpn_dns {", "\t\ttype nat hook prerouting priority dstnat - 10; policy accept;",
    "\t\tether saddr @vpn_1_dns meta nfproto ipv4 meta l4proto { tcp, udp } th dport 53 dnat ip to 10.2.0.1", "\t}",
    "\tchain vpn_dns6 {", "\t\ttype filter hook input priority filter - 10; policy accept;",
    "\t\tmeta nfproto ipv6 ether saddr @vpn_1_dns meta l4proto { tcp, udp } th dport 53 counter reject", "\t}",
    "}", "" }, "\n")
  T.eq(s, want)
  T.ok(not s:find("lkvpn5", 1, true) and not s:find("bad", 1, true), "slots 1-4 and checked names only")
  -- a connection whose devices have no DNS through it has no DNS chains at all
  local nodns = FN.script({}, { lans = {}, conns = { { slot = 4, dev = "wg0", macs = {} } } })
  T.ok(not nodns:find("vpn_dns", 1, true)); T.match(nodns, "set vpn_4 {\n\t\ttype ether_addr\n\t}", "an empty set is still declared")
  T.match(nodns, "oifname != { \"wg0\" } counter reject")
  T.match(nodns, "ether saddr @vpn_4 meta nfproto ipv6 counter reject with icmpx admin%-prohibited", "no home network: every IPv6 packet of a member is refused")
end)

-- the boot guard (plan round 7a): its own table, in the file the system firewall includes
local HOLD = { lans = { "br-lan", "br-guest", "bad name" }, conns = {
  { slot = 2, dev = "lkvpn2", macs = { "02:00:5e:20:00:05" } },
  { slot = 1, dev = "lkvpn1", macs = { "02:00:5E:20:00:04", "02:00:5e:20:00:03" } },
  { slot = 3, dev = "bad dev", macs = { "02:00:5e:20:00:06" } }, { slot = 4, dev = "wg0", macs = { "bad" } } } }

T.test("fw_nft: the boot guard script (none, one and two slots, bad names dropped)", function()
  T.eq(FN.guard_script(nil), nil); T.eq(FN.guard_script({ lans = {}, conns = {} }), nil)
  T.eq(FN.guard_script({ lans = { "br-lan" }, conns = { { slot = 1, dev = "lkvpn1", macs = {} } } }), nil, "no device held: no file")
  local one = FN.guard_script({ lans = { "br-lan" }, conns = { { slot = 1, dev = "lkvpn1", macs = { "02:00:5e:20:00:01" } } } })
  T.eq(one, table.concat({ "table inet lookout_guard", "delete table inet lookout_guard", "table inet lookout_guard {",
    "\tset hold_1 {", "\t\ttype ether_addr", "\t\telements = { 02:00:5e:20:00:01 }", "\t}",
    "\tchain forward {", "\t\ttype filter hook forward priority filter - 11; policy accept;",
    "\t\tether saddr @hold_1 oifname != { \"lkvpn1\", \"br-lan\" } counter reject with icmpx admin-prohibited comment \"lookout vpn guard (boot)\"",
    "\t}", "}", "" }, "\n"))
  local two = FN.guard_script(HOLD)
  T.eq(two, table.concat({ "table inet lookout_guard", "delete table inet lookout_guard", "table inet lookout_guard {",
    "\tset hold_1 {", "\t\ttype ether_addr", "\t\telements = { 02:00:5e:20:00:03, 02:00:5e:20:00:04 }", "\t}",
    "\tset hold_2 {", "\t\ttype ether_addr", "\t\telements = { 02:00:5e:20:00:05 }", "\t}",
    "\tchain forward {", "\t\ttype filter hook forward priority filter - 11; policy accept;",
    "\t\tether saddr @hold_1 oifname != { \"lkvpn1\", \"br-lan\", \"br-guest\" } counter reject with icmpx admin-prohibited comment \"lookout vpn guard (boot)\"",
    "\t\tether saddr @hold_2 oifname != { \"lkvpn2\", \"br-lan\", \"br-guest\" } counter reject with icmpx admin-prohibited comment \"lookout vpn guard (boot)\"",
    "\t}", "}", "" }, "\n"))
  T.ok(not two:find("bad", 1, true) and not two:find("wg0", 1, true), "bad names, and a slot with no valid MAC, are left out")
  T.ok(not two:find("table inet lookout\n", 1, true), "never lookout's own table")
  -- the main table's script does not change for the guard
  T.eq(FN.script({ "02:00:5e:20:00:01" }), FN_BEFORE:format("\t\telements = { 02:00:5e:20:00:01 }\n"))
  T.eq(FN.GUARD, "/usr/share/nftables.d/ruleset-post/40-lookout-vpn.nft")
  T.eq(FN.GUARD, require("lookout.vpn").GUARD)
end)

T.test("fw_nft: addresses for the connection table delete (strict: anything else deletes every connection)", function()
  local good = { ["192.168.1.10"] = "192.168.1.10", ["10.0.0.1"] = "10.0.0.1", ["255.255.255.255"] = "255.255.255.255",
    ["fe80::1"] = "fe80::1", ["2001:DB8::A"] = "2001:db8::a", ["2001:db8:0:0:0:0:0:1"] = "2001:db8:0:0:0:0:0:1",
    ["::1"] = "::1", ["1::"] = "1::", ["1:2:3:4:5:6:7::"] = "1:2:3:4:5:6:7::", ["fd00:abcd:1234:5678:9abc:def0:1234:5678"] = "fd00:abcd:1234:5678:9abc:def0:1234:5678" }
  for i, o in pairs(good) do T.eq(FN.addr(i), o, i) end
  local bad = { "", " ", "\n", "x", "all", "0", "1", "-1", "0.0.0.0", "::", "0:0:0:0:0:0:0:0", "1.2.3", "1.2.3.4.5", "256.1.1.1", "01.2.3.4",
    "1.2.3.4 ", " 1.2.3.4", "1.2.3.4\n", "1.2.3.4\n5.6.7.8", "1.2.3.4/24", "1.2.3.4;reboot", "1.2.3.-4", "1..3.4", "1.2.3.4.",
    "0x1.2.3.4", "1234.1.1.1", "fe80::1%br-lan", "fe80::1/64", ":::", "1:::2", "::1::", "1::2::3", ":1::2", "1::2:", "1:2:3:4:5:6:7:8:9",
    "1:2:3:4:5:6:7", "1::2:3:4:5:6:7:8", "12345::1", "g::1", "::ffff:1.2.3.4", "fe80::1 ", "fe80::1\n", "\0", "1.2.3.4\0",
    string.rep("1", 40), string.rep("a:", 30), "2001:db8::1 2001:db8::2", "$(reboot)", "`reboot`", "1.2.3.4'", true, 1234, {}, nil }
  for i = 1, #bad + 1 do
    local v = bad[i]
    T.eq(FN.addr(v), nil, "refused: " .. T.show(v))
  end
  -- whatever addr() lets through has a ':' or a '.' (the kernel reads anything else as "all")
  for _, v in ipairs(bad) do local a = FN.addr(v); T.ok(a == nil or a:find("[:.]"), T.show(v)) end
end)

-- fw_nft's own sys calls, faked for the length of fn: files (path -> text | false), exec/run log
local function fake_sys(files, fn, run)
  local saved = {}
  local calls, writes = {}, {}
  local F = {}
  function F.exists(p) if files[p] ~= nil then return files[p] ~= false end; return false end
  function F.readf(p) return files[p] or nil end
  function F.open(p, mode)
    if mode == "r" then return nil end
    if files[p] == "ro" then return { setvbuf = function() end, write = function() return nil, "Input/output error" end, close = function() return true end } end
    local buf = {}
    return { setvbuf = function() end, write = function(self, d) buf[#buf + 1] = d; writes[#writes + 1] = { p, d }; return self end,
             close = function() files[p] = table.concat(buf); return true end }
  end
  function F.remove(p) calls[#calls + 1] = "rm " .. p; files[p] = nil; return true end
  function F.rename(a, b) calls[#calls + 1] = "mv " .. a .. " " .. b; files[b] = files[a]; files[a] = nil; return true end
  function F.mkdir(d) calls[#calls + 1] = "mkdir " .. d; return 0 end
  function F.exec(c) calls[#calls + 1] = c; return 0 end
  function F.run(c) calls[#calls + 1] = c; return run and run(c) or "" end
  function F.sh(c) calls[#calls + 1] = c; return run and run(c) or "" end
  for k, v in pairs(F) do saved[k] = sys[k]; sys[k] = v end
  local ok, err = pcall(fn, calls, writes)
  for k in pairs(F) do sys[k] = saved[k] end
  if not ok then error(err, 0) end
end

T.test("fw_nft: flush through /proc/net/nf_conntrack (one write per checked address), else conntrack", function()
  local files = { [FN.CT_PROC] = "", [FN.CONNTRACK] = "x" }
  fake_sys(files, function(calls, writes)
    local p = FN.new({ cfg = { run_dir = "/x" } })
    T.eq(p:flush_mode(), "proc")
    T.eq(p:flush({ "192.168.1.10", "fe80::A", "bad", "", "0.0.0.0", "192.168.1.10", "fe80::1%br-lan", 7 }), "proc")
    T.same(writes, { { FN.CT_PROC, "192.168.1.10\n" }, { FN.CT_PROC, "fe80::a\n" } }, "only full literals, once each")
    T.same(calls, {}, "no command")
    T.eq(p:flush({ "", "all", "x" }), nil, "nothing valid: nothing written")
    T.eq(#writes, 2)
    T.eq(p:flush(nil), nil); T.eq(p:flush("1.2.3.4"), nil)
  end)
  -- a kernel without the patch refuses the write: the tool, from then on
  files = { [FN.CT_PROC] = "ro", [FN.CONNTRACK] = "x" }
  fake_sys(files, function(calls, writes)
    local p = FN.new({})
    T.eq(p:flush({ "192.168.1.10", "2001:db8::1" }), "conntrack")
    T.same(calls, { "conntrack -D -s 192.168.1.10 >/dev/null 2>&1; conntrack -D -d 192.168.1.10 >/dev/null 2>&1",
                    "conntrack -D -f ipv6 -s 2001:db8::1 >/dev/null 2>&1; conntrack -D -f ipv6 -d 2001:db8::1 >/dev/null 2>&1" })
    T.eq(p:flush_mode(), "conntrack")
    T.same(writes, {})
  end)
  -- neither
  fake_sys({}, function(calls)
    local p = FN.new({})
    T.eq(p:flush_mode(), nil); T.eq(p:flush({ "192.168.1.10" }), nil); T.same(calls, {})
  end)
  -- a block deletes the device's connections the same way
  fake_sys({ [FN.CT_PROC] = "" }, function(calls, writes)
    local p = FN.new({})
    T.eq(p:block("02:00:5e:20:00:32", { "192.168.1.32", "x; reboot" }), true)
    T.same(writes, { { FN.CT_PROC, "192.168.1.32\n" } })
    T.eq(calls[1], "nft add element inet lookout blocked { 02:00:5e:20:00:32 } 2>&1")
  end)
end)

-- actions.lua block: the addresses the neighbour tables hold for the device go to the firewall
-- probe, so its open connections end too (only a probe that can delete them is asked to)
T.test("block: the device's IPv4 and IPv6 neighbours reach the firewall probe (link-local left out)", function()
  local A = require "lookout.actions"
  local MAC = "02:00:5e:20:00:32"
  local ARP = "IP address       HW type     Flags       HW address            Mask     Device\n" ..
              "192.168.1.32     0x1         0x2         02:00:5E:20:00:32     *        br-lan\n" ..
              "192.168.1.33     0x1         0x2         02:00:5e:20:00:33     *        br-lan\n" ..
              "192.168.2.32     0x1         0x2         02:00:5e:20:00:32     *        br-guest\n"
  local NEIGH = "2001:db8::32 dev br-lan lladdr 02:00:5e:20:00:32 REACHABLE\n" ..
                "fe80::32 dev br-lan lladdr 02:00:5e:20:00:32 STALE\n" ..
                "2001:db8::33 dev br-lan lladdr 02:00:5e:20:00:33 STALE\n" ..
                "2001:db8::99 dev br-lan  FAILED\n"
  local rf, sh = sys.readf, sys.sh
  local seen, cmds = {}, {}
  sys.readf = function(p) if p == "/proc/net/arp" then return ARP end; return rf(p) end
  sys.sh = function(c) cmds[#cmds + 1] = c; if c == "ip -6 neigh show" then return NEIGH end; return sh(c) end
  local tmp = T.tmpdir()
  local ok, err = pcall(function()
    local wifi = { kick = function() end }
    local fw = { block = function(_, mac, ips) seen[#seen + 1] = { mac, ips } end, flush = function() end }
    local H = A.new({ cfg = { topology = "router" }, base = tmp, data = tmp, run = tmp, fw = fw, wifi = wifi })
    T.same(H.block({ mac = MAC }), { ok = true, blocked = true })
    T.same(seen[1], { MAC, { "192.168.1.32", "192.168.2.32", "2001:db8::32" } })
    -- iptables (no flush): no neighbour read, no addresses
    cmds = {}
    local fw2 = { block = function(_, mac, ips) seen[#seen + 1] = { mac, ips } end }
    H = A.new({ cfg = { topology = "router" }, base = tmp, data = tmp, run = tmp, fw = fw2, wifi = wifi })
    H.block({ mac = MAC })
    T.same(seen[2], { MAC }); T.same(cmds, {})
  end)
  sys.readf, sys.sh = rf, sh
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

T.test("fw_nft: the boot guard file: checked, then renamed into place and loaded; removed with its table", function()
  local G = FN.GUARD
  local text = FN.guard_script(HOLD)
  local files = {}
  fake_sys(files, function(calls)
    local p = FN.new({ cfg = { run_dir = "/x" } })
    T.eq(p:guard_sync(text), true)
    T.eq(files[G], text); T.eq(files[G .. ".tmp"], nil)
    T.same(calls, { "mkdir /usr/share/nftables.d/ruleset-post", "nft -c -f " .. G .. ".tmp 2>&1", "mv " .. G .. ".tmp " .. G, "nft -f " .. G .. " 2>&1" },
           "checked before it is moved; the firewall never includes the .tmp name")
    -- removal: the file and the table
    for k in pairs(calls) do calls[k] = nil end
    T.eq(p:guard_sync(nil), true)
    T.eq(files[G], nil)
    T.same(calls, { "rm " .. G, "nft delete table inet lookout_guard 2>&1" })
    T.eq(p:guard_sync("table inet lookout\n"), nil, "only a guard script")
  end)
  -- nft refuses the check: the file in place stays as it was, nothing loaded
  files = { [G] = "old" }
  fake_sys(files, function(calls)
    local p = FN.new({})
    local ok, err = p:guard_sync(text)
    T.eq(ok, nil); T.match(err, "nft refused the boot guard")
    T.eq(files[G], "old"); T.eq(files[G .. ".tmp"], nil)
    for _, c in ipairs(calls) do T.ok(not c:find("^mv ") and not c:find("^nft %-f"), c) end
  end, function(c) if c:find("nft -c", 1, true) then return "Error: syntax error" end; return "" end)
  -- tables: exact names (lookout_guard is not lookout)
  T.same(FN.parse_tables("table inet fw4\ntable inet lookout_guard\n"), { ["inet fw4"] = true, ["inet lookout_guard"] = true })
  fake_sys({}, function()
    T.same(FN.new({}):tables(), { fw4 = true, table = false, guard = true })
  end, function() return "table inet fw4\ntable inet lookout_guard\n" end)
end)

T.test("fw_nft: a rebuild after vpn_sync (a block, its fallback) keeps the VPN sets", function()
  replay(G .. "jio-pppoe", function(tmp)
    local p = FN.new({ cfg = { run_dir = tmp } })
    T.eq(p:vpn_sync(VSPEC, { "02:00:5e:20:00:01" }), true)
    T.eq(T.readf(tmp .. "/fw-block.nft"), FN.script({ "02:00:5e:20:00:01" }, VSPEC))
    T.eq(p:sync({ "02:00:5e:20:00:31" }), true)
    T.eq(T.readf(tmp .. "/fw-block.nft"), FN.script({ "02:00:5e:20:00:31" }, VSPEC), "sync keeps the last VPN part")
    T.match(T.readf(tmp .. "/fw-block.nft"), "set vpn_1 {")
    T.eq(p:vpn_sync(nil, { "02:00:5e:20:00:31" }), true)
    T.eq(T.readf(tmp .. "/fw-block.nft"), FN.script({ "02:00:5e:20:00:31" }), "no VPN part: back to the plain table")
  end)
end)

-- nft refuses the VPN part (vpn.lua retries; Health says so): the table in place keeps the part
-- last loaded; with no table at all, one is built with that part, so the owner's blocks hold.
-- The part loaded is written for other processes: a block in the API's own probe rebuilds with it.
T.test("fw_nft: vpn_sync refused keeps the last part; the API's probe rebuilds with lookoutd's part", function()
  local tmp = T.tmpdir()
  local run, sh = sys.run, sys.sh
  local refuse, has_table, loads = false, true, {}
  sys.run = function(c)
    if c:find("^nft %-f ") then
      if refuse and T.readf(tmp .. "/fw-block.nft"):find("vpn_mark", 1, true) then return "Error: Could not process rule: No such file or directory\n" end
      loads[#loads + 1] = T.readf(tmp .. "/fw-block.nft"); has_table = true
    end
    return ""
  end
  sys.sh = function(c)
    if c == "nft list tables" then return has_table and "table inet fw4\ntable inet lookout\n" or "table inet fw4\n" end
    if c == "nft list chain inet lookout vpn_mark" then
      return (loads[#loads] or ""):find("vpn_mark", 1, true) and "table inet lookout {\n\tchain vpn_mark {\n" or ""
    end
    return ""
  end
  local ok, err = pcall(function()
    local B1, B2 = { "02:00:5e:20:00:01" }, { "02:00:5e:20:00:02" }
    local p = FN.new({ cfg = { run_dir = tmp } })
    T.eq(p:vpn_loaded(), false)
    T.eq(p:vpn_sync(VSPEC, B1), true); T.eq(p:vpn_loaded(), true)
    T.ok(T.readf(tmp .. "/" .. FN.SPEC), "the loaded part is written for other processes")
    -- a second part, refused: the error comes back, the first part stays the one a rebuild carries
    local V2 = { lans = { "br-lan" }, conns = { { slot = 2, dev = "lkvpn2", macs = { "02:00:5e:20:00:09" } } } }
    refuse = true
    local r, e = p:vpn_sync(V2, B1)
    T.eq(r, nil); T.match(e, "Could not process rule")
    T.eq(#loads, 1, "nothing more loaded (the table in place stays)")
    refuse = false
    T.eq(p:sync(B2), true)
    T.eq(loads[#loads], FN.script(B2, VSPEC), "a later rebuild carries the part that loaded, not the refused one")
    -- the API's own probe (a block's fallback as root): lookoutd's part from the run dir
    local api = FN.new({ cfg = { run_dir = tmp } })
    T.eq(api:sync(B1), true)
    T.eq(loads[#loads], FN.script(B1, sys.loadjson(tmp .. "/" .. FN.SPEC)), "the VPN sets stay through a block")
    T.match(loads[#loads], "set vpn_1 {")
    -- refused with no table at all (boot): the table is built without the refused part, blocks in
    has_table, refuse = false, true
    local n = #loads
    local q = FN.new({ cfg = { run_dir = tmp } })
    os.remove(tmp .. "/" .. FN.SPEC)
    T.eq(q:vpn_sync(VSPEC, B2), nil)
    T.eq(#loads, n + 1); T.eq(loads[#loads], FN.script(B2), "the blocks hold")
    T.eq(T.readf(tmp .. "/" .. FN.SPEC), nil, "a part that never loaded is not written")
    -- no VPN part any more: the file goes
    refuse = false
    T.eq(p:vpn_sync(VSPEC, B1), true); T.ok(T.readf(tmp .. "/" .. FN.SPEC))
    T.eq(p:vpn_sync(nil, B1), true); T.eq(T.readf(tmp .. "/" .. FN.SPEC), nil)
    T.eq(api:sync(B1), true); T.eq(loads[#loads], FN.script(B1), "and the API's rebuild has none")
  end)
  sys.run, sys.sh = run, sh
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

T.test("fw_nft: parse the real set listing and flowtables (25.12 quotes device names, 24.10 does not)", function()
  T.same(FN.parse_set(text("text/nft-list-table-lookout.lab-25.12.6.txt")), { "02:00:5e:30:00:03", "02:00:5e:30:00:0a" })
  T.same(FN.parse_set(""), {})
  for _, v in ipairs({ "25.12.6", "24.10.4" }) do
    local f = FN.parse_flowtables(text("container-" .. v .. "/cmd/nft_list_flowtables"))
    T.eq(#f, 1, v); T.eq(f[1].name, "ft"); T.eq(f[1].table, "fw4"); T.eq(f[1].family, "inet"); T.eq(f[1].hw, false); T.eq(f[1].counter, true)
    T.same(f[1].devices, { "br-guest", "br-lan", "eth1.100", "wan" }, v)
  end
  local p = FN.parse_flowtables(text("text/fw4-print-hw-fallback.lab-25.12.6.txt"))
  T.same(p[1].devices, { "br-guest", "br-lan", "eth1.100", "wan" }); T.eq(p[1].hw, false)
  local hw = FN.parse_flowtables(text("jio-pppoe/cmd/nft_list_flowtables"))
  T.eq(hw[1].hw, true); T.same(hw[1].devices, { "lan1", "lan2", "lan3", "wan" })
end)

T.test("fw_nft: offload state", function()
  local fw = U.uci("firewall.@defaults[0]=defaults\nfirewall.@defaults[0].flow_offloading='1'\nfirewall.@defaults[0].flow_offloading_hw='1'\n")
  -- fw4 falls back to software offload when the hardware cannot: the ruleset is the truth
  local r = FN.offload_from(fw, { { name = "ft", table = "fw4", devices = { "wan" }, hw = false } }, { "N\n", false })
  T.eq(r.software, true); T.eq(r.hardware, false); T.eq(r.uci_hardware, true); T.eq(r.wed, false)
  r = FN.offload_from(U.uci(""), {}, {})
  T.eq(r.software, false); T.eq(r.hardware, false); T.eq(r.wed, nil)
  r = FN.offload_from(fw, nil, { false, "Y\n" })   -- nft unreadable: fall back to UCI
  T.eq(r.software, true); T.eq(r.hardware, true); T.eq(r.wed, true)
  replay(G .. "jio-pppoe", function()
    local s, why = FN.detect(); T.eq(s, 80); T.eq(why, "nftables with fw4")
    local o = FN.new({ cfg = { run_dir = "/x" } }):offload()
    T.eq(o.software, true); T.eq(o.hardware, true); T.eq(o.wed, true); T.eq(o.flowtable, "ft")
  end)
  replay(G .. "container-25.12.6", function()
    local o = FN.new({}):offload()
    T.eq(o.software, true); T.eq(o.hardware, false); T.eq(o.wed, nil)
  end)
  replay("airtel", function() T.eq(FN.detect(), 0) end)
end)

T.test("fw_nft: sync writes the table file into the run dir; list and status", function()
  replay(G .. "jio-pppoe", function(tmp)
    local p = FN.new({ cfg = { run_dir = tmp } })
    T.eq(p:sync({ "02:00:5e:20:00:31" }), true)
    T.eq(T.readf(tmp .. "/fw-block.nft"), FN.script({ "02:00:5e:20:00:31" }))
    T.same(p:list(), { "02:00:5e:20:00:31" })
    T.same(p:status(), { fw4 = true, table = true, guard = false, count = 1 })
    T.eq(p:block("zz"), nil); T.eq(p:unblock("zz"), nil)
    T.eq(p:block("02:00:5e:20:00:32", { "192.168.1.32" }), true)
  end)
end)

------------------------------------------------------------------ dnsmasq_uci
local DQ = require "lookout.probes.dnsmasq_uci"

T.test("dnsmasq_uci: real 25.12 config with query logging on", function()
  replay(G .. "container-25.12.6", function()
    T.eq((DQ.detect()), 70)
    local p = DQ.new({ cfg = { run_dir = "/tmp/lookout", adblock_hosts = "/tmp/lookout/adblock.hosts" } })
    local i = p:instances()[1]
    T.eq(i.section, "dhcp.@dnsmasq[0]"); T.eq(i.logqueries, true); T.eq(i.logfile, "/tmp/lookout/dns.log")
    T.same(i.addnhosts, { "/tmp/lookout/adblock.hosts" }); T.eq(i.port, 53); T.eq(i.leasefile, "/tmp/dhcp.leases")
    T.eq(i.confdir, "/tmp/dnsmasq.cfg01411c.d", "anonymous section: conf-dir named after the uci -X id")
    local s = p:status()
    T.same(s, { source = "dnsmasq", running = true, port = 53, log_path = "/tmp/lookout/dns.log", logging = true,
                covers_all_clients = true, adblock_listed = true })
    T.eq(p:log_path(), "/tmp/lookout/dns.log")
    T.same(p:pids(), { 3026 })
    local dns = require("lookout.probes.dns_dnsmasq")
    local probe = dns.new({ cfg = { run_dir = "/tmp/lookout" }, probes = { dns_setup = p } })
    T.eq(probe:activity(), 106)
    T.same({ probe:setup(true) }, { nil, "manual", true })
    local plan, why = p:setup(true); T.eq(plan, nil); T.eq(why, "nothing to change")
    plan = p:setup(false)
    T.same(plan.changes, { "uci delete dhcp.@dnsmasq[0].logqueries", "uci delete dhcp.@dnsmasq[0].logfacility",
                           "uci del_list dhcp.@dnsmasq[0].addnhosts='/tmp/lookout/adblock.hosts'", "uci commit dhcp" })
    T.eq(plan.needs_restart, true)
  end)
end)

-- what pidof dnsmasq lists on OpenWrt 25.12.6 with dnsmasq in a procd jail (captured): the ujail
-- wrapper (comm "dnsmasq", parent procd), the daemon (parent the wrapper), init script shells
-- (comm "dnsmasq", busybox), and a child per open TCP DNS connection (parent the daemon)
T.test("dnsmasq_uci: daemons() keeps only main dnsmasq daemons", function()
  local Z = "\0"
  local procs = {
    [30223] = { "30223 (dnsmasq) S 1 30223 30223 0 -1", "/sbin/ujail" .. Z .. "-t" .. Z .. "5" .. Z .. "-n" .. Z .. "dnsmasq" .. Z },
    [30252] = { "30252 (dnsmasq) S 30223 30252 30252 0 -1", "/usr/sbin/dnsmasq" .. Z .. "-C" .. Z .. "/var/etc/dnsmasq.conf.cfg01411c" .. Z .. "-k" .. Z },
    [30301] = { "30301 (dnsmasq) S 30252 30252 30252 0 -1", "/usr/sbin/dnsmasq" .. Z .. "-C" .. Z .. "/var/etc/dnsmasq.conf.cfg01411c" .. Z .. "-k" .. Z },
    [30400] = { "30400 (dnsmasq) S 29990 29990 29990 0 -1", "/bin/sh" .. Z .. "/etc/rc.common" .. Z .. "/etc/init.d/dnsmasq" .. Z .. "restart" .. Z },
    [30410] = { "30410 (dnsmasq) S 1 29990 29990 0 -1", "/bin/sh" .. Z .. "/etc/rc.common" .. Z .. "/etc/init.d/dnsmasq" .. Z .. "restart" .. Z },
    [4100] = { "4100 (dns) masq) S 1 4100 4100 0 -1", "/usr/sbin/dnsmasq" .. Z .. "-k" .. Z },
    [29990] = { "29990 (ash) S 1 29990 29990 0 -1", "-ash" .. Z },
    [1] = { "1 (procd) S 0 1 1 0 -1", "/sbin/procd" .. Z },
    -- a TCP child whose daemon is gone (no /proc entry), or a zombie (empty cmdline)
    [31001] = { "31001 (dnsmasq) S 30999 30252 30252 0 -1", "/usr/sbin/dnsmasq" .. Z .. "-k" .. Z },
    [31002] = { "31002 (dnsmasq) S 31003 30252 30252 0 -1", "/usr/sbin/dnsmasq" .. Z .. "-k" .. Z },
    [31003] = { "31003 (dnsmasq) Z 1 30252 30252 0 -1", "" },
    [31004] = { "31004 (my-dnsmasq) S 1 31004 31004 0 -1", "/usr/sbin/my-dnsmasq" .. Z },
    [31005] = { "31005 (dnsmasq) S 1 31005 31005 0 -1", "/usr/sbin/dnsmasq" },
    [31006] = { "31006 (dnsmasq) S 1 31006 31006 0 -1", "dnsmasq" .. Z .. "-C" .. Z .. "/var/etc/dnsmasq.conf.second" .. Z },
  }
  local stats = {}
  local function readf(p)
    local pid, f = p:match("^/proc/(%d+)/(%a+)$")
    if f == "stat" then stats[#stats + 1] = tonumber(pid) end
    local e = procs[tonumber(pid)]
    return e and (f == "stat" and e[1] or e[2]) or nil
  end
  T.same(DQ.daemons("30252 30223\n", readf), { 30252 }, "jail wrapper and daemon")
  T.same(DQ.daemons("30301 30252 30223\n", readf), { 30252 }, "daemon and a TCP child")
  T.same(DQ.daemons("30410 30400\n", readf), {}, "init shell and a leftover shell, no daemon")
  T.same(DQ.daemons("4100\n", readf), { 4100 }, "no jail: parent procd; comm with a parenthesis")
  T.same(DQ.daemons("", readf), {}, "nothing running")
  T.same(DQ.daemons("30252 30999 30223\n", readf), { 30252 }, "a pid gone before /proc is read")
  T.same({ DQ.daemons("30252 30223\n", readf) }, { { 30252 }, { 30252, 30223 } }, "and every pid pidof listed")
  T.same(DQ.daemons("31001\n", readf), {}, "parent gone: unknown, not counted")
  T.same(DQ.daemons("31002 31003\n", readf), {}, "parent a zombie (empty cmdline): unknown, not counted")
  T.same(DQ.daemons("31004\n", readf), {}, "another binary whose name ends in dnsmasq")
  T.same(DQ.daemons("31005\n", readf), { 31005 }, "a cmdline without a trailing NUL")
  T.same(DQ.daemons("30252 31006 30223\n", readf), { 30252, 31006 }, "two daemons")
  stats = {}
  DQ.daemons("30223 30400 30252\n", readf)
  T.same(stats, { 30252 }, "stat is read only for the dnsmasq binary")
end)

T.test("dnsmasq: activity caches eligibility, but refreshes resolver counters", function()
  replay(G .. "container-25.12.6", function()
    local dns = require "lookout.probes.dns_dnsmasq"
    local clock, reads, total = 1000, 0, 100
    local time, ubus = sys.time, sys.ubus
    local instance = { port = 53, logqueries = true, logfile = "/tmp/lookout/dns.log" }
    local instances = { instance }
    local probe = dns.new({ cfg = { run_dir = "/tmp/lookout" }, probes = { dns_setup = {
      instances = function() reads = reads + 1; return instances end,
    } } })
    sys.time = function() return clock end
    sys.ubus = function() return { dns_queries_forwarded = total, dns_local_answered = 0 } end
    local ok, err = pcall(function()
      T.eq(probe:activity(), 100)
      clock, total = 1030, 101
      T.eq(probe:activity(), 101); T.eq(reads, 1)
      clock, instances = 1120, { instance, instance }
      T.eq(probe:activity(), nil); T.eq(reads, 2)
      clock, instances = 1150, { instance }
      T.eq(probe:activity(), nil); T.eq(reads, 2)
      clock = 1240
      T.eq(probe:activity(), 101); T.eq(reads, 3)
    end)
    sys.time, sys.ubus = time, ubus
    if not ok then error(err, 0) end
  end)
end)

T.test("dnsmasq_uci: Jio default config (logging off), port 0, named sections", function()
  replay(G .. "jio-pppoe", function()
    local p = DQ.new({ cfg = { run_dir = "/tmp/lookout" } })
    local s = p:status()
    T.eq(s.logging, false); T.eq(s.note, "logqueries_off"); T.eq(s.running, true); T.eq(p:log_path(), nil)
    T.same(p:pids(), { 2201 })
    local plan = p:setup(true)
    T.same(plan.changes, { "uci set dhcp.@dnsmasq[0].logqueries='1'", "uci set dhcp.@dnsmasq[0].logfacility='/tmp/lookout/dns.log'",
                           "uci add_list dhcp.@dnsmasq[0].addnhosts='/tmp/lookout/adblock.hosts'", "uci commit dhcp" },
           "a list outside /tmp/hosts: setup names it, or the ad block would block nothing")
    T.eq(plan.restart, "/etc/init.d/dnsmasq restart")
    -- an install set up before that: the ad block wires the list in when it is turned on
    local ran, exec = {}, sys.exec
    sys.exec = function(c) ran[#ran + 1] = c; return 0 end
    local ok, changed = pcall(p.wire_adblock, p)
    sys.exec = exec
    T.ok(ok, changed); T.eq(changed, true)
    T.same(ran, { "uci add_list dhcp.@dnsmasq[0].addnhosts='/tmp/lookout/adblock.hosts' && uci commit dhcp && /etc/init.d/dnsmasq restart >/dev/null 2>&1" })
    local AH = require "lookout.probes.adblock_hosts"
    local ab = AH.new({ cfg = { run_dir = "/tmp/lookout", data_dir = "/tmp/x" }, probes = { dns_setup = { wire_adblock = function() return true end } } })
    T.eq(ab:wire(false), true)
    T.eq(AH.new({ cfg = {}, probes = {} }):wire(), false, "no dns_setup probe (a vendor module owns dnsmasq): nothing to do")
  end)
  replay(G .. "container-25.12.6", function()
    local ran, exec = {}, sys.exec
    sys.exec = function(c) ran[#ran + 1] = c; return 0 end
    local changed = DQ.new({ cfg = { run_dir = "/tmp/lookout" } }):wire_adblock()
    sys.exec = exec
    T.eq(changed, false); T.same(ran, {}, "already listed: no restart")
  end)
  -- after a reboot /tmp is empty: wire() builds the list again (adblock.sh sends dnsmasq SIGHUP)
  local AH = require "lookout.probes.adblock_hosts"
  local ran, exec, exists = {}, sys.exec, sys.exists
  sys.exec = function(c) ran[#ran + 1] = c; return 0 end
  sys.exists = function() return false end
  local ab = AH.new({ cfg = { run_dir = "/tmp/lk", data_dir = "/tmp/x", base = "/usr/lib/lookout", adblock_hosts = "/tmp/hosts/lookout-adblock.hosts" },
                      scriptenv = "LOOKOUT_ABHOSTS=/tmp/hosts/lookout-adblock.hosts ", probes = {} })
  local w = ab:wire()
  local w2 = ab:wire(false)
  sys.exec, sys.exists = exec, exists
  T.eq(w, false); T.eq(w2, false)
  T.same(ran, { "LOOKOUT_ABHOSTS=/tmp/hosts/lookout-adblock.hosts /usr/lib/lookout/adblock.sh apply </dev/null >/dev/null 2>&1 &" }, "built once; set() builds it itself")
  -- stock OpenWrt dnsmasq reads every file in /tmp/hosts: nothing to add to its config
  local i = DQ.instances(U.uci("dhcp.@dnsmasq[0]=dnsmasq\n"))[1]
  T.eq(DQ.reads(i, "/tmp/hosts/lookout-adblock.hosts"), true)
  T.eq(DQ.reads(i, "/tmp/lookout/adblock.hosts"), false)
  T.same(DQ.plan({ i }, true, nil, "/tmp/hosts/lookout-adblock.hosts").changes, { "uci set dhcp.@dnsmasq[0].logqueries='1'", "uci commit dhcp" },
         "no addnhosts for a list in /tmp/hosts")
  local ig = DQ.instances(U.uci("dhcp.@dnsmasq[0]=dnsmasq\ndhcp.@dnsmasq[0].ignore_hosts_dir='1'\n"))[1]
  T.eq(DQ.reads(ig, "/tmp/hosts/lookout-adblock.hosts"), false, "ignore_hosts_dir: named in addnhosts instead")
  local inst = DQ.instances(U.uci("dhcp.main=dnsmasq\ndhcp.main.port='0'\ndhcp.main.logqueries='1'\n"))
  T.eq(inst[1].section, "dhcp.main"); T.eq(inst[1].confdir, "/tmp/dnsmasq.main.d")
  T.eq(DQ.instances(U.uci("dhcp.@dnsmasq[0]=dnsmasq\n"))[1].confdir, nil, "anonymous id unknown")
  T.same(DQ.section_ids("dhcp.cfg01411c=dnsmasq\ndhcp.lan=dhcp\ndhcp.x=dnsmasq\n"), { "cfg01411c", "x" })
  local s = DQ.status_from(inst, "/tmp/lookout/dns.log", nil, true)
  T.eq(s.covers_all_clients, false); T.eq(s.note, "dns_disabled"); T.eq(s.logging, false)
  T.eq(DQ.status_from(DQ.instances(U.uci("dhcp.@dnsmasq[0]=dnsmasq\ndhcp.@dnsmasq[0].logqueries='1'\n")), nil, nil, true).note, "logs_to_syslog")
  T.eq(DQ.status_from({}, nil, nil, false).note, "no_dnsmasq_config")
end)

------------------------------------------------------------------ storage
local ST = require "lookout.probes.storage"

T.test("storage: classify mounts", function()
  local m = ST.parse_mounts("/dev/sda1 /mnt/My\\040Disk ext4 rw,relatime 0 0\n/dev/root /rom squashfs ro 0 0\n")
  T.eq(m[1].path, "/mnt/My Disk"); T.eq(m[1].rw, true); T.eq(m[2].rw, false)
  local fi = ST.fstab_info(U.uci("fstab.@global[0]=global\nfstab.@global[0].anon_mount='1'\nfstab.@mount[0]=mount\nfstab.@mount[0].target='/overlay'\nfstab.@mount[0].enabled='1'\n"))
  local function k(line, f) return ST.classify(ST.parse_mounts(line)[1], f) end
  T.eq(k("/dev/mtdblock5 /overlay jffs2 rw,noatime 0 0"), "flash_nor")
  T.eq(k("/dev/ubi0_5 /overlay ubifs rw,noatime 0 0"), "flash_nand")
  T.eq(k("/dev/sda1 /overlay ext4 rw 0 0"), "extroot")
  T.eq(k("/dev/mmcblk0p3 /overlay ext4 rw 0 0", fi), "extroot", "fstab says /overlay is an extroot")
  T.eq(k("/dev/mmcblk0p3 /overlay ext4 rw 0 0"), "emmc")
  T.eq(k("/dev/loop0 /overlay f2fs rw,lazytime 0 0"), "emmc")
  T.eq(k("/dev/root / ext4 rw,noatime 0 0"), "emmc", "x86 ext4 image")
  T.eq(k("/dev/sda1 /mnt/sda1 exfat rw 0 0"), "usb_fat"); T.eq(k("/dev/nvme0n1p1 /mnt/nvme btrfs rw 0 0"), "usb")
  T.eq(k("tmpfs /tmp tmpfs rw 0 0"), "ram"); T.eq(k("tmpfs /dev tmpfs rw 0 0"), nil); T.eq(k("/dev/root /rom squashfs ro 0 0"), nil)
  T.eq(k("overlayfs:/overlay / overlay rw 0 0"), nil); T.eq(k("/dev/sdb1 /mnt/x ext4 ro 0 0"), nil)
  T.eq(ST.at_boot({ path = "/mnt/sdc1", device = "/dev/sdc1" }, fi), true, "anon_mount")
  T.eq(ST.at_boot({ path = "/srv", device = "/dev/sdc1" }, fi), false)
  T.eq(ST.at_boot({ path = "/mnt/sdc1" }, { present = false }), nil)
end)

T.test("storage: candidates on the Jio fixture (USB first, FAT stick not in fstab last but RAM)", function()
  replay(G .. "jio-pppoe", function()
    T.eq((ST.detect()), 50)
    local c = ST.new({}):candidates()
    local got = {}; for _, x in ipairs(c) do got[#got + 1] = x.kind .. ":" .. x.path .. ":" .. x.rank end
    T.same(got, { "usb:/mnt/sda1:1", "flash_nand:/overlay:3", "usb_fat:/mnt/sdb1:5", "ram:/tmp:6" })
    T.eq(c[1].at_boot, true); T.eq(c[1].suggest, "/mnt/sda1/lookout"); T.eq(c[1].free, (30298176 - 1203112) * 1024)
    T.eq(c[2].suggest, "/srv/lookout"); T.eq(c[2].persistent, true); T.eq(c[2].note, nil)
    T.eq(c[3].note, "not_at_boot"); T.eq(c[3].at_boot, false)
    T.eq(c[4].persistent, false); T.eq(c[4].note, "wiped_on_reboot")
  end)
  local low = ST.build(ST.parse_mounts("/dev/ubi0_5 /overlay ubifs rw 0 0\ntmpfs /tmp tmpfs rw 0 0\n"), { present = false },
                       { ["/overlay"] = { total = 20e6, used = 15e6, free = 5e6 } }, { { path = "/tmp/vendor", note = "vendor area" } })
  T.eq(low[1].kind, "vendor"); T.eq(low[2].note, "low_space"); T.eq(low[2].rank, 5)
  replay(G .. "container-25.12.6", function()
    for _, x in ipairs(ST.new({}):candidates() or {}) do T.ok(not x.path:match("^/etc/"), "docker bind mounts are not offered") end
  end)
end)

------------------------------------------------------------------ crash_ramoops
local CR = require "lookout.probes.crash_ramoops"

T.test("crash_ramoops: oops formats per architecture", function()
  local c = CR.parse_crash(text("jio-pppoe/fs/sys/fs/pstore/dmesg-ramoops-0"))
  T.eq(c.kind, "panic"); T.eq(c.arch, "arm64"); T.eq(c.fn, "mt7915_mac_tx_free"); T.eq(c.module, "mt7915e")
  T.eq(c.reason, "Oops: Fatal exception in interrupt")
  T.match(c.text, "Unable to handle kernel NULL pointer dereference"); T.match(c.text, "in mt7915_mac_tx_free %[mt7915e%]")
  local a = CR.parse_crash(text("text/pstore-arm32.txt"))
  T.eq(a.kind, "oops"); T.eq(a.arch, "arm"); T.eq(a.fn, "ath10k_htt_rx_proc_rx_ind_hl"); T.eq(a.module, "ath10k_core")
  local m = CR.parse_crash(text("text/pstore-mips.txt"))
  T.eq(m.arch, "mips"); T.eq(m.fn, "mt7603_mac_sta_poll"); T.eq(m.module, "mt7603e"); T.eq(m.kind, "panic")
  local x = CR.parse_crash(text("text/pstore-x86.txt"))
  T.eq(x.arch, "x86"); T.eq(x.fn, "igc_poll"); T.eq(x.module, "igc")
  local w = CR.parse_crash(text("text/pstore-watchdog.txt"))
  T.eq(w.kind, "watchdog"); T.eq(w.fn, "mtk_ppe_check_skb"); T.eq(w.module, nil)
  T.eq(CR.parse_crash("[ 1.0] just a boot log\n"), nil); T.eq(CR.parse_crash(nil), nil)
end)

T.test("crash_ramoops: records, last_crash, reboots on the Jio fixture; no pstore elsewhere", function()
  replay(G .. "jio-pppoe", function()
    T.eq((CR.detect()), 70)
    local p = CR.new({})
    local r = p:records(); T.eq(#r, 2); T.eq(r[1].name, "dmesg-ramoops-0"); T.eq(r[2].kind, "console")
    local c = p:last_crash(); T.eq(c.raw_path, "/sys/fs/pstore/dmesg-ramoops-0"); T.eq(c.ts, 1796488850); T.eq(c.module, "mt7915e")
    T.eq(#p:reboots(0), 1); T.eq(p:reboots(0)[1].kind, "crash"); T.eq(#p:reboots(1796488851), 0)
  end)
  replay(G .. "container-25.12.6", function() T.eq((CR.detect()), 0) end)
end)

T.test("crash_ramoops: generic kernel-line filter", function()
  local keep, disc = CR.klog_class("6,1234,5678,-;mt7915e 0000:01:00.0: Message 000100ed (seq 12) timeout")
  T.eq(keep, true); T.eq(disc, false)
  T.eq((CR.klog_class("6,1,2,-;br-lan: port 2(lan2) entered forwarding state")), false)
  local k2, d2, mac = CR.klog_class("4,9,9,-;phy1-ap0: STA 02:00:5E:20:00:01 deauthenticated (reason 3)")
  T.eq(k2, true); T.eq(d2, true); T.eq(mac, "02:00:5e:20:00:01")
  T.eq((CR.klog_class("0,1,2,-;Kernel panic - not syncing")), true)
  T.eq((CR.klog_class("6,1,2,-;mt7915e chatty line", { klog_drop = { "chatty" } })), false)
  T.eq((CR.klog_class("6,1,2,-;RTW: something", { klog_keep = { "RTW" } })), true)
end)

------------------------------------------------------------------ selection (caps.select)
local CAPS = require "lookout.caps"

local function fakes(mods)
  return function(name)
    local m = mods[name:gsub("^lookout%.probes%.", "")]
    if m == nil then error("module not found") end
    return m
  end
end
local function mod(score, obj, why)
  return { detect = function() return score, why end, new = function() if obj == false then return nil, "boom" end; return obj or {} end }
end
local function dets(det, dom)
  local l = {}
  for _, d in ipairs(det) do if d.domain == dom then l[#l + 1] = d end end
  return l
end

T.test("caps.select: highest score wins, ties go to list order, pins win, new() failure falls through", function()
  local A, B, C = { n = "a" }, { n = "b" }, { n = "c" }
  local req = fakes({ a = mod(50, A), b = mod(80, B), c = mod(80, C), z = mod(0, {}), bad = mod(99, false),
                      oops = { detect = function() error("kaput") end, new = function() return {} end },
                      old = { sample = function() end } })
  local cands = { x = { "a", "b", "c" }, y = { "z", "missing", "old", "oops" }, w = { "bad", "a" }, v = { "a", "b" } }
  local o = { domains = { "x", "y", "w", "v" }, candidates = cands, require = req, pins = { v = "a" }, fallback = {} }
  local p, det, names = CAPS.select({}, o)
  T.eq(p.x, B, "80 beats 50; b before c on the tie"); T.eq(names.x, "b")
  local x = dets(det, "x")
  T.eq(#x, 3); T.eq(x[1].score, 50); T.eq(x[2].chosen, true); T.eq(x[2].pinned, false); T.eq(x[3].chosen, nil)
  -- missing modules and modules without detect()/new() are skipped quietly; a detect() error scores 0
  T.eq(p.y, nil); T.eq(names.y, nil)
  local y = dets(det, "y")
  T.eq(#y, 2); T.eq(y[1].name, "z"); T.eq(y[2].name, "oops"); T.eq(y[2].why, "detect_error"); T.match(y[2].error, "kaput")
  T.eq(p.w, A); T.match(dets(det, "w")[1].error, "^new_failed: boom")
  T.eq(p.v, A); T.eq(dets(det, "v")[1].pinned, true); T.eq(dets(det, "v")[1].chosen, true)
  -- the object carries where it came from
  T.eq(p.x.NAME, "b"); T.eq(p.x.DOMAIN, "x"); T.eq(p.x.SCORE, 80)
  -- a pin from the config (cfg.probes, cfg.probe_<domain>), a pinned probe that is missing, the pin "none"
  o.pins = nil
  local _, d2, n2 = CAPS.select({ cfg = { probes = { x = "c" } } }, o)
  T.eq(n2.x, "c"); T.eq(dets(d2, "x")[1].name, "c"); T.eq(dets(d2, "x")[1].pinned, true)
  local _, _, n4 = CAPS.select({ cfg = { probe_x = "a" } }, o)
  T.eq(n4.x, "a")
  local p3, d3, n3 = CAPS.select({ cfg = { P = { probes = { x = "nope" } } } }, o)
  T.eq(p3.x, B, "unavailable pin: the best detected one"); T.eq(n3.x, "b")
  T.eq(dets(d3, "x")[1].why, "not_installed")
  local p5, d5 = CAPS.select({ cfg = { probes = { x = "none" } } }, o)
  T.eq(p5.x, nil); T.eq(#dets(d5, "x"), 1); T.eq(dets(d5, "x")[1].why, "disabled")
  -- a core domain with nothing usable gets its fallback module anyway
  local p6, d6, n6 = CAPS.select({}, { domains = { "y" }, candidates = cands, require = req, fallback = { y = "z" } })
  T.ok(p6.y, "fallback object"); T.eq(n6.y, "z"); T.eq(dets(d6, "y")[1].chosen, true)
end)

T.test("caps.select: real modules on the Jio fixture; hosts composed with leases and ports", function()
  replay(G .. "jio-pppoe", function()
    local p, _, names = CAPS.select({ cfg = { run_dir = "/tmp/lookout", quirks = {} } })
    local want = { system = "system_ubus", net = "net_ubus", wifi = "wifi_hostapd", hosts = "hosts_neigh", leases = "hosts_leases",
                   ports = "hosts_fdb", fw = "fw_nft", dns_setup = "dnsmasq_uci", crash = "crash_ramoops", storage = "storage" }
    for d, id in pairs(want) do T.eq(names[d], id, d) end
    T.eq(p.wifi.SRC, "hostapd+iw"); T.eq(p.wifi.RETRIES, true); T.eq(p.fw.SRC, "nft"); T.eq(p.net.SRC, "ubus")
    local h = p.hosts
    T.ok(#h:leases() >= 10, "DHCP leases merged into hosts_p:leases()")
    local ports, meta = h:ports(); T.eq(ports["02:00:5e:20:00:30"], "lan1"); T.eq(type(meta.wifi), "table")
    T.ok(type(p.net:ping("192.0.2.1")) ~= "function", "net_ubus answers ping()")
  end)
end)

T.test("net_ubus: a switch port's hardware byte counters from ethtool -S (hardware flow offloading)", function()
  local NU = require "lookout.probes.net_ubus"
  -- MT7986 (mt7531 switch), the wan port, recorded on a JIDU6101 with OpenWrt 25.12.6
  local mt = "NIC statistics:\n     tx_packets: 254959\n     tx_bytes: 68275683\n     rx_packets: 313132\n     rx_bytes: 200477041\n" ..
             "     TxDrop: 0\n     TxUnicast: 1026294\n     TxBytes: 936800357\n     RxDrop: 0\n     RxUnicast: 2249839\n     RxBytes: 2656219065\n"
  T.same(NU.parse_ethtool(mt), { rx = 2656219065, tx = 936800357 }, "the MIB counters, not the kernel's rx_bytes")
  T.same(NU.parse_ethtool("NIC statistics:\n     RxGoodByte: 10\n     TxByte: 20\n"), { rx = 10, tx = 20 }, "qca8k")
  T.eq(NU.parse_ethtool("NIC statistics:\n     rx_bytes: 5\n     tx_bytes: 6\n"), nil, "software counters only: not used")
  T.eq(NU.parse_ethtool(""), nil)
end)

T.test("net_ubus: caches firewall/dhcp UCI metadata with mtime invalidation", function()
  local saved_ubus, saved_uci, saved_stat, saved_time = sys.ubus, sys.uci_show, sys.stat, sys.time
  local now_s, fw_mt, uci_calls, dump_calls = 1000, 100, 0, 0
  sys.time = function() return now_s end
  sys.stat = function(p)
    if p == "/etc/config/firewall" then return { mtime = fw_mt } end
    if p == "/etc/config/dhcp" then return { mtime = 100 } end
    return nil
  end
  sys.ubus = function(obj, method)
    if obj == "network.interface" and method == "dump" then
      dump_calls = dump_calls + 1
      return { interface = { { interface = "lan", up = true, proto = "static", l3_device = "br-lan", ["ipv4-address"] = { { address = "192.168.1.1", mask = 24 } } } } }
    end
    return {}
  end
  sys.uci_show = function(cfg)
    uci_calls = uci_calls + 1
    return ""
  end
  local p = NU.new()
  T.ok(p:topology(), "initial topology")
  T.eq(dump_calls, 1); T.eq(uci_calls, 2)
  -- after TTL (5s) but within UCI_TTL (60s) with same mtime: live dump refreshes, UCI stays cached
  now_s = now_s + 10
  T.ok(p:topology(), "second topology")
  T.eq(dump_calls, 2); T.eq(uci_calls, 2, "UCI reused within UCI_TTL")
  -- mtime bump on /etc/config/firewall invalidates UCI cache immediately
  now_s = now_s + 10; fw_mt = 200
  T.ok(p:topology(), "invalidated by mtime")
  T.eq(dump_calls, 3); T.eq(uci_calls, 4, "UCI reloaded on mtime change")
  -- explicit read_topology() always reloads UCI
  now_s = now_s + 1
  T.ok(p:read_topology(), "explicit read_topology")
  T.eq(dump_calls, 4); T.eq(uci_calls, 6)
  sys.ubus, sys.uci_show, sys.stat, sys.time = saved_ubus, saved_uci, saved_stat, saved_time
end)

T.test("wifi_hostapd.parse_clients: normalizes unsigned 32-bit signal and drops out-of-range values", function()
  local c = WH.parse_clients({ clients = {
    ["02:00:5e:20:00:51"] = { signal = 4294967241 },   -- -55 as uint32
    ["02:00:5e:20:00:52"] = { signal = -62 },
    ["02:00:5e:20:00:53"] = { signal = 0 },
    ["02:00:5e:20:00:54"] = { signal = 42 },
  } })
  T.eq(c["02:00:5e:20:00:51"].signal, -55, "uint32 -55 decoded to signed dBm")
  T.eq(c["02:00:5e:20:00:52"].signal, -62, "signed -62 preserved")
  T.eq(c["02:00:5e:20:00:53"].signal, nil, "0 dBm rejected so iw fills it")
  T.eq(c["02:00:5e:20:00:54"].signal, nil, "positive dBm rejected so iw fills it")
end)

T.test("domain rules: custom blocks work alone, skip duplicates and respect exceptions", function()
  local dir = T.tmpdir()
  local function apply()
    return os.execute("LOOKOUT_NOHUP=1 LOOKOUT_DATA=" .. dir .. " LOOKOUT_RUN=" .. dir .. " sh " .. T.ROOT .. "/router/adblock.sh apply")
  end
  T.writef(dir .. "/adblock.list", "auto.example\ncustom.example\nallowed.example\n")
  T.writef(dir .. "/adblock.deny", "custom.example\nallowed.example\n")
  T.writef(dir .. "/adblock.allow", "allowed.example\n")
  T.eq(apply(), 0)
  local custom = "0.0.0.0 custom.example\n:: custom.example\n"
  T.eq(T.readf(dir .. "/adblock.hosts"), custom)
  T.writef(dir .. "/adblock.on", "1")
  T.eq(apply(), 0)
  T.eq(T.readf(dir .. "/adblock.hosts"), custom .. "0.0.0.0 auto.example\n:: auto.example\n")
  T.eq(T.readf(dir .. "/adblock.count"), "2\n")
  os.execute("rm -rf " .. dir)
end)
