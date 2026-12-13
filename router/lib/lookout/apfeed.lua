-- apfeed: the connected access points (Round C of several access points). An access point the
-- owner named (nodes.lua) and set up to share its station list (Settings › Access points › "Show
-- which devices are on it": `config ap` with `source 'ubus'`) is asked for its radios and stations
-- by router/ap-poll.lua (the protocol is aps.lua); this module decides when, starts the helper in
-- the background, reads what it wrote and merges the stations with this router's own.
--
-- When: one helper run per round for every access point that is due, never waited for (the 2 s
-- cycle goes on; a run not finished in ROUND_S is given up and counts as no answer for each).
-- Every EVERY seconds while the dashboard is open, IDLE otherwise (cfg.ap_poll_idle '0': not at
-- all while nobody looks; the default polls, so roams and "link unknown" stay true); after a
-- failed poll the wait grows (BACKOFF, then SLOWEST). The owner's Check (op=ap_check) leaves
-- <run>/ap/<id>.check, which makes that one due at once. Intervals run on the uptime clock.
-- Only on a router (an access point's own lookout reads its own radios); a node that is a
-- confirmed lookout is never asked over ubus (one source per node: nodes.ubus_list leaves it out).
--
-- The merge: this router's radios are one node among the others ("self"). Each MAC that more
-- than one node claims goes to one owner (aps.owners: newest association, then the one that
-- heard it last; a node whose poll failed keeps its devices for aps.GRACE). A device whose owner
-- is an access point that stopped answering, or is no longer ours to read (auth, ...), and that
-- still has an address on this router, stays a Wi-Fi device of that access point for HOLD_S
-- after it was last claimed, with no signal or rate ("link unknown" on the page; `held`), so it
-- does not vanish because its access point did. WDS stations (a repeater) are the access point's
-- uplink, not devices. An owner change between two merges is a move (a roam), and so is a device
-- that drops off one node and turns up on another within REJOIN_S (the old one stopped listing it
-- before the new one's answer came in; on the same node it only reconnected). Its time is the new
-- association's, from the answer (normalised on receipt), else the merge's. roaming.lua keeps the
-- moves (24 h, saved with hist.json), each device's signal per node, today's counts, and the Logs
-- lines (one per run of moves; at most a few a device an hour). A device with no address on this
-- router has none of it (an access point could list any MAC).
--
-- A feeder's joins and leaves (feedc.lua: events, on this router's uptime clock) are taken once,
-- when its answer is read (settle), and used at the next merge: a device that moved between
-- feeders is moved at the time it joined the new one, also when it went A -> B -> A between two
-- polls (each join a move), and no earlier than it left the old one. A move from events at or
-- before the device's last recorded move is not made (it is one already counted, or one too old
-- to place). The feed's cursor (boot, seq) is this module's: kept once settle has taken the
-- events (st.aps[id].cursor, and <run>/ap/<id>.cursor so a restart of the collector keeps it),
-- handed to ap-poll.lua with each job. Without one (first answer, this router started again, the
-- way of asking changed) the answer brings no events (feedc.lua), so nothing is replayed.
--
-- Specs: the last good answer's node facts that tell whether lookout fits on it (storage, memory,
-- OpenWrt release: aps.can_host) are kept in <run>/ap/<id>.specs; actions.lua (ap_pair) reads them.
--
-- Traffic: a remote station's speed comes from the access point's own byte counters (rate source
-- "ap"): the bytes between two answers of the same access point for the same association on the
-- same interface, over the time between them on the access point's clock (its uptime, whole
-- seconds; this router's receipt times when they agree within that rounding, or when it sends
-- none). It is the average over one poll (10 s while the dashboard is open, 60 s otherwise). No
-- speed after a move, a band change, a new association, a restart of the access point or a
-- counter that went back; none above RATE_MAX, and none above the station's link rate (the higher
-- of the two answers'; an MLO station's links add up, so not for it); none once the answer is older
-- than RATE_STALE poll windows. One sample is kept per station per access point (st.rate).
-- Without one, devices.lua falls back to this router's connection counters (L.flowrate) as for a
-- device behind a switch. The access point's counters also give the link: band, channel, signal,
-- link rates, retries.
--
-- Public:
--   init(L, o)          o (tests): { on, exec, mono, base, run, pass_dir, idle }
--   tick(t, live, list) list = nodes.ubus_list(): { { id, name, mac, addr, how, dev, user, port, via } }
--                       via "lookout": lookout runs on it as a feeder (feedc.lua: op=feed, its joins
--                       and leaves come with exact times), else "ubus" (aps.lua)
--   merge(up, st, ctx) -> stations      st = this router's wifi_p:stations(); ctx = { mac2ip, v6only?, now = t }
--                       every station this router or an access point owns, keyed by MAC; an access
--                       point's: { node, node_name, radio = "<id>:<phy>", ifname, ssid, band, channel,
--                       signal, noise, tx_rate, rx_rate, inactive_ms, connected_s, standard,
--                       tx_packets, tx_retries, tx_failed, assoc_id, age_s, held?, ap_down?, ap_up? }
--                       ap_down / ap_up: its speed (bit/s) from the access point's byte counters (ap_rate)
--   ap_rate(p, s) -> down, up, window | nil, why   the speed between a kept sample p and a station s of
--                       the next answer (st.rate's sample: { at, ap, rx, tx, ifn, aid, txr, rxr })
--   radios() -> { radio }               the access points' radios, schema v2 radio + node, busy_pct
--   node(id, t) -> fields for nodes[]   state, code, why, last_ok, last_poll, checked, uptime_s, load1,
--                                       mem_*, firmware, model, stations, radios, via, ports, flash_total_kb,
--                                       flash_avail_kb, target, rootfs_type, os_version (the last known: specs).
--                                       state: ok | stale | down | auth | unsupported | https_only | moved |
--                                       invalid | setup | old | newer | wrong_key | no_ssh
--                                       (the SSH link's: another key answered at its address; this router
--                                       has no SSH client; the box's report is older than this router's)
--                                       (old: its lookout cannot share yet; newer: it speaks a newer version
--                                       than this router's lookout)
--                                       (auth before any good answer: the setup command not run yet);
--                                       code (nodes[].why with stale): helper (this router could not ask
--                                       it this time) | not_asked (not asked for GRACE: no address, or
--                                       idle polling off). checked: the wall time the round a Check asked
--                                       for started (op=ap_check's `asked` <= it once that round is read)
--   feed_ok(id) -> bool                 its last poll read its devices
--   roams(mac) -> { { ts, from, to, band, signal_dbm, signal_before_dbm } } | nil   (roaming.moves)
--   roam_sig(mac) -> { step, t, len, nodes = { { id, v } } } | nil  its signal per node (roaming.series)
--   roams_today(mac) -> n | nil                                      its moves today (roaming.today)
--   roaming(t) -> roaming.summary() | nil                           today's moves; nil with no access point connected
--   uplinks() -> { [mac] = { node, band, signal_dbm } }     WDS stations seen (repeaters)
--   health() -> { item }                one ap_feed item (nodes.health adds it)
--   due(a, now, live, idle) -> bool     wait(fails) -> s     job(list, o) -> job table     cmd(...)
--   state                               { aps = { id -> run state }, round }
local sys = require "lookout.sys"
local A = require "lookout.aps"
local RM = require "lookout.roaming"
local FC = require "lookout.feedc"
local LIVE = require "lookout.aplive"   -- live feed: joins and leaves as they happen (aplive.lua)
local json = sys.json

local M = {}
M.EVERY, M.IDLE = 10, 60         -- seconds between polls while watched / while nobody looks
M.BACKOFF = { 10, 30, 60, 120 }; M.SLOWEST = 300   -- after a failed poll
M.ROUND_S = 20                   -- a helper run not finished in this long is given up (its own limit is 10 s)
M.DEADLINE_S = 8                 -- the helper's deadline for one run
M.STALE_S = 180                  -- a good answer older than this reads as stale
M.HOLD_S = 1800                  -- a device of an access point that stopped answering stays listed this long
M.REJOIN_S = 120                 -- gone from one node, on another within this long: it moved
M.MAX = 8                        -- access points asked (ap-poll.lua's own limit)
M.SELF = "self"                  -- this router's radios as a node
M.MAX_STATIONS = 512             -- the access points' stations taken in all (a flood stops here)
M.RATE_MAX = 10e9                -- bit/s: a speed above this from an access point's counters is a glitch
M.RATE_STALE = 2.5               -- a speed is shown this many poll windows after its answer, then none

local st = { aps = {}, round = nil, n = 0, prev = {}, last = {}, gone = {}, sig = {}, up = {}, left = {}, rate = {} }
M.state = st
local cfg, RUN, BASE, PASS, on, exec, mono_fn, idle_on, event, ROUND_FILE, DASH
local age_out

local function mono()
  local ok, v = pcall(mono_fn)
  return ok and tonumber(v) or sys.now()
end
local function path_ok(p) return type(p) == "string" and p:match("^/[%w%._/%-]*$") ~= nil and not p:find("..", 1, true) end

------------------------------------------------------------------ schedule
function M.wait(fails)
  if not fails or fails < 1 then return M.EVERY end
  return M.BACKOFF[fails] or M.SLOWEST
end
-- now: the uptime clock. A good one is asked at the watched pace as soon as someone looks;
-- nobody looking and idle polling off: only when asked (check)
function M.due(a, now, live, idle)
  if a.check then return true end
  if not live and idle == false then return false end
  if a.next == nil or now >= a.next then return true end
  return live and (a.fails or 0) == 0 and a.ok_m ~= nil and now - a.ok_m >= M.EVERY
end

-- the helper's job: only checked values (ap-poll.lua checks them again)
function M.job(list, o)
  local aps, neigh = {}, {}
  for _, x in ipairs(list) do
    if #aps >= M.MAX then break end
    if A.id_ok(x.id) and x.addr and x.mac then
      local via = x.via == "lookout" and "lookout" or nil
      local ssh = x.transport == "ssh" or nil
      aps[#aps + 1] = { id = x.id, addr = x.addr, port = x.port or (ssh and 22 or via and 8080 or 80), mac = x.mac, dev = A.ifname_ok(x.dev) and x.dev or nil,
                        user = not via and not ssh and x.user or nil, via = via, cursor = via and FC.cursor(x.cursor) or nil, dash = via and o.dash or nil,
                        transport = ssh and "ssh" or nil }
      -- (an address found in the neighbour table or the leases for this MAC; a typed or remembered
      -- one is no evidence: ap-poll.lua then needs the ARP table to agree)
      if x.how == "neigh" or x.how == "lease" then neigh[x.addr] = x.mac end
    end
  end
  if #aps == 0 then return nil end
  return { run = o.run, pass_dir = o.pass_dir, deadline_s = M.DEADLINE_S, aps = aps, neigh = neigh }
end

-- the background line: ap-poll.lua's "<id> <state>" lines land in `out` when it is done
function M.cmd(base, jobf, out)
  for _, p in ipairs({ base, jobf, out }) do if not path_ok(p) then return nil end end
  return "(lua " .. base .. "/ap-poll.lua " .. jobf .. " > " .. out .. ".tmp 2>/dev/null; mv " .. out .. ".tmp " .. out .. ") </dev/null >/dev/null 2>&1 &"
end

------------------------------------------------------------------ reading what the helper wrote
local STATES = { ok = true, down = true, auth = true, unsupported = true, https_only = true, invalid = true, moved = true, old = true, newer = true,
                 wrong_key = true, no_ssh = true }
M.SPECS = { "flash_total_kb", "flash_avail_kb", "mem_total_bytes", "mem_avail_bytes", "target", "rootfs_type", "os_version" }
M.EVQ = 512                      -- a feeder's joins and leaves waiting for the next merge
local function readdoc(id)
  local p = RUN .. "/ap/" .. id .. ".json"
  local s = sys.stat(p)
  if not s or (s.size or 0) > A.MAX_ANSWER * 2 then return nil end
  local ok, d = pcall(json.parse, sys.readf(p) or "")
  if not ok or type(d) ~= "table" or d.id ~= id or d.v ~= 1 or not STATES[d.state] then return nil end
  return d
end

-- (a.ever: it has answered with its devices once, since it was set up here; kept in <run>/ap/<id>.ever
-- so a restart of the collector does not forget it. Before that, a refused sign-in is the setup
-- command not run yet, not a sign-in that went away)
local function ever_file(id) return RUN .. "/ap/" .. id .. ".ever" end
-- ... and next to its password, once (a write to flash per access point, never again while it is
-- there): the run directory is empty after this router restarts, and a sign-in refused then must
-- still read as one that went away (the banner), not as the setup command never run
local function ever_kept(id) return PASS and (PASS:gsub("/+$", "")) .. "/ap-" .. id .. ".ever" end
local function cursor_file(id) return RUN .. "/ap/" .. id .. ".cursor" end
local function specs_file(id) return RUN .. "/ap/" .. id .. ".specs" end
-- the feed's cursor this collector has taken the events up to: { mac, boot, seq } (bound to the MAC)
local function cursor_of(a, id)
  if a.cursor == nil and RUN and A.id_ok(id) then
    local c = sys.loadjson(cursor_file(id), nil)
    a.cursor = type(c) == "table" and c.mac == a.mac and FC.cursor(c) or false
  end
  return a.cursor or nil
end
local function settle(a, now, doc, live)
  a.doc, a.polled = doc, sys.time()
  if a.check_round and st.round and a.check_round == st.round.n then a.checked, a.check_round = st.round.t, nil end
  if doc.state == "ok" then
    -- a feeder's joins and leaves: each answer brings only the ones after the cursor (feedc.lua);
    -- the cursor moves only now that they are taken
    if type(doc.events) == "table" and #doc.events > 0 then
      local q = a.evq or {}
      for _, e in ipairs(doc.events) do if #q < M.EVQ then q[#q + 1] = e end end
      a.evq = q
    end
    local c = doc.via == "lookout" and FC.cursor(doc) or nil
    if c and doc.id and RUN then
      a.cursor = c
      sys.writef(cursor_file(doc.id), json.stringify({ mac = a.mac, boot = c.boot, seq = c.seq }))
    end
    -- what tells whether lookout fits on it (a device list sign-in reads them; a feeder sends none)
    local nd = type(doc.node) == "table" and doc.node or {}
    if nd.flash_avail_kb ~= nil or nd.os_version ~= nil then
      local sp = {}
      for _, k in ipairs(M.SPECS) do sp[k] = nd[k] end
      a.specs = sp
      if doc.id and RUN then sys.writef(specs_file(doc.id), json.stringify(sp)) end
    end
    if not a.ever and doc.id and RUN then
      sys.writef(ever_file(doc.id), "1\n")
      local k = A.id_ok(doc.id) and ever_kept(doc.id)
      if k and sys.stat(PASS) and not sys.stat(k) then sys.writef(k, "1\n") end
    end
    a.fails, a.ok_m, a.ever = 0, now, true
    a.next = now + (live and M.EVERY or M.IDLE)
  else
    a.fails = (a.fails or 0) + 1
    a.next = now + M.wait(a.fails)
  end
end

-- the answer read before, still there (this round wrote nothing new for it: a round can follow
-- the last within a second, after a Check)
local function same(d, was) return was ~= nil and d.t == was.t and d.up == was.up end
-- written by this round: stamped on the uptime clock (ap-poll.lua's now(), the clock r.m is on)
-- no earlier than the round began; a step of the wall clock changes nothing
local function fresh(d, r) local u = tonumber(d.up); return u ~= nil and u >= r.m - 1 end

local function finish_round(now, live)
  local r = st.round
  local s = sys.stat(r.out)
  if not s then
    if now - r.m <= M.ROUND_S then return end
    -- given up: no answer from any of them this time
    sys.remove(r.out .. ".tmp")
    for _, id in ipairs(r.ids) do
      local a = st.aps[id]
      if a then
        local d = readdoc(id)
        if d and fresh(d, r) and not same(d, a.read) then a.read = { t = d.t, up = d.up }
        else d = { v = 1, id = id, state = "down", why = "no answer in time", up = now, t = sys.time(), last_ok = a.doc and a.doc.last_ok } end
        settle(a, now, A.carry(d, a.doc), live)
      end
    end
  else
    sys.remove(r.out)
    for _, id in ipairs(r.ids) do
      local a = st.aps[id]
      if a then
        local d = readdoc(id)
        if d and fresh(d, r) and not same(d, a.read) then a.read = { t = d.t, up = d.up }
        else
          -- the helper wrote nothing for it (it crashed, ran out of memory or room in /tmp): this
          -- router's failure, not the access point's. Its last devices are carried as after a
          -- missed answer, and it reads as stale (code helper), never as the access point's fault
          d = { v = 1, id = id, state = "down", why = "no answer written", code = "helper", up = now, t = sys.time(), last_ok = a.doc and a.doc.last_ok }
        end
        settle(a, now, A.carry(d, a.doc), live)
      end
    end
  end
  st.round = nil
end

------------------------------------------------------------------ the collector's side
-- one not asked (no address, or idle polling off while nobody looks) keeps its last answer only
-- for aps.GRACE: then it reads as no answer (stale, code not_asked), so its devices are held for
-- HOLD_S and then go, as for one that stopped answering
age_out = function(id, a, now)
  local d = a and a.doc
  if not d or d.code == "not_asked" then return end
  local at = d.state == "ok" and tonumber(d.up) or tonumber(d.last_ok)
  if not at or now - at <= A.GRACE then return end
  a.doc = { v = 1, id = id, state = "down", why = "not asked", code = "not_asked", up = now, t = sys.time(), last_ok = at }
end
M.age_out = age_out

function M.tick(t, live, list)
  if not on then return end
  local now = mono()
  -- live feed: listener, spools (aplive.lua); with idle polling off nobody looking means no listener either
  local quiet = not live and idle_on == false
  pcall(LIVE.tick, now, list, st.aps, not quiet)
  if st.round then finish_round(now, live); if st.round then return end end
  list = list or {}
  local keep = {}
  for _, x in ipairs(list) do
    keep[x.id] = true
    local a = st.aps[x.id]
    if not a then a = { fails = 0 }; st.aps[x.id] = a end
    a.name, a.mac, a.addr = x.name, x.mac, x.addr
    -- another way of asking it (ubus <-> lookout): the same node, so no device is listed twice and
    -- none moves; the last answer's devices stay until the new way answers. Only the cursor goes.
    local via = x.via == "lookout" and "lookout" or "ubus"
    if a.via and a.via ~= via and A.id_ok(x.id) then
      sys.remove(RUN .. "/ap/" .. x.id .. ".session"); sys.remove(cursor_file(x.id)); a.evq, a.cursor = nil, false
    end
    a.via = via
    local chk = RUN .. "/ap/" .. x.id .. ".check"
    if sys.stat(chk) then sys.remove(chk); a.check = true end
  end
  -- one no longer connected (removed, back to ping only, a lookout now) leaves its state behind,
  -- and its files go (a round that was running when Stop or Remove deleted them wrote them again)
  for id in pairs(st.aps) do
    if not keep[id] then
      st.aps[id] = nil
      if A.id_ok(id) then
        for _, e in ipairs({ ".json", ".json.tmp", ".session", ".session.tmp", ".ever", ".check", ".cursor", ".specs",
                             ".home/.ssh/known_hosts", ".home/.ssh/known_hosts.tmp", ".home/.ssh", ".home",
                             ".listen/.ssh/known_hosts", ".listen/.ssh", ".listen" }) do sys.remove(RUN .. "/ap/" .. id .. e) end
      end
    end
  end
  local due = {}
  for _, x in ipairs(list) do
    local a = st.aps[x.id]
    if a.ever == nil then a.ever = sys.stat(ever_file(x.id)) ~= nil or (A.id_ok(x.id) and sys.stat(ever_kept(x.id)) ~= nil) end
    local can = x.addr and x.mac
    if can and (M.due(a, now, live, idle_on) or (not quiet and LIVE.soon(x.id, a, now))) then due[#due + 1] = x   -- (live feed: a join asks now)
    elseif not can or quiet then age_out(x.id, a, now) end
  end
  if #due == 0 then return end
  for _, x in ipairs(due) do if x.via == "lookout" then x.cursor = cursor_of(st.aps[x.id], x.id) end end
  local job = M.job(due, { run = RUN, pass_dir = PASS, dash = DASH })
  if not job then return end
  sys.mkdir(RUN .. "/ap")
  st.n = st.n + 1
  local jobf, out = RUN .. "/ap/job.json", RUN .. "/ap/round." .. st.n
  sys.remove(RUN .. "/ap/round." .. (st.n - 1)); sys.remove(RUN .. "/ap/round." .. (st.n - 1) .. ".tmp")
  local cmd = M.cmd(BASE, jobf, out)
  if not cmd or not sys.writef(jobf, json.stringify(job)) then return end
  local ids = {}
  for _, j in ipairs(job.aps) do
    local a = st.aps[j.id]
    ids[#ids + 1] = j.id
    if a.check then a.check_round = st.n end   -- (its answer is the one a Check waits for)
    a.check = nil
  end
  sys.remove(out)
  st.round = { m = now, t = sys.time(), out = out, ids = ids, n = st.n }
  exec(cmd)
end

------------------------------------------------------------------ the merge
local function n(v) return type(v) == "number" and v or nil end
local function rid(id, phy) return id .. ":" .. tostring(phy or "?") end
-- a node's run state, when its document can be read for stations (a good answer, or one carried
-- through a failed poll for aps.GRACE)
local function docs()
  local out = {}
  for id, a in pairs(st.aps) do
    local d = a.doc
    if d and type(d.stations) == "table" then out[#out + 1] = { id = id, a = a, d = LIVE.doc(id, d) } end   -- (live feed: joins and leaves since the answer)
  end
  table.sort(out, function(x, y) return x.id < y.id end)
  return out
end

------------------------------------------------------------------ speeds from the access point's counters
-- p: the sample kept from an earlier answer of the same access point (or nil); s: the station in
-- this answer. -> down, up (bit/s, from the device's side: the access point's tx is its download),
-- the window (s) | nil, why
function M.ap_rate(p, s)
  if type(p) ~= "table" then return nil, "first" end
  local at, ap, rx, tx = n(s.read_at), n(s.read_ap), n(s.rx_bytes), n(s.tx_bytes)
  if not (at and rx and tx and n(p.at) and n(p.rx) and n(p.tx)) then return nil, "no counters" end
  if s.ifname ~= p.ifn then return nil, "interface" end
  -- (the same association: its time on the access point's clock to within a few seconds of rounding)
  local aid = n(s.assoc_id)
  if (aid or p.aid) and not (aid and p.aid and math.abs(aid - p.aid) <= 3) then return nil, "association" end
  if ap and p.ap and ap < p.ap then return nil, "restarted" end
  if rx < p.rx or tx < p.tx then return nil, "went back" end
  -- the access point's clock, in whole seconds; this router's receipt times are finer, used when
  -- they agree with it to within its rounding (a slow answer would otherwise stretch the window)
  local dt = at - p.at
  if ap and p.ap and math.abs(dt - (ap - p.ap)) > 1.5 then dt = ap - p.ap end
  if dt < 1 then return nil, "too close" end
  local down, upr = (tx - p.tx) * 8 / dt, (rx - p.rx) * 8 / dt
  if down > M.RATE_MAX or upr > M.RATE_MAX then return nil, "too large" end
  -- no faster than its link (the higher of the two answers' link rates); an MLO station's links add up
  if type(s.links) ~= "table" then
    local lt, lr = math.max(n(s.tx_rate) or 0, n(p.txr) or 0), math.max(n(s.rx_rate) or 0, n(p.rxr) or 0)
    if lt > 0 and down > lt then down = lt end
    if lr > 0 and upr > lr then upr = lr end
  end
  return math.floor(down + 0.5), math.floor(upr + 0.5), dt
end

-- the same reading of its counters: by the access point's clock when both have it (a feeder can
-- answer twice from one document; this router's receipt times then differ by the network's jitter)
local function same_read(r, s)
  local ap = n(s.read_ap)
  if r.ap and ap then return r.ap == ap end
  return r.at == n(s.read_at)
end

-- an answer's stations against the samples kept for that access point: a new reading replaces
-- the kept one, with the speed between them; a station it no longer lists loses its sample (one
-- per station per access point, never more)
local function rate_step(id, d)
  local R = st.rate[id]
  if not R then R = {}; st.rate[id] = R end
  local sts = d.stations
  for mac in pairs(R) do if type(sts[mac]) ~= "table" then R[mac] = nil end end
  for mac, s in pairs(sts) do
    if type(s) == "table" and not s.uplink then
      local at, p = n(s.read_at), R[mac]
      if at and n(s.rx_bytes) and n(s.tx_bytes) and not (p and same_read(p, s)) then
        local dn, upr, win = M.ap_rate(p, s)
        if dn and dn > 0 and win and win > 0 then
          st.wbytes_by = st.wbytes_by or {}
          st.wbytes_by[id] = (st.wbytes_by[id] or 0) + dn * win / 8
        end
        R[mac] = { at = at, ap = n(s.read_ap), rx = s.rx_bytes, tx = s.tx_bytes, ifn = s.ifname, aid = n(s.assoc_id),
                   txr = n(s.tx_rate), rxr = n(s.rx_rate), down = dn, up = upr, win = win }
      elseif not at then R[mac] = nil end
    end
  end
end
M.rate_step = rate_step   -- for the unit tests
-- Drain accumulated client Wi-Fi download bytes from wired-backhaul APs.
-- APs linked to this router over wireless backhaul (WDS/repeater) are skipped so their traffic
-- is not double-counted alongside this router's own Wi-Fi TX counters.
function M.take_wifi_bytes()
  local by = st.wbytes_by
  if not by then return 0 end
  st.wbytes_by = {}
  local wback = {}
  for _, u in pairs(st.up or {}) do if type(u) == "table" and u.node then wback[u.node] = true end end
  local tot = 0
  for id, b in pairs(by) do
    if not wback[id] then tot = tot + b end
  end
  return tot
end

-- the speed kept for this station of that access point, while it is the answer this station
-- comes from (a station the live feed changed since: none) and not older than RATE_STALE windows
local function rate_of(id, s, up)
  local R = st.rate[id]
  local r = R and R[s.mac]
  if not (r and r.down and up and n(s.read_at)) or not same_read(r, s) or s.ifname ~= r.ifn then return nil end
  -- (associated after its counters were read: the live feed saw it join again since)
  if n(s.assoc_at) and s.assoc_at >= r.at - 1 then return nil end
  local win = math.min(math.max(r.win or M.EVERY, M.EVERY), M.IDLE)
  if up - r.at > M.RATE_STALE * win then return nil end
  return r.down, r.up
end

local function station(x, mac, s, up)
  local d = x.d
  -- Feeds name the UCI radio, live joins may name its phy. Resolve both to radios[].id.
  if not x.byif then
    x.byif, x.byid = {}, {}
    for _, r in ipairs(type(d.radios) == "table" and d.radios or {}) do
      if type(r) == "table" then
        if r.id then x.byid[r.id] = r.phy or r.id end
        for _, b in ipairs(type(r.bss) == "table" and r.bss or {}) do
          if type(b) == "table" and b.ifname then x.byif[b.ifname] = r.phy or r.id end
        end
      end
    end
  end
  local radio = x.byif[s.ifname] or x.byid[s.radio] or s.radio
  local e = { node = x.id, node_name = x.a.name, radio = rid(x.id, radio), ifname = s.ifname, ssid = s.ssid, band = s.band, channel = n(s.channel),
              signal = n(s.signal) or n(s.signal_avg), noise = n(s.noise), tx_rate = n(s.tx_rate), rx_rate = n(s.rx_rate),
              inactive_ms = n(s.inactive_ms), connected_s = n(s.connected_s), standard = s.standard, tx_packets = n(s.tx_packets),
              tx_retries = n(s.tx_retries), tx_failed = n(s.tx_failed), assoc_id = n(s.assoc_id) }
  local at = d.state == "ok" and n(d.up) or n(d.last_ok) or n(d.up)
  e.age_s = (up and at) and math.max(0, math.floor(up - at + 0.5)) or nil
  e.ap_down, e.ap_up = rate_of(x.id, { mac = mac, read_at = s.read_at, read_ap = s.read_ap, ifname = s.ifname, assoc_at = s.assoc_at }, up)
  return e
end

local function nodename(id)
  if id == M.SELF then return "this router" end
  local a = st.aps[id]
  return a and a.name or "an access point"
end

function M.merge(up, local_st, ctx)
  ctx = ctx or {}
  local_st = local_st or {}
  local t = math.floor(ctx.now or sys.time())
  if not on or not next(st.aps) then
    st.prev, st.last, st.up, st.gone, st.sig, st.left, st.rate, st.wbytes = {}, {}, {}, {}, {}, {}, {}, 0
    -- (the moves kept still age out, and a run of moves still gets its Logs line)
    RM.keep_nodes({ [M.SELF] = true }); RM.tick(t)
    return local_st
  end
  up = up or mono()   -- (the clock ap-poll.lua stamps its answers with)
  -- speeds: each access point's answer against the sample kept from its last one (the answer as
  -- it came, before the live feed's joins and leaves)
  for id in pairs(st.rate) do if not st.aps[id] then st.rate[id] = nil end end
  for id, a in pairs(st.aps) do
    if a.doc and type(a.doc.stations) == "table" then rate_step(id, a.doc) else st.rate[id] = nil end
  end
  local byMac = {}
  local function claim(mac, c) local l = byMac[mac]; if not l then l = {}; byMac[mac] = l end; l[#l + 1] = c end
  for mac, s in pairs(local_st) do
    claim(mac, { node = M.SELF, assoc_at = (up and s.connected_s) and up - s.connected_s or nil,
                 seen_at = (up and s.inactive_ms) and up - s.inactive_ms / 1000 or nil, s = s })
  end
  local down, ups, taken = {}, {}, 0
  for _, x in ipairs(docs()) do
    if x.d.state ~= "ok" and n(x.d.last_ok) then down[x.id] = x.d.last_ok end
    -- (in MAC order, so the same ones are kept from one merge to the next)
    local macs = {}
    for mac in pairs(x.d.stations) do macs[#macs + 1] = mac end
    table.sort(macs)
    for _, mac in ipairs(macs) do
      local s = x.d.stations[mac]
      if type(s) == "table" then
        if s.uplink then ups[mac] = { node = x.id, band = s.band, signal_dbm = n(s.signal) }
        elseif taken < M.MAX_STATIONS then
          taken = taken + 1
          claim(mac, { node = x.id, assoc_at = n(s.assoc_at), seen_at = n(s.seen_at), x = x, s = s })
        end
      end
    end
  end
  -- (an access point whose poll failed with nothing carried, auth for instance: its devices are
  -- held below, not by aps.owners)
  for id, a in pairs(st.aps) do if a.doc and a.doc.state ~= "ok" and not down[id] and n(a.doc.last_ok) then down[id] = a.doc.last_ok end end
  st.up = ups
  local owners, roams = A.owners(byMac, st.prev, { down = down, now = up })
  local out = {}
  for mac, node in pairs(owners) do
    if node == M.SELF then
      if local_st[mac] then out[mac] = local_st[mac] end
    else
      local c
      for _, x in ipairs(byMac[mac] or {}) do if x.node == node then c = x end end
      if c then
        out[mac] = station(c.x, mac, c.s, up)
      elseif st.last[mac] and st.last[mac].node == node then
        -- kept with a node whose poll failed (aps.owners), nothing carried for it: as last seen
        local e = {}
        for k, v in pairs(st.last[mac]) do e[k] = v end
        e.at = nil
        e.held, e.signal, e.noise, e.tx_rate, e.rx_rate, e.inactive_ms, e.ap_down, e.ap_up = true, nil, nil, nil, nil, nil, nil, nil
        if up and st.last[mac].at then e.age_s = math.max(0, math.floor(up - st.last[mac].at + 0.5)) end
        out[mac] = e
      end
    end
  end
  -- devices of an access point that stopped answering (or is no longer ours to read), still on
  -- the network: kept with it for HOLD_S after they were last claimed
  local mac2ip = ctx.mac2ip or {}
  for mac, l in pairs(st.last) do
    if not out[mac] and not byMac[mac] and l.node ~= M.SELF then
      local a = st.aps[l.node]
      local failing = a and a.doc and a.doc.state ~= "ok"
      if failing and mac2ip[mac] and up and l.at and up - l.at <= M.HOLD_S then
        local e = {}
        for k, v in pairs(l) do e[k] = v end
        e.at = nil
        e.held, e.signal, e.noise, e.tx_rate, e.rx_rate, e.inactive_ms, e.ap_down, e.ap_up = true, nil, nil, nil, nil, nil, nil, nil
        e.age_s = math.max(0, math.floor(up - l.at + 0.5))
        out[mac] = e
        owners[mac] = l.node
      end
    end
  end
  -- what each one was last claimed as (the held entries above are built from it)
  local last = {}
  for mac, e in pairs(out) do
    if e.node then
      local was = st.last[mac]
      if e.held and was then last[mac] = was
      else
        local c = {}
        for k, v in pairs(e) do c[k] = v end
        c.at = up
        last[mac] = c
      end
    end
  end
  local was = st.last
  st.last = last
  -- a device that dropped off one node and is on another within REJOIN_S moved; on the same one,
  -- it reconnected. A first sighting is no move (nothing before it), and neither is one off an
  -- access point no longer listed (removed in Settings: nothing to have moved from)
  local function listed(id) return id == M.SELF or st.aps[id] ~= nil end
  local before = st.prev
  for mac, g in pairs(st.gone) do if not listed(g.node) then st.gone[mac] = nil end end
  -- (the node a device dropped off within REJOIN_S, before this merge: where a rejoin moved it from)
  local gone0 = {}
  for mac, g in pairs(st.gone) do if up - g.at <= M.REJOIN_S then gone0[mac] = g end end
  for mac, node in pairs(owners) do
    local g = st.gone[mac]
    if st.prev[mac] == nil and g and g.node ~= node and up - g.at <= M.REJOIN_S then roams[#roams + 1] = { mac = mac, from = g.node, to = node, sig = g.sig, seen = g.seen } end
  end
  for mac, node in pairs(st.prev) do
    if not owners[mac] and listed(node) then
      -- seen: when it was last really there (an access point's last answer for it, else the last
      -- merge it was owned at)
      local l = was[mac]
      local seen = node ~= M.SELF and l and l.node == node and l.at and up and t - math.floor(up - l.at + 0.5) or st.at
      st.gone[mac] = { node = node, at = up, sig = st.sig[mac], seen = seen }
    end
  end
  for mac, g in pairs(st.gone) do if owners[mac] or up - g.at > M.REJOIN_S then st.gone[mac] = nil end end
  st.prev = owners
  -- (no history for a device with no address on this router: an access point could list any MAC,
  -- so a move, which always has an access point at one end, needs one)
  local v6 = ctx.v6only or {}
  local function known(mac) return mac2ip[mac] ~= nil or v6[mac] ~= nil end
  local function quiet(mac, node) return node ~= M.SELF and not known(mac) end
  local ids = { [M.SELF] = true }
  for id in pairs(st.aps) do ids[id] = true end
  RM.keep_nodes(ids)
  RM.tick(t)
  LIVE.flush(t, known)   -- live feed: drop-out lines
  -- (an up time read on this router: its wall time)
  local function wall(u) return u and up and t - math.floor(up - u + 0.5) or nil end
  -- the feeders' joins and leaves since the last merge, by device, in time order (a leave before a
  -- join at the same moment); each taken once
  local evs, leaves = {}, {}
  for id, a in pairs(st.aps) do
    for _, e in ipairs(a.evq or {}) do
      if type(e) == "table" and type(e.mac) == "string" and n(e.at) and known(e.mac) then
        local l = evs[e.mac]; if not l then l = {}; evs[e.mac] = l end
        l[#l + 1] = { node = id, ev = e.ev, at = e.at, band = e.band }
        if e.ev == "leave" then
          local lv = leaves[e.mac]; if not lv then lv = {}; leaves[e.mac] = lv end
          if not lv[id] or e.at > lv[id] then lv[id] = e.at end
          -- (kept for REJOIN_S: the join on the next one may come with a later answer)
          local k = st.left[e.mac]
          if not k or e.at >= k.at then st.left[e.mac] = { node = id, at = e.at } end
        end
      end
    end
    a.evq = nil
  end
  for mac, k in pairs(st.left) do if up - k.at > M.REJOIN_S or not listed(k.node) then st.left[mac] = nil end end
  local function left_at(mac, node, left)
    if left[node] then return left[node] end
    local k = st.left[mac]
    return k and k.node == node and k.at or nil
  end
  local handled = {}
  local function sig_of(mac) local s = out[mac]; return s and not s.held and n(s.signal) or nil end
  -- (the time of the device's last recorded move: a move from events at or before it is not made)
  local function after_last(mac, ts)
    local mv = RM.moves(mac)
    local last = mv and mv[#mv] and mv[#mv][1]
    return not last or (ts and ts > last)
  end
  for mac, l in pairs(evs) do
    table.sort(l, function(x, y) if x.at ~= y.at then return x.at < y.at end; return x.ev == "leave" and y.ev ~= "leave" end)
    local cur = before[mac] or (gone0[mac] and gone0[mac].node) or nil
    local left, first, any = {}, true, false
    for _, e in ipairs(l) do
      if e.ev == "leave" then left[e.node] = e.at
      elseif e.ev == "join" then
        if cur and e.node ~= cur and listed(cur) and listed(e.node) then
          -- joined another one: a move at that moment, no earlier than it left the one before
          local ts, lv = wall(e.at), left_at(mac, cur, left)
          if lv and lv > e.at then ts = wall(lv) end
          if after_last(mac, ts) then
            RM.move(mac, ts, cur, e.node, { band = e.band, sig_from = first and (st.sig[mac] or (gone0[mac] and gone0[mac].sig)) or nil,
                                           sig_to = e.node == owners[mac] and sig_of(mac) or nil }, t)
            first, any = false, true
          end
        end
        cur = e.node
      end
    end
    if any then
      handled[mac] = true
      -- where the joins end is not where it is now (it went on to this router's own Wi-Fi)
      local w = owners[mac]
      if w and cur and w ~= cur then
        local ts = t
        for _, c in ipairs(byMac[mac] or {}) do if c.node == w and c.assoc_at and up and up - c.assoc_at >= 0 then ts = wall(c.assoc_at) end end
        local lv = left_at(mac, cur, left)
        lv = lv and wall(lv)
        if lv and ts < lv then ts = math.min(lv, t) end
        local s = out[mac]
        if after_last(mac, ts) then RM.move(mac, ts, cur, w, { band = s and s.band, sig_to = sig_of(mac) }, t) end
      end
    end
  end
  for _, r in ipairs(roams) do
    if known(r.mac) and not handled[r.mac] then
      -- when: the new association, as the answer said (on this router's clock), else now. An old
      -- association (the new node's answers were missing, or it was held on the old one) is no
      -- earlier than the last time the old node really saw it: listed by it now (heard at), its
      -- last real answer for it, the last merge it was there, or (a feeder) the moment it left
      -- (roaming keeps it after its last move)
      local ts, floor = t, r.seen
      local function later(v) if v and (not floor or v > floor) then floor = v end end
      for _, c in ipairs(byMac[r.mac] or {}) do
        if c.node == r.to and c.assoc_at and up and up - c.assoc_at >= 0 then ts = wall(c.assoc_at) end
        if c.node == r.from and c.seen_at then later(wall(c.seen_at)) end
      end
      local l = was[r.mac]
      if r.from ~= M.SELF and l and l.node == r.from and l.at then later(wall(l.at)) end
      local lv = left_at(r.mac, r.from, leaves[r.mac] or {})
      if lv then later(wall(lv)) end
      if floor and ts < floor then ts = math.min(floor, t) end
      local s = out[r.mac]
      RM.move(r.mac, ts, r.from, r.to, { band = s and s.band, sig_to = s and not s.held and n(s.signal) or nil, sig_from = r.sig or st.sig[r.mac] }, t)
    end
  end
  -- each device's signal on the node it is on, and the last one (the next move's "before")
  local sig = {}
  for mac, node in pairs(owners) do
    local s = out[mac]
    if s and not s.held and n(s.signal) and not quiet(mac, node) then RM.sample(mac, node, s.signal, t); sig[mac] = s.signal end
  end
  st.sig = sig
  st.at = t
  return out
end

-- A station of an access point with no neighbour entry on this router (an idle plug or printer:
-- nothing it sent crossed this router lately) gets its address from this router's own DHCP lease,
-- so it keeps its name, history, events and offline entry like a device on this router's Wi-Fi
-- (an access point could list any MAC; a lease is this router's own record). Not when the address
-- is another device's now, nor for one held (its access point stopped answering). Fills mac2ip and
-- ip2mac in place.
function M.lease_fill(stations, mac2ip, ip2mac, lease4)
  if type(lease4) ~= "table" or type(stations) ~= "table" then return end
  for mac, s in pairs(stations) do
    local ip = s.node and not s.held and not mac2ip[mac] and lease4[mac] or nil
    if ip and not ip2mac[ip] then mac2ip[mac], ip2mac[ip] = ip, mac end
  end
end

-- Coverage by room (api.lua op=wifi) for a phone on an access point: how strongly that access point
-- hears it, from the answers on file (polled every EVERY s while the dashboard is open). The good
-- answers no older than HEARD_S that list it; the newest association wins (a device listed by two
-- just moved). run: the run directory; up: this router's uptime now.
-- -> { node, signal, band, ssid, tx_rate, rx_rate, tx_packets, tx_retries, age_s } | nil
M.HEARD_S = 60
function M.heard(run, mac, up)
  if type(run) ~= "string" or type(mac) ~= "string" or not n(up) then return nil end
  local ok, names = pcall(sys.ls, run .. "/ap")
  local best, bd
  for _, nm in ipairs(ok and names or {}) do
    local id = nm:match("^(.+)%.json$")
    if id and A.id_ok(id) then
      local p = run .. "/ap/" .. nm
      local s = sys.stat(p)
      local good, d = false, nil
      if s and (s.size or 0) <= A.MAX_ANSWER * 2 then good, d = pcall(json.parse, sys.readf(p) or "") end
      local x = good and type(d) == "table" and d.state == "ok" and n(d.up) and up - d.up <= M.HEARD_S and up >= d.up - 1
        and type(d.stations) == "table" and d.stations[mac] or nil
      if type(x) == "table" and not x.uplink and n(x.signal) then
        local at = n(x.assoc_at) or -1
        if not best or at > (n(best.assoc_at) or -1) or (at == (n(best.assoc_at) or -1) and d.up > bd.up) then best, bd = x, d; best.node = id end
      end
    end
  end
  if not best then return nil end
  return { node = best.node, signal = best.signal, band = best.band, ssid = type(best.ssid) == "string" and best.ssid or nil,
           tx_rate = n(best.tx_rate), rx_rate = n(best.rx_rate), tx_packets = n(best.tx_packets), tx_retries = n(best.tx_retries),
           age_s = math.max(0, math.floor(up - bd.up + 0.5)) }
end

------------------------------------------------------------------ what the state document shows
function M.radios(stations)
  local count = {}
  for _, s in pairs(stations or {}) do
    if s.node and not s.held and s.ifname then local k = s.node .. "\0" .. s.ifname; count[k] = (count[k] or 0) + 1 end
  end
  local out = {}
  for _, x in ipairs(docs()) do
    for _, r in ipairs(type(x.d.radios) == "table" and x.d.radios or {}) do
      if type(r) == "table" and r.band then
        local bss = {}
        for _, b in ipairs(type(r.bss) == "table" and r.bss or {}) do
          if type(b) == "table" then bss[#bss + 1] = { ifname = b.ifname, ssid = b.ssid, bssid = b.bssid, stations = count[x.id .. "\0" .. tostring(b.ifname)] or 0 } end
        end
        out[#out + 1] = { id = rid(x.id, r.phy or r.id), node = x.id, phy = r.phy, band = r.band, channel = n(r.channel), freq_mhz = n(r.freq_mhz),
                          width_mhz = n(r.width_mhz), txpower_dbm = n(r.txpower_dbm), noise_dbm = n(r.noise_dbm), standard = r.standard,
                          busy_pct = n(r.busy_pct), mesh = r.mesh == true or nil, bss = bss }
      end
    end
  end
  return out
end

-- a doc state -> the node's state: carried stations after no answer read as stale
local function node_state(a, now)
  local d = a.doc
  if not d then return nil end
  if d.state == "ok" then
    if now and n(d.up) and now - d.up > M.STALE_S then return "stale" end
    return "ok"
  end
  -- (this router's failure, or not asked: what it last said is old, nothing more is known)
  if d.code == "helper" or d.code == "not_asked" then return "stale" end
  if d.state == "down" then return type(d.stations) == "table" and "stale" or "down" end
  -- (refused before it ever answered: the setup command has not been run on it yet)
  if d.state == "auth" and not a.ever then return "setup" end
  return d.state
end
M.node_state = node_state

function M.node(id, t)
  local a = st.aps[id]
  if not a then return nil end
  local now = mono()
  local d = a.doc
  local o = { state = node_state(a, now), last_poll = a.polled, checked = a.checked, via = a.via or "ubus",
              live = a.via ~= "lookout" and LIVE.node(id) or nil }   -- (live: aplive.lua; a feeder sends its own changes)
  -- (its last known specs, whatever it answers now: whether lookout fits on it)
  if a.specs == nil and RUN and A.id_ok(id) then
    local sp = sys.loadjson(specs_file(id), nil)
    a.specs = type(sp) == "table" and sp or false
  end
  for _, k in ipairs(M.SPECS) do
    local v = a.specs and a.specs[k]
    if (type(v) == "number" and v >= 0) or (type(v) == "string" and #v <= 64) then o[k] = v end
  end
  if not d then return o end
  if d.state ~= "ok" then o.why = type(d.why) == "string" and d.why:sub(1, 120) or nil end
  if d.code == "helper" or d.code == "not_asked" then o.code = d.code end
  if n(d.last_ok) and n(d.up) and t then o.last_ok = math.floor(t - (now - d.last_ok)) end
  local nd = type(d.node) == "table" and d.node or nil
  if nd and type(d.stations) == "table" then
    o.uptime_s = n(nd.uptime_s) and math.floor(nd.uptime_s + (now - (n(d.state == "ok" and d.up or d.last_ok) or now))) or nil
    o.load1, o.mem_total_bytes, o.mem_avail_bytes = n(nd.load1), n(nd.mem_total_bytes), n(nd.mem_avail_bytes)
    o.firmware, o.model = type(nd.firmware) == "string" and nd.firmware or nil, type(nd.model) == "string" and nd.model or nil
    local cnt = 0
    for mac, s in pairs(d.stations) do if type(s) == "table" and not s.uplink and st.prev[mac] == id then cnt = cnt + 1 end end
    o.stations = cnt
    o.radios = type(d.radios) == "table" and #d.radios or 0
    -- a feeder's wired ports (feedc.lua checked them): name, link, speed, the devices behind each
    if type(d.ports) == "table" and #d.ports > 0 then
      local ps = {}
      for _, p in ipairs(d.ports) do
        if type(p) == "table" and type(p.name) == "string" then
          ps[#ps + 1] = { name = p.name, up = p.up == true, speed_mbps = n(p.speed_mbps), uplink = p.uplink == true or nil, n = n(p.n) or 0,
                          macs = type(p.macs) == "table" and p.macs or {} }
        end
      end
      o.ports = ps
    end
  end
  return o
end

function M.roams(mac) return RM.moves(mac) end
function M.roam_sig(mac) return RM.series(mac) end
function M.roams_today(mac) return RM.today(mac) end
-- today's moves for the Wi-Fi page: only while an access point shares its devices
function M.roaming(t)
  if not on or not next(st.aps) then return nil end
  local ids = { [M.SELF] = true }
  for id in pairs(st.aps) do ids[id] = true end
  return RM.summary(t, ids)
end
function M.feed_ok(id) local a = st.aps[id]; return a ~= nil and a.doc ~= nil and a.doc.state == "ok" end
function M.uplinks() return st.up end
-- what each access point's last answer says about itself (nodes.attach: its other MACs are not
-- devices): { [id] = { bss = { mac = true }, macs = { mac = true } (a feeder's own interfaces), host } }
function M.own()
  local out = {}
  for id, a in pairs(st.aps) do
    local d = a.doc
    if d and type(d.node) == "table" then
      local o = { bss = {}, macs = {}, host = type(d.node.hostname) == "string" and d.node.hostname or nil }
      for _, r in ipairs(type(d.radios) == "table" and d.radios or {}) do
        for _, b in ipairs(type(r) == "table" and type(r.bss) == "table" and r.bss or {}) do
          if type(b) == "table" and type(b.bssid) == "string" then o.bss[b.bssid] = true end
        end
      end
      for _, m in ipairs(type(d.node.macs) == "table" and d.node.macs or {}) do if type(m) == "string" then o.macs[m] = true end end
      out[id] = o
    end
  end
  return out
end

-- the banner, one item: the access points that shared their devices once and no longer do for a
-- reason that will not pass on their own (the sign-in is gone after a firmware upgrade; the admin
-- page was turned off or set to HTTPS only). One never set up (no good answer yet) says so in
-- Settings › Access points only.
function M.health()
  if not on then return {} end
  local l = {}
  for _, a in pairs(st.aps) do
    local d = a.doc
    if a.ever and d and (d.state == "auth" or d.state == "unsupported" or d.state == "https_only" or d.state == "old" or d.state == "newer"
       or d.state == "wrong_key" or d.state == "no_ssh") then l[#l + 1] = a.name or "?" end
  end
  if #l == 0 then return {} end
  table.sort(l)
  local who = #l == 1 and l[1] or #l <= 3 and (table.concat(l, ", ", 1, #l - 1) .. " and " .. l[#l]) or (#l .. " access points")
  return { { id = "ap_feed", level = "warn", text = who .. " stopped sharing which devices " .. (#l == 1 and "are on it." or "are on them."),
             fix = "The Access points page says what each one needs: often the setup command run again after a firmware upgrade." } }
end

function M.init(L, o)
  o = o or {}
  cfg = L.cfg
  RUN = o.run or cfg.run_dir
  BASE = o.base or cfg.base
  PASS = o.pass_dir or cfg.ap_pass_dir or "/etc/lookout"
  -- (this router's dashboard port: a feeder's one-line page links to it)
  DASH = tonumber(cfg.server_port) or 8080
  st.aps, st.round, st.n, st.prev, st.last, st.gone, st.sig, st.up, st.at, st.left, st.rate, st.wbytes = {}, nil, 0, {}, {}, {}, {}, {}, nil, {}, {}, 0
  on = not sys.replay and not cfg.oneshot and cfg.topology ~= "ap"
  if o.on ~= nil then on = o.on end
  exec = o.exec or sys.exec
  event = o.event or require("lookout.analytics.events").event
  -- (the moves are kept in hist.json's table: saved with it)
  RM.init(L.P or o.P or {}, { event = event, name = nodename, private = L.privacy })
  mono_fn = o.mono or function() return tonumber((sys.readf("/proc/uptime") or ""):match("^([%d%.]+)")) end
  -- live feed (aplive.lua): it starts its listener with sys.exec, or a test's live_exec (none with only exec)
  LIVE.init({ run = RUN, base = BASE, pass_dir = PASS, exec = o.live_exec or (o.exec == nil and sys.exec or nil), mono = mono_fn, name = nodename, event = event, pid = o.pid })
  idle_on = o.idle
  if idle_on == nil then idle_on = cfg.ap_poll_idle ~= "0" and cfg.ap_poll_idle ~= false end
  if on and RUN then
    -- a round of a collector that stopped is never read as this one's
    local ok, names = pcall(sys.ls, RUN .. "/ap")
    for _, nm in ipairs(ok and names or {}) do if nm:match("^round%.") then sys.remove(RUN .. "/ap/" .. nm) end end
  end
end

M.on = function() return on end
return M
