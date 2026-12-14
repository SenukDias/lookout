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
local json = sys.json
local writef, loadjson = sys.writef, sys.loadjson

local M = {}
local P, DAYS, ONESHOT
-- 7-day history: one small JSON per day in $DATA/days (per device: bytes, DNS
-- lookups per domain, app counts). Today's file is rewritten every 30 min;
-- finished days are written once at midnight; older than 7 days are deleted.
local function newday(day) return { day = day, dev = {}, apps = {}, rx = 0, tx = 0, dns = 0, blocked = 0, blk = {} } end
function M.init(L)
  P, ONESHOT = L.P, L.cfg.oneshot
  DAYS = L.cfg.data_dir .. "/days"
  sys.exec("mkdir -p " .. DAYS)
  M.DIR = DAYS
  M.DAY = loadjson(DAYS .. "/" .. sys.date("%Y-%m-%d") .. ".json", nil) or newday(sys.date("%Y-%m-%d"))
  if P and P.seen then
    local keep = require("lookout.store").days()
    local cut = sys.time() - keep * 86400
    for _, f in ipairs(sys.ls(DAYS)) do
      local y, m, d = f:match("^(%d+)%-(%d+)%-(%d+)%.json$")
      if y then
        local ts = os.time({
          year = tonumber(y), month = tonumber(m),
          day = tonumber(d), hour = 12
        })
        if ts and ts >= cut then
          local doc = loadjson(DAYS .. "/" .. f, nil)
          if doc and type(doc.dev) == "table" then
            for mac, dv in pairs(doc.dev) do
              if type(dv) == "table" and
                 ((dv.b or 0) > 0 or (dv.q or 0) > 0) then
                if not P.seen[mac] or P.seen[mac] < ts then
                  P.seen[mac] = ts
                end
              end
            end
          end
        end
      end
    end
  end
end
local function daydev(mac)
  local d = M.DAY.dev[mac]
  if not d then
    d = { b = 0, q = 0, dom = {}, nd = 0, app = {},
          rx = 0, tx = 0, sc = {}, hr = {},
          ab2 = {}, dom2 = {}, dst2 = {}, flw = {} }
    M.DAY.dev[mac] = d
  end
  if type(d.sc) ~= "table" then d.sc = {} end
  if type(d.hr) ~= "table" then d.hr = {} end
  if type(d.ab2) ~= "table" then d.ab2 = {} end
  if type(d.dom2) ~= "table" then d.dom2 = {} end
  if type(d.dst2) ~= "table" then d.dst2 = {} end
  if type(d.flw) ~= "table" then d.flw = {} end
  return d
end
local function bump4(tbl, k, rx, tx, nw, ts, cap)
  if not k or k == "" then return end
  local r = tbl[k]
  if r then
    r[1] = (r[1] or 0) + rx
    r[2] = (r[2] or 0) + tx
    if nw then r[3] = (r[3] or 0) + 1 end
    if ts and ts > (r[4] or 0) then r[4] = ts end
    return
  end
  local n = 0
  for _ in pairs(tbl) do n = n + 1 end
  if n < cap then
    tbl[k] = { rx, tx, 1, ts or 0 }
  elseif rx + tx > 0 then
    local mk, mv
    for ck, v in pairs(tbl) do
      local tot = (v[1] or 0) + (v[2] or 0)
      if not mv or tot < mv then mk, mv = ck, tot end
    end
    if mk and (rx + tx) > mv then
      tbl[mk] = nil
      tbl[k] = { rx, tx, 1, ts or 0 }
    end
  end
end
local function rec_flow(mac, host, site, ip, app, pr, pt,
                        rx, tx, nw, ts, sc)
  if not mac then return end
  rx = (rx and rx > 0) and math.floor(rx) or 0
  tx = (tx and tx > 0) and math.floor(tx) or 0
  if rx == 0 and tx == 0 and not nw then return end
  local dd = daydev(mac)
  dd.rx = (dd.rx or 0) + rx
  dd.tx = (dd.tx or 0) + tx
  sc = sc or "inet"
  local srow = dd.sc[sc] or { 0, 0 }
  srow[1], srow[2] = (srow[1] or 0) + rx, (srow[2] or 0) + tx
  dd.sc[sc] = srow
  local hkey = tostring(tonumber(os.date("%H", ts)) or 0)
  local hrow = dd.hr[hkey] or { 0, 0 }
  hrow[1], hrow[2] = (hrow[1] or 0) + rx, (hrow[2] or 0) + tx
  dd.hr[hkey] = hrow
  local hstr = (host and host ~= "") and tostring(host) or ""
  local istr = (ip and ip ~= "") and tostring(ip) or ""
  local akey = (app and app ~= "") and app
    or (site and site ~= "" and site)
    or ((rx + tx >= 4096 and hstr ~= "") and hstr)
    or "Other"
  bump4(dd.ab2, akey, rx, tx, nw, ts, 80)
  local dkey = (hstr ~= "" and not hstr:match("^%d+%.%d+"))
    and hstr or (site or "")
  if dkey ~= "" then
    bump4(dd.dom2, dkey, rx, tx, nw, ts, 120)
  end
  local dst_label = (hstr ~= "" and hstr or istr)
  if dst_label ~= "" then
    local dk = dst_label .. "|" .. istr
    bump4(dd.dst2, dk, rx, tx, nw, ts, 120)
    if dd.dst2[dk] and akey ~= "" then
      dd.dst2[dk][5] = akey
    end
  end
  if nw or rx + tx >= 2048 then
    local f = dd.flw
    local top = f[1]
    if top and top[2] == akey and top[3] == dst_label and
       top[6] == (pt or 0) and (ts - (top[1] or 0)) < 30 then
      top[1] = ts
      top[7] = (top[7] or 0) + rx
      top[8] = (top[8] or 0) + tx
    else
      table.insert(f, 1, {
        ts or 0, akey, dst_label, istr,
        pr or "", pt or 0, rx, tx
      })
      if #f > 150 then f[151] = nil end
    end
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
  for _, f in ipairs(sys.ls(DAYS)) do
    if f:match("^%d%d%d%d%-%d%d%-%d%d%.json$") then
      local p = DAYS .. "/" .. f
      local d = loadjson(p, nil)
      if d and d.dev and d.dev[mac] then
        d.dev[mac] = nil
        ok = writef(p, json.stringify(d)) and ok
      end
    end
  end
  return ok
end
local function prunedays()
  local keep = {}
  -- 31 days on flash or USB, 7 in RAM mode or on the light tier (store.lua)
  for i = 0, require("lookout.store").days() - 1 do keep[sys.date("%Y-%m-%d", sys.time() - i * 86400) .. ".json"] = true end
  for _, f in ipairs(sys.ls(DAYS)) do if not keep[f] then sys.remove(DAYS .. "/" .. f) end end
end

local function today_roll()
  local day = sys.date("%Y-%m-%d")
  if P.today.day ~= day then
    savedays(); M.DAY = newday(day); prunedays()
    P.today = { day = day, rx = 0, tx = 0, dns = 0, cached = 0, fwd = 0, fail = 0 }
  end
end
function M.list() local l = {}; for _, f in ipairs(sys.ls(DAYS)) do f = f:match("([%d%-]+)%.json"); if f then l[#l + 1] = f end end; if not l[1] or l[#l] ~= M.DAY.day then l[#l + 1] = M.DAY.day end; return l end
M.newday, M.daydev, M.rec_flow, M.save, M.prune, M.roll = newday, daydev, rec_flow, savedays, prunedays, today_roll

return M
