-- lib/lookout/vpn.lua: the per-device VPN engine. What to apply for every connection state and
-- device choice, the ip rule and route commands, the WireGuard readings, the firewall check, and
-- the engine's cycle (nothing when no connection exists; only what changed otherwise).
local T = ...
local VPN = require "lookout.vpn"
local S = require "lookout.settings"
local real = require "lookout.sys"

local A, B, C_, D, E_ = "02:00:5e:40:00:0a", "02:00:5e:40:00:0b", "02:00:5e:40:00:0c", "02:00:5e:40:00:0d", "02:00:5e:40:00:0e"

local CONF = [[
config vpn 'c1'
	option name 'Home VPN'
	option owner 'lookout'
	option iface 'lkvpn1'
	option dev 'lkvpn1'
	option kind 'wireguard'
	option down 'block'
	option dns '1'
	list dns4 '10.2.0.1'
	option server 'vpn.example.net'

config vpn 'c2'
	option name 'Work'
	option iface 'lkvpn2'
	option down 'direct'

config vpn 'c9'
	option iface 'lkvpn9'

config vpn 'c3'
	option iface 'bad name'
]]
local function conns() return VPN.conns(S.load(nil, { backend = "memory", text = CONF })) end

T.test("vpn: connections from the settings, device choices from vpn.json", function()
  local c = conns()
  T.eq(#c, 2, "c9 (no slot) and c3 (bad device name) are left out")
  T.same(c[1], { id = "c1", slot = 1, name = "Home VPN", owner = "lookout", iface = "lkvpn1", dev = "lkvpn1", kind = "wireguard",
                 enabled = true, down = "block", dns = true, dns4 = { "10.2.0.1" }, server = "vpn.example.net" })
  T.same(c[2], { id = "c2", slot = 2, name = "Work", owner = "lookout", iface = "lkvpn2", dev = "lkvpn2", kind = "wireguard",
                 enabled = true, down = "direct", dns = false, dns4 = {} })
  T.same(VPN.devices({ devices = { [A:upper()] = { via = "c1", down = "maybe", dns = "yes" }, bad = { via = "c1" },
                                   [B] = { via = "c7" }, [C_] = { via = "c2", down = "direct", dns = false } } }),
         { [A] = { via = "c1" }, [C_] = { via = "c2", down = "direct", dns = false } })
  T.same(VPN.devices(nil), {})
  T.eq(VPN.slot("c4"), 4); T.eq(VPN.slot("c5"), nil); T.eq(VPN.slot("c1; x"), nil)
  -- a device's own choice wins; DNS only where the connection has an address
  T.same({ VPN.choice({}, c[1]) }, { "block", true })
  T.same({ VPN.choice({ down = "direct", dns = false }, c[1]) }, { "direct", false })
  T.same({ VPN.choice({ dns = true }, c[2]) }, { "direct", false })
end)

T.test("vpn: spec for every connection state and device choice", function()
  local c = conns()
  -- A: c1 inherit (block, DNS on); B: c1 direct; C: c1 DNS off; D: c2 inherit (direct); E: c2 block, DNS on (c2 has no DNS address)
  local devs = { [A] = { via = "c1" }, [B] = { via = "c1", down = "direct" }, [C_] = { via = "c1", dns = false },
                 [D] = { via = "c2" }, [E_] = { via = "c2", down = "block", dns = true } }
  for _, s1 in ipairs({ "up", "connecting", "down", "stalled", "missing", "needs_firewall" }) do
    for _, s2 in ipairs({ "up", "down" }) do
      local sp = VPN.spec(c, devs, { c1 = { state = s1 }, c2 = { state = s2 } }, { "br-lan", "br-guest", "bad name" })
      local up1, up2 = s1 == "up", s2 == "up"
      T.same(sp.lans, { "br-guest", "br-lan" }, "home networks sorted, bad names dropped")
      T.eq(#sp.conns, 2)
      local p1, p2 = sp.conns[1], sp.conns[2]
      T.eq(p1.slot, 1); T.eq(p1.dev, "lkvpn1"); T.eq(p2.slot, 2)
      T.same(p1.macs, up1 and { A, B, C_ } or { A, C_ }, s1 .. ": c1 members (direct devices leave while it is not up)")
      T.same(p1.dns, up1 and { A, B } or { A }, s1 .. ": DNS through it")
      T.eq(p1.dns4, "10.2.0.1")
      T.same(p2.macs, up2 and { D, E_ } or { E_ }, s2 .. ": c2 members")
      T.same(p2.dns, {}); T.eq(p2.dns4, nil, "no DNS address: no DNS chain")
      T.same(VPN.members(sp), up1 and up2 and { [A] = 1, [B] = 1, [C_] = 1, [D] = 2, [E_] = 2 } or VPN.members(sp))
    end
  end
  -- a connection whose devices are all direct and that is down holds an empty set (the guard stays)
  local sp = VPN.spec(c, { [D] = { via = "c2" } }, { c2 = { state = "down" } }, {})
  T.same(sp.conns[1].macs, {})
  -- nothing assigned, or assigned to nothing that exists: no VPN part at all
  T.eq(VPN.spec(c, {}, {}, {}), nil)
  T.eq(VPN.spec(c, { [A] = { via = "c4" } }, {}, {}), nil)
  T.eq(VPN.spec({}, { [A] = { via = "c1" } }, {}, {}), nil)
  T.same(VPN.members(nil), {})
end)

T.test("vpn: ip rules and routes (tables 781-784, prefs 8100+10N, IPv4 only)", function()
  T.eq(VPN.rule_off_cmd(1), "while ip rule del pref 8110 2>/dev/null; do :; done; while ip rule del pref 8111 2>/dev/null; do :; done; ip route flush table 781 2>/dev/null")
  T.eq(VPN.route_cmd(3, "lkvpn3"), VPN.rule_off_cmd(3) .. "; "
    .. "ip rule add fwmark 0x03000000/0x0f000000 lookup main suppress_prefixlength 1 pref 8130; "
    .. "ip rule add fwmark 0x03000000/0x0f000000 lookup 783 pref 8131; "
    .. "ip route replace default dev lkvpn3 table 783 2>/dev/null; "
    .. "ip route replace unreachable default table 783 metric 65535 2>/dev/null")
  T.ok(not pcall(VPN.route_cmd, 1, "x; reboot"), "device names are checked")
  local all = VPN.clean_cmd()
  for n = 1, 4 do T.ok(all:find("ip route flush table 78" .. n, 1, true), "table 78" .. n); T.ok(all:find("pref 81" .. n .. "1", 1, true)) end
  -- a slot's own rules are IPv4 only; the only IPv6 rules are the exit node's three (Tailscale's
  -- network, main, unreachable)
  for n = 1, 4 do T.ok(not VPN.rule_off_cmd(n):find("-6", 1, true), "no IPv6 rules for slot " .. n) end
  local six = {}
  for p in all:gmatch("ip %-6 rule del pref (%d+)") do six[#six + 1] = p end
  T.same(six, { "5261", "5262", "5263" }, "IPv6: only the exit node's rules")
  -- down (an exit node not in use: tailscale0 stays up): the table keeps only its unreachable route
  T.eq(VPN.route_cmd(2, "tailscale0", true), VPN.rule_off_cmd(2) .. "; "
    .. "ip rule add fwmark 0x02000000/0x0f000000 lookup main suppress_prefixlength 1 pref 8120; "
    .. "ip rule add fwmark 0x02000000/0x0f000000 lookup 782 pref 8121; "
    .. "ip route replace unreachable default table 782 metric 65535 2>/dev/null")
  T.ok(not all:find("inet6", 1, true))
  for n = 1, 4 do T.ok(VPN.TABLE + n <= 1023, "busybox ip takes table ids up to 1023") end
  -- `ip route show table 78N` (busybox and ip-full spacing)
  T.eq(VPN.has_route("default dev lkvpn1 scope link \nunreachable default metric 65535 \n", "lkvpn1"), true)
  T.eq(VPN.has_route("default dev lkvpn1  scope link\n", "lkvpn1"), true)
  T.eq(VPN.has_route("unreachable default metric 65535\n", "lkvpn1"), false, "only the unreachable route left")
  T.eq(VPN.has_route("default dev lkvpn10 scope link\n", "lkvpn1"), false)
  T.eq(VPN.has_route("", "lkvpn1"), false)
end)

T.test("vpn: hold: the block devices per connection, whatever the health (the boot guard)", function()
  local c = conns()
  -- A: c1 inherit (block); B: c1 direct; C: c1 block; D: c2 inherit (direct); E: c2 block; a device on a connection that is gone
  local devs = { [A] = { via = "c1" }, [B] = { via = "c1", down = "direct" }, [C_] = { via = "c1", down = "block" },
                 [D] = { via = "c2" }, [E_] = { via = "c2", down = "block" }, ["02:00:5e:40:00:0f"] = { via = "c4" } }
  local h = VPN.hold(c, devs, { "br-lan", "br-guest", "bad name" })
  T.same(h, { lans = { "br-guest", "br-lan" }, conns = { { slot = 1, dev = "lkvpn1", macs = { A, C_ } }, { slot = 2, dev = "lkvpn2", macs = { E_ } } } })
  T.eq(VPN.hold(c, { [B] = { via = "c1", down = "direct" }, [D] = { via = "c2" } }, {}), nil, "direct only: nothing to hold")
  T.eq(VPN.hold(c, {}, {}), nil)
  T.eq(VPN.hold({}, devs, {}), nil)
  -- the same whatever the connections' health (hold() takes none)
  local FN = require "lookout.probes.fw_nft"
  T.match(FN.guard_script(h), "set hold_1 {\n\t\ttype ether_addr\n\t\telements = { 02:00:5e:40:00:0a, 02:00:5e:40:00:0c }")
end)

T.test("vpn: WireGuard readings (handshakes, transfer; never dump)", function()
  local hs = "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=\t1765400000\nyAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=\t0\n"
  local tr = "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=\t1000\t2000\nyAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=\t5\t7\n"
  T.same(VPN.parse_wg(hs, tr), { handshake = 1765400000, rx = 1005, tx = 2007 })
  T.same(VPN.parse_wg("", nil), { handshake = 0, rx = 0, tx = 0 })
  local src = T.readf(T.ROOT .. "/router/lib/lookout/vpn.lua") .. T.readf(T.ROOT .. "/router/lib/lookout/vpn/setup.lua")
  for line in src:gmatch("[^\n]+") do
    if not line:match("^%s*%-%-") then T.ok(not line:find(" dump", 1, true) and not line:find("showconf", 1, true), "no wg dump/showconf: " .. line) end
  end
end)

T.test("vpn: does the firewall let home devices out through a connection", function()
  local U = require "lookout.probes.putil"
  local conn = { iface = "lkvpn1", dev = "lkvpn1" }
  local zone = "firewall.lookout_vpn=zone\nfirewall.lookout_vpn.name='lookout_vpn'\nfirewall.lookout_vpn.network='lkvpn1'\n"
  local fwd = "firewall.f=forwarding\nfirewall.f.src='lan'\nfirewall.f.dest='lookout_vpn'\n"
  T.eq(VPN.fw_ready(U.uci(zone .. fwd), conn), true)
  T.eq(VPN.fw_ready(U.uci(zone), conn), false, "a zone without the forwarding")
  T.eq(VPN.fw_ready(U.uci(zone .. fwd .. "firewall.f.enabled='0'\n"), conn), false, "a disabled forwarding")
  T.eq(VPN.fw_ready(U.uci(""), conn), false, "in no zone")
  T.eq(VPN.fw_ready(U.uci("firewall.lan=zone\nfirewall.lan.name='lan'\nfirewall.lan.network='lan' 'lkvpn1'\n"), conn), true, "in the home zone itself")
  T.eq(VPN.fw_ready(U.uci("firewall.z=zone\nfirewall.z.name='vpn'\nfirewall.z.device='tun0'\n" .. "firewall.f=forwarding\nfirewall.f.src='lan'\nfirewall.f.dest='vpn'\n"),
                    { iface = "x", dev = "tun0" }), true, "a device in a zone")
end)

T.test("vpn: a connection's state", function()
  local own = { owner = "lookout", kind = "wireguard" }
  local out = { owner = "outside", kind = "wireguard" }
  local now = 1765400000
  local wg = function(h) return { handshake = h, rx = 0, tx = 0 } end
  T.eq(VPN.state_of({ present = false, wg_bin = false }, own, now), "missing", "WireGuard gone")
  T.eq(VPN.state_of({ present = false, wg_bin = false }, out, now), "down", "not ours to reinstall")
  T.eq(VPN.state_of({ present = false, wg_bin = true }, own, now), "down")
  T.eq(VPN.state_of({ present = true, up = false }, own, now), "down")
  T.eq(VPN.state_of({ present = true, up = true, fw = false, wg = wg(now) }, own, now), "needs_firewall")
  T.eq(VPN.state_of({ present = true, up = true, fw = true, wg = wg(0) }, own, now), "connecting")
  T.eq(VPN.state_of({ present = true, up = true, fw = true, wg = wg(now - 40) }, own, now), "up")
  -- no handshake for 3 minutes with keepalive on: stalled on the second reading in a row with
  -- nothing received in between (one old reading can be a clock step at boot)
  local s, stale = VPN.state_of({ present = true, up = true, fw = true, wg = wg(now - 181) }, own, now)
  T.eq(s, "up", "the first old reading"); T.eq(stale, true)
  T.same({ VPN.state_of({ present = true, up = true, fw = true, wg = wg(now - 181) }, own, now, { stale = true, rx = 0 }) }, { "stalled", true })
  T.same({ VPN.state_of({ present = true, up = true, fw = true, wg = { handshake = now - 181, rx = 50, tx = 0 } }, own, now, { stale = true, rx = 10 }) },
         { "up", true }, "something came in since: not stalled")
  T.same({ VPN.state_of({ present = true, up = true, fw = true, wg = wg(now - 181) }, own, now, { stale = false, rx = 0 }) }, { "up", true })
  T.same({ VPN.state_of({ present = true, up = true, fw = true, wg = wg(now - 20) }, own, now, { stale = true, rx = 0 }) }, { "up", false })
  T.eq(VPN.state_of({ present = true, up = true, fw = true, wg = wg(now - 600) }, out, now), "up", "an outside tunnel: down detection only")
  T.eq(VPN.state_of({ present = true, up = true, fw = true }, { owner = "outside", kind = "tunnel" }, now), "up")
end)

------------------------------------------------------------------ the engine
local function rig(o)
  o = o or {}
  local d = T.tmpdir()
  T.writef(d .. "/lookout.conf", o.conf or CONF)
  local files = {}
  local sys = { json = real.json, calls = {}, wg = {}, rx = {}, routes = {} }
  function sys.readf(p) if files[p] ~= nil then return files[p] or nil end; return real.readf(p) end
  function sys.exists(p) if files[p] ~= nil then return files[p] ~= false end; return real.exists(p) end
  function sys.open(p, mode)
    assert(mode == "w")
    return { write = function(self, d) files[p] = (files[p] or "") .. d; sys.calls[#sys.calls + 1] = "write " .. p .. " " .. d; return self end, close = function() return true end }
  end
  function sys.loadjson(p, def) return real.loadjson(p, def) end
  function sys.uci_show(c) return c == "firewall" and (o.fw or "firewall.z=zone\nfirewall.z.name='lookout_vpn'\nfirewall.z.network='lkvpn1' 'lkvpn2'\nfirewall.f=forwarding\nfirewall.f.src='lan'\nfirewall.f.dest='lookout_vpn'\n") or "" end
  function sys.run(c)
    sys.calls[#sys.calls + 1] = c
    if o.run then local x = o.run(c); if x then return x end end
    local t = c:match("^ip route show table (%d+)")
    if t then return sys.routes[tonumber(t)] or "" end
    local dev = c:match("wg show '([^']+)'"); local h = sys.wg[dev] or 0
    return "PUB\t" .. h .. "\n--\nPUB\t" .. (sys.rx[dev] or 10) .. "\t20\n"
  end
  -- a route command puts `default dev X` in its table while X is up (as the kernel does)
  function sys.exec(c)
    sys.calls[#sys.calls + 1] = c
    for part in (c .. ";"):gmatch("([^;]*);") do
      local dev, t = part:match("ip route replace default dev (%S+) table (%d+)")
      if dev then
        local fl = files["/sys/class/net/" .. dev .. "/flags"]
        sys.routes[tonumber(t)] = (fl and fl:match("1\n$")) and ("default dev " .. dev .. " scope link \nunreachable default metric 65535 \n") or "unreachable default metric 65535 \n"
      end
      local f = part:match("ip route flush table (%d+)")
      if f then sys.routes[tonumber(f)] = nil end
    end
    return 0
  end
  local syncs, flushes, guards = {}, {}, {}
  -- refuse: nft refuses the VPN part (the table in place stays, fw_nft.vpn_sync); vpn: the part is loaded
  local tables = { table = true, guard = false, refuse = false, vpn = false }
  local fw = { vpn_sync = function(_, spec, macs)
                 syncs[#syncs + 1] = { spec = spec, macs = macs }
                 if tables.refuse then return nil, "Error: Could not process rule" end
                 tables.table = true; tables.vpn = spec ~= nil; return true end,
               vpn_loaded = function() sys.calls[#sys.calls + 1] = "nft list chain inet lookout vpn_mark"; return tables.vpn end,
               flush = function(_, ips) flushes[#flushes + 1] = ips; return "proc" end,
               tables = function() sys.calls[#sys.calls + 1] = "nft list tables"; return { fw4 = true, table = tables.table, guard = tables.guard } end,
               guard_sync = function(_, text) guards[#guards + 1] = text or false; files[VPN.GUARD] = text or false; tables.guard = text ~= nil; return true end }
  if o.devices then real.writef(d .. "/vpn.json", real.json.stringify({ v = 1, devices = o.devices })) end
  local Vg = VPN.new({ sys = sys, cfg = {}, base = d, data = d, run = d, fw = fw, lans = function() return { "br-lan" } end,
                       ips = function(mac) return mac == B and { "192.168.1.11", "2001:db8::b" } or {} end, blocked = function() return o.blocked or {} end,
                       online = o.online, viewing = o.viewing })
  local function iface(dev, idx, up)
    files["/sys/class/net/" .. dev .. "/ifindex"] = idx and (idx .. "\n") or false
    files["/sys/class/net/" .. dev .. "/flags"] = idx and (up and "0x1091\n" or "0x1090\n") or false
  end
  files[VPN.WG] = "x"; files[VPN.GUARD] = o.guard or false
  files[VPN.RP_ALL] = o.rp or "0\n"
  return { d = d, sys = sys, V = Vg, syncs = syncs, flushes = flushes, guards = guards, tables = tables, iface = iface, files = files }
end
local function cmds(r, pat) local n = 0; for _, c in ipairs(r.sys.calls) do if c:find(pat) then n = n + 1 end end; return n end

T.test("vpn engine: no connection, no command, no table change", function()
  local r = rig({ conf = "config lookout 'main'\n\toption profile 'generic'\n", devices = { [A] = { via = "c1" } } })
  r.V:load()
  T.eq(r.V:active(), false)
  for t = 1, 40 do r.V:tick(1765400000 + t * 2, t) end
  T.same(r.sys.calls, {}); T.same(r.syncs, {}); T.same(r.guards, {})
  T.same(r.V:doc(), { max = 4, conns = {} })
  T.eq(r.V:device(A), nil)
  os.execute("rm -rf " .. r.d)
end)

T.test("vpn engine: applies once, then only what changed (signature: spec, device, ifindex, up)", function()
  local now = 1765400000
  local r = rig({ devices = { [A] = { via = "c1" }, [B] = { via = "c1", down = "direct" } } })
  r.iface("lkvpn1", 7, true); r.iface("lkvpn2", nil)
  r.sys.wg.lkvpn1 = now - 10
  r.V:load()
  r.V:tick(now, 3)   -- the first tick checks
  T.eq(#r.syncs, 1, "the table built once")
  T.eq(#r.flushes, 2, "the first apply ends what its members had open (one call per member)")
  for k in pairs(r.flushes) do r.flushes[k] = nil end
  T.same(r.syncs[1].spec.conns[1].macs, { A, B }); T.same(r.syncs[1].spec.conns[1].dns, { A, B })
  T.eq(cmds(r, "ip rule add fwmark 0x01000000/0x0f000000 lookup 781 pref 8111"), 1, "routes for the connection in use")
  T.eq(cmds(r, "lookup 782"), 0, "nothing for a connection no device uses")
  T.eq(cmds(r, "wg show 'lkvpn1' latest%-handshakes"), 1)
  T.eq(cmds(r, "wg show 'lkvpn2'"), 0, "no reading of a device that is not there")
  local doc = r.V:doc()
  T.eq(doc.conns[1].state, "up"); T.eq(doc.conns[1].handshake, now - 10); T.eq(doc.conns[1].rx_bytes, 10); T.eq(doc.conns[1].devices, 2)
  T.eq(doc.conns[2].state, "down")
  T.same(r.V:device(A), { via = "c1", state = "on" }); T.same(r.V:device(B), { via = "c1", down = "direct", state = "on" })
  -- nothing changed: no command, no rebuild (one sysfs read per connection in use per cycle)
  local n = #r.sys.calls
  for t = 4, 20 do r.V:tick(now + t, t) end
  T.eq(#r.sys.calls, n, "no command while nothing changed"); T.eq(#r.syncs, 1)
  -- the tunnel came back with a new ifindex (netifd restarted it): the route is put back
  r.iface("lkvpn1", 9, true)
  r.V:tick(now + 21, 21)
  T.eq(cmds(r, "lookup 781 pref 8111"), 2, "re-applied on a new ifindex"); T.eq(#r.syncs, 1, "the table did not change")
  -- the tunnel goes down: the direct device leaves the set (its connections are flushed), the block one stays
  r.iface("lkvpn1", 9, false)
  r.V:tick(now + 22, 22)
  T.eq(#r.syncs, 2); T.same(r.syncs[2].spec.conns[1].macs, { A })
  T.same(r.flushes, { { "192.168.1.11", "2001:db8::b" } }, "the moved device's open connections, every address")
  T.same(r.V:device(A), { via = "c1", state = "blocked" }); T.same(r.V:device(B), { via = "c1", down = "direct", state = "direct" })
  -- back up: in again
  r.iface("lkvpn1", 9, true)
  r.V:tick(now + 23, 23)
  T.eq(#r.syncs, 3); T.same(r.syncs[3].spec.conns[1].macs, { A, B })
  -- the last device leaves (vpn.json rewritten, reload): routes and sets go
  real.writef(r.d .. "/vpn.json", real.json.stringify({ v = 1, devices = {} }))
  r.V:load(); r.V:apply()
  T.eq(r.syncs[4].spec, nil, "the table without the VPN part")
  T.eq(cmds(r, "while ip rule del pref 8110"), 5, "rules of slot 1 removed (inside each route command: start, new ifindex, down, up; and now)")
  os.execute("rm -rf " .. r.d)
end)

T.test("vpn engine: a lost route, a link down and up with the same number, a deleted table are put back", function()
  local now = 1765400000
  local r = rig({ devices = { [A] = { via = "c1" } } })
  r.iface("lkvpn1", 7, true); r.sys.wg.lkvpn1 = now - 10
  r.V:load(); r.V:tick(now, 3)
  T.eq(cmds(r, "lookup 781 pref 8111"), 1)
  T.eq(cmds(r, "ip route replace unreachable default table 781 metric 65535"), 1, "the unreachable route under the tunnel's")
  -- `ip link set lkvpn1 down; up`: same ifindex, `default dev` gone; seen at once (the up flag)
  r.iface("lkvpn1", 7, false); r.sys.routes[781] = "unreachable default metric 65535 \n"
  r.V:tick(now + 1, 4)
  r.iface("lkvpn1", 7, true)
  r.V:tick(now + 2, 5)
  T.eq(cmds(r, "lookup 781 pref 8111"), 3, "redone when it went down and again when it came back up")
  T.eq(r.sys.routes[781]:match("^default dev lkvpn1") ~= nil, true)
  -- the route goes behind lookout's back (same number, still up): the 30-tick check sees it
  r.sys.routes[781] = "unreachable default metric 65535 \n"
  for t = 6, 32 do r.V:tick(now + t, t) end
  T.eq(cmds(r, "lookup 781 pref 8111"), 3, "nothing between checks")
  r.V:tick(now + 33, 33)
  T.eq(cmds(r, "ip route show table 781"), 2, "the check reads the table of the connection in use")
  T.eq(cmds(r, "lookup 781 pref 8111"), 4, "the route is put back")
  -- lookout's table deleted (firewall stop, by hand): rebuilt at the next check
  local ns = #r.syncs
  r.tables.table = false
  r.V:tick(now + 63, 63)
  T.eq(#r.syncs, ns + 1, "the table rebuilt"); T.same(r.syncs[#r.syncs].spec.conns[1].macs, { A })
  T.eq(cmds(r, "lookup 781 pref 8111"), 5, "a forced apply redoes the routes too")
  -- a connection no device uses gets no reading of its table
  T.eq(cmds(r, "ip route show table 782"), 0)
  os.execute("rm -rf " .. r.d)
end)

T.test("vpn engine: no route or table check while no device is routed", function()
  local now = 1765400000
  local r = rig({})
  r.iface("lkvpn1", 7, true); r.sys.wg.lkvpn1 = now - 10
  r.V:load()
  for t = 1, 70 do r.V:tick(now + t, t) end
  T.eq(cmds(r, "ip route show"), 0); T.eq(cmds(r, "nft list tables"), 0); T.same(r.guards, {})
  T.eq(#r.syncs, 1, "the table once, as lookoutd's start built it before"); T.eq(r.syncs[1].spec, nil)
  T.eq(cmds(r, "ip rule"), 0)
  os.execute("rm -rf " .. r.d)
end)

T.test("vpn engine: a strict reverse-path filter is made loose on the tunnel", function()
  local now = 1765400000
  local r = rig({ devices = { [A] = { via = "c1" } }, rp = "1\n" })
  r.iface("lkvpn1", 7, true); r.sys.wg.lkvpn1 = now - 10
  r.files["/proc/sys/net/ipv4/conf/lkvpn1/rp_filter"] = "0\n"
  r.V:load(); r.V:tick(now, 3)
  T.eq(r.files["/proc/sys/net/ipv4/conf/lkvpn1/rp_filter"], "0\n2\n", "2 written to the tunnel's own file")
  local q = rig({ devices = { [A] = { via = "c1" } } })
  q.iface("lkvpn1", 7, true); q.sys.wg.lkvpn1 = now - 10
  q.files["/proc/sys/net/ipv4/conf/lkvpn1/rp_filter"] = "0\n"
  q.V:load(); q.V:tick(now, 3)
  T.eq(cmds(q, "^write "), 0, "OpenWrt's default (0): nothing written")
  local d = rig({ devices = { [A] = { via = "c1" } } })
  d.iface("lkvpn1", 7, true); d.sys.wg.lkvpn1 = now - 10
  d.files["/proc/sys/net/ipv4/conf/lkvpn1/rp_filter"] = "1\n"
  d.V:load(); d.V:tick(now, 3)
  T.eq(cmds(d, "^write /proc/sys/net/ipv4/conf/lkvpn1/rp_filter 2"), 1, "strict on the device only")
  os.execute("rm -rf " .. r.d .. " " .. q.d .. " " .. d.d)
end)

T.test("vpn engine: the boot guard file follows the block devices, and only when they change", function()
  local now = 1765400000
  local FN = require "lookout.probes.fw_nft"
  local r = rig({ devices = { [A] = { via = "c1" }, [B] = { via = "c1", down = "direct" }, [D] = { via = "c2" } } })
  r.iface("lkvpn1", 7, true); r.iface("lkvpn2", 8, true); r.sys.wg.lkvpn1 = now - 10; r.sys.wg.lkvpn2 = now - 10
  r.V:load(); r.V:tick(now, 3)
  local want = FN.guard_script({ lans = { "br-lan" }, conns = { { slot = 1, dev = "lkvpn1", macs = { A } } } })
  T.same(r.guards, { want }, "block devices only (A), whatever the health")
  -- the connection goes down and up, its devices move in and out of the sets: the file stays
  r.iface("lkvpn1", 7, false); r.V:tick(now + 1, 4)
  r.iface("lkvpn1", 7, true); r.V:tick(now + 2, 5)
  for t = 6, 40 do r.V:tick(now + t, t) end
  T.eq(#r.guards, 1, "not rewritten while what it holds is the same")
  -- the guard's table deleted (firewall stop by hand): put back at the next check
  r.tables.guard = false
  r.V:tick(now + 63, 63)
  T.eq(#r.guards, 2); T.eq(r.guards[2], want)
  -- its file removed by hand: the same
  r.files[VPN.GUARD] = false
  r.V:tick(now + 93, 93)
  T.eq(#r.guards, 3); T.eq(r.files[VPN.GUARD], want)
  -- A changes to "direct": no block device is left, the file and table go
  real.writef(r.d .. "/vpn.json", real.json.stringify({ v = 1, devices = { [A] = { via = "c1", down = "direct" }, [D] = { via = "c2" } } }))
  r.V:load(); r.V:apply()
  T.eq(r.guards[4], false, "removed"); T.eq(r.files[VPN.GUARD], false)
  r.V:apply(true)
  T.eq(#r.guards, 4, "nothing to remove twice")
  -- a device set to block on c2: written again
  real.writef(r.d .. "/vpn.json", real.json.stringify({ v = 1, devices = { [E_] = { via = "c2", down = "block" } } }))
  r.V:load(); r.V:apply()
  T.eq(r.guards[5], FN.guard_script({ lans = { "br-lan" }, conns = { { slot = 2, dev = "lkvpn2", macs = { E_ } } } }))
  os.execute("rm -rf " .. r.d)
  -- lookoutd restarted: the file already in place is read once and not rewritten when equal
  local s = rig({ devices = { [A] = { via = "c1" } }, guard = want })
  s.iface("lkvpn1", 7, true); s.sys.wg.lkvpn1 = now - 10
  s.tables.guard = true
  s.V:load(); s.V:check(now); s.V:apply(true)
  T.same(s.guards, {}, "the same text: no write at start")
  os.execute("rm -rf " .. s.d)
  -- the last connection removed (settings without any): the guard goes
  local g = rig({ devices = { [A] = { via = "c1" } }, guard = want })
  g.iface("lkvpn1", 7, true); g.sys.wg.lkvpn1 = now - 10
  g.tables.guard = true
  g.V:load(); g.V:tick(now, 3)
  T.writef(g.d .. "/lookout.conf", "config lookout 'main'\n\toption profile 'generic'\n")
  g.V:load(); g.V:apply()
  T.same(g.guards, { false })
  os.execute("rm -rf " .. g.d)
end)

T.test("vpn engine: start: one table build with the real state, no direct device moved and back", function()
  local now = 1765400000
  local r = rig({ devices = { [A] = { via = "c1" }, [B] = { via = "c1", down = "direct" } } })
  r.iface("lkvpn1", 7, true); r.sys.wg.lkvpn1 = now - 10
  -- lookoutd's start (L.vpn_load): load, check, apply(true)
  r.V:load(); r.V:check(now); r.V:apply(true)
  T.eq(#r.syncs, 1); T.same(r.syncs[1].spec.conns[1].macs, { A, B }, "the direct device is in from the start (the connection is up)")
  -- the tunnel may have been up before lookoutd: what the members opened by the normal connection ends
  local got = {}
  for _, l in ipairs(r.flushes) do for _, a in ipairs(l) do got[#got + 1] = a end end
  T.same(got, { "192.168.1.11", "2001:db8::b" }, "the first apply flushes every member (B's addresses; A has none)")
  local nf = #r.flushes
  r.V:tick(now + 1, 1)
  T.eq(#r.syncs, 1, "the first tick does not check again"); T.eq(#r.flushes, nf, "and flushes nothing more")
  os.execute("rm -rf " .. r.d)
end)

T.test("vpn engine: stall detection and the firewall state", function()
  local now = 1765400000
  local r = rig({ devices = { [A] = { via = "c1" } } })
  r.iface("lkvpn1", 7, true)
  r.sys.wg.lkvpn1 = now - 400
  r.V:load(); r.V:tick(now, 3)
  T.eq(r.V:doc().conns[1].state, "up", "one old reading is not enough (a clock step at boot)")
  r.V:tick(now + 60, 33)
  T.eq(r.V:doc().conns[1].state, "stalled", "two in a row, nothing received")
  T.same(r.V:device(A), { via = "c1", state = "blocked" })
  r.sys.wg.lkvpn1 = now + 85
  r.V:tick(now + 120, 63)
  T.eq(r.V:doc().conns[1].state, "up"); T.eq(r.V:doc().conns[1].since, now + 120, "since: when the state began")
  -- old handshakes but something keeps coming in: not stalled
  local k = rig({ devices = { [A] = { via = "c1" } } })
  k.iface("lkvpn1", 7, true); k.sys.wg.lkvpn1 = now - 400
  k.V:load(); k.V:tick(now, 3)
  k.sys.rx.lkvpn1 = 500
  k.V:tick(now + 60, 33)
  T.eq(k.V:doc().conns[1].state, "up")
  os.execute("rm -rf " .. k.d)
  local f = rig({ devices = { [A] = { via = "c1" } }, fw = "" })
  f.iface("lkvpn1", 7, true); f.sys.wg.lkvpn1 = now
  f.V:load(); f.V:tick(now, 3)
  T.eq(f.V:doc().conns[1].state, "needs_firewall")
  local m = rig({ devices = { [A] = { via = "c1" } } })
  m.iface("lkvpn1", nil); m.files[VPN.WG] = false
  m.V:load(); m.V:tick(now, 3)
  T.eq(m.V:doc().conns[1].state, "missing")
  os.execute("rm -rf " .. r.d .. " " .. f.d .. " " .. m.d)
end)

-- vpn_down counts what the card counts: lookoutd's online and blocked reach health_items through V
T.test("vpn engine: the vpn_down count sees who is connected and who the owner blocked", function()
  local now = 1765400000
  local here = { [A] = true, [B] = true }
  local r = rig({ devices = { [A] = { via = "c1" }, [B] = { via = "c1" }, [C_] = { via = "c1" }, [D] = { via = "c1", down = "direct" } },
                  online = function(m) return here[m] == true end, blocked = { B } })
  r.iface("lkvpn1", nil); r.iface("lkvpn2", nil)
  r.V:load(); r.V:tick(now, 3)
  T.eq(r.V:doc().conns[1].state, "down")
  local VH = require "lookout.vpn.handlers"
  local h = VH.health_items(r.V)
  T.eq(#h, 1); T.eq(h[1].id, "vpn_down"); T.eq(h[1].text, "Home VPN isn't working, so 1 device has no internet until it's back.")
  here[A] = nil
  T.same(VH.health_items(r.V), {}, "the only one left is offline: no item")
  os.execute("rm -rf " .. r.d)
end)

T.test("vpn engine: the firewall refuses the VPN part: not recorded as applied, retried, said", function()
  local now = 1765400000
  local r = rig({ devices = { [A] = { via = "c1" }, [B] = { via = "c1", down = "direct" } }, online = function() return true end })
  r.iface("lkvpn1", 7, true); r.sys.wg.lkvpn1 = now - 10
  r.tables.refuse = true; r.tables.table = false
  -- lookoutd's start
  r.V:load(); r.V:check(now); r.V:apply(true)
  T.eq(#r.syncs, 1); T.ok(r.V.failed, "the engine knows")
  T.eq(r.V.applied.done, nil, "nothing recorded as applied"); T.eq(r.V.applied.spec, nil)
  T.eq(cmds(r, "ip rule add"), 0, "no routes for a VPN part that isn't there")
  T.eq(#r.guards, 1, "the boot guard still holds the block device")
  T.same(r.V:device(A), { via = "c1", state = "blocked" }, "not through the VPN, whatever the connection's health")
  T.same(r.V:device(B), { via = "c1", down = "direct", state = "direct" })
  local VH = require "lookout.vpn.handlers"
  local h = VH.health_items(r.V)
  T.eq(#h, 1); T.eq(h[1].id, "vpn_rules"); T.eq(h[1].level, "error")
  T.eq(h[1].text, "The router's firewall didn't accept the VPN settings, so 2 devices aren't going through the VPN.")
  -- tried again every few ticks, not every tick
  r.V:tick(now + 1, 1); r.V:tick(now + 2, 2)
  T.eq(#r.syncs, 1, "not at once")
  r.V:tick(now + 5, 5)
  T.eq(#r.syncs, 2, "again after RETRY ticks")
  -- the firewall takes it: applied, routes in, Health clear
  r.tables.refuse = false
  for t = 6, 10 do r.V:tick(now + t, t) end
  T.eq(#r.syncs, 3); T.eq(r.V.failed, nil); T.eq(r.V.applied.done, true)
  T.eq(cmds(r, "lookup 781 pref 8111"), 1, "the routes once it is in")
  T.same(VH.health_items(r.V), {}); T.same(r.V:device(A), { via = "c1", state = "on" })
  for t = 11, 30 do r.V:tick(now + t, t) end
  T.eq(#r.syncs, 3, "no retry once applied")
  os.execute("rm -rf " .. r.d)
end)

T.test("vpn engine: a table rebuilt without its VPN part (another process) is put back at the next check", function()
  local now = 1765400000
  local r = rig({ devices = { [A] = { via = "c1" } } })
  r.iface("lkvpn1", 7, true); r.sys.wg.lkvpn1 = now - 10
  r.V:load(); r.V:tick(now, 3)
  T.eq(#r.syncs, 1)
  r.tables.vpn = false   -- the table is there, its vpn_mark chain is not
  r.V:tick(now + 33, 33)
  T.eq(cmds(r, "nft list chain inet lookout vpn_mark"), 1, "the check looks for the VPN part, not only the table")
  T.eq(#r.syncs, 2, "rebuilt"); T.eq(r.tables.vpn, true)
  os.execute("rm -rf " .. r.d)
end)

T.test("vpn engine: another tool that routes devices, from the router's check", function()
  local now = 1765400000
  local r = rig({ devices = { [A] = { via = "c1" } } })
  r.iface("lkvpn1", 7, true); r.sys.wg.lkvpn1 = now - 10
  r.V:load(); r.V:tick(now, 3)
  T.eq(r.V:doc().other, nil, "no check yet: nothing to say")
  real.mkdir(r.d .. "/remote"); real.writef(r.d .. "/remote/check-vpn.json", '{"ok":true,"other":true}')
  r.V:tick(now + 33, 33)
  T.eq(r.V:doc().other, true)
  real.writef(r.d .. "/remote/check-vpn.json", '{"ok":true,"other":false}')
  r.V:tick(now + 63, 63)
  T.eq(r.V:doc().other, nil)
  os.execute("rm -rf " .. r.d)
end)

T.test("vpn engine: with no device routed and nobody looking, the health reading slows down", function()
  local now = 1765400000
  local looking = false
  local r = rig({ viewing = function() return looking end })
  r.iface("lkvpn1", 7, true); r.sys.wg.lkvpn1 = now - 10
  r.V:load()
  for t = 1, 300 do r.V:tick(now + t, t) end
  T.eq(cmds(r, "wg show 'lkvpn1' latest%-handshakes"), 2, "the first tick, then every 150 (no device, nobody looking)")
  -- someone opens the dashboard: a fresh reading at once (the last one is older than 30 ticks), then every 30
  looking = true
  r.V:tick(now + 340, 340)
  T.eq(cmds(r, "wg show 'lkvpn1' latest%-handshakes"), 3, "at once")
  for t = 341, 400 do r.V:tick(now + t, t) end
  T.eq(cmds(r, "wg show 'lkvpn1' latest%-handshakes"), 5, "every 30 while someone looks")
  -- a routed device: every 30 whoever looks
  looking = false
  local q = rig({ devices = { [A] = { via = "c1" } }, viewing = function() return false end })
  q.iface("lkvpn1", 7, true); q.sys.wg.lkvpn1 = now - 10
  q.V:load()
  for t = 1, 120 do q.V:tick(now + t, t) end
  T.eq(cmds(q, "wg show 'lkvpn1' latest%-handshakes"), 4)
  os.execute("rm -rf " .. r.d .. " " .. q.d)
end)

------------------------------------------------------------------ set up outside lookout
local OUT = [[
config vpn 'c1'
	option name 'Office'
	option owner 'outside'
	option dev 'tun0'
	option kind 'tunnel'
	option down 'block'

config vpn 'c2'
	option name 'Lisbon'
	option owner 'outside'
	option kind 'exit'
	option dev 'tailscale0'
	option exit '100.101.102.103'
	option server 'lisbon-pi'
	option down 'direct'
]]
local OUTFW = "firewall.z=zone\nfirewall.z.name='lookout_vpn'\nfirewall.z.device='tun0'\nfirewall.f=forwarding\nfirewall.f.src='lan'\nfirewall.f.dest='lookout_vpn'\n"
  .. "firewall.t=zone\nfirewall.t.name='lookout_ts'\nfirewall.t.device='tailscale0'\nfirewall.g=forwarding\nfirewall.g.src='lan'\nfirewall.g.dest='lookout_ts'\n"

T.test("vpn: connections set up outside lookout (a tunnel, an exit node)", function()
  local cs = VPN.conns(S.load(nil, { backend = "memory", text = OUT .. "\nconfig vpn 'c3'\n\toption owner 'outside'\n\toption kind 'exit'\n\toption exit '8.8.8.8'\n" }))
  T.eq(#cs, 3)
  T.eq(cs[1].owner, "outside"); T.eq(cs[1].kind, "tunnel"); T.eq(cs[1].dev, "tun0"); T.eq(cs[1].iface, nil, "no network of its own")
  T.eq(cs[2].kind, "exit"); T.eq(cs[2].dev, "tailscale0"); T.eq(cs[2].exit, "100.101.102.103"); T.eq(cs[2].server, "lisbon-pi")
  T.eq(cs[3].dev, "tailscale0", "an exit node is always Tailscale's device"); T.eq(cs[3].exit, "8.8.8.8", "(the job checks the range)")
  T.eq(VPN.fw_ready(require("lookout.probes.putil").uci(OUTFW), cs[1]), true, "a zone by device")
  T.eq(VPN.fw_ready(require("lookout.probes.putil").uci(""), cs[1]), false)
end)

-- `ip rule show` with lookout's exit rules, Tailscale's and two slots' (the lookout-test images,
-- ip-full; busybox prints the same with a trailing space, and "lookup main unreachable")
local EXIT4 = [[0:	from all lookup local
5210:	from all fwmark 0x80000/0xff0000 lookup main
5230:	from all fwmark 0x80000/0xff0000 lookup default
5250:	from all fwmark 0x80000/0xff0000 unreachable
5261:	from all lookup 52 suppress_prefixlength 0
5262:	from all fwmark 0/0xf000000 lookup main
5263:	from all lookup main suppress_prefixlength 1
5264:	from all fwmark 0/0xf000000 unreachable
5265:	from all fwmark 0x1000000/0xf000000 lookup 781
5266:	from all fwmark 0x2000000/0xf000000 lookup 782
5267:	from all fwmark 0x3000000/0xf000000 lookup 783
5268:	from all fwmark 0x4000000/0xf000000 lookup 784
5270:	from all lookup 52
8110:	from all fwmark 0x1000000/0xf000000 lookup main suppress_prefixlength 1
8111:	from all fwmark 0x1000000/0xf000000 lookup 781
8120:	from all fwmark 0x2000000/0xf000000 lookup main suppress_prefixlength 1
8121:	from all fwmark 0x2000000/0xf000000 lookup 782
32766:	from all lookup main
32767:	from all lookup default
]]
local EXIT6 = "0:\tfrom all lookup local\n5210:\tfrom all fwmark 0x80000/0xff0000 lookup main\n5261:\tfrom all lookup 52 suppress_prefixlength 0\n"
  .. "5262:\tfrom all lookup main\n5263:\tfrom all unreachable\n5270:\tfrom all lookup 52\n32766:\tfrom all lookup main\n"
local BUSY4 = [[0:	from all lookup local 
5250:	from all fwmark 0x80000/0xff0000 lookup unspec unreachable
5261:	from all lookup 52 suppress_prefixlength 0 
5262:	from all fwmark 0/0xf000000 lookup main 
5263:	from all lookup main suppress_prefixlength 1 
5264:	from all fwmark 0/0xf000000 lookup main unreachable
5265:	from all fwmark 0x1000000/0xf000000 lookup 781 
5266:	from all fwmark 0x2000000/0xf000000 lookup 782 
5267:	from all fwmark 0x3000000/0xf000000 lookup 783 
5268:	from all fwmark 0x4000000/0xf000000 lookup 784 
5270:	from all lookup 52 
]]
local BUSY6 = "0:\tfrom all lookup local \n5261:\tfrom all lookup 52 suppress_prefixlength 0 \n5262:\tfrom all lookup main \n5263:\tfrom all lookup main unreachable\n32766:\tfrom all lookup main \n"

T.test("vpn: a Tailscale exit node's rules (before Tailscale's 5270; busybox ip has no `not`)", function()
  local x = VPN.exit_cmd()
  T.ok(x:find("ip rule add lookup 52 suppress_prefixlength 0 pref 5261", 1, true), "Tailscale's network for everyone")
  T.ok(x:find("ip rule add fwmark 0x0/0x0f000000 lookup main pref 5262", 1, true), "unmarked packets keep the normal connection")
  T.ok(x:find("ip rule add lookup main suppress_prefixlength 1 pref 5263", 1, true), "home networks for marked packets")
  T.ok(x:find("ip rule add fwmark 0x0/0x0f000000 type unreachable pref 5264", 1, true), "unmarked, no route in main: unreachable, not the exit node")
  for n = 1, 4 do
    T.ok(x:find(("ip rule add fwmark 0x0%d000000/0x0f000000 lookup 78%d pref 526%d"):format(n, n, 4 + n), 1, true), "slot " .. n .. " its own table")
  end
  T.ok(x:find("ip -6 rule add lookup 52 suppress_prefixlength 0 pref 5261 2>/dev/null", 1, true))
  T.ok(x:find("ip -6 rule add lookup main pref 5262 2>/dev/null", 1, true), "IPv6 never leaves through the exit node")
  T.ok(x:find("ip -6 rule add type unreachable pref 5263 2>/dev/null", 1, true), "an IPv4-only line: the router's IPv6 is unreachable, not the exit node's")
  T.ok(not x:find(" not ", 1, true))
  -- each pref is emptied right before its own rule (an old one there), never all first
  T.ok(x:find("while ip rule del pref 5262 2>/dev/null; do :; done; ip rule add fwmark 0x0/0x0f000000 lookup main pref 5262", 1, true))
  local all = 0
  for p in VPN.exit_off_cmd():gmatch("rule del pref (%d+)") do all = all + 1; T.ok(tonumber(p) > 5260 and tonumber(p) < 5270, p) end
  T.eq(all, 11, "8 IPv4 and 3 IPv6")
  -- what is in place: every rule, from ip-full and from busybox
  T.same(VPN.exit_missing(EXIT4, EXIT6), {}); T.eq(VPN.has_exit(EXIT4, EXIT6), true)
  T.same(VPN.exit_missing(BUSY4, BUSY6), {}, "busybox's form")
  -- one missing (flushed by hand): only that one is added again
  local miss = VPN.exit_missing(EXIT4:gsub("5264:[^\n]*\n", ""), EXIT6)
  T.eq(#miss, 1); T.eq(miss[1].pref, 5264)
  T.eq(VPN.exit_cmd(miss), "while ip rule del pref 5264 2>/dev/null; do :; done; ip rule add fwmark 0x0/0x0f000000 type unreachable pref 5264 2>/dev/null")
  T.eq(VPN.has_exit(EXIT4:gsub("5264:[^\n]*\n", ""), EXIT6), false, "a partly removed set is noticed")
  T.eq(#VPN.exit_missing(EXIT4, EXIT6:gsub("5263:[^\n]*\n", "")), 1, "IPv6 too")
  -- something else at our pref is not ours
  T.eq(#VPN.exit_missing(EXIT4:gsub("5262:[^\n]*", "5262:\tfrom all fwmark 0/0xf000000 lookup main unreachable"), EXIT6), 1)
  T.eq(#VPN.exit_missing("0:\tfrom all lookup local\n5270:\tfrom all lookup 52\n15262: from all lookup main\n", EXIT6), 8, "none of IPv4's")
  -- a kernel without IPv6 (no rule at all): its rules are not asked for again and again
  T.eq(#VPN.exit_missing(EXIT4, ""), 0)
  T.eq(VPN.exit_rule(4, "5266:\tfrom all fwmark 0x2000000/0xf000000 lookup 782"), true)
  T.eq(VPN.exit_rule(4, "5210:\tfrom all fwmark 0x80000/0xff0000 lookup main"), false)
  T.eq(VPN.exit_rule(6, "5266:\tfrom all fwmark 0x2000000/0xf000000 lookup 782"), false)
  -- the netifd sections
  local names = {}
  for _, r in ipairs(VPN.EXIT_RULES) do names[#names + 1] = VPN.exit_section(r) end
  T.eq(#names, 11); T.eq(names[1], "lookout_vpn_exit4_5261"); T.eq(names[11], "lookout_vpn_exit6_5263")
end)

T.test("vpn: tailscale status: the exit node in use and the nodes that offer one", function()
  local j = real.json
  T.eq(VPN.parse_ts("not json", j), nil)
  local t = VPN.parse_ts([[{"BackendState":"Running",
    "ExitNodeStatus":{"ID":"n1","Online":true,"TailscaleIPs":["100.101.102.103/32","fd7a:115c:a1e0::1/128"]},
    "Peer":{"k1":{"ID":"n1","HostName":"lisbon-pi","DNSName":"lisbon-pi.tail1.ts.net.","TailscaleIPs":["100.101.102.103","fd7a:115c:a1e0::1"],"ExitNodeOption":true,"ExitNode":true,"Online":true},
            "k2":{"ID":"n2","HostName":"","DNSName":"berlin.tail1.ts.net.","TailscaleIPs":["100.90.1.2"],"ExitNodeOption":true,"Online":false},
            "k3":{"ID":"n3","HostName":"phone","TailscaleIPs":["100.90.1.3"],"Online":true},
            "k4":{"ID":"n4","HostName":"a$(reboot)","DNSName":"","TailscaleIPs":["100.90.1.4"],"ExitNodeOption":true,"Online":true}}}]], j)
  T.eq(t.backend, "Running")
  T.same(t.exit, { id = "n1", online = true, ips = { "100.101.102.103" } })
  T.eq(#t.nodes, 3, "only the nodes that offer to be an exit node")
  T.same(t.nodes[1], { ip = "100.90.1.4", name = "100.90.1.4", online = true, id = "n4", current = false }, "an odd name: its address instead")
  T.same(t.nodes[2], { ip = "100.101.102.103", name = "lisbon-pi", online = true, id = "n1", current = true })
  T.same(t.nodes[3], { ip = "100.90.1.2", name = "berlin", online = false, id = "n2", current = false }, "offline last; the DNS name's first label")
  T.same(VPN.parse_ts('{"BackendState":"NeedsLogin"}', j), { backend = "NeedsLogin", nodes = {} })
end)

T.test("vpn: an exit node's state (Tailscale's own reading)", function()
  local c = { owner = "outside", kind = "exit", exit = "100.101.102.103" }
  local now = 1765400000
  local x = function(ip, on) return { ips = { ip }, online = on } end
  local R = "Running"
  local function st(h) return { VPN.state_of(h, c, now) } end
  T.same(st({ present = false }), { "down", nil, "ts_off" }, "no Tailscale")
  T.eq(VPN.state_of({ present = true, up = true, fw = false, backend = R, exit = x("100.101.102.103", true) }, c, now), "needs_firewall")
  T.same(st({ present = true, up = true, fw = true, backend = R }), { "down", nil, "not_set" }, "no exit node set in Tailscale")
  T.same(st({ present = true, up = true, fw = true, backend = R, exit = x("100.90.1.2", true) }), { "down", nil, "other_exit" }, "another one set by hand")
  T.eq(VPN.state_of({ present = true, up = true, fw = true, backend = R, exit = x("100.101.102.103", false) }, c, now), "stalled", "the node is offline")
  T.eq(VPN.state_of({ present = true, up = true, fw = true, backend = R, exit = x("100.101.102.103", true) }, c, now), "up")
  -- Tailscale stopped (`tailscale down`) still names the exit node it remembers: down, not Connected
  T.same(st({ present = true, up = true, fw = true, backend = "Stopped", exit = x("100.101.102.103", true) }), { "down", nil, "ts_off" })
  T.same(st({ present = true, up = true, fw = true, exit = x("100.101.102.103", true) }), { "down", nil, "ts_off" }, "status unreadable")
  -- the firewall: a zone that holds remote access's network "tailscale" (not the device) is enough
  local fw = require("lookout.probes.putil").uci("firewall.t=zone\nfirewall.t.name='vpn'\nfirewall.t.network='tailscale'\nfirewall.g=forwarding\nfirewall.g.src='lan'\nfirewall.g.dest='vpn'\n")
  T.eq(VPN.fw_ready(fw, { kind = "exit", dev = "tailscale0" }), true)
  T.eq(VPN.fw_ready(fw, { kind = "tunnel", dev = "tun0" }), false)
end)

T.test("vpn engine: a tunnel set up outside lookout: operstate, bytes, a new number (a reconnect) puts the route back", function()
  local now = 1765400000
  local r = rig({ conf = OUT, fw = OUTFW, devices = { [A] = { via = "c1" } } })
  r.iface("tun0", 12, true); r.iface("tailscale0", nil)
  r.files["/sys/class/net/tun0/operstate"] = "unknown\n"
  r.files["/sys/class/net/tun0/statistics/rx_bytes"] = "4096\n"; r.files["/sys/class/net/tun0/statistics/tx_bytes"] = "1024\n"
  r.V:load(); r.V:tick(now, 3)
  T.eq(cmds(r, "ip route replace default dev tun0 table 781"), 1, "routed through the tunnel's own device")
  T.eq(cmds(r, "wg show"), 0, "no WireGuard reading of a tun device")
  local e = r.V:doc().conns[1]
  T.eq(e.state, "up"); T.eq(e.owned, false); T.eq(e.dev, "tun0"); T.eq(e.kind, "tunnel")
  T.eq(e.rx_bytes, 4096); T.eq(e.tx_bytes, 1024)
  T.same(r.V:device(A), { via = "c1", state = "on" })
  -- the program lost its server: the device stays up, its operstate says down
  r.files["/sys/class/net/tun0/operstate"] = "down\n"
  r.V:tick(now + 1, 4)
  T.eq(r.V:doc().conns[1].state, "down"); T.same(r.V:device(A), { via = "c1", state = "blocked" })
  -- it reconnects with a new device (a new number): the route is put back on it
  r.files["/sys/class/net/tun0/operstate"] = "unknown\n"; r.iface("tun0", 15, true)
  r.V:tick(now + 2, 5)
  T.eq(r.V:doc().conns[1].state, "up")
  T.eq(cmds(r, "ip route replace default dev tun0 table 781"), 2, "the new number (down: only the unreachable route)")
  T.eq(cmds(r, "ip rule add fwmark 0x01000000/0x0f000000 lookup 781 pref 8111"), 3, "the rules redone at each change")
  T.eq(r.sys.routes[781]:match("^default dev tun0") ~= nil, true)
  os.execute("rm -rf " .. r.d)
end)

T.test("vpn engine: a Tailscale exit node: lookout's rules, Tailscale's reading, put back when gone, off with the connection", function()
  local now = 1765400000
  local ts = { exit = '"ExitNodeStatus":{"ID":"n1","Online":true,"TailscaleIPs":["100.101.102.103/32"]},', rules = "", rules6 = EXIT6, backend = "Running" }
  local r = rig({ conf = OUT, fw = OUTFW, devices = { [B] = { via = "c2", down = "direct" }, [A] = { via = "c2", down = "block" } },
                  run = function(c)
                    if c:find("status --json", 1, true) then return '{"BackendState":"' .. ts.backend .. '",' .. ts.exit .. '"Peer":{}}' end
                    if c:find("^ip rule show") then return ts.rules end
                    if c:find("^ip %-6 rule show") then return ts.rules6 end
                  end })
  r.files["/usr/sbin/tailscale"] = "x"
  r.iface("tun0", nil); r.iface("tailscale0", 5, true)
  r.V:load(); r.V:tick(now, 3)
  T.eq(cmds(r, "ip rule add fwmark 0x0/0x0f000000 lookup main pref 5262"), 1, "the exit rules once")
  T.eq(cmds(r, "ip %-6 rule add"), 0, "IPv6's in place already: not added again")
  T.eq(cmds(r, "^while ip rule del pref 5261 2>/dev/null; do :; done; while"), 0, "never all taken away first")
  T.eq(cmds(r, "ip route replace default dev tailscale0 table 782"), 1, "the slot's table: Tailscale's device")
  T.eq(r.V:doc().conns[2].state, "up"); T.eq(r.V:doc().conns[2].server, "lisbon-pi")
  T.same(r.V:device(B), { via = "c2", down = "direct", state = "on" })
  ts.rules = EXIT4
  for t = 4, 32 do r.V:tick(now + t, t) end
  T.eq(cmds(r, "add .* pref 5262"), 1, "nothing more while nothing changed")
  -- lookoutd starts again (forced): only what is missing is added, nothing in place is taken away
  local n0 = #r.sys.calls
  r.V:apply(true)
  for i = n0 + 1, #r.sys.calls do T.ok(not r.sys.calls[i]:find("rule del pref 526", 1, true), r.sys.calls[i]) end
  -- the node goes offline: stalled; the direct device takes the normal connection
  ts.exit = '"ExitNodeStatus":{"ID":"n1","Online":false,"TailscaleIPs":["100.101.102.103/32"]},'
  r.V:tick(now + 33, 33)
  T.eq(r.V:doc().conns[2].state, "stalled"); T.same(r.V:device(B), { via = "c2", down = "direct", state = "direct" })
  -- someone flushed one rule: only it is put back at the next check
  ts.exit = '"ExitNodeStatus":{"ID":"n1","Online":true,"TailscaleIPs":["100.101.102.103/32"]},'
  ts.rules = EXIT4:gsub("5264:[^\n]*\n", "")
  r.V:tick(now + 63, 63)
  T.eq(cmds(r, "ip rule add fwmark 0x0/0x0f000000 type unreachable pref 5264"), 2, "put back")
  T.eq(cmds(r, "ip rule add fwmark 0x0/0x0f000000 lookup main pref 5262"), 1, "and only it")
  T.eq(r.V:doc().conns[2].state, "up")
  ts.rules = EXIT4
  -- another exit node set by hand: down; the "block" device's table loses tailscale0, so it never
  -- leaves through that other node
  ts.exit = '"ExitNodeStatus":{"ID":"n9","Online":true,"TailscaleIPs":["100.90.9.9/32"]},'
  r.V:tick(now + 93, 93)
  local e = r.V:doc().conns[2]
  T.eq(e.state, "down"); T.eq(e.why, "other_exit")
  T.same(r.V:device(A), { via = "c2", down = "block", state = "blocked" })
  T.eq(r.sys.routes[782], nil, "no default dev tailscale0 in table 782")
  T.eq(cmds(r, "ip route replace unreachable default table 782"), 3, "(first, the forced apply, now)")
  T.eq(cmds(r, "ip route replace default dev tailscale0 table 782"), 2, "(first, the forced apply; not now)")
  -- Tailscale stopped, still naming our node: down, why ts_off
  ts.exit = '"ExitNodeStatus":{"ID":"n1","Online":true,"TailscaleIPs":["100.101.102.103/32"]},'; ts.backend = "Stopped"
  r.V:tick(now + 123, 123)
  T.eq(r.V:doc().conns[2].state, "down"); T.eq(r.V:doc().conns[2].why, "ts_off")
  local h = require("lookout.vpn.handlers").health_items(r.V)
  T.eq(h[1].id, "vpn_down"); T.eq(h[1].fix, "Turn Tailscale on in remote access, or let these devices use the normal connection on the VPN page.")
  -- back: up, tailscale0 in the table again
  ts.backend = "Running"
  r.V:tick(now + 153, 153)
  T.eq(r.V:doc().conns[2].state, "up"); T.eq(r.V:doc().conns[2].why, nil)
  T.eq(r.sys.routes[782]:match("^default dev tailscale0") ~= nil, true)
  -- the exit node unset in Tailscale (a sign-in that reset it): down
  ts.exit = ""
  r.V:tick(now + 183, 183)
  T.eq(r.V:doc().conns[2].state, "down"); T.eq(r.V:doc().conns[2].why, "not_set")
  -- the connection removed: the rules go
  real.writef(r.d .. "/lookout.conf", (OUT:gsub("config vpn 'c2'.*$", "")))
  real.writef(r.d .. "/vpn.json", real.json.stringify({ v = 1, devices = {} }))
  r.V:load(); r.V:apply()
  local off = 0
  for _, c in ipairs(r.sys.calls) do if c == VPN.exit_off_cmd() then off = off + 1 end end
  T.eq(off, 1, "exit_off_cmd on its own once")
  T.eq(r.V.applied.exit, nil)
  os.execute("rm -rf " .. r.d)
end)

T.test("vpn engine: a connection added while lookoutd runs is read at the next tick, not a minute later", function()
  local now = 1765400000
  local r = rig({ conf = OUT, fw = OUTFW })
  r.iface("tun0", 12, true); r.iface("tailscale0", nil)
  r.files["/sys/class/net/tun0/operstate"] = "unknown\n"
  r.V:load(); r.V:tick(now, 1)
  for t = 2, 5 do r.V:tick(now + t, t) end
  real.writef(r.d .. "/lookout.conf", OUT .. "\nconfig vpn 'c3'\n\toption owner 'outside'\n\toption kind 'tunnel'\n\toption dev 'tun1'\n")
  r.iface("tun1", 14, true); r.files["/sys/class/net/tun1/operstate"] = "unknown\n"
  r.V:load()
  T.eq(r.V:doc().conns[3].state, "connecting", "(no reading yet)")
  r.V:tick(now + 6, 6)
  T.ok(r.V:doc().conns[3].state ~= "connecting", "read at the next tick")
  os.execute("rm -rf " .. r.d)
end)

T.test("vpn engine: a disabled connection stays off, routes no device, drops boot guard and fires no health error", function()
  local now = 1765400000
  local conf = [[
config lookout 'main'
	option profile 'generic'

config vpn 'c1'
	option name 'Home VPN'
	option owner 'lookout'
	option iface 'lkvpn1'
	option dev 'lkvpn1'
	option kind 'wireguard'
	option enabled '0'
	option down 'block'
	option dns '1'
	list dns4 '10.2.0.1'
	option server 'nl.example.net'
]]
  local r = rig({ conf = conf, devices = { [A] = { via = "c1" } } })
  r.iface("lkvpn1", 7, false)
  r.V:load(); r.V:tick(now, 3)
  local doc = r.V:doc()
  T.eq(doc.conns[1].enabled, false)
  T.eq(doc.conns[1].state, "off")
  T.eq(doc.conns[1].devices, 1)
  T.same(r.V:device(A), { via = "c1", state = "direct" }, "device uses normal connection while VPN is off")
  T.eq(VPN.spec(r.V.conns, r.V.devs, r.V.health, { "br-lan" }), nil, "no routing spec while disabled")
  T.eq(VPN.hold(r.V.conns, r.V.devs, { "br-lan" }), nil, "boot guard does not block devices while disabled")
  T.same(require("lookout.vpn.handlers").health_items(r.V), {}, "no vpn_down error when intentionally off")
  os.execute("rm -rf " .. r.d)
end)

T.test("vpn: a single endpoint is meaningful only for one peer", function()
  local ep = "PUB\t[2001:db8::1]:51820\n"
  T.eq(VPN.parse_wg("", "", ep).endpoint, "[2001:db8::1]:51820")
  T.eq(VPN.parse_wg("", "", ep .. "OTHER\t192.0.2.1:443\n").endpoint, nil)
  T.eq(VPN.parse_wg("", "", "PUB\t(none)\n").endpoint, nil)
end)

T.test("vpn engine: rate intervals cannot cross counter sources or interface restarts", function()
  local now = 1765400000
  local r = rig({ viewing = function() return true end })
  r.iface("lkvpn1", 7, true)
  r.sys.wg.lkvpn1 = now - 10
  r.V:load()
  r.V:tick(now, 1)
  T.eq(r.V:doc().conns[1].dev, "lkvpn1")
  local base = "/sys/class/net/lkvpn1/statistics/"
  r.files[base .. "rx_bytes"], r.files[base .. "tx_bytes"] = "1000", "500"
  r.V:tick(now + 2, 2)
  T.eq(r.V:doc().conns[1].down_bps, nil)
  r.files[base .. "rx_bytes"] = "1200"
  r.V:tick(now + 4, 3)
  T.eq(r.V:doc().conns[1].down_bps, 800)
  T.eq(r.V:doc().conns[1].up_bps, 0)
  r.iface("lkvpn1", 8, true)
  r.files[base .. "rx_bytes"] = "5000"
  r.V:tick(now + 6, 4)
  T.eq(r.V:doc().conns[1].down_bps, nil)
  os.execute("rm -rf " .. r.d)
end)
