-- probes/wifi_iw: radios and associated stations from `iw dev <if> info` / `station dump`.
-- The AP interfaces come from cfg.wifi (profile or auto-detected); one radio per interface.
-- Probe interface (plan section 4):
--   wifi_p:radios()      -> { { id, phy, band, channel, freq_mhz, width_mhz, txpower_dbm, noise_dbm, standard,
--                               bss = { { ifname, ssid, bssid, segment, hidden } } } }
--   wifi_p:stations()    -> { [mac] = { ifname, radio, ssid, band, channel, signal, signal_avg, noise, rx_bytes,
--                                       tx_bytes, tx_packets, tx_retries, tx_failed, rx_rate, tx_rate,
--                                       inactive_ms, connected_s, standard, nss } }      rates in bits/s
--                           (for the radios found by the last radios() call)
--   wifi_p:station(mac)  -> one entry, fresh, or nil
--   wifi_p:kick(mac)     -> true
-- Bands are the strings "2.4", "5", "6". Rates are whole bits/s (iw prints Mbit/s with one
-- decimal, so rate / 1e6 gives back exactly what iw printed).
-- Plain functions (parsers, pinned by tests):
--   radios(ifnames)  -> { { ifname, ssid, channel, band (number), width, txpower } }  (only interfaces that answer)
--   stations(radios) -> { [mac] = { mac, band, ifname, channel, ssid, rxb, txb, txp, txr, sig,
--                                    inactive (ms), link_tx, link_rx (Mbit/s), conn (s) } }
--   parse_info(ifname, text) / parse_stations(radio, text, out[, order])   the parsers alone (tests)
local sys = require "lookout.sys"
local U = require "lookout.probes.putil"
local sh = sys.sh
local parse_bitrate = U.parse_bitrate
local sfind, smatch, ssub, sbyte, sgsub, slower = string.find, string.match, string.sub, string.byte, string.gsub, string.lower
local floor = math.floor
local tconcat = table.concat
local tonumber, tostring, ipairs, setmetatable = tonumber, tostring, ipairs, setmetatable

local M = { DOMAIN = "wifi", SRC = "iw", RETRIES = true }

function M.parse_info(ifn, o)
  local ch, mhz, w = smatch(o, "channel (%d+) %((%d+) MHz%), width: (%d+)")
  if not ch then return nil end
  return { ifname = ifn, ssid = smatch(o, "ssid ([^\n]+)") or "", channel = tonumber(ch),
           band = tonumber(U.band(mhz)), width = tonumber(w),
           txpower = tonumber(smatch(o, "txpower ([%d%.]+)")) }
end

