-- analytics/history: the traffic graphs (h1 60 x 1 min, d1 144 x 10 min, w1 168 x 1 h, m1 120 x 6 h),
-- exact bytes per bar, today's totals, and the persistent table P (data/hist.json) that also
-- holds per-device activity, the event list and "last seen" times.
-- Public:
--   load(data_dir) -> P      read hist.json and fill in missing parts (once, at startup)
--   tick(t, drx, dtx, dwl, conns)   add one cycle's WAN/Wi-Fi bytes and connection count; closes bars
--   totals(t)                data moved per graph range (state.hist.tot)
--   minute                   per-minute accumulator (devices/router add to it); replaced each minute
--   SPECS, acc               bucket specs and the bars being filled
local sys = require "lookout.sys"
local U = require "lookout.util"
local Q = require "lookout.sync.queue"
local I = require "lookout.analytics.insights"
local ring, r1 = U.ring, U.r1
local loadjson = sys.loadjson
local floor, abs = math.floor, math.abs

local M = { revision = 0 }
local P
local SPECS = { { k = "h1", sec = 60, n = 60 }, { k = "d1", sec = 600, n = 144 }, { k = "w1", sec = 3600, n = 168 }, { k = "m1", sec = 21600, n = 120 } }
local acc = {}
local tot_cache = {}
M.SPECS, M.acc = SPECS, acc

local function push_bar(spec, a)
  M.revision = M.revision + 1
  local h = P[spec.k]
  local secs = spec.sec
  ring(h.d, r1(a.rx * 8 / secs / 1e6), spec.n)
  ring(h.u, r1(a.tx * 8 / secs / 1e6), spec.n)
  ring(h.w, r1(a.w * 8 / secs / 1e6), spec.n)
  ring(h.c, a.cn > 0 and floor(a.c / a.cn) or 0, spec.n)
  local hb = P.hb[spec.k]
  ring(hb.r, floor(a.rx), spec.n); ring(hb.t, floor(a.tx), spec.n); ring(hb.w, floor(a.w), spec.n)
  tot_cache[spec.k] = nil
end

-- exact bytes (or Mbps-estimated bytes when hb predates byte counts) for one w1 bar
local function w1_bar(i)
  local w, hb = P.w1, P.hb.w1
  local off = #w.d - #hb.r
  local rx, tx, ww
  if i > off and hb.r[i - off] ~= nil then
    rx, tx, ww = hb.r[i - off], hb.t[i - off] or 0, hb.w[i - off] or 0
  else
    local k = 3600 * 1e6 / 8
    rx, tx, ww = (w.d[i] or 0) * k, (w.u[i] or 0) * k, (w.w[i] or 0) * k
  end
  return rx, tx, ww, w.c[i] or 0
end

-- sum a range of w1 bars into an accumulator-shaped table
local function sum_w1(lo, hi)
  local rx, tx, ww, c, cn = 0, 0, 0, 0, 0
  for i = lo, hi do
    if i >= 1 and i <= #P.w1.d then
      local r, t, wv, cv = w1_bar(i)
      rx, tx, ww, c, cn = rx + r, tx + t, ww + wv, c + cv, cn + 1
    end
  end
  return { rx = rx, tx = tx, w = ww, c = c, cn = cn }
end

local function valid_acc(a)
  if type(a) ~= "table" then return nil end
  local st = tonumber(a.start)
  local rx, tx, w = tonumber(a.rx), tonumber(a.tx), tonumber(a.w)
  local c, cn = tonumber(a.c), tonumber(a.cn)
  if not st or not rx or not tx or not w or not c or not cn then return nil end
  if rx < 0 or tx < 0 or w < 0 or c < 0 or cn < 0 then return nil end
  return { start = st, rx = rx, tx = tx, w = w, c = c, cn = cn }
end

local function range_bytes(sp)
  local h, hb, a = P[sp.k], P.hb[sp.k], acc[sp.k]
  local n, nb = #h.d, #hb.r
  local rx, tx, k = a.rx, a.tx, sp.sec * 1e6 / 8
  for i = 1, n - nb do rx = rx + (h.d[i] or 0) * k; tx = tx + (h.u[i] or 0) * k end
  for i = 1, nb do rx = rx + hb.r[i]; tx = tx + (hb.t[i] or 0) end
  return rx + tx
