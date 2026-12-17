#!/usr/bin/lua
-- lookout web handler for firmware without uhttpd. busybox tcpsvd runs one copy per
-- connection with the socket on stdin/stdout:  tcpsvd <lan ip> 8080 lua httpd.lua
-- Serves www/ as static files and /api/x, /api/setup/*, /api/remote/* through api.lua (in-process).
-- Some vendor firmware ships a patched mini_httpd (vendor routes, referer checks, forced
-- CSP), so lookout doesn't use it. A standalone helper: it talks to the socket with nixio
-- directly (the sys.lua rule covers lookoutd.lua, api.lua and lib/lookout/).
local nixio = require "nixio"
local fs = require "nixio.fs"
local BASE = os.getenv("LOOKOUT_BASE") or (debug.getinfo(1, "S").source:match("^@(.*)/httpd%.lua$")) or "."
local WWW = BASE .. "/www"
package.path = BASE .. "/lib/?.lua;" .. package.path
local EDGE = require "lookout.edge"

-- The request is read from the socket with limits, so a slow or endless client cannot hold this
-- process (root on vendor firmware) for long: HEAD_S for the request line and headers together,
-- MAX_LINE bytes per line, MAX_HEADERS lines, and BODY_S of silence while a body is read.
local HEAD_S = tonumber(os.getenv("LOOKOUT_HTTPD_HEAD_S") or "") or 10
local KEEP_S = tonumber(os.getenv("LOOKOUT_HTTPD_KEEP_S") or "") or 15
local BODY_S = 10
local MAX_LINE, MAX_HEADERS, MAX_REQS = 8192, 60, 64
local IN, buf = nixio.stdin, ""
local last_mono = 0
local function clock()
  local f = io.open("/proc/uptime", "r")
  if f then
    local s = f:read("*l"); f:close()
    local n = s and tonumber(s:match("^(%d+%.?%d*)"))
    if n then last_mono = n; return n end
  end
  if last_mono > 0 then return last_mono end
  local s, us = nixio.gettimeofday(); return s + us / 1e6
end

-- more bytes within ms; nil and "late" when none came in that time, nil when the client is gone
local function fill(ms)
  if ms <= 0 then return nil, "late" end
  -- rounded up: a poll that ends a fraction of a millisecond before the deadline looked like a
  -- client that had left, and the answer was no 408 at all
  local r = nixio.poll({ { fd = IN, events = nixio.poll_flags("in") } }, math.ceil(ms))
  if r == false or r == 0 then return nil, "late" end
  if not r then return nil end
  local d = IN:read(4096)
  if not d or d == "" then return nil end
  buf = buf .. d
  return true
end

-- one line of the head without its line end; nil and 408 | 414 | 431 | "gone"
local function line(deadline, too_long)
  while true do
    local i = buf:find("\n", 1, true)
    if i then
      if i - 1 > MAX_LINE then return nil, too_long end
      local l = buf:sub(1, i - 1):gsub("\r$", ""); buf = buf:sub(i + 1)
      return l
    end
    if #buf > MAX_LINE then return nil, too_long end
    local left = (deadline - clock()) * 1000
    if left <= 0 then return nil, "408" end
    local ok, why = fill(left)
    if not ok then return nil, (why == "late" or clock() >= deadline) and "408" or "gone" end
  end
end
local short_body = false
local function body_read(n)
  local deadline = clock() + BODY_S
  while #buf < n do
    local left = (deadline - clock()) * 1000
    if left <= 0 or not fill(left) then short_body = true; break end
  end
  local d = buf:sub(1, n); buf = buf:sub(n + 1)
  return d
end

-- every answer carries edge.HEADERS (the API's answers already hold them: one copy each)
local function send(ver, keep, code, hdrs, body, cookies, head_only)
  local all = {}
  for k, v in pairs(EDGE.HEADERS) do all[k] = v end
  for k, v in pairs(hdrs) do all[k] = v end
  local nobody = code:match("^204") or code:match("^304")
  local h = { "HTTP/" .. ver .. " " .. code }
  if not nobody then h[#h + 1] = "Content-Length: " .. #body end
  if keep then
    h[#h + 1] = "Connection: keep-alive"
    h[#h + 1] = "Keep-Alive: timeout=" .. KEEP_S .. ", max=" .. MAX_REQS
  else
    h[#h + 1] = "Connection: close"
  end
  for k, v in pairs(all) do h[#h + 1] = k .. ": " .. v end
  for _, c in ipairs(cookies or {}) do h[#h + 1] = "Set-Cookie: " .. c end
  io.write(table.concat(h, "\r\n"), "\r\n\r\n", (nobody or head_only) and "" or body); io.flush()
end

-- client IPv4 address: this busybox tcpsvd sets no env, so find our socket's inode in /proc/net/tcp.
-- The kernel prints the address as one 32-bit word in the CPU's byte order: reversed on
-- little-endian ARM, x86 and mipsel, as it is on big-endian MIPS (ath79); EDGE.ip4_hex reads both.
local peer_cached, peer_checked = nil, false
local function peer()
  if peer_checked then return peer_cached end
  peer_checked = true
  local l = fs.readlink("/proc/self/fd/0") or ""; local ino = l:match("^socket:%[(%d+)%]"); if not ino then return nil end
  local f = io.open("/proc/net/tcp"); if not f then return nil end
  for ln in f:lines() do
    local rem, i = ln:match("^%s*%d+:%s+%x+:%x+%s+(%x+):%x+%s+%x+%s+%S+%s+%S+%s+%S+%s+%S+%s+%S+%s+(%d+)")
    if i == ino and rem then f:close()
      peer_cached = EDGE.ip4_hex(rem, EDGE.LE)
      return peer_cached
    end
  end
  f:close()
end

local TYPES = { html = "text/html; charset=utf-8", js = "text/javascript; charset=utf-8", css = "text/css; charset=utf-8",
                svg = "image/svg+xml", png = "image/png", ico = "image/x-icon", json = "application/json", woff2 = "font/woff2" }
local GZ_EXT = { html = true, js = true, css = true, svg = true, json = true }
local WANTS_ADDR = { state = true, wifi = true, hello = true, feed = true }
local REFUSE = { ["408"] = "408 Request Timeout", ["414"] = "414 URI Too Long", ["431"] = "431 Request Header Fields Too Large" }

local api_handle, api_conf_mt
local function get_api()
  local st = fs.stat(BASE .. "/lookout.conf")
  local mt = st and st.mtime or 0
  if api_handle and api_conf_mt == mt then return true, api_handle end
  local ok, h = pcall(function() return assert(loadfile(BASE .. "/api.lua"))("module") end)
  if ok and type(h) == "function" then api_handle, api_conf_mt = h, mt; return true, h end
  return false
end

local function maybe_gzip(body, ext, hdr, out_hdrs)
  if not GZ_EXT[ext] or #body < EDGE.GZIP_MIN then return body end
  if not (hdr["accept-encoding"] or ""):lower():find("gzip", 1, true) then return body end
  local ok, sys = pcall(require, "lookout.sys")
  local gz = ok and sys.gzip and sys.gzip(body) or nil
  if gz then
    out_hdrs["Content-Encoding"] = "gzip"
    out_hdrs["Vary"] = "Accept-Encoding"
    return gz
  end
  return body
end

local reqn = 0
while reqn < MAX_REQS do
  reqn = reqn + 1
  short_body = false
  if reqn > 1 then
    -- wait for next pipelined/keep-alive request; idle timeout closes cleanly without a 408
    if #buf == 0 then
      local ok = fill(KEEP_S * 1000)
      if not ok then break end
    end
  end
  local deadline = clock() + HEAD_S
  local first, why = line(deadline, "414")
  if not first then
    if reqn == 1 and REFUSE[why] then send("1.0", false, REFUSE[why], { ["Content-Type"] = "text/plain" }, "") end
    break
  end
  local method, target, ver = first:match("^(%u+) (%S+) HTTP/(%d%.%d)$")
  if not method then send("1.0", false, "400 Bad Request", { ["Content-Type"] = "text/plain" }, "bad request"); break end
  local hdr, n, hbytes = {}, 0, 0
  local bad_hdr
  while true do
    local l, w = line(deadline, "431")
    if not l then bad_hdr = w; break end
    if l == "" then break end
    n = n + 1; hbytes = hbytes + #l + 2
    if n > MAX_HEADERS or hbytes > 16384 then bad_hdr = "431"; break end
    local k, v = l:match("^([^:%s]+):%s*(.-)$")
    if not k or not EDGE.add_header(hdr, k, v) then bad_hdr = "400"; break end
  end
  if bad_hdr then
    if bad_hdr == "400" then send(ver, false, "400 Bad Request", { ["Content-Type"] = "text/plain" }, "bad request")
    elseif REFUSE[bad_hdr] then send(ver, false, REFUSE[bad_hdr], { ["Content-Type"] = "text/plain" }, "") end
    break
  end
  if ver == "1.1" and not hdr.host then
    send(ver, false, "400 Bad Request", { ["Content-Type"] = "text/plain" }, "bad request")
    break
  end
  if hdr["transfer-encoding"] then
    if hdr["content-length"] then
      send(ver, false, "400 Bad Request", { ["Content-Type"] = "text/plain" }, "bad request")
    else
      send(ver, false, "501 Not Implemented", { ["Content-Type"] = "text/plain" }, "not implemented")
    end
    break
  end
  if hdr["content-length"] and not hdr["content-length"]:match("^%d+$") then
    send(ver, false, "400 Bad Request", { ["Content-Type"] = "text/plain" }, "bad request")
    break
  end
  local clen = tonumber(hdr["content-length"] or "0") or 0
  if method ~= "POST" and clen > 0 then
    send(ver, false, "400 Bad Request", { ["Content-Type"] = "text/plain" }, "bad request")
    break
  end
  local conn = (hdr.connection or ""):lower()
  local keep = ver == "1.1" and not conn:find("close", 1, true) and reqn < MAX_REQS
  local path, query = target:match("^([^?]*)%??(.*)$")

  -- API
  -- /api/x, the setup wizard's /api/setup/<name> and guided remote access's /api/remote/<name>:
  -- api.lua loaded as a module answers the request (lib/lookout/edge.lua builds it from the same
  -- variables uhttpd gives a CGI program: SCRIPT_NAME and PATH_INFO)
  local setup_call = path:match("^/api/setup(/[%w_]+)/?$")
  local rname = path:match("^/api/remote/([%w_]+)$")
  -- The caller's address is looked up (a walk of /proc/net/tcp) only for the ops that use it:
  -- the dashboard's own (state, wifi) and hello (answered only to a caller on the LAN). The op is
  -- the query's op= value exactly, as api.lua reads it: "op=hello&x=op=state" is hello.
  local api_op = (("&" .. query):match("&op=([^&]*)"))
  if path == "/api/x" or setup_call or rname then
    if method == "POST" and (clen > EDGE.MAX_BODY or hdr["transfer-encoding"]) then keep = false end
    local env = { SCRIPT_NAME = setup_call and "/api/setup" or rname and "/api/remote" or "/api/x", PATH_INFO = setup_call or (rname and ("/" .. rname)) or nil,
                  REMOTE_ADDR = os.getenv("TCPREMOTEIP") or (path == "/api/x" and (WANTS_ADDR[api_op] or query == "")) and peer() or nil, QUERY_STRING = query, HTTP_COOKIE = hdr.cookie, REQUEST_METHOD = method, CONTENT_LENGTH = hdr["content-length"],
                  HTTP_X_LOOKOUT = hdr["x-lookout"], HTTP_AUTHORIZATION = hdr.authorization, HTTP_X_FORWARDED_PROTO = hdr["x-forwarded-proto"], CONTENT_TYPE = hdr["content-type"], HTTP_ORIGIN = hdr.origin,
                  HTTP_HOST = hdr.host, HTTP_ACCEPT_ENCODING = hdr["accept-encoding"], HTTP_IF_NONE_MATCH = hdr["if-none-match"] }
    local okl, handle = get_api()
    if not okl then send(ver, false, "500 Internal Server Error", { ["Content-Type"] = "application/json" }, '{"error":"server"}'); break end
    local req = EDGE.request(function(k) return env[k] end, body_read)
    if short_body then send(ver, false, "400 Bad Request", { ["Content-Type"] = "text/plain" }, "bad request"); break end
    local okc, res = pcall(handle, req)
    if not okc or type(res) ~= "table" then send(ver, false, "500 Internal Server Error", { ["Content-Type"] = "application/json" }, '{"error":"server"}'); break end
    local status, hs, cookies, rbody = EDGE.parts(res, req)
    send(ver, keep, status, hs, rbody, cookies, method == "HEAD")
  elseif method ~= "GET" and method ~= "HEAD" then
    send(ver, false, "405 Method Not Allowed", { Allow = "GET, HEAD" }, "")
    break
  else
    -- static files
    if path == "/" then path = "/index.html" end
    path = path:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
    if path:find("..", 1, true) or not path:match("^/[%w%-%._/]+$") then
      send(ver, keep, "404 Not Found", { ["Content-Type"] = "text/plain" }, "not found", nil, method == "HEAD")
    else
      local st = fs.stat(WWW .. path)
      -- a page address (/devices, /settings: router/www/app.js SLUG) is the dashboard, which reads the page
      -- from the address; like uhttpd's -E /index.html (packaging/values.conf), but only for names without a dot
      if (not st or st.type ~= "reg") and not path:find(".", 1, true) then path = "/index.html"; st = fs.stat(WWW .. path) end
      if not st or st.type ~= "reg" then
        send(ver, keep, "404 Not Found", { ["Content-Type"] = "text/plain" }, "not found", nil, method == "HEAD")
      else
        local ext = path:match("%.(%w+)$") or ""
        local lm = os.date("!%a, %d %b %Y %H:%M:%S GMT", st.mtime)
        local etag = '"' .. st.mtime .. '-' .. st.size .. '"'
        local h = { ["Content-Type"] = TYPES[ext] or "application/octet-stream", ["Last-Modified"] = lm, ["ETag"] = etag, ["Cache-Control"] = "no-cache" }
        -- Caches in between (Cloudflare's Browser Cache TTL) can override "no-cache" and keep old scripts for
        -- hours. So a page is never cached, and it asks for each script and stylesheet by a version
        -- (its file time): a changed file gets a new address, and a versioned address never changes.
        -- Every *.html, like packaging/stage.sh at build time; its content versions are replaced here.
        if path:match("%.html$") then
          local f = io.open(WWW .. path, "rb"); local rbody = f:read("*a"); f:close()
          rbody = rbody:gsub('(src="([%w%-_]+%.js)[^"]*")', function(all, file) local t = fs.stat(WWW .. "/" .. file); return t and ('src="' .. file .. "?v=" .. t.mtime .. '"') or all end)
          rbody = rbody:gsub('(href="([%w%-_]+%.css)[^"]*")', function(all, file) local t = fs.stat(WWW .. "/" .. file); return t and ('href="' .. file .. "?v=" .. t.mtime .. '"') or all end)
          h["Last-Modified"] = nil; h["ETag"] = nil; h["Cache-Control"] = "no-store"
          rbody = maybe_gzip(rbody, ext, hdr, h)
          send(ver, keep, "200 OK", h, rbody, nil, method == "HEAD")
        else
          if query == "v=" .. st.mtime then h["Cache-Control"] = "public, max-age=31536000, immutable" end
          local inm = hdr["if-none-match"]
          if hdr["if-modified-since"] == lm or (inm and inm:gsub("^%s*W/", ""):gsub("^%s*(.-)%s*$", "%1") == etag) then
            send(ver, keep, "304 Not Modified", h, "")
          else
            local f = io.open(WWW .. path, "rb"); local rbody = f:read("*a"); f:close()
            rbody = maybe_gzip(rbody, ext, hdr, h)
            send(ver, keep, "200 OK", h, rbody, nil, method == "HEAD")
          end
        end
      end
    end
  end
  if not keep then break end
end
