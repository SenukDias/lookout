-- Structures that used to grow over a day on a busy router: each is bounded or pruned now.
local T = ...
local sys = require "lookout.sys"
local S = require "lookout.store"
local json = sys.json

T.test("insights: a finished day written to after midnight goes back to text on the next save", function()
  sys.setup({})
  local dir = T.tmpdir()
  local cfg = { base = dir, run_dir = dir .. "/run", data_dir = dir .. "/data", storage_mode = "flash", quirks = {}, wan = "wan" }
  sys.exec("mkdir -p " .. cfg.run_dir .. " " .. cfg.data_dir)
  S.setup(cfg)
  local now = sys.time()
  local doc = { v = 1, out = {}, days = {} }
  for n = 0, 2 do doc.days[sys.date("%Y-%m-%d", now - n * 86400)] = { p = { n }, dev = {}, rx = 100 + n, tx = n } end
  T.writef(cfg.data_dir .. "/ins.json", json.stringify(doc))
  package.loaded["lookout.analytics.insights"] = nil
  local I = require "lookout.analytics.insights"
  I.init({ cfg = cfg, P = { today = { rx = 1, tx = 2 } } })
  local function live() local n = 0; for _ in pairs(I.INS.days) do n = n + 1 end; return n end
  T.eq(live(), 1, "only today is a table")
  -- the history tick closes yesterday's last minute after today has started
  local y = I.day(now - 86400); y.rx = 555
  T.eq(live(), 2, "yesterday thawed")
  I.save(now, true, true)
  T.eq(live(), 1, "back to one live day")
  T.eq(type(I.q.frozen[sys.date("%Y-%m-%d", now - 86400)]), "string", "yesterday is text again")
  local got = json.parse(T.readf(cfg.run_dir .. "/ins.json"))
  T.eq(got.days[sys.date("%Y-%m-%d", now - 86400)].rx, 555, "and keeps what was written to it")
  package.loaded["lookout.analytics.insights"] = nil
  T.sh("rm -rf " .. dir)
end)

T.test("geo: the map's server prefixes keep the last 30 minutes, and a full list makes room", function()
  package.loaded["lookout.analytics.geo"] = nil
  local GEO = require "lookout.analytics.geo"
  local I = require "lookout.analytics.insights"
  local saved = I.q
  I.q = { pb = {}, npb = 0 }
  GEO.init({ cfg = {} })
  local t = 100000
  for i = 1, 50 do I.q.pb["old" .. i] = { "192.0.2." .. i, 1, t - 2000 } end
  for i = 1, 20 do I.q.pb["new" .. i] = { "198.51.100." .. i, 1, t - 60 } end
  I.q.pb["ahead"] = { "203.0.113.1", 1, t + 5000 }            -- stamped before the clock went back
  I.q.npb = 71
  GEO.pbsweep(t)
  local n = 0; for k in pairs(I.q.pb) do n = n + 1; T.ok(k:sub(1, 3) == "new", k) end
  T.eq(n, 20); T.eq(I.q.npb, 20, "count matches")
  -- full: idle prefixes go first, then the quieter half
  local cap = sys.low_mem == true and GEO.PB_LOW or GEO.PB_CAP
  local m = {}
  for i = 1, cap do m["p" .. i] = { "x", i, i <= 10 and t - 400 or t - 10 } end
  I.q.npb = cap
  GEO.pbtrim(m, t)
  local left, busiest = 0, false
  for k in pairs(m) do left = left + 1; if k == "p" .. cap then busiest = true end end
  T.ok(left < cap, "room for new servers"); T.eq(I.q.npb, left, "count matches")
  T.ok(left >= cap / 2 - 10, "about half kept"); T.ok(busiest, "the busiest prefix stays")
  for i = 1, 10 do T.eq(m["p" .. i], nil, "idle ones went first") end
  I.q = saved
  package.loaded["lookout.analytics.geo"] = nil
end)

T.test("dns: 'using now' lookups older than 10 minutes are dropped for every device", function()
  sys.setup({})
  local D = require "lookout.analytics.dnsstate"
  local now = sys.now()
  local r, rf = D.dns.recent, D.dns.recentfg
  r["192.0.2.10"] = { YouTube = now - 700 }                 -- wired device nobody asked about
  r["2001:db8::1"] = { Netflix = now - 30, Spotify = now - 900 }
  rf["192.0.2.10"] = { YouTube = now - 700 }
  D.decay()
  T.eq(r["192.0.2.10"], nil, "an empty device goes")
  T.eq(rf["192.0.2.10"], nil)
  T.eq(r["2001:db8::1"].Netflix, now - 30, "recent ones stay")
  T.eq(r["2001:db8::1"].Spotify, nil)
  r["2001:db8::1"] = nil
end)
