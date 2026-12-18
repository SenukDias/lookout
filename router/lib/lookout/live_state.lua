-- Encode the live documents once a tick. Every top-level value and every member of the two
-- device lists is its own JSON fragment (all values, including text containing JSON syntax,
-- go through jsonc; only the outer braces are spliced). Slowly changing fragments (history
-- bars, caps, days, events) are reused while their source is unchanged, and comparing this
-- tick's fragments with the last tick's gives the delta document for free: Lua interns
-- strings, so an unchanged fragment is the same string.
--
--   state.json         the whole schema v2 document
--   state-slim.json    the same without "events" (a viewer that already holds them)
--   state.ev           the events revision the slim document belongs to
--   state-delta.json   what changed since the previous tick (docs/schema.md "Only what changed"):
--     {"delta":1,"from":"<id>","to":"<id>","ev":"<state.ev>","set":{key:value},"del":[key],
--      "merge":{key:{member:value}},
--      "lists":{"devices":{"order":[mac],"set":{mac:{}},"merge":{mac:{field:value}},
--                          "sub":{mac:{field:{member:value}}}}}}     (a list's elements: "0", "1", ...)
--     id is "<ts>-<router.uptime_s>": both are in the document, so a viewer checks the base
--     it holds against "from" itself and nothing depends on two files being read together.
--
-- Almost every device changes a little on every tick (its rate, its signal, the last point of
-- its sparkline), so a delta that sent changed devices whole would be most of the document.
-- A device that changed is therefore compared field by field, a field that is an object
-- (link, dns) member by member and a list of lists (flows) element by element, against the
-- fragments kept from its last change. Those
-- fragments are only taken for values that do change, and only while someone is looking.
local sys = require "lookout.sys"
local encode = sys.json.stringify
local tconcat, sformat, smatch, sbyte = table.concat, string.format, string.match, string.byte
local pairs, type = pairs, type
local M = {}

-- '"name":' for the keys of the document, its devices and their members (a fixed set; bounded anyway)
local KEYQ, KEYQ_N = {}, 0
local function keyq(k)
  local s = KEYQ[k]
  if s then return s end
  s = (type(k) == "string" and smatch(k, "^[%w_]+$")) and ('"' .. k .. '":') or (encode(tostring(k)) .. ":")
  if KEYQ_N >= 512 then KEYQ, KEYQ_N = {}, 0 end
  KEYQ[k], KEYQ_N = s, KEYQ_N + 1
  return s
end

local LISTS = { devices = true, offline = true }

-- The members of a table that jsonc writes as an object, each as its own fragment; nil for
-- anything else (a key that is not text).
local function members(v)
  local f = {}
  for k, x in pairs(v) do
    if type(k) ~= "string" then return nil end
    f[k] = encode(x)
  end
  return f
end

-- The elements of a table that jsonc writes as an array, each as its own fragment.
local function elements(v)
  local f = {}
  for i = 1, #v do f[i] = encode(v[i]) end
  return f
end

-- '"member":value,...' for the members of f that differ from pf; nil when a member is gone (that
-- cannot be said member by member: the caller sends the whole value). arr: f and pf are an
-- array's elements, named by their place counted from 0; nil when the length changed.
local function differing(pf, f, arr)
  local out, n = {}, 0
  if arr then
    if #pf ~= #f then return nil end
    for i = 1, #f do
      if pf[i] ~= f[i] then
        n = n + 1
        out[n] = '"' .. (i - 1) .. '":' .. f[i]
      end
    end
    return tconcat(out, ",")
  end
  for k in pairs(pf) do
    if f[k] == nil then return nil end
  end
  for k, frag in pairs(f) do
    if pf[k] ~= frag then
      n = n + 1
      out[n] = keyq(k) .. frag
    end
  end
  return tconcat(out, ",")
end

-- How many values may keep their members' fragments between ticks (each costs about the value's
-- own JSON again). A value past the cap is sent whole when it changes.
local function node_cap() return sys.low_mem and 48 or 256 end

