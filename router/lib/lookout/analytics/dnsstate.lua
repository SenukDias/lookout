-- analytics/dnsstate: what the DNS log says. Per-IP lookups (decaying), the address -> name map
-- that names conntrack destinations, apps looked up recently ("using now"), today's counters
-- and the per-day domain lists. Events come from the DNS probe (L.probes.dns: poll / seed).
-- Public:
--   init(L)
--   dns                     the state table: byip, apps, ip2dom/old (two generations), lastq,
--                           recent/recentfg (ip -> app -> ts), cn/cnip (CNAME chain)
--   dns.put(name, answer)   one answer line; dns.name(ip) -> name or nil
--   read()                  new log lines since the last call (every tick)
--   seed()                  at startup: learn addresses from the existing log without counting
--   decay()                 ~37 min half-life for the per-IP and per-app counts
local sys = require "lookout.sys"
local U = require "lookout.util"
local Q = require "lookout.sync.queue"
local A = require "lookout.analytics.apps"
local LANS = require "lookout.lans"
local Days = require "lookout.analytics.days"
local full6, now = U.full6, sys.now

local M = {}
local L, P, D, activity
local SAMPLE_S, SILENT_S = 30, 120
function M.init(L_)
  L, P = L_, L_.P; D = L.probes.dns
  activity = { last_query = sys.time(), rises = 0 }
end

local dns = { off = 0, byip = {}, apps = {}, ip2dom = {}, old = {}, ndom = 0, lastq = {}, nlq = 0, recent = {}, recentfg = {}, cn = nil, cnip = false,
              -- apps that keep connections open in the background; they never count as time in apps
              sys = A.SYSTEM }
M.dns = dns
function M.erase(keys)
  for key in pairs(keys) do dns.byip[key], dns.recent[key], dns.recentfg[key] = nil, nil, nil end
  for dom, key in pairs(dns.lastq) do
    if keys[key] then dns.lastq[dom] = nil; dns.nlq = dns.nlq - 1 end
  end
end
-- one dnsmasq answer line. An alias is logged as "reply www.x.com is <CNAME>" and the
-- addresses that follow belong to the name the device asked for, not to the CDN name at
-- the end of the chain (d123.cloudfront.net, x.l.google.com). Never let a system or
-- unknown name overwrite an address already known to belong to an app.
function dns.put(d2, ans)
  d2 = d2:lower()
  if ans == "<CNAME>" then
    if not dns.cn or dns.cnip then dns.cn = d2 end
    dns.cnip = false
    return
  end
  if not (ans:match("^%d+%.%d+%.%d+%.%d+$") or ans:find(":")) then return end
  ans = full6(ans)
  local name = dns.cn or d2
  dns.cnip = dns.cn ~= nil
  local had = dns.ip2dom[ans] or dns.old[ans]
  if had and had ~= name then
    local a0 = A.appof(had)
    if a0 and not dns.sys[a0] then local a1 = A.appof(name); if not a1 or dns.sys[a1] then return end end
  end
  if not dns.ip2dom[ans] then dns.ndom = dns.ndom + 1 end
  dns.ip2dom[ans] = name
end
function dns.name(ip) local n = dns.ip2dom[ip]; if n then return n end
  n = dns.old[ip]; if n then dns.ip2dom[ip] = n; dns.ndom = dns.ndom + 1 end; return n end

