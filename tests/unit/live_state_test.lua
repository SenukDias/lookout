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

------------------------------------------------------------------ the delta (docs/schema.md "Delta")
-- what a viewer does with a delta (router/www/model.js applyDelta), on parsed documents
local function apply(doc, d)
  if d.delta ~= 1 or d.from ~= ("%d-%d"):format(doc.ts, doc.router.uptime_s) then return nil end
  local function over(base, with)
    local c = {}
    for k, v in pairs(base) do c[k] = v end
    for k, v in pairs(with) do c[k] = v end
    return c
  end
  local out = over(doc, d.set or {})
  for k, m in pairs(d.merge or {}) do out[k] = over(out[k], m) end
  for k, l in pairs(d.lists or {}) do
    local by, order = {}, l.order
    if not order then order = {}; for i, x in ipairs(out[k]) do order[i] = x.mac end end
    for _, x in ipairs(out[k]) do by[x.mac] = x end
    local list = {}
    for i, mac in ipairs(order) do
      local x = (l.set or {})[mac] or by[mac]
      if not x then return nil end
      if (l.merge or {})[mac] then x = over(x, l.merge[mac]) end
      for field, m in pairs((l.sub or {})[mac] or {}) do
        local to = {}
        -- (a list's elements are named by their place, counted from 0)
        if #x[field] > 0 then for place, v in pairs(m) do to[tonumber(place) + 1] = v end else to = m end
        x = over(x, { [field] = over(x[field], to) })
      end
      list[i] = x
    end
    out[k] = list
  end
  for _, k in ipairs(d.del or {}) do out[k] = nil end
  if d.to ~= ("%d-%d"):format(out.ts, out.router.uptime_s) then return nil end
  return out
end
local function dev(mac, rx, extra)
  local d = { mac = mac, ip = "192.168.1." .. tonumber(mac:sub(-2), 16), name = "dev " .. mac:sub(-2), rx = rx, tx = rx * 2,
              link = { kind = "wifi", signal = -50, ssid = "home " .. mac:sub(-2) }, spark = { 0, 0, rx },
              flows = { { "203.0.113.9", "tcp", 443, 100 }, { "203.0.113.10", "udp", 443, 200 }, { "2001:db8::1", "tcp", 5223, 300 }, { "203.0.113.11", "tcp", 80, 400 } } }
  for k, v in pairs(extra or {}) do d[k] = v end
  return d
end
-- A run of ticks that changes the document in every way a delta carries. Each step: what to
-- change, then { full, delta } as the encoder gives them. want[i] == false: nobody is looking.
local STEP = {}
local function delta_run()
  local A, B, C, D = "aa:bb:cc:00:00:01", "aa:bb:cc:00:00:02", "aa:bb:cc:00:00:03", "aa:bb:cc:00:00:04"
  local s = { schema = 2, version = "t", ts = 1000, interval_s = 2, router = { uptime_s = 500, model = 'A "quoted" } model', cpu_pct = 1, hist = { 1, 2, 3 } },
    wan = { up = true, rx_bps = 1, isp = "An ISP" }, devices = { dev(A, 1), dev(B, 2), dev(C, 3) }, offline = { dev(D, 0) },
    history = { h1 = { d = {} }, d1 = { d = {} }, w1 = {}, m1 = {}, totals = { rx = 5, tx = 6 } },
    caps = { wifi = { ok = true } }, days = { "2026-05-13" }, feed = { { 1, "a" } }, dns = { today = { q = 1 } },
    events = { { 999, "router", "boot", "started" } }, radios = { { name = ("r"):rep(4000) } } }
  for i = 1, 40 do s.history.h1.d[i] = i; s.history.d1.d[i] = i * 2 end   -- 80 bars: totals are kept apart
  local bars, evs = 1, 1
  local n, want = 0, {}
  local function tick() n = n + 1; s.ts, s.router.uptime_s = 1000 + 2 * n, 500 + 2 * n end
  local function b() for _, d in ipairs(s.devices) do if d.mac == B then return d end end end
  local steps = {
    { "first", function() end },
    -- a first change sends the value whole; the fragments it leaves are what the next change is told against
    { "whole", function() tick(); s.wan.rx_bps = 2; s.history.totals.rx = 9; s.devices[2] = dev(B, 20) end },
    { "fields", function() tick(); s.wan.rx_bps = 3; b().rx = 21; b().spark = { 0, 2, 21 }; b().link.signal = -51 end },
    { "members", function() tick(); s.wan.rx_bps = 4; b().rx = 22; b().link.signal = -52; b().link.rate = 866 end },
    { "only_members", function() tick(); b().link.signal = -53 end },
    -- a device that kept still for a tick is still told field by field
    { "still", function() tick() end },
    { "after_still", function() tick(); b().tx = 41; b().host = 'a "new" field' end },
    -- a list of lists: whole at its first change, then the elements that differ, whole again when
    -- its length changes or most of it did
    { "list", function() tick(); b().flows[2][4] = 201 end },
    { "elements", function() tick(); b().flows[2][4] = 202; b().flows[4][4] = 401 end },
    { "longer", function() tick(); b().flows[5] = { "203.0.113.12", "tcp", 22, 1 } end },
    { "elements_again", function() tick(); b().flows[5][4] = 2 end },
    { "most_elements", function() tick(); for i = 1, 5 do b().flows[i][4] = b().flows[i][4] + 1 end end },
    -- order only; then a device leaves for the offline list, one joins, one changes
    { "order", function() tick(); s.devices = { s.devices[3], s.devices[1], s.devices[2] } end },
    { "join_leave", function()
      tick()
      s.offline = { dev(D, 0), dev(A, 1) }; s.offline[2].link = nil
      s.devices = { dev(C, 30), s.devices[3], dev("aa:bb:cc:00:00:05", 5, { name = 'new "one" {' }) }
    end },
    -- a field goes, a member goes: neither can be said piece by piece
    { "member_gone", function() tick(); b().link.rate = nil; b().rx = 23 end },
    { "field_gone", function() tick(); b().host = nil; b().rx = 24; s.wan.isp = nil end },
    { "after_gone", function() tick(); b().rx = 25; b().link.signal = -54; s.wan.rx_bps = 5 end },
    -- a key appears, one goes, the events change, the bars rotate
    { "keys", function() tick(); s.vpn = { conns = {} }; s.dns = nil; evs = 2; s.events[2] = { 1008, A, "left", "went offline" }; bars = 2; s.history.h1.d[1] = 99 end },
    { "key_gone", function() tick(); s.vpn = nil; s.history.totals.tx = 7 end },
    -- nothing but the clock
    { "quiet", function() tick() end },
    -- two ticks in one second: no delta to it, none from it
    { "same_second", function() s.wan.rx_bps = 77 end },
    { "after_same_second", function() tick(); s.wan.rx_bps = 78 end },
    { "again", function() tick(); s.wan.rx_bps = 79 end },
    -- a list that cannot be told apart by mac travels whole
    { "twins", function() tick(); s.offline = { dev(D, 0), dev(D, 1) } end },
    { "after_twins", function() tick(); s.offline = { dev(D, 0) } end },
    { "empty", function() tick(); s.offline = {} end },
    { "after_empty", function() tick(); s.offline = { dev(D, 4) } end },
    -- nobody looking: no delta, and none from that document either
    { "unwatched", function() tick(); b().rx = 26 end, false },
    { "watched_again", function() tick(); b().rx = 27 end },
    { "and_on", function() tick(); b().rx = 28 end },
    -- most of the document changed: the document is the shorter answer
    { "most", function()
      tick()
      for i = 1, #s.devices do s.devices[i] = dev(s.devices[i].mac, 1000 + i, { name = ("x"):rep(200) }) end
      s.feed = { { 2, ("y"):rep(2500) } }
    end },
    { "last", function() tick(); s.wan.rx_bps = 80 end },
  }
  local cache, out = {}, {}
  for i, step in ipairs(steps) do
    STEP[step[1]] = i
    step[2]()
    local full, slim, tag, delta = live.encode(cache, s, bars, evs, step[3])
    out[i] = { full = full, slim = slim, tag = tag, delta = delta, name = step[1] }
  end
  return out
end

T.test("live state: each tick's delta leads from the last document to this one", function()
  local run = delta_run()
  local without = {}
  for i, r in ipairs(run) do
    local doc = json.parse(r.full)
    T.ok(type(doc) == "table" and doc.ts, "step " .. r.name .. " parses")
    if r.delta then
      local d = json.parse(r.delta)
      local prev = json.parse(run[i - 1].full)
      T.match(r.delta, '^{"delta":1,"from":"%d+%-%d+","to":"%d+%-%d+"', "the fixed head api.lua and the CGI entry read")
      T.eq(d.from, prev.ts .. "-" .. prev.router.uptime_s, "step " .. r.name); T.eq(d.to, doc.ts .. "-" .. doc.router.uptime_s, "step " .. r.name)
      T.eq(d.ev, r.tag, "the events revision it leads to (step " .. r.name .. ")")
      T.same(apply(prev, d), doc, "step " .. r.name)
      T.ok(#r.delta * 4 <= #r.full, "step " .. r.name .. ": no more than a quarter of the document")
    else
      without[#without + 1] = r.name
    end
  end
  -- first: nothing before it. same_second: the second of the tick before. after_same_second:
  -- starts from a document a viewer cannot tell from that one. unwatched and the tick after:
  -- nothing was kept. most: nearly everything changed.
  T.same(without, { "first", "same_second", "after_same_second", "unwatched", "watched_again", "most" })
  local B = "aa:bb:cc:00:00:02"
  local function d(name) return json.parse(run[STEP[name]].delta) end
  local whole = d("whole")
  T.same(whole.merge, { history = { totals = { rx = 9, tx = 6 } } }, "the bars stay, the totals travel")
  T.eq(whole.set.history, nil); T.eq(whole.lists.devices.order, nil, "same members in the same order")
  T.eq(whole.lists.devices.set[B].rx, 20, "a device's first change: whole"); T.eq(whole.lists.devices.merge, nil); T.eq(whole.lists.offline, nil)
  T.same(whole.set.wan, { up = true, rx_bps = 2, isp = "An ISP" }, "and so is an object's")
  local fields = d("fields")
  T.same(fields.lists.devices, { merge = { [B] = { rx = 21, spark = { 0, 2, 21 }, link = { kind = "wifi", signal = -51, ssid = "home 02" } } } },
         "its next change: the fields that differ (an object's first change among them, whole)")
  T.same(fields.merge.wan, { rx_bps = 3 }, "an object's next change: the members that differ"); T.eq(fields.set.wan, nil)
  T.same(fields.merge.router, { uptime_s = 504 }); T.eq(fields.set.router, nil); T.eq(fields.set.ts, 1004)
  T.same(d("members").lists.devices, { merge = { [B] = { rx = 22 } }, sub = { [B] = { link = { signal = -52, rate = 866 } } } }, "then an object field's members, a new one too")
  T.same(d("only_members").lists.devices, { sub = { [B] = { link = { signal = -53 } } } })
  T.eq(d("still").lists, nil)
  T.same(d("after_still").lists.devices, { merge = { [B] = { tx = 41, host = 'a "new" field' } } }, "a tick without a change does not lose the fragments; a new field")
  T.eq(#d("list").lists.devices.merge[B].flows, 4, "a list's first change: whole")
  T.same(d("elements").lists.devices, { sub = { [B] = { flows = { ["1"] = { "203.0.113.10", "udp", 443, 202 }, ["3"] = { "203.0.113.11", "tcp", 80, 401 } } } } }, "then the elements that differ, by place")
  T.eq(#d("longer").lists.devices.merge[B].flows, 5, "another length: whole"); T.eq(d("longer").lists.devices.sub, nil)
  T.same(d("elements_again").lists.devices, { sub = { [B] = { flows = { ["4"] = { "203.0.113.12", "tcp", 22, 2 } } } } })
  T.eq(#d("most_elements").lists.devices.merge[B].flows, 5, "every element changed: the list is the shorter way to say it")
  T.same(fields.lists.devices.merge[B].spark, { 0, 2, 21 }, "a list of numbers is never taken apart")
  T.same(d("order").lists.devices, { order = { "aa:bb:cc:00:00:03", "aa:bb:cc:00:00:01", B } }, "a new order alone")
  local jl = d("join_leave").lists
  T.eq(#jl.devices.order, 3); T.eq(jl.devices.set["aa:bb:cc:00:00:05"].name, 'new "one" {')
  T.eq(jl.devices.set["aa:bb:cc:00:00:03"].rx, 30, "a first change"); T.eq(jl.devices.set[B], nil, "an unchanged member is not sent again")
  T.eq(jl.offline.set["aa:bb:cc:00:00:01"].link, nil)
  T.same(d("member_gone").lists.devices, { merge = { [B] = { rx = 23, link = { kind = "wifi", signal = -53, ssid = "home 02" } } } }, "a member gone: the field whole")
  local fg = d("field_gone")
  T.eq(fg.lists.devices.merge, nil); T.eq(fg.lists.devices.set[B].rx, 24, "a field gone: the device whole"); T.eq(fg.lists.devices.set[B].host, nil)
  T.same(fg.set.wan, { up = true, rx_bps = 4 }, "a member of a top-level object gone: the object whole"); T.eq((fg.merge or {}).wan, nil)
  T.same(d("after_gone").lists.devices, { merge = { [B] = { rx = 25 } }, sub = { [B] = { link = { signal = -54 } } } }, "and piece by piece again after it")
  T.same(d("after_gone").merge.wan, { rx_bps = 5 })
  local keys = d("keys")
  T.same(keys.del, { "dns" }); T.ok(keys.set.vpn and keys.set.events and keys.set.history, "a new key, the events, and the rotated bars whole")
  T.eq(keys.merge.history, nil); T.same(d("key_gone").del, { "vpn" })
  local quiet = d("quiet")
  T.eq(quiet.lists, nil); T.eq(quiet.del, nil)
  T.same(quiet.set, { ts = quiet.set.ts }); T.same(quiet.merge, { router = { uptime_s = json.parse(run[STEP.quiet].full).router.uptime_s } }, "a quiet tick: the clock")
  T.ok(#run[STEP.quiet].delta < 160, "and that is small: " .. #run[STEP.quiet].delta .. " B")
  T.eq(#d("twins").set.offline, 2, "two members with one mac: the whole list")
  T.eq(d("after_twins").lists, nil); T.eq(#d("after_twins").set.offline, 1, "and the whole list again after it (nothing to compare with)")
  T.eq(d("after_empty").lists, nil); T.eq(#d("after_empty").set.offline, 1, "from an empty list: whole")
  T.eq(d("and_on").lists.devices.set[B].rx, 28, "watched again: whole first, as at the start")
  -- the JSON the dashboard's own check replays (dev/test-ui.mjs): the encoder's bytes, not re-encoded
  local parts = {}
  -- (the events revision is made from the clock: a fixed word in its place)
  for i, r in ipairs(run) do parts[i] = '{"full":' .. r.full .. ',"delta":' .. (r.delta and r.delta:gsub('^({"delta":1,"from":"[%d%-]+","to":"[%d%-]+","ev":")[%d%-]+"', '%1EV"') or "null") .. "}" end
  local text = "[" .. table.concat(parts, ",\n") .. "]\n"
  local out = os.getenv("LOOKOUT_DELTA_FIXTURE_OUT")
  if out then T.writef(out, text) end
  local kept = T.readf(T.fixture("delta/steps.json"))
  T.ok(kept, "tests/fixtures/delta/steps.json (write it with LOOKOUT_DELTA_FIXTURE_OUT=<file>)")
  if kept then T.same(json.parse(kept), json.parse(text), "the kept run is what the encoder gives today") end
end)

T.test("live state: the fragments kept for deltas are bounded, and dropped when nobody is looking", function()
  local sys = require "lookout.sys"
  local was = sys.low_mem
  local function run(low)
    sys.low_mem = low
    local s = { ts = 10, router = { uptime_s = 5 }, devices = {}, pad = ("p"):rep(200000) }
    for i = 1, 300 do s.devices[i] = { mac = ("aa:bb:cc:00:%02x:%02x"):format(math.floor(i / 256), i % 256), rx = 0, link = { signal = -50 } } end
    local cache, last = {}, nil
    for t = 1, 4 do
      s.ts, s.router.uptime_s = 10 + 2 * t, 5 + 2 * t
      for _, d in ipairs(s.devices) do d.rx = t end
      local full, _, _, delta = live.encode(cache, s, 0, 0)
      if t > 1 then T.same(apply(last, json.parse(delta)), json.parse(full), "tick " .. t) end
      last = json.parse(full)
    end
    local n = 0
    for _ in pairs(cache.lists.devices.nodes) do n = n + 1 end
    local d = json.parse(select(4, live.encode(cache, (function() s.ts, s.router.uptime_s = 30, 25; for _, x in ipairs(s.devices) do x.rx = 9 end; return s end)(), 0, 0)))
    local whole, pieces = 0, 0
    for _ in pairs(d.lists.devices.set or {}) do whole = whole + 1 end
    for _ in pairs(d.lists.devices.merge or {}) do pieces = pieces + 1 end
    return n, whole, pieces, cache, s
  end
  local n, whole, pieces = run(false)
  T.eq(n, 256, "256 devices keep their fields' fragments"); T.eq(pieces, 256); T.eq(whole, 44, "the rest travel whole")
  local cache, s
  n, whole, pieces, cache, s = run(true)
  T.eq(n, 48, "48 on a router short of memory"); T.eq(pieces, 48); T.eq(whole, 252)
  s.ts, s.router.uptime_s = 40, 35
  local _, _, _, delta = live.encode(cache, s, 0, 0, false)
  T.eq(delta, nil); T.eq(cache.frag, nil); T.eq(cache.nodes, nil); T.eq(cache.lists.devices.nodes, nil); T.eq(cache.lists.devices.by, nil, "nothing kept while nobody is looking")
  sys.low_mem = was
end)

T.test("live state: the delta file follows its document, and goes when a tick has none", function()
  local d = T.tmpdir()
  local cache = {}
  local s = { ts = 10, router = { uptime_s = 5 }, devices = {}, n = 1, pad = ("p"):rep(300) }
  live.write(cache, d, s, 0, 0)
  T.ok(T.readf(d .. "/state.json")); T.eq(T.readf(d .. "/state-delta.json"), nil, "no delta for the first document")
  s.ts, s.router.uptime_s, s.n = 12, 7, 2
  live.write(cache, d, s, 0, 0)
  local delta = json.parse(T.readf(d .. "/state-delta.json"))
  T.eq(delta.from, "10-5"); T.eq(delta.to, "12-7"); T.eq(delta.set.n, 2); T.eq(delta.ev, nil, "no events, no revision")
  T.same(apply({ ts = 10, router = { uptime_s = 5 }, devices = {}, n = 1, pad = s.pad }, delta), json.parse(T.readf(d .. "/state.json")))
  -- the same second again: the old delta must not stay beside the new document
  s.n = 3
  live.write(cache, d, s, 0, 0)
  T.eq(json.parse(T.readf(d .. "/state.json")).n, 3); T.eq(T.readf(d .. "/state-delta.json"), nil)
  s.ts, s.router.uptime_s = 14, 9
  live.write(cache, d, s, 0, 0)
  T.eq(T.readf(d .. "/state-delta.json"), nil, "nothing builds on a document that shared its id")
  s.ts, s.router.uptime_s = 16, 11
  live.write(cache, d, s, 0, 0)
  T.eq(json.parse(T.readf(d .. "/state-delta.json")).from, "14-9")
  T.sh("rm -rf " .. d)
end)
