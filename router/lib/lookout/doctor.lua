-- doctor: the detection engine (plan section 16.3). Runs detect() of every probe (through
-- caps.select), reads the router's identity and matches it against the profiles, runs one
-- check per capability, and returns one report. caps.reduce(report) is the `caps` object of
-- the state document; the wizard (phase 7), `lookout doctor` (phase 6) and Settings → Health
-- read the same report. Wording is in doctor_text.lua.
--
-- Never runs a command that changes anything (no sys.exec): only reads files and runs
-- read-only commands, so it is safe on any router at any time and in replay.
--
-- Public:
--   run(ctx) -> report, probes     ctx = { cfg, vcall, vendor (module list), base, scriptenv,
--                                  coverage (analytics/coverage.lua state, optional) }
--                                  probes: domain -> chosen probe object (caps.select, the one
--                                  probe selection mechanism)
--   identity(cfg, sys_p) -> router table (board, release, RAM, CPUs, profile and confidence)
--   check(id, group, status, why, src, arg) -> one check { id, group, status, src, why, summary, fix, affects }
--   STATUS = { ok, degraded, unavailable }
--   coverage(check, cov) -> the flows.offload check updated with a byte-coverage measurement
--   offload_why(off, quirks) -> the flows.offload reason (nil when offload is known to be off)
--   text(report) -> plain-text rendering (for the CLI)
--
-- Report (version 1):
--   { v, ts, running, duration_ms, router = { board_name, model, release, target, kernel, hostname,
--     ram_bytes, cpus, profile = { id, name, confidence, matched_by, tested } },
--     topology, tier, probes = { [domain] = name }, detections = { { domain, name, score, why, pinned, chosen } },
--     checks = { ... }, vendor = { cap names of the profile's vendor modules } }
local sys = require "lookout.sys"
local caps = require "lookout.caps"
local TXT = require "lookout.doctor_text"

local M = { V = 1, STATUS = { ok = true, degraded = true, unavailable = true } }
-- checks an access point always fails with why = "ap_mode": traffic is bridged here, not routed,
-- so the connection table, DNS, the firewall and the map belong to the router that has the
-- internet link
M.AP_OFF = { ["wan.detect"] = true, ["wan.counters"] = true, ["flows.table"] = true, ["flows.offload"] = true, ["dns.source"] = true,
             ["adblock.engine"] = true, ["fw.block"] = true, ["geo.db"] = true }

------------------------------------------------------------------ checks
function M.check(id, group, status, why, src, arg)
  local summary, fix = TXT.say(id, status == "ok" and why == nil and "ok" or why, arg)
  return { id = id, group = group, status = status, src = src, why = why, summary = summary, fix = fix, affects = TXT.AFFECTS[id] }
end
local check = M.check

local function rel_version(s)
  local a, b = tostring(s or ""):match("^(%d+)%.(%d+)")
  return tonumber(a), tonumber(b)
end

-- package manager command for a fix (platform.lua), or nil on vendor firmware (nothing can be installed)
local PL = require "lookout.platform"
local platform
local function pkg(name) return platform and platform:install_cmd(name) or nil end

-- the measured byte coverage (analytics/coverage.lua state) on the flows.offload check: ok at
-- 90 % and above, degraded below (partial_coverage, low_coverage), acct_off when conntrack keeps
-- no byte counts. Without a measurement the check keeps what the offload settings say.
function M.coverage(c, cov)
  if not c or type(cov) ~= "table" or c.status == "unavailable" then return c end
  local why
  if cov.acct == false then why = "acct_off"
  elseif cov.pct >= 90 then why = "measured_ok"
  elseif cov.pct >= 30 then why = "partial_coverage"
  else why = "low_coverage" end
  c.status, c.why = why == "measured_ok" and "ok" or "degraded", why
  c.summary, c.fix = TXT.say(c.id, why, cov.pct)
  c.coverage_pct, c.measured = cov.acct ~= false and cov.pct or nil, cov.at
  return c
end

-- the flows.offload reason from the offload state ({ software, hardware }: booleans, nil =
-- unknown) and the profile quirks: nil (ok: counts are complete) only when both are known to be
-- off; "not_measured" while either is unknown
function M.offload_why(off, quirks)
  if (quirks or {}).flow_bytes == false then return "hw_fastpath" end
  if off.hardware then return "hw_offload" end
  if off.software then return "sw_offload" end
  if off.hardware == false and off.software == false then return nil end
  return "not_measured"
end

------------------------------------------------------------------ identity
local function trim(s) s = s and s:match("^%s*(.-)%s*$"); return s ~= "" and s or nil end

-- a profile's `match`: a function (vendor firmware) or a list of declarative rules (16.11)
local function profile_matches(p, r)
  if type(p.match) == "function" then local ok, yes = pcall(p.match, sys); return ok and yes and "match" or nil end
  return require("lookout.config").match_rules(p.match, r)
end

-- "exact" needs a tested entry for this firmware family: the same OpenWrt major.minor for an
-- OpenWrt profile, any entry for vendor firmware (a profile without firmware.openwrt)
local function tested_here(P, r)
  if not P.tested or #P.tested == 0 then return false end
  if PL.declared(P) == "vendor" then return true end
  local mm = tostring(r.release_version or ""):match("^(%d+%.%d+)")
  if not mm then return false end
  for _, t in ipairs(P.tested) do
    if (t.status == nil or t.status == "works") and tostring(t.firmware or ""):find(mm, 1, true) then return true end
  end
  return false
end

function M.identity(cfg, sys_p)
  local b = sys_p and sys_p:board() or {}
  local ub = sys.ubus("system", "board") or {}
  local relf = sys.readf("/etc/openwrt_release") or ""
  local rel = type(ub.release) == "table" and ub.release or {}
  local mem = (sys.readf("/proc/meminfo") or ""):match("MemTotal:%s*(%d+)")
  local cpus = 0
  for line in (sys.readf("/proc/cpuinfo") or ""):gmatch("[^\n]+") do if line:match("^processor%s*:") then cpus = cpus + 1 end end
  local r = {
    board_name = trim(ub.board_name) or b.board_name,
    model = trim(ub.model) or b.model,
    release = trim(rel.description) or relf:match("DISTRIB_DESCRIPTION='([^']*)'"),
    release_version = trim(rel.version) or relf:match("DISTRIB_RELEASE='([^']*)'"),
    target = trim(rel.target) or relf:match("DISTRIB_TARGET='([^']*)'"),
    kernel = trim(ub.kernel) or b.kernel,
    hostname = trim(ub.hostname) or b.hostname,
    ram_bytes = mem and tonumber(mem) * 1024 or nil,
    cpus = cpus > 0 and cpus or nil,
  }
  -- profile and confidence
  local P = cfg.P or {}
  local id = P.id or cfg.profile or "generic"
  local matched_by = id ~= "generic" and ((cfg.src and cfg.src.profile == "auto") and profile_matches(P, r) or "config") or nil
  local confidence
  if id ~= "generic" then
    confidence = tested_here(P, r) and "exact" or "family"
  else
    local a, m = rel_version(r.release_version)
    -- registry-only profiles (data, no code) that claim this family of hardware
    local C = require "lookout.config"
    for _, pid in ipairs(C.PROFILES) do
      local q = C.profile(pid)
      if q and q.family and q.family.target and r.target and r.target == q.family.target then confidence = "family"; break end
    end
    if not confidence then
      confidence = (a and (a > 24 or (a == 24 and (m or 0) >= 10))) and "generic" or "unsupported"
    end
  end
  r.profile = { id = id, name = P.name, confidence = confidence, matched_by = matched_by, tested = P.tested and (function()
    local l = {}; for _, t in ipairs(P.tested) do l[#l + 1] = t.firmware end; return l end)() or nil }
  return r
end

------------------------------------------------------------------ run
local function det_of(dets, dom)
  for _, d in ipairs(dets) do if d.domain == dom and d.chosen then return d end end
  return { score = 0, why = "fallback" }
end

-- fixarg: the argument of the fix text when unavailable (a package command)
local function from_detect(id, group, d, src, arg, fixarg)
  if d.score > 0 then return check(id, group, "ok", nil, src, arg) end
  return check(id, group, "unavailable", d.why or "fallback", nil, fixarg)
end

local function count(l) local n = 0; for _ in pairs(l or {}) do n = n + 1 end; return n end

function M.run(ctx)
  local t0 = sys.now()
  local cfg = ctx.cfg
  local probes, dets, names = caps.select(ctx)
  local router = M.identity(cfg, probes.system)
  local P = cfg.P or {}
  platform = PL.open({ cfg = cfg })
  local checks = {}
  local function add(c) checks[#checks + 1] = c; return c end
  local function safe(fn, ...) local ok, a, b = pcall(fn, ...); if ok then return a, b end; return nil, "error" end

  -- internet and local network
  local topo = safe(probes.net.topology, probes.net) or {}
  local counters = safe(probes.net.counters, probes.net) or {}
  -- access point (config.lua): another router has the internet link, hands out addresses and
  -- answers DNS. What only that router can see is reported as ap_mode, whatever a probe found here
  local ap = cfg.topology == "ap"
  local wan_ok = not ap and cfg.wan ~= nil and topo.wan ~= nil
  local gw = ap and ((topo.uplink and topo.uplink.gateway) or cfg.gateway) or nil
  -- bridge mode (a modem passing the line through): counted at its internet-side port
  local bridge = ap and cfg.bridge
  if bridge then
    add(check("wan.detect", "internet", "unavailable", "bridge_mode", nil, gw and ("the router at " .. gw) or "another router"))
    add(check("wan.counters", "internet", counters[bridge] and "ok" or "unavailable", counters[bridge] and "bridge_mode" or "not_counted", probes.net.SRC, bridge))
  else
  add(wan_ok and check("wan.detect", "internet", "ok", nil, cfg.src and cfg.src.wan, cfg.wan)
      or check("wan.detect", "internet", "unavailable", ap and "ap_mode" or "no_wan", nil, gw and ("the router at " .. gw) or "another router"))
  local hws = wan_ok and probes.net.hw_status and safe(probes.net.hw_status, probes.net) or nil
  if wan_ok and counters[cfg.wan] and hws and hws.offload and not hws.ethtool then
    add(check("wan.counters", "internet", "degraded", "offload_no_ethtool", nil, pkg("ethtool")))
  elseif wan_ok and counters[cfg.wan] then add(check("wan.counters", "internet", "ok", nil, probes.net.SRC, cfg.wan))
  else add(check("wan.counters", "internet", "unavailable", ap and "ap_mode" or wan_ok and "not_counted" or "no_wan", nil, cfg.wan)) end
  end
  local segs = topo.segments or {}
  add(#segs > 0 and check("lan.segments", "lan", "ok", nil, probes.net.SRC, segs[1].ifname) or check("lan.segments", "lan", "unavailable", "no_lan"))

  -- hosts
  local hd = det_of(dets, "hosts")
  local n4 = hd.score > 0 and #(safe(probes.hosts.neighbours, probes.hosts, { family = 4 }) or {}) or 0
  add(from_detect("hosts.neigh", "lan", hd, probes.hosts.SRC, n4 == 1 and "1 device" or (n4 .. " devices")))
  local leases = safe(probes.hosts.leases, probes.hosts) or {}
  local srcs, seen = {}, {}
  for _, l in ipairs(leases) do if l.hostname and l.source and not seen[l.source] then seen[l.source] = true; srcs[#srcs + 1] = l.source end end
  add(#srcs > 0 and check("hosts.leases", "lan", "ok", nil, table.concat(srcs, "+"), table.concat(srcs, ", ")) or check("hosts.leases", "lan", "degraded", "no_names"))
  local ports = safe(probes.hosts.ports, probes.hosts)
  add(ports and check("hosts.ports", "lan", "ok", nil, "fdb") or check("hosts.ports", "lan", "unavailable", "no_fdb"))

  -- Wi-Fi
  local radios = safe(probes.wifi.radios, probes.wifi) or {}
  add(#radios > 0 and check("wifi.radios", "wifi", "ok", nil, probes.wifi.SRC, #radios) or check("wifi.radios", "wifi", "unavailable", "no_radios"))
  local ws = add(from_detect("wifi.stations", "wifi", det_of(dets, "wifi"), probes.wifi.SRC, probes.wifi.SRC, pkg("iw")))
  ws.retries = ws.status == "ok" and probes.wifi.RETRIES or nil

  -- connections
  local fd = det_of(dets, "flows")
  add(from_detect("flows.table", "connections", fd, probes.flows.SRC))
  if fd.score > 0 then
    -- fw_nft reads fw4's live flowtable (hardware only when it has `flags offload`); the flows
    -- probe only knows the UCI settings and profile quirks
    local off
    if probes.fw.offload then
      local o = safe(probes.fw.offload, probes.fw)
      if o then off = { software = o.software, hardware = o.hardware, wed = o.wed } end
    end
    off = off or safe(probes.flows.offload, probes.flows) or {}
    local q = cfg.quirks or {}
    local why = M.offload_why(off, q)
    local c = add(check("flows.offload", "connections", why and "degraded" or "ok", why, probes.flows.SRC))
    c.offload = off
    if q.flow_bytes ~= false then M.coverage(c, ctx.coverage) end
  else
    add(check("flows.offload", "connections", "unavailable", "no_flows"))
  end

  -- DNS and ad block
  local dd = det_of(dets, "dns")
  local dsrc = probes.dns.SRC
  if dsrc == "none" or dd.score <= 1 then add(check("dns.source", "dns", "unavailable", dd.why == "fallback" and "no_dns_source" or dd.why or "no_dns_source"))
  elseif dd.score >= 10 then add(check("dns.source", "dns", "ok", nil, dsrc, dsrc))
  else add(check("dns.source", "dns", "degraded", dd.why, dsrc, dsrc)) end
  do -- whether the source sees every client (AdGuard behind dnsmasq sees only the router)
    local c = checks[#checks]
    local st = c.status ~= "unavailable" and safe(probes.dns.status, probes.dns)
    if type(st) == "table" then
      c.all_clients = st.covers_all_clients
      if st.covers_all_clients == false and c.status == "ok" then
        c.status, c.why = "degraded", st.note or "not_all_clients"
        c.summary, c.fix = TXT.say("dns.source", c.why, dsrc)
      end
    end
  end
  local ad = det_of(dets, "adblock")
  local ac
  if probes.adblock.read_only and ad.score > 0 then
    -- AdGuard Home blocks; lookout shows its state and never changes it (plan 8.5)
    ac = add(check("adblock.engine", "adblock", "ok", "read_only", probes.adblock.SRC))
    ac.managed = false
  else
    ac = add(from_detect("adblock.engine", "adblock", ad, probes.adblock.SRC))
    ac.managed = ac.status == "ok" or nil
  end

  -- actions
  add(from_detect("fw.block", "actions", det_of(dets, "fw"), probes.fw.SRC, probes.fw.SRC))
  local tcpd = sys.exists("/usr/sbin/tcpdump") or sys.exists("/usr/bin/tcpdump")
  add(tcpd and check("capture.tool", "actions", "ok", nil, "tcpdump") or check("capture.tool", "actions", "unavailable", "tcpdump_missing", nil, pkg("tcpdump-mini")))

  -- discovery, crash, map, sync, IPv6
  add(sys.exists(cfg.data_dir .. "/mdns.off") and check("mdns.socket", "discovery", "unavailable", "off") or check("mdns.socket", "discovery", "ok", nil, "lookout"))
  local cd = det_of(dets, "crash")
  local cc = cd.score > 0 and check("crash.pstore", "crash", "ok", cd.why == "crash_kept" and "crash_kept" or nil, probes.crash.SRC)
             or check("crash.pstore", "crash", "unavailable", cd.why or "no_pstore")
  if cc.status == "ok" then cc.why = nil end
  add(cc)
  add(require("lookout.analytics.geo").path(cfg) and check("geo.db", "map", "ok", nil, "geo.bin") or check("geo.db", "map", "unavailable", "geo_db_missing"))
  -- cloud sync: any enabled upload destination (sync/sinks.lua; turso.env counts until migrated)
  local push
  local okS, sinks = pcall(require("lookout.sync.sinks").list, cfg)
  for _, s in ipairs(okS and sinks or {}) do if s.enabled and s.type ~= "metrics" then push = s; break end end
  add(push and (push.id == "turso" and check("sync.config", "sync", "ok", nil, "turso", "Turso") or check("sync.config", "sync", "ok", nil, push.type, push.id))
      or check("sync.config", "sync", "unavailable", "not_configured"))
  local n6 = #(safe(probes.hosts.neighbours, probes.hosts, { family = 6, ifname = cfg.lan }) or {})
  add(n6 > 0 and check("net.ipv6", "lan", "ok", nil, probes.hosts.SRC) or check("net.ipv6", "lan", "unavailable", "no_ipv6"))

  -- system
  local mb = router.ram_bytes and math.floor(router.ram_bytes / 1048576)
  add(not mb and check("sys.ram", "system", "degraded", "unknown") or mb >= 128 and check("sys.ram", "system", "ok", nil, "meminfo", mb)
      or check("sys.ram", "system", "degraded", mb < 64 and "very_low_ram" or "low_ram", "meminfo", mb))
  add(router.cpus and check("sys.cpu", "system", "ok", nil, "cpuinfo", router.cpus) or check("sys.cpu", "system", "degraded", "unknown"))
  add(sys.time() > 1704067200 and check("sys.clock", "system", "ok") or check("sys.clock", "system", "degraded", "clock_unset"))
  add(sys.stat("/etc/ssl/certs") and check("sys.runtime", "system", "ok") or check("sys.runtime", "system", "degraded", "no_ca_certs", nil, pkg("ca-bundle")))

  -- hardware tier and topology
  local tier = not router.ram_bytes and "standard" or (mb >= 256 and (router.cpus or 2) >= 2) and "full" or mb >= 128 and "standard" or "light"
  local topology = ap and "ap" or (cfg.topology == "router" or wan_ok) and "router" or (#segs > 0 and "ap") or "unknown"
  if ap then
    for _, c in ipairs(checks) do
      if M.AP_OFF[c.id] and c.why ~= "ap_mode" and not (bridge and c.id:match("^wan%.")) then
        c.status, c.why, c.src = "unavailable", "ap_mode", nil
        c.summary, c.fix = TXT.say(c.id, "ap_mode")
        c.offload, c.coverage_pct, c.measured, c.managed, c.all_clients = nil, nil, nil, nil, nil
      end
    end
  end

  local vendor = {}
  for _, v in ipairs(ctx.vendor or {}) do if v.cap then vendor[#vendor + 1] = v.cap end end
  local report = { v = M.V, ts = sys.time(), running = false, duration_ms = math.floor((sys.now() - t0) * 1000 + 0.5),
                   router = router, topology = topology, tier = tier, probes = names, detections = dets, checks = checks, vendor = vendor }
  return report, probes
end

-- plain text for a terminal
function M.text(r)
  local o = {}
  local p = r.router.profile
  o[#o + 1] = string.format(TXT.CONFIDENCE[p.confidence] or "%s", p.name or r.router.model or p.id)
  o[#o + 1] = string.format("router: %s | %s | %s | tier %s, topology %s", r.router.model or "?", r.router.release or "?", r.router.target or "?", r.tier, r.topology)
  local mark = { ok = "ok  ", degraded = "WARN", unavailable = "--  " }
  for _, c in ipairs(r.checks) do
    o[#o + 1] = string.format("[%s] %-18s %s%s", mark[c.status] or "?", c.id, c.summary or (c.why or ""), c.src and ("  (" .. c.src .. ")") or "")
    if c.status ~= "ok" and c.fix then o[#o + 1] = "                          fix: " .. (c.fix.text or "") .. (c.fix.cmd and ("  " .. c.fix.cmd) or "") end
  end
  return table.concat(o, "\n") .. "\n"
end

return M
