-- analytics/geo: "Where your data goes". geo.bin (dev/build-geodb.py) maps an address to a
-- registry country and, for a curated list, the network that owns it; step() splits each
-- device's bytes over the servers it has open and adds them up per country / owner / app.
-- Where a server really is comes from geoprobe.lua.
-- Public:
--   init(L)
--   path(cfg) -> where geo.bin is (data dir, else next to the program) | nil
--   geoinit()              open geo.bin (LKGEO1, or NDGEO1 from before the rename), read its header
--   where(ip) -> cc, owner pfx(ip) -> /24 or /48 key   (seek-based binary search, small caches)
--   sethome(wan) -> cc     home country: cfg.home_cc, else the WAN address's country
--   step(t)                after each conntrack scan (uses insights.q.gb, the bytes per device)
--   wadd(G, ...) wfix(G)   bytes waiting for a server to be placed, moved once it is
local sys = require "lookout.sys"
local I = require "lookout.analytics.insights"
local GP = require "lookout.analytics.geoprobe"
local DNS = require "lookout.analytics.dnsstate"
local LANS = require "lookout.lans"
local ISP = require "lookout.isp"
local US = require "lookout.analytics.using"
local dns, ct = DNS.dns, US.ct
local floor, min = math.floor, math.min
local sbyte, ssub, smatch, sfind = string.byte, string.sub, string.match, string.find
local tconcat, tsort = table.concat, table.sort
local tonumber, pairs, ipairs, next, type, pcall, error = tonumber, pairs, ipairs, next, type, pcall, error

local M = {}
local L, cfg, INS, insq
function M.init(L_) L, cfg = L_, L_.cfg; INS, insq = I.INS, I.q; if cfg.home_cc and cfg.home_cc ~= "" then L.home_cc = cfg.home_cc end end

-- "Where your data goes". geo.bin (dev/build-geodb.py, DB-IP Lite + iptoasn) maps an address to
-- a country and, for a curated list, the network that owns it. Each device's bytes in an
-- interval (from the Wi-Fi counters; per-connection bytes are not counted by the hardware
-- fast path) are split evenly across the services it has open, then evenly across each
-- service's connections, so 100 idle tabs to one site weigh no more than one stream.
-- Per day: geo = { v = 2, c = {cc=bytes}, o = {owner=bytes}, ca = {cc={app=bytes}}, dg = {mac={c,o}},
--   sr = {how placed=bytes}, ai = bytes served from inside the ISP (cfg.isp_org, else the detected provider) };
-- INS.now holds the same for the last interval only.
-- The file is not loaded: geoinit() reads the header (country and owner names, where each
-- section starts) and keeps the file open; gfind() binary-searches a section with seek + read
-- through a small page cache, and where() caches answers per address. Both keep two generations
-- (PAGES pages of PAGE bytes and CACHE addresses per generation), promoting hits from the older one.
-- About 40 small reads per uncached lookup instead of 5 MB held in the collector (plan 9.4).
M.PAGE, M.PAGES = 4096, 64
M.CACHE = sys.low_mem == true and 512 or 4096
M.TREE_DEPTH = sys.low_mem == true and 6 or 8

function M.path(c) return ISP.geo_path(c or cfg) end

local function u16s(b) local a, c = sbyte(b, 1, 2); return a * 256 + c end
local function u32s(b, i) i = i or 1; local a, c, d, e = sbyte(b, i, i + 3); return ((a * 256 + c) * 256 + d) * 256 + e end

local function get_page(g, pg)
  local pages = g.pages
  local page = pages[pg]
  if page then return page end
  local old = g.pages_old
  page = old and old[pg]
  if not page then
    local ps = M.PAGE
    if not g.f:seek("set", pg * ps) then return nil end
    page = g.f:read(ps) or ""
  end
  if g.npages >= M.PAGES then
    g.pages_old, pages, g.npages = pages, {}, 0
    g.pages = pages
  end
  pages[pg] = page; g.npages = g.npages + 1
  return page
end

