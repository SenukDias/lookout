-- sys: the only module that touches the operating system. Nothing else in lookout may
-- require "nixio" or "luci.jsonc", or call io.open, io.popen or os.execute directly (plan
-- section 2). That keeps a later port (ucode, or another Lua backend) to one file, and lets
-- the whole collector run against recorded fixtures (LOOKOUT_REPLAY, see replay.lua).
--
-- Public functions:
--   setup{ own = {NAME = dir}, replay = dir|nil, trace = path|nil, clock = s|nil }   at startup
--   add_own(name, dir)                     another real dir (a data dir outside the base)
--   now() time() date(fmt, t) sleep(s)     clock (frozen and advanced by sleep() in replay)
--   mono()                                 seconds since boot (/proc/uptime): never jumps when NTP sets
--                                          the wall clock, so timeouts and deadlines use it
--   shquote(s)                             s as one POSIX shell word, in single quotes
--   readf(p) writef(p, d) appendf(p, d) open(p, mode) touch(p) exists(p) remove(p) rename(a, b)
--   stat(p) lstat(p) age(p) ls(dir) dirkb(dir) mkdir(dir, ...) statvfs(p)
--   sh(cmd) run(cmd) exec(cmd)            sh appends 2>/dev/null; run does not
--   json.parse json.stringify loadjson(p, default)
--   bit                                    nixio.bit (band bor bxor bnot lshift rshift), for sync/sha256.lua
--   kill(pid, sig) getpid() getuid() kmsg() udp() on_sleep(fn)
--   ubus(obj, method, args) uci_show(config) getenv(k)
--   http(url, opts) -> status, body, headers | nil, err   plain http:// only (AdGuard Home on the
--                                          router, a self-hosted libSQL); never TLS, never a shell,
--                                          so passwords and tokens stay off command lines
--   ask(host, port, text, opts) -> text | nil, err   one bounded exchange with a box that may not
--                                          answer (a connect that times out, a capped read)
--   writes                                 bytes written per data-dir file class (accounting)
--   count_write(p, n)                      add a helper's write (tar snapshot) to the accounting
--   acct_root                              the durable dir whose writes count (default: the data dir;
--                                          store.lua points it at the snapshot dir in ram mode)
--   redirect(from, to)                     write/read files under `from` in `to` instead (store.lua:
--                                          the USB stick holding the data dir is gone); nil `to` clears
local M = { replay = false, writes = {}, written = 0, own = {}, mem_kb = nil, low_mem = false }   -- own: api.lua and cli.lua never call setup()

local jsonc = require "luci.jsonc"
local nixio = require "nixio"
local fs = require "nixio.fs"
local R   -- replay module when active

M.json = { parse = jsonc.parse, stringify = jsonc.stringify }
M.nixio = nil   -- deliberately not exported
M.bit = nixio.bit   -- bit operations (sync/sha256.lua); not OS access

local io_open, io_popen, os_execute = io.open, io.popen, os.execute

function M.getenv(k) return os.getenv(k) end

-- Low-memory router detection (<= 128 MB RAM, or LOOKOUT_LOW_MEM=1 / 0 override).
-- Cached on M.mem_kb and M.low_mem; safe in replay (never touches fixture /proc/meminfo).
function M.detect_mem()
  local mem_kb
  if not M.replay then
    local f = io_open("/proc/meminfo", "r")
    if f then
      local head = f:read(512)
      f:close()
      mem_kb = head and tonumber(head:match("MemTotal:%s*(%d+)") or "") or nil
    end
  end
  M.mem_kb = mem_kb
  local env = os.getenv("LOOKOUT_LOW_MEM")
  if env == "1" then M.low_mem = true
  elseif env == "0" then M.low_mem = false
  else M.low_mem = (not M.replay) and (mem_kb ~= nil and mem_kb > 0 and mem_kb <= 131072) or false end
  return M.low_mem, M.mem_kb
end

-- Bounded last-written cache for writef_if_changed() to skip identical flash writes (live only).
local write_cache, write_cache_n, write_cache_bytes = {}, 0, 0
local WRITE_CACHE_MAX, WRITE_CACHE_BYTES, WRITE_CACHE_TOTAL = 32, 131072, 524288
local function cache_drop(p)
  local prev = write_cache[p]
  if prev ~= nil then
    write_cache[p] = nil
    write_cache_n = write_cache_n - 1
    write_cache_bytes = write_cache_bytes - #prev
  end
end
local function cache_clear() write_cache, write_cache_n, write_cache_bytes = {}, 0, 0 end

local ubus_mod, ubus_conn   -- libubus-lua when installed (false once probed and absent)

-- own = { BASE = dir, RUN = dir }; replay = fixture dir (or LOOKOUT_REPLAY)
function M.setup(o)
  o = o or {}
  if ubus_conn then pcall(ubus_conn.close, ubus_conn) end
  ubus_mod, ubus_conn = nil, nil
  local dir = o.replay or os.getenv("LOOKOUT_REPLAY")
  if dir and dir ~= "" then
    R = require "lookout.replay"
    R.init({ dir = dir, own = o.own or {}, trace = o.trace or os.getenv("LOOKOUT_REPLAY_TRACE"), clock = o.clock,
             hits = o.hits or os.getenv("LOOKOUT_REPLAY_HITS") == "1" })
    M.replay = true
  else
    R, M.replay = nil, false
  end
  M.writes, M.written, M.writes_day = {}, 0, nil
  M.own = o.own or {}
  M.redirect(nil); M.acct_root = nil
  M.detect_mem()
  return M
