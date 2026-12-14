-- analytics/mdns: mDNS discovery. The router never hears the LAN's multicast chatter, so every
-- 15 min it asks once with the "unicast reply" bit set; devices answer straight to this socket
-- with their friendly name, model and services (AirPlay, Google Cast, HomeKit...).
-- Public:
--   init(L)
--   state                  { byip = { ip -> entry }, last = ts of the last query, sock }
--   tick(t)                read answers, ask again every 15 min (touch data/mdns.off to stop)
--   info(ip)               { n, m, mf, s, category? } for state.devices[].md, or nil
--   parse(packet, ip)      one answer; dnsname(packet, i) -> name, next index
local sys = require "lookout.sys"
local readf = sys.readf

local M = {}
local cfg, DATA, context
local identity = require "lookout.analytics.identity"
function M.init(L) context = L; cfg = L.cfg; DATA = cfg.data_dir end

local MDNS_SVC = { airplay = "_airplay._tcp.local", raop = "_raop._tcp.local", cast = "_googlecast._tcp.local",
  companion = "_companion-link._tcp.local", homekit = "_hap._tcp.local", spotify = "_spotify-connect._tcp.local",
  info = "_device-info._tcp.local", printer = "_ipp._tcp.local", firetv = "_amzn-wplay._tcp.local",
  androidtv = "_androidtvremote2._tcp.local" }
