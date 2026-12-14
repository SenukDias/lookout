-- sync/admin: what Settings → Cloud sync and `lookout sync` do (plan 17.7 API): list the sinks
-- with their status, test a destination, preview exactly what would be sent, estimate the
-- daily volume, save or remove a sink, and read old days back through the router.
-- Every function takes the config (config.load) and returns plain tables; api.lua and cli.lua
-- only translate. Secrets: tokens are accepted on apply/test and written to token files; no
-- answer ever contains one, except a metrics token lookout generated, returned once.
--
-- Public:
--   view(cfg, known_client?) -> { sinks = [...], clients, where, per_device_domains, history_source, levels }
--   test(cfg, draft, token) -> { ok, detail, layout?, scrape? }   (test and apply: a saved token,
--                     secret or header is used only at the address it was saved for; elsewhere
--                     { ok = false, error = "secret_again" })
--   preview(cfg, draft) -> { level, tables = { name = { cols, removed_cols, rows, note } }, order, body_sample }
--   estimate(cfg, draft) -> { rows_day, mb_day, basis, hours, levels = { totals|devices|full = { rows_day, mb_day } } }
--   apply(cfg, body) -> { ok, detail, need_consent?, token? }
--   remove(cfg, body) -> { ok }
--   hello(cfg) / history(cfg, from) -> the Worker's /lt/hello and /lt/days answers | nil, status, why
--   peek(cfg, from?) -> the cached hello / days answer, or nil (no token needed)
--   COMMANDS, KINDS, handlers(ctx)   the root actions (commands.lua): saving, removing and testing
--                                    (token files, the config) and the history read-back (a token)
local sys = require "lookout.sys"
local json = sys.json
local LV = require "lookout.sync.levels"
local SINKS = require "lookout.sync.sinks"
local HTTPS = require "lookout.sync.https"
local LIB = require "lookout.sync.sink_libsql"
local HOOK = require "lookout.sync.sink_webhook"

local M = { ORDER = { "router", "events", "days", "devices", "traffic", "dns", "flows" } }

local function perdom(cfg)
  local ok, f = pcall(require("lookout.config").read_features, cfg.base)
  local v = ok and f.per_device_domains
  if v == nil then v = cfg.per_device_domains end
  return v == true or v == "1" or v == "true"
end
M.perdom = perdom

local function syncjson(cfg) return sys.loadjson(cfg.run_dir .. "/sync.json", nil) end
local function rid(cfg) return require("lookout.ident").router_id(cfg) end
local function ctx(cfg) return { cfg = cfg, run = cfg.run_dir, data = cfg.data_dir, base = cfg.base, scriptenv = "", persist = SINKS.settings(cfg).queue_persist } end

function M.view(cfg, known_client)
  local sj = syncjson(cfg) or {}
  local st = {}
  for _, x in ipairs(type(sj.sinks) == "table" and sj.sinks or {}) do st[x.id] = x end
  local out = {}
  for _, s in ipairs(SINKS.list(cfg)) do
    out[#out + 1] = { id = s.id, label = s.label, type = s.type, enabled = s.enabled, url = s.type ~= "metrics" and s.url or nil, level = s.level,
                      interval = s.interval, header_name = s.header and s.header:match("^([^:]+)") or nil,
                      has_token = SINKS.has_token(s), legacy = s.legacy or false, src = s.src, status = st[s.id],
                      migrated_from = s.migrated_from or (s.legacy and "turso.env") or nil }
  end
  local set = SINKS.settings(cfg)
  local view = { sinks = out, where = SINKS.where(cfg), per_device_domains = perdom(cfg),
                 history_source = set.history_source, queue_mb = set.queue_mb, router_id = rid(cfg),
                 collector = sj.t ~= nil, levels = LV.LABEL }
  -- A dashboard with fresh capability data can skip both process probes on status polls.
  if known_client ~= set.https_client then
    view.can_install = require("lookout.platform").open({ cfg = cfg }).manager ~= "none"
    view.clients = HTTPS.clients(set.https_client)
  end
  return view
end

