-- aplive: the collector's side of the live join/leave feed (router/ap-listen.lua holds the streams,
-- apevents.lua the pure parts). apfeed.lua calls it at a few marked hook points; polling stays what
-- it was (signal, rates, bytes, radios), and the feed only makes joins, leaves and moves exact.
--
-- The listener: one background process for every access point that shares its devices and whose
-- interfaces a poll has found (the Master interfaces in its last radios: one stream each). Its job,
-- <run>/ap/listen.json, is written when it changes (the access points, their interfaces, the
-- address evidence, a Check); it is started when its heartbeat (<run>/ap/listen.pid) is missing or
-- older than DEAD_S, at most every RESTART (growing to its last while it keeps dying); with no access
-- point left the job goes and the listener stops by itself. It stops too when this process is gone.
--
-- What is read: each access point's spool (<run>/ap/<id>.live), every tick. An event is taken once
-- (apevents.accept: by the listener's boot and sequence, never older than this collector, never
-- older than MAX_AGE), so a restart of either never replays old events as news. Per device and
-- access point the last join or leave is kept (at most MAX_EV an access point), with its interface:
--   * a leave: the device stays listed for DROP_S (a short drop-out is not a leave and a join), then
--     goes from that access point's list, even when its last poll still lists it; a poll answered
--     after the leave that lists it again wins (it came back). The leave time is the event's, or,
--     for inactive-deauth (the access point gave up after not hearing it for minutes), the last
--     time it was heard. left(mac) keeps it for the offline list (left_at, left_why) and the leave line.
--   * a join (sta-authorized): a device not in the access point's last answer is listed at once,
--     with the band, SSID and channel of that interface and the exact association time (no signal
--     or rates until the next poll, which soon() asks for within seconds); one that is listed gets
--     the event's time as its association time (exact, so moves are timed to the second).
--   * a leave and a join on the same access point and interface within DROP_S: a drop-out that
--     polling would not see. One Logs line ("Dropped off Wi-Fi on Den for 9 s, then came back."),
--     at most roaming's EVENTS_HOUR a device an hour, only for a device with an address on this router.
--   * a band change (another interface of the same access point): a leave on the old interface and
--     a join on the new one, in either order, the old one's lines often a second or three after the
--     join (hostapd frees the station late). Not a drop-out: a leave from an interface other than
--     the one the device last joined is ignored, and a join on another interface than the leave's
--     only moves it there.
--   * hostapd sends inactive-deauth when it frees a station, both after a device's own disassoc
--     (a second later) and when it gave up on a quiet one (then first). Only the second is out of
--     range: inactive-deauth after a disassoc of the same leave keeps the leave's reason.
--   * a leave is taken only for a device this access point listed or that joined it (an access
--     point cannot crowd out the real ones with invented leaves).
-- Moves come out of apfeed's merge as before (aps.owners on the adjusted lists), so a move seen live
-- and then confirmed by the polls is one move, timed by the live association.
--
-- Public (hook points in apfeed.lua, normalize.lua, analytics/devices.lua, nodes.lua):
--   init(o)                          o = { run, base, pass_dir, exec, mono, name, event, pid }
--   tick(now, list, aps, listen)     each apfeed tick: list = nodes.ubus_list(), aps = apfeed's run states;
--                                    listen false: no listener (idle polling off and nobody looking)
--   doc(id, d, now) -> d'            an access point's document with its stations adjusted (no state change)
--   soon(id, a, now) -> bool         ask this access point now: a device joined since its last answer
--   flush(t, known)                  each merge: the drop-out lines (known(mac): it has an address here)
--   node(id) -> "on" | "off" | "needs_permission"     nodes[].live
--   left(mac) -> left_at, why | nil  when and why it left Wi-Fi, while it has not come back
--   leave_text(mac) -> text | nil    the Logs line for a leave the feed explained
--   state
local sys = require "lookout.sys"
local EV = require "lookout.apevents"
local json = sys.json