-- One device that changed: what to send for it. node describes it at its last change:
--   { src = its fragment then, f = { field -> fragment }, sub = { field -> { src, f } } }
--   (sub: the members of an object field, or the elements of a list field, when that field changed)
-- -> fields ('"field":value,...' or nil), subs ('"field":{"member":value},...' or nil), node;
-- fields == false: send it whole (first change, a field gone, not an object).
local function device_diff(node, d, s, prev_s)
  local f = members(d)
  if not f then return false, nil, nil end
  local sub = node and node.sub
  local pf = node and node.src == prev_s and node.f
  local fields, subs = false, nil
  if pf then
    local gone = false
    for k in pairs(pf) do
      if f[k] == nil then gone = true; break end
    end
    if not gone then
      local fo, fn, so, sn = {}, 0, {}, 0
      for k, frag in pairs(f) do
        local old = pf[k]
        if old ~= frag then
          local piece
          -- an object that was an object: its members. A list of lists that was one (flows): its
          -- elements, when there are as many as before.
          local x, b = d[k], sbyte(frag)
          if old and type(x) == "table" and b == sbyte(old) and (b == 123 or (b == 91 and type(x[1]) == "table")) then
            local mf
            if b == 123 then mf = members(x) else mf = elements(x) end
            local cn = sub and sub[k]
            if mf and cn and cn.src == old then piece = differing(cn.f, mf, b == 91) end
            if mf then
              sub = sub or {}
              sub[k] = { src = frag, f = mf }
            end
            -- (most of a list changed: the list itself is no longer)
            if piece and #piece + 2 >= #frag then piece = nil end
          end
          if piece then
            sn = sn + 1
            so[sn] = keyq(k) .. "{" .. piece .. "}"
          else
            fn = fn + 1
            fo[fn] = keyq(k) .. frag
          end
        end
      end
      fields = fn > 0 and tconcat(fo, ",") or nil
      subs = sn > 0 and tconcat(so, ",") or nil
    end
  end
  if sub then
    for k in pairs(sub) do
      if f[k] == nil then sub[k] = nil end
    end
  end
  return fields, subs, { src = s, f = f, sub = sub }
end

-- A list of objects with a unique "mac": each member is encoded alone. Returns the array's JSON
-- and what the delta carries for it: nil (unchanged), a string (members and/or order), or false
-- (not such a list, no earlier tick, or nobody is looking: the caller treats it as any other value).
local function list_frag(slot, list, want)
  local n = #list
  local prev_by, prev_order = slot.by, slot.order
  local by, order, arr = {}, {}, {}
  local keyed = n > 0
  local set, sn = nil, 0
  local mg, mn, sb, bn = nil, 0, nil, 0
  local nodes, nn, cap = slot.nodes, 0, node_cap()
  local keep = nil
  local moved = not prev_order or #prev_order ~= n
  for i = 1, n do
    local d = list[i]
    local s = encode(d)
    arr[i] = s
    if keyed then
      local mac = type(d) == "table" and d.mac
      if type(mac) ~= "string" or by[mac] ~= nil or not smatch(mac, "^[%x:]+$") then
        keyed = false
      else
        by[mac], order[i] = s, mac
        local node = nodes and nodes[mac]
        local was = prev_by and prev_by[mac]
        if want and prev_by and was ~= s then
          local fields, subs
          if was and nn < cap then fields, subs, node = device_diff(node, d, s, was) else fields, node = false, nil end
          if fields == false then
            set = set or {}
            sn = sn + 1
            set[sn] = '"' .. mac .. '":' .. s
          else
            if fields then
              mg = mg or {}
              mn = mn + 1
              mg[mn] = '"' .. mac .. '":{' .. fields .. "}"
            end
            if subs then
              sb = sb or {}
              bn = bn + 1
              sb[bn] = '"' .. mac .. '":{' .. subs .. "}"
            end
          end
        end
        if node and nn < cap then
          keep = keep or {}
          keep[mac] = node
          nn = nn + 1
        end
        if not moved and prev_order[i] ~= mac then moved = true end
      end
    end
  end
  local json = n > 0 and ("[" .. tconcat(arr, ",") .. "]") or encode(list)
  if not keyed or not want then
    slot.by, slot.order, slot.nodes = nil, nil, nil
    return json, false
  end
  slot.by, slot.order, slot.nodes = by, order, keep
  if not prev_by then return json, false end
  if sn == 0 and mn == 0 and bn == 0 and not moved then return json, nil end
  local out, on = {}, 0
  if moved then on = on + 1; out[on] = '"order":["' .. tconcat(order, '","') .. '"]' end
  if sn > 0 then on = on + 1; out[on] = '"set":{' .. tconcat(set, ",") .. "}" end
  if mn > 0 then on = on + 1; out[on] = '"merge":{' .. tconcat(mg, ",") .. "}" end
  if bn > 0 then on = on + 1; out[on] = '"sub":{' .. tconcat(sb, ",") .. "}" end
  return json, "{" .. tconcat(out, ",") .. "}"
