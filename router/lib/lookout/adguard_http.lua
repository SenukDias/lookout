-- Read-only transport for the independent Settings connection. Never use the
-- collector's credentials, probe caches or DNS source here.
local sys = require "lookout.sys"
local b64 = require("lookout.probes.adguard").b64
local M = {}
local INVALID, DOWN = "adguard_invalid", "adguard_unreachable"
local LIMIT = 256 * 1024

local function private(ip)
  local a, b, c, d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then return false end
  for _, n in ipairs({a,b,c,d}) do
    if #n > 3 or tonumber(n) > 255 or (#n > 1 and n:sub(1,1) == "0") then return false end
  end
  return a == "10" or a == "127" or (a == "192" and b == "168")
      or (a == "172" and tonumber(b) >= 16 and tonumber(b) <= 31)
end

local function hostname(host)
  if #host > 253 or host:find("..", 1, true) or host:find("^%.") or host:find("%.$") then return false end
  -- Reject legacy numeric addresses (hex, octal, shortened), which curl
  -- could canonicalize before consulting its --resolve entry.
  local numeric = true
  for label in host:gmatch("[^.]+") do
    if #label > 63 or label:find("^%-") or label:find("%-$") then return false end
    if not label:match("^%d+$") and not label:match("^0x%x*$") then numeric = false end
  end
  return not numeric or private(host)
end

local function origin(url)
  if type(url) ~= "string" or #url > 270 then return nil end
  local scheme, host, suffix = url:lower():match("^(https?)://([a-z0-9.%-]+)(:?%d*)/?$")
  if not host then return nil end
  local port = suffix:match("^:(%d+)$")
  if suffix ~= "" and (not port or #port > 5 or tonumber(port) < 1 or tonumber(port) > 65535) then return nil end
  port = tonumber(port)
  if scheme == "http" then
    if not port or (host ~= "localhost" and host ~= "127.0.0.1") then return nil end
    host = "127.0.0.1"
  elseif not hostname(host) then return nil end
  local explicit = port and (scheme == "http" or port ~= 443)
  return scheme .. "://" .. host .. (explicit and (":" .. port) or ""), host, port or 443
end

function M.normalize(url)
  local base = origin(url)
  if not base then return nil, INVALID end
  return base
end

local function local_get(host, port, path, auth)
  -- sys.ask uses nonblocking nixio connect/send/recv with poll deadlines.
  -- HTTP/1.0 asks for a plain, close-delimited response (no chunking).
  local req = "GET " .. path .. " HTTP/1.0\r\nHost: " .. host .. ":" .. port .. "\r\nConnection: close\r\n"
      .. (auth and auth .. "\r\n" or "") .. "\r\n"
  local raw = sys.ask(host, port, req, {wait=2, max=LIMIT+1})
  if not raw then return nil, DOWN end
  if #raw > LIMIT then return nil, "adguard_large" end
  local head, body = raw:match("^(.-)\r\n\r\n(.*)$")
  if not head then return nil, DOWN end
  local length = head:lower():match("\ncontent%-length:%s*(%d+)")
  if length and tonumber(length) ~= #body then return nil, DOWN end
  local code = tonumber(head:match("^HTTP/1%.[01] (%d%d%d)"))
  if not code then return nil, DOWN end
  return code, body
end

local function resolve(host)
  if private(host) then return host end
  local ip = sys.resolve4(host, 2)
  if not ip then return nil, DOWN end
  if not private(ip) then return nil, INVALID end
  return ip
end

local function https(base, host, port, path, auth)
  if sys.sh("command -v curl") == "" then return nil, "adguard_no_curl" end
  local ip, why = resolve(host)
  if not ip then return nil, why end
  local function request()
    local input = auth and ('header = "' .. auth .. '"\n')
    local config = input and " -K -" or ""
    -- Older curl versions don't enforce --max-filesize on streaming bodies.
    -- Bound the pipe too. Keep both the HTTP status and curl's exit status.
    local cmd = "{ curl -q -s -4 --proto '=https' --proxy '' --noproxy '*' --max-redirs 0"
      .. " --connect-timeout 2 --max-time 4 --max-filesize " .. LIMIT
      .. " --resolve '" .. host .. ":" .. port .. ":" .. ip .. "' -w '\\n%{http_code}'"
      .. config .. " '" .. base .. path .. "'; echo :$?; } 2>/dev/null | head -c " .. (LIMIT+16)
    local out, err = sys.run_for(cmd, 5, input)
    if err then return nil, DOWN end
    if #out >= LIMIT+16 then return nil, "adguard_large" end
    local at, _, status, exit = out:find("\n(%d%d%d):(%d+)\n$", math.max(1, #out-15))
    if exit == "35" or exit == "51" or exit == "60" or exit == "77" then return nil, "adguard_tls" end
    if exit == "63" or (at and at-1 > LIMIT) then return nil, "adguard_large" end
    if exit ~= "0" then return nil, DOWN end
    return tonumber(status), out:sub(1, at-1)
  end
  local ok, code, body = pcall(request)
  if not ok then return nil, DOWN end
  return code, body
end

function M.get(ctx, connection, path)
  if path ~= "/control/status" and path ~= "/control/filtering/status" then return nil, INVALID end
  local base, host, port = origin(connection.url)
  local user, pass = connection.user, connection.password
  if not base or type(user) ~= "string" or type(pass) ~= "string" or (user == "") ~= (pass == "")
      or #user > 128 or #pass > 512 or user:find("[:%c]") or pass:find("%c") then return nil, INVALID end
  local auth = user ~= "" and ("Authorization: Basic " .. b64(user .. ":" .. pass))
  local code, body
  if base:sub(1,5) == "http:" then code, body = local_get(host, port, path, auth)
  else code, body = https(base, host, port, path, auth) end
  if not code then return nil, body end
  if code == 401 or code == 403 then return nil, "adguard_auth" end
  if code == 429 then return nil, "adguard_wait" end
  if code >= 300 and code < 400 then return nil, "adguard_redirect" end
  if code ~= 200 or not body:match("^%s*{") then return nil, INVALID end
  local ok, parsed = pcall(sys.json.parse, body)
  if not ok or type(parsed) ~= "table" then return nil, DOWN end
  -- jsonc drops null keys and represents both [] and {} as an empty table.
  -- Accept the server's explicit null or [] only at the top level. Replace
  -- escapes and skip strings so a rule or nested key cannot stand in for it.
  if path == "/control/filtering/status" and
      (parsed.filters == nil or (type(parsed.filters) == "table" and not next(parsed.filters))) then
    local text = body:gsub("\\.", "_")
    local depth, quoted, found = 0, false, false
    for i, ch in text:gmatch('()([%[%]{}"])') do
      if ch == '"' then
        if not quoted and depth == 1 and text:match('^"filters"%s*:', i) then
          if found then return nil, INVALID end
          found = text:match('^"filters"%s*:%s*%[%s*%]', i)
            or (type(parsed.interval) == "number" and text:match('^"filters"%s*:%s*null%s*[,}]', i))
          if not found then return nil, INVALID end
        end
        quoted = not quoted
      elseif not quoted then
        depth = depth + ((ch == "{" or ch == "[") and 1 or -1)
      end
    end
    if not found then return nil, INVALID end
    parsed.filters = {}
  end
  return parsed
end
return M
