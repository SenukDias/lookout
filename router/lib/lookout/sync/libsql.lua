-- sync/libsql: talk to Turso or a self-hosted libSQL server over its HTTP API (Hrana over HTTP,
-- POST /v2/pipeline), and the cloud table layout (plan 17.5, phase 8).
--
-- Layout 1 (before phase 8): the tables of router/schema.sql without a router column, no meta.
-- Layout 2: every table has `router TEXT` (the router_id of the router that sent the row);
--   devices, router and days have it in their primary key ((router, mac), (router, ts),
--   (router, day)), and meta(k, v) holds layout = 2. SQLite cannot change a primary key in place,
--   so upgrade rebuilds those three (create *_v2, copy the rows with the id given for old rows,
--   drop, rename) and adds the column to the other four, all in one transaction: one Hrana
--   batch whose steps run only while the previous one succeeded, then COMMIT, else ROLLBACK.
--   Nothing is changed without an explicit request (`lookout sync upgrade`, which asks first).
-- The queue (sync/queue.lua) and the day upload (insights.cloud) write layout 1 rows until this
-- router has seen layout 2 (`<data_dir>/turso.layout`, written by test() and upgrade()).
--
-- Transport: https:// (and libsql://) through `openssl s_client` like turso-send.sh, with the
-- request in a mode-600 file in the run dir (the token never on a command line); http:// through
-- sys.http (a self-hosted server on the LAN; the tests' stand-in).
--
-- Public:
--   LAYOUT = 2, TABLES, PK
--   conf(cfg) -> { url, token } | nil, why         from <data_dir>/turso.env
--   post(c, body_table) -> response table | nil, why
--   execute(c, sql, args) -> rows, cols | nil, why  one statement (args: strings / numbers)
--   inspect(c) -> { layout = 0 | 1 | 2 | nil, tables = { name = true }, columns = { t = { col = true } }, missing_router = { t } }
--   plan(info, old_router) -> { steps = { sql | { sql, args } }, summary = { lines } }   (pure)
--   batch(steps) -> the Hrana batch request (pure): BEGIN, steps, COMMIT, ROLLBACK when anything failed
--   upgrade(c, cfg, old_router, layout_file) -> true, summary | nil, why
--   create_v2() -> statements for an empty database
--   local_layout(cfg, file) -> 1 | 2     what this router writes (turso.layout, or a sink's own file)
--   convert_stmt(stmt, rid) convert_queue(dir, rid)   queued layout 1 requests -> layout 2
local sys = require "lookout.sys"
local json = sys.json

local M = { LAYOUT = 2 }

-- layout 2, column lists as the queue sends them (router last)
M.TABLES = {
  devices = "router TEXT NOT NULL, mac TEXT NOT NULL, name TEXT, host TEXT, ip TEXT, first_seen INTEGER, last_seen INTEGER, PRIMARY KEY (router, mac)",
  dns     = "ts INTEGER NOT NULL, mac TEXT, ip TEXT, domain TEXT NOT NULL, app TEXT, router TEXT",
  flows   = "ts INTEGER NOT NULL, mac TEXT, ip TEXT, dst TEXT, proto TEXT, port INTEGER, bytes INTEGER, router TEXT",
  traffic = "ts INTEGER NOT NULL, mac TEXT NOT NULL, down INTEGER, up INTEGER, sig INTEGER, router TEXT",
  events  = "ts INTEGER NOT NULL, mac TEXT, kind TEXT, text TEXT, router TEXT",
  router  = "router TEXT NOT NULL, ts INTEGER NOT NULL, wan_rx INTEGER, wan_tx INTEGER, cpu REAL, mem REAL, conns INTEGER, clients INTEGER, PRIMARY KEY (router, ts)",
  days    = "router TEXT NOT NULL, day TEXT NOT NULL, v INTEGER, j TEXT NOT NULL, ts INTEGER, PRIMARY KEY (router, day)",
}
M.ORDER = { "devices", "dns", "flows", "traffic", "events", "router", "days" }
-- the three tables whose primary key gains the router, with their layout 1 columns
M.PK = {
  devices = "mac, name, host, ip, first_seen, last_seen",
  router  = "ts, wan_rx, wan_tx, cpu, mem, conns, clients",
  days    = "day, v, j, ts",
}
M.INDEXES = {
  "CREATE INDEX IF NOT EXISTS dns_ts ON dns(ts)",
  "CREATE INDEX IF NOT EXISTS dns_mac_ts ON dns(mac, ts)",
  "CREATE INDEX IF NOT EXISTS flows_mac_ts ON flows(mac, ts)",
  "CREATE INDEX IF NOT EXISTS traffic_mac_ts ON traffic(mac, ts)",
  "CREATE INDEX IF NOT EXISTS events_ts ON events(ts)",
  "CREATE INDEX IF NOT EXISTS dns_router_ts ON dns(router, ts)",
  "CREATE INDEX IF NOT EXISTS events_router_ts ON events(router, ts)",
}
M.META = "CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT)"

------------------------------------------------------------------ config and transport
function M.conf(cfg)
  local env = sys.readf(cfg.data_dir .. "/turso.env")
  if not env then return nil, "not_configured" end
  local url = env:match("TURSO_URL=['\"]?([^'\"\n]+)")
  local token = env:match("TURSO_TOKEN=['\"]?([^'\"\n]+)")
  if not url then return nil, "no_url" end
  return { url = url:gsub("^libsql://", "https://"):gsub("/+$", ""), token = token, run = cfg.run_dir }
end

M.TIMEOUT_S = 30   -- one request; the collector waits for sync_test and the upgrade
M.MAX_BYTES = 4 * 1024 * 1024   -- history() can ask a self-hosted libSQL for up to 400 days of JSON

local function ca_arg()
  if sys.exists("/etc/ssl/certs/ca-certificates.crt") then return "-CAfile /etc/ssl/certs/ca-certificates.crt" end
  if sys.exists("/etc/ssl/cert.pem") then return "-CAfile /etc/ssl/cert.pem" end
  return "-CApath /etc/ssl/certs"
end

local function parse_http(raw)
  local status, body = sys._parse_http(raw, M.MAX_BYTES)
  if not status then return nil, body end
  return status, body
end
M.parse_http = parse_http

local function is_ip4(h)
  local a, b, c, d = h:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then return false end
  a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
  return a <= 255 and b <= 255 and c <= 255 and d <= 255
end

function M.post(c, req)
  local body = json.stringify(req)
  local status, resp
  if c.url:match("^http://") then
    local h = { ["Content-Type"] = "application/json" }
    if c.token and c.token ~= "" then h.Authorization = "Bearer " .. c.token end
    status, resp = sys.http(c.url .. "/v2/pipeline", { method = "POST", headers = h, body = body, timeout = 30, max_bytes = M.MAX_BYTES })
    if not status then return nil, resp end
  else
    local host, port, prefix = c.url:match("^https://([%w%.%-]+):?(%d*)(/?[^%s]*)$")
    local v6 = false
    if not host and c.url:match("^https://%[") then
      host, port, prefix = c.url:match("^https://%[([%x:%.]+)%]:?(%d*)(/?[^%s]*)$")
      v6 = host ~= nil
    end
    if not host then return nil, "bad_url" end
    local portn = port ~= "" and tonumber(port) or 443
    if not portn or portn < 1 or portn > 65535 then return nil, "bad_url" end
    local hhost = v6 and ("[" .. host .. "]") or host
    local f = (c.run or "/tmp/lookout") .. "/libsql-req." .. tostring(sys.getpid())
    local qf = sys.shquote(f)
    local ok = sys.writef_private(f, "POST " .. prefix .. "/v2/pipeline HTTP/1.1\r\nHost: " .. hhost .. (portn ~= 443 and (":" .. portn) or "") ..
      "\r\nAuthorization: Bearer " .. (c.token or "") ..
      "\r\nContent-Type: application/json\r\nContent-Length: " .. #body .. "\r\nConnection: close\r\n\r\n" .. body)
    if not ok then sys.remove(f); return nil, "cannot write the request" end
    -- RFC 6066 §3: literal IPv4/IPv6 addresses omit SNI and use -verify_ip; hostnames use -servername + -verify_hostname
    local conn = hhost .. ":" .. portn
    local varg = (v6 or is_ip4(host))
      and ("-verify_ip " .. sys.shquote(host))
      or ("-servername " .. sys.shquote(host) .. " -verify_hostname " .. sys.shquote(host))
    local raw, why = sys.run_for("openssl s_client -quiet -connect " .. sys.shquote(conn) .. " " .. varg ..
      " " .. ca_arg() .. " -verify_return_error < " .. qf .. " 2>/dev/null", M.TIMEOUT_S, M.MAX_BYTES + 16384)
    sys.remove(f)
    if why == "timeout" then return nil, "timeout" end
    if why == "too_large" then return nil, "too_large" end
    status, resp = parse_http(raw)
    if not status then return nil, resp end
  end
  if status ~= 200 then return nil, "http_" .. tostring(status) end
  local okp, v = pcall(json.parse, resp or "")
  if not okp or type(v) ~= "table" or type(v.results) ~= "table" then return nil, "bad_answer" end
  return v
end

local function arg(v)
  if type(v) == "number" then
    if v == math.floor(v) then return { type = "integer", value = string.format("%d", v) } end
    return { type = "float", value = v }
  end
  if v == nil then return { type = "null" } end
  return { type = "text", value = tostring(v) }
end
local function stmt(s)
  if type(s) == "string" then return { sql = s } end
  local a = {}
  for i, v in ipairs(s.args or {}) do a[i] = arg(v) end
  return { sql = s.sql, args = a }
end

function M.execute(c, sql, args)
  local r, why = M.post(c, { requests = { { type = "execute", stmt = stmt({ sql = sql, args = args }) }, { type = "close" } } })
  if not r then return nil, why end
  local x = r.results[1] or {}
  if x.type == "error" then return nil, (x.error and x.error.message) or "error" end
  local res = x.response and x.response.result or {}
  local cols, rows = {}, {}
  for i, col in ipairs(res.cols or {}) do cols[i] = col.name end
  for _, row in ipairs(res.rows or {}) do
    local o = {}
    for i, cell in ipairs(row) do o[i] = type(cell) == "table" and cell.value or nil end
    rows[#rows + 1] = o
  end
  return rows, cols
end

------------------------------------------------------------------ layout
function M.inspect(c)
  local rows, why = M.execute(c, "SELECT name FROM sqlite_master WHERE type = 'table'")
  if not rows then return nil, why end
  local info = { tables = {}, columns = {}, missing_router = {} }
  for _, r in ipairs(rows) do info.tables[r[1]] = true end
  local any = false
  for _, t in ipairs(M.ORDER) do
    if info.tables[t] then
      any = true
      local cols = {}
      local ci = M.execute(c, "SELECT name FROM pragma_table_info(?)", { t }) or {}
      for _, r in ipairs(ci) do cols[r[1]] = true end
      info.columns[t] = cols
      if not cols.router then info.missing_router[#info.missing_router + 1] = t end
    end
  end
  if info.tables.meta then
    local m = M.execute(c, "SELECT v FROM meta WHERE k = 'layout'")
    info.layout = m and m[1] and tonumber(m[1][1]) or nil
  end
  if not info.layout then info.layout = any and 1 or 0 end
  if info.layout >= 2 and #info.missing_router > 0 then info.layout = 1 end   -- meta says 2 but a table was left behind
  return info
end

-- statements for an empty database
function M.create_v2()
  local s = { M.META }
  for _, t in ipairs(M.ORDER) do s[#s + 1] = "CREATE TABLE IF NOT EXISTS " .. t .. " (" .. M.TABLES[t] .. ")" end
  for _, i in ipairs(M.INDEXES) do s[#s + 1] = i end
  s[#s + 1] = "INSERT OR REPLACE INTO meta(k, v) VALUES ('layout', '2')"
  return s
end

-- the upgrade from what inspect() found; old rows get old_router
function M.plan(info, old_router)
  assert(require("lookout.ident").valid(old_router), "router id")
  local steps, sum = { M.META }, {}
  for _, t in ipairs(M.ORDER) do
    local cols = info.columns[t]
    if not info.tables[t] then
      steps[#steps + 1] = "CREATE TABLE IF NOT EXISTS " .. t .. " (" .. M.TABLES[t] .. ")"
      sum[#sum + 1] = t .. ": created"
    elseif cols.router then
      steps[#steps + 1] = { sql = "UPDATE " .. t .. " SET router = ? WHERE router IS NULL", args = { old_router } }
      sum[#sum + 1] = t .. ": has the router column (rows without one get '" .. old_router .. "')"
    elseif M.PK[t] then
      local v2 = t .. "_v2"
      steps[#steps + 1] = "DROP TABLE IF EXISTS " .. v2
      steps[#steps + 1] = "CREATE TABLE " .. v2 .. " (" .. M.TABLES[t] .. ")"
      steps[#steps + 1] = { sql = "INSERT INTO " .. v2 .. " (router, " .. M.PK[t] .. ") SELECT ?, " .. M.PK[t] .. " FROM " .. t, args = { old_router } }
      steps[#steps + 1] = "DROP TABLE " .. t
      steps[#steps + 1] = "ALTER TABLE " .. v2 .. " RENAME TO " .. t
      sum[#sum + 1] = t .. ": rebuilt with (router, " .. M.PK[t]:match("^[^,]+") .. ") as the primary key; existing rows get '" .. old_router .. "'"
    else
      -- the default labels existing rows at once, and rows a layout 1 router still sends (the old
      -- router, until it learns the new layout) get its id instead of NULL. DDL takes no bound
      -- arguments; old_router is checked by ident.valid ([%w._-] only) before it gets here.
      steps[#steps + 1] = "ALTER TABLE " .. t .. " ADD COLUMN router TEXT NOT NULL DEFAULT '" .. old_router .. "'"
      sum[#sum + 1] = t .. ": router column added; existing rows get '" .. old_router .. "'"
    end
  end
  for _, i in ipairs(M.INDEXES) do steps[#steps + 1] = i end
  steps[#steps + 1] = "INSERT OR REPLACE INTO meta(k, v) VALUES ('layout', '2')"
  steps[#steps + 1] = { sql = "INSERT OR REPLACE INTO meta(k, v) VALUES ('old_rows_router', ?)", args = { old_router } }
  steps[#steps + 1] = { sql = "INSERT OR REPLACE INTO meta(k, v) VALUES ('upgraded_at', ?)", args = { sys.time() } }
  return { steps = steps, summary = sum }
end

-- one transaction: every step runs only if the one before it succeeded; COMMIT only after the
-- last; ROLLBACK when COMMIT did not run or failed (Hrana batch conditions)
function M.batch(steps)
  local b = { { stmt = { sql = "BEGIN IMMEDIATE" } } }
  for i, s in ipairs(steps) do b[#b + 1] = { condition = { type = "ok", step = i - 1 }, stmt = stmt(s) } end
  local n = #b
  b[#b + 1] = { condition = { type = "ok", step = n - 1 }, stmt = { sql = "COMMIT" } }
  b[#b + 1] = { condition = { type = "not", cond = { type = "ok", step = n } }, stmt = { sql = "ROLLBACK" } }
  return { type = "batch", batch = { steps = b } }
end

-- run a batch; nil, the first error when any step failed (the transaction was rolled back).
-- step_results / step_errors are arrays with nulls (steps that did not run, or had no error),
-- so they are read by index up to the known number of steps, never with #.
function M.run_batch(c, steps)
  local req = M.batch(steps)
  local total = #req.batch.steps
  local r, why = M.post(c, { requests = { req, { type = "close" } } })
  if not r then return nil, why end
  local x = r.results[1] or {}
  if x.type == "error" then return nil, (x.error and x.error.message) or "error" end
  local res = x.response and x.response.result or {}
  local errs, results = res.step_errors or {}, res.step_results or {}
  for i = 1, total - 1 do
    local e = errs[i]
    if type(e) == "table" and e.message then return nil, "step " .. (i - 1) .. ": " .. e.message end
  end
  if type(results[total - 1]) ~= "table" then return nil, "not committed" end   -- COMMIT is the second to last step
  return true
end

-- A queued layout 1 request rewritten for layout 2 (rows queued before an upgrade must not be
-- rejected by the new primary keys): INSERT INTO t(cols) VALUES (...),(...) [ON CONFLICT(k) ...]
-- gains the router column and value; the day upload's INSERT OR REPLACE INTO days(...) VALUES
-- (?, ?, ?, ?) gains a fifth argument. Values are split on top-level parentheses, outside quoted
-- strings ('' is an escaped quote), so names containing "),(" survive. Returns the request
-- unchanged when it is not one of those or already has the router column.
local function tuples(rest, map)
  local out, i, n, depth, inq, start = {}, 1, #rest, 0, false, nil
  while i <= n do
    local ch = rest:sub(i, i)
    if inq then
      if ch == "'" then if rest:sub(i + 1, i + 1) == "'" then i = i + 1 else inq = false end end
    elseif ch == "'" then inq = true
    elseif ch == "(" then if depth == 0 then start = i end; depth = depth + 1
    elseif ch == ")" then
      depth = depth - 1
      if depth == 0 then out[#out + 1] = map(rest:sub(start + 1, i - 1)) end
    elseif depth == 0 and ch ~= "," and ch ~= " " then break end
    i = i + 1
  end
  return out, rest:sub(i)
end

function M.erase_stmt(st, matches, day)
  local sql = st.sql
  local head, tbl, rest = sql:match("^(INSERT INTO (%w+)%([^)]*%) VALUES )(.*)$")
  if tbl == "devices" or tbl == "traffic" or tbl == "dns" or tbl == "flows" or tbl == "events" then
    local changed = false
    local rows, tail = tuples(rest, function(row)
      local mac, ip
      if tbl == "devices" then mac = row:match("^'([^']*)'")
      else
        local who
        who, ip = row:match("^[^,]+,([^,]+),'([^']*)'")
        mac = (who or row:match("^[^,]+,([^,]+)") or ""):match("^'([^']*)'$")
      end
      if matches(tbl, mac, ip) then changed = true; return nil end
      return "(" .. row .. ")"
    end)
    if changed then
      if #rows == 0 then return nil, true end
      st.sql = head .. table.concat(rows, ",") .. (tail ~= "" and " " .. tail or "")
      return st, true
    end
  elseif sql:match("^INSERT OR REPLACE INTO days%(") and st.args and st.args[3] then
    local rec = json.parse(st.args[3].value)
    if day(rec) then st.args[3].value = json.stringify(rec); return st, true end
  end
  return st, false
end

function M.convert_stmt(st, rid)
  if type(st) ~= "table" or type(st.sql) ~= "string" then return st end
  local sql = st.sql
  local t, cols = sql:match("^INSERT OR REPLACE INTO (%w+)%(([^)]*)%) VALUES %(%?")
  if t then
    if cols:find("router", 1, true) then return st end
    local a = {}
    for i, v in ipairs(st.args or {}) do a[i] = v end
    a[#a + 1] = { type = "text", value = rid }
    local q = {}
    for _ = 1, #a do q[#q + 1] = "?" end
    return { sql = "INSERT OR REPLACE INTO " .. t .. "(" .. cols .. ", router) VALUES (" .. table.concat(q, ", ") .. ")", args = a }
  end
  if sql:match("^CREATE TABLE IF NOT EXISTS days ") then return { sql = "CREATE TABLE IF NOT EXISTS days (" .. M.TABLES.days .. ")" } end
  local head, rest = sql:match("^(INSERT INTO %w+%([^)]*%) VALUES )(.*)$")
  if not head then return st end
  t, cols = head:match("^INSERT INTO (%w+)%(([^)]*)%)")
  if cols:find("router", 1, true) then return st end
  local rq = "'" .. tostring(rid):gsub("'", "''") .. "'"
  local out, tail = tuples(rest, function(row) return "(" .. row .. "," .. rq .. ")" end)
  tail = tail:gsub("^%s*ON CONFLICT%((%w+)%)", " ON CONFLICT(router, %1)")
  return { sql = "INSERT INTO " .. t .. "(" .. cols .. ",router) VALUES " .. table.concat(out, ",") .. tail, args = st.args }
end

-- every queued batch in dir (<run>/q/*.json) rewritten for layout 2; returns how many changed
function M.convert_queue(dir, rid)
  local n = 0
  for _, f in ipairs(sys.ls(dir)) do
    if f:match("%.json$") then
      local p = dir .. "/" .. f
      local raw = sys.readf(p)
      local ok, v = pcall(json.parse, raw or "")
      if ok and type(v) == "table" and type(v.requests) == "table" then
        local changed = false
        for _, r in ipairs(v.requests) do
          if r.type == "execute" then
            local new = M.convert_stmt(r.stmt, rid)
            if new ~= r.stmt then r.stmt = new; changed = true end
          end
        end
        if changed then sys.writef(p, json.stringify(v)); n = n + 1 end
      end
    end
  end
  return n
end

-- file: the sink's layout file (sync/sink_libsql.lua); default <data>/turso.layout (the sink "turso")
function M.local_layout(cfg, file) return tonumber((sys.readf(file or (cfg.data_dir .. "/turso.layout")) or ""):match("%d+") or "") or 1 end
local function save_layout(cfg, v, file) sys.writef(file or (cfg.data_dir .. "/turso.layout"), tostring(v) .. "\n") end
M.save_layout = save_layout

function M.upgrade(c, cfg, old_router, file)
  local info, why = M.inspect(c)
  if not info then return nil, why end
  if info.layout >= 2 then save_layout(cfg, 2, file); return true, { "already layout 2" } end
  local p = info.layout == 0 and { steps = M.create_v2(), summary = { "empty database: tables created in layout 2" } } or M.plan(info, old_router)
  local ok, err = M.run_batch(c, p.steps)
  if not ok then return nil, err end
  local after = M.inspect(c)
  if not after or after.layout ~= 2 then return nil, "the database does not report layout 2 after the upgrade" end
  save_layout(cfg, 2, file)
  return true, p.summary
end

return M
