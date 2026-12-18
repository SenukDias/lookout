-- sync/sink_libsql: the Turso / self-hosted libSQL destination (plan 17.5). It turns queue
-- batches into Hrana pipeline requests (the exact JSON the router sent before sinks existed:
-- one INSERT per table and 300 rows, the hourly day upload as INSERT OR REPLACE), writes them
-- to its outbox directory and starts turso-send.sh, which posts them in the background.
-- Table layout 1 or 2 (sync/libsql.lua) is decided per database: <data>/turso.layout for the
-- sink "turso", <data>/sink-<id>.layout for others.
--
-- The sink "turso" keeps the old outbox (<run>/q) and layout file and, while its token file is
-- <data>/turso.env and its URL the one in it, the old command line (`turso-send.sh` with no
-- arguments) and status/lock paths (<run>/sent.ok|sent.err, <run>/send.lock): a router migrated
-- from turso.env writes byte-identical batches and runs the same command. With any other token
-- file the sender gets arguments and writes <run>/sent-turso.*, so the status is read there.
--
-- Public:
--   new(sink, ctx) -> object { id, outbox, status_ok, status_err, layout_file, ... }
--     ctx = { cfg, run, data, base, scriptenv, persist }
--   obj:layout() -> 1 | 2
--   obj:serialise(batch, level) -> json text | nil (nothing to send), file name
--   obj:command() -> the background command that sends the outbox
--   obj:prepare()     convert queued files after a layout change
--   test(sink, token) -> { ok, detail, layout = "none" | "old" | "current", router_ids }
--   history(sink, token, rid, from) -> { days = {}, out = {} } | nil, why
local sys = require "lookout.sys"
local json = sys.json
local LS = require "lookout.sync.libsql"
local HTTPS = require "lookout.sync.https"
local LV = require "lookout.sync.levels"
local SINKS = require "lookout.sync.sinks"

local M = {}

-- the value formatter of the old queue (numbers %.0f / %.2f, strings quoted, control chars dropped)
local function sq(v)
  if v == nil then return "NULL" end
  if type(v) == "number" and (v ~= v or v == math.huge or v == -math.huge) then return "NULL" end
  if type(v) == "number" then return (v == math.floor(v)) and string.format("%.0f", v) or string.format("%.2f", v) end
  if type(v) == "boolean" then return v and "1" or "0" end
  return "'" .. tostring(v):gsub("'", "''"):gsub("[%z\1-\31]", "") .. "'"
end
M.sq = sq
local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local O = {}
O.__index = O

function M.new(s, ctx)
  local cfg = ctx.cfg
  local o = setmetatable({ s = s, id = s.id, cfg = cfg, ctx = ctx, last_layout = 1 }, O)
  local legacy_paths = s.id == "turso"
  local root = ctx.persist and (ctx.data .. "/outbox") or ctx.run
  o.outbox = (legacy_paths and not ctx.persist) and (ctx.run .. "/q") or (root .. "/q-" .. s.id)
  o.layout_file = ctx.data .. (legacy_paths and "/turso.layout" or ("/sink-" .. s.id .. ".layout"))
  -- the old command line: same queue dir, the token in turso.env and the URL written there
  local env = legacy_paths and SINKS.legacy_env(cfg) or nil
  o.plain_cmd = legacy_paths and o.outbox == ctx.run .. "/q" and s.token_file == ctx.data .. "/turso.env" and env and env.url == s.url or false
  -- status and lock follow the command line: turso-send.sh writes sent.ok|sent.err and send.lock
  -- only when run with no arguments, and sent-<id>.* with them (a "turso" sink whose token sits
  -- in its own file, as Settings saves it, takes the arguments)
  local tag = o.plain_cmd and "" or ("-" .. s.id)
  o.status_ok = ctx.run .. "/sent" .. tag .. ".ok"
  o.status_err = ctx.run .. "/sent" .. tag .. ".err"
  o.lock = ctx.run .. "/send" .. tag .. ".lock"
  return o
end

