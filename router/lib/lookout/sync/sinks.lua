-- sync/sinks: the configured cloud-sync destinations (plan 17.7 `config sink` sections), the
-- shared queue settings (`config sync`), the pre-phase-11 <data>/turso.env, its one-time
-- migration, and the writes the Settings page makes. docs/cloud-sync.md describes the options.
--
-- Where sinks live: lookout's settings (settings.lua: UCI /etc/config/lookout on a package
-- install, else <base>/lookout.conf). A section is `config sink '<id>'` (or an anonymous
-- `config sink` with `option id`). Options: id, type (libsql | webhook | metrics), enabled,
-- url, token_file (libsql token, webhook secret or metrics bearer token), level (totals |
-- devices | full; "aggregate" is read as totals), interval (seconds between sends), header
-- (webhook only: one extra "Name: value" header).
--
-- turso.env: while no sink section has the id "turso", a <data>/turso.env (TURSO_URL,
-- TURSO_TOKEN) is read as the libsql sink "turso" at level full with the old hourly interval:
-- exactly what the router sent before sinks existed. migrate() writes that sink into the
-- config; its token_file stays the turso.env (the secret is not copied anywhere), so the old
-- bundle still works after a rollback.
--
-- Public:
--   TYPES, ID_PAT
--   where(cfg) -> "uci" | "file"
--   settings(cfg) -> { queue_mb, queue_persist, history_source, https_client }
--   list(cfg) -> { sink, ... }  (enabled or not; secrets never read here)
--   get(cfg, id) -> sink | nil
--   legacy_env(cfg) -> { url, token } | nil         <data>/turso.env
--   read_token(sink) -> string | nil                the token / secret (bare file or env file)
--   check(draft, cfg, perdom) -> clean sink | nil, why
--   default_label(sink) -> "Turso" | "Database" | "Webhook" | "Prometheus metrics"   (option label wins)
--   save(cfg, sink, token) -> true | nil, why      config section (+ token file, mode 600)
--   remove(cfg, id, forget_token) -> true | nil, why
--   migrate(cfg, { dry = bool }) -> { done, text, sink } | nil, why   (migrate.lua runs it at start)
--   token_path(cfg, id) -> default token file path
local sys = require "lookout.sys"
local CONFIG = require "lookout.config"
local SET = require "lookout.settings"
local LV = require "lookout.sync.levels"

local HTTPS = require "lookout.sync.https"
local M = {}
M.TYPES = { libsql = true, webhook = true, metrics = true }
M.ID_PAT = "^[%w_]+$"   -- UCI section names: letters, digits, underscore
M.ORDER = { "id", "label", "type", "enabled", "url", "token_file", "level", "interval", "header", "migrated_from" }

local function truthy(v) return v == "1" or v == "true" or v == "yes" or v == "on" or v == true end

function M.where(cfg) return (SET.where(cfg and cfg.base, sys)) end

local function store(cfg) return SET.load(cfg and cfg.base) end
local function sections(cfg) local st = store(cfg); return st.secs, st.src end

local function settings(secs)
  local s = { queue_mb = 4, queue_persist = false, history_source = "auto", https_client = "auto" }
  for _, x in ipairs(secs) do
    if x.type == "sync" then
      if HTTPS.valid(x.o.https_client) then s.https_client = x.o.https_client end
      s.queue_mb = math.max(1, math.min(64, tonumber(x.o.queue_mb) or 4))
      s.queue_persist = truthy(x.o.queue_persist)
      local h = x.o.history_source
      if h == "auto" or h == "worker" or h == "router" or h == "off" then s.history_source = h end
    end
  end
  return s
end

function M.settings(cfg) return settings(sections(cfg)) end

local CLIENT_PACKAGE = { openssl = "openssl-util", curl = "curl" }

