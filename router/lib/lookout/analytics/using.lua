-- analytics/using: the conntrack scan. Per device: the top flows (state.devices[].flows), the
-- live connections feed, and "using now" (open connections per app / site, new ones since
-- the last scan, a P2P guess); destinations per device for the data map (geo.lua).
-- Connections come from the flows probe (L.probes.flows: flows_p:scan / limits, plan section 4).
-- Public:
--   init(L)
--   ct                      { seen, feed, byip, count, max, using, dl }
--   scan(v6map)             one conntrack pass (v6map: IPv6 address -> device key: its IPv4
--                           address, or its MAC when it has none, lans.lua)
-- A device's source address is on the LAN (cfg.lan4), or, on a router that reads every network it
-- serves (lookoutd: L.lanip, lans.lua), on one of those; a destination on any of them is not the
-- internet (traffic between two of its networks).
--   now_for(ip, t)          -> ua, cu: the "using now" list of one device (apps by open
--                           connections, then recent lookups) and its raw connection summary
-- Byte deltas (phase 8): per internet-bound flow, the growth of its conntrack byte counters since
-- the previous scan. Their sum goes to analytics/coverage.lua (how much of the WAN traffic the
-- counters see); per device and per app they are kept in ct.dbytes / ct.appbytes for the last
-- scan (ct.dt seconds), used only when coverage says the counters are usable.
--   ct.dbytes[ip] = { up, down }   bytes since the last scan (up = original direction)
--   ct.appbytes[ip] = { [app] = bytes }
local sys = require "lookout.sys"
local U = require "lookout.util"
local Q = require "lookout.sync.queue"
local A = require "lookout.analytics.apps"
local LANS = require "lookout.lans"
local DNS = require "lookout.analytics.dnsstate"
local COV = require "lookout.analytics.coverage"
local Days = require "lookout.analytics.days"
local ring = U.ring
local dns = DNS.dns
local floor = math.floor
local smatch, sbyte, ssub = string.match, string.byte, string.sub
local tsort, tremove = table.sort, table.remove
local tonumber, pairs, ipairs, next, type = tonumber, pairs, ipairs, next, type

local M = {}
local L, cfg, LAN4, F, MEASURE
local fby_src, src_dev, seen_count, had_prev_flag, lastscan = {}, {}, 0, false, nil
local sweep_after
local fresh_at = {}                                               -- dev -> { [rk] = ts }
local resume, baseline, erased = {}, {}, {}
local PREV_TTL, SEEN_TTL = 120, 60                                -- survive transient /proc/net/nf_conntrack seq_file skips
function M.init(L_)
  L, cfg = L_, L_.cfg; LAN4 = cfg.lan4 or "^192%.168%."; F = L.probes.flows
  -- byte deltas are pointless where the profile says the counters are stale (hardware fast path)
  MEASURE = not (cfg.quirks and cfg.quirks.flow_bytes == false)
  fby_src, src_dev, seen_count, had_prev_flag, lastscan = {}, {}, 0, false, nil
  sweep_after = nil
  fresh_at = {}
  resume, baseline, erased = {}, {}, {}
end

local ct = { seen = {}, feed = {}, byip = {}, count = 0, max = 0, using = {}, dbytes = {}, appbytes = {}, urates = {} }
M.ct = ct
function M.resume(mac, erase)
  resume[mac] = true
  if erase then erased[mac] = true end
end

function M.erase(keys)
  for _, k in ipairs({ "byip", "using", "dbytes", "appbytes", "urates", "dl" }) do
    if ct[k] then for key in pairs(keys) do ct[k][key] = nil end end
  end
  for key in pairs(keys) do fresh_at[key] = nil end
  for src, dev in pairs(src_dev) do
    if keys[dev] then
      local sflows = fby_src[src]
      if sflows then
        for _, sd in pairs(sflows) do
          for _, rec in pairs(sd) do
            if rec[1] then seen_count = seen_count - 1 end
          end
        end
        fby_src[src] = nil
      end
      src_dev[src] = nil
    end
  end
  for i = #ct.feed, 1, -1 do if keys[ct.feed[i][2]] then tremove(ct.feed, i) end end
end

local TOP_FLOWS = 20

local function cmp_byip(a, b) return a[4] > b[4] end
local function cmp_top_rb(a, b)
  if a[3] ~= b[3] then return a[3] > b[3] end
  if a[2] ~= b[2] then return a[2] > b[2] end
  return a[1] < b[1]
