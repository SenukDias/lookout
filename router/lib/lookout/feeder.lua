-- feeder: lookout installed on an access point, sharing its devices with the main router (Round E).
-- The main router pulls; nothing here ever connects out. Two ways to be one:
--   * `option role 'feeder'` in `config lookout` (the command Settings › Access points gives): run()
--     below is the whole collector then. It reads radios, Wi-Fi stations, the bridge's table per
--     port and system figures, keeps a RAM ring of the last RING join/leave events, and writes
--     <run>/feed.json. No dashboard (api.lua answers every other op with 403 "feeder"), no
--     history, no sweeps, no names, no sync, no remote access, no other lookouts; nothing is
--     written to flash but the settings and the token's hash (pair()).
--   * an access point that runs lookout with its dashboard (access-point mode) and was paired from
--     its own Settings (op=feed_pair): lookoutd.lua runs the same step() each cycle.
-- api.lua answers `GET /api/x?op=feed&since=<seq>&boot=<id>` with `Authorization: Bearer <token>`
-- from that file (answer()), only to a caller inside one of this box's own private IPv4 networks
-- (caller_ok). The token is checked first: a request with the right one is always answered and
-- never counted; wrong ones are counted (fail()) and past FAIL_N in FAIL_S answered 429 without
-- writing anything. No lockout (a stranger could lock the real router out with one) and no sleep
-- (uhttpd has 8 CGI slots; a 128-bit token is not guessed by trying). The token is the main
-- router's (128 random bits, /etc/lookout/ap-<id>.token there); this box keeps only its SHA-256
-- (hash_path(), compared in constant time) and never logs either.
--
-- The answer: the radio facts document of the ubus path (aps.lua) as this box sees it, plus
--   { v = 1, t, up, st_up, now, boot, seq, seq_lo, node, radios, stations, ports, events }
--   up      this box's uptime when the document was made
--   st_up   this box's uptime when the stations were read (a failed read keeps the last ones;
--           the main router measures each device's speed between two of these)
--   now     this box's uptime when api.lua answered (the main router times everything by it: an
--           event `now - e.up` seconds before the answer, a station's times aged by `now - up`;
--           this box's wall clock is never used there)
--   boot    8 hex digits made at start: a new one means the ring started again
--   seq     the last event's number (0: none yet); seq_lo the oldest one still in the ring
--           (seq + 1 while it is empty). Asked `since` with the same boot, only later events come;
--           seq_lo > since + 1 tells the main router it missed some (it was away longer than the
--           ring lasts)
--   events  { { seq, mac, ev = "join" | "leave", up, band?, radio? } }, Wi-Fi only: a join at the
--           station's association time (up - connected_s, exact); a leave at the last time it
--           was heard. A station missing from one read only (a read that failed or came back
--           short) is not gone: it leaves when it is missing from MISS_N reads in a row. A
--           reassociation between two reads is a leave and a join.
--   ports   { { name, up, speed_mbps?, uplink?, n, macs } } the wired bridge ports: whether the
--           link is up, its speed, and the MACs the bridge has behind it (at most MAX_PORT_MACS;
--           n = how many). The port that leads to the main router is `uplink` and lists none;
--           with that port not found, none lists any (the main router would read them all as
--           wired behind this box).
--           A box with one wired port (a switch behind one CPU port: swconfig's eth0.1, or a
--           single LAN port) has nothing to tell from its bridge. On a swconfig switch the
--           switch's own address table says which port each MAC is on instead (switch_ports;
--           `swconfig dev <sw> get arl_table`, "Port N: MAC xx:..", checked only against the
--           ar8xxx driver's source, not on hardware yet), each port named from /etc/board.json
--           (lan1, wan) and its link from `swconfig dev <sw> port N get link`.
--
-- Public:
--   new(o) -> f            o = { boot } (tests)
--     f:step(x) -> doc     x = { t, up, stations, radios, ports, meta, devs, gwmac, board, sample }
--                          stations nil: the read failed, the stations stay as they were
--     f.dirty              something changed since the last write
--   answer(doc, ring, since, boot, now) -> document for one request (events after since; all of them for another boot)
--   write_due(dirty, t, last) -> bool              feed.json to be written now (t, last: wall clock)
--   ports_of(map, meta, devs, gwmac) -> ports      speed(s) -> Mbit/s
--   parse_arl(text) -> { [mac] = port }   parse_link(text) -> { up, speed }   switch_ports(o, gwmac) -> ports | nil
--                          o = { arl, links = { [port] = text }, cpu, nports, board = board.json text }
--   hash_path(cfg) code_ok(s) store(path, code, group) read_hash(path) check(auth, want)
--   wrong_box(o) -> nil | "setup" | "aps" | "wan"   lookout feeder <code> on what looks like a main router
--   nets(route_text) -> { { ip, bits } }           this box's own IPv4 networks (/proc/net/route)
--   caller_ok(ip, route_text) -> ip | nil          a caller inside one of them (::ffff: dropped)
--   fail(gate, now) -> over?, gate                 the count of wrong tokens (gate: the file's table)
--   caller_mac(run, arp_text) -> mac | nil         the MAC of the box that last read the feed
--   run(o)                                         the feeder role's main loop (lookoutd.lua)
local sys = require "lookout.sys"
local U = require "lookout.probes.putil"
local json = sys.json

local M = {}
M.RING = 256              -- join/leave events kept in RAM
M.MAX_STATIONS = 256
M.MAX_PORTS = 16
M.MAX_PORT_MACS = 64
M.FRESH_S = 30            -- api.lua: a feed.json older than this is a stopped collector (503)
M.WRITE_S = 10            -- feed.json is written when something changed, else at least this often
M.FAIL_N, M.FAIL_S = 20, 10   -- wrong tokens answered (and counted) in FAIL_S; past that 429, nothing written
M.REASSOC_S = 5           -- an association this much later than the one known is a new one
M.MISS_N = 2              -- reads in a row a station must be missing from to have left
M.DIFF_MAX = 1024         -- stations the ring follows (the document carries MAX_STATIONS of them)
M.TICK = 5                -- the feeder role reads its stations this often (s)

local floor = math.floor
local function n(v) return type(v) == "number" and v == v and v or nil end
local function r1(v) return v and floor(v * 10 + 0.5) / 10 or nil end

------------------------------------------------------------------ the document
-- the fields of a station that are shared (the wifi probe's stations(), aps.lua's set)
local STA = { "ifname", "radio", "ssid", "band", "channel", "signal", "signal_avg", "noise", "rx_bytes", "tx_bytes", "rx_packets",
              "tx_packets", "tx_retries", "tx_failed", "rx_rate", "tx_rate", "inactive_ms", "connected_s", "standard", "nss", "mcs",
              "width_mhz", "airtime_rx_us", "airtime_tx_us", "src", "mld", "assoc_link" }
local RADIO = { "id", "phy", "band", "channel", "freq_mhz", "width_mhz", "txpower_dbm", "noise_dbm", "standard", "busy_pct", "mesh" }

-- "1000F", "100H", 1000 -> 1000
function M.speed(s)
  local v = type(s) == "number" and s or tonumber(tostring(s or ""):match("^(%d+)"))
  if not v or v <= 0 or v > 400000 then return nil end
  return v
end

-- the bridge's table (hosts_fdb ports(): mac -> port, meta) and `network.device status` -> the wired ports
function M.ports_of(map, meta, devs, gwmac)
  meta, devs = type(meta) == "table" and meta or {}, type(devs) == "table" and devs or {}
  local wifi, by, names = meta.wifi or {}, {}, {}
  local function add(p)
    if type(p) == "string" and not by[p] and not wifi[p] then
      local d = type(devs[p]) == "table" and devs[p] or {}
      if d.devtype ~= "wlan" then by[p] = { name = p, macs = {}, n = 0 }; names[#names + 1] = p end
    end
  end
  for _, br in ipairs(meta.bridges or {}) do
    local d = type(devs[br]) == "table" and devs[br] or {}
    for _, p in ipairs(type(d["bridge-members"]) == "table" and d["bridge-members"] or {}) do add(p) end
  end
  for _, p in pairs(type(map) == "table" and map or {}) do add(p) end
  local up = gwmac and type(map) == "table" and map[gwmac] or nil
  table.sort(names)
  for mac, p in pairs(type(map) == "table" and map or {}) do
    local e = by[p]
    if e then e.n = e.n + 1; e.macs[#e.macs + 1] = mac end
  end
  local out = {}
  for _, p in ipairs(names) do
    if #out >= M.MAX_PORTS then break end
    local e, d = by[p], type(devs[p]) == "table" and devs[p] or {}
    table.sort(e.macs)
    while #e.macs > M.MAX_PORT_MACS do table.remove(e.macs) end
    local link = d.carrier
    if link == nil then link = d.up end
    -- (no port found to the main router: every MAC on its side would be listed behind one of
    -- these, the whole network wired behind this box. Links and speeds only, then)
    out[#out + 1] = { name = p, up = link == true, speed_mbps = (link == true) and M.speed(d.speed) or nil, n = e.n,
                      uplink = p == up or nil, macs = (up and p ~= up) and e.macs or {} }
  end
  -- (one wired port: everything wired is behind it, the main router too; it tells nothing)
  if #out <= 1 then return {} end
  return out
end

-- a swconfig switch's address table: "Port 2: MAC 00:11:22:33:44:55" (ar8xxx); tolerant of other
-- spacing and case, and of "MAC ... port N" orders. Multicast and all-zero MACs are left out.
function M.parse_arl(text)
  local out = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local l = line:lower()
    local mac = l:match("(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)")
    local port = tonumber(l:match("port%s*:?%s*(%d+)") or "")
    if mac and port and mac ~= "00:00:00:00:00:00" and tonumber(mac:sub(1, 2), 16) % 2 == 0 then out[mac] = port end
  end
  return out
end
-- `swconfig dev <sw> port N get link`: "port:1 link:up speed:1000baseT full-duplex ..."
function M.parse_link(text)
  local l = (text or ""):lower()
  local st = l:match("link:%s*(%a+)")
  if not st then return nil end
  return { up = st == "up", speed = st == "up" and tonumber(l:match("speed:%s*(%d+)") or "") or nil }
end
-- the switch's ports, as ports_of() lists a bridge's: named from board.json's switch (role lan
-- with its index: lan1.., wan), else "port N"; the CPU port left out
function M.switch_ports(o, gwmac)
  o = type(o) == "table" and o or {}
  local arl = M.parse_arl(o.arl)
  if not next(arl) then return nil end
  local names, cpu = {}, tonumber(o.cpu)
  local ok, b = pcall(json.parse, o.board or "")
  local sw = ok and type(b) == "table" and type(b.switch) == "table" and select(2, next(b.switch)) or nil
  for _, p in ipairs(type(sw) == "table" and type(sw.ports) == "table" and sw.ports or {}) do
    local n = type(p) == "table" and tonumber(p.num)
    if n and p.device then cpu = cpu or n
    elseif n and p.role == "lan" then names[n] = "lan" .. (tonumber(p.index) or n)
    elseif n and p.role == "wan" then names[n] = "wan" end
  end
  local function name(n) return names[n] or ("port" .. n) end
  local map, devs, members, seen = {}, {}, {}, {}
  local function add(n)
    if n ~= cpu and not seen[n] and (not next(names) or names[n]) then
      seen[n] = true
      members[#members + 1] = name(n)
      local lk = M.parse_link(type(o.links) == "table" and o.links[n] or nil) or {}
      devs[name(n)] = { carrier = lk.up, speed = lk.speed }
    end
  end
  for n in pairs(type(o.links) == "table" and o.links or {}) do if type(n) == "number" then add(n) end end
  for mac, n in pairs(arl) do add(n); if seen[n] then map[mac] = name(n) end end
  table.sort(members)
  devs.switch = { ["bridge-members"] = members }
  return M.ports_of(map, { bridges = { "switch" } }, devs, gwmac)
end

-- `network.device status` -> this box's own MACs (every interface's, sorted, at most MAX_OWN_MACS)
M.MAX_OWN_MACS = 16
function M.own_macs(devs)
  local seen, out = {}, {}
  for _, d in pairs(type(devs) == "table" and devs or {}) do
    local m = type(d) == "table" and U.mac(d.macaddr) or nil
    -- (unicast, not all zero: a tunnel or the loopback has none)
    if m and m ~= "00:00:00:00:00:00" and tonumber(m:sub(1, 2), 16) % 2 == 0 and not seen[m] then seen[m] = true; out[#out + 1] = m end
  end
  table.sort(out)
  while #out > M.MAX_OWN_MACS do table.remove(out) end
  return #out > 0 and out or nil
end

local F = {}
F.__index = F

function M.new(o)
  o = o or {}
  local boot = o.boot
  if not boot then
    local f = io.open("/dev/urandom", "rb")
    local r = f and f:read(4); if f then f:close() end
    boot = r and #r == 4 and r:gsub(".", function(c) return string.format("%02x", c:byte()) end) or string.format("%08x", floor(sys.now() * 1000) % 4294967296)
  end
  return setmetatable({ boot = boot, seq = 0, ring = {}, cur = {}, dirty = true }, F)
end

function F:push(e)
  self.seq = self.seq + 1
  e.seq = self.seq
  local r = self.ring
  r[#r + 1] = e
  while #r > M.RING do table.remove(r, 1) end
  self.dirty = true
end

-- the joins and leaves between the last step's stations and these (up: this box's uptime now)
function F:diff(stations, up)
  local cur, seen = self.cur, {}
  local macs = {}
  for mac in pairs(stations) do macs[#macs + 1] = mac end
  table.sort(macs)
  for _, mac in ipairs(macs) do
    local s = stations[mac]
    seen[mac] = true
    local assoc = (up and n(s.connected_s)) and r1(up - s.connected_s) or nil
    local heard = (up and n(s.inactive_ms)) and r1(up - s.inactive_ms / 1000) or up
    local c = cur[mac]
    if c and (c.radio ~= s.radio or (assoc and c.assoc and assoc > c.assoc + M.REASSOC_S)) then
      -- (associated again between two steps, or moved to another radio of this box)
      self:push({ mac = mac, ev = "leave", up = math.min(c.heard or up, assoc or up), band = c.band, radio = c.radio })
      c = nil
    end
    if not c then self:push({ mac = mac, ev = "join", up = assoc or up, band = s.band, radio = s.radio }) end
    cur[mac] = { assoc = assoc or (c and c.assoc), heard = heard, band = s.band, radio = s.radio }
  end
  local gone = {}
  for mac, c in pairs(cur) do
    if seen[mac] then c.miss = nil
    else
      c.miss = (c.miss or 0) + 1
      if c.miss >= M.MISS_N then gone[#gone + 1] = mac end
    end
  end
  table.sort(gone)
  for _, mac in ipairs(gone) do
    local c = cur[mac]
    self:push({ mac = mac, ev = "leave", up = c.heard or up, band = c.band, radio = c.radio })
    cur[mac] = nil
  end
end

-- one step: x = { t, up, stations, radios, ports, meta, devs, gwmac, board, sample }. stations nil:
-- this read failed; the stations and the ring stay as they were
function F:step(x)
  local up = n(x.up)
  local st = self.stations or {}
  if x.stations ~= nil then
    st = {}
    local all = type(x.stations) == "table" and x.stations or {}
    -- (the most recently heard first: the ring follows DIFF_MAX of them, the document MAX_STATIONS)
    local macs = {}
    for mac, s in pairs(all) do if type(mac) == "string" and type(s) == "table" then macs[#macs + 1] = mac end end
    table.sort(macs, function(a, b)
      local p, q = n(all[a].inactive_ms) or 1e12, n(all[b].inactive_ms) or 1e12
      if p ~= q then return p < q end
      return a < b
    end)
    local follow = {}
    for i = 1, math.min(#macs, M.DIFF_MAX) do
      local s, e = all[macs[i]], {}
      for _, k in ipairs(STA) do e[k] = s[k] end
      if s.wds or s.uplink then e.uplink = true end
      follow[macs[i]] = e
      if i <= M.MAX_STATIONS then st[macs[i]] = e end
    end
    self:diff(follow, up)
    self.stations, self.st_up = st, r1(up)
  end
  local radios = {}
  for _, r in ipairs(type(x.radios) == "table" and x.radios or {}) do
    if type(r) == "table" then
      local e = { bss = {} }
      for _, k in ipairs(RADIO) do e[k] = r[k] end
      for _, b in ipairs(type(r.bss) == "table" and r.bss or {}) do
        if type(b) == "table" then e.bss[#e.bss + 1] = { ifname = b.ifname, ssid = b.ssid, bssid = b.bssid } end
      end
      radios[#radios + 1] = e
    end
  end
  local b, s = type(x.board) == "table" and x.board or {}, type(x.sample) == "table" and x.sample or {}
  local rel = type(b.release) == "table" and b.release or {}
  local node = { hostname = b.hostname, model = b.model, board = b.board_name or b.board,
                 firmware = b.firmware or rel.description or rel.version, uptime_s = up and floor(up) or n(s.uptime),
                 load1 = n(s.load1), mem_total_bytes = n(s.mem_total), mem_avail_bytes = n(s.mem_avail) }
  local ports = x.ports_list or (x.ports ~= nil and M.ports_of(x.ports, x.meta, x.devs, x.gwmac)) or self.ports or {}
  self.ports = ports
  -- (its own interfaces' MACs: the main router shows none of them as a device)
  if type(x.devs) == "table" then self.macs = M.own_macs(x.devs) end
  node.macs = self.macs
  self.doc = { v = 1, t = floor(n(x.t) or sys.time()), up = r1(up), boot = self.boot, seq = self.seq, node = node,
               radios = radios, stations = st, ports = ports, st_up = self.st_up }
  return self.doc
end

-- what one request gets: everything but the ring, then the events after `since` (all of them
-- when the main router names another boot: this box started again since it last asked)
function M.answer(doc, ring, since, boot, now)
  local out = {}
  for k, v in pairs(doc or {}) do if k ~= "events" then out[k] = v end end
  -- (this box's uptime as it answers: the document can be WRITE_S old by now)
  now = n(now)
  if now and out.up and now >= out.up then out.now = r1(now) end
  ring = type(ring) == "table" and ring or {}
  since = (boot == out.boot) and tonumber(since) or 0
  local ev = {}
  for _, e in ipairs(ring) do if e.seq > since then ev[#ev + 1] = e end end
  out.events = ev
  out.seq_lo = ring[1] and ring[1].seq or ((out.seq or 0) + 1)
  return out
end

-- the file api.lua reads: the document and the ring
function F:file() return { doc = self.doc, ring = self.ring } end
-- feed.json is due: something changed, or WRITE_S passed on the wall clock either way (a clock
-- stepped back would otherwise leave the file dated ahead, and api.lua answers 503 until a change)
function M.write_due(dirty, t, last)
  return dirty and true or not last or math.abs(t - last) >= M.WRITE_S
end

------------------------------------------------------------------ the token
-- next to the dashboard's access key: /etc/lookout/feed.hash on a package install
function M.hash_path(cfg)
  local key = require("lookout.config").key_path(cfg or {})
  return (key:match("^(.*)/[^/]+$") or (cfg and cfg.data_dir) or ".") .. "/feed.hash"
end
function M.code_ok(s) return type(s) == "string" and #s == 64 and s:match("^%x+$") ~= nil end
-- `lookout feeder <code>` on the wrong box: nil when it may pair, else why it looks like a main
-- router (cli.lua says so and changes nothing without --force). o = { role, keep (an access point
-- with its own dashboard), setup (setup state), aps (its own `config ap` sections), seen
-- (config.topology_evidence at load: "router" when an internet link of its own is up) }
function M.wrong_box(o)
  if o.role == "feeder" or o.keep then return nil end
  if o.setup == "complete" then return "setup" end
  if (tonumber(o.aps) or 0) > 0 then return "aps" end
  if o.seen == "router" then return "wan" end
  return nil
end
-- the hash, readable by root and the web server's group (it checks the token), no one else
function M.store(path, code, group)
  if not M.code_ok(code) or type(path) ~= "string" or path:find("[^%w%._/%-]") then return nil, "code" end
  local dir = path:match("^(.*)/[^/]+$")
  if dir and not sys.stat(dir) then sys.exec("umask 077; mkdir -p '" .. dir .. "'") end
  if not sys.writef_private(path, code:lower() .. "\n") then return nil, "write" end
  if group and group:match("^[%w_%-]+$") then sys.exec("chgrp " .. group .. " '" .. path .. "' && chmod 640 '" .. path .. "'") end
  return true
end
function M.read_hash(path)
  local d = path and sys.readf(path)
  d = d and d:match("^%s*(%x+)%s*$")
  return M.code_ok(d) and d:lower() or nil
end
-- auth: the Authorization header; want: the stored hash. The token is 32 hex digits; only its
-- SHA-256 is compared, in constant time
function M.check(auth, want)
  if not M.code_ok(want) then return false end
  local tok = type(auth) == "string" and auth:match("^[Bb]earer%s+(%x+)%s*$")
  if not tok or #tok ~= 32 then return false end
  local SHA = require "lookout.sync.sha256"
  return SHA.equal(SHA.hex(tok:lower()), want)
end

------------------------------------------------------------------ who may ask, how often
local PE = require "lookout.peers"
local UCI = require "lookout.uci"
-- this box's own IPv4 networks: the routes with no gateway in /proc/net/route (host-byte-order hex),
-- loopback and the default route left out
local function hex4(h, le) return UCI.ip4_hex(h, le) end
local function mask_bits(h)
  if type(h) ~= "string" or #h ~= 8 or not h:match("^%x+$") then return nil end
  local bits = 0
  for i = 1, 7, 2 do
    local b = tonumber(h:sub(i, i + 1), 16)
    while b > 0 do bits = bits + (b % 2); b = math.floor(b / 2) end
  end
  return bits
end
function M.nets(text, le)
  local out = {}
  for line in (type(text) == "string" and text or ""):gmatch("[^\n]+") do
    local ifn, dest, gw, mask = line:match("^(%S+)%s+(%x+)%s+(%x+)%s+%x+%s+%d+%s+%d+%s+%d+%s+(%x+)")
    if ifn and ifn ~= "lo" and gw == "00000000" and dest ~= "00000000" then
      local ip, bits = hex4(dest, le), mask_bits(mask)
      if ip and bits and bits >= 8 and bits <= 32 then out[#out + 1] = { ip, bits } end
    end
    if #out >= 32 then break end
  end
  return out
end
-- a caller the feed may answer: a private IPv4 address (an IPv4-mapped IPv6 one as uhttpd gives it
-- on a dual-stack socket too) inside one of this box's own networks. Remote access arrives from
-- 127.0.0.1: never. -> the address, or nil
function M.caller_ok(ip, route_text)
  ip = type(ip) == "string" and ip:gsub("^::[fF][fF][fF][fF]:", "") or nil
  if not ip or not PE.private(ip) then return nil end
  for _, x in ipairs(M.nets(route_text)) do if PE.same_net(ip, x[1], x[2]) then return ip end end
  return nil
end
-- wrong tokens: gate = { w, n } (the file's table, or {}) -> over the cap?, gate. Only requests
-- whose token failed are counted; past FAIL_N in FAIL_S the caller writes nothing more until the
-- window is over (a flood costs no flash or RAM writes). A request with the right token never
-- reads it.
function M.fail(g, now)
  g = type(g) == "table" and g or {}
  if not n(g.w) or now - g.w >= M.FAIL_S or now < g.w then g.w, g.n = now, 0 end
  g.n = (n(g.n) or 0) + 1
  return g.n > M.FAIL_N, g
end
-- who read the feed last: { ip, t, dash? } from <run>/feed/seen.json (op=feed, api.lua) or
-- <run>/feed/ssh/seen.json (`lookout _feed` over the SSH link, written by its read-only user:
-- checked field by field), the newer of the two
M.SSH_SEEN = "/feed/ssh"
local function seen_one(p)
  local s = sys.loadjson(p, nil)
  if type(s) ~= "table" then return nil end
  local ip = type(s.ip) == "string" and s.ip:match("^%d+%.%d+%.%d+%.%d+$") or nil
  local t, d = tonumber(s.t), tonumber(s.dash)
  if not ip or not t then return nil end
  return { ip = ip, t = math.floor(t), dash = d and d >= 1 and d <= 65535 and math.floor(d) or nil }
end
function M.seen(run)
  local a, b = seen_one(run .. "/feed/seen.json"), seen_one(run .. M.SSH_SEEN .. "/seen.json")
  if a and b then return b.t > a.t and b or a end
  return a or b
end
-- the MAC of the box that last read the feed with the right token (M.seen): the main
-- router, so the port it is behind is the uplink even when the default route's gateway is not in
-- the neighbour table
function M.caller_mac(run, arp)
  local s = M.seen(run)
  local ip = s and s.ip
  if not ip then return nil end
  for line in (arp or sys.readf("/proc/net/arp") or ""):gmatch("[^\n]+") do
    local a, flags, mac = line:match("^(%S+)%s+%S+%s+(%S+)%s+(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)")
    if a == ip and tonumber(flags) and tonumber(flags) ~= 0 and mac ~= "00:00:00:00:00:00" then return mac:lower() end
  end
end

------------------------------------------------------------------ the feeder role
local function uptime() return sys.mono() end
-- the default route's gateway (/proc/net/route: host-byte-order hex), the main router on an access point
function M.default_gw(text, le)
  local r = require("lookout.uci").parse_proc_route(text or sys.readf("/proc/net/route") or "", le)
  return r and r.gateway or nil
end
-- the main router's MAC (its address from the settings or the route): which port leads to it
local function gw_mac(ip)
  if not ip then return nil end
  for line in (sys.readf("/proc/net/arp") or ""):gmatch("[^\n]+") do
    local a, flags, mac = line:match("^(%S+)%s+%S+%s+(%S+)%s+(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)")
    if a == ip and tonumber(flags) and tonumber(flags) ~= 0 then return mac:lower() end
  end
end
-- a swconfig switch's ports (switch_ports), when the box has one: nil otherwise. Asked at most
-- once a minute (each ask runs swconfig once per port, on the slowest boxes); the port count and
-- the CPU port once; a switch with no address table (no answer three times) is not asked again
local swdev, swn, swcpu, swlast, swat, swempty = nil, nil, nil, nil, -1e9, 0
local function sw_ports(gwmac)
  if swdev == false then return nil end
  if swdev == nil then
    swdev = (sys.sh("swconfig list 2>/dev/null") or ""):match("Found:%s*([%w_%-]+)") or false
    if not swdev then return nil end
    local help = sys.sh("swconfig dev " .. swdev .. " help 2>/dev/null") or ""
    swn, swcpu = tonumber(help:match("ports:%s*(%d+)") or ""), tonumber(help:match("cpu @ (%d+)") or "")
  end
  local t = sys.now()
  if t - swat < 60 then return swlast end
  swat = t
  local n, cpu = swn, swcpu
  local links = {}
  for i = 0, math.min((n or 0) - 1, 15) do if i ~= cpu then links[i] = sys.sh("swconfig dev " .. swdev .. " port " .. i .. " get link 2>/dev/null") end end
  local arl = sys.sh("swconfig dev " .. swdev .. " get arl_table 2>/dev/null") or ""
  if not arl:find("%S") then swempty = swempty + 1; if swempty >= 3 then swdev = false end else swempty = 0 end
  swlast = M.switch_ports({ arl = arl, links = links, cpu = cpu, board = sys.readf("/etc/board.json") }, gwmac)
  return swlast
end

-- this process's CPU time and its children's (the ubus and iw it runs), in clock ticks (100 a second)
local function cpu_ticks()
  local s = sys.readf("/proc/self/stat") or ""
  local rest = s:match("%) (.*)$")
  if not rest then return nil end
  local f = {}
  for x in rest:gmatch("%S+") do f[#f + 1] = x end
  -- (fields 14 to 17 of stat: utime stime cutime cstime; rest starts at field 3)
  local u, k, cu, ck = tonumber(f[12]), tonumber(f[13]), tonumber(f[14]), tonumber(f[15])
  return u and k and cu and ck and (u + k + cu + ck) or nil
end

-- o = { cfg, runtime }. Returns when <run>/stop appears or after cfg.ticks cycles (tests).
-- Stations every TICK (5 s), the bridge table, ports, the uplink's MAC and the system sample every
-- 10 s, radios every 30 s, the board every 300 s. The main router asks every 10 to 60 s.
function M.run(o)
  local cfg, RT = o.cfg, o.runtime
  local RUN = cfg.run_dir
  sys.exec("mkdir -p " .. RUN)
  sys.writef(RUN .. "/config.json", json.stringify(require("lookout.config").public(cfg)))
  local PIDF = RUN .. "/collector.pid"
  local op = tonumber(sys.readf(PIDF) or "")
  if op and op ~= sys.getpid() and sys.kill(op, 0) then return end
  sys.writef(PIDF, tostring(sys.getpid()))
  local ok, rep, PR = pcall(RT.doctor, RT)
  if not ok or type(PR) ~= "table" then io.stderr:write("lookout: feeder: doctor: " .. tostring(rep) .. "\n"); PR = {} end
  local W, HN, SP = PR.wifi, PR.hosts, PR.system
  local TICK = tonumber(cfg.feed_tick) or M.TICK
  local f = M.new()
  local rad, ports, meta, devs, gwmac, board, smp, swp = {}, nil, nil, nil, nil, nil, nil, nil
  local lastw, i = -1e9, 0
  local due = { rad = -1e9, ports = -1e9, board = -1e9 }
  local cost = { c0 = cpu_ticks(), n = 0 }
  while true do
    i = i + 1
    local t, up = sys.now(), uptime()
    local m = up or t
    local function try(fn, ...) local k, a, b = pcall(fn, ...); if k then return a, b end; io.stderr:write("lookout: feeder: " .. tostring(a) .. "\n") end
    if W and (m >= due.rad or #rad == 0) then rad = try(W.radios, W) or rad; due.rad = m + 30 end
    -- (a read that failed is nil: the stations stay as they were, nobody leaves)
    local st
    if W then st = try(W.stations, W) else st = {} end
    if m >= due.ports then
      due.ports = m + 10
      if HN and HN.ports then
        local p, mt = try(HN.ports, HN)
        if p ~= nil then ports, meta = p, mt end
      end
      devs = sys.ubus("network.device", "status")
      gwmac = M.caller_mac(RUN) or gw_mac(cfg.gateway or M.default_gw()) or gwmac
      -- (a bridge with one wired port, a switch behind it: the switch's table instead)
      swp = nil
      if #M.ports_of(ports or {}, meta, devs, gwmac) == 0 then swp = try(sw_ports, gwmac) end
      if SP then smp = try(SP.sample, SP) or smp end
    end
    if SP and (m >= due.board or not board) then board = try(SP.board, SP) or board; due.board = m + 300 end
    f:step({ t = t, up = up, stations = st, radios = rad, ports = ports or {}, meta = meta, devs = devs, gwmac = gwmac, board = board, sample = smp,
             ports_list = swp })
    if M.write_due(f.dirty, t, lastw) then
      sys.writef(RUN .. "/feed.json", json.stringify(f:file()))
      f.dirty, lastw = false, t
    end
    cost.n = cost.n + 1
    if i % 60 == 0 then
      -- one line every few minutes: what a cycle costs, the ubus and iw it runs included (`lookout logs`)
      local c1 = cpu_ticks()
      if c1 and cost.c0 then
        io.stderr:write(string.format("lookout: feeder: %.1f ms of CPU a cycle, %d KB of Lua memory\n", (c1 - cost.c0) * 10 / cost.n, floor(collectgarbage("count"))))
      end
      cost.c0, cost.n = c1, 0
    end
    if sys.readf(RUN .. "/stop") or (cfg.ticks and i >= cfg.ticks) then
      sys.remove(RUN .. "/stop"); sys.remove(PIDF)
      break
    end
    sys.sleep(cfg.ticks and 0.05 or TICK)
  end
end

return M