function M.radios(ifnames)
  local r = {}
  for _, ifn in ipairs(ifnames or {}) do
    local x = M.parse_info(ifn, sh("iw dev " .. ifn .. " info"))
    if x then r[#r + 1] = x end
  end
  return r
end

local function skip_ws(s, p, lend)
  while p <= lend do
    local c = sbyte(s, p)
    if c ~= 32 and c ~= 9 then break end
    p = p + 1
  end
  return p
end

local function parse_uint_exact(s, p, lend)
  return tonumber(ssub(s, p, lend))
end

local function parse_signed_first(s, p, lend)
  local n = smatch(s, "^[ \t]*(%-?%d+)", p)
  if n then return tonumber(n) end
  return tonumber(smatch(ssub(s, p, lend), "(%-?%d+)"))
end

local function parse_uint_first(s, p, lend)
  local n = smatch(s, "^[ \t]*(%d+)", p)
  if n then return tonumber(n) end
  return tonumber(smatch(ssub(s, p, lend), "(%d+)"))
end

function M.parse_stations(r, text, st, order)
  if not text or text == "" then return st end
  local cur
  local len, pos = #text, 1
  while pos <= len do
    local nl = sfind(text, "\n", pos, true)
    local lend = nl and (nl - 1) or len
    local b0 = sbyte(text, pos)
    if b0 == 83 and lend >= pos + 8 and ssub(text, pos, pos + 7) == "Station " then
      local mac = smatch(text, "^(%S+)", pos + 8)
      if mac then
        cur = { mac = mac, band = r.band, ifname = r.ifname, channel = r.channel, ssid = r.ssid }
        st[mac] = cur
        if order then order[#order + 1] = mac end
      end
    elseif cur then
      local col = sfind(text, ":", pos, true)
      if col and col <= lend then
        local a = pos
        while a < col do
          local c = sbyte(text, a)
          if c ~= 32 and c ~= 9 then break end
          a = a + 1
        end
        local klen = col - a
        if klen >= 6 and klen <= 14 then
          local k0 = sbyte(text, a)
          if k0 == 114 then
            if klen == 8 and ssub(text, a, col - 1) == "rx bytes" then
              cur.rxb = parse_uint_exact(text, col + 1, lend)
            elseif klen == 10 and sbyte(text, a + 3) == 98 and ssub(text, a, col - 1) == "rx bitrate" then
              local rate, std, nss = parse_bitrate(ssub(text, skip_ws(text, col + 1, lend), lend))
              cur.link_rx = rate and rate / 1e6
              cur.std, cur.nss = cur.std or std, cur.nss or nss
            end
          elseif k0 == 116 then
            if klen == 8 and ssub(text, a, col - 1) == "tx bytes" then
              cur.txb = parse_uint_exact(text, col + 1, lend)
            elseif klen == 10 then
              local k3 = sbyte(text, a + 3)
              if k3 == 112 and ssub(text, a, col - 1) == "tx packets" then
                cur.txp = parse_uint_exact(text, col + 1, lend)
              elseif k3 == 114 and ssub(text, a, col - 1) == "tx retries" then
                cur.txr = parse_uint_exact(text, col + 1, lend)
              elseif k3 == 98 and ssub(text, a, col - 1) == "tx bitrate" then
                local rate, std, nss = parse_bitrate(ssub(text, skip_ws(text, col + 1, lend), lend))
                cur.link_tx = rate and rate / 1e6
                cur.std, cur.nss = std or cur.std, nss or cur.nss
              end
            elseif klen == 9 and ssub(text, a, col - 1) == "tx failed" then
              cur.txf = parse_uint_exact(text, col + 1, lend)
            end
          elseif k0 == 115 then
            if klen == 6 and ssub(text, a, col - 1) == "signal" then
              cur.sig = parse_signed_first(text, col + 1, lend)
            elseif klen == 10 and ssub(text, a, col - 1) == "signal avg" then
              cur.sigavg = parse_signed_first(text, col + 1, lend)
            end
          elseif k0 == 105 then
            if klen == 13 and ssub(text, a, col - 1) == "inactive time" then
              cur.inactive = parse_uint_first(text, col + 1, lend)
            end
          elseif k0 == 99 then
            if klen == 14 and ssub(text, a, col - 1) == "connected time" then
              cur.conn = parse_uint_first(text, col + 1, lend)
            end
          end
        end
      end
    end
    if not nl then break end
    pos = nl + 1
  end
  return st
end

function M.stations(rad)
  local st = {}
  for _, r in ipairs(rad) do M.parse_stations(r, sh("iw dev " .. r.ifname .. " station dump"), st) end
  return st
end

------------------------------------------------------------------ probe interface
local function bps(mbit) return mbit and floor(mbit * 1e6 + 0.5) or nil end
local function bandstr(b) return b == 5 and "5" or b == 2.4 and "2.4" or b and tostring(b) or nil end
M.bps, M.bandstr = bps, bandstr

local P = {}
P.__index = P

-- usable when at least one configured interface answers `iw dev <if> info` as an AP
function M.detect(ctx)
  local ifs = ctx.cfg.wifi or {}
  if #ifs == 0 then return 0, "no_wifi_ifaces" end
  for _, ifn in ipairs(ifs) do
    if M.parse_info(ifn, sh("iw dev " .. ifn .. " info")) then return 10, "iw" end
  end
  return 0, "iw_no_answer"
end

function M.new(ctx) return setmetatable({ cfg = ctx.cfg, rad = {} }, P) end

-- the plain radio list of the last radios() call (what stations() walks)
function P:raw() return self.rad end

function P:radios()
  local rad, out = {}, {}
  for _, ifn in ipairs(self.cfg.wifi or {}) do
    local o = sh("iw dev " .. ifn .. " info")
    local r = M.parse_info(ifn, o)
    if r then
      rad[#rad + 1] = r
      local phy = o:match("wiphy (%d+)")
      local widths
      if phy and not sys.replay then
        self.phy_txt = self.phy_txt or {}
        local p = "phy" .. phy
        if self.phy_txt[p] == nil then self.phy_txt[p] = sh("iw phy " .. p .. " info") or "" end
        widths = require("lookout.probes.wifienv_iw").parse_phy_widths(self.phy_txt[p], bandstr(r.band))
      end
      out[#out + 1] = { id = r.ifname, band = bandstr(r.band), channel = r.channel,
                        freq_mhz = tonumber(o:match("channel %d+ %((%d+) MHz")), width_mhz = r.width, widths_mhz = widths, txpower_dbm = r.txpower,
                        bss = { { ifname = r.ifname, ssid = r.ssid ~= "" and r.ssid or nil,
                                  bssid = o:match("addr (%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)"), segment = "lan" } } }
    end
  end
  self.rad = rad
  return out
end

local function station_of(s)
  return { ifname = s.ifname, radio = s.ifname, ssid = s.ssid, band = bandstr(s.band), channel = s.channel,
           signal = s.sig, signal_avg = s.sigavg, rx_bytes = s.rxb, tx_bytes = s.txb, tx_packets = s.txp,
           tx_retries = s.txr, tx_failed = s.txf, rx_rate = bps(s.link_rx), tx_rate = bps(s.link_tx),
           inactive_ms = s.inactive, connected_s = s.conn, standard = s.std, nss = s.nss }
end

-- keyed in the order iw lists the stations (the table's layout, and so the order of devices
-- in the state document, follows it)
function P:stations()
  local st, order, out = {}, {}, {}
  local parse_st = M.parse_stations
  for _, r in ipairs(self.rad) do parse_st(r, sh("iw dev " .. r.ifname .. " station dump"), st, order) end
  local replay = sys.replay
  for i = 1, #order do
    local mac = order[i]
    local e = station_of(st[mac])
    -- Frozen v2 replay documents omitted the standard for HT-only stations.
    if replay and e.standard == "n" then e.standard = nil end
    out[slower(mac)] = e
  end
  return out
end

function P:station(mac)
  for _, ifn in ipairs(self.cfg.wifi or {}) do
    local o = sh("iw dev " .. ifn .. " station get " .. mac)
    if smatch(o, "\n%s*signal:%s*(%-?%d+)") then
      local inf = sh("iw dev " .. ifn .. " info")
      local mhz = tonumber(smatch(inf, "channel %d+ %((%d+) MHz") or "")
      local st = M.parse_stations({ ifname = ifn, ssid = smatch(inf, "ssid ([^\n]+)") }, "Station " .. mac .. "\n" .. sgsub(o, "^Station[^\n]*\n", ""), {})[mac]
      local e = station_of(st)
      e.band = U.band(mhz) or (self.cfg.wifi_band and self.cfg.wifi_band[ifn]) or nil
      e.ssid = st.ssid
      return e
    end
  end
  return nil, "not_associated"
end

function P:kick(mac)
  local del = {}
  for _, ifn in ipairs(self.cfg.wifi or {}) do del[#del + 1] = "iw dev " .. ifn .. " station del " .. mac .. " 2>/dev/null" end
  if #del > 0 then sys.exec(tconcat(del, "; ")) end
  return true
end

return M
