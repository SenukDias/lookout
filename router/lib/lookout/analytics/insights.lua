-- analytics/insights: small daily rollups for the Insights page (data/ins.json, 35 days):
-- ping per hour, outages, minutes online and time in apps per device, WAN bytes, and the
-- 1-year history queued for the cloud. The data map (geo.lua) and server placement
-- (geoprobe.lua) keep their state in the same tables.
-- Public (all on this table, as in the original single file):
--   init(L)                load ins.json, set up the working state
--   INS, q                 the saved document and the working state (q = insq)
--   day(ts) dev(d, mac) z24() fmin(s)
--   up(t) ping(t, cf, g, isp) boot() pick(...) screen(t) cloud(t) save(t, live, force)
--   tick(t, netdev) pingevery(live)
local sys = require "lookout.sys"
local store = require "lookout.store"
local U = require "lookout.util"
local Q = require "lookout.sync.queue"
local E = require "lookout.analytics.events"
local DNS = require "lookout.analytics.dnsstate"
local A = require "lookout.analytics.apps"
local LANS = require "lookout.lans"
local US = require "lookout.analytics.using"
local SP = require "lookout.probes.system_proc"
local json = sys.json
local now, readf, writef, loadjson = sys.now, sys.readf, sys.writef, sys.loadjson
local r1 = U.r1
local dns, ct = DNS.dns, US.ct

local L, P, RUN, DATA, WAN, ONESHOT, AP
local INS, insq, FROZEN
-- Small daily rollups for the Insights page, normally kept 35 days in data/ins.json. The API reads a
-- copy in /tmp, refreshed every minute while someone is looking (every 10 min otherwise).
-- Per day:  p/pn/pl  ping to 1.1.1.1 per hour (sum of ms, answered, lost)
--           i/ia     ping to the ISP's gateway (WAN peer) per hour (sum of ms, answered)
--           dev[mac].h  minutes per hour with traffic;  dev[mac].s  estimated seconds per app
--           rx/tx    bytes through the WAN
-- out:  outages { start, end, kind, how }. kind: drop (internet down while the router was on),
--       power, crash, restart (by the ISP), reboot. down: the outage in progress, if any.
-- Power cuts: data/hb holds a timestamp written every 2 min; after a restart, the gap between
-- it and the boot time is time the router was off.
-- all insights functions live in one table (the original file needed that for Lua 5.1's
-- local and upvalue limits; it is kept so the code reads the same)
local insx = {}
function insx.init(L_)
  L, P = L_, L_.P
  RUN, DATA, ONESHOT = L.cfg.run_dir, L.cfg.data_dir, L.cfg.oneshot
  -- an access point has no internet link of its own to watch (no "line dropped" there)
  AP = L.cfg.topology == "ap"
  WAN = L.cfg.wan or (not AP and "wan" or nil)
  INS = loadjson(RUN .. "/ins.json", nil) or loadjson(DATA .. "/ins.json", {})
  INS.v, INS.days, INS.out = 1, INS.days or {}, INS.out or {}
  -- Keep finished days (< today) as compact JSON strings instead of live Lua tables
  -- (~3.7x smaller in RAM, and 60 s saves only re-encode today + metadata).
  FROZEN = {}
  if not sys.replay then
    local today = sys.date("%Y-%m-%d")
    for k, d in pairs(INS.days) do
      if k < today and type(d) == "table" then
        if d.geo then d.geo.w = nil end
        FROZEN[k] = json.stringify(d)
        INS.days[k] = nil
      end
    end
  end
  insq = { saved_r = 0, saved_d = now(), hb = 0, fails = 0, first_fail = nil, bsince = {}, scan = nil,
           fr = RUN .. "/ins.json", fd = DATA .. "/ins.json", hbf = DATA .. "/hb",
           sys = dns.sys, st = {}, usince = {}, frozen = FROZEN }
  -- time in apps, after each conntrack scan. Two questions, answered separately:
  --   is the device in use?  bytes per second from the Wi-Fi counters (a 60 s average too)
  --   which app?             decaying evidence per app: +3 for a foreground lookup since the last
  --                          scan, +1 per new connection (max 4), half-life 3 min. Open connections
  --                          only make an app eligible; their count says nothing (stale tabs).
  -- One app wins each interval and keeps it (sticky) until another shows clearly more activity.
  -- A video app streaming above 40 KB/s holds the time through buffering pauses. Sessions under
  -- 60 s are dropped (background refresh). Big game or package downloads and upload-heavy
  -- backups go to "~bulk", in use with no known app to "~other".
  insq.cls = { YouTube = "v", Netflix = "v", ["Prime Video"] = "v", JioHotstar = "v", ["Disney+"] = "v", SonyLIV = "v",
    ZEE5 = "v", ["Apple TV"] = "v", Twitch = "v", Crunchyroll = "v", Vimeo = "v", ["GeForce NOW"] = "v",
    TorBox = "v", ["Real-Debrid"] = "v", AllDebrid = "v", Premiumize = "v",
    Spotify = "a", ["Apple Music"] = "a", JioSaavn = "a", SoundCloud = "a",
    Zoom = "c", ["Google Meet"] = "c", Teams = "c",
    Steam = "g", PlayStation = "g", Xbox = "g", ["Epic Games"] = "g", ["Riot Games"] = "g", BGMI = "g", ["Free Fire"] = "g",
    ["Call of Duty"] = "g", ["Battle.net"] = "g", EA = "g", Roblox = "g", Minecraft = "g", Ubisoft = "g", Nintendo = "g",
    Supercell = "g", npm = "b", Docker = "b" }                      -- everything else is "i" (interactive)
  insq.gapok = { v = 120, a = 300, g = 60, c = 30, i = 60, b = 60 }   -- quiet seconds bridged, per class
  insx.INS, insx.q = INS, insq
