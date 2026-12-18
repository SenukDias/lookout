-- analytics/days: a device's connection rows (`flw`) are kept as one flat array beside the day
-- record. The day file and what callers read must be what they were with one table per row:
-- 150 rows at most (the oldest go first), samples of one destination within a minute added up.
local T = ...
local sys = require "lookout.sys"
local S = require "lookout.store"
local H = require "lookout.analytics.history"
local Days = require "lookout.analytics.days"
local json = sys.json
local A, B = "02:00:5e:00:00:01", "02:00:5e:00:00:02"

local function start(dir)
  sys.setup({})
  local cfg = { base = dir, run_dir = dir .. "/run", data_dir = dir .. "/data", storage_mode = "flash", quirks = {} }
  sys.exec("mkdir -p " .. cfg.run_dir .. " " .. cfg.data_dir)
  S.setup(cfg)
  local L = { cfg = cfg, P = H.load(cfg.data_dir) }
  Days.init(L)
  return L, cfg
end
-- the old layout, row for row: what rec_flow did with one table per row
local function model(rows, host, ip, app, proto, port, rx, tx, ts)
  local last = rows[#rows]
  if last and math.floor(last[1] / 60) == math.floor(ts / 60) and last[3] == host and last[4] == ip and last[5] == proto and last[6] == port then
    last[1], last[7], last[8] = ts, last[7] + rx, last[8] + tx
  else
    rows[#rows + 1] = { ts, app or "", host or "", ip or "", proto or "", port or 0, rx or 0, tx or 0 }
    if #rows > 150 then table.remove(rows, 1) end
  end
end

T.test("days: flat connection rows read, save and load exactly as one table per row did", function()
  local dir = T.tmpdir()
  local _, cfg = start(dir)
  local want = {}
  local function add(...) Days.rec_flow(A, ...); model(want, ...) end
  T.eq(Days.flows(A), nil, "a device with no record")
  add("one.example", "198.51.100.1", "Video", "tcp", 443, 10, 1, 600)
  add("one.example", "198.51.100.1", "Video", "tcp", 443, 5, 2, 630)      -- the same minute: added up
  add("one.example", "198.51.100.1", "Video", "tcp", 443, 7, 3, 660)      -- the next minute: a new row
  add("one.example", "198.51.100.1", "Video", "udp", 443, 1, 1, 661)      -- another protocol
  add("two.example", "198.51.100.2", nil, "tcp", 80, 2, 2, 662)
  T.same(Days.flows(A), want)
  T.same(Days.flows(A)[1], { 630, "Video", "one.example", "198.51.100.1", "tcp", 443, 15, 3 })
  T.eq(Days.DAY.dev[A].flw, nil, "the record itself holds no rows")
  -- up to the limit, at it, and round the ring more than once (coalescing at every seam)
  for i = 1, 400 do
    add("h" .. (i % 7) .. ".example", "198.51.100." .. (i % 5), "App" .. (i % 3), i % 2 == 0 and "tcp" or "udp", 400 + i % 4, i, i * 2, 1000 + i * 61)
    if i % 3 == 0 then add("h" .. (i % 7) .. ".example", "198.51.100." .. (i % 5), "App" .. (i % 3), i % 2 == 0 and "tcp" or "udp", 400 + i % 4, 1, 1, 1000 + i * 61 + 1) end
    if i == 140 or i == 145 or i == 146 or i == 151 or i == 300 or i == 400 then
      local got = Days.flows(A)
      T.eq(#got, math.min(150, #want), "rows after " .. i)
      T.same(got, want, "after " .. i)
    end
  end
  T.eq(#Days.flows(A), 150); T.eq(Days.flows(A)[150][1], 1000 + 400 * 61)
  T.ok(Days.flows(A)[1][1] < Days.flows(A)[2][1], "oldest first")
  Days.rec_flow(B, "b.example", "198.51.100.9", "", "tcp", 443, 1, 1, 5)
  -- the day file: rows as arrays, in order, like the record used to hold them
  Days.save()
  T.eq(Days.DAY.dev[A].flw, nil, "saving leaves no rows in the record")
  local file = cfg.data_dir .. "/days/" .. Days.DAY.day .. ".json"
  local doc = json.parse(T.readf(file))
  T.same(doc.dev[A].flw, want); T.same(doc.dev[B].flw, { { 5, "", "b.example", "198.51.100.9", "tcp", 443, 1, 1 } })
  T.eq(doc.day, Days.DAY.day)
  T.same(json.parse(Days.encode(Days.DAY)).dev[A].flw, want, "what save writes")
  -- a restart: the file's rows are taken up, and the next one joins them
  start(dir)
  T.eq(Days.DAY.dev[A].flw, nil); T.same(Days.flows(A), want); T.same(Days.flows(B), doc.dev[B].flw)
  add("after.example", "198.51.100.77", "", "tcp", 443, 3, 4, 1000 + 401 * 61)
  T.same(Days.flows(A), want); T.eq(#want, 150)
  Days.save()
  T.same(json.parse(T.readf(file)).dev[A].flw, want)
  -- a file with more rows than the limit (written by hand, or by a build with another limit)
  local big = { day = Days.DAY.day, dev = { [A] = { b = 0, q = 0, dom = {}, nd = 0, app = {}, remote_flows = true, flw = {} } }, apps = {}, rx = 0, tx = 0, dns = 0, blocked = 0, blk = {} }
  for i = 1, 170 do big.dev[A].flw[i] = { i * 100, "", "x.example", "198.51.100.3", "tcp", i, 1, 1 } end
  T.writef(file, json.stringify(big))
  start(dir)
  T.eq(#Days.flows(A), 150); T.eq(Days.flows(A)[1][1], 2100, "the newest 150"); T.eq(Days.flows(A)[150][6], 170)
  -- erasing a device takes its rows
  Days.erase(A)
  T.eq(Days.flows(A), nil)
  Days.rec_flow(A, "fresh.example", "198.51.100.4", "", "tcp", 443, 1, 1, 9)
  T.eq(#Days.flows(A), 1, "nothing of the erased rows comes back")
  T.sh("rm -rf " .. dir)
end)
