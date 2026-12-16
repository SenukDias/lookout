-- setup: the first-run wizard's logic (plan section 16), shared by /api/setup/* (setup_api.lua),
-- `lookout setup` (cli.lua) and the collector (lookoutd.lua's setup mode, which runs every step
-- that needs root). One code path: everything builds a draft and hands it to plan() and the
-- apply steps.
--
-- Root work happens only in the collector, through the command spool (spool.lua) with a fixed
-- list of actions: setup_detect, setup_apply, setup_retry, setup_skip. A draft is checked field by field by
-- clean_draft() on both sides of the spool; no text from a request reaches a shell. Packages come
-- from INSTALL_ALLOW only, by name, with the package manager's own commands.
--
-- Public (pure unless noted):
--   INSTALL_ALLOW, LABEL, FEATURES
--   clean_draft(d) -> draft | nil, why
--   inventory(ctx) -> inv            collector: interfaces, storage, package offers, router extras
--   enrich(report, inv) -> report    the doctor report as /api/setup/detect serves it
--   caps(report, inv), proposal(report, inv)
--   plan(draft, report, inv, o) -> { valid, errors, actions, config_preview }
--                                     o = { state, has_key }
--   estimate(draft, inv) -> { flash_mb_day, space_mb, days_fit, ram_mb, rewrite_days, notes, candidates }
--   job_new(id, plan, consents, schedule) -> job       job_public(job) -> what GET apply?job= serves
--   run_job(job, ctx) -> job          collector: runs the pending steps (ctx: see run_job)
--   write_config(draft, ctx) -> true | nil, why        (settings.lua)
--   NULL                             a value setup_api.lua turns into JSON null
local sys = require "lookout.sys"
local S = require "lookout.settings"
local ST = require "lookout.store"
local M = {}

M.WIZARD_VERSION = 1
M.NULL = "@@null@@"
M.INSTALL_ALLOW = { "tcpdump-mini", "iw", "ca-bundle", "block-mount", "ethtool" }
local ALLOW = {}; for _, p in ipairs(M.INSTALL_ALLOW) do ALLOW[p] = true end
-- the wizard's switches: only what changes what lookout does. Everything else on the dashboard is
-- always on; a part that needs a package or a download is offered as that (installs, downloads).
-- Drafts and config files from before may still name capture, block_devices, mdns, geo_map,
-- insights or blackbox: they are ignored.
M.FEATURES = { "dns", "per_device_domains", "adblock" }
M.DOWNLOADS = { geo = { mb = 5, text = "Download map data (5 MB)", impact = "uses about 5 MB of data" } }
local FEAT = {}; for _, f in ipairs(M.FEATURES) do FEAT[f] = true end
local MB = 1048576

-- row titles in the wizard (setup.js shows `label`, then `summary`)
M.LABEL = {
  ["wan.detect"] = "Internet", ["wan.counters"] = "Internet counters", ["lan.segments"] = "Local networks",
  ["hosts.neigh"] = "Devices", ["hosts.leases"] = "Device names", ["hosts.ports"] = "Wired ports",
  ["wifi.radios"] = "Wi-Fi", ["wifi.stations"] = "Wi-Fi devices", ["flows.table"] = "Connections",
  ["flows.offload"] = "Hardware offload", ["dns.source"] = "DNS", ["dns.clients"] = "DNS clients",
  ["adblock.engine"] = "Ad blocker", ["fw.block"] = "Device blocking", ["capture.tool"] = "Packet capture",
  ["mdns.socket"] = "Device discovery", ["crash.pstore"] = "Crash records", ["sys.ram"] = "Memory",
  ["sys.cpu"] = "Processor", ["sys.clock"] = "Clock", ["sys.runtime"] = "Downloads",
  ["storage.candidates"] = "Storage", ["server.port"] = "Web server", ["geo.db"] = "Map data",
  ["sync.config"] = "Cloud sync", ["net.ipv6"] = "IPv6",
}
-- which check decides each feature (plan 16.6; caps in the state document does the same)
local GATE = { dns = "dns.source", per_device_domains = "dns.source", adblock = "adblock.engine" }
-- the package a check's fix installs (only names on INSTALL_ALLOW)
local FIXPKG = { ["capture.tool"] = "tcpdump-mini", ["wifi.stations"] = "iw", ["sys.runtime"] = "ca-bundle", ["storage.candidates"] = "block-mount", ["wan.counters"] = "ethtool" }

local function copy(t) if type(t) ~= "table" then return t end; local o = {}; for k, v in pairs(t) do o[k] = copy(v) end; return o end
local function str(v, max, pat)
  if type(v) ~= "string" or #v == 0 or #v > (max or 64) then return nil end
  if pat and not v:match(pat) then return nil end
  return v
end

------------------------------------------------------------------ draft
local IFNAME = "^[%w][%w_.@%-]*$"
local ROLES = { wan = true, lan = true, guest = true, uplink = true, ignore = true }
local MODES = { usb = true, usb_fat = true, flash = true, flash_nand = true, flash_nor = true, emmc = true, extroot = true, ram = true, vendor = true, other = true }
local DAYS = { short = 7, standard = 31, long = 90, year = 365 }
local function usb(kind) return kind == "usb" or kind == "usb_fat" end

