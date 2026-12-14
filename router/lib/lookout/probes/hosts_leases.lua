-- probes/hosts_leases: DHCP leases and static hosts on stock OpenWrt. dnsmasq's lease file (path
-- from UCI `dhcp.@dnsmasq[0].leasefile`, default /tmp/dhcp.leases), odhcpd's DHCPv6 leases
-- (`ubus call dhcp ipv6leases`, else its state file `dhcp.odhcpd.leasefile`), odhcpd's DHCPv4
-- leases when it serves DHCPv4 (`ubus call dhcp ipv4leases`, newer odhcpd only) and static
-- `config host` sections. Plan section 4 "hosts" (hosts_p:leases()), 8.4.
--
--   detect(ctx) -> score, reason   70 when a lease file or the dhcp ubus object exists, else 0
--   new(ctx) -> leases_p
--     leases_p:leases() -> { { mac, ip, hostname, expires, duid, iaid, family, ifname, source } }
--       family 4 | 6; expires = Unix time, nil for infinite or static; mac nil when only a DUID is known
--       and it does not embed one (DUID-UUID / DUID-EN); source = "dnsmasq" | "odhcpd" | "static"
--   pure (tests): parse_dnsmasq(text) parse_ipv6leases(json, now) parse_ipv4leases(json, now)
--     parse_odhcpd(text, now) parse_static(uci_secs) duid_mac(duid) paths(uci_secs)
local sys = require "lookout.sys"
local U = require "lookout.probes.putil"
local LU = require "lookout.util"

local M = { DOMAIN = "leases", SRC = "dhcp", DEFAULT = "/tmp/dhcp.leases" }

-- DUID-LLT (0001 0001 <time:4> <mac>) and DUID-LL (0003 0001 <mac>) carry the MAC
function M.duid_mac(d)
  if type(d) ~= "string" then return nil end
  d = d:lower():gsub("[:%-]", "")
  local mac
  if d:match("^00010001%x+$") and #d == 28 then mac = d:sub(17)
  elseif d:match("^00030001%x+$") and #d == 20 then mac = d:sub(9) end
  if not mac then return nil end
  return (mac:gsub("(%x%x)", "%1:"):sub(1, 17))
end

