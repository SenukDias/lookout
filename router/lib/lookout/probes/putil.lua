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
local sfind, smatch, sgmatch, sformat, slower, sbyte = string.find, string.match, string.gmatch, string.format, string.lower, string.byte
local floor = math.floor
local tsort = table.sort
local tonumber, tostring, type, pairs, ipairs = tonumber, tostring, type, pairs, ipairs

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
  for w in sgmatch(tostring(v), "%S+") do o[#o + 1] = w end
  return o
end

function M.mac(s)
  if type(s) ~= "string" or #s ~= 17 then return nil end
  if sbyte(s, 3) ~= 58 or sbyte(s, 6) ~= 58 or sbyte(s, 9) ~= 58 or sbyte(s, 12) ~= 58 or sbyte(s, 15) ~= 58 then return nil end
  local low = slower(s)
  if smatch(low, "^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") then return low end
  return nil
end

function M.num(v) return tonumber(v) end

function M.cidr4(ip, mask)
  local o = {}
  for n in sgmatch(ip or "", "%d+") do o[#o + 1] = tonumber(n) end
  mask = tonumber(mask)
  if #o ~= 4 or not mask then return nil end
  local v = ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4]
  local size = 2 ^ (32 - mask)
  v = v - v % size
  local a = {}
  for i = 4, 1, -1 do a[i] = v % 256; v = floor(v / 256) end
  return sformat("%d.%d.%d.%d/%d", a[1], a[2], a[3], a[4], mask)
end

function M.band(x)
  if type(x) == "string" then
    local g = smatch(x, "^(%d+)g$")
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

local br_cache, br_n = {}, 0
local BR_MAX = 128

-- iw: "866.7 MBit/s VHT-MCS 9 80MHz short GI VHT-NSS 2". HT encodes NSS in MCS.
function M.parse_bitrate(v)
  if not v or v == "" then return nil, nil, nil end
  local c = br_cache[v]
  if c then return c[1], c[2], c[3] end
  local r = tonumber(smatch(v, "^%s*([%d%.]+)"))
  local std = sfind(v, "EHT-MCS", 1, true) and "be" or sfind(v, "HE-MCS", 1, true) and "ax"
           or sfind(v, "VHT-MCS", 1, true) and "ac" or sfind(v, "%sMCS%s") and "n" or nil
  local nss = tonumber(smatch(v, "NSS%s+(%d+)"))
  if not nss and std == "n" then
    local mcs = tonumber(smatch(v, "MCS%s+(%d+)"))
    -- IEEE 802.11n: MCS 0-31 use equal modulation (floor(mcs/8)+1 streams); MCS 32 is 1-stream duplicate
    if mcs and mcs >= 0 and mcs <= 31 then nss = floor(mcs / 8) + 1
    elseif mcs == 32 then nss = 1 end
  end
  local rate = r and floor(r * 1e6 + 0.5) or nil
  if br_n >= BR_MAX then br_cache, br_n = {}, 0 end
  br_cache[v] = { rate, std, nss }
  br_n = br_n + 1
  return rate, std, nss
end

-- HT20 VHT80 HE160 EHT320 HE80 -> 20 80 160 320; NOHT -> 20
function M.htwidth(h)
  if type(h) ~= "string" then return nil end
  if smatch(h, "^NOHT") then return 20 end
  return tonumber(smatch(h, "(%d+)"))
end
function M.htstandard(h)
  if type(h) ~= "string" then return nil end
  if smatch(h, "^EHT") then return "be" elseif smatch(h, "^HE") then return "ax"
  elseif smatch(h, "^VHT") then return "ac" elseif smatch(h, "^HT") then return "n" end
  return nil
end

function M.copy(t) local o = {}; for k, v in pairs(t or {}) do o[k] = v end; return o end
function M.sorted_keys(t)
  local o = {}
  for k in pairs(t or {}) do o[#o + 1] = k end
  tsort(o, function(a, b) return tostring(a) < tostring(b) end)
  return o
end

return M
