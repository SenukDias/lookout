-- nodes: the boxes of this home network, this one first (state.nodes). Round B of several access
-- points: the owner names a device as an access point (Settings › Access points, or from its page
-- in Devices) and the router then says whether it answers, how fast, and since when. Any brand:
-- nothing is asked of the access point but a ping, and nothing is installed or signed in to.
--
-- Where a node comes from (`source`, one per node):
--   self     this box
--   manual   a `config ap` section the owner added (actions.lua ap_add)
--   lookout  another lookout the owner confirmed (peers.lua, Settings › Other lookouts); kind from
--            what it said it is. It wins over a manual entry for the same MAC or address: the two
--            are one node then, with the owner's name for it, the manual entry's id (ap_id) and
--            kind "ap" (the owner said it is one).
--   ubus     a named access point that shares its station list (`source 'ubus'`, set up from
--            Settings › Access points; apfeed.lua asks it, ap-poll.lua talks to it). Still pinged
--            like a manual one; its state is the poll's when that says more (auth, ...). A lookout
--            at the same MAC or address wins: it is never asked over ubus (one source per node)
--   feed     a named access point that runs lookout as a feeder (`source 'lookout'`: feeder.lua
--            there, feedc.lua here). Asked like a ubus one, over op=feed; it is asked even when a
--            confirmed lookout stands for it (that lookout is the same box: the node is that
--            lookout's, with the feed's state and fields). The feed wins over ubus: one entry has
--            one source, so switching (op=ap_check with via) changes the method, never the node.
-- nodes[].via: how its devices are learned: "ping" (none, it is only pinged), "ubus", "lookout".
--
-- Settings, one section an access point:
--   config ap 'ap_<id>'
--     option id '<8 hex digits>'   option name '<what the owner called it>'
--     option mac '<its MAC>'       option address '<IPv4>'    option source 'none' | 'ubus' | 'lookout'
--     option user 'lookout'        option port '80'           (source 'ubus': its read-only sign-in;
--                                                              the password is /etc/lookout/ap-<id>.pass;
--                                                              source 'lookout': port '8080', its token there)
-- The MAC is who it is. Its address is looked up again every round: this router's neighbour
-- table, then its DHCP leases, then the last address it answered on (memory), then `address`;
-- an address another MAC holds now is not it. Without a MAC (the owner typed an address and the
-- router had none for it) the first answer that the neighbour table can put a MAC to latches that
-- MAC: it is written to the section (`save`) and followed from then on, so a phone that later gets
-- the same address from DHCP is not taken for the access point. Until then the node has no MAC
-- and nothing leaves the device list for it. `source 'none'`: nothing but a ping; 'ubus': a ping
-- and its station list (apfeed.lua). actions.lua writes the sections; the
-- collector reads them at start and when <run>/reload is touched, and writes only a latched MAC.
--
-- Up or down: one ping each (`ping -c 1 -W 1`), all due at once, in the background (the sweep's
-- style: a shell line that writes its answers to a numbered file and is never waited for), so the
-- 2 s cycle never blocks. A round still running after ROUND_S is given up (a miss for each). Each
-- target has its own schedule: every EVERY seconds while the dashboard is open, IDLE when nobody
-- looks; after a missed answer it is asked again RETRY seconds later, and it is "not answering"
-- only after DOWN_AFTER missed in a row; it is back only after UP_AFTER answers in a row (a link
-- that flaps makes no stream of events). While it does not answer it is asked less and less often
-- (BACKOFF, then every SLOWEST seconds). Confirmed lookouts are pinged the same way. Intervals run
-- on the uptime clock (/proc/uptime), so a clock set by NTP at boot changes nothing; last_ok and
-- since stay wall-clock times for the page. Events: "Access point <name> stopped answering." and
-- "... is back after <time>." (router, kind ap; "Router <name>" for a confirmed lookout that is
-- one), at most EVENTS_HOUR a target an hour; the dashboard banner (health.lua source aps) while
-- one does not answer.
--
-- Never in replay or one-shot mode (no ping helper, no events; the golden files are unchanged).
--
-- Public:
--   init(L, o)       o (tests): { on, exec = function(cmd), settings = function() -> sections, event = fn,
--                                 leases = fn, mono = fn, save = function(id, mac) }
--   reload()         read the `config ap` sections again (lookoutd, on <run>/reload); a failed
--                    read keeps what was there
--   tick(t, live, lookouts)   once a cycle: read a finished round, start the next when one is due
--   list(t, lookouts) -> nodes[] | nil   nil when there is no node but this one
--   attach(doc, nodes, own)  doc.nodes = nodes, the access points out of doc.devices / doc.offline (by
--                    MAC), and the Wi-Fi station counts of doc.radios[].bss[] made to agree; a box
--                    plugged into another gets nodes[].parent = { node, port }, a device on a box's
--                    wired port link = { type wired, node, port, speed_mbps } (held HOLD_S)
--   health() -> { item }               health.lua source "aps"
--   state            { aps = { key -> run state }, round }
-- Plain functions (pinned by tests):
--   check_name(s) -> name | nil        mac_ok(s) -> mac | nil      addr_ok(s) -> ip | nil
--   lan_ok(ip, lan_ip, mask) -> ip | nil, why      arp_mac(ip, text) -> mac | nil
--   read_aps(sections) -> { { id, name, mac, address, source, user?, port? } }   (bad ones dropped, at most MAX;
--                                      user and port only with source ubus, defaults lookout and 80)
--   ubus_list(lookouts) -> { { id, name, mac, addr, how, dev, user, port } }   what apfeed.lua asks
--                                      (with a MAC; not one a confirmed lookout stands for)
--   ping_cmd(list, out) -> shell line | nil     parse_ping(text) -> { ip -> ms | false }
--   due(a, now, live) -> bool          answer(a, now, ms, live, name, wall) -> event text | nil
--   merge(self, aps, lookouts, ctx) -> nodes
--   claims(others) -> { mac -> { { key, port, speed, ok, cut } } }
--   chain(others, claims, own) -> { key -> parent key }   sets n.parent
--   owner(claims_of_mac, up) -> claim | nil   the deepest claimant on one chain   reset_held()
local sys = require "lookout.sys"
local PE = require "lookout.peers"

