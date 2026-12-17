local sys = require "lookout.sys"
local DNS = require "lookout.analytics.dnsstate"
local US = require "lookout.analytics.using"
local DV = require "lookout.analytics.devices"
local BX = require "lookout.analytics.blackbox"
local H = require "lookout.analytics.history"
local I = require "lookout.analytics.insights"
local Days = require "lookout.analytics.days"
local Roam = require "lookout.roaming"
local Q = require "lookout.sync.queue"
local S = require "lookout.store"
local M = { FILE = "/privacy.json" }

local function drop(t, mac)
  if not t or t[mac] == nil then return false end
  t[mac] = nil
  return true
end

function M.day(d, mac)
  if type(d) ~= "table" then return false end
  local changed = drop(d.dev, mac)
  if d.geo then
    changed = drop(d.geo.dg, mac) or changed
    for _, w in pairs(d.geo.w or {}) do changed = drop(w.d, mac) or changed end
  end
  return changed
end

local function keys(L, mac)
  local set = { [mac] = true }
  if L.mac2ip[mac] then set[L.mac2ip[mac]] = true end
  for ip, m in pairs(L.ip2mac) do if m == mac then set[ip] = true end end
  for ip, key in pairs(L.v6nb or {}) do if set[key] then set[ip] = true end end
  for ip, key in pairs(L.v6key or {}) do if set[key] then set[ip] = true end end
  return set
end

local function events(list, mac)
  for i = #list, 1, -1 do if tostring(list[i][2]):lower() == mac then table.remove(list, i) end end
end

local function clear_live(mac, set)
  DNS.erase(set); US.erase(set); DV.erase(mac)
  H.minute.dev[mac] = nil
end

local function state(L, mac, private, erase, set)
  local p = L.cfg.run_dir .. "/state.json"
  -- Do not serve a pre-toggle snapshot to clients reusing the previous event list.
  sys.remove(L.cfg.run_dir .. "/state.ev")
  sys.remove(L.cfg.run_dir .. "/state-slim.json")
  local doc = sys.loadjson(p, nil)
  if not doc then return true end
  -- Match the next normalized document immediately, without deleting the user's setting.
  local choice = not private and L.names and L.names["type:" .. mac] or nil
  for _, d in ipairs(doc.devices or {}) do
    if d.mac == mac then
      d.device_type = choice
      d.private = private or nil
      if private or erase then
        d.first_seen, d.last_seen, d.roams, d.roams_today, d.roam_sig = nil, nil, nil, nil, nil
        d.act, d.sig_hist, d.spark_down_mbps, d.app_bytes = nil, nil, nil, nil
        d.dns, d.flows, d.using = nil, nil, nil
      end
    end
  end
  for i = #(doc.offline or {}), 1, -1 do
    local d = doc.offline[i]
    if d.mac == mac then
      d.device_type = choice
      if erase then table.remove(doc.offline, i)
      elseif private then
        d.private, d.last_seen, d.left_at, d.left_why = true, nil, nil, nil
        d.roams, d.roams_today, d.roam_sig = nil, nil, nil
      elseif d.private then
        d.private, d.last_seen = nil, L.P.seen[mac]
      end
    end
  end
  if private or erase then
    events(doc.events or {}, mac)
    for i = #(doc.feed or {}), 1, -1 do if set[doc.feed[i][2]] then table.remove(doc.feed, i) end end
  end
  return sys.writef(p, sys.json.stringify(doc))
end

function M.set(L, mac, enabled)
  if S.state.fallback then return nil, "Reconnect history storage before changing privacy mode." end
  local set = keys(L, mac)
  if enabled then
    local ok, err = Q.erase(mac, set, function(d) return M.day(d, mac) end)
    if not ok then return nil, err end
  end
  local old = L.privacy[mac]
  L.privacy[mac] = enabled or nil
  if not sys.writef(L.cfg.data_dir .. M.FILE, sys.json.stringify(L.privacy)) then
    L.privacy[mac] = old
    return nil, "Could not save privacy mode."
  end
  if enabled then
    clear_live(mac, set)
    require("lookout.analytics.identity").forget(L, mac)
  end
  if old and not enabled then US.resume(mac) end
  if S.state.snapshot_dir and not S.snapshot(sys.now(), true) then return nil, "Could not save privacy mode to history storage." end
  if not state(L, mac, enabled, false, set) then return nil, "Could not refresh device state." end
  return { ok = true, private = enabled }
