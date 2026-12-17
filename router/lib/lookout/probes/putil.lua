-- probes/putil: small pure helpers shared by the phase 5 probes (no I/O here).
--   uci(text) -> sections            `uci -q show <config>` output
--   find(secs, type, name) -> section or nil;  all(secs, type) -> list
--   list(v) -> table                 a UCI option that may be a string or a list
--   mac(s) -> lower-case MAC or nil  ("02-00-5E-..." and "0200.5e.." are not accepted)
--   cidr4(ip, mask) -> "192.0.2.0/24"
--   band(x) -> "2.4" | "5" | "6" | "60" | nil   from a frequency in MHz or a UCI band ("2g", "5g", "6g", "60g")
--   htwidth(htmode) -> MHz;  htstandard(htmode) -> "n" | "ac" | "ax" | "be" | nil
--   parse_bitrate(v) -> bits/s, standard, spatial streams
--   num(v) -> number or nil;  copy(t) -> shallow copy;  sorted_keys(t) -> list
local M = {}

M.uci = require("lookout.uci").parse_uci_show

function M.find(secs, typ, name)
  for _, s in ipairs(secs or {}) do
    if (not typ or s.type == typ) and (not name or s.name == name) then return s end
  end
  return nil
end
function M.all(secs, typ)
  local o = {}
  for _, s in ipairs(secs or {}) do if s.type == typ then o[#o + 1] = s end end
  return o
end
function M.list(v)
  if v == nil then return {} end
  if type(v) == "table" then return v end
  local o = {}
  for w in tostring(v):gmatch("%S+") do o[#o + 1] = w end
  return o
end

function M.mac(s)
  if type(s) ~= "string" then return nil end
  s = s:lower()
  if s:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") then return s end
  return nil
end

function M.num(v) return tonumber(v) end

function M.cidr4(ip, mask)
  local o = {}
  for n in (ip or ""):gmatch("%d+") do o[#o + 1] = tonumber(n) end
  mask = tonumber(mask)
  if #o ~= 4 or not mask then return nil end
  local v = ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4]
  local size = 2 ^ (32 - mask)
  v = v - v % size
  local a = {}
  for i = 4, 1, -1 do a[i] = v % 256; v = math.floor(v / 256) end
  return string.format("%d.%d.%d.%d/%d", a[1], a[2], a[3], a[4], mask)
end

function M.band(x)
  if type(x) == "string" then
    local g = x:match("^(%d+)g$")
    if g == "2" then return "2.4" elseif g then return g end
    x = tonumber(x)
  end
  if type(x) ~= "number" then return nil end
  if x >= 2400 and x <= 2500 then return "2.4" end
  if x >= 4900 and x < 5925 then return "5" end
  if x >= 5925 and x <= 7200 then return "6" end
  if x >= 57000 then return "60" end
  return nil
end

-- iw: "866.7 MBit/s VHT-MCS 9 80MHz short GI VHT-NSS 2". HT encodes NSS in MCS.
function M.parse_bitrate(v)
  v = v or ""
  local r = tonumber(v:match("^%s*([%d%.]+)"))
  local std = v:find("EHT-MCS", 1, true) and "be" or v:find("HE-MCS", 1, true) and "ax"
           or v:find("VHT-MCS", 1, true) and "ac" or v:find("%sMCS%s") and "n" or nil
  local nss = tonumber(v:match("NSS%s+(%d+)"))
  if not nss and std == "n" then
    local mcs = tonumber(v:match("MCS%s+(%d+)"))
    -- IEEE 802.11n: MCS 0-31 use equal modulation (floor(mcs/8)+1 streams); MCS 32 is 1-stream duplicate
    if mcs and mcs >= 0 and mcs <= 31 then nss = math.floor(mcs / 8) + 1
    elseif mcs == 32 then nss = 1 end
  end
  return r and math.floor(r * 1e6 + 0.5) or nil, std, nss
end

-- HT20 VHT80 HE160 EHT320 HE80 -> 20 80 160 320; NOHT -> 20
function M.htwidth(h)
  if type(h) ~= "string" then return nil end
  if h:match("^NOHT") then return 20 end
  return tonumber(h:match("(%d+)"))
end
function M.htstandard(h)
  if type(h) ~= "string" then return nil end
  if h:match("^EHT") then return "be" elseif h:match("^HE") then return "ax"
  elseif h:match("^VHT") then return "ac" elseif h:match("^HT") then return "n" end
  return nil
end

function M.copy(t) local o = {}; for k, v in pairs(t or {}) do o[k] = v end; return o end
function M.sorted_keys(t)
  local o = {}
  for k in pairs(t or {}) do o[#o + 1] = k end
  table.sort(o, function(a, b) return tostring(a) < tostring(b) end)
  return o
end

return M