end
local function cmp_top_norb(a, b)
  if a[3] ~= b[3] then return a[3] > b[3] end
  if a[2] ~= b[2] then return a[2] > b[2] end
  return false
end
local function cmp_fresh(a, b)
  if a[3] ~= b[3] then return a[3] > b[3] end
  return a[1] < b[1]
end
local function cmp_rates(a, b)
  local sa, sb = a[3] + a[4], b[3] + b[4]
  if sa ~= sb then return sa > sb end
  return a[1] < b[1]
end
local function cmp_now(a, b)
  if a[2] ~= b[2] then return a[2] > b[2] end
  return a[3] > b[3]
end

local function top(m, k, rb, pfx)
  local l, n = {}, 0
  if rb then
    for x, c in pairs(m) do
      local b = rb[pfx .. x]
      n = n + 1; l[n] = { x, c, b and (b[3] + b[4]) or 0 }
    end
    tsort(l, cmp_top_rb)
  else
    for x, c in pairs(m) do
      n = n + 1; l[n] = { x, c, 0 }
    end
    tsort(l, cmp_top_norb)
  end
  for i = n, k + 1, -1 do l[i] = nil end
  local lim = n < k and n or k
  for i = 1, lim do local e = l[i]; e[3] = nil end
  return l
end

local function ctscan(v6map)
  local byip, use, dls = {}, {}, {}
  local dbytes, appb, total, acct = {}, {}, 0, false
  local offsets, aggregate, dcache, scache, devctx = {}, {}, {}, {}, {}
  local lanip, ip2mac, privacy, lan_ip = L.lanip, L.ip2mac, L.privacy, cfg.lan_ip
  local had_seen = seen_count > 0
  local had_prev = had_prev_flag
  local base_src_map = baseline
  local has_base = next(base_src_map) ~= nil
  local map = L.geo_enabled ~= false
  local save_sites = L.perdom and COV.good()
  local tstart = sys.now()
  local tstamp = floor(tstart)
  local LANS_mac, dns_name, appof, is_media, uprow, rec_flow = LANS.mac, dns.name, A.appof, A.is_media, Q.uprow, Days.rec_flow
  local function on_flow(proto, src, sport_n, dst, dport_n, bo_raw, bi_raw)
    local sc = scache[src]
    if sc == nil then
      local dev = v6map[src]
      if not dev then
        if (ip2mac and ip2mac[src]) or smatch(src, LAN4) or (lanip and lanip(src)) then
          dev = src
        else
          scache[src] = false
          return
        end
      end
      local dctx = devctx[dev]
      if not dctx then
        local mac = LANS_mac(L, dev) or false
        dctx = {
          dev = dev,
          mac = mac or nil,
          priv = (privacy and mac and privacy[mac]) or false,
          resm = (mac and resume[mac]) or false,
          eras = (mac and erased[mac]) or false,
        }
        devctx[dev] = dctx
      end
      sc = { dctx, nil, has_base and base_src_map[src] or nil }
      scache[src] = sc
    elseif not sc then
      return
    end
    local dc = dcache[dst]
    if dc == nil then
      if dst == lan_ip or v6map[dst] or smatch(dst, LAN4) or (lanip and lanip(dst))
         or (sbyte(dst, 1) > 57 and (smatch(dst, "^fe80") or smatch(dst, "^ff0") or smatch(dst, "^f[cd]%x%x:"))) then
        dcache[dst] = false
        return
      end
      local name = dns_name(dst)
      if not name or name == dst then
        -- An unnamed address needs no classification. Share the map tuple
        -- directly or use a sentinel when destination mapping is disabled.
        dc = map and { dst, dst } or true
      else
        local app = appof(name)
        local site = not app and (smatch(name, "([^%.]+%.[^%.]+)$") or name) or nil
        local media = app and is_media(name) == app or false
        local rk = app and ("a:" .. app) or ("s:" .. site)
        dc = { name, app, site, map and { dst, app or site, app }, media, rk }
      end
      dcache[dst] = dc
    elseif not dc then
      return
    end
    local dctx, sflows = sc[1], sc[2]
    if not sflows then
      sflows = fby_src[src] or {}
      sc[2], fby_src[src], src_dev[src] = sflows, sflows, dctx.dev
    end
    local pk
    if type(sport_n) == "number" and type(dport_n) == "number"
       and sport_n >= 0 and sport_n <= 65535 and dport_n >= 0 and dport_n <= 65535 then
      if proto == "tcp" then
        pk = sport_n * 65536 + dport_n
      elseif proto == "udp" then
        pk = 4294967296 + sport_n * 65536 + dport_n
      else
        pk = (proto or "") .. ":" .. sport_n .. ":" .. dport_n
      end
    else
      pk = (proto or "") .. ":" .. (sport_n or "") .. ":" .. (dport_n or "")
    end
    local sd = sflows[dst]
    if not sd then sd = {}; sflows[dst] = sd end
    local rec = sd[pk]
    local is_new
    if rec then
      if rec[1] == nil then
        is_new = true
        seen_count = seen_count + 1
      else
        is_new = false
      end
      rec[1] = tstart
    else
      is_new = true
      seen_count = seen_count + 1
      rec = MEASURE and { tstart, nil, nil, nil } or { tstart }
      sd[pk] = rec
    end
    local bytes = (bo_raw or 0) + (bi_raw or 0)
    local name, app, site = dst
    if dc ~= true and dc[6] then name, app, site = dc[1], dc[2], dc[3] end
    -- byte growth since the last scan (flows new since then count from zero)
    local fdu, fdd = 0, 0
    if MEASURE and (bo_raw or bi_raw) then
      acct = true
      local bo, bi = bo_raw or 0, bi_raw or 0
      if had_prev and not dctx.eras then
        local po, pi = rec[2], rec[3]
        local du, dd = bo - (po or 0), bi - (pi or 0)
        if du < 0 or dd < 0 then du, dd = bo, bi end   -- a reused tuple: a new flow
        local dsum = du + dd
        if dsum > 0 then
          fdu, fdd = du, dd
          total = total + dsum
          local db = dctx.db; if not db then db = { up = 0, down = 0 }; dbytes[dctx.dev] = db; dctx.db = db end
          db.up, db.down = db.up + du, db.down + dd
          if app then
            if dctx.resm then aggregate[app] = (aggregate[app] or 0) + dsum
            else local ab = dctx.ab; if not ab then ab = {}; appb[dctx.dev] = ab; dctx.ab = ab end; ab[app] = (ab[app] or 0) + dsum end
          end
        end
      end
      rec[2], rec[3], rec[4] = bo, bi, tstart
    end
    if dctx.priv or dctx.resm then
      local os = offsets[src]; if not os then os = {}; offsets[src] = os end
      local od = os[dst]; if not od then od = {}; os[dst] = od end
      od[pk] = bytes
      return
    end
    local base_src = sc[3]
    if base_src then
      local bd = base_src[dst]
      local base = bd and bd[pk]
      if base and bytes >= base then
        local os = offsets[src]; if not os then os = {}; offsets[src] = os end
        local od = os[dst]; if not od then od = {}; os[dst] = od end
        od[pk] = base
        bytes = bytes - base
      end
    end
    local dp = dport_n or 0
    -- Bounded top-20 flows per device: avoid allocating tables for rejected flows and O(N log N) sorts
    local t = dctx.byip
    if not t then
      t = { { name, proto, dp, bytes, app } }
      byip[dctx.dev] = t
      dctx.byip = t
      dctx.bn = 1
    elseif dctx.bn < TOP_FLOWS then
      local idx = dctx.bn + 1
      t[idx] = { name, proto, dp, bytes, app }
      dctx.bn = idx
      if idx == TOP_FLOWS then
        local mb, mi = t[1][4], 1
        for i = 2, TOP_FLOWS do
          local bi4 = t[i][4]
          if bi4 < mb then mb, mi = bi4, i end
        end
        dctx.bmin, dctx.bmini = mb, mi
      end
    elseif bytes > dctx.bmin then
      local mi = dctx.bmini
      local slot = t[mi]
      slot[1], slot[2], slot[3], slot[4], slot[5] = name, proto, dp, bytes, app
      local mb = bytes
      for i = 1, TOP_FLOWS do
        local bi4 = t[i][4]
        if bi4 < mb then mb, mi = bi4, i end
      end
      dctx.bmin, dctx.bmini = mb, mi
    end
    -- "using now": open connections per app / site, media-CDN presence, newly opened flows,
    -- and per-destination byte deltas (exposed only while coverage says conntrack bytes are usable).
    if dp ~= 53 and dp ~= 123 then
      local u = dctx.use
      if not u then
        u = { apps = {}, sites = {}, ips = 0, sp = {}, nb = {}, media = {}, rb = {} }
        use[dctx.dev] = u
        dctx.use = u
      end
      if map then
        local dl = dctx.dl
        if not dl then
          -- geo.step consumes these synchronously. Refill the array only
          -- after procfs opened successfully, retaining no previous entries.
          dl = (ct.dl and ct.dl[dctx.dev]) or {}
          dls[dctx.dev], dctx.dl, dctx.dn = dl, dl, 0
        end
        local i = dctx.dn + 1
        dl[i], dctx.dn = dc[4] or dc, i
      end
      if app then
        if is_new then u.nb[app] = (u.nb[app] or 0) + 1 end  -- new since the last scan
        u.apps[app] = (u.apps[app] or 0) + 1
        if dc[5] then u.media[app] = true end
      elseif site then
        u.sites[site] = (u.sites[site] or 0) + 1
      else
        u.ips = u.ips + 1; if sport_n then u.sp[sport_n] = (u.sp[sport_n] or 0) + 1 end
      end
      if had_seen and is_new and (app or site) then
        local fa = dctx.fa
        if not fa then
          fa = fresh_at[dctx.dev]
          if not fa then fa = {}; fresh_at[dctx.dev] = fa end
          dctx.fa = fa
        end
        fa[dc[6]] = tstamp
      end
      if fdu + fdd > 0 then
        local rk = (app or site) and dc[6] or "i:"
        local rb = u.rb[rk]
        if not rb then rb = { app or site or "", app and "app" or site and "site" or "ip", 0, 0 }; u.rb[rk] = rb end
        rb[3], rb[4] = rb[3] + fdd, rb[4] + fdu
      end
    end
    if had_seen and is_new then
      local dev, mac = dctx.dev, dctx.mac
      ring(ct.feed, { tstamp, dev, name, proto, dp, bytes }, 80)
      uprow("flows", tstamp, mac, mac == dev and src or dev, name, proto, dp, bytes)
    end
    -- The scan already excludes LAN destinations and private/resuming devices.
    -- Source addresses identify the client. Only dst identifies the remote peer.
    if save_sites and dctx.mac and dp ~= 53 and dp ~= 123 and fdd + fdu > 0 then
      rec_flow(dctx.mac, name, dst, app, proto, dp, fdd, fdu, tstamp)
    end
  end
  local n
  if type(F.scan_raw) == "function" then
    n = F:scan_raw(on_flow, scache, dcache)
  else
    n = F:scan(function(e)
      on_flow(e.proto, e.src, e.sport, e.dst, e.dport, e.bytes_out, e.bytes_in)
    end)
  end
  if not n then return end
  for dev, dl in pairs(dls) do
    local used = devctx[dev].dn
    if #dl > 256 and used < #dl / 4 then
      -- Release a large backing array after a burst.
      local small = {}
      for i = 1, used do small[i] = dl[i] end
      dls[dev] = small
    else
      for i = #dl, used + 1, -1 do dl[i] = nil end
    end
  end
  baseline, resume, erased = offsets, {}, {}
  local tnow = sys.now()
  if had_prev then COV.flows(total, acct) end
  ct.dt = lastscan and (tnow - lastscan) or nil
  ct.dbytes, ct.appbytes = had_prev and dbytes or {}, had_prev and appb or {}
  ct.aggregate_appbytes = aggregate
  -- retain seen_at / prev_out across transient /proc/net/nf_conntrack seq_file skips so an
  -- established multi-hundred-MB flow skipped on one read does not re-count its lifetime bytes
  local seen_cutoff = tnow - SEEN_TTL
  local prev_cutoff = MEASURE and (tnow - PREV_TTL) or nil
  if MEASURE then had_prev_flag = true; lastscan = tnow end
  -- The earliest possible expiry is a lower bound even across a clock step.
  -- Refreshing a tuple can only postpone expiration. Usually the entire table
  -- can stay untouched between sweeps, including flows absent on a short read.
  if not sweep_after or tstart + SEEN_TTL < sweep_after then sweep_after = tstart + SEEN_TTL end
  if tnow > sweep_after then
    sweep_after = tstart + SEEN_TTL
    for src, sflows in pairs(fby_src) do
      local s_empty = true
      for dst, sd in pairs(sflows) do
        local d_empty = true
        for pk, rec in pairs(sd) do
          if rec[1] and rec[1] < seen_cutoff then
            rec[1] = nil
            seen_count = seen_count - 1
          end
          if MEASURE and rec[4] and rec[4] < prev_cutoff then
            rec[2], rec[3], rec[4] = nil, nil, nil
          end
          if rec[1] == nil and rec[4] == nil then
            sd[pk] = nil
          else
            if rec[1] and rec[1] + SEEN_TTL < sweep_after then sweep_after = rec[1] + SEEN_TTL end
            if rec[4] and rec[4] + PREV_TTL < sweep_after then sweep_after = rec[4] + PREV_TTL end
            d_empty = false
          end
        end
        if d_empty then sflows[dst] = nil else s_empty = false end
      end
      if s_empty then fby_src[src] = nil; src_dev[src] = nil end
    end
  end
  for _, t in pairs(byip) do
    tsort(t, cmp_byip)
  end
  local using, urates, dt = {}, {}, ct.dt
  local use_bytes = had_prev and COV.good()
  local FRESH_TTL = 120
  for dev, u in pairs(use) do
    local sp, spn = nil, 0; for p, c in pairs(u.sp) do if c > spn then sp, spn = p, c end end
    local ml = {}; for a in pairs(u.media) do ml[#ml + 1] = a end; tsort(ml)
    local fl, fa = {}, fresh_at[dev]
    if fa then
      local keep = {}
      for k, ts in pairs(fa) do
        if tstamp - ts <= FRESH_TTL then
          local kind, nm = ssub(k, 1, 1), ssub(k, 3)
          if (kind == "a" and u.apps[nm]) or (kind == "s" and u.sites[nm]) then
            keep[k] = ts
            fl[#fl + 1] = { nm, kind == "a" and "app" or "site", ts }
          end
        end
      end
      fresh_at[dev] = next(keep) and keep or nil
      tsort(fl, cmp_fresh)
      for i = #fl, 9, -1 do fl[i] = nil end
      for i = 1, #fl do fl[i][3] = nil end
    end
    if had_prev and dt and dt > 0 then
      local rl, rln = {}, 0
      local scale = 8 / dt
      for _, rb in pairs(u.rb) do
        local dn = floor(rb[3] * scale + 0.5)
        local up = floor(rb[4] * scale + 0.5)
        if dn + up >= 8000 then rln = rln + 1; rl[rln] = { rb[1], rb[2], dn, up } end
      end
      if rln > 0 then
        tsort(rl, cmp_rates)
        for i = rln, 13, -1 do rl[i] = nil end
        urates[dev] = rl
      end
    end
    using[dev] = { apps = top(u.apps, 12, use_bytes and u.rb or nil, "a:"), sites = top(u.sites, 6, use_bytes and u.rb or nil, "s:"), ips = u.ips, p2p = spn >= 15 and { tonumber(sp), spn } or nil, nb = u.nb, media = ml, media_set = u.media, fresh = fl }
  end
  for dev in pairs(fresh_at) do if not use[dev] then fresh_at[dev] = nil end end
  ct.byip, ct.seen, ct.count, ct.using, ct.urates, ct.dl = byip, fby_src, n, using, urates, dls
  ct.max = (F:limits() or {}).max or 0
end
M.scan = ctscan

-- using now: apps with open connections, then apps looked up in the last 10 minutes
-- lookups with no connection go last; [4] = 1 when they were only background check-ins
function M.now_for(ip, t)
  local cu, rec, ua, useen = ip and ct.using[ip] or {}, ip and dns.recent[ip] or {}, {}, {}
  local recf = ip and dns.recentfg[ip] or {}
  local ft = floor(t)
  for _, a in ipairs(cu.apps or {}) do ua[#ua + 1] = { a[1], a[2], ft, 0 }; useen[a[1]] = true end
  for app, ts in pairs(recf) do if t - ts > 600 then recf[app] = nil end end
  for app, ts in pairs(rec) do
    if t - ts > 600 then rec[app] = nil
    elseif not useen[app] then ua[#ua + 1] = { app, 0, floor(recf[app] or ts), recf[app] and 0 or 1 } end
  end
  tsort(ua, cmp_now)
  return ua, cu
end

return M
