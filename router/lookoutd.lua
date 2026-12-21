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
  -- Boot loads many short-lived probes. Start the next incremental GC
  -- cycle promptly, then restore the steady-state pause after the first tick.
  -- Strip debug metadata from loaded Lua modules in RAM (~35% code heap savings, zero flash cost).
  if not sys.replay then
    require("lookout.strip").install()
    collectgarbage("setpause", 102)
  end
  cfg = require("lookout.config").load({ base = base })
  if cfg.run_dir ~= run then sys.add_own("RUN", cfg.run_dir) end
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

local HEALTH = require "lookout.health"
-- setupd (+ setup + dns_provider + setupcode: ~540 kB) is lazy-loaded only when setup is
-- incomplete, a setup health item fires, a scheduled restart exists, or a setup command arrives.
local restart_wanted = false
local function setupd() return require "lookout.setupd" end
local function need_restart()
  local sd = package.loaded["lookout.setupd"]
  return restart_wanted or (sd and sd.restart_wanted) or false
end
local function setup_paths(c)
  local C = require "lookout.config"
  local key = C.key_path(c)
  local keydir = key:match("^(.*)/[^/]+$") or c.data_dir
  local run = c.run_dir
  local wg
  if require("lookout.settings").load(nil).src == "uci" then
    wg = ("\n" .. (sys.readf("/etc/group") or "")):find("\nlookout:", 1, true) and "lookout" or nil
  end
  return { dir = run .. "/setup", inventory = run .. "/setup/inventory.json", sched = keydir .. "/scheduled.json",
           baseline = keydir .. "/baseline.json", backup = keydir .. "/backup", key = key, web_group = wg }
