#!/usr/bin/lua
-- lookout web handler for firmware without uhttpd. busybox tcpsvd runs one copy per
-- connection with the socket on stdin/stdout:  tcpsvd <lan ip> 8080 lua httpd.lua
-- Serves www/ as static files and /api/x, /api/setup/*, /api/remote/* through api.lua (in-process).
-- Some vendor firmware ships a patched mini_httpd (vendor routes, referer checks, forced
-- CSP), so lookout doesn't use it. A standalone helper: it talks to the socket with nixio
-- directly (the sys.lua rule covers lookoutd.lua, api.lua and lib/lookout/).
local nixio = require "nixio"
local fs = require "nixio.fs"
local sbyte, sfind, ssub, smatch, sgsub, slower, schar =
  string.byte, string.find, string.sub, string.match, string.gsub, string.lower, string.char
local tconcat = table.concat
local io_open = io.open
local os_date, os_getenv = os.date, os.getenv
local mceil = math.ceil
local tonumber, pairs, pcall, type = tonumber, pairs, pcall, type

local BASE = os_getenv("LOOKOUT_BASE") or (smatch(debug.getinfo(1, "S").source, "^@(.*)/httpd%.lua$")) or "."
local WWW = BASE .. "/www"
local CONF_PATH = BASE .. "/lookout.conf"
local TCPREMOTEIP = os_getenv("TCPREMOTEIP")
package.path = BASE .. "/lib/?.lua;" .. package.path
local EDGE = require "lookout.edge"

-- The request is read from the socket with limits, so a slow or endless client cannot hold this
-- process (root on vendor firmware) for long: HEAD_S for the request line and headers together,
-- MAX_LINE bytes per line, MAX_HEADERS lines, and BODY_S of silence while a body is read.
local HEAD_S = tonumber(os_getenv("LOOKOUT_HTTPD_HEAD_S") or "") or 10
local KEEP_S = tonumber(os_getenv("LOOKOUT_HTTPD_KEEP_S") or "") or 15
local BODY_S = 10
local MAX_LINE, MAX_HEADERS, MAX_REQS = 8192, 60, 64
local IN, OUT, buf, bpos = nixio.stdin, nixio.stdout, "", 1
local POLL_FD = { { fd = IN, events = nixio.poll_flags("in") } }
local POLL_OUT = { { fd = OUT, events = nixio.poll_flags("out") } }
local EINTR = nixio.const and nixio.const.EINTR
local EAGAIN = nixio.const and nixio.const.EAGAIN
local EWOULDBLOCK = nixio.const and nixio.const.EWOULDBLOCK
local function send_all(data)
  local len = #data
  if len == 0 then return true end
  local pos = 1
  while pos <= len do
    local chunk = (pos == 1) and data or ssub(data, pos, pos + 65535)
    local n, err = OUT:write(chunk)
    if n and n > 0 then
      pos = pos + n
    elseif err == EINTR then
      -- retry
    elseif err == EAGAIN or err == EWOULDBLOCK then
      local r = nixio.poll(POLL_OUT, BODY_S * 1000)
      if not r or r == 0 then return false end
    else
      return false
    end
  end
  return true
end
local last_mono = 0
local function clock()
  local f = io_open("/proc/uptime", "r")
  if f then
    local s = f:read("*l"); f:close()
    local n = s and tonumber(smatch(s, "^(%d+%.?%d*)"))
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
  local r = nixio.poll(POLL_FD, mceil(ms))
  if r == false or r == 0 then return nil, "late" end
  if not r then return nil end
  local d = IN:read(8192)
  if not d or d == "" then return nil end
  if bpos > #buf then
    buf, bpos = d, 1
  elseif bpos > 1 then
    buf, bpos = ssub(buf, bpos) .. d, 1
  elseif buf == "" then
    buf = d
  else
    buf = buf .. d
  end
  return true
end

-- one line of the head without its line end; nil and 408 | 414 | 431 | "gone"
local head_deadline
local function line(too_long)
  while true do
    local i = sfind(buf, "\n", bpos, true)
    if i then
      if i - bpos > MAX_LINE then return nil, too_long end
      local le = (i > bpos and sbyte(buf, i - 1) == 13) and (i - 2) or (i - 1)
      local l = ssub(buf, bpos, le)
      bpos = i + 1
      if bpos > #buf then buf, bpos = "", 1 end
      return l
    end
    if #buf - bpos + 1 > MAX_LINE then return nil, too_long end
    if not head_deadline then head_deadline = clock() + HEAD_S end
    local left = (head_deadline - clock()) * 1000
    if left <= 0 then return nil, "408" end
    local ok, why = fill(left)
    if not ok then return nil, (why == "late" or clock() >= head_deadline) and "408" or "gone" end
  end
end
local short_body = false
local function body_read(n)
  local deadline
  while #buf - bpos + 1 < n do
    if not deadline then deadline = clock() + BODY_S end
    local left = (deadline - clock()) * 1000
    if left <= 0 or not fill(left) then short_body = true; break end
  end
  local d = ssub(buf, bpos, bpos + n - 1)
  bpos = bpos + n
  if bpos > #buf then buf, bpos = "", 1 end
  return d
end

local KEEP_HDR = "Connection: keep-alive\r\nKeep-Alive: timeout=" .. KEEP_S .. ", max=" .. MAX_REQS
local EDGE_KEYS, EDGE_LINES = {}, {}
for k, v in pairs(EDGE.HEADERS) do
  EDGE_KEYS[#EDGE_KEYS + 1] = k
  EDGE_LINES[#EDGE_LINES + 1] = k .. ": " .. v
end
local EDGE_N = #EDGE_KEYS
local EDGE_BLOCK = tconcat(EDGE_LINES, "\r\n")

-- every answer carries edge.HEADERS (the API's answers already hold them: one copy each)
local function send(ver, keep, code, hdrs, body, cookies, head_only)
  local s3 = ssub(code, 1, 3)
  local nobody = (s3 == "204" or s3 == "304")
  local h = { "HTTP/" .. ver .. " " .. code }
  if not nobody then h[#h + 1] = "Content-Length: " .. #body end
  h[#h + 1] = keep and KEEP_HDR or "Connection: close"
  local has_override = false
  for i = 1, EDGE_N do
    if hdrs[EDGE_KEYS[i]] ~= nil then has_override = true; break end
  end
  if not has_override then
    if EDGE_N > 0 then h[#h + 1] = EDGE_BLOCK end
  else
    for i = 1, EDGE_N do
      if hdrs[EDGE_KEYS[i]] == nil then h[#h + 1] = EDGE_LINES[i] end
    end
  end
  for k, v in pairs(hdrs) do h[#h + 1] = k .. ": " .. v end
  if cookies and #cookies > 0 then
    for i = 1, #cookies do h[#h + 1] = "Set-Cookie: " .. cookies[i] end
  end
  local head = tconcat(h, "\r\n") .. "\r\n\r\n"
  if nobody or head_only or #body == 0 then
    send_all(head)
  elseif #body > 8192 then
    -- avoid allocating a fresh concatenated header+body string for large assets
    if send_all(head) then send_all(body) end
  else
    -- single write avoids Nagle / delayed-ACK stalls on small responses
    send_all(head .. body)
  end
end

-- client IPv4 address: this busybox tcpsvd sets no env, so find our socket's inode in /proc/net/tcp.
-- The kernel prints the address as one 32-bit word in the CPU's byte order: reversed on
-- little-endian ARM, x86 and mipsel, as it is on big-endian MIPS (ath79); EDGE.ip4_hex reads both.
local peer_cached, peer_checked = nil, false
local function peer()
  if peer_checked then return peer_cached end
  peer_checked = true
  local l = fs.readlink("/proc/self/fd/0") or ""; local ino = smatch(l, "^socket:%[(%d+)%]"); if not ino then return nil end
  local f = io_open("/proc/net/tcp"); if not f then return nil end
  for ln in f:lines() do
    local rem, i = smatch(ln, "^%s*%d+:%s+%x+:%x+%s+(%x+):%x+%s+%x+%s+%S+%s+%S+%s+%S+%s+%S+%s+%S+%s+(%d+)")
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

local function proc_low_mem()
  local env = os_getenv("LOOKOUT_LOW_MEM")
  if env == "1" then return true end
  if env == "0" then return false end
  local f = io_open("/proc/meminfo", "r")
  if not f then return false end
  local s = f:read(512)
  f:close()
  local kb = s and tonumber(smatch(s, "MemTotal:%s*(%d+)"))
  return kb ~= nil and kb > 0 and kb <= 131072
end

-- Bounded in-connection static file cache (raw body, stamped HTML, pre-compressed .gz, and lazy gzip).
-- Keyed by path (or path..".gz") and validated against (mtime, size) on every request; HTML entries
-- also validate referenced asset mtimes on every request so asset edits are reflected immediately.
-- On <= 128 MB routers, shrink the cache budget and refuse large entries to keep httpd RSS small.
local LOW_MEM = proc_low_mem()
local MAX_CACHE = LOW_MEM and 8 or 16
local MAX_CACHE_BYTES = LOW_MEM and 131072 or 524288
local MAX_CACHE_ENTRY = LOW_MEM and 65536 or 524288
local scache, scache_n, scache_bytes = {}, 0, 0

local sys_mod, sys_tried, mem_synced
local function sync_mem_bounds()
  if mem_synced then return end
  local m = sys_mod or package.loaded["lookout.sys"]
  if type(m) == "table" and m.low_mem ~= nil then
    mem_synced = true
    LOW_MEM = (m.low_mem == true)
    MAX_CACHE = LOW_MEM and 8 or 16
    MAX_CACHE_BYTES = LOW_MEM and 131072 or 524288
    MAX_CACHE_ENTRY = LOW_MEM and 65536 or 524288
    if scache_bytes > MAX_CACHE_BYTES or scache_n > MAX_CACHE then
      scache, scache_n, scache_bytes = {}, 0, 0
    end
  end
end

local api_handle, api_conf_mt
local function get_api()
  local mt = fs.stat(CONF_PATH, "mtime") or 0
  if api_handle and api_conf_mt == mt then return true, api_handle end
  local ok, h = pcall(function() return assert(loadfile(BASE .. "/api.lua"))("module") end)
  if ok and type(h) == "function" then
    api_handle, api_conf_mt = h, mt
    sync_mem_bounds()
    return true, h
  end
  return false
end

local function gzip_bytes(body)
  if not sys_tried then
    sys_tried = true
    local ok, m = pcall(require, "lookout.sys")
    if ok and type(m) == "table" then
      sys_mod = m
      sync_mem_bounds()
    end
  end
  return sys_mod and sys_mod.gzip and sys_mod.gzip(body) or nil
end

local function wants_gzip(hdr)
  local ae = hdr["accept-encoding"]
  return ae ~= nil and (sfind(ae, "gzip", 1, true) ~= nil or sfind(slower(ae), "gzip", 1, true) ~= nil)
end

local function cache_put(key, entry, bytes)
  if bytes > MAX_CACHE_ENTRY or bytes > MAX_CACHE_BYTES then return false end
  local old = scache[key]
  if old then
    scache_bytes = scache_bytes - (old.bytes or 0)
  end
  if (not old and scache_n >= MAX_CACHE) or (scache_bytes + bytes > MAX_CACHE_BYTES) then
    scache, scache_n, scache_bytes = {}, 0, 0
    old = nil
  end
  entry.bytes = bytes
  scache[key] = entry
  if not old then scache_n = scache_n + 1 end
  scache_bytes = scache_bytes + bytes
  return true
end

local function cache_attach_gz(entry, gz)
  if gz == false then
    entry.gz = false
    return
  end
  local gzb = #gz
  if gzb <= MAX_CACHE_ENTRY and scache_bytes + gzb <= MAX_CACHE_BYTES then
    entry.gz = gz
    entry.bytes = (entry.bytes or 0) + gzb
    scache_bytes = scache_bytes + gzb
  end
end

local function stamp_html(full_path)
  local f = io_open(full_path, "rb")
  if not f then return nil end
  local raw = f:read("*a"); f:close()
  local assets, seen = {}, {}
  local function asset_mt(file)
    local mt = seen[file]
    if mt == nil then
      local p = WWW .. "/" .. file
      mt = fs.stat(p, "mtime") or false
      seen[file] = mt
      assets[#assets + 1] = { p = p, mt = mt }
    end
    return mt
  end
  local rbody = sgsub(raw, '(src="([%w%-_]+%.js)[^"]*")', function(all, file)
    local mt = asset_mt(file)
    return mt and ('src="' .. file .. "?v=" .. mt .. '"') or all
  end)
  rbody = sgsub(rbody, '(href="([%w%-_]+%.css)[^"]*")', function(all, file)
    local mt = asset_mt(file)
    return mt and ('href="' .. file .. "?v=" .. mt .. '"') or all
  end)
  return rbody, assets
end

local function pct_decode(h) return schar(tonumber(h, 16)) end

local reqn = 0
while reqn < MAX_REQS do
  reqn = reqn + 1
  short_body = false
  if reqn > 1 then
    -- wait for next pipelined/keep-alive request; idle timeout closes cleanly without a 408
    if bpos > #buf then
      local ok = fill(KEEP_S * 1000)
      if not ok then break end
    end
  end
  head_deadline = nil
  local first, why = line("414")
  if not first then
    if reqn == 1 and REFUSE[why] then send("1.0", false, REFUSE[why], { ["Content-Type"] = "text/plain" }, "") end
    break
  end
  local method, target, ver = smatch(first, "^(%u+) (%S+) HTTP/(%d%.%d)$")
  if not method then send("1.0", false, "400 Bad Request", { ["Content-Type"] = "text/plain" }, "bad request"); break end
  local hdr, n, hbytes = {}, 0, 0
  local bad_hdr
  while true do
    local l, w = line("431")
    if not l then bad_hdr = w; break end
    if l == "" then break end
    n = n + 1; hbytes = hbytes + #l + 2
    if n > MAX_HEADERS or hbytes > 16384 then bad_hdr = "431"; break end
    local k, v = smatch(l, "^([^:%s]+):%s*(.-)$")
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
  local cl_hdr = hdr["content-length"]
  local clen = 0
  if cl_hdr ~= nil then
    if not smatch(cl_hdr, "^%d+$") then
      send(ver, false, "400 Bad Request", { ["Content-Type"] = "text/plain" }, "bad request")
      break
    end
    clen = tonumber(cl_hdr) or 0
  end
  if method ~= "POST" and clen > 0 then
    send(ver, false, "400 Bad Request", { ["Content-Type"] = "text/plain" }, "bad request")
    break
  end
  local conn = hdr.connection
  local keep = ver == "1.1" and reqn < MAX_REQS and (not conn or (not sfind(conn, "close", 1, true) and not sfind(slower(conn), "close", 1, true)))
  local qpos = sfind(target, "?", 1, true)
  local path, query
  if qpos then
    path, query = ssub(target, 1, qpos - 1), ssub(target, qpos + 1)
  else
    path, query = target, ""
  end

  -- API
  -- /api/x, the setup wizard's /api/setup/<name> and guided remote access's /api/remote/<name>:
  -- api.lua loaded as a module answers the request (lib/lookout/edge.lua builds it from the same
  -- variables uhttpd gives a CGI program: SCRIPT_NAME and PATH_INFO)
  local is_api, setup_call, rname = false, nil, nil
  if ssub(path, 1, 5) == "/api/" then
    if path == "/api/x" then
      is_api = true
    else
      setup_call = smatch(path, "^/api/setup(/[%w_]+)/?$")
      if setup_call then
        is_api = true
      else
        rname = smatch(path, "^/api/remote/([%w_]+)$")
        if rname then is_api = true end
      end
    end
  end
  if is_api then
    -- The caller's address is looked up (a walk of /proc/net/tcp) only for the ops that use it:
    -- the dashboard's own (state, wifi) and hello (answered only to a caller on the LAN). The op is
    -- the query's op= value exactly, as api.lua reads it: "op=hello&x=op=state" is hello.
    local api_op = (query ~= "" and smatch("&" .. query, "&op=([^&]*)")) or nil
    if method == "POST" and (clen > EDGE.MAX_BODY or hdr["transfer-encoding"]) then keep = false end
    local env = { SCRIPT_NAME = setup_call and "/api/setup" or rname and "/api/remote" or "/api/x", PATH_INFO = setup_call or (rname and ("/" .. rname)) or nil,
                  REMOTE_ADDR = TCPREMOTEIP or (path == "/api/x" and (WANTS_ADDR[api_op] or query == "")) and peer() or nil, QUERY_STRING = query, HTTP_COOKIE = hdr.cookie, REQUEST_METHOD = method, CONTENT_LENGTH = cl_hdr,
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
    if sfind(path, "%", 1, true) then path = sgsub(path, "%%(%x%x)", pct_decode) end
    if sfind(path, "..", 1, true) or not smatch(path, "^/[%w%-%._/]+$") then
      send(ver, keep, "404 Not Found", { ["Content-Type"] = "text/plain" }, "not found", nil, method == "HEAD")
    else
      local full_path = WWW .. path
      local st = fs.stat(full_path)
      -- a page address (/devices, /settings: router/www/app.js SLUG) is the dashboard, which reads the page
      -- from the address; like uhttpd's -E /index.html (packaging/values.conf), but only for names without a dot
      if (not st or st.type ~= "reg") and not sfind(path, ".", 1, true) then
        path = "/index.html"; full_path = WWW .. path; st = fs.stat(full_path)
      end
      if not st or st.type ~= "reg" then
        send(ver, keep, "404 Not Found", { ["Content-Type"] = "text/plain" }, "not found", nil, method == "HEAD")
      else
        local ext = smatch(path, "%.(%w+)$") or ""
        -- Caches in between (Cloudflare's Browser Cache TTL) can override "no-cache" and keep old scripts for
        -- hours. So a page is never cached, and it asks for each script and stylesheet by a version
        -- (its file time): a changed file gets a new address, and a versioned address never changes.
        -- Every *.html, like packaging/stage.sh at build time; its content versions are replaced here.
        if ext == "html" then
          local e = scache[path]
          local hit = e and e.is_html and e.mtime == st.mtime and e.size == st.size
          if hit then
            local assets = e.assets
            for i = 1, #assets do
              local a = assets[i]
              if (fs.stat(a.p, "mtime") or false) ~= a.mt then hit = false; break end
            end
          end
          local rbody
          if hit then
            rbody = e.body
          else
            local assets
            rbody, assets = stamp_html(full_path)
            if rbody then
              e = { is_html = true, mtime = st.mtime, size = st.size, body = rbody, assets = assets }
              if not cache_put(path, e, #rbody) then e = nil end
            else
              e = nil
            end
          end
          if not rbody then
            send(ver, keep, "404 Not Found", { ["Content-Type"] = "text/plain" }, "not found", nil, method == "HEAD")
          else
            local h = { ["Content-Type"] = TYPES.html, ["Cache-Control"] = "no-store" }
            if #rbody >= EDGE.GZIP_MIN and wants_gzip(hdr) then
              local gz = e and e.gz
              if gz == nil then
                gz = gzip_bytes(rbody) or false
                if e then cache_attach_gz(e, gz) end
              end
              if gz then
                h["Content-Encoding"] = "gzip"
                h["Vary"] = "Accept-Encoding"
                rbody = gz
              end
            end
            send(ver, keep, "200 OK", h, rbody, nil, method == "HEAD")
          end
        else
          local e = scache[path]
          local hit = e and not e.is_html and e.mtime == st.mtime and e.size == st.size
          local lm = hit and e.lm or os_date("!%a, %d %b %Y %H:%M:%S GMT", st.mtime)
          local etag = hit and e.etag or ('"' .. st.mtime .. '-' .. st.size .. '"')
          local h = {
            ["Content-Type"] = TYPES[ext] or "application/octet-stream",
            ["Last-Modified"] = lm,
            ["ETag"] = etag,
            ["Cache-Control"] = (query == "v=" .. st.mtime) and "public, max-age=31536000, immutable" or "no-cache",
          }
          local inm = hdr["if-none-match"]
          if hdr["if-modified-since"] == lm or (inm and (inm == etag or sgsub(sgsub(inm, "^%s*W/", ""), "^%s*(.-)%s*$", "%1") == etag)) then
            send(ver, keep, "304 Not Modified", h, "")
          else
            local use_gz = GZ_EXT[ext] and wants_gzip(hdr)
            local served_pre_gz = false
            -- Pre-compressed .gz fast path: serve directly without forking gzip
            if use_gz then
              local gz_full = full_path .. ".gz"
              local gz_st = fs.stat(gz_full)
              if gz_st and gz_st.type == "reg" and gz_st.mtime >= st.mtime and gz_st.size > 0 then
                local gz_key = path .. ".gz"
                local ge = scache[gz_key]
                local gz_body
                if ge and not ge.is_html and ge.mtime == gz_st.mtime and ge.size == gz_st.size and ge.body then
                  gz_body = ge.body
                else
                  local f = io_open(gz_full, "rb")
                  gz_body = f and f:read("*a") or nil
                  if f then f:close() end
                  if gz_body and #gz_body > 0 then
                    cache_put(gz_key, { is_html = false, mtime = gz_st.mtime, size = gz_st.size, body = gz_body }, #gz_body)
                  end
                end
                if gz_body and #gz_body > 0 then
                  h["Content-Encoding"] = "gzip"
                  h["Vary"] = "Accept-Encoding"
                  send(ver, keep, "200 OK", h, gz_body, nil, method == "HEAD")
                  served_pre_gz = true
                end
              end
            end
            if not served_pre_gz then
              local rbody
              if hit and e.body then
                rbody = e.body
              else
                local f = io_open(full_path, "rb")
                rbody = f and f:read("*a") or nil
                if f then f:close() end
                if rbody then
                  e = { is_html = false, mtime = st.mtime, size = st.size, lm = lm, etag = etag, body = rbody }
                  if not cache_put(path, e, #rbody) then e = nil end
                else
                  e = nil
                end
              end
              if not rbody then
                send(ver, keep, "404 Not Found", { ["Content-Type"] = "text/plain" }, "not found", nil, method == "HEAD")
              else
                if use_gz and #rbody >= EDGE.GZIP_MIN then
                  local gz = e and e.gz
                  if gz == nil then
                    gz = gzip_bytes(rbody) or false
                    if e then cache_attach_gz(e, gz) end
                  end
                  if gz then
                    h["Content-Encoding"] = "gzip"
                    h["Vary"] = "Accept-Encoding"
                    rbody = gz
                  end
                end
                send(ver, keep, "200 OK", h, rbody, nil, method == "HEAD")
              end
            end
          end
        end
      end
    end
  end
  if not keep then break end
end
