-- util: small helpers shared by the collector modules (no system access).
--   ring(t, v, n)   append v, keep the newest n
--   r1(x) r2(x)     round to 1 / 2 decimals
--   full6(a)        IPv6 address in full form, as conntrack prints it; anything without ':' unchanged
local M = {}

function M.ring(t, v, n) t[#t + 1] = v; while #t > n do table.remove(t, 1) end end
function M.r1(x) return math.floor(x * 10 + 0.5) / 10 end
function M.r2(x) return math.floor(x * 100 + 0.5) / 100 end

-- conntrack prints IPv6 in full (2404:6800:0000:...:005c), dnsmasq in short form (2404:6800::5c)
function M.full6(a)
  if not a:find(":", 1, true) then return a end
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
  s = s:gsub("[%z\1-\31\127]", ""):gsub("^%s+", ""):gsub("%s+$", "")
  s = s:gsub('^"(.*)"$', "%1"):gsub("^'(.*)'$", "%1"):gsub("^%s+", ""):gsub("%s+$", "")
  if s == "" or #s > 128 then return nil end
  local low = s:lower()
  if JUNK_EXACT[low] then return nil end
  if s:find("[%$<>%{%}%[%]\\/|%%;]") or s:match("^%(.*%)$") then return nil end
  local _, alnum = s:gsub("[%w]", "")
  if alnum < 2 then return nil end
  for _, pat in ipairs(JUNK_PATS) do if s:match(pat) or low:match(pat) then return nil end end
  if type(extra) == "table" then
    for _, pat in ipairs(extra) do if s:match(pat) then return nil end end
  end
  return s
end

function M.junk_name(hn, extra)
  return M.clean_name(hn, extra) == nil
end

return M
