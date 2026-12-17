-- Device fields shared by background accounting and the live state builder.
local sys = require "lookout.sys"
local clean_name = require("lookout.util").clean_name
local smatch, loaded = string.match, package.loaded
local M = {}

-- names a device sends that are not names: its own Wi-Fi or wired interface name (many smart
-- plugs and cameras send that) or localhost. Hidden on every router, so the device shows as its type;
-- a profile adds its firmware's own (quirks.hostname_ignore).
local DEFAULT_JUNK_NAMES = { "^wlan%d+$", "^eth%d+$", "^br%-lan$", "^localhost$", "^localhost%.localdomain$" }
M.JUNK_NAMES = DEFAULT_JUNK_NAMES
local junk_base, junk_base_n = {}, 0
local junk_ext, junk_ext_n, junk_ext_ref, junk_ext_len = {}, 0, nil, 0

function M.junk_name(hn, extra)
  if type(hn) ~= "string" then return true end
  local jn = M.JUNK_NAMES
  local elen = extra and #extra or 0
  if jn == DEFAULT_JUNK_NAMES and #jn == 5 then
    if elen == 0 then
      local c = junk_base[hn]
      if c ~= nil then return c end
      local res = not clean_name(hn)
      local cap = sys.low_mem == true and 128 or 256
      if junk_base_n >= cap then junk_base, junk_base_n = {}, 0 end
      junk_base[hn] = res; junk_base_n = junk_base_n + 1
      return res
    end
    if extra == junk_ext_ref and elen == junk_ext_len then
      local c = junk_ext[hn]
      if c ~= nil then return c end
    else
      junk_ext, junk_ext_n, junk_ext_ref, junk_ext_len = {}, 0, extra, elen
    end
    local res = false
    if not clean_name(hn) then
      res = true
    else
      for i = 1, elen do
        if smatch(hn, extra[i]) then res = true; break end
      end
    end
    local cap = sys.low_mem == true and 128 or 256
    if junk_ext_n >= cap then junk_ext, junk_ext_n = {}, 0 end
    junk_ext[hn] = res; junk_ext_n = junk_ext_n + 1
    return res
  end
  if not clean_name(hn) then return true end
  for i = 1, #jn do if smatch(hn, jn[i]) then return true end end
  if elen > 0 then
    for i = 1, elen do if smatch(hn, extra[i]) then return true end end
  end
  return false
end

-- the bridge port a MAC sits behind, when it is a wired port (hosts_fdb); nil otherwise
local function wired_port(L, x, mac, fdb)
  local port = x.ports and x.ports[mac]
  if not port then return nil end
  local meta = x.portmeta
  if meta and meta.wifi and meta.wifi[port] then return nil end
  local cwifi = L.cfg.wifi
  if cwifi then for i = 1, #cwifi do if cwifi[i] == port then return nil end end end
  local rad = L.rad
  if rad then
    for i = 1, #rad do
      local bss = rad[i].bss
      if bss then for j = 1, #bss do if bss[j].ifname == port then return nil end end end
    end
  end
  if (fdb or loaded["lookout.probes.hosts_fdb"] or require("lookout.probes.hosts_fdb")).is_wifi(port) then return nil end
  return port
end
M.wired_port = wired_port

local function truthy(v) return v == true or v == "1" or v == 1 or v == "true" or v == "yes" or v == "on" end
M.truthy = truthy

return M
