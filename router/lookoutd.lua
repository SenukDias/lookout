#!/usr/bin/lua
-- lookoutd: samples Wi-Fi, WAN, DNS and conntrack every 2 s and writes <run_dir>/state.json
-- for the dashboard. Read-only on the system; the only things it writes are its own files
-- under the run dir (RAM) and the data dir (history, names, events). Vendor modules of the
-- active profile may do more (see profiles/ and vendor/, e.g. an SSH guard).
--
-- This file is the main loop only: configuration, start-up, one cycle (step), clean stop.
-- The work lives in lib/lookout/: doctor.lua (with caps.lua) picks the probes and says what
-- this router can report, probes/ read the system, analytics/ keep the state, normalize.lua
-- builds the schema v2 document, sync/queue.lua buffers cloud rows. docs/dev-notes.md has the map.
-- Every system access goes through lib/lookout/sys.lua; every router-specific value comes
-- from lib/lookout/config.lua (environment, UCI, lookout.conf, profile, auto-detection).
--   lua lookoutd.lua                      run (start.sh starts it in the background)
--   LOOKOUT_ONESHOT=1 lua lookoutd.lua    two samples, print the state document (schema v2), exit
--   LOOKOUT_REPLAY=<fixture dir>          answer reads and commands from a recorded fixture
--   LOOKOUT_TICKS=<n>                     run n cycles, then stop cleanly (tests)
do  -- find lib/lookout next to this file
  local here = (arg and arg[0] or ""):match("^(.*)/[^/]*$") or "."
  package.path = here .. "/lib/?.lua;" .. package.path
