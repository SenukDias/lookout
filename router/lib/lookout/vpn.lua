-- vpn: send single devices through a VPN connection (per-device routing). nftables routers only.
--
-- What is stored where:
--   connections  `config vpn 'c<N>'` sections in lookout's settings (settings.lua), N = slot 1..4:
--                name, owner ('lookout': made by lookout | 'outside': a tunnel already on the router,
--                set up outside lookout, that lookout only routes devices through), iface (the router's
--                network interface, netifd; may be empty for a kernel-only device), dev (kernel device,
--                default iface), kind ('wireguard' | 'tunnel' (a tun device, e.g. an OpenVPN client) |
--                'exit' (a Tailscale exit node: dev tailscale0, exit = the node's Tailscale IPv4)),
--                down ('block' | 'direct': what its devices do while it is not up), dns ('1': their
--                lookups go to its DNS address), dns4 (list of IPv4), server (shown on the page)
--   devices      <data>/vpn.json { v = 1, devices = { mac = { via = "c1", down = nil | "block" |
--                "direct", dns = nil | true | false } } }   (nil: the connection's choice)
--
-- How a device goes through connection N (fw_nft.script has the nftables part):
--   * its MAC is in set vpn_N of lookout's table: prerouting marks its packets N << 24 (mask
--     0x0f000000); `ip rule` pref PREF+10N sends anything with a specific route the normal way
--     (`lookup main suppress_prefixlength 1`: home networks, the router, and the 0.0.0.0/1 +
--     128.0.0.0/1 pair another tunnel may have put in the main table; the guard below still
--     refuses a member's packet routed into another tunnel), pref PREF+10N+1
--     sends the rest to table TABLE+N: `default dev <dev>`, and under it `unreachable default
--     metric 65535`, which stays when the device goes (a second layer that needs no nftables).
--     IPv4 only: IPv6 has no route there, falls to the normal line and is refused by the guard.
--   * a Tailscale exit node (kind 'exit'): Tailscale puts a default route in its table 52, looked
--     up by its rule at pref 5270 for everything, so the whole router would leave through the exit
--     node. While such a connection exists, lookout keeps rules just before it (EXIT_RULES, prefs
--     5261-5268): the Tailscale network's own routes for everyone (`lookup 52
--     suppress_prefixlength 0`), unmarked packets keep the main table (`fwmark 0x0/0x0f000000
--     lookup main`: busybox `ip` has no `not`) and are unreachable when it has no route, then each
--     slot's marked packets their own table 78N (whose unreachable route ends the lookup, so
--     nothing marked reaches 5270). The exit slot's table has `default dev tailscale0` while the
--     connection is up (down: only its unreachable route, so "block" devices never leave through
--     another exit node set by hand). IPv6: the Tailscale network's routes, `lookup main`, then
--     unreachable (a routed device's IPv6 is refused by the guard). The rules are also netifd
--     `config rule` / `rule6` sections (vpn/setup.lua), so they are in place from boot, before
--     Tailscale starts. Tailscale deletes only its own prefs (by pref and table).
--   * the guard (forward) lets a member leave only through the tunnel or to a home network, so a
--     tunnel that is down, gone or not answering means no internet for it ("block").
--   * "direct": while the connection is not up, its MAC is taken out of the set, so it is an
--     ordinary device again until the connection answers.
--   * the boot guard (plan round 7a): the devices whose choice is "block" are also written, with
--     the same guard rule, to GUARD, a file the system firewall includes by itself at every start
--     and reload (its own table inet lookout_guard). So they stay off the normal connection from
--     boot until lookoutd starts, after a firewall stop/start, and when lookout's table is deleted.
--     Not kept over a firmware upgrade (sysupgrade keeps nothing under /usr/share). The file does
--     not exist while no device is set to "block".
-- Nothing runs and nothing is read while no connection exists (the module is not even loaded).
--
--   conns(st) -> { conn }          from settings.load(); conn = { id, slot, name, owner, iface, dev,
--                                  kind, down, dns, dns4, server }
--   devices(doc) -> { mac = { via, down, dns } }   vpn.json, cleaned
--   choice(d, conn) -> down, dns   a device's effective choices
--   spec(conns, devices, health, lans) -> spec | nil   what fw_nft.script and the rules need (pure)
--   hold(conns, devices, lans) -> hold | nil   the "block" devices per connection, whatever the
--                                  health: what fw_nft.guard_script needs (pure)
--   members(spec) -> { mac = slot }
--   route_cmd(slot, dev, down?) -> shell text   rule_off_cmd(slot) -> shell text   (pure)
--   EXIT_RULES, exit_missing(t4, t6) -> rules, exit_cmd(rules?) / exit_off_cmd() -> shell text,
--   has_exit(t4, t6), exit_rule(v, line), exit_section(rule)   the rules a Tailscale exit-node
--                                  connection needs (`ip rule show`, `ip -6 rule show`)
--   parse_ts(text, json) -> { backend, exit = { id, online, ips } | nil, nodes = [ { ip, name, online, id } ] } | nil
--                                  `tailscale status --json`: the exit node in use and the peers that offer one
--   has_route(text, dev) -> bool   `ip route show table 78N` holds `default dev <dev>`
--   parse_wg(handshakes, transfer) -> { handshake, rx, tx }
--   fw_ready(fw_secs, conn) -> bool  the firewall lets home devices out through it (pure)
--   state_of(h, conn, now, prev) -> state, stale, why   state: "up" | "connecting" | "stalled" | "down" |
--                                  "missing" | "needs_firewall"; prev: the last reading ({ stale, rx }).
--                                  A tunnel set up outside lookout gets down detection only (no
--                                  keepalive we know of); an exit node: down (why "ts_off": Tailscale
--                                  not running or tailscale0 gone; "other_exit" / "not_set": another
--                                  exit node or none set in Tailscale), stalled (set, but the node is offline)
--   clean_cmd() -> shell text      every rule and table of every slot (uninstall)
--   new(o) -> V                    o = { sys, cfg, base, data, run, fw (probe), lans = fn -> ifnames, viewing = fn -> bool,
--                                        ips = fn(mac) -> { ip, ... } (IPv4 and IPv6), blocked = fn -> macs,
--                                        online = fn(mac) -> bool (connected now) }
--                                  V.online and V.blocked are o's (vpn/handlers health_items counts with them)
--     V:load()                     re-read settings and vpn.json (start, reload)
--     V:check(now)                 read every connection's state; while a device is routed, also
--                                  whether its routes, lookout's table (with its VPN part) and the
--                                  guard's are still there; and whether the router's last check found
--                                  another tool that routes devices (<run>/remote/check-vpn.json)
--     V:apply(force)               bring the table, the rules, the routes and the guard in line (only
--                                  what changed, or what V:check found gone). The firewall refused the
--                                  VPN part: nothing is recorded as applied, V.failed is set (Health
--                                  item vpn_rules; devices report blocked or direct) and the next
--                                  ticks try again
--     V:guard(force)               the boot guard file and table (end of V:apply)
--     V:tick(t, tickn)             each cycle: a sysfs read per connection in use; health every CHECK
--                                  ticks (every SLOW ticks while no device is routed and nobody looks:
--                                  o.viewing); a refused apply again every RETRY ticks
--     V:doc() -> state.vpn         V:device(mac) -> device.vpn | nil      V:active() -> bool
local U = require "lookout.probes.putil"
local M = { MAX = 4, MAX_DEVS = 64, MASK = 0x0f000000, PREF = 8100, TABLE = 780, STALE_S = 180, CHECK = 30, SLOW = 150, RETRY = 5,
            WG = "/usr/bin/wg", FILE = "vpn.json", GUARD = "/usr/share/nftables.d/ruleset-post/40-lookout-vpn.nft",
            RP_ALL = "/proc/sys/net/ipv4/conf/all/rp_filter", TS_DEV = "tailscale0", TS_TABLE = 52,
            TS_BIN = { "/usr/sbin/tailscale", "/usr/bin/tailscale" } }
M.KINDS = { wireguard = true, tunnel = true, exit = true }

local DEV = "^[%w_.][%w_.%-]*$"   -- (no leading "-": a name is a command argument)
local function devname(v) return type(v) == "string" and #v <= 15 and v:match(DEV) and v or nil end
M.devname = devname

local function ip4(v)
  if type(v) ~= "string" then return nil end
  local a, b, c, d = v:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not d then return nil end
  for _, x in ipairs({ a, b, c, d }) do if tonumber(x) > 255 or (#x > 1 and x:sub(1, 1) == "0") then return nil end end
  return v
end
M.ip4 = ip4

function M.slot(id) return type(id) == "string" and tonumber(id:match("^c([1-4])$")) or nil end

------------------------------------------------------------------ what is stored
function M.conns(st)
  local S = require "lookout.settings"
  local out = {}
  for _, s in ipairs(st and S.sections(st, "vpn") or {}) do
    local slot = M.slot(s.name)
    local o = s.o or {}
    local kind = M.KINDS[o.kind] and o.kind or "wireguard"
    local iface = devname(o.iface)
    local dev = kind == "exit" and M.TS_DEV or devname(o.dev) or iface
    if slot and dev then
      local dns4 = {}
      for _, a in ipairs(U.list(o.dns4)) do if ip4(a) and #dns4 < 2 then dns4[#dns4 + 1] = a end end
      out[#out + 1] = { id = s.name, slot = slot, name = (type(o.name) == "string" and o.name ~= "") and o.name or ("VPN " .. slot),
                        owner = o.owner == "outside" and "outside" or "lookout", iface = iface, dev = dev,
                        kind = kind, enabled = o.enabled ~= "0", down = o.down == "direct" and "direct" or "block",
                        dns = o.dns == "1" and #dns4 > 0, dns4 = dns4, server = type(o.server) == "string" and o.server or nil,
                        exit = kind == "exit" and ip4(o.exit) or nil }
    end
  end
  table.sort(out, function(a, b) return a.slot < b.slot end)
  return out
end

function M.devices(doc)
  local out = {}
  local d = type(doc) == "table" and type(doc.devices) == "table" and doc.devices or {}
  for mac, v in pairs(d) do
    mac = U.mac(mac)
    if mac and type(v) == "table" and M.slot(v.via) then
      local dns = nil   -- (not `(x) and v.dns or nil`: that turns false, "through this router", into nil)
      if v.dns == true or v.dns == false then dns = v.dns end
      out[mac] = { via = v.via, down = (v.down == "block" or v.down == "direct") and v.down or nil, dns = dns }
    end
  end
  return out
end

function M.choice(d, conn)
  local down = d.down or conn.down
  local dns = d.dns
  if dns == nil then dns = conn.dns end
  return down, dns and #conn.dns4 > 0 or false
end

------------------------------------------------------------------ what to apply
local function byid(conns) local m = {}; for _, c in ipairs(conns) do m[c.id] = c end; return m end

-- health: id -> { state }; lans: the home networks' interface names
function M.spec(conns, devices, health, lans)
  local by = byid(conns)
  local per = {}
  for mac, d in pairs(devices) do
    local c = by[d.via]
    if c and c.enabled ~= false then
      local down, dns = M.choice(d, c)
      local up = (health[c.id] or {}).state == "up"
      local p = per[c.id] or { slot = c.slot, dev = c.dev, macs = {}, dns = {}, dns4 = c.dns4[1] }
      per[c.id] = p
      if up or down == "block" then
        p.macs[#p.macs + 1] = mac
        if dns then p.dns[#p.dns + 1] = mac end
      end
    end
  end
  local out = {}
  for _, c in ipairs(conns) do if per[c.id] then out[#out + 1] = per[c.id] end end
  if #out == 0 then return nil end
  for _, p in ipairs(out) do table.sort(p.macs); table.sort(p.dns); if #p.dns == 0 then p.dns4 = nil end end
  local l = {}
  for _, n in ipairs(lans or {}) do if devname(n) then l[#l + 1] = n end end
  table.sort(l)
  return { lans = l, conns = out }
end

-- the devices whose effective choice is "block", per connection, whatever its health (the boot
-- guard holds them when nothing else runs); nil when there is none
function M.hold(conns, devices, lans)
  local by = byid(conns)
  local per = {}
  for mac, d in pairs(devices or {}) do
    local c = by[d.via]
    if c and c.enabled ~= false and M.choice(d, c) == "block" then
      local p = per[c.id] or { slot = c.slot, dev = c.dev, macs = {} }
      per[c.id] = p
      p.macs[#p.macs + 1] = mac
    end
  end
  local out = {}
  for _, c in ipairs(conns) do if per[c.id] then table.sort(per[c.id].macs); out[#out + 1] = per[c.id] end end
  if #out == 0 then return nil end
  local l = {}
  for _, n in ipairs(lans or {}) do if devname(n) then l[#l + 1] = n end end
  table.sort(l)
  return { lans = l, conns = out }
end

function M.members(spec)
  local m = {}
  for _, c in ipairs(spec and spec.conns or {}) do for _, mac in ipairs(c.macs) do m[mac] = c.slot end end
  return m
end

local function mark(slot) return string.format("0x0%d000000", slot) end
local function prefs(slot) return M.PREF + 10 * slot, M.PREF + 10 * slot + 1 end
function M.rule_off_cmd(slot)
  local p1, p2 = prefs(slot)
  return "while ip rule del pref " .. p1 .. " 2>/dev/null; do :; done; while ip rule del pref " .. p2 .. " 2>/dev/null; do :; done; "
      .. "ip route flush table " .. (M.TABLE + slot) .. " 2>/dev/null"
end
-- (suppress_prefixlength 1, not 0: the two half-internet routes another tunnel may put in the
-- main table are skipped too, so they never catch a routed device's traffic. The unreachable
-- route stays in the table when the device goes and the kernel drops `default dev`.)
-- (down: the table gets only its unreachable route; a Tailscale exit node that is down keeps
-- tailscale0 up, and `default dev` would send its devices wherever Tailscale sends traffic now)
function M.route_cmd(slot, dev, down)
  assert(devname(dev), "device name")
  local p1, p2 = prefs(slot)
  local m = mark(slot) .. "/0x0f000000"
  local t = M.TABLE + slot
  return M.rule_off_cmd(slot) .. "; "
      .. "ip rule add fwmark " .. m .. " lookup main suppress_prefixlength 1 pref " .. p1 .. "; "
      .. "ip rule add fwmark " .. m .. " lookup " .. t .. " pref " .. p2 .. "; "
      .. (down and "" or ("ip route replace default dev " .. dev .. " table " .. t .. " 2>/dev/null; "))
      .. "ip route replace unreachable default table " .. t .. " metric 65535 2>/dev/null"
end
function M.has_route(text, dev)
  for line in (text or ""):gmatch("[^\n]+") do
    if line:match("^default dev (%S+)") == dev then return true end
  end
  return false
end
-- the rules a Tailscale exit-node connection needs, just before Tailscale's `lookup 52` (pref 5270).
-- IPv4: 5261 the Tailscale network's own routes for everyone, 5262 unmarked packets keep the main
-- table, 5263 a marked packet's home networks the normal way, 5264 an unmarked packet the main
-- table can't route (no IPv4 default while the WAN redials) ends here, unreachable, instead of
-- falling to Tailscale's default route; 5265-5268 each slot's marked packets their own table (its
-- unreachable route ends the lookup there). IPv6: 5261 the Tailscale network, 5262 main, 5263
-- unreachable (an IPv4-only line has no IPv6 default: without it the router's own IPv6 would leave
-- through the exit node). Each: { v, pref, args (`ip rule add` words; `type unreachable` is the
-- form busybox `ip` takes too), uci (the same rule as a netifd `config rule` / `rule6` section),
-- show (a Lua pattern that `ip rule show` prints for it, busybox and ip-full) }.
local function R(v, pref, args, uci, show) return { v = v, pref = pref, args = args, uci = uci, show = show } end
M.EXIT_RULES = {
  R(4, 5261, "lookup 52 suppress_prefixlength 0", { lookup = "52", suppress_prefixlength = "0" }, "lookup 52 suppress_prefixlength 0"),
  R(4, 5262, "fwmark 0x0/0x0f000000 lookup main", { mark = "0x0/0x0f000000", lookup = "main" }, "fwmark 0x?0?/0xf000000 lookup main%s*$"),
  R(4, 5263, "lookup main suppress_prefixlength 1", { lookup = "main", suppress_prefixlength = "1" }, "lookup main suppress_prefixlength 1"),
  R(4, 5264, "fwmark 0x0/0x0f000000 type unreachable", { mark = "0x0/0x0f000000", action = "unreachable" }, "fwmark 0x?0?/0xf000000 .*unreachable"),
}
for slot = 1, M.MAX do
  local t = tostring(M.TABLE + slot)
  M.EXIT_RULES[#M.EXIT_RULES + 1] = R(4, 5264 + slot, "fwmark " .. mark(slot) .. "/0x0f000000 lookup " .. t,
    { mark = mark(slot) .. "/0x0f000000", lookup = t }, "fwmark 0x" .. slot .. "000000/0xf000000 lookup " .. t)
end
M.EXIT_RULES[#M.EXIT_RULES + 1] = R(6, 5261, "lookup 52 suppress_prefixlength 0", { lookup = "52", suppress_prefixlength = "0" }, "lookup 52 suppress_prefixlength 0")
M.EXIT_RULES[#M.EXIT_RULES + 1] = R(6, 5262, "lookup main", { lookup = "main" }, "from all lookup main%s*$")
M.EXIT_RULES[#M.EXIT_RULES + 1] = R(6, 5263, "type unreachable", { action = "unreachable" }, "unreachable")
-- the netifd section of a rule (network.lookout_vpn_exit4_5261 ...): netifd puts them in place
-- when the network starts at boot, before Tailscale restores its exit node, and again after a
-- network restart; lookoutd adds any that is missing (exit_cmd) and checks them
function M.exit_section(r) return "lookout_vpn_exit" .. r.v .. "_" .. r.pref end
local function ipr(v) return v == 6 and "ip -6 rule" or "ip rule" end
-- the rules not in place, from `ip rule show` and `ip -6 rule show` (IPv6's only when that shows
-- any rule: a kernel without IPv6 has none, and lookout would add them again at every check)
function M.exit_missing(t4, t6)
  local have = { [4] = {}, [6] = {} }
  for v, text in pairs({ [4] = t4 or "", [6] = t6 or "" }) do
    for line in text:gmatch("[^\n]+") do
      local p, rest = line:match("^(%d+):%s*(.-)%s*$")
      if p then local h = have[v][tonumber(p)] or {}; h[#h + 1] = rest; have[v][tonumber(p)] = h end
    end
  end
  local out = {}
  local v6 = next(have[6]) ~= nil
  for _, r in ipairs(M.EXIT_RULES) do
    local ok = r.v == 6 and not v6
    for _, rest in ipairs(have[r.v][r.pref] or {}) do if rest:match(r.show) then ok = true end end
    if not ok then out[#out + 1] = r end
  end
  return out
end
function M.exit_off_cmd()
  local l = {}
  for _, r in ipairs(M.EXIT_RULES) do l[#l + 1] = "while " .. ipr(r.v) .. " del pref " .. r.pref .. " 2>/dev/null; do :; done" end
  return table.concat(l, "; ")
end
-- the commands that add the rules in list (default: all): each one's pref is emptied first (an
-- older or partial rule there), so the rules in place are never taken away and put back
function M.exit_cmd(list)
  local l = {}
  for _, r in ipairs(list or M.EXIT_RULES) do
    l[#l + 1] = "while " .. ipr(r.v) .. " del pref " .. r.pref .. " 2>/dev/null; do :; done; " .. ipr(r.v) .. " add " .. r.args .. " pref " .. r.pref .. " 2>/dev/null"
  end
  return table.concat(l, "; ")
end
-- every exit rule is in place
function M.has_exit(t4, t6) return #M.exit_missing(t4, t6) == 0 end
-- is this `ip rule show` line one of lookout's exit rules? (vpn/setup.lua parse_rules: not another tool)
function M.exit_rule(v, line)
  local p, rest = (line or ""):match("^(%d+):%s*(.-)%s*$")
  for _, r in ipairs(M.EXIT_RULES) do if r.v == v and tonumber(p) == r.pref and rest:match(r.show) then return true end end
  return false
end
function M.clean_cmd()
  local l = {}
  for slot = 1, M.MAX do l[#l + 1] = M.rule_off_cmd(slot) end
  l[#l + 1] = M.exit_off_cmd()
  return table.concat(l, "; ")
end

-- `tailscale status --json`: the exit node Tailscale uses now (ExitNodeStatus: its ID, Online and
-- addresses) and the peers that offer to be one (ExitNodeOption), by their Tailscale IPv4
local function ts_name(p)
  local n = type(p.HostName) == "string" and p.HostName or ""
  if not n:match("^[%w][%w%.%-_ ]*$") or #n > 63 then
    n = type(p.DNSName) == "string" and p.DNSName:match("^([%w][%w%-]*)%.") or ""
  end
  return n ~= "" and n or nil
end
function M.parse_ts(text, json)
  local ok, t = pcall(json.parse, text or "")
  if not ok or type(t) ~= "table" then return nil end
  local r = { backend = type(t.BackendState) == "string" and t.BackendState or nil, nodes = {} }
  local x = type(t.ExitNodeStatus) == "table" and t.ExitNodeStatus or nil
  if x then
    local ips = {}
    for _, a in ipairs(type(x.TailscaleIPs) == "table" and x.TailscaleIPs or {}) do
      local v = type(a) == "string" and ip4((a:gsub("/32$", ""))) or nil
      if v then ips[#ips + 1] = v end
    end
    r.exit = { id = type(x.ID) == "string" and x.ID or nil, online = x.Online == true, ips = ips }
  end
  for _, p in pairs(type(t.Peer) == "table" and t.Peer or {}) do
    if type(p) == "table" and p.ExitNodeOption == true then
      local ip
      for _, a in ipairs(type(p.TailscaleIPs) == "table" and p.TailscaleIPs or {}) do if not ip then ip = ip4(a) end end
      if ip then r.nodes[#r.nodes + 1] = { ip = ip, name = ts_name(p) or ip, online = p.Online == true, id = type(p.ID) == "string" and p.ID or nil, current = p.ExitNode == true } end
    end
  end
  table.sort(r.nodes, function(a, b) if a.online ~= b.online then return a.online end; return a.name:lower() < b.name:lower() end)
  while #r.nodes > 16 do r.nodes[#r.nodes] = nil end
  return r
end

------------------------------------------------------------------ health
-- `wg show <dev> latest-handshakes` and `... transfer` (never `dump` or `showconf`: they print the
-- private key)
function M.parse_wg(hs, tr, ep)
  local h, rx, tx, endpoint = 0, 0, 0, nil
  for line in (hs or ""):gmatch("[^\n]+") do
    local t = tonumber(line:match("%s(%d+)%s*$") or "")
    if t and t > h then h = t end
  end
  for line in (tr or ""):gmatch("[^\n]+") do
    local r, x = line:match("%s(%d+)%s+(%d+)%s*$")
    if r then rx = rx + tonumber(r); tx = tx + tonumber(x) end
  end
  for line in (ep or ""):gmatch("[^\n]+") do
    local e = line:match("%s(%S+)%s*$")
    if e and e ~= "(none)" then endpoint = e; break end
  end
  return { handshake = h, rx = rx, tx = tx, endpoint = endpoint }
end

-- the firewall lets the main home network out through this connection: a zone holds its interface
-- (or device) and the home zone forwards to it, or it is in the home zone itself
function M.fw_ready(fw, conn)
  local zone
  -- (an exit node's tailscale0: a zone may hold it by device or by its network interface, which
  -- remote access names "tailscale")
  local iface = conn.kind == "exit" and "tailscale" or conn.iface
  for _, z in ipairs(U.all(fw, "zone")) do
    local o = z.o or {}
    for _, n in ipairs(U.list(o.network)) do if iface and n == iface then zone = o.name end end
    for _, n in ipairs(U.list(o.device)) do if n == conn.dev then zone = o.name end end
  end
  if not zone then return false end
  if zone == "lan" then return true end
  for _, f in ipairs(U.all(fw, "forwarding")) do
    local o = f.o or {}
    if o.src == "lan" and o.dest == zone and o.enabled ~= "0" then return true end
  end
  return false
end

-- h = { present, up, wg (parse_wg or nil), fw (fw_ready) , wg_bin; an exit node: backend
-- (Tailscale's BackendState), exit (parse_ts' exit) }; prev = the last reading of this connection
-- ({ stale, rx }) or nil. Second value: this reading's handshake is old (stale). Third, an exit node
-- that is down: why ("ts_off": Tailscale isn't running, or tailscale0 is gone; "other_exit":
-- Tailscale uses another exit node; "not_set": none)
function M.state_of(h, conn, now, prev)
  if conn.enabled == false then return "off", false end
  if conn.kind == "exit" then
    -- (a stopped Tailscale may still name the exit node it remembers)
    if not (h.present and h.up) or h.backend ~= "Running" then return "down", nil, "ts_off" end
    if h.fw == false then return "needs_firewall" end
    local x = h.exit
    local mine = false
    for _, a in ipairs(x and x.ips or {}) do if a == conn.exit then mine = true end end
    -- not set in Tailscale (a sign-in with reset), or another one set by hand
    if not mine then return "down", nil, x and "other_exit" or "not_set" end
    if not x.online then return "stalled" end
    return "up", false
  end
  if not h.present then
    if conn.owner == "lookout" and conn.kind == "wireguard" and h.wg_bin == false then return "missing" end
    return "down"
  end
  if not h.up then return "down" end
  if h.fw == false then return "needs_firewall" end
  if conn.kind == "wireguard" and h.wg then
    if h.wg.handshake == 0 then return "connecting" end
    -- lookout's connections keep alive every 25 s: with no handshake for 3 minutes the keys have
    -- expired and nothing passes (WireGuard's reject-after time). Only on the second reading in a
    -- row, with nothing received in between: a clock step (time sync at boot) makes one reading
    -- look old, and "direct" devices would move to the normal connection and back for it.
    if conn.owner == "lookout" and now - h.wg.handshake > M.STALE_S then
      if prev and prev.stale and not (h.wg.rx > (prev.rx or 0)) then return "stalled", true end
      return "up", true
    end
  end
  return "up", false
end

------------------------------------------------------------------ the engine
function M.new(o)
  local sys = o.sys or require "lookout.sys"
  local cfg = o.cfg or {}
  local DATA = o.data or cfg.data_dir
  local V = { conns = {}, devs = {}, health = {}, applied = { routes = {} }, online = o.online, blocked = o.blocked }
  local fw = o.fw
  local FN = require "lookout.probes.fw_nft"

  function V:load()
    local okS, st = pcall(require("lookout.settings").load, o.base or cfg.base, { sys = sys })
    V.conns = okS and M.conns(st) or {}
    local p = DATA .. "/" .. M.FILE
    if sys.loadjson_checked then
      local doc = sys.loadjson_checked(p)
      if doc then V.devs = M.devices(doc); V.loaded = true end
    else
      V.devs = M.devices(sys.loadjson(p, {})); V.loaded = true
    end
    local live = {}
    for _, c in ipairs(V.conns) do
      live[c.id] = true
      -- a new connection: read its health at the next tick, not at the next full check (until
      -- then the page would say it isn't connecting)
      if not V.health[c.id] then V.checked = nil end
    end
    for id in pairs(V.health) do if not live[id] then V.health[id] = nil end end
  end

  function V:active() return #V.conns > 0 end

  -- a connection in use: one with a device on it
  local function in_use()
    local u = {}
    for _, d in pairs(V.devs) do u[d.via] = true end
    return u
  end

  -- the device's interface number and whether it is up: its IFF_UP flag, and for a tunnel set up
  -- outside lookout (a tun device whose program may have lost its server) its operstate too
  local DOWN = { down = true, lowerlayerdown = true, notpresent = true, dormant = true }
  local function present(dev, kind)
    local idx = sys.readf("/sys/class/net/" .. dev .. "/ifindex")
    local fl = sys.readf("/sys/class/net/" .. dev .. "/flags")
    local f = tonumber((fl or ""):match("^%s*(%S+)") or "")
    local up = f and f % 2 == 1 or false
    if up and kind == "tunnel" then
      local op = (sys.readf("/sys/class/net/" .. dev .. "/operstate") or ""):match("^%s*(%S+)")
      if op and DOWN[op] then up = false end
    end
    return idx and idx:match("%d+") or nil, up
  end
  -- bytes through a device that is not WireGuard's (no `wg show` for it)
  local function stats(dev)
    local base = "/sys/class/net/" .. dev .. "/statistics/"
    local rx, tx = tonumber((sys.readf(base .. "rx_bytes") or ""):match("%d+") or ""), tonumber((sys.readf(base .. "tx_bytes") or ""):match("%d+") or "")
    return rx and tx and { rx = rx, tx = tx } or nil
  end
  -- Tailscale's own reading of the exit node (one `tailscale status --json` per check, only while
  -- an exit-node connection exists)
  local function ts_status()
    for _, b in ipairs(M.TS_BIN) do
      if sys.exists(b) then return M.parse_ts(sys.run(b .. " status --json 2>/dev/null"), sys.json) end
    end
  end

  -- the boot guard as it is in place: its file's text (read once), false when there is none
  local function guard_have()
    local A = V.applied
    if A.guard == nil then A.guard = sys.readf(M.GUARD) or false end
    return A.guard
  end

  -- read every connection's state (a sysfs read each; `wg show` for WireGuard; the firewall once).
  -- While a device is routed: `ip route show table 78N` for each slot applied with its device up,
  -- and one `nft list tables`; what is gone is put back by the next V:apply.
  function V:check(now)
    V.checked = true
    if #V.conns == 0 then return end
    local A = V.applied
    if next(V.devs) ~= nil then
      for slot, w in pairs(A.routes) do
        local dev, up = w:match("^(.-)#[^#]*#(%a+)$")
        if dev and up == "up" and not M.has_route(sys.run("ip route show table " .. (M.TABLE + slot) .. " 2>/dev/null"), dev) then
          A.routes[slot] = nil
        end
      end
      if fw and fw.tables then
        local have = guard_have()
        if (A.done and A.spec) or have then
          local t = fw:tables()
          if A.done and A.spec and not t.table then V.lost = true end
          -- the table is there but without its VPN part (rebuilt by another process without it)
          if A.done and A.spec and t.table and fw.vpn_loaded and not fw:vpn_loaded() then V.lost = true end
          if have and (not t.guard or not sys.exists(M.GUARD)) then V.guard_lost = true end
        end
      end
    end
    -- another tool also routes devices: what the router's last check found (vpn/setup.lua), for
    -- the page's notice
    local chk = o.run and sys.loadjson(o.run .. "/remote/check-vpn.json", nil)
    V.other = type(chk) == "table" and chk.other == true or nil
    local fwsecs = U.uci(sys.uci_show("firewall"))
    local wgbin = sys.exists(M.WG)
    local ts, exits = nil, false
    for _, c in ipairs(V.conns) do if c.kind == "exit" then exits = true end end
    if exits then
      ts = ts_status()
      -- lookout's exit rules are still there (Tailscale deletes only its own; someone may flush)
      if A.exit and not M.has_exit(sys.run("ip rule show 2>/dev/null"), sys.run("ip -6 rule show 2>/dev/null")) then A.exit = nil end
    end
    for _, c in ipairs(V.conns) do
      local was = V.health[c.id] or {}
      if c.enabled == false then
        V.health[c.id] = { state = "off", since = (was.state == "off" and was.since) or now }
      else
        local idx, up = present(c.dev, c.kind)
        local h = { present = idx ~= nil, up = up, wg_bin = wgbin, fw = M.fw_ready(fwsecs, c), ifindex = idx }
        if c.kind == "exit" then h.exit, h.backend = ts and ts.exit or nil, ts and ts.backend or nil end
        if idx then h.stats = stats(c.dev) end
        if idx and up then
          local ip_out = sys.run("ip -4 -o addr show dev '" .. c.dev .. "' 2>/dev/null")
          h.ip4 = ip_out and ip_out:match("inet%s+(%d+%.%d+%.%d+%.%d+)") or nil
        end
        if idx and up and c.kind == "wireguard" and wgbin then
          local dq = "'" .. c.dev .. "'"
          local out = sys.run("wg show " .. dq .. " latest-handshakes 2>/dev/null; echo '--'; wg show " .. dq .. " transfer 2>/dev/null; echo '--'; wg show " .. dq .. " endpoints 2>/dev/null")
          local a, b, ep = out:match("^(.-)%-%-\n?(.-)%-%-\n?(.*)$")
          if not ep then a, b = out:match("^(.-)%-%-\n?(.*)$") end
          h.wg = M.parse_wg(a or "", b or "", ep or "")
        end
        local s, stale, why = M.state_of(h, c, now, was.wg and { stale = was.stale, rx = was.wg.rx } or nil)
        local st0 = h.stats or (h.wg and { rx = h.wg.rx, tx = h.wg.tx })
        local prev_live = was.live
        local dn, up_r
        if st0 and prev_live and prev_live.at and now > prev_live.at then
          local dt = now - prev_live.at
          if st0.rx >= prev_live.rx and st0.tx >= prev_live.tx then
            dn = math.floor((st0.rx - prev_live.rx) * 8 / dt + 0.5)
            up_r = math.floor((st0.tx - prev_live.tx) * 8 / dt + 0.5)
          end
        end
        local live = st0 and { rx = st0.rx, tx = st0.tx, at = now, down_bps = dn or (was.live and was.live.down_bps) or 0, up_bps = up_r or (was.live and was.live.up_bps) or 0 } or nil
        V.health[c.id] = { state = s, since = (was.state == s and was.since) or now, ifindex = idx, up = up, wg = h.wg, stale = stale, stats = h.stats, ip4 = h.ip4 or was.ip4, live = live, why = why }
      end
    end
  end

  -- the devices whose path changed lose their open connections (every address they have, IPv4 and
  -- IPv6), so they take the new one; flows the flow offload had taken over end too (fw_nft flush)
  local function flush(changed)
    if not (fw and fw.flush) or not o.ips then return end
    for mac in pairs(changed) do fw:flush(o.ips(mac) or {}) end
  end

  -- strict reverse-path filtering (1) would drop the answers that come back through the tunnel:
  -- loose (2) on the tunnel's device then. OpenWrt's default is 0, so one read in the common case.
  -- (Not sys.writef: a file in /proc takes no rename.)
  local function loose_rp(dev)
    local own = "/proc/sys/net/ipv4/conf/" .. dev .. "/rp_filter"
    local a, b = sys.readf(M.RP_ALL), sys.readf(own)
    if not ((a and a:match("^%s*1%s*$")) or (b and b:match("^%s*1%s*$"))) then return end
    local f = sys.open(own, "w")
    if f then f:write("2\n"); f:close() end
  end

  -- the exit rules that are missing, and only those (the ones in place are never taken away, so no
  -- packet meets a gap: lookoutd's start forces this)
  local function exit_rules()
    local miss = M.exit_missing(sys.run("ip rule show 2>/dev/null"), sys.run("ip -6 rule show 2>/dev/null"))
    if #miss > 0 then sys.exec(M.exit_cmd(miss)) end
    V.applied.exit = true
  end

  local function same(a, b)
    if a == nil or b == nil then return a == b end
    return require("lookout.probes.fw_nft").script({}, a) == require("lookout.probes.fw_nft").script({}, b)
  end

  function V:apply(force)
    force = force or V.lost
    V.lost = nil
    local lans = o.lans and o.lans() or {}
    local spec = M.spec(V.conns, V.devs, V.health, lans)
    local A = V.applied
    if force or not A.done or not same(spec, A.spec) then
      local ok, err = true, nil
      if fw and fw.vpn_sync then ok, err = fw:vpn_sync(spec, o.blocked and o.blocked() or nil) end
      if not ok then
        -- refused (the table in place, or a blocks-only one, stays: fw_nft.vpn_sync): nothing is
        -- recorded as applied, so the next ticks try again; the page and Health say so
        if not V.failed then io.stderr:write("lookout: vpn: " .. tostring(err) .. "\n") end
        V.failed = { since = V.failed and V.failed.since or os.time() }
        V:guard(false, lans)   -- (the boot guard's own table keeps the "block" devices off the normal connection)
        local exit = false
        for _, c in ipairs(V.conns) do if c.kind == "exit" then exit = true end end
        if exit and not A.exit then exit_rules() end
        return
      end
      V.failed = nil
      -- the devices whose path changed lose their open connections; on the first apply after
      -- lookoutd's start that is every member (the tunnel may have been up before it, and a
      -- device's connections opened by the normal connection would stay there)
      local was, now_ = M.members(A.spec), M.members(spec)
      local changed = {}
      for mac, s in pairs(now_) do if was[mac] ~= s then changed[mac] = true end end
      for mac in pairs(was) do if not now_[mac] then changed[mac] = true end end
      flush(changed)
      A.spec, A.done = spec, true
    end
    -- routes: one rule pair and one table per connection in use, redone when its device changed:
    -- another device, interface number or up flag (a link that went down and up again with the
    -- same number has lost `default dev`; a route added while it was down never took), or when
    -- V:check found the route gone
    local want = {}
    for _, c in ipairs(spec and spec.conns or {}) do
      local cc
      for _, x in ipairs(V.conns) do if x.slot == c.slot then cc = x end end
      local h = cc and V.health[cc.id] or {}
      -- (an exit node that is down or not read yet: tailscale0 is up, but its default route would
      -- send "block" devices to whatever exit node Tailscale uses now, or none)
      local up = h.up and not (cc and cc.kind == "exit" and h.state ~= "up" and h.state ~= "stalled")
      want[c.slot] = c.dev .. "#" .. tostring(h.ifindex or "-") .. "#" .. (up and "up" or "down")
    end
    for slot = 1, M.MAX do
      local w, have = want[slot], A.routes[slot]
      if w and (force or w ~= have) then
        local dev = w:match("^(.-)#")
        sys.exec(M.route_cmd(slot, dev, not w:match("#up$")))
        if w:match("#up$") then loose_rp(dev) end
        A.routes[slot] = w
      elseif not w and have then
        sys.exec(M.rule_off_cmd(slot))
        A.routes[slot] = nil
      end
    end
    -- a Tailscale exit-node connection: lookout's rules before Tailscale's, whatever its devices
    -- (without them an exit node set in Tailscale would carry the whole router)
    local exit = false
    for _, c in ipairs(V.conns) do if c.kind == "exit" then exit = true end end
    if exit and (force or not A.exit) then exit_rules()
    elseif not exit and A.exit then sys.exec(M.exit_off_cmd()); A.exit = nil end
    V:guard(false, lans)
  end

  -- the boot guard: rewritten only when what it holds changed (its "block" devices, their
  -- connections' devices, the home networks), or when V:check found its file or table gone
  function V:guard(force, lans)
    if not (fw and fw.guard_sync) then return end
    force = force or V.guard_lost
    V.guard_lost = nil
    local text = FN.guard_script(M.hold(V.conns, V.devs, lans or (o.lans and o.lans()) or {})) or false
    local have = guard_have()
    if not force and text == have then return end
    if not text and not have then return end
    local ok, err = fw:guard_sync(text or nil)
    if ok then V.applied.guard = text
    else io.stderr:write("lookout: vpn: boot guard: " .. tostring(err) .. "\n") end
  end

  -- each cycle: has a device in use come or gone (one sysfs read per connection in use); the full
  -- check every CHECK cycles
  function V:tick(t, tickn)
    if #V.conns == 0 then return end
    tickn = tickn or 0
    -- the health reading costs a `uci show firewall` and a `wg show` per connection: while no
    -- device is routed and nobody looks at the dashboard, every SLOW ticks only (someone opening
    -- it gets a fresh one at once when the last is older than CHECK ticks)
    local every = (next(V.devs) ~= nil or (o.viewing ~= nil and o.viewing())) and M.CHECK or M.SLOW
    if V.checked and not V.ctick then V.ctick = tickn end   -- (lookoutd's start checked before the first tick)
    local due = not V.checked or tickn - V.ctick >= every
    if due then V.ctick = tickn end
    if V.failed and tickn - (V.rtick or 0) >= M.RETRY then V.rtick = tickn; V:apply() end
    if not due then
      local u = in_use()
      local viewing = o.viewing ~= nil and o.viewing()
      for _, c in ipairs(V.conns) do
        if (u[c.id] or viewing) and c.enabled ~= false then
          local idx, up = present(c.dev, c.kind)
          local h = V.health[c.id] or {}
          if idx ~= h.ifindex or up ~= (h.up == true) then due = true end
          if idx and viewing then
            local st0 = stats(c.dev)
            if st0 then
              local prev = h.live
              local dn, up_r = 0, 0
              if prev and prev.at and t > prev.at and st0.rx >= prev.rx and st0.tx >= prev.tx then
                local dt = t - prev.at
                dn = math.floor((st0.rx - prev.rx) * 8 / dt + 0.5)
                up_r = math.floor((st0.tx - prev.tx) * 8 / dt + 0.5)
              elseif prev then
                dn, up_r = prev.down_bps or 0, prev.up_bps or 0
              end
              h.live = { rx = st0.rx, tx = st0.tx, at = t, down_bps = dn, up_bps = up_r }
              h.stats = st0
              V.health[c.id] = h
            end
          end
        end
      end
    end
    if due then V:check(t); V:apply() end
  end

  function V:doc()
    local l = {}
    local u = {}
    for _, d in pairs(V.devs) do u[d.via] = (u[d.via] or 0) + 1 end
    for _, c in ipairs(V.conns) do
      local h = V.health[c.id] or {}
      local e = { id = c.id, name = c.name, kind = c.kind, owned = c.owner == "lookout", enabled = c.enabled ~= false,
                  state = h.state or (c.enabled == false and "off" or "connecting"),
                  since = h.since and math.floor(h.since) or nil, down = c.down, dns = c.dns, dns4 = c.dns4, server = c.server,
                  dev = c.dev, ip4 = h.ip4, devices = u[c.id] or 0 }
      if h.wg then
        e.handshake = h.wg.handshake > 0 and h.wg.handshake or nil
        e.endpoint = h.wg.endpoint
        e.rx_bytes = (h.live and h.live.rx) or h.wg.rx
        e.tx_bytes = (h.live and h.live.tx) or h.wg.tx
      elseif h.stats then
        e.rx_bytes, e.tx_bytes = h.stats.rx, h.stats.tx
      end
      if h.live then
        e.down_bps, e.up_bps = h.live.down_bps, h.live.up_bps
      end
      -- set up outside lookout: its device, shown on the card
      if c.owner == "outside" then e.dev = c.dev end
      -- an exit node that is down: why (the card says what to do)
      if c.kind == "exit" and h.state == "down" then e.why = h.why end
      l[#l + 1] = e
    end
    return { max = M.MAX, conns = l, other = V.other }
  end

  function V:device(mac)
    local d = V.devs[mac]
    if not d then return nil end
    local c
    for _, x in ipairs(V.conns) do if x.id == d.via then c = x end end
    if not c then return nil end
    local down = M.choice(d, c)
    local st = (V.health[c.id] or {}).state
    -- (the firewall refused the VPN part: not through it, whatever the connection's health)
    local now_ = c.enabled == false and "direct" or ((st == "up" and not V.failed) and "on" or (down == "block" and "blocked" or "direct"))
    return { via = d.via, down = d.down, dns = d.dns, state = now_ }
  end

  return V
end

return M