end

function M.erase(L, mac)
  if S.state.fallback then return nil, "Reconnect history storage before erasing history." end
  local set = keys(L, mac)
  local ok, err = Q.erase(mac, set, function(d) return M.day(d, mac) end)
  if not ok then return nil, err end
  local P = L.P
  P.dev[mac], P.seen[mac] = nil, nil
  require("lookout.analytics.identity").forget(L, mac)
  events(P.events, mac)
  -- An empty ring on the next boot must not bring an erased association back.
  if #P.events == 0 then P.reset_at = sys.time() end
  Roam.erase(mac)
  clear_live(mac, set)
  US.resume(mac, true)
  local hist = sys.writef(L.cfg.data_dir .. "/hist.json", sys.json.stringify(P))
  local days = Days.erase(mac)
  local ins = I.erase(mac, M.day)
  local blackbox = BX.erase(mac)
  local current = state(L, mac, L.privacy[mac], true, set)
  local saved = not S.state.snapshot_dir or S.snapshot(sys.now(), true)
  if not (hist and ins and blackbox and current and saved) then return nil, "erase_incomplete" end
  if not days then return nil, "erase_days_incomplete" end
  return { ok = true }
end

function M.erase_all(L)
  if S.state.fallback or S.check(sys.now()) == "lost" then
    return nil, "Reconnect history storage before erasing history."
  end
  local data, run = L.cfg.data_dir, L.cfg.run_dir
  local names, why = sys.loadjson_checked(data .. "/names.json")
  if not names then return nil, why end
  local doc = sys.loadjson(run .. "/state.json", nil)
  if not doc or type(doc.devices) ~= "table" then return nil, "Wait for a fresh device list and try again." end
  local active, kept = {}, {}
  for _, d in ipairs(doc.devices) do active[d.mac:lower()] = true end
  for key, value in pairs(names) do
    local mac = key:gsub("^type:", ""):gsub("^icon:", ""):lower()
    if active[mac] then kept[key] = value end
  end
  local ok, err = Q.erase_all()
  if not ok then return nil, err end
  -- Do not let the normal stop path write the pre-reset history back to disk.
  L.reset_restart = true
  local function remove(path)
    local exists, reason = sys.exists_checked(path)
    if exists then return sys.remove(path) end
    return reason == "missing"
  end
  for _, dir in ipairs({ data .. "/days", data .. "/crashes", data .. require("lookout.ins_archive").DIR }) do
    local files, failure = sys.ls(dir)
    if failure then ok = false end
    for _, f in ipairs(files) do ok = remove(dir .. "/" .. f) and ok end
  end
  for _, file in ipairs({ "ins.json", "blackbox.json", "blackbox-prev.json", "geoprobe.txt", "hb" }) do
    ok = remove(data .. "/" .. file) and ok
  end
  for _, file in ipairs({ "ins.json", "perf-hist.json", "perf.json", "ipdom.json", "geoprobe.txt", "state-slim.json",
                           "state.ev", "state.json", "sync.json", "devlat.txt" }) do
    ok = remove(run .. "/" .. file) and ok
  end
  local t = sys.time()
  ok = sys.writef(data .. "/hist.json", sys.json.stringify({ reboot_ts = t, reset_at = t, crash_sig = L.P.crash_sig })) and ok
  ok = sys.writef(data .. "/names.json", sys.json.stringify(kept)) and ok
  if S.state.snapshot_dir then ok = S.snapshot(sys.now(), true) and ok end
  if not ok then return nil, "Some history could not be erased. Check storage and try again." end
  return { ok = true }
end

return M