function O:layout() return tonumber((sys.readf(self.layout_file) or ""):match("%d+") or "") or 1 end

-- queued files written for layout 1 are rewritten when this router learns the database is
-- layout 2 (`lookout sync upgrade`, or turso-send.sh seeing the rejection)
function O:prepare()
  local v2 = self:layout() >= 2
  if v2 and self.last_layout == 1 then LS.convert_queue(self.outbox, require("lookout.ident").router_id(self.cfg)) end
  self.last_layout = v2 and 2 or 1
end

-- rows batch: tables in the order the batch lists them (the old queue's hash order), 300 rows
-- per INSERT; days batch: CREATE TABLE IF NOT EXISTS days, then one INSERT OR REPLACE per day
function O:serialise(b, level)
  local v2 = self:layout() >= 2
  local rid = v2 and require("lookout.ident").router_id(self.cfg) or nil
  local reqs = {}
  if b.kind == "days" then
    if not LV.table_ok(level, "days") then return nil end
    reqs[1] = { type = "execute", stmt = { sql = v2 and ("CREATE TABLE IF NOT EXISTS days (" .. LS.TABLES.days .. ")")
                                                   or "CREATE TABLE IF NOT EXISTS days (day TEXT PRIMARY KEY, v INTEGER, j TEXT NOT NULL, ts INTEGER)" } }
    for _, d in ipairs(b.days) do
      local j = d.j
      if level ~= "full" then j = json.stringify(LV.day(level, json.parse(d.j))) end
      local args = { { type = "text", value = d.day }, { type = "integer", value = "1" }, { type = "text", value = j },
                     { type = "integer", value = d.ts } }
      if v2 then args[5] = { type = "text", value = rid } end
      reqs[#reqs + 1] = { type = "execute", stmt = { sql = v2 and "INSERT OR REPLACE INTO days(day, v, j, ts, router) VALUES (?, ?, ?, ?, ?)"
                                                            or "INSERT OR REPLACE INTO days(day, v, j, ts) VALUES (?, ?, ?, ?)", args = args } }
    end
    reqs[#reqs + 1] = { type = "close" }
    return json.stringify({ requests = reqs }), string.format("%.0f", b.ms) .. "d.json"
  end
  local rq = v2 and sq(rid) or nil
  for _, tbl in ipairs(b.order) do
    local rows = LV.rows(level, tbl, b.tables[tbl] or {})
    local nc = LV.COLS_N and LV.COLS_N[tbl]
    local i = 1
    while i <= #rows do
      local chunk = {}
      for j = i, math.min(#rows, i + 299) do
        local r, t = rows[j], {}
        for k = 1, (r.n or nc or #r) do t[k] = sq(r[k]) end
        if v2 then t[#t + 1] = rq end
        chunk[#chunk + 1] = "(" .. table.concat(t, ",") .. ")"
      end
      local sql = "INSERT INTO " .. tbl .. "(" .. LV.COLS[tbl] .. (v2 and ",router" or "") .. ") VALUES " .. table.concat(chunk, ",")
      local key = v2 and "router, " or ""
      if tbl == "devices" then sql = sql .. " ON CONFLICT(" .. key .. "mac) DO UPDATE SET name=excluded.name, host=excluded.host, ip=excluded.ip, last_seen=excluded.last_seen"
      elseif tbl == "router" then sql = sql .. " ON CONFLICT(" .. key .. "ts) DO NOTHING" end
      reqs[#reqs + 1] = { type = "execute", stmt = { sql = sql } }
      i = i + 300
    end
  end
  if #reqs == 0 and not b.always then return nil end
  reqs[#reqs + 1] = { type = "close" }
  return json.stringify({ requests = reqs }), string.format("%.0f", b.ms) .. ".json"
end

function O:command()
  local base = self.ctx.base
  local env = self.ctx.scriptenv
  if self.s.https_client and self.s.https_client ~= "auto" then env = env .. "LOOKOUT_HTTPS_CLIENT=" .. shq(self.s.https_client) .. " " end
  if self.plain_cmd then return env .. base .. "/turso-send.sh </dev/null >/dev/null 2>&1 &" end
  return env .. base .. "/turso-send.sh " .. shq(self.outbox) .. " " .. shq(self.s.token_file or "") .. " " ..
    shq(self.s.url) .. " " .. shq(self.id) .. " " .. shq(self.layout_file) .. " </dev/null >/dev/null 2>&1 &"
end

------------------------------------------------------------------ test, read-back (API, CLI)
local function conn(s, token, run)
  return { url = LS.http_url(s.url), token = token, run = run, https_client = s.https_client }
end
M.conn = conn

-- libsql.lua's reason codes, in words for the Test button
local WHY = { no_answer = "no answer from that address", bad_url = "the address is not valid", bad_answer = "the answer was not from a database",
              not_configured = "it is not set up", no_url = "there is no address" }
local function words(why)
  why = tostring(why)
  local code = tonumber(why:match("^http_(%d+)$") or "")
  if code == 401 or code == 403 then return "the token was refused (HTTP " .. code .. ")" end
  if code then return "the server answered HTTP " .. code end
  return WHY[why] or why
end
M.words = words

function M.test(s, token, run)
  local c = conn(s, token, run)
  local rows, why = LS.execute(c, "SELECT 1")
  if not rows then
    local detail = HTTPS.problem(why, s.https_client) or ("Couldn't reach the database: " .. words(why) .. ". Check the address and the token.")
    return { ok = false, detail = detail }
  end
  local info, why2 = LS.inspect(c)
  if not info then return { ok = false, detail = "Connected, but couldn't list the tables: " .. tostring(why2) .. ". Check that the token can read the database." } end
  local layout = info.layout == 0 and "none" or info.layout >= 2 and "current" or "old"
  local ids
  if layout == "current" then
    local r = LS.execute(c, "SELECT DISTINCT router FROM days LIMIT 20")
    if r then ids = {}; for _, x in ipairs(r) do ids[#ids + 1] = x[1] end end
  end
  local detail = layout == "none" and "Connected. The database is empty. lookout creates its tables when you save."
    or layout == "old" and "Connected. The tables use the old layout. Saving upgrades them (export the database first)."
    or "Connected. The tables are up to date."
  return { ok = true, detail = detail, layout = layout, router_ids = ids }
end

-- days rows for this router since `from` (YYYY-MM-DD): the Worker's /lt/days answer
function M.history(s, token, rid, from, run)
  local c = conn(s, token, run)
  local info = LS.inspect(c)
  if not info then return nil, "unreachable" end
  if not info.tables.days then return { days = {}, out = {} } end
  local sql, args = "SELECT day, j FROM days WHERE day >= ? ORDER BY day LIMIT 400", { from }
  if info.columns.days and info.columns.days.router then
    sql, args = "SELECT day, j FROM days WHERE day >= ? AND router = ? ORDER BY day LIMIT 400", { from, rid }
  end
  local rows, why = LS.execute(c, sql, args)
  if not rows then return nil, why end
  local days, out = {}, {}
  for _, r in ipairs(rows) do
    local ok, d = pcall(json.parse, r[2] or "")
    if ok and type(d) == "table" then
      if type(d.out) == "table" then for _, o in ipairs(d.out) do out[#out + 1] = o end end
      d.out = nil
      days[r[1]] = d
    end
  end
  return { days = days, out = out }
end

function M.hello(s, token, rid, run)
  local c = conn(s, token, run)
  local info = LS.inspect(c)
  if not info then return nil, "unreachable" end
  if not info.tables.days then return { n = 0, first = nil, last = nil, router = rid, routers = {} } end
  local by = info.columns.days and info.columns.days.router
  local r = LS.execute(c, "SELECT count(*), min(day), max(day) FROM days" .. (by and " WHERE router = ?" or ""), by and { rid } or nil)
  if not r or not r[1] then return nil, "query" end
  return { n = tonumber(r[1][1]) or 0, first = r[1][2], last = r[1][3], router = rid, routers = { rid }, via = "router" }
end

return M