end

-- rebuild m1 (or its tail) from w1's hourly bars and exact byte counts
local function backfill_m1(tnow, replace_all)
  local n = #P.w1.d
  if n == 0 then return end
  local cur = math.max(0, math.min(5, math.floor((math.floor(tnow / 3600) * 3600 - acc.m1.start) / 3600)))
  local tail = sum_w1(n - cur + 1, n)
  acc.m1.rx, acc.m1.tx, acc.m1.w, acc.m1.c, acc.m1.cn = tail.rx, tail.tx, tail.w, tail.c, tail.cn
  local last = n - cur
  if last <= 0 then
    if replace_all then P.m1 = { d = {}, u = {}, w = {}, c = {} }; P.hb.m1 = { r = {}, t = {}, w = {} } end
    return
  end
  local full = math.floor(last / 6)
  local first = last - full * 6 + 1
  local bars = {}
  if replace_all and first > 1 then bars[#bars + 1] = sum_w1(1, first - 1) end
  for i = first, last, 6 do bars[#bars + 1] = sum_w1(i, i + 5) end
  if replace_all then
    P.m1 = { d = {}, u = {}, w = {}, c = {} }
    P.hb.m1 = { r = {}, t = {}, w = {} }
    tot_cache.m1 = nil
  else
    -- keep older m1 bars beyond w1's window, replace only the tail covered by w1. Bars drop
    -- newest-first and only while the rebuilt bar holds at least the saved bytes: downtime
    -- leaves gaps in w1 (the legacy arrays carry no times), so a rebuilt bar shifted by a
    -- gap must never erase bytes only the saved bar still records.
    local h, hb = P.m1, P.hb.m1
    local off, saved = #h.d - #hb.r, #h.d
    local drop = 0
    while drop < #bars and drop < #h.d do
      local nb, ob = bars[#bars - drop]
      if #h.d - drop > off then ob = (hb.r[#hb.r - drop] or 0) + (hb.t[#hb.t - drop] or 0)
      else ob = ((h.d[#h.d - drop] or 0) + (h.u[#h.d - drop] or 0)) * 21600e6 / 8 end
      if nb.rx + nb.tx < ob then break end
      drop = drop + 1
    end
    for _ = 1, drop do
      table.remove(h.d); table.remove(h.u); table.remove(h.w); table.remove(h.c)
      if #h.d >= off and #hb.r > 0 then table.remove(hb.r); table.remove(hb.t); table.remove(hb.w) end
    end
    tot_cache.m1 = nil
    -- push only the newest `drop` rebuilt bars, so positions stay aligned with what was removed;
    -- only when every saved bar was dropped may the rest of w1's window be appended
    local push = drop == saved and #bars or drop
    for i = #bars - push + 1, #bars do push_bar(SPECS[4], bars[i]) end
    return
  end
  for _, b in ipairs(bars) do push_bar(SPECS[4], b) end
end

-- the newest timestamps the saved file itself records (file mtime, devices last seen, events):
-- proof about when the legacy collector was last alive. Times newer than the boot clock are
-- skipped: an unsynced clock cannot anchor w1's bars either way.
local function write_bounds(DATA, tnow, hstart)
  local cur, prev = 0, 0
  local function ts(v)
    v = tonumber(v)
    if v and v <= tnow + 900 then
      if v >= hstart then cur = math.max(cur, v) else prev = math.max(prev, v) end
    end
  end
  local st = sys.stat(DATA .. "/hist.json")
  if st then ts(st.mtime) end
  for _, v in pairs(P.seen or {}) do ts(v) end
  for _, e in ipairs(P.events or {}) do if type(e) == "table" then ts(e[1]) end end
  return cur, prev
end

function M.load(DATA)
  M.revision = M.revision + 1
  tot_cache = {}
  P = loadjson(DATA .. "/hist.json", {})
  P.h1 = P.h1 or { d = {}, u = {}, w = {}, c = {} }       -- 60 x 1 min
  P.d1 = P.d1 or { d = {}, u = {}, w = {}, c = {} }       -- 144 x 10 min
  P.w1 = P.w1 or { d = {}, u = {}, w = {}, c = {} }       -- 168 x 1 h
  local m1new = P.m1 == nil
  P.m1 = P.m1 or { d = {}, u = {}, w = {}, c = {} }       -- 120 x 6 h (30 days)
  P.dev = P.dev or {}                                     -- mac -> {act={},sig={},first=ts}
  P.events = P.events or {}
  P.today = P.today or { day = sys.date("%Y-%m-%d"), rx = 0, tx = 0, dns = 0, cached = 0, fwd = 0, fail = 0 }
  P.seen = P.seen or {}                                   -- mac -> last seen ts (for "offline" list)

  -- exact bytes per graph bar (the d/u/w series are rounded Mbps, too coarse to add up)
  P.hb = P.hb or {}
  for _, s in ipairs(SPECS) do P.hb[s.k] = P.hb[s.k] or { r = {}, t = {}, w = {} } end
  local tnow = sys.now()
  local saved_acc = type(P.acc) == "table" and P.acc or nil
  for _, s in ipairs(SPECS) do
    local cur = math.floor(tnow / s.sec) * s.sec
    local sa = not sys.replay and saved_acc and valid_acc(saved_acc[s.k]) or nil
    if sa and sa.start == cur then
      acc[s.k] = sa
    else
      if sa and sa.start < cur and (sa.cn > 0 or sa.rx > 0 or sa.tx > 0 or sa.w > 0) then
        push_bar(s, sa)
      elseif sa and sa.start > cur then
        -- a boot before clock sync: the saved bar looks future-dated. Keep it pending instead
        -- of dropping it; M.tick merges or flushes it once the clock catches up
        P.accf = P.accf or {}
        local pf = valid_acc(P.accf[s.k])
        if not pf or pf.start <= sa.start then P.accf[s.k] = sa end
      end
      acc[s.k] = { start = cur, rx = 0, tx = 0, w = 0, c = 0, cn = 0 }
    end
  end
  -- first run with the 1-month view, or upgrading from a build that did not persist P.acc
  if m1new and #P.w1.d > 0 then
    if sys.replay then
      local w, n = P.w1, #P.w1.d
      local cur = math.floor((math.floor(tnow / 3600) * 3600 - acc.m1.start) / 3600)
      local function hb(a, i) return (a[i] or 0) * 1e6 / 8 * 3600 end
      for i = n - cur + 1, n do
        if i >= 1 then local a = acc.m1; a.rx = a.rx + hb(w.d, i); a.tx = a.tx + hb(w.u, i); a.w = a.w + hb(w.w, i); a.c = a.c + (w.c[i] or 0); a.cn = a.cn + 1 end
      end
      local last = n - cur; local first = last - math.floor(last / 6) * 6 + 1
      for i = first, last, 6 do
        local d, u, ww, c = 0, 0, 0, 0
        for j = i, i + 5 do d = d + (w.d[j] or 0); u = u + (w.u[j] or 0); ww = ww + (w.w[j] or 0); c = c + (w.c[j] or 0) end
        ring(P.m1.d, r1(d / 6), 120); ring(P.m1.u, r1(u / 6), 120); ring(P.m1.w, r1(ww / 6), 120); ring(P.m1.c, math.floor(c / 6), 120)
      end
    else
      backfill_m1(tnow, true)
    end
  elseif not sys.replay and not saved_acc and #P.w1.d > 0 then
    -- legacy upgrade: w1's bars carry no times, so they can only be anchored to the clock when
    -- the file's own evidence shows the collector was alive both in the hour just closed and in
    -- the current one (w1's newest bar is then the hour that just closed). Without that, gaps
    -- move the bars against wall time and a rebuild can erase monthly bars w1 never covered;
    -- the saved m1 is kept as it is instead.
    local hstart = math.floor(tnow / 3600) * 3600
    local cur_ev, prev_ev = write_bounds(DATA, tnow, hstart)
    if cur_ev >= hstart and prev_ev >= hstart - 3600 then
      local cur = math.max(0, math.min(5, math.floor((hstart - acc.m1.start) / 3600)))
      local tail = sum_w1(#P.w1.d - cur + 1, #P.w1.d)
      acc.m1.rx, acc.m1.tx, acc.m1.w, acc.m1.c, acc.m1.cn = tail.rx, tail.tx, tail.w, tail.c, tail.cn
      if range_bytes(SPECS[4]) < range_bytes(SPECS[3]) then
        backfill_m1(tnow, #P.m1.d <= math.floor(#P.w1.d / 6))
      end
    end
  end
  if not sys.replay then P.acc = acc end
  M.P = P
  return P
end

M.minute = { dev = {}, cpu = 0, mem = 0, n = 0, clients = 0 }
local function bucket_push(spec, a)
  if spec.k == "h1" then
    local idd, ih = I.day(a.start)
    for mac, m in pairs(M.minute.dev) do
      Q.uprow("traffic", math.floor(a.start), mac, math.floor(m.d), math.floor(m.u), m.sig)
      if (m.a or 0) >= 20 and m.d + m.u > 150e3 then local v = I.dev(idd, mac); v.h[ih] = v.h[ih] + 1 end  -- an "online" minute
    end
    Q.uprow("router", math.floor(a.start), math.floor(a.rx), math.floor(a.tx), M.minute.n > 0 and r1(M.minute.cpu / M.minute.n) or nil,
       M.minute.n > 0 and r1(M.minute.mem / M.minute.n) or nil, a.cn > 0 and math.floor(a.c / a.cn) or 0, M.minute.clients)
    M.minute = { dev = {}, cpu = 0, mem = 0, n = 0, clients = 0 }
  end
  push_bar(spec, a)
end
-- data moved in each graph range, including the bar still filling; bars from before the
-- byte counts existed are estimated from their average speed
local function hist_totals(t)
  local o = {}
  for idx = 1, 4 do
    local sp = SPECS[idx]
    local sk = sp.k
    local h, hb, a = P[sk], P.hb[sk], acc[sk]
    local n, nb = #h.d, #hb.r
    local c = tot_cache[sk]
    if not c or c.h ~= h or c.hb ~= hb or c.n ~= n or c.nb ~= nb then
      local rx, tx, w, k = 0, 0, 0, sp.sec * 1e6 / 8
      for i = 1, n - nb do rx = rx + (h.d[i] or 0) * k; tx = tx + (h.u[i] or 0) * k; w = w + (h.w[i] or 0) * k end
      for i = 1, nb do rx = rx + hb.r[i]; tx = tx + (hb.t[i] or 0); w = w + (hb.w[i] or 0) end
      c = { h = h, hb = hb, n = n, nb = nb, rx = rx, tx = tx, w = w }
      tot_cache[sk] = c
    end
    o[sk] = { rx = floor(c.rx + a.rx), tx = floor(c.tx + a.tx), w = floor(c.w + a.w), span = floor(n * sp.sec + t - a.start) }
  end
  return o
end
M.bucket_push, M.totals = bucket_push, hist_totals

-- one cycle: add the WAN / Wi-Fi bytes to every bar being filled; a finished bar is pushed
function M.tick(t, drx, dtx, dwl, conns)
  local accf = P.accf
  for idx = 1, 4 do
    local s = SPECS[idx]
    local sk = s.k
    local a = acc[sk]
    local b = floor(t / s.sec) * s.sec
    if b ~= a.start then
      if a.cn > 0 or a.rx > 0 or a.tx > 0 or a.w > 0 or abs(b - a.start) <= s.sec then bucket_push(s, a) end
      a = { start = b, rx = 0, tx = 0, w = 0, c = 0, cn = 0 }
      acc[sk] = a
    end
    -- a saved bar held back because it looked future-dated (boot before clock sync): merge it
    -- once the clock reaches its window, or flush it once the window has closed
    if accf then
      local pf = valid_acc(accf[sk])
      if pf and pf.start < b then
        if pf.cn > 0 or pf.rx > 0 or pf.tx > 0 or pf.w > 0 then push_bar(s, pf) end
        accf[sk] = nil
      elseif pf and pf.start == b then
        a.rx, a.tx, a.w = a.rx + pf.rx, a.tx + pf.tx, a.w + pf.w
        a.c, a.cn = a.c + pf.c, a.cn + pf.cn
        accf[sk] = nil
      elseif not pf then
        accf[sk] = nil
      end
    end
    a.rx = a.rx + drx; a.tx = a.tx + dtx; a.w = a.w + dwl; a.c = a.c + conns; a.cn = a.cn + 1
  end
end

function M.add_wifi(b)
  if not b or b <= 0 or not acc then return end
  for idx = 1, 4 do
    local a = acc[SPECS[idx].k]
    if a then a.w = a.w + b end
  end
end

return M
