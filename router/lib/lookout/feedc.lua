-- feedc: the main router's side of an access point that runs lookout as a feeder (Round E; the
-- access point's side is feeder.lua). router/ap-poll.lua runs this conversation instead of
-- aps.poll for an access point set up with `option source 'lookout'`: the same deadlines, byte
-- cap, address-to-MAC check before the request, back-off, aps.carry and apfeed states. One request
-- a poll:
--   GET /api/x?op=feed&since=<seq>&boot=<id> HTTP/1.0    Authorization: Bearer <token>
-- token: the 32 hex digits in /etc/lookout/ap-<id>.token (the access point keeps only their SHA-256; a
-- secret of its own, never the device-list sign-in's password in ap-<id>.pass).
--
-- What comes back is untrusted: every field is checked for type and range, a bad one dropped (a
-- station whose MAC fails, a port whose name fails, an event that fails: dropped whole), the body
-- capped (aps.decode: MAX_ANSWER bytes, MAX_TABLES, MAX_VALUES) and the lists too (MAX_STATIONS,
-- 16 radios of 16 BSS, MAX_PORTS of MAX_PORT_MACS, RING events). Unknown fields are ignored.
-- Times: this router's uptime at receipt (up) minus how long before the answer something
-- happened on the access point's own uptime clock (`now` in the answer: its uptime as it answered;
-- an access point that sends none is timed by `up`, when its document was written); its wall clock
-- is never used. A station's connected and inactive times are aged by `now - up` too.
--
-- A station's read_at / read_ap: when its byte counters were read (the answer's st_up, else its
-- up), on this router's uptime and on the access point's (aps.lua's fields of the same name).
-- The document (what ap-poll.lua writes to <run>/ap/<id>.json), aps.lua's shape plus:
--   via = "lookout", ports = { { name, up, speed_mbps?, uplink?, n, macs } },
--   events = { { seq, mac, ev = "join" | "leave", at, band?, radio? } }   at: this router's uptime
--   boot, seq    where the access point's ring stands: apfeed.lua keeps it once it has taken the
--                events, and hands it back as the next job's cursor
-- The cursor (`cursor = { boot, seq }` in o) comes from apfeed.lua, never from a file this helper
-- writes: with none (the first answer, this router started again, the way of asking changed) the
-- events are not taken at all (`events` is empty): they may be a day old and would be replayed as
-- new moves. The stations say where each device is now.
-- States: ok | down | auth (token refused; before any good answer: not paired yet) | old (its lookout
-- does not know op=feed: update lookout on the access point) | newer (it answers a document version
-- this router does not know: update lookout on this router) | unsupported (no lookout answering
-- there) | https_only | invalid | moved.
--
-- Public:
--   poll(o) -> conversation   o = { cache, mac, addr, password = function() -> token, cursor? = { boot, seq }, dash? }
--                             dash: this router's dashboard port (the access point's one-line page links to it)
--     c:request() -> "", true | nil    c:wire(host, port) -> HTTP request text
--     c:answer(resp)  c:fail(state, why)  c:result() -> doc, cache
--   check(v, up, since, boot) -> doc fields | nil, state, why   (boot nil: no cursor, no events)
--   check_cache(c, bind)   setup_command(o)   removal_command()   INSTALL   FEEDER_MIN   NEED_KB
local A = require "lookout.aps"
local U = require "lookout.probes.putil"
local text_ok = require("lookout.peers").text_ok
local FD = require "lookout.feeder"

local M = {}
M.INSTALL = "https://lookout.rohitm.dev/install.sh"
M.PORT = 8080              -- lookout's own web server on the access point (server.port)
M.RING = FD.RING
M.MAX_RADIOS, M.MAX_BSS = 16, 16
M.EVENTS_MAC = 16          -- events kept per device in one answer (the rest are a flood)
M.FEEDER_MIN = "1.0.0"     -- the first release whose lookout can pair (`lookout feeder <code>`)
M.NEED_KB = 2048           -- free storage the install needs (install.sh: what it unpacks to plus 1 MB kept free)
M.LAG_S = 60               -- an answer's `now` can be this much after its document (else: not trusted)