-- where a destination is: scheme (libsql and turso use https), host, port. A saved token, shared secret or
-- extra header was given for one place; it never goes to another without being typed again.
local DEFPORT = { https = 443, http = 80 }
local function origin(url)
  local scheme, host, port = SINKS.parse_url(url)
  if not scheme then return nil end
  if scheme == "libsql" or scheme == "turso" then scheme = "https" end
  return scheme .. "://" .. host:lower() .. ":" .. tostring(port or DEFPORT[scheme] or "")
end
M.origin = origin
local function moved(s, cur) return cur ~= nil and cur.type ~= "metrics" and origin(s.url) ~= origin(cur.url) end
local function again(s)
  return { ok = false, error = "secret_again",
           detail = s.type == "webhook" and "The address changed. Enter the shared secret again." or "The address changed. Enter the database token again." }
end

local function draft_sink(cfg, d)
  local cur = type(d) == "table" and d.id and SINKS.get(cfg, tostring(d.id)) or nil
  local s = {}
  for k, v in pairs(cur or {}) do s[k] = v end
  for _, k in ipairs({ "id", "label", "type", "url", "level", "interval", "header" }) do if type(d) == "table" and d[k] ~= nil then s[k] = d[k] end end
  s.https_client = s.https_client or SINKS.settings(cfg).https_client
  s.level = LV.norm(s.level) or "totals"
  -- the saved extra header stays with the saved address
  if moved(s, cur) and not (type(d) == "table" and d.header) then s.header = nil end
  return s, cur
end

------------------------------------------------------------------ test
function M.test(cfg, d, token)
  local s, cur = draft_sink(cfg, d)
  if s.type == "metrics" then
    return { ok = true, detail = "Prometheus reads /api/x?op=metrics with the bearer token. Add this to prometheus.yml:",
             scrape = M.scrape(cfg) }
  end
  local ok, why = SINKS.check_url(s.url, s.type)
  if not ok then return { ok = false, detail = why } end
  if token == nil or token == "" then
    if moved(s, cur) then return again(s) end
    token = cur and SINKS.read_token(cur) or nil
  end
  if s.type == "libsql" then
    local r = LIB.test(s, token, cfg.run_dir)
    return r
  elseif s.type == "webhook" then
    return HOOK.test(s, token, rid(cfg), cfg.run_dir)
  end
  return { ok = false, detail = "Choose a database, a webhook or Prometheus." }
end

function M.scrape(cfg, host)
  local port = tostring(cfg.port or 8080)
  return table.concat({
    "scrape_configs:",
    "  - job_name: lookout",
    "    metrics_path: /api/x",
    "    params: { op: [metrics] }",
    "    authorization: { credentials_file: /etc/prometheus/lookout.token }",
    "    static_configs:",
    "      - targets: ['" .. (host or cfg.lan_ip or "192.0.2.1") .. ":" .. port .. "']",
  }, "\n")
end

------------------------------------------------------------------ preview
-- the newest finished day from the Insights file, shaped like the cloud upload
local function sample_day(cfg)
  local ins = sys.loadjson(cfg.run_dir .. "/ins.json", nil) or sys.loadjson(cfg.data_dir .. "/ins.json", nil)
  if type(ins) ~= "table" or type(ins.days) ~= "table" then return nil end
  local today, best = sys.date("%Y-%m-%d"), nil
  for k in pairs(ins.days) do if k < today and (not best or k > best) then best = k end end
  if not best then return nil end
  local c = {}
  for f, v in pairs(ins.days[best]) do c[f] = v end
  c.out = {}
  return { day = best, j = json.stringify(c), ts = tostring(sys.time()) }
end

