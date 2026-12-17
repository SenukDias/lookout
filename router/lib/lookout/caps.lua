-- caps: probe selection and the runtime `caps` object (plan sections 2, 4 and 16.3).
--
-- select(ctx, opts) is the one probe selection mechanism (lookoutd via doctor.run, the doctor
-- CLI, dev/probe-dump.lua, the tests). Domain by domain in DOMAINS order (later domains see the
-- probes already chosen in ctx.probes: hosts_fdb asks ctx.probes.net for the bridges,
-- adblock_hosts looks at ctx.probes.dns), it runs detect(ctx) of every installed candidate and
-- ranks them: a pinned probe first whatever its score, then the highest score > 0, ties in
-- CANDIDATES order. new(ctx) is tried in that order; if it fails the next one is used. When no
-- candidate is usable the domain's FALLBACK module is used anyway (core domains only), so the
-- analytics always have an object to call and the doctor reports the domain unavailable.
-- Optional domains (leases, ports, dns_setup, storage) have no fallback and may stay empty.
-- Candidates that are not installed (phase 8 probes) are skipped quietly: dropping a new
-- probes/<name>.lua into the tree is enough for it to be considered.
--
-- Pins: opts.pins, else cfg["probe_" .. domain], cfg.probes[domain] (UCI/tests), then the
-- profile's probes[domain]. A pinned probe that is missing or whose new() fails falls back to
-- the ranking. The pin "none" switches a domain off (no probe, no fallback).
--
-- The chosen objects get SRC, DOMAIN, NAME, SCORE, WHY and RETRIES stamped on them. The hosts
-- probe is returned composed with the leases (DHCP) and ports (bridge FDB) probes, so the
-- analytics see the one hosts_p of plan section 4: neighbours() from hosts, leases() from both,
-- ports() from ports when chosen.
--
-- reduce(report) turns a doctor report (doctor.lua) into the `caps` object of schema v2:
-- per feature { ok, src, why } plus a few feature-specific fields. Nothing else decides caps,
-- so the doctor report, Settings → Health and the dashboard can never disagree.
--
-- Public: DOMAINS, CANDIDATES, FALLBACK, FEATURES, load(name),
--         select(ctx, opts) -> chosen, detections, names
--           opts = { domains, candidates, pins, fallback, require }   (all optional; tests)
--           chosen      domain -> probe object (ctx.probes is filled as it goes)
--           detections  { { domain, name, score, why, pinned, chosen, error } } in the order run
--           names       domain -> chosen module name
--         reduce(report) -> caps
local M = {}

M.DOMAINS = { "system", "net", "wifi", "hosts", "leases", "ports", "flows", "dns_setup", "dns", "adblock", "fw", "crash", "storage" }

-- first choice first; equal scores keep this order
M.CANDIDATES = {
  system    = { "system_ubus", "system_proc" },
  net       = { "net_ubus", "net_proc" },
  wifi      = { "wifi_hostapd", "wifi_iwinfo", "wifi_iw" },
  hosts     = { "hosts_neigh" },
  leases    = { "hosts_leases" },
  ports     = { "hosts_fdb" },
  flows     = { "flows_procfs", "flows_nlbwmon" },
  dns_setup = { "dnsmasq_uci" },
  dns       = { "dns_adguard", "dns_dnsmasq", "dns_none" },
  adblock   = { "adblock_adguard", "adblock_hosts" },
  fw        = { "fw_nft", "fw_iptables" },
  crash     = { "crash_ramoops", "crash_pstore" },
  storage   = { "storage" },
}
M.FALLBACK = { system = "system_proc", net = "net_proc", wifi = "wifi_iw", hosts = "hosts_neigh", flows = "flows_procfs",
               dns = "dns_none", adblock = "adblock_hosts", fw = "fw_iptables", crash = "crash_pstore" }

local function loader(req)
  req = req or require
  return function(name)
    local ok, mod = pcall(req, "lookout.probes." .. name)
    if ok and type(mod) == "table" and type(mod.detect) == "function" and type(mod.new) == "function" then return mod end
    return nil
  end
end
M.load = loader()

local function detect(mod, ctx)
  local ok, score, why = pcall(mod.detect, ctx)
  if not ok then return 0, "detect_error", tostring(score) end
  return tonumber(score) or 0, why
end

