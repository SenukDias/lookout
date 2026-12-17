-- util: small helpers shared by the collector modules (no system access).
--   ring(t, v, n)   append v, keep the newest n (a plain 1..n array)
--   r1(x) r2(x)     round to 1 / 2 decimals
--   full6(a)        IPv6 address in full form, as conntrack prints it; anything without ':' unchanged
--   delta(cur, prev, max_wrap)   growth of a kernel counter between two reads, across a 32-bit wrap
local M = {}

function M.ring(t, v, n) t[#t + 1] = v; while #t > n do table.remove(t, 1) end end
function M.r1(x) return math.floor(x * 10 + 0.5) / 10 end
function M.r2(x) return math.floor(x * 100 + 0.5) / 100 end

-- conntrack prints IPv6 in full (2404:6800:0000:...:005c), dnsmasq in short form (2404:6800::5c).
-- RFC 4291 text forms: a %zone suffix (fe80::1%br-lan) is dropped, and a dotted IPv4 tail
-- (::ffff:192.0.2.1) becomes its two groups (ffff:c000:0201).
function M.full6(a)
  if not a:find(":", 1, true) then return a end
  a = a:gsub("%%.*$", "")
  local pre, v4 = a:match("^(.*:)(%d+%.%d+%.%d+%.%d+)$")
  if pre then
    local o1, o2, o3, o4 = v4:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    o1, o2, o3, o4 = tonumber(o1), tonumber(o2), tonumber(o3), tonumber(o4)
    if o1 <= 255 and o2 <= 255 and o3 <= 255 and o4 <= 255 then
      -- "::" + v4 keeps its "::"; "x:" + v4 needs the separator it already has
      a = pre .. string.format("%x:%x", o1 * 256 + o2, o3 * 256 + o4)
    end
  end
  local l, r = a:match("^(.-)::(.*)$")
  local g = {}
  local function add(part) for h in part:gmatch("[^:]+") do g[#g + 1] = string.format("%04x", tonumber(h, 16) or 0) end end
  if l then
    add(l); local nl = #g; local rg = {}; for h in r:gmatch("[^:]+") do rg[#rg + 1] = h end
    for _ = 1, 8 - nl - #rg do g[#g + 1] = "0000" end
    add(r)
  else add(a) end
  return table.concat(g, ":")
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
  for k, c in pairs(cur) do
    local p = prev[k]
    if p ~= nil then
      local cv = field and (type(c) == "table" and c[field] or nil) or c
      local pv = field and (type(p) == "table" and p[field] or nil) or p
      total = total + M.delta(cv, pv, max_wrap)
    end
  end
  return total
end

-- Lua 5.1 bytecode header: "\27Lua", version, format, then 1 on a little-endian CPU.
-- Guarded with pcall for stripped Lua builds where string.dump is absent.
M.LE = (function()
  local ok, d = pcall(string.dump, function() end)
  if not ok or type(d) ~= "string" or #d < 7 then return true end
  return d:byte(7) == 1
end)()

-- host-byte-order 32-bit IPv4 hex word as printed by /proc/net/tcp and /proc/net/route
function M.ip4_hex(hex, le)
  local a, b, c, d = tostring(hex or ""):match("^(%x%x)(%x%x)(%x%x)(%x%x)$")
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
local JUNK_PATS = { "^wlan%d+$", "^eth%d+$", "^br%-lan$", "^phy%d+%-" }

function M.clean_name(s, extra)
  if type(s) ~= "string" then return nil end
  if s:find("[%z\1-\31\127]") then return nil end
  s = s:gsub("^%s+", ""):gsub("%s+$", "")
  s = s:gsub('^"(.*)"$', "%1"):gsub("^'(.*)'$", "%1"):gsub("^%s+", ""):gsub("%s+$", "")
  if s == "" or #s > 128 then return nil end
  local low = s:lower()
  if JUNK_EXACT[low] then return nil end
  if s:find("[%$<>%{%}%[%]\\/|%%;]") or s:match("^%(.*%)$") then return nil end
  if not s:find("[%w\128-\255]") then return nil end
  for _, pat in ipairs(JUNK_PATS) do if s:match(pat) or low:match(pat) then return nil end end
  if type(extra) == "table" then
    for _, pat in ipairs(extra) do if s:match(pat) then return nil end end
  end
  return s
end

return M
