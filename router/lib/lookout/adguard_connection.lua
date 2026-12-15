-- A read-only connection is not ownership. Keep its credentials out of the DNS
-- probes, UCI, public state and the installer (including its password file).
-- Only command-job.lua makes requests, under the same lock as install/remove.
local sys = require "lookout.sys"
local http = require "lookout.adguard_http"
local M = {}
local dir = "/etc/lookout"
local file = dir .. "/adguard-connection.json"
local default = "http://127.0.0.1:3000"

local function validate(a)
  if type(a) ~= "table" then return nil, "adguard_invalid" end
  local clean = { action = a.action }
  if a.action == "connect" then
    local url = http.normalize(a.url)
    local u, p = a.user, a.password
    if not url or type(u) ~= "string" or type(p) ~= "string" or #u > 128 or #p > 512
      or u:find("[:%c]") or p:find("%c") or ((u == "") ~= (p == ""))
      or (u == "" and not url:match("^http://127%.0%.0%.1:")) then return nil, "adguard_invalid" end
    clean.url, clean.user, clean.password = url, u, p
  elseif a.action ~= "disconnect" and a.action ~= "status" then return nil, "adguard_invalid" end
  for k in pairs(a) do if clean[k] == nil then return nil, "adguard_invalid" end end
  return clean
end
M.KINDS = { connection = validate }
M.COMMANDS = { adguard_connection = { args = { connection = "connection" }, queue = true, background = "adguard" } }

-- Only the top-level bind_port (older releases) or http.address. Never offer
-- a DNS, metrics or upstream port, or copy arbitrary YAML text into the UI.
function M.local_url(text)
  local section, indent, legacy, bind
  for line in text:gmatch("[^\r\n]+") do
    line = line:gsub("%s+#.*$", ""):gsub("%s+$", "")
    if line:match("^%S") then
      section, indent = line == "http:", nil
      legacy = line:match("^bind_port:%s*(%d+)$") or legacy
      bind = line:match([[^bind_host:%s*['"]?([^'"]+)['"]?$]]) or bind
    elseif section and line:match("^%s+[%w_]+:") then
      indent = indent or line:match("^%s+")
      if line:match("^%s+") == indent then
        local host, port = line:match([[^%s+address:%s*['"]?([^'"]*):(%d+)['"]?$]])
        if port then
          if host ~= "" and host ~= "0.0.0.0" and host ~= "127.0.0.1" and host ~= "localhost" then return nil end
          return http.normalize("http://127.0.0.1:" .. port)
        end
      end
    end
  end
  if legacy and (bind == "0.0.0.0" or bind == "127.0.0.1" or bind == "localhost") then
    return http.normalize("http://127.0.0.1:" .. legacy)
  end
end

-- Evidence independent of a working API: even an offline installation must
-- not be replaced. The caller also checks the package and the default API.
function M.present(cfg)
  return sys.exists(file) or sys.exists("/etc/init.d/adguardhome") or sys.exists("/usr/bin/AdGuardHome")
    or (cfg.adguard_user or "") ~= "" or (cfg.adguard_url and cfg.adguard_url ~= default and cfg.adguard_url ~= "")
    or require("lookout.adguard_setup").existing_yaml() ~= nil
    or (sys.run("pidof AdGuardHome 2>/dev/null") or ""):match("^%s*%d+") ~= nil
end

local function valid_status(s)
  return type(s) == "table" and type(s.running) == "boolean" and type(s.protection_enabled) == "boolean"
    and type(s.dns_port) == "number" and s.dns_port >= 1 and s.dns_port <= 65535
    and type(s.version) == "string" and #s.version <= 64 and s.version:match("^[%w.+_%-]+$") ~= nil
end

local function discover(ctx)
  local cfg = ctx.cfg
  local yaml = require("lookout.adguard_setup").existing_yaml()
  local url = http.normalize(cfg.adguard_url or default)
  if yaml and (not url or url == default) then
    url = nil
    local st = sys.stat(yaml)
    local f = st and st.type == "reg" and sys.open(yaml, "rb")
    if f then
      local prefix = f:read(65536) or ""
      f:close()
      url = M.local_url(prefix)
    end
  end
  -- Never use a bare HTTP challenge as proof of product identity.
  local known = yaml or M.present(cfg)
  if not known then
    local s = http.get(ctx, { url = default, user = "", password = "" }, "/control/status")
    known = valid_status(s)
  end
  if known then return { ok = true, state = "detected", url = url } end
  return { ok = true, state = "absent" }
end

local function inspect(ctx, c)
  local s, why = http.get(ctx, c, "/control/status")
  if not valid_status(s) then return nil, why or "adguard_invalid" end
  local f, err = http.get(ctx, c, "/control/filtering/status")
  if not f or type(f.enabled) ~= "boolean" or type(f.filters) ~= "table" then return nil, err or "adguard_invalid" end
  local lists, rules = 0, 0
  for i, list in pairs(f.filters) do
    if type(i) ~= "number" or type(list) ~= "table" or type(list.enabled) ~= "boolean" then return nil, "adguard_invalid" end
    if list.enabled then
      local n = list.rules_count
      if type(n) ~= "number" or n < 0 or n > 2147483647 or n % 1 ~= 0 then return nil, "adguard_invalid" end
      lists, rules = lists + 1, rules + n
    end
  end
  return { ok = true, state = "connected", url = c.url, version = s.version,
           protection = s.running and s.protection_enabled, filtering = f.enabled, lists = lists, rules = rules }
end

local function safe_dir()
  local st = sys.lstat(dir)
  return st and st.type == "dir" and st.uid == 0 and st.modestr and not st.modestr:sub(4):find("w")
end
local function run(ctx, a)
  local cfg = ctx.cfg
  if sys.replay or cfg.topology == "ap" or cfg.role == "feeder" or cfg.adguard_managed then
    if a.action ~= "status" then return nil, "adguard_unsupported" end
    return { ok = true, state = cfg.adguard_managed and "managed" or "unsupported" }
  end
  if a.action == "connect" then
    local view, err = inspect(ctx, a)
    if not view then return nil, err end
    -- Match the package's 0750 directory even under a permissive inherited umask.
    -- Do not change permissions or ownership on an existing path.
    if not sys.lstat(dir) then sys.exec("umask 027 && mkdir " .. dir) end
    if not safe_dir() or not sys.writef_private(file, sys.json.stringify(a)) then return nil, "adguard_storage" end
    return view
  end
  local st = sys.lstat(file)
  -- Disconnect never invokes the managed installer or removes its password.
  if a.action == "disconnect" then
    if st and (not safe_dir() or not sys.remove(file)) then return nil, "adguard_storage" end
    return discover(ctx)
  end
  if not st then return discover(ctx) end
  local c = safe_dir() and st.type == "reg" and st.uid == 0 and st.modestr == "rw-------" and st.size <= 8192
            and validate(sys.loadjson(file))
  if not c or c.action ~= "connect" then return { ok = true, state = "unavailable", reason = "adguard_storage" } end
  local view, why = inspect(ctx, c)
  return view or { ok = true, state = "unavailable", url = c.url, reason = why }
end
function M.handlers(ctx)
  return { adguard_connection = function(args)
    -- Never pass exception text (potentially a request or response) to the spool.
    local ok, view, why = pcall(run, ctx, args.connection)
    if not ok then return nil, "adguard_unreachable" end
    return view, why
  end }
end
return M
