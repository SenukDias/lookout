-- wifienv: the Wi-Fi channel picture behind the dashboard's Channels page (<run>/channels.json,
-- api op=channels): per radio the channel and width in use against the ones set, the channels
-- this router may use, how busy each one is, the neighbour networks its last scan heard, and the
-- radar it heard. Radar events are also kept in <data>/radar.json, so the page can say how often
-- radar comes back.
--
-- Sources: a profile names its own module (profile field wifi_env, e.g. vendor/airtel/wifienv for
-- the Realtek proc files); otherwise probes/wifienv_iw (iw scan dump / survey dump / phy info,
-- hostapd's log). A profile with quirks.wifi_survey = false and no module of its own gets no
-- channel picture: its driver must not be asked.
--
-- A source module S:
--   S.radios(ctx) -> { radio }        everything below, fresh (a few proc reads or iw calls)
--   S.radar(ctx)  -> { radio_id = { count?, events = { { at, ch? } } } }   cheap; called every minute
--   radio = { id, band ("2.4"|"5"|"6"), ssid, channel, width_mhz, width_set_mhz, channel_set (number
--             or "auto"), allowed = { { ch, dfs, barred } }, busy = { [ch] = pct } (keys become strings in the JSON), busy_src,
--             nets = { { bssid, ssid, ch, width_mhz, below, signal_dbm, gen } }, scanned_at }
--   ctx = { cfg, now }
--   S.apply(ctx, plan) -> true | nil, why   optional: changes one radio's channel and width, or
--             restarts it (plan.restore) so it takes its set width back; returns at once and does
--             the work a moment later in the background, so the API can answer first. A profile
--             can keep the buttons off with wifi_change = false (can_change below)
-- Building the document starts no scan and changes nothing. Changes go through the one action
-- below (chan_set, commands.lua), from the Channels page's buttons.
--
-- Plain helpers (pinned by tests): freq_ch(mhz) -> ch, band;  gen(text) -> 4|5|6|7|nil;
--   conf_width(hostapd_conf_text) -> MHz | nil;  htmode_width(uci_htmode) -> MHz | nil;
--   log_events(logread_text) -> { { at, freq, ch } };  merge_radar(log, now, found) -> log, added
--   block(band, ch, width) -> { 20 MHz channels };  plan(doc, args, now, last) -> plan | nil, why
local sys = require "lookout.sys"
local M = {}

local WEEK = 7 * 86400
M.KEEP_S = 30 * 86400   -- radar.json keeps a month
M.KEEP_N = 100

------------------------------------------------------------------ helpers
function M.freq_ch(f)
  f = tonumber(f)
  if not f then return nil end
  if f == 2484 then return 14, "2.4" end
  if f >= 2412 and f <= 2472 then return math.floor((f - 2407) / 5 + 0.5), "2.4" end
  if f >= 5150 and f < 5925 then return math.floor((f - 5000) / 5 + 0.5), "5" end
  if f == 5935 then return 2, "6" end
  if f >= 5950 and f <= 7125 then return math.floor((f - 5950) / 5 + 0.5), "6" end
  return nil
end

-- Wi-Fi generation from a mode or capability string: "A/N/AC/AX" -> 6, "B/G/N" -> 4
function M.gen(s)
  s = (s or ""):upper()
  if s:find("BE") or s:find("EHT") then return 7 end
  if s:find("AX") or s:find("HE") then return 6 end
  if s:find("AC") or s:find("VHT") then return 5 end
  if s:find("N") or s:find("HT") then return 4 end
  return nil
end

-- hostapd [vht|he]_oper_chwidth: 0 = 20/40 (ht_capab decides), 1 = 80, 2 = 160, 3 = 80+80; eht 9 = 320
local CW = { ["0"] = false, ["1"] = 80, ["2"] = 160, ["3"] = 160, ["9"] = 320 }
local function kv(t, k) return t:match("\n" .. k .. "=([^\n]*)") or t:match("^" .. k .. "=([^\n]*)") end
function M.conf_width(t)
  if type(t) ~= "string" or t == "" then return nil end
  local on = function(k) return kv(t, k) == "1" end
  local hw = kv(t, "hw_mode")
  if hw == "a" then
    local function cw(k) local v = kv(t, k); return v and CW[v] end
    local w = (on("ieee80211be") and cw("eht_oper_chwidth")) or (on("ieee80211ax") and cw("he_oper_chwidth"))
           or (on("ieee80211ac") and cw("vht_oper_chwidth"))
    if w then return w end
  elseif hw ~= "g" and hw ~= "b" then
    return nil
  end
  if not on("ieee80211n") then return 20 end
  return (kv(t, "ht_capab") or ""):find("%[HT40[%+%-]%]") and 40 or 20
end

-- UCI wireless htmode: HT20 HT40 VHT80 HE160 EHT320 ...
function M.htmode_width(h)
  local n = tonumber((h or ""):match("^%a+(%d+)"))
  return n
end

local MON = { Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6, Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12 }
-- OpenWrt logread: "Mon Dec  7 20:46:31 2026 daemon.notice hostapd: phy1-ap0: DFS-RADAR-DETECTED freq=5260 ..."
function M.log_events(t)
  local out = {}
  for line in (t or ""):gmatch("[^\n]+") do
    if line:find("DFS-RADAR-DETECTED", 1, true) then
      local mo, d, H, Mi, S, Y = line:match("^%a+ (%a+)%s+(%d+) (%d+):(%d+):(%d+) (%d+)")
      local at = mo and MON[mo] and sys.mktime({ year = tonumber(Y), month = MON[mo], day = tonumber(d),
                                                  hour = tonumber(H), min = tonumber(Mi), sec = tonumber(S) }) or nil
      local f = tonumber(line:match("freq=(%d+)") or "")
      if at then out[#out + 1] = { at = at, freq = f, ch = f and M.freq_ch(f) or nil, ifname = line:match("hostapd: ([%w%.%-_]+): DFS") } end
    end
  end
  return out
end

-- adds the events of `found` ({ radio = { events, count?, boot? } }) that are newer than the last
-- one logged for that radio; returns the log and how many changes it took (write when > 0). Old
-- events fall off. A source that only knows a counter and the time of the last channel change
-- (count, boot: the boot time) gets an event only when the counter went up since this boot's last
-- look, so a channel change that was not radar is never logged as radar.
function M.merge_radar(log, now, found)
  log = type(log) == "table" and log or {}
  log.events = type(log.events) == "table" and log.events or {}
  log.seen = type(log.seen) == "table" and log.seen or {}
  local last, added = {}, 0
  for _, e in ipairs(log.events) do if (last[e.radio] or 0) < (e.at or 0) then last[e.radio] = e.at end end
  for radio, r in pairs(found or {}) do
    local evs = {}
    for _, e in ipairs(r.events or {}) do evs[#evs + 1] = e end
    table.sort(evs, function(a, b) return (a.at or 0) < (b.at or 0) end)
    if r.count then
      local s = log.seen[radio]
      local same = s and s.boot and r.boot and math.abs(s.boot - r.boot) < 120
      if same and r.count <= (s.count or 0) then evs = {} end
      if not same or r.count ~= s.count then log.seen[radio] = { count = r.count, boot = r.boot }; added = added + 1 end
    end
    for _, e in ipairs(evs) do
      if e.at and e.at > (last[radio] or 0) and e.at <= now + 60 then
        log.events[#log.events + 1] = { at = e.at, radio = radio, ch = e.ch }
        last[radio] = e.at; added = added + 1
      end
    end
  end
  table.sort(log.events, function(a, b) return a.at < b.at end)
  local keep = {}
  for _, e in ipairs(log.events) do if now - e.at <= M.KEEP_S then keep[#keep + 1] = e end end
  while #keep > M.KEEP_N do table.remove(keep, 1) end
  log.events = keep
  return log, added
end

------------------------------------------------------------------ source
-- the module for this install, or nil (no channel picture)
-- the API's quick config has the profile's id but not the profile itself (runtime.lua does the same)
local function profile(cfg)
  return type(cfg.P) == "table" and cfg.P or (cfg.profile and require("lookout.config").profile(cfg.profile)) or {}
end
function M.source(cfg)
  cfg = type(cfg) == "table" and cfg or {}
  local P = profile(cfg)
  local name = P.wifi_env
  if name == false or name == "none" then return nil end
  if not name then
    local q = cfg.quirks or P.quirks or {}
    if q.wifi_survey == false then return nil end
    name = "lookout.probes.wifienv_iw"
  end
  local ok, mod = pcall(require, name)
  if ok and type(mod) == "table" and type(mod.radios) == "function" then return mod end
  return nil
end
-- whether the dashboard may change channels here: the source can, and the profile has not turned
-- it off (wifi_change = false)
function M.can_change(cfg, S)
  cfg = type(cfg) == "table" and cfg or {}
  return S ~= nil and S.apply ~= nil and profile(cfg).wifi_change ~= false
end

------------------------------------------------------------------ the collector's side
-- radar: every minute or so, whatever the dashboard is doing. Writes <data>/radar.json only when
-- something new was heard. Returns the log.
function M.radar_tick(ctx, data_dir, S)
  S = S or M.source(ctx.cfg)
  local path = data_dir .. "/radar.json"
  if not S or not S.radar then return nil end
  local ok, found = pcall(S.radar, ctx)
  local log = sys.loadjson(path, {})
  if not ok or type(found) ~= "table" then return log end
  local added
  log, added = M.merge_radar(log, ctx.now, found)
  if added > 0 then sys.writef(path, sys.json.stringify(log)) end
  return log
end

------------------------------------------------------------------ changes
M.RADAR_WAIT_S = 1800   -- channels that heard radar may not be used for 30 min (non-occupancy period)
M.SETTLE_S = 90         -- one change at a time: the radio needs this long to come back
M.CHANGE_S = 300        -- how long the document reports the last change
M.STALE_S = 600         -- a change is checked against a document no older than this
local G5 = { { 36, 40, 44, 48, 52, 56, 60, 64 }, { 100, 104, 108, 112, 116, 120, 124, 128 },
             { 132, 136, 140, 144 }, { 149, 153, 157, 161, 165, 169, 173, 177 } }
local WIDTHS = { ["5"] = { [20] = true, [40] = true, [80] = true, [160] = true }, ["2.4"] = { [20] = true, [40] = true } }

-- the 20 MHz channels a 5 GHz channel at a width covers (www/channels.js chans() is the same);
-- 2.4 GHz: the channel itself (the driver picks the side of a 40 MHz pair)
function M.block(band, ch, w)
  if band ~= "5" or not w or w <= 20 then return { ch } end
  for _, g in ipairs(G5) do
    for i, c in ipairs(g) do
      if c == ch then
        local n = math.floor(w / 20)
        if n > #g then return nil end
        local s = math.floor((i - 1) / n) * n + 1
        if s + n - 1 > #g then return nil end
        local out = {}
        for k = s, s + n - 1 do out[#out + 1] = g[k] end
        return out
      end
    end
  end
  return nil
end

-- what a chan_set request does, checked against the last document the page saw:
--   args = { band, ch?, width?, restore? }   restore: back to the channel and width set (a restart)
--   last = <run>/chan.last (the change before) or nil
-- -> { radio, band, ch, width, restore, dfs, eta_s } | nil, why ("busy", "band", "channel",
--    "width", "radar": a radar channel within its 30 min ban)
function M.plan(doc, a, now, last)
  if type(last) == "table" and now - (tonumber(last.at) or 0) < M.SETTLE_S then return nil, "busy" end
  local R
  for _, r in ipairs(type(doc) == "table" and doc.radios or {}) do if r.band == a.band then R = r end end
  if not R then return nil, "band" end
  local ch, w
  if a.restore then
    ch = tonumber(R.channel_set) or tonumber(R.channel)
    w = tonumber(R.width_set_mhz) or tonumber(R.width_mhz)
  else
    ch = a.ch and math.floor(a.ch) or nil
    w = a.width and math.floor(a.width) or nil
    if R.band == "5" and not w then w = tonumber(R.width_set_mhz) end
  end
  if not ch then return nil, "channel" end
  if w then
    local okw = (WIDTHS[R.band] or {})[w]
    if okw and type(R.widths_mhz) == "table" and #R.widths_mhz > 0 then
      okw = false
      for _, sw in ipairs(R.widths_mhz) do if tonumber(sw) == w then okw = true; break end end
    end
    if not okw then return nil, "width" end
  end
  local cs = M.block(R.band, ch, w)
  if not cs then return nil, "width" end
  local al = {}
  for _, x in ipairs(R.allowed or {}) do al[tonumber(x.ch) or -1] = x end
  local dfs = false
  for _, c in ipairs(cs) do
    local x = al[c]
    if not x or x.barred then return nil, x and "radar" or "channel" end
    if x.dfs then dfs = true end
  end
  if dfs then
    for _, e in ipairs(doc.radar_week or {}) do
      if e.radio == R.id and now - (tonumber(e.at) or 0) < M.RADAR_WAIT_S then return nil, "radar" end
    end
  end
  -- a radar channel is listened to for a minute (CAC) before the radio may send on it
  -- cs: the block's 20 MHz channels that may carry its primary (not radar), for a source that has
  -- to move the primary inside the block to make its radio restart (vendor/airtel/wifienv.lua)
  local quiet = {}
  for _, c in ipairs(cs) do if not al[c].dfs then quiet[#quiet + 1] = c end end
  return { radio = R.id, band = R.band, ch = ch, width = w, restore = a.restore and true or nil, dfs = dfs or nil,
           eta_s = dfs and 90 or 30, cs = quiet }
end

local function run_dir(ctx) return ctx.run or (ctx.cfg or {}).run_dir or "/tmp/lookout" end

-- commands.lua: the Channels page's one action
M.KINDS = {}
function M.KINDS.band(v)
  v = tostring(v or "")
  if v == "2.4" or v == "5" or v == "6" then return v end
  return nil, "band"
end
M.COMMANDS = {
  chan_set = { args = { band = "band", ch = "num?", width = "num?", restore = "bool?" } },
}
function M.handlers(ctx)
  local H = {}
  function H.chan_set(a)
    local now = sys.time()
    local S = M.source(ctx.cfg)
    if not M.can_change(ctx.cfg, S) then return nil, "unsupported" end
    local RUN = run_dir(ctx)
    local doc = sys.loadjson(RUN .. "/channels.json", nil)
    if type(doc) ~= "table" or not doc.t or now - doc.t > M.STALE_S then return nil, "stale" end
    local p, why = M.plan(doc, a, now, sys.loadjson(RUN .. "/chan.last", nil))
    if not p then return nil, why end
    local ok, err = S.apply({ cfg = ctx.cfg, run = RUN, now = now }, p)
    if not ok then return nil, err or "failed" end
    p.at, p.cs = now, nil
    sys.writef(RUN .. "/chan.last", sys.json.stringify(p))
    return { ok = true, ch = p.ch, width = p.width, restore = p.restore, eta_s = p.eta_s }
  end
  return H
end

-- the document the Channels page reads
function M.build(ctx, data_dir, S)
  S = S or M.source(ctx.cfg)
  local doc = { v = 1, t = ctx.now, radios = {} }
  if not S then doc.unsupported = true; return doc end
  doc.can_change = M.can_change(ctx.cfg, S) or nil
  local last = sys.loadjson(run_dir(ctx) .. "/chan.last", nil)
  if type(last) == "table" and tonumber(last.at) and ctx.now - last.at < M.CHANGE_S then
    doc.change = { at = last.at, radio = last.radio, band = last.band, ch = last.ch, width = last.width,
                   restore = last.restore, eta_s = last.eta_s }
  end
  local ok, rad = pcall(S.radios, ctx)
  if ok and type(rad) == "table" then doc.radios = rad else doc.error = tostring(rad) end
  -- busy by channel as an object with string keys (a sparse Lua array would become a JSON array)
  for _, r in ipairs(doc.radios) do
    if type(r.busy) == "table" then local b = {}; for ch, v in pairs(r.busy) do b[tostring(ch)] = v end; r.busy = b end
  end
  local log = M.radar_tick(ctx, data_dir, S) or {}
  local week = {}
  for _, e in ipairs(log.events or {}) do if ctx.now - e.at <= WEEK then week[#week + 1] = e end end
  doc.radar_week = week
  return doc
end

return M
