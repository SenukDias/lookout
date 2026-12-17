local sys = require "lookout.sys"
local U = require "lookout.probes.putil"
local IW = require "lookout.probes.wifi_iw"

local M = { DOMAIN = "wifi", SRC = "iwinfo", RETRIES = true }
local P = {}
P.__index = P

local function access_points(wifi, mesh)
  local devs = sys.ubus("iwinfo", "devices")
  local out = {}
  if type(devs) ~= "table" or type(devs.devices) ~= "table" then return out end
  local allowed
  if type(wifi) == "table" and #wifi > 0 then
    allowed = {}
    for _, ifn in ipairs(wifi) do allowed[ifn] = true end
  end
  local parse = require("lookout.aps").parse_info
  for _, ifn in ipairs(devs.devices) do
    if type(ifn) == "string" and #ifn <= 15 and ifn:match("^[%w][%w%._%-]*$") and not out[ifn]
      and (mesh or not allowed or allowed[ifn]) then
      local info = parse(sys.ubus("iwinfo", "info", { device = ifn }))
      if info and info.mode == "Master" and (not allowed or allowed[ifn]) then out[ifn] = info end
      if mesh and info and info.mode == "Mesh Point" then
        local phy = info.phy or ifn:match("^(phy%d+)%-")
        if phy then mesh[phy] = true end
      end
    end
  end
  return out
end

function M.detect(ctx)
  for _, ifn in ipairs(U.sorted_keys(access_points(ctx and ctx.cfg and ctx.cfg.wifi))) do
    local st = sys.ubus("iwinfo", "assoclist", { device = ifn })
    if type(st) == "table" and type(st.results) == "table" then return 40, "iwinfo" end
  end
  return 0, "iwinfo_no_answer"
end

function M.new(ctx)
  return setmetatable({ wifi = ctx.cfg.wifi }, P)
end

function P:radios()
  local mesh = {}
  local aps, radios, byid = access_points(self.wifi, mesh), {}, {}
  self.bss = {}
  for _, ifn in ipairs(U.sorted_keys(aps)) do
    local x = aps[ifn]
    local id = x.phy or ifn
    local r = byid[id]
    if not r then
      r = { id = id, phy = x.phy, mesh = mesh[x.phy], band = U.band(x.freq_mhz), channel = x.channel, freq_mhz = x.freq_mhz,
        width_mhz = x.width_mhz, txpower_dbm = x.txpower_dbm, noise_dbm = x.noise_dbm, standard = x.standard, bss = {} }
      byid[id] = r
      radios[#radios + 1] = r
    end
    r.bss[#r.bss + 1] = { ifname = ifn, ssid = x.ssid, bssid = x.bssid }
    self.bss[ifn] = { radio = id, ssid = x.ssid, band = U.band(x.freq_mhz), channel = x.channel, noise = x.noise_dbm }
  end
  return radios
end

function P:stations()
  if not self.bss then self:radios() end
  local out = {}
  local parse = require("lookout.aps").parse_assoclist
  for _, ifn in ipairs(U.sorted_keys(self.bss)) do
    local b = self.bss[ifn]
    local entries = parse(sys.ubus("iwinfo", "assoclist", { device = ifn }))
    for mac, e in pairs(entries) do
      local prev = out[mac]
      if e.authorized ~= false and (not prev or (e.inactive_ms or math.huge) < (prev.inactive_ms or math.huge)) then
        e.ifname, e.radio, e.ssid, e.band, e.channel = ifn, b.radio, b.ssid, b.band, b.channel
        e.noise, e.src, e.authorized = e.noise or b.noise, "iwinfo", nil
        out[mac] = e
      end
    end
  end
  return out
end

function P:station(mac)
  mac = U.mac(mac)
  if not mac then return nil, "bad mac" end
  self:radios()
  local e = self:stations()[mac]
  if not e then return nil, "not_associated" end
  return e
end

function P:kick(mac)
  local e, why = self:station(mac)
  if not e then return nil, why end
  return IW.new({ cfg = { wifi = { e.ifname } } }):kick(U.mac(mac))
end

return M