-- a draft with every field checked; anything not listed is dropped
function M.clean_draft(d)
  if type(d) ~= "table" then return nil, "draft" end
  local o = { wizard_version = M.WIZARD_VERSION }
  local topo = d.topology or "router"
  if topo ~= "router" and topo ~= "ap" and topo ~= "unknown" then return nil, "topology" end
  o.topology = topo
  o.interfaces = {}
  for i, x in ipairs(type(d.interfaces) == "table" and d.interfaces or {}) do
    if i > 16 or type(x) ~= "table" then return nil, "interfaces" end
    local n = str(x.name, 32, IFNAME); if not n then return nil, "interfaces.name" end
    local kind = x.kind or "logical"; if kind ~= "logical" and kind ~= "device" then return nil, "interfaces.kind" end
    if not ROLES[x.role] then return nil, "interfaces.role" end
    local label = x.label
    if label ~= nil and label ~= M.NULL then
      if type(label) ~= "string" or #label > 32 or label:find("[%c'\"<>\\]") then return nil, "interfaces.label" end
      if label == "" then label = nil end
    else label = nil end
    local origin = x.origin or "detected"; if origin ~= "detected" and origin ~= "manual" then return nil, "interfaces.origin" end
    o.interfaces[#o.interfaces + 1] = { name = n, kind = kind, role = x.role, primary = x.primary == true or nil, label = label, origin = origin }
  end
  o.wifi = {}
  for i, x in ipairs(type(d.wifi) == "table" and d.wifi or {}) do
    if i > 16 or type(x) ~= "table" then return nil, "wifi" end
    local n = str(x.name, 32, IFNAME); if not n then return nil, "wifi.name" end
    o.wifi[#o.wifi + 1] = { name = n, ignore = x.ignore == true }
  end
  local st = type(d.storage) == "table" and d.storage or {}
  local dir = str(st.data_dir, 128, "^/[%w_.%-/]+$")
  if not dir or dir:find("%.%.") or dir:find("//") then return nil, "storage.data_dir" end
  if st.mode ~= nil and not MODES[st.mode] then return nil, "storage.mode" end
  if st.preset ~= nil and st.preset ~= "current" and not DAYS[st.preset] then return nil, "storage.preset" end
  o.storage = { mode = st.mode, data_dir = dir:gsub("/+$", ""), preset = st.preset or "standard" }
  local dns = type(d.dns) == "table" and d.dns or {}
  if dns.source ~= nil and dns.source ~= M.NULL and dns.source ~= "dnsmasq" and dns.source ~= "adguard" and dns.source ~= "none" then return nil, "dns.source" end
  o.dns = { source = dns.source ~= M.NULL and dns.source or nil, logging = dns.logging == true }
  o.features = {}
  for k, v in pairs(type(d.features) == "table" and d.features or {}) do
    if FEAT[k] then if type(v) ~= "boolean" then return nil, "features." .. tostring(k) end; o.features[k] = v end
  end
  o.downloads = {}
  for i, x in ipairs(type(d.downloads) == "table" and d.downloads or {}) do
    if i > 4 or type(x) ~= "string" or not M.DOWNLOADS[x] then return nil, "downloads" end
    o.downloads[#o.downloads + 1] = x
  end
  o.sync = { enabled = false }   -- cloud sync is set up in Settings (plan 17.5), never by the wizard
  o.installs = {}
  for i, p in ipairs(type(d.installs) == "table" and d.installs or {}) do
    if i > #M.INSTALL_ALLOW or type(p) ~= "string" or not ALLOW[p] then return nil, "installs" end
    o.installs[#o.installs + 1] = p
  end
  local srv = type(d.server) == "table" and d.server or {}
  local port = tonumber(srv.port or 8080)
  if not port or port ~= math.floor(port) or port < 1 or port > 65535 then return nil, "server.port" end
  o.server = { port = port, auth = "key", listen = {} }
  if srv.auth ~= nil and srv.auth ~= "key" then return nil, "server.auth" end
  for i, l in ipairs(type(srv.listen) == "table" and srv.listen or {}) do
    if i > 8 then return nil, "server.listen" end
    local n = str(l, 45, "^[%w_.:%-]+$"); if not n then return nil, "server.listen" end
    o.server.listen[#o.server.listen + 1] = n
  end
  if srv.password ~= nil and srv.password ~= M.NULL and srv.password ~= "" then
    local p = srv.password
    -- printable ASCII, no spaces (the sign-in form drops whitespace), no quote (it goes in a cookie)
    if type(p) ~= "string" or #p < 10 or #p > 128 or p:find("[^%w%p]") or p:find("[\"';,\\]") then return nil, "server.password" end
    o.server.password = p
  end
  local tier = d.tier or "full"
  if tier ~= "full" and tier ~= "standard" and tier ~= "light" then return nil, "tier" end
  o.tier = tier
  return o
end

------------------------------------------------------------------ inventory (collector, root)
local KIND = { pppoe = "PPPoE", dhcp = "Ethernet, DHCP", static = "Ethernet, static", vlan = "VLAN", mobile = "Mobile modem",
               usb = "USB tethering", wifi = "Wi-Fi uplink", tunnel = "Tunnel", dhcpv6 = "DHCPv6" }
local SLABEL = { usb = "USB stick", usb_fat = "USB stick", flash_nand = "Router flash", flash_nor = "Router flash", emmc = "Internal storage",
                 extroot = "External root", ram = "Memory only", vendor = "Vendor storage area" }
local NOTE = { wiped_on_reboot = "History is wiped on every reboot or power cut.",
               nor_wear = "Small flash with limited rewrites. Not recommended for history.",
               fat_unsafe = "Works, but can corrupt on power loss and cannot protect files by permission. Secrets stay on the router.",
               not_at_boot = "Mounted now, but will not be mounted after a reboot. Install block-mount, or enable it under System, Mount Points.",
               low_space = "Little free space." }

local function have(p) return sys.exists(p) end
local PL = require "lookout.platform"

local function online()
  for line in (sys.readf("/proc/net/route") or ""):gmatch("[^\n]+") do
    local dst, mask = line:match("^%S+%s+(%x+)%s+%x+%s+%x+%s+%d+%s+%d+%s+%d+%s+(%x+)")
    if dst == "00000000" and mask == "00000000" then return true end
  end
  for line in (sys.readf("/proc/net/ipv6_route") or ""):gmatch("[^\n]+") do
    if line:match("^0+ 00 ") and not line:match(" lo$") then return true end
  end
  return false
end

-- sizes from the package manager's dry run (platform.lua): { download_kb, installed_kb, deps, estimated },
-- { installed = true } when it is already there, nil when the manager does not know it
function M.pkg_sizes(pl, name)
  if not ALLOW[name] then return nil end
  local r = pl:dry_run(name)
  if not r then return nil end
  if r.already then return { installed = true } end
  local deps = {}
  for _, x in ipairs(r.packages) do deps[#deps + 1] = x.name end
  return { download_kb = math.ceil(r.download_bytes / 1024), installed_kb = math.ceil(r.installed_bytes / 1024), deps = deps, estimated = r.estimated or nil }
end

-- which allowed packages would add something here: { [pkg] = true }
local function wanted(report, cand)
  local w = {}
  for _, c in ipairs(report.checks or {}) do
    local p = FIXPKG[c.id]
    if p and c.status ~= "ok" and p ~= "block-mount" then w[p] = true end
  end
  for _, c in ipairs(cand or {}) do if c.note == "not_at_boot" then w["block-mount"] = true end end
  return w
end

-- ctx = { cfg, probes, report, base }
function M.inventory(ctx)
  local cfg, probes, report = ctx.cfg or {}, ctx.probes or {}, ctx.report or {}
  local inv = { ts = sys.now() }
  local P = cfg.P or {}
  local pl = PL.open({ sys = sys, cfg = cfg })
  local vendor = pl.firmware == "vendor"
  local mgr = pl.manager ~= "none" and pl.manager or nil
  local st = S.load(ctx.base or cfg.base)
  local fs = sys.statvfs(sys.exists("/overlay") and "/overlay" or "/")
  inv.router = {
    firmware = pl.firmware,
    pkg = mgr, readonly_root = vendor or not sys.exists("/etc/config") or nil,
    config_path = st.path, online = online(), luci_app = sys.exists("/usr/libexec/rpcd/lookout"),
    overlay_free_kb = (not vendor and fs and fs.free) and math.floor(fs.free / 1024) or nil,
  }
  -- interfaces (the proposal's inventory)
  local topo = {}
  if probes.net and probes.net.topology then local ok, t = pcall(probes.net.topology, probes.net); if ok and type(t) == "table" then topo = t end end
  local hosts = {}
  for line in (sys.readf("/proc/net/arp") or ""):gmatch("[^\n]+") do
    local dev = line:match("0x2%s+%x%x:%x%x:%x%x:%x%x:%x%x:%x%x%s+%S+%s+(%S+)$"); if dev then hosts[dev] = (hosts[dev] or 0) + 1 end
  end
  inv.interfaces = { wan = {}, lan = {}, wifi = {} }
  for i, w in ipairs(topo.wans or (topo.wan and { topo.wan }) or {}) do
    inv.interfaces.wan[#inv.interfaces.wan + 1] = { name = w.id or w.ifname, device = w.l3_ifname or w.ifname, phys = w.phys_ifname or w.ifname,
      proto = w.proto, kind = KIND[w.kind] or w.kind or w.proto, addr = w.ip4, up = w.up ~= false, carrier = w.up ~= false,
      primary = i == 1, private = w.ip4 and require("lookout.config").private(w.ip4) or nil }
  end
  for _, s in ipairs(topo.segments or {}) do
    inv.interfaces.lan[#inv.interfaces.lan + 1] = { name = s.id or s.ifname, device = s.ifname, subnet = s.cidr4, hosts = hosts[s.ifname] or 0,
      zone = s.zone, dhcp = s.dhcp == true, role = s.role == "guest" and "guest" or "lan" }
  end
  if #inv.interfaces.lan == 0 and cfg.lan then
    inv.interfaces.lan[1] = { name = cfg.lan, device = cfg.lan, subnet = cfg.lan_ip and (cfg.lan_ip .. "/" .. (cfg.lan_mask or "24")) or nil,
                              hosts = hosts[cfg.lan] or 0, dhcp = true, role = "lan" }
  end
  if #inv.interfaces.wan == 0 and cfg.wan and topo.mode ~= "ap" then
    inv.interfaces.wan[1] = { name = cfg.wan, device = cfg.wan, phys = cfg.wan, kind = "Internet", up = true, carrier = true, primary = true }
  end
  if probes.wifi and probes.wifi.radios then
    local ok, rs = pcall(probes.wifi.radios, probes.wifi)
    local sta = {}
    local ok2, ss = pcall(probes.wifi.stations, probes.wifi)
    for _, e in pairs(ok2 and type(ss) == "table" and ss or {}) do if e.ifname then sta[e.ifname] = (sta[e.ifname] or 0) + 1 end end
    for _, r in ipairs(ok and type(rs) == "table" and rs or {}) do
      for _, b in ipairs(r.bss or {}) do
        inv.interfaces.wifi[#inv.interfaces.wifi + 1] = { name = b.ifname, ssid = b.ssid, band = r.band, channel = r.channel, segment = b.segment, clients = sta[b.ifname] or 0 }
      end
    end
  end
  -- storage candidates (probes/storage.lua), in the wizard's shape
  local cand = {}
  if probes.storage and probes.storage.candidates then local ok, c = pcall(probes.storage.candidates, probes.storage); if ok and type(c) == "table" then cand = c end end
  inv.storage = {}
  for i, c in ipairs(cand) do
    local kind = c.kind == "flash_nand" and "flash" or c.kind
    local offered = c.rw ~= false and c.note ~= "nor_wear" and (c.free or 0) >= 2 * MB
    inv.storage[#inv.storage + 1] = { path = c.suggest or c.path, mount = c.path, kind = kind, fstype = c.fstype, device = c.device, uuid = c.uuid,
      total_bytes = c.total, free_bytes = c.free, persistent = c.persistent ~= false, boot_mounted = c.at_boot ~= false,
      writable = c.rw ~= false, offered = offered, recommended = false, label = SLABEL[c.kind] or c.kind,
      sub = (c.kind == "flash_nand" and "NAND") or (c.kind == "flash_nor" and "NOR") or nil,
      warnings = c.note and NOTE[c.note] and { NOTE[c.note] } or {} }
    local _ = i
  end
  -- always offered: the data dir in use (when the probe did not list it) and memory only
  local function have_path(x) for _, c in ipairs(inv.storage) do if c.path == x then return true end end end
  local function fsinfo(x)
    local d = x
    while d and d ~= "" and not sys.exists(d) do d = d:match("^(.*)/[^/]*$") end
    return sys.statvfs((d and d ~= "") and d or "/")
  end
  local dd = (cfg.data_dir or ""):gsub("/+$", "")
  local temporary = not vendor and (dd:match("^/tmp/") or dd:match("^/var/"))
  if dd ~= "" and not have_path(dd) and (not temporary or S.setup_state(st) == "complete") then
    -- Keep the actual drive's capacity and mount warnings for a custom path.
    local mount = ST.mount_of(dd, sys.readf("/proc/mounts"))
    local drive
    for _, c in ipairs(inv.storage) do
      if usb(c.kind) and mount and mount.point == c.mount then drive = copy(c); break end
    end
    if drive then
      drive.path = dd
      inv.storage[#inv.storage + 1] = drive
    else
      local f = fsinfo(dd) or {}
      local kind = vendor and "vendor" or temporary and "ram" or "flash"
      inv.storage[#inv.storage + 1] = { path = dd, mount = dd, kind = kind, persistent = not temporary, boot_mounted = true, writable = true,
        total_bytes = f.total, free_bytes = f.free, offered = (f.free or 0) >= 2 * MB, recommended = false, label = SLABEL[kind] or "Router storage",
        sub = M.NULL, fstype = M.NULL, device = M.NULL, uuid = M.NULL, warnings = {} }
    end
  end
  local rd = (cfg.run_dir or "/tmp/lookout"):gsub("/+$", "") .. "/data"
  local hasram = false; for _, c in ipairs(inv.storage) do if c.kind == "ram" then hasram = true end end
  if not hasram and not have_path(rd) then
    local f = fsinfo(cfg.run_dir or "/tmp") or {}
    inv.storage[#inv.storage + 1] = { path = rd, mount = rd, kind = "ram", persistent = false, boot_mounted = true, writable = true,
      total_bytes = f.total, free_bytes = f.free, offered = true, recommended = false, label = SLABEL.ram,
      sub = M.NULL, fstype = "tmpfs", device = M.NULL, uuid = M.NULL, warnings = { NOTE.wiped_on_reboot } }
  end
  for _, c in ipairs(inv.storage) do if c.offered and c.persistent then c.recommended = true; break end end
  -- package offers
  inv.installs = {}
  for p in pairs(wanted(report, cand)) do
    local o = { pkg = p, allowed = false }
    if not mgr or inv.router.readonly_root then o.why, o.why_text = "no_pkg_manager", "Can't install packages on this firmware."
    else
      local sz = M.pkg_sizes(pl, p)
      if sz and sz.installed then o = nil
      elseif not sz then o.why, o.why_text = "offline", "The package manager does not know this package; its package lists may be missing (no internet?)."
      else
        o.download_kb, o.installed_kb, o.restarts, o.estimated = sz.download_kb, sz.installed_kb, {}, sz.estimated
        local free = inv.router.overlay_free_kb
        if not inv.router.online then o.why, o.why_text = "offline", "Needs an internet connection to download it, and the router is offline right now."
        elseif free and free < o.installed_kb + 256 then o.why, o.why_text = "no_space", ("Needs %d KB on flash and only %d KB is free."):format(o.installed_kb, free)
        else o.allowed = true end
      end
    end
    if o then inv.installs[p] = o end
  end
  inv.topology = topo.mode or (report.topology ~= "unknown" and report.topology) or "router"
  return inv
end

------------------------------------------------------------------ report for the wizard
local function by_id(report) local m = {}; for _, c in ipairs(report.checks or {}) do m[c.id] = c end; return m end

function M.caps(report, inv)
  local by, out = by_id(report), {}
  local ap = (inv and inv.topology or report.topology) == "ap"
  for f, cid in pairs(GATE) do
    local c = cid and by[cid] or nil
    local ok = not c or c.status ~= "unavailable"
    local why = (c and not ok) and c.summary or nil
    local fx = c and c.fix or {}
    out[f] = { ok = ok, why = why or M.NULL, fix = (not ok and fx.cmd) or M.NULL, fix_text = (not ok and not fx.cmd and fx.text) or M.NULL }
    if not ok and c and c.install then out[f].install = c.install end
  end
  return out
end

function M.proposal(report, inv, settings, cfg)
  local i = inv.interfaces or { wan = {}, lan = {}, wifi = {} }
  local light = report.tier == "light"
  local st
  for _, c in ipairs(inv.storage or {}) do if c.recommended then st = c; break end end
  st = st or (inv.storage or {})[1] or { kind = "ram", path = "/tmp/lookout", persistent = false }
  local ifs = {}
  for _, w in ipairs(i.wan) do if w.up then ifs[#ifs + 1] = { name = w.name, kind = "logical", role = "wan", primary = w.primary == true, origin = "detected" } end end
  for _, l in ipairs(i.lan) do ifs[#ifs + 1] = { name = l.name, kind = "logical", role = l.role, origin = "detected" } end
  local wifi = {}
  for _, w in ipairs(i.wifi) do wifi[#wifi + 1] = { name = w.name, ignore = false } end
  local feats = { dns = M.caps(report, inv).dns.ok, per_device_domains = false, adblock = false }
  local dsrc = by_id(report)["dns.source"]
  local d = { wizard_version = M.WIZARD_VERSION, topology = inv.topology or "router", interfaces = ifs, wifi = wifi,
           storage = { mode = st.kind, data_dir = st.path, preset = (light or not st.persistent) and "short" or "standard" },
           dns = { source = dsrc and dsrc.src or M.NULL, logging = dsrc and dsrc.status == "ok" or false },
           features = feats, sync = { enabled = false }, installs = {}, downloads = {},
           server = { port = 8080, listen = { (i.lan[1] or {}).name or "lan" }, auth = "key" }, tier = report.tier or "full" }
  if not settings then return d end
  local function get(sec, opt) return S.get(settings, sec, opt) end
  local function on(v) return v == "1" or v == "true" or v == "yes" or v == "on" end
  d.server.port = tonumber(get("server", "port")) or d.server.port
  if S.setup_state(settings) ~= "complete" then return d end
  d.topology = get("setup", "topology") or d.topology
  d.tier = get("setup", "tier") or d.tier
  local listen = S.list(settings, "server", "listen")
  if #listen > 0 then d.server.listen = listen end
  local configured = {}
  for _, s in ipairs(S.sections(settings, "interface")) do
    local o = s.o
    if o.name and ROLES[o.role] then configured[#configured + 1] = { name = o.name, kind = o.kind or "logical",
      role = o.role, primary = o.primary == "1" or nil, origin = o.origin or "detected", label = o.label } end
  end
  if #configured > 0 then d.interfaces = configured end
  local wl = S.list(settings, "wifi", "ifname")
  if #wl > 0 then
    local enabled = {}; for _, name in ipairs(wl) do enabled[name] = true end
    for _, w in ipairs(d.wifi) do w.ignore = not enabled[w.name]; enabled[w.name] = nil end
    for _, name in ipairs(wl) do if enabled[name] then d.wifi[#d.wifi + 1] = { name = name, ignore = false } end end
  end
  local path = get("main", "data_dir") or get("lookout", "data_dir") or (cfg and cfg.data_dir)
  if path then
    d.storage.data_dir = path:gsub("/+$", "")
    for _, c in ipairs(inv.storage or {}) do if c.path == d.storage.data_dir then d.storage.mode = c.kind; break end end
  end
  local mode = get("storage", "mode")
  if MODES[mode] then d.storage.mode = mode end
  d.storage.preset = (d.storage.mode == "ram" or d.tier == "light") and "short" or "standard"
  local days = tonumber(get("history", "days"))
  if days then
    d.storage.preset, d.storage.days = "current", days
    for k, n in pairs(DAYS) do if n == days then d.storage.preset = k end end
  end
  d.storage.insights_days = tonumber(get("history", "insights_days"))
  if days == 365 and d.storage.insights_days ~= 365 then d.storage.preset = "current" end
  local ab_dir = (cfg and cfg.data_dir) or d.storage.data_dir
  d.features.adblock = ab_dir ~= nil and sys.exists(ab_dir .. "/adblock.on") or false
  d.features.per_device_domains = on(get("features", "per_device_domains") or get("main", "per_device_domains") or get("lookout", "per_device_domains"))
  local source = get("dns", "source")
  if source == "none" then d.features.dns = false
  elseif source == "adguard" or source == "dnsmasq" then d.dns.source = source; d.features.dns = true
  else d.features.dns = d.dns.logging end
  return d
end

-- the doctor report plus what the wizard needs (setup.js header): labels, total, install offers,
-- caps, router extras and the proposal. The report the collector writes stays as it is.
function M.enrich(report, inv, settings, cfg)
  local r = copy(report)
  inv = inv or {}
  r.router = r.router or {}
  for k, v in pairs(inv.router or {}) do r.router[k] = v end
  local installed = inv.installed or {}
  for _, c in ipairs(r.checks or {}) do
    c.label = M.LABEL[c.id] or c.id
    local p = FIXPKG[c.id]
    if c.id == "dns.source" and c.why == "logging_off" then
      c.fix = c.fix or {}; c.fix.consent = "dns_restart"
      c.fix.text = "Turn on query logging. This restarts DNS (a few seconds without DNS). You choose when, on the Review step."
    end
    -- the map's location table: a download the user agrees to (needs the internet link and CA
    -- certificates; an access point leaves the map to the main router)
    if c.id == "geo.db" and c.status ~= "ok" then
      local rt = by_id(report)["sys.runtime"]
      if (inv.topology or r.topology) == "ap" then c.fix = { text = "Runs on the router that connects to the internet. Install lookout there to get it." }
      elseif rt and rt.status ~= "ok" then c.fix = { text = "Needs the CA certificates (ca-bundle) to download it." }
      else c.download = { id = "geo", mb = M.DOWNLOADS.geo.mb } end
    end
    if p and installed[p] then
      c.status, c.summary, c.src, c.why, c.fix = "ok", p .. " is installed.", "installed by lookout", nil, nil
    elseif p and c.status ~= "ok" then
      c.fix = c.fix or {}
      c.fix.pkg = p
      if inv.installs and inv.installs[p] then c.install = inv.installs[p]
      elseif r.router.firmware == "vendor" or not r.router.pkg then c.fix.text = "Not possible on this firmware: it has no package manager."; c.fix.cmd = nil end
    end
  end
  r.total = #(r.checks or {})
  r.topology = inv.topology or r.topology
  r.caps = M.caps(r, inv)
  r.proposal = M.proposal(r, inv, settings, cfg)
  return r
end

------------------------------------------------------------------ estimate (plan 16.5; placeholders until measured)
function M.estimate(draft, inv)
  local f = draft.features or {}
  local geo = 0; for _, x in ipairs(draft.downloads or {}) do if x == "geo" then geo = M.DOWNLOADS.geo.mb end end
  local per_day = 2.6 + (draft.tier ~= "light" and 1.4 or 0) + (f.per_device_domains and 2.2 or 0) + (f.adblock and 1.5 or 0)
  local function space(p) return math.floor((1.3 * DAYS[p] * (f.per_device_domains and 1.8 or 1) + geo) * 10 + .5) / 10 end
  local cands = {}
  for _, c in ipairs(inv.storage or {}) do
    local free = (c.free_bytes or 0) / MB
    local presets = {}
    for _, p in ipairs({ "short", "standard", "long", "year" }) do
      local ok, why = true, nil
      if not c.persistent and p ~= "short" then ok, why = false, "Memory only keeps 7 days."
      elseif p == "year" and (not usb(c.kind) or not c.offered or c.writable == false) then ok, why = false, "Choose a writable USB drive."
      elseif p == "year" and space(p) > free * .8 then ok, why = false, ("Needs %d MB free."):format(math.ceil(space(p) / .8))
      elseif p == "standard" and free < 30 then ok, why = false, "Needs 30 MB free."
      elseif p == "long" and c.kind ~= "usb" and free < 150 then ok, why = false, "Needs a USB stick or 150 MB free."
      elseif space(p) > free * .8 then ok, why = false, ("Needs about %s MB."):format(space(p)) end
      presets[p] = { space_mb = space(p), ok = ok, why = why or M.NULL }
    end
    local flash = c.kind == "flash" or c.kind == "vendor" or c.kind == "emmc"
    cands[#cands + 1] = { path = c.path, mb_day = c.persistent and math.floor(per_day * 10 + .5) / 10 or 0,
                          rewrite_days = flash and math.floor((c.total_bytes or 0) / MB / per_day + .5) or M.NULL, presets = presets }
  end
  local st = draft.storage or {}
  local cur = cands[1]
  for _, c in ipairs(cands) do if c.path == st.data_dir then cur = c end end
  cur = cur or { mb_day = 0, presets = {}, rewrite_days = M.NULL }
  local p = cur.presets[st.preset or "standard"] or {}
  return { flash_mb_day = cur.mb_day, space_mb = p.space_mb or M.NULL, days_fit = M.NULL,
           ram_mb = 6 + (f.adblock and 6 or 0) + geo, rewrite_days = cur.rewrite_days, notes = {}, candidates = cands }
end

------------------------------------------------------------------ plan (plan 16.7)
-- o = { state = setup state, dns = { source, logging } }
function M.plan(draft, report, inv, o)
  o = o or {}
  local errs = {}
  local function e(field, step, why) errs[#errs + 1] = { field = field, step = step, why = why } end
  local f, srv, st = draft.features or {}, draft.server or {}, draft.storage or {}
  local current = o.settings and o.state == "complete" and M.proposal(report, inv, o.settings, o.cfg)
  if not srv.password and o.state ~= "complete" then e("server.password", "privacy", "The dashboard password needs 10 characters or more.") end
  if st.preset == "current" and o.state ~= "complete" then e("storage.preset", "storage", "Choose how much history to keep.") end
  local ap = (inv.topology or "router") == "ap"
  local has_wan, has_lan = false, false
  for _, i in ipairs(draft.interfaces or {}) do if i.role == "wan" then has_wan = true elseif i.role == "lan" or i.role == "guest" then has_lan = true end end
  if not ap and not has_wan then e("interfaces", "interfaces", "Choose which interface connects to the internet.") end
  if not has_lan then e("interfaces", "interfaces", "Keep at least one local network.") end
  local cand
  for _, c in ipairs(inv.storage or {}) do if c.path == st.data_dir then cand = c end end
  if not cand then e("storage", "storage", "Choose one of the storage places listed.")
  elseif not cand.offered then e("storage", "storage", "This place cannot hold history: " .. ((cand.warnings or {})[1] or "it is not writable.")) end
  -- Validate against the detected drive, including drafts submitted by the CLI.
  -- An existing year may already occupy much of the drive's free space.
  if st.preset == "current" and current and current.storage.preset == "year" then
    e("storage.preset", "storage", "Choose how much history to keep.")
  end
  if cand and st.preset == "year" then
    local unchanged = current and current.storage.preset == "year" and current.storage.data_dir == st.data_dir
    local estimate = M.estimate(draft, { storage = { cand } }).candidates[1].presets.year
    if not usb(cand.kind) or not cand.persistent or cand.writable == false or (st.mode and not usb(st.mode)) then
      e("storage.preset", "storage", "Choose a writable USB drive for 12 months of history.")
    elseif not unchanged and not estimate.ok then e("storage.preset", "storage", estimate.why) end
  end
  local inst = {}
  local seen = {}
  for _, p in ipairs(draft.installs or {}) do
    if not seen[p] then
      seen[p] = true
      local x = inv.installs and inv.installs[p]
      if not ALLOW[p] then e("installs", "router", p .. " is not on the list of packages lookout installs.")
      elseif not x then -- already installed, or nothing to add
      elseif not x.allowed then e("installs", "router", p .. " cannot be installed: " .. (x.why_text or x.why or "not possible"))
      else inst[#inst + 1] = x end
    end
  end
  local free = (inv.router or {}).overlay_free_kb
  local need = 0; for _, x in ipairs(inst) do need = need + (x.installed_kb or 0) end
  if #inst > 0 and free and need + 256 > free then e("installs", "router", ("These packages need %d KB on flash and only %d KB is free."):format(need, free)) end
  local mgr = (inv.router or {}).pkg
  local cfgp = (inv.router or {}).config_path or "the settings file"
  local acts = {
    { id = "write_config", text = "Save settings", impact = "none", consent = M.NULL },
    { id = "data_dir", text = "Create " .. (st.data_dir or "the data folder") .. " and test a write", impact = "none", consent = M.NULL },
    { id = "password", text = (srv.password or o.state ~= "complete") and "Set the dashboard password and delete the setup code" or "Keep the current dashboard password", impact = "none", consent = M.NULL },
  }
  for _, x in ipairs(inst) do
    acts[#acts + 1] = { id = "install:" .. x.pkg, kind = "install", pkg = x.pkg,
      text = ("Install %s (%d KB download, %d KB on flash)"):format(x.pkg, x.download_kb or 0, x.installed_kb or 0),
      impact = "nothing restarts" .. (mgr == "opkg" and "; the package lists are refreshed first" or ""), consent = "install:" .. x.pkg }
  end
  local dl = {}; for _, x in ipairs(draft.downloads or {}) do dl[x] = true end
  if dl.geo then acts[#acts + 1] = { id = "download_geo", text = M.DOWNLOADS.geo.text, impact = M.DOWNLOADS.geo.impact, consent = "download_geo" } end
  if f.adblock and not (current and current.features.adblock and st.data_dir == current.storage.data_dir) then
    acts[#acts + 1] = { id = "download_adblock", text = "Download the block list (1.5 MB)", impact = "uses about 1.5 MB of data", consent = "download_adblock" }
  elseif not f.adblock and current and current.features.adblock then
    acts[#acts + 1] = { id = "disable_adblock", text = "Turn off the ad blocker", impact = "none", consent = M.NULL }
  end
  local dsrc = by_id(report)["dns.source"]
  if f.dns and dsrc and dsrc.src == "dnsmasq" and dsrc.why == "logging_off" then
    acts[#acts + 1] = { id = "dns_restart", text = "Turn on DNS query logging", impact = "DNS stops for a few seconds", consent = "dns_restart", when = { "now", "04:00", "never" } }
  end
  -- last: the collector restarts itself once everything else is done
  acts[#acts + 1] = { id = "restart", text = "Restart lookout (nothing else restarts)", impact = "the dashboard pauses for about 1 s", consent = M.NULL }
  local preview = M.render_preview(draft, current and o.settings, current)
  return { valid = #errs == 0, errors = errs, actions = acts, config_preview = preview }
end

------------------------------------------------------------------ config
-- the draft applied to the settings sections (settings.lua st); the setup state is left to the caller
local function same(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do if not same(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end

function M.apply_config(st, draft, current)
  local srv = draft.server or {}
  if not current then
    S.set(st, "main", "lookout", "config_version", tostring(require("lookout.migrate").CURRENT))
    S.set(st, "setup", "setup", "wizard_version", tostring(M.WIZARD_VERSION))
    S.set(st, "server", "server", "auth", "key")
  end
  if not current or draft.storage.data_dir ~= current.storage.data_dir then S.set(st, "main", "lookout", "data_dir", draft.storage.data_dir) end
  if not current or draft.topology ~= current.topology then S.set(st, "setup", "setup", "topology", draft.topology) end
  if not current or draft.tier ~= current.tier then S.set(st, "setup", "setup", "tier", draft.tier) end
  if not current or not same(draft.interfaces, current.interfaces) then
    S.drop(st, "interface")
    for _, i in ipairs(draft.interfaces) do
      S.add(st, "interface", nil, { name = i.name, kind = i.kind, role = i.role, primary = i.primary and "1" or nil, label = i.label, origin = i.origin })
    end
  end
  if not current or not same(draft.wifi, current.wifi) then
    local wl = {}
    for _, w in ipairs(draft.wifi or {}) do if not w.ignore then wl[#wl + 1] = w.name end end
    S.set(st, "wifi", "wifi", "ifname", #wl > 0 and wl or nil)
  end
  local mode = draft.storage.preset == "year" and "usb" or draft.storage.mode
  mode = (mode == "usb_fat" and "usb") or ((mode == "flash_nand" or mode == "flash_nor" or mode == "emmc" or mode == "vendor" or mode == "extroot" or mode == "other") and "flash") or mode
  if (not current or draft.storage.mode ~= current.storage.mode or draft.storage.preset == "year") and (mode == "usb" or mode == "flash" or mode == "ram") then S.set(st, "storage", "storage", "mode", mode) end
  if draft.storage.preset ~= "current" and (not current or draft.storage.preset ~= current.storage.preset) then
    local days = DAYS[draft.storage.preset] or 31
    S.set(st, "history", "history", "days", tostring(days))
    S.set(st, "history", "history", "insights_days", tostring(days == 31 and 35 or days))
  end
  local f = draft.features
  if f.per_device_domains ~= nil and (not current or f.per_device_domains ~= current.features.per_device_domains) then S.set(st, "features", "features", "per_device_domains", f.per_device_domains and "1" or "0") end
  if f.adblock ~= nil and (not current or f.adblock ~= current.features.adblock) then S.set(st, "adblock", "adblock", "enabled", f.adblock and "1" or "0") end
  if not current or f.dns ~= current.features.dns or draft.dns.source ~= current.dns.source then
    if f.dns == false and (current or draft.dns.source) then S.set(st, "dns", "dns", "source", "none")
    elseif draft.dns.source then S.set(st, "dns", "dns", "source", draft.dns.source)
    elseif current and f.dns then S.set(st, "dns", "dns", "source", "auto") end
  end
  if not current or srv.port ~= current.server.port then S.set(st, "server", "server", "port", tostring(srv.port or 8080)) end
  if #(srv.listen or {}) > 0 and (not current or not same(srv.listen, current.server.listen)) then S.set(st, "server", "server", "listen", srv.listen) end
  return st
end

function M.render_preview(draft, settings, current)
  local st = M.apply_config(S.load(nil, { backend = "memory" }), M.clean_draft(draft) or draft)
  if settings and (draft.storage.preset == "current" or draft.storage.preset == current.storage.preset) then
    for _, opt in ipairs({ "days", "insights_days" }) do
      S.set(st, "history", "history", opt, S.get(settings, "history", opt))
    end
  end
  S.set(st, "setup", "setup", "state", "complete")
  return S.render(st)
end

------------------------------------------------------------------ jobs (collector side)
function M.job_new(id, p, consents, schedule)
  local ok = {}; for _, c in ipairs(consents or {}) do ok[c] = true end
  local when = (schedule or {}).dns_restart or "now"
  local steps = {}
  for _, a in ipairs(p.actions) do
    local s = { id = a.id, text = a.text, status = "pending" }
    if a.consent ~= M.NULL and a.consent ~= nil and not ok[a.consent] then s.status, s.detail = "skipped", "Not now. You can do this later in Settings."
    elseif a.id == "dns_restart" and when == "never" then s.status, s.detail = "skipped", "Not now. The DNS card offers it again."
    elseif a.id == "dns_restart" and when == "04:00" then s.status, s.detail, s.at = "pending", nil, "04:00" end
    steps[#steps + 1] = s
  end
  return { id = id, steps = steps, ts = sys.time(), done = false }
end

function M.job_public(job)
  local done, ok = true, true
  local steps = {}
  for _, s in ipairs(job.steps) do
    -- once run_job is through, a step still pending is the restart waiting for a failed step
    if s.status == "running" or (s.status == "pending" and not job.done) then done = false end
    if s.status == "failed" then ok = false end
    steps[#steps + 1] = { id = s.id, text = s.text, status = s.status, detail = s.detail or M.NULL, required = M.REQUIRED[s.id] or nil }
  end
  if job.error then done, ok = true, false end
  return { done = done, ok = done and ok, steps = steps, error = job.error }
end

-- the next 04:00 (local time) after t
function M.next_0400(t)
  local d = os.date("*t", t)
  d.hour, d.min, d.sec = 4, 0, 0
  local at = os.time(d)
  if at <= t then at = at + 86400 end
  return at
end

-- one step; returns status, detail. ctx = { cfg, base, run, draft, probes, report, settings_backup,
-- key_path, token_path, web_group, sched_path, cli, write_progress }
local STEP = {}
function STEP.write_config(ctx)
  local st = S.load(ctx.base)
  -- a first run is in progress until the restart step; a run after setup was complete ("Run
  -- setup again", a Fix link) keeps it complete, so the dashboard and its key keep working
  -- while a step fails or waits for a retry
  local first = S.setup_state(st) ~= "complete"
  local current = not first and ctx.inventory and M.clean_draft(M.proposal(ctx.report, ctx.inventory, st, ctx.cfg))
  if not first and ctx.inventory and not current then return "failed", "The current settings cannot be edited by setup." end
  local okc, err = pcall(function() M.apply_config(st, ctx.draft, current); if first then S.set(st, "setup", "setup", "state", "in_progress") end end)
  if not okc then return "failed", tostring(err) end
  local ok, why = S.commit(st, ctx.settings_backup)
  if not ok then return "failed", why end
  return "ok", "Saved."
end
-- a data dir that still exists under a missing removable mount is not a readable source:
-- its absent allowlist is unknown, not empty (store.lua's USB guard makes the same check)
local function src_present(dir)
  return not (dir:match("^/mnt/") or dir:match("^/media/")) or ST.on_removable(dir)
end
-- Custom rules also work with the downloaded list switched off.
local function move_domain_lists(ctx)
  local old, d = ctx.old_data_dir, ctx.draft.storage.data_dir
  if ctx.lists_moved or not old or old == d or not sys.stat(old .. "/.") or not src_present(old) then return true end
  for _, file in ipairs({ "/adblock.allow", "/adblock.deny" }) do
    local data, why = sys.read_checked(old .. file)
    local to = d .. file
    if data then
      if not sys.writef(to, data) then return nil, "Cannot save the domain rules." end
    elseif why ~= "missing" or sys.lstat(old .. file) then
      return nil, "Cannot read the previous domain rules."
    elseif sys.lstat(to) and not sys.remove(to) then
      return nil, "Cannot clear the previous domain rules."
    end
  end
  ctx.lists_moved = true
  return true
end
function STEP.data_dir(ctx)
  local d = ctx.draft.storage.data_dir
  if ctx.draft.storage.preset == "year" and not ST.on_removable(d) then
    return "failed", "Reconnect the USB drive before saving history."
  end
  sys.exec("mkdir -p '" .. d .. "' 2>/dev/null")   -- (clean_draft allows no quote in it)
  local t = d .. "/.lookout-write-test"
  if not sys.writef(t, "ok") then return "failed", "Cannot write to " .. d .. "." end
  if not sys.rename(t, t .. "2") then sys.remove(t); return "failed", "Cannot rename a file in " .. d .. "." end
  sys.remove(t .. "2")
  if ctx.web_group then sys.exec("chgrp " .. ctx.web_group .. " '" .. d .. "' && chmod 0750 '" .. d .. "'") end
  local wu = ctx.web_user or ctx.web_group
  local bad = wu and ST.unreadable_dir(d, wu)
  if bad then
    local cmd = bad == d and ("chmod a+rx " .. bad) or ("chmod a+x " .. bad)
    return "failed", "The dashboard (" .. wu .. " user) cannot read " .. d .. " because " .. bad .. " blocks access. Run " .. cmd .. " on the router, then retry."
  end
  local ok, reason = move_domain_lists(ctx)
  if not ok then return "failed", reason end
  return "ok", "Created; write test passed."
end
function STEP.password(ctx)
  local p = ctx.draft.server.password
  local keep = not p and (sys.readf(ctx.key_path) or ""):match("%S")
  if not p and not keep then
    -- a run after setup that moved the data folder (tarball: the key lives there): the current
    -- password moves with it, or the dashboard would lock its own user out
    p = ctx.old_key_path and ctx.old_key_path ~= ctx.key_path and (sys.readf(ctx.old_key_path) or ""):match("^%s*(%S+)")
    if not p then return "failed", "No password was given and there is no current one." end
  end
  if not keep then
    if not sys.writef_private(ctx.key_path, p) then return "failed", "Cannot write the key file." end
    if ctx.web_group then sys.exec("chgrp " .. ctx.web_group .. " '" .. ctx.key_path .. "' && chmod 640 '" .. ctx.key_path .. "'") end
    if not ctx.draft.server.password then p = nil end
  end
  if ctx.token_path then sys.remove(ctx.token_path) end
  return "ok", p and "Password set; setup code deleted." or "Current password kept."
end
-- what each package puts on the router (25.12's apk packages moved tcpdump to /usr/bin)
local PROVIDES = { ["tcpdump-mini"] = { "/usr/sbin/tcpdump", "/usr/bin/tcpdump" }, iw = { "/usr/sbin/iw", "/usr/bin/iw" },
                   ["ca-bundle"] = { "/etc/ssl/certs/ca-certificates.crt" }, ["block-mount"] = { "/sbin/block", "/usr/sbin/block" },
                   ethtool = { "/usr/sbin/ethtool", "/sbin/ethtool" } }
local function provided(pkg) for _, p in ipairs(PROVIDES[pkg] or {}) do if sys.exists(p) then return true end end end
M.INSTALL_S, M.DOWNLOAD_S = 600, 300   -- a step that takes longer is stopped and fails
function STEP.install(ctx, pkg)
  if not ALLOW[pkg] then return "failed", "Not on the list of packages lookout installs." end
  local pl = PL.open({ sys = sys, cfg = ctx.cfg })
  local mgr = pl.manager
  if mgr == "none" then return "failed", "No package manager." end
  local out = pl:install(pkg, { update = true, timeout = M.INSTALL_S })
  if provided(pkg) or pl:installed(pkg) then return "ok", pkg .. " installed." end
  local last = (out:match("([^\n]+)\n*$") or ""):sub(1, 200)
  return "failed", mgr .. " could not install " .. pkg .. (last ~= "" and (": " .. last) or ".") .. " Nothing else was changed."
end
function STEP.download_geo(ctx)
  local out = sys.run_for("LOOKOUT_BASE='" .. ctx.base .. "' lua '" .. ctx.base .. "/cli.lua' geo update 2>&1", M.DOWNLOAD_S)
  if out:match("saved") or out:match("verified") or sys.exists(ctx.draft.storage.data_dir .. "/geo.bin") then return "ok", "Map data downloaded, checksum verified." end
  local why = (out:match("lookout: ([^\n]+)") or out:match("([^\n]+)\n*$") or "no answer"):sub(1, 160)
  -- the CLI's own advice (--sha256, --no-verify) is for a person at the shell, not for this page
  if why:match("^no checksum") then return "failed", "The map data has no published checksum yet, so it was not downloaded. Try again later from the Map page." end
  return "failed", "The download did not finish: " .. why
end
function STEP.download_adblock(ctx)
  local d = ctx.draft.storage.data_dir
  local ok, reason = move_domain_lists(ctx)
  if not ok then return "failed", reason end
  sys.writef(d .. "/adblock.on", "1")
  local ab = ctx.cfg and ctx.cfg.adblock_hosts
  sys.exec((ab and ("LOOKOUT_ABHOSTS='" .. ab .. "' ") or "") .. "LOOKOUT_DATA='" .. d .. "' LOOKOUT_RUN='" .. ctx.run .. "' '" .. ctx.base .. "/adblock.sh' update </dev/null >/dev/null 2>&1 &")
  return "ok", "Block list download started; the ad blocker turns on when it has finished."
end
function STEP.disable_adblock(ctx)
  local d = ctx.draft.storage.data_dir
  local old = ctx.old_data_dir
  sys.remove(d .. "/adblock.on")
  if old and old ~= d then sys.remove(old .. "/adblock.on") end
  local ab = ctx.cfg and ctx.cfg.adblock_hosts
  sys.run_for((ab and ("LOOKOUT_ABHOSTS='" .. ab .. "' ") or "") .. "LOOKOUT_DATA='" .. d .. "' LOOKOUT_RUN='" .. ctx.run .. "' '" .. ctx.base .. "/adblock.sh' off 2>&1", M.DOWNLOAD_S)
  if sys.exists(d .. "/adblock.on") then return "failed", "Could not turn off the ad blocker." end
  return "ok", "Ad blocker turned off."
end
function STEP.dns_restart(ctx, _, s)
  if s.at == "04:00" then
    local at = M.next_0400(sys.time())
    local j = sys.loadjson(ctx.sched_path, {}) or {}
    j.dns_restart = at
    sys.writef(ctx.sched_path, sys.json.stringify(j))
    return "scheduled", "Tonight at 4:00."
  end
  -- the CLI has no Retry (a second run is a new job), so it gets no step memory and no Retry wording
  return M.dns_logging_on(ctx.probes, not ctx.cli and s or nil)
end
local DNS_START, DNS_RESTART = "/etc/init.d/dnsmasq start", "/etc/init.d/dnsmasq restart"
-- the wizard's step can be retried; from the 04:00 schedule or the CLI the command ends the job.
-- A failure with retry advice keeps its plain text in mem.dns_plain: "Continue without it"
-- (M.skip) shows that, as there is no Retry after it.
local function dns_fail(mem, retry, plain)
  if mem then mem.dns_plain = plain; return "failed", retry end
  return "failed", plain
end
-- "dnsmasq restarted in 3.6 s.", without the time when the clock jumped meanwhile (first-run setup
-- is when a router's clock is set)
local function dns_took(what, s) return (s < 0 or s > 600) and ("dnsmasq " .. what .. ".") or ("dnsmasq %s in %.1f s."):format(what, s) end
local function has(l, v) for _, x in ipairs(l) do if x == v then return true end end end
-- wait for a dnsmasq daemon (dnsmasq_uci:pids()) not in `seen` that is still there 0.5 s later:
-- about 2 s of polling; when the time runs out during a settle wait, one more look (about 3 s at
-- most). Returns when it was first seen.
local function dns_fresh(d, seen)
  local left, last = 20, false   -- tenths of a second; the one look after the time ran out
  while true do
    local settled
    for _, p in ipairs(d:pids()) do
      if not seen[p] then
        seen[p], settled = true, true
        local t = sys.now()
        sys.sleep(0.5); left = left - 5
        if has(d:pids(), p) then return t end
      end
    end
    if left <= 0 then
      if last or not settled then return nil end
      last = true
    elseif not settled then sys.sleep(0.2); left = left - 2 end
  end
end
-- run cmd (the restart, or a start) and check that a new daemon came up. A restart that leaves
-- no daemon where one ran before gets one start. mem (the wizard's step; nil at 04:00 and from the CLI) keeps
-- what a Retry should redo: { restart = old pids } or { start = true }. before: the daemons; all:
-- every pid pidof listed, none of which counts as new (a TCP child reparented after its daemon died).
local function dns_run(d, mem, cmd, before, all)
  local seen = {}
  for _, p in ipairs(all or before) do seen[p] = true end
  local t0 = sys.now()
  sys.exec(cmd .. " >/dev/null 2>&1")
  local t = dns_fresh(d, seen)
  if t then return "ok", dns_took(cmd == DNS_START and "started" or "restarted", t - t0) end
  local now, old = d:pids(), {}
  for _, p in ipairs(before) do if has(now, p) then old[#old + 1] = p end end
  local again = "Retry to run it again. If that fails too, run %s on the router, then retry."
  if #old > 0 then
    if mem then mem.dns_retry = { restart = old } end
    local why = "dnsmasq did not restart and still runs with its previous settings, so query logging is not on yet. "
    return dns_fail(mem, why .. again:format(DNS_RESTART), why .. "Run " .. DNS_RESTART .. " on the router.")
  end
  if cmd ~= DNS_START then
    if #before == 0 then return "failed", "dnsmasq was not running before this step and is still stopped. To start it, run " .. DNS_START .. " on the router." end
    sys.exec(DNS_START .. " >/dev/null 2>&1")
    if dns_fresh(d, seen) then return "ok", "dnsmasq stopped during the restart and was started again." end
  end
  if mem then mem.dns_retry = { start = true } end
  local why = "dnsmasq stopped and did not start again, so new devices cannot get an address. "
  return dns_fail(mem, why .. again:format(DNS_START), why .. "Run " .. DNS_START .. " on the router.")
end
-- turn on dnsmasq query logging now: the commands dnsmasq_uci:setup(true) returns (fixed uci
-- settings, nothing from a request), then the restart, checked by dnsmasq_uci:pids(). Each call
-- runs at most one restart and one start, starts only a daemon this step stopped, and never
-- changes boot policy. Used by apply (mem = the step, so Retry redoes what failed) and by the
-- 04:00 schedule (setupd.due, in the collector loop: a failed restart followed by a failed start
-- holds it for two init script runs and two checks of up to 3 s, about 12 s on a JioRouter AX6000).
function M.dns_logging_on(probes, mem)
  if mem then mem.dns_plain = nil end
  local d = probes and probes.dns_setup
  if not d or not d.setup then return "failed", "dnsmasq's settings are not readable here." end
  local todo = mem and mem.dns_retry
  if mem then mem.dns_retry = nil end
  local plan_, why = d:setup(true)
  if not plan_ then
    if why ~= "nothing to change" then return "failed", tostring(why) end
    if not d.pids then return "ok", "Query logging was already on." end
    local now, all = d:pids()
    for _, p in ipairs(todo and todo.restart or {}) do
      if has(now, p) then return dns_run(d, mem, DNS_RESTART, now, all) end
    end
    if #now > 0 then return "ok", "Query logging was already on." end
    if todo and todo.start then return dns_run(d, mem, DNS_START, now, all) end
    -- lookout cannot tell here who stopped it, so it does not start it
    local why = "Query logging is on, but dnsmasq is not running, so new devices cannot get an address. Run " .. DNS_START .. " on the router"
    return dns_fail(mem, why .. ", then retry.", why .. ".")
  end
  for _, c in ipairs(plan_.changes or {}) do
    if not c:match("^uci [%w_%-%s%./@%[%]=']+$") then return "failed", "unexpected command" end
  end
  local r = sys.exec(table.concat(plan_.changes, " && "))
  if not (r == 0 or r == true) then return "failed", "dnsmasq's settings could not be saved, so dnsmasq was not restarted or changed." end
  if not plan_.restart then return "ok", "Query logging configured." end
  if d.pids then
    local before, all = d:pids()
    return dns_run(d, mem, plan_.restart, before, all)
  end
  local t0 = sys.now()
  r = sys.exec(plan_.restart .. " >/dev/null 2>&1")
  if not (r == 0 or r == true) then
    local why = "The dnsmasq restart reported an error. If dnsmasq is not running, new devices cannot get an address: run " .. DNS_START .. " on the router"
    return dns_fail(mem, why .. ", then retry.", why .. ".")
  end
  return "ok", dns_took("restarted", sys.now() - t0)
end
function STEP.restart(ctx)
  local st = S.load(ctx.base)
  if S.setup_state(st) ~= "complete" then
    S.set(st, "setup", "setup", "state", "complete")
    S.set(st, "setup", "setup", "completed", tostring(sys.time()))
    local ok, why = S.commit(st)
    if not ok then return "failed", why end
  end
  if ctx.report and ctx.baseline_path then sys.writef(ctx.baseline_path, sys.json.stringify(ctx.report)) end
  ctx.restart = true
  return "ok", "lookout restarts now and starts recording."
end

-- run every pending step in order; restart only when nothing failed (it then stays pending).
-- ctx.progress(job) is called after each step (the collector writes the job file).
function M.run_job(job, ctx)
  job.old_data_dir = job.old_data_dir or (ctx.cfg and ctx.cfg.data_dir)
  ctx.old_data_dir = job.old_data_dir
  local failed = false
  for _, s in ipairs(job.steps) do
    if s.status == "pending" or s.status == "running" then
      if s.id == "restart" and failed then
        s.status, s.detail = "pending", "Waits for the steps that failed."
      else
        s.status = "running"; if ctx.progress then ctx.progress(job) end
        local fn, arg = STEP[s.id], nil
        if not fn and s.id:match("^install:") then fn, arg = STEP.install, s.id:sub(9) end
        local ok, st, detail
        if fn then ok, st, detail = pcall(fn, ctx, arg, s) else ok, st, detail = true, "failed", "unknown step" end
        if not ok then st, detail = "failed", tostring(st):sub(1, 200) end
        s.status, s.detail = st, detail
        if st == "failed" then failed = true end
        if ctx.progress then ctx.progress(job) end
      end
    elseif s.status == "failed" then failed = true end
  end
  job.done = true
  return job
end

-- "Continue without it": the failed steps are marked skipped and the restart that waited for them
-- runs. Only optional steps can be left out; settings, the data folder and the password cannot.
M.REQUIRED = { write_config = true, data_dir = true, password = true }
function M.skip(job)
  for _, s in ipairs(job.steps) do
    if s.status == "failed" and M.REQUIRED[s.id] then return nil, "required" end
  end
  for _, s in ipairs(job.steps) do
    -- the DNS step's plain text (dns_plain): its Retry advice would point at a button that is gone
    if s.status == "failed" then s.status, s.detail, s.dns_retry, s.dns_plain = "skipped", "Left out: " .. tostring(s.dns_plain or s.detail or "it failed"), nil, nil
    elseif s.id == "restart" and s.status == "pending" then s.detail = nil end
  end
  job.done = false
  return job
end

-- a retry: failed steps (and the restart that waited for them) run again
function M.retry(job)
  for _, s in ipairs(job.steps) do if s.status == "failed" or (s.id == "restart" and s.status == "pending") then s.status, s.detail = "pending", nil end end
  job.done = false
  return job
end

return M