end
function insx.z24() local a = {}; for i = 1, 24 do a[i] = 0 end; return a end
function insx.day(ts)
  local k = sys.date("%Y-%m-%d", ts)
  local d = INS.days[k]
  if not d then
    if FROZEN and FROZEN[k] then
      local ok, thawed = pcall(json.parse, FROZEN[k])
      if ok and type(thawed) == "table" then
        d = thawed
        INS.days[k] = d
        FROZEN[k] = nil
      end
    end
  end
  if not d then
    local z = insx.z24
    d = { p = z(), pn = z(), pl = z(), i = z(), ia = z(), dev = {}, rx = 0, tx = 0 }; INS.days[k] = d
    local first = store.first_day(ts, store.insights_days())
    for kk, dd in pairs(INS.days) do
      if kk < first or kk > k then INS.days[kk] = nil
      elseif kk < k then
        if dd.geo then dd.geo.w = nil end
        if not sys.replay and FROZEN then FROZEN[kk] = json.stringify(dd); INS.days[kk] = nil end
      end
    end
    if FROZEN then
      for kk in pairs(FROZEN) do if kk < first or kk > k then FROZEN[kk] = nil end end
    end
    while #INS.out > 300 do table.remove(INS.out, 1) end
  end
  return d, tonumber(sys.date("%H", ts)) + 1
