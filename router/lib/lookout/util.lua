-- util: small helpers shared by the collector modules (no system access).
--   ring(t, v, n)   append v, keep the newest n (a plain 1..n array)
--   r1(x) r2(x)     round to 1 / 2 decimals
--   full6(a)        IPv6 address in full form, as conntrack prints it; anything without ':' unchanged
--   delta(cur, prev, max_wrap)   growth of a kernel counter between two reads, across a 32-bit wrap
local floor = math.floor
local sfind, smatch, sgsub, sgmatch, sformat, sbyte, slower, ssub = string.find, string.match, string.gsub, string.gmatch, string.format, string.byte, string.lower, string.sub
local tconcat, tremove = table.concat, table.remove
local tonumber, tostring, type, pairs, pcall = tonumber, tostring, type, pairs, pcall
local ok_sys, sys = pcall(require, "lookout.sys")
if not ok_sys then sys = nil end

local M = {}

local function cache_limit()
  return (sys and sys.low_mem == true) and 128 or 512
end

function M.ring(t, v, n) t[#t + 1] = v; while #t > n do tremove(t, 1) end end
function M.r1(x) return floor(x * 10 + 0.5) / 10 end
function M.r2(x) return floor(x * 100 + 0.5) / 100 end

-- conntrack prints IPv6 in full (2404:6800:0000:...:005c), dnsmasq in short form (2404:6800::5c).
-- RFC 4291 text forms: a %zone suffix (fe80::1%br-lan) is dropped, and a dotted IPv4 tail
-- (::ffff:192.0.2.1) becomes its two groups (ffff:c000:0201).
local FULL6_PAT = "^" .. string.rep("[0-9a-f][0-9a-f][0-9a-f][0-9a-f]:", 7) .. "[0-9a-f][0-9a-f][0-9a-f][0-9a-f]$"
local full6_cache, full6_n = {}, 0

function M.full6(a)
  if not sfind(a, ":", 1, true) then return a end
  local cached = full6_cache[a]
  if cached then return cached end
  local orig = a
  if #a == 39 and sbyte(a, 5) == 58 and sfind(a, FULL6_PAT) then
    if full6_n >= cache_limit() then full6_cache, full6_n = {}, 0 end
    full6_cache[orig] = orig; full6_n = full6_n + 1
    return orig
  end
  if sfind(a, "%", 1, true) then a = sgsub(a, "%%.*$", "") end
  if sfind(a, ".", 1, true) then
    local pre, v4 = smatch(a, "^(.*:)(%d+%.%d+%.%d+%.%d+)$")
    if pre then
      local o1, o2, o3, o4 = smatch(v4, "^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
      o1, o2, o3, o4 = tonumber(o1), tonumber(o2), tonumber(o3), tonumber(o4)
      if o1 <= 255 and o2 <= 255 and o3 <= 255 and o4 <= 255 then
        -- "::" + v4 keeps its "::"; "x:" + v4 needs the separator it already has
        a = pre .. sformat("%x:%x", o1 * 256 + o2, o3 * 256 + o4)
      end
    end
  end
  local g, gn = {}, 0
  local dcol = sfind(a, "::", 1, true)
  if dcol then
    if dcol > 1 then
      for h in sgmatch(ssub(a, 1, dcol - 1), "[^:]+") do
        gn = gn + 1; g[gn] = sformat("%04x", tonumber(h, 16) or 0)
      end
    end
    local rg, rn = {}, 0
    if dcol + 2 <= #a then
      for h in sgmatch(ssub(a, dcol + 2), "[^:]+") do
        rn = rn + 1; rg[rn] = sformat("%04x", tonumber(h, 16) or 0)
      end
    end
    for _ = 1, 8 - gn - rn do gn = gn + 1; g[gn] = "0000" end
    for i = 1, rn do gn = gn + 1; g[gn] = rg[i] end
  else
    for h in sgmatch(a, "[^:]+") do
      gn = gn + 1; g[gn] = sformat("%04x", tonumber(h, 16) or 0)
    end
  end
  local res = tconcat(g, ":")
  if full6_n >= cache_limit() then full6_cache, full6_n = {}, 0 end
  full6_cache[orig] = res; full6_n = full6_n + 1
  return res
end

-- how much a kernel counter grew from prev to cur. A 32-bit counter (some drivers' byte counts,
-- /proc/net/dev on 32-bit kernels) wraps at 2^32; a drop from below 2^32 counts as that wrap when
-- both readings are present, cur > 0 (a drop to 0 is a reset/down interface), and the wrapped
-- delta is plausible (at most max_wrap, default 512 MiB), else it was a reset and growth is 0.
local WRAP = 4294967296
function M.delta(cur, prev, max_wrap)
  cur, prev = tonumber(cur), tonumber(prev)
  if not cur or not prev or cur < 0 or prev < 0 then return 0 end
  if cur >= prev then return cur - prev end
  if cur > 0 and prev < WRAP and cur < WRAP then
    local w = (WRAP - prev) + cur
    if w <= (max_wrap or 536870912) then return w end
  end
  return 0
end

-- sum per-interface counter deltas so one interface resetting, disappearing, appearing, or wrapping
-- at 32 bits never corrupts the sum of the other interfaces
function M.sum_delta(cur, prev, field, max_wrap)
  if type(cur) ~= "table" or type(prev) ~= "table" then return 0 end
  local total = 0
  local delta = M.delta
  for k, c in pairs(cur) do
    local p = prev[k]
    if p ~= nil then
      local cv = field and (type(c) == "table" and c[field] or nil) or c
      local pv = field and (type(p) == "table" and p[field] or nil) or p
      total = total + delta(cv, pv, max_wrap)
    end
  end
  return total
end

-- Lua 5.1 bytecode header: "\27Lua", version, format, then 1 on a little-endian CPU.
-- Guarded with pcall for stripped Lua builds where string.dump is absent.
M.LE = (function()
  local ok, d = pcall(string.dump, function() end)
  if not ok or type(d) ~= "string" or #d < 7 then return true end
  return sbyte(d, 7) == 1
end)()

-- host-byte-order 32-bit IPv4 hex word as printed by /proc/net/tcp and /proc/net/route
function M.ip4_hex(hex, le)
  local a, b, c, d = smatch(tostring(hex or ""), "^(%x%x)(%x%x)(%x%x)(%x%x)$")
  if not a then return nil end
  a, b, c, d = tonumber(a, 16), tonumber(b, 16), tonumber(c, 16), tonumber(d, 16)
  if le == nil then le = M.LE end
  if le then return d .. "." .. c .. "." .. b .. "." .. a end
  return a .. "." .. b .. "." .. c .. "." .. d
end

-- Sanitize and validate device hostnames / mDNS / NetBIOS names, rejecting control
-- characters, interface defaults, and malformed tokens like "($o$)".
local JUNK_EXACT = {
  ["*"] = true, ["-"] = true, ["?"] = true, none = true, ["nil"] = true, null = true,
  ["(null)"] = true, unknown = true, ["n/a"] = true, localhost = true,
  ["localhost.localdomain"] = true, broadcasthost = true,
}
local clean_cache, clean_n = {}, 0

local function clean_base(s)
  local cached = clean_cache[s]
  if cached ~= nil then return cached or nil end
  local res
  if not sfind(s, "[%z\1-\31\127]") then
    local len = #s
    if len > 0 then
      local b1, b2 = sbyte(s, 1), sbyte(s, len)
      local t = s
      if b1 == 32 or b2 == 32 then
        t = sgsub(sgsub(t, "^%s+", ""), "%s+$", "")
        len = #t
        if len > 0 then b1, b2 = sbyte(t, 1), sbyte(t, len) end
      end
      if len >= 2 and b1 == 34 and b2 == 34 then
        t = ssub(t, 2, len - 1); len = len - 2
        if len > 0 then b1, b2 = sbyte(t, 1), sbyte(t, len) end
      end
      if len >= 2 and b1 == 39 and b2 == 39 then
        t = ssub(t, 2, len - 1); len = len - 2
        if len > 0 then b1, b2 = sbyte(t, 1), sbyte(t, len) end
      end
      if len > 0 and (b1 == 32 or b2 == 32) then
        t = sgsub(sgsub(t, "^%s+", ""), "%s+$", "")
        len = #t
        if len > 0 then b1, b2 = sbyte(t, 1), sbyte(t, len) end
      end
      if len > 0 and len <= 128 then
        local low = slower(t)
        if not JUNK_EXACT[low]
           and not (len >= 2 and b1 == 40 and b2 == 41)
           and not sfind(t, "[%$<>%{%}%[%]\\/|%%;]")
           and sfind(t, "[%w\128-\255]") then
          local l0 = sbyte(low, 1)
          local junk = false
          if l0 == 119 then junk = smatch(low, "^wlan%d+$") ~= nil
          elseif l0 == 101 then junk = smatch(low, "^eth%d+$") ~= nil
          elseif l0 == 98 then junk = (low == "br-lan")
          elseif l0 == 112 then junk = smatch(low, "^phy%d+%-") ~= nil
          end
          if not junk then res = t end
        end
      end
    end
  end
  if clean_n >= cache_limit() then clean_cache, clean_n = {}, 0 end
  clean_cache[s] = res or false; clean_n = clean_n + 1
  return res
end

function M.clean_name(s, extra)
  if type(s) ~= "string" then return nil end
  local c = clean_base(s)
  if not c then return nil end
  if type(extra) == "table" then
    for i = 1, #extra do if smatch(c, extra[i]) then return nil end end
  end
  return c
end

return M
