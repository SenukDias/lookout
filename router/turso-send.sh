#!/bin/sh
# Push queued batches (oldest first) to Turso or a self-hosted libSQL server (POST /v2/pipeline).
# Uses openssl s_client for TLS (some vendor firmware lacks working curl) and nixio sockets for
# plain http:// (LAN servers, no nc needed), with process-group deadline control and strict
# RFC 9112 + RFC 8259 Hrana verification. One run per sink at a time.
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
read_env_val() {
  sed -n "s/^[ 	]*export[ 	][ 	]*//; s/^[ 	]*$2=//p" "$1" 2>/dev/null | head -n 1 | sed "s/^[ 	]*//; s/[ 	]*$//; s/^[\"']//; s/[\"']$//"
}
if [ $# -ge 5 ]; then
  Q=$1; LAYOUT=$5; TURSO_URL=$3
  if [ "$4" = "turso" ]; then ST=$RUN/sent; L=$RUN/send.lock
  else ST=$RUN/sent-$4; L=$RUN/send-$4.lock; fi
  [ -f "$2" ] || { echo "$(date +%s) no token file" > "$ST.err"; exit 0; }
  TURSO_TOKEN=$(read_env_val "$2" TURSO_TOKEN)
  [ -n "$TURSO_TOKEN" ] || TURSO_TOKEN=$(head -n 1 "$2" | tr -d ' \r\n')
  OK=$ST.ok; ERR=$ST.err
else
  Q=$RUN/q; L=$RUN/send.lock; LAYOUT=$D/turso.layout; OK=$RUN/sent.ok; ERR=$RUN/sent.err
  [ -f "$D/turso.env" ] || exit 0
  TURSO_URL=$(read_env_val "$D/turso.env" TURSO_URL)
  TURSO_TOKEN=$(read_env_val "$D/turso.env" TURSO_TOKEN)
fi

# One run per sink. mkdir "$L.d" is atomic; stale-lock recovery is serialized through "$L.rec"
# so two contenders cannot both observe a dead owner and remove a newly-acquired lock.
# "$L" still holds the pid for sync/queue.lua (erase waits for a send) and `lookout sync upgrade`.
mkdir -p "$RUN"
p=$(cat "$L" 2>/dev/null)
if [ -n "$p" ] && [ "$p" != "$$" ] && kill -0 "$p" 2>/dev/null; then exit 0; fi
if ! mkdir "$L.d" 2>/dev/null; then
  if ! mkdir "$L.rec" 2>/dev/null; then
    rp=$(cat "$L.rec/pid" 2>/dev/null)
    if [ -n "$rp" ] && kill -0 "$rp" 2>/dev/null; then exit 0; fi
    sleep 1
    rp=$(cat "$L.rec/pid" 2>/dev/null)
    if [ -n "$rp" ] && kill -0 "$rp" 2>/dev/null; then exit 0; fi
    rm -rf "$L.rec"
    mkdir "$L.rec" 2>/dev/null || exit 0
  fi
  echo $$ > "$L.rec/pid"
  p=$(cat "$L.d/pid" 2>/dev/null)
  if [ -z "$p" ]; then sleep 1; p=$(cat "$L.d/pid" 2>/dev/null); fi
  if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
    rm -rf "$L.rec"; exit 0
  fi
  p2=$(cat "$L" 2>/dev/null)
  if [ -n "$p2" ] && [ "$p2" != "$$" ] && kill -0 "$p2" 2>/dev/null; then
    rm -rf "$L.rec"; exit 0
  fi
  rm -rf "$L.d"
  if ! mkdir "$L.d" 2>/dev/null; then
    rm -rf "$L.rec"; exit 0
  fi
  echo $$ > "$L.d/pid" || { rm -rf "$L.d" "$L.rec"; exit 0; }
  echo $$ > "$L" || { rm -rf "$L.d" "$L.rec"; exit 0; }
  rm -rf "$L.rec"
else
  echo $$ > "$L.d/pid" || { rm -rf "$L.d"; exit 0; }
  echo $$ > "$L" || { rm -rf "$L.d"; exit 0; }
fi

unlock() {
  [ "$(cat "$L" 2>/dev/null)" = "$$" ] && rm -f "$L"
  [ "$(cat "$L.d/pid" 2>/dev/null)" = "$$" ] && rm -rf "$L.d"
  [ "$(cat "$L.rec/pid" 2>/dev/null)" = "$$" ] && rm -rf "$L.rec"
  trap - EXIT HUP INT TERM
}
trap unlock EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# the CA bundle: OpenWrt and Debian keep one file, Alpine/BSD-style systems cert.pem, others only
# the hashed directory
CAO=-CApath; CAV=/etc/ssl/certs
for c in /etc/ssl/certs/ca-certificates.crt /etc/ssl/cert.pem; do
  if [ -s "$c" ]; then CAO=-CAfile; CAV=$c; break; fi
done

# Self-contained Lua 5.1 + nixio runner for one batch:
#   - validates URL, port (1..65535), CR/LF/NUL, and batch JSON before connecting
#   - plain http:// via nixio.socket (no nc needed); https:// & libsql:// via openssl in its own
#     process group with monotonic deadline + hard byte cap (2 MiB) and unlinked 0600 stdin file
#   - strict RFC 9112 HTTP/1.x response parser + low-memory O(n) RFC 8259 JSON Hrana verifier
# Prints one of:
#   ok:
#   bad:<sanitized message>   (complete verified 200 Hrana response with >=1 statement error)
#   err:<sanitized reason>    (transport, deadline, framing, malformed, or incomplete -> keep batch)
SEND_LUA='
local nixio = require "nixio"
require "nixio.util"
local url = os.getenv("S_URL") or ""
local tok = os.getenv("S_TOK") or ""
local bpath = os.getenv("S_BATCH") or ""
local run_dir = os.getenv("S_RUN") or "/tmp/lookout"
local cao, cav = os.getenv("S_CAO") or "-CApath", os.getenv("S_CAV") or "/etc/ssl/certs"
local wait_s = tonumber(os.getenv("S_WAIT") or "30") or 30
if wait_s < 1 then wait_s = 1 end

local MAX_RESP = 2097152
local MAX_REQ  = 4194304
local MAX_DEPTH = 32

local function clean_msg(m)
  m = tostring(m or ""):gsub("[%c]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if #m > 160 then m = m:sub(1, 160) end
  return m
end
local function emit(kind, msg)
  io.write(kind, ":", clean_msg(msg), "\n")
  os.exit(0)
end

local function mono()
  local f = io.open("/proc/uptime", "r")
  if f then
    local s = f:read("*l"); f:close()
    local n = s and tonumber(s:match("^(%d+%.?%d*)"))
    if n then return n end
  end
  return os.time()
end

if url:match("[\r\n%z]") or tok:match("[\r\n%z]") then emit("err", "bad url or token") end
local scheme, rest = url:match("^(%a[%w+%-%.]*)://(.+)$")
if not scheme then emit("err", "bad url") end
scheme = scheme:lower()
if scheme ~= "http" and scheme ~= "https" and scheme ~= "libsql" then emit("err", "bad url") end
local def_p = scheme == "http" and 80 or 443
local host, port_s, prefix, v6
if rest:sub(1, 1) == "[" then
  host, port_s, prefix = rest:match("^%[([%x:%.]+)%]:?(%d*)(/?[^%s]*)$")
  v6 = true
else
  host, port_s, prefix = rest:match("^([%w%.%-]+):?(%d*)(/?[^%s]*)$")
  v6 = false
end
if not host or host == "" then emit("err", "bad host or port") end
local port = port_s ~= "" and tonumber(port_s) or def_p
if not port or port < 1 or port > 65535 then emit("err", "bad host or port") end
prefix = (prefix or ""):gsub("/+$", "")
local hhost = v6 and ("[" .. host .. "]") or host
local host_hdr = hhost .. (port ~= def_p and (":" .. port) or "")

local function is_ip4(h)
  local a, b, c, d = h:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then return false end
  a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
  return a <= 255 and b <= 255 and c <= 255 and d <= 255
end

-- Strict O(n), low-memory RFC 8259 JSON parser
local NULL = {}
local ARR_MT = { __arr = true }
local function is_arr(t) return type(t) == "table" and getmetatable(t) == ARR_MT end
local function is_obj(t) return type(t) == "table" and t ~= NULL and getmetatable(t) ~= ARR_MT end

local function utf8_cp(cp)
  if cp < 0x80 then return string.char(cp)
  elseif cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 64), 0x80 + (cp % 64))
  elseif cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 4096), 0x80 + (math.floor(cp / 64) % 64), 0x80 + (cp % 64))
  else
    return string.char(0xF0 + math.floor(cp / 262144), 0x80 + (math.floor(cp / 4096) % 64),
      0x80 + (math.floor(cp / 64) % 64), 0x80 + (cp % 64))
  end
