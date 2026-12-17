-- edge: the HTTP edge of the API (plan 10). uhttpd runs api.lua as a CGI program; httpd.lua (no
-- uhttpd) runs it in-process. Both hand this module the request; handlers take a request table
-- and return a response table, and never see CGI variables or write to stdout.
--
--   req = { method, route = "x" | "setup" | "remote", name (the /<name> after setup or remote),
--           query (raw), q(name), body (the JSON object, or {}), raw_body, cookie(name),
--           secure (the page is https), auth (Authorization), remote_addr, host (the Host header) }
--   res = { status, json = table | string, ctype?, cookies = { "name=value; ..." }?,
--           headers = { name = value }?, raw = string? (a body sent as it is) }
--
--   MAX_BODY                           the largest body read (a setup draft is the largest);
--                                      a larger one is answered 413, never cut or dropped
--   request(getenv, read) -> req       from CGI variables and a reader for the body
--   serve(req, routes) -> res          the cross-site rule and the body limit, then
--                                      routes[req.route](req); an unknown route is 404
--   parts(res) -> status, headers, cookies, body     what any server sends (httpd.lua); headers
--                                      include HEADERS (frame, sniffing and referrer rules)
--   render(res) -> string              the CGI answer (Status line, headers, body)
--   cgi(routes)                        request from the process environment, render to stdout
--   same(a, b) -> bool                 compare a secret without stopping at the first difference
--   cookie(name, value, age, secure) -> a Set-Cookie value (HttpOnly, SameSite=Strict, Path=/; the
--                                      value percent-encoded, as req.cookie decodes it)
--   cookies(header, name) -> value     one cookie from a Cookie header (RFC 6265 section 5.4: pairs
--                                      split on ";", the name matched exactly), percent-decoded
--   add_header(hdr, key, value)        a request header into hdr (lower-case key); a repeated one
--                                      is joined (RFC 9110 section 5.3: ", "; Cookie: "; ")
--   ip4_hex(hex, le) -> "a.b.c.d"      an address as /proc/net/tcp prints it (host byte order;
--                                      le: the CPU is little-endian, default LE below)
--   LE                                 this CPU is little-endian (from Lua's bytecode header)
local M = {}

M.MAX_BODY = 16384

local function unpct(s) return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)) end

-- compare without stopping at the first difference
function M.same(a, b)
  if type(a) ~= "string" or type(b) ~= "string" or b == "" then return false end
  local d = #a == #b and 0 or 1
  for i = 1, #b do if a:byte(i) ~= b:byte(i) then d = d + 1 end end
  return d == 0
end

-- a cookie value is sent percent-encoded (request.cookie decodes it): a password may hold %, ; or =
local function pct(s) return (tostring(s):gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end)) end

function M.cookie(name, value, age, secure)
  return name .. "=" .. pct(value) .. "; Path=/" .. (age and ("; Max-Age=" .. age) or "") .. "; HttpOnly; SameSite=Strict" .. (secure and "; Secure" or "")
end

-- the value of cookie `name` in a Cookie header, or nil. Linear O(n) scan per RFC 6265 section 5.4:
-- pairs split on ";", first "=" splits name and value, SP/HTAB trimmed, whole name matched exactly.
local function trim_ows(s)
  local i, j = 1, #s
  while i <= j do local b = s:byte(i); if b ~= 32 and b ~= 9 then break end; i = i + 1 end
  while j >= i do local b = s:byte(j); if b ~= 32 and b ~= 9 then break end; j = j - 1 end
  return s:sub(i, j)
end

function M.cookies(header, name)
  if type(header) ~= "string" or type(name) ~= "string" or name == "" then return nil end
  local pos, len = 1, #header
  while pos <= len do
    local semi = header:find(";", pos, true) or (len + 1)
    local pair = header:sub(pos, semi - 1)
    local eq = pair:find("=", 1, true)
    if eq then
      local k = trim_ows(pair:sub(1, eq - 1))
      if k == name then
        local v = trim_ows(pair:sub(eq + 1))
        if #v >= 2 and v:byte(1) == 34 and v:byte(#v) == 34 then v = v:sub(2, -2) end
        if v ~= "" then return unpct(v) end   -- an empty value is no cookie (a cleared one)
      end
    end
    pos = semi + 1
  end
  return nil
end

local SINGLETON = { ["content-length"] = true, host = true, authorization = true, ["content-type"] = true }
function M.add_header(hdr, k, v)
  k = k:lower()
  local old = hdr[k]
  if old == nil then hdr[k] = v
  elseif SINGLETON[k] then return nil, "duplicate"
  elseif k == "cookie" then hdr[k] = old .. "; " .. v
  else hdr[k] = old .. ", " .. v end
  return hdr
end

local U = require "lookout.util"
M.LE = U.LE
M.ip4_hex = U.ip4_hex

-- uhttpd runs www/api/x, www/api/setup and www/api/remote; the last two get PATH_INFO=/<name>
local ROUTES = { ["/api/x"] = "x", ["/api/setup"] = "setup", ["/api/remote"] = "remote" }

