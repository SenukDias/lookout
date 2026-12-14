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
  for i = #list, 1, -1 do if list[i][2] == mac then table.remove(list, i) end end
end

local function clear_live(mac, set)
  DNS.erase(set); US.erase(set); DV.erase(mac)
  H.minute.dev[mac] = nil
end

local function state(L, mac, private, erase, set)
  local p = L.cfg.run_dir .. "/state.json"
  local doc = sys.loadjson(p, nil)
  if not doc then return true end
  for _, d in ipairs(doc.devices or {}) do
    if d.mac == mac then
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
  if enabled then clear_live(mac, set) end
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
  events(P.events, mac)
  Roam.erase(mac)
  clear_live(mac, set)
  local hist = sys.writef(L.cfg.data_dir .. "/hist.json", sys.json.stringify(P))
  local days = Days.erase(mac)
  local ins = I.erase(mac, M.day)
  local blackbox = BX.erase(mac)
  local current = state(L, mac, L.privacy[mac], true, set)
  local saved = not S.state.snapshot_dir or S.snapshot(sys.now(), true)
  if not (hist and days and ins and blackbox and current and saved) then return nil, "Could not erase all local history." end
  return { ok = true }
end

function M.erase_all(L)
  local DATA, RUN = L.cfg.data_dir, L.cfg.run_dir
  local active = {}
  for mac in pairs(L.here or {}) do
    if type(mac) == "string" and mac ~= "" then active[mac:lower()] = true end
  end
  local statep = RUN .. "/state.json"
  local doc = sys.loadjson(statep, nil)
  if type(doc) == "table" then
    for _, d in ipairs(doc.devices or {}) do
      if type(d.mac) == "string" and d.mac ~= "" then active[d.mac:lower()] = true end
    end
  end

  local names_path = DATA .. "/names.json"
  local nf = io.open(names_path, "r")
  if nf then
    local raw = nf:read("*a")
    nf:close()
    if raw and raw:match("%S") then
      local names = sys.json.parse(raw)
      if type(names) ~= "table" then
        return nil, "Could not read saved device names."
      end
      local kept_names = {}
      for mac, nm in pairs(names) do
        if active[tostring(mac):lower()] then kept_names[mac] = nm end
      end
      if not sys.writef(names_path, sys.json.stringify(kept_names)) then
        return nil, "Could not update saved device names."
      end
      L.names = kept_names
    end
  end

  local uci_out = sys.run("uci -q show lookout 2>/dev/null") or ""
  local del_secs = {}
  for line in uci_out:gmatch("[^\r\n]+") do
    local sec = line:match("^lookout%.([^%.=]+)=device$")
    if sec then
      local mac = (sys.run("uci -q get lookout." .. sec .. ".mac 2>/dev/null") or ""):match("^%s*(.-)%s*$"):lower()
      if mac == "" or not active[mac] then del_secs[#del_secs + 1] = sec end
    end
  end
  if #del_secs > 0 then
    for i = #del_secs, 1, -1 do sys.exec("uci -q delete lookout." .. del_secs[i] .. " 2>/dev/null") end
    sys.exec("uci -q commit lookout 2>/dev/null")
  end

  if type(doc) == "table" then
    for _, d in ipairs(doc.devices or {}) do
      d.first_seen, d.last_seen, d.roams, d.roams_today, d.roam_sig = nil, nil, nil, nil, nil
      d.act, d.sig_hist, d.spark_down_mbps, d.app_bytes = nil, nil, nil, nil
      d.dns, d.flows, d.using = nil, nil, nil
    end
    doc.offline = {}
    doc.events = {}
    doc.feed = {}
    doc.apps = {}
    doc.days = {}
    doc.history = nil
    if not sys.writef(statep, sys.json.stringify(doc)) then
      return nil, "Could not update runtime state."
    end
  end

  for _, f in ipairs(sys.ls(DATA .. "/days") or {}) do sys.remove(DATA .. "/days/" .. f) end
  for _, rel in ipairs({ "/hist.json", "/ins.json", "/blackbox.json", "/blackbox-prev.json", "/geoprobe.txt", "/hb" }) do
    sys.remove(DATA .. rel)
  end
  for _, f in ipairs(sys.ls(DATA .. "/crashes") or {}) do sys.remove(DATA .. "/crashes/" .. f) end
  for _, rel in ipairs({ "/ins.json", "/perf-hist.json", "/perf.json", "/ipdom.json", "/geoprobe.txt", "/state-slim.json", "/state.ev", "/writes.json" }) do
    sys.remove(RUN .. rel)
  end
  local df = io.open(RUN .. "/dns.log", "w")
  if df then df:close() end
  if S.state.snapshot_dir then os.remove(S.state.snapshot_dir .. "/snapshot.tar.gz") end

  L.P = {
    h1 = { d = {}, u = {}, w = {}, c = {} },
    d1 = { d = {}, u = {}, w = {}, c = {} },
    w1 = { d = {}, u = {}, w = {}, c = {} },
    m1 = { d = {}, u = {}, w = {}, c = {} },
    dev = {}, events = {}, seen = {},
    today = { day = sys.date("%Y-%m-%d"), rx = 0, tx = 0, dns = 0, cached = 0, fwd = 0, fail = 0 },
    hb = {}
  }
  Roam.reset()
  L.skip_save_on_restart = true
  L.reset_restart = true
  return { ok = true }
end

return M
