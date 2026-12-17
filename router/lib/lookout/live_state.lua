-- Encode the two live documents once. Only the outer braces of known objects
-- are spliced. All values (including text containing JSON syntax) use jsonc.
local sys = require "lookout.sys"
local encode = sys.json.stringify
local M = {}

function M.encode(cache, state, bars_rev, events_rev)
  local h, caps, days, events = state.history, state.caps, state.days, state.events
  -- Events are appended (sometimes sorted) by events.event, or removed
  -- by device erasure. The revision catches even a full ring rotating within
  -- one second; a length change catches erasure without another append.
  local has_events = #events > 0
  if not has_events then
    cache.events_json, cache.tag = nil, nil
  elseif not cache.events_json or cache.events_rev ~= events_rev or cache.count ~= #events then
    cache.events_json = encode(events)
    cache.events_rev, cache.count = events_rev, #events
    cache.tag = string.format("%.0f-%d-%d", sys.now() * 1e6, events_rev, #events)
  end
  -- For a fresh install, encoding a few bars directly costs less than
  -- building two additional strings. Only count entries on a ring change.
  if cache.bars_rev ~= bars_rev or cache.sparse == nil then
    local count = 0
    for _, k in ipairs({ "h1", "d1", "w1", "m1" }) do count = count + #(h[k].d or {}) end
    cache.sparse = count < 64
    cache.bars_rev = bars_rev
    cache.bars = nil
  end
  local slim
  if cache.sparse then
    if not has_events then return encode(state) end
    state.events = nil
    slim = encode(state)
    state.events = events
  else
    -- History rings rotate in place, including when full. Totals include this
    -- tick's partial bars and must always be encoded afresh.
    if not cache.bars then
      local bars = encode({ h1 = h.h1, d1 = h.d1, w1 = h.w1, m1 = h.m1 })
      cache.bars = bars:sub(1, -2) .. ',"totals":'
    end
    if cache.caps ~= caps then
      cache.caps_json, cache.caps = encode(caps), caps
    end
    if cache.days ~= days then
      cache.days_json, cache.days = encode(days), days
    end
    state.history, state.caps, state.days = nil, nil, nil
    if has_events then state.events = nil end
    local main = encode(state)
    state.history, state.caps, state.days, state.events = h, caps, days, events
    slim = main:sub(1, -2) .. ',"caps":' .. cache.caps_json .. ',"days":' .. cache.days_json
      .. ',"history":' .. cache.bars .. encode(h.totals) .. '}}'
    if not has_events then return slim end
  end
  return slim:sub(1, -2) .. ',"events":' .. cache.events_json .. '}', slim, cache.tag
end

function M.write(cache, run, state, bars_rev, events_rev)
  local full, slim, tag = M.encode(cache, state, bars_rev, events_rev)
  local path = run .. "/state.ev"
  -- Never advertise a new revision until both writes succeeded.
  if cache.published ~= tag or not tag then
    if sys.exists(path) then sys.remove(path) end
    cache.published = nil
  end
  if slim and not sys.writef(run .. "/state-slim.json", slim) then
    sys.remove(path)
    cache.published, tag = nil, nil
  end
  if not sys.writef(run .. "/state.json", full) then return end
  if tag and (tag ~= cache.published or not sys.exists(path)) then
    if sys.writef(path, tag) then cache.published = tag end
  end
end

return M