local M = {}
M.MAX = 8                       -- access points the owner can name
M.EVERY, M.IDLE = 10, 60        -- seconds between pings while watched / while nobody looks
M.RETRY = 5                     -- a first missed answer (or a first answer after an outage): asked again this soon
M.DOWN_AFTER = 2                -- missed answers in a row before "not answering"
M.UP_AFTER = 2                  -- answers in a row before it is back
M.BACKOFF = { 10, 30, 60, 120 }; M.SLOWEST = 300   -- not answering: the waits, then every 5 minutes
M.ROUND_S = 15                  -- a round of pings not finished in this long is given up
M.NOADDR_S = 30                 -- an access point with no address this long after start reads as not found
M.NAME = 48                     -- bytes in a name
M.MAX_OTHERS = 24               -- nodes besides this one in state.nodes (access points and confirmed lookouts)
M.EVENTS_HOUR = 6               -- events a target may make in an hour (more are not logged)
M.BANNER_GAP = 1800        -- s: one that comes back and drops again within it does not raise a dismissed banner again
M.LK_MAX = M.MAX_OTHERS - M.MAX   -- the confirmed lookouts listed (and pinged): room is kept for the 8 named

-- The settings lock for the `config ap` sections: the ap actions (the API's process, or the
-- collector's for the spool) and the collector's latch write load, change and write the same
-- file. mkdir is atomic; one older than 10 s is left over from a crash and taken. tries 1: no
-- wait (the collector); else up to tries x 50 ms. Returns fn's results, or nil, "busy".
function M.locked(run, fn, tries)
  tries = tries or 40
  local d = type(run) == "string" and not run:find("[^%w%._/%-]") and run .. "/aps.lock" or nil
  local got = false
  if d then
    for i = 1, tries do
      local r = sys.exec("mkdir " .. d .. " 2>/dev/null")
      if r == 0 or r == true then got = true; break end
      local age = sys.age(d)
      if age and age > 10 then sys.remove(d)
      elseif i < tries then sys.sleep(0.05) end
    end
    if not got then return nil, "busy" end
  end
  local res = { pcall(fn) }
  if got then sys.remove(d) end
  if not res[1] then error(res[2], 0) end
  return unpack(res, 2, table.maxn(res))
end

local cfg, RUN, on, exec, event, settings_fn, leases_fn, mono_fn, save_fn, LL
local st = { aps = {}, conf = {}, latch = {}, round = nil, n = 0, start = nil }
M.state = st

------------------------------------------------------------------ checks
function M.check_name(s)
  if type(s) ~= "string" then return nil end
  s = PE.trim(s)
  return PE.text_ok(s, M.NAME) and s or nil
end
-- a device's own address: six hex pairs, not all zero, not a group address (the first byte even)
function M.mac_ok(s)
  if type(s) ~= "string" then return nil end
  s = s:lower()
  if not s:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") or s == "00:00:00:00:00:00" then return nil end
  if tonumber(s:sub(1, 2), 16) % 2 == 1 then return nil end
  return s
end
-- a private (home network) IPv4 address in its one spelling (no leading zeros: "010" is 8 to some readers)
function M.addr_ok(s)
  if type(s) ~= "string" or not PE.private(s) then return nil end
  return s
end
-- an address the owner typed, against this box's own LAN (lan_ip, lan_mask: bits or dotted): not this
-- box's address, and inside its LAN not the network's own address or its broadcast address.
-- ip | nil, why ("addr", "self")
local function bits_of(mask)
  local n = tonumber(mask)
  if n then return (n >= 8 and n <= 32 and n == math.floor(n)) and n or nil end
  local a, b, c, d = tostring(mask or ""):match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then return nil end
  local v, bits = ((tonumber(a) * 256 + tonumber(b)) * 256 + tonumber(c)) * 256 + tonumber(d), 0
  for i = 31, 0, -1 do if v >= 2 ^ i then v = v - 2 ^ i; bits = bits + 1 else break end end
  return v == 0 and bits or nil
end
function M.lan_ok(ip, lan_ip, mask)
  ip = M.addr_ok(ip)
  if not ip then return nil, "addr" end
  if ip == lan_ip then return nil, "self" end
  local bits = bits_of(mask) or 24
  if lan_ip and bits <= 30 and PE.same_net(ip, lan_ip, bits) and not PE.host_in(ip, lan_ip, bits) then return nil, "addr" end
  return ip
end
local function id_ok(s) return type(s) == "string" and s:match("^%x%x%x%x%x%x%x%x$") ~= nil end
M.id_ok = id_ok

-- the MAC the kernel's neighbour table holds for ip (/proc/net/arp: "IP HW type Flags HW address Mask
-- Device", flags 0x2 = complete), or nil
function M.arp_mac(ip, text)
  if not M.addr_ok(ip) then return nil end
  text = text or sys.readf("/proc/net/arp") or ""
  for line in tostring(text):gmatch("[^\n]+") do
    local a, flags, mac = line:match("^(%S+)%s+%S+%s+(%S+)%s+(%S+)")
    if a == ip and flags and tonumber(flags) and tonumber(flags) % 4 >= 2 then return M.mac_ok(mac) end
  end
  return nil
end

-- the `config ap` sections as settings.lua parses them -> the access points, checked one by one
function M.read_aps(secs)
  local out, ids, macs, addrs = {}, {}, {}, {}
  for _, s in ipairs(secs or {}) do
    local o = type(s) == "table" and s.type == "ap" and type(s.o) == "table" and s.o or nil
    if o and #out < M.MAX then
      local id, name = type(o.id) == "string" and o.id:lower() or nil, M.check_name(o.name)
      local mac, addr = M.mac_ok(o.mac), M.addr_ok(o.address)
      if id_ok(id) and name and (mac or addr) and not ids[id] and not (mac and macs[mac]) and not (not mac and addrs[addr]) then
        ids[id] = true
        if mac then macs[mac] = true else addrs[addr] = true end
        local e = { id = id, name = name, mac = mac, address = addr, source = (o.source == "ubus" or o.source == "lookout") and o.source or "none" }
        if e.source == "lookout" then
          local port = tonumber(o.port)
          e.transport = o.transport == "ssh" and "ssh" or "http"
          e.port = port and port >= 1 and port <= 65535 and port == math.floor(port) and port or (e.transport == "ssh" and 22 or 8080)
        elseif e.source == "ubus" then
          local port = tonumber(o.port)
          -- (transport 'ssh': its own report over SSH, aplink.lua; port is then its SSH port)
          e.transport = o.transport == "ssh" and "ssh" or "http"
          e.user = e.transport == "http" and (type(o.user) == "string" and o.user:match("^[a-z][a-z0-9_]*$") and #o.user <= 32 and o.user ~= "root" and o.user or "lookout") or nil
          e.port = port and port >= 1 and port <= 65535 and port == math.floor(port) and port or (e.transport == "ssh" and 22 or 80)
        end
        out[#out + 1] = e
      end
    end
  end
  return out
end

------------------------------------------------------------------ the ping round
-- one ping each, all at once, in the background; the answers land in `out` when all are done:
--   ## <ip>\n<what ping printed>\n## <ip>\n...
function M.ping_cmd(list, out)
  if type(list) ~= "table" or #list == 0 or #list > M.MAX + M.MAX_OTHERS then return nil end
  for _, ip in ipairs(list) do if not M.addr_ok(ip) then return nil end end
  if type(out) ~= "string" or out:find("[^%w%._/%-]") then return nil end
  local ips = table.concat(list, " ")
  return "(o=" .. out .. "; for i in " .. ips .. "; do ping -c 1 -W 1 $i > $o.$i 2>&1 & done; wait; " ..
         "for i in " .. ips .. "; do echo \"## $i\"; cat $o.$i; rm -f $o.$i; done > $o.tmp; mv $o.tmp $o) </dev/null >/dev/null 2>&1 &"
end

-- busybox: "64 bytes from 10.0.0.2: seq=0 ttl=64 time=0.512 ms"; iputils: "... icmp_seq=1 ttl=64 time=0.512 ms"
function M.parse_ping(text)
  local out, cur = {}, nil
  for line in tostring(text or ""):gmatch("[^\r\n]+") do
    local ip = line:match("^## (%S+)$")
    if ip then cur = M.addr_ok(ip); if cur and out[cur] == nil then out[cur] = false end
    elseif cur and out[cur] == false then
      local ms = tonumber(line:match("time[=<]([%d%.]+) ?ms"))
      if ms and line:match("bytes from") then out[cur] = ms end
    end
  end
  return out
end

------------------------------------------------------------------ one target's schedule
local function fmt_dur(s)
  s = math.max(0, math.floor(s))
  if s < 90 then return "a minute" end
  if s < 5400 then return math.floor(s / 60 + 0.5) .. " min" end
  if s < 129600 then return math.floor(s / 3600 + 0.5) .. " h" end
  return math.floor(s / 86400 + 0.5) .. " d"
end
M.fmt_dur = fmt_dur

-- now: the uptime clock. (One answering is asked at the watched pace as soon as someone opens the dashboard.)
function M.due(a, now, live)
  return a.next == nil or now >= a.next or (live and a.state == "ok" and a.ok_m ~= nil and now - a.ok_m >= M.EVERY)
end

-- an answer (ms, a number) or a miss (false) for one target at uptime `now` (wall: the clock, for
-- last_ok and since); returns the event text when it changed between answering and not answering
function M.answer(a, now, ms, live, name, wall)
  wall = wall or now
  if ms then
    a.fails, a.latency, a.last_ok, a.ok_m = 0, ms, wall, now
    if a.state == "down" then
      a.oks = (a.oks or 0) + 1
      if a.oks < M.UP_AFTER then a.next = now + M.RETRY; return nil end
      local since, ever = a.down_m, a.ever
      a.state, a.why, a.down_since, a.down_m, a.oks, a.ever = "ok", nil, nil, nil, 0, true
      a.next = now + (live and M.EVERY or M.IDLE)
      -- (only one that answered before it went: not the first answers after it was added or found)
      if ever and since then return name .. " is back after " .. fmt_dur(now - since) .. "." end
      return nil
    end
    a.state, a.why, a.oks, a.ever = "ok", nil, 0, true
    a.next = now + (live and M.EVERY or M.IDLE)
    return nil
  end
  a.oks = 0
  a.fails = (a.fails or 0) + 1
  a.latency = nil
  if a.fails == 1 then a.first_miss, a.first_miss_m = wall, now end
  if a.fails < M.DOWN_AFTER then a.next = now + M.RETRY; return nil end
  a.next = now + (M.BACKOFF[a.fails - M.DOWN_AFTER + 1] or M.SLOWEST)
  if a.state ~= "down" then
    local was = a.state
    a.state, a.why, a.down_since, a.down_m = "down", "no_answer", a.first_miss or wall, a.first_miss_m or now
    if was == "ok" then return name .. " stopped answering." end
  else a.why = "no_answer" end   -- (it has an address now: a miss is no answer)
  return nil
end

-- an event, at most EVENTS_HOUR a target an hour
-- a router-mode lookout's events are the other lookouts' kind, not an access point's
local function ekind(x) return x.kind == "router" and "lookout" or "ap" end
local function label(x) return (x.kind == "ap" and "Access point " or "Router ") .. (x.name or "?") end
M.label = label
-- At the cap, one closing line, and nothing more for that hour; when the hour is over, the line
-- that makes the last one true again (unmute), so Logs never contradict the state.
local function emit(a, now, text)
  if not text then return end
  if a.muted then return end
  local keep = {}
  for _, x in ipairs(a.evs or {}) do if now - x < 3600 then keep[#keep + 1] = x end end
  a.evs = keep
  if #keep >= M.EVENTS_HOUR then
    a.muted = now + 3600
    event("router", ekind(a), label(a) .. " keeps dropping; its changes are not logged for the rest of this hour.")
    return
  end
  keep[#keep + 1] = now
  a.logged = a.state
  event("router", ekind(a), text)
end
local function unmute(a, now)
  if not (a.muted and now >= a.muted) then return end
  a.muted, a.evs = nil, {}
  if a.state ~= a.logged and (a.state == "ok" or a.state == "down") then
    a.evs[1], a.logged = now, a.state
    event("router", ekind(a), label(a) .. (a.state == "down" and " is not answering." or " is answering again."))
  end
end

------------------------------------------------------------------ addresses
local function lease_map()
  local m = {}
  if not leases_fn then return m end
  local ok, l = pcall(leases_fn)
  for _, h in ipairs(ok and type(l) == "table" and l or {}) do
    if type(h) == "table" and h.mac and h.ip and M.addr_ok(h.ip) then m[tostring(h.mac):lower()] = h.ip end
  end
  return m
end

-- where a target is now: ip, how it was found ("neigh", "lease", "last", "set") | nil. With a MAC:
-- that MAC's address, and an address another MAC holds now is not it; without: the address.
function M.where(ap, a, ctx)
  local mac2ip, ip2mac = ctx.mac2ip or {}, ctx.ip2mac or {}
  local function free(ip) local m = ip and ip2mac[ip]; return ip and (not m or m == ap.mac) end
  if ap.mac then
    local ip = mac2ip[ap.mac]
    if ip and M.addr_ok(ip) then return ip, "neigh" end
    ip = ctx.leases and ctx.leases[ap.mac]
    if ip and free(ip) then return ip, "lease" end
    if a and a.ip and free(a.ip) then return a.ip, "last" end
    if ap.address and free(ap.address) then return ap.address, "set" end
    return nil
  end
  return ap.address, "set"
end

------------------------------------------------------------------ the collector's side
local function run_state(key)
  local a = st.aps[key]
  if not a then a = { state = "unknown", fails = 0 }; st.aps[key] = a end
  return a
end
local function mono()
  local ok, v = pcall(mono_fn)
  return ok and tonumber(v) or sys.now()
end

function M.reload()
  if not on then return end
  local ok, secs = pcall(settings_fn)
  if not ok or type(secs) ~= "table" then return end   -- keep what was there
  st.conf = M.read_aps(secs)
  local keep = {}
  for _, ap in ipairs(st.conf) do
    keep[ap.id] = true; run_state(ap.id)
    if ap.mac then st.latch[ap.id] = nil end
  end
  for id in pairs(st.aps) do if not id:match("^lk:") and not keep[id] then st.aps[id] = nil end end
  for id in pairs(st.latch) do if not keep[id] then st.latch[id] = nil end end
end

local function lookout_addr(p) return type(p) == "table" and type(p.url) == "string" and p.url:match("^http://([%d%.]+):") or nil end
local function mac_of(ap) return ap.mac or st.latch[ap.id] end

-- what is pinged: the named access points, then each confirmed lookout that is not one of them
local function targets(lookouts, ip2mac)
  local out, byaddr, bymac = {}, {}, {}
  for _, ap in ipairs(st.conf) do
    local m = mac_of(ap)
    out[#out + 1] = { key = ap.id, name = ap.name, kind = "ap", mac = m, address = ap.address, ap = ap }
    if m then bymac[m] = true end
    local a = st.aps[ap.id]
    if a and a.addr then byaddr[a.addr] = true end
    if not m and ap.address then byaddr[ap.address] = true end
  end
  -- (the ones merge lists: the first LK_MAX confirmed; one at a named access point is pinged as that)
  local n = 0
  for _, p in ipairs(lookouts or {}) do
    if p.confirmed then
      n = n + 1
      if n > M.LK_MAX then break end
      local ip = lookout_addr(p)
      if ip and M.addr_ok(ip) and not byaddr[ip] and not (ip2mac[ip] and bymac[ip2mac[ip]]) then
        out[#out + 1] = { key = "lk:" .. p.id, name = p.name, kind = p.mode == "ap" and "ap" or "router", address = ip, lookout = p }
      end
    end
  end
  return out
end

-- the first answer from a MAC-less access point's address that the neighbour table names: that MAC is it
local function latch(x, ip)
  local holder = (LL and LL.ip2mac or {})[ip]
  if not (x.ap and not mac_of(x.ap) and M.mac_ok(holder)) then return end
  -- (another access point's MAC: two entries for one box, one of them hidden and never removable)
  for _, ap in ipairs(st.conf) do if ap.id ~= x.ap.id and mac_of(ap) == holder then return end end
  st.latch[x.ap.id] = holder
  st.unsaved[x.ap.id] = holder
end
local function save_latched()
  for id, mac in pairs(st.unsaved) do
    local ok, done = pcall(save_fn, id, mac)
    if not ok or done then st.unsaved[id] = nil end   -- (an error is not retried; the lock held is)
  end
end

local function finish_round(t, now, live)
  local r = st.round
  local out = r.file
  local s = sys.stat(out)
  local got
  if not s then
    if now - r.m <= M.ROUND_S then return end
    -- given up: every one asked counts as a miss (ping itself hung, or the shell never ran)
    sys.remove(out .. ".tmp"); got = {}
  else
    got = (s.size or 0) <= 65536 and M.parse_ping(sys.readf(out)) or {}
    sys.remove(out)
  end
  st.round = nil
  local ip2mac = LL and LL.ip2mac or {}
  for _, x in ipairs(r.list) do
    local a = st.aps[x.key]
    if a then
      local ms, ip = got[x.ip], x.ip
      -- the address now belongs to another device: that answer is not this access point's
      local holder, mine = ip2mac[ip], x.ap and mac_of(x.ap)
      if ms and mine and holder and holder ~= mine then ms = false; a.ip = nil end
      if ms then a.ip = ip; latch(x, ip) end
      emit(a, now, M.answer(a, now, ms or false, live, label(x), t))
    end
  end
end

function M.tick(t, live, lookouts)
  if not on then return end
  local now = mono()
  if not st.start then st.start = now end
  if st.round then finish_round(t, now, live); if st.round then return end end
  local ip2mac = LL.ip2mac or {}
  local list = targets(lookouts, ip2mac)
  st.targets = list
  save_latched()
  -- the confirmed lookouts that are no longer targets leave their state behind
  local tk = {}
  for _, x in ipairs(list) do tk[x.key] = true end
  for key in pairs(st.aps) do if key:match("^lk:") and not tk[key] then st.aps[key] = nil end end
  if #list > 0 then
    local ctx = { mac2ip = LL.mac2ip, ip2mac = ip2mac }
    local need_leases = false
    for _, x in ipairs(list) do if x.mac and not (LL.mac2ip or {})[x.mac] then need_leases = true end end
    if need_leases and (not st.leases_m or now - st.leases_m >= 30) then st.leases, st.leases_m = lease_map(), now end
    ctx.leases = st.leases
    local ips, asked, seen = {}, {}, {}
    for _, x in ipairs(list) do
      local a = run_state(x.key)
      a.name, a.kind = x.name, x.kind
      unmute(a, now)
      local ip, how = M.where(x, a, ctx)
      a.addr, a.how = ip, how
      if not ip then
        -- (not found for NOADDR_S since start, or since its last answer)
        if a.state ~= "down" and now - math.max(st.start, a.ok_m or 0) >= M.NOADDR_S then
          local was = a.state
          a.state, a.why, a.latency, a.oks = "down", "no_address", nil, 0
          a.down_since, a.down_m = a.down_since or t, a.down_m or now
          if was == "ok" then emit(a, now, label(x) .. " stopped answering.") end
        end
      elseif M.due(a, now, live) and not seen[ip] then
        seen[ip] = true
        asked[#asked + 1] = { key = x.key, ip = ip, ap = x.ap, name = x.name, kind = x.kind }; ips[#ips + 1] = ip
      end
    end
    if #ips > 0 then
      -- a numbered file each round: the late answer of a round given up never reads as a new one's
      st.n = st.n + 1
      for k = 1, 2 do local old = RUN .. "/aps.ping." .. (st.n - k); sys.remove(old); sys.remove(old .. ".tmp") end
      local out = RUN .. "/aps.ping." .. st.n
      local cmd = M.ping_cmd(ips, out)
      if cmd then
        sys.remove(out)
        st.round = { m = now, file = out, list = asked }
        exec(cmd)
      end
    end
  end
  -- the banner's since: when the set of those not answering last grew (one coming back keeps it,
  -- so a dismissed banner stays dismissed)
  -- (one that was down within BANNER_GAP and comes back to the set does not count as new: a
  -- dismissed banner stays dismissed while the same box keeps flapping)
  local set, grew, any = {}, false, false
  for key, a in pairs(st.aps) do
    if a.state == "down" then
      set[key] = true; any = true
      if not (st.bset or {})[key] and not (st.bleft[key] and now - st.bleft[key] < M.BANNER_GAP) then grew = true end
    end
  end
  for key in pairs(st.bset or {}) do if not set[key] then st.bleft[key] = now end end
  for key, m in pairs(st.bleft) do if set[key] or now - m >= M.BANNER_GAP then st.bleft[key] = nil end end
  if grew or (any and not st.bsince) then st.bsince = math.floor(t) end
  if not any and not next(st.bleft) then st.bsince = nil end
  st.bset = set
end

-- the named access points a confirmed lookout stands for (merge makes them one node: the lookout)
local function folded(lookouts)
  local ip2mac, out, nlk = LL and LL.ip2mac or {}, {}, 0
  for _, p in ipairs(lookouts or {}) do
    if p.confirmed then
      nlk = nlk + 1
      if nlk > M.LK_MAX then break end
      local ip = lookout_addr(p)
      local mac = ip and ip2mac[ip]
      for _, ap in ipairs(st.conf) do
        local m, a = mac_of(ap), st.aps[ap.id] or {}
        if (m and m == mac) or (ip and (a.addr == ip or (not m and ap.address == ip))) then out[ap.id] = true end
      end
    end
  end
  return out
end

-- how this router reads it now: the settings' transport, or ssh once the box's key is pinned
-- (<pass_dir>/ap-<id>.hostkey): it proved the setup command's secret while still read over HTTP
-- (ap-poll.lua tries the link beside the HTTP way until then), and Check writes it down later
local function transport_of(ap)
  if ap.transport == "ssh" or not ap.transport then return ap.transport end
  local p = ((cfg and cfg.ap_pass_dir) or "/etc/lookout"):gsub("/+$", "")
  return sys.stat(p .. "/ap-" .. ap.id .. ".hostkey") and "ssh" or ap.transport
end
M.transport_of = transport_of

-- the access points set up to share their station lists (apfeed.lua asks them): with a MAC (the
-- address is checked against it before anything signed is sent); over ubus not one a lookout
-- stands for, over lookout's own feed always (that lookout is the one asked)
function M.ubus_list(lookouts)
  if not on then return {} end
  local f, out = folded(lookouts), {}
  for _, ap in ipairs(st.conf) do
    local a = st.aps[ap.id] or {}
    if ap.mac and (ap.source == "lookout" or (ap.source == "ubus" and not f[ap.id])) then
      local tr = transport_of(ap)
      local moved = tr == "ssh" and ap.transport ~= "ssh"   -- (pinned, settings still HTTP: SSH's port)
      out[#out + 1] = { id = ap.id, name = ap.name, mac = ap.mac, addr = a.addr, how = a.how, dev = (LL.mac2dev or {})[ap.mac],
                        user = tr ~= "ssh" and ap.user or nil, port = not moved and ap.port or nil,
                        via = ap.source == "lookout" and "lookout" or "ubus", transport = tr }
    end
  end
  return out
end

------------------------------------------------------------------ the state document
-- A connected access point's state: what its poll says when that says more than the ping
-- (feed = apfeed.node(): ok | stale | down | auth | unsupported | https_only | moved | invalid | setup
-- | wrong_key | no_ssh: the SSH link's, aplink.lua)
function M.ubus_state(ping, feed)
  local f = feed and feed.state
  if not f then return ping end
  if f == "ok" or f == "auth" or f == "unsupported" or f == "https_only" or f == "moved" or f == "invalid" or f == "setup" or f == "old" or f == "newer"
     or f == "wrong_key" or f == "no_ssh" then return f end
  -- (no answer over HTTP: not answering pings either is down; answering them with its last list
  -- kept, that list is old; with none, its admin page is not answering: unsupported)
  if ping == "down" then return "down" end
  if f == "down" then return "unsupported" end
  return "stale"
end
local FEED = { "last_poll", "checked", "uptime_s", "load1", "mem_total_bytes", "mem_avail_bytes", "firmware", "stations", "radios", "ports",
               "flash_total_kb", "flash_avail_kb", "target", "rootfs_type", "os_version", "live" }
-- a node's state and fields from its shared device list (feed = apfeed.node())
local function apply_feed(n, f, ping)
  n.state = M.ubus_state(ping, f)
  -- (stale for this router's sake, not the access point's: why says which)
  if n.state ~= "down" then n.why = n.state == "stale" and f.code or nil end
  for _, k in ipairs(FEED) do n[k] = f[k] end
  n.model = f.model or n.model
  if f.last_ok and (not n.last_ok or f.last_ok > n.last_ok) then n.last_ok = f.last_ok end
end

-- the uplink a repeater hangs off, by its MAC. A WDS station is listed under its radio's MAC, which
-- on most OpenWrt devices is the LAN MAC with the locally administered bit set or the last octet
-- a few higher (vendors differ; not checked on hardware): the same MAC first, then the one
-- uplink that close to it
local function hexmac(m)
  local o = {}
  for h in tostring(m):gmatch("%x%x") do o[#o + 1] = tonumber(h, 16) end
  return #o == 6 and o or nil
end
function M.near_mac(a, b)
  local x, y = hexmac(a), hexmac(b)
  if not x or not y then return false end
  if x[1] - x[1] % 4 ~= y[1] - y[1] % 4 or x[1] % 2 ~= y[1] % 2 then return false end   -- bit 0x02 may differ
  for i = 2, 5 do if x[i] ~= y[i] then return false end end
  return math.abs(x[6] - y[6]) <= 8
end
local function uplink_of(mac, ups)
  if not mac or not ups then return nil end
  if ups[mac] then return ups[mac] end
  local hit
  for m, u in pairs(ups) do
    if M.near_mac(mac, m) then
      if hit then return nil end   -- (two close ones: neither is taken)
      hit = u
    end
  end
  return hit
end

-- self: this box's node; aps: { ap + run state }; lookouts: peers.list(); ctx = { t, ip2mac, runs = { key -> run state },
-- feed = function(id) -> apfeed.node() | nil, uplinks = { [mac] = { node, band, signal_dbm } } }
function M.merge(self, aps, lookouts, ctx)
  local ip2mac, runs = ctx.ip2mac or {}, ctx.runs or {}
  local out = { self }
  local used, nlk = {}, 0
  for _, p in ipairs(lookouts or {}) do
    if p.confirmed then nlk = nlk + 1 end
    -- (the first LK_MAX: room is kept for the access points named; the same ones are pinged)
    if p.confirmed and nlk <= M.LK_MAX then
      local ip = lookout_addr(p)
      local mac = ip and ip2mac[ip] or nil
      local n = { id = p.id, kind = p.mode == "ap" and "ap" or "router", name = p.name, model = p.model, mac = mac, ip4 = ip, source = "lookout", via = "ping" }
      local r = runs["lk:" .. p.id]
      if r and r.state ~= "unknown" then
        n.state, n.why, n.last_ok, n.latency_ms = r.state, r.why, r.last_ok, r.latency_ms
      else
        -- not pinged yet: what peers.lua heard
        n.state, n.last_ok = (ctx.t - (p.last_seen or 0) <= PE.QUIET) and "ok" or "down", p.last_seen
        if n.state == "down" then n.why = "no_answer" end
      end
      -- the owner named it as an access point too: one node, the owner's name for it
      for _, ap in ipairs(aps) do
        if not used[ap.id] and ((ap.mac and ap.mac == mac) or (ip and (ap.ip4 == ip or (not ap.mac and ap.address == ip)))) then
          used[ap.id] = true
          n.name, n.ap_id, n.kind = ap.name, ap.id, "ap"
          if ap.state ~= "unknown" then n.state, n.why, n.latency_ms = ap.state, ap.why, ap.latency_ms end
          if ap.last_ok and (not n.last_ok or ap.last_ok > n.last_ok) then n.last_ok = ap.last_ok end
          n.mac = n.mac or ap.mac
          -- (that lookout shares its devices with this router: the feed's state and fields)
          if ap.source == "lookout" then
            n.via, n.transport = "lookout", transport_of(ap) or "http"
            local f = ctx.feed and ctx.feed(ap.id)
            if f then apply_feed(n, f, n.state) end
          end
        end
      end
      out[#out + 1] = n
    end
  end
  for _, ap in ipairs(aps) do
    if not used[ap.id] and #out <= M.MAX_OTHERS then
      -- (no MAC: none is filled in from the address, which may be another device's by now)
      local n = { id = ap.id, ap_id = ap.id, kind = "ap", name = ap.name, mac = ap.mac, ip4 = ap.ip4,
                  source = "manual", via = "ping", state = ap.state, last_ok = ap.last_ok, latency_ms = ap.latency_ms, why = ap.why }
      if ap.source == "ubus" or ap.source == "lookout" then
        n.source, n.via = ap.source == "lookout" and "feed" or "ubus", ap.source == "lookout" and "lookout" or "ubus"
        -- (how the link travels: ssh, private and the box's key checked; http, readable on the LAN)
        n.transport = transport_of(ap) or "http"
        local f = ctx.feed and ctx.feed(ap.id)
        if f then apply_feed(n, f, ap.state) end
      end
      out[#out + 1] = n
    end
  end
  -- a repeater's Wi-Fi link to the access point it hangs off (a WDS station there)
  for _, n in ipairs(out) do
    local u = uplink_of(n.mac, ctx.uplinks)
    if u and u.node ~= n.id then n.uplink = { node = u.node, band = u.band, signal_dbm = u.signal_dbm } end
  end
  return out
end

local function r1(x) return x and math.floor(x * 10 + 0.5) / 10 or nil end

function M.list(t, lookouts)
  if not on then return nil end
  local aps = {}
  for _, ap in ipairs(st.conf) do
    local a = st.aps[ap.id] or {}
    aps[#aps + 1] = { id = ap.id, name = ap.name, mac = mac_of(ap), address = ap.address, ip4 = a.addr, state = a.state or "unknown", source = ap.source, transport = ap.transport,
                      why = a.why, last_ok = a.last_ok and math.floor(a.last_ok) or nil, latency_ms = r1(a.latency) }
  end
  local any = #aps > 0
  for _, p in ipairs(lookouts or {}) do if p.confirmed then any = true end end
  if not any then return nil end
  local runs = {}
  for key, a in pairs(st.aps) do
    if key:match("^lk:") then runs[key] = { state = a.state or "unknown", why = a.why, last_ok = a.last_ok and math.floor(a.last_ok) or nil, latency_ms = r1(a.latency) } end
  end
  local b = LL.board or {}
  local self = { id = "self", kind = cfg.topology == "ap" and "ap" or "router", name = b.hostname or b.model or (cfg.topology == "ap" and "Access point" or "Router"),
                 model = b.model, ip4 = cfg.lan_ip, self = true, source = "self", state = "ok", last_ok = math.floor(t) }
  -- (whether it can read the access points over a private link: dropbear's client and key tool)
  local AL = require "lookout.aplink"
  if st.ssh == nil or (st.ssh_at or 0) + 300 < t then st.ssh, st.ssh_at = sys.stat(AL.DBCLIENT) ~= nil and sys.stat(AL.KEYGEN) ~= nil and AL.client_ok(sys.run(AL.DBCLIENT .. " -V 2>&1")), t end
  if st.ssh then self.ssh = true end
  local F = require "lookout.apfeed"
  return M.merge(self, aps, lookouts, { t = t, ip2mac = LL.ip2mac, runs = runs, feed = function(id) return F.node(id, t) end, uplinks = F.uplinks() })
end

-- A box has more MACs than the one it is named by: a port or interface each, a radio each (often
-- the named MAC plus or minus a few). This router sees them when the box talks from them (an IPv6
-- address of its WAN port, a DHCP request), and they must not show as unknown devices. One is
-- taken as the box's own only on evidence:
--   - the box says so: a BSSID of one of its radios (its answer), a MAC a feeder lists as its own;
--   - next to the named MAC (near_mac, at most SIB_NEAR apart), not a Wi-Fi station of anyone and
--     not named by the owner, and: the box's own address, or the box's own host name (its answer),
--     or no IPv4 address on this router at all (no lease, no neighbour entry: only a box's second
--     interface talks like that), or right next to it (at most SIB_WEAK apart) with no host name and
--     no name it announces on the network (a box's WAN port takes a lease of its own like that:
--     the owner's second MAC at .11).
-- A device next to it with an address and a name of its own stays a device.
M.SIB_NEAR = 4
M.SIB_WEAK = 2
local sibs = {}   -- mac -> node id: the ones folded, so their offline entries go too
function M.sibling(d, n, o)
  if type(d) ~= "table" or type(d.mac) ~= "string" or not n.mac or d.mac == n.mac then return false end
  o = o or {}
  if (o.bss and o.bss[d.mac]) or (o.macs and o.macs[d.mac]) then return true end
  local x, y = hexmac(d.mac), hexmac(n.mac)
  if not x or not y or not M.near_mac(d.mac, n.mac) or math.abs(x[6] - y[6]) > M.SIB_NEAR then return false end
  local k = type(d.link) == "table" and d.link or {}
  if k.type == "wifi" or d.name then return false end
  if d.ip4 and n.ip4 and d.ip4 == n.ip4 then return true end
  if d.host and o.host and tostring(d.host):lower() == tostring(o.host):lower() then return true end
  if d.host ~= nil then return false end
  return d.ip4 == nil or (math.abs(x[6] - y[6]) <= M.SIB_WEAK and d.mdns == nil)
end

-- Wired behind a box. A box that runs lookout lists the MACs its bridge hears behind each wired
-- port (feeder.ports_of), the port that leads to this router marked `uplink` and empty (a box that
-- reaches this router over Wi-Fi has no such port; one that did not find the way at all lists no
-- MACs, counts only).
M.HOLD_S = 900   -- s a wired device stays behind a box after the box's bridge stopped listing it
M.DEPTH = 3      -- levels of boxes the page draws under this router (a deeper box at the third)
local held = {}  -- mac -> { node, port, speed, at, via }: the last box that listed it, and when
function M.reset_held() held = {} end
-- mac -> { { key, port, speed, ok, cut } }: every box that lists it behind a port (once a box). ok:
-- that box's list is current (state ok); cut: the port has more MACs than it lists (feeder.MAX_PORT_MACS)
function M.claims(others)
  local out = {}
  for _, n in ipairs(others) do
    local key, mine = n.ap_id or n.id, {}
    for _, p in ipairs(type(n.ports) == "table" and n.ports or {}) do
      if type(p) == "table" and not p.uplink and type(p.macs) == "table" then
        local cut = (tonumber(p.n) or 0) > #p.macs
        for _, m in ipairs(p.macs) do
          if type(m) == "string" and not mine[m] then
            mine[m] = true
            out[m] = out[m] or {}
            out[m][#out[m] + 1] = { key = key, port = p.name, speed = p.speed_mbps, ok = n.state == "ok", cut = cut }
          end
        end
      end
    end
  end
  return out
end
-- the parents (n.parent): box Y is plugged into box X when X lists one of Y's MACs behind a port.
-- Only boxes whose list is current (state ok) count. Of several that list Y, the nearest one: the
-- one every other one lists too (A lists B and C, B lists C: C is B's). No single nearest one, two
-- that list each other, a ring: Y stays under this router. Returns { [key] = parent key }, also
-- what owner() walks. The page draws at most DEPTH levels; the parent stays the real one.
local function macs_of(n, own)
  local l, o = { n.mac }, own[n.ap_id or n.id] or {}
  for _, m in ipairs(n.macs or {}) do l[#l + 1] = m end
  for m in pairs(type(o.macs) == "table" and o.macs or {}) do l[#l + 1] = m end
  return l
end
function M.chain(others, claims, own)
  own = own or {}
  local keys, lists = {}, {}   -- lists[x][y]: box x lists one of box y's MACs (x ~= y), on port
  for _, n in ipairs(others) do keys[n.ap_id or n.id] = n end
  for _, n in ipairs(others) do
    local y = n.ap_id or n.id
    n.parent = nil
    for _, m in ipairs(macs_of(n, own)) do
      for _, c in ipairs(claims[m] or {}) do
        if c.key ~= y and keys[c.key] and c.ok then
          lists[c.key] = lists[c.key] or {}
          lists[c.key][y] = lists[c.key][y] or c.port
        end
      end
    end
  end
  local par = {}
  for _, n in ipairs(others) do
    local y, cs = n.ap_id or n.id, {}
    for x, l in pairs(lists) do if l[y] then cs[#cs + 1] = x end end
    local near
    for _, x in ipairs(cs) do
      local all = true
      for _, c in ipairs(cs) do if c ~= x and not (lists[c] and lists[c][x]) then all = false end end
      if all then
        if near then near = false else near = x end
      end
    end
    if near then par[y] = { node = near, port = lists[near][y] } end
  end
  -- a ring of parents is none
  local function ring(y)
    local seen, p = { [y] = true }, par[y]
    while p do
      if seen[p.node] then return true end
      seen[p.node] = true
      p = par[p.node]
    end
    return false
  end
  local up = {}
  for y, p in pairs(par) do if not ring(y) then up[y] = p.node end end
  for _, n in ipairs(others) do
    local y = n.ap_id or n.id
    if up[y] then n.parent = { node = up[y], port = par[y].port } end
  end
  return up
end
-- the box a wired device is behind: the one claimant, or of several the deepest one on one chain
-- (every other claimant is above it: a box plugged into a box hears the devices of the one below).
-- A claimant whose list is not current gives way to one whose list is; one whose port lists only
-- part of what it hears (cut) cannot say the device is not below another. Claimants on different
-- branches: none of them. up: chain()'s { key -> parent key }
function M.owner(cs, up)
  if not cs or #cs == 0 then return nil end
  local ok = {}
  for _, c in ipairs(cs) do if c.ok then ok[#ok + 1] = c end end
  if #ok > 0 then cs = ok end
  if #cs == 1 then return cs[1] end
  up = up or {}
  local function above(a, b)   -- a is an ancestor of b
    local k, i = up[b], 0
    while k and i < 16 do
      if k == a then return true end
      k, i = up[k], i + 1
    end
    return false
  end
  local deep
  for _, c in ipairs(cs) do
    local all = true
    for _, o in ipairs(cs) do
      if o.key ~= c.key and not above(o.key, c.key) and not (o.cut and not above(c.key, o.key)) then all = false end
    end
    if all then
      if deep then return nil end
      deep = c
    end
  end
  return deep
end

-- the access points leave the device list, by MAC (one known only by an address it was typed at
-- stays: the address may be another device's), with their other MACs (M.sibling; listed in the
-- node's macs), and the Wi-Fi station counts lose them too. own: { [ap id] = { bss = set, macs =
-- set, host } } (apfeed.own(): what each one's answer says about itself). A device on a feeder's
-- wired port (its ports[].macs) is wired behind that access point: link { type wired, node, port }.
function M.attach(doc, nodes, own)
  if type(nodes) ~= "table" then return doc end
  doc.nodes = nodes
  own = own or {}
  local macs, others = {}, {}
  for _, n in ipairs(nodes) do
    if not n.self and n.mac then macs[n.mac] = true; others[#others + 1] = n end
  end
  -- (a radio's BSSID from the document's radios too: the same answer, already checked)
  local bss = {}
  for _, r in ipairs(doc.radios or {}) do
    if r.node then
      for _, b in ipairs(r.bss or {}) do if b.bssid then bss[r.node] = bss[r.node] or {}; bss[r.node][b.bssid] = true end end
    end
  end
  local ev, listed = {}, {}
  for _, n in ipairs(others) do
    local key = n.ap_id or n.id
    local o, b = own[key] or {}, {}
    for m in pairs(o.bss or {}) do b[m] = true end
    for m in pairs(bss[key] or {}) do b[m] = true end
    ev[n.id] = { bss = b, macs = o.macs, host = o.host }
    listed[n.id] = true
  end
  local function sib_of(d)
    for _, n in ipairs(others) do if M.sibling(d, n, ev[n.id]) then return n end end
    return nil
  end
  -- the port of this router each box is heard on (before the boxes leave the list)
  local rport = {}
  for _, l in ipairs({ doc.devices or {}, doc.offline or {} }) do
    for _, d in ipairs(l) do
      local k = type(d.link) == "table" and d.link.type == "wired" and d.link.port or nil
      if k and macs[d.mac] then
        for _, n in ipairs(others) do if n.mac == d.mac then rport[n.ap_id or n.id] = k end end
      end
    end
  end
  local gone = {}
  local function fold(n, d)
    sibs[d.mac] = n.id
    n.macs = n.macs or {}
    if #n.macs < 16 then n.macs[#n.macs + 1] = d.mac end
  end
  local function keep(l, off)
    local o = {}
    for _, d in ipairs(l or {}) do
      if macs[d.mac] then
        if type(d.link) == "table" and d.link.type == "wifi" and d.link.ifname and not d.link.node then gone[d.link.ifname] = (gone[d.link.ifname] or 0) + 1 end
      else
        local n = sib_of(d)
        if not n and off and sibs[d.mac] then
          for _, x in ipairs(others) do if x.id == sibs[d.mac] then n = x end end
        end
        if n then fold(n, d) else o[#o + 1] = d end
      end
    end
    return o
  end
  doc.devices = keep(doc.devices)
  doc.offline = keep(doc.offline, true)
  for m, id in pairs(sibs) do if not listed[id] then sibs[m] = nil end end
  for _, n in ipairs(others) do if n.macs then table.sort(n.macs) end end
  -- a device cabled to a feeder's port: wired behind that access point (not the router's port it
  -- reaches the router through); the router's port rate is the access point's, not its own
  local claims = M.claims(others)
  local up = M.chain(others, claims, own)
  local at = tonumber(doc.ts)
  local keys = {}
  for _, n in ipairs(others) do keys[n.ap_id or n.id] = n end
  for _, d in ipairs(doc.devices) do
    local wifi = type(d.link) == "table" and d.link.type == "wifi"
    local b = not wifi and M.owner(claims[d.mac], up) or nil
    if b and at then
      held[d.mac] = { node = b.key, port = b.port, speed = b.speed, at = at, via = rport[b.key] }
    elseif not wifi and at and not claims[d.mac] then
      -- (no box lists it now: its bridge forgot a quiet device that this router still hears. Kept
      -- on that port for HOLD_S while the box still reports its ports and this router hears the
      -- device where it hears the box; a device heard on another port of this router has moved)
      local h, n = held[d.mac], nil
      n = h and keys[h.node]
      local mine = type(d.link) == "table" and d.link.type == "wired" and d.link.port or nil
      if h and n and type(n.ports) == "table" and #n.ports > 0 and at - h.at <= M.HOLD_S and at >= h.at and (mine == nil or h.via == nil or mine == h.via) then
        b = { key = h.node, port = h.port, speed = h.speed }
      end
    end
    if b then
      d.link = { type = "wired", node = b.key, port = b.port, speed_mbps = b.speed }
      if d.rate_src == "port" then d.down_bps, d.up_bps, d.rate_src = nil, nil, nil end
    end
  end
  if at then for m, h in pairs(held) do if not (at - h.at <= M.HOLD_S and at >= h.at and keys[h.node]) then held[m] = nil end end end
  for _, r in ipairs(doc.radios or {}) do
    for _, b in ipairs(not r.node and r.bss or {}) do
      if b.ifname and gone[b.ifname] and type(b.stations) == "number" then b.stations = math.max(0, b.stations - gone[b.ifname]) end
    end
  end
  return doc
end

-- the banner: one item for every target that does not answer
function M.health()
  if not on then return {} end
  local more = {}
  do local ok, h = pcall(function() return require("lookout.apfeed").health() end); if ok and type(h) == "table" then more = h end end
  local l, aps, routers = {}, 0, 0
  for _, a in pairs(st.aps) do
    if a.state == "down" then
      l[#l + 1] = a.name or "?"
      if a.kind == "router" then routers = routers + 1 else aps = aps + 1 end
    end
  end
  if #l == 0 then return more end
  table.sort(l)
  local text
  if #l == 1 then text = l[1] .. " is not answering."
  elseif #l <= 3 then text = table.concat(l, ", ", 1, #l - 1) .. " and " .. l[#l] .. " are not answering."
  else text = #l .. " " .. (routers == 0 and "access points" or aps == 0 and "routers" or "access points and routers") .. " are not answering." end
  local items = { { id = "ap_down", level = "warn", since = st.bsince, text = text,
                    fix = #l == 1 and "Check that it has power and is still connected to the network." or "Check that they have power and are still connected to the network." } }
  for _, x in ipairs(more) do items[#items + 1] = x end
  return items
end

function M.init(L, o)
  o = o or {}
  LL, cfg = L, L.cfg; RUN = cfg.run_dir
  st.aps, st.conf, st.latch, st.round, st.n, st.start, st.leases, st.leases_m, st.bset, st.bsince, st.targets = {}, {}, {}, nil, 0, nil, nil, nil, nil, nil, nil
  st.unsaved, st.bleft = {}, {}
  sibs = {}; held = {}
  on = not sys.replay and not cfg.oneshot
  if o.on ~= nil then on = o.on end
  exec = o.exec or sys.exec
  event = o.event or require("lookout.analytics.events").event
  settings_fn = o.settings or function()
    local S = require "lookout.settings"
    return S.sections(S.load(cfg.base), "ap")
  end
  leases_fn = o.leases or function() local h = L.probes and L.probes.hosts; return h and h:leases() or {} end
  mono_fn = o.mono or sys.mono
  -- (under the lock the ap actions take, so an Add in the same moment is never written over; the
  -- lock held: false, tried again next cycle)
  save_fn = o.save or function(id, mac)
    local got = M.locked(RUN, function()
      local S = require "lookout.settings"
      local s = S.load(cfg.base)
      local secs = S.sections(s, "ap")
      for _, x in ipairs(secs) do if M.mac_ok(x.o.mac) == mac then return true end end
      for _, x in ipairs(secs) do
        if type(x.o.id) == "string" and x.o.id:lower() == id and not M.mac_ok(x.o.mac) then
          local v = {}
          for k, val in pairs(x.o) do if type(k) == "string" and k:match("^[%w_]+$") and type(val) == "string" and not val:find("['\r\n]") then v[k] = val end end
          v.mac = mac
          S.put(s, "ap_" .. id, "ap", v, x.key, { "id", "name", "mac", "address", "source", "user", "port" })
          S.commit(s)
        end
      end
      return true
    end, 1)
    return got == true
  end
  if not on then return end
  if RUN then
    local ok, names = pcall(sys.ls, RUN)
    for _, n in ipairs(ok and names or {}) do if n:match("^aps%.ping") then sys.remove(RUN .. "/" .. n) end end
  end
  M.reload()
end

return M
