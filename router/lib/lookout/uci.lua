-- Pure parsers shared by configuration and probes.
local U = require "lookout.util"
local M = {}

-- POSIX-style tokenizer for `uci -q show` values: splits list items only at unquoted whitespace
-- and joins adjacent quoted/escaped fragments (e.g. 'Bob'\''s WiFi' -> "Bob's WiFi").
local function uci_tokens(v)
  local items, i, n = {}, 1, #v
  while i <= n do
    while i <= n and v:sub(i, i):match("%s") do i = i + 1 end
    if i > n then break end
    local buf = {}
    while i <= n do
      local c = v:sub(i, i)
      if c:match("%s") then break
      elseif c == "'" then
        local j = v:find("'", i + 1, true)
        if j then buf[#buf + 1] = v:sub(i + 1, j - 1); i = j + 1
        else buf[#buf + 1] = v:sub(i + 1); i = n + 1 end
      elseif c == '"' then
        i = i + 1
        while i <= n do
          local d = v:sub(i, i)
          if d == '"' then i = i + 1; break
          elseif d == "\\" and i < n then buf[#buf + 1] = v:sub(i + 1, i + 1); i = i + 2
          else buf[#buf + 1] = d; i = i + 1 end
        end
      elseif c == "\\" and i < n then
        buf[#buf + 1] = v:sub(i + 1, i + 1); i = i + 2
      else
        buf[#buf + 1] = c; i = i + 1
      end
    end
    items[#items + 1] = table.concat(buf)
  end
  return items
end

-- `uci -q show <config>`:  firewall.lan=zone / firewall.lan.name='lan' /
-- dhcp.@dnsmasq[0]=dnsmasq / wireless.x.ifname='phy0-ap0' 'phy1-ap0' (lists)
function M.parse_uci_show(text)
  local out, byname = {}, {}
  for line in (text or ""):gmatch("[^\n]+") do
    local sec, val = line:match("^[^.=]+%.([^.=]+)=(.*)$")
    if sec then
      local s = { type = val, name = not sec:match("^@") and sec or nil, o = {} }
      out[#out + 1] = s; byname[sec] = s
    else
      local sec2, k, v = line:match("^[^.=]+%.([^.=]+)%.([^.=]+)=(.*)$")
      local s = sec2 and byname[sec2]
      if s then
        local items = uci_tokens(v)
        if #items > 1 then s.o[k] = items else s.o[k] = items[1] or "" end
      end
    end
  end
  return out
end

-- /proc/net/route: "Iface Destination Gateway Flags RefCnt Use Metric Mask ..." with addresses in
-- host byte order. The IPv4 default route with the lowest metric: { ifname, gateway }; gateway
-- is nil on a point-to-point link (PPP). nil when there is no default route (the line is down).
M.LE = U.LE
M.ip4_hex = U.ip4_hex

function M.parse_proc_route(text, le)
  local best
  for line in (text or ""):gmatch("[^\n]+") do
    local ifn, dst, gw, flags, _, _, metric, mask = line:match("^(%S+)%s+(%x+)%s+(%x+)%s+(%x+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%x+)")
    flags = tonumber(flags or "", 16)
    if ifn and dst == "00000000" and mask == "00000000" and flags and flags % 2 == 1 then
      metric = tonumber(metric) or 0
      if not best or metric < best.metric then
        local g
        if #gw == 8 and gw ~= "00000000" then g = M.ip4_hex(gw, le) end
        best = { ifname = ifn, gateway = g, metric = metric }
      end
    end
  end
  return best
end

return M
