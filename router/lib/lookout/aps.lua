-- aps: stock OpenWrt access points, asked over their ubus HTTP endpoint (`POST /ubus`,
-- uhttpd-mod-ubus) with a read-only rpcd sign-in. No sockets; no files but /dev/urandom
-- (credentials) and the removal of one access point's own files (forget). router/ap-poll.lua
-- does the talking; the collector (a later round) merges what it writes.
--
-- What the access point is asked (one batch per poll, answers matched by id):
--   system info + board        uptime, load, memory, model, firmware
--   iwinfo devices / info      the wireless interfaces and their mode; info for each
--   iwinfo assoclist           per "Master" interface: connected and inactive time, signal and noise,
--                              rates with MCS / NSS / width, tx failed and retries, authorized
--   hostapd.<if> get_clients   per "Master" interface: bytes, packets, airtime, rate, signal, wds,
--                              authorized (no connected or inactive time on any branch)
--   hostapd.<if> get_status    per "Master" interface: SSID, BSSID, channel, channel busy
-- hostapd is called only where `iwinfo info` says "Master" (a client uplink or a mesh interface
-- has no hostapd object). Without rpcd's iwinfo plugin the hostapd objects are found with an
-- unsigned `list hostapd.*` instead and only hostapd is asked.
--
-- One poll is a short conversation (poll(o) below): sign in when there is no session (with an
-- explicit `timeout` so a five-minute back-off does not expire it), then the batch. The interface
-- list and modes are remembered (the cache) so a steady poll is one request; a new interface
-- costs one request for its mode and one for its stations.
--
-- Answers, ubus legacy format (`POST /ubus`: "result": [status, data]):
--   -32002 Access denied         the session expired: sign in again once, then ask again; a fresh
--                                session that is still refused means the ACL is gone -> auth
--   sign-in result [6]           wrong user or password -> auth
--   -32000 Object not found, [4] that radio or interface is not there: left out, not a failure
--   HTTP 404                     no ubus plugin in the web server -> unsupported
--   HTTP 3xx                     the web server sends everything to HTTPS -> https_only
--   refused, timeout             -> down
--   too large, not JSON-RPC      -> invalid
--
-- Everything the access point says is untrusted: each field is checked for type and range and
-- dropped when it fails (a station whose MAC fails is dropped whole); answers are capped at
-- MAX_ANSWER bytes while they are read (ap-poll.lua) and at MAX_TABLES arrays and objects and
-- MAX_VALUES values before they are parsed (past ~440 stations an answer is over MAX_ANSWER and
-- the poll is invalid: nothing is trimmed), MAX_SSIDS AP interfaces, MAX_STATIONS stations (the least recently active
-- are left out, and the document says how many there were), MAX_LINKS links per MLO station.
-- Nothing from the access point reaches a command line or a path.
--
-- The radio facts document (what ap-poll.lua writes to <run>/ap/<id>.json, merged later):
--   { v = 1, id, t, up, state, why?, latency_ms?, last_ok?, node = {...}, radios = {...}, stations = {...}, truncated? }
--   t = wall clock and up = this router's uptime (s) when the last answer arrived
--   state: ok | down | auth | unsupported | https_only | invalid | moved (ap-poll.lua: the address
--          no longer belongs to the access point's MAC, nothing signed was sent)
--   last_ok = up of the last good answer. A down or invalid poll's document keeps that answer's node,
--          radios and stations for GRACE s (carry), so up - last_ok is how old they are
--   node = { hostname, model, board, firmware, uptime_s, load1, mem_total_bytes, mem_avail_bytes,
--            flash_total_kb, flash_avail_kb, target, rootfs_type, os_version }
--          flash_*: its writable storage (`system info` root: the overlay, KB); target ("ath79/generic"),
--          rootfs_type ("squashfs"), os_version ("25.12.6"): `system board`. can_host() reads them.
--   radios = { { id, phy, band, channel, freq_mhz, width_mhz, standard, txpower_dbm, noise_dbm, busy_pct,
--                bss = { { ifname, ssid, bssid } } } }               the wifi probe's radios(), id = phy
--   stations = { [mac] = { ifname, radio, ssid, band, channel, signal, signal_avg, noise, rx_bytes, tx_bytes,
--                rx_packets, tx_packets, tx_retries, tx_failed, rx_rate, tx_rate, inactive_ms, connected_s,
--                standard, nss, mcs, width_mhz, airtime_rx_us, airtime_tx_us, src, links?, mld?, uplink?,
--                assoc_at?, seen_at?, assoc_id?, read_at?, read_ap? } }   the wifi probe's stations(), plus:
--     src = "hostapd+iwinfo" | "hostapd" | "iwinfo"; uplink = true for a WDS station (a repeater)
--     assoc_at / seen_at: this router's uptime when the station associated / was last heard
--       (uptime at receipt - connected_s / - inactive_ms); comparable across access points.
--       hostapd alone gives no inactive time: seen_at is then the receipt of the first poll
--       that found its received-packet count changed (the cache keeps the counts)
--     assoc_id: the access point's own uptime when the station associated (its uptime -
--       connected_s); the same association keeps it from poll to poll (to within 2 s of
--       rounding), so a change means the counters started again
--     read_at / read_ap: this router's uptime when the station's byte counters arrived and the
--       access point's own uptime then (whole seconds); only with rx_bytes or tx_bytes
--   Stations that are not authorized are left out. Link rates: iwinfo's when it lists the station
--   (always kbit/s), else hostapd's (10 bit/s on stock 23.05 to 25.12, kbit/s on other builds: the
--   wifi probe's parser tells them apart).
--
-- Public:
--   poll(o) -> conversation      o = { cache, mac, addr, user, password = function() -> text, timeout }
--                                (a cache made for another mac or addr is dropped, session and all)
--     c:request() -> body, signed | nil       the next JSON-RPC body; signed: carries the session or password
--     c:answer(resp)                          resp = { status, location, body } | { err = "refused"|"timeout"|"too_big" },
--                                             plus up = this router's uptime and t = wall clock at receipt
--     c:result() -> doc, cache                once request() returned nil
--   http_request(host, port, body) -> text    http_response(text) -> { status, location, body } | nil, why
--   transport(resp) -> nil | state, why       what a failed answer means
--   probe_body()                              unsigned `list hostapd.*` (finding access points)
--   classify_probe(resp) -> state, n          "ubus" (n hostapd objects) | down | unsupported | https_only | not_ubus
--   decode(body) -> value | nil, why          size and table count checked before parsing
--   parse_info(d) parse_status(d) parse_assoclist(d) parse_system(info, board) check_cache(c, bind)
--   can_host(node) -> { ok = true | false | nil, why, code? }   whether lookout fits on it (the install
--                                             option): enough writable storage (HOST_FLASH_KB), free memory
--                                             (HOST_MEM), OpenWrt HOST_OS or newer; nil: its specs are not known
--   carry(doc, last) -> doc                   a failed poll keeps the last good stations for GRACE s
--   pick(claims, prev) -> claim               owners(byMac, prev, o) -> owners, roams   (several nodes claim a MAC)
--   crypt_sha256(password, salt, rounds) -> "$5$..."      credentials() -> { password, hash } | nil, why
--   from_report(report, o) -> doc, cache      the same document from the box's report over SSH (aplink.lua)
--   setup_command(o) -> text | nil            removal_command(o) -> text           ACL, ACL_PATH, USER
--   addr_ok(mac, ip, neigh, arp, dev) -> true | nil, why   the address still belongs to the access point
--   parse_arp(text) -> { [ip] = { [dev] = mac } }
--   forget(id, run, pass_dir) -> removed paths   id_ok(s) dir_ok(p)
local sys = require "lookout.sys"
local U = require "lookout.probes.putil"
local WH = require "lookout.probes.wifi_hostapd"
local text_ok = require("lookout.peers").text_ok
local json = sys.json

