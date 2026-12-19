-- edge: the HTTP edge of the API (plan 10). uhttpd runs api.lua as a CGI program; httpd.lua (no
-- uhttpd) runs it in-process. Both hand this module the request; handlers take a request table
-- and return a response table, and never see CGI variables or write to stdout.
--
--   req = { method, route = "x" | "setup" | "remote", name (the /<name> after setup or remote),
--           query (raw), q(name), body (the JSON object, or {}), raw_body, cookie(name),
--           secure (the page is https), auth (Authorization), remote_addr, host (the Host header) }
--   res = { status, json = table | string, ctype?, cookies = { "name=value; ..." }?,
--           headers = { name = value }?, raw = string? (a body sent as it is),
--           stream = function(emit, pause)? (server-sent events: httpd.lua's daemon runs it) }
--
--   MAX_BODY                           the largest body read (a setup draft is the largest);
--                                      a larger one is answered 413, never cut or dropped
--   request(getenv, read) -> req       from CGI variables and a reader for the body
--   serve(req, routes) -> res          the cross-site rule and the body limit, then
--                                      routes[req.route](req); an unknown route is 404
--   parts(res, req, gzip) -> status, headers, cookies, body     what any server sends (httpd.lua);
--                                      headers include HEADERS (frame, sniffing and referrer rules).
--                                      gzip: the server's own compressor (default sys.gzip); a
--                                      response with nogzip is sent as it is (a small delta)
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

local sbyte, sfind, ssub, smatch, sgsub, slower, sformat, schar =
  string.byte, string.find, string.sub, string.match, string.gsub, string.lower, string.format, string.char
local tconcat = table.concat
local type, pairs, ipairs, tonumber, tostring, pcall, require =
  type, pairs, ipairs, tonumber, tostring, pcall, require

local _sys
local function get_sys()
  if not _sys then _sys = require "lookout.sys" end
  return _sys
end

local EMPTY = {}

M.MAX_BODY = 16384

local function pct_decode(h) return schar(tonumber(h, 16)) end
local function unpct(s) return (sgsub(s, "%%(%x%x)", pct_decode)) end

-- compare without stopping at the first difference
function M.same(a, b)
  if type(a) ~= "string" or type(b) ~= "string" or b == "" then return false end
  local d = #a == #b and 0 or 1
  for i = 1, #b do if sbyte(a, i) ~= sbyte(b, i) then d = d + 1 end end
  return d == 0
end

-- a cookie value is sent percent-encoded (request.cookie decodes it): a password may hold %, ; or =
local function pct_encode(c) return sformat("%%%02X", sbyte(c)) end
local function pct(s) return (sgsub(tostring(s), "[^%w%-%._~]", pct_encode)) end

function M.cookie(name, value, age, secure)
  return name .. "=" .. pct(value) .. "; Path=/" .. (age and ("; Max-Age=" .. age) or "") .. "; HttpOnly; SameSite=Strict" .. (secure and "; Secure" or "")
end

-- the value of cookie `name` in a Cookie header, or nil. Linear O(n) scan per RFC 6265 section 5.4:
-- pairs split on ";", first "=" splits name and value, SP/HTAB trimmed, whole name matched exactly.
function M.cookies(header, name)
  if type(header) ~= "string" or type(name) ~= "string" or name == "" then return nil end
  local s, e = sfind(header, name, 1, true)
  if not s then return nil end
  local nlen = #name
  local b1, bend = sbyte(name, 1), sbyte(name, nlen)
  if b1 == 32 or b1 == 9 or bend == 32 or bend == 9 or sfind(name, ";", 1, true) or sfind(name, "=", 1, true) then
    return nil
  end
  local len = #header
  while s do
    local lok = s == 1
    if not lok then
      local k = s - 1
      local b = sbyte(header, k)
      if b == 59 then
        lok = true
      elseif b == 32 or b == 9 then
        k = k - 1
        while k >= 1 do
          b = sbyte(header, k)
          if b ~= 32 and b ~= 9 then break end
          k = k - 1
        end
        lok = (k == 0 or b == 59)
      end
    end
    local pos
    if lok then
      local eq = e + 1
      local rb = sbyte(header, eq)
      if rb == 32 or rb == 9 then
        eq = eq + 1
        while eq <= len do
          rb = sbyte(header, eq)
          if rb ~= 32 and rb ~= 9 then break end
          eq = eq + 1
        end
      end
      if rb == 61 then
        local semi = sfind(header, ";", eq + 1, true) or (len + 1)
        local vi, vj = eq + 1, semi - 1
        while vi <= vj do local b = sbyte(header, vi); if b ~= 32 and b ~= 9 then break end; vi = vi + 1 end
        while vj >= vi do local b = sbyte(header, vj); if b ~= 32 and b ~= 9 then break end; vj = vj - 1 end
        if vj - vi >= 1 and sbyte(header, vi) == 34 and sbyte(header, vj) == 34 then vi, vj = vi + 1, vj - 1 end
        if vi <= vj then
          local v = ssub(header, vi, vj)
          return sfind(v, "%", 1, true) and unpct(v) or v   -- an empty value is no cookie (a cleared one)
        end
        pos = semi + 1
      elseif rb == 59 then
        pos = eq + 1
      else
        pos = (sfind(header, ";", eq, true) or len) + 1
      end
    else
      pos = e + 1
    end
    if pos > len then return nil end
    s, e = sfind(header, name, pos, true)
  end
  return nil
end

local SINGLETON = { ["content-length"] = true, host = true, authorization = true, ["content-type"] = true }
function M.add_header(hdr, k, v)
  k = slower(k)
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

local function parse_query(query)
  local qmap = {}
  local pos, len = 1, #query
  while pos <= len do
    local amp = sfind(query, "&", pos, true) or (len + 1)
    local eq = sfind(query, "=", pos, true)
    if eq and eq < amp then
      local k = ssub(query, pos, eq - 1)
      if qmap[k] == nil then
        local v = ssub(query, eq + 1, amp - 1)
        if sfind(v, "+", 1, true) then v = sgsub(v, "+", " ") end
        if sfind(v, "%", 1, true) then v = unpct(v) end
        qmap[k] = v
      end
    end
    pos = amp + 1
  end
  return qmap
end

function M.request(getenv, read)
  local sn = getenv("SCRIPT_NAME")
  local route = sn and ROUTES[sn]
  if not route then
    route = ROUTES[(sn and smatch(sn, "(/api/%w+)$")) or "/api/x"]
  end
  local pi = getenv("PATH_INFO")
  local name = pi and smatch(pi, "^/([%w_]+)/?$") or nil
  local query = getenv("QUERY_STRING") or ""
  local cookies = getenv("HTTP_COOKIE") or ""
  local ct = getenv("CONTENT_TYPE")
  local ae = getenv("HTTP_ACCEPT_ENCODING")
  local cl = getenv("CONTENT_LENGTH")
  local secure = getenv("HTTP_X_FORWARDED_PROTO") == "https"
  if not secure then
    local orig = getenv("HTTP_ORIGIN")
    if orig and ssub(orig, 1, 8) == "https://" then secure = true end
  end
  local req = {
    method = getenv("REQUEST_METHOD") or "GET", route = route, name = name, query = query,
    ctype = ct and slower(ct) or "", xlookout = getenv("HTTP_X_LOOKOUT"),
    auth = getenv("HTTP_AUTHORIZATION"), remote_addr = getenv("REMOTE_ADDR"), host = getenv("HTTP_HOST"),
    gzip = ae ~= nil and (sfind(ae, "gzip", 1, true) ~= nil or sfind(slower(ae), "gzip", 1, true) ~= nil),
    if_none_match = getenv("HTTP_IF_NONE_MATCH"),
    -- behind a tunnel: the proxy says so, or the page itself was https (uhttpd passes Origin, not X-Forwarded-*)
    secure = secure,
    length = cl and tonumber(cl) or 0,
    body = {},
  }
  local qmap
  function req.q(k)
    if query == "" then return nil end
    if not qmap then qmap = parse_query(query) end
    return qmap[k]
  end
  function req.cookie(k) return M.cookies(cookies, k) end
  if req.method == "POST" and req.length > 0 and req.length <= M.MAX_BODY then
    req.raw_body = read(req.length) or ""
    local ok, v = pcall(get_sys().json.parse, req.raw_body)
    if ok and type(v) == "table" then req.body = v end
  end
  return req
end

function M.serve(req, routes)
  -- cross-site requests: a page elsewhere cannot send X-Lookout: 1 or a JSON body without a CORS
  -- preflight, which this API never answers (plan 10). uhttpd passes only a fixed list of request
  -- headers to CGI programs and X-Lookout is not on it, so on uhttpd the JSON content type is what
  -- carries the check; httpd.lua passes both.
  if req.method == "POST" and req.xlookout ~= "1" and ssub(req.ctype or "", 1, 16) ~= "application/json" then
    return { status = "403 Forbidden", json = { error = "header" } }
  end
  if req.method == "POST" and req.length > M.MAX_BODY then return { status = "413 Payload Too Large", json = { error = "too large" } } end
  local fn = req.route and routes[req.route]
  if not fn then return { status = "404 Not Found", json = { error = "not found" } } end
  return fn(req)
end

-- on every answer, whichever server sends it (uhttpd CGI or httpd.lua, which adds them to its
-- static files too): no framing, no type sniffing, no address leaking to other sites
local HEADERS = { ["X-Frame-Options"] = "DENY", ["X-Content-Type-Options"] = "nosniff", ["Referrer-Policy"] = "same-origin" }
M.HEADERS = HEADERS

M.GZIP_MIN = 1024

function M.parts(res, req, gzip)
  local status = res.status or "200 OK"
  local s3 = ssub(status, 1, 3)
  local nobody = (s3 == "204" or s3 == "304")
  local body = nobody and "" or (res.raw or (type(res.json) == "string" and res.json) or get_sys().json.stringify(res.json or EMPTY))
  local h = {
    ["X-Frame-Options"] = HEADERS["X-Frame-Options"],
    ["X-Content-Type-Options"] = HEADERS["X-Content-Type-Options"],
    ["Referrer-Policy"] = HEADERS["Referrer-Policy"],
  }
  if not nobody then h["Content-Type"] = res.ctype or "application/json" end
  if not res.raw or nobody then h["Cache-Control"] = "no-store" end
  local rh = res.headers
  if rh then
    for k, v in pairs(rh) do h[k] = v end
  end
  if not nobody and req and req.gzip and not res.raw and not res.nogzip and not h["Content-Encoding"] and #body >= M.GZIP_MIN then
    local gz = (gzip or get_sys().gzip)(body)
    if gz then
      body = gz
      h["Content-Encoding"] = "gzip"
      h["Vary"] = h["Vary"] and (h["Vary"] .. ", Accept-Encoding") or "Accept-Encoding"
    end
  end
  return status, h, res.cookies or EMPTY, body
end

function M.render(res, req)
  local status, hs, cookies, body = M.parts(res, req)
  local h = { "Status: " .. status }
  local ct = hs["Content-Type"]
  if ct then h[#h + 1] = "Content-Type: " .. ct end
  for k, v in pairs(hs) do if k ~= "Content-Type" then h[#h + 1] = k .. ": " .. v end end
  if #cookies > 0 then
    for i = 1, #cookies do h[#h + 1] = "Set-Cookie: " .. cookies[i] end
  end
  return tconcat(h, "\r\n") .. "\r\n\r\n" .. body
end

function M.cgi(routes)
  local sys = get_sys()
  local req = M.request(sys.getenv, function(n) return io.read(n) end)
  local ok, res = pcall(M.serve, req, routes)
  if not ok then io.stderr:write("lookout api: " .. tostring(res) .. "\n"); res = { status = "500 Internal Server Error", json = { error = "server" } } end
  io.write(M.render(res, req))
end

return M