function M.save_client(cfg, mode, install)
  if not HTTPS.valid(mode) then return nil, "Choose Automatic, curl or OpenSSL." end
  local clients = HTTPS.clients(mode)
  local pkg = CLIENT_PACKAGE[mode]
  if install and not pkg then return nil, "Choose a client to install." end
  if pkg and not clients.active then
    if not install then return nil, HTTPS.unavailable(mode) end
    local platform = require "lookout.platform"
    local pl = platform.open({ cfg = cfg })
    if pl.manager == "none" then return nil, "This firmware has no supported package manager." end
    -- Only the server-side package names above may reach apk or opkg.
    local out, busy = pl:install(pkg, { update = true, timeout = 240 })
    if busy then return nil, platform.BUSY_TEXT end
    clients = HTTPS.clients(mode)
    if not clients.active then
      local msg = (out or ""):lower()
      if msg:find("no space") or msg:find("not enough space") or msg:find("insufficient space") then
        return nil, "There isn't enough space to install " .. pkg .. ". Free some storage and try again."
      end
      return nil, "Couldn't install or start " .. pkg .. ". Check the router's connection and package feeds, then try again."
    end
  end
  local st = store(cfg)
  local sync = SET.sections(st, "sync")
  local name = sync[#sync] and sync[#sync].name or "sync"
  if SET.section(st, name) and SET.section(st, name).type ~= "sync" then return nil, "The sync section name is already in use." end
  SET.set(st, name, "sync", "https_client", mode)
  if not SET.commit(st) then return nil, "Couldn't save the HTTPS client." end
  sys.writef(cfg.run_dir .. "/sync.reload", "1")
  return clients
end

function M.legacy_env(cfg)
  local env = sys.readf(cfg.data_dir .. "/turso.env")
  if not env then return nil end
  local url = env:match("TURSO_URL=['\"]?([^'\"\n]+)")
  local token = env:match("TURSO_TOKEN=['\"]?([^'\"\n]+)")
  return { url = url, token = token }
end

-- what the page calls a destination when the config gives no label
function M.default_label(s)
  if s.type == "webhook" then return "Webhook" end
  if s.type == "metrics" then return "Prometheus metrics" end
  local host = type(s.url) == "string" and s.url:match("^%a+://([^/:]+)") or ""
  if s.id == "turso" or host:match("turso%.io$") then return "Turso" end
  return "Database"
end

local function shape(cfg, o, src, key)
  local typ = o.type or "libsql"
  local s = {
    id = o.id or key, type = typ, enabled = truthy(o.enabled), url = o.url or "",
    token_file = (o.token_file and o.token_file ~= "") and o.token_file or nil,
    level = LV.norm(o.level) or "totals", interval = tonumber(o.interval) or (typ == "webhook" and 300 or 3600),
    header = (o.header and o.header ~= "") and o.header or nil, migrated_from = o.migrated_from,
    src = src, key = key,
  }
  s.label = (type(o.label) == "string" and o.label:match("%S")) and o.label or M.default_label(s)
  if s.interval < 60 then s.interval = 60 end
  return s
end

function M.list(cfg)
  local secs, src = sections(cfg)
  local out, seen = {}, {}
  for _, x in ipairs(secs) do
    if x.type == "sink" then
      local id = x.o.id or x.name
      if type(id) == "string" and id:match(M.ID_PAT) and not seen[id] then
        seen[id] = #out + 1
        out[#out + 1] = shape(cfg, x.o, src, x.key or x.name or id)
        out[#out].id = id
      end
    end
  end
  -- turso.env stands for the sink "turso" until a section of that name has a URL (the package's
  -- default config has an empty, disabled one)
  local t = seen.turso and out[seen.turso]
  if not t or t.url == "" then
    local env = M.legacy_env(cfg)
    if env then
      local l = { id = "turso", type = "libsql", enabled = true, url = env.url or "", token_file = cfg.data_dir .. "/turso.env",
                  level = "full", interval = tonumber(cfg.send_every) or 3600, src = "turso.env", legacy = true, key = t and t.key,
                  label = "Turso" }
      if t then out[seen.turso] = l else out[#out + 1] = l end
    end
  end
  local mode = settings(secs).https_client
  for _, s in ipairs(out) do s.https_client = mode end
  return out
end

function M.get(cfg, id) for _, s in ipairs(M.list(cfg)) do if s.id == id then return s end end end

-- the token: a bare file, or an env file with TURSO_TOKEN= / TOKEN= / SECRET=
function M.read_token(s)
  if not s or not s.token_file then return nil end
  local d = sys.readf(s.token_file)
  if not d then return nil end
  local v = d:match("TURSO_TOKEN=['\"]?([^'\"\n]+)") or d:match("\nTOKEN=['\"]?([^'\"\n]+)") or d:match("^TOKEN=['\"]?([^'\"\n]+)")
    or d:match("SECRET=['\"]?([^'\"\n]+)")
  if not v and not d:find("^%u[%u_]*=") then v = d:match("^%s*(.-)%s*$") end
  if v == "" then v = nil end
  return v
end

-- whether a token is saved, without reading it: the web server (package install) may not read
-- the token files, but it may see them (/etc/lookout is root:lookout 0750)
function M.has_token(s)
  if M.read_token(s) then return true end
  if not s or not s.token_file then return false end
  local st = sys.stat(s.token_file)
  return st ~= nil and st.type == "reg" and (st.size or 0) > 1 and not sys.readf(s.token_file)
end

-- the unprivileged web server's group on a package install (it checks the metrics token)
function M.web_group(cfg)
  if M.where(cfg) ~= "uci" then return nil end
  return ("\n" .. (sys.readf("/etc/group") or "")):find("\nlookout:", 1, true) and "lookout" or nil
end

function M.token_path(cfg, id)
  if M.where(cfg) == "uci" then return "/etc/lookout/sink-" .. id .. ".token" end
  return cfg.data_dir .. "/sink-" .. id .. ".token"
end

------------------------------------------------------------------ validation
local function private_host(h)
  h = (h or ""):lower()
  if h == "localhost" or h:match("^127%.") then return true end
  if h:match("^%d+%.%d+%.%d+%.%d+$") then return CONFIG.private(h) or h:match("^169%.254%.") ~= nil end
  if h:find(":", 1, true) then
    local ip6 = h:match("^%[(.-)%]$") or h
    local U = require "lookout.util"
    local full = U.full6(ip6)
    if full == "0000:0000:0000:0000:0000:0000:0000:0001" then return true end
    local w1 = tonumber(full:sub(1, 4), 16)
    if not w1 then return false end
    -- fc00::/7 (ULA) and fe80::/10 (link-local)
    if w1 >= 0xfc00 and w1 <= 0xfdff then return true end
    if w1 >= 0xfe80 and w1 <= 0xfebf then return true end
    -- IPv4-mapped ::ffff:a.b.c.d -> check mapped IPv4 against IPv4 private policy
    local hi, lo = full:match("^0000:0000:0000:0000:0000:ffff:(%x%x%x%x):(%x%x%x%x)$")
    if hi then
      local a, b = math.floor(tonumber(hi, 16) / 256), tonumber(hi, 16) % 256
      local c, d = math.floor(tonumber(lo, 16) / 256), tonumber(lo, 16) % 256
      local v4 = a .. "." .. b .. "." .. c .. "." .. d
      return v4:match("^127%.") ~= nil or CONFIG.private(v4) or v4:match("^169%.254%.") ~= nil
    end
    return false
  end
  for _, suf in ipairs({ "%.lan$", "%.local$", "%.home%.arpa$", "%.internal$" }) do if h:find(suf) then return true end end
  return not h:find(".", 1, true)   -- a bare host name on the LAN
end
M.private_host = private_host

-- returns scheme, host, port, path or nil, why
function M.parse_url(u)
  if type(u) ~= "string" or u == "" then return nil, "Enter the address." end
  if #u > 300 or u:find("[%s%c'\"\\`$]") then return nil, "Remove the spaces and quotes from the address." end
  local scheme, rest = u:match("^(%a[%w+]*)://(.+)$")
  if not scheme then return nil, "Use https:// for webhooks, or turso://, libsql:// or https:// for databases." end
  scheme = scheme:lower()
  local host, port, path = rest:match("^([%w%.%-]+):?(%d*)(/?.*)$")
  if not host or host == "" then host, port, path = rest:match("^(%[[%x:%.]+%]):?(%d*)(/?.*)$") end
  if not host or host == "" then return nil, "Add the server name after https://." end
  if path ~= "" and path:sub(1, 1) ~= "/" then return nil, "Check the server name and port." end
  local portn
  if port ~= "" then
    portn = tonumber(port)
    if not portn or portn < 1 or portn > 65535 then return nil, "Use a port between 1 and 65535." end
  end
  return scheme, host, portn, path ~= "" and path or "/"
end

-- Test and save accept the same database URLs. Keep the original URL in the
-- settings and use HTTPS for both Turso and libSQL database connections.
function M.check_url(url, typ)
  local scheme, host = M.parse_url(url)
  if not scheme then return nil, host end
  if scheme == "https" then return true end
  if scheme == "http" then
    if private_host(host) then return true end
    return nil, "Use https://. Plain http:// works only for addresses on your own network."
  end
  if typ == "libsql" then
    if scheme == "libsql" or scheme == "turso" then return true end
    return nil, "Start the database URL with turso://, libsql:// or https://."
  end
  return nil, "Start the webhook URL with https://."
end

function M.check(d, cfg, perdom)
  if type(d) ~= "table" then return nil, "sink" end
  local id = tostring(d.id or "")
  if not id:match(M.ID_PAT) or #id > 24 then return nil, "Use only letters, digits and _ in the id, 24 at most." end
  local typ = d.type
  if not M.TYPES[typ] then return nil, "Choose a database, a webhook or Prometheus." end
  local s = { id = id, type = typ, enabled = d.enabled ~= false and d.enabled ~= "0" }
  if typ ~= "metrics" then
    local valid, why = M.check_url(d.url, typ)
    if not valid then return nil, why end
    s.url = d.url
    local iv = tonumber(d.interval) or (typ == "webhook" and 300 or 3600)
    if iv < 60 or iv > 86400 then return nil, "Choose a schedule between 1 minute and 24 hours." end
    s.interval = math.floor(iv)
  end
  local lvl = LV.norm(d.level or "totals")
  if not lvl then return nil, "Choose Totals only, Per device, or Per device and sites." end
  if typ == "metrics" then lvl = "totals" end   -- /metrics never carries per-device series
  local ok, why = LV.allowed(lvl, perdom)
  if not ok and not (d.keep_full and lvl == "full") then return nil, why end
  s.level = lvl
  if typ == "webhook" and d.header and d.header ~= "" then
    local hn, hv = tostring(d.header):match("^([%w%-]+):%s*([^%c]+)$")
    if not hn or #d.header > 300 then return nil, "Write the extra header as Name: value, for example Authorization: Bearer abc123." end
    if hn:lower() == "host" or hn:lower() == "content-length" or hn:lower():match("^x%-lookout") then return nil, "lookout sets that header itself. Choose another one." end
    s.header = hn .. ": " .. hv
  end
  local lb = type(d.label) == "string" and d.label:gsub("^%s+", ""):gsub("%s+$", "") or ""
  if lb == "" then lb = M.default_label(s) end
  if #lb > 40 or lb:find("[%c'\"\\]") then return nil, "Use a name of up to 40 characters, without quotes." end
  s.label = lb
  s.token_file = d.token_file
  return s
end

------------------------------------------------------------------ writes
local function opts_of(s)
  return { id = s.id, label = s.label, type = s.type, enabled = s.enabled, url = s.url, token_file = s.token_file, level = s.level,
           interval = s.interval and tostring(s.interval) or nil, header = s.header, migrated_from = s.migrated_from }
end

-- the section holding sink id: named id, or unnamed with option id
local function sink_key(st, id)
  for _, x in ipairs(SET.sections(st, "sink")) do if (x.o.id or x.name) == id then return x.key end end
end

-- write a secret with mode 600 from the start (the temp file sys.writef renames is made first)
local function write_secret(p, v)
  if not p:match("^/[%w%._/%-]+$") then return nil, "token file path" end
  sys.exec("umask 077; : > '" .. p .. ".tmp'")
  if not sys.writef(p, v .. "\n") then return nil, "cannot write " .. p end
  sys.exec("chmod 600 '" .. p .. "'")
  return true
end
M.write_secret = write_secret

function M.save(cfg, s, token)
  if token and token ~= "" then
    if #token > 4096 or token:find("[%c%s]") then return nil, "the token has characters that are not allowed" end
    s.token_file = s.token_file or M.token_path(cfg, s.id)
    local ok, why = write_secret(s.token_file, token)
    if not ok then return nil, why end
    -- /metrics is answered by the web server itself: on a package install it runs as `lookout`
    -- and must read this one token (group read; the database and webhook tokens stay root's)
    local g = s.type == "metrics" and M.web_group(cfg)
    if g then sys.exec("chgrp " .. g .. " '" .. s.token_file .. "' && chmod 640 '" .. s.token_file .. "'") end
  end
  local o = opts_of(s)
  for k, v in pairs(o) do if v == "" then o[k] = nil end end
  local st = store(cfg)
  local ok, why = pcall(SET.put, st, s.id, "sink", o, sink_key(st, s.id), M.ORDER)
  if not ok then return nil, why end
  if not SET.commit(st) then return nil, "Couldn't save the settings on the router." end
  return true
end

function M.remove(cfg, id, forget_token)
  local s = M.get(cfg, id)
  if not s then return nil, "no such destination" end
  if s.legacy then return nil, "this destination comes from turso.env; move it to the settings first (lookout sync migrate)" end
  local st = store(cfg)
  local key = sink_key(st, id)
  if key then
    SET.delete(st, key)
    if not SET.commit(st) then return nil, "Couldn't save the settings on the router." end
  end
  -- the token file goes too, unless it is the turso.env a rollback would need
  if forget_token and s.token_file and s.token_file ~= cfg.data_dir .. "/turso.env" then sys.remove(s.token_file) end
  return true
end

-- turso.env -> a libsql sink "turso" at level full, sending what it sent before
function M.migrate(cfg, o)
  o = o or {}
  local env = M.legacy_env(cfg)
  if not env then return nil, "no " .. cfg.data_dir .. "/turso.env: nothing to move" end
  if not env.url then return nil, "turso.env has no TURSO_URL" end
  for _, s in ipairs(M.list(cfg)) do
    if s.id == "turso" and not s.legacy and s.url ~= "" then return { done = false, already = true, sink = s } end
  end
  local s = { id = "turso", type = "libsql", enabled = true, url = env.url, token_file = cfg.data_dir .. "/turso.env",
              level = "full", interval = tonumber(cfg.send_every) or 3600, migrated_from = "turso.env", label = "Turso" }
  local preview = SET.load(nil, { backend = "memory" })
  SET.put(preview, "turso", "sink", opts_of(s), nil, M.ORDER)
  local text = SET.render(preview)
  if o.dry then return { done = false, text = text, sink = s, where = M.where(cfg) } end
  local ok, why = M.save(cfg, s)
  if not ok then return nil, why end
  return { done = true, text = text, sink = s, where = M.where(cfg) }
end

return M
