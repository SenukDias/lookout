-- sync/queue: the neutral cloud-sync queue between the analytics and the destinations
-- (plan 17.5, phase 11; docs/cloud-sync.md).
--
--   analytics --uprow()--> rows in RAM --spill()--> numbered batches (RAM ring) --> each sink
--
-- Rows are kept as values (table name + values in levels.COLS order), not SQL. spill() closes
-- the buffered rows into one numbered batch (at 2000 rows, and whenever a sink's interval comes
-- round); days() adds a batch of finished days. Every enabled push sink (sink_libsql,
-- sink_webhook) keeps its own cursor: the last batch it took. A sink takes a batch by filtering
-- it to its privacy level (sync/levels.lua) and serialising it into its outbox directory; a
-- background sender (turso-send.sh, sink-send.lua) posts the outbox. A sink whose outbox is
-- over OUTBOX_CAP takes nothing more until it drains, so a failing destination never blocks
-- another one; its batches wait in the ring. The ring is capped at queue_mb (default 4 MB of
-- row data): past it the oldest batch is dropped, each sink that had not taken it counts the
-- rows as dropped, and the health item sync_backlog appears.
-- Senders start at the sink's interval; after a failure they are retried with exponential
-- backoff, 1 minute doubling to 1 hour, with +-20 % jitter. The metrics sink is pulled
-- (GET op=metrics, sync/metrics.lua) and has no queue.
--
-- Rows are also observed while no sink is on (never stored): per-table counts and sizes for
-- the last 24 hours (the volume estimate) and the last rows of each table (the preview). The
-- collector writes these and the sink status to <run>/sync.json every minute (not in replay).
--
-- A router migrated from <data>/turso.env (sinks.lua) has one libsql sink "turso" at level
-- full: its outbox files and command line are byte-identical to the pre-sinks queue.
--
-- Public:
--   init(L)                 read the sinks, make outbox dirs
--   reload(L)               re-read the sinks (cursors kept for unchanged destinations)
--   SYNC                    true when a push sink is on
--   OBS                     rows are observed (every run but one-shot)
--   QDIR                    the first push sink's outbox (the old <run>/q)
--   uprow(table, ...)       one row (values in levels.COLS order)
--   days(list)              finished days: { { day, j (full JSON), ts } }
--   pending()               rows not yet in a batch
--   spill()                 rows -> a batch, offered to every sink
--   flush()                 spill, then start every sink's sender (one-shot runs, stop)
--   tick(t)                 2000-row spill, per-sink interval, retries, sync.json
--   stop()                  clean stop: spill and start senders when rows were pending
--   state()                 the v1-shaped { on, queued, last_ok, err } for the state document
--   health()                health items (sync_backlog)
--   status()                every sink's status (sync.json, api)
--   sq(v)                   the libsql value formatter (kept for callers of the old queue)
--   layout()                table layout of the first libsql sink (1 or 2)
local sys = require "lookout.sys"
local json = sys.json
local now, readf, writef = sys.now, sys.readf, sys.writef

local M = { OUTBOX_CAP = 16e6, SPILL_ROWS = 2000, SAMPLE_ROWS = 5, MAXBACKOFF = 3600 }
local CFG, RUN, CTX, OBS, SETTINGS
local PUSH = {}        -- runtime push sinks, config order
local last_start
local RING, RING_BYTES, SEQ = {}, 0, 0
local STATS, SAMPLE, STARTED, LASTW = {}, {}, 0, 0
local trim, lowered   -- defined with the ring below; init() and reload() need them
M.SINKS = PUSH

-- the old queue's table: spill() walks it with pairs(), so batches list tables in the same
-- order as before (Lua 5.1 hash order depends only on this constructor)
local UP = { dns = {}, flows = {}, traffic = {}, events = {}, router = {}, devices = {} }
local UPN, UPB = 0, 0

local COLS_N = { dns = 5, flows = 7, traffic = 5, events = 4, router = 7, devices = 6, days = 4 }
local function outbox_cap()
  if M.OUTBOX_CAP ~= 16e6 then return M.OUTBOX_CAP end
  local kb = sys.mem_kb
  if kb and kb > 0 then
    if kb <= 65536 then return 2e6 end
    if kb <= 131072 then return 4e6 end
  end
  return M.OUTBOX_CAP