-- one poll of the DNS probe (L.probes.dns: dns_p:poll() events, plan section 4)
local function dnsread()
  local evs = D:poll()
  local perdom = L.perdom
  for _, e in ipairs(evs) do
    local kind = e.kind
    if kind == "query" then
      activity.last_query, activity.rises, activity.since = sys.time(), 0, nil
      dns.cn = nil
      local dom, ip = e.name, e.client
      -- a device that asks over IPv6 counts under its own key (its IPv4 address, or its MAC when
      -- it has none): lookoutd's L.v6key, on a router that reads every network it serves
      local k6 = L.v6key
      if k6 and ip and ip:find(":", 1, true) then ip = k6[full6(ip)] or ip end
      if e.qtype == "A" and ip and dom ~= "localhost" then
        P.today.dns = P.today.dns + 1
        local key = L.v6nb and L.v6nb[e.client]
        local mac = LANS.mac(L, ip) or LANS.mac(L, key) or (key and L.privacy and L.privacy[key] and key)
        local private = L.privacy and mac and L.privacy[mac]
        if dns.lastq[dom] == nil then dns.nlq = dns.nlq + 1 end
        dns.lastq[dom] = not private and ip  -- who asked, for ad block counts
        local t = not private and dns.byip[ip]
        if not t then t = {}; if not private then dns.byip[ip] = t end end
        t[dom] = (t[dom] or 0) + 1
        local app = A.appof(dom)
        if app and not private then  -- for "using now"
          local r = dns.recent[ip] or {}; dns.recent[ip] = r; r[app] = now()
          if not A.background(dom) then local rf = dns.recentfg[ip] or {}; dns.recentfg[ip] = rf; rf[app] = now() end
        end
        if not private then Q.uprow("dns", math.floor(now()), mac, mac == ip and e.client or ip, dom, app) end
        if mac and not private then
          local dd = Days.daydev(mac); dd.q = dd.q + 1
          if perdom then   -- per-device site lists (cfg.per_device_domains)
            if dd.dom[dom] then dd.dom[dom] = dd.dom[dom] + 1
            elseif dd.nd < 400 then dd.dom[dom] = 1; dd.nd = dd.nd + 1
            else dd.dom["(other)"] = (dd.dom["(other)"] or 0) + 1 end
          end
          if app then dd.app[app] = (dd.app[app] or 0) + 1 end
        end
        if app then Days.DAY.apps[app] = (Days.DAY.apps[app] or 0) + 1 end
        if app then
          dns.apps[app] = (dns.apps[app] or 0) + 1
          local ta = t["@" .. app]; t["@" .. app] = (ta or 0) + 1
        end
      end
    elseif kind == "blocked" then  -- answered from the ad block list
      local bd = e.name
      P.today.blocked = (P.today.blocked or 0) + 1; Days.DAY.blocked = (Days.DAY.blocked or 0) + 1
      local bk = Days.DAY.blk or {}; Days.DAY.blk = bk
      if bk[bd] then bk[bd] = bk[bd] + 1 elseif (Days.DAY.nblk or 0) < 300 then bk[bd] = 1; Days.DAY.nblk = (Days.DAY.nblk or 0) + 1 end
      local mac = LANS.mac(L, dns.lastq[bd] or "")
      if mac and not (L.privacy and L.privacy[mac]) then local dd = Days.daydev(mac); dd.blk = (dd.blk or 0) + 1 end
    elseif kind == "answer" or kind == "cname" or kind == "failed" then
      if e.cached then P.today.cached = P.today.cached + 1 end
      if kind == "failed" then P.today.fail = P.today.fail + 1 else dns.put(e.name, e.value) end
    else
      dns.cn = nil
      if kind == "forwarded" then P.today.fwd = P.today.fwd + 1 end
    end
  end
  -- two generations, so a long stream whose address was learned an hour ago keeps its name
  if dns.ndom > 8000 then dns.old = dns.ip2dom; dns.ip2dom = {}; dns.ndom = 0 end
  if dns.nlq > 4000 then dns.lastq = {}; dns.nlq = 0 end
end

function M.health(ctx)
  if not activity then return {} end
  local t, ds = ctx.t, ctx.dns_status
  if not t or not ds or ds.logging ~= true or not D or not D.activity then
    activity.last_query, activity.at, activity.total, activity.rises, activity.since = t or sys.time(), nil, nil, 0, nil
    return {}
  end
  local interval = D.activity_interval_s or SAMPLE_S
  if not activity.at or t < activity.at or t - activity.at >= interval then
    local ok, total = pcall(D.activity, D)
    if not ok or type(total) ~= "number" then total = nil end
    local elapsed = activity.at and t - activity.at
    if total and activity.total and elapsed >= interval and elapsed <= interval * 2 and total > activity.total then
      activity.rises = activity.rises + 1
    else
      activity.rises, activity.since = 0, nil
    end
    activity.at, activity.total = t, total
  end
  if activity.rises < 2 or t - activity.last_query < SILENT_S then return {} end
  activity.since = activity.since or t
  return { { id = "dns_silent", level = "warn", since = activity.since,
    text = "Devices are still looking up sites, but app and site activity stopped updating.", action = "setup:features" } }
end

-- on start, read the existing log only to learn which IP belongs to which name; counting it
-- again would double today's lookups, re-send rows to Turso and mark every app "just looked up"
local function dnsseed()
  for _, e in ipairs(D:seed()) do
    if e.kind == "answer" or e.kind == "cname" or e.kind == "failed" then dns.put(e.name, e.value) else dns.cn = nil end
  end
end

local function dnsdecay() -- ~37 min half-life so "recent" means roughly the last hour
  for ip, t in pairs(dns.byip) do
    local any = false
    for k, v in pairs(t) do v = v * 0.83; if v < 0.5 then t[k] = nil else t[k] = v; any = true end end
    if not any then dns.byip[ip] = nil end
  end
  for k, v in pairs(dns.apps) do v = v * 0.83; if v < 0.5 then dns.apps[k] = nil else dns.apps[k] = v end end
end
M.read, M.seed, M.decay = dnsread, dnsseed, dnsdecay

return M