local M = {}
M.DROP_S = 20            -- a leave this short before a join on the same access point is a drop-out
M.MAX_AGE = 120          -- an event older than this when read is not news
M.DEAD_S = 30            -- the listener's heartbeat older than this: it is not running
M.RESTART = { 10, 30, 60, 300 }
M.MAX_EV = 512           -- devices followed per access point
M.KEEP_JOIN = 3600       -- a join kept this long (an association time to make exact)
M.KEEP_LEAVE = 1800      -- a leave kept at most this long (a poll that still lists it is older)
M.MAX_LEFT = 512         -- devices whose leave is kept (24 h)
M.SOON_S = 2             -- a join this old asks its access point (its details are ready by then)
M.SOON_EVERY = 10        -- at most one early poll an access point this often

local st = { nodes = {}, left = {}, drops = {}, lim = {}, job = nil, starts = 0, next_start = 0, started = nil }
M.state = st
local RUN, BASE, PASS, exec, mono_fn, name, event, PID, SINCE, EVENTS_HOUR

local function mono()
  local ok, v = pcall(mono_fn)
  return ok and tonumber(v) or sys.now()
end
local function path_ok(p) return type(p) == "string" and p:match("^/[%w%._/%-]*$") ~= nil and not p:find("..", 1, true) end
local function id_ok(s) return type(s) == "string" and s:match("^[%w][%w_%-]*$") ~= nil and #s <= 32 end
local function n(v) return type(v) == "number" and v or nil end

function M.init(o)
  o = o or {}
  RUN, BASE, PASS = o.run, o.base, o.pass_dir
  exec = o.exec            -- (nil: the listener is never started; the spools are still read)
  mono_fn = o.mono or sys.mono
  name = o.name or function(id) return id end
  event = o.event
  PID = o.pid or sys.getpid()
  EVENTS_HOUR = require("lookout.roaming").EVENTS_HOUR
  st.nodes, st.left, st.drops, st.lim, st.job, st.starts, st.next_start, st.started = {}, {}, {}, {}, nil, 0, 0, nil
  SINCE = mono()
end

------------------------------------------------------------------ the listener
local function dir() return RUN .. "/ap" end
local function heartbeat(now)
  local ok, p = pcall(json.parse, sys.readf(dir() .. "/listen.pid") or "")
  if not ok or type(p) ~= "table" or not n(p.pid) or not n(p.up) then return nil end
  if now - p.up > M.DEAD_S or now < p.up - 5 then return nil, p.pid end
  if not sys.stat("/proc/" .. math.floor(p.pid)) then return nil end
  return p
end