end
local function vbytes(r, nc)
  local n, k = 0, r.n or nc or #r
  for i = 1, k do local v = r[i]; n = n + (v == nil and 4 or #tostring(v)) + 3 end
  return n + 2
end

local function lv() return require "lookout.sync.levels" end
local function sinks_mod() return require "lookout.sync.sinks" end
local function mod(typ) if typ == "libsql" then return require "lookout.sync.sink_libsql" elseif typ == "webhook" then return require "lookout.sync.sink_webhook" end end
local function unload_idle_sync()
  if M.SYNC or sys.replay then return end
  package.loaded["lookout.sync.sinks"] = nil
  package.loaded["lookout.sync.https"] = nil
  package.loaded["lookout.sync.levels"] = nil
  package.loaded["lookout.sync.sink_libsql"] = nil
  package.loaded["lookout.sync.sink_webhook"] = nil
  package.loaded["lookout.sync.libsql"] = nil
end
local privacy

function M.init(L)
  local cfg = L.cfg
  CFG = cfg
  privacy = L.privacy
  RUN = cfg.run_dir
  OBS = not cfg.oneshot or cfg.synctest
  for k in pairs(PUSH) do PUSH[k] = nil end
  RING, RING_BYTES, STATS, SAMPLE = {}, 0, {}, {}
  for k in pairs(UP) do UP[k] = {} end; UPN, UPB = 0, 0
  SEQ = math.floor(now() * 1000)   -- monotonic across restarts (webhook seq)
  STARTED, LASTW = now(), 0
  last_start = nil
  SETTINGS = { queue_mb = 4, queue_persist = false }
  if OBS then
    local SINKS = sinks_mod()
    local okS, st = pcall(SINKS.settings, cfg); if okS then SETTINGS = st end
    CTX = { cfg = cfg, run = RUN, data = cfg.data_dir, base = cfg.base, scriptenv = L.SCRIPTENV or "", persist = SETTINGS.queue_persist }
    local ok, list = pcall(SINKS.list, cfg)
    for _, s in ipairs(ok and list or {}) do
      local m = s.enabled and mod(s.type)
      if m then
        local o = m.new(s, CTX)
        o.cursor, o.last_send, o.fails, o.dropped, o.err_seen = SEQ, now(), 0, 0, nil
        PUSH[#PUSH + 1] = o
      end
    end
  end
  M.SYNC, M.OBS = #PUSH > 0, OBS
  M.QDIR = PUSH[1] and PUSH[1].outbox or (RUN .. "/q")
  for _, o in ipairs(PUSH) do sys.exec("mkdir -p " .. o.outbox); lowered(o) end
  unload_idle_sync()
end

-- the sinks changed (Settings, `lookout sync migrate`; <run>/sync.reload): keep the cursor and
-- status of every sink whose destination is unchanged, start new ones at the newest batch
function M.reload(L)
  if not OBS then return end
  local old = {}
  for _, o in ipairs(PUSH) do old[o.id] = o end
  local SINKS = sinks_mod()
  local okS, st = pcall(SINKS.settings, CFG); if okS then SETTINGS = st end
  local ok, list = pcall(SINKS.list, CFG)
  local new = {}
  for _, s in ipairs(ok and list or {}) do
    local m = s.enabled and mod(s.type)
    if m then
      local p = old[s.id]
      local o
      if p and p.s.type == s.type and p.s.url == s.url and p.s.token_file == s.token_file then o = p; o.s = s
      else o = m.new(s, CTX); o.cursor, o.last_send, o.fails, o.dropped = SEQ, now(), 0, 0; sys.exec("mkdir -p " .. o.outbox) end
      lowered(o)
      new[#new + 1] = o
    end
  end
  for k in pairs(PUSH) do PUSH[k] = nil end
  for i, o in ipairs(new) do PUSH[i] = o end
  M.SYNC = #PUSH > 0
  M.QDIR = PUSH[1] and PUSH[1].outbox or (RUN .. "/q")
  if not M.SYNC then for k in pairs(UP) do UP[k] = {} end; UPN, UPB = 0, 0 end
  trim()
  unload_idle_sync()
end

------------------------------------------------------------------ observation (preview, estimate)
local function hour(t) return math.floor(t / 3600) end
local function observe(key, nrows, nbytes)
  local s = STATS[key]; if not s then s = {}; STATS[key] = s end
  local h = hour(now())
  local b = s[h % 24]
  if not b or b.h ~= h then b = { h = h, rows = 0, bytes = 0 }; s[h % 24] = b end
  b.rows = b.rows + nrows; b.bytes = b.bytes + nbytes
end

function M.uprow(tbl, ...)
  if not OBS then return end
  -- Array-only row (no hash part in Lua 5.1 -> saves ~40-64 B per queued row)
  local r = { ... }
  if privacy and tbl ~= "router" and privacy[r[tbl == "devices" and 1 or 2]] then return end
  local nc = COLS_N[tbl] or select("#", ...)
  local nb = vbytes(r, nc)
  observe(tbl, 1, nb)
  if tbl == "events" and r[2] == "router" then observe("events_router", 1, nb) end
  local sm = SAMPLE[tbl]; if not sm then sm = {}; SAMPLE[tbl] = sm end
  sm[#sm + 1] = r; if #sm > M.SAMPLE_ROWS then table.remove(sm, 1) end
  if not M.SYNC then return end
  local b = UP[tbl]; b[#b + 1] = r; UPN = UPN + 1; UPB = UPB + nb
end

------------------------------------------------------------------ ring and cursors
local function dirbytes(d)
  local n = 0
  for _, f in ipairs(sys.ls(d)) do if f ~= "level" then local st = sys.stat(d .. "/" .. f); n = n + (st and st.type == "reg" and st.size or 0) end end
  return n
end

-- <outbox>/level: the highest privacy level of what waits in the outbox; no file means full
-- (outboxes from before it, and a full sink never writes one: a turso.env queue is unchanged).
-- When a sink's level goes down, what it already serialised at the higher level is deleted
-- unsent (the rows were cut for the old level; they cannot be cut again).
local function outlevel(o) return lv().norm((readf(o.outbox .. "/level") or ""):match("%a+")) or "full" end
local function setlevel(o, l)
  if l == "full" then sys.remove(o.outbox .. "/level") else writef(o.outbox .. "/level", l .. "\n") end
end
function lowered(o)
  local LV = lv()
  local was, want = outlevel(o), LV.norm(o.s.level) or "totals"
  if LV.RANK[was] <= LV.RANK[want] then return end
  local n = 0
  for _, f in ipairs(sys.ls(o.outbox)) do if f:match("%.json$") then sys.remove(o.outbox .. "/" .. f); n = n + 1 end end
  setlevel(o, want)
  if n > 0 then io.stderr:write("lookout: sync: " .. o.id .. ": the privacy level went down to " .. want .. "; " .. n .. " batches queued at " .. was .. " were deleted unsent\n") end
end
M.lowered = lowered

-- hand every batch after the sink's cursor to it, while its outbox has room
local function take(o)
  if o.cursor >= SEQ then return end
  o:prepare()
  local LV = lv()
  local room = outbox_cap() - dirbytes(o.outbox)
  for _, b in ipairs(RING) do
    if b.seq > o.cursor then
      if room <= 0 then o.held = true; return end
      local body, name = o:serialise(b, o.s.level)
      if body then
        local l = LV.norm(o.s.level) or "totals"
        if LV.RANK[l] > LV.RANK[outlevel(o)] then setlevel(o, l) end
        writef(o.outbox .. "/" .. name, body); room = room - #body
      end
      o.cursor = b.seq
    end
  end
  o.held = false
end

function trim()
  local low = SEQ
  for _, o in ipairs(PUSH) do if o.cursor < low then low = o.cursor end end
  while RING[1] and RING[1].seq <= low do RING_BYTES = RING_BYTES - RING[1].bytes; table.remove(RING, 1) end
  local cap = (SETTINGS.queue_mb or 4) * 1048576
  while RING[1] and RING_BYTES > cap do
    local b = table.remove(RING, 1); RING_BYTES = RING_BYTES - b.bytes
    for _, o in ipairs(PUSH) do if o.cursor < b.seq then o.dropped = o.dropped + b.nrows; o.cursor = b.seq; o.dropped_at = o.dropped_at or sys.time() end end
  end
end

local function push(b)
  SEQ = SEQ + 1; b.seq = SEQ
  RING[#RING + 1] = b; RING_BYTES = RING_BYTES + b.bytes
  for _, o in ipairs(PUSH) do take(o) end
  trim()
end

function M.spill()
  if not M.SYNC or UPN == 0 then return end
  local tables, order = {}, {}
  for tbl, rows in pairs(UP) do if #rows > 0 then tables[tbl] = rows; order[#order + 1] = tbl end end
  local b = { kind = "rows", ms = now() * 1000, tables = tables, order = order, nrows = UPN, bytes = UPB }
  for k in pairs(UP) do UP[k] = {} end; UPN, UPB = 0, 0
  push(b)
end

-- finished days for the `days` table: { { day = "YYYY-MM-DD", j = <full JSON text>, ts = "<unix>" } }
function M.days(list)
  if not OBS or #list == 0 then return end
  local nb, LV = 0, lv()
  for _, d in ipairs(list) do
    nb = nb + #d.j + 40
    observe("days", 1, #d.j + 40)
    local okp, rec = pcall(json.parse, d.j)
    if okp then
      observe("days_devices", 1, #json.stringify(LV.day("devices", rec)) + 40)
      observe("days_totals", 1, #json.stringify(LV.day("totals", rec)) + 40)
    end
  end
  if not M.SYNC then
    unload_idle_sync()
    return
  end
  push({ kind = "days", ms = now() * 1000, days = list, nrows = #list, bytes = nb })
end

local function idle_queues()
  if last_start and now() - last_start < 2 then return nil, "Cloud sync is sending. Try again in a moment." end
  local dirs = { [RUN .. "/q"] = true }
  for _, root in ipairs({ RUN, CFG.data_dir .. "/outbox" }) do
    local names, failure = sys.ls(root)
    if failure then return nil, failure end
    for _, name in ipairs(names) do
      if name:match("^q%-[%w_]+$") then dirs[root .. "/" .. name] = true end
    end
  end
  local files, failure = sys.ls(RUN)
  if failure then return nil, failure end
  for _, f in ipairs(files) do
    if f == "send.lock" or f:match("^send%-[%w_]+%.lock$") then
      local raw, why = sys.read_checked(RUN .. "/" .. f)
      if why and why ~= "missing" then return nil, why end
      local pid = tonumber(raw or "")
      if pid and pid > 0 and sys.kill(pid, 0) then return nil, "Cloud sync is sending. Try again in a moment." end
    end
  end
  return dirs
end

-- Same sender exclusion as per-device erasure. Include quarantined and persisted batches.
function M.erase_all()
  local dirs, err = idle_queues()
  if not dirs then return nil, err end
  for dir in pairs(dirs) do
    for _, path in ipairs({ dir, dir .. "/bad" }) do
      local files, failure = sys.ls(path)
      if failure then return nil, failure end
      for _, f in ipairs(files) do
        if f:match("%.json$") and not sys.remove(path .. "/" .. f) then
          return nil, "Could not erase queued history."
        end
      end
    end
  end
  for k in pairs(UP) do UP[k] = {} end
  UPN, UPB, SAMPLE, STATS, RING, RING_BYTES = 0, 0, {}, {}, {}, 0
  return true
end

function M.erase(mac, keys, day)
  local dirs, err = idle_queues()
  if not dirs then return nil, err end
  local function matches(tbl, who, ip)
    return (type(who) == "string" and who:lower() == mac) or ((tbl == "dns" or tbl == "flows") and keys[ip] and (not who or who == ip))
  end
  local function rows(tbl, list)
    local bytes, n = 0, 0
    local nc = COLS_N[tbl]
    if tbl ~= "router" then
      for i = #list, 1, -1 do
        local r = list[i]
        if matches(tbl, r[tbl == "devices" and 1 or 2], r[3]) then
          bytes, n = bytes + ((r.n or nc) and vbytes(r, nc) or 0), n + 1; table.remove(list, i)
        end
      end
    end
    return bytes, n
  end
  for tbl, list in pairs(UP) do local bytes, n = rows(tbl, list); UPB, UPN = UPB - bytes, UPN - n end
  for tbl, list in pairs(SAMPLE) do rows(tbl, list) end
  for _, b in ipairs(RING) do
    if b.kind == "days" then
      for _, d in ipairs(b.days) do
        local rec = json.parse(d.j)
        if day(rec) then
          local j = json.stringify(rec); local delta = #d.j - #j; d.j = j
          b.bytes, RING_BYTES = b.bytes - delta, RING_BYTES - delta
        end
      end
    else
      for tbl, list in pairs(b.tables) do
        local bytes, n = rows(tbl, list)
        b.bytes, b.nrows, RING_BYTES = b.bytes - bytes, b.nrows - n, RING_BYTES - bytes
      end
      b.always = b.nrows > 0 and b.always
    end
  end
  local libsql, webhook
  local function scrub(p)
    local v = sys.loadjson(p, nil)
    if not v then return false end
    local changed = false
    if v.requests then
      libsql = libsql or require("lookout.sync.libsql")
      for i = #v.requests, 1, -1 do
        local r = v.requests[i]
        if r.type == "execute" then
          local stmt, cut = libsql.erase_stmt(r.stmt, matches, day)
          if not stmt then table.remove(v.requests, i) else r.stmt = stmt end
          changed = changed or cut
        end
      end
      if not changed then return true end
      if #v.requests == 1 then return sys.remove(p) end
      return writef(p, json.stringify(v))
    elseif v.tables then
      webhook = webhook or mod("webhook")
      local b = { kind = "rows", order = {}, tables = {} }
      for tbl, t in pairs(v.tables) do
        if tbl == "days" then
          b.kind, b.days = "days", {}
          for _, r in ipairs(t.rows) do
            changed = day(r[3]) or changed
            b.days[#b.days + 1] = { day = r[1], j = json.stringify(r[3]), ts = r[4] }
          end
        else
          local _, n = rows(tbl, t.rows); changed = changed or n > 0
          for _, r in ipairs(t.rows) do r.n = #t.cols end
          b.order[#b.order + 1], b.tables[tbl] = tbl, t.rows
        end
      end
      if not changed then return true end
      local body = webhook.body(b, v.level, v.router_id, v.seq, v.sent_at)
      if not body then return sys.remove(p) end
      return writef(p, body)
    end
    return false
  end
  local ok = true
  for dir in pairs(dirs) do
    for _, root in ipairs({ dir, dir .. "/bad" }) do
      local files, failure = sys.ls(root)
      if failure then return nil, failure end
      for _, f in ipairs(files) do
        if f:match("^%d+d?%.json$") then ok = scrub(root .. "/" .. f) and ok end
      end
    end
  end
  M.write_status(now(), true)
  if not ok then return nil, "Could not erase all queued history." end
  return true
end

------------------------------------------------------------------ senders
local function backoff(n)
  local b = math.min(M.MAXBACKOFF, 60 * 2 ^ math.max(0, (n or 1) - 1))
  return b * (0.8 + 0.4 * math.random())
end
M.backoff = backoff

local function read_status(o, t)
  o.last_ok = tonumber((readf(o.status_ok) or ""):match("%d+") or "")
  local e = readf(o.status_err)
  o.err = e
  local et = e and tonumber(e:match("^(%d+)") or "") or nil
  if e and (not o.last_ok or (et and et >= o.last_ok)) then
    if et ~= o.err_seen then o.err_seen = et; o.fails = o.fails + 1; o.next_retry = t + backoff(o.fails) end
  else
    o.fails, o.next_retry, o.err_seen = 0, nil, nil
  end
end

local function start(o, t)
  last_start = now()
  sys.exec(o:command())
  o.last_send = t
end

function M.flush()
  if not M.SYNC then return end
  M.spill()
  local t = now()
  for _, o in ipairs(PUSH) do take(o); start(o, t) end
  trim()
end

function M.stop()
  if M.SYNC and UPN > 0 then M.flush() end
end

local function outbox_files(o) for _, f in ipairs(sys.ls(o.outbox)) do if f:match("%.json$") then return true end end; return false end

function M.tick(t)
  if not M.SYNC then return M.write_status(t) end
  if UPN > M.SPILL_ROWS then M.spill() end
  local due = {}
  for i, o in ipairs(PUSH) do
    read_status(o, t)
    if t - o.last_send >= o.s.interval then due[i] = true end
  end
  if next(due) then M.spill() end
  for i, o in ipairs(PUSH) do
    if o.cursor < SEQ then take(o) end
    if due[i] then start(o, t)
    elseif o.next_retry and t >= o.next_retry and outbox_files(o) then
      start(o, t); o.next_retry = t + backoff(o.fails + 1)   -- the sender rewrites the status; until then, wait
    end
  end
  trim()
  M.write_status(t)
end

------------------------------------------------------------------ status
function M.pending() return UPN end
function M.layout()
  for _, o in ipairs(PUSH) do if o.layout then return o:layout() end end
  return require("lookout.sync.libsql").local_layout(CFG)
end
function M.sq(v) return require("lookout.sync.sink_libsql").sq(v) end

local function held_rows(o) local n = 0; for _, b in ipairs(RING) do if b.seq > o.cursor then n = n + b.nrows end end; return n end

function M.state()
  local o = PUSH[1]
  if not o then return { on = false } end
  return { on = true, queued = UPN + held_rows(o), last_ok = tonumber(readf(o.status_ok) or ""), err = readf(o.status_err) }
end

function M.status()
  local out = {}
  for _, o in ipairs(PUSH) do
    local files = 0
    for _, f in ipairs(sys.ls(o.outbox)) do if f:match("%.json$") then files = files + 1 end end
    out[#out + 1] = { id = o.id, type = o.s.type, on = true, level = o.s.level, interval = o.s.interval,
                      queued_rows = UPN + held_rows(o), queued_batches = files, last_ok = o.last_ok, err = o.err,
                      fails = o.fails, next_retry = o.next_retry and math.floor(o.next_retry) or nil, dropped = o.dropped,
                      held = o.held or false, last_send = math.floor(o.last_send) }
  end
  return out
end

function M.health()
  local h = {}
  for _, o in ipairs(PUSH) do
    if o.dropped > 0 then
      h[#h + 1] = { id = "sync_backlog", level = "warn", since = o.dropped_at,
        text = string.format("%s fell behind, so lookout dropped %d rows that were waiting to be sent. Check that it is reachable.", o.s.label or o.id, o.dropped),
        fix = "Open Settings → Cloud sync and test the destination. A larger queue (queue_mb) holds more rows during an outage." }
      break
    end
  end
  return h
end

-- per-table counts and sizes over the last 24 hours (hours with data), for the estimate
function M.stats(t)
  local out, h0 = {}, hour(t or now())
  for k, s in pairs(STATS) do
    local rows, bytes = 0, 0
    for _, b in pairs(s) do if h0 - b.h < 24 then rows = rows + b.rows; bytes = bytes + b.bytes end end
    out[k] = { rows = rows, bytes = bytes }
  end
  return out
end

-- <run>/sync.json for the API (status, stats, sample rows); every minute, never in replay
function M.write_status(t, force)
  if sys.replay or not OBS or not RUN then return end
  if not force and t - LASTW < 60 then return end
  LASTW = t
  local sample = {}
  for tbl, rows in pairs(SAMPLE) do
    local l, nc = {}, COLS_N[tbl]
    for i, r in ipairs(rows) do local kmax = r.n or nc or #r; local a = {}; for k = 1, kmax do a[k] = r[k] == nil and false or r[k] end; l[i] = { n = kmax, v = a } end
    sample[tbl] = l
  end
  writef(RUN .. "/sync.json", json.stringify({ t = math.floor(t), since = math.floor(STARTED), sinks = M.status(), stats = M.stats(t),
                                                sample = sample, ring_bytes = RING_BYTES, queue_mb = SETTINGS.queue_mb }))
end

return M