function M.preview(cfg, d)
  local s = draft_sink(cfg, d)
  local level = s.type == "metrics" and "totals" or s.level
  local sj = syncjson(cfg) or {}
  local sample = type(sj.sample) == "table" and sj.sample or {}
  local tables, batch = {}, { kind = "rows", ms = sys.time() * 1000, seq = 0, tables = {}, order = {} }
  for _, t in ipairs(M.ORDER) do
    local cols = {}
    for c in LV.COLS[t]:gmatch("[^,]+") do cols[#cols + 1] = c end
    local removed = {}
    for c in pairs(LV.removed(level, t)) do removed[#removed + 1] = c end
    table.sort(removed)
    local rows = {}
    if t ~= "days" then
      local raw = {}
      for _, x in ipairs(type(sample[t]) == "table" and sample[t] or {}) do
        local r = { n = x.n }
        for i = 1, x.n do local v = x.v[i]; if v ~= false then r[i] = v end end
        raw[#raw + 1] = r
      end
      local kept = LV.rows(level, t, raw)
      if #kept > 0 then batch.tables[t] = kept; batch.order[#batch.order + 1] = t end
      -- cells as display text (NULL for a missing value): luci.jsonc would drop a trailing nil
      for _, r in ipairs(kept) do local a = {}; for i = 1, r.n do a[i] = r[i] == nil and "NULL" or tostring(r[i]) end; rows[#rows + 1] = a end
    else
      local day = sample_day(cfg)
      if day and LV.table_ok(level, "days") then
        rows[1] = { day.day, "1", json.stringify(LV.day(level, json.parse(day.j))), day.ts }
        batch.days_sample = day
      end
    end
    tables[t] = { cols = cols, removed_cols = removed, rows = rows, n = #rows,
                  note = not LV.table_ok(level, t) and "Not sent at this level" or (LV.NOTE[t] and LV.NOTE[t][level]) or nil }
  end
  local body
  if s.type == "metrics" then
    local st = sys.loadjson(cfg.run_dir .. "/state.json", nil)
    body = require("lookout.sync.metrics").render(st, sj, { router_id = rid(cfg) })
  elseif #batch.order > 0 then
    if s.type == "webhook" then body = HOOK.body(batch, level, rid(cfg), 0, sys.time())
    else
      local o = LIB.new({ id = s.id or "preview", type = "libsql", url = s.url or "", token_file = s.token_file }, ctx(cfg))
      if not sys.exists(o.layout_file) then o.layout = function() return 2 end end
      body = o:serialise(batch, level)
    end
  end
  if body and #body > 6000 then body = body:sub(1, 6000) .. "\n… (" .. #body .. " bytes in all)" end
  return { level = level, order = M.ORDER, tables = tables, body_sample = body or "", collector = sj.t ~= nil }
end

------------------------------------------------------------------ estimate
-- bytes a row takes once serialised, per sink type, over the values' own size
local OVER = { libsql = 1.1, webhook = 1.2, metrics = 0 }
-- per device and day, for a router that has not measured a day yet (rows, bytes per row)
local GUESS = { router = { 1440, 40, fixed = true }, events = { 6, 70 }, events_router = { 4, 70, fixed = true }, days = { 1, 4000, fixed = true },
                days_totals = { 1, 1500, fixed = true }, days_devices = { 1, 3000, fixed = true }, devices = { 290, 70 }, traffic = { 400, 40 },
                dns = { 1500, 75 }, flows = { 300, 85 } }

local function level_tables(level)
  local l = { "router" }
  l[#l + 1] = level == "totals" and "events_router" or "events"
  l[#l + 1] = level == "full" and "days" or ("days_" .. level)
  if LV.RANK[level] >= 2 then l[#l + 1] = "devices"; l[#l + 1] = "traffic" end
  if level == "full" then l[#l + 1] = "dns"; l[#l + 1] = "flows" end
  return l
end

function M.estimate(cfg, d)
  local s = draft_sink(cfg, d)
  local sj = syncjson(cfg) or {}
  local stats = type(sj.stats) == "table" and sj.stats or {}
  local hours = sj.t and sj.since and math.min(24, (sj.t - sj.since) / 3600) or 0
  local measured = hours >= 1
  local ndev = 0
  local st = sys.loadjson(cfg.run_dir .. "/state.json", nil)
  if type(st) == "table" and type(st.devices) == "table" then ndev = #st.devices + (type(st.offline) == "table" and #st.offline or 0) end
  if ndev == 0 then ndev = 8 end
  local over = OVER[s.type] or 1.1
  local levels = {}
  for _, lv in ipairs(LV.LEVELS) do
    local rows, bytes = 0, 0
    for _, t in ipairs(level_tables(lv)) do
      if measured and t ~= "days" and t ~= "days_totals" and t ~= "days_devices" then
        local x = stats[t] or {}
        rows = rows + (x.rows or 0) * 24 / hours; bytes = bytes + (x.bytes or 0) * 24 / hours
      else
        local g = GUESS[t]
        local n = g.fixed and g[1] or g[1] * ndev
        local b = (t:match("^days") and stats[t] and stats[t].rows and stats[t].rows > 0) and (stats[t].bytes / stats[t].rows) or g[2]
        rows = rows + n; bytes = bytes + n * b
      end
    end
    levels[lv] = { rows_day = math.floor(rows + 0.5), mb_day = math.floor(bytes * over / 1e4 + 0.5) / 100 }
  end
  local lv = s.type == "metrics" and "totals" or s.level
  local r = levels[lv]
  if s.type == "metrics" then r = { rows_day = 0, mb_day = 0 } end
  return { rows_day = r.rows_day, mb_day = r.mb_day, basis = measured and "measured" or "estimated", hours = math.floor(hours * 10 + 0.5) / 10,
           devices = ndev, level = lv, levels = levels }
end

------------------------------------------------------------------ apply, remove
local function random_hex(n)
  local f = sys.open("/dev/urandom", "rb")
  local b = f and f:read(n) or ""
  if f then f:close() end
  if #b < n then return nil end
  return (b:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local function has(list, x) for _, v in ipairs(type(list) == "table" and list or {}) do if v == x then return true end end end

function M.apply(cfg, body)
  local d = type(body) == "table" and body.sink or nil
  if type(d) ~= "table" then return { ok = false, detail = "sink" } end
  local _, cur = draft_sink(cfg, d)
  -- A switch-off sends just the id and enabled=false. Keep the stored fields
  -- and secrets even if the form is half edited or the server is unreachable.
  if d.enabled == false and not d.type then
    if not cur then return { ok = false, detail = "This destination no longer exists." } end
    cur.enabled = false
    if cur.legacy then cur.migrated_from = "turso.env" end
    local ok, why = SINKS.save(cfg, cur)
    if not ok then return { ok = false, detail = why } end
    sys.writef(cfg.run_dir .. "/sync.reload", "1")
    return { ok = true }
  end
  local draft = {}
  for k, v in pairs(d) do draft[k] = v end
  draft.type = draft.type or (cur and cur.type)
  -- a sink moved from turso.env keeps level full even while site lists are off
  draft.keep_full = cur and cur.level == "full"
  local s, why = SINKS.check(draft, cfg, perdom(cfg))
  if not s then return { ok = false, detail = why } end
  s.https_client = SINKS.settings(cfg).https_client
  local token0 = type(body.token) == "string" and body.token or nil
  if moved(s, cur) and not token0 then return again(s) end
  if s.type == "webhook" and cur and cur.type == "webhook" and not moved(s, cur) and d.header == nil then s.header = cur.header end
  s.token_file = cur and cur.token_file or nil
  s.migrated_from = cur and cur.migrated_from or (cur and cur.legacy and "turso.env") or nil
  local token = type(body.token) == "string" and body.token or nil
  local made
  if s.type == "metrics" and not token and not (cur and SINKS.read_token(cur)) then token = random_hex(16); made = token end
  if s.type ~= "metrics" and not token and not (cur and SINKS.read_token(cur)) then
    return { ok = false, detail = s.type == "webhook" and "Enter the shared secret. The receiver uses it to check each batch." or "Enter the database token." }
  end
  if s.type == "libsql" and s.enabled then
    local tk = token or SINKS.read_token(cur)
    local t = LIB.test(s, tk, cfg.run_dir)
    if not t.ok then return { ok = false, detail = t.detail } end
    local o = LIB.new({ id = s.id, type = "libsql", url = s.url, token_file = s.token_file or SINKS.token_path(cfg, s.id) }, ctx(cfg))
    if t.layout == "old" and not has(body.consents, "sync_migrate") then
      return { ok = false, need_consent = "sync_migrate", layout = "old",
               detail = "This database uses the old table layout. Saving upgrades it: three tables are rebuilt in one transaction. Export the database first." }
    end
    if t.layout ~= "current" then
      local LS = require "lookout.sync.libsql"
      local okU, res = LS.upgrade(LIB.conn(s, tk, cfg.run_dir), cfg, rid(cfg), o.layout_file)
      if not okU then return { ok = false, detail = "The table upgrade failed and nothing was changed: " .. tostring(res) } end
    else
      sys.writef(o.layout_file, "2\n")
    end
  end
  local ok, err = SINKS.save(cfg, s, token)
  if not ok then return { ok = false, detail = err } end
  sys.writef(cfg.run_dir .. "/sync.reload", "1")
  return { ok = true, detail = s.enabled and "Saved. Sending starts within a minute." or "Saved. It is off, so nothing is sent.", token = made }
end

function M.remove(cfg, body)
  local id = type(body) == "table" and tostring(body.id or "") or ""
  if not id:match(SINKS.ID_PAT) then return { ok = false, detail = "id" } end
  local s = SINKS.get(cfg, id)
  if not s then return { ok = false, detail = "That destination no longer exists. Reload the page." } end
  local ok, why = SINKS.remove(cfg, id, true)
  if not ok then return { ok = false, detail = why } end
  if body.forget_queue then
    local o = (s.type == "libsql" and LIB or HOOK).new(s, ctx(cfg))
    if o and o.outbox then for _, f in ipairs(sys.ls(o.outbox)) do if f:match("%.json$") then sys.remove(o.outbox .. "/" .. f) end end end
  end
  sys.writef(cfg.run_dir .. "/sync.reload", "1")
  return { ok = true }
end

------------------------------------------------------------------ history read-back (plan 17.6)
local function source(cfg)
  local set = SINKS.settings(cfg)
  if set.history_source == "off" or set.history_source == "worker" then return nil, "404 Not Found", "history through the router is off" end
  local rep = sys.loadjson(cfg.run_dir .. "/doctor.json", nil)
  if type(rep) == "table" and rep.tier == "light" then return nil, "404 Not Found", "not on the light tier" end
  for _, s in ipairs(SINKS.list(cfg)) do
    if s.type == "libsql" and s.enabled then return s end
  end
  return nil, "404 Not Found", "no libSQL destination"
end

local function cached(cfg, name, fn)
  local p = cfg.run_dir .. "/history-" .. name .. ".json"
  local st = sys.stat(p)
  if st and sys.time() - st.mtime < 3600 then
    local v = sys.loadjson(p, nil)
    if v then return v end
  end
  local v, why = fn()
  if v then pcall(sys.writef, p, json.stringify(v)) end
  return v, why
end

-- api.lua running unprivileged: the collector's cached answer, when the read-back is allowed and
-- the copy is under an hour old (nil otherwise: then the collector is asked; it can read the token)
function M.peek(cfg, from)
  local s, st, why = source(cfg)
  if not s then return nil, st, why end
  local p = cfg.run_dir .. "/history-" .. (from and ("days-" .. from) or "hello") .. ".json"
  local fst = sys.stat(p)
  if fst and sys.time() - fst.mtime < 3600 then return sys.loadjson(p, nil) end
end

function M.hello(cfg)
  local s, st, why = source(cfg)
  if not s then return nil, st, why end
  local v, w = cached(cfg, "hello", function() return LIB.hello(s, SINKS.read_token(s), rid(cfg), cfg.run_dir) end)
  if not v then return nil, "502 Bad Gateway", w end
  return v
end

function M.history(cfg, from)
  if type(from) ~= "string" or not from:match("^%d%d%d%d%-%d%d%-%d%d$") then return nil, "400 Bad Request", "from=YYYY-MM-DD" end
  local s, st, why = source(cfg)
  if not s then return nil, st, why end
  local v, w = cached(cfg, "days-" .. from, function() return LIB.history(s, SINKS.read_token(s), rid(cfg), from, cfg.run_dir) end)
  if not v then return nil, "502 Bad Gateway", w end
  return v
end

------------------------------------------------------------------ root actions (commands.lua)
-- A destination draft as Settings → Cloud sync sends it. Only these fields, each typed and
-- shape-checked here; sinks.check() checks them again, with the config, before anything is saved.
M.KINDS = {}
local K = M.KINDS
local SINK_TEXT = { label = 40, url = 300, header = 300 }
function K.https_client(v)
  if HTTPS.valid(v) then return v end
  return nil, "client"
end
function K.sinkid(v)
  if type(v) == "string" and #v >= 1 and #v <= 24 and v:match("^[%w_]+$") then return v end
  return nil, "id"
end
function K.sink(v)
  if type(v) ~= "table" then return nil, "sink" end
  local o = {}
  if v.id ~= nil then local id = K.sinkid(v.id); if not id then return nil, "id" end; o.id = id end
  if v.type ~= nil then
    if type(v.type) ~= "string" or not SINKS.TYPES[v.type] then return nil, "type" end
    o.type = v.type
  end
  for k, max in pairs(SINK_TEXT) do
    local x = v[k]
    if x ~= nil then
      if type(x) ~= "string" or #x > max or x:find("[%c\\]") then return nil, k end
      o[k] = x
    end
  end
  if o.url and o.url ~= "" and not SINKS.parse_url(o.url) then return nil, "url" end
  if v.level ~= nil then
    local l = LV.norm(v.level)
    if not l then return nil, "level" end
    o.level = l
  end
  if v.interval ~= nil then
    local n = tonumber(v.interval)
    if not n or n ~= n or n < 0 or n > 1e7 then return nil, "interval" end
    o.interval = math.floor(n)
  end
  if v.enabled ~= nil then
    if v.enabled == true or v.enabled == false then o.enabled = v.enabled
    elseif v.enabled == "1" or v.enabled == "0" then o.enabled = v.enabled == "1"
    else return nil, "enabled" end
  end
  return o
end
-- a token or shared secret: what sinks.save() accepts (no spaces or control characters)
function K.token(v)
  if type(v) == "string" and #v >= 1 and #v <= 4096 and not v:find("[%c%s]") then return v end
  return nil, "token"
end
-- saving or removing: 400 when it did not happen (a consent asked for is not a failure)
local function saved(o)
  if o.ok and type(o.result) == "table" and o.result.ok == false and not o.result.need_consent then return "400 Bad Request", o.result end
end
M.COMMANDS = {
  -- apply, test and the history read-back talk to the destination: in their own process
  sync_apply = { args = { sink = "sink", token = "token?", consents = "consents?" }, reply = saved, background = "sync_apply" },
  sync_client = { args = { client = "https_client", install = "bool?" }, reply = saved, background = "sync_apply" },
  sync_remove = { args = { id = "sinkid", forget_queue = "bool?" }, reply = saved },
  sync_test = { args = { sink = "sink", token = "token?" }, background = true, reply = function(o)
    if o.ok and type(o.result) == "table" and o.result.error == "secret_again" then return "400 Bad Request", o.result end
  end },
  -- the Worker's answer as it came, or its status and error
  sync_history = { args = { from = "date?" }, background = true, reply = function(o)
    if not o.ok or type(o.result) ~= "table" then return nil end
    if o.result.status then return o.result.status, { error = o.result.error } end
    return "200 OK", o.result.answer or {}
  end },
}

function M.handlers(ctx)
  local cfg = ctx.cfg
  return {
    sync_apply = function(a) return M.apply(cfg, a) end,
    sync_client = function(a)
      local clients, why = SINKS.save_client(cfg, a.client, a.install)
      return { ok = clients ~= nil, clients = clients, detail = why }
    end,
    sync_remove = function(a) return M.remove(cfg, a) end,
    sync_test = function(a) return M.test(cfg, a.sink, a.token) end,
    sync_history = function(a)
      local v, st, why
      if a.from then v, st, why = M.history(cfg, a.from) else v, st, why = M.hello(cfg) end
      if not v then return { status = st, error = why } end
      return { answer = v }
    end,
  }
end

return M