end
function insx.dev(d, mac) local v = d.dev[mac]; if not v then v = { h = insx.z24(), s = {} }; d.dev[mac] = v end; return v end
function insx.fmin(s) s = math.floor(s / 60 + 0.5); return s >= 60 and string.format("%d h %d min", math.floor(s / 60), s % 60) or s .. " min" end
-- internet back: close the outage in progress (blips under 45 s are ignored)
function insx.up(t)
  local o = INS.down; if not o then return end
  INS.down = nil
  local dur = t - o[1]
  if dur < 45 then return end
  INS.out[#INS.out + 1] = { o[1], math.floor(t), o[2], o[3] }
  if o[2] == "drop" then
    E.event("router", "wan", (o[3] == "line" and "Internet line dropped" or o[3] == "uplink" and "Lost the main router" or "Internet stopped answering") .. " for " .. insx.fmin(dur) .. ".")
  end
end
function insx.ping(t, cf, g, isp)
  local d, h = insx.day(t)
  if cf then d.p[h] = r1(d.p[h] + cf); d.pn[h] = d.pn[h] + 1 else d.pl[h] = d.pl[h] + 1 end
  if isp then d.i[h] = r1(d.i[h] + isp); d.ia[h] = d.ia[h] + 1; insq.gwseen = true end
  if cf or g then insq.inetseen = true; insq.fails, insq.first_fail = 0, nil; insx.up(t)
  elseif AP and not insq.inetseen and (isp or not insq.gwseen) then
    -- an access point that has not reached the internet since it started (an address on a
    -- management network with no way out, or the main router is still dialling): there is no
    -- internet outage to time. Its main router answering is what "up" means until then.
    insq.fails, insq.first_fail = 0, nil
    if isp then insx.up(t) end
  else
    insq.fails = insq.fails + 1; insq.first_fail = insq.first_fail or math.floor(t)
    -- an access point whose main router answered before and is silent now lost its uplink;
    -- with the main router still answering, the internet beyond it is what stopped
    if insq.fails >= 2 and not INS.down then INS.down = { insq.first_fail, "drop", (AP and insq.gwseen and not isp) and "uplink" or "noinet" } end
  end
end
-- once at startup: was the router off or restarting since the last heartbeat?
function insx.boot()
  local up = SP.uptime() or 1e9
  local boot, hb = math.floor(sys.time() - up), tonumber(readf(insq.hbf) or "")
  if not hb or boot <= hb + 30 then return end
  local kind = "reboot"
  for _, e in ipairs(P.events) do
    if e[2] == "router" and e[1] >= hb - 300 and e[1] <= boot + 900 then
      if e[3] == "crash" then kind = "crash"
      elseif (e[4] or ""):find("power cut", 1, true) then kind = "power"
      elseif (e[4] or ""):find("internet provider", 1, true) then kind = "restart" end
    end
  end
  if INS.down then INS.out[#INS.out + 1] = { INS.down[1], hb, INS.down[2], INS.down[3] } end
  INS.down = { math.min(hb + 60, boot), kind, "boot" }  -- closed by the first answered ping
end
function insx.pick(s, u, fg, t0)
  local open, best, bs, vid, vs = {}, nil, 0, nil, -1
  for _, a in ipairs(u.apps or {}) do open[a[1]] = true end
  for a in pairs(open) do if not insq.sys[a] then
    local add = math.min(u.nb and u.nb[a] or 0, 4) + ((fg[a] or 0) > t0 and 3 or 0)
    if add > 0 then s.sc[a] = math.min((s.sc[a] or 0) + add, 20); s.ev = true end
    local sc = s.sc[a] or 0
    if insq.cls[a] == "v" then
      if not A.has_media(a) or not u.media_set or u.media_set[a] then
        if a == s.cur then vid, vs = a, 99 elseif sc > vs then vid, vs = a, sc end
      end
    elseif sc > bs then best, bs = a, sc end
  end end
  local cur = s.cur and open[s.cur] and s.cur or nil
  if cur and insq.cls[cur] == "v" and A.has_media(cur) and u.media_set and not u.media_set[cur] then cur = nil end
  if vid and s.e >= 40e3 and bs < 8 and (vid == cur or s.sc[vid] or not best) then return vid end
  if best and bs >= 2 and (not cur or best == cur or bs >= 1.5 * (s.sc[cur] or 0) + 2) then return best end
  if vid and not cur and (s.sc[vid] or 0) >= 2 then return vid end
  return cur
end
function insx.screen(t)
  local t0 = insq.scan; insq.scan = t
  local b, ub = insq.bsince, insq.usince; insq.bsince, insq.usince = {}, {}
  local dtc = t0 and (t - t0) or 0
  insq.gb = b
  if dtc <= 0 or dtc > 120 then insq.st = {}; return end
  local d, decay, k = insx.day(t), 0.5 ^ (dtc / 180), 1 - 0.5 ^ (dtc / 60)
  for mac, n in pairs(b) do
    local ip = LANS.key(L, mac)   -- the IPv4 address, or the MAC of a device with IPv6 only
    local u, fg = ip and ct.using[ip] or {}, ip and dns.recentfg[ip] or {}
    local s = insq.st[mac]; if not s then s = { e = 0, sc = {}, pend = 0, gap = 0 }; insq.st[mac] = s end
    local r, up = n / dtc, (ub[mac] or 0) / dtc
    s.e = s.e + (r - s.e) * k; s.ev = false
    for a, v in pairs(s.sc) do v = v * decay; s.sc[a] = v > 0.2 and v or nil end
    local app = insx.pick(s, u, fg, t0)
    local c = app and (insq.cls[app] or "i")
    if not (r >= 2000 or s.ev) then app = nil
    elseif (up > 60e3 and up > 2 * (r - up) and c ~= "c") or (s.e > 300e3 and (c == "g" or c == "b")) then app = "~bulk"
    elseif not app and s.ev then app = "~other" end
    if app then
      if app ~= "~bulk" and app ~= "~other" then s.cur = app end
      s.pend = s.pend + dtc + s.gap; s.gap = 0
      if s.live or s.pend >= 60 then
        local v = insx.dev(d, mac); v.s[app] = (v.s[app] or 0) + math.floor(s.pend + 0.5)
        s.pend, s.live = 0, true
      end
    else
      s.gap = s.gap + dtc
      if s.gap > (insq.gapok[insq.cls[s.cur or ""] or "i"]) then s.cur, s.pend, s.gap, s.live = nil, 0, 0, nil end
    end
  end
  for mac in pairs(insq.st) do if not b[mac] then insq.st[mac] = nil end end   -- left the network
end
-- 1-year history: each finished day (the same record the Insights page reads, plus the outages
-- that started that day) is queued once for the cloud "days" table (sync/queue.lua days(); the
-- sinks filter it to their privacy level and send it with their next batch). INS.cs is the last
-- day queued. The Worker in worker/, or the router's own read-back (op=history), serves them back.
-- The saved document as the pieces sys.writef writes one after the other (a string when no day is
-- kept as text). Joining them into one string copies the whole document, several times over when
-- done piece by piece: 1.1 MB of garbage on every save for 35 days of 20 devices, measured.
function insx.pieces()
  if not FROZEN or not next(FROZEN) then return json.stringify(INS) end
  local parts, n, sep = { '{"days":{' }, 1, ""
  for k, s in pairs(FROZEN) do
    if not INS.days[k] then
      parts[n + 1], parts[n + 2], parts[n + 3], parts[n + 4] = sep, json.stringify(k), ":", s
      n, sep = n + 4, ","
    end
  end
  for k, d in pairs(INS.days) do
    parts[n + 1], parts[n + 2], parts[n + 3], parts[n + 4] = sep, json.stringify(k), ":", json.stringify(d)
    n, sep = n + 4, ","
  end
  local days_saved = INS.days
  INS.days = nil
  local head = json.stringify(INS)
  INS.days = days_saved
  parts[n + 1] = head == "{}" and "}}" or ("}," .. head:sub(2))
  return parts
end
function insx.stringify()
  local d = insx.pieces()
  return type(d) == "table" and table.concat(d) or d
end
function insx.cloud(t)
  local today, ks, seen = sys.date("%Y-%m-%d", t), {}, {}
  for k in pairs(INS.days) do if k < today and k > (INS.cs or "") then ks[#ks + 1] = k; seen[k] = true end end
  if FROZEN then
    for k in pairs(FROZEN) do if not seen[k] and k < today and k > (INS.cs or "") then ks[#ks + 1] = k end end
  end
  if #ks == 0 then return end
  table.sort(ks)
  local list = {}
  for _, k in ipairs(ks) do
    local d = INS.days[k]
    if not d and FROZEN and FROZEN[k] then
      local ok, p = pcall(json.parse, FROZEN[k])
      if ok and type(p) == "table" then d = p end
    end
    if d then
      local c = {}
      for f, v in pairs(d) do c[f] = v end
      if d.geo then local g = {}; for f, v in pairs(d.geo) do if f ~= "w" then g[f] = v end end; c.geo = g end
      local y, m, dd = k:match("^(%d+)-(%d+)-(%d+)$")
      local s0 = os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(dd), hour = 0 })
      local out = {}; for _, o in ipairs(INS.out) do if o[1] >= s0 and o[1] < s0 + 86400 then out[#out + 1] = o end end
      c.out = out
      if L.privacy and next(L.privacy) then
        c = json.parse(json.stringify(c))
        local privacy = require "lookout.analytics.privacy"
        for mac in pairs(L.privacy) do privacy.day(c, mac) end
      end
      list[#list + 1] = { day = k, j = json.stringify(c), ts = string.format("%d", sys.time()) }
    end
  end
  if #list == 0 then return end
  Q.days(list)
  INS.cs = ks[#ks]
end
function insx.erase(mac, day)
  for _, k in ipairs({ "bsince", "usince", "gb", "st" }) do if insq[k] then insq[k][mac] = nil end end
  for _, d in pairs(INS.days) do day(d, mac) end
  if FROZEN then
    for k, s in pairs(FROZEN) do
      local ok, d = pcall(json.parse, s)
      if ok and type(d) == "table" and day(d, mac) then FROZEN[k] = json.stringify(d) end
    end
  end
  if INS.now then day({ geo = INS.now }, mac) end
  local data = insx.stringify()
  local ram = writef(insq.fr, data)
  local archived = require("lookout.ins_archive").erase(DATA, mac, day)
  return writef(insq.fd, data) and ram and archived
end
-- A finished day goes back to text if something wrote to it after midnight (the history tick
-- closes yesterday's last minute after the Insights tick has started today).
function insx.refreeze(t)
  if sys.replay or not FROZEN then return end
  local today = sys.date("%Y-%m-%d", t)
  for k, d in pairs(INS.days) do
    if k < today and type(d) == "table" then
      if d.geo then d.geo.w = nil end
      FROZEN[k] = json.stringify(d); INS.days[k] = nil
    end
  end
end
function insx.save(t, live_, force)
  if ONESHOT then return end
  insx.refreeze(t)
  if Q.SYNC and t - (insq.cst or 0) >= 600 then insq.cst = t; pcall(insx.cloud, t) end
  local need_r = force or t - insq.saved_r >= (live_ and 60 or 600)
  local need_d = force or t - insq.saved_d >= store.every(1800)
  local data
  if need_r then
    if store.state.mode == "usb" then
      local today = sys.date("%Y-%m-%d", t)
      if insq.archived ~= today or insq.fallback ~= store.state.fallback then
        if require("lookout.ins_archive").roll(DATA, INS, t, store.insights_days(), FROZEN) then
          insq.archived, insq.fallback = today, store.state.fallback
        end
      end
    end
    data = insx.pieces()
    writef(insq.fr, data); insq.saved_r = t
  end
  if need_d then
    data = data or insx.pieces()
    writef(insq.fd, data); insq.saved_d = t
  end
end
function insx.tick(t, nd)
  -- the PPP interface disappears when the line drops (only trusted once it has been seen)
  if WAN and nd[WAN] then insq.wanseen = true elseif WAN and insq.wanseen and not INS.down then INS.down = { math.floor(t), "drop", "line" } end
  local d = insx.day(t); d.rx, d.tx = P.today.rx, P.today.tx
  if not ONESHOT and t - insq.hb >= 120 then writef(insq.hbf, tostring(sys.time())); insq.hb = t end
end
function insx.pingevery(live_) return (INS.down or insq.fails > 0) and 15 or live_ and 30 or 120 end

return insx