local floor = math.floor
local BIG, U32 = 2 ^ 53, 4294967295
local function int(v, lo, hi) if type(v) ~= "number" or v ~= v or v ~= floor(v) or v < lo or v > hi then return nil end; return v end
local function num(v, lo, hi) if type(v) ~= "number" or v ~= v or v < lo or v > hi then return nil end; return v end
local function str(v, max) if text_ok(v, max) then return v end; return nil end
local function tbl(v) return type(v) == "table" and v or nil end
local function bool(v) if v == true or v == false then return v end; return nil end
local ifname_ok = A.ifname_ok
local BANDS = { ["2.4"] = true, ["5"] = true, ["6"] = true, ["60"] = true }
local function band(v) return BANDS[v] and v or nil end
local function signal(v) v = int(v, -127, 0); if v == 0 then return nil end; return v end
local function hex(v, lo, hi) return type(v) == "string" and #v >= lo and #v <= hi and v:match("^%x+$") and v:lower() or nil end
local STDS = { a = true, b = true, g = true, n = true, ac = true, ax = true, be = true }
local SRCS = { ["hostapd+iw"] = true, hostapd = true, iw = true, ["hostapd+iwinfo"] = true, iwinfo = true }

------------------------------------------------------------------ checks
local function radio(r)
  r = tbl(r); if not r then return nil end
  local id = ifname_ok(r.id) and r.id or (ifname_ok(r.phy) and r.phy) or nil
  if not id then return nil end
  local e = { id = id, phy = ifname_ok(r.phy) and r.phy or nil, mesh = r.mesh == true or nil, band = band(r.band), channel = int(r.channel, 1, 233),
              freq_mhz = int(r.freq_mhz, 2400, 71000), width_mhz = int(r.width_mhz, 5, 640), txpower_dbm = int(r.txpower_dbm, -20, 60),
              noise_dbm = int(r.noise_dbm, -127, -1), standard = STDS[r.standard] and r.standard or nil, busy_pct = int(r.busy_pct, 0, 100), bss = {} }
  for _, b in ipairs(tbl(r.bss) or {}) do
    if #e.bss >= M.MAX_BSS then break end
    b = tbl(b)
    if b and ifname_ok(b.ifname) then e.bss[#e.bss + 1] = { ifname = b.ifname, ssid = str(b.ssid, 32), bssid = U.mac(b.bssid) } end
  end
  return e
end

local RANGES = { rx_bytes = BIG, tx_bytes = BIG, rx_packets = U32, tx_packets = U32, tx_retries = U32, tx_failed = U32,
                 rx_rate = 5e10, tx_rate = 5e10, inactive_ms = U32, connected_s = U32, airtime_rx_us = BIG, airtime_tx_us = BIG }
-- (rates: bit/s; no station's link reaches 50 Gbit/s, so a rate past it is a unit gone wrong)
-- lag: seconds between the document and the answer (the station's times are that much older);
-- rd: { at, ap } when its counters were read, on this router's uptime and the access point's
local function station(s, up, ap_up, lag, rd)
  s = tbl(s); if not s then return nil end
  local e = { signal = signal(s.signal), signal_avg = signal(s.signal_avg), noise = signal(s.noise), band = band(s.band),
              channel = int(s.channel, 1, 233), ifname = ifname_ok(s.ifname) and s.ifname or nil, radio = ifname_ok(s.radio) and s.radio or nil,
              ssid = str(s.ssid, 32), standard = STDS[s.standard] and s.standard or nil, nss = int(s.nss, 1, 16), mcs = int(s.mcs, 0, 31),
              width_mhz = int(s.width_mhz, 1, 640), src = SRCS[s.src] and s.src or nil, uplink = s.uplink == true or nil }
  for k, hi in pairs(RANGES) do e[k] = int(s[k], 0, hi) end
  if lag and lag > 0 then
    if e.connected_s then e.connected_s = math.min(U32, e.connected_s + floor(lag)) end
    if e.inactive_ms then e.inactive_ms = math.min(U32, e.inactive_ms + floor(lag * 1000)) end
  end
  ap_up = ap_up and ap_up + (lag or 0)
  if up and e.connected_s then e.assoc_at = up - e.connected_s end
  if up and e.inactive_ms then e.seen_at = up - e.inactive_ms / 1000 end
  if ap_up and e.connected_s then e.assoc_id = ap_up - e.connected_s end
  if rd and (e.rx_bytes or e.tx_bytes) then e.read_at, e.read_ap = rd.at, rd.ap end
  return e
end

local function port(p)
  p = tbl(p); if not p or not ifname_ok(p.name) then return nil end
  local e = { name = p.name, up = p.up == true, speed_mbps = int(p.speed_mbps, 1, 400000), uplink = p.uplink == true or nil,
              n = int(p.n, 0, 65535) or 0, macs = {} }
  local seen = {}
  for _, m in ipairs(tbl(p.macs) or {}) do
    if #e.macs >= FD.MAX_PORT_MACS then break end
    m = U.mac(m)
    if m and not seen[m] then seen[m] = true; e.macs[#e.macs + 1] = m end
  end
  if e.n < #e.macs then e.n = #e.macs end
  return e
end

-- v: the decoded answer; up: this router's uptime at receipt; since/boot: what was asked.
-- -> doc fields | nil, state, why
function M.check(v, up, since, boot)
  v = tbl(v)
  if not v then return nil, "invalid", "not a feed document" end
  if v.v ~= 1 then
    if type(v.v) == "number" and v.v > 1 then return nil, "newer", "it speaks a newer version (" .. tostring(floor(v.v)):sub(1, 8) .. ")" end
    return nil, "invalid", "not a feed document"
  end
  local ap_up = num(v.up, 0, U32)
  local b = hex(v.boot, 8, 16)
  if not ap_up or not b then return nil, "invalid", "feed document without its clock" end
  -- (its uptime as it answered; the document was written up to a few seconds before)
  local ap_now = num(v.now, 0, U32)
  if not ap_now or ap_now < ap_up or ap_now - ap_up > M.LAG_S then ap_now = ap_up end
  local lag = ap_now - ap_up
  -- (when its stations were read: a failed read keeps the last ones, so this can be older than
  -- the document (apfeed.lua gives an old read no speed); an access point that does not say is
  -- taken at the document's time; one later than the document is not believed)
  local st_up = v.st_up == nil and ap_up or num(v.st_up, 0, ap_up)
  local rd = (up and st_up) and { at = up - (ap_now - st_up), ap = st_up } or nil
  local seq = int(v.seq, 0, BIG) or 0
  local nd = tbl(v.node) or {}
  local node = { hostname = str(nd.hostname, 64), model = str(nd.model, 64), board = str(nd.board, 64), firmware = str(nd.firmware, 96),
                 uptime_s = int(nd.uptime_s, 0, U32), load1 = num(nd.load1, 0, 1000), mem_total_bytes = int(nd.mem_total_bytes, 0, 2 ^ 50),
                 mem_avail_bytes = int(nd.mem_avail_bytes, 0, 2 ^ 50) }
  if node.mem_avail_bytes and node.mem_total_bytes then node.mem_avail_bytes = math.min(node.mem_avail_bytes, node.mem_total_bytes) end
  -- (its own interfaces' MACs, feeder.own_macs: never listed as devices on this router)
  for _, m in ipairs(tbl(nd.macs) or {}) do
    m = U.mac(m)
    if m and #(node.macs or {}) < 16 then node.macs = node.macs or {}; node.macs[#node.macs + 1] = m end
  end
  local radios = {}
  for _, r in ipairs(tbl(v.radios) or {}) do
    if #radios >= M.MAX_RADIOS then break end
    local e = radio(r); if e then radios[#radios + 1] = e end
  end
  table.sort(radios, function(x, y) return x.id < y.id end)
  local all, macs = {}, {}
  for k, s in pairs(tbl(v.stations) or {}) do
    local m = U.mac(k)
    if m and m == k and not all[m] then local e = station(s, up, ap_up, lag, rd); if e then all[m] = e; macs[#macs + 1] = m end end
  end
  local truncated
  if #macs > A.MAX_STATIONS then
    table.sort(macs, function(x, y)
      local p, q = all[x].inactive_ms or 1e12, all[y].inactive_ms or 1e12
      if p ~= q then return p < q end
      return x < y
    end)
    for i = A.MAX_STATIONS + 1, #macs do all[macs[i]] = nil end
    truncated = { stations = #macs }
  end
  local cnt = 0
  for _, s in pairs(all) do if not s.uplink then cnt = cnt + 1 end end
  node.stations = cnt
  local ports = {}
  for _, p in ipairs(tbl(v.ports) or {}) do
    if #ports >= FD.MAX_PORTS then break end
    local e = port(p); if e then ports[#ports + 1] = e end
  end
  -- the events after `since`, each once, in order, on this router's uptime clock (an event can
  -- be no later than the answer and no earlier than a day before it). With no cursor, none: they
  -- could be a day old, and were maybe taken before this router lost its cursor
  local same = boot ~= nil and b == boot
  local after = same and (since or 0) or 0
  local events, per, last = {}, {}, -1
  for _, e in ipairs(boot ~= nil and tbl(v.events) or {}) do
    if #events >= M.RING then break end
    e = tbl(e)
    local s, m = e and int(e.seq, 1, BIG), e and U.mac(e.mac)
    local at = e and num(e.up, 0, U32)
    local ev = e and (e.ev == "join" or e.ev == "leave") and e.ev or nil
    if s and m and at and ev and s > after and s > last and s <= seq and (per[m] or 0) < M.EVENTS_MAC then
      last, per[m] = s, (per[m] or 0) + 1
      local back = math.max(0, math.min(ap_now - at, 86400))
      events[#events + 1] = { seq = s, mac = m, ev = ev, at = up and (up - back) or nil, band = band(e.band), radio = ifname_ok(e.radio) and e.radio or nil }
    end
  end
  return { node = node, radios = radios, stations = all, ports = ports, events = events, truncated = truncated, boot = b, seq = seq }
end

-- the cache: { mac, addr, via = "lookout" }, bound to one access point like aps.check_cache (the
-- cursor is not in it: apfeed.lua hands it over with the job, once it has taken the events)
function M.check_cache(c, bind)
  bind = tbl(bind) or {}
  return { mac = U.mac(bind.mac), addr = type(bind.addr) == "string" and bind.addr or nil, via = "lookout" }
end
-- the cursor a job hands over: { boot, seq } | nil
function M.cursor(c)
  c = tbl(c); if not c then return nil end
  local b, q = hex(c.boot, 8, 16), int(c.seq, 0, BIG)
  if not b or not q then return nil end
  return { boot = b, seq = q }
end

------------------------------------------------------------------ one poll
local C = {}
C.__index = C

function M.poll(o)
  o = o or {}
  local dash = int(o.dash, 1, 65535)
  return setmetatable({ o = o, cache = M.check_cache(o.cache, { mac = o.mac, addr = o.addr }), cur = M.cursor(o.cursor), dash = dash, done = false }, C)
end
function C:fail(state, why) self.done, self.state, self.why = true, state, why end
function C:request()
  if self.done or self.asked then return nil end
  local tok = type(self.o.password) == "function" and self.o.password() or self.o.password
  if type(tok) ~= "string" or not tok:match("^%x+$") or #tok ~= 32 then self:fail("auth", "no token stored"); return nil end
  self.token, self.asked = tok:lower(), true
  return "", true
end
-- the request: its token goes into this text and nowhere else (never printed, never kept)
function C:wire(host, port)
  local c = self.cur or {}
  local q = "op=feed&since=" .. string.format("%d", c.seq or 0) .. (c.boot and ("&boot=" .. c.boot) or "") .. (self.dash and ("&dash=" .. self.dash) or "")
  local t = "GET /api/x?" .. q .. " HTTP/1.0\r\nHost: " .. host .. ":" .. port .. "\r\nUser-Agent: lookout\r\nAccept: application/json\r\n"
         .. "Authorization: Bearer " .. tostring(self.token) .. "\r\nConnection: close\r\n\r\n"
  self.token = nil
  return t
end

-- an error answer's { error } word, when it has one
local function word(body)
  local v = A.decode(body)
  return type(v) == "table" and type(v.error) == "string" and v.error:sub(1, 32) or nil
end

function C:answer(resp)
  if self.done then return end
  resp = type(resp) == "table" and resp or {}
  self.up, self.t = tonumber(resp.up) or self.up, tonumber(resp.t) or self.t
  if resp.err then return self:fail(A.transport(resp)) end
  local s, w = resp.status, nil
  if s ~= 200 then w = word(resp.body) end
  if s == 401 and w == "token" then return self:fail("auth", "token refused") end
  if s == 403 and w == "unpaired" then return self:fail("auth", "not paired yet") end
  if s == 429 then return self:fail("down", "asked too often") end
  if s == 503 and w == "collector" then return self:fail("down", "lookout there is not running") end
  -- a lookout from before op=feed: its sign-in gate (key), its op check, or its setup gate
  if (s == 401 and w == "key") or (s == 400 and w == "op") or (s == 403 and w == "setup") then return self:fail("old", "its lookout does not share devices yet") end
  if s == 404 then return self:fail("unsupported", "lookout is not answering at that port") end
  local st, why = A.transport(resp)
  if st then return self:fail(st, why) end
  local v, bad = A.decode(resp.body)
  if not v then return self:fail("invalid", bad) end
  local cur = self.cur or {}
  local d, st2, why2 = M.check(v, self.up, cur.seq, cur.boot)
  if not d then return self:fail(st2, why2) end
  self.d, self.done, self.state = d, true, "ok"
end

function C:result()
  local doc = { v = 1, via = "lookout", t = self.t, up = self.up, state = self.state or "invalid", why = self.why }
  if doc.state ~= "ok" then return doc, self.cache end
  local d = self.d
  doc.node, doc.radios, doc.stations, doc.ports, doc.events, doc.truncated = d.node, d.radios, d.stations, d.ports, d.events, d.truncated
  doc.boot, doc.seq = d.boot, d.seq
  doc.last_ok = doc.up
  return doc, self.cache
end

------------------------------------------------------------------ the commands for the owner
-- X.Y.Z at least min?
local function at_least(v, min)
  local a = { v:match("^(%d+)%.(%d+)%.(%d+)$") }
  local b = { min:match("^(%d+)%.(%d+)%.(%d+)$") }
  if #a ~= 3 or #b ~= 3 then return false end
  for i = 1, 3 do
    local x, y = tonumber(a[i]), tonumber(b[i])
    if x ~= y then return x > y end
  end
  return true
end
M.at_least = at_least

-- What the owner pastes on the access point as root, over SSH: a script on short lines for `sh -e`
-- in a here-document, as aps.lua's (OpenWrt's shell keeps 511 characters of a pasted line; every
-- line here is at most aps.MAX_LINE). The prompt reads every line before anything runs, so a
-- paste cut short runs nothing, and the first step that fails stops it. In this order, nothing
-- changed until the last step that needs it:
--   1. it is OpenWrt, else NOT_HERE;
--   2. a lookout that can pair is already there (/usr/bin/lookout from a package, /opt/lookout/lookout
--      from the standalone install): use it. Else (none, or one too old: it is upgraded)
--   3. free storage on /overlay (else /) at least NEED_KB, before anything is downloaded, else one
--      sentence (NO_ROOM) and stop;
--   4. the installer downloaded to a private folder in /tmp and checked (its first comment and its
--      last line, so a cut-off download never runs), else NO_DOWNLOAD;
--   5. the installer run (--no-luci; --version only when this router's release can pair:
--      FEEDER_MIN, so a development build never pins a release without the feature); its own
--      checks print their own line and change nothing when they stop it; the download goes either way;
--   6. the lookout now there must be able to pair, else TOO_OLD;
--   7. `lookout feeder <code>` (the role, the hash, a restart; it refuses a box that runs its own
--      dashboard as a router), which alone prints "lookout: access point ready".
-- The installer and lookout read nothing from the script's input (</dev/null): `sh` reads its
-- script from there as it goes. Fixed text and the checked code and version only.
M.NOT_HERE = "lookout: this is not an OpenWrt access point; nothing was changed"
M.NO_ROOM = "this access point does not have room for lookout (it needs about 2 MB of free storage and has %s KB). Nothing was changed. In lookout, pick the other way instead: read its device list."
M.NO_DOWNLOAD = "could not download the installer. This access point needs to reach the internet over HTTPS. Nothing was changed."
M.TOO_OLD = "the lookout installed here cannot pair yet. It needs release " .. M.FEEDER_MIN .. " or newer."
M.NOT_PAIRED = "lookout: this box is not paired with a main router; nothing was changed"
-- `say` with a long sentence: its words on lines of at most 100 characters, continued with \
local function say(text)
  local parts, line = {}, ""
  for w in text:gmatch("%S+") do
    if line ~= "" and #line + 1 + #w > 100 then parts[#parts + 1] = line; line = w
    else line = line == "" and w or (line .. " " .. w) end
  end
  parts[#parts + 1] = line
  return "say \"" .. table.concat(parts, "\" \\\n\"") .. "\""
end
-- L: the lookout on this box (a package's, else the standalone install's), or empty
local WHERE = "where() { L=; for p in /usr/bin/lookout /opt/lookout/lookout; do if [ -x $p ]; then L=$p; break; fi; done; }"
-- o.link = { pub, secret }: the SSH link too (aplink.lua: the read-only user, this router's key,
-- the proof), set up before the pairing on a box with dropbear and ubus; the feed is then read
-- over SSH (`lookout _feed`), never over plain HTTP. Without dropbear it is left out.
function M.setup_command(o)
  o = o or {}
  if not FD.code_ok(o.code) then return nil end
  local link
  if o.link then
    link = require("lookout.aplink").setup_lines(o.link)
    if not link then return nil end
  end
  local v = type(o.version) == "string" and o.version:match("^%d+%.%d+%.%d+$") or nil
  local ver = v and at_least(v, M.FEEDER_MIN) and (" --version " .. v) or ""
  local lines = {
    "say() { echo \"lookout: $*\" >&2; }",
    "[ -f /etc/openwrt_release ] || { echo '" .. M.NOT_HERE .. "' >&2; exit 1; }",
    WHERE,
    "can() { [ -n \"$L\" ] && \"$L\" help 2>/dev/null | grep -q 'feeder <code>'; }",
    "where",
    "if ! can; then",
    "F=$(df -kP /overlay 2>/dev/null | awk 'NR==2 {print $4}')",
    "[ -n \"$F\" ] || F=$(df -kP / 2>/dev/null | awk 'NR==2 {print $4}')",
    "if [ -n \"$F\" ] && ! [ \"$F\" -ge " .. M.NEED_KB .. " ] 2>/dev/null; then",
    say(M.NO_ROOM:format("$F")),
    "exit 1",
    "fi",
    "T=$(mktemp -d /tmp/lookout-pair.XXXXXX)",
    "if ! { wget -q -T 30 -O \"$T/install.sh\" " .. M.INSTALL .. " </dev/null &&",
    "head -n 2 \"$T/install.sh\" | grep -q '^# lookout: install or upgrade' &&",
    "tail -n 1 \"$T/install.sh\" | grep -qx 'main \"$@\"'; }; then",
    "rm -rf \"$T\"",
    say(M.NO_DOWNLOAD),
    "exit 1",
    "fi",
    "r=0; sh \"$T/install.sh\" --no-luci" .. ver .. " </dev/null || r=$?",
    "rm -rf \"$T\"; [ $r = 0 ] || exit 1",
    "where",
    "can || { " .. say(M.TOO_OLD) .. "; exit 1; }",
    "fi",
  }
  if link then
    lines[#lines + 1] = "if [ -x /bin/ubus ] && command -v dropbearkey >/dev/null; then"
    for _, l in ipairs(link) do lines[#lines + 1] = l end
    lines[#lines + 1] = "fi"
  end
  lines[#lines + 1] = "\"$L\" feeder " .. o.code:lower() .. " </dev/null"
  return A.script(lines)
end
-- what takes the pairing off the access point, pasted the same way: only on a box that is paired
-- (`lookout feeder` says so; anywhere else it changes nothing). On one that only shared its devices
-- (no dashboard) `lookout feeder off` says how to remove lookout too. ssh: the SSH link's user and
-- files go first (aplink.removal_command's lines)
function M.removal_command(o)
  local l = {
    WHERE,
    "where",
    "[ -n \"$L\" ] && \"$L\" feeder </dev/null 2>/dev/null | grep -qx 'paired: yes' || { echo '" .. M.NOT_PAIRED .. "' >&2; exit 1; }",
  }
  if o and o.ssh then
    local K = "/etc/sysupgrade.conf"
    local AL = require "lookout.aplink"
    l[#l + 1] = "rm -rf " .. AL.HOME .. "; rm -f " .. AL.ACL_PATH .. "; sed -i '/^" .. AL.USER .. ":/d' /etc/passwd /etc/group /etc/shadow"
    l[#l + 1] = "killall -HUP ubusd 2>/dev/null || :"
    l[#l + 1] = "sed -i '\\#^/etc/lookout-ap/$#d; \\#^/usr/share/acl\\.d/lookout-ap\\.json$#d' " .. K .. " 2>/dev/null || :"
  end
  l[#l + 1] = "\"$L\" feeder off </dev/null"
  return A.script(l)
end

return M
