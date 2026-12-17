-- config: the effective configuration, assembled in the order of plan section 6.1:
--   1. environment (LOOKOUT_BASE, LOOKOUT_RUN, LOOKOUT_DATA, LOOKOUT_WAN, LOOKOUT_PROFILE,
--      LOOKOUT_ONESHOT, LOOKOUT_SYNCTEST, LOOKOUT_HOME_CC, LOOKOUT_TICKS)
--   2. lookout's settings (settings.lua: UCI /etc/config/lookout on a package install, else
--      <base>/lookout.conf; one or the other, never both)
--   3. profile defaults (profiles/<id>.lua)
--   4. auto-detection for what is still unset (WAN, LAN, Wi-Fi interfaces; plan 6.3)
--   5. built-in defaults
-- Every value records where it came from in cfg.src[key]; run_dir/config.json holds both
-- (written by lookoutd, not in replay).
--
-- Public functions:
--   load{ base = dir, quick = bool } -> cfg     quick: reuse run_dir/config.json if present (api.lua)
--   parse_uci_show(text) -> sections             `uci -q show <config>` output (other configs: firewall, dhcp)
--   profile(id) -> profile table                 "airtel-aot5222zy" -> profiles/airtel_aot5222zy.lua
--   detect_profile() -> id
--   detect_wan(ifs) -> l3 device, logical    detect_lan(ifs, wan_logical) -> device, ip, mask
--   detect_topology(ifs) -> probes/net_ubus build() result (mode, wan, wans, uplink, segments)
--   detect_wifi() -> AP interface names
--   Generic routers also get cfg.topology ("router" | "ap"), cfg.wans (more than one WAN, best
--   first) and cfg.uplink (AP mode: the LAN interface holding the default route); in AP mode
--   cfg.wan stays unset.
--   A profile that names its interfaces (vendor firmware, no netifd) never reaches that
--   detection: there the kernel's route table decides (parse_proc_route). The default route
--   leaving through the LAN bridge means access point; cfg.wan is then dropped, cfg.uplink is the
--   bridge and cfg.gateway the main router. `option topology 'router' | 'ap'` in lookout's main
--   section overrides either detection.
--   topology_evidence(cfg, topo) -> "ap" | "router" | nil, gateway    what can be seen right now
--   topology_remembered(cfg) -> mode | nil;  topology_remember(cfg, mode)   <data_dir>/topology
--   cfg.topology_seen: the evidence at load (nil: the mode is remembered or assumed)
--   parse_proc_route(text) -> { ifname, gateway } of the best IPv4 default route in /proc/net/route
--   lan_pattern(ip, mask) -> Lua pattern matching addresses in the LAN (e.g. "^10%.0%.0%.")
--   public(cfg) -> the JSON-safe view written to config.json
--   FEATURES, set_feature(base, key, value) -> true, "uci" | "file" | nil, reason   (api.lua op=features)
--   read_features(base) -> { per_device_domains = bool | nil, performance = bool | nil, update_check = bool | nil }
local sys = require "lookout.sys"
local M = {}

-- The profile registry (plan 7 and 16.11), tried in order by detect_profile(); generic is the
-- fallback. A profile with an empty match list is listed (docs/hardware.md) but never detected.
M.PROFILES = { "airtel-aot5222zy", "jiorouter-ax6000-jidu6101", "openwrt-test-images" }

