#!/usr/bin/lua
-- lookout's own web server. Serves www/ as static files and /api/x, /api/setup/*, /api/remote/*
-- through api.lua (loaded once, in-process). Two ways to run it:
--
--   tcpsvd <lan ip> 8080 lua httpd.lua          one copy per connection, the socket on stdin/stdout
--                                               (firmware without uhttpd; the tarballs' start.sh)
--   lua httpd.lua --daemon <addr:port> ...      one process for every connection (the OpenWrt
--                                               package's init script, as the unprivileged web user)
--
-- The daemon is a poll loop over non-blocking sockets: every connection is a coroutine that
-- yields while it waits for bytes, for room to write or for time to pass. The request parser, the
-- limits and the answers are the same code in both modes. In the daemon:
--   * static files, the state document, its delta and the event stream are answered in-process
--     (no fork; api.lua, the stamped pages and the file cache stay loaded);
--   * every other API request (a POST, a wait for the collector, setup, remote access, a capture
--     download) goes to a short-lived child that answers with blocking I/O and exits, so a slow
--     handler never holds up another connection. At most MAX_CHILDREN at once (503 beyond);
--   * a wrong key's 1 s delay and the wait for a fresh state document are cooperative sleeps.
-- Some vendor firmware ships a patched mini_httpd (vendor routes, referer checks, forced
-- CSP), so lookout doesn't use it. A standalone helper: it talks to the socket with nixio
-- directly (the sys.lua rule covers lookoutd.lua, api.lua and lib/lookout/).
local nixio = require "nixio"
local fs = require "nixio.fs"
local sbyte, sfind, ssub, smatch, sgsub, sgmatch, slower, schar =
  string.byte, string.find, string.sub, string.match, string.gsub, string.gmatch, string.lower, string.char
local tconcat = table.concat
local io_open = io.open
local os_date, os_getenv, os_exit = os.date, os.getenv, os.exit
local mceil, mfloor = math.ceil, math.floor
local tonumber, tostring, pairs, pcall, type, unpack = tonumber, tostring, pairs, pcall, type, unpack
local co_create, co_resume, co_yield, co_status = coroutine.create, coroutine.resume, coroutine.yield, coroutine.status

local ARGV = arg or {}
local DAEMON = ARGV[1] == "--daemon"
local BASE = os_getenv("LOOKOUT_BASE") or (smatch(debug.getinfo(1, "S").source, "^@(.*)/httpd%.lua$")) or "."
local WWW = os_getenv("LOOKOUT_WWW") or (BASE .. "/www")
local CONF_PATH = BASE .. "/lookout.conf"
local UCI_PATH = "/etc/config/lookout"
local TCPREMOTEIP = os_getenv("TCPREMOTEIP")
package.path = BASE .. "/lib/?.lua;" .. package.path
-- The daemon stays loaded: drop the debug metadata of every module it loads (lib/lookout/strip.lua).
if DAEMON then pcall(function() require("lookout.strip").install() end) end
local EDGE = require "lookout.edge"

-- The request is read from the socket with limits, so a slow or endless client cannot hold a
-- connection (or, behind tcpsvd, a root process on vendor firmware) for long: HEAD_S for the
-- request line and headers together, MAX_LINE bytes per line, MAX_HEADERS lines, and BODY_S of
-- silence while a body is read or an answer is written.
local HEAD_S = tonumber(os_getenv("LOOKOUT_HTTPD_HEAD_S") or "") or 10
local KEEP_S = tonumber(os_getenv("LOOKOUT_HTTPD_KEEP_S") or "") or 15
local BODY_S = 10
local MAX_LINE, MAX_HEADERS = 8192, 60
local MAX_REQS = DAEMON and 256 or 64
local PIN, POUT = nixio.poll_flags("in"), nixio.poll_flags("out")
local EINTR = nixio.const and nixio.const.EINTR
local EAGAIN = nixio.const and nixio.const.EAGAIN
local EWOULDBLOCK = nixio.const and nixio.const.EWOULDBLOCK

-- CUR: the connection whose code is running (the daemon's loop sets it before it resumes one).
-- NOW: the loop's clock, read once per pass; nil outside the loop (tcpsvd mode, a child).
local CUR, NOW
local last_mono = 0
local function clock()
  if NOW then return NOW end
  local f = io_open("/proc/uptime", "r")
  if f then
    local s = f:read("*l"); f:close()
    local n = s and tonumber(smatch(s, "^(%d+%.?%d*)"))
    if n then last_mono = n; return n end
  end
  if last_mono > 0 then return last_mono end
  local s, us = nixio.gettimeofday(); return s + us / 1e6
end

-- wait up to ms for any of pfds (nixio.poll entries): true (ready), false (time is up), nil (error).
-- A connection of the daemon yields to the loop; anything else blocks in poll.
local function wait(C, pfds, ms)
  if ms <= 0 then return false end
  if C.co then return co_yield(pfds, ms) end
  while true do
    local r, errno = nixio.poll(pfds, mceil(ms))
    if r == false or r == 0 then return false end
    if r then return true end
    if errno ~= EINTR then return nil end
  end
end
local function nap(s)
  local C = CUR
  if C and C.co then co_yield(nil, s * 1000); return end
  nixio.nanosleep(mfloor(s), mfloor((s % 1) * 1e9))
end
-- pcall that lets fn yield to the loop (Lua 5.1 cannot yield across pcall): fn runs in a
-- coroutine of its own, and what it yields is handed up and answered back down
local function pcall_co(fn, ...)
  local co = co_create(fn)
  local r = { co_resume(co, ...) }
  while true do
    if not r[1] then return false, r[2] end
    if co_status(co) == "dead" then return unpack(r) end
    r = { co_resume(co, co_yield(r[2], r[3])) }
  end
end

local function new_conn(rfd, wfd, addr)
  return { rfd = rfd, wfd = wfd, addr = addr, buf = "", bpos = 1,
           pin = { { fd = rfd, events = PIN, revents = 0 } }, pout = { { fd = wfd, events = POUT, revents = 0 } } }
end

local function send_all(C, data)
  local len = #data
  if len == 0 then return true end
  local pos, out = 1, C.wfd
  while pos <= len do
    local chunk = (pos == 1) and data or ssub(data, pos, pos + 65535)
    local n, err = out:write(chunk)
    if n and n > 0 then
      pos = pos + n
    elseif err == EINTR then
      -- retry
    elseif err == EAGAIN or err == EWOULDBLOCK then
      if not wait(C, C.pout, BODY_S * 1000) then return false end
    else
      return false
    end
  end
  return true
end

-- more bytes within ms; nil and "late" when none came in that time, nil when the client is gone
local function fill(C, ms)
  if ms <= 0 then return nil, "late" end
  -- rounded up: a poll that ends a fraction of a millisecond before the deadline looked like a
  -- client that had left, and the answer was no 408 at all
  local r = wait(C, C.pin, ms)
  if r == false then return nil, "late" end
  if not r then return nil end
  local d, errno = C.rfd:read(8192)
  if not d then
    -- a non-blocking socket that had nothing after all: the caller asks again
    if errno == EAGAIN or errno == EWOULDBLOCK or errno == EINTR then return true end
    return nil
  end
  if d == "" then return nil end
  local buf, bpos = C.buf, C.bpos
  if bpos > #buf then
    C.buf, C.bpos = d, 1
  elseif bpos > 1 then
    C.buf, C.bpos = ssub(buf, bpos) .. d, 1
  elseif buf == "" then
    C.buf = d
  else
    C.buf = buf .. d
  end
  return true
end

-- one line of the head without its line end; nil and 408 | 414 | 431 | "gone"
local function line(C, too_long)
  while true do
    local buf, bpos = C.buf, C.bpos
    local i = sfind(buf, "\n", bpos, true)
    if i then
      if i - bpos > MAX_LINE then return nil, too_long end
      local le = (i > bpos and sbyte(buf, i - 1) == 13) and (i - 2) or (i - 1)
      local l = ssub(buf, bpos, le)
      bpos = i + 1
      if bpos > #buf then C.buf, C.bpos = "", 1 else C.bpos = bpos end
      return l
    end
    if #buf - bpos + 1 > MAX_LINE then return nil, too_long end
    if not C.head_deadline then C.head_deadline = clock() + HEAD_S end
    local left = (C.head_deadline - clock()) * 1000
    if left <= 0 then return nil, "408" end
    local ok, why = fill(C, left)
    if not ok then return nil, (why == "late" or clock() >= C.head_deadline) and "408" or "gone" end
  end
end
local function body_read(C, n)
  local deadline
  while #C.buf - C.bpos + 1 < n do
    if not deadline then deadline = clock() + BODY_S end
    local left = (deadline - clock()) * 1000
    if left <= 0 or not fill(C, left) then C.short_body = true; break end
  end
  local buf, bpos = C.buf, C.bpos
  local d = ssub(buf, bpos, bpos + n - 1)
  bpos = bpos + n
  if bpos > #buf then C.buf, C.bpos = "", 1 else C.bpos = bpos end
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
local function send(C, ver, keep, code, hdrs, body, cookies, head_only)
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
    return send_all(C, head)
  elseif #body > 8192 then
    -- avoid allocating a fresh concatenated header+body string for large assets
    return send_all(C, head) and send_all(C, body)
  end
  -- single write avoids Nagle / delayed-ACK stalls on small responses
  return send_all(C, head .. body)
end
local TEXT = { ["Content-Type"] = "text/plain" }
local JSON = { ["Content-Type"] = "application/json" }

-- client IPv4 address: the daemon has it from accept(). This busybox tcpsvd sets no env, so there
-- find our socket's inode in /proc/net/tcp. The kernel prints the address as one 32-bit word in
-- the CPU's byte order: reversed on little-endian ARM, x86 and mipsel, as it is on big-endian MIPS
-- (ath79); EDGE.ip4_hex reads both.
local function peer(C)
  if C.addr ~= nil then return C.addr or nil end
  C.addr = false
  local l = fs.readlink("/proc/self/fd/0") or ""; local ino = smatch(l, "^socket:%[(%d+)%]"); if not ino then return nil end
  local f = io_open("/proc/net/tcp"); if not f then return nil end
  for ln in f:lines() do
    local rem, i = smatch(ln, "^%s*%d+:%s+%x+:%x+%s+(%x+):%x+%s+%x+%s+%S+%s+%S+%s+%S+%s+%S+%s+%S+%s+(%d+)")
    if i == ino and rem then f:close()
      C.addr = EDGE.ip4_hex(rem, EDGE.LE)
      return C.addr
    end
  end
  f:close()
end

local TYPES = { html = "text/html; charset=utf-8", js = "text/javascript; charset=utf-8", css = "text/css; charset=utf-8",
                svg = "image/svg+xml", png = "image/png", ico = "image/x-icon", json = "application/json", woff2 = "font/woff2" }
local GZ_EXT = { html = true, js = true, css = true, svg = true, json = true }
local WANTS_ADDR = { state = true, wifi = true, hello = true, feed = true, events = true }
-- GET /api/x ops the daemon answers itself. Each only reads files the collector wrote and never
-- waits in a way that would hold the loop (state's waits are cooperative; see api.lua). Any other
-- op, any POST, and the setup and remote routes go to a child.
local INPROC = { state = true, events = true, doctor = true, day = true, ins = true, ins_archive = true,
                 device_icons = true, hello = true, result = true, feed = true }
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

-- Bounded static file cache (raw body, stamped HTML, pre-compressed .gz, and lazy gzip): for one
-- connection behind tcpsvd, for the life of the daemon. Keyed by path (or path..".gz") and
-- validated against (mtime, size) on every request; HTML entries also validate referenced asset
-- mtimes on every request so asset edits are reflected immediately.
-- On <= 128 MB routers, shrink the cache budget and refuse large entries to keep httpd RSS small.
local LOW_MEM = proc_low_mem()
local MAX_CACHE = LOW_MEM and 8 or 16
local MAX_CACHE_BYTES = LOW_MEM and 131072 or 524288
local MAX_CACHE_ENTRY = LOW_MEM and 65536 or 524288
local scache, scache_n, scache_bytes = {}, 0, 0
-- the daemon's limits: connections (in all, per client), children, event streams
local MAX_CONN = tonumber(os_getenv("LOOKOUT_HTTPD_MAX_CONN") or "") or (LOW_MEM and 24 or 48)
local MAX_PER_IP = tonumber(os_getenv("LOOKOUT_HTTPD_MAX_PER_IP") or "") or 12
local MAX_CHILDREN = tonumber(os_getenv("LOOKOUT_HTTPD_MAX_CHILDREN") or "") or (LOW_MEM and 4 or 8)
local MAX_STREAMS = tonumber(os_getenv("LOOKOUT_HTTPD_MAX_STREAMS") or "") or (LOW_MEM and 4 or 8)
local CHILD_MAX_S = 120
local LOOPBACK = { ["127.0.0.1"] = true, ["::1"] = true, ["::ffff:127.0.0.1"] = true }

local mem_synced
local function sync_mem_bounds()
  if mem_synced then return end
  local m = package.loaded["lookout.sys"]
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

-- api.lua as a module, loaded again when the settings it read at load time changed: the settings
-- file (lookout.conf or UCI) or the collector's copy of them (<run>/config.json, rewritten when
-- the collector starts). The daemon looks at most once a second.
local api_handle, api_sig, api_run, api_checked
local function sig_of(p)
  local st = fs.stat(p)
  return st and (st.mtime .. "-" .. st.size .. "-" .. (st.ino or 0)) or "0"
end
local function get_api()
  local now = NOW
  if api_handle and now and api_checked and now >= api_checked and now - api_checked < 1 then return true, api_handle end
  local sig = sig_of(CONF_PATH) .. "/" .. sig_of(UCI_PATH) .. "/" .. (api_run and sig_of(api_run .. "/config.json") or "")
  api_checked = now
  if api_handle and api_sig == sig then return true, api_handle end
  local ok, h, info = pcall(function() return assert(loadfile(BASE .. "/api.lua"))("module", { sleep = nap, stream = DAEMON }) end)
  if ok and type(h) == "function" then
    local run = type(info) == "table" and info.run or nil
    if run ~= api_run then
      api_run = run
      sig = sig_of(CONF_PATH) .. "/" .. sig_of(UCI_PATH) .. "/" .. (api_run and sig_of(api_run .. "/config.json") or "")
    end
    api_handle, api_sig = h, sig
    sync_mem_bounds()
    return true, h
  end
  if not ok then io.stderr:write("lookout httpd: api: " .. tostring(h) .. "\n") end
  return false
end

-- srv: the daemon's sockets and children (nil behind tcpsvd)
local srv

-- A helper program's output (gzip -1, gzip -dc, md5sum), with data on its stdin when given;
-- the wait for it is like any other I/O, so the daemon serves other connections meanwhile.
local BINS = {}
local function find_bin(name)
  local b = BINS[name]
  if b ~= nil then return b or nil end
  b = false
  local dirs = { "/bin/", "/usr/bin/" }
  for i = 1, #dirs do
    if fs.access(dirs[i] .. name, "x") then b = dirs[i] .. name; break end
  end
  BINS[name] = b
  return b or nil
end
local function run_prog(C, name, args, data)
  local bin = find_bin(name)
  if not bin then return nil end
  local r1, w1
  if data then
    r1, w1 = nixio.pipe()
    if not r1 then return nil end
  end
  local r2, w2 = nixio.pipe()
  if not r2 then
    if r1 then r1:close(); w1:close() end
    return nil
  end
  local pid = nixio.fork()
  if not pid or pid < 0 then
    if r1 then r1:close(); w1:close() end
    r2:close(); w2:close()
    return nil
  end
  if pid == 0 then
    if w1 then w1:close() end
    r2:close()
    local dn = nixio.open("/dev/null", "r+")
    nixio.dup(r1 or dn, nixio.stdin); nixio.dup(w2, nixio.stdout)
    if r1 then r1:close() end
    w2:close()
    if dn then nixio.dup(dn, nixio.stderr); dn:close() end
    if srv then srv.release(nil) end
    nixio.exec(bin, unpack(args))
    os_exit(127)
  end
  if r1 then r1:close() end
  w2:close()
  if w1 then w1:setblocking(false) end
  r2:setblocking(false)
  local pos, len, out, on = 1, data and #data or 0, {}, 0
  local deadline = clock() + 5
  local ok = true
  local pw, pr = { fd = w1, events = POUT }, { fd = r2, events = PIN }
  while w1 or r2 do
    local left = (deadline - clock()) * 1000
    if left <= 0 then ok = false; break end
    local pfds = (w1 and r2) and { pw, pr } or { w1 and pw or pr }
    pw.revents, pr.revents = 0, 0
    local r = wait(C, pfds, left < 500 and left or 500)
    if r == nil then ok = false; break end
    if r then
      if w1 and pw.revents ~= 0 then
        local n, err = w1:write(ssub(data, pos, pos + 16383))
        if n and n > 0 then
          pos = pos + n
          if pos > len then w1:close(); w1 = nil end
        elseif err ~= EAGAIN and err ~= EINTR then
          ok = false; w1:close(); w1 = nil
        end
      end
      if r2 and pr.revents ~= 0 then
        local c, err = r2:read(16384)
        if c and #c > 0 then on = on + 1; out[on] = c
        elseif c == "" or (err ~= EAGAIN and err ~= EINTR) then
          r2:close(); r2 = nil
        end
      end
    end
  end
  if w1 then ok = false; w1:close() end
  if r2 then ok = false; r2:close() end
  if not ok then pcall(nixio.kill, pid, nixio.const.SIGKILL) end
  local _, st, code = nixio.waitpid(pid)
  if not ok or st ~= "exited" or code ~= 0 then return nil end
  return tconcat(out)
end
local function gzip_bytes(C, body)
  if #body < 64 then return nil end
  local gz = run_prog(C, "gzip", { "-1" }, body)
  if not gz or #gz == 0 or #gz >= #body then return nil end
  return gz
end
local function gzip_cur(body) return gzip_bytes(CUR, body) end
local function gunzip_bytes(C, gz)
  local plain = run_prog(C, "gzip", { "-dc" }, gz)
  return (plain and #plain > 0) and plain or nil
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
  -- only an entry the cache still holds: a wait (the compressor) may have emptied it meanwhile
  if scache[entry.key] == entry and gzb <= MAX_CACHE_ENTRY and scache_bytes + gzb <= MAX_CACHE_BYTES then
    entry.gz = gz
    entry.bytes = (entry.bytes or 0) + gzb
    scache_bytes = scache_bytes + gzb
  end
end

local function read_file(p)
  local f = io_open(p, "rb")
  if not f then return nil end
  local d = f:read("*a"); f:close()
  return d
end

-- a file in www/, or only its pre-compressed copy (<file>.gz, for the types a browser takes
-- compressed): the package ships its larger scripts and stylesheets that way to save flash
local function stat_asset(full, ext)
  local st = fs.stat(full)
  if st and st.type == "reg" then return st, false end
  if GZ_EXT[ext] then
    local g = fs.stat(full .. ".gz")
    if g and g.type == "reg" and g.size > 0 then return g, true end
  end
  return nil
end

-- The version a page asks its scripts and stylesheets by (?v=<version>); an address with the
-- right version is answered as one that never changes. Behind tcpsvd the version is the file's
-- time: a new process per connection, and an install by copy or tar gives every file a new time.
-- The daemon uses the content instead. A package's files can carry the same time in two releases
-- (the build takes every file's time from the source's date), and a script kept "forever" under
-- its time would then outlive an upgrade. One md5sum run for a page's files, remembered until a
-- file changes (time, size or inode); the daemon itself starts again on an upgrade.
local VER, VER_N = {}, 0
-- a script or stylesheet of www/ by name: its path (the file, or only its .gz) and stat
local function asset_file(file)
  local p = WWW .. "/" .. file
  local st = fs.stat(p)
  if not (st and st.type == "reg") then
    p = p .. ".gz"; st = fs.stat(p)
    if not (st and st.type == "reg") then return nil end
  end
  return p, st
end
local function asset_sig(file)
  local p, st = asset_file(file)
  if not p then return false end
  return st.mtime .. "-" .. st.size .. "-" .. (st.ino or 0), p, st
end
local function ver_of(file, st)
  if not DAEMON then return tostring(st.mtime) end
  local e = VER[file]
  if e and e.mt == st.mtime and e.sz == st.size and e.ino == st.ino then return e.v end
  return nil
end
local function learn_versions(C, need)
  local args = {}
  for i = 1, #need do args[i] = need[i].p end
  local out = run_prog(C, "md5sum", args) or ""
  local sums = {}
  for hex, path in sgmatch(out, "(%x+)%s+%*?([^\n]+)\n") do sums[path] = hex end
  for i = 1, #need do
    local nd = need[i]
    local st, hex = nd.st, sums[nd.p]
    -- no md5sum here: every part of the file's identity, so a replaced file still gets a new address
    local v = (hex and #hex >= 8) and ssub(hex, 1, 8) or (st.mtime .. "-" .. st.size .. "-" .. (st.ino or 0))
    if not VER[nd.file] then
      if VER_N >= 64 then VER, VER_N = {}, 0 end
      VER_N = VER_N + 1
    end
    VER[nd.file] = { mt = st.mtime, sz = st.size, ino = st.ino, v = v }
    nd.v = v
  end
end

-- every local script and stylesheet a page names gets ?v=<version> in place of what the build
-- wrote; a name with no file keeps what it had
local function stamp_html(C, raw)
  local assets, ver, need = {}, {}, nil
  local function note(file)
    if ver[file] ~= nil then return end
    local sig, p, st = asset_sig(file)
    assets[#assets + 1] = { file = file, sig = sig }
    if not sig then ver[file] = false; return end
    local v = ver_of(file, st)
    if v then ver[file] = v; return end
    ver[file] = false
    need = need or {}
    need[#need + 1] = { file = file, p = p, st = st }
  end
  for file in sgmatch(raw, 'src="([%w%-_]+%.js)[^"]*"') do note(file) end
  for file in sgmatch(raw, 'href="([%w%-_]+%.css)[^"]*"') do note(file) end
  if need then
    learn_versions(C, need)
    for i = 1, #need do ver[need[i].file] = need[i].v end
  end
  local rbody = sgsub(raw, '(src="([%w%-_]+%.js)[^"]*")', function(all, file)
    local v = ver[file]
    return v and ('src="' .. file .. "?v=" .. v .. '"') or all
  end)
  rbody = sgsub(rbody, '(href="([%w%-_]+%.css)[^"]*")', function(all, file)
    local v = ver[file]
    return v and ('href="' .. file .. "?v=" .. v .. '"') or all
  end)
  return rbody, assets
end

local function pct_decode(h) return schar(tonumber(h, 16)) end
local function not_found(C, R)
  return send(C, R.ver, R.keep, "404 Not Found", TEXT, "not found", nil, R.method == "HEAD")
end

local function static_html(C, R, path, full_path, st, gz_only)
  local hdr = R.hdr
  local e = scache[path]
  local hit = e and e.is_html and e.mtime == st.mtime and e.size == st.size and e.ino == st.ino
  if hit then
    local assets = e.assets
    for i = 1, #assets do
      local a = assets[i]
      if (asset_sig(a.file)) ~= a.sig then hit = false; break end
    end
  end
  local rbody
  if hit then
    rbody = e.body
  else
    local raw = read_file(gz_only and (full_path .. ".gz") or full_path)
    if raw and gz_only then raw = gunzip_bytes(C, raw) end
    e = nil
    if raw then
      local assets
      rbody, assets = stamp_html(C, raw)
      e = { key = path, is_html = true, mtime = st.mtime, size = st.size, ino = st.ino, body = rbody, assets = assets }
      if not cache_put(path, e, #rbody) then e = nil end
    end
  end
  if not rbody then return not_found(C, R) end
  local h = { ["Content-Type"] = TYPES.html, ["Cache-Control"] = "no-store" }
  if #rbody >= EDGE.GZIP_MIN and wants_gzip(hdr) then
    local gz = e and e.gz
    if gz == nil then
      gz = gzip_bytes(C, rbody) or false
      if e then cache_attach_gz(e, gz) end
    end
    if gz then
      h["Content-Encoding"] = "gzip"
      h["Vary"] = "Accept-Encoding"
      rbody = gz
    end
  end
  return send(C, R.ver, R.keep, "200 OK", h, rbody, nil, R.method == "HEAD")
end

-- the bytes of <path>.gz, from the cache or the file
local function gz_body_of(path, gz_full, gz_st)
  local gz_key = path .. ".gz"
  local ge = scache[gz_key]
  if ge and not ge.is_html and ge.mtime == gz_st.mtime and ge.size == gz_st.size and ge.ino == gz_st.ino and ge.body then return ge.body end
  local body = read_file(gz_full)
  if body and #body > 0 then
    cache_put(gz_key, { key = gz_key, is_html = false, mtime = gz_st.mtime, size = gz_st.size, ino = gz_st.ino, body = body }, #body)
    return body
  end
  return nil
end

local function static_file(C, R, path, full_path, st, gz_only, ext)
  local hdr, ver, keep, head_only = R.hdr, R.ver, R.keep, R.method == "HEAD"
  local e = scache[path]
  local hit = e and not e.is_html and e.mtime == st.mtime and e.size == st.size and e.ino == st.ino
  local lm = hit and e.lm or os_date("!%a, %d %b %Y %H:%M:%S GMT", st.mtime)
  local etag = hit and e.etag or ('"' .. st.mtime .. '-' .. st.size .. '-' .. (st.ino or 0) .. '"')
  -- Caches in between (a CDN's browser cache setting) can override "no-cache" and keep old scripts
  -- for hours. So a page is never cached, and it asks for each script and stylesheet by a version
  -- (see VER): a changed file gets a new address, and a versioned address never changes.
  local query = R.query
  local version = (query ~= "" and ssub(query, 1, 2) == "v=") and ver_of(ssub(path, 2), st) or nil
  local h = {
    ["Content-Type"] = TYPES[ext] or "application/octet-stream",
    ["Last-Modified"] = lm,
    ["ETag"] = etag,
    ["Cache-Control"] = (version and query == "v=" .. version) and "public, max-age=31536000, immutable" or "no-cache",
  }
  -- If-None-Match decides when it is sent; If-Modified-Since only without it (RFC 9110 13.1.3)
  local inm = hdr["if-none-match"]
  local same
  if inm then same = (inm == etag or sgsub(sgsub(inm, "^%s*W/", ""), "^%s*(.-)%s*$", "%1") == etag)
  else same = (hdr["if-modified-since"] == lm) end
  if same then
    return send(C, ver, keep, "304 Not Modified", h, "")
  end
  local use_gz = GZ_EXT[ext] and wants_gzip(hdr)
  if gz_only then
    -- Only the compressed copy is on flash: sent as it is to a browser (every one takes gzip),
    -- unpacked for a client that does not. Without a gzip program to unpack with, the compressed
    -- bytes go out marked as such: a client that sent no Accept-Encoding accepts any coding.
    h["Vary"] = "Accept-Encoding"
    local gz_body = gz_body_of(path, full_path .. ".gz", st)
    if not gz_body then return not_found(C, R) end
    if not use_gz then
      local plain = hit and e.body or nil
      if not plain then
        plain = gunzip_bytes(C, gz_body)
        if plain then cache_put(path, { key = path, is_html = false, mtime = st.mtime, size = st.size, ino = st.ino, lm = lm, etag = etag, body = plain }, #plain) end
      end
      if plain then return send(C, ver, keep, "200 OK", h, plain, nil, head_only) end
    end
    h["Content-Encoding"] = "gzip"
    return send(C, ver, keep, "200 OK", h, gz_body, nil, head_only)
  end
  -- Pre-compressed .gz beside the file: serve it directly without forking gzip
  if use_gz then
    local gz_full = full_path .. ".gz"
    local gz_st = fs.stat(gz_full)
    if gz_st and gz_st.type == "reg" and gz_st.mtime >= st.mtime and gz_st.size > 0 then
      local gz_body = gz_body_of(path, gz_full, gz_st)
      if gz_body then
        h["Content-Encoding"] = "gzip"
        h["Vary"] = "Accept-Encoding"
        return send(C, ver, keep, "200 OK", h, gz_body, nil, head_only)
      end
    end
  end
  local rbody
  if hit and e.body then
    rbody = e.body
  else
    rbody = read_file(full_path)
    e = nil
    if rbody then
      e = { key = path, is_html = false, mtime = st.mtime, size = st.size, ino = st.ino, lm = lm, etag = etag, body = rbody }
      if not cache_put(path, e, #rbody) then e = nil end
    end
  end
  if not rbody then return not_found(C, R) end
  if use_gz and #rbody >= EDGE.GZIP_MIN then
    local gz = e and e.gz
    if gz == nil then
      gz = gzip_bytes(C, rbody) or false
      if e then cache_attach_gz(e, gz) end
    end
    if gz then
      h["Content-Encoding"] = "gzip"
      h["Vary"] = "Accept-Encoding"
      rbody = gz
    end
  end
  return send(C, ver, keep, "200 OK", h, rbody, nil, head_only)
end

local function static(C, R)
  local path = R.path
  if path == "/" then path = "/index.html" end
  if sfind(path, "%", 1, true) then path = sgsub(path, "%%(%x%x)", pct_decode) end
  if sfind(path, "..", 1, true) or not smatch(path, "^/[%w%-%._/]+$") then return not_found(C, R) end
  local full_path = WWW .. path
  local ext = smatch(path, "%.(%w+)$") or ""
  local st, gz_only = stat_asset(full_path, ext)
  -- a page address (/devices, /settings: router/www/app.js SLUG) is the dashboard, which reads the page
  -- from the address; like uhttpd's -E /index.html (packaging/values.conf), but only for names without a dot
  -- (nothing under /api/ is a page: an address there that is no API route is not found)
  if not st and not sfind(path, ".", 1, true) and ssub(path, 1, 5) ~= "/api/" then
    path = "/index.html"; full_path = WWW .. path; ext = "html"
    st, gz_only = stat_asset(full_path, ext)
  end
  if not st then return not_found(C, R) end
  -- Every *.html is stamped, like packaging/stage.sh at build time; its content versions are replaced here.
  if ext == "html" then return static_html(C, R, path, full_path, st, gz_only) end
  return static_file(C, R, path, full_path, st, gz_only, ext)
end

-- hand the rest of this request to a child, which answers with blocking I/O and exits.
-- -> 0 in the child, its pid in the daemon, nil when there are too many or fork failed
local function fork_child(C)
  -- (children that already left still count until they are collected: collect them before refusing,
  -- so a quick run of requests is not turned away by ones that are long answered)
  if srv.nchildren >= MAX_CHILDREN then srv.reap() end
  if srv.nchildren >= MAX_CHILDREN then return nil end
  local pid = nixio.fork()
  if not pid or pid < 0 then return nil end
  if pid == 0 then
    NOW = nil
    C.co, C.child = nil, true
    srv.release(C)
    return 0
  end
  srv.children[pid] = clock()
  srv.nchildren = srv.nchildren + 1
  C.handed = true
  return pid
end

-- server-sent events: the head, then whatever the handler's stream function emits until it ends
-- or the client is gone
local function stream(C, R, res)
  if not C.co or srv.nstreams >= MAX_STREAMS then
    return send(C, R.ver, false, "503 Service Unavailable", { ["Content-Type"] = "application/json", ["Retry-After"] = "5" }, '{"error":"busy"}')
  end
  local h = { "HTTP/" .. R.ver .. " 200 OK", "Content-Type: text/event-stream", "Cache-Control: no-store", "Connection: close",
              "X-Accel-Buffering: no", EDGE_BLOCK }
  if not send_all(C, tconcat(h, "\r\n") .. "\r\n\r\n") then return end
  srv.nstreams = srv.nstreams + 1
  C.streaming = true
  local gone = false
  -- The stream's waits watch the socket: the client has nothing more to say, so bytes from it
  -- are dropped and its end is the end of the stream (false tells the handler to stop).
  local function pause(s)
    if gone then return false end
    if wait(C, C.pin, s * 1000) then
      local d, errno = C.rfd:read(1024)
      if d == "" or (not d and errno ~= EAGAIN and errno ~= EWOULDBLOCK and errno ~= EINTR) then gone = true; return false end
    end
  end
  local ok, err = pcall_co(res.stream, function(data) return not gone and send_all(C, data) end, pause)
  if not ok then io.stderr:write("lookout httpd: stream: " .. tostring(err) .. "\n") end
end

local function api(C, R, route, name)
  local hdr, ver, method, query = R.hdr, R.ver, R.method, R.query
  local keep = R.keep
  -- The op is the query's op= value exactly, as api.lua reads it: "op=hello&x=op=state" is hello.
  local api_op = (query ~= "" and smatch("&" .. query, "&op=([^&]*)")) or nil
  local clen = R.clen
  if method == "POST" and (clen > EDGE.MAX_BODY or hdr["transfer-encoding"]) then keep = false end
  -- the body first (bounded, and by this connection: a child is not kept waiting for it)
  local body
  if method == "POST" and clen > 0 and clen <= EDGE.MAX_BODY then
    body = body_read(C, clen)
    if C.short_body then send(C, ver, false, "400 Bad Request", TEXT, "bad request"); return false end
  end
  local okl, handle = get_api()
  if not okl then send(C, ver, false, "500 Internal Server Error", JSON, '{"error":"server"}'); return false end
  if C.co and not (route == "x" and method == "GET" and INPROC[api_op or "state"] and not (query ~= "" and sfind("&" .. query, "&v=", 1, true))) then
    local pid = fork_child(C)
    if not pid then
      send(C, ver, false, "503 Service Unavailable", { ["Content-Type"] = "application/json", ["Retry-After"] = "1" }, '{"error":"busy"}')
      return false
    end
    if pid > 0 then return false end
    keep = false
  end
  -- The caller's address: the daemon knows it. Behind tcpsvd it is looked up (a walk of
  -- /proc/net/tcp) only for the ops that use it: the dashboard's own (state, wifi), hello
  -- (answered only to a caller on the LAN) and feed.
  local addr = TCPREMOTEIP
  if not addr then
    if srv then addr = C.addr or nil
    elseif route == "x" and (WANTS_ADDR[api_op] or query == "") then addr = peer(C) end
  end
  local env = { SCRIPT_NAME = route == "setup" and "/api/setup" or route == "remote" and "/api/remote" or "/api/x", PATH_INFO = name and ("/" .. name) or nil,
                REMOTE_ADDR = addr, QUERY_STRING = query, HTTP_COOKIE = hdr.cookie, REQUEST_METHOD = method, CONTENT_LENGTH = R.cl_hdr,
                HTTP_X_LOOKOUT = hdr["x-lookout"], HTTP_AUTHORIZATION = hdr.authorization, HTTP_X_FORWARDED_PROTO = hdr["x-forwarded-proto"], CONTENT_TYPE = hdr["content-type"], HTTP_ORIGIN = hdr.origin,
                HTTP_HOST = hdr.host, HTTP_ACCEPT_ENCODING = hdr["accept-encoding"], HTTP_IF_NONE_MATCH = hdr["if-none-match"] }
  local req = EDGE.request(function(k) return env[k] end, function() return body end)
  local okc, res
  if C.co then okc, res = pcall_co(handle, req) else okc, res = pcall(handle, req) end
  if not okc or type(res) ~= "table" then
    if not okc then io.stderr:write("lookout httpd: " .. tostring(res) .. "\n") end
    send(C, ver, false, "500 Internal Server Error", JSON, '{"error":"server"}')
    return false
  end
  if res.stream then stream(C, R, res); return false end
  local status, hs, cookies, rbody = EDGE.parts(res, req, gzip_cur)
  return send(C, ver, keep, status, hs, rbody, cookies, method == "HEAD") and keep
end

-- one connection: requests until the client closes, asks to, idles for KEEP_S or reaches MAX_REQS
local function serve(C)
  local reqn = 0
  while reqn < MAX_REQS do
    reqn = reqn + 1
    C.short_body = false
    if reqn > 1 then
      -- wait for next pipelined/keep-alive request; idle timeout closes cleanly without a 408
      while C.bpos > #C.buf do
        if not fill(C, KEEP_S * 1000) then return end
      end
    end
    C.head_deadline = nil
    local first, why = line(C, "414")
    if not first then
      if reqn == 1 and REFUSE[why] then send(C, "1.0", false, REFUSE[why], TEXT, "") end
      return
    end
    local method, target, ver = smatch(first, "^(%u+) (%S+) HTTP/(%d%.%d)$")
    if not method then send(C, "1.0", false, "400 Bad Request", TEXT, "bad request"); return end
    local hdr, n, hbytes = {}, 0, 0
    local bad_hdr
    while true do
      local l, w = line(C, "431")
      if not l then bad_hdr = w; break end
      if l == "" then break end
      n = n + 1; hbytes = hbytes + #l + 2
      if n > MAX_HEADERS or hbytes > 16384 then bad_hdr = "431"; break end
      local k, v = smatch(l, "^([^:%s]+):%s*(.-)$")
      if not k or not EDGE.add_header(hdr, k, v) then bad_hdr = "400"; break end
    end
    if bad_hdr then
      if bad_hdr == "400" then send(C, ver, false, "400 Bad Request", TEXT, "bad request")
      elseif REFUSE[bad_hdr] then send(C, ver, false, REFUSE[bad_hdr], TEXT, "") end
      return
    end
    if ver == "1.1" and not hdr.host then
      send(C, ver, false, "400 Bad Request", TEXT, "bad request")
      return
    end
    if hdr["transfer-encoding"] then
      if hdr["content-length"] then
        send(C, ver, false, "400 Bad Request", TEXT, "bad request")
      else
        send(C, ver, false, "501 Not Implemented", TEXT, "not implemented")
      end
      return
    end
    local cl_hdr = hdr["content-length"]
    local clen = 0
    if cl_hdr ~= nil then
      if not smatch(cl_hdr, "^%d+$") then
        send(C, ver, false, "400 Bad Request", TEXT, "bad request")
        return
      end
      clen = tonumber(cl_hdr) or 0
    end
    if method ~= "POST" and clen > 0 then
      send(C, ver, false, "400 Bad Request", TEXT, "bad request")
      return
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
    local R = { ver = ver, keep = keep, method = method, path = path, query = query, hdr = hdr, clen = clen, cl_hdr = cl_hdr }

    -- /api/x, the setup wizard's /api/setup/<name> and guided remote access's /api/remote/<name>:
    -- api.lua loaded as a module answers the request (lib/lookout/edge.lua builds it from the same
    -- variables uhttpd gives a CGI program: SCRIPT_NAME and PATH_INFO)
    local route, name
    if ssub(path, 1, 5) == "/api/" then
      if path == "/api/x" then
        route = "x"
      else
        name = smatch(path, "^/api/setup/([%w_]+)/?$")
        if name then
          route = "setup"
        else
          name = smatch(path, "^/api/remote/([%w_]+)$")
          if name then route = "remote" end
        end
      end
    end
    if route then
      if not api(C, R, route, name) then return end
    elseif method ~= "GET" and method ~= "HEAD" then
      send(C, ver, false, "405 Method Not Allowed", { Allow = "GET, HEAD" }, "")
      return
    else
      if not static(C, R) or not keep then return end
    end
  end
end

if not DAEMON then
  -- behind tcpsvd: this one connection, on stdin and stdout
  local C = new_conn(nixio.stdin, nixio.stdout, nil)
  CUR = C
  serve(C)
  return
end

------------------------------------------------------------------ the daemon
-- "a.b.c.d:port" or "[v6]:port", as `lookout _listen` prints them
local function parse_addr(a)
  local host, port = smatch(a, "^%[([%x:%.]+)%]:(%d+)$")
  if host then return "inet6", host, tonumber(port) end
  host, port = smatch(a, "^(%d+%.%d+%.%d+%.%d+):(%d+)$")
  if host then return "inet", host, tonumber(port) end
  return nil
end

local function run_daemon()
  local SIGPIPE = nixio.const.SIGPIPE or 13
  pcall(nixio.signal, SIGPIPE, "ign")   -- a client that left mid-answer is a failed write, not the end of the daemon
  local listeners = {}
  for i = 2, #ARGV do
    local fam, host, port = parse_addr(ARGV[i])
    local s = fam and nixio.socket(fam, "stream")
    if s then
      s:setopt("socket", "reuseaddr", 1)
      if fam == "inet6" then pcall(s.setopt, s, "ipv6", "v6only", 1) end
      if s:bind(host, port) and s:listen(32) then
        s:setblocking(false)
        listeners[#listeners + 1] = { sock = s, pf = { fd = s, events = PIN } }
      else
        io.stderr:write("lookout httpd: cannot listen on " .. ARGV[i] .. "\n")
        s:close()
      end
    else
      io.stderr:write("lookout httpd: not an address: " .. tostring(ARGV[i]) .. "\n")
    end
  end
  if #listeners == 0 then
    io.stderr:write("lookout httpd: nothing to listen on (usage: httpd.lua --daemon <addr:port> ...)\n")
    os_exit(1)
  end

  local tasks, ntasks = {}, 0
  local per_ip = {}
  srv = { children = {}, nchildren = 0, nstreams = 0 }
  -- in a child (or just before a helper program is run): everything but this connection's socket
  function srv.release(keep)
    for i = 1, #listeners do pcall(listeners[i].sock.close, listeners[i].sock) end
    for i = 1, ntasks do
      local c = tasks[i].C
      if c ~= keep then pcall(c.rfd.close, c.rfd) end
    end
  end

  -- children that answered and left; one that outlived CHILD_MAX_S is stopped
  function srv.reap()
    local now = clock()
    for pid, since in pairs(srv.children) do
      local r = nixio.waitpid(pid, "nohang")
      if r ~= false then
        srv.children[pid] = nil
        srv.nchildren = srv.nchildren - 1
      elseif now - since > CHILD_MAX_S then
        pcall(nixio.kill, pid, nixio.const.SIGKILL)
      end
    end
  end

  local function finish(i)
    local t = tasks[i]
    local C = t.C
    pcall(C.rfd.close, C.rfd)   -- (a connection handed to a child: the child holds its own copy)
    if C.streaming then srv.nstreams = srv.nstreams - 1 end
    local ip = C.addr
    if ip then
      local c = (per_ip[ip] or 1) - 1
      per_ip[ip] = c > 0 and c or nil
    end
    tasks[i] = tasks[ntasks]
    tasks[ntasks] = nil
    ntasks = ntasks - 1
  end
  -- run one connection until it waits again; false when it ended
  local function step(i, val)
    local t = tasks[i]
    CUR = t.C
    local ok, pfds, ms = co_resume(t.co, val)
    CUR = nil
    if t.C.child then os_exit(ok and 0 or 1) end   -- a child answered its one request (or failed to)
    if not ok or co_status(t.co) == "dead" then
      if not ok then io.stderr:write("lookout httpd: " .. tostring(pfds) .. "\n") end
      finish(i)
      return false
    end
    t.pfds = pfds
    t.deadline = NOW + (ms or 0) / 1000
    return true
  end

  NOW = nil
  NOW = clock()
  local reaped = NOW
  while true do
    local pfds, n = {}, 0
    -- Nothing to wait for but a new connection: sleep until one comes. (Every wake costs
    -- processor time, about a quarter of a millisecond where it was measured, and a router's web
    -- server is idle most of the day.) A waiting connection's deadline or a child shortens it.
    local timeout = 60000
    local accepting = ntasks < MAX_CONN
    if accepting then
      for i = 1, #listeners do
        local pf = listeners[i].pf
        pf.revents = 0
        n = n + 1; pfds[n] = pf
      end
    end
    for i = 1, ntasks do
      local t = tasks[i]
      local w = t.pfds
      if w then
        for j = 1, #w do
          w[j].revents = 0
          n = n + 1; pfds[n] = w[j]
        end
      end
      local left = (t.deadline - NOW) * 1000
      if left < timeout then timeout = left end
    end
    if srv.nchildren > 0 and timeout > 250 then timeout = 250 end
    if timeout < 0 then timeout = 0 end
    if n > 0 then
      nixio.poll(pfds, mceil(timeout))
    elseif timeout > 0 then
      nixio.nanosleep(mfloor(timeout / 1000), mfloor((timeout % 1000) * 1e6))
    end
    NOW = nil
    NOW = clock()

    if accepting then
      for i = 1, #listeners do
        local L = listeners[i]
        if L.pf.revents ~= 0 then
          for _ = 1, 8 do
            if ntasks >= MAX_CONN then break end
            local c, host = L.sock:accept()
            if not c then break end
            host = type(host) == "string" and host or nil
            -- per client, but not for this router itself: a tunnel or a proxy running here brings
            -- every remote viewer in from 127.0.0.1 (MAX_CONN still holds for those)
            if host and not LOOPBACK[host] and (per_ip[host] or 0) >= MAX_PER_IP then
              c:close()
            else
              c:setblocking(false)
              pcall(c.setopt, c, "tcp", "nodelay", 1)
              if host then per_ip[host] = (per_ip[host] or 0) + 1 end
              local C = new_conn(c, c, host or false)
              C.co = true
              ntasks = ntasks + 1
              tasks[ntasks] = { co = co_create(serve), C = C, deadline = NOW }
              step(ntasks, C)
            end
          end
        end
      end
    end
    -- connections whose wait is over: something to read or write, or their time is up
    local i = ntasks
    while i >= 1 do
      local t = tasks[i]
      if t then
        local w, ready = t.pfds, false
        if w then
          for j = 1, #w do
            if w[j].revents ~= 0 then ready = true; break end
          end
        end
        if ready then step(i, true)
        elseif NOW >= t.deadline then step(i, false) end
      end
      i = i - 1
    end
    if srv.nchildren > 0 and (NOW - reaped >= 0.2 or NOW < reaped) then
      reaped = NOW
      srv.reap()
    end
  end
end

run_daemon()