-- hosts: neighbours() from the hosts probe, leases() merged with the DHCP probe's, ports() from the FDB probe
local function compose(primary, leases, ports)
  if not leases and not ports then return primary end
  local o = setmetatable({}, { __index = primary })
  function o.leases(_)
    local out = {}
    for _, p in ipairs({ primary, leases }) do
      if p and p.leases then local ok, l = pcall(p.leases, p); if ok and type(l) == "table" then for _, x in ipairs(l) do out[#out + 1] = x end end end
    end
    return out
  end
  function o.ports(_)
    if ports then local ok, r, meta = pcall(ports.ports, ports); if ok and r then return r, meta end end
    return primary:ports()
  end
  return o
end

local function pin_of(ctx, opts, dom)
  if opts.pins then return opts.pins[dom] end
  local cfg = ctx.cfg or {}
  return cfg["probe_" .. dom] or (type(cfg.probes) == "table" and cfg.probes[dom])
         or (type(cfg.P) == "table" and type(cfg.P.probes) == "table" and cfg.P.probes[dom]) or nil
end

function M.select(ctx, opts)
  opts = opts or {}
  ctx.probes = ctx.probes or {}
  local load = opts.require and loader(opts.require) or M.load
  local cands, fallback = opts.candidates or M.CANDIDATES, opts.fallback or M.FALLBACK
  local chosen, det, names = {}, {}, {}
  for _, dom in ipairs(opts.domains or M.DOMAINS) do
    local pin = pin_of(ctx, opts, dom)
    if pin == "none" then   -- a profile switching an optional domain off
      det[#det + 1] = { domain = dom, name = "none", score = 0, why = "disabled", pinned = true }
    else
      local list = {}
      if pin then list[1] = pin end
      for _, n in ipairs(cands[dom] or {}) do if n ~= pin then list[#list + 1] = n end end
      local ranked = {}
      for i, name in ipairs(list) do
        local mod = load(name)
        if mod then
          local score, why, err = detect(mod, ctx)
          local d = { domain = dom, name = name, score = score, why = why, pinned = name == pin }
          if err then d.error = err end
          det[#det + 1] = d
          if name == pin or score > 0 then ranked[#ranked + 1] = { d = d, mod = mod, i = i } end
        elseif name == pin then
          det[#det + 1] = { domain = dom, name = name, score = 0, why = "not_installed", pinned = true }
        end
      end
      table.sort(ranked, function(a, b)
        if a.d.pinned ~= b.d.pinned then return a.d.pinned end
        if a.d.score ~= b.d.score then return a.d.score > b.d.score end
        return a.i < b.i
      end)
      -- nothing usable: the fallback, keeping its own detection entry when it was tried
      local fb = fallback[dom]
      local fb_mod = fb and load(fb) or nil
      if fb_mod then
        local d
        for _, x in ipairs(det) do if x.domain == dom and x.name == fb then d = x end end
        if not d then d = { domain = dom, name = fb, score = 0, why = "fallback", pinned = false }; det[#det + 1] = d end
        local seen = false
        for _, r in ipairs(ranked) do if r.d == d then seen = true end end
        if not seen then ranked[#ranked + 1] = { d = d, mod = fb_mod } end
      end
      for _, r in ipairs(ranked) do
        local ok, obj, err = pcall(r.mod.new, ctx)
        if ok and type(obj) == "table" then
          r.d.chosen = true
          obj.SRC, obj.DOMAIN, obj.NAME, obj.SCORE, obj.WHY = r.mod.SRC, dom, r.d.name, r.d.score, r.d.why
          obj.RETRIES = r.mod.RETRIES
          chosen[dom] = obj; ctx.probes[dom] = obj; names[dom] = r.d.name
          break
        end
        r.d.error = "new_failed: " .. tostring(ok and err or obj)
      end
    end
  end
  if chosen.hosts then
    chosen.hosts = compose(chosen.hosts, chosen.leases, chosen.ports)
    ctx.probes.hosts = chosen.hosts
  end
  return chosen, det, names
end

-- Probes that another chosen probe re-requires at runtime (sample/ping/helpers).
local PROBE_DEPS = {
  system_ubus = "system_proc",
  net_ubus = "net_proc",
  wifi_iwinfo = "wifi_iw",
  flows_nlbwmon = "flows_procfs",
}

-- Unload candidate/fallback probe modules not in chosen_names (domain -> name) so unselected
-- probes are not kept resident in Lua heap on low-RAM routers.
function M.unload_unused(chosen_names)
  if type(chosen_names) ~= "table" then return end
  local keep = {}
  for _, name in pairs(chosen_names) do
    if type(name) == "string" then
      keep[name] = true
      local dep = PROBE_DEPS[name]
      if dep then keep[dep] = true end
    end
  end
  for _, list in pairs(M.CANDIDATES) do
    for i = 1, #list do
      local name = list[i]
      if not keep[name] then package.loaded["lookout.probes." .. name] = nil end
    end
  end
  for _, name in pairs(M.FALLBACK) do
    if not keep[name] then package.loaded["lookout.probes." .. name] = nil end
  end
  if not keep["dns_adguard"] and not keep["adblock_adguard"] and not package.loaded["lookout.adguard_setup"] then
    package.loaded["lookout.probes.adguard"] = nil
  end
end

------------------------------------------------------------------ caps
-- feature -> the doctor check it is read from
M.FEATURES = {
  { "wifi", "wifi.stations" }, { "wifi_retries", "wifi.stations" }, { "wired_hosts", "hosts.neigh" },
  { "host_rates" }, { "flows", "flows.table" }, { "flow_bytes", "flows.offload" },
  { "dns", "dns.source" }, { "dns_blocked" }, { "adblock", "adblock.engine" }, { "block", "fw.block" },
  { "capture", "capture.tool" }, { "crash", "crash.pstore" }, { "mdns", "mdns.socket" }, { "geo", "geo.db" },
  { "sync", "sync.config" }, { "ipv6", "net.ipv6" },
}

local function ok(c) return c ~= nil and c.status ~= "unavailable" end

function M.reduce(report)
  local by = {}
  for _, c in ipairs(report.checks or {}) do by[c.id] = c end
  local function cap(id)
    local c = by[id]
    if not c then return { ok = false, why = "not_checked" } end
    return { ok = ok(c), src = c.src, why = (not ok(c) or c.status == "degraded") and c.why or nil }
  end
  local caps = { profile = report.router and report.router.profile and report.router.profile.id or nil }
  caps.wifi = cap("wifi.stations")
  local ws = by["wifi.stations"]
  caps.wifi_retries = (ok(ws) and ws.retries) and { ok = true, src = ws.src } or { ok = false, why = ok(ws) and "not_reported" or (ws and ws.why) or "not_checked" }
  caps.wired_hosts = cap("hosts.neigh")
  local ports = by["hosts.ports"]
  -- the bridge FDB tells wired hosts from Wi-Fi ones behind the same bridge
  if caps.wired_hosts.ok and ok(ports) and caps.wired_hosts.src then caps.wired_hosts.src = caps.wired_hosts.src .. "+fdb" end
  caps.host_rates = { ok = ok(ws) or ok(ports), src = (ok(ws) and ok(ports)) and "station,port" or ok(ws) and "station" or ok(ports) and "port" or nil,
                      wired = ok(ports) and "port" or nil, why = not (ok(ws) or ok(ports)) and "no_rate_source" or nil }
  caps.flows = cap("flows.table")
  local fo = by["flows.offload"]
  -- byte figures are usable only when measured: coverage_pct >= 90 (analytics/coverage.lua)
  local good = ok(by["flows.table"]) and fo ~= nil and fo.status == "ok" and (fo.coverage_pct or 0) >= 90
  local apm = by["flows.table"] and by["flows.table"].why == "ap_mode"
  caps.flow_bytes = { ok = good, why = not good and ((apm and "ap_mode") or (not ok(by["flows.table"]) and "no_flows") or (fo and fo.coverage_pct == nil and fo.status == "ok" and "not_measured")
                                                       or (fo and fo.why) or "not_measured") or nil,
                      coverage_pct = fo and fo.coverage_pct or nil, measured = fo and fo.measured or nil,
                      offload = (fo and fo.offload and next(fo.offload) ~= nil) and fo.offload or nil }
  caps.dns = cap("dns.source")
  if by["dns.source"] then caps.dns.all_clients = by["dns.source"].all_clients end
  caps.adblock = cap("adblock.engine")
  if caps.adblock.ok then caps.adblock.managed = by["adblock.engine"].managed ~= false end
  caps.dns_blocked = (caps.dns.ok and caps.adblock.ok) and { ok = true }
                     or { ok = false, why = caps.dns.why == "ap_mode" and "ap_mode" or not caps.dns.ok and "no_dns" or "no_adblock" }
  caps.block = cap("fw.block")
  caps.capture = cap("capture.tool")
  caps.crash = cap("crash.pstore")
  caps.mdns = cap("mdns.socket")
  caps.geo = cap("geo.db")
  caps.sync = cap("sync.config")
  caps.ipv6 = cap("net.ipv6")
  caps.vendor = report.vendor or {}
  return caps
end

return M
