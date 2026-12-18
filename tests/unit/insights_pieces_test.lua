-- analytics/insights: finished days are kept as JSON text and only today as a table. A save
-- hands sys.writef the document's pieces, which it writes one after the other; the file must be
-- the document it was with every day a table.
local T = ...
local sys = require "lookout.sys"
local S = require "lookout.store"
local json = sys.json

T.test("sys.writef writes a list of pieces as one file", function()
  sys.setup({})
  local d = T.tmpdir()
  T.ok(sys.writef(d .. "/a", { '{"a":', "1", ',"b":"', ("x"):rep(70000), '"}' }))
  local got = T.readf(d .. "/a")
  T.eq(#got, 70000 + 14); T.eq(json.parse(got).a, 1); T.eq(#json.parse(got).b, 70000)
  T.ok(sys.writef(d .. "/a", {})); T.eq(T.readf(d .. "/a"), "", "no pieces: an empty file")
  T.ok(sys.writef(d .. "/a", "text")); T.eq(T.readf(d .. "/a"), "text", "a string as before")
  T.eq(sys.exists(d .. "/a.tmp"), false, "nothing left beside it")
  T.sh("rm -rf " .. d)
end)

T.test("insights: a save writes the same document whether days are tables or text", function()
  sys.setup({})
  local dir = T.tmpdir()
  local cfg = { base = dir, run_dir = dir .. "/run", data_dir = dir .. "/data", storage_mode = "flash", quirks = {}, wan = "wan" }
  sys.exec("mkdir -p " .. cfg.run_dir .. " " .. cfg.data_dir)
  S.setup(cfg)
  local now = sys.time()
  local doc = { v = 1, out = { { now - 90000, now - 89000, "drop" } }, cs = sys.date("%Y-%m-%d", now - 2 * 86400), days = {} }
  for n = 0, 4 do
    local day = { p = {}, dev = { ["02:00:5e:00:00:01"] = { h = { n, 2, 3 }, s = { ['An "app"'] = 60 + n } } }, rx = 1000 + n, tx = 10 + n }
    for h = 1, 24 do day.p[h] = h + n / 10 end
    doc.days[sys.date("%Y-%m-%d", now - n * 86400)] = day
  end
  T.writef(cfg.data_dir .. "/ins.json", json.stringify(doc))
  package.loaded["lookout.analytics.insights"] = nil
  local I = require "lookout.analytics.insights"
  I.init({ cfg = cfg, P = { today = { rx = 1, tx = 2 } } })
  local kept, text = 0, 0
  for _ in pairs(I.INS.days) do kept = kept + 1 end
  for _, s in pairs(I.q.frozen) do T.eq(type(s), "string"); text = text + 1 end
  T.eq(kept, 1, "today is a table"); T.eq(text, 4, "the finished days are text")
  local pieces = I.pieces()
  T.eq(type(pieces), "table", "a save gets pieces, not one string")
  T.eq(table.concat(pieces), I.stringify())
  T.same(json.parse(I.stringify()), doc, "and they are the document")
  I.save(now, true, true)
  T.same(json.parse(T.readf(cfg.run_dir .. "/ins.json")), doc, "the run copy")
  T.same(json.parse(T.readf(cfg.data_dir .. "/ins.json")), doc, "the kept copy")
  -- a finished day that is asked for becomes a table again, once
  local y = I.day(now - 86400)
  T.eq(y.rx, 1001); y.rx = 7
  doc.days[sys.date("%Y-%m-%d", now - 86400)].rx = 7
  T.same(json.parse(I.stringify()), doc, "a thawed day is saved from its table")
  -- nothing kept as text (a new install): the document in one piece
  for k in pairs(I.q.frozen) do I.q.frozen[k] = nil end
  T.eq(type(I.pieces()), "string")
  package.loaded["lookout.analytics.insights"] = nil
  T.sh("rm -rf " .. dir)
end)