local M = {}
M.MAX_ANSWER = 512 * 1024
M.MAX_SSIDS = 16          -- AP interfaces (one SSID each) per access point
M.MAX_DEVICES = 32        -- wireless interfaces looked at, AP or not
M.MAX_STATIONS = 256
-- arrays and objects in one answer, counted before it is parsed: a full poll of a busy access
-- point is about 15 per station (get_clients ~10, assoclist ~5) and 100 besides, so 8192 is ten
-- times a 50-station answer and twice MAX_STATIONS'. 512 KB of "[]," is 170 000 of them, which
-- luci.jsonc would build as Lua tables (tens of MB) before anything could refuse them.
M.MAX_TABLES = 8192
-- values in one answer, counted the same way (as commas): a station costs about 75 (get_clients
-- ~32, assoclist ~43) and 1.1 KB, so a 256-station poll is ~19 000 and the most a real answer
-- can hold inside MAX_ANSWER (~440 stations) ~33 000. 512 KB of "1," is 260 000 numbers
-- (~28 MB as Lua values); 65536 keeps that under ~3 MB and never refuses a real answer first.
M.MAX_VALUES = 65536
M.TIMEOUT = 900           -- session lifetime asked for at sign-in (s; rpcd's default is 300)
M.JITTER = 3              -- associations closer than this are "at the same time" (pick)
M.GRACE = 300             -- an access point that stops answering keeps its stations this long (carry, owners)
-- what lookout needs to be installed on an access point (can_host; feedc.lua's command checks the
-- storage again on the box before it downloads anything)
M.HOST_FLASH_KB = 2048    -- install.sh: the packages unpacked (about 3 x their size) plus 1 MB kept free
M.HOST_MEM = 16 * 1048576 -- free memory: lookout's collector and the web server's CGI runs
M.HOST_OS = "24.10"       -- the oldest OpenWrt the installer sets up by itself (packages; older needs Lua by hand)
M.MAX_LINKS = 15          -- MLO link ids are 0..14
M.USER = "lookout"
M.ACL_NAME = "lookout-read"
M.ACL_PATH = "/usr/share/rpcd/acl.d/lookout-read.json"
M.NULL = string.rep("0", 32)
-- the ACL file, on short lines (the setup command carries it); the apostrophe is written \u0027 so
-- that every single quote in the command opens or closes a quoted word of its own. ":subscribe" on
-- hostapd.* lets the same sign-in follow joins and leaves as they happen (ap-listen.lua): it only
-- receives hostapd's notifications, it cannot call anything more
M.ACL = table.concat({
  '{ "lookout-read": {',
  '  "description": "Station lists for the main router\\u0027s dashboard",',
  '  "read": { "ubus": {',
  '    "hostapd.*": [ "get_clients", "get_status", ":subscribe" ],',
  '    "iwinfo": [ "devices", "info", "assoclist" ],',
  '    "system": [ "board", "info" ]',
  '} } } }' }, "\n")

------------------------------------------------------------------ checks
local floor = math.floor
local function int(v, lo, hi)
  if type(v) ~= "number" or v ~= v or v ~= floor(v) or v < lo or v > hi then return nil end
  return v
end
local function num(v, lo, hi)
  if type(v) ~= "number" or v ~= v or v < lo or v > hi then return nil end
  return v
end
local function bool(v) if v == true or v == false then return v end; return nil end
local function str(v, max) if text_ok(v, max) then return v end; return nil end
local function tbl(v) return type(v) == "table" and v or nil end
local function ifname_ok(s) return type(s) == "string" and #s >= 1 and #s <= 15 and s:match("^[%w][%w%._%-]*$") ~= nil end
M.ifname_ok = ifname_ok
local function sid_ok(s) return type(s) == "string" and #s == 32 and s:match("^%x+$") ~= nil end
-- counters are 64-bit on every branch; luci.jsonc turns anything beyond int64 into 2^63, and a
-- Lua number is exact to 2^53 (9 PB): enough for any counter, and 2^63 is refused
local BIG, U32 = 2 ^ 53, 4294967295
local MODES = { Master = true, Client = true, ["Ad-Hoc"] = true, Monitor = true, ["Master (VLAN)"] = true, WDS = true,
                ["Mesh Point"] = true, ["P2P Client"] = true, ["P2P Go"] = true, Unknown = true }
local function signal(v) v = int(v, -127, 0); if v == 0 then return nil end; return v end

------------------------------------------------------------------ JSON-RPC text (built by hand:
-- luci.jsonc writes {} as [], which rpcd refuses as arguments)
local function jstr(s)
  return '"' .. tostring(s):gsub('[%z\1-\31"\\\127]', function(c) return string.format("\\u%04x", c:byte()) end) .. '"'
end
M.jstr = jstr
local function call(id, sid, obj, method, args)
  return string.format('{"jsonrpc":"2.0","id":%d,"method":"call","params":[%s,%s,%s,%s]}', id, jstr(sid), jstr(obj), jstr(method), args or "{}")
end
local function dev(ifn) return '{"device":' .. jstr(ifn) .. '}' end

-- an answer body -> the decoded value | nil, why. Size and the number of arrays and objects
-- are checked on the text first, so a hostile answer never becomes a heap of tables.
local function decode(body)
  if type(body) ~= "string" then return nil, "not JSON" end
  if #body > M.MAX_ANSWER then return nil, "answer too large" end
  -- counted by keeping only the characters counted: the copy is as long as the count, not the body
  if #body:gsub("[^%[{]+", "") > M.MAX_TABLES then return nil, "answer has too many parts" end
  if #body:gsub("[^,]+", "") > M.MAX_VALUES then return nil, "answer has too many parts" end
  local v = json.parse(body)
  if type(v) ~= "table" then return nil, "not JSON" end
  return v
end
M.decode = decode

------------------------------------------------------------------ HTTP
function M.http_request(host, port, body)
  return "POST /ubus HTTP/1.0\r\nHost: " .. host .. ":" .. port .. "\r\nUser-Agent: lookout\r\nAccept: application/json\r\n"
      .. "Content-Type: application/json\r\nContent-Length: " .. #body .. "\r\nConnection: close\r\n\r\n" .. body
end

local function dechunk(b)
  local out, at = {}, 1
  while true do
    local hex, nxt = b:match("^(%x+)[^\r\n]*\r\n()", at)
    if not hex then return nil end
    local n = tonumber(hex, 16)
    if n == 0 then return table.concat(out) end
    if nxt + n - 1 > #b then return nil end
    out[#out + 1] = b:sub(nxt, nxt + n - 1)
    at = nxt + n
    if b:sub(at, at + 1) ~= "\r\n" then return nil end
    at = at + 2
  end
end

function M.http_response(text)
  if type(text) ~= "string" then return nil, "empty" end
  local cut = text:find("\r\n\r\n", 1, true)
  if not cut or cut > 8192 then return nil, "head" end
  local head, body = text:sub(1, cut - 1), text:sub(cut + 4)
  local code = tonumber(head:match("^HTTP/1%.[01] (%d%d%d)"))
  if not code then return nil, "head" end
  local lower = head:lower()
  if lower:find("\r\ntransfer%-encoding:%s*chunked") then
    body = dechunk(body); if not body then return nil, "chunks" end
  else
    local len = tonumber(lower:match("\r\ncontent%-length:%s*(%d+)"))
    if len and #body > len then body = body:sub(1, len) end
  end
  return { status = code, location = head:match("\r\n[Ll][Oo][Cc][Aa][Tt][Ii][Oo][Nn]:%s*([^\r\n]*)"), body = body }
end

-- what a failed exchange means for the access point; nil when the answer is a 200
function M.transport(resp)
  if type(resp) ~= "table" then return "invalid", "no answer" end
  if resp.err == "too_big" then return "invalid", "answer too large" end
  if resp.err == "refused" then return "down", "connection refused" end
  if resp.err then return "down", "no answer in time" end
  local s = resp.status
  if s == 200 then return nil end
  if s == 404 then return "unsupported", "no ubus web plugin" end
  if type(s) == "number" and s >= 300 and s < 400 then return "https_only", "answers over HTTPS only" end
  return "unsupported", "HTTP " .. tostring(s)
end

------------------------------------------------------------------ finding access points
function M.probe_body() return '{"jsonrpc":"2.0","id":1,"method":"list","params":["hostapd.*"]}' end

-- -> "ubus", number of hostapd objects | down | unsupported | https_only | not_ubus
function M.classify_probe(resp)
  local st = M.transport(resp)
  if st then return st, 0 end
  local v = decode(resp.body)
  if not v or v.jsonrpc ~= "2.0" then return "not_ubus", 0 end
  if type(v.result) == "table" then
    local n = 0
    for k in pairs(v.result) do
      if type(k) == "string" and k:match("^hostapd%.") and ifname_ok(k:sub(9)) then n = n + 1 end
    end
    return "ubus", n
  end
  if type(v.error) == "table" then return "ubus", 0 end
  return "not_ubus", 0
end

------------------------------------------------------------------ parsers (one ubus answer each)
function M.parse_info(d)
  d = tbl(d); if not d then return nil end
  local mode = MODES[d.mode] and d.mode or nil
  local htmode = type(d.htmode) == "string" and #d.htmode <= 16 and d.htmode or nil
  local noise = int(d.noise, -127, 0)
  return { phy = ifname_ok(d.phy) and d.phy or nil, ssid = str(d.ssid, 32), bssid = U.mac(d.bssid), mode = mode,
           channel = int(d.channel, 1, 233), freq_mhz = int(d.frequency, 2400, 71000),
           width_mhz = htmode and int(U.htwidth(htmode), 5, 640) or nil, standard = htmode and U.htstandard(htmode) or nil,
           txpower_dbm = int(d.txpower, -20, 60), noise_dbm = noise ~= 0 and noise or nil }
end

function M.parse_status(d)
  d = tbl(d); if not d then return nil end
  local air, busy = tbl(d.airtime), nil
  -- utilization is hostapd's channel_utilization: busy time / time on the channel, scaled to
  -- 0..255 (the BSS Load element). time = 0 means it was never measured
  if air and int(air.time, 1, BIG) then
    local u = int(air.utilization, 0, 255)
    busy = u and floor(u * 100 / 255 + 0.5) or nil
  end
  return { ssid = str(d.ssid, 32), bssid = U.mac(d.bssid), phy = ifname_ok(d.phy) and d.phy or nil,
           freq_mhz = int(d.freq, 2400, 71000), channel = int(d.channel, 1, 233), busy_pct = busy }
end

local function rateinfo(r, e, dir)
  r = tbl(r); if not r then return end
  local kb = int(r.rate, 0, 1e8)
  e[dir .. "_rate"] = kb and kb * 1000 or nil
  if dir == "tx" or not e.standard then
    e.standard = r.eht == true and "be" or r.he == true and "ax" or r.vht == true and "ac" or r.ht == true and "n" or e.standard
  end
  if dir == "tx" then
    e.mcs = int(r.mcs, 0, 31); e.nss = int(r.nss, 1, 16); e.width_mhz = int(r.mhz, 1, 640)
    if r.ht == true and e.mcs then e.nss = floor(e.mcs / 8) + 1 end
  end
end

-- `iwinfo assoclist {device}` -> { [mac] = {...} }, number listed
function M.parse_assoclist(d)
  d = tbl(d)
  local res, out, n = d and tbl(d.results) or {}, {}, 0
  for _, a in ipairs(res) do
    local mac = type(a) == "table" and U.mac(a.mac)
    if mac then
      n = n + 1
      local rx, tx = tbl(a.rx) or {}, tbl(a.tx) or {}
      local noise = int(a.noise, -127, 0)
      local e = { signal = signal(a.signal), signal_avg = signal(a.signal_avg), noise = noise ~= 0 and noise or nil,
                  inactive_ms = int(a.inactive, 0, U32), connected_s = int(a.connected_time, 0, U32),
                  rx_bytes = int(rx.bytes, 0, BIG), tx_bytes = int(tx.bytes, 0, BIG),
                  rx_packets = int(rx.packets, 0, U32), tx_packets = int(tx.packets, 0, U32),
                  tx_retries = int(tx.retries, 0, U32), tx_failed = int(tx.failed, 0, U32),
                  authorized = bool(a.authorized) }
      rateinfo(rx, e, "rx"); rateinfo(tx, e, "tx")
      out[mac] = e
    end
  end
  return out, n
end

-- `hostapd.<if> get_clients` through the wifi probe's parser, then every field checked
local CLIENT_RANGES = { rx_bytes = BIG, tx_bytes = BIG, rx_packets = U32, tx_packets = U32, airtime_rx_us = BIG, airtime_tx_us = BIG,
                        rx_rate = 5e10, tx_rate = 5e10 }
-- ref: iwinfo's stations on the same interface (parse_assoclist), rel: its board's release; both
-- settle hostapd's rate unit (wifi_hostapd.rate_scale)
local function parse_clients(d, ref, rel)
  local out, n = {}, 0
  for mac, c in pairs((WH.parse_clients(tbl(d) or {}, ref, rel))) do
    n = n + 1
    -- links: the wifi probe's parser keeps ids 0..14, each once; checked again here, so this
    -- document never carries more than MAX_LINKS whatever that parser becomes
    local links, ids = nil, {}
    for _, l in ipairs(tbl(c.links) or {}) do
      local id = tbl(l) and int(l.id, 0, M.MAX_LINKS - 1)
      if id and not ids[id] and (not links or #links < M.MAX_LINKS) then
        ids[id] = true
        links = links or {}
        links[#links + 1] = { id = id, address = U.mac(l.address), bssid = U.mac(l.bssid) }
      end
    end
    local e = { signal = signal(c.signal), authorized = bool(c.authorized), wds = c.wds == true or nil,
                standard = c.standard, mld = links and U.mac(c.mld) or nil,
                assoc_link = links and int(c.assoc_link, 0, M.MAX_LINKS - 1) or nil, links = links }
    for k, hi in pairs(CLIENT_RANGES) do e[k] = int(c[k], 0, hi) end
    out[mac] = e
  end
  return out, n
end

function M.parse_system(info, board)
  info, board = tbl(info) or {}, tbl(board) or {}
  local rel, mem = tbl(board.release) or {}, tbl(info.memory) or {}
  local load = tbl(info.load) or {}
  local total = int(mem.total, 0, 2 ^ 50)
  local avail = int(mem.available, 0, 2 ^ 50)
  if not avail and int(mem.free, 0, 2 ^ 50) then
    avail = mem.free + (int(mem.buffered, 0, 2 ^ 50) or 0) + (int(mem.cached, 0, 2 ^ 50) or 0)
  end
  local l1 = int(load[1], 0, U32)
  local root = tbl(info.root) or {}
  local ftot, fav = int(root.total, 0, 2 ^ 40), int(root.avail, 0, 2 ^ 40) or int(root.free, 0, 2 ^ 40)
  local target = type(rel.target) == "string" and #rel.target <= 64 and rel.target:match("^[%w_%-]+/[%w_%-]+$") or nil
  local rfs = type(board.rootfs_type) == "string" and #board.rootfs_type <= 16 and board.rootfs_type:match("^%w+$") or nil
  local osv = type(rel.version) == "string" and #rel.version <= 32 and rel.version:match("^[%w%.%-]+$") or nil
  return { hostname = str(board.hostname, 64), model = str(board.model, 64), board = str(board.board_name, 64),
           firmware = str(rel.description, 96) or str(rel.version, 32), uptime_s = int(info.uptime, 0, U32),
           load1 = l1 and floor(l1 / 65536 * 100 + 0.5) / 100 or nil, mem_total_bytes = total,
           mem_avail_bytes = avail and total and math.min(avail, total) or avail,
           flash_total_kb = ftot, flash_avail_kb = fav and ftot and math.min(fav, ftot) or fav,
           target = target, rootfs_type = rfs, os_version = osv }
end

-- "144 KB", "1.5 MB", "12 MB"
local function size_kb(kb)
  if kb < 1024 then return string.format("%d KB", kb) end
  local mb = kb / 1024
  if mb < 10 then return (string.format("%.1f MB", mb):gsub("%.0 MB$", " MB")) end
  return string.format("%d MB", floor(mb + 0.5))
end
M.size_kb = size_kb
-- whether lookout can be installed on an access point, from the specs its device list sign-in
-- reads (node: parse_system's fields, as nodes[] carries them). Each sentence names the need and
-- what this one has; ok nil when nothing is known yet (the command checks on the box anyway).
-- Storage and the release refuse; free memory only warns (code "memory", ok as storage says): it
-- moves by tens of MB on a 64 MB box between two reads.
function M.can_host(node)
  node = tbl(node) or {}
  local fav, mem, osv = num(node.flash_avail_kb, 0, BIG), num(node.mem_avail_bytes, 0, BIG), node.os_version
  if fav == nil and mem == nil and osv == nil then
    return { ok = nil, why = "Its free storage is not known yet. The command checks it before it installs anything." }
  end
  if fav and fav < M.HOST_FLASH_KB then
    return { ok = false, code = "storage", why = "Not enough room for lookout: it needs about 2 MB of free storage and this one has " .. size_kb(floor(fav)) .. "." }
  end
  local low = mem and mem < M.HOST_MEM and (" Its free memory was low when last read (" .. size_kb(floor(mem / 1024)) .. "; lookout needs about 16 MB), so it may run slowly there.") or nil
  local maj, min
  if type(osv) == "string" then maj, min = osv:match("^(%d+)%.(%d+)") end
  maj, min = tonumber(maj), tonumber(min)
  if maj and (maj < 24 or (maj == 24 and min < 10)) then
    return { ok = false, code = "os", why = "lookout installs itself on OpenWrt " .. M.HOST_OS .. " or newer; this one runs " .. osv .. "." }
  end
  if not fav then return { ok = nil, code = low and "memory" or nil, why = "Its free storage is not known yet. The command checks it before it installs anything." .. (low or "") } end
  return { ok = true, code = low and "memory" or nil, why = "Has room for lookout (" .. size_kb(floor(fav)) .. " free)." .. (low or "") }
end

-- what poll() keeps between runs: { mac, addr, session, ifaces = { [ifname] = mode },
-- seen = { [station mac] = { rx = packets received, at = seen_at } } }. It belongs to one access
-- point: bind = { mac, addr } of the access point asked now, and a cache made for another MAC
-- or address is dropped whole (its session would be sent to whoever holds the address now).
function M.check_cache(c, bind)
  c, bind = tbl(c) or {}, tbl(bind) or {}
  local mac, addr = U.mac(bind.mac), type(bind.addr) == "string" and bind.addr or nil
  local out = { mac = mac, addr = addr, ifaces = {}, seen = {} }
  if U.mac(c.mac) ~= mac or c.addr ~= addr then return out end
  out.session = sid_ok(c.session) and c.session or nil
  local n = 0
  for k, v in pairs(tbl(c.ifaces) or {}) do
    if ifname_ok(k) and MODES[v] and n < M.MAX_DEVICES then out.ifaces[k] = v; n = n + 1 end
  end
  n = 0
  for k, v in pairs(tbl(c.seen) or {}) do
    local m, s = U.mac(k), tbl(v)
    if m and m == k and s and int(s.rx, 0, U32) and n < M.MAX_STATIONS then
      out.seen[m] = { rx = s.rx, at = num(s.at, -BIG, BIG) }; n = n + 1
    end
  end
  return out
end

------------------------------------------------------------------ one poll
local function sorted(t) local l = {}; for k in pairs(t) do l[#l + 1] = k end; table.sort(l); return l end

-- one ubus answer inside a batch -> "ok", data | "missing" | "denied" | "error"
local function outcome(it)
  if type(it) ~= "table" then return "error" end
  if type(it.error) == "table" then
    local code = it.error.code
    if code == -32002 then return "denied" end
    if code == -32000 then return "missing" end
    return "error"
  end
  local r = it.result
  if type(r) ~= "table" or type(r[1]) ~= "number" then return "error" end
  if r[1] == 0 then return "ok", type(r[2]) == "table" and r[2] or {} end
  if r[1] == 4 then return "missing" end
  if r[1] == 6 then return "denied" end
  return "error"
end

local C = {}
C.__index = C

function M.poll(o)
  o = o or {}
  local c = setmetatable({ o = o, cache = M.check_cache(o.cache, { mac = o.mac, addr = o.addr }), logins = 0, requests = 0, ids = {}, nextid = 1,
                           info = {}, status = {}, clients = {}, assoc = {}, at = {}, detailed = {}, done = false }, C)
  c.step = c.cache.session and "poll" or "login"
  return c
end

function C:fail(state, why) self.done, self.state, self.why, self.step = true, state, why, nil end

function C:add(list, kind, ifn, sid, obj, method, args)
  local id = self.nextid; self.nextid = id + 1
  self.ids[id] = { kind = kind, ifn = ifn }
  list[#list + 1] = call(id, sid, obj, method, args)
end

function C:masters()
  local l = {}
  for _, k in ipairs(sorted(self.cache.ifaces)) do if self.cache.ifaces[k] == "Master" then l[#l + 1] = k end end
  while #l > M.MAX_SSIDS do table.remove(l) end
  return l
end

-- the calls that read one AP interface's stations
function C:detail(list, ifn, sid, iwinfo)
  if iwinfo ~= false then self:add(list, "assoc", ifn, sid, "iwinfo", "assoclist", dev(ifn)) end
  self:add(list, "clients", ifn, sid, "hostapd." .. ifn, "get_clients")
  self:add(list, "status", ifn, sid, "hostapd." .. ifn, "get_status")
  self.detailed[ifn] = true
end

function C:request()
  if self.done or not self.step then return nil end
  self.ids = {}
  self.requests = self.requests + 1
  local sid, b = self.cache.session, {}
  if self.step == "login" then
    local pw = type(self.o.password) == "function" and self.o.password() or self.o.password
    if type(pw) ~= "string" or pw == "" then self:fail("auth", "no password stored"); return nil end
    self.ids[1] = { kind = "login" }
    return string.format('{"jsonrpc":"2.0","id":1,"method":"call","params":[%s,"session","login",{"username":%s,"password":%s,"timeout":%d}]}',
      jstr(M.NULL), jstr(self.o.user or M.USER), jstr(pw), self.o.timeout or M.TIMEOUT), true
  elseif self.step == "list" then
    self.ids[1] = { kind = "list" }
    return M.probe_body(), false
  elseif self.step == "poll" then
    self.info, self.status, self.clients, self.assoc, self.detailed = {}, {}, {}, {}, {}
    self:add(b, "sysinfo", nil, sid, "system", "info")
    self:add(b, "board", nil, sid, "system", "board")
    self:add(b, "devices", nil, sid, "iwinfo", "devices")
    for _, ifn in ipairs(sorted(self.cache.ifaces)) do self:add(b, "info", ifn, sid, "iwinfo", "info", dev(ifn)) end
    for _, ifn in ipairs(self:masters()) do self:detail(b, ifn, sid) end
  elseif self.step == "probe" then
    for _, ifn in ipairs(self.probe) do self:add(b, "info", ifn, sid, "iwinfo", "info", dev(ifn)) end
  elseif self.step == "detail" then
    for _, ifn in ipairs(self.todo) do self:detail(b, ifn, sid, not self.noiw) end
  end
  return "[" .. table.concat(b, ",") .. "]", true
end

-- after the batch that listed the interfaces: what is still to ask
function C:next_step()
  local todo = {}
  for _, ifn in ipairs(self:masters()) do if not self.detailed[ifn] then todo[#todo + 1] = ifn end end
  if #todo > 0 then self.todo, self.step = todo, "detail" else self.step = nil; self.done = true; self.state = "ok" end
end

function C:answer(resp)
  if self.done then return end
  resp = type(resp) == "table" and resp or {}
  self.up, self.t = tonumber(resp.up) or self.up, tonumber(resp.t) or self.t
  local st, why = M.transport(resp)
  if st then return self:fail(st, why) end
  local v, bad = decode(resp.body)
  if not v then return self:fail("invalid", bad) end
  local step = self.step

  if step == "login" then
    if v.jsonrpc ~= "2.0" or v.id ~= 1 then return self:fail("invalid", "not JSON-RPC") end
    local oc, d = outcome(v)
    if oc == "denied" then return self:fail("auth", "password not accepted") end
    if oc ~= "ok" or not sid_ok(d.ubus_rpc_session) then return self:fail("invalid", "sign-in answer not understood") end
    self.cache.session, self.logins = d.ubus_rpc_session, self.logins + 1
    self.step = "poll"
    return
  end

  if step == "list" then
    if v.jsonrpc ~= "2.0" or type(v.result) ~= "table" then return self:fail("invalid", "not JSON-RPC") end
    local names = {}
    for k in pairs(v.result) do
      if type(k) == "string" and k:match("^hostapd%.") and ifname_ok(k:sub(9)) then names[#names + 1] = k:sub(9) end
    end
    table.sort(names)
    self.cache.ifaces = {}
    for i = 1, math.min(#names, M.MAX_SSIDS) do self.cache.ifaces[names[i]] = "Master" end
    self.noiw = true
    return self:next_step()
  end

  -- a batch: an array of answers, each with one of the ids sent, none twice
  if v[1] == nil and next(v) ~= nil then return self:fail("invalid", "not a batch") end
  local got = {}
  for _, it in ipairs(v) do
    local id = type(it) == "table" and it.jsonrpc == "2.0" and it.id
    if type(id) ~= "number" or not self.ids[id] or got[id] then return self:fail("invalid", "batch answer not understood") end
    got[id] = it
  end
  local denied = false
  for id in pairs(self.ids) do if outcome(got[id]) == "denied" then denied = true end end
  if denied then
    -- an expired session: sign in once and ask again; refused with a fresh session: no ACL
    if self.logins > 0 then return self:fail("auth", "signed in, but not allowed to read (the access list is missing)") end
    self.cache.session, self.step = nil, "login"
    return
  end

  local devices
  for id, w in pairs(self.ids) do
    local oc, d = outcome(got[id])
    local ifn = w.ifn
    if w.kind == "sysinfo" and oc == "ok" then self.sysinfo, self.at_sys = d, self.up
    elseif w.kind == "board" and oc == "ok" then self.board = d
    elseif w.kind == "devices" then
      if oc == "ok" and type(d.devices) == "table" then
        devices = {}
        for _, n in ipairs(d.devices) do if ifname_ok(n) then devices[#devices + 1] = n end end
        table.sort(devices)
        while #devices > M.MAX_DEVICES do table.remove(devices) end
      elseif oc == "missing" then devices = false end
    elseif w.kind == "info" then
      if oc == "ok" then self.info[ifn] = M.parse_info(d) elseif oc == "missing" then self.info[ifn] = false end
    elseif w.kind == "status" and oc == "ok" then self.status[ifn] = M.parse_status(d)
    elseif w.kind == "clients" and oc == "ok" then self.clients[ifn] = d; self.at[ifn] = self.up
    elseif w.kind == "assoc" and oc == "ok" then self.assoc[ifn] = d; self.at[ifn] = self.up end
  end

  if step == "poll" then
    if devices == false then self.step = "list"; return end      -- no iwinfo plugin: find hostapd itself
    if not devices then return self:fail("invalid", "interface list not understood") end
    local keep, probe = {}, {}
    for _, ifn in ipairs(devices) do
      local i = self.info[ifn]
      if self.cache.ifaces[ifn] == nil then probe[#probe + 1] = ifn
      elseif i then keep[ifn] = i.mode or "Unknown"
      elseif i == nil then keep[ifn] = self.cache.ifaces[ifn] end   -- no answer this time: as before
    end
    self.cache.ifaces = keep
    if #probe > 0 then self.probe, self.step = probe, "probe"; return end
    return self:next_step()
  elseif step == "probe" then
    for _, ifn in ipairs(self.probe) do
      local i = self.info[ifn]
      if i then self.cache.ifaces[ifn] = i.mode or "Unknown" end
    end
    return self:next_step()
  else
    self.step, self.done, self.state = nil, true, "ok"
  end
end

-- stations of one AP interface: hostapd first, iwinfo fills what it lacks; the link rates are
-- iwinfo's when it has them (kbit/s whatever the build; hostapd's unit differs between builds and
-- is only guessed from the size of its numbers)
local function merge(h, w)
  local e = {}
  if h then for k, v in pairs(h) do e[k] = v end end
  if w then
    for k, v in pairs(w) do if e[k] == nil then e[k] = v end end
    e.rx_rate, e.tx_rate = w.rx_rate or e.rx_rate, w.tx_rate or e.tx_rate
  end
  e.src = h and w and "hostapd+iwinfo" or h and "hostapd" or "iwinfo"
  return e
end

function C:result()
  local doc = { v = 1, t = self.t, up = self.up, state = self.state or "invalid", why = self.why }
  if doc.state ~= "ok" then return doc, self.cache end
  local node = M.parse_system(self.sysinfo, self.board)
  doc.node = node
  -- radios: AP interfaces grouped by phy
  local radios, byid, where = {}, {}, {}
  for _, ifn in ipairs(self:masters()) do
    local i, s = self.info[ifn] or {}, self.status[ifn] or {}
    if self.info[ifn] ~= false or s.ssid or s.bssid then
      local phy = i.phy or s.phy or ifn:match("^(phy%d+)%-") or ifn
      local r = byid[phy]
      if not r then
        r = { id = phy, phy = phy, bss = {} }
        byid[phy] = r; radios[#radios + 1] = r
      end
      r.channel = r.channel or i.channel or s.channel
      r.freq_mhz = r.freq_mhz or i.freq_mhz or s.freq_mhz
      r.width_mhz = r.width_mhz or i.width_mhz
      r.standard = r.standard or i.standard
      r.txpower_dbm = r.txpower_dbm or i.txpower_dbm
      r.noise_dbm = r.noise_dbm or i.noise_dbm
      r.busy_pct = r.busy_pct or s.busy_pct
      r.band = U.band(r.freq_mhz)
      local ssid = s.ssid or i.ssid
      r.bss[#r.bss + 1] = { ifname = ifn, ssid = ssid, bssid = s.bssid or i.bssid }
      where[ifn] = { radio = phy, ssid = ssid, r = r }
    end
  end
  for ifn, mode in pairs(self.cache.ifaces) do
    if mode == "Mesh Point" then
      local phy = (self.info[ifn] or {}).phy or ifn:match("^(phy%d+)%-")
      if byid[phy] then byid[phy].mesh = true end
    end
  end
  table.sort(radios, function(a, b) return a.id < b.id end)
  doc.radios = radios
  -- stations
  local bands = {}
  for _, r in ipairs(radios) do for _, b in ipairs(r.bss) do if b.bssid then bands[b.bssid] = r.band end end end
  local all = {}
  local ap_up, sys_at = node.uptime_s, self.at_sys
  local seen0 = self.cache.seen or {}
  for ifn, w in pairs(where) do
    local ic = self.assoc[ifn] and M.parse_assoclist(self.assoc[ifn]) or {}
    local hc = self.clients[ifn] and parse_clients(self.clients[ifn], ic, tbl(tbl(self.board) and self.board.release)) or {}
    local up = self.at[ifn] or self.up
    local macs = {}
    for m in pairs(hc) do macs[m] = true end
    for m in pairs(ic) do macs[m] = true end
    for m in pairs(macs) do
      local e = merge(hc[m], ic[m])
      if e.authorized ~= false then
        e.authorized = nil
        e.uplink, e.wds = e.wds, nil
        e.ifname, e.radio, e.ssid, e.band, e.channel = ifn, w.radio, w.ssid, w.r.band, w.r.channel
        e.noise = e.noise or w.r.noise_dbm
        if e.links then for _, l in ipairs(e.links) do l.band = l.bssid and bands[l.bssid] or nil end end
        if up and e.connected_s then e.assoc_at = up - e.connected_s end
        if up and e.inactive_ms then e.seen_at = up - e.inactive_ms / 1000 end
        -- hostapd alone has no inactive time: a station whose received-packet count moved since
        -- the last poll was heard now (at receipt); one whose count stood still keeps the time it
        -- was last heard; one seen for the first time cannot tell
        if up and not e.seen_at and e.rx_packets then
          local p = seen0[m]
          if p and p.rx ~= e.rx_packets then e.seen_at = up elseif p then e.seen_at = p.at end
        end
        local ap_at = ap_up and ap_up + ((up and sys_at) and floor(up - sys_at + 0.5) or 0)
        if ap_at and e.connected_s then e.assoc_id = ap_at - e.connected_s end
        -- (when its byte counters were read: this router's uptime at receipt and the access
        -- point's own uptime then; apfeed.lua turns two answers into a rate)
        if e.rx_bytes or e.tx_bytes then e.read_at, e.read_ap = up, ap_at end
        local old = all[m]
        if not old or (e.inactive_ms or 1e12) < (old.inactive_ms or 1e12) then all[m] = e end
      end
    end
  end
  local macs = sorted(all)
  if #macs > M.MAX_STATIONS then
    table.sort(macs, function(a, b)
      local x, y = all[a].inactive_ms or 1e12, all[b].inactive_ms or 1e12
      if x ~= y then return x < y end
      return a < b
    end)
    for i = M.MAX_STATIONS + 1, #macs do all[macs[i]] = nil end
    doc.truncated = { stations = #macs }
  end
  doc.stations = all
  local n, seen = 0, {}
  for m, e in pairs(all) do
    n = n + 1
    if e.rx_packets then seen[m] = { rx = e.rx_packets, at = e.seen_at } end
  end
  self.cache.seen = seen
  node.stations = n
  doc.last_ok = doc.up
  return doc, self.cache
end

-- the same document from the box's own report, read over SSH (aplink.lua: parse()). Its AP
-- interfaces are the ones the box found (a wireless interface whose hostapd object answers), so
-- there is no interface list to keep; the cache keeps the stations' packet counts (seen_at).
-- o = { cache, mac, addr, up, t } -> doc, cache
function M.from_report(rep, o)
  o = o or {}
  local c = M.poll({ cache = o.cache, mac = o.mac, addr = o.addr })
  c.up, c.t = tonumber(o.up), tonumber(o.t)
  c.sysinfo, c.board, c.at_sys = tbl(rep.sysinfo), tbl(rep.board), c.up
  c.cache.ifaces, c.cache.session = {}, nil
  for _, ifn in ipairs(rep.order or {}) do
    local e = rep.ifaces[ifn]
    if ifname_ok(ifn) and type(e) == "table" and type(e.status) == "table" then
      c.cache.ifaces[ifn] = "Master"
      c.status[ifn] = M.parse_status(e.status)
      if type(e.info) == "table" then c.info[ifn] = M.parse_info(e.info) end
      if type(e.clients) == "table" then c.clients[ifn] = e.clients; c.at[ifn] = c.up end
      if type(e.assoc) == "table" then c.assoc[ifn] = e.assoc; c.at[ifn] = c.up end
    end
  end
  if not c.sysinfo or not c.board then c:fail("invalid", "the box's system answer is missing") else c.done, c.state = true, "ok" end
  return c:result()
end

-- a document from a poll that failed for a passing reason (down: no answer; invalid: a garbled
-- one) keeps the last good one's node, radios and stations for GRACE seconds after that good
-- answer (last_ok, this router's uptime), so one missed poll is not a roam: doc = this poll's
-- result, last = the document written before (or nil). The stations keep their own times
-- (seen_at, assoc_at), so a reader sees how old they are. auth, moved, unsupported, https_only
-- say the access point is not ours to read any more: its stations go at once.
M.CARRIED = { down = true, invalid = true }
function M.carry(doc, last)
  if type(doc) ~= "table" or not M.CARRIED[doc.state] then return doc end
  last = tbl(last)
  local at, up = last and num(last.last_ok, 0, BIG), num(doc.up, 0, BIG)
  if not (at and up and up >= at and up - at <= M.GRACE and tbl(last.stations)) then return doc end
  doc.last_ok, doc.node, doc.radios, doc.stations, doc.truncated = at, tbl(last.node), tbl(last.radios), last.stations, tbl(last.truncated)
  -- (a feeder's wired ports too; never its events: each is taken once, from the answer that brought it)
  doc.ports = tbl(last.ports)
  return doc
end

------------------------------------------------------------------ one device, several claims
-- claims = { { node, assoc_at?, seen_at? } } for one MAC (this router's radios are one node like
-- the others). The newest association wins when it is newer than every other by more than
-- JITTER seconds; otherwise, among those that associated within JITTER of the newest (and those
-- that cannot tell when they associated), the one that heard the station last; then the owner
-- before (prev), then the smallest node id.
function M.pick(claims, prev)
  if type(claims) ~= "table" or #claims == 0 then return nil end
  if #claims == 1 then return claims[1] end
  local newest
  for _, c in ipairs(claims) do if c.assoc_at and (not newest or c.assoc_at > newest) then newest = c.assoc_at end end
  local cand = {}
  for _, c in ipairs(claims) do
    if not c.assoc_at or not newest or c.assoc_at >= newest - M.JITTER then cand[#cand + 1] = c end
  end
  table.sort(cand, function(a, b)
    local x, y = a.seen_at or -1e12, b.seen_at or -1e12
    if x ~= y then return x > y end
    if (a.node == prev) ~= (b.node == prev) then return a.node == prev end
    return tostring(a.node) < tostring(b.node)
  end)
  return cand[1]
end

-- byMac = { [mac] = claims }; prev = { [mac] = node } -> owners { [mac] = node }, roams { { mac, from, to } }
-- o = { down = { [node] = last_ok }, now }: nodes whose last poll failed, with this router's
-- uptime at their last good answer. A device whose owner before is such a node stays with it
-- for GRACE seconds from that answer, whoever else claims it, unless another node associated
-- it or heard it after that node went quiet (assoc_at or seen_at past last_ok + JITTER: a real
-- move, then; seen_at is what an access point without iwinfo has). An access point that misses
-- a poll or two thus moves nobody, and one that is gone gives its devices up after GRACE.
function M.owners(byMac, prev, o)
  prev, byMac, o = prev or {}, byMac or {}, o or {}
  local down, now = tbl(o.down) or {}, num(o.now, -BIG, BIG)
  local function held(node)
    local at = node ~= nil and num(down[node], -BIG, BIG)
    return at and now and now - at <= M.GRACE and at or nil
  end
  local function moved(claims, node, at)
    for _, c in ipairs(claims) do
      if c.node ~= node and ((num(c.assoc_at, -BIG, BIG) or -BIG) > at + M.JITTER
                             or (num(c.seen_at, -BIG, BIG) or -BIG) > at + M.JITTER) then return true end
    end
    return false
  end
  local macs = {}
  for m in pairs(byMac) do macs[m] = true end
  for m, node in pairs(prev) do if held(node) then macs[m] = true end end
  local owners, roams = {}, {}
  for _, mac in ipairs(sorted(macs)) do
    local w = M.pick(byMac[mac] or {}, prev[mac])
    local at = held(prev[mac])
    if at and (not w or w.node ~= prev[mac]) and not moved(byMac[mac] or {}, prev[mac], at) then
      owners[mac] = prev[mac]
    elseif w then
      owners[mac] = w.node
      if prev[mac] and prev[mac] ~= w.node then roams[#roams + 1] = { mac = mac, from = prev[mac], to = w.node } end
    end
  end
  return owners, roams
end

------------------------------------------------------------------ the address still belongs to the access point
-- before a password or a session is sent: the access point's address must map to its MAC in
-- this router's neighbour table (arp, read after connecting) or, failing that, in the leases
-- and neighbours the collector passed in (neigh). Lease churn protection only: a device that
-- spoofs both the address and the MAC is the access point as far as this can tell.
-- arp = parse_arp(text) { [ip] = { [device] = mac } }; dev = the interface the access point is
-- on (its column in the table), or nil: then every entry for the address must agree. With dev,
-- the address in ARP on another interface only is a failure (not a reason to ask neigh).
function M.addr_ok(mac, ip, neigh, arp, dev)
  mac = U.mac(mac)
  if not mac then return nil, "no MAC stored for this access point" end
  local seen
  local row = arp and tbl(arp[ip])
  if row and next(row) == nil then row = nil end
  if row and dev then
    seen = U.mac(row[dev])
    if not seen then return nil, "address seen on another interface" end
  elseif row then
    for _, m in pairs(row) do
      m = U.mac(m)
      if seen and m ~= seen then return nil, "another device has this address now" end
      seen = m
    end
  end
  seen = seen or (neigh and U.mac(neigh[ip]))
  if not seen then return nil, "address not seen on the network" end
  if seen ~= mac then return nil, "another device has this address now" end
  return true
end

-- /proc/net/arp -> { [ip] = { [device] = mac } }, complete entries only (flags not 0)
--   IP address       HW type     Flags       HW address            Mask     Device
--   10.0.0.2         0x1        0x2         02:00:5e:30:ff:00     *        br-lan
function M.parse_arp(text)
  local m = {}
  for line in (type(text) == "string" and text or ""):gmatch("[^\n]+") do
    local ip, flags, mac, dv = line:match("^(%d+%.%d+%.%d+%.%d+)%s+%S+%s+(0x%x+)%s+(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)%s+%S+%s+(%S+)%s*$")
    if ip and tonumber(flags) ~= 0 and ifname_ok(dv) then
      m[ip] = m[ip] or {}
      m[ip][dv] = mac:lower()
    end
  end
  return m
end

------------------------------------------------------------------ sign-in for the access point
-- SHA-256 crypt ($5$, Drepper), what musl's crypt() checks in rpcd. The password is 128 random
-- bits, so a stretched hash buys nothing: ROUNDS is the format's minimum, which keeps the cost
-- on a slow router's pure Lua SHA-256 to about two thousand blocks.
M.ROUNDS = 1000
local B64 = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
local function rep(s, n) local t = {}; local q = math.floor(n / #s); local x = string.rep(s, q); return x .. s:sub(1, n - #x) end
function M.crypt_sha256(pw, salt, rounds)
  local H = require("lookout.sync.sha256").digest
  salt = salt:sub(1, 16)
  local custom = rounds ~= nil
  rounds = math.max(1000, math.min(rounds or 5000, 999999999))
  local B = H(pw .. salt .. pw)
  local a = { pw, salt, rep(B, #pw) }
  local n = #pw
  while n > 0 do a[#a + 1] = (n % 2 == 1) and B or pw; n = floor(n / 2) end
  local A = H(table.concat(a))
  local P = rep(H(string.rep(pw, #pw)), #pw)
  local S = rep(H(string.rep(salt, 16 + A:byte(1))), #salt)
  local Cc = A
  for i = 0, rounds - 1 do
    local odd = i % 2 == 1
    local t = { odd and P or Cc }
    if i % 3 ~= 0 then t[#t + 1] = S end
    if i % 7 ~= 0 then t[#t + 1] = P end
    t[#t + 1] = odd and Cc or P
    Cc = H(table.concat(t))
  end
  local out = {}
  local function b64(b2, b1, b0, k)
    local w = b2 * 65536 + b1 * 256 + b0
    for _ = 1, k do local x = w % 64; out[#out + 1] = B64:sub(x + 1, x + 1); w = floor(w / 64) end
  end
  local c = { Cc:byte(1, 32) }
  local function g(i) return c[i + 1] end
  local order = { { 0, 10, 20 }, { 21, 1, 11 }, { 12, 22, 2 }, { 3, 13, 23 }, { 24, 4, 14 }, { 15, 25, 5 }, { 6, 16, 26 },
                  { 27, 7, 17 }, { 18, 28, 8 }, { 9, 19, 29 } }
  for _, o in ipairs(order) do b64(g(o[1]), g(o[2]), g(o[3]), 4) end
  b64(0, g(31), g(30), 3)
  return "$5$" .. (custom and ("rounds=" .. rounds .. "$") or "") .. salt .. "$" .. table.concat(out)
end

-- -> { password, hash } | nil, why: a 128-bit password (32 hex digits) and its hash with a
-- 16-character salt, from 32 bytes of the kernel's /dev/urandom read here (nothing a caller
-- hands in, no math.random); no random source, no sign-in
-- pw: the password this access point already has (32 hex digits), kept so that showing the command
-- again never breaks a sign-in that works; a new salt either way
function M.credentials(pw)
  local f = io.open("/dev/urandom", "rb")
  if not f then return nil, "no random source" end
  local rand = f:read(32); f:close()
  if type(rand) ~= "string" or #rand ~= 32 then return nil, "no random source" end
  if not (type(pw) == "string" and pw:match("^%x+$") and #pw == 32) then
    pw = rand:sub(1, 16):gsub(".", function(ch) return string.format("%02x", ch:byte()) end)
  end
  local salt = rand:sub(17, 32):gsub(".", function(ch) local x = ch:byte() % 64; return B64:sub(x + 1, x + 1) end)
  return { password = pw, hash = M.crypt_sha256(pw, salt, M.ROUNDS) }
end

local function hash_ok(h)
  return type(h) == "string" and #h <= 200 and (h:match("^%$[56]%$[./%w]+%$[./%w]+$") or h:match("^%$1%$[./%w]*%$[./%w]+$")
    or h:match("^%$[56]%$rounds=%d+%$[./%w]+%$[./%w]+$")) ~= nil
end
-- root signs in to LuCI with its system password (rpcd's `$p$root`); a second login section
-- for root, or for another system account, would put this read-only sign-in in its place
local RESERVED = { root = true, admin = true, daemon = true, ftp = true, network = true, nobody = true,
                   dnsmasq = true, logd = true, ntp = true, ubus = true }
local function user_ok(u)
  return type(u) == "string" and u:match("^[a-z][a-z0-9_]*$") ~= nil and #u <= 32 and not RESERVED[u]
end
local KEEP = "/etc/sysupgrade.conf"

-- What the owner pastes on the access point, over SSH, as root. OpenWrt's shell keeps at most 511
-- characters of each line typed or pasted at its prompt (busybox FEATURE_EDITING_MAX_LEN=512), so
-- the commands are a script on short lines (M.MAX_LINE) handed to `sh -e` in a here-document: the
-- prompt reads every line before anything runs (a paste cut short runs nothing), and the first
-- step that fails stops it. Setup first checks that this is an OpenWrt box with rpcd (pasted on
-- the wrong machine, it says so and changes nothing), then writes the ACL file, the sign-in (a
-- named uci section, so running it again replaces it), keeps the ACL across firmware upgrades (on
-- a line of its own, whatever the file ended with) and tells rpcd. Everything in them is fixed
-- text or checked here; nothing is the owner's.
M.NOT_HERE = "lookout: this is not an OpenWrt access point with rpcd; nothing was changed"
M.MAX_LINE = 200
local function script(lines) return "sh -e <<'EOF'\n" .. table.concat(lines, "\n") .. "\nEOF" end
M.script = script   -- (feedc.lua's pairing commands are pasted the same way)
function M.setup_command(o)
  o = o or {}
  local user = o.user or M.USER
  if not hash_ok(o.hash) or not user_ok(user) then return nil end
  return script({
    "[ -f /etc/config/rpcd ] && [ -x /sbin/rpcd ] || { echo '" .. M.NOT_HERE .. "' >&2; exit 1; }",
    "mkdir -p /usr/share/rpcd/acl.d",
    "cat > " .. M.ACL_PATH .. " <<'ACL'",
    M.ACL,
    "ACL",
    "uci -q delete rpcd.lookout || :",
    "uci set rpcd.lookout=login",
    "uci set rpcd.lookout.username='" .. user .. "'",
    "uci set rpcd.lookout.password='" .. o.hash .. "'",
    "uci add_list rpcd.lookout.read='" .. M.ACL_NAME .. "'",
    "uci commit rpcd",
    "[ ! -s " .. KEEP .. " ] || [ -z \"$(tail -c 1 " .. KEEP .. ")\" ] || echo >> " .. KEEP,
    "grep -qxF '" .. M.ACL_PATH .. "' " .. KEEP .. " 2>/dev/null || echo '" .. M.ACL_PATH .. "' >> " .. KEEP,
    "/etc/init.d/rpcd reload",
    "echo 'lookout: access point ready'",
  })
end

function M.removal_command()
  return script({
    "uci -q delete rpcd.lookout || :",
    "uci commit rpcd",
    "rm -f " .. M.ACL_PATH,
    "sed -i '\\#^/usr/share/rpcd/acl\\.d/lookout-read\\.json$#d' " .. KEEP .. " 2>/dev/null || :",
    "/etc/init.d/rpcd reload",
    "echo 'lookout: sign-in removed'",
  })
end

------------------------------------------------------------------ files (the one part that touches the disk)
function M.id_ok(s) return type(s) == "string" and s:match("^[%w][%w_%-]*$") ~= nil and #s <= 32 end
function M.dir_ok(p) return type(p) == "string" and p:match("^/[%w%._/%-]*$") ~= nil and not p:find("..", 1, true) end

-- an access point removed from the list: its document, cache (with its session), its first-answer
-- marker (.ever), the collector's feed cursor (.cursor), password and pairing token (.token) go,
-- and its SSH link's pinned key (.hostkey), pairing secret (.pair) and client homes (.home, .listen). run = the helper's run directory (files in <run>/ap/), pass_dir = where its password is
-- (default /etc/lookout). -> the paths that were there and are gone | nil, why
function M.forget(id, run, pass_dir)
  pass_dir = pass_dir or "/etc/lookout"
  if not M.id_ok(id) or not M.dir_ok(run) or not M.dir_ok(pass_dir) then return nil, "bad id or directory" end
  local base = run:gsub("/+$", "") .. "/ap/" .. id
  local gone = {}
  local pd = pass_dir:gsub("/+$", "") .. "/ap-" .. id
  for _, p in ipairs({ base .. ".json", base .. ".json.tmp", base .. ".session", base .. ".session.tmp", base .. ".ever",
                       pd .. ".pass", pd .. ".token", pd .. ".ever", pd .. ".hostkey", pd .. ".hostkey.tmp", pd .. ".pair",
                       base .. ".cursor", base .. ".specs",
                       base .. ".home/.ssh/known_hosts", base .. ".home/.ssh/known_hosts.tmp", base .. ".home/.ssh", base .. ".home",
                       base .. ".listen/.ssh/known_hosts", base .. ".listen/.ssh", base .. ".listen" }) do
    if os.remove(p) then gone[#gone + 1] = p end
  end
  return gone
end

return M
