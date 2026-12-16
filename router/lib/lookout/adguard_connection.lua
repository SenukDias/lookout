-- A read-only connection is not ownership. Keep its credentials out of the DNS
-- probes, UCI, public state and the installer (including its password file).
-- Only command-job.lua makes requests, under the same lock as install/remove.
local sys = require "lookout.sys"
local http = require "lookout.adguard_http"
local M = {}
-- Use the same settings backend as the setup token. Creating /etc/lookout
-- on a standalone install changes where ident.lua looks for both IDs.
local function paths(cfg)
  local package = require("lookout.settings").where(cfg.base) == "uci"
  local dir = package and "/etc/lookout" or (cfg.base or ".") .. "/data"
  return dir .. "/adguard-connection.json", dir, package
end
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
          if host == "[::]" then return nil, "adguard_binding", http.normalize("http://127.0.0.1:" .. port) end
          if host ~= "" and host ~= "0.0.0.0" and host ~= "127.0.0.1" and host ~= "localhost" then return nil, "adguard_binding" end
          return http.normalize("http://127.0.0.1:" .. port)
        end
      end
    end
  end
  if legacy and (not bind or bind == "0.0.0.0" or bind == "127.0.0.1" or bind == "localhost") then
    return http.normalize("http://127.0.0.1:" .. legacy)
  end
end

-- Evidence independent of a working API: even an offline installation must
-- not be replaced. The caller also checks the package and the default API.
function M.saved(cfg)
  local file = paths(cfg)
  return sys.lstat(file) ~= nil
end

function M.present(cfg)
  return M.saved(cfg) or sys.exists("/etc/init.d/adguardhome") or sys.exists("/usr/bin/AdGuardHome")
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
  local setup = require "lookout.adguard_setup"
  local yaml = setup.existing_yaml()
  local url, reason = http.normalize(cfg.adguard_url)
  if url == default then url = nil end -- shipped default is not evidence
  if yaml and not url then
    local st = sys.stat(yaml)
    local f = st and st.type == "reg" and sys.open(yaml, "rb")
    if f then
      local prefix = f:read(65536) or ""
      f:close()
      local candidate
      url, reason, candidate = M.local_url(prefix)
      -- A wildcard IPv6 listener may also accept IPv4. Verify that before
      -- suggesting a loopback address, without sending any login details.
      if candidate and valid_status(http.get(ctx, {url=candidate, user="", password=""}, "/control/status")) then
        url, reason = candidate, nil
      end
    end
  end
  -- A service file, package or process can identify an installation without
  -- identifying its web port. Never suggest a guessed destination for a login.
  local known = yaml or M.present(cfg) or require("lookout.platform").open({sys=sys, cfg=cfg}):installed(setup.PKG)
  if setup.leftover(cfg) or (known and setup.pending(cfg)) then
    return { ok = true, state = "interrupted", retry = setup.can_resume(cfg), url = url }
  end
  -- A package can be present even when no web address was configured.
  -- Only try the default without a YAML binding or a custom address.
  if not yaml and not url and ((cfg.adguard_url or "") == "" or cfg.adguard_url == default) then
    local s = http.get(ctx, { url = default, user = "", password = "" }, "/control/status")
    if valid_status(s) then url = default end
  end
  if known or url then
    return { ok = true, state = "detected", url = url, reason = reason == "adguard_binding" and reason or nil }
  end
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

-- The command lock serializes checks from every tab. A rejected saved login
-- must not get retried every time Settings opens. Remember failures in RAM
-- only, in the command worker's existing root-only directory.
local function check(ctx, c, saved)
  local path = ctx.run .. "/cmd-done/private/adguard-auth"
  local failed = sys.loadjson(path, {})
  local now = sys.time()
  local attempts, active = failed.attempts or {}, 0
  for url, entry in pairs(attempts) do
    if now >= entry.until_s then attempts[url] = nil else active = active + 1 end
  end
  local entry = attempts[c.url]
  -- Keep a bounded set across tabs. A different endpoint must not reset a
  -- previous failure count. A server-requested wait expires automatically.
  if (entry and entry.count >= 3) or (not entry and active >= 8) then return nil, "adguard_wait" end
  if saved and failed.paused then return nil, "adguard_auth" end
  local view, why = inspect(ctx, c)
  if why == "adguard_auth" or why == "adguard_wait" then
    local count = why == "adguard_wait" and 3 or (entry and entry.count or 0) + 1
    attempts[c.url] = {count=count, until_s=now + 900}
    failed.attempts = attempts
    if saved and why == "adguard_auth" then failed.paused = true end
    if not sys.writef_private(path, sys.json.stringify(failed)) then return nil, "adguard_storage" end
    if count >= 3 then why = "adguard_wait" end
  elseif view and saved and entry then
    attempts[c.url] = nil
    if not next(attempts) then sys.remove(path)
    else sys.writef_private(path, sys.json.stringify(failed)) end
  end
  return view, why
end

local function safe_dir(dir)
  local st = sys.lstat(dir)
  return st and st.type == "dir" and st.uid == 0 and st.modestr and not st.modestr:sub(4):find("w")
end
local function run(ctx, a)
  local cfg = ctx.cfg
  if sys.replay or cfg.topology == "ap" or cfg.role == "feeder" or cfg.adguard_managed then
    if a.action ~= "status" then return nil, "adguard_unsupported" end
    return { ok = true, state = cfg.adguard_managed and "managed" or "unsupported" }
  end
  local file, dir, package = paths(cfg)
  local auth = ctx.run .. "/cmd-done/private/adguard-auth"
  if a.action == "connect" then
    local view, err = check(ctx, a, false)
    if not view then return nil, err end
    -- Match the package's 0750 directory even under a permissive inherited umask.
    -- Do not change permissions or ownership on an existing path.
    if package and not sys.lstat(dir) then sys.exec("umask 027 && mkdir /etc/lookout") end
    if not safe_dir(dir) or not sys.writef_private(file, sys.json.stringify(a)) then return nil, "adguard_storage" end
    sys.remove(auth)
    return view
  end
  local st = sys.lstat(file)
  -- Disconnect never invokes the managed installer or removes its password.
  if a.action == "disconnect" then
    if st and (not safe_dir(dir) or not sys.remove(file)) then return nil, "adguard_storage" end
    sys.remove(auth)
    return discover(ctx)
  end
  if not st then return discover(ctx) end
  local c = safe_dir(dir) and st.type == "reg" and st.uid == 0 and st.modestr == "rw-------" and st.size <= 8192
            and validate(sys.loadjson(file))
  if not c or c.action ~= "connect" then return { ok = true, state = "unavailable", reason = "adguard_storage" } end
  local view, why = check(ctx, c, true)
  return view or { ok = true, state = "unavailable", url = c.url, reason = why }
end
function M.handlers(ctx)
  return { adguard_connection = function(args)
    -- Never pass exception text (potentially a request or response) to the spool.
    local ok, view, why = pcall(run, ctx, args.connection)
    if not ok then return nil, "adguard_internal" end
    return view, why
  end }
end
return M