end

local BAR_KEYS = { "h1", "d1", "w1", "m1" }

-- -> full, slim, tag, delta. slim and tag only while there are events; delta only when the
-- previous tick's fragments are known and the delta is worth sending. want == false: nobody is
-- looking, so no delta and nothing kept for the next one.
function M.encode(cache, state, bars_rev, events_rev, want)
  want = want ~= false
  local h, caps, days, events = state.history, state.caps, state.days, state.events
  -- Events are appended (sometimes sorted) by events.event, or removed
  -- by device erasure. The revision catches even a full ring rotating within
  -- one second; a length change catches erasure without another append.
  local has_events = type(events) == "table" and #events > 0
  if not has_events then
    cache.events_json, cache.tag = nil, nil
  elseif not cache.events_json or cache.events_rev ~= events_rev or cache.count ~= #events then
    cache.events_json = encode(events)
    cache.events_rev, cache.count = events_rev, #events
    cache.tag = sformat("%.0f-%d-%d", sys.now() * 1e6, events_rev, #events)
  end
  -- For a fresh install, encoding a few bars directly costs less than
  -- keeping them apart. Only count entries on a ring change.
  if type(h) == "table" and (cache.bars_rev ~= bars_rev or cache.sparse == nil) then
    local count = 0
    for i = 1, 4 do
      local ring = h[BAR_KEYS[i]]
      count = count + #(type(ring) == "table" and ring.d or {})
    end
    cache.sparse = count < 64
    cache.bars_rev = bars_rev
    cache.bars = nil
  end
  local split_history = type(h) == "table" and cache.sparse == false
  local prev = want and cache.frag or nil
  local lists_prev = cache.lists or {}
  cache.lists = lists_prev
  -- the members of the top-level objects that change (router, wan): { key -> { src, f } }
  local nodes = want and cache.nodes or nil
  local keep, nn, cap = nil, 0, node_cap()
  local cur = {}
  local parts, pn = {}, 0
  local set, sn = {}, 0
  local lists, ln = {}, 0
  local merge, mn = {}, 0
  local events_part
  for k, v in pairs(state) do
    local kq = keyq(k)
    local s
    local plain = true
    if k == "events" and has_events then
      s = cache.events_json
      events_part = kq .. s
    elseif k == "history" and split_history then
      -- History rings rotate in place, including when full. Totals include this
      -- tick's partial bars and must always be encoded afresh.
      local bars = cache.bars
      if not bars then
        bars = encode({ h1 = h.h1, d1 = h.d1, w1 = h.w1, m1 = h.m1 })
        bars = bars:sub(1, -2) .. ',"totals":'
        cache.bars = bars
      end
      local totals = encode(h.totals)
      s = bars .. totals .. "}"
      if prev and prev[k] ~= s and cache.prev_bars == bars then
        mn = mn + 1
        merge[mn] = kq .. '{"totals":' .. totals .. "}"
        plain = false
      end
      cache.prev_bars = bars
    elseif k == "caps" then
      if cache.caps ~= caps or not cache.caps_json then cache.caps_json, cache.caps = encode(caps), caps end
      s = cache.caps_json
    elseif k == "days" then
      if cache.days ~= days or not cache.days_json then cache.days_json, cache.days = encode(days), days end
      s = cache.days_json
    elseif LISTS[k] and type(v) == "table" then
      local slot = lists_prev[k]
      if not slot then
        slot = {}
        lists_prev[k] = slot
      end
      local piece
      s, piece = list_frag(slot, v, want)
      if piece then
        ln = ln + 1
        lists[ln] = kq .. piece
        plain = false
      elseif piece == nil then
        plain = false
      end
    else
      s = encode(v)
      -- an object that changed and was an object: its members, when the last change left them
      local was = prev and prev[k]
      local node = nodes and nodes[k]
      if was and was ~= s and nn < cap and sbyte(s) == 123 and sbyte(was) == 123 and type(v) == "table" then
        local f = members(v)
        local piece = f and node and node.src == was and differing(node.f, f) or nil
        node = f and { src = s, f = f } or nil
        if piece then
          mn = mn + 1
          merge[mn] = kq .. "{" .. piece .. "}"
          plain = false
        end
      end
      if node and nn < cap then
        keep = keep or {}
        keep[k] = node
        nn = nn + 1
      end
    end
    cur[k] = s
    if not (k == "events" and has_events) then
      pn = pn + 1
      parts[pn] = kq .. s
    end
    if plain and prev and prev[k] ~= s then
      sn = sn + 1
      set[sn] = kq .. s
    end
  end
  if not split_history then cache.prev_bars = nil end
  for k in pairs(lists_prev) do
    if cur[k] == nil then lists_prev[k] = nil end
  end
  local body = tconcat(parts, ",")
  local full, slim, tag
  if events_part then
    slim = "{" .. body .. "}"
    full = "{" .. body .. (pn > 0 and "," or "") .. events_part .. "}"
    tag = cache.tag
  else
    full = "{" .. body .. "}"
  end

  -- the delta: only between two ticks with distinct ids
  local router = state.router
  local ts, up = state.ts, type(router) == "table" and router.uptime_s or nil
  local id
  if type(ts) == "number" and type(up) == "number" and ts % 1 == 0 and up % 1 == 0 and ts >= 0 and up >= 0 then
    id = sformat("%.0f-%.0f", ts, up)
  end
  local delta
  local from = cache.id
  if prev and id and from then
    if id == from then
      -- two ticks in one second: a viewer could not tell them apart, so nothing may build on either
      cache.bad_id = id
    elseif from ~= cache.bad_id then
      local del, dn = nil, 0
      for k in pairs(prev) do
        if cur[k] == nil then
          del = del or {}
          dn = dn + 1
          del[dn] = encode(tostring(k))
        end
      end
      local out = { '{"delta":1,"from":"', from, '","to":"', id, '"' }
      local on = #out
      -- the events revision of the document it leads to (state.ev), so a viewer that follows
      -- deltas can still ask for the document without events when it has to start over
      if tag then out[on + 1], out[on + 2], out[on + 3] = ',"ev":"', tag, '"'; on = on + 3 end
      if sn > 0 then out[on + 1], out[on + 2], out[on + 3] = ',"set":{', tconcat(set, ","), "}"; on = on + 3 end
      if mn > 0 then out[on + 1], out[on + 2], out[on + 3] = ',"merge":{', tconcat(merge, ","), "}"; on = on + 3 end
      if ln > 0 then out[on + 1], out[on + 2], out[on + 3] = ',"lists":{', tconcat(lists, ","), "}"; on = on + 3 end
      if dn > 0 then out[on + 1], out[on + 2], out[on + 3] = ',"del":[', tconcat(del, ","), "]"; on = on + 3 end
      out[on + 1] = "}"
      delta = tconcat(out)
      -- The delta is sent as it is and the document compressed (to about a quarter): past that
      -- size the document is the shorter answer, and the viewer takes it.
      if #delta * 4 > #full then delta = nil end
    end
  end
  if want then
    cache.frag, cache.id, cache.nodes = cur, id, keep
  else
    cache.frag, cache.id, cache.nodes, cache.bad_id = nil, nil, nil, nil
  end
  return full, slim, tag, delta
end

function M.write(cache, run, state, bars_rev, events_rev, want)
  local full, slim, tag, delta = M.encode(cache, state, bars_rev, events_rev, want)
  local path = run .. "/state.ev"
  local dpath = run .. "/state-delta.json"
  -- Never advertise a new revision until both writes succeeded.
  if cache.published ~= tag or not tag then
    if sys.exists(path) then sys.remove(path) end
    cache.published = nil
  end
  if slim and not sys.writef(run .. "/state-slim.json", slim) then
    sys.remove(path)
    cache.published, tag = nil, nil
  end
  local wrote = sys.writef(run .. "/state.json", full)
  -- The delta follows the document it leads to; without one this tick, an older file must go
  -- (a viewer holding its "from" would be handed changes that end at an earlier document).
  if wrote and delta and sys.writef(dpath, delta) then
    cache.delta_on = true
  elseif cache.delta_on ~= false then
    if sys.exists(dpath) then sys.remove(dpath) end
    cache.delta_on = false
  end
  if not wrote then return end
  if tag and (tag ~= cache.published or not sys.exists(path)) then
    if sys.writef(path, tag) then cache.published = tag end
  end
end

return M
