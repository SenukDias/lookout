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
--   flows(mac)       today's `flw` rows of one device, as the day file holds them
-- `flw` in memory: one flat array per device, eight slots a row (ts, app, host, ip, proto, port,
-- rx, tx), kept beside the record (FLW, keyed by the record itself) instead of 150 small tables
-- in it: about a third less memory for a device with site recording on. The day file and op=day
-- are unchanged: save() writes the rows as arrays, as before.
local sys = require "lookout.sys"
local store = require "lookout.store"
local json = sys.json
local writef, loadjson = sys.writef, sys.loadjson

local M = {}
local P, DAYS, ONESHOT, listed
local floor = math.floor
local W, MAX_ROWS = 8, 150
local CAP = W * MAX_ROWS
-- device record -> flat rows. Weak keys: a record that is erased or belongs to a finished day
-- takes its rows with it. A full array is a ring: flat.h is the oldest row's index (0-based),
-- so the 151st row replaces the oldest without moving the others.
local FLW = setmetatable({}, { __mode = "k" })
local function pack_rows(rows)
  local flat, n = {}, 0
  local from = #rows > MAX_ROWS and (#rows - MAX_ROWS + 1) or 1
  for i = from, #rows do
    local r = rows[i]
    if type(r) == "table" then
      for j = 1, W do
        local v = r[j]
        -- a row with a missing column would shift every later one
        if v == nil then v = "" end
        flat[n + j] = v
      end
      n = n + W
    end
  end
  return flat
end
local function unpack_rows(flat)
  local rows = {}
  local count = floor(#flat / W)
  local h = count == MAX_ROWS and flat.h or 0
  for i = 1, count do
    local b = ((h + i - 1) % count) * W
    rows[i] = { flat[b + 1], flat[b + 2], flat[b + 3], flat[b + 4], flat[b + 5], flat[b + 6], flat[b + 7], flat[b + 8] }
  end
  return rows
end
-- rows a record still carries as arrays (a day file just loaded) move beside it, as they are
local function absorb(d)
  local rows = d.flw
  d.flw = nil
  if type(rows) ~= "table" then return FLW[d] end
  local flat = pack_rows(rows)
  FLW[d] = flat
  return flat
end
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
  if type(M.DAY.dev) == "table" then
    for _, d in pairs(M.DAY.dev) do
      if type(d) == "table" and d.flw ~= nil then absorb(d) end
    end
  end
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
  local flat = FLW[d]
  if d.flw ~= nil then flat = absorb(d) end
  -- Older day files with dst2 stored the client address in column four, newest first.
  -- Keep their host labels and byte counts without calling a client a destination.
  if d.dst2 and not d.remote_flows then
    if flat and #flat > 0 then
      local rows = unpack_rows(flat)
      for i = 1, #rows do rows[i][4] = "" end
      table.sort(rows, function(a, b) return a[1] < b[1] end)
      flat = pack_rows(rows)
      FLW[d] = flat
    end
    d.remote_flows = true
  end
  if not flat then
    flat = {}
    FLW[d] = flat
  end
  local n = #flat
  local h = n == CAP and flat.h or 0
  -- the newest row: the last one, or in a full ring the one before the oldest
  local b = (n == CAP and h > 0) and (h - 1) * W or n - W
  if n > 0 and floor(flat[b + 1] / 60) == floor(ts / 60) and flat[b + 3] == host
      and flat[b + 4] == ip and flat[b + 5] == proto and flat[b + 6] == port then
    flat[b + 1], flat[b + 7], flat[b + 8] = ts, flat[b + 7] + rx, flat[b + 8] + tx
  else
    if n >= CAP then
      b = h * W
      flat.h = (h + 1) % MAX_ROWS
    else
      b = n
    end
    flat[b + 1], flat[b + 2], flat[b + 3], flat[b + 4] = ts, app or "", host or "", ip or ""
    flat[b + 5], flat[b + 6], flat[b + 7], flat[b + 8] = proto or "", port or 0, rx or 0, tx or 0
  end
end
-- today's rows of one device, as arrays (a copy)
local function flows(mac)
  local d = M.DAY.dev[mac]
  if not d then return nil end
  local flat = d.flw ~= nil and absorb(d) or FLW[d]
  return flat and unpack_rows(flat) or nil
end
-- json.stringify(doc) with every device's rows in place as arrays, for the time of the encoding
local function encode_day(doc)
  local put, n = {}, 0
  if type(doc.dev) == "table" then
    for _, d in pairs(doc.dev) do
      local flat = type(d) == "table" and d.flw == nil and FLW[d] or nil
      if flat and #flat > 0 then
        d.flw = unpack_rows(flat)
        n = n + 1; put[n] = d
      end
    end
  end
  local ok, s = pcall(json.stringify, doc)
  for i = 1, n do put[i].flw = nil end
  if not ok then error(s, 0) end
  return s
end
local function savedays()
  if ONESHOT then return end
  M.DAY.rx, M.DAY.tx, M.DAY.dns = P.today.rx, P.today.tx, P.today.dns
  return writef(DAYS .. "/" .. M.DAY.day .. ".json", encode_day(M.DAY))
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
M.flows, M.encode = flows, encode_day

return M