end
local sys = require "lookout.sys"
local json = sys.json
local cfg
do
  local base = sys.getenv("LOOKOUT_BASE")
  local run = sys.getenv("LOOKOUT_RUN")
  if not base then base = (arg and arg[0] or ""):match("^(.*)/[^/]*$") or "." end
  base = base:gsub("/+$", "")
  sys.setup({ own = { BASE = base, RUN = run } })
  cfg = require("lookout.config").load({ base = base })
  if cfg.run_dir ~= run then sys.add_own("RUN", cfg.run_dir) end
  collectgarbage("setpause", 120); collectgarbage("setstepmul", 250)
  -- storage mode (store.lua): ram mode moves the data dir into the run dir; the USB guard
  -- redirects it to RAM when the stick is missing, before anything creates the directory.
  -- (a feeder keeps nothing: no data dir at all)
  if cfg.role ~= "feeder" then
    require("lookout.store").setup(cfg)
    if cfg.data_dir:sub(1, #base + 1) ~= base .. "/" then sys.add_own("DATA", cfg.data_dir) end
  end
  if cfg.snapshot_dir and cfg.snapshot_dir:sub(1, #base + 1) ~= base .. "/" then sys.add_own("SNAP", cfg.snapshot_dir) end
end
-- vendor modules, their hooks, the helper-script environment, the doctor (runtime.lua)
local RUNTIME = require("lookout.runtime").open(cfg.base, { cfg = cfg })

-- start over in place (same pid: procd and the tarball's pid file keep following it), after setup
local function restart_self() return sys.reexec(arg and arg[-1] or "lua", arg and arg[0] or (cfg.base .. "/lookoutd.lua")) end

-- Phase 7 (plan 16): settings file versions first (migrate.lua; an install from before setup
-- existed is marked complete there and never sees the wizard). Then, until setup is complete,
-- lookoutd records nothing: setupd.serve only answers the wizard through the command spool, and
-- starts lookoutd over once the wizard's last step is done. Never in replay or one-shot mode.
-- An access point paired with its main router as a feeder (`option role 'feeder'`): it only reads
-- its radios, stations, ports and system figures and keeps them in RAM for the main router to ask
-- (lib/lookout/feeder.lua). No setup, no history, no dashboard; nothing written to flash.
if cfg.role == "feeder" and not cfg.oneshot then
  return require("lookout.feeder").run({ cfg = cfg, runtime = RUNTIME })
end

local SETUPD = require "lookout.setupd"
local HEALTH = require "lookout.health"
local MIGRATED
if not sys.replay and not cfg.oneshot then
  local p = SETUPD.paths(cfg)
  local ok, r = pcall(require("lookout.migrate").run, cfg.base, { data_dir = cfg.data_dir, key_file = cfg.key_file, backup_dir = p.backup, web_group = p.web_group, cfg = cfg })
  MIGRATED = ok and r or { status = "failed", why = tostring(r) }
  if MIGRATED.status == "failed" then io.stderr:write("lookout: settings migration failed: " .. tostring(MIGRATED.why) .. "\n") end
  for _, n in ipairs(MIGRATED.notes or {}) do io.stderr:write("lookout: settings: " .. n .. "\n") end
  if not require("lookout.config").setup_complete(cfg) then
    local res = SETUPD.serve({ cfg = cfg, base = cfg.base, run = cfg.run_dir, ticks = cfg.ticks, doctor = function()
      local okd, rep, pr = pcall(RUNTIME.doctor, RUNTIME)
      if okd then return rep, pr end
      io.stderr:write("lookout: doctor: " .. tostring(rep) .. "\n")
    end })
    if res == "restart" then restart_self() end
    return
  end
end

local BASE    = cfg.base
local DATA    = cfg.data_dir
local RUN     = cfg.run_dir
-- access point (config.lua): no internet link of its own. What it counts instead is what
-- passes through it: the port that leads to the main router, else its Wi-Fi interfaces.
local AP      = cfg.topology == "ap"
-- bridge mode: a modem that passes the internet through to another router (cfg.bridge: its
-- internet-side bridge port). It has no route out, so it pings nothing beyond the LAN.
local BRIDGE  = AP and cfg.bridge ~= nil
local WAN     = cfg.wan or (not AP and "wan" or nil)
local LAN4    = cfg.lan4 or "^192%.168%."
local ONESHOT = cfg.oneshot
local TICK    = cfg.tick_active   -- seconds per cycle while someone has the dashboard open
local IDLE    = cfg.tick_idle     -- seconds per cycle when nobody is looking (history, DNS and logs keep going)
local VIEWF   = RUN .. "/viewer"  -- api.lua touches this (coalesced to at most every 10 s while state is fresh)
-- vendor modules of the profile (hooks: init, tick, reboots, crash_where, disconnect_mac)
local VENDOR, vcall = RUNTIME.vendor, RUNTIME.vcall
local CONFIG = require "lookout.config"
-- the environment the helper scripts (adblock.sh, turso-send.sh) need when paths are not the defaults
local SCRIPTENV = RUNTIME.scriptenv

local now, readf, writef, loadjson, sleep = sys.now, sys.readf, sys.writef, sys.loadjson, sys.sleep
local function viewing() local st = sys.stat(VIEWF); return st ~= nil and sys.time() - st.mtime < 30 end

sys.exec("mkdir -p " .. RUN .. " " .. DATA)
if not sys.replay and not ONESHOT then writef(RUN .. "/config.json", json.stringify(require("lookout.config").public(cfg))) end

---------------------------------------------------------------- modules
local U    = require "lookout.util"
local Q    = require "lookout.sync.queue"
local E    = require "lookout.analytics.events"
local H    = require "lookout.analytics.history"
local Days = require "lookout.analytics.days"
local DNS  = require "lookout.analytics.dnsstate"
local US   = require "lookout.analytics.using"
local I    = require "lookout.analytics.insights"
local GP   = require "lookout.analytics.geoprobe"
local G    = require "lookout.analytics.geo"
local ISPD = require "lookout.isp"
local MD   = require "lookout.analytics.mdns"
local BX   = require "lookout.analytics.blackbox"
local RB   = require "lookout.analytics.reboots"
local DV   = require "lookout.analytics.devices"
local AB   = require "lookout.analytics.adblock"
local RT   = require "lookout.analytics.router"
local PF   = require "lookout.analytics.perf"
local SW   = require "lookout.analytics.sweep"
local PE   = require "lookout.peers"
local NODES = require "lookout.nodes"
local APF  = require "lookout.apfeed"
local FD   = require "lookout.feeder"
local N    = require "lookout.normalize"
local DOC  = require "lookout.doctor"

local CAPS = require "lookout.caps"
local ST   = require "lookout.store"
local COV  = require "lookout.analytics.coverage"
local LANS = require "lookout.lans"
local full6 = U.full6
local dns, ct = DNS.dns, US.ct

-- State shared by the modules. Fields that are replaced (not just changed) during a run live
-- here, so every module sees the current table: names/blocked (reload), the address maps
-- (every cycle), rad, prev, tickn.
local L = { cfg = cfg, SCRIPTENV = SCRIPTENV, vcall = vcall, VENDOR = VENDOR, perdom = N.truthy(cfg.per_device_domains), bridge = BRIDGE }
-- the provider when config and profile name none (state wan.isp, isp.lua): geo.bin owner of the
-- WAN's public addresses, else a known IPv6 range or PPPoE login domain. The login itself is read
-- once and only its domain kept.
local function isp_auto(wan)
  if AP or (cfg.isp_name and cfg.isp_name ~= "") or type(wan) ~= "table" then L.isp_auto = nil; return end
  if L.isp_realm == nil and wan.proto then
    L.isp_realm = false
    -- the logical interface (network.<id>), not the device (pppoe-wan)
    if wan.proto == "pppoe" and type(wan.id) == "string" and wan.id:match("^[%w_]+$") then
      L.isp_realm = ISPD.realm((sys.run("uci -q get network." .. wan.id .. ".username 2>/dev/null") or ""):match("^%s*(.-)%s*$")) or false
    end
  end
  L.isp_auto = (ISPD.detect(wan, G.where, L.isp_realm or nil))
end
L.find_isp = isp_auto   -- (for step(), through L: Lua 5.1 allows a function 60 upvalues)


-- the doctor picks one probe per domain (plan section 4) and says what this router can report;
-- caps in the state document is its report reduced (caps.lua). Written to <run>/doctor.json
-- for the web server and `lookout doctor` (not in one-shot mode, not in replay: like config.json). Re-checked every 5 minutes;
-- the probes chosen at start stay (a different choice needs a restart).
local PR
local function run_doctor()
  local ok, rep, probes = pcall(RUNTIME.doctor, RUNTIME, { coverage = COV.state() })
  if not ok then io.stderr:write("lookout: doctor: " .. tostring(rep) .. "\n"); return end
  if rep.topology == "router" then L._doc_topo = "router"
  elseif not AP and L._doc_topo == "router" and rep.topology == "ap" then rep.topology = "router" end
  L.report, L.caps = rep, CAPS.reduce(rep)
  ST.state.tier = rep.tier
  if not PR then PR = probes; L.probes = probes end
  L.board = L.probes.system:board()
  -- storage candidates (probes/storage.lua): what kind of storage the data dir is on
  if L.probes.storage then local ok2, c = pcall(L.probes.storage.candidates, L.probes.storage); L.storage = ok2 and c or nil end
  if not sys.replay and not ONESHOT then
    writef(RUN .. "/doctor.json", json.stringify(rep))
    -- banner items: what changed since setup (setupd.health against the report saved at setup)
    local okh, h = pcall(SETUPD.health, rep, loadjson(SETUPD.paths(cfg).baseline, nil), { migrate = MIGRATED, setup_state = cfg.setup_state })
    HEALTH.register("setup", function() return okh and h or {} end)
  end
end
run_doctor()
local SP, NP, WIFI, HN, FW = PR.system, PR.net, PR.wifi, PR.hosts, PR.fw
-- every network (lans.lua): a router on stock firmware (netifd) reads its neighbours on every
-- network it serves, not only the main LAN. The vendor path (one LAN, net_proc) and an access
-- point read cfg.lan only, as before.
local EVERY = not AP and NP.read_topology ~= nil
local HOLD4 = 600   -- seconds a device keeps its IPv4 address as its key after the entry goes (IPv6 still seen)
local lastdoc = now()
L.loaded = {}
local function load_checked(p, key, cur)
  local t, why = sys.loadjson_checked(p)
  if t then L.loaded[key] = true; return t end
  io.stderr:write("lookout: storage: could not read " .. p .. " (" .. tostring(why) .. ")\n")
  if cur ~= nil then return cur end
  L.loaded[key] = false
  return {}
end
L.names   = load_checked(DATA .. "/names.json", "names")       -- mac -> custom name
L.blocked = load_checked(DATA .. "/blocked.json", "blocked")   -- mac -> true
L.privacy = load_checked(DATA .. "/privacy.json", "privacy")   -- mac -> true
local P = H.load(DATA)                              -- data/hist.json
L.P = P

-- Start-up order matters for the commands run (tests/golden compares them): queue dir,
-- firewall chain, days dir.
Q.init(L)
E.init(L)
-- per-device VPN (vpn.lua): a router whose firewall is nftables can send single devices through a
-- VPN connection. The module is loaded, and anything run, only once a connection exists (vpn_load
-- at start and on reload); never in one-shot or replay runs. caps.vpn.flush: how a device's open
-- connections are deleted when its path changes ("proc", "conntrack"; false: no way, the page says
-- they may stay on the old path). A multi-WAN balancer's rules run before lookout's and send every
-- marked packet to a WAN table, so with its init script enabled and no connection yet the page
-- says "marks_in_use" (vpn/setup.lua's check refuses a new connection for it too).
L.vpn_caps = AP and { ok = false, why = "ap_mode" } or (FW.SRC == "nft" and { ok = true } or { ok = false, why = "needs_nftables" })
if L.vpn_caps.ok then L.vpn_caps.flush = FW.flush_mode and FW:flush_mode() or false end
local function multiwan()
  for _, n in ipairs(sys.ls("/etc/rc.d") or {}) do if n:match("^S%d+mwan3$") then return true end end
  return false
end
function L.vpn_load(force)
  if FW.SRC ~= "nft" or AP or ONESHOT or sys.replay then return end
  if not L.vpn then
    local S = require "lookout.settings"
    if #S.sections(S.load(BASE), "vpn") == 0 then
      local mw = multiwan()
      if mw and L.vpn_caps.ok then L.vpn_caps = { ok = false, why = "marks_in_use" }
      elseif not mw and not L.vpn_caps.ok then L.vpn_caps = { ok = true, flush = FW.flush_mode and FW:flush_mode() or false } end
      return
    end
    if not L.vpn_caps.ok then L.vpn_caps = { ok = true, flush = FW.flush_mode and FW:flush_mode() or false } end
    -- the home networks now, not at the first cycle: the guard file names them, and a rewrite
    -- with the main LAN only, then again with all of them, would be two needless flash writes
    if EVERY and not L.lans then L.lans = LANS.list((NP:topology() or {}).segments, cfg.lan) end
    L.vpn = require("lookout.vpn").new({ sys = sys, cfg = cfg, base = BASE, data = DATA, run = RUN, fw = FW, viewing = viewing,
      lans = function()
        local l = {}
        for _, n in ipairs(L.lans or {}) do l[#l + 1] = n.ifname end
        if #l == 0 and cfg.lan then l[1] = cfg.lan end
        return l
      end,
      -- every address the device has: its IPv4 one and the IPv6 ones the neighbour table showed at
      -- the last connection scan (L.v6nb: address -> its IPv4 address, or its MAC when it has none)
      ips = function(mac)
        local ip = L.mac2ip and L.mac2ip[mac]
        local l = { ip }
        for a, k in pairs(L.v6nb or {}) do if k == mac or (ip and k == ip) then l[#l + 1] = a end end
        return l
      end,
      blocked = function() local l = {}; for mac in pairs(L.blocked) do l[#l + 1] = mac end; return l end,
      -- connected now: a station of this cycle's scan (L.here), what devices[] lists; the vpn_down
      -- Health item counts only those, as the page's card does
      online = function(mac) return L.here ~= nil and L.here[mac] ~= nil end })
    -- first start of the engine: the table is built once, with the VPN part, the blocks and the
    -- connections' real state (no moment without marks and guard; "direct" devices are not sent
    -- to the normal connection and back for one cycle). Refused by the firewall: fw_nft builds
    -- the table without it (the blocks hold), and the engine tries again from its first tick.
    L.vpn:load(); L.vpn:check(now()); L.vpn:apply(true)
    return
  end
  L.vpn:load(); L.vpn:apply(force)
end
-- re-apply blocks after a reboot (an access point blocks nothing). With a VPN connection the
-- engine's first apply builds the table, blocks included; without one, this line alone (so the
-- start-up command golden does not move).
if not ONESHOT and not AP then
  local okv, errv = pcall(L.vpn_load, true)
  if not okv then io.stderr:write("lookout: vpn: " .. tostring(errv) .. "\n") end
  if not (okv and L.vpn) and L.loaded.blocked then local l = {}; for mac in pairs(L.blocked) do l[#l + 1] = mac end; FW:sync(l) end
end
-- its Health items (vpn_down, vpn_missing), only while the engine runs
HEALTH.register("vpn", function() return L.vpn and require("lookout.vpn.handlers").health_items(L.vpn) or {} end)
-- the router's port forwards by device (portfwd.lua): one doesn't reach a device on the VPN, and
-- the device page and the VPN page's picker say so (normalize: devices[].fwd). Read only while a
-- connection exists and someone is looking: the files are stat'ed every 30 s, parsed when they change
function L.fwd_step(t)
  if not L.vpn then L.fwd = nil; return end
  local PF = require "lookout.portfwd"
  L.fwdp = L.fwdp or PF.new({ sys = sys })
  if not L.fwdp:due(t) then return end
  local list, ip2mac = L.fwdp:read(t), {}
  for mac, ip in pairs(L.lease4 or {}) do ip2mac[ip] = mac end   -- (a device not on the network now: its lease)
  for ip, mac in pairs(L.ip2mac or {}) do ip2mac[ip] = mac end
  L.fwd = PF.bymac(list, ip2mac)
end
function L.wifi_live(st)
  if sys.replay or ONESHOT then return end
  local want = sys.stat(RUN .. "/wifi.want")
  if not want or sys.time() - want.mtime >= 15 then return end
  local out = {}
  for mac, s in pairs(st or {}) do
    if not s.node and s.signal then
      out[mac] = { sig = s.signal, avg = s.signal_avg, band = s.band or "2.4", ssid = s.ssid,
                   link = s.tx_rate and s.tx_rate / 1e6, rx = s.rx_rate and s.rx_rate / 1e6,
                   txp = s.tx_packets, txr = s.tx_retries, idle = s.inactive_ms }
    end
  end
  writef(RUN .. "/wifi-live.json", json.stringify({ t = math.floor(sys.time()), sta = out }))
end
L.sw = require("lookout.switch").new(cfg)
Days.init(L)
DNS.init(L)
US.init(L)
COV.init(L)

L.prev = { t = now() }
L.rad, L.ip2name, L.v6map, L.mac2ip, L.ip2mac = {}, {}, {}, {}, {}
L.lat = {}
-- the first hop that is pinged: the ISP's end of the line, or an access point's main router
local function valid_hop(ip)
  return type(ip) == "string" and ip:match("^%d+%.%d+%.%d+%.%d+$") and ip ~= "0.0.0.0" and not ip:match("^127%.") and ip ~= cfg.lan_ip and ip or nil
end
local function first_hop()
  local tp = NP:topology() or {}
  -- a bridge reaches the internet only when it has a default route (through the router behind it)
  if BRIDGE then L.routed = CONFIG.parse_proc_route(sys.readf("/proc/net/route")) ~= nil end
  if AP then return (tp.uplink and tp.uplink.gateway) or cfg.gateway end
  local w = tp.wan or {}
  local hop = valid_hop(w.peer) or valid_hop(w.gateway)
  if hop then return hop end
  local r = CONFIG.parse_proc_route(sys.readf("/proc/net/route"))
  if r and r.ifname ~= cfg.lan then return valid_hop(r.gateway) end
  return nil
end
L.isp_peer = first_hop()
L.uplink = AP and { gateway = L.isp_peer, port = cfg.uplink_port } or nil
L.v6nb = {}
L.live = { spark = {}, devspark = {}, sigwarn = {}, heavy = {}, present = {}, lastip = {}, retry = {} }
L.tickn = 0
L.rsys = { cpuh = {}, memh = {}, flash = {}, ramdisk = {}, data_kb = 0 }   -- router status for state.router
local live, lat = L.live, L.lat
local sync_state = { on = false }
local lastsave = now()
local lastct, lastping = 0, 0

I.init(L)
GP.init(L)
G.init(L)
MD.init(L)
BX.init(L)
RB.init(L)
DV.init(L)
AB.init(L)
RT.init(L)
-- the Performance page (perf.lua): /proc and ubus reads the fixtures do not hold. Reached through L in step()
-- (step is at Lua 5.1's limit of 60 upvalues)
if not sys.replay and not ONESHOT then PF.init(L); L.perf_tick, L.perf_save = PF.tick, PF.save end
SW.init(L)
PE.init(L)
NODES.init(L)   -- the access points the owner named (Settings › Access points): up or down, latency
APF.init(L)     -- ... and the ones that share their station lists: asked in the background, merged with this router's

-- an access point that runs its dashboard and was paired from its own Settings (op=feed_pair):
-- it also keeps the feed for the main router (feeder.lua), in RAM, from what each cycle reads
local FEEDF = AP and not sys.replay and not ONESHOT and FD.hash_path(cfg) or nil
local feed = { on = false }
L.feed = feed   -- (step() reaches it through L: Lua 5.1 allows it 60 upvalues)
local function feed_check()
  feed.on = FEEDF ~= nil and FD.read_hash(FEEDF) ~= nil
  if feed.on and not feed.f then
    feed.f = FD.new()
    -- (where `lookout _feed`, run by the SSH link's read-only user, says who asked: aplink.lua)
    local d = RUN .. FD.SSH_SEEN
    sys.exec("id -u lookoutap >/dev/null 2>&1 && mkdir -p '" .. d:gsub("'", "") .. "' && chown lookoutap '" .. d:gsub("'", "") .. "' && chmod 755 '" .. d:gsub("'", "") .. "'")
  end
  if not feed.on then feed.f = nil; if FEEDF then sys.remove(RUN .. "/feed.json") end end
end
feed_check()
-- each cycle, from what it read
function feed.step(t, tickn, st, smp)
  local ok, err = pcall(function()
    local f = feed.f
    if tickn % 5 == 1 or not feed.devs then
      feed.devs = sys.ubus("network.device", "status")
      -- (the box that reads the feed is the main router: the port it is behind is the uplink)
      feed.caller = FD.caller_mac(RUN)
    end
    f:step({ t = t, up = tonumber((readf("/proc/uptime") or ""):match("^([%d%.]+)")), stations = st, radios = L.rad, ports = L.ports or {}, meta = L.portmeta,
             devs = feed.devs, gwmac = feed.caller or (L.uplink and L.uplink.mac), board = L.board, sample = smp })
    if FD.write_due(f.dirty, t, feed.w) then writef(RUN .. "/feed.json", json.stringify(f:file())); f.dirty, feed.w = false, t end
  end)
  if not ok then io.stderr:write("lookout: feed: " .. tostring(err) .. "\n") end
end
-- the state document's line: paired, and who read it last (api.lua op=feed writes it)
function feed.doc()
  if not feed.on then return nil end
  local s = FD.seen(RUN)
  local ip = s and s.ip
  return { paired = true, router = ip, last = s and s.t or nil }
end

---------------------------------------------------------------- one cycle
local function tail_step(t, devs)
  if Q.OBS and L.tickn % 300 == 2 then
    for _, d in ipairs(devs) do Q.uprow("devices", d.mac, d.name, d.host, d.ip, d.first, math.floor(t)) end
  end
  -- the queue spills at 2000 rows, starts each sink's sender at its interval (the old hourly
  -- upload for a router migrated from turso.env), retries with backoff, writes <run>/sync.json
  Q.tick(t)
  sync_state = Q.state()
  if not ONESHOT and t - lastsave > ST.every(1800) then
    writef(DATA .. "/hist.json", json.stringify(P)); Days.save(); lastsave = t
  end
  if not ONESHOT then ST.snapshot(t) end
end

-- USB guard (store.lua): every minute, and the stick's state changes are events
local lastguard = 0
local function guard(t)
  if t - lastguard < 60 then return end
  lastguard = t
  local ev = ST.check(t)
  if ev == "lost" then
    -- the precious files are in memory: give the RAM copy of the data dir what reload() reads
    if L.loaded.names then writef(DATA .. "/names.json", json.stringify(L.names)) end
    if L.loaded.blocked then writef(DATA .. "/blocked.json", json.stringify(L.blocked)) end
    if L.loaded.privacy then writef(DATA .. "/privacy.json", json.stringify(L.privacy)) end
    if L.vpn and L.vpn.loaded then writef(DATA .. "/vpn.json", json.stringify({ v = 1, devices = L.vpn.devs })) end
    pcall(PE.save)   -- and the other lookouts the owner confirmed
    E.event("router", "storage", "History storage (" .. tostring(ST.state.path) .. ") is missing. New history is kept in memory until it is back.")
  elseif ev == "back" then
    E.event("router", "storage", "History storage is back; what was kept in memory has been moved to it.")
  end
end

-- the measured byte coverage changes the flows.offload check and caps.flow_bytes (doctor.coverage)
local function apply_coverage()
  for _, c in ipairs(L.report and L.report.checks or {}) do
    if c.id == "flows.offload" then
      DOC.coverage(c, COV.state())
      L.caps = CAPS.reduce(L.report)
      if not sys.replay and not ONESHOT then writef(RUN .. "/doctor.json", json.stringify(L.report)) end
    end
  end
end

-- per-device rates and today's per-app bytes from the conntrack byte deltas of the last scan,
-- only while the counters are known to be usable (coverage >= 90 %)
local function flow_bytes(t)
  L.flowrate = {}
  if not COV.good() or not ct.dt or ct.dt <= 0 then return end
  for ip, b in pairs(ct.dbytes or {}) do L.flowrate[ip] = { down = b.down * 8 / ct.dt, up = b.up * 8 / ct.dt } end
  local day = Days.DAY
  day.ab = day.ab or {}
  for app, n in pairs(ct.aggregate_appbytes or {}) do day.ab[app] = (day.ab[app] or 0) + n end
  for ip, apps in pairs(ct.appbytes or {}) do
    local mac = LANS.mac(L, ip)
    local dd = mac and not L.privacy[mac] and Days.daydev(mac)
    for app, n in pairs(apps) do
      day.ab[app] = (day.ab[app] or 0) + n
      if dd then dd.ab = dd.ab or {}; dd.ab[app] = (dd.ab[app] or 0) + n end
    end
  end
end

-- nlbwmon (flows_nlbwmon): per-host byte totals -> rates, for devices with no other rate source
local function nlbw_rates(t)
  local F = L.probes.flows
  if not F.host_bytes or F.NAME ~= "flows_nlbwmon" then return end
  local ok, cur = pcall(F.host_bytes, F)
  if not ok or type(cur) ~= "table" then return end
  local prev, dt, r = L.nlbw, L.nlbw_t and (t - L.nlbw_t) or 0, {}
  if prev and dt > 0 then
    for mac, b in pairs(cur) do
      local p = prev[mac]
      if p and b.rx_bytes >= p.rx_bytes and b.tx_bytes >= p.tx_bytes then   -- a new accounting period starts from 0
        r[mac] = { down = (b.rx_bytes - p.rx_bytes) * 8 / dt, up = (b.tx_bytes - p.tx_bytes) * 8 / dt }
      end
    end
  end
  L.nlbw, L.nlbw_t, L.nlbwrate = cur, t, r
end

-- the Channels page (wifienv.lua): radar heard is logged about once a minute (every 5 minutes when
-- idle) whatever the page is doing; <run>/channels.json is rebuilt at most once a minute, and only
-- while api.lua's op=channels keeps touching <run>/channels.want
local WENV = require "lookout.wifienv"
local WSRC = WENV.source(cfg)
local wenv_last = -1e9
local function wifi_env(t, tickn)
  if not WSRC or ONESHOT then return end
  local ctx = { cfg = cfg, now = math.floor(t) }
  local want = sys.stat(RUN .. "/channels.want")
  -- every minute while the page is open; every 15 s for 5 min after a change, to show it land
  local ch = sys.stat(RUN .. "/chan.last")
  local every = (ch and t - ch.mtime < WENV.CHANGE_S) and 15 or 60
  if want and t - want.mtime < 30 and t - wenv_last >= every then
    wenv_last = t
    local ok, doc = pcall(WENV.build, ctx, DATA, WSRC)
    if ok then writef(RUN .. "/channels.json", json.stringify(doc)) else io.stderr:write("lookout: channels: " .. tostring(doc) .. "\n") end
  elseif tickn % 30 == 5 then
    local ok, err = pcall(WENV.radar_tick, ctx, DATA, WSRC)
    if not ok then io.stderr:write("lookout: radar: " .. tostring(err) .. "\n") end
  end
end

-- Router or access point is decided at start (config.lua). When what can be seen says the other
-- mode on three checks in a row spanning 10 minutes or more (a cable moved, the box was
-- re-purposed; not a phone tethered for a moment), note it and start over; history is kept.
-- Nothing to see (no default route) changes nothing, and an explicit `option topology` is never
-- second-guessed. At most one such restart an hour: if the fresh start decides the old mode
-- again, the two would otherwise take turns for ever.
local topo_n, topo_t0 = 0, nil
-- what was seen when the settings loaded is remembered straight away, not at the first check
if not sys.replay and not ONESHOT and cfg.src.topology == "auto" and cfg.topology_seen then CONFIG.topology_remember(cfg, cfg.topology_seen) end
local function topology_watch(t)
  if sys.replay or ONESHOT or (cfg.src.topology ~= nil and cfg.src.topology ~= "auto") then return end
  local ev, gw, bw = CONFIG.topology_evidence(cfg, NP.read_topology and NP:topology() or nil)
  local cur = AP and "ap" or "router"
  -- a router that became a bridge, or the other way: the same mode, another way of counting
  if ev == "ap" and AP and (bw ~= nil) ~= BRIDGE then
    -- started before the modem had put its line in the bridge (nothing seen then, the mode
    -- remembered): start over once, quietly, rather than wait 10 minutes and log a change
    if bw and not cfg.topology_seen and not sys.stat(RUN .. "/topo.late") then
      writef(RUN .. "/topo.late", tostring(math.floor(t))); SETUPD.restart_wanted = true; return
    end
    ev = bw and "bridge" or "ap_routed"
  end
  if not ev then return end
  if ev == cur then
    topo_n, topo_t0 = 0, nil; CONFIG.topology_remember(cfg, ev)
    -- an access point that started before its main router (no address, no gateway yet) and can
    -- see both now: start over once, so the LAN and the main router are known
    if AP and gw and (not cfg.gateway or not cfg.lan_ip) and not sys.stat(RUN .. "/topo.late") then
      writef(RUN .. "/topo.late", tostring(math.floor(t))); SETUPD.restart_wanted = true
    end
    -- an access point whose own address changed (the main router was replaced, the LAN
    -- renumbered): the LAN it knows is the old one. Start over, at most once an hour.
    -- (only where the address was found, not given: a start with the same settings would
    -- read the same address again)
    local up = AP and (NP:topology() or {}).uplink or nil
    if up and up.ip4 and cfg.lan_ip and up.ip4 ~= cfg.lan_ip and (cfg.src or {}).lan_ip == "auto" then
      local last = sys.stat(RUN .. "/topo.addr")
      if not last or sys.time() - last.mtime >= 3600 then
        writef(RUN .. "/topo.addr", tostring(math.floor(t))); SETUPD.restart_wanted = true
      end
    end
    return
  end
  topo_n = topo_n + 1; topo_t0 = topo_t0 or t
  if topo_n < 3 or t - topo_t0 < 600 then return end
  local last = sys.stat(RUN .. "/topo.flip")
  if last and sys.time() - last.mtime < 3600 then return end
  writef(RUN .. "/topo.flip", tostring(math.floor(t)))
  if ev == "bridge" or ev == "ap_routed" then ev = "ap" end
  CONFIG.topology_remember(cfg, ev)
  E.event("router", "mode", bw and "This router now passes the internet through to another router (bridge mode). History from before is kept."
                         or ev == "ap" and "This router is now an access point: another router connects to the internet. History from before is kept."
                         or "This router now connects to the internet itself. History from before is kept.")
  SETUPD.restart_wanted = true
end

function L.devlat_poll(t)
  local txt = readf(RUN .. "/devlat.txt")
  if not txt then return end
  local m = L.devlat or {}
  for line in txt:gmatch("[^\n]+") do
    local k, ms = line:match("^(%S+)%s+([%d%.]+)$")
    local v = tonumber(ms)
    if k and v then
      if k == "LAN" then L.lat.lan = U.r2(v)
      else m[k] = U.r2(v) end
    end
  end
  L.devlat = m
  for mac in pairs(m) do
    if not (L.mac2ip and L.mac2ip[mac]) and not (L.here and L.here[mac]) then m[mac] = nil end
  end
end

function L.devlat_kick(t, live_, mac2ip)
  if sys.replay or ONESHOT or not live_ then return end
  if t - (L._lastdevlat or -1e9) < 10 then return end
  L._lastdevlat = t
  local targets = {}
  if cfg.lan_ip and cfg.lan_ip:match("^%d+%.%d+%.%d+%.%d+$") then
    targets[#targets + 1] = "LAN@" .. cfg.lan_ip
  end
  for mac, ip in pairs(mac2ip or {}) do
    if #targets >= 33 then break end
    if mac:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") and ip:match("^%d+%.%d+%.%d+%.%d+$") then
      targets[#targets + 1] = mac .. "@" .. ip
    end
  end
  if #targets == 0 then return end
  local out = RUN .. "/devlat.txt"
  local tmp = RUN .. "/devlat.tmp"
  local cmd = "(: > '" .. tmp .. "'; n=0; for item in " .. table.concat(targets, " ") .. "; do "
    .. "k=${item%%@*}; ip=${item#*@}; "
    .. "(ms=$(ping -c 1 -W 1 \"$ip\" 2>/dev/null | sed -n 's/.*time=\\([0-9.]*\\).*/\\1/p' | head -n1); [ -n \"$ms\" ] && printf '%s %s\\n' \"$k\" \"$ms\" >> '" .. tmp .. "') & "
    .. "n=$((n+1)); [ $((n % 8)) -eq 0 ] && wait; done; wait; mv -f '" .. tmp .. "' '" .. out .. "') </dev/null >/dev/null 2>&1 &"
  sys.exec(cmd)
end

function L.step_leases(t)
  local ip2name, dhcp_ip, dhcp_mac, arp_ip, v6, lease4 = {}, {}, {}, {}, {}, {}
  local dc = L.dhcp_cache or {}
  local ign = cfg.quirks.hostname_ignore
  for _, h in ipairs(HN:leases() or {}) do
    local hn = U.clean_name(h.hostname, ign)
    if hn then
      if h.source == "dnsmasq" or h.source == "odhcpd" or h.source == "static" then
        if h.mac then dhcp_mac[h.mac] = hn; dc[h.mac] = { n = hn, t = t } end
        if h.ip then if h.ip:find(":") then v6[h.ip] = hn else dhcp_ip[h.ip] = hn end end
      else
        if h.ip then if h.ip:find(":") then v6[h.ip] = v6[h.ip] or hn else arp_ip[h.ip] = hn end end
      end
    end
    if h.mac and h.ip and not h.ip:find(":") then lease4[h.mac] = h.ip end
  end
  for mac, e in pairs(dc) do
    if t - e.t > 86400 then dc[mac] = nil
    elseif not dhcp_mac[mac] then dhcp_mac[mac] = e.n end
  end
  L.dhcp_cache, L.dhcp_ip2name, L.dhcp_mac2name, L.arp_ip2name = dc, dhcp_ip, dhcp_mac, arp_ip
  for ip, n in pairs(arp_ip) do ip2name[ip] = n end
  for ip, n in pairs(dhcp_ip) do ip2name[ip] = n end
  L.lease4 = not AP and lease4 or nil
  L.leased = ip2name
  if AP then
    local all = {}
    for ip, n in pairs(ip2name) do all[ip] = n end
    for ip, n in pairs(SW.names(L.ip2mac)) do
      local cn = U.clean_name(n, ign)
      if cn and not all[ip] then all[ip] = cn; arp_ip[ip] = arp_ip[ip] or cn end
    end
    ip2name = all
  end
  L.ip2name, L.v6map = ip2name, v6
  if EVERY then
    L.lans = LANS.list((NP:topology() or {}).segments, cfg.lan)
    local nets = L.lans
    L.lanip = nets and function(ip) return LANS.find(nets, ip) ~= nil end or nil
  end
end

function L.step_ports(t, tickn)
  L.ports, L.portmeta = HN:ports(); nlbw_rates(t)
  if not AP and L.sw then pcall(L.sw.scan_arl, L.sw) end
  local spds = L.port_speeds or {}
  if L.ports and L.portmeta then
    local seenp = {}
    for _, port in pairs(L.ports) do
      if not seenp[port] and not (L.portmeta.wifi and L.portmeta.wifi[port]) then
        seenp[port] = true
        local s = tonumber((readf("/sys/class/net/" .. port .. "/speed") or ""):match("^(%d+)"))
        if s and s > 0 then spds[port] = s end
      end
    end
  end
  L.port_speeds = spds
  L.portseen = L.portseen or {}
  for mac in pairs(L.ports or {}) do L.portseen[mac] = t end
  if tickn % 300 == 1 then for mac, ts in pairs(L.portseen) do if t - ts > 86400 then L.portseen[mac] = nil end end end
end

local function step()
  local t = now()
  local dt = t - L.prev.t
  local live_ = ONESHOT or viewing()
  L.live_now = live_
  L.tickn = L.tickn + 1
  local tickn = L.tickn
  Days.roll()

  if tickn % 30 == 1 or (live_ and tickn % 10 == 1) then L.step_leases(t) end
  -- after a reboot or Wi-Fi restart one radio can come up later than the collector; re-check every 3 cycles until both are there
  if tickn % 30 == 1 or #L.rad == 0 or (#L.rad < 2 and tickn % 3 == 0) then
    L.rad = WIFI:radios() or {}
    L.isp_peer = first_hop() or L.isp_peer
    if tickn % 30 == 1 then local w = NP:topology().wan; pcall(G.sethome, w); pcall(L.find_isp, w); L.wan_phys = type(w) == "table" and w.phys_ifname or nil end
  end
  -- bridge forwarding table (hosts_fdb): read on live cycles and every 5 idle cycles so port
  -- ownership and incomplete-ARP checks see fresh FDB state.
  if live_ or tickn % 5 == 1 then L.step_ports(t, tickn) end
  local mac2ip, ip2mac, mac2dev = {}, {}, {}
  local nets, netof, per, other = EVERY and L.lans, {}, {}, {}
  local prev_st = L.prev and L.prev.st or {}
  for _, n in ipairs(HN:neighbours({ family = 4 }) or {}) do
    local inc = n.state == "incomplete" or n.state == "failed"
    local active_inc = inc and ((L.ports and L.ports[n.mac]) or prev_st[n.mac])
    if n.ifname == cfg.lan and n.ip:match(LAN4) and (not inc or (not AP and active_inc)) then
      mac2ip[n.mac] = n.ip; ip2mac[n.ip] = n.mac; mac2dev[n.mac] = n.ifname
    elseif nets then
      -- another network this router serves (a guest bridge, a VLAN): an entry the kernel
      -- confirmed, inside that network's subnet (taken after the main LAN's, below)
      local g = nets.byif[n.ifname]
      if g and not g.main and not inc and LANS.inside(g, n.ip) then other[#other + 1] = { n, g } end
    end
  end
  if nets then
    -- At most PER_NET per network, the devices kept last time first (the kernel's table order
    -- changes: the same devices stay listed). A device with addresses on several networks is
    -- listed with the main LAN's, else with the one kept last time, else the first one read.
    local was = L.netof or {}
    for pass = 1, 2 do
      for _, e in ipairs(other) do
        local n, g = e[1], e[2]
        if (pass == 2 or was[n.mac] == g.id) and not mac2ip[n.mac] and not ip2mac[n.ip] and (per[g] or 0) < LANS.PER_NET then
          per[g] = (per[g] or 0) + 1
          mac2ip[n.mac] = n.ip; ip2mac[n.ip] = n.mac; netof[n.mac] = g.id; mac2dev[n.mac] = n.ifname
        end
      end
    end
    -- A device whose IPv4 entry has gone while its IPv6 neighbour stays (read at the last
    -- connection scan) keeps its IPv4 address as its key for HOLD4 seconds: its connections,
    -- lookups and rates stay under one key instead of moving to its MAC and back.
    local held, seen6 = L.held4 or {}, L.v6macs or {}
    for mac, ip in pairs(mac2ip) do
      local h = held[mac]   -- (updated in place: no new table per device per tick)
      if h then h.ip, h.t, h.net = ip, t, netof[mac] else held[mac] = { ip = ip, t = t, net = netof[mac] } end
    end
    for mac, h in pairs(held) do
      if t - h.t > HOLD4 then held[mac] = nil
      elseif not mac2ip[mac] and seen6[mac] and not ip2mac[h.ip] then
        mac2ip[mac] = h.ip; ip2mac[h.ip] = mac; netof[mac] = h.net
      end
    end
    L.held4 = held
  end
  L.mac2ip, L.ip2mac, L.mac2dev = mac2ip, ip2mac, mac2dev
  -- the network each device on another network is on (normalize.lua: devices[].segment)
  if nets then L.netof = netof end
  -- access point: the main router's MAC (it is in the neighbour table: this box pings it) and
  -- the bridge port it sits behind, which is the uplink port
  if AP then
    local u = L.uplink
    u.gateway = L.isp_peer or u.gateway
    u.mac = u.gateway and ip2mac[u.gateway] or u.mac
    if not cfg.uplink_port then u.port = (u.mac and L.ports and L.ports[u.mac]) or u.port end
  end
  local v6dev = LANS.v6_by_name(L.v6map, L.ip2name, full6)

  local nd = NP:counters() or {}
  local st = WIFI:stations() or {}
  if L.wifi_live then pcall(L.wifi_live, st) end
  -- access point: the devices seen here (on its Wi-Fi, in the bridge's table) with no address
  -- yet are asked for (analytics/sweep); a router knows them from its own leases
  if AP then
    local tp = NP:topology() or {}
    local up = tp.uplink or {}
    -- which of them to ask about, before the addresses found earlier are filled in
    local missing = SW.missing({ t = t, stations = st, ports = L.ports, meta = L.portmeta, rad = L.rad, segments = tp.segments, lan = cfg.lan, mac2ip = mac2ip })
    local present = {}
    for mac in pairs(st) do present[mac] = true end
    for mac in pairs(L.ports or {}) do present[mac] = true end
    SW.fill(t, mac2ip, ip2mac, present)
    -- names: the main router first, then a DNS server the uplink was given (a LAN whose names
    -- another box keeps)
    local servers = {}
    if L.uplink.gateway then servers[1] = L.uplink.gateway end
    for _, d in ipairs(type(up.dns) == "table" and up.dns or {}) do
      if #servers < 2 and type(d) == "string" and d:match("^%d+%.%d+%.%d+%.%d+$") and d ~= servers[1] and CONFIG.private(d) then servers[#servers + 1] = d end
    end
    local ok, new = pcall(SW.tick, t, missing, ip2mac, servers, L.leased, up.ip4)
    -- names that just arrived show now, not at the next reading of the leases
    if ok and new then for ip, n in pairs(SW.names(ip2mac)) do if not (L.leased or {})[ip] then L.ip2name[ip] = n end end end
  end
  local smp = SP:sample() or {}
  local ctot, cidle = smp.cpu_total or 0, smp.cpu_idle or 0
  local mt, ma = (smp.mem_total or 0) / 1024, (smp.mem_avail or 0) / 1024

  -- WAN + Wi-Fi totals
  local prev = L.prev
  local wc = WAN and nd[WAN]
  local wan = { rx = wc and wc.rx_bytes or 0, tx = wc and wc.tx_bytes or 0 }
  -- hardware flow offloading: the WAN port's own counters (the kernel's miss offloaded traffic;
  -- they include the Ethernet and PPPoE headers, a percent or two). A change of source skips one
  -- sample (prev.wan.src)
  if not AP and cfg.wan_port and L.sw then
    local ok, sw_wan = pcall(L.sw.sample_wan, L.sw)
    if ok and sw_wan then wan = sw_wan end
  elseif not AP and L.wan_phys and NP.hw_bytes then
    local ok, hw = pcall(NP.hw_bytes, NP, L.wan_phys)
    if ok and hw then wan = { rx = hw.rx, tx = hw.tx, src = "hw:" .. L.wan_phys } end
  end
  local wl = 0; for _, i in ipairs(cfg.wifi or {}) do wl = wl + (nd[i] and nd[i].tx_bytes or 0) end
  if AP then
    -- the uplink port: received = from the main router = down. Without a known port, the Wi-Fi
    -- interfaces the other way round (sent = toward the devices = down): Wi-Fi traffic only
    local u = L.uplink
    local c = u.port and nd[u.port]
    if c then wan = { rx = c.rx_bytes or 0, tx = c.tx_bytes or 0, src = "port:" .. u.port }; u.counted = "port"
    else
      local rx, tx, any = 0, 0, false
      for _, i in ipairs(cfg.wifi or {}) do local w = nd[i]; if w then any = true; rx = rx + (w.tx_bytes or 0); tx = tx + (w.rx_bytes or 0) end end
      wan = { rx = rx, tx = tx, src = "wifi" }; u.counted = any and "wifi" or nil
    end
  end
  -- per-port rates for wired devices: a port with exactly one MAC behind it is that device
  -- (tx at the port = toward the device = down)
  local prates, pcount = {}, nil
  if L.ports then
    local per = {}
    for _, port in pairs(L.ports) do per[port] = (per[port] or 0) + 1 end
    pcount = {}
    for port, n in pairs(per) do
      local c = nd[port]
      if c then
        pcount[port] = { rx = c.rx_bytes or 0, tx = c.tx_bytes or 0 }
        local p = prev.ports and prev.ports[port]
        if n == 1 and p and dt > 0 then
          prates[port] = { down = math.max(0, pcount[port].tx - p.tx) * 8 / dt, up = math.max(0, pcount[port].rx - p.rx) * 8 / dt }
        end
      end
    end
  end
  local drx, dtx, dwl = 0, 0, 0
  -- (an access point that just found its uplink port starts counting there: no difference
  -- between two different counters)
  if prev.wan and dt > 0 and prev.wan.src == wan.src then
    if wan.wrap32 then
      local SWM = require("lookout.switch")
      local is64 = L.sw and L.sw.is64 or false
      drx = SWM.delta(wan.rx, prev.wan.rx, dt, is64); dtx = SWM.delta(wan.tx, prev.wan.tx, dt, is64)
    else
      drx = math.max(0, wan.rx - prev.wan.rx); dtx = math.max(0, wan.tx - prev.wan.tx)
    end
    dwl = math.max(0, wl - (prev.wl or wl))
    P.today.rx = P.today.rx + drx; P.today.tx = P.today.tx + dtx
    if not AP then COV.wan(drx + dtx) end
  end
  I.tick(t, nd)
  local down_bps = dt > 0 and drx * 8 / dt or 0
  local up_bps = dt > 0 and dtx * 8 / dt or 0
  U.ring(live.spark, U.r1(down_bps / 1e6), 60)

  H.tick(t, drx, dtx, dwl, ct.count)

  -- conntrack + DNS
  local private_dns = next(L.privacy) ~= nil
  if not private_dns then DNS.read() end
  if t - lastct >= (live_ and 10 or 30) then
    lastct = t
    -- phones, Macs and TVs use several rotating IPv6 addresses that aren't in /etc/hosts;
    -- the neighbour table maps each one to a MAC, and the MAC to the device's IPv4 address
    local nb = {}
    if EVERY and L.lans then
      -- every network, in one read: a device with no IPv4 address is keyed by its MAC
      -- (lans.key), so its IPv6 connections and lookups still find it; at most V6ONLY of them
      -- (the ones kept last time first: the same devices stay listed whatever the table's order)
      local v6only, k6, n6, byif, was, macs = {}, {}, 0, L.lans.byif, L.v6only or {}, {}
      local live6 = {}
      for _, x in ipairs(HN:neighbours({ family = 6 }) or {}) do
        local g = byif[x.ifname]
        local stale_ll = x.ip and x.ip:match("^fe80:") and x.state ~= "reachable"
        local live_mac = mac2ip[x.mac] or (L.ports and L.ports[x.mac]) or (L.prev and L.prev.st and L.prev.st[x.mac])
        if g and x.state ~= "failed" and x.state ~= "incomplete" and x.mac and (live_mac or not stale_ll) then
          live6[#live6 + 1] = { x, g }; macs[x.mac] = true
        end
      end
      for pass = 1, 2 do
        for _, e in ipairs(live6) do
          local x, g = e[1], e[2]
          local a, m = x.ip, x.mac
          local key = mac2ip[m]
          if not key and (pass == 2 or was[m]) and (v6only[m] or n6 < LANS.V6ONLY) then
            if not v6only[m] then n6 = n6 + 1; v6only[m] = g.id end
            key = m
          end
          if key then local f = full6(a); v6dev[f] = key; k6[f] = key; nb[a] = key end
        end
      end
      L.v6only, L.v6key, L.v6macs = v6only, k6, macs
    else
      for _, x in ipairs(HN:neighbours({ family = 6, ifname = cfg.lan }) or {}) do
        local a, m = x.ip, x.mac
        if mac2ip[m] then v6dev[full6(a)] = mac2ip[m]; nb[a] = mac2ip[m] end
      end
    end
    L.v6nb = nb
    if private_dns then DNS.read() end
    -- an access point's connection table holds only its own connections: not scanned, not mapped
    if not AP then US.scan(v6dev) end
    if COV.after_scan(t) then apply_coverage() end
    if not AP then flow_bytes(t) end
    I.screen(t); if not AP then G.step(t) end
  elseif private_dns then DNS.read() end
  pcall(GP.probe, t)   -- every tick; paces itself (one server per 5 s, only while the map is open)
  if tickn % 300 == 0 then DNS.decay() end
  if tickn % 3 == 1 and not AP then AB.tick(t) end
  wifi_env(t, tickn)
  -- the other lookouts on this network (peers.lua): listen, answer, announce. Only on the LAN
  -- networks; where a profile names the interfaces (no netifd) that is the one LAN it names.
  -- (the topology is asked for only when the networks are looked at again, twice a minute)
  do local ok, err = pcall(PE.tick, t, function() return NP.read_topology and NP:topology() or nil end); if not ok then io.stderr:write("lookout: peers: " .. tostring(err) .. "\n") end end
  -- the access points the owner named: one ping each when due, in the background (nodes.lua)
  local lk_ = PE.list(t)   -- (once a tick: the pings and the state document see the same list)
  do local ok, err = pcall(function() NODES.tick(t, live_, lk_) end); if not ok then io.stderr:write("lookout: access points: " .. tostring(err) .. "\n") end end
  -- the connected ones: a poll of their station lists when due, in the background (apfeed.lua, ap-poll.lua)
  do local ok, err = pcall(function() APF.tick(t, live_, NODES.ubus_list(lk_)) end); if not ok then io.stderr:write("lookout: access point lists: " .. tostring(err) .. "\n") end end
  -- every 2 min (30 s while watched); keep ISP gateway & active LAN hop latency live every 10-15 s while watched
  if t - lastping >= I.pingevery(live_) then lastping = t
    local inet = not L.bridge or L.routed
    if inet then lat.cf = NP:ping("1.1.1.1"); lat.g = NP:ping("8.8.8.8") end
    if L.isp_peer then lat.isp = NP:ping(L.isp_peer); L._lastisp = t end
    -- a bridge with no way out: nothing beyond the LAN to time, and no lost pings to count. This
    -- box running is what closes a restart's outage (not a ping).
    if inet then I.ping(t, lat.cf, lat.g, lat.isp) else I.up(t) end
  elseif live_ and L.isp_peer and t - (L._lastisp or -1e9) >= 10 then
    L._lastisp = t
    lat.isp = NP:ping(L.isp_peer) or lat.isp
  end
  L.devlat_poll(t)
  L.devlat_kick(t, live_, mac2ip)

  live.wanup = up_bps
  -- the stations of the connected access points join this router's own, one owner each (apfeed.lua)
  do local ok, m = pcall(APF.merge, nil, st, { mac2ip = mac2ip, v6only = L.v6only, now = t }); if ok then st = m else io.stderr:write("lookout: access point lists: " .. tostring(m) .. "\n") end end
  if APF.take_wifi_bytes then H.add_wifi(APF.take_wifi_bytes()) end
  pcall(APF.lease_fill, st, mac2ip, ip2mac, L.lease4)   -- a quiet device on an access point: its address from its lease
  local ports_eff = L.ports
  if not AP and L.sw then
    local ap_macs = {}
    for _, x in ipairs(NODES.ubus_list(lk_) or {}) do
      local m = x.addr and ip2mac[x.addr]
      if m then ap_macs[m] = true end
    end
    local ok, sp = pcall(L.sw.step_lan, L.sw, dt, L.ports, st, prates, ap_macs)
    if ok and sp then ports_eff = sp end
  end
  local devs, offline, apps, retryhist = DV.step(t, dt, st, ports_eff, prates, COV.good())
  L.here = st   -- the devices connected now (devices[]; the VPN Health count)
  local cpu_pct, up_s = RT.step(st, ctot, cidle, mt, ma, smp.uptime)
  if L.perf_tick then local ok, err = pcall(L.perf_tick, t); if not ok then io.stderr:write("lookout: performance: " .. tostring(err) .. "\n") end end
  if L.feed.on then L.feed.step(t, tickn, st, smp) end

  -- nobody looking: skip building state.json (shell-outs + a big JSON encode)
  if live_ then
    do local ok, err = pcall(L.fwd_step, t); if not ok then io.stderr:write("lookout: port forwards: " .. tostring(err) .. "\n") end end
    local lk = lk_
    local state = N.build(L, { t = t, interval_s = live_ and TICK or IDLE, up_s = up_s, cpu_pct = cpu_pct, sample = smp,
                               down_bps = down_bps, up_bps = up_bps, devs = devs, offline = offline, apps = apps,
                               retryhist = retryhist, sync_state = sync_state, stations = st,
                               topo = NP:topology(), dns_status = L.probes.dns:status(), uplink = L.uplink,
                               ports = ports_eff, portmeta = L.portmeta, portseen = L.portseen, port_rates = prates,
                               feeding = L.feed.doc(), lookouts = lk, nodes = (function() local ok, n = pcall(NODES.list, t, lk); return ok and n or nil end)(), lookouts_more = PE.more(t), lookouts_unlisted = PE.unlisted(t), lookouts_missing = PE.missing() })
    if ONESHOT then
      if prev.st then io.write(json.stringify(state)); if Q.SYNC then tail_step(t, devs) end; return true end
    else
      writef(RUN .. "/state.json", json.stringify(state))
      if not sys.replay then
        local evs = state.events
        if type(evs) == "table" and #evs > 0 then
          local first, last = evs[1], evs[#evs]
          local evrev = tostring(#evs) .. "-" .. tostring(type(first) == "table" and first[1] or 0) .. "-"
            .. tostring(type(last) == "table" and last[1] or 0) .. "-" .. tostring(type(last) == "table" and last[3] or "") .. "-"
            .. tostring(type(last) == "table" and type(last[4]) == "string" and #last[4] or 0)
          state.events = nil
          writef(RUN .. "/state-slim.json", json.stringify(state))
          writef(RUN .. "/state.ev", evrev)
          state.events = evs
        else
          sys.remove(RUN .. "/state.ev")
        end
      end
    end
  end
  L.prev = { t = t, wan = { rx = wan.rx, tx = wan.tx, src = wan.src }, wl = wl, st = st, ctot = ctot, cidle = cidle, ports = pcount }

  tail_step(t, devs)
  if not ONESHOT then guard(t); ST.budget_tick(t, E.event) end
  I.save(t, live_)
  if t - lastdoc >= 300 then lastdoc = t; run_doctor() end
  if tickn % 30 == 7 then topology_watch(t) end
end

local function warn(what, err) io.stderr:write("lookout: " .. what .. tostring(err) .. "\n") end

-- remote access (remote/handlers.lua): its spool handlers join the others below; the tick keeps
-- the remote-access Health items and the tunnel's daily check (not in one-shot or replay mode)
local REMOTE
HEALTH.register("remote", function() return REMOTE and REMOTE.health or {} end)
local function remote_tick()
  if not REMOTE then return end
  local ok, err = pcall(REMOTE.tick, now())
  if not ok then warn("remote: ", err) end
end

-- Is a newer lookout out (update.lua): `lookout update check` in the background, 10 to 20 min
-- after start, then every 6 hours (an hour after a failure), while features.update_check is not '0'.
-- At start, the notes of a release this install now runs move to "what changed" (update.adopt).
-- Not in one-shot or replay mode.
local UPD = { at = 0 }
local function update_start()
  if sys.replay or ONESHOT then return end
  local U = require "lookout.update"
  local v = readf(BASE .. "/VERSION")
  local doc, changed = U.adopt(loadjson(RUN .. "/update.json", nil), v and v:gsub("%s+$", "") or "dev")
  if changed then writef(RUN .. "/update.json", json.stringify(doc)) end
  -- an "Update now" whose runner is gone (killed, or the router rebooted) is finished as stopped
  pcall(function()
    local UI = require "lookout.update_install"
    UI.finalize(require("lookout.remote.common").env({ sys = sys, cfg = cfg, base = BASE, run = RUN }))
  end)
end
local function update_tick(t)
  if sys.replay or ONESHOT or t - UPD.at < 60 then return end
  UPD.at = t
  local U, wall = require "lookout.update", sys.time()
  if not U.ver(readf(BASE .. "/VERSION")) or wall < U.SANE then return end   -- a development copy; no NTP time yet
  -- the first check: 10 to 20 min after the clock is set (routers that come back together after
  -- a power cut don't all ask at once)
  if not UPD.first then UPD.first = wall + U.first_delay(wall + sys.getpid()) end
  -- at most one start an hour, whatever update.json says (a check that could not write it)
  if UPD.started and wall - UPD.started < U.RETRY and wall >= UPD.started then return end
  if not U.due(loadjson(RUN .. "/update.json", nil), wall, UPD.first) then return end
  local ok, f = pcall(CONFIG.read_features, BASE)
  if ok and f.update_check == false then return end
  UPD.started = wall
  sys.exec(SCRIPTENV .. "LOOKOUT_BASE='" .. BASE .. "' lua '" .. BASE .. "/cli.lua' update check </dev/null >/dev/null 2>&1 &")
end

-- reload names/blocks and the Settings switches (api.lua op=features) when the API touches them
local function reload()
  -- `lookout geo update` installed a new location database
  if readf(RUN .. "/geo.reload") then
    sys.remove(RUN .. "/geo.reload"); local ok, err = pcall(G.geoinit); if not ok then warn("geo: ", err) end
    local w = NP:topology().wan; pcall(G.sethome, w); pcall(isp_auto, w)   -- the new table can name the home country and provider
  end
  -- Settings → Cloud sync or `lookout sync` changed the destinations
  if readf(RUN .. "/sync.reload") then sys.remove(RUN .. "/sync.reload"); local ok, err = pcall(Q.reload, L); if not ok then warn("sync: ", err) end end
  if readf(RUN .. "/reload") then
    sys.remove(RUN .. "/reload")
    L.names = load_checked(DATA .. "/names.json", "names", L.names)
    L.blocked = load_checked(DATA .. "/blocked.json", "blocked", L.blocked)
    pcall(PE.reload)   -- the other lookouts the owner confirmed: apply what op=peer_confirm asked for
    pcall(NODES.reload)   -- the access points the owner named (op=ap_add, ap_rename, ap_remove)
    pcall(AB.reload)      -- re-read DNS upstream provider right after op=dns_provider
    pcall(feed_check)     -- paired with the main router, or not any more (op=feed_pair, feed_unpair)
    do local okv, errv = pcall(L.vpn_load); if not okv then warn("vpn: ", errv) end end   -- op=vpn_device, vpn_conn, a connection added or removed
    local ok, f = pcall(CONFIG.read_features, BASE)
    if ok and f.per_device_domains ~= nil and f.per_device_domains ~= N.truthy(cfg.per_device_domains) then
      cfg.per_device_domains = f.per_device_domains; cfg.src.per_device_domains = "api"
      L.perdom = f.per_device_domains
      if not sys.replay then writef(RUN .. "/config.json", json.stringify(CONFIG.public(cfg))) end
    end
  end
end

---------------------------------------------------------------- start
-- vendor modules get the shared state once; they may add events and status (ssh guard)
for _, v in ipairs(VENDOR) do
  if v.init then v.init({ cfg = cfg, P = P, status = L.rsys, event = E.event, save_hist = function() writef(DATA .. "/hist.json", json.stringify(P)) end }) end
end

if ONESHOT then
  step(); sleep(TICK); step()
  if Q.SYNC then Q.flush() end
  return
end

local PIDF = RUN .. "/collector.pid"
local op = tonumber(readf(PIDF) or "")
-- another collector is running (not this one: start.sh writes the pid of the one it starts)
if op and op ~= sys.getpid() and sys.kill(op, 0) then return end
writef(PIDF, tostring(sys.getpid()))
-- names learned before a restart (kept in RAM only), so long-running streams keep their app
do local o = loadjson(RUN .. "/ipdom.json", nil); if type(o) == "table" then dns.old = o end; sys.remove(RUN .. "/ipdom.json") end
DNS.seed()
do local ok, err = pcall(RB.check); if not ok then warn("reboot log: ", err) end end
do local ok, err = pcall(G.geoinit); if not ok then warn("geo: ", err) end; local w = NP:topology().wan; pcall(G.sethome, w); pcall(isp_auto, w); L.wan_phys = type(w) == "table" and w.phys_ifname or nil end
do local ok, err = pcall(GP.hintsinit); if ok then ok, err = pcall(GP.prload) end; if not ok then warn("geohints: ", err) end end
do local ok, err = pcall(I.boot); if not ok then warn("insights boot: ", err) end end
do local ok, err = pcall(update_start); if not ok then warn("update: ", err) end end

-- the command spool (spool.lua, plan 10): every feature's root actions (commands.lua: the
-- dashboard's, cloud sync's, the setup wizard's steps, remote access's), queued by api.lua when it
-- runs unprivileged (package install). A name two features claim stops the merge (a code bug).
-- (not in replay: the golden traces stay as they were)
local SPOOL = require "lookout.spool"
local SPATHS, HANDLERS, START
if not sys.replay then
  SPATHS = SETUPD.paths(cfg)
  -- the slow ones (spec.background: cloud sync's network calls, setup's steps) run in command-job.lua
  START = SPOOL.starter({ run = RUN, base = BASE, scriptenv = SCRIPTENV })
  -- remote access: long work starts as remote-job.lua in the background; its tick needs the same object
  local okR, r = pcall(function() return require("lookout.remote.handlers").new({ cfg = cfg, base = BASE, data = DATA, run = RUN, scriptenv = SCRIPTENV }) end)
  if okR then REMOTE = r else warn("remote: ", r) end
  local okH, H, errs = pcall(require("lookout.commands").handlers,
    { cfg = cfg, base = BASE, data = DATA, run = RUN, scriptenv = SCRIPTENV, probe = function(dom) return PR[dom] end, collector = L,
      refresh = run_doctor, report = function() return L.report or {} end, probes = function() return L.probes or {} end },
    { ["lookout.remote.handlers"] = REMOTE and REMOTE.handlers or {} })
  if okH then HANDLERS = H; for _, e in ipairs(errs) do warn("commands: ", e) end else HANDLERS = {}; warn("commands: ", H) end
  if not sys.lstat(RUN .. "/" .. SPOOL.CMD) then sys.mkdir(RUN .. "/" .. SPOOL.CMD) end
end

local loops = 0
while true do
  local ok, err = pcall(step)
  if not ok then warn("", err) end
  for _, v in ipairs(VENDOR) do
    if v.tick then ok, err = pcall(v.tick, now()); if not ok then warn((v.name or "vendor") .. ": ", err) end end
  end
  -- the spool before reload(): a rename or block queued from the dashboard shows in this cycle
  if not sys.replay then
    ok, err = pcall(SPOOL.process, RUN, HANDLERS, { start = START }); if not ok then warn("spool: ", err) end
    SETUPD.restart_asked(SPATHS)
  end
  remote_tick()
  if L.vpn then local okv, errv = pcall(L.vpn.tick, L.vpn, now(), L.tickn); if not okv then warn("vpn: ", errv) end end
  do local ok2, err2 = pcall(update_tick, now()); if not ok2 then warn("update: ", err2) end end
  reload()
  if not sys.replay then
    ok, err = pcall(SETUPD.due, SPATHS, L.probes, sys.time()); if not ok then warn("scheduled: ", err) end
  end
  loops = loops + 1
  if loops % 12 == 0 then collectgarbage("step", 200) end
  -- clean stop (stop.sh touches this, or LOOKOUT_TICKS cycles are done): save history and
  -- queued rows, then exit
  if readf(RUN .. "/stop") or (cfg.ticks and loops >= cfg.ticks) or SETUPD.restart_wanted or L.reset_restart then
    sys.remove(RUN .. "/stop")
    if not L.skip_save_on_restart then
      writef(DATA .. "/hist.json", json.stringify(P)); Days.save(); I.save(now(), false, true)
      if L.perf_save then pcall(L.perf_save) end   -- the Performance page's last minutes
      if not ONESHOT then local m = {}; for k, v in pairs(dns.old) do m[k] = v end; for k, v in pairs(dns.ip2dom) do m[k] = v end; writef(RUN .. "/ipdom.json", json.stringify(m)) end
      if not ONESHOT and I.q.floor then pcall(GP.prsave, DATA .. "/geoprobe.txt") end
      Q.stop()   -- rows still pending: one last batch for every sink, senders started
      pcall(PE.stop)   -- no hello from a collector that is not running
      pcall(ST.snapshot, now(), true)
    else
      pcall(PE.stop)
    end
    sys.remove(PIDF)
    if SETUPD.restart_wanted or L.reset_restart then restart_self() end   -- "Run setup again" / reset_all finished: start over with the new settings
    break
  end
  if viewing() then
    local ww = not sys.replay and sys.stat(RUN .. "/wifi.want")
    if ww and sys.time() - ww.mtime < 15 and TICK >= 2 then
      sleep(1); pcall(function() L.wifi_live(WIFI:stations() or {}) end); sleep(TICK - 1)
    else sleep(TICK) end
  else for _ = 1, IDLE do sleep(1); pcall(PE.pump, now()); if viewing() or sys.stat(RUN .. "/stop") then break end end end  -- wake within 1 s when someone opens it or a stop is asked (stop waits 8 s, a cycle is 10); another lookout's question is answered within that second too
end
