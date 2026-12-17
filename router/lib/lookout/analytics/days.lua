-- analytics/days: the per-day history in <data>/days/YYYY-MM-DD.json (per device: bytes, DNS
-- lookups per domain, app counts, ad block hits; `ab` app -> bytes while the connection counters
-- are usable, analytics/coverage.lua). Kept store.days() days: 31, or 7 in RAM / light tier.
-- Public:
--   init(L)          make the dir, load or start today's record
--   DAY              today's record (replaced at midnight by roll())
--   daydev(mac)      today's record for one device
--   save()           write today's file (not in one-shot mode)
--   roll()           at midnight: save, start a new day, prune old files, reset P.today
--   list()           day names on disk plus today (state.days)
local sys = require "lookout.sys"
local store = require "lookout.store"
local json = sys.json
local writef, loadjson = sys.writef, sys.loadjson

local M = {}
local P, DAYS, ONESHOT, listed
-- 7-day history: one small JSON per day in $DATA/days (per device: bytes, DNS
-- lookups per domain, app counts). Today's file is rewritten every 30 min;
-- finished days are written once at midnight; older than 7 days are deleted.
local function newday(day) return { day = day, dev = {}, apps = {}, rx = 0, tx = 0, dns = 0, blocked = 0, blk = {} } end
function M.init(L)
  P, ONESHOT, listed = L.P, L.cfg.oneshot, nil
  DAYS = L.cfg.data_dir .. "/days"
  sys.exec("mkdir -p " .. DAYS)
  M.DIR = DAYS
  M.DAY = loadjson(DAYS .. "/" .. sys.date("%Y-%m-%d") .. ".json", nil) or newday(sys.date("%Y-%m-%d"))
end
local function daydev(mac)
  local d = M.DAY.dev[mac]
  if not d then
    d = { b = 0, q = 0, dom = {}, nd = 0, app = {} }
    M.DAY.dev[mac] = d
  end
  return d
end
-- Only for site-list opt-ins. Each entry is a measured interval, not lifetime bytes.
-- Coalesce adjacent samples from the same destination within one minute.
local function rec_flow(mac, host, ip, app, proto, port, rx, tx, ts)
  local d = daydev(mac)
  local rows = d.flw or {}
  -- Older day files with dst2 stored the client address in column four, newest first.
  -- Keep their host labels and byte counts without calling a client a destination.
  if d.dst2 and not d.remote_flows then
    for _, row in ipairs(rows) do row[4] = "" end
    table.sort(rows, function(a, b) return a[1] < b[1] end)
    d.remote_flows = true
  end
  d.flw = rows
  local last = rows[#rows]
  if last and math.floor(last[1] / 60) == math.floor(ts / 60) and last[3] == host
      and last[4] == ip and last[5] == proto and last[6] == port then
    last[1], last[7], last[8] = ts, last[7] + rx, last[8] + tx
  else
    if #rows >= 150 then table.remove(rows, 1) end
    rows[#rows + 1] = { ts, app or "", host, ip, proto, port, rx, tx }
  end
end
local function savedays()
  if ONESHOT then return end
  M.DAY.rx, M.DAY.tx, M.DAY.dns = P.today.rx, P.today.tx, P.today.dns
  return writef(DAYS .. "/" .. M.DAY.day .. ".json", json.stringify(M.DAY))
end

function M.erase(mac)
  local ok = true
  if M.DAY.dev[mac] then M.DAY.dev[mac] = nil; ok = savedays() end
  local files, failure = sys.ls(DAYS)
  if failure then return false end
  for _, f in ipairs(files) do
    if f:match("^%d%d%d%d%-%d%d%-%d%d%.json$") then
      local p = DAYS .. "/" .. f
      local d = sys.loadjson_checked(p)
      if not d or (d.dev ~= nil and type(d.dev) ~= "table") then
        ok = false
      elseif d.dev and d.dev[mac] then
        d.dev[mac] = nil
        ok = writef(p, json.stringify(d)) and ok
      end
    end
  end
  return ok
end
local function prunedays()
  listed = nil
  local t = sys.time()
  local first, today = store.first_day(t, store.days()), sys.date("%Y-%m-%d", t)
  for _, f in ipairs(sys.ls(DAYS)) do
    local day = f:match("^(%d%d%d%d%-%d%d%-%d%d)%.json$")
    if not day or day < first or day > today then sys.remove(DAYS .. "/" .. f) end
  end
end

local function today_roll()
  local day = sys.date("%Y-%m-%d")
  if P.today.day ~= day then
    savedays(); M.DAY = newday(day); prunedays()
    P.today = { day = day, rx = 0, tx = 0, dns = 0, cached = 0, fwd = 0, fail = 0 }
  end
end
-- A live dashboard asks every two seconds. Avoid scanning and sorting a
-- year's directory on each tick. A rollover or USB redirect changes the list.
function M.list()
  local t, path = sys.time(), sys.rd(DAYS)
  if listed and listed.path == path and listed.day == M.DAY.day and t >= listed.at and t - listed.at < 60 then return listed.days end
  local files, err = sys.ls(DAYS)
  local days = {}
  for _, f in ipairs(files) do
    local day = f:match("^(%d%d%d%d%-%d%d%-%d%d)%.json$")
    if day then days[#days + 1] = day end
  end
  if days[#days] ~= M.DAY.day then days[#days + 1] = M.DAY.day end
  if not err and store.state.mode == "usb" then listed = { path = path, day = M.DAY.day, at = t, days = days } end
  return days
end
M.newday, M.daydev, M.rec_flow, M.save, M.prune, M.roll = newday, daydev, rec_flow, savedays, prunedays, today_roll

return M