-- dnsmasq lease file. IPv4 lines: "<expiry> <mac> <ip> <name|*> <clientid|*>"; after a "duid <server duid>"
-- line, DHCPv6 lines: "<expiry> <iaid> <ipv6> <name|*> <client duid>"
function M.parse_dnsmasq(text)
  local out = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local exp, a, ip, name, id = line:match("^(%d+)%s+(%S+)%s+(%S+)%s+(%S+)%s*(%S*)")
    if exp then
      local e = { expires = tonumber(exp) ~= 0 and tonumber(exp) or nil, hostname = LU.clean_name(name), source = "dnsmasq" }
      if ip:find(":", 1, true) then
        e.family, e.ip, e.iaid, e.duid = 6, ip, a, id ~= "*" and id ~= "" and id or nil
        e.mac = M.duid_mac(e.duid)
      else
        e.family, e.ip, e.mac = 4, ip, U.mac(a)
        if id ~= "*" and id ~= "" then e.clientid = id end
      end
      out[#out + 1] = e
    end
  end
  return out
end

-- `ubus call dhcp ipv6leases`: { device = { [ifname] = { leases = { { duid, iaid, hostname, valid, ["ipv6-addr"] = {..}, ["ipv6-prefix"] = {..} } } } } }
function M.parse_ipv6leases(j, now)
  local out = {}
  local devs = type(j) == "table" and type(j.device) == "table" and j.device or {}
  for _, ifn in ipairs(U.sorted_keys(devs)) do
    for _, l in ipairs(type(devs[ifn].leases) == "table" and devs[ifn].leases or {}) do
      local valid = tonumber(l.valid)
      local base = { duid = l.duid, iaid = l.iaid and tostring(l.iaid) or nil, hostname = LU.clean_name(l.hostname),
                     family = 6, ifname = ifn, source = "odhcpd", mac = M.duid_mac(l.duid),
                     expires = (valid and valid > 0 and now) and (now + valid) or nil }
      local addrs = {}
      for _, a in ipairs(type(l["ipv6-addr"]) == "table" and l["ipv6-addr"] or {}) do addrs[#addrs + 1] = a.address end
      for _, a in ipairs(type(l["ipv6-prefix"]) == "table" and l["ipv6-prefix"] or {}) do
        if a.address then addrs[#addrs + 1] = a.address .. "/" .. tostring(a["prefix-length"] or a.mask or "") end
      end
      for _, ip in ipairs(addrs) do local e = U.copy(base); e.ip = ip; out[#out + 1] = e end
    end
  end
  return out
end

-- `ubus call dhcp ipv4leases` (odhcpd as DHCPv4 server): { device = { [ifname] = { leases = { { mac, hostname, address, valid } } } } }
function M.parse_ipv4leases(j, now)
  local out = {}
  local devs = type(j) == "table" and type(j.device) == "table" and j.device or {}
  for _, ifn in ipairs(U.sorted_keys(devs)) do
    for _, l in ipairs(type(devs[ifn].leases) == "table" and devs[ifn].leases or {}) do
      local mac = U.mac(l.mac) or (type(l.mac) == "string" and #l.mac == 12 and U.mac((l.mac:gsub("(%x%x)", "%1:"):sub(1, 17))))
      local valid = tonumber(l.valid)
      local ip = l.address or l.ip or (type(l["ipv4-addr"]) == "table" and l["ipv4-addr"][1] and l["ipv4-addr"][1].address)
      if ip then
        out[#out + 1] = { mac = mac, ip = ip, hostname = LU.clean_name(l.hostname), family = 4, ifname = ifn,
                          source = "odhcpd", expires = (valid and valid > 0 and now) and (now + valid) or nil }
      end
    end
  end
  return out
end

-- odhcpd state file: "# <ifname> <duid> <iaid> <hostname> <valid-until> <assigned> <length> <addr>/<len> ..."
-- (valid-until is in monotonic seconds; converted with now - uptime when both are given)
function M.parse_odhcpd(text, now, uptime)
  local out = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local ifn, duid, iaid, host, valid, rest = line:match("^#%s+(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s+(%-?%d+)%s+%S+%s+%S+%s*(.*)$")
    if ifn then
      local exp
      if tonumber(valid) and tonumber(valid) > 0 and now and uptime then exp = math.floor(now - uptime + tonumber(valid)) end
      for addr in (rest or ""):gmatch("(%S+)") do
        local ip = addr:match("^([^/]+)")
        if ip and ip:find(":", 1, true) then
          out[#out + 1] = { ip = ip, duid = duid ~= "-" and duid or nil, iaid = iaid, hostname = host ~= "-" and LU.clean_name(host) or nil,
                            family = 6, ifname = ifn, source = "odhcpd", mac = M.duid_mac(duid), expires = exp }
        elseif ip and ip:match("^%d+%.%d+%.%d+%.%d+$") then
          out[#out + 1] = { ip = ip, mac = M.duid_mac(duid) or U.mac(duid), hostname = host ~= "-" and LU.clean_name(host) or nil,
                            family = 4, ifname = ifn, source = "odhcpd", expires = exp }
        end
      end
    end
  end
  return out
end

-- `config host` sections: name, mac (one or a list), ip, duid
function M.parse_static(secs)
  local out = {}
  for _, s in ipairs(U.all(secs, "host")) do
    local o = s.o
    for _, m in ipairs(U.list(o.mac)) do
      local mac = U.mac(m)
      if mac then out[#out + 1] = { mac = mac, ip = o.ip, hostname = LU.clean_name(o.name), duid = o.duid, family = 4, source = "static" } end
    end
    if #U.list(o.mac) == 0 and o.duid then
      out[#out + 1] = { duid = o.duid, mac = M.duid_mac(o.duid), hostname = LU.clean_name(o.name), family = 6, source = "static" }
    end
  end
  return out
end

-- lease file paths from `uci show dhcp`
function M.paths(secs)
  local dm = U.find(secs, "dnsmasq")
  local od = U.find(secs, "odhcpd")
  return { dnsmasq = dm and dm.o.leasefile or M.DEFAULT, odhcpd = od and od.o.leasefile or nil,
           maindhcp = od and od.o.maindhcp == "1" or false }
end

function M.detect()
  local p = M.paths(U.uci(sys.uci_show("dhcp")))
  if sys.exists(p.dnsmasq) then return 70, "dnsmasq leases " .. p.dnsmasq end
  if sys.ubus("dhcp", "ipv6leases") then return 70, "odhcpd on ubus" end
  if p.odhcpd and sys.exists(p.odhcpd) then return 60, "odhcpd leases " .. p.odhcpd end
  return 0, "no DHCP lease source (this router may not be the DHCP server)"
end

function M.new()
  local o = {}
  function o:leases()
    local secs = U.uci(sys.uci_show("dhcp"))
    local p = M.paths(secs)
    local now = sys.time()
    local out = {}
    local function add(l) for _, e in ipairs(l) do out[#out + 1] = e end end
    add(M.parse_dnsmasq(sys.readf(p.dnsmasq)))
    local v6 = sys.ubus("dhcp", "ipv6leases")
    if v6 then add(M.parse_ipv6leases(v6, now))
    elseif p.odhcpd then
      add(M.parse_odhcpd(sys.readf(p.odhcpd), now, tonumber((sys.readf("/proc/uptime") or ""):match("^(%S+)"))))
    end
    if p.maindhcp then add(M.parse_ipv4leases(sys.ubus("dhcp", "ipv4leases"), now)) end
    add(M.parse_static(secs))
    return out
  end
  return o
end

return M