end
local SPATHS
local MIGRATED
if not sys.replay and not cfg.oneshot then
  local p = setup_paths(cfg)
  local ok, r = pcall(require("lookout.migrate").run, cfg.base, { data_dir = cfg.data_dir, key_file = cfg.key_file, backup_dir = p.backup, web_group = p.web_group, cfg = cfg })
  MIGRATED = ok and r or { status = "failed", why = tostring(r) }
  if MIGRATED.status == "failed" then io.stderr:write("lookout: settings migration failed: " .. tostring(MIGRATED.why) .. "\n") end
  for _, n in ipairs(MIGRATED.notes or {}) do io.stderr:write("lookout: settings: " .. n .. "\n") end
  if not require("lookout.config").setup_complete(cfg) then
    local res = setupd().serve({ cfg = cfg, base = cfg.base, run = cfg.run_dir, ticks = cfg.ticks, doctor = function()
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
local function viewing() local mt = sys.mtime(VIEWF); return mt ~= nil and sys.time() - mt < 30 end

sys.mkdir(RUN, DATA)
if not sys.replay and not ONESHOT then writef(RUN .. "/config.json", json.stringify(require("lookout.config").public(cfg))) end

---------------------------------------------------------------- modules
local U    = require "lookout.util"
local Q    = require "lookout.sync.queue"
-- apfeed (+ aps + aplive + roaming + feedc: ~711 kB) is lazy-loaded only when access points
-- share station lists, saved roaming history exists, or <run>/ap has state. A lightweight
-- proxy stands in package.loaded["lookout.apfeed"] (and aplive) until then so normalize.lua
-- and nodes.lua do not pull the stack into RAM on single-router installs.
local APF
do
  local real, init_L
  local function load_real()
    if real then return real end
    package.loaded["lookout.apfeed"] = nil
    if package.loaded["lookout.aplive"] and package.loaded["lookout.aplive"]._lazy then
      package.loaded["lookout.aplive"] = nil
    end
    real = require "lookout.apfeed"
    if init_L then real.init(init_L) end
    return real
  end
  local aplive_stub = { _lazy = true }
  function aplive_stub.left(mac, last_seen)
    local r = package.loaded["lookout.aplive"]
    if r and r ~= aplive_stub then return r.left(mac, last_seen) end
    return nil
  end
  function aplive_stub.leave_text(mac)
    local r = package.loaded["lookout.aplive"]
    if r and r ~= aplive_stub then return r.leave_text(mac) end
    return nil
  end
  setmetatable(aplive_stub, { __index = function(_, k)
    local r = package.loaded["lookout.aplive"]
    if not r or r == aplive_stub then
      package.loaded["lookout.aplive"] = nil
      r = require("lookout.aplive")
    end
    return r[k]
  end })
  if not package.loaded["lookout.aplive"] then package.loaded["lookout.aplive"] = aplive_stub end

  APF = { _lazy = true }
  function APF.init(L_)
    init_L = L_
    if real then return real.init(L_) end
    local p = L_ and L_.P
    local has_roam = type(p) == "table" and (
      (type(p.roam) == "table" and ((type(p.roam.dev) == "table" and next(p.roam.dev) ~= nil) or (type(p.roam.nodes) == "table" and next(p.roam.nodes) ~= nil)))
      or (type(p.roaming) == "table" and next(p.roaming) ~= nil)
    )
    local has_apdir = false
    if not has_roam and not sys.replay and not ONESHOT and not AP then
      local ok, names = pcall(sys.ls, RUN .. "/ap")
      has_apdir = ok and type(names) == "table" and #names > 0
    end
    if has_roam or has_apdir then load_real() end
  end
  function APF.tick(t, live_, list)
    if real then return real.tick(t, live_, list) end
    if type(list) == "table" and #list > 0 then return load_real().tick(t, live_, list) end
  end
  function APF.merge(up, st, ctx)
    if real then return real.merge(up, st, ctx) end
    return st
  end
  function APF.lease_fill(st, mac2ip, ip2mac, lease4)
    if real then return real.lease_fill(st, mac2ip, ip2mac, lease4) end
  end
  function APF.take_wifi_bytes()
    if real then return real.take_wifi_bytes() end
    return 0
  end
  function APF.radios(st)
    if real then return real.radios(st) end
    return {}
  end
  function APF.roaming(t)
    if real then return real.roaming(t) end
    return nil
  end
  function APF.roams(mac)
    if real then return real.roams(mac) end
    return nil
  end
  function APF.roam_sig(mac)
    if real then return real.roam_sig(mac) end
    return nil
  end
  function APF.roams_today(mac)
    if real then return real.roams_today(mac) end
    return nil
  end
  function APF.uplinks()
    if real then return real.uplinks() end
    return {}
  end
  function APF.own()
    if real then return real.own() end
    return {}
  end
  function APF.node(id, t)
    if real then return real.node(id, t) end
    return nil
  end
  function APF.feed_ok(id)
    if real then return real.feed_ok(id) end
    return false
  end
  function APF.health()
    if real then return real.health() end
    return {}
  end
  setmetatable(APF, { __index = function(_, k) return load_real()[k] end })
  if not package.loaded["lookout.apfeed"] then package.loaded["lookout.apfeed"] = APF end
end
local FD   = (AP and not sys.replay and not ONESHOT) and require("lookout.feeder") or nil
local fields = require "lookout.device_fields"

local ST   = require "lookout.store"
local COV  = require "lookout.analytics.coverage"
local LANS = require "lookout.lans"
-- State shared by the modules. Fields that are replaced (not just changed) during a run live
-- here, so every module sees the current table: names/blocked (reload), the address maps
-- (every cycle), rad, prev, tickn.
local L = { cfg = cfg, SCRIPTENV = SCRIPTENV, vcall = vcall, VENDOR = VENDOR, perdom = fields.truthy(cfg.per_device_domains), bridge = BRIDGE }
-- the doctor picks one probe per domain (plan section 4) and says what this router can report;
-- caps in the state document is its report reduced (caps.lua). Written to <run>/doctor.json
-- for the web server and `lookout doctor` (not in one-shot mode, not in replay: like config.json). Re-checked every 5 minutes;
-- the probes chosen at start stay (a different choice needs a restart).
local PR
local function unload_doctor(rep)
  if sys.replay or ONESHOT then return end
  if type(rep) == "table" and type(rep.probes) == "table" then require("lookout.caps").unload_unused(rep.probes) end
  package.loaded["lookout.doctor"] = nil
  package.loaded["lookout.doctor_text"] = nil
  package.loaded["lookout.caps"] = nil
  package.loaded["lookout.platform"] = nil
  if not Q.SYNC then
    package.loaded["lookout.sync.sinks"] = nil
    package.loaded["lookout.sync.https"] = nil
  end
end
local function run_doctor()
  local ok, rep, probes = pcall(RUNTIME.doctor, RUNTIME, { coverage = COV.state() })
  if not ok then io.stderr:write("lookout: doctor: " .. tostring(rep) .. "\n"); return end
  if rep.topology == "router" then L._doc_topo = "router"
  elseif not AP and L._doc_topo == "router" and rep.topology == "ap" then rep.topology = "router" end
  L.report, L.caps = rep, require("lookout.caps").reduce(rep)
  ST.state.tier = rep.tier
  if not PR then PR = probes; L.probes = probes end
  L.board = L.probes.system:board()
  -- storage candidates (probes/storage.lua): what kind of storage the data dir is on
  if L.probes.storage then local ok2, c = pcall(L.probes.storage.candidates, L.probes.storage); L.storage = ok2 and c or nil end
  if not sys.replay and not ONESHOT then
    writef(RUN .. "/doctor.json", json.stringify(rep))
    -- banner items: what changed since setup (setupd.health against the report saved at setup);
    -- avoid loading setupd (~540 kB) when no banner condition can trigger
    local sp = SPATHS or setup_paths(cfg)
    local base = sys.exists(sp.baseline) and loadjson(sp.baseline, nil) or nil
    local need_h = (MIGRATED and MIGRATED.status == "newer") or cfg.setup_state == "in_progress"
    if not need_h then
      local seen = {}
      for _, c in ipairs(rep.checks or {}) do
        seen[c.id] = c
        if (c.id == "sys.clock" and c.status ~= "ok") or (c.id == "sys.ram" and c.why == "very_low_ram") then need_h = true end
      end
      if not need_h and type(base) == "table" and type(base.router) == "table" then
        local rr = rep.router or {}
        if base.router.release and rr.release and base.router.release ~= rr.release then need_h = true
        else
          for _, c in ipairs(base.checks or {}) do
            local nc = seen[c.id]
            if c.status == "ok" and nc and nc.status == "unavailable" then need_h = true; break end
          end
        end
      end
    end
    local okh, h = true, {}
    if need_h then okh, h = pcall(setupd().health, rep, base, { migrate = MIGRATED, setup_state = cfg.setup_state }) end
    HEALTH.register("setup", function() return okh and h or {} end)
    unload_doctor(rep)
  end
end
run_doctor()
-- Discard detection scratch space before loading history and steady-state analytics.
if not sys.replay and not ONESHOT then
  package.loaded["lookout.migrate"] = nil
  collectgarbage("collect")
end

local E    = require "lookout.analytics.events"
local H    = require "lookout.analytics.history"
local Days = require "lookout.analytics.days"
local DNS  = require "lookout.analytics.dnsstate"
local US   = require "lookout.analytics.using"
local I    = require "lookout.analytics.insights"
local GP, G
local ISPD = require "lookout.isp"
local MD   = require "lookout.analytics.mdns"
local BX   = require "lookout.analytics.blackbox"
local DV   = require "lookout.analytics.devices"
local AB   = require "lookout.analytics.adblock"
local RT   = require "lookout.analytics.router"
local SW   = AP and require("lookout.analytics.sweep") or nil
local PE   = require "lookout.peers"
local NODES
local dns, ct = DNS.dns, US.ct
-- grouped module table so step() stays well below Lua 5.1's 60-upvalue limit
local MOD = {
  U = U, Q = Q, E = E, H = H, Days = Days, DNS = DNS, US = US, I = I,
  DV = DV, AB = AB, RT = RT, SW = SW, PE = PE, APF = APF,
  ST = ST, COV = COV, LANS = LANS, CONFIG = CONFIG,
}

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
  L.isp_auto = (ISPD.detect(wan, G and G.where, L.isp_realm or nil))
end
L.find_isp = isp_auto   -- (for step(), through L: Lua 5.1 allows a function 60 upvalues)


local SP, NP, WIFI, HN, FW = PR.system, PR.net, PR.wifi, PR.hosts, PR.fw
L.peer_topo = function() return NP.read_topology and NP:topology() or nil end
-- every network (lans.lua): a router on stock firmware (netifd) reads its neighbours on every
-- network it serves, not only the main LAN. The vendor path (one LAN, net_proc) and an access
-- point read cfg.lan only, as before.
local EVERY = not AP and NP.read_topology ~= nil
local HOLD4 = 600   -- seconds a device keeps its IPv4 address as its key after the entry goes (IPv6 still seen)
local TM = { ct = -1e9, ping = -1e9, doc = sys.mono(), decay = sys.mono() }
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
  local mt = sys.mtime(RUN .. "/wifi.want")
  if not mt or sys.time() - mt >= 15 then return end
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
-- A configured WAN or manual port is usable even without switch discovery.
if not AP and not sys.replay then
  local sw = require("lookout.switch").new(cfg)
  local ok, active = pcall(sw.active, sw)
  if not ok or active or next(sw.manual or {}) then L.sw = sw
  else package.loaded["lookout.switch"] = nil end
end
Days.init(L)
DNS.init(L)
US.init(L)
COV.init(L)

L.prev = { t = now(), m = sys.mono() }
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
local lastsave = sys.mono()

I.init(L)
if cfg.home_cc and cfg.home_cc ~= "" then L.home_cc = cfg.home_cc end
MD.init(L)
BX.init(L)
DV.init(L)
AB.init(L)
RT.init(L)
-- Keep the optional sampler off the startup path when disabled. The web user
-- owns perf.want but cannot recreate it, so only discard the live reading.
local function set_performance(enabled)
  if sys.replay or ONESHOT then return end
  if enabled then
    local perf = require "lookout.analytics.perf"
    perf.init(L)
    L.perf = perf
  else
    if L.perf then L.perf.stop(); L.perf = nil end
    package.loaded["lookout.analytics.perf"] = nil
    sys.remove(RUN .. "/perf.json")
  end
end
set_performance(cfg.performance ~= false)
if SW then SW.init(L) end
PE.init(L)
-- Discovery stays on even with no peers. The AP monitor only has work once
-- there is an AP section, a confirmed peer, or a stale ping to clean up.
local function start_nodes()
  local nodes = require "lookout.nodes"
  nodes.init(L)
  NODES = nodes
end
local function reload_nodes()
  if NODES then return NODES.reload() end
  if sys.replay or ONESHOT then return end
  local S = require "lookout.settings"
  if #S.sections(S.load(BASE), "ap") > 0 then return start_nodes() end
  for _, name in ipairs(sys.ls(RUN) or {}) do
    if name:match("^aps%.ping") then return start_nodes() end
  end
end
reload_nodes()
function L.nodes_for(peers)
  if not NODES and peers then
    for _, peer in ipairs(peers) do if peer.confirmed then start_nodes(); break end end
  end
  return NODES
end
HEALTH.register("aps", function() if NODES then return NODES.health() end; return APF.health() end)
APF.init(L)     -- ... and the ones that share their station lists: asked in the background, merged with this router's

-- an access point that runs its dashboard and was paired from its own Settings (op=feed_pair):
-- it also keeps the feed for the main router (feeder.lua), in RAM, from what each cycle reads
local FEEDF = FD and FD.hash_path(cfg) or nil
local feed = { on = false }
L.feed = feed   -- (step() reaches it through L: Lua 5.1 allows it 60 upvalues)
local function feed_check()
  feed.on = FEEDF ~= nil and FD.read_hash(FEEDF) ~= nil
  if feed.on and not feed.f then
    feed.f = FD.new()
    -- (where `lookout _feed`, run by the SSH link's read-only user, says who asked: aplink.lua)
    local d = RUN .. FD.SSH_SEEN
    local qd = sys.shquote(d)
    sys.exec("id -u lookoutap >/dev/null 2>&1 && mkdir -p " .. qd .. " && chown lookoutap " .. qd .. " && chmod 755 " .. qd)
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
    f:step({ t = t, up = sys.mono(), stations = st, radios = L.rad, ports = L.ports or {}, meta = L.portmeta,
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
local function tail_step(t, m, devs)
  if Q.OBS and L.tickn % 300 == 2 then
    for _, d in ipairs(devs) do Q.uprow("devices", d.mac, d.name, d.host, d.ip, d.first, math.floor(t)) end
  end
  -- the queue spills at 2000 rows, starts each sink's sender at its interval (the old hourly
  -- upload for a router migrated from turso.env), retries with backoff, writes <run>/sync.json
  Q.tick(t)
  sync_state = Q.state()
  if not ONESHOT and m - lastsave > ST.every(1800) then
    sys.writef_if_changed(DATA .. "/hist.json", json.stringify(P)); Days.save(); lastsave = m
  end
  if not ONESHOT then ST.snapshot(t) end
end

-- USB guard (store.lua): every minute, and the stick's state changes are events
local lastguard = -1e9
local function guard(t, m)
  if m - lastguard < 60 then return end
  lastguard = m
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
      require("lookout.doctor").coverage(c, COV.state())
      L.caps = require("lookout.caps").reduce(L.report)
      if not sys.replay and not ONESHOT then
        writef(RUN .. "/doctor.json", json.stringify(L.report))
        unload_doctor(L.report)
      end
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
local function nlbw_rates(m)
  local F = L.probes.flows
  if not F.host_bytes or F.NAME ~= "flows_nlbwmon" then return end
  local ok, cur = pcall(F.host_bytes, F)
  if not ok or type(cur) ~= "table" then return end
  local prev, dt, r = L.nlbw, L.nlbw_t and (m - L.nlbw_t) or 0, {}
  if prev and dt > 0 then
    for mac, b in pairs(cur) do
      local p = prev[mac]
      if p and b.rx_bytes >= p.rx_bytes and b.tx_bytes >= p.tx_bytes then   -- a new accounting period starts from 0
        r[mac] = { down = (b.rx_bytes - p.rx_bytes) * 8 / dt, up = (b.tx_bytes - p.tx_bytes) * 8 / dt }
      end
    end
  end
  L.nlbw, L.nlbw_t, L.nlbwrate = cur, m, r
end

-- the Channels page (wifienv.lua): radar heard is logged about once a minute (every 5 minutes when
-- idle) whatever the page is doing; <run>/channels.json is rebuilt at most once a minute, and only
-- while api.lua's op=channels keeps touching <run>/channels.want
local wenv_last = -1e9
local function wifi_env(t, m, tickn)
  if ONESHOT then return end
  local wmt = sys.mtime(RUN .. "/channels.want")
  local wanted = wmt and t - wmt < 30
  if not wanted and tickn % 30 ~= 5 then return end
  local WENV = require "lookout.wifienv"
  local WSRC = WENV.source(cfg)
  if not WSRC then return end
  if wanted then
    -- every minute while the page is open; every 15 s for 5 min after a change, to show it land
    local cmt = sys.mtime(RUN .. "/chan.last")
    local every = (cmt and t - cmt < WENV.CHANGE_S) and 15 or 60
    if m - wenv_last >= every then
      wenv_last = m
      local ok, doc = pcall(WENV.build, { cfg = cfg, now = math.floor(t) }, DATA, WSRC)
      if ok then writef(RUN .. "/channels.json", json.stringify(doc)) else io.stderr:write("lookout: channels: " .. tostring(doc) .. "\n") end
      return
    end
  end
  if tickn % 30 == 5 then
    local ok, err = pcall(WENV.radar_tick, { cfg = cfg, now = math.floor(t) }, DATA, WSRC)
    if not wanted and not sys.replay and not package.loaded["lookout.commands"]
        and WSRC == package.loaded["lookout.probes.wifienv_iw"] then
      package.loaded["lookout.probes.wifienv_iw"] = nil
      package.loaded["lookout.wifienv"] = nil
    end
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
    if bw and not cfg.topology_seen and not sys.exists(RUN .. "/topo.late") then
      writef(RUN .. "/topo.late", tostring(math.floor(t))); restart_wanted = true; return
    end
    ev = bw and "bridge" or "ap_routed"
  end
  if not ev then return end
  if ev == cur then
    topo_n, topo_t0 = 0, nil; CONFIG.topology_remember(cfg, ev)
    -- an access point that started before its main router (no address, no gateway yet) and can
    -- see both now: start over once, so the LAN and the main router are known
    if AP and gw and (not cfg.gateway or not cfg.lan_ip) and not sys.exists(RUN .. "/topo.late") then
      writef(RUN .. "/topo.late", tostring(math.floor(t))); restart_wanted = true
    end
    -- an access point whose own address changed (the main router was replaced, the LAN
    -- renumbered): the LAN it knows is the old one. Start over, at most once an hour.
    -- (only where the address was found, not given: a start with the same settings would
    -- read the same address again)
    local up = AP and (NP:topology() or {}).uplink or nil
    if up and up.ip4 and cfg.lan_ip and up.ip4 ~= cfg.lan_ip and (cfg.src or {}).lan_ip == "auto" then
      local lmt = sys.mtime(RUN .. "/topo.addr")
      if not lmt or sys.time() - lmt >= 3600 then
        writef(RUN .. "/topo.addr", tostring(math.floor(t))); restart_wanted = true
      end
    end
    return
  end
  topo_n = topo_n + 1; topo_t0 = topo_t0 or t
  if topo_n < 3 or t - topo_t0 < 600 then return end
  local lmt = sys.mtime(RUN .. "/topo.flip")
  if lmt and sys.time() - lmt < 3600 then return end
  writef(RUN .. "/topo.flip", tostring(math.floor(t)))
  if ev == "bridge" or ev == "ap_routed" then ev = "ap" end
  CONFIG.topology_remember(cfg, ev)
  E.event("router", "mode", bw and "This router now passes the internet through to another router (bridge mode). History from before is kept."
                         or ev == "ap" and "This router is now an access point: another router connects to the internet. History from before is kept."
                         or "This router now connects to the internet itself. History from before is kept.")
  restart_wanted = true
end

-- Round trips from the router to the actual devices. Rotate a small batch and
-- invalidate timeouts, stale samples and reassigned addresses.
function L.device_latency(t)
  if ONESHOT or sys.replay then return end
  local path = RUN .. "/devlat.txt"
  local results = sys.exists(path) and readf(path) or nil
  L.devlat = L.devlat or {}
  if results then
    sys.remove(path)
    local cur_mac, cur_ip, cur_at, cur_ms
    local function commit()
      if cur_mac and L.mac2ip[cur_mac] == cur_ip then
        L.devlat[cur_mac] = cur_ms and { ip = cur_ip, at = cur_at, ms = U.r2(cur_ms) } or nil
      end
      cur_mac, cur_ip, cur_at, cur_ms = nil, nil, nil, nil
    end
    for line in results:gmatch("[^\r\n]+") do
      local mac, ip, at, ms = line:match("^([%x:]+)@([%d.]+)@(%d+)@([%d.]*)$")
      if mac then
        commit()
        if L.mac2ip[mac] == ip then
          L.devlat[mac] = tonumber(ms) and { ip = ip, at = tonumber(at), ms = U.r2(tonumber(ms)) } or nil
        end
      else
        local hmac, hip, hat = line:match("^=== ([%x:]+)@([%d.]+)@(%d+)$")
        if hmac then
          commit()
          cur_mac, cur_ip, cur_at = hmac, hip, tonumber(hat)
        elseif cur_mac and not cur_ms then
          local tm = line:match("time[=<]([%d%.]+)")
          if tm then cur_ms = tonumber(tm) end
        end
      end
    end
    commit()
  end
  if L.next_ping and t < L.next_ping then return end
  L.next_ping = t + 10
  local macs, targets = {}, {}
  for mac, ip in pairs(L.mac2ip) do
    if not L.privacy[mac] and mac:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") and ip ~= cfg.lan_ip and ip:match("^%d+%.%d+%.%d+%.%d+$") then
      macs[#macs + 1] = mac
    end
  end
  table.sort(macs)
  for mac in pairs(L.devlat) do if not L.mac2ip[mac] or L.privacy[mac] then L.devlat[mac] = nil end end
  if #macs == 0 then return end
  for i = 1, math.min(8, #macs) do
    local mac = macs[((L.ping_cursor or 0) + i - 1) % #macs + 1]
    targets[i] = mac .. "@" .. L.mac2ip[mac]
  end
  L.ping_cursor = ((L.ping_cursor or 0) + #targets) % #macs
  -- Parse ping output in Lua instead of spawning sed|head per target (saves 16+ forks per batch).
  local ts = tostring(math.floor(t))
  local cmd = "(i=0; for target in " .. table.concat(targets, " ") .. "; do i=$((i+1)); "
    .. "(echo \"=== $target@" .. ts .. "\"; ping -c 1 -W 1 \"${target#*@}\" 2>/dev/null) > '" .. path .. "'.$i & done; "
    .. "wait; cat '" .. path .. "'.[0-9]* > '" .. path .. ".tmp' 2>/dev/null; rm -f '" .. path .. "'.[0-9]*; mv -f '"
    .. path .. ".tmp' '" .. path .. "') </dev/null >/dev/null 2>&1 &"
  sys.exec(cmd)
end

local function step()
  local t, m = sys.now(), sys.mono()
  local dt = m - (L.prev.m or m)
  if dt < 0 then dt = 0 end
  local oneshot = cfg.oneshot
  local live_ = oneshot or viewing()
  L.tickn = L.tickn + 1
  local tickn = L.tickn
  local SP, NP, WIFI, HN = L.probes.system, L.probes.net, L.probes.wifi, L.probes.hosts
  local U, Days, H, DNS, US, I, GP, G = MOD.U, MOD.Days, MOD.H, MOD.DNS, MOD.US, MOD.I, MOD.GP, MOD.G
  local SW, PE, APF, LANS = MOD.SW, MOD.PE, MOD.APF, MOD.LANS
  local full6 = U.full6
  Days.roll()

  if tickn % 30 == 1 then
    local ip2name, v6, lease4 = require("lookout.analytics.identity").leases(L, HN:leases() or {}, math.floor(t))
    L.lease4 = not AP and lease4 or nil
    -- access point: nobody leases addresses here; names the main router gave for the addresses
    -- found (analytics/sweep) fill in where there is none
    L.leased = ip2name
    if AP then
      local all = {}
      for ip, n in pairs(ip2name) do all[ip] = n end
      for ip, n in pairs(SW.names(L.ip2mac)) do if not all[ip] then all[ip] = n end end
      ip2name = all
    end
    L.ip2name, L.v6map = ip2name, v6
    if EVERY then
      L.lans = LANS.list((NP:topology() or {}).segments, cfg.lan)
      -- conntrack (using.lua): an address on any of them is a device here, never the internet
      local nets = L.lans
      L.lanip = nets and function(ip) return LANS.find(nets, ip) ~= nil end or nil
    end
  end
  -- after a reboot or Wi-Fi restart one radio can come up later than the collector; re-check every 3 cycles until both are there
  if tickn % 30 == 1 or #L.rad == 0 or (#L.rad < 2 and tickn % 3 == 0) then
    L.rad = WIFI:radios() or {}
    L.isp_peer = first_hop() or L.isp_peer
    if tickn % 30 == 1 then local w = NP:topology().wan; if G then pcall(G.sethome, w) end; pcall(L.find_isp, w); L.wan_phys = type(w) == "table" and w.phys_ifname or nil end
  end
  local mac2ip, ip2mac, mac2dev = {}, {}, {}
  local nets, netof, per, other = EVERY and L.lans, {}, {}, {}
  local lan4 = cfg.lan4 or "^192%.168%."
  for _, n in ipairs(HN:neighbours({ family = 4 }) or {}) do
    -- access point: an entry the kernel could not confirm (the device did not answer there:
    -- it left, or has another address now) is not its address; the sweep's own memory keeps
    -- the address of a device that is still here. A router's reading stays as it was.
    if n.ifname == cfg.lan and n.ip:match(lan4) and not (AP and n.state == "incomplete") then mac2ip[n.mac] = n.ip; ip2mac[n.ip] = n.mac; mac2dev[n.mac] = n.ifname
    elseif nets then
      -- another network this router serves (a guest bridge, a VLAN): an entry the kernel
      -- confirmed, inside that network's subnet (taken after the main LAN's, below)
      local g = nets.byif[n.ifname]
      if g and not g.main and n.state ~= "incomplete" and n.state ~= "failed" and LANS.inside(g, n.ip) then other[#other + 1] = { n, g } end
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
  -- bridge forwarding table (hosts_fdb): which port each MAC sits behind; tells wired hosts from
  -- Wi-Fi ones. Every 5 cycles; nil on routers without one (hosts_neigh: no FDB)
  if tickn % 5 == 1 then
    L.ports, L.portmeta = HN:ports(); nlbw_rates(m)
    if not AP and L.sw then pcall(L.sw.scan_arl, L.sw) end
    -- when each MAC was last in the table (an access point lists a host with a neighbour
    -- entry only while the bridge still sees it: the entry outlives a device that left)
    L.portseen = L.portseen or {}
    for mac in pairs(L.ports or {}) do L.portseen[mac] = t end
    if tickn % 300 == 1 then for mac, ts in pairs(L.portseen) do if t - ts > 86400 then L.portseen[mac] = nil end end end
  end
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
      if #servers < 2 and type(d) == "string" and d:match("^%d+%.%d+%.%d+%.%d+$") and d ~= servers[1] and MOD.CONFIG.private(d) then servers[#servers + 1] = d end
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
  -- absent WAN gets src="none" live so its return establishes a clean baseline instead of counting
  -- cumulative bytes as one spike (replay keeps nil for frozen airtel/loop golden parity)
  local wan = wc and { rx = wc.rx_bytes or 0, tx = wc.tx_bytes or 0, src = not sys.replay and ("dev:" .. WAN) or nil }
    or { rx = 0, tx = 0, src = not sys.replay and "none" or nil }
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
  local wlc = {}
  for _, i in ipairs(cfg.wifi or {}) do
    local w = nd[i]
    if w then wlc[i] = { rx = w.rx_bytes or 0, tx = w.tx_bytes or 0 } end
  end
  if AP then
    -- the uplink port: received = from the main router = down. Without a known port, the Wi-Fi
    -- interfaces the other way round (sent = toward the devices = down): Wi-Fi traffic only
    local u = L.uplink
    local c = u.port and nd[u.port]
    if c then wan = { rx = c.rx_bytes or 0, tx = c.tx_bytes or 0, src = "port:" .. u.port }; u.counted = "port"
    else
      wan = { rx = 0, tx = 0, src = "wifi" }; u.counted = next(wlc) and "wifi" or nil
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
          prates[port] = { down = U.delta(pcount[port].tx, p.tx) * 8 / dt, up = U.delta(pcount[port].rx, p.rx) * 8 / dt }
        end
      end
    end
  end
  local drx, dtx, dwl = 0, 0, 0
  if dt > 0 then dwl = U.sum_delta(wlc, prev.wlc, "tx") end
  -- (an access point that just found its uplink port starts counting there: no difference
  -- between two different counters)
  if prev.wan and dt > 0 and prev.wan.src == wan.src and wan.src ~= "none" then
    if wan.src == "wifi" then
      drx = dwl; dtx = U.sum_delta(wlc, prev.wlc, "rx")
    elseif wan.wrap32 then
      local SWM = require("lookout.switch")
      local is64 = L.sw and L.sw.is64 or false
      drx = SWM.delta(wan.rx, prev.wan.rx, dt, is64); dtx = SWM.delta(wan.tx, prev.wan.tx, dt, is64)
    else
      drx = U.delta(wan.rx, prev.wan.rx); dtx = U.delta(wan.tx, prev.wan.tx)
    end
    L.P.today.rx = L.P.today.rx + drx; L.P.today.tx = L.P.today.tx + dtx
    if not AP then MOD.COV.wan(drx + dtx) end
  end
  I.tick(t, nd)
  local down_bps = dt > 0 and drx * 8 / dt or 0
  local up_bps = dt > 0 and dtx * 8 / dt or 0
  U.ring(L.live.spark, U.r1(down_bps / 1e6), 60)

  H.tick(t, drx, dtx, dwl, US.ct.count)

  -- conntrack + DNS
  local private_dns = next(L.privacy) ~= nil
  if m - TM.ct >= (live_ and 10 or 30) then
    TM.ct = m
    if not private_dns then DNS.read(live_, true) end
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
        if g and x.state ~= "failed" and x.state ~= "incomplete" and x.mac then live6[#live6 + 1] = { x, g }; macs[x.mac] = true end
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
    if private_dns then DNS.read(live_, true) end
    -- an access point's connection table holds only its own connections: not scanned, not mapped
    if not AP then US.scan(v6dev) end
    if MOD.COV.after_scan(t) then apply_coverage() end
    if not AP then flow_bytes(t) end
    I.screen(t); if G and not AP then G.step(t) else I.q.gb = nil end
  else
    DNS.read(live_, false)
  end
  if GP then pcall(GP.probe, t) end   -- every tick; paces itself (one server per 5 s, only while the map is open)
  if sys.replay then
    if tickn % 300 == 0 then DNS.decay() end
  elseif m - TM.decay >= 600 then
    TM.decay = m
    DNS.decay()
  end
  if tickn % 3 == 1 and not AP then MOD.AB.tick(t) end
  wifi_env(t, m, tickn)
  -- the other lookouts on this network (peers.lua): listen, answer, announce. Only on the LAN
  -- networks; where a profile names the interfaces (no netifd) that is the one LAN it names.
  -- (the topology is asked for only when the networks are looked at again, twice a minute)
  do local ok, err = pcall(PE.tick, t, L.peer_topo); if not ok then io.stderr:write("lookout: peers: " .. tostring(err) .. "\n") end end
  -- the access points the owner named: one ping each when due, in the background (nodes.lua)
  local lk_ = PE.list(t)   -- (once a tick: the pings and the state document see the same list)
  local NODES = L.nodes_for(lk_)
  if NODES then local ok, err = pcall(NODES.tick, t, live_, lk_); if not ok then io.stderr:write("lookout: access points: " .. tostring(err) .. "\n") end end
  -- the connected ones: a poll of their station lists when due, in the background (apfeed.lua, ap-poll.lua)
  local ubus_l = NODES and NODES.ubus_list(lk_) or {}
  do local ok, err = pcall(APF.tick, t, live_, ubus_l); if not ok then io.stderr:write("lookout: access point lists: " .. tostring(err) .. "\n") end end
  -- every 2 min (30 s while watched); every 15 s while the internet looks down, to time the outage
  if m - TM.ping >= I.pingevery(live_) then TM.ping = m
    local inet = not L.bridge or L.routed
    if inet then L.lat.cf = NP:ping("1.1.1.1"); L.lat.g = NP:ping("8.8.8.8") end
    if L.isp_peer then L.lat.isp = NP:ping(L.isp_peer) end
    -- a bridge with no way out: nothing beyond the LAN to time, and no lost pings to count. This
    -- box running is what closes a restart's outage (not a ping).
    if inet then I.ping(t, L.lat.cf, L.lat.g, L.lat.isp) else I.up(t) end
  end

  L.live.wanup = up_bps
  -- the stations of the connected access points join this router's own, one owner each (apfeed.lua)
  do local ok, m = pcall(APF.merge, nil, st, { mac2ip = mac2ip, v6only = L.v6only, now = t }); if ok then st = m else io.stderr:write("lookout: access point lists: " .. tostring(m) .. "\n") end end
  local wb = APF.take_wifi_bytes and APF.take_wifi_bytes() or 0
  if wb > 0 then H.add_wifi(wb) end
  pcall(APF.lease_fill, st, mac2ip, ip2mac, L.lease4)   -- a quiet device on an access point: its address from its lease
  local ports_eff = L.ports
  if not AP and L.sw then
    local ap_macs = {}
    for _, x in ipairs(ubus_l or {}) do
      local m = x.addr and ip2mac[x.addr]
      if m then ap_macs[m] = true end
    end
    local ok, sp = pcall(L.sw.step_lan, L.sw, dt, L.ports, st, prates, ap_macs)
    if ok and sp then ports_eff = sp end
  end
  if live_ then L.device_latency(t) end
  local devs, offline, apps, retryhist = MOD.DV.step(t, dt, st, ports_eff, prates, MOD.COV.good())
  L.here = st   -- the devices connected now (devices[]; the VPN Health count)
  local cpu_pct, up_s = MOD.RT.step(st, ctot, cidle, mt, ma, smp.uptime)
  if L.perf then local ok, err = pcall(L.perf.tick, t); if not ok then io.stderr:write("lookout: performance: " .. tostring(err) .. "\n") end end
  if L.feed.on then L.feed.step(t, tickn, st, smp) end

  -- nobody looking: skip building state.json (shell-outs + a big JSON encode)
  if live_ then
    do local ok, err = pcall(L.fwd_step, t); if not ok then io.stderr:write("lookout: port forwards: " .. tostring(err) .. "\n") end end
    local lk = lk_
    if sys.replay or not L.dns_status or tickn % 5 == 1 then L.dns_status = L.probes.dns:status() end
    local okn, nlist
    if NODES then okn, nlist = pcall(NODES.list, t, lk) end
    local state = require("lookout.normalize").build(L, { t = t, interval_s = live_ and cfg.tick_active or cfg.tick_idle, up_s = up_s, cpu_pct = cpu_pct, sample = smp,
                               down_bps = down_bps, up_bps = up_bps, devs = devs, offline = offline, apps = apps,
                               retryhist = retryhist, sync_state = sync_state, stations = st,
                               topo = NP:topology(), dns_status = L.dns_status, uplink = L.uplink,
                               ports = ports_eff, portmeta = L.portmeta, portseen = L.portseen, port_rates = prates,
                               feeding = L.feed.doc(), lookouts = lk, nodes = okn and nlist or nil, lookouts_more = PE.more(t), lookouts_unlisted = PE.unlisted(t), lookouts_missing = PE.missing() })
    if oneshot then
      if prev.st then io.write(sys.json.stringify(state)); if MOD.Q.SYNC then tail_step(t, m, devs) end; return true end
    else
      local run_dir = cfg.run_dir
      if sys.replay then
        sys.writef(run_dir .. "/state.json", sys.json.stringify(state))
      else
        L.state_cache = L.state_cache or {}
        require("lookout.live_state").write(L.state_cache, run_dir, state, H.revision, MOD.E.revision, live_ and true or false)
      end
    end
  end
  L.prev = { t = t, m = m, wan = { rx = wan.rx, tx = wan.tx, src = wan.src }, wlc = wlc, st = st, ctot = ctot, cidle = cidle, ports = pcount }

  tail_step(t, m, devs)
  if not oneshot then guard(t, m); MOD.ST.budget_tick(t, MOD.E.event) end
  I.save(t, live_)
  if m - TM.doc >= 300 then TM.doc = m; run_doctor() end
  if tickn % 30 == 7 then topology_watch(t) end
end

local function warn(what, err) io.stderr:write("lookout: " .. what .. tostring(err) .. "\n") end

-- remote access (remote/handlers.lua): its spool handlers join the others below; the tick keeps
-- the remote-access Health items and the tunnel's daily check (not in one-shot or replay mode)
local REMOTE, remote_check, remote_mtime
local function remote()
  if not REMOTE then
    REMOTE = require("lookout.remote.handlers").new({ cfg = cfg, base = BASE, data = DATA, run = RUN, scriptenv = SCRIPTENV })
  end
  return REMOTE
end
HEALTH.register("remote", function() return REMOTE and REMOTE.health or {} end)
local function remote_tick()
  if sys.replay or ONESHOT then return end
  local t = now()
  if not REMOTE then
    -- Check on settings changes and once a minute, just like the active handler.
    -- Existing jobs also need pruning even after a service was removed.
    local S = require "lookout.settings"
    local _, path = S.where(BASE, sys)
    local mt = sys.mtime(path)
    if remote_check and t >= remote_check and t - remote_check < 60 and mt == remote_mtime then return end
    remote_check, remote_mtime = t, mt
    local needed = sys.exists(RUN .. "/remote")
    for _, sec in ipairs(S.sections(S.load(BASE), "remote")) do
      if sec.o.owner == "lookout" then needed = true; break end
    end
    if not needed then return end
  end
  remote().tick(t)
end

-- Is a newer lookout out (update.lua): `lookout update check` in the background, 10 to 20 min
-- after start, then every 6 hours (an hour after a failure), while features.update_check is not '0'.
-- At start, the notes of a release this install now runs move to "what changed" (update.adopt).
-- Not in one-shot or replay mode.
local UPD = { at = 0 }
local function update_start()
  if sys.replay or ONESHOT then return end
  local old = loadjson(RUN .. "/update.json", nil)
  if old then
    local v = readf(BASE .. "/VERSION")
    local doc, changed = require("lookout.update").adopt(old, v and v:gsub("%s+$", "") or "dev")
    if changed then writef(RUN .. "/update.json", json.stringify(doc)) end
  end
  if not sys.exists(RUN .. "/update/update.lock") then return end
  -- an "Update now" whose runner is gone (killed, or the router rebooted) is finished as stopped
  pcall(function()
    local UI = require "lookout.update_install"
    UI.finalize(require("lookout.remote.common").env({ sys = sys, cfg = cfg, base = BASE, run = RUN }))
  end)
end
local function update_tick(t)
  if sys.replay or ONESHOT or t - UPD.at < 60 then return end
  UPD.at = t
  local U, wall = require "lookout.update_schedule", sys.time()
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

-- A later geo.reload can install the database without restarting lookoutd.
local function load_geo()
  local first = not G
  if first and (sys.replay or ONESHOT or ISPD.geo_path(cfg)) then
    GP, G = require("lookout.analytics.geoprobe"), require("lookout.analytics.geo")
    GP.init(L)
    G.init(L)
    MOD.GP, MOD.G = GP, G
  end
  if G then
    local ok, err = pcall(G.geoinit)
    if not ok then warn("geo: ", err) end
  end
  L.geo_enabled = I.q.geo ~= nil
  local w = NP:topology().wan
  if G then pcall(G.sethome, w) end
  pcall(isp_auto, w)
  L.wan_phys = type(w) == "table" and w.phys_ifname or nil
  if GP and first then
    local ok, err = pcall(GP.hintsinit)
    if ok then ok, err = pcall(GP.prload) end
    if not ok then warn("geohints: ", err) end
  end
end

-- reload names/blocks and the Settings switches (api.lua op=features) when the API touches them
local function reload()
  -- `lookout geo update` installed a new location database
  if sys.exists(RUN .. "/geo.reload") then
    sys.remove(RUN .. "/geo.reload")
    load_geo()
  end
  -- Settings → Cloud sync or `lookout sync` changed the destinations
  if sys.exists(RUN .. "/sync.reload") then sys.remove(RUN .. "/sync.reload"); local ok, err = pcall(Q.reload, L); if not ok then warn("sync: ", err) end end
  if sys.exists(RUN .. "/reload") then
    sys.remove(RUN .. "/reload")
    L.dns_status = nil
    L.names = load_checked(DATA .. "/names.json", "names", L.names)
    L.blocked = load_checked(DATA .. "/blocked.json", "blocked", L.blocked)
    pcall(PE.reload)   -- the other lookouts the owner confirmed: apply what op=peer_confirm asked for
    pcall(reload_nodes)   -- the access points the owner named (op=ap_add, ap_rename, ap_remove)
    pcall(AB.reload)      -- re-read DNS upstream provider right after op=dns_provider
    pcall(feed_check)     -- paired with the main router, or not any more (op=feed_pair, feed_unpair)
    do local okv, errv = pcall(L.vpn_load); if not okv then warn("vpn: ", errv) end end   -- op=vpn_device, vpn_conn, a connection added or removed
    local ok, f = pcall(CONFIG.read_features, BASE)
    if ok then
      local changed = false
      if f.per_device_domains ~= nil and f.per_device_domains ~= fields.truthy(cfg.per_device_domains) then
        cfg.per_device_domains = f.per_device_domains; cfg.src.per_device_domains = "api"
        L.perdom = f.per_device_domains
        changed = true
      end
      if (f.performance ~= false) ~= (cfg.performance ~= false) then
        set_performance(f.performance ~= false)
        cfg.performance = f.performance; cfg.src.performance = f.performance ~= nil and "api" or nil
        changed = true
      end
      if changed and not sys.replay then writef(RUN .. "/config.json", json.stringify(CONFIG.public(cfg))) end
    end
  end
end

---------------------------------------------------------------- start
-- vendor modules get the shared state once; they may add events and status (ssh guard)
for _, v in ipairs(VENDOR) do
  if v.init then v.init({ cfg = cfg, P = P, status = L.rsys, event = E.event, save_hist = function() sys.writef_if_changed(DATA .. "/hist.json", json.stringify(P)) end }) end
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
if sys.exists(RUN .. "/ipdom.json") then
  local o = loadjson(RUN .. "/ipdom.json", nil); if type(o) == "table" then dns.old = o end; sys.remove(RUN .. "/ipdom.json")
end
DNS.seed()
do
  local RB = require "lookout.analytics.reboots"
  RB.init(L)
  local ok, err = pcall(RB.check)
  if not ok then warn("reboot log: ", err) end
end
load_geo()
do local ok, err = pcall(I.boot); if not ok then warn("insights boot: ", err) end end
do local ok, err = pcall(update_start); if not ok then warn("update: ", err) end end

-- the command spool (spool.lua, plan 10): every feature's root actions (commands.lua: the
-- dashboard's, cloud sync's, the setup wizard's steps, remote access's), queued by api.lua when it
-- runs unprivileged (package install). Each feature module is loaded lazily on first command so
-- setup/actions/sync-admin/vpn-handlers stay out of resident RAM until actually invoked.
-- (not in replay: the golden traces stay as they were)
local SPOOL, HANDLERS, START
if not sys.replay then
  SPOOL = require "lookout.spool"
  SPATHS = setup_paths(cfg)
  if sys.exists(SPATHS.dir) then pcall(function() setupd().jobs(SPATHS):running("setup") end) end
  -- the slow ones (spec.background: cloud sync's network calls, setup's steps) run in command-job.lua
  START = SPOOL.starter({ run = RUN, base = BASE, scriptenv = SCRIPTENV })
  local cmd_ctx = { cfg = cfg, base = BASE, data = DATA, run = RUN, scriptenv = SCRIPTENV, probe = function(dom) return PR[dom] end, collector = L,
    refresh = run_doctor, report = function() return L.report or {} end, probes = function() return L.probes or {} end }
  local loaded_mod, handler_used = {}, nil
  HANDLERS = {}
  setmetatable(HANDLERS, { __index = function(self, action)
    local CMD = require "lookout.commands"
    local mod = CMD.LIST[action]
    if not mod or loaded_mod[mod] then return nil end
    loaded_mod[mod] = true
    handler_used = sys.mono()
    local okh, h = pcall(function()
      if mod == "lookout.remote.handlers" then return remote().handlers end
      return require(mod).handlers(cmd_ctx)
    end)
    if okh and type(h) == "table" then
      for name, fn in pairs(h) do
        if type(fn) == "function" and not name:match("^_") and CMD.LIST[name] == mod then self[name] = fn end
      end
    else
      warn("commands: " .. mod .. ": ", h)
    end
    return rawget(self, action)
  end })
  local function unload_idle_handlers()
    if not handler_used or sys.mono() - handler_used < 300 then return end
    local any = false
    for mod in pairs(loaded_mod) do
      if mod ~= "lookout.remote.handlers" then
        loaded_mod[mod] = nil
        package.loaded[mod] = nil
        any = true
      end
    end
    if any then
      for k in pairs(HANDLERS) do HANDLERS[k] = nil end
      package.loaded["lookout.commands"] = nil
      handler_used = nil
    end
  end
  local function write_memdump()
    if not sys.exists(RUN .. "/memdump") then return end
    sys.remove(RUN .. "/memdump")
    local before_kb = collectgarbage("count")
    collectgarbage("collect")
    local after_kb = collectgarbage("count")
    local st = readf("/proc/self/status") or ""
    local mods = 0
    for _ in pairs(package.loaded) do mods = mods + 1 end
    local ins_live, ins_frozen, day_devs, ct_srcs = 0, 0, 0, 0
    for _ in pairs(I.INS and I.INS.days or {}) do ins_live = ins_live + 1 end
    for _ in pairs(I.q and I.q.frozen or {}) do ins_frozen = ins_frozen + 1 end
    for _ in pairs(Days.DAY and Days.DAY.dev or {}) do day_devs = day_devs + 1 end
    for _ in pairs(US.ct and US.ct.using or {}) do ct_srcs = ct_srcs + 1 end
    local function count(t) local n = 0; for _ in pairs(t or {}) do n = n + 1 end; return n end
    local q, day_doms = I.q or {}, 0
    for _, dd in pairs(Days.DAY and Days.DAY.dev or {}) do day_doms = day_doms + (dd.nd or 0) end
    local g = q.geo
    writef(RUN .. "/memdump.json", json.stringify({
      ts = math.floor(now()),
      lua_before_kb = math.floor(before_kb),
      lua_kb = math.floor(after_kb),
      vm_rss_kb = tonumber(st:match("VmRSS:%s*(%d+)") or ""),
      vm_hwm_kb = tonumber(st:match("VmHWM:%s*(%d+)") or ""),
      rss_anon_kb = tonumber(st:match("RssAnon:%s*(%d+)") or ""),
      rss_file_kb = tonumber(st:match("RssFile:%s*(%d+)") or ""),
      geo_cache = g and g.nc or nil,
      geo_cache_old = g and count(g.cache_old) or nil,
      geo_pages = g and g.npages or nil,
      map_prefixes = count(q.pb),
      map_probed = count(q.pr),
      day_domains = day_doms,
      dns_recent = count(DNS.dns and DNS.dns.recent),
      modules = mods,
      low_mem = sys.low_mem,
      ins_days_live = ins_live,
      ins_days_frozen = ins_frozen,
      events = #(P.events or {}),
      day_devs = day_devs,
      ct_using = ct_srcs,
      ct_count = US.ct and US.ct.count or 0,
      sync_pending = Q.pending(),
      dns = DNS.stats and DNS.stats() or nil,
    }))
  end
  L._idle_handlers = unload_idle_handlers
  L._memdump = write_memdump
  if not sys.lstat(RUN .. "/" .. SPOOL.CMD) then sys.mkdir(RUN .. "/" .. SPOOL.CMD) end
  -- Unload startup-only modules and unselected probes before entering the steady-state loop.
  package.loaded["lookout.analytics.reboots"] = nil
  package.loaded["lookout.update_install"] = nil
  package.loaded["lookout.update"] = nil
  unload_doctor(L.report)
  collectgarbage("collect")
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
    ok, err = pcall(SPOOL.process, RUN, HANDLERS, { start = START, collector = L }); if not ok then warn("spool: ", err) end
    if L._idle_handlers then L._idle_handlers() end
    if L._memdump then pcall(L._memdump) end
    if L.reset_restart then
      pcall(PE.stop)
      sys.remove(PIDF)
      restart_self()
      break
    end
    if not restart_wanted and sys.exists(SPATHS.dir .. "/restart") then
      sys.remove(SPATHS.dir .. "/restart"); restart_wanted = true
    end
  end
  do local okr, errr = pcall(remote_tick); if not okr then warn("remote: ", errr) end end
  if L.vpn then local okv, errv = pcall(L.vpn.tick, L.vpn, now(), L.tickn); if not okv then warn("vpn: ", errv) end end
  do local ok2, err2 = pcall(update_tick, sys.mono()); if not ok2 then warn("update: ", err2) end end
  reload()
  if not sys.replay and sys.exists(SPATHS.sched) then
    ok, err = pcall(setupd().due, SPATHS, L.probes, sys.time()); if not ok then warn("scheduled: ", err) end
  end
  loops = loops + 1
  if loops == 1 and not sys.replay then
    -- steady state: start a cycle at 1.25x (1.1x on small routers) of the live heap. Elsewhere,
    -- work through it twice as fast as Lua's default so the garbage between cycles stays small;
    -- small routers keep the default step until it is measured on their slower processors.
    collectgarbage("setpause", sys.low_mem and 110 or 125)
    if not sys.low_mem then collectgarbage("setstepmul", 400) end
  end
  -- clean stop (stop.sh touches this, or LOOKOUT_TICKS cycles are done): save history and
  -- queued rows, then exit
  if sys.exists(RUN .. "/stop") or (cfg.ticks and loops >= cfg.ticks) or need_restart() then
    sys.remove(RUN .. "/stop"); sys.writef_if_changed(DATA .. "/hist.json", json.stringify(P)); Days.save(); I.save(now(), false, true)
    if L.perf then pcall(L.perf.save) end   -- the Performance page's last minutes
    if not ONESHOT then local m = {}; for k, v in pairs(dns.old) do m[k] = v end; for k, v in pairs(dns.ip2dom) do m[k] = v end; writef(RUN .. "/ipdom.json", json.stringify(m)) end
    if GP and not ONESHOT and I.q.floor then pcall(GP.prsave, DATA .. "/geoprobe.txt") end
    Q.stop()   -- rows still pending: one last batch for every sink, senders started
    pcall(PE.stop)   -- no hello from a collector that is not running
    pcall(ST.snapshot, now(), true)
    sys.remove(PIDF)
    if need_restart() then restart_self() end   -- "Run setup again" finished: start over with the new settings
    break
  end
  if viewing() then
    local ww = not sys.replay and sys.mtime(RUN .. "/wifi.want")
    if ww and sys.time() - ww < 15 and TICK >= 2 then
      sleep(1); pcall(function() L.wifi_live(WIFI:stations() or {}) end); sleep(TICK - 1)
    else sleep(TICK) end
  else for _ = 1, IDLE do sleep(1); pcall(PE.pump, now()); if viewing() or sys.exists(RUN .. "/stop") then break end end end  -- wake within 1 s when someone opens it or a stop is asked (stop waits 8 s, a cycle is 10); another lookout's question is answered within that second too
end