-- the interfaces to follow: the AP interfaces of its last radios (a poll found them "Master")
local function ifaces_of(a)
  local d = a and a.doc
  local l, seen = {}, {}
  for _, r in ipairs(d and type(d.radios) == "table" and d.radios or {}) do
    for _, b in ipairs(type(r) == "table" and type(r.bss) == "table" and r.bss or {}) do
      if type(b) == "table" and EV.ifname_ok(b.ifname) and not seen[b.ifname] then seen[b.ifname] = true; l[#l + 1] = b.ifname end
    end
  end
  table.sort(l)
  return #l > 0 and l or nil
end

local function ensure(now, job)
  local jobf = dir() .. "/listen.json"
  if not job then
    if st.job then sys.remove(jobf); st.job = nil end
    return
  end
  local text = json.stringify(job)
  if text ~= st.job then
    sys.mkdir(dir())
    if not sys.writef(jobf, text) then return end
    st.job = text
  end
  local hb, stale = heartbeat(now)
  if hb then
    -- (alive a while: a later death starts its back-off again)
    if st.started and now - st.started > 300 then st.starts = 0 end
    return
  end
  if now < st.next_start then return end
  -- a listener whose heartbeat stopped but whose process is still there: stopped first
  if stale then
    local cmd = sys.readf("/proc/" .. math.floor(stale) .. "/cmdline") or ""
    if cmd:find("ap-listen.lua", 1, true) then sys.kill(math.floor(stale), 15) end
  end
  if not exec or not path_ok(BASE) or not path_ok(jobf) then return end
  st.starts = st.starts + 1
  st.next_start = now + (M.RESTART[st.starts] or M.RESTART[#M.RESTART])
  st.started = now
  exec("(lua " .. BASE .. "/ap-listen.lua " .. jobf .. ") </dev/null >/dev/null 2>&1 &")
end

------------------------------------------------------------------ taking events
local function nodestate(id)
  local nd = st.nodes[id]
  if not nd then nd = { ev = {}, nev = 0 }; st.nodes[id] = nd end
  return nd
end
local function count(t) local c = 0; for _ in pairs(t) do c = c + 1 end; return c end

-- the few fields a held entry needs (the station as the access point last listed it)
local function small(s)
  if type(s) ~= "table" then return nil end
  return { ifname = s.ifname, radio = s.radio, ssid = s.ssid, band = s.band, channel = n(s.channel), assoc_at = n(s.assoc_at),
           seen_at = n(s.seen_at), connected_s = n(s.connected_s), assoc_id = n(s.assoc_id), standard = s.standard }
end

local function take(id, nd, e, a)
  local cur = nd.ev[e.m]
  if e.k == "join" then
    -- (a leave on another interface of this access point, then this join: a band change)
    if cur and cur.k == "leave" and cur.i == e.i and e.u - cur.u <= M.DROP_S and cur.r ~= "out_of_range" then
      st.drops[#st.drops + 1] = { mac = e.m, node = id, s = e.u - cur.u, t = e.t }
    end
    nd.ev[e.m] = { k = "join", u = e.u, t = e.t, i = e.i }
    st.left[e.m] = nil
    nd.soon = e.u
  elseif e.k == "leave" then
    -- the old interface letting go after a band change (before or after the join): not a leave
    if cur and cur.k == "join" and cur.i ~= e.i then return end
    local s = a and a.doc and type(a.doc.stations) == "table" and a.doc.stations[e.m]
    -- (only a device it listed or that joined it)
    if not cur and not s then return end
    if cur and cur.k == "leave" and e.u - cur.u <= 5 then
      -- (one leave sends two or three lines: disassoc twice, then inactive-deauth when hostapd
      -- frees the station a second later; inactive-deauth first, then disassoc, when it gave up)
      if e.r and not cur.r and e.r ~= "out_of_range" then cur.r = e.r end
    else
      nd.ev[e.m] = { k = "leave", u = e.u, t = e.t, r = e.r, i = e.i, s = small(s) or (cur and cur.s) }
      cur = nd.ev[e.m]
    end
    -- inactive-deauth comes minutes after the device went quiet: it left when it was last heard
    local u, t = cur.u, cur.t
    if cur.r == "out_of_range" and cur.s and cur.s.seen_at and cur.s.seen_at < cur.u then
      t = t and math.floor(t - (cur.u - cur.s.seen_at) + 0.5); u = cur.s.seen_at
    end
    st.left[e.m] = { t = t, u = u, eu = cur.u, r = cur.r, node = id }
  end
end

local function prune(nd, now)
  for mac, e in pairs(nd.ev) do
    if (e.k == "join" and now - e.u > M.KEEP_JOIN) or (e.k == "leave" and now - e.u > M.KEEP_LEAVE) then nd.ev[mac] = nil end
  end
  local c = count(nd.ev)
  while c > M.MAX_EV do
    local om, ou
    for mac, e in pairs(nd.ev) do if not ou or e.u < ou then om, ou = mac, e.u end end
    nd.ev[om] = nil; c = c - 1
  end
end

local function read_spool(id, nd, a, now)
  local p = dir() .. "/" .. id .. ".live"
  -- (unchanged since the last read: nothing new. The listener replaces it (tmp + rename) at most
  -- twice a second, so a file written this second or the last is read again whatever it looks like)
  local fs = sys.stat(p)
  local sig = fs and (tostring(fs.mtime) .. ":" .. tostring(fs.size) .. ":" .. tostring(fs.ino)) or nil
  if sig and sig == nd.sig and nd.spool ~= nil and fs.mtime and sys.time() - fs.mtime >= 2 then return end
  nd.sig = sig
  local d = EV.decode(sys.readf(p) or "", id)
  nd.spool = d
  if not d then return end
  for _, e in ipairs(d.events) do
    if EV.accept(nd.cur, e, { boot = d.boot, now = now, since = SINCE, max_age = M.MAX_AGE }) then take(id, nd, e, a) end
    -- (seen, taken or not: the next read starts after it)
    if not nd.cur or nd.cur.boot ~= d.boot or e.s > nd.cur.seq then nd.cur = { boot = d.boot, seq = e.s, u = e.u } end
  end
  if not nd.cur or nd.cur.boot ~= d.boot then nd.cur = { boot = d.boot, seq = d.seq, u = nd.cur and nd.cur.u or -1 } end
end

function M.tick(now, list, aps, listen)
  if not RUN then return end
  now = now or mono()
  local job = { v = 1, run = RUN, pass_dir = PASS, parent = PID, aps = {}, neigh = {} }
  local keep = {}
  for _, x in ipairs(list or {}) do
    local a = aps and aps[x.id]
    local nd = nodestate(x.id)
    nd.ifaces = ifaces_of(a) or nd.ifaces
    keep[x.id] = true
    -- (an access point running lookout sends its own changes: no hostapd stream to follow there)
    if listen ~= false and x.via ~= "lookout" and nd.ifaces and x.addr and x.mac and id_ok(x.id) and #job.aps < 8 then
      job.aps[#job.aps + 1] = { id = x.id, addr = x.addr, port = x.port or (x.transport == "ssh" and 22 or 80), mac = x.mac, dev = x.dev, user = x.user, ifaces = nd.ifaces,
                                chk = a and a.checked or nil, transport = x.transport == "ssh" and "ssh" or nil }
      if x.how == "neigh" or x.how == "lease" then job.neigh[x.addr] = x.mac end
      nd.listen = true
    else
      nd.listen = false
    end
    read_spool(x.id, nd, a, now)
    prune(nd, now)
  end
  for id in pairs(st.nodes) do
    if not keep[id] then st.nodes[id] = nil; if id_ok(id) then sys.remove(dir() .. "/" .. id .. ".live") end end
  end
  ensure(now, #job.aps > 0 and job or nil)
  -- a leave answered for since: a poll after it lists the device on one of them (it came back
  -- without a join event, or is elsewhere)
  for mac, l in pairs(st.left) do
    for _, x in ipairs(list or {}) do
      local d = aps and aps[x.id] and aps[x.id].doc
      if d and d.state == "ok" and n(d.up) and d.up > (l.eu or l.u or 0) + 1 and type(d.stations) == "table" and d.stations[mac] then st.left[mac] = nil; break end
    end
  end
  -- the leaves kept for the offline list: 24 h, MAX_LEFT
  local c = 0
  for mac, l in pairs(st.left) do if l.u and now - l.u > 86400 then st.left[mac] = nil else c = c + 1 end end
  while c > M.MAX_LEFT do
    local om, ou
    for mac, l in pairs(st.left) do if not ou or (l.u or 0) < ou then om, ou = mac, l.u or 0 end end
    st.left[om] = nil; c = c - 1
  end
end

------------------------------------------------------------------ the merge
local function where(d, ifn)
  for _, r in ipairs(type(d.radios) == "table" and d.radios or {}) do
    for _, b in ipairs(type(r) == "table" and type(r.bss) == "table" and r.bss or {}) do
      if type(b) == "table" and b.ifname == ifn then return r, b end
    end
  end
end

function M.doc(id, d, now)
  local nd = st.nodes[id]
  if not nd or not next(nd.ev) or type(d) ~= "table" or type(d.stations) ~= "table" then return d end
  now = now or mono()
  local at = n(d.state == "ok" and d.up or d.last_ok) or n(d.up)
  if not at then return d end
  local out
  local function put(mac, v)
    if not out then out = {}; for k, x in pairs(d.stations) do out[k] = x end end
    out[mac] = v
  end
  for mac, e in pairs(nd.ev) do
    local s = d.stations[mac]
    if e.k == "leave" then
      if s and at > e.u + 1 then
        -- answered after the leave and still listed: it came back
      elseif now - e.u < M.DROP_S and e.r ~= "out_of_range" then
        -- (a short drop-out keeps its place: listed as it was until DROP_S has passed)
        if not s and e.s then local c = {}; for k, v in pairs(e.s) do c[k] = v end; put(mac, c) end
      elseif s then
        put(mac, nil)
      end
    elseif e.k == "join" then
      if s then
        if e.u >= at - 1 or (n(s.assoc_at) and math.abs(s.assoc_at - e.u) <= 5) then
          if s.assoc_at ~= e.u then
            local c = {}
            for k, v in pairs(s) do c[k] = v end
            c.assoc_at = e.u
            if e.u >= at - 1 then
              c.connected_s = math.max(0, math.floor(now - e.u)); c.seen_at = math.max(n(c.seen_at) or e.u, e.u)
              -- (joined another interface since the answer: a band change; listed there)
              if c.ifname ~= e.i then
                local r, b = where(d, e.i)
                if r then c.ifname, c.radio, c.ssid, c.band, c.channel = e.i, r.phy or r.id, b and b.ssid, r.band, n(r.channel) end
              end
            end
            put(mac, c)
          end
        end
      elseif e.u > at - 2 then
        -- joined after the last answer: listed now, without signal or rates until the next one
        local r, b = where(d, e.i)
        put(mac, { ifname = e.i, radio = r and (r.phy or r.id), ssid = b and b.ssid, band = r and r.band, channel = r and n(r.channel),
                   assoc_at = e.u, seen_at = e.u, connected_s = math.max(0, math.floor(now - e.u)), src = "live" })
      end
    end
  end
  if not out then return d end
  local c = {}
  for k, v in pairs(d) do c[k] = v end
  c.stations = out
  return c
end

function M.soon(id, a, now)
  local nd = st.nodes[id]
  if not nd or not nd.soon or not a or not a.doc then return false end
  local at = n(a.doc.up)
  if at and at >= nd.soon then nd.soon = nil; return false end   -- (answered since)
  if now - nd.soon < M.SOON_S or (nd.soon_at and now - nd.soon_at < M.SOON_EVERY) then return false end
  nd.soon, nd.soon_at = nil, now
  return true
end

-- the drop-out lines, at most EVENTS_HOUR a device an hour (roaming's limit), for a device with an
-- address on this router
function M.flush(t, known)
  local l = st.drops
  if #l == 0 then return end
  st.drops = {}
  if not event then return end
  for _, x in ipairs(l) do
    if not known or known(x.mac) then
      local lim = st.lim[x.mac]
      if not lim or t - lim.since >= 3600 then lim = { since = t, n = 0 }; st.lim[x.mac] = lim end
      lim.n = lim.n + 1
      local s = math.max(1, math.floor(x.s + 0.5))
      if lim.n <= EVENTS_HOUR then
        pcall(event, x.mac, "leave", "Dropped off Wi-Fi on " .. name(x.node) .. " for " .. s .. " s, then came back.")
      elseif lim.n == EVENTS_HOUR + 1 then
        pcall(event, x.mac, "leave", "Keeps dropping off Wi-Fi: not logged for the rest of this hour.")
      end
    end
  end
  for mac, lim in pairs(st.lim) do if t - lim.since >= 3600 then st.lim[mac] = nil end end
end

function M.node(id)
  local nd = st.nodes[id]
  if not nd or not nd.listen or not nd.spool then return "off" end
  local now = mono()
  if now - nd.spool.up > M.DEAD_S then return "off" end
  if nd.spool.state == "on" then return "on" end
  if nd.spool.state == "needs_permission" then return "needs_permission" end
  return "off"
end

-- last_seen: when this router last listed it (Unix s). The leave belongs to that visit only when it
-- is no more than LEFT_GAP before it (listed DROP_S after a leave, or minutes after the device went
-- quiet when the access point gave up on it): an older one is from an earlier visit
M.LEFT_GAP = 600
function M.left(mac, last_seen)
  local l = st.left[mac]
  if not l or not l.t then return nil end
  if last_seen and (l.t < last_seen - M.LEFT_GAP or l.t > last_seen + 60) then return nil end
  return math.floor(l.t), l.r
end

local TEXT = { left = "Disconnected from Wi-Fi. The device ended the connection.",
               out_of_range = "Disconnected from Wi-Fi. It went out of range." }
function M.leave_text(mac)
  local l = st.left[mac]
  -- (only for the leave that made it go now: it goes DROP_S after the event, at once when out of range)
  if not l or not l.r or not l.eu or mono() - l.eu > M.DROP_S + 40 then return nil end
  return TEXT[l.r]
end

return M
