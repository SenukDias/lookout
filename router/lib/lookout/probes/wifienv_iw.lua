-- probes/wifienv_iw: the channel picture (lib/lookout/wifienv.lua) on stock OpenWrt, from iw's
-- caches and hostapd's log. `scan dump` and `survey dump` print what the driver already holds
-- from its last scan (hostapd scans when the radio starts); nothing here scans.
--   radios(ctx) -> { radio }   one per phy: the first AP interface of cfg.wifi on it names it
--   radar(ctx)  -> { radio_id = { events = { { at, ch } } } }   DFS-RADAR-DETECTED in the system log
--   apply(ctx, plan)           the Channels page's change: UCI wireless, then `wifi down/up <radio>`
-- Plain parsers (pinned by tests):
--   parse_info(text)   `iw dev <if> info`     -> { ssid, channel, freq, width, phy }
--   parse_scan(text)   `iw dev <if> scan dump` -> { { band, bssid, ssid, ch, width_mhz, below, signal_dbm, gen, seen_ms } }
--   parse_survey(text) `iw dev <if> survey dump` -> { [ch] = busy % }
--   parse_phy(text, band) `iw phy <phy> info`  -> { { ch, dfs } }   channels this router may use on that band
--   uci_radio(status, ifname) network.wireless status -> { channel_set, width_set_mhz }
--   uci_section(status, ifname) -> section, htmode;  change_cmd(section, htmode, plan) -> shell line
local sys = require "lookout.sys"
local W = require "lookout.wifienv"

local M = { SRC = "iw" }

function M.parse_info(t)
  t = t or ""
  local ch, f, w = t:match("channel (%d+) %((%d+) MHz%), width: (%d+)")
  if not ch then return nil end
  return { ssid = t:match("\n%s*ssid ([^\n]+)"), channel = tonumber(ch), freq = tonumber(f), width = tonumber(w),
           phy = t:match("wiphy (%d+)") and ("phy" .. t:match("wiphy (%d+)")) or nil }
end

local function width_of(b)
  local w = 20
  if b.ht_off == "above" or b.ht_off == "below" then
    if not b.ht_sta or b.ht_sta:find("any", 1, true) then w = 40 end
  end
  if b.vht_w == 1 then
    w = 80
    if b.seg2 and b.seg2 > 0 and b.seg1 then w = 160 end   -- 160 (|seg2 - seg1| = 8) or 80+80
  elseif b.vht_w == 2 or b.vht_w == 3 then
    w = 160
  end
  return w
end

function M.parse_scan(t)
  local out, b = {}, nil
  local function close()
    if not b or not b.freq then return end
    local ch, band = W.freq_ch(b.freq)
    if not ch then return end
    out[#out + 1] = { band = band, bssid = b.bssid, ssid = b.ssid ~= "" and b.ssid or nil, ch = ch, width_mhz = width_of(b),
                      below = b.ht_off == "below" or nil, signal_dbm = b.sig, gen = b.gen, seen_ms = b.seen }
  end
  for line in (t or ""):gmatch("[^\n]+") do
    local mac = line:match("^BSS (%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)")
    if mac then close(); b = { bssid = mac:lower(), ssid = "" }
    elseif b then
      local s = line:match("^%s*(.-)%s*$")
      local v
      v = s:match("^freq: (%d+)"); if v then b.freq = tonumber(v) end
      v = s:match("^signal: (%-?[%d%.]+) dBm"); if v then b.sig = math.floor(tonumber(v) + 0.5) end
      v = s:match("^last seen: (%d+) ms ago"); if v then b.seen = tonumber(v) end
      if s:match("^SSID:") then b.ssid = line:match("SSID: ?(.*)$") or "" end
      v = s:match("^%* secondary channel offset: (.+)$"); if v then b.ht_off = v end
      v = s:match("^%* STA channel width: (.+)$"); if v then b.ht_sta = v end
      v = s:match("^%* channel width: (%d+)"); if v then b.vht_w = tonumber(v) end
      v = s:match("^%* center freq segment 1: (%d+)"); if v then b.seg1 = tonumber(v) end
      v = s:match("^%* center freq segment 2: (%d+)"); if v then b.seg2 = tonumber(v) end
      local g = (s:match("^EHT capabilities") and 7) or (s:match("^HE capabilities") and 6)
             or (s:match("^VHT capabilities") and 5) or (s:match("^HT capabilities") and 4)
      if g and (b.gen or 0) < g then b.gen = g end
    end
  end
  close()
  return out
end