local mdns = { byip = {}, last = -1e9 }
local function dnsname(d, i)
  local parts, ret = {}, nil
  for _ = 1, 40 do
    local l = d:byte(i)
    if not l then return nil, #d + 1 end
    if l == 0 then i = i + 1; break end
    if l >= 192 then
      local o = (l - 192) * 256 + (d:byte(i + 1) or 0) + 1
      ret = ret or i + 2
      if o >= i then return nil, ret end  -- pointers only go backwards; anything else is junk
      i = o
    else parts[#parts + 1] = d:sub(i + 1, i + l); i = i + 1 + l end
  end
  return table.concat(parts, "."), ret or i
end
local function describe(e)
  if not e then return nil end
  local s = {}
  for k in pairs(e.s) do s[#s + 1] = k end
  table.sort(s)
  -- Spotify Connect instance names are often IDs like "SpZc-528CC6", so they never name a device
  local n = e.fn or e.nm.airplay or e.nm.companion or e.nm.info or e.nm.homekit
  if not n and e.nm.raop then n = e.nm.raop:match("@(.+)$") end
  local info = { n = n, m = e.m or e.md, mf = e.mf, s = s }
  if e.s.homekit then info.category = e.category end
  return info
end
-- Accept only local host records referring to the sender itself. Skip opaque IDs.
local function hostname(n)
  local h = n and n:match("^([%w_%-]+)%.[Ll][Oo][Cc][Aa][Ll]$")
  if not h or #h > 63 or h:lower() == "localhost" or h:match("^%d+$") then return end
  if #h >= 12 and h:gsub("%-", ""):match("^%x+$") then return end
  return h
end

local function reverse_name(ip)
  local a, b, c, f = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if a then return table.concat({ f, c, b, a, "in-addr.arpa" }, ".") end
end

local function mdns_parse(d, ip, owner, now)
  if #d < 12 or d:byte(3) < 128 then return end
  local function u16(i) return (d:byte(i) or 0) * 256 + (d:byte(i + 1) or 0) end
  if u16(5) > 80 then return end
  local i, nrr = 13, math.min(u16(7) + u16(9) + u16(11), 80)
  for _ = 1, u16(5) do local _, j = dnsname(d, i); i = j + 4 end
  local e = { s = {}, nm = {}, mac = owner }
  local reverse = reverse_name(ip)
  if not reverse then return end
  for _ = 1, nrr do
    local nm, j = dnsname(d, i)
    if not nm or j + 10 > #d + 1 then break end
    local ty, rl, rd = u16(j), u16(j + 8), j + 10
    if rd + rl > #d + 1 then break end  -- truncated reply: keep complete records
    if ty == 1 and rl == 4 and table.concat({ d:byte(rd, rd + 3) }, ".") == ip then
      e.host = hostname(nm) or e.host
    elseif ty == 12 then
      local inst = dnsname(d, rd)
      if nm:lower() == reverse then e.host = hostname(inst) or e.host end
      for k, svc in pairs(MDNS_SVC) do
        if nm:lower() == svc and inst and inst:sub(-#svc - 1):lower() == "." .. svc then
          e.s[k] = true
          e.nm[k] = inst:sub(1, #inst - #svc - 1):gsub("[%z\1-\31]", ""):sub(1, 96)
        end
      end
    elseif ty == 16 then
      local k = rd
      while k < rd + rl do
        local l = d:byte(k) or 0
        if k + l >= rd + rl then break end  -- resume at the next record
        local key, val = d:sub(k + 1, k + l):match("^([^=]+)=(.*)$")
        k = k + 1 + l
        -- AirPlay/device-info "model" (55C6K, Mac16,12) is more exact than Cast/HomeKit "md" (Smart TV Pro)
        if key == "model" or key == "am" then e.m = val:gsub("[%z\1-\31]", ""):sub(1, 48)
        elseif key == "md" then e.md = val:gsub("[%z\1-\31]", ""):sub(1, 48)
        elseif key == "manufacturer" then e.mf = val:gsub("[%z\1-\31]", ""):sub(1, 32)
        elseif key == "ci" and nm:lower():match("%._hap%._tcp%.local$") and val:match("^[1-9]%d?$") then
          e.category = tonumber(val)
        elseif key == "fn" then e.fn = val:gsub("[%z\1-\31]", ""):sub(1, 48) end
      end
    end
    i = rd + rl
  end
  if not (next(e.s) or e.m or e.md or e.fn or e.host or e.mf or e.category) then return end
  now = now or sys.time()
  if owner and context then
    local info = describe(e)
    identity.announce(context, owner, { name = info.n,
      model = info.m, maker = info.mf, services = info.s, category = e.category, local_host = e.host }, now)
  end
  -- Live service records can arrive in separate packets. Age the entire set
  -- from its first packet so unrelated traffic cannot extend it indefinitely.
  -- A conflicting announcement may have cleared the previous owner's records.
  local old = mdns.byip[ip]
  if old and old.mac == owner and now - old.ts < identity.TTL then
    for k, v in pairs(old.s) do if not e.s[k] then e.s[k], e.nm[k] = v, old.nm[k] end end
    for k, v in pairs(old) do if e[k] == nil then e[k] = v end end
  end
  e.ts = e.ts or now
  mdns.byip[ip] = e
end
-- Ask for local host names alongside the regular service questions. Only include
-- known neighbours on this LAN, never addresses learned from other networks.
function M.reverse_questions(L, cursor)
  local ips = {}
  for mac, ip in pairs(L.mac2ip or {}) do
    if L.mac2dev and L.mac2dev[mac] == L.cfg.lan and L.ip2mac[ip] == mac
      and not (L.privacy and L.privacy[mac]) and not (L.names and L.names[mac])
      and not (L.lease_names and L.lease_names[mac]) and not (L.ip2name and L.ip2name[ip])
      and not (mdns.byip[ip] and (mdns.byip[ip].host or describe(mdns.byip[ip]).n)) then
      ips[#ips + 1] = ip
    end
  end
  table.sort(ips)
  local out = {}
  for i = 1, math.min(#ips, 8) do
    out[#out + 1] = reverse_name(ips[((cursor or 0) + i - 1) % #ips + 1])
  end
  return out, #ips > 0 and ((cursor or 0) + #out) % #ips or 0
end

local function mdns_tick(t)
  local owners = context.ip2mac or {}
  for ip, e in pairs(mdns.byip) do
    if owners[ip] ~= e.mac or t - e.ts >= identity.TTL then mdns.byip[ip] = nil end
  end
  if not mdns.sock then
    local s = sys.udp()
    if not s or not s:bind(cfg.lan_ip, 0) then mdns.last = t; return end
    s:setblocking(false); mdns.sock = s
  end
  for _ = 1, 60 do
    local d, ip = mdns.sock:recvfrom(9000)
    if not d then break end
    if owners[ip] then pcall(mdns_parse, d, ip, owners[ip], math.floor(t)) end
  end
  if t - mdns.last >= 900 then
    mdns.last = t
    local function name(n) local o = {}; for part in n:gmatch("[^%.]+") do o[#o + 1] = string.char(#part) .. part end; return table.concat(o) .. "\0" end
    local q, n = {}, 0
    for _, svc in pairs(MDNS_SVC) do q[#q + 1] = name(svc) .. "\0\12\128\1"; n = n + 1 end  -- PTR, class IN + unicast bit
    -- touch data/mdns.off to stop asking (devices keep the names they already gave)
    if not readf(DATA .. "/mdns.off") then
      local reverse, cursor = M.reverse_questions(context, mdns.cursor)
      mdns.cursor = cursor
      for _, host in ipairs(reverse) do q[#q + 1] = name(host) .. "\0\12\128\1"; n = n + 1 end
      mdns.sock:sendto("\0\0\0\0\0" .. string.char(n) .. "\0\0\0\0\0\0" .. table.concat(q), "224.0.0.251", 5353)
    end
  end
end
local function mdns_info(ip)
  return describe(ip and mdns.byip[ip])
end
M.SVC, M.state, M.dnsname, M.parse, M.tick, M.info = MDNS_SVC, mdns, dnsname, mdns_parse, mdns_tick, mdns_info

return M