end
function M.add_own(name, dir)
  M.own[name] = dir
  if R then
    local st = R.state(); st.own[#st.own + 1] = { name = name, path = (dir:gsub("/+$", "")) }
    table.sort(st.own, function(a, b) return #a.path > #b.path end)
  end
end
local function own(p) return not R or R.own(p) end

-- path redirection (store.lua's USB guard): files under REDIR.from live in REDIR.to for now
local REDIR
function M.redirect(from, to)
  cache_clear()
  if not from or not to then REDIR = nil; return end
  REDIR = { from = (from:gsub("/+$", "")), to = (to:gsub("/+$", "")) }
end
function M.redirected() return REDIR and REDIR.from, REDIR and REDIR.to end
local function rd(p)
  if REDIR and type(p) == "string" and (p == REDIR.from or p:sub(1, #REDIR.from + 1) == REDIR.from .. "/") then
    return REDIR.to .. p:sub(#REDIR.from + 1)
  end
  return p
end
M.rd = rd

------------------------------------------------------------------ clock
function M.now()
  if R then return R.now() end
  local s, us = nixio.gettimeofday(); return s + us / 1e6
end
function M.time() if R then return R.time() end; return os.time() end
-- monotonic seconds (since boot) for deadlines: a router without a clock battery boots in 1970
-- and NTP moves the wall clock by decades, which would end a now()-based wait at once or never.
-- Once /proc/uptime has succeeded, a transient read error holds the last reading instead of
-- switching clock domains to epoch time.
local last_mono = nil
function M.mono()
  if R then return R.now() end
  local f = nixio.open("/proc/uptime", "r")
  if f then
    local s = f:read(32)
    f:close()
    local up = s and tonumber(s:match("^%s*([%d%.]+)") or "")
    if up then last_mono = up; return up end
  end
  if last_mono then return last_mono end
  return M.now()
end
-- os.date with the (possibly frozen) clock; os.time(table) is plain arithmetic and stays os.time
function M.date(fmt, t) return os.date(fmt, t or M.time()) end
function M.mktime(tbl) return os.time(tbl) end
function M.sleep(s)
  if R then return R.sleep(s) end
  nixio.nanosleep(math.floor(s), math.floor((s % 1) * 1e9))
end

-- one POSIX shell word: the whole string in single quotes, each ' written as '\''
function M.shquote(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

------------------------------------------------------------------ files
local function account(p, n)
  local root = M.acct_root or M.own.DATA or (M.own.BASE and M.own.BASE .. "/data")
  if not root then return end
  local rlen = #root
  if p:byte(rlen + 1) ~= 47 or p:sub(1, rlen) ~= root then return end
  local class = p:sub(rlen + 2):gsub("%d%d%d%d%-%d%d%-%d%d", "DAY"):gsub("%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d", "TS")
  local day = M.date("%Y-%m-%d")
  if M.writes_day ~= day then M.writes, M.written, M.writes_day = {}, 0, day end
  local e = M.writes[class] or { n = 0, b = 0 }; M.writes[class] = e
  e.n = e.n + 1; e.b = e.b + n; M.written = M.written + n
end

function M.open(p, mode)
  if REDIR then p = rd(p) end
  if not R or R.own(p) then return io_open(p, mode) end
  mode = mode or "r"
  if mode:find("[wa+]") then R.note("write-refused", p); return nil end
  local fp = R.fs(p); if not fp then return nil, "No such file or directory", 2 end
  return io_open(fp, mode)
end
-- Distinguish a missing first save from a file the web user cannot read.
function M.read_checked(p)
  local f, _, errno = M.open(p, "r")
  if not f then return nil, errno == 2 and "missing" or "unreadable" end
  local d = f:read("*a"); f:close()
  if not d then return nil, "unreadable" end
  return d
end
function M.exists_checked(p)
  local f, _, errno = M.open(p, "r")
  if not f then return false, errno == 2 and "missing" or "unreadable" end
  local b, err = f:read(1); f:close()
  if b == nil and err then return false, "unreadable" end
  return true
end
-- A bounded read for hot /proc headers. Replay always returns the complete fixture.
function M.readf_head(p, bytes)
  if R then return M.readf(p) end
  local f = io_open(REDIR and rd(p) or p, "r")
  if not f then return nil end
  local d = f:read(bytes); f:close()
  return d
end
function M.readf(p)
  if REDIR then p = rd(p) end
  local fp
  if not R or R.own(p) then fp = p
  else fp = R.fs(p); if not fp then return nil end end
  local f = io_open(fp, "r")
  if not f then return nil end
  local d = f:read("*a"); f:close()
  return d
end
-- count a write made by a helper (tar, a download) against the day's budget
function M.count_write(p, n) account(p, n or 0) end
function M.writef(p, d)
  if REDIR then p = rd(p) end
  if R and not R.own(p) then R.note("write-refused", p); return false end
  cache_drop(p)
  local t = p .. ".tmp"; local f = io_open(t, "w"); if not f then return false end
  local wrote, n
  if type(d) == "table" then
    -- the pieces of a large document, written one after the other: joining them first would
    -- copy all of it once more (analytics/insights.lua)
    wrote, n = true, 0
    for i = 1, #d do
      if not f:write(d[i]) then wrote = false; break end
      n = n + #d[i]
    end
  else
    wrote, n = f:write(d), #d
  end
  local closed = f:close()
  if not wrote or not closed or not os.rename(t, p) then os.remove(t); return false end
  account(p, n); return true
end
-- Skip temp-file creation, write and rename when exact bytes were already written to p (live only).
-- Disabled in replay so traces/snapshots never diverge; verifies p still exists on disk.
function M.writef_if_changed(p, d)
  if R or type(d) ~= "string" then return M.writef(p, d) end
  local rp = REDIR and rd(p) or p
  if #d <= WRITE_CACHE_BYTES and write_cache[rp] == d and fs.access(rp, "r") == true then
    return true
  end
  local ok = M.writef(p, d)
  if ok and #d <= WRITE_CACHE_BYTES then
    if write_cache_n >= WRITE_CACHE_MAX or write_cache_bytes + #d > WRITE_CACHE_TOTAL then cache_clear() end
    write_cache[rp] = d
    write_cache_n = write_cache_n + 1
    write_cache_bytes = write_cache_bytes + #d
  else
    cache_drop(rp)
  end
  return ok
end
-- Open exclusively with mode 0600 from the first byte, without a shell or a reopen.
function M.writef_private(p, d)
  p = rd(p)
  if not own(p) then R.note("write-refused", p); return false end
  cache_drop(p)
  -- Never unlink another writer's work. Each process uses its own sibling;
  -- exclusive creation also refuses an occupied path after PID reuse.
  local t = p .. "." .. M.getpid() .. ".tmp"
  local flags = nixio.open_flags("wronly", "creat", "excl")
  local f, err = nixio.open(t, flags, "rw-------")
  if not f and err == nixio.const.EEXIST then
    -- PID reuse after a crash. Leave the occupied path alone, even if it is a symlink.
    local uuid = (M.readf("/proc/sys/kernel/random/uuid") or ""):match("^([%x%-]+)")
    if not uuid then return false end
    t = p .. "." .. uuid .. ".tmp"
    f = nixio.open(t, flags, "rw-------")
  end
  if not f then return false end
  local wrote
  if f.writeall then wrote = f:writeall(d)
  else wrote = (f:write(d) == #d) end
  local closed = f:close()
  if not wrote or not closed or not os.rename(t, p) then fs.unlink(t); return false end
  account(p, #d); return true
end
-- Non-blocking kernel advisory lock (POSIX lockf via nixio): released automatically by the kernel
-- on process exit or SIGKILL, eliminating stale-lock recovery races.
function M.try_lock(p)
  p = rd(p)
  if not own(p) then R.note("write-refused", p); return nil end
  local f = nixio.open(p, nixio.open_flags("rdwr", "creat"), "rw-------")
  if not f then return nil end
  if not f:lock("tlock") then f:close(); return nil end
  return f
end
function M.appendf(p, d)
  p = rd(p)
  if not own(p) then R.note("write-refused", p); return false end
  cache_drop(p)
  local f = io_open(p, "a"); if not f then return false end; f:write(d); f:close(); account(p, #d); return true
end
function M.touch(p) cache_drop(REDIR and rd(p) or p); local f = M.open(p, "w"); if f then f:close(); return true end; return false end
function M.exists(p)
  if REDIR then p = rd(p) end
  if not R or R.own(p) then return fs.access(p, "r") == true end
  return R.fs(p) ~= nil
end
function M.remove(p) p = rd(p); if not own(p) then R.note("remove-refused", p); return nil end; cache_drop(p); return os.remove(p) end
function M.rename(a, b) a, b = rd(a), rd(b); if not (own(a) and own(b)) then R.note("rename-refused", a); return nil end; cache_drop(a); cache_drop(b); return os.rename(a, b) end

local function stat_with(f, p)
  if not R or R.own(p) then
    local st = f(p); if st and R then st.mtime = R.time() end   -- replay: own files are "just written"
    return st
  end
  return R.stat(p, f)
end
function M.stat(p) return stat_with(fs.stat, REDIR and rd(p) or p) end
function M.lstat(p) return stat_with(fs.lstat, REDIR and rd(p) or p) end
-- mtime / size without allocating a stat table on the hot path
function M.mtime(p)
  if REDIR then p = rd(p) end
  if not R or R.own(p) then
    local mt = fs.stat(p, "mtime")
    if not mt then return nil end
    return R and R.time() or mt
  end
  local st = R.stat(p, fs.stat)
  return st and st.mtime or nil
end
function M.fsize(p)
  if REDIR then p = rd(p) end
  if not R or R.own(p) then return fs.stat(p, "size") end
  local st = R.stat(p, fs.stat)
  return st and st.size or nil
end
-- seconds since p was modified, nil if it does not exist
function M.age(p) local st = M.stat(p); return st and (M.time() - st.mtime) or nil end
-- sorted names in a directory (like ls: no dot files), {} if missing
function M.ls(dir)
  dir = rd(dir)
  local out = {}
  -- replay: a system directory is the fixture's copy of it (fs/<path>), when it has one
  if not own(dir) then dir = R.fs(dir); if not dir then return out end end
  local it, code = fs.dir(dir)
  if not it then
    if code == 2 then return out end
    return out, "storage_read"
  end
  for n in it do if n:sub(1, 1) ~= "." then out[#out + 1] = n end end
  table.sort(out)
  return out
end
-- total size of a tree in kB (busybox on some firmware has no du)
function M.dirkb(p)
  local tot = 0
  local function walk(d)
    local it = own(d) and fs.dir(d); if not it then return end
    for n in it do local x = fs.lstat(d .. "/" .. n); if x then if x.type == "dir" then walk(d .. "/" .. n) else tot = tot + (x.size or 0) end end end
  end
  walk(p); return math.floor(tot / 1024)
end
-- mkdir -p for each dir (redirected like every path). Live: nixio's mkdirr, no shell (a name with a
-- space or a quote stays one name) and no fork; replay keeps the `mkdir -p <dirs>` exec the traces hold.
function M.mkdir(...)
  local l = {}; for i, d in ipairs({ ... }) do l[i] = rd(d) end
  if R then return M.exec("mkdir -p " .. table.concat(l, " ")) end
  local ok = true
  for _, d in ipairs(l) do if d ~= "" and not fs.mkdirr(d) then ok = false end end
  return ok
end
-- file system size of the mount holding p: { total, used, free } in bytes (free = available to
-- non-root, as df shows it), nil if p cannot be examined. Replay answers from `df -k <p>`.
function M.statvfs(p)
  if R then
    local tot, used, avail = R.sh("df -k " .. p):match("\n%S+%s+(%d+)%s+(%d+)%s+(%d+)")
    if not tot then return nil end
    return { total = tonumber(tot) * 1024, used = tonumber(used) * 1024, free = tonumber(avail) * 1024 }
  end
  local st = fs.statvfs(p)
  if not st then return nil end
  local fr = st.frsize or st.bsize or 0
  return { total = st.blocks * fr, used = (st.blocks - st.bfree) * fr, free = st.bavail * fr }
end
function M.getifaddrs()
  if R or not nixio.getifaddrs then return nil end
  return nixio.getifaddrs()
end

function M.loadjson(p, def)
  local d = M.readf(p)
  if not d or d == "" then return def end
  local ok, v = pcall(jsonc.parse, d)
  if ok and type(v) == "table" then return v end
  return def
end
function M.loadjson_checked(p)
  local raw, why = M.read_checked(p)
  if why == "missing" then return {} end
  if not raw then return nil, "storage_read" end
  if raw:match("^%s*$") then return {} end
  local ok, v = pcall(jsonc.parse, raw)
  if not ok or type(v) ~= "table" then return nil, "storage_read" end
  return v
end

------------------------------------------------------------------ processes
-- command output; stderr dropped
function M.sh(c)
  if R then return R.sh(c .. " 2>/dev/null") end
  local f = io_popen(c .. " 2>/dev/null"); if not f then return "" end; local d = f:read("*a") or ""; f:close(); return d
end
-- command output, the command line used as given (it may redirect stderr itself)
function M.run(c)
  if R then return R.sh(c) end
  local p = io_popen(c); local out = p and p:read("*a") or ""; if p then p:close() end; return out
end
-- libc resolution can block. Bound it like other external calls, including on
-- firmware without a timeout utility. Only pass a DNS name to the Lua process.
function M.resolve4(host, secs)
  if type(host) ~= "string" or #host > 253 or not host:match("^[a-zA-Z0-9.%-]+$") then return nil end
  local cmd = [[lua -lnixio -e 'local a=package.loaded.nixio.getaddrinfo("]] .. host .. [[","inet"); if a and a[1] then print(a[1].address) end' 2>/dev/null]]
  local out, why = M.run_for(cmd, secs or 2)
  return not why and out:match("^([%d.]+)%s*$") or nil
end

-- command output like run(c), but the command (and whatever it started) is killed after
-- `secs` seconds; returns the output so far and "timeout". No `timeout` binary: vendor busybox
-- builds lack it. Used for network commands that could otherwise hang the caller.
function M.run_for(c, secs, arg3, max_bytes)
  local input
  if type(arg3) == "number" then max_bytes = arg3
  elseif type(arg3) == "string" then input = arg3 end
  if R then return R.sh(c) end
  -- Pre-fill a small anonymous pipe before forking. Stay below Linux PIPE_BUF
  -- so this never waits for a reader. Never fall back to a command without its input.
  local stdin
  if input then
    if #input > 1024 then return "", "input" end
    local writer
    stdin, writer = nixio.pipe()
    if not stdin then return "", "pipe" end
    local n = writer:write(input)
    writer:close()
    if n ~= #input then stdin:close(); return "", "input" end
  end
  local r, w = nixio.pipe()
  if not r then
    if stdin then stdin:close(); return "", "pipe" end
    return M.run(c)
  end
  local pid = nixio.fork()
  if pid == 0 then
    nixio.setsid()   -- its own process group: the kill below reaches the command's children
    if stdin then
      if not nixio.dup(stdin, nixio.stdin) then os.exit(127) end
      stdin:close()
    end
    r:close(); nixio.dup(w, nixio.stdout); w:close()
    nixio.exec("/bin/sh", "-c", c)
    os.exit(127)
  end
  if stdin then stdin:close() end
  w:close()
  if not pid then r:close(); return "", "fork" end
  local parts, got, why, deadline = {}, 0, nil, M.mono() + secs
  local ev = nixio.poll_flags("in", "hup", "err")
  while true do
    local left = deadline - M.mono()
    if left <= 0 then why = "timeout"; nixio.kill(-pid, 9); nixio.kill(pid, 9); break end
    local n = nixio.poll({ { fd = r, events = ev } }, math.max(1, math.floor(left * 1000)))
    if n and n > 0 then
      local d = r:read(8192)
      if not d or d == "" then break end
      got = got + #d
      if max_bytes and got > max_bytes then why = "too_large"; nixio.kill(-pid, 9); nixio.kill(pid, 9); parts = {}; break end
      parts[#parts + 1] = d
    end
  end
  r:close()
  if why then
    nixio.waitpid(pid)
  else
    local wait_ns = 100000
    while true do
      local wp = nixio.waitpid(pid, "nohang")
      if wp == pid or wp == nil then break end
      local left = deadline - M.mono()
      if left <= 0 then
        why = "timeout"; nixio.kill(-pid, 9); nixio.kill(pid, 9)
        nixio.waitpid(pid)
        break
      end
      local ns = math.min(wait_ns, math.max(100000, math.floor(left * 1e9)))
      nixio.nanosleep(0, ns)
      if wait_ns < 20000000 then wait_ns = math.min(20000000, wait_ns * 2) end
    end
  end
  return table.concat(parts), why
end
-- start a shell command that outlives this process and its process group: forked twice, in a
-- session of its own, stdio on /dev/null (update_install.lua's runner where there is no procd).
-- Returns true once it is started. Never in replay.
function M.detach(c)
  if R then return false end
  local pid = nixio.fork()
  if pid == 0 then
    nixio.setsid()
    if nixio.fork() == 0 then
      local null = nixio.open("/dev/null", "r+")
      if null then nixio.dup(null, nixio.stdin); nixio.dup(null, nixio.stdout); nixio.dup(null, nixio.stderr) end
      nixio.exec("/bin/sh", "-c", c)
    end
    -- not os.exit: that would flush the parent's buffered output a second time
    nixio.exec("/bin/true")
    os.exit(0)
  end
  if not pid then return false end
  nixio.waitpid(pid)
  return true
end
function M.exec(c)
  -- `mkdir -p <dirs>` follows the redirect too (store.lua: never create dirs on a missing USB mount)
  if REDIR then local a = c:match("^mkdir %-p (.+)$"); if a then local l = {}; for d in a:gmatch("%S+") do l[#l + 1] = rd(d) end; c = "mkdir -p " .. table.concat(l, " ") end end
  if R then return R.exec(c) end; return os_execute(c)
end
-- replace this process with `interp script` (same pid, same environment): lookoutd restarting
-- itself after setup, so procd and the tarball's pid file keep following it. Never in replay.
function M.reexec(interp, script)
  if R then return false end
  return nixio.execp(interp, script)
end
function M.kill(pid, sig) if R then return false end; return nixio.kill(pid, sig) end
function M.getpid() if R then return 4242 end; return nixio.getpid() end
-- the real user id (api.lua: 0 runs the write actions itself, anything else queues them)
function M.getuid() if R then return 0 end; return nixio.getuid() end

-- non-blocking reader on /dev/kmsg, positioned at the end; nil if unavailable
function M.kmsg()
  local fd
  if R then fd = R.kmsg() else fd = nixio.open("/dev/kmsg", nixio.open_flags("rdonly", "nonblock")) end
  if not fd then return nil end
  fd:seek(0, "end"); return fd
end
-- replay only: run fn(state) after every sleep (tests use it to script events)
function M.on_sleep(fn) if R then R.on_sleep(fn) end end
-- non-blocking UDP socket (IPv4); nil if it cannot be made
function M.udp()
  if R then return R.udp() end
  return nixio.socket("inet", "dgram")
end

------------------------------------------------------------------ ubus / uci (native libubus-lua when present, else shell-out)
-- Connecting sets up libubus's event loop, which takes SIGTERM and SIGCHLD for itself (handlers
-- that set a flag nobody here reads). A process that connected once would then no longer end on
-- SIGTERM: procd waits out its timeout and kills it, and a restart finds the port still taken.
-- Both go back to the system after every connect.
local function ubus_connect()
  local c = ubus_mod.connect()
  local K = nixio.const
  if K.SIGTERM then pcall(nixio.signal, K.SIGTERM, "dfl") end
  if K.SIGCHLD then pcall(nixio.signal, K.SIGCHLD, "dfl") end
  return c
end
local function ubus_native()
  if ubus_mod == nil then
    local ok, m = pcall(require, "ubus")
    ubus_mod = (ok and type(m) == "table" and type(m.connect) == "function") and m or false
  end
  if not ubus_mod then return nil end
  if not ubus_conn then ubus_conn = ubus_connect() end
  return ubus_conn
end
-- UBUS_STATUS_* codes that mean an ordinary miss or empty reply (do not drop the socket):
-- 3 METHOD_NOT_FOUND, 4 NOT_FOUND, 5 NO_DATA, 6 PERMISSION_DENIED, 8 NOT_SUPPORTED.
-- Dead/restarted ubusd returns 2 (INVALID_ARGUMENT from failed writev) or 7/9/10; reconnect on those.
local UBUS_MISS = { [3] = true, [4] = true, [5] = true, [6] = true, [8] = true }
local function ubus_should_reconnect(ok, code)
  if not ok then return true end
  if code == nil then return false end
  return not UBUS_MISS[code]
end
function M.ubus(obj, method, args)
  if not R then
    local c = ubus_native()
    if c then
      local ok, v, code = pcall(c.call, c, obj, method, args or {})
      if ok and type(v) == "table" then return v end
      if not ubus_should_reconnect(ok, code) then return nil end
      pcall(c.close, c)
      ubus_conn = ubus_connect()
      if ubus_conn then
        ok, v = pcall(ubus_conn.call, ubus_conn, obj, method, args or {})
        if ok and type(v) == "table" then return v end
      end
      return nil
    end
  end
  local c = "ubus call " .. obj .. " " .. method
  if args then c = c .. " '" .. jsonc.stringify(args):gsub("'", "'\\''") .. "'" end
  local out = M.sh(c)
  if out == "" then return nil end
  local ok, v = pcall(jsonc.parse, out)
  return ok and v or nil
end
function M.ubus_objects()
  if not R then
    local c = ubus_native()
    if c and type(c.objects) == "function" then
      local ok, v = pcall(c.objects, c)
      if ok and type(v) == "table" then return v end
      pcall(c.close, c)
      ubus_conn = ubus_connect()
      if ubus_conn then
        ok, v = pcall(ubus_conn.objects, ubus_conn)
        if ok and type(v) == "table" then return v end
      end
    end
  end
  local out, list = M.sh("ubus list"), {}
  for line in (out or ""):gmatch("[^\n]+") do
    if line ~= "" then list[#list + 1] = line end
  end
  return list
end
-- a plain config name stays as it is (the replay fixtures are named by the command line)
function M.uci_show(config)
  config = tostring(config)
  return M.sh("uci -q show " .. (config:match("^[%w_%-]+$") and config or M.shquote(config)))
end

------------------------------------------------------------------ http (plain, local services)
-- http(url, { method, headers = { [name] = value }, body, timeout, max_bytes }) -> status, body, headers
--   or nil, reason. http:// only; the body is read to the end (Connection: close), chunked
--   transfer encoding is decoded. Replay answers from <fixture>/http/<mangled "METHOD url">
--   (the response body; status 200) and refuses everything else.
--   A CR, LF or NUL in the url, the method or a header is refused before anything is sent
--   ("bad_url" | "bad_header": one request can never be split into two), and an answer longer
--   than max_bytes (default 512 KB) is dropped ("too_large") rather than held in the router's RAM.
M.HTTP_MAX = 524288
local HTTP_HDR_MAX = 16384
local TCHAR = "^[!#$%%&'*+%-.^_`|~%w]+$"
-- strict chunked transfer decoding (RFC 9112 section 7.1): valid hex size (<= 7 hex digits for
-- OpenWrt lnum safety), optional chunk extensions, exact payload + CRLF, and a terminating 0 chunk
-- with validated trailers and no trailing bytes. Malformed or truncated input returns nil, "bad_chunk".
local function dechunk(b)
  local out, i, len = {}, 1, #b
  while i <= len do
    local hex, ext, e = b:match("^(%x+)([^\r\n]*)\r\n()", i)
    if not hex or #hex > 7 then return nil, "bad_chunk" end
    if ext ~= "" and not ext:match("^[ \t]*;") then return nil, "bad_chunk" end
    local n = tonumber(hex, 16)
    if not n then return nil, "bad_chunk" end
    if n == 0 then
      while true do
        if b:sub(e, e + 1) == "\r\n" then
          if e + 2 <= len then return nil, "bad_chunk" end
          return table.concat(out)
        end
        local line, ne = b:match("^([^\r\n]+)\r\n()", e)
        if not line then return nil, "bad_chunk" end
        local tk = line:match("^([^:]+):")
        if not tk or not tk:match(TCHAR) then return nil, "bad_chunk" end
        e = ne
      end
    end
    if e + n + 1 > len then return nil, "bad_chunk" end
    if b:sub(e + n, e + n + 1) ~= "\r\n" then return nil, "bad_chunk" end
    out[#out + 1] = b:sub(e, e + n - 1)
    i = e + n + 2
  end
  return nil, "bad_chunk"
end
M._dechunk = dechunk   -- tests

-- shared RFC 9112 HTTP/1.x response parser (used by sys.http and sync/libsql.lua)
local function parse_http(raw, max_bytes)
  raw = raw or ""
  local sep = raw:find("\r\n\r\n", 1, true)
  if not sep then return nil, raw == "" and "no_answer" or "bad_answer" end
  local head, body, status, eol
  local rem = raw
  for _ = 1, 9 do
    local sep = rem:find("\r\n\r\n", 1, true)
    if not sep then return nil, "bad_answer" end
    head, body = rem:sub(1, sep - 1), rem:sub(sep + 4)
    eol = head:find("\r\n", 1, true)
    local first = eol and head:sub(1, eol - 1) or head
    local code = first:match("^HTTP/1%.[01] (%d%d%d)$") or first:match("^HTTP/1%.[01] (%d%d%d)[ \t][^\r\n]*$")
    status = tonumber(code or "")
    if not status then return nil, "bad_answer" end
    -- RFC 9110 §15.2: skip bounded interim 1xx responses (e.g. 100 Continue, 103 Early Hints)
    if status >= 100 and status <= 199 and status ~= 101 then
      if eol then
        local pos, hlen = eol + 2, #head
        while pos <= hlen do
          local nxt = head:find("\r\n", pos, true)
          local line = nxt and head:sub(pos, nxt - 1) or head:sub(pos)
          local k = line:match("^([^:]+):[ \t]*.-$")
          if not k or not k:match(TCHAR) then return nil, "bad_answer" end
          if not nxt then break end
          pos = nxt + 2
        end
      end
      rem = body
    else
      break
    end
  end
  if not status or (status >= 100 and status <= 199 and status ~= 101) then return nil, "bad_answer" end
  local hdr, te_list, has_te = {}, {}, false
  if eol then
    local pos, hlen = eol + 2, #head
    while pos <= hlen do
      local nxt = head:find("\r\n", pos, true)
      local line = nxt and head:sub(pos, nxt - 1) or head:sub(pos)
      local k, v = line:match("^([^:]+):[ \t]*(.-)[ \t]*$")
      if not k or not k:match(TCHAR) then return nil, "bad_answer" end
      k = k:lower()
      if k == "content-length" then
        if hdr[k] ~= nil then return nil, "bad_answer" end
        hdr[k] = v
      elseif k == "transfer-encoding" then
        has_te = true
        for tok in v:gmatch("[^,]+") do
          local t = tok:match("^[ \t]*(.-)[ \t]*$"):lower()
          if t ~= "" then te_list[#te_list + 1] = t end
        end
        hdr[k] = hdr[k] and (hdr[k] .. ", " .. v) or v
      else
        hdr[k] = hdr[k] and (hdr[k] .. ", " .. v) or v
      end
      if not nxt then break end
      pos = nxt + 2
    end
  end
  if has_te and hdr["content-length"] ~= nil then return nil, "bad_answer" end
  if has_te then
    if #te_list ~= 1 or te_list[1] ~= "chunked" then return nil, "bad_answer" end
    local dec, why = dechunk(body)
    if not dec then return nil, why end
    body = dec
  elseif hdr["content-length"] ~= nil then
    local cl_s = hdr["content-length"]:match("^(%d+)$")
    local cl = tonumber(cl_s or "")
    if not cl then return nil, "bad_answer" end
    if #body < cl then return nil, "truncated" end
    if #body > cl then return nil, "bad_answer" end
  end
  if max_bytes and #body > max_bytes then return nil, "too_large" end
  return status, body, hdr
end
M._parse_http = parse_http

local BAD = "[\r\n%z]"
function M.http(url, o)
  o = o or {}
  local method = o.method or (o.body and "POST" or "GET")
  url = tostring(url)
  if url:find(BAD) or tostring(method):find(BAD) then return nil, "bad_url" end
  local host, port, path = url:match("^http://([%w%.%-]+):?(%d*)(/?.*)$")
  if not host and url:match("^http://%[") then host, port, path = url:match("^http://%[([%x:%.]+)%]:?(%d*)(/?.*)$") end
  if not host then return nil, "bad_url" end
  local portn = port ~= "" and tonumber(port) or 80
  if not portn or portn < 1 or portn > 65535 then return nil, "bad_url" end
  if path == "" then path = "/" end
  for k, v in pairs(o.headers or {}) do
    if tostring(k):find(BAD) or tostring(k):find(":", 1, true) or tostring(v):find(BAD) then return nil, "bad_header" end
  end
  local max = o.max_bytes or M.HTTP_MAX
  if R then
    local p = R.http(method, url, o.body)
    if not p then return nil, "refused" end
    local f = io_open(p, "rb"); local d = f and f:read(max + 1) or ""; if f then f:close() end
    if #d > max then return nil, "too_large" end
    return 200, d, {}
  end
  local v6 = host:find(":", 1, true) ~= nil
  local s = nixio.socket(v6 and "inet6" or "inet", "stream")
  if not s then return nil, "socket" end
  local to = o.timeout or 5
  local deadline = M.mono() + to
  s:setopt("socket", "rcvtimeo", to); s:setopt("socket", "sndtimeo", to)
  local ok = s:connect(host, portn)
  if not ok then s:close(); return nil, "refused" end
  local hhost = v6 and ("[" .. host .. "]") or host
  local h = { method .. " " .. path .. " HTTP/1.1", "Host: " .. hhost .. (port ~= "" and (":" .. port) or ""), "Connection: close",
              "User-Agent: lookout" }
  for k, v in pairs(o.headers or {}) do h[#h + 1] = k .. ": " .. v end
  if o.body then h[#h + 1] = "Content-Length: " .. #o.body end
  local req = table.concat(h, "\r\n") .. "\r\n\r\n" .. (o.body or "")
  if not s:writeall(req) then s:close(); return nil, "send" end
  local parts, got, wire_max = {}, 0, max + HTTP_HDR_MAX
  while true do
    local rem = deadline - M.mono()
    if rem <= 0 then s:close(); return nil, "timeout" end
    s:setopt("socket", "rcvtimeo", math.max(1, math.ceil(rem)))
    local d, err = s:read(8192)
    if not d then
      s:close()
      return nil, (err == nixio.const.EAGAIN or err == nixio.const.EWOULDBLOCK) and "timeout" or "read"
    end
    if d == "" then break end
    got = got + #d
    if got > wire_max then s:close(); return nil, "too_large" end
    parts[#parts + 1] = d
  end
  s:close()
  return parse_http(table.concat(parts), max)
end

-- ask(host, port, text, { wait = s, max = bytes }) -> what came back (at most max bytes) | nil, why
--   One short exchange with a box on the home network that may not answer at all: a connect that
--   gives up after wait seconds (a dropped SYN would otherwise hold it for minutes), text sent,
--   then read until the other side closes, max bytes arrived or wait seconds passed. text nil:
--   only whether it accepts a connection ("" when it does). why: "refused" | "timeout".
--   IPv4 only; replay refuses everything.
function M.ask(host, port, text, o)
  o = o or {}
  if R then return nil, "refused" end
  local wait, max = o.wait or 2, o.max or 16384
  local s = nixio.socket("inet", "stream"); if not s then return nil, "refused" end
  s:setblocking(false)
  local ok, code = s:connect(host, port)
  if not ok and code ~= nixio.const.EINPROGRESS then s:close(); return nil, "refused" end
  if not ok then
    local r = nixio.poll({ { fd = s, events = nixio.poll_flags("out") } }, wait * 1000)
    if not r or r < 1 then s:close(); return nil, "timeout" end
    local err = s:getopt("socket", "error")
    if err and err ~= 0 then s:close(); return nil, "refused" end
  end
  if not text then s:close(); return "" end
  local sent, at = 0, M.mono()
  while sent < #text do
    local n = s:send(text:sub(sent + 1))
    if n and n > 0 then sent = sent + n
    elseif M.mono() - at > wait then s:close(); return nil, "timeout"
    else nixio.poll({ { fd = s, events = nixio.poll_flags("out") } }, 100) end
  end
  local parts, got, deadline = {}, 0, M.mono() + wait
  while got < max and M.mono() < deadline do
    local r = nixio.poll({ { fd = s, events = nixio.poll_flags("in", "hup", "err") } }, 100)
    if r and r > 0 then
      local d = s:recv(math.min(4096, max - got))
      if not d or d == "" then break end
      parts[#parts + 1] = d; got = got + #d
    end
  end
  s:close()
  if got == 0 and M.mono() >= deadline then return nil, "timeout" end
  return table.concat(parts)
end

local GZIP_BIN
local function find_gzip()
  if GZIP_BIN ~= nil then return GZIP_BIN or nil end
  for _, p in ipairs({ "/bin/gzip", "/usr/bin/gzip" }) do
    if fs.access(p, "x") then GZIP_BIN = p; return p end
  end
  GZIP_BIN = false
  return nil
end

function M.gzip(data)
  if type(data) ~= "string" or #data < 64 then return nil end
  local bin = find_gzip()
  if not bin then return nil end
  local r1, w1 = nixio.pipe()
  local r2, w2 = nixio.pipe()
  if not r1 or not r2 then
    if r1 then r1:close(); w1:close() end
    if r2 then r2:close(); w2:close() end
    return nil
  end
  local pid = nixio.fork()
  if not pid or pid < 0 then
    r1:close(); w1:close(); r2:close(); w2:close()
    return nil
  end
  if pid == 0 then
    w1:close(); r2:close()
    nixio.dup(r1, nixio.stdin); nixio.dup(w2, nixio.stdout)
    r1:close(); w2:close()
    local dn = nixio.open("/dev/null", "w")
    if dn then nixio.dup(dn, nixio.stderr); dn:close() end
    nixio.exec(bin, "-1")
    os.exit(127)
  end
  r1:close(); w2:close()
  w1:setblocking(false); r2:setblocking(false)
  local pos, len, out, deadline = 1, #data, {}, M.now() + 3
  local ok = true
  while (w1 or r2) and M.now() < deadline do
    local pfds = {}
    if w1 then pfds[#pfds + 1] = { fd = w1, events = nixio.poll_flags("out") } end
    if r2 then pfds[#pfds + 1] = { fd = r2, events = nixio.poll_flags("in") } end
    local pr = nixio.poll(pfds, 500)
    if not pr then ok = false; break end
    for _, p in ipairs(pfds) do
      if p.fd == w1 and p.revents ~= 0 then
        local n, err = w1:write(data:sub(pos, pos + 16383))
        if n and n > 0 then
          pos = pos + n
          if pos > len then w1:close(); w1 = nil end
        elseif err ~= nixio.const.EAGAIN and err ~= nixio.const.EINTR then
          ok = false; w1:close(); w1 = nil
        end
      elseif p.fd == r2 and p.revents ~= 0 then
        local c, err = r2:read(16384)
        if c and #c > 0 then out[#out + 1] = c
        elseif c == "" or (err ~= nixio.const.EAGAIN and err ~= nixio.const.EINTR) then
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
  local gz = table.concat(out)
  if #gz == 0 or #gz >= #data then return nil end
  return gz
end

do
  local dir = os.getenv("LOOKOUT_REPLAY")
  if not dir or dir == "" then M.detect_mem() end
end

return M