function M.request(getenv, read)
  local env = function(k) return getenv(k) end
  local script = (env("SCRIPT_NAME") or ""):match("(/api/%w+)$") or "/api/x"
  local route = ROUTES[script]
  local name = (env("PATH_INFO") or ""):match("^/([%w_]+)/?$")
  local query = env("QUERY_STRING") or ""
  local cookies = env("HTTP_COOKIE") or ""
  local req = {
    method = env("REQUEST_METHOD") or "GET", route = route, name = name, query = query,
    ctype = (env("CONTENT_TYPE") or ""):lower(), xlookout = env("HTTP_X_LOOKOUT"),
    auth = env("HTTP_AUTHORIZATION"), remote_addr = env("REMOTE_ADDR"), host = env("HTTP_HOST"),
    gzip = (env("HTTP_ACCEPT_ENCODING") or ""):lower():find("gzip", 1, true) ~= nil,
    if_none_match = env("HTTP_IF_NONE_MATCH"),
    -- behind a tunnel: the proxy says so, or the page itself was https (uhttpd passes Origin, not X-Forwarded-*)
    secure = env("HTTP_X_FORWARDED_PROTO") == "https" or (env("HTTP_ORIGIN") or ""):match("^https://") ~= nil,
    length = tonumber(env("CONTENT_LENGTH") or "0") or 0,
    body = {},
  }
  function req.q(k)
    local v = ("&" .. query):match("&" .. k .. "=([^&]*)")
    return v and unpct(v:gsub("+", " "))
  end
  function req.cookie(k) return M.cookies(cookies, k) end
  if req.method == "POST" and req.length > 0 and req.length <= M.MAX_BODY then
    req.raw_body = read(req.length) or ""
    local ok, v = pcall(require("lookout.sys").json.parse, req.raw_body)
    if ok and type(v) == "table" then req.body = v end
  end
  return req
end

function M.serve(req, routes)
  -- cross-site requests: a page elsewhere cannot send X-Lookout: 1 or a JSON body without a CORS
  -- preflight, which this API never answers (plan 10). uhttpd passes only a fixed list of request
  -- headers to CGI programs and X-Lookout is not on it, so on uhttpd the JSON content type is what
  -- carries the check; httpd.lua passes both.
  if req.method == "POST" and req.xlookout ~= "1" and not req.ctype:match("^application/json") then
    return { status = "403 Forbidden", json = { error = "header" } }
  end
  if req.method == "POST" and req.length > M.MAX_BODY then return { status = "413 Payload Too Large", json = { error = "too large" } } end
  local fn = req.route and routes[req.route]
  if not fn then return { status = "404 Not Found", json = { error = "not found" } } end
  return fn(req)
end

-- on every answer, whichever server sends it (uhttpd CGI or httpd.lua, which adds them to its
-- static files too): no framing, no type sniffing, no address leaking to other sites
M.HEADERS = { ["X-Frame-Options"] = "DENY", ["X-Content-Type-Options"] = "nosniff", ["Referrer-Policy"] = "same-origin" }

M.GZIP_MIN = 1024

function M.parts(res, req)
  local status = res.status or "200 OK"
  local nobody = status:match("^204") or status:match("^304")
  local body = nobody and "" or (res.raw or (type(res.json) == "string" and res.json) or require("lookout.sys").json.stringify(res.json or {}))
  local h = {}
  if not nobody then h["Content-Type"] = res.ctype or "application/json" end
  for k, v in pairs(M.HEADERS) do h[k] = v end
  if not res.raw or nobody then h["Cache-Control"] = "no-store" end
  for k, v in pairs(res.headers or {}) do h[k] = v end
  if not nobody and req and req.gzip and not res.raw and not h["Content-Encoding"] and #body >= M.GZIP_MIN then
    local gz = require("lookout.sys").gzip(body)
    if gz then
      body = gz
      h["Content-Encoding"] = "gzip"
      h["Vary"] = h["Vary"] and (h["Vary"] .. ", Accept-Encoding") or "Accept-Encoding"
    end
  end
  return status, h, res.cookies or {}, body
end

function M.render(res, req)
  local status, hs, cookies, body = M.parts(res, req)
  local h = { "Status: " .. status }
  if hs["Content-Type"] then h[#h + 1] = "Content-Type: " .. hs["Content-Type"] end
  for k, v in pairs(hs) do if k ~= "Content-Type" then h[#h + 1] = k .. ": " .. v end end
  for _, c in ipairs(cookies) do h[#h + 1] = "Set-Cookie: " .. c end
  return table.concat(h, "\r\n") .. "\r\n\r\n" .. body
end

function M.cgi(routes)
  local sys = require "lookout.sys"
  local req = M.request(sys.getenv, function(n) return io.read(n) end)
  local ok, res = pcall(M.serve, req, routes)
  if not ok then io.stderr:write("lookout api: " .. tostring(res) .. "\n"); res = { status = "500 Internal Server Error", json = { error = "server" } } end
  io.write(M.render(res, req))
end

return M