-- n bytes at file offset off (0-based), through the page cache
local function read_at(g, off, n)
  local ps = M.PAGE
  local pg = floor(off / ps)
  local page = get_page(g, pg)
  if not page then return nil end
  local i = off - pg * ps + 1
  local plen = #page
  if i + n - 1 <= plen then
    return ssub(page, i, i + n - 1)
  end
  if i > plen then return nil end
  local out = { ssub(page, i) }
  local got = plen - i + 1
  local need = n - got
  off = off + got
  while need > 0 do
    pg = floor(off / ps)
    page = get_page(g, pg)
    if not page then return nil end
    i = off - pg * ps + 1
    local chunk = ssub(page, i, i + need - 1)
    if chunk == "" then return nil end
    out[#out + 1] = chunk
    need, off = need - #chunk, off + #chunk
  end
  return tconcat(out)
end
M.read_at = read_at

function M.geoinit()
  if insq.geo and insq.geo.f then pcall(insq.geo.f.close, insq.geo.f) end
  insq.geo = nil
  local path = M.path(cfg); if not path then return end
  local f = sys.open(path, "rb"); if not f then return end
  local magic = f:read(7)
  if magic ~= "LKGEO1\n" and magic ~= "NDGEO1\n" then f:close(); return end   -- NDGEO1: files built before the rename
  local g = { f = f, path = path, cc = {}, org = {}, sec = {}, cache = {}, nc = 0, pages = {}, npages = 0 }
  local function rd(n) local b = f:read(n); if not b or #b < n then error("geo.bin is cut short") end; return b end
  local n = u16s(rd(2))
  local ccs = n > 0 and rd(n * 2) or ""
  for i = 0, n - 1 do g.cc[i] = ssub(ccs, i * 2 + 1, i * 2 + 2) end
  n = u16s(rd(2))
  for i = 0, n - 1 do local l = sbyte(rd(1)); g.org[i] = l > 0 and rd(l) or "" end
  for k = 1, 4 do
    local w = k <= 2 and 4 or 8
    n = u32s(rd(4))
    local st = f:seek("cur")
    g.sec[k] = { n = n, st = st, w = w, va = st + n * w }
    if not f:seek("set", st + n * w + n) then error("geo.bin is cut short") end
  end
  g.size = f:seek("end")
  insq.geo = g
end
-- last start <= (hi, lo) in section k; returns the value byte
function M.gfind(k, hi, lo)
  local g = insq.geo; local x = g.sec[k]; local a, b = 1, x.n
  if b < 1 then return 0 end
  local st, w, ps = x.st, x.w, M.PAGE
  local thi = x.thi
  if not thi then
    thi = {}; x.thi = thi
    if w == 8 then x.tlo = {} end
  end
  local tlo = x.tlo
  local max_depth = sys.low_mem == true and 6 or M.TREE_DEPTH
  local depth = 0
  while a < b do
    local m = floor((a + b + 1) * 0.5)
    depth = depth + 1
    local h, l
    if depth <= max_depth then
      h = thi[m]
      if h then l = w == 8 and tlo[m] or 0 end
    end
    if not h then
      local off = st + (m - 1) * w
      local pg = floor(off / ps)
      local page = g.pages[pg] or get_page(g, pg)
      if not page then return 0 end
      local i = off - pg * ps + 1
      if i + w - 1 <= #page then
        local b1, b2, b3, b4 = sbyte(page, i, i + 3)
        h = ((b1 * 256 + b2) * 256 + b3) * 256 + b4
        if w == 8 then
          local b5, b6, b7, b8 = sbyte(page, i + 4, i + 7)
          l = ((b5 * 256 + b6) * 256 + b7) * 256 + b8
        else
          l = 0
        end
      else
        local r = read_at(g, off, w)
        if not r or #r < w then return 0 end
        h = u32s(r, 1); l = w == 8 and u32s(r, 5) or 0
      end
      if depth <= max_depth then
        thi[m] = h
        if w == 8 then tlo[m] = l end
      end
    end
    if h < hi or (h == hi and (w == 4 or l <= lo)) then a = m else b = m - 1 end
  end
  if a == 1 then
    local h, l = x.h1, x.l1
    if not h then
      local off = st
      local pg = floor(off / ps)
      local page = g.pages[pg] or get_page(g, pg)
      if not page then return 0 end
      local i = off - pg * ps + 1
      if i + w - 1 <= #page then
        local b1, b2, b3, b4 = sbyte(page, i, i + 3)
        h = ((b1 * 256 + b2) * 256 + b3) * 256 + b4
        if w == 8 then
          local b5, b6, b7, b8 = sbyte(page, i + 4, i + 7)
          l = ((b5 * 256 + b6) * 256 + b7) * 256 + b8
        else
          l = 0
        end
      else
        local r = read_at(g, off, w)
        if not r or #r < w then return 0 end
        h = u32s(r, 1); l = w == 8 and u32s(r, 5) or 0
      end
      x.h1, x.l1 = h, l
    end
    if h > hi or (h == hi and w == 8 and l > lo) then return 0 end
  end
  local voff = x.va + a - 1
  local vpg = floor(voff / ps)
  local vpage = g.pages[vpg] or get_page(g, vpg)
  if not vpage then return 0 end
  return sbyte(vpage, voff - vpg * ps + 1) or 0
end
local function lookup(g, ip)
  local cc, og
  local a, b, c3, d = smatch(ip, "^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if a then
    local v = ((tonumber(a) * 256 + tonumber(b)) * 256 + tonumber(c3)) * 256 + tonumber(d)
    cc, og = M.gfind(1, v, 0), M.gfind(2, v, 0)
  elseif #ip == 39 then
    -- 16-bit halves: this Lua's tonumber(x, 16) saturates above 2^31
    local h1, h2, h3, h4 = tonumber(ssub(ip, 1, 4), 16), tonumber(ssub(ip, 6, 9), 16), tonumber(ssub(ip, 11, 14), 16), tonumber(ssub(ip, 16, 19), 16)
    if not (h1 and h2 and h3 and h4) then return nil end
    local hi, lo = h1 * 65536 + h2, h3 * 65536 + h4
    cc, og = M.gfind(3, hi, lo), M.gfind(4, hi, lo)
  else return nil end
  -- both are byte indexes (0-255): one number instead of a two-string table per address
  return cc * 256 + og
end
-- the address cache holds cc * 256 + og per address (about a quarter of a { cc, org } table)
function M.where(ip)
  local g = insq.geo; if not g then return nil end
  local c = g.cache[ip]
  if not c then
    c = (g.cache_old and g.cache_old[ip]) or lookup(g, ip)
    if not c then return nil end
    local cap = M.CACHE
    if sys.low_mem == true and cap > 512 then cap = 512 end
    if g.nc >= cap then g.cache_old, g.cache, g.nc = g.cache, {}, 0 end
    g.cache[ip] = c; g.nc = g.nc + 1
  end
  local og = c % 256
  return g.cc[(c - og) / 256] or "--", g.org[og] or ""
end

-- the home country: config (home_cc), else the registry country of the WAN's public addresses
-- (isp.addrs: the IPv4 address unless it is private or carrier-grade NAT, the global IPv6 address,
-- then the delegated IPv6 prefix). Sets insq.home (server placement) and L.home_cc (state
-- wan.home_cc, the data map's "home").
function M.sethome(wan)
  local cc = cfg.home_cc
  if (not cc or cc == "") and insq.geo then
    for _, ip in ipairs(ISP.addrs(wan)) do
      local c = M.where(ip)
      if c and c ~= "--" then cc = c; break end
    end
  end
  if cc and cc ~= "" then insq.home = cc; L.home_cc = cc end
  return L.home_cc
end
-- the provider's own network as geo.bin names it: config (isp_org), else the detected provider
local function isporg() local o = cfg.isp_org; if o and o ~= "" then return o end; return L.isp_auto or false end   -- false: never equal to a missing owner
function M.pfx(ip)
  if sfind(ip, ":", 1, true) then return ssub(ip, 1, 14) end
  return smatch(ip, "^(%d+%.%d+%.%d+)%.") or ssub(ip, 1, 14)
end
-- Traffic counted while its server was still unchecked goes to "Couldn't place" (?M). G.w keeps,
-- per server prefix, how much that was (in total, per device and per app) so that once the server
-- is placed the bytes move to the right country. Today only, at most 300 servers.
function M.wadd(G, pf, og, mac, app, v)
  local W = G.w; if not W then W = {}; G.w = W end
  local w = W[pf]
  if not w then
    if (insq.wcount or 0) >= 300 then return end
    w = { o = og, b = 0, d = {}, a = {} }; W[pf] = w; insq.wcount = (insq.wcount or 0) + 1
  end
  w.b = w.b + v; w.d[mac] = (w.d[mac] or 0) + v
  if app then w.a[app] = (w.a[app] or 0) + v end
end
local function mv(mf, kf, mt, kt, v)
  if not mf or not mt then return end
  local x = (mf[kf] or 0) - v; mf[kf] = x > 0.5 and x or nil; mt[kt] = (mt[kt] or 0) + v
end
function M.wfix(G)
  local W = G.w; if not W then insq.wcount = 0; return end
  local isp_org, home, pr = isporg(), insq.home, insq.pr
  local n = 0
  for pf, w in pairs(W) do
    local e = pr[pf]
    if e and e.cc then
      local cc, b, air = e.cc, w.b or 0, w.o == isp_org and e.cc == home
      mv(G.c, "?M", G.c, cc, b); mv(G.sr, "wait", G.sr, e.src, b)
      if air then G.ai = (G.ai or 0) + b end
      for mac, v in pairs(w.d or {}) do local dg = G.dg[mac]
        if dg then mv(dg.c, "?M", dg.c, cc, v); if air then dg.ai = (dg.ai or 0) + v end end end
      local from = G.ca["?M"]
      if from then
        G.ca[cc] = G.ca[cc] or {}
        for app, v in pairs(w.a or {}) do mv(from, app, G.ca[cc], app, v) end
        if next(from) == nil then G.ca["?M"] = nil end
      end
      W[pf] = nil
    else n = n + 1 end
  end
  insq.wcount = n
end
local function add(m, k, v) m[k] = (m[k] or 0) + v end
local function rnd(m)
  for k, v in pairs(m) do
    local tv = type(v)
    if tv == "table" then rnd(v)
    elseif tv == "number" and k ~= "t" and k ~= "v" then m[k] = floor(v + 0.5) end
  end
end
local function cmp_top(a, c) return a[2] > c[2] end
-- server prefixes the map's probes may measure (insq.pb: prefix -> { ip, share, last seen }).
-- The probe only looks at prefixes seen in the last 30 minutes and only runs while the map is
-- open, so older ones are dropped here, on every scan, and the list never passes a fixed size.
-- Rebuilt rather than emptied in place: a Lua table keeps its hash size after its keys go.
M.PB_CAP, M.PB_LOW, M.PB_AGE, M.PB_SHORT = 3000, 500, 1800, 300
local function fresh(pb, t, age) local s = pb[3] or 0; return s <= t and t - s <= age end   -- s > t: the clock went back
function M.pbsweep(t)
  local keep, n = {}, 0
  for k, pb in pairs(insq.pb) do
    if fresh(pb, t, M.PB_AGE) then keep[k] = pb; n = n + 1 end
  end
  insq.pb, insq.npb = keep, n
end
-- the list is full: make room in place (a scan holds it) for servers that start now. Prefixes
-- unused for 5 minutes go first; if that is not enough, the half with the least traffic.
function M.pbtrim(m, t)
  local n, live = 0, {}
  for k, pb in pairs(m) do
    if fresh(pb, t, M.PB_SHORT) then n = n + 1; live[n] = pb[2] or 0 else m[k] = nil end
  end
  local cap = sys.low_mem == true and M.PB_LOW or M.PB_CAP
  if n >= cap then
    table.sort(live)
    local cut = live[floor(n / 2)] or 0
    for k, pb in pairs(m) do if n > cap / 2 and (pb[2] or 0) <= cut then m[k] = nil; n = n - 1 end end
  end
  insq.npb = n
end
function M.step(t)
  local b = insq.gb; insq.gb = nil
  if not insq.geo or not b or not ct.dl then return end
  local d = I.day(t)
  local G = d.geo; if not G or G.v ~= 2 then G = { v = 2, c = {}, o = {}, ca = {}, dg = {}, sr = {} }; d.geo = G end
  local N = { c = {}, o = {}, ca = {}, dg = {}, sr = {}, t = floor(t) }
  local tp, tx, pfc = {}, {}, {}
  local where_fn, pfx_fn, place_fn = M.where, M.pfx, GP.place
  local mono = sys.mono()
  if not insq.pbsw or mono - insq.pbsw >= 300 then insq.pbsw = mono; M.pbsweep(t) end
  local isp_org, home, pb_map, dl_map = isporg(), insq.home, insq.pb, ct.dl
  local pb_cap, trimmed = sys.low_mem == true and M.PB_LOW or M.PB_CAP, false
  local lans_key = LANS.key
  for mac, n in pairs(b) do
    local l = n >= 1000 and dl_map[lans_key(L, mac) or ""]
    if l and #l > 0 then
      local grp, ng = {}, 0
      for i = 1, #l do
        local x = l[i]
        local gk = x[2]
        local q = grp[gk]
        if not q then q = {}; grp[gk] = q; ng = ng + 1 end
        q[#q + 1] = x
      end
      local dg = G.dg[mac]; if not dg then dg = { c = {}, o = {} }; G.dg[mac] = dg end
      local ng2 = N.dg[mac]; if not ng2 then ng2 = { c = {}, o = {} }; N.dg[mac] = ng2 end
      local n_ng = n / ng
      for _, q in pairs(grp) do
        local share = n_ng / #q
        for i = 1, #q do
          local x = q[i]
          local ip = x[1]
          local cc, og = where_fn(ip)
          if cc then
            local pf = pfc[ip]
            if not pf then pf = pfx_fn(ip); pfc[ip] = pf end
            local pb = pb_map[pf]
            if pb then pb[2] = pb[2] + share; pb[3] = t
            else
              if insq.npb >= pb_cap and not trimmed then trimmed = true; M.pbtrim(pb_map, t) end
              if insq.npb < pb_cap then pb_map[pf] = { ip, share, t }; insq.npb = insq.npb + 1 end
            end
            local src; cc, src = place_fn(pf, cc, og)
            local app = x[3]
            tp[pf] = (tp[pf] or 0) + share; if not tx[pf] or app then tx[pf] = x end
            add(G.sr, src, share); add(N.sr, src, share)
            if src == "wait" then M.wadd(G, pf, og, mac, app, share) end
            if og == isp_org and cc == home then add(G, "ai", share); add(N, "ai", share); add(dg, "ai", share); add(ng2, "ai", share) end
            og = og ~= "" and og or "~"
            add(G.c, cc, share); add(G.o, og, share); add(dg.c, cc, share); add(dg.o, og, share)
            add(N.c, cc, share); add(N.o, og, share); add(ng2.c, cc, share); add(ng2.o, og, share)
            if app then
              local ca = G.ca[cc]; if not ca then ca = {}; G.ca[cc] = ca end; add(ca, app, share)
              local cn = N.ca[cc]; if not cn then cn = {}; N.ca[cc] = cn end; add(cn, app, share)
            end
          end
        end
      end
    end
  end
  M.wfix(G)
  -- the busiest servers right now, with how each was placed, so the page can show its work
  local l = {}; for pf, v in pairs(tp) do l[#l + 1] = { pf, v } end
  tsort(l, cmp_top)
  N.top = {}
  local pr = insq.pr
  for x = 1, min(12, #l) do
    local pf = l[x][1]
    local e, y = pr[pf], tx[pf]
    local reg, og = where_fn(y[1])
    local cc, src = place_fn(pf, reg or "--", og or "")
    N.top[x] = { d = dns.name(y[1]) or y[1], a = y[3], s = l[x][2], cc = cc, h = src, ms = e and e.mm and floor(e.mm * 10 + .5) / 10,
      k = e and (e.hcc and e.hcode or e.rcc and e.rcode) or nil, o = og ~= "" and og or nil }
  end
  rnd(G); rnd(N)
  INS.now = N
end
M.geostep = M.step

return M
