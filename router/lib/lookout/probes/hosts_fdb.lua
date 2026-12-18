-- probes/hosts_fdb: which bridge port each MAC sits behind (wired port, or a Wi-Fi interface that
-- is a bridge member), from the bridge forwarding table. `bridge fdb show br <br>` (package
-- ip-bridge) when present, else busybox `brctl showmacs <br>`, else the kernel's
-- /sys/class/net/<br>/brforward; the last two give port numbers, mapped to names through
-- /sys/class/net/<member>/brport/port_no. Plan section 4 hosts_p:ports(), 8.1.
--
--   detect(ctx) -> score, reason   60 when a bridge answers with forwarding entries, else 0
--   new(ctx) -> fdb_p
--     fdb_p:ports() -> { [mac] = port_ifname }, meta
--       meta = { bridges = { "br-lan", ... }, src = "bridge" | "brctl" | "sysfs", dsa = bool, wired_ports = n,
--                wifi = { [port] = true },    bridge members that are Wi-Fi interfaces (is_wifi)
--                bridge = { [mac] = bridge }, the bridge whose table the MAC was found in
--                vlan = { [mac] = id } }      on a VLAN-aware bridge (`bridge fdb` only); else absent
--       Local (the router's own) and permanent entries are left out. The map is returned even without a
--       DSA switch (deviation from plan section 4, which says nil): a Wi-Fi member port still tells
--       wired from wireless; meta.dsa says whether per-port counters can be trusted per device.
--   pure (tests): parse_bridge_fdb(text, br) parse_showmacs(text) parse_brforward(bytes) bridges(devstatus, segments)
--     is_wifi(port, devstatus_of_port) -> bool
local sys = require "lookout.sys"

local M = { DOMAIN = "ports", SRC = "fdb" }

-- The low bit of the first octet marks a group address (including link-local groups).
local function individual(mac) return tonumber(mac:sub(1, 2), 16) % 2 == 0 end

-- `bridge fdb show br <br>`: "<mac> dev <port> [vlan N] master <br> [permanent|static|extern_learn|offload]"
-- Second result: mac -> VLAN id, on a VLAN-aware bridge (the entry it was learned in).
function M.parse_bridge_fdb(text, br)
  local out, vlans = {}, {}
  for line in (text or ""):gmatch("[^\n]+") do
    local mac, port = line:match("^(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)%s+dev%s+(%S+)")
    if mac and port ~= br and line:find(" master ", 1, true) and not line:find("permanent", 1, true) then
      mac = mac:lower()
      if individual(mac) then
        out[mac] = port
        vlans[mac] = tonumber(line:match(" vlan (%d+)"))
      end
    end
  end
  return out, vlans
end

-- busybox `brctl showmacs <br>`: "port no\tmac addr\t\tis local?\tageing timer" then "  1\t<mac>\tno\t\t  1.23"
function M.parse_showmacs(text)
  local out = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local no, mac, loc = line:match("^%s*(%d+)%s+(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)%s+(%a+)")
    if no and loc == "no" and individual(mac) then out[mac:lower()] = tonumber(no) end
  end
  return out
end

-- /sys/class/net/<br>/brforward: the kernel's own copy of the table, for firmware with neither
-- tool. 16 bytes an entry: mac[6], port_no, is_local, ageing[4], port_hi, pad[3].
function M.parse_brforward(data)
  local out = {}
  data = data or ""
  for i = 1, #data - 15, 16 do
    local a, b, c, d, e, f, no, loc = data:byte(i, i + 7)
    local hi = data:byte(i + 12) or 0
    if loc == 0 and a % 2 == 0 then
      out[string.format("%02x:%02x:%02x:%02x:%02x:%02x", a, b, c, d, e, f)] = no + hi * 256
    end
  end
  return out
end

-- bridge names and their members: from net_p segments when given, else every bridge in `network.device status`
function M.bridges(dev, segments)
  local l, members = {}, {}
  for _, s in ipairs(segments or {}) do
    -- a segment on a VLAN of a bridge ("br-lan.99") is looked up in that bridge's table
    local b = s.bridge and s.ifname or s.bridge_dev
    if b and not members[b] and not l[b] then l[#l + 1] = b; l[b] = true; members[b] = s.members end
  end
  for k in pairs(l) do if type(k) == "string" then l[k] = nil end end
  if #l == 0 and type(dev) == "table" then
    local names = {}
    for n, d in pairs(dev) do if type(d) == "table" and d.type == "bridge" then names[#names + 1] = n end end
    table.sort(names)
    for _, n in ipairs(names) do l[#l + 1] = n end
  end
  for _, b in ipairs(l) do
    if not members[b] and type(dev) == "table" and type(dev[b]) == "table" and type(dev[b]["bridge-members"]) == "table" then
      members[b] = dev[b]["bridge-members"]
    end
  end
  return l, members
end

local function segments_of(ctx)
  local net = ctx and ctx.probes and ctx.probes.net
  if net and net.topology then
    local ok, t = pcall(net.topology, net)
    if ok and type(t) == "table" then return t.segments end
  end
  local lan = ctx and ctx.cfg and ctx.cfg.lan
  if lan then return { { ifname = lan, bridge = true } } end
  return nil
end

local function read_backend(src, br, members)
  if type(br) ~= "string" or not br:match("^[%w%._%-]+$") then return {} end
  if src == "bridge" then return M.parse_bridge_fdb(sys.sh("bridge fdb show br " .. br), br) end
  local by
  if src == "brctl" then by = M.parse_showmacs(sys.sh("brctl showmacs " .. br))
  else by = M.parse_brforward(sys.readf("/sys/class/net/" .. br .. "/brforward")) end
  if not next(by) then return by end
  local name = {}
  for _, m in ipairs(members or {}) do
    local n = tonumber((sys.readf("/sys/class/net/" .. m .. "/brport/port_no") or ""):match("0x(%x+)") or "", 16)
    if n then name[n] = m end
  end
  local out = {}
  for mac, no in pairs(by) do out[mac] = name[no] or ("port" .. no) end
  return out
end

-- Try the last working source first. On an empty read try each other source once.
-- Live non-VLAN bridges prefer zero-fork sysfs `brforward` over spawning `bridge`/`brctl`.
local backends_fork = { "bridge", "brctl", "sysfs" }
local backends_fast = { "sysfs", "bridge", "brctl" }
local function vlan_aware(br)
  if sys.replay then return true end
  local v = sys.readf("/sys/class/net/" .. br .. "/bridge/vlan_filtering")
  return v and v:match("^%s*1") ~= nil
end
local function read(br, members, preferred)
  if preferred then
    local fdb, vlans = read_backend(preferred, br, members)
    if next(fdb) then return fdb, preferred, vlans end
  end
  local order = vlan_aware(br) and backends_fork or backends_fast
  for _, src in ipairs(order) do
    if src ~= preferred then
      local fdb, vlans = read_backend(src, br, members)
      if next(fdb) then return fdb, src, vlans end
    end
  end
  return {}, nil
end

-- a bridge member that is a Wi-Fi interface (netifd devtype, or the usual mac80211 / vendor names)
function M.is_wifi(port, devstatus)
  if type(devstatus) == "table" and devstatus.devtype == "wlan" then return true end
  return (port:match("^phy%d+%-") or port:match("^wlan%d") or port:match("^ra%d") or port:match("^rai%d")) ~= nil
end

function M.detect(ctx)
  local dev = sys.ubus("network.device", "status")
  local brs, members = M.bridges(dev, segments_of(ctx))
  for _, b in ipairs(brs) do
    local _, src = read(b, members[b])
    if src then return 60, "bridge forwarding table of " .. b .. " (" .. src .. ")" end
  end
  return 0, #brs > 0 and "bridge forwarding table empty or unreadable" or "no bridge"
end

function M.new(ctx)
  local o, preferred = {}, {}
  function o:ports()
    local dev = sys.ubus("network.device", "status")
    local brs, members = M.bridges(dev, segments_of(ctx))
    if #brs == 0 then return nil, "no bridge" end
    local out, meta = {}, { bridges = brs, dsa = false, wired_ports = 0, wifi = {}, bridge = {} }
    for _, b in ipairs(brs) do
      local m, src, vlans = read(b, members[b], preferred[b])
      preferred[b] = src
      meta.src = meta.src or src
      -- A MAC seen on several bridges (the main router, on every network) keeps the port of the
      -- first: the bridges come in the net probe's order, the one with this box's address first
      for mac, port in pairs(m) do
        if out[mac] == nil then
          out[mac] = port; meta.bridge[mac] = b
          if vlans and vlans[mac] then meta.vlan = meta.vlan or {}; meta.vlan[mac] = vlans[mac] end
        end
      end
      for _, p in ipairs(members[b] or {}) do
        local d = type(dev) == "table" and dev[p] or {}
        if d.devtype == "dsa" then meta.dsa = true end
        if M.is_wifi(p, d) then meta.wifi[p] = true else meta.wired_ports = meta.wired_ports + 1 end
      end
    end
    if not meta.src then return nil, "bridge forwarding table unreadable" end
    return out, meta
  end
  return o
end

return M