M.HOSTS_DIR = "/tmp/hosts"
M.DEFAULTS = {
  run_dir = "/tmp/lookout",
  tick_active = 2, tick_idle = 10, send_every = 3600,
  fw_chain = "LOOKOUT_BLOCK",
  per_device_domains = false,   -- per-device site lists: off in the public version (plan 18.1 #6)
  storage_mode = "auto",        -- auto | flash | usb | ram (store.lua, plan 9.2)
  write_budget_mb = 25,         -- per day; over it, periodic saves stretch to twice their interval (plan 9.3)
  ram_snapshot_hours = 6,       -- ram mode: compressed snapshot of the data dir to flash
  board = { model = "OpenWrt router", soc = "", fw = "OpenWrt" },
  quirks = { hostname_ignore = {}, klog_keep = { "anic", "Oops" }, klog_drop = {} },
}

------------------------------------------------------------------ parsers
local function unquote(v)
  v = v:match("^%s*(.-)%s*$")
  local q = v:sub(1, 1)
  if (q == "'" or q == '"') and v:sub(-1) == q then return v:sub(2, -2) end
  return v
end

-- `uci -q show <config>`:  firewall.lan=zone / firewall.lan.name='lan' /
-- dhcp.@dnsmasq[0]=dnsmasq / wireless.x.ifname='phy0-ap0' 'phy1-ap0' (lists)
function M.parse_uci_show(text)
  local out, byname = {}, {}
  for line in (text or ""):gmatch("[^\n]+") do
    local sec, val = line:match("^[^.=]+%.([^.=]+)=(.*)$")
    if sec then
      local s = { type = val, name = not sec:match("^@") and sec or nil, o = {} }
      out[#out + 1] = s; byname[sec] = s
    else
      local sec2, k, v = line:match("^[^.=]+%.([^.=]+)%.([^.=]+)=(.*)$")
      local s = sec2 and byname[sec2]
      if s then
        local items = {}
        for q in v:gmatch("'([^']*)'") do items[#items + 1] = q end
        if #items > 1 then s.o[k] = items else s.o[k] = items[1] or unquote(v) end
      end
    end
  end
  return out
end

------------------------------------------------------------------ profiles
-- a profile with `extends = "<id>"` takes every field it does not set from that profile
-- (tables such as quirks are merged key by key); registry-only profiles extend "generic"
local merged = {}
function M.profile(id)
  if merged[id] then return merged[id] end
  local mod = "lookout.profiles." .. tostring(id):gsub("[^%w]", "_")
  local ok, p = pcall(require, mod)
  if not ok or type(p) ~= "table" then return nil end
  if p.extends and p.extends ~= id then
    local b = M.profile(p.extends)
    if b then
      local m = {}
      for k, v in pairs(b) do m[k] = v end
      for k, v in pairs(p) do
        if type(v) == "table" and type(b[k]) == "table" and (k == "defaults" or k == "probes" or k == "quirks" or k == "board") then
          local t = {}
          for kk, vv in pairs(b[k]) do t[kk] = vv end
          for kk, vv in pairs(v) do t[kk] = vv end
          m[k] = t
        else m[k] = v end
      end
      p = m
    end
  end
  merged[id] = p
  return p
end

-- declarative match rules (plan 16.11): any rule set may match; in a set every key must.
-- board_name is compared exactly, the other keys (model, target, ...) as Lua patterns.
-- Returns the first key of the rule set that matched, or nil.
function M.match_rules(rules, ident)
  if type(rules) ~= "table" then return nil end
  for _, rule in ipairs(rules) do
    local all, first = true, nil
    for k, want in pairs(rule) do
      local have = ident[k]
      if have == nil then all = false; break end
      if k == "board_name" then if have ~= want then all = false; break end
      elseif not tostring(have):find(want) then all = false; break end
      first = first and (first < k and first or k) or k
    end
    if all and first then return first end
  end
  return nil
end

-- the identity config can afford on every load: files OpenWrt writes at boot, no ubus call
function M.sysinfo()
  local function trim(s) s = s and s:match("^%s*(.-)%s*$"); return s ~= "" and s or nil end
  local rel = sys.readf("/etc/openwrt_release") or ""
  return { board_name = trim(sys.readf("/tmp/sysinfo/board_name")), model = trim(sys.readf("/tmp/sysinfo/model")),
           target = rel:match("DISTRIB_TARGET='([^']*)'"), release = rel:match("DISTRIB_RELEASE='([^']*)'") }
end

function M.detect_profile()
  local ident
  for _, id in ipairs(M.PROFILES) do
    local p = M.profile(id)
    if p and type(p.match) == "function" then local ok, yes = pcall(p.match, sys); if ok and yes then return id end
    elseif p and type(p.match) == "table" and #p.match > 0 then
      ident = ident or M.sysinfo()
      if M.match_rules(p.match, ident) then return id end
    end
  end
  return "generic"
end

------------------------------------------------------------------ auto-detection (plan 6.3)
local function ubus_ifaces()
  local d = sys.ubus("network.interface", "dump")
  return d and d.interface or nil
end

-- the WAN: the netifd interface holding the best default route (lowest metric, IPv4 before
-- IPv6-only), else `ip route show default`. Returns l3 device, logical name.
function M.detect_wan(ifs)
  local c = require("lookout.probes.net_ubus").rank(ifs)[1]
  if c then return c.i.l3_device or c.i.device, c.i.interface end
  local dev = sys.sh("ip route show default"):match("dev (%S+)")
  return dev
end

-- the main LAN: the logical interface "lan" when it has a private address, else the first other
-- non-WAN interface with one, else br-lan from `ip`. Returns device, address, mask.
function M.detect_lan(ifs, wan_logical)
  local best
  for _, i in ipairs(ifs or {}) do
    local a = i["ipv4-address"] and i["ipv4-address"][1]
    if i.interface ~= wan_logical and a and a.address and M.private(a.address) then
      if i.interface == "lan" then best = i; break end
      best = best or i
    end
  end
  if best then
    local a = best["ipv4-address"][1]
    return best.l3_device or best.device, a.address, a.mask
  end
  local o = sys.sh("ip -4 addr show dev br-lan")
  local ip, mask = o:match("inet (%d+%.%d+%.%d+%.%d+)/(%d+)")
  if ip then return "br-lan", ip, tonumber(mask) end
  return nil
end

-- router or access point, every WAN, the segments (probes/net_ubus.lua build(); plan 16.4, 16.12).
-- Uses the firewall zones and DHCP pools from UCI to tell an AP's LAN uplink from a WAN.
function M.detect_topology(ifs)
  if not ifs then return nil end
  local NU, U = require "lookout.probes.net_ubus", require "lookout.probes.putil"
  -- with the device status, like the running probe (net_ubus topology()): the two must agree,
  -- or lookoutd's topology_watch would restart into a mode this function then refuses
  return NU.build({ interface = ifs }, sys.ubus("network.device", "status"), U.uci(sys.uci_show("firewall")), U.uci(sys.uci_show("dhcp")), nil, sys.time())
end

function M.detect_wifi()
  local l = {}
  local w = sys.ubus("network.wireless", "status")
  if w then
    local radios = {}
    for r in pairs(w) do radios[#radios + 1] = r end
    table.sort(radios)
    for _, r in ipairs(radios) do
      for _, i in ipairs(w[r].interfaces or {}) do
        local mode = type(i.config) == "table" and i.config.mode or "ap"
        if i.ifname and mode == "ap" then l[#l + 1] = i.ifname end   -- not sta / mesh / monitor
      end
    end
  end
  if #l == 0 then
    local cur
    for line in sys.sh("iw dev"):gmatch("[^\n]+") do
      local n = line:match("^%s*Interface (%S+)")
      if n then cur = n
      elseif cur and line:match("^%s*type AP") then l[#l + 1] = cur; cur = nil end
    end
    table.sort(l)
  end
  return l
end

function M.private(ip)
  local a, b = ip:match("^(%d+)%.(%d+)%.")
  a, b = tonumber(a), tonumber(b)
  return a == 10 or (a == 172 and b and b >= 16 and b < 32) or (a == 192 and b == 168) or false
end

-- an IPv4 address as a number (nil when it is not one)
local function ip4n(ip)
  local o = { tostring(ip or ""):match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$") }
  if #o ~= 4 then return nil end
  local n = 0
  for _, x in ipairs(o) do x = tonumber(x); if x > 255 then return nil end; n = n * 256 + x end
  return n
end
-- a prefix length from "24" or "255.255.255.0" (nil when it is neither)
local function prefixlen(mask)
  local m = tonumber(mask)
  if m then return (m >= 0 and m <= 32 and m == math.floor(m)) and m or nil end
  local n = ip4n(mask); if not n then return nil end
  local p = 0
  for b = 31, 0, -1 do if n >= 2 ^ b then n = n - 2 ^ b; p = p + 1 else break end end
  return n == 0 and p or nil
end
-- is ip inside the LAN's IPv4 subnet? From lan_ip/lan_mask (/24 when the mask is unknown); without
-- a LAN address, lan4 (an anchored pattern from lan_pattern, or a literal prefix like "10.0.0.")
function M.in_lan(cfg, ip)
  local a = ip4n(ip)
  if not a then return false end
  local l = ip4n(cfg.lan_ip)
  if l then
    local size = 2 ^ (32 - (prefixlen(cfg.lan_mask) or 24))
    return math.floor(a / size) == math.floor(l / size)
  end
  local p = type(cfg.lan4) == "string" and cfg.lan4 or nil
  if not p or p == "" then return false end
  if p:sub(1, 1) == "^" then return ip:match(p) ~= nil end
  return ip:sub(1, #p) == p
end

-- pattern for addresses inside the LAN's IPv4 subnet (octet-aligned; /24 when unsure)
function M.lan_pattern(ip, mask)
  local o = {}
  for n in (ip or ""):gmatch("%d+") do o[#o + 1] = n end
  if #o ~= 4 then return nil end
  local keep = (mask and mask <= 8) and 1 or (mask and mask <= 16) and 2 or 3
  local p = {}
  for i = 1, keep do p[i] = o[i] end
  return "^" .. table.concat(p, "%.") .. "%."
end

-- /proc/net/route: "Iface Destination Gateway Flags RefCnt Use Metric Mask ..." with addresses as
-- little-endian hex. The IPv4 default route with the lowest metric: { ifname, gateway }; gateway
-- is nil on a point-to-point link (PPP). nil when there is no default route (the line is down).
function M.parse_proc_route(text)
  local best
  for line in (text or ""):gmatch("[^\n]+") do
    local ifn, dst, gw, flags, _, _, metric, mask = line:match("^(%S+)%s+(%x+)%s+(%x+)%s+(%x+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%x+)")
    flags = tonumber(flags or "", 16)
    if ifn and #dst == 8 and tonumber(dst, 16) == 0 and tonumber(mask, 16) == 0 and flags and flags % 2 == 1 then
      metric = tonumber(metric) or 0
      if not best or metric < best.metric then
        local g
        if #gw == 8 and tonumber(gw, 16) ~= 0 then
          g = string.format("%d.%d.%d.%d", tonumber(gw:sub(7, 8), 16), tonumber(gw:sub(5, 6), 16), tonumber(gw:sub(3, 4), 16), tonumber(gw:sub(1, 2), 16))
        end
        best = { ifname = ifn, gateway = g, metric = metric }
      end
    end
  end
  return best
end

-- What can be seen right now about this box's place in the network:
--   "ap"      the default route leaves through the LAN side (another router is the gateway)
--   "router"  an internet link of its own is up
--   nil       nothing to go by: no default route (line down, cable out, main router off)
-- topo is a net_ubus topology (stock OpenWrt); without one the kernel's route table is read
-- (vendor firmware: cfg.lan names the LAN bridge). Second result: the gateway, in "ap".
-- bridge mode (a modem that passes the internet through): the internet side's device is a port of
-- the LAN bridge. cfg.wan_bridge: Lua patterns for the internet side's device names (a profile
-- knows them: the fibre VLANs of a vendor modem). The first port that matches, or nil.
function M.bridged_wan(cfg)
  if type(cfg.wan_bridge) ~= "table" or not cfg.lan or not cfg.lan:match("^[%w%._%-]+$") then return nil end
  for _, port in ipairs(sys.ls("/sys/class/net/" .. cfg.lan .. "/brif")) do
    for _, pat in ipairs(cfg.wan_bridge) do if port:match(pat) then return port end end
  end
  return nil
end

-- what the box looks like now: "router", "ap" (with the main router's address), or nil when it
-- cannot tell. Vendor firmware (no netifd topology): the default route's interface; with none at
-- all, a modem in bridge mode is still an "ap". Third value, with "ap": the internet-side bridge
-- port when the modem is in bridge mode (the one definition of it, read by load and lookoutd's
-- topology_watch alike).
function M.topology_evidence(cfg, topo)
  if type(topo) == "table" then
    if topo.mode == "ap" and topo.why == "via_lan" then return "ap", topo.uplink and topo.uplink.gateway or nil end
    if topo.mode ~= "ap" and type(topo.wan) == "table" and topo.wan.up then return "router" end
    return nil
  end
  if not cfg.lan then return nil end
  local r = M.parse_proc_route(sys.readf("/proc/net/route"))
  if not r then
    local b = M.bridged_wan(cfg)
    if b then return "ap", nil, b end
    return nil
  end
  if r.ifname == cfg.lan then return "ap", r.gateway, M.bridged_wan(cfg) end
  return "router"
end

-- the mode seen at an earlier start (<data_dir>/topology; lookoutd writes it). The path is
-- fixed when the settings load (cfg.topology_file): the storage mode may move cfg.data_dir into
-- RAM afterwards, and the answer has to be read after a reboot from where it was written.
local function topology_file(cfg) return cfg.topology_file or ((cfg.data_dir or ((cfg.base or ".") .. "/data")) .. "/topology") end
function M.topology_remembered(cfg)
  local m = (sys.readf(topology_file(cfg)) or ""):match("^%s*(%a+)")
  return (m == "ap" or m == "router") and m or nil
end
function M.topology_remember(cfg, mode)
  if (mode == "ap" or mode == "router") and M.topology_remembered(cfg) ~= mode then sys.writef(topology_file(cfg), mode .. "\n") end
end

-- an interface's own IPv4 address and prefix length, where there is no netifd to ask
local addr_of
function M.addr_of(ifname) return addr_of(ifname) end
addr_of = function(ifname)
  local o = sys.sh("ifconfig " .. ifname)
  local ip, mask = o:match("inet addr:(%S+)"), o:match("Mask:(%S+)")
  if not ip then ip, mask = sys.sh("ip -4 addr show dev " .. ifname):match("inet (%d+%.%d+%.%d+%.%d+)/(%d+)") end
  return ip, prefixlen(mask)
end

------------------------------------------------------------------ load
local function truthy(v) return v == "1" or v == "true" or v == "yes" or v == "on" end

-- UCI `source` / `engine` values -> probe pins (nil: auto)
local SOURCE = {
  dns = { dnsmasq = "dns_dnsmasq", adguard = "dns_adguard", none = "dns_none" },
  adblock = { hosts = "adblock_hosts", adguard = "adblock_adguard" },
  flows = { procfs = "flows_procfs", nlbwmon = "flows_nlbwmon" },
}
M.SOURCE = SOURCE

local function sections_to_flat(secs)
  local f = {}
  for _, s in ipairs(secs or {}) do
    local o = s.o
    if s.type == "lookout" then
      for _, k in ipairs({ "profile", "data_dir", "run_dir", "tick_active", "tick_idle", "home_cc", "router_id", "low_memory", "config_version" }) do if o[k] and o[k] ~= "" then f[k] = o[k] end end
      -- router or access point, when the detection gets it wrong (anything else: detect)
      if o.topology == "router" or o.topology == "ap" then f.topology = o.topology end
      -- 'feeder': an access point that only shares its devices with its main router (feeder.lua:
      -- no dashboard, no history); it is an access point whatever the detection says
      if o.role == "feeder" then f.role = "feeder"; f.topology = "ap" end
      -- access point: the main router's address, when there is no default route to read it from
      if type(o.gateway) == "string" and o.gateway:match("^%d+%.%d+%.%d+%.%d+$") then f.gateway = o.gateway end
      -- access point: '0' stops it asking the LAN for its devices' addresses (analytics/sweep)
      if o.find_addresses == "0" or o.find_addresses == "1" then f.find_addresses = o.find_addresses end
      -- '0': the access points that share their devices are asked only while the dashboard is open
      -- (apfeed.lua; not set: also once a minute while nobody looks). No switch in Settings.
      if o.ap_poll_idle == "0" or o.ap_poll_idle == "1" then f.ap_poll_idle = o.ap_poll_idle end
      -- '0': this node neither answers the other lookouts on the network nor looks for them (peers.lua).
      -- Only a plain yes turns it on; any other value set here ('off', 'no', '', a typo) means off,
      -- so a mistyped "off" never leaves it answering. Not set at all: on.
      if o.discovery ~= nil then local v = tostring(o.discovery):lower(); f.discovery = (truthy(v) or v == "enabled") and "1" or "0" end
      -- older spelling; `config features` (what set_feature writes) wins wherever it is
      if o.per_device_domains and o.per_device_domains ~= "" and f.per_device_domains == nil then f.per_device_domains = truthy(o.per_device_domains) end
    elseif s.type == "setup" then
      -- phase 7: nil (no section) is an install from before setup existed, which counts as complete
      f.setup_state = require("lookout.settings").setup_state({ secs = { s } })
    elseif s.type == "server" then
      if o.key_file and o.key_file ~= "" then f.key_file = o.key_file end
      if o.user and o.user ~= "" then f.server_user = o.user end
      -- the dashboard's port, which this node tells the other lookouts (peers.lua)
      local port = tonumber(o.port or "")
      if port and port >= 1 and port <= 65535 and port == math.floor(port) then f.server_port = port end
    elseif s.type == "features" then
      if o.per_device_domains and o.per_device_domains ~= "" then f.per_device_domains = truthy(o.per_device_domains) end
      if o.performance and o.performance ~= "" then f.performance = truthy(o.performance) end
      -- '0': the router never asks the download site whether a newer lookout is out (update.lua)
      if o.update_check and o.update_check ~= "" then f.update_check = truthy(o.update_check) end
    elseif s.type == "dns" then
      -- source auto | dnsmasq | adguard | none -> the dns probe pin (caps.select)
      if o.source and SOURCE.dns[o.source] then f.probe_dns = SOURCE.dns[o.source] end
      for _, k in ipairs({ "adguard_url", "adguard_user", "adguard_pass_file" }) do if o[k] and o[k] ~= "" then f[k] = o[k] end end
    elseif s.type == "adblock" then
      if o.engine and SOURCE.adblock[o.engine] then f.probe_adblock = SOURCE.adblock[o.engine] end
      -- lookout installed this AdGuard Home (adguard_setup.lua): it may change its settings
      if o.adguard_managed and o.adguard_managed ~= "" then f.adguard_managed = truthy(o.adguard_managed) end
    elseif s.type == "flows" then
      if o.source and SOURCE.flows[o.source] then f.probe_flows = SOURCE.flows[o.source] end
    elseif s.type == "storage" then
      if o.mode and o.mode ~= "" then f.storage_mode = o.mode end
      for _, k in ipairs({ "write_budget_mb", "ram_snapshot_hours", "snapshot_dir" }) do if o[k] and o[k] ~= "" then f[k] = tonumber(o[k]) or o[k] end end
    elseif s.type == "history" then
      if o.days and o.days ~= "" then f.history_days = tonumber(o.days) end
      if o.insights_days and o.insights_days ~= "" then f.insights_days = tonumber(o.insights_days) end
    elseif s.type == "network" then
      if o.isp_name and o.isp_name ~= "" then f.isp_name = o.isp_name end
      if o.home_cc and o.home_cc ~= "" then f.home_cc = o.home_cc end
      if o.wan_port and o.wan_port ~= "" then f.wan_port = o.wan_port end
      if o.device_ports and o.device_ports ~= "" then f.device_ports = o.device_ports end
    elseif s.type == "interface" and o.name and o.name ~= "" then
      local dev = o.name
      if o.kind ~= "device" then f["logical_" .. (o.role or "")] = o.name end
      if o.role == "wan" and (o.primary == "1" or not f.wan) then f.wan = dev; f.wan_kind = o.kind end
      if o.role == "lan" and not f.lan then f.lan = dev; f.lan_kind = o.kind end
      -- access point: the port that leads to the main router, when the owner names it (a kernel
      -- device; otherwise it is found from the main router's MAC in the bridge's table)
      if o.role == "uplink" and not f.uplink_port then f.uplink_port = dev; f.uplink_kind = o.kind end
    elseif s.type == "wifi" then
      local l = o.ifname
      if type(l) == "string" then l = { l } end
      if type(l) == "table" then local c = {}; for _, x in ipairs(l) do if x ~= "" then c[#c + 1] = x end end; if #c > 0 then f.wifi = c end end
    end
  end
  return f
end

-- logical netifd name -> kernel device (only when kind is not 'device')
local function resolve(name, kind)
  if not name or kind == "device" then return name end
  local s = sys.ubus("network.interface." .. name, "status")
  return s and (s.l3_device or s.device) or name
end

local function script_dir()
  local src = debug.getinfo(1, "S").source:match("^@(.*)/lib/lookout/config%.lua$")
  return src
end

function M.load(o)
  o = o or {}
  local cfg, src = {}, {}
  cfg.src = src
  local function set(k, v, from) if v ~= nil and cfg[k] == nil then cfg[k] = v; src[k] = from end end
  local env = sys.getenv

  -- 1. environment
  set("base", env("LOOKOUT_BASE"), "env")
  set("run_dir", env("LOOKOUT_RUN"), "env")
  set("data_dir", env("LOOKOUT_DATA"), "env")
  set("wan", env("LOOKOUT_WAN"), "env")
  set("profile", env("LOOKOUT_PROFILE"), "env")
  set("home_cc", env("LOOKOUT_HOME_CC"), "env")
  cfg.oneshot = env("LOOKOUT_ONESHOT") == "1"
  cfg.synctest = env("LOOKOUT_SYNCTEST") == "1"
  cfg.ticks = tonumber(env("LOOKOUT_TICKS") or "")
  set("base", o.base, "arg")
  set("base", script_dir(), "default")
  cfg.base = (cfg.base or "."):gsub("/+$", "")

  -- 2. lookout's settings (UCI or lookout.conf: settings.lua decides which)
  local st = require("lookout.settings").load(cfg.base)
  for k, v in pairs(sections_to_flat(st.secs)) do set(k, v, st.src) end

  if o.quick then
    local run = cfg.run_dir
    if not run then
      local p = (cfg.profile and cfg.profile ~= "auto") and M.profile(cfg.profile)
      run = p and p.defaults and p.defaults.run_dir or M.DEFAULTS.run_dir
    end
    local j = sys.loadjson(run .. "/config.json", nil)
    if j and j.run_dir then j.src = j.src or {}; j.quick = true; return j end
  end

  -- 3. profile
  if not cfg.profile or cfg.profile == "auto" then cfg.profile = M.detect_profile(); src.profile = "auto" end
  local P = M.profile(cfg.profile)
  if not P then P = M.profile("generic"); cfg.profile = "generic"; src.profile = "fallback" end
  cfg.P = P
  for k, v in pairs(P.defaults or {}) do set(k, v, "profile") end
  set("board", P.board, "profile")
  set("quirks", P.quirks, "profile")
  cfg.vendor = P.vendor or {}

  -- 4. auto-detection for what is still missing (generic routers)
  local topo
  if not cfg.wan or not cfg.lan or not cfg.lan_ip then
    local ifs = ubus_ifaces()
    topo = M.detect_topology(ifs)
    if topo then
      local w = topo.wan
      if w then set("wan", w.ifname, "auto") end
      if #topo.wans > 1 then
        local l = {}; for _, x in ipairs(topo.wans) do l[#l + 1] = x.ifname end
        set("wans", l, "auto")
      end
      if topo.uplink then set("uplink", topo.uplink.ifname, "auto"); set("gateway", topo.uplink.gateway, "auto") end
      local seg = topo.segments[1]
      if seg and seg.ip4 and M.private(seg.ip4) then
        set("lan", seg.ifname, "auto"); set("lan_ip", seg.ip4, "auto"); set("lan_mask", seg.mask4, "auto")
      end
    end
    if not topo then
      local wan, wanl = M.detect_wan(ifs)
      set("wan", wan, "auto")
      local lan, ip, mask = M.detect_lan(ifs, wanl or cfg.logical_wan)
      set("lan", lan, "auto"); set("lan_ip", ip, "auto"); set("lan_mask", mask, "auto")
    elseif not cfg.lan then
      local lan, ip, mask = M.detect_lan(nil)
      set("lan", lan, "auto"); set("lan_ip", ip, "auto"); set("lan_mask", mask, "auto")
    end
  end
  cfg.wan = src.wan ~= "auto" and resolve(cfg.wan, cfg.wan_kind) or cfg.wan
  cfg.lan = src.lan ~= "auto" and resolve(cfg.lan, cfg.lan_kind) or cfg.lan
  -- 4b. router or access point (topology_evidence). What is seen now wins; with nothing to see
  -- (no default route: the line is down, or the main router is off) the mode seen last time is
  -- kept, so an access point that starts before its main router stays one.
  cfg.topology_file = topology_file(cfg)
  if cfg.topology == nil then
    local ev, gw, bw = M.topology_evidence(cfg, topo)
    if bw then cfg.bridge, src.bridge = bw, "auto" end
    local mode = ev or M.topology_remembered(cfg) or (topo and topo.mode) or nil
    if mode then cfg.topology, src.topology = mode, "auto" end
    cfg.topology_seen = ev
    if gw then set("gateway", gw, "auto") end
  end
  -- told to be a router while the way out is on the LAN side: that way out is the WAN
  if cfg.topology == "router" and not cfg.wan and topo and topo.uplink then set("wan", topo.uplink.ifname, "auto") end
  if cfg.topology == "ap" then
    -- bridge mode: the internet side's port is where the traffic is counted (all of it passes there)
    -- (nothing seen at load, the mode remembered or set: the bridge is looked for all the same)
    if cfg.bridge == nil and not topo and not cfg.topology_seen then cfg.bridge = M.bridged_wan(cfg); src.bridge = cfg.bridge and "auto" or nil end
    if cfg.bridge and not cfg.uplink_port then cfg.uplink_port, cfg.uplink_kind, src.uplink_port = cfg.bridge, "device", "auto" end
    cfg.wan, src.wan, cfg.wans, src.wans = nil, nil, nil, nil
    set("uplink", cfg.lan, "auto")
    -- a named uplink port must be a port: an interface name ("lan") resolves to the bridge, which
    -- carries everything, so it is dropped and the port is found from the main router's MAC
    if cfg.uplink_port and cfg.uplink_kind ~= "device" then
      local d = resolve(cfg.uplink_port, cfg.uplink_kind)
      cfg.uplink_port = (d ~= cfg.lan and d ~= cfg.uplink_port) and d or nil
    end
    if not cfg.gateway then
      local _, gw = M.topology_evidence(cfg, topo)
      -- told to be an access point where the probe reads a router (so it names no main
      -- router): the default route through the LAN still does
      if not gw then
        local r = M.parse_proc_route(sys.readf("/proc/net/route"))
        if r and r.gateway and r.ifname == cfg.lan then gw = r.gateway end
      end
      set("gateway", gw, "auto")
    end
    -- a profile's fixed LAN address is the router-mode one; an access point is usually given
    -- another address to fit the main router's network
    if cfg.lan and src.lan_ip == "profile" then
      local ip, mask = addr_of(cfg.lan)
      if ip then cfg.lan_ip, cfg.lan_mask, src.lan_ip, src.lan_mask = ip, mask or cfg.lan_mask, "auto", "auto" end
    end
  end
  if not cfg.wifi then set("wifi", M.detect_wifi(), "auto") end

  -- 5. built-in defaults
  for k, v in pairs(M.DEFAULTS) do set(k, v, "default") end
  set("data_dir", cfg.base .. "/data", "default")
  cfg.run_dir = cfg.run_dir:gsub("/+$", ""); cfg.data_dir = cfg.data_dir:gsub("/+$", "")
  -- the ad block list dnsmasq reads. Stock OpenWrt's dnsmasq reads every file in /tmp/hosts (its
  -- init script creates the directory and mounts it into its jail, odhcpd writes there too), so a
  -- list there is seen from boot on with no change to dnsmasq's config. Vendor firmware: run_dir.
  set("adblock_hosts", (#cfg.vendor == 0 and sys.exists("/etc/init.d/dnsmasq")) and M.HOSTS_DIR .. "/lookout-adblock.hosts"
                       or cfg.run_dir .. "/adblock.hosts", "default")
  cfg.tick_active, cfg.tick_idle = tonumber(cfg.tick_active) or 2, tonumber(cfg.tick_idle) or 10
  set("lan4", M.lan_pattern(cfg.lan_ip, cfg.lan_mask), "auto")
  return cfg
end

-- the dashboard access key file: server.key_file (package installs: /etc/lookout/key), else
-- <data_dir>/key (tarball installs). A package install from before phase 7 may still have it in
-- the data dir until its first apply or migration: that copy is used while key_file is missing.
function M.key_path(cfg)
  local d = (cfg.data_dir or ".") .. "/key"
  if cfg.key_file and cfg.key_file ~= "" then
    if sys.exists(cfg.key_file) or not sys.exists(d) then return cfg.key_file end
  end
  return d
end
-- setup state: "complete" when there is no setup section (an install from before phase 7)
function M.setup_complete(cfg) return cfg.setup_state == nil or cfg.setup_state == "complete" end

------------------------------------------------------------------ features (Settings switches)
-- Switches the dashboard may change (api.lua op=features), with their type. Stored as options of
-- `config features 'features'` in lookout's settings (settings.lua). lookoutd re-reads them on reload.
M.FEATURES = { per_device_domains = "boolean", performance = "boolean", update_check = "boolean" }

-- persist one feature switch; returns true, "uci" | "file", or nil, reason
function M.set_feature(base, key, value)
  if M.FEATURES[key] ~= "boolean" or type(value) ~= "boolean" then return nil, "bad feature" end
  local S = require "lookout.settings"
  local st = S.load(base)
  S.set(st, "features", "features", key, value)
  local ok, why = S.commit(st)
  if not ok then return nil, why end
  return true, st.src
end

-- the feature switches as stored; nil = not set
function M.read_features(base)
  local f = sections_to_flat(require("lookout.settings").load(base).secs)
  local out = {}
  for k in pairs(M.FEATURES) do out[k] = f[k] end
  return out
end

-- what config.json and Settings show (no functions, no profile table)
function M.public(cfg)
  local o = {}
  for k, v in pairs(cfg) do if k ~= "P" and type(v) ~= "function" then o[k] = v end end
  return o
end

return M
