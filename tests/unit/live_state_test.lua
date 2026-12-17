local T = ...
local sys = require "lookout.sys"
local live = require "lookout.live_state"
local json = sys.json

local function sample()
  return { ts = 123, history = { h1 = { d = { 1, 2 } }, d1 = {}, w1 = {}, m1 = {}, totals = { rx = 5 } },
    caps = { wifi = { ok = true } }, days = { "2026-05-13" }, events = {} }
end

T.test("live state: cached fragments round-trip through jsonc across rotations and replacements", function()
  local state, cache = sample(), {}
  local function check(b, e)
    local want = json.parse(json.stringify(state))
    local full, slim, tag = live.encode(cache, state, b, e)
    T.same(json.parse(full), want)
    T.same(json.parse(json.stringify(state)), want, "source was restored")
    if #state.events > 0 then
      want.events = nil
      T.same(json.parse(slim), want)
      T.ok(tag)
    else
      T.eq(slim, nil); T.eq(tag, nil)
    end
    return tag
  end
  check(0, 0)
  state.history.d1.d = {}
  for i = 1, 144 do state.history.d1.d[i] = i end
  state.events = { { 123, "router", "kind", 'braces } , "events": [' }, { 123, "mac", "kind", "one" } }
  local tag = check(1, 1)
  state.ts, state.history.totals.rx = 125, 10
  T.eq(check(1, 1), tag)
  state.history.h1.d[1], state.history.h1.d[2] = 2, 3
  state.days = { "2026-05-14" }
  state.caps = { vpn = { ok = true }, aps = { ok = true } }
  T.eq(check(2, 1), tag)
  table.remove(state.events, 1)
  state.events[2] = { 123, "mac", "kind", "two" }
  T.ok(check(2, 2) ~= tag, "same length and timestamps")
  table.remove(state.events, 1)
  check(2, 2)
  state.events = {}
  check(2, 2)
end)

T.test("live state: slim write failure leaves a current full document and no event marker", function()
  local state, cache, run = sample(), {}, T.tmpdir()
  state.events = { { 123, "router", "kind", "one" } }
  live.write(cache, run, state, 0, 1)
  T.ok(T.readf(run .. "/state.ev"))
  T.sh("rm " .. run .. "/state-slim.json && mkdir " .. run .. "/state-slim.json")
  state.ts = 999
  live.write(cache, run, state, 0, 1)
  T.eq(json.parse(T.readf(run .. "/state.json")).ts, 999)
  T.eq(T.readf(run .. "/state.ev"), nil)
  T.sh("rm -rf " .. run)
end)