end

local function parse_json(s)
  local pos, len = 1, #s
  local function ws()
    while pos <= len do
      local b = s:byte(pos)
      if b == 32 or b == 9 or b == 10 or b == 13 then pos = pos + 1 else break end
    end
  end
  local val
  local function str()
    if s:byte(pos) ~= 34 then return nil end
    pos = pos + 1
    local out, run = {}, pos
    while pos <= len do
      local b = s:byte(pos)
      if b == 34 then
        if pos > run then out[#out + 1] = s:sub(run, pos - 1) end
        pos = pos + 1
        return #out == 1 and out[1] or table.concat(out)
      elseif b == 92 then
        if pos > run then out[#out + 1] = s:sub(run, pos - 1) end
        pos = pos + 1
        if pos > len then return nil end
        local e = s:sub(pos, pos); pos = pos + 1
        if e == "\"" or e == "\\" or e == "/" then out[#out + 1] = e
        elseif e == "b" then out[#out + 1] = "\b"
        elseif e == "f" then out[#out + 1] = "\f"
        elseif e == "n" then out[#out + 1] = "\n"
        elseif e == "r" then out[#out + 1] = "\r"
        elseif e == "t" then out[#out + 1] = "\t"
        elseif e == "u" then
          local h = s:sub(pos, pos + 3)
          if not h:match("^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$") then return nil end
          pos = pos + 4
          local cp = tonumber(h, 16)
          if cp >= 0xD800 and cp <= 0xDBFF then
            if s:sub(pos, pos + 1) ~= "\\u" then return nil end
            local h2 = s:sub(pos + 2, pos + 5)
            if not h2:match("^[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]$") then return nil end
            local cp2 = tonumber(h2, 16)
            if cp2 < 0xDC00 or cp2 > 0xDFFF then return nil end
            pos = pos + 6
            cp = 0x10000 + (cp - 0xD800) * 1024 + (cp2 - 0xDC00)
          elseif cp >= 0xDC00 and cp <= 0xDFFF then
            return nil
          end
          out[#out + 1] = utf8_cp(cp)
        else return nil end
        run = pos
      elseif b < 32 then
        return nil
      else
        pos = pos + 1
      end
    end
    return nil
  end
  local function num()
    local start = pos
    if s:byte(pos) == 45 then pos = pos + 1 end
    if pos > len then return nil, false end
    local b = s:byte(pos)
    if b == 48 then
      pos = pos + 1
      local nb = s:byte(pos)
      if nb and nb >= 48 and nb <= 57 then return nil, false end
    elseif b >= 49 and b <= 57 then
      pos = pos + 1
      while pos <= len do
        local nb = s:byte(pos)
        if nb >= 48 and nb <= 57 then pos = pos + 1 else break end
      end
    else
      return nil, false
    end
    if s:byte(pos) == 46 then
      pos = pos + 1
      local nb = s:byte(pos)
      if not nb or nb < 48 or nb > 57 then return nil, false end
      while pos <= len do
        nb = s:byte(pos)
        if nb >= 48 and nb <= 57 then pos = pos + 1 else break end
      end
    end
    local eb = s:byte(pos)
    if eb == 101 or eb == 69 then
      pos = pos + 1
      local sb = s:byte(pos)
      if sb == 43 or sb == 45 then pos = pos + 1 end
      local nb = s:byte(pos)
      if not nb or nb < 48 or nb > 57 then return nil, false end
      while pos <= len do
        nb = s:byte(pos)
        if nb >= 48 and nb <= 57 then pos = pos + 1 else break end
      end
    end
    local n = tonumber(s:sub(start, pos - 1))
    if not n then return nil, false end
    return n, true
  end
  local function arr(depth)
    if depth > MAX_DEPTH then return nil end
    pos = pos + 1; ws()
    local o = setmetatable({ n = 0 }, ARR_MT)
    if s:byte(pos) == 93 then pos = pos + 1; return o end
    while true do
      local v, ok = val(depth + 1); if not ok then return nil end
      o.n = o.n + 1; o[o.n] = v; ws()
      local b = s:byte(pos)
      if b == 93 then pos = pos + 1; return o
      elseif b == 44 then pos = pos + 1; ws()
      else return nil end
    end
  end
  local function obj(depth)
    if depth > MAX_DEPTH then return nil end
    pos = pos + 1; ws()
    local o = {}
    if s:byte(pos) == 125 then pos = pos + 1; return o end
    while true do
      local k = str(); if not k then return nil end
      ws(); if s:byte(pos) ~= 58 then return nil end
      pos = pos + 1; ws()
      local v, ok = val(depth + 1); if not ok then return nil end
      if o[k] ~= nil then return nil end
      o[k] = v; ws()
      local b = s:byte(pos)
      if b == 125 then pos = pos + 1; return o
      elseif b == 44 then pos = pos + 1; ws()
      else return nil end
    end
  end
  val = function(depth)
    ws()
    if pos > len then return nil, false end
    local b = s:byte(pos)
    if b == 34 then local x = str(); return x, x ~= nil
    elseif b == 123 then local x = obj(depth); return x, x ~= nil
    elseif b == 91 then local x = arr(depth); return x, x ~= nil
    elseif s:sub(pos, pos + 3) == "true" then pos = pos + 4; return true, true
    elseif s:sub(pos, pos + 4) == "false" then pos = pos + 5; return false, true
    elseif s:sub(pos, pos + 3) == "null" then pos = pos + 4; return NULL, true
    else return num() end
  end
  local v, ok = val(1); if not ok then return nil end
  ws(); if pos <= len then return nil end
  return v
end

-- Read & validate the queued batch before opening a connection
local bf = io.open(bpath, "rb")
if not bf then emit("err", "cannot read batch") end
local bdata = bf:read(MAX_REQ + 1) or ""; bf:close()
if #bdata == 0 or #bdata > MAX_REQ then emit("err", "bad batch size") end
local bdoc = parse_json(bdata)
if not is_obj(bdoc) or not is_arr(bdoc.requests) or bdoc.requests.n < 1 then
  emit("err", "bad batch json")
end
local req_types = {}
for i = 1, bdoc.requests.n do
  local r = bdoc.requests[i]
  if not is_obj(r) or type(r.type) ~= "string" then emit("err", "bad batch request") end
  req_types[i] = r.type
end

local req_hdr = "POST " .. prefix .. "/v2/pipeline HTTP/1.1\r\nHost: " .. host_hdr ..
  "\r\nAuthorization: Bearer " .. tok ..
  "\r\nContent-Type: application/json\r\nContent-Length: " .. #bdata ..
  "\r\nConnection: close\r\n\r\n"
local req_wire = req_hdr .. bdata

local raw
if scheme == "http" then
  local s = nixio.socket(v6 and "inet6" or "inet", "stream")
  if not s then emit("err", "socket") end
  local deadline = mono() + wait_s
  s:setopt("socket", "rcvtimeo", wait_s); s:setopt("socket", "sndtimeo", wait_s)
  if not s:connect(host, port) then s:close(); emit("err", "refused") end
  if not s:writeall(req_wire) then s:close(); emit("err", "send") end
  local parts, got = {}, 0
  while true do
    local rem = deadline - mono()
    if rem <= 0 then s:close(); emit("err", "timed out") end
    s:setopt("socket", "rcvtimeo", math.max(1, math.ceil(rem)))
    local d, err = s:read(8192)
    if not d then
      s:close()
      emit("err", (err == nixio.const.EAGAIN or err == nixio.const.EWOULDBLOCK) and "timed out" or "read")
    end
    if d == "" then break end
    got = got + #d
    if got > MAX_RESP then s:close(); emit("err", "response too large") end
    parts[#parts + 1] = d
  end
  s:close()
  raw = table.concat(parts)
else
  local tmp = run_dir .. "/.turso-req." .. tostring(nixio.getpid())
  os.remove(tmp)
  local infd = nixio.open(tmp, nixio.open_flags("rdwr", "creat", "excl"), "0600")
  if not infd then emit("err", "cannot create request") end
  os.remove(tmp)
  local okw = infd:writeall(req_wire)
  if not okw then infd:close(); emit("err", "cannot write request") end
  infd:seek(0, "set")

  local r, w = nixio.pipe()
  if not r then infd:close(); emit("err", "pipe") end
  local mk_pgrp = nixio["set" .. "sid"]
  local pid = nixio.fork()
  if pid == 0 then
    if mk_pgrp then mk_pgrp() end
    r:close()
    nixio.dup(infd, nixio.stdin); infd:close()
    nixio.dup(w, nixio.stdout); w:close()
    local null = nixio.open("/dev/null", "w")
    if null then nixio.dup(null, nixio.stderr); null:close() end
    local conn = hhost .. ":" .. tostring(port)
    if v6 or is_ip4(host) then
      nixio.execp("openssl", "s_client", "-quiet", "-connect", conn, "-verify_ip", host, cao, cav, "-verify_return_error")
    else
      nixio.execp("openssl", "s_client", "-quiet", "-connect", conn, "-servername", host, "-verify_hostname", host, cao, cav, "-verify_return_error")
    end
    os.exit(127)
  end
  infd:close(); w:close()
  if not pid then r:close(); emit("err", "fork") end
  local parts, got, why, deadline = {}, 0, nil, mono() + wait_s
  local ev = nixio.poll_flags("in", "hup", "err")
  while true do
    local left = deadline - mono()
    if left <= 0 then why = "timed out"; nixio.kill(-pid, 9); nixio.kill(pid, 9); break end
    local n = nixio.poll({ { fd = r, events = ev } }, math.max(1, math.floor(left * 1000)))
    if n and n > 0 then
      local d = r:read(8192)
      if not d or d == "" then break end
      got = got + #d
      if got > MAX_RESP then why = "response too large"; nixio.kill(-pid, 9); nixio.kill(pid, 9); break end
      parts[#parts + 1] = d
    end
  end
  r:close()
  nixio.waitpid(pid)
  if why then emit("err", why) end
  raw = table.concat(parts)
end

if #raw == 0 then emit("err", "empty response") end

-- Strict RFC 9112 HTTP/1.x response parser
local TCHAR = "^[!#$%%&'\''*+%-.^_`|~%w]+$"
local sep_a = raw:match("^(.-)\r\n\r\n")
if not sep_a then emit("err", "incomplete headers") end
local hdr, body = sep_a, raw:sub(#sep_a + 5)

local first = hdr:match("^([^\r\n]*)") or ""
local code = first:match("^HTTP/1%.[01] (%d%d%d)$") or first:match("^HTTP/1%.[01] (%d%d%d)[ \t][^\r\n]*$")
if code ~= "200" then emit("err", first ~= "" and first or "bad status") end

local cl, te_list = nil, {}
local pos = #first + 3
while pos <= #hdr do
  local line = hdr:match("^([^\r\n]*)", pos) or ""
  local k, v = line:match("^([^:]+):[ \t]*(.-)[ \t]*$")
  if not k or not k:match(TCHAR) then emit("err", "bad header") end
  k = k:lower()
  if k == "content-length" then
    if cl ~= nil then emit("err", "duplicate content-length") end
    cl = v
  elseif k == "transfer-encoding" then
    for tok_te in v:gmatch("[^,]+") do
      local t = tok_te:match("^[ \t]*(.-)[ \t]*$"):lower()
      if t ~= "" then te_list[#te_list + 1] = t end
    end
  end
  pos = pos + #line + 2
end

if #te_list > 0 and cl ~= nil then emit("err", "conflicting framing") end
if #te_list > 0 then
  if #te_list ~= 1 or te_list[1] ~= "chunked" then emit("err", "unsupported transfer-encoding") end
  local out, i, blen = {}, 1, #body
  while true do
    if i > blen then emit("err", "truncated chunk") end
    local hex, ext, e = body:match("^(%x+)([^\r\n]*)\r\n()", i)
    if not hex or #hex > 7 then emit("err", "bad chunk header") end
    if ext ~= "" and not ext:match("^[ \t]*;") then emit("err", "bad chunk ext") end
    local sz = tonumber(hex, 16)
    if not sz then emit("err", "bad chunk size") end
    if sz == 0 then
      while true do
        if body:sub(e, e + 1) == "\r\n" then
          if e + 2 <= blen then emit("err", "trailing chunk bytes") end
          break
        end
        local line, ne = body:match("^([^\r\n]+)\r\n()", e)
        if not line then emit("err", "missing chunk end") end
        local tk = line:match("^([^:]+):")
        if not tk or not tk:match(TCHAR) then emit("err", "bad chunk trailer") end
        e = ne
      end
      break
    end
    if e + sz + 1 > blen then emit("err", "truncated chunk body") end
    if body:sub(e + sz, e + sz + 1) ~= "\r\n" then emit("err", "missing chunk crlf") end
    out[#out + 1] = body:sub(e, e + sz - 1)
    i = e + sz + 2
  end
  body = table.concat(out)
elseif cl ~= nil then
  if not cl:match("^%d+$") then emit("err", "bad content-length") end
  local need = tonumber(cl)
  if #body < need then emit("err", "truncated body") end
  if #body > need then emit("err", "extra body bytes") end
end

local doc = parse_json(body)
if not is_obj(doc) or not is_arr(doc.results) then emit("err", "malformed json") end
if doc.results.n ~= #req_types then emit("err", "incomplete results") end

local first_err
for i = 1, doc.results.n do
  local r = doc.results[i]
  if not is_obj(r) then emit("err", "bad result entry") end
  if r.type == "error" then
    if not is_obj(r.error) then emit("err", "bad error entry") end
    if not first_err then
      first_err = type(r.error.message) == "string" and r.error.message or "statement error"
    end
  elseif r.type == "ok" then
    if not is_obj(r.response) or r.response.type ~= req_types[i] then
      emit("err", "mismatched response type")
    end
  else
    emit("err", "unexpected result type")
  end
end

if first_err then emit("bad", first_err) end
emit("ok", "")
'

mkdir -p "$Q/bad"
for f in "$Q"/*.json; do
  [ -f "$f" ] || continue
  VER=$(S_URL="$TURSO_URL" S_TOK="$TURSO_TOKEN" S_BATCH="$f" S_RUN="$RUN" S_CAO="$CAO" S_CAV="$CAV" S_WAIT="$WAIT" lua -e "$SEND_LUA" 2>/dev/null)
  case "$VER" in
    ok:*)
      rm -f "$f" "$ERR"; date +%s > "$OK" ;;
    bad:*)
      MSG=${VER#bad:}
      # the database moved to table layout 2 (`lookout sync upgrade` on another router): write
      # layout 2 from now on (the collector rewrites what is still queued at its next save).
      # A day-summary batch (*d.json) is only INSERT OR REPLACE, so it is kept and sent again.
      if [ "$(cat "$LAYOUT" 2>/dev/null)" != 2 ] && printf '%s\n' "$MSG" | grep -q -e 'ON CONFLICT clause' -e 'NOT NULL constraint failed: [a-z]*\.router'; then
        echo 2 > "$LAYOUT"
        logger -t lookout "the cloud database uses table layout 2; switching"
        case "$f" in *d.json) break ;; esac
      fi
      mv "$f" "$Q/bad/"; ls -t "$Q"/bad/* 2>/dev/null | tail -n +6 | while read -r x; do rm -f "$x"; done
      logger -t lookout "turso rejected a batch: $MSG" ;;
    *)
      MSG=${VER#err:}
      echo "$(date +%s) ${MSG:-empty response}" > "$ERR"; break ;;
  esac
done
unlock
