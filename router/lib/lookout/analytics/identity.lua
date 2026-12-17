-- Recent device descriptions, kept with local history. Only fresh lease rows and
-- announcements write here. Reading a page or replaying a saved name cannot renew it.
local M = { TTL = 86400, LIMIT = 256 }
local FIELDS = { "name", "model", "maker", "category" }
local function fresh(t, now)
  return type(t) == "number" and t <= now and now - t < M.TTL
end

-- A MAC can be reused. Compare like sources only: a DHCP name and a local
-- hostname can legitimately differ, and changing IP alone is not a conflict.
local function changed(pair, value)
  return pair and value and value ~= "" and tostring(pair[2]):lower() ~= tostring(value):lower()
end

local function entry(L, mac, now, info)
  if not mac or not L.P or (L.privacy and L.privacy[mac]) then return end
  local all = L.P.device_meta or {}
  L.P.device_meta = all
  local old = all[mac]
  if old and (changed(old.host, info.host) or changed(old.local_host, info.local_host)
      or changed(old.model, info.model) or changed(old.maker, info.maker)) then
    M.forget(L, mac)
  end
  if not all[mac] then
    local count, oldest = 0, nil
    for k, v in pairs(all) do
      count = count + 1
      if not oldest or v.last < all[oldest].last then oldest = k end
    end
    if count >= M.LIMIT then all[oldest] = nil end
    all[mac] = {}
  end
  all[mac].last = now
  return all[mac]
end

function M.prune(L, now)
  for mac, r in pairs(L.P and L.P.device_meta or {}) do
    if type(r) ~= "table" or not fresh(r.last, now) or (L.privacy and L.privacy[mac]) then
      L.P.device_meta[mac] = nil
    else
      for k, pair in pairs(r) do
        if k ~= "last" and (type(pair) ~= "table" or not fresh(pair[1], now)) then r[k] = nil end
      end
    end
  end
end

-- DHCPv6 leases can carry a name even when the IPv4 lease is anonymous.
-- Prefer an explicit IPv4 name and only associate leases with a known MAC.
function M.leases(L, rows, now)
  M.prune(L, now)
  local names, owners = {}, {}
  local ip2name, v6, lease4 = {}, {}, {}
  local junk = require("lookout.device_fields").junk_name
  for _, h in ipairs(rows) do
    local expires = tonumber(h.expires)
    if h.ip and (not expires or expires == 0 or expires > now) then
      local v4 = not h.ip:find(":", 1, true)
      if v4 and h.mac then
        -- A quiet station on a paired access point may only have a lease.
        owners[h.ip], lease4[h.mac] = h.mac, h.ip
      end
      local n = h.hostname
      if type(n) == "string" and n:match("%S") and n ~= "*" and #n <= 253 and not n:find("%c") then
        if v4 then ip2name[h.ip] = n else v6[h.ip] = n end
        if h.mac and (v4 or not names[h.mac]) and not junk(n, (L.cfg.quirks or {}).hostname_ignore) then
          names[h.mac] = n
        end
      end
    end
  end
  L.lease_names, L.lease_owners = names, owners
  for mac, name in pairs(names) do
    local r = entry(L, mac, now, { host = name })
    if r then r.host = { now, name } end
  end
  return ip2name, v6, lease4
end

-- Each field ages independently. A service-only answer cannot keep an old name alive.
function M.announce(L, mac, info, now)
  local r = entry(L, mac, now, info)
  if not r then return end
  for k, v in pairs(info) do
    if k == "services" then
      for _, service in ipairs(v) do r["svc:" .. service] = { now, service } end
    elseif v ~= "" then r[k] = { now, v } end
  end
end

-- Enrich only the dashboard document. The original samples sent to sync are unchanged.
function M.fill(L, d, now)
  local mac = d.mac
  local owner = d.ip4 and L.lease_owners and L.lease_owners[d.ip4]
  if owner and owner ~= mac then d.host = nil end
  d.host = (L.lease_names and L.lease_names[mac]) or d.host
  local r = L.P and L.P.device_meta and L.P.device_meta[mac]
  if not r or (L.privacy and L.privacy[mac]) then return end
  if changed(r.host, d.host) or (d.mdns and (changed(r.model, d.mdns.model) or changed(r.maker, d.mdns.maker))) then return end
  local function get(k)
    local p = r[k]
    if p and fresh(p[1], now) then return p[2] end
  end
  d.host = d.host or get("host")
  for _, k in ipairs(FIELDS) do
    local v = get(k)
    if v then
      d.mdns = d.mdns or {}
      d.mdns[k] = d.mdns[k] or v
    end
  end
  local seen = {}
  for _, v in ipairs(d.mdns and d.mdns.services or {}) do seen[v] = true end
  for k in pairs(r) do
    local v = k:sub(1, 4) == "svc:" and get(k)
    if v and not seen[v] then
      d.mdns = d.mdns or {}
      d.mdns.services = d.mdns.services or {}
      table.insert(d.mdns.services, v)
    end
  end
  if d.mdns then d.mdns.services = d.mdns.services or {}; table.sort(d.mdns.services) end
  d.host = d.host or get("local_host")
end

function M.forget(L, mac)
  if L.P.device_meta then L.P.device_meta[mac] = nil end
  local byip = require("lookout.analytics.mdns").state.byip
  for ip, e in pairs(byip) do if e.mac == mac then byip[ip] = nil end end
end

return M
