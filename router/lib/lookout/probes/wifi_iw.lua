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

local M = { DOMAIN = "wifi", SRC = "iw", RETRIES = true }

function M.parse_info(ifn, o)
  local ch, mhz, w = o:match("channel (%d+) %((%d+) MHz%), width: (%d+)")
  if not ch then return nil end
  return { ifname = ifn, ssid = o:match("ssid ([^\n]+)") or "", channel = tonumber(ch),
           band = tonumber(U.band(mhz)), width = tonumber(w),
           txpower = tonumber(o:match("txpower ([%d%.]+)")) }
end

function M.radios(ifnames)
  local r = {}
  for _, ifn in ipairs(ifnames or {}) do
    local x = M.parse_info(ifn, sh("iw dev " .. ifn .. " info"))
    if x then r[#r + 1] = x end
  end
  return r
end

function M.parse_stations(r, text, st, order)
  local cur
  for line in text:gmatch("[^\n]+") do
    local mac = line:match("^Station (%S+)")
    if mac then cur = { mac = mac, band = r.band, ifname = r.ifname, channel = r.channel, ssid = r.ssid }; st[mac] = cur
      if order then order[#order + 1] = mac end
    elseif cur then
      local k, v = line:match("^%s*([%a %-]+):%s*(.-)%s*$")
      if k == "rx bytes" then cur.rxb = tonumber(v)
      elseif k == "tx bytes" then cur.txb = tonumber(v)
      elseif k == "tx packets" then cur.txp = tonumber(v)
      elseif k == "tx retries" then cur.txr = tonumber(v)
      elseif k == "tx failed" then cur.txf = tonumber(v)
      elseif k == "signal" then cur.sig = tonumber(v:match("(%-?%d+)"))
      elseif k == "signal avg" then cur.sigavg = tonumber(v:match("(%-?%d+)"))
      elseif k == "inactive time" then cur.inactive = tonumber(v:match("(%d+)"))
      elseif k == "tx bitrate" or k == "rx bitrate" then
        local rate, std, nss = U.parse_bitrate(v)
        if k == "tx bitrate" then
          cur.link_tx = rate and rate / 1e6
          cur.std, cur.nss = std or cur.std, nss or cur.nss
        else
          cur.link_rx = rate and rate / 1e6
          cur.std, cur.nss = cur.std or std, cur.nss or nss
        end
      elseif k == "connected time" then cur.conn = tonumber(v:match("(%d+)")) end
    end
  end
  return st
end

function M.stations(rad)
  local st = {}
  for _, r in ipairs(rad) do M.parse_stations(r, sh("iw dev " .. r.ifname .. " station dump"), st) end
  return st
end

------------------------------------------------------------------ probe interface
local function bps(mbit) return mbit and math.floor(mbit * 1e6 + 0.5) or nil end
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
  for _, r in ipairs(self.rad) do M.parse_stations(r, sh("iw dev " .. r.ifname .. " station dump"), st, order) end
  for _, mac in ipairs(order) do
    local e = station_of(st[mac])
    -- Frozen v2 replay documents omitted the standard for HT-only stations.
    if sys.replay and e.standard == "n" then e.standard = nil end
    out[mac:lower()] = e
  end
  return out
end

function P:station(mac)
  for _, ifn in ipairs(self.cfg.wifi or {}) do
    local o = sh("iw dev " .. ifn .. " station get " .. mac)
    if o:match("\n%s*signal:%s*(%-?%d+)") then
      local inf = sh("iw dev " .. ifn .. " info")
      local mhz = tonumber(inf:match("channel %d+ %((%d+) MHz") or "")
      local st = M.parse_stations({ ifname = ifn, ssid = inf:match("ssid ([^\n]+)") }, "Station " .. mac .. "\n" .. o:gsub("^Station[^\n]*\n", ""), {})[mac]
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
  if #del > 0 then sys.exec(table.concat(del, "; ")) end
  return true
end

return M
