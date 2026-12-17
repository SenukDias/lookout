-- isp: who the internet provider is, when the config and the profile name none (state wan.isp).
-- Public:
--   addrs(wan) -> the WAN's public addresses to look up, best first: the IPv4 address unless it is
--                 private or carrier-grade NAT, the global IPv6 address, then the delegated IPv6
--                 prefix (behind carrier-grade NAT with PPPoE the prefix is often the only one)
--   realm(login) -> the domain of a PPPoE login ("x@airtelbroadband.in" -> "airtelbroadband.in")
--   detect(wan, where, realm) -> name | nil, how ("geo", "range" or "login")
--     where: geo.where (ip -> cc, owner), nil when geo.bin is not there
--     realm: the PPPoE login's domain, nil when the WAN is not PPPoE
-- The geo.bin owner of the address comes first. Without geo.bin, a few providers are known by
-- their IPv6 range or their PPPoE login domain. No match: nil, and the dashboard says "your
-- internet provider".
local U = require "lookout.util"
local M = {}

-- providers known without geo.bin: their IPv6 blocks (first 32 bits, prefix length up to 32)
M.V6 = {
  { 0x2401, 0x4900, 32, "Airtel" },   -- AS45609
  { 0x2405, 0x0200, 29, "Jio" },      -- AS55836
}
-- and the domain of their PPPoE logins
M.REALMS = { ["airtelbroadband.in"] = "Airtel" }

-- where geo.bin is: the data dir (`lookout geo update` puts it there), else next to the program
-- (installs from before phase 8). nil when neither exists.
function M.geo_path(c)
  local sys = require "lookout.sys"
  for _, d in ipairs({ c.data_dir or false, c.snapshot_dir or false, c.base or false }) do   -- false, not nil: ipairs stops at a hole
    if d then local p = d .. "/geo.bin"; if sys.exists(p) then return p end end
  end
  return nil
end

function M.public4(ip)
  if type(ip) ~= "string" then return false end
  local a, b = ip:match("^(%d+)%.(%d+)%.%d+%.%d+$")
  a, b = tonumber(a), tonumber(b)
  if not (a and b) then return false end
  return not (a == 0 or a == 10 or a == 127 or (a == 172 and b >= 16 and b < 32) or (a == 192 and b == 168)
    or (a == 100 and b >= 64 and b < 128) or (a == 169 and b == 254) or a >= 224)
end

local function global6(ip) return type(ip) == "string" and ip:match("^[23]%x*:") ~= nil end

function M.addrs(wan)
  local out = {}
  if type(wan) ~= "table" then return out end
  if M.public4(wan.ip4) then out[#out + 1] = wan.ip4 end
  if global6(wan.ip6) then out[#out + 1] = U.full6(wan.ip6) end
  local p = type(wan.prefix6) == "string" and wan.prefix6:match("^([^/]+)")
  if global6(p) then out[#out + 1] = U.full6(p) end
  return out
end

function M.realm(login)
  local d = type(login) == "string" and login:match("@([%w%.%-]+)$")
  return d and d:lower() or nil
end

-- the provider whose IPv6 block holds a full-form address (as U.full6 writes it)
local function inrange(ip)
  local g1, g2 = tonumber(ip:sub(1, 4), 16), tonumber(ip:sub(6, 9), 16)
  if not (g1 and g2) or #ip ~= 39 then return nil end
  for _, r in ipairs(M.V6) do
    local keep = r[3] - 16                                  -- bits of the second group that must match
    local unit = 2 ^ (16 - keep)
    if g1 == r[1] and math.floor(g2 / unit) == math.floor(r[2] / unit) then return r[4] end
  end
  return nil
end

function M.detect(wan, where, realm)
  local list = M.addrs(wan)
  if where then
    for _, ip in ipairs(list) do
      local ok, _, owner = pcall(where, ip)
      if ok and type(owner) == "string" and owner ~= "" then return owner, "geo" end
    end
  end
  for _, ip in ipairs(list) do
    if ip:find(":", 1, true) then local n = inrange(ip); if n then return n, "range" end end
  end
  local n = realm and M.REALMS[realm]
  if n then return n, "login" end
  return nil
end

return M