function M.parse_survey(t)
  local out, f, act = {}, nil, nil
  for line in (t or ""):gmatch("[^\n]+") do
    local v = line:match("frequency:%s*(%d+)")
    if v then f, act = tonumber(v), nil end
    v = line:match("channel active time:%s*(%d+)"); if v then act = tonumber(v) end
    v = line:match("channel busy time:%s*(%d+)")
    if v and f and act and act > 0 then
      local ch = W.freq_ch(f)
      if ch then out[ch] = math.min(100, math.floor(tonumber(v) * 100 / act + 0.5)) end
    end
  end
  return out
end

function M.parse_phy(t, band)
  local out = {}
  for line in (t or ""):gmatch("[^\n]+") do
    local f, ch, rest = line:match("%* (%d+)[%.%d]* MHz %[(%d+)%](.*)$")
    if f then
      local _, b = W.freq_ch(tonumber(f))
      if b == band and not rest:find("disabled", 1, true) then
        out[#out + 1] = { ch = tonumber(ch), dfs = rest:find("radar detection", 1, true) and true or nil }
      end
    end
  end
  return out
end

-- Supported channel widths (MHz) for `band` parsed from `iw phy <phy> info`.
-- Returns a sorted array (e.g. {20, 40, 80}) when hardware capability lines are present,
-- or nil when the output has no decoded capability section (so callers fall back to band defaults).
function M.parse_phy_widths(t, band)
  if type(t) ~= "string" or t == "" or not band then return nil end
  local blocks, cur = {}, nil
  for line in t:gmatch("[^\n]+") do
    if line:match("^%s*Band %d+:") then
      cur = { lines = {}, band = nil }
      blocks[#blocks + 1] = cur
    elseif cur then
      cur.lines[#cur.lines + 1] = line
      if not cur.band then
        local f = line:match("%* (%d+)[%.%d]* MHz %[%d+%]")
        if f then local _, b = W.freq_ch(tonumber(f)); cur.band = b end
      end
    end
  end
  local legal = band == "2.4" and { 20, 40 } or band == "6" and { 20, 40, 80, 160, 320 } or { 20, 40, 80, 160 }
  local w, decoded, he_seen, he_decoded = { [20] = true }, false, false, false
  for _, blk in ipairs(blocks) do
    if blk.band == band then
      for _, line in ipairs(blk.lines) do
        if line:find("HT20/HT40", 1, true) then decoded = true; w[40] = true
        elseif line:find("HT20", 1, true) then decoded = true end
        if line:find("VHT Capabilities", 1, true) then decoded = true; w[40], w[80] = true, true end
        if line:find("Supported Channel Width:", 1, true) then
          decoded = true
          if not line:find("neither 160", 1, true) and (line:find("160", 1, true) or line:find("80+80", 1, true)) then
            w[40], w[80], w[160] = true, true, true
          end
        end
        if line:find("HE PHY Capabilities", 1, true) then he_seen = true end
        if line:find("HE40/2.4GHz", 1, true) or line:find("40MHz/2%.4GHz") then
          decoded, he_decoded = true, true
          if band == "2.4" then w[40] = true end
        end
        if line:find("HE40/HE80/", 1, true) or line:find("40/80MHz", 1, true) then
          decoded, he_decoded = true, true
          if band ~= "2.4" then w[40], w[80] = true, true end
        end
        if line:find("HE160/", 1, true) or line:find("HE160/HE80+80/", 1, true)
           or line:find("160MHz/5GHz", 1, true) or line:find("160/80+80MHz/5GHz", 1, true) then
          decoded, he_decoded = true, true
          if band ~= "2.4" then w[40], w[80], w[160] = true, true, true end
        end
        if line:find("320MHz", 1, true) then
          decoded, he_decoded = true, true
          if band == "6" then w[40], w[80], w[160], w[320] = true, true, true, true end
        end
      end
    end
  end
  -- If an older `iw` prints HE PHY Capabilities only as raw hex without decoded width strings,
  -- don't cap a 5/6 GHz Wi-Fi 6/7 radio based on VHT alone.
  if he_seen and not he_decoded and band ~= "2.4" then return nil end
  if not decoded then return nil end
  local out = {}
  for _, mhz in ipairs(legal) do if w[mhz] then out[#out + 1] = mhz end end
  return #out > 0 and out or nil
end

function M.uci_radio(st, ifn)
  if type(st) ~= "table" then return {} end
  for _, r in pairs(st) do
    if type(r) == "table" and type(r.interfaces) == "table" then
      for _, i in ipairs(r.interfaces) do
        if type(i) == "table" and i.ifname == ifn then
          local c = type(r.config) == "table" and r.config or {}
          local ch = tonumber(c.channel)
          return { channel_set = ch or (c.channel == "auto" and "auto") or nil, width_set_mhz = W.htmode_width(c.htmode) }
        end
      end
    end
  end
  return {}
end

-- the UCI wifi-device section that holds an interface, and its htmode
function M.uci_section(st, ifn)
  if type(st) ~= "table" then return nil end
  for name, r in pairs(st) do
    if type(r) == "table" and type(r.interfaces) == "table" then
      for _, i in ipairs(r.interfaces) do
        if type(i) == "table" and i.ifname == ifn and tostring(name):match("^[%w_]+$") then
          return name, type(r.config) == "table" and r.config.htmode or nil
        end
      end
    end
  end
end

-- the shell line for a change (plan: wifienv.plan): set the channel and width in UCI, then take
-- only that radio down and up; a restore only takes it down and up. htmode keeps its family
-- (HT, VHT, HE, EHT) and changes the number.
function M.change_cmd(sec, htmode, p)
  if not sec or not tostring(sec):match("^[%w_]+$") then return nil end
  local t = {}
  if not p.restore then
    local ch = tonumber(p.ch)
    if not ch or ch ~= math.floor(ch) then return nil end
    t[#t + 1] = "uci set wireless." .. sec .. ".channel=" .. ch
    local w = tonumber(p.width)
    if w then
      local fam = (htmode or ""):match("^(%a+)%d") or (p.band == "2.4" and "HT" or "VHT")
      if not fam:match("^[A-Z]+$") then return nil end
      t[#t + 1] = "uci set wireless." .. sec .. ".htmode=" .. fam .. math.floor(w)
    end
    t[#t + 1] = "uci commit wireless"
  end
  t[#t + 1] = "wifi down " .. sec
  t[#t + 1] = "wifi up " .. sec
  return table.concat(t, "; ")
end

function M.apply(ctx, p)
  local sec, htmode = M.uci_section(sys.ubus("network.wireless", "status"), p.radio)
  local c = M.change_cmd(sec, htmode, p)
  if not c then return nil, "no_uci" end
  sys.exec("(sleep 2; " .. c .. ") </dev/null >/dev/null 2>&1 &")
  return true
end

-- the AP interfaces, one per phy
local function aps(ctx)
  local out, seen = {}, {}
  for _, ifn in ipairs(ctx.cfg.wifi or {}) do
    if type(ifn) == "string" and ifn:match("^[%w%.%-_]+$") then
      local i = M.parse_info(sys.sh("iw dev " .. ifn .. " info"))
      if i and not seen[i.phy or ifn] then seen[i.phy or ifn] = true; i.id = ifn; out[#out + 1] = i end
    end
  end
  return out
end

function M.radios(ctx)
  local out, wl = {}, sys.ubus("network.wireless", "status")
  for _, i in ipairs(aps(ctx)) do
    local ch, band = W.freq_ch(i.freq)
    local u = M.uci_radio(wl, i.id)
    local nets, newest = {}, nil
    for _, n in ipairs(M.parse_scan(sys.sh("iw dev " .. i.id .. " scan dump"))) do
      if n.band == band then
        if n.seen_ms and (not newest or n.seen_ms < newest) then newest = n.seen_ms end
        n.seen_ms, n.band = nil, nil; nets[#nets + 1] = n
      end
    end
    local busy = M.parse_survey(sys.sh("iw dev " .. i.id .. " survey dump"))
    local phy_txt = i.phy and sys.sh("iw phy " .. i.phy .. " info") or nil
    out[#out + 1] = { id = i.id, band = band, ssid = i.ssid, channel = ch or i.channel, width_mhz = i.width,
                      width_set_mhz = u.width_set_mhz, channel_set = u.channel_set,
                      widths_mhz = phy_txt and M.parse_phy_widths(phy_txt, band) or nil,
                      allowed = phy_txt and M.parse_phy(phy_txt, band) or {},
                      busy = busy, busy_src = next(busy) and "survey" or nil, nets = nets,
                      scanned_at = newest and math.floor(ctx.now - newest / 1000) or nil }
  end
  return out
end

function M.radar(ctx)
  local a = aps(ctx)
  local by, out = {}, {}
  for _, i in ipairs(a) do by[i.id] = i.id; if i.phy then by[i.phy] = i.id end end
  for _, e in ipairs(W.log_events(sys.sh("logread -e DFS-RADAR-DETECTED 2>/dev/null | tail -n 50"))) do
    local id = e.ifname and (by[e.ifname] or by[e.ifname:match("^(phy%d+)") or ""])
    if not id then for _, i in ipairs(a) do local _, b = W.freq_ch(i.freq); if b == "5" then id = i.id end end end
    if id then
      out[id] = out[id] or { events = {} }
      table.insert(out[id].events, { at = e.at, ch = e.ch })
    end
  end
  return out
end

return M
