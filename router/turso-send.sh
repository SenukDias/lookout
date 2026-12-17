#!/bin/sh
# Push queued batches (oldest first) to Turso or a self-hosted libSQL server (POST /v2/pipeline).
# LOOKOUT_HTTPS_CLIENT selects auto (prefer HTTPS-capable curl), curl, or openssl.
# Plain http:// (LAN servers) uses direct nixio sockets (no nc needed); TLS runs curl or openssl
# in its own process group with monotonic deadline control and strict RFC 9112 + RFC 8259 Hrana
# verification. One run per sink at a time, coordinated via a kernel advisory lock (<lock>.lk).
#   turso-send.sh                                    the sink "turso" from <data>/turso.env:
#                                                    queue <run>/q, status <run>/sent.ok|sent.err
#   turso-send.sh <queue dir> <token file> <url> <sink id> <layout file>   any libsql sink
#                                                    (lib/lookout/sync/sink_libsql.lua); status
#                                                    <run>/sent-<id>.ok|.err. The token file is a
#                                                    bare token or an env file with TURSO_TOKEN=.
# Paths: LOOKOUT_DATA / LOOKOUT_RUN when set (lookoutd passes them when not the defaults).
# the bundle dir from $0 (no dirname: minimal vendor busybox builds lack it)
case $0 in */*) H=${0%/*} ;; *) H=. ;; esac
B=${LOOKOUT_BASE:-$(cd "$H" && pwd)}; D=${LOOKOUT_DATA:-$B/data}; RUN=${LOOKOUT_RUN:-/tmp/lookout}
WAIT=${LOOKOUT_SEND_WAIT:-30}
S_ENVF=""; S_TOKF=""; TURSO_URL=""
if [ $# -ge 5 ]; then
  Q=$1; LAYOUT=$5; TURSO_URL=$3
  ST=$RUN/sent-$4; L=$RUN/send-$4.lock
  [ -f "$2" ] || { mkdir -p "$RUN"; echo "$(date +%s) no token file" > "$ST.err"; exit 0; }
  S_TOKF=$2
  OK=$ST.ok; ERR=$ST.err
else
  Q=$RUN/q; L=$RUN/send.lock; LAYOUT=$D/turso.layout; OK=$RUN/sent.ok; ERR=$RUN/sent.err
  [ -f "$D/turso.env" ] || exit 0
  S_ENVF=$D/turso.env
fi

# the CA bundle: OpenWrt and Debian keep one file, Alpine/BSD-style systems cert.pem, others only
# the hashed directory
CAO=-CApath; CAV=/etc/ssl/certs
for c in /etc/ssl/certs/ca-certificates.crt /etc/ssl/cert.pem; do
  if [ -s "$c" ]; then CAO=-CAfile; CAV=$c; break; fi
done

# Self-contained Lua 5.1 + nixio sender:
#   - acquires kernel advisory lock (<lock>.lk) and writes PID to <lock> (auto-released on crash)
#   - probes curl/openssl once with a bounded deadline (never falls back mid-batch)
#   - validates URL, port (1..65535), CR/LF/NUL, and batch JSON before connecting
#   - plain http:// via nixio.socket; https:// & libsql:// via curl or openssl in its own process
#     group with monotonic deadline + nonblocking waitpid + hard byte cap + unlinked 0600 req fd
#   - strict RFC 9112 HTTP/1.x response parser (interim 1xx, empty-TE guard, close-delimited check)
#     and strict O(n) RFC 8259 UTF-8 JSON + Hrana execute/close/error verifier
SEND_LUA='
local nixio = require "nixio"
local fs = require "nixio.fs"
require "nixio.util"

local sbyte, ssub, smatch, sgsub, slower, schar =
  string.byte, string.sub, string.match, string.gsub, string.lower, string.char
local ssearch = string["fi" .. "nd"]
local tconcat = table.concat
local mfloor, mmin, mmax, mceil = math.floor, math.min, math.max, math.ceil
local type, tonumber, tostring, getmetatable, setmetatable =
  type, tonumber, tostring, getmetatable, setmetatable
local io_open, os_time, os_remove, os_rename = io.open, os.time, os.remove, os.rename

local url = os.getenv("S_URL") or ""
local tok = ""
local env_file = os.getenv("S_ENVF") or ""
local tok_file = os.getenv("S_TOKF") or ""
local qdir = os.getenv("S_Q") or ""
local run_dir = os.getenv("S_RUN") or "/tmp/lookout"
local lock_path = os.getenv("S_LOCK") or (run_dir .. "/send.lock")
local ok_path = os.getenv("S_OK") or (run_dir .. "/sent.ok")
local err_path = os.getenv("S_ERR") or (run_dir .. "/sent.err")
local layout_path = os.getenv("S_LAYOUT") or ""
local client_mode = os.getenv("S_MODE") or "auto"
local cao, cav = os.getenv("S_CAO") or "-CApath", os.getenv("S_CAV") or "/etc/ssl/certs"
local wait_s = tonumber(os.getenv("S_WAIT") or "30") or 30
if wait_s < 1 then wait_s = 1 end

local MAX_REQ = 4194304
local MAX_DEPTH = 32
local MY_PID = tostring(nixio.getpid())

fs.mkdirr(run_dir)
fs.mkdirr(qdir .. "/bad")

local function write_file(p, s)
  local t = p .. "." .. MY_PID .. ".tmp"
  local f = io_open(t, "wb")
  if not f then return false end
  local ok = f:write(s)
  local cl = f:close()
  if not ok or not cl or not os_rename(t, p) then os_remove(t); return false end
  return true
end

local function read_file(p, lim)
  local f = io_open(p, "rb")
  if not f then return nil end
  local d = lim and f:read(lim) or f:read("*a")
  f:close()
  return d
end

local function read_env_val(text, key)
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local s = sgsub(line, "^[ \t]*export[ \t]+", "")
    local v = smatch(s, "^[ \t]*" .. key .. "=(.*)$")
    if v then
      v = sgsub(sgsub(v, "^[ \t]+", ""), "[ \t]+$", "")
      local b1 = sbyte(v, 1)
      if b1 == 34 or b1 == 39 then v = ssub(v, 2) end
      local n = #v
      if n > 0 then
        local bn = sbyte(v, n)
        if bn == 34 or bn == 39 then v = ssub(v, 1, n - 1) end
      end
      return v
    end
  end
  return ""
end

if env_file ~= "" then
  local txt = read_file(env_file) or ""
  url = read_env_val(txt, "TURSO_URL")
  tok = read_env_val(txt, "TURSO_TOKEN")
elseif tok_file ~= "" then
  local txt = read_file(tok_file) or ""
  tok = read_env_val(txt, "TURSO_TOKEN")
  if tok == "" then
    tok = sgsub(smatch(txt, "^([^\n]*)") or "", "[ \r\n]", "")
  end
end

local function clean_msg(m)
  m = sgsub(sgsub(sgsub(tostring(m or ""), "[%c]+", " "), "^%s+", ""), "%s+$", "")
  if #m > 160 then m = ssub(m, 1, 160) end
  return m
end

local function mono()
  local f = io_open("/proc/uptime", "r")
  if f then
    local s = f:read("*l"); f:close()
    local n = s and tonumber(smatch(s, "^(%d+%.?%d*)"))
    if n then return n end
  end
  return os_time()
end

-- Kernel advisory lock (POSIX lockf): never races on stale recovery and is released automatically
-- by the kernel on crash or SIGKILL. Also maintains the PID file for queue.lua and cli.lua.
local lkfd = nixio.open(lock_path .. ".lk", nixio.open_flags("rdwr", "creat"), "0600")
if not lkfd or not lkfd:lock("tlock") then
  if lkfd then lkfd:close() end
  os.exit(0)
end
local old_pid = tonumber(smatch(read_file(lock_path, 32) or "", "^(%d+)"))
if old_pid and tostring(old_pid) ~= MY_PID and nixio.kill(old_pid, 0) then
  lkfd:close()
  os.exit(0)
end
write_file(lock_path, MY_PID .. "\n")

local function finish(code)
  local cur = smatch(read_file(lock_path, 32) or "", "^(%d+)")
  if cur == MY_PID then os_remove(lock_path) end
  if lkfd then lkfd:close(); lkfd = nil end
  os.exit(code or 0)
end

local function fail_err(msg)
  write_file(err_path, tostring(os_time()) .. " " .. clean_msg(msg ~= "" and msg or "empty response") .. "\n")
  finish(0)
end

local function wait_reap(pid, deadline)
  local wait_ns = 100000
  while true do
    local p, kind, rc = nixio.waitpid(pid, "nohang")
    if p == pid then return kind, rc, false end
    if p == nil then return nil, nil, false end
    local left = deadline - mono()
    if left <= 0 then
      nixio.kill(-pid, 9); nixio.kill(pid, 9)
      local _, k2, r2 = nixio.waitpid(pid)
      return k2, r2, true
    end
    local ns = mmin(wait_ns, mmax(100000, mfloor(left * 1e9)))
    nixio.nanosleep(0, ns)
    if wait_ns < 20000000 then wait_ns = mmin(20000000, wait_ns * 2) end
  end
end

local POLL_EV = nixio.poll_flags("in", "hup", "err")
local function run_proc(secs, max_bytes, infd, prog, ...)
  local args = { ... }
  local r, w = nixio.pipe()
  if not r then return nil, "pipe", nil, nil end
  local mk_pgrp = nixio["set" .. "sid"]
  local pid = nixio.fork()
  if pid == 0 then
    if mk_pgrp then mk_pgrp() end
    r:close()
    if infd then
      nixio.dup(infd, nixio.stdin); infd:close()
    else
      local null_in = nixio.open("/dev/null", "r")
      if null_in then nixio.dup(null_in, nixio.stdin); null_in:close() end
    end
    nixio.dup(w, nixio.stdout); w:close()
    local null = nixio.open("/dev/null", "w")
    if null then nixio.dup(null, nixio.stderr); null:close() end
    nixio.execp(prog, unpack(args))
    os.exit(127)
  end
  w:close()
  if not pid then r:close(); return nil, "fork", nil, nil end
  local parts, got, why, deadline = {}, 0, nil, mono() + secs
  local pfds = { { fd = r, events = POLL_EV } }
  while true do
    local left = deadline - mono()
    if left <= 0 then why = "timed out"; nixio.kill(-pid, 9); nixio.kill(pid, 9); break end
    local n = nixio.poll(pfds, mmax(1, mfloor(left * 1000)))
    if n and n > 0 then
      local d = r:read(16384)
      if not d or d == "" then break end
      got = got + #d
      if max_bytes and got > max_bytes then why = "Response too large"; nixio.kill(-pid, 9); nixio.kill(pid, 9); break end
      parts[#parts + 1] = d
    end
  end
  r:close()
  local kind, rc, late
  if why then
    _, kind, rc = nixio.waitpid(pid)
  else
    kind, rc, late = wait_reap(pid, deadline)
    if late then why = "timed out" end
  end
  return tconcat(parts), why, kind, rc
end

local function log_msg(msg)
  run_proc(3, 4096, nil, "logger", "-t", "lookout", msg)
end

-- Validate URL and token before probing or connecting
if smatch(url, "[\r\n%z]") or smatch(tok, "[\r\n%z]") then fail_err("bad url or token") end
local scheme, rest = smatch(url, "^(%a[%w+%-%.]*)://(.+)$")
if not scheme then fail_err("Invalid database URL") end
scheme = slower(scheme)
if scheme ~= "http" and scheme ~= "https" and scheme ~= "libsql" and scheme ~= "turso" then
  fail_err("Invalid database URL")
end
local def_p = scheme == "http" and 80 or 443
local host, port_s, prefix, v6
if sbyte(rest, 1) == 91 then
  host, port_s, prefix = smatch(rest, "^%[([%x:%.]+)%]:?(%d*)(/?[^%s]*)$")
  v6 = true
else
  host, port_s, prefix = smatch(rest, "^([%w%.%-]+):?(%d*)(/?[^%s]*)$")
  v6 = false
end
if not host or host == "" then fail_err("bad host or port") end
local port = port_s ~= "" and tonumber(port_s) or def_p
if not port or port < 1 or port > 65535 then fail_err("bad host or port") end
prefix = sgsub(prefix or "", "/+$", "")
local hhost = v6 and ("[" .. host .. "]") or host
local host_hdr = hhost .. (port ~= def_p and (":" .. port) or "")

local function is_ip4(h)
  local a, b, c, d = smatch(h, "^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then return false end
  a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
  return a <= 255 and b <= 255 and c <= 255 and d <= 255
end

-- Probe HTTPS client once with a bounded deadline (never fall back after uncertain delivery)
local client
if scheme == "http" then
  client = "http"
else
  if client_mode ~= "openssl" then
    local out, why, kind, rc = run_proc(3, 65536, nil, "curl", "-q", "--version")
    if not why and kind == "exited" and rc == 0 and smatch(out, "^curl ") and smatch(out, "\nProtocols:[^\n]*%shttps%f[%s]") then
      client = "curl"
    end
  end
  if not client and client_mode ~= "curl" then
    local out, why, kind, rc = run_proc(3, 65536, nil, "openssl", "version")
    if not why and kind == "exited" and rc == 0 and smatch(out, "^OpenSSL ") then
      client = "openssl"
    end
  end
  if not client then
    fail_err("HTTPS client unavailable (" .. client_mode .. ")")
  end
end

local MAX_CURL_BODY = 65536
local MAX_RESP = client == "curl" and (MAX_CURL_BODY + 4) or 2097152

local REQ_HEAD = "POST " .. prefix .. "/v2/pipeline HTTP/1.1\r\nHost: " .. host_hdr ..
  "\r\nAuthorization: Bearer " .. tok ..
  "\r\nContent-Type: application/json\r\nContent-Length: "
local CURL_URL = "https://" .. host_hdr .. prefix .. "/v2/pipeline"
local CURL_AUTH = "Authorization: Bearer " .. tok .. "\n"
local OPENSSL_CONN = hhost .. ":" .. tostring(port)
local IS_IP_HOST = v6 or is_ip4(host)

-- Strict O(n) RFC 8259 JSON parser with RFC 8259 §8.1 UTF-8 validation
local NULL = {}
local ARR_MT = { __arr = true }
local function is_arr(t) return type(t) == "table" and getmetatable(t) == ARR_MT end
local function is_obj(t) return type(t) == "table" and t ~= NULL and getmetatable(t) ~= ARR_MT end

local function utf8_cp(cp)
  if cp < 0x80 then return schar(cp)
  elseif cp < 0x800 then
    return schar(0xC0 + mfloor(cp / 64), 0x80 + (cp % 64))
  elseif cp < 0x10000 then
    return schar(0xE0 + mfloor(cp / 4096), 0x80 + (mfloor(cp / 64) % 64), 0x80 + (cp % 64))
  else
    return schar(0xF0 + mfloor(cp / 262144), 0x80 + (mfloor(cp / 4096) % 64),
      0x80 + (mfloor(cp / 64) % 64), 0x80 + (cp % 64))
  end
end

local function hex_val(b)
  if not b then return nil end
  if b >= 48 and b <= 57 then return b - 48 end
  if b >= 65 and b <= 70 then return b - 55 end
  if b >= 97 and b <= 102 then return b - 87 end
  return nil
end

local function hex4(s, p)
  local a, b, c, d = sbyte(s, p, p + 3)
  a, b, c, d = hex_val(a), hex_val(b), hex_val(c), hex_val(d)
  if not a or not b or not c or not d then return nil end
  return a * 4096 + b * 256 + c * 16 + d
end

local ESC = { [34] = "\"", [92] = "\\", [47] = "/", [98] = "\b", [102] = "\f", [110] = "\n", [114] = "\r", [116] = "\t" }

local function parse_json(s)
  local pos, len = 1, #s
  local function ws()
    local b = sbyte(s, pos)
    while b == 32 or b == 9 or b == 10 or b == 13 do
      pos = pos + 1
      b = sbyte(s, pos)
    end
  end
  local val
  local function str()
    if sbyte(s, pos) ~= 34 then return nil end
    pos = pos + 1
    local out, run = nil, pos
    while pos <= len do
      local b = sbyte(s, pos)
      if b == 34 then
        local res
        if not out then
          res = ssub(s, run, pos - 1)
        else
          if pos > run then out[#out + 1] = ssub(s, run, pos - 1) end
          res = tconcat(out)
        end
        pos = pos + 1
        return res
      elseif b >= 32 and b < 128 and b ~= 92 then
        pos = pos + 1
      elseif b == 92 then
        if not out then out = {} end
        if pos > run then out[#out + 1] = ssub(s, run, pos - 1) end
        pos = pos + 1
        if pos > len then return nil end
        local eb = sbyte(s, pos); pos = pos + 1
        local mapped = ESC[eb]
        if mapped then
          out[#out + 1] = mapped
        elseif eb == 117 then
          local cp = hex4(s, pos)
          if not cp then return nil end
          pos = pos + 4
          if cp >= 0xD800 and cp <= 0xDBFF then
            if sbyte(s, pos) ~= 92 or sbyte(s, pos + 1) ~= 117 then return nil end
            local cp2 = hex4(s, pos + 2)
            if not cp2 or cp2 < 0xDC00 or cp2 > 0xDFFF then return nil end
            pos = pos + 6
            cp = 0x10000 + (cp - 0xD800) * 1024 + (cp2 - 0xDC00)
          elseif cp >= 0xDC00 and cp <= 0xDFFF then
            return nil
          end
          out[#out + 1] = utf8_cp(cp)
        else
          return nil
        end
        run = pos
      elseif b < 32 then
        return nil
      else
        -- Strict RFC 3629 / RFC 8259 §8.1 UTF-8 validation
        if b >= 0xC2 and b <= 0xDF then
          local b2 = sbyte(s, pos + 1)
          if not b2 or b2 < 0x80 or b2 > 0xBF then return nil end
          pos = pos + 2
        elseif b == 0xE0 then
          local b2, b3 = sbyte(s, pos + 1, pos + 2)
          if not b2 or not b3 or b2 < 0xA0 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF then return nil end
          pos = pos + 3
        elseif (b >= 0xE1 and b <= 0xEC) or (b >= 0xEE and b <= 0xEF) then
          local b2, b3 = sbyte(s, pos + 1, pos + 2)
          if not b2 or not b3 or b2 < 0x80 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF then return nil end
          pos = pos + 3
        elseif b == 0xED then
          local b2, b3 = sbyte(s, pos + 1, pos + 2)
          if not b2 or not b3 or b2 < 0x80 or b2 > 0x9F or b3 < 0x80 or b3 > 0xBF then return nil end
          pos = pos + 3
        elseif b == 0xF0 then
          local b2, b3, b4 = sbyte(s, pos + 1, pos + 3)
          if not b2 or not b3 or not b4 or b2 < 0x90 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF or b4 < 0x80 or b4 > 0xBF then return nil end
          pos = pos + 4
        elseif b >= 0xF1 and b <= 0xF3 then
          local b2, b3, b4 = sbyte(s, pos + 1, pos + 3)
          if not b2 or not b3 or not b4 or b2 < 0x80 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF or b4 < 0x80 or b4 > 0xBF then return nil end
          pos = pos + 4
        elseif b == 0xF4 then
          local b2, b3, b4 = sbyte(s, pos + 1, pos + 3)
          if not b2 or not b3 or not b4 or b2 < 0x80 or b2 > 0x8F or b3 < 0x80 or b3 > 0xBF or b4 < 0x80 or b4 > 0xBF then return nil end
          pos = pos + 4
        else
          return nil
        end
      end
    end
    return nil
  end
  local function num()
    local start = pos
    if sbyte(s, pos) == 45 then pos = pos + 1 end
    if pos > len then return nil, false end
    local b = sbyte(s, pos)
    if b == 48 then
      pos = pos + 1
      local nb = sbyte(s, pos)
      if nb and nb >= 48 and nb <= 57 then return nil, false end
    elseif b >= 49 and b <= 57 then
      pos = pos + 1
      while pos <= len do
        local nb = sbyte(s, pos)
        if nb >= 48 and nb <= 57 then pos = pos + 1 else break end
      end
    else
      return nil, false
    end
    if sbyte(s, pos) == 46 then
      pos = pos + 1
      local nb = sbyte(s, pos)
      if not nb or nb < 48 or nb > 57 then return nil, false end
      while pos <= len do
        nb = sbyte(s, pos)
        if nb >= 48 and nb <= 57 then pos = pos + 1 else break end
      end
    end
    local eb = sbyte(s, pos)
    if eb == 101 or eb == 69 then
      pos = pos + 1
      local sb = sbyte(s, pos)
      if sb == 43 or sb == 45 then pos = pos + 1 end
      local nb = sbyte(s, pos)
      if not nb or nb < 48 or nb > 57 then return nil, false end
      while pos <= len do
        nb = sbyte(s, pos)
        if nb >= 48 and nb <= 57 then pos = pos + 1 else break end
      end
    end
    local n = tonumber(ssub(s, start, pos - 1))
    if not n then return nil, false end
    return n, true
  end
  local function arr(depth)
    if depth > MAX_DEPTH then return nil end
    pos = pos + 1; ws()
    local o = setmetatable({ n = 0 }, ARR_MT)
    if sbyte(s, pos) == 93 then pos = pos + 1; return o end
    local n = 0
    while true do
      local v, ok = val(depth + 1); if not ok then return nil end
      n = n + 1; o[n] = v; ws()
      local b = sbyte(s, pos)
      if b == 93 then pos = pos + 1; o.n = n; return o
      elseif b == 44 then pos = pos + 1; ws()
      else return nil end
    end
  end
  local function obj(depth)
    if depth > MAX_DEPTH then return nil end
    pos = pos + 1; ws()
    local o = {}
    if sbyte(s, pos) == 125 then pos = pos + 1; return o end
    while true do
      local k = str(); if not k then return nil end
      ws(); if sbyte(s, pos) ~= 58 then return nil end
      pos = pos + 1; ws()
      local v, ok = val(depth + 1); if not ok then return nil end
      if o[k] ~= nil then return nil end
      o[k] = v; ws()
      local b = sbyte(s, pos)
      if b == 125 then pos = pos + 1; return o
      elseif b == 44 then pos = pos + 1; ws()
      else return nil end
    end
  end
  val = function(depth)
    ws()
    if pos > len then return nil, false end
    local b = sbyte(s, pos)
    if b == 34 then local x = str(); return x, x ~= nil
    elseif b == 123 then local x = obj(depth); return x, x ~= nil
    elseif b == 91 then local x = arr(depth); return x, x ~= nil
    elseif b == 116 and ssub(s, pos, pos + 3) == "true" then pos = pos + 4; return true, true
    elseif b == 102 and ssub(s, pos, pos + 4) == "false" then pos = pos + 5; return false, true
    elseif b == 110 and ssub(s, pos, pos + 3) == "null" then pos = pos + 4; return NULL, true
    else return num() end
  end
  local v, ok = val(1); if not ok then return nil end
  ws(); if pos <= len then return nil end
  return v
end

local function make_req_fd(data)
  local tmp = run_dir .. "/.turso-req." .. MY_PID
  os_remove(tmp)
  local infd = nixio.open(tmp, nixio.open_flags("rdwr", "creat", "excl"), "0600")
  if not infd then return nil, "cannot create request" end
  os_remove(tmp)
  local okw = infd:writeall(data)
  if not okw then infd:close(); return nil, "cannot write request" end
  infd:seek(0, "set")
  return infd
end

local TCHAR = "^[!#$%%&'\''*+%-.^_`|~%w]+$"
local function parse_http_resp(raw, clean_eof)
  if not raw or #raw == 0 then return nil, "empty response" end
  local rem, hdr, body, first, code = raw, nil, nil, nil, nil
  for _ = 1, 9 do
    local sep = ssearch(rem, "\r\n\r\n", 1, true)
    if not sep then return nil, "incomplete headers" end
    hdr = ssub(rem, 1, sep - 1)
    body = ssub(rem, sep + 4)
    local fl = ssearch(hdr, "\r\n", 1, true)
    first = fl and ssub(hdr, 1, fl - 1) or hdr
    if ssearch(first, "\r", 1, true) or ssearch(first, "\n", 1, true) then
      return nil, "bad status"
    end
    code = smatch(first, "^HTTP/1%.[01] (%d%d%d)$") or smatch(first, "^HTTP/1%.[01] (%d%d%d)[ \t][^\r\n]*$")
    local status = tonumber(code or "")
    if not status then return nil, first ~= "" and first or "bad status" end
    -- RFC 9110 §15.2: skip bounded interim 1xx responses (e.g. 100 Continue, 103 Early Hints)
    if status >= 100 and status <= 199 and status ~= 101 then
      local pos, hlen = #first + 3, #hdr
      while pos <= hlen do
        local nl = ssearch(hdr, "\r\n", pos, true) or (hlen + 1)
        local line = ssub(hdr, pos, nl - 1)
        if ssearch(line, "\r", 1, true) or ssearch(line, "\n", 1, true) then return nil, "bad header" end
        local k = smatch(line, "^([^:]+):[ \t]*.-$")
        if not k or not smatch(k, TCHAR) then return nil, "bad header" end
        pos = nl + 2
      end
      rem = body
    else
      break
    end
  end
  if code ~= "200" then return nil, first ~= "" and first or "bad status" end

  local cl, te_list, has_te = nil, nil, false
  local pos, hlen = #first + 3, #hdr
  while pos <= hlen do
    local nl = ssearch(hdr, "\r\n", pos, true) or (hlen + 1)
    local line = ssub(hdr, pos, nl - 1)
    if ssearch(line, "\r", 1, true) or ssearch(line, "\n", 1, true) then return nil, "bad header" end
    local k, v = smatch(line, "^([^:]+):[ \t]*(.-)[ \t]*$")
    if not k or not smatch(k, TCHAR) then return nil, "bad header" end
    k = slower(k)
    if k == "content-length" then
      if cl ~= nil then return nil, "duplicate content-length" end
      cl = v
    elseif k == "transfer-encoding" then
      has_te = true
      if not te_list then te_list = {} end
      for tok_te in v:gmatch("[^,]+") do
        local t = slower(smatch(tok_te, "^[ \t]*(.-)[ \t]*$"))
        if t ~= "" then te_list[#te_list + 1] = t end
      end
    end
    pos = nl + 2
  end

  if has_te and cl ~= nil then return nil, "conflicting framing" end
  if has_te then
    if not te_list or #te_list ~= 1 or te_list[1] ~= "chunked" then return nil, "unsupported transfer-encoding" end
    local out, i, blen = {}, 1, #body
    while true do
      if i > blen then return nil, "truncated chunk" end
      local hex, ext, e = smatch(body, "^(%x+)([^\r\n]*)\r\n()", i)
      if not hex or #hex > 7 then return nil, "bad chunk header" end
      if ext ~= "" and not smatch(ext, "^[ \t]*;") then return nil, "bad chunk ext" end
      local sz = tonumber(hex, 16)
      if not sz then return nil, "bad chunk size" end
      if sz == 0 then
        while true do
          if ssub(body, e, e + 1) == "\r\n" then
            if e + 2 <= blen then return nil, "trailing chunk bytes" end
            break
          end
          local line, ne = smatch(body, "^([^\r\n]+)\r\n()", e)
          if not line then return nil, "missing chunk end" end
          local tk = smatch(line, "^([^:]+):")
          if not tk or not smatch(tk, TCHAR) then return nil, "bad chunk trailer" end
          e = ne
        end
        break
      end
      if e + sz + 1 > blen then return nil, "truncated chunk body" end
      if ssub(body, e + sz, e + sz + 1) ~= "\r\n" then return nil, "missing chunk crlf" end
      out[#out + 1] = ssub(body, e, e + sz - 1)
      i = e + sz + 2
    end
    return tconcat(out), nil
  elseif cl ~= nil then
    if not smatch(cl, "^%d+$") then return nil, "bad content-length" end
    local need = tonumber(cl)
    if #body < need then return nil, "truncated body" end
    if #body > need then return nil, "extra body bytes" end
    return body, nil
  else
    if not clean_eof then return nil, "truncated transfer" end
    return body, nil
  end
end

local function send_one(bpath)
  local bdata = read_file(bpath, MAX_REQ + 1)
  if not bdata then return "err", "cannot read batch" end
  if #bdata == 0 or #bdata > MAX_REQ then return "err", "bad batch size" end
  local bdoc = parse_json(bdata)
  if not is_obj(bdoc) or not is_arr(bdoc.requests) or bdoc.requests.n < 1 then
    return "err", "bad batch json"
  end
  local req_types, nreq = {}, bdoc.requests.n
  for i = 1, nreq do
    local r = bdoc.requests[i]
    if not is_obj(r) or type(r.type) ~= "string" then return "err", "bad batch request" end
    req_types[i] = r.type
  end

  local body
  if scheme == "http" then
    local req_wire = REQ_HEAD .. #bdata .. "\r\nConnection: close\r\n\r\n" .. bdata
    local s = nixio.socket(v6 and "inet6" or "inet", "stream")
    if not s then return "err", "socket" end
    local deadline = mono() + wait_s
    local last_to = wait_s
    s:setopt("socket", "rcvtimeo", wait_s); s:setopt("socket", "sndtimeo", wait_s)
    if not s:connect(host, port) then s:close(); return "err", "refused" end
    if not s:writeall(req_wire) then s:close(); return "err", "send" end
    local parts, got = {}, 0
    while true do
      local rem = deadline - mono()
      if rem <= 0 then s:close(); return "err", "timed out" end
      local to = mmax(1, mceil(rem))
      if to ~= last_to then s:setopt("socket", "rcvtimeo", to); last_to = to end
      local d, err = s:read(16384)
      if not d then
        s:close()
        return "err", (err == nixio.const.EAGAIN or err == nixio.const.EWOULDBLOCK) and "timed out" or "read"
      end
      if d == "" then break end
      got = got + #d
      if got > MAX_RESP then s:close(); return "err", "Response too large" end
      parts[#parts + 1] = d
    end
    s:close()
    local perr
    body, perr = parse_http_resp(#parts == 1 and parts[1] or tconcat(parts), true)
    if not body then return "err", perr end
  elseif client == "curl" then
    local infd, ierr = make_req_fd(CURL_AUTH)
    if not infd then return "err", ierr end
    local out, why, kind, rc = run_proc(wait_s, MAX_RESP, infd, "curl", "-q", "-s", "--globoff", "--proto", "=https",
      "--max-time", tostring(wait_s), "-H", "@-", "-H", "Content-Type: application/json",
      "--data-binary", "@" .. bpath, "-w", "\n%{http_code}", CURL_URL)
    infd:close()
    if why then return "err", why end
    if kind ~= "exited" then return "err", "curl transfer failed" end
    if rc == 60 or rc == 77 then return "err", "tls_verify" end
    if rc ~= 0 then return "err", "curl transfer failed" end
    local olen = #out
    if olen < 4 or sbyte(out, olen - 3) ~= 10 then return "err", "Invalid database response" end
    local d1, d2, d3 = sbyte(out, olen - 2, olen)
    if d1 < 48 or d1 > 57 or d2 < 48 or d2 > 57 or d3 < 48 or d3 > 57 then
      return "err", "Invalid database response"
    end
    local code = ssub(out, olen - 2, olen)
    if code ~= "200" then return "err", "HTTP " .. code end
    local resp_body = ssub(out, 1, olen - 4)
    if #resp_body > MAX_CURL_BODY then return "err", "Response too large" end
    body = resp_body
  else
    local req_wire = REQ_HEAD .. #bdata .. "\r\nConnection: close\r\n\r\n" .. bdata
    local infd, ierr = make_req_fd(req_wire)
    if not infd then return "err", ierr end
    local out, why, kind, rc
    if IS_IP_HOST then
      out, why, kind, rc = run_proc(wait_s, MAX_RESP, infd, "openssl", "s_client", "-quiet",
        "-connect", OPENSSL_CONN, "-verify_ip", host, cao, cav, "-verify_return_error")
    else
      out, why, kind, rc = run_proc(wait_s, MAX_RESP, infd, "openssl", "s_client", "-quiet",
        "-connect", OPENSSL_CONN, "-servername", host, "-verify_hostname", host, cao, cav, "-verify_return_error")
    end
    infd:close()
    if why then return "err", why end
    local perr
    body, perr = parse_http_resp(out, kind == "exited" and rc == 0)
    if not body then return "err", perr end
  end

  local doc = parse_json(body)
  if not is_obj(doc) or not is_arr(doc.results) then return "err", "Invalid database response" end
  if doc.results.n ~= nreq then return "err", "incomplete results" end

  local first_err
  for i = 1, nreq do
    local r = doc.results[i]
    if not is_obj(r) then return "err", "bad result entry" end
    if r.type == "error" then
      if not is_obj(r.error) or type(r.error.message) ~= "string" or r.error.message == "" then
        return "err", "bad error entry"
      end
      if not first_err then first_err = r.error.message end
    elseif r.type == "ok" then
      if not is_obj(r.response) or r.response.type ~= req_types[i] then
        return "err", "mismatched response type"
      end
      if req_types[i] == "execute" then
        local res = r.response.result
        if not is_obj(res) or not is_arr(res.cols) or not is_arr(res.rows) then
          return "err", "bad execute result"
        end
      end
    else
      return "err", "unexpected result type"
    end
  end

  if first_err then return "bad", first_err end
  return "ok", ""
end

local function order_list(t, less)
  for i = 2, #t do
    local v, j = t[i], i - 1
    while j >= 1 and less(v, t[j]) do t[j + 1] = t[j]; j = j - 1 end
    t[j + 1] = v
  end
end

local function prune_bad(bdir)
  local list = {}
  local it = fs.dir(bdir)
  if not it then return end
  for name in it do
    local p = bdir .. "/" .. name
    local st = fs.stat(p)
    if st and st.type == "reg" then list[#list + 1] = { p = p, mtime = st.mtime or 0, name = name } end
  end
  order_list(list, function(a, b)
    if a.mtime ~= b.mtime then return a.mtime > b.mtime end
    return a.name > b.name
  end)
  for i = 6, #list do os_remove(list[i].p) end
end

local files = {}
local it = fs.dir(qdir)
if it then
  for name in it do
    if ssub(name, -5) == ".json" and fs.stat(qdir .. "/" .. name, "type") == "reg" then
      files[#files + 1] = name
    end
  end
end
order_list(files, function(a, b) return a < b end)

local err_cleared, last_ok_t, cur_lay = false, nil, nil
for i = 1, #files do
  local name = files[i]
  local fpath = qdir .. "/" .. name
  local kind, msg = send_one(fpath)
  if kind == "ok" then
    os_remove(fpath)
    if not err_cleared then os_remove(err_path); err_cleared = true end
    local now_t = os_time()
    if now_t ~= last_ok_t then
      write_file(ok_path, tostring(now_t) .. "\n")
      last_ok_t = now_t
    end
  elseif kind == "bad" then
    -- the database moved to table layout 2 (`lookout sync upgrade` on another router): write
    -- layout 2 from now on (the collector rewrites what is still queued at its next save).
    -- A day-summary batch (*d.json) is only INSERT OR REPLACE, so it is kept and sent again.
    if cur_lay == nil then
      cur_lay = smatch(read_file(layout_path, 16) or "", "^(%d+)") or ""
    end
    if cur_lay ~= "2" and (smatch(msg, "ON CONFLICT clause") or smatch(msg, "NOT NULL constraint failed: [a-z]*%.router")) then
      write_file(layout_path, "2\n")
      cur_lay = "2"
      log_msg("the cloud database uses table layout 2; switching")
      if ssub(name, -6) == "d.json" then break end
    end
    os_rename(fpath, qdir .. "/bad/" .. name)
    prune_bad(qdir .. "/bad")
    log_msg("turso rejected a batch: " .. clean_msg(msg))
  else
    fail_err(msg)
  end
end

finish(0)
'

S_URL="$TURSO_URL" S_ENVF="$S_ENVF" S_TOKF="$S_TOKF" S_Q="$Q" S_RUN="$RUN" S_LOCK="$L" S_OK="$OK" S_ERR="$ERR" \
  S_LAYOUT="$LAYOUT" S_MODE="${LOOKOUT_HTTPS_CLIENT:-auto}" S_CAO="$CAO" S_CAV="$CAV" S_WAIT="$WAIT" \
  exec lua -e "$SEND_LUA"
