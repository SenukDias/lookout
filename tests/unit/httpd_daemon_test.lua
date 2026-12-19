-- router/httpd.lua --daemon (the OpenWrt package's web server): one process, a poll loop over
-- every connection. Concurrent connections, the slow paths that must not hold the loop (a wrong
-- key's delay, the wait for a fresh state document, a child for a POST), the delta protocol and
-- the event stream, files that exist only as <file>.gz, and the limits. The request parser is
-- the one httpd_test.lua covers behind tcpsvd; a few of its refusals are checked here again.
local T = ...
local nixio = require "nixio"
local fs = require "nixio.fs"
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function now() local s, us = nixio.gettimeofday(); return s + us / 1e6 end
local function nap(s) nixio.nanosleep(math.floor(s), math.floor((s % 1) * 1e9)) end
local PIN = nixio.poll_flags("in")
local COOKIE = "Cookie: lookout_key=k3y\r\n"

-- a bundle dir: the repository's router/ files, with settings of its own
local function bundle()
  local d = T.tmpdir()
  os.execute("for f in " .. q(T.ROOT .. "/router") .. "/*; do ln -s \"$f\" " .. q(d) .. "/; done; mkdir -p " .. q(d .. "/run") .. " " .. q(d .. "/data"))
  T.writef(d .. "/lookout.conf", ("config lookout 'main'\n\toption profile 'generic'\n\toption run_dir '%s/run'\n\toption data_dir '%s/data'\n\nconfig setup 'setup'\n\toption state 'complete'\n"):format(d, d))
  T.writef(d .. "/data/key", "k3y\n")
  return d
end
local nport = 0
local function port()
  nport = nport + 1
  return 22000 + (os.time() * 7 + nixio.getpid() * 3 + nport * 11) % 8000
end
-- from: the client's own address (another address of the loopback network: a client that is not
-- this router itself, as the daemon sees it)
local function connect(p, from)
  local s = nixio.socket("inet", "stream")
  if from and not s:bind(from, 0) then s:close(); return nil end
  if not s:connect("127.0.0.1", p) then s:close(); return nil end
  return s
end
local function md5_8(path) return (T.sh("md5sum " .. q(path)):match("^(%x%x%x%x%x%x%x%x)")) end
-- bytes from s until done(buf) is true, the peer closes (closed = true) or secs pass
local function recv(s, done, secs)
  local buf, deadline = "", now() + (secs or 5)
  s:setblocking(false)
  while not (done and done(buf)) do
    local left = deadline - now()
    if left <= 0 then return buf, false, true end
    if nixio.poll({ { fd = s, events = PIN } }, math.ceil(left * 1000)) then
      local x = s:read(65536)
      if x == "" then return buf, true end
      if x then buf = buf .. x end
    end
  end
  return buf, false
end
-- one whole response on a connection that stays open: head, body
local function response(s, secs)
  local buf = recv(s, function(b)
    local e = b:find("\r\n\r\n", 1, true)
    if not e then return false end
    local code = b:match("^HTTP/1%.%d (%d+)")
    if code == "204" or code == "304" then return true end
    local cl = tonumber(b:match("\r\nContent%-Length: (%d+)"))
    return cl and #b >= e + 3 + cl
  end, secs)
  local e = buf:find("\r\n\r\n", 1, true)
  if not e then return buf, "" end
  return buf:sub(1, e + 3), buf:sub(e + 4)
end
-- a request on a connection of its own, read until the server closes it: answer, seconds
local function get(p, raw, secs)
  local s = assert(connect(p), "connect")
  local t0 = now()
  s:write(raw)
  local buf = recv(s, nil, secs or 8)
  s:close()
  return buf, now() - t0
end
-- run fn(port, dir) against a daemon started in dir with env; the daemon is stopped afterwards
local function daemon(d, env, fn)
  local p = port()
  local pidf = d .. "/daemon.pid"
  os.execute("cd " .. q(d) .. " && (env -i PATH=$PATH LOOKOUT_BASE=" .. q(d) .. " " .. (env or "") ..
             " lua httpd.lua --daemon 127.0.0.1:" .. p .. " > " .. q(d .. "/daemon.log") .. " 2>&1 & echo $! > " .. q(pidf) .. ")")
  local pid
  for _ = 1, 50 do
    pid = tonumber((T.readf(pidf) or ""):match("%d+"))
    local s = pid and connect(p)
    if s then s:close(); break end
    nap(0.1)
  end
  local ok, err = pcall(fn, p, d, pid)
  if pid then nixio.kill(pid, 15) end
  if not ok then error(tostring(err) .. "\n  daemon log: " .. (T.readf(d .. "/daemon.log") or ""), 0) end
end
local function count(out, name)
  local head = out:match("^(.-)\r\n\r\n") or out
  local n = 0; for _ in ("\n" .. head):gmatch("\n" .. name:gsub("%-", "%%-") .. ": ") do n = n + 1 end
  return n
end
local function forks() return tonumber((T.readf("/proc/stat") or ""):match("\nprocesses (%d+)")) end
-- The collector writes the document, then its delta, two seconds after the last pair. Here the
-- pairs follow each other within a second, so the delta goes first: a reader that sees the new
-- document never finds the previous delta beside it.
local function put_state(d, ts, up, delta)
  if delta then
    T.writef(d .. "/run/state-delta.json.tmp", ('{"delta":1,"from":"%d-%d","to":"%d-%d","set":{"ts":%d,"router":{"uptime_s":%d}}}'):format(ts - 2, up - 2, ts, up, ts, up))
    os.rename(d .. "/run/state-delta.json.tmp", d .. "/run/state-delta.json")
  else
    os.remove(d .. "/run/state-delta.json")
  end
  T.writef(d .. "/run/state.json.tmp", ('{"schema":2,"ts":%d,"router":{"uptime_s":%d},"devices":[],"pad":"%s"}'):format(ts, up, string.rep("x", ts % 97)))
  os.rename(d .. "/run/state.json.tmp", d .. "/run/state.json")
end
local SEC = { "X-Frame-Options", "X-Content-Type-Options", "Referrer-Policy" }

T.test("httpd daemon: one process serves pages and the API on many connections, with the security headers", function()
  daemon(bundle(), "", function(p, d, pid)
    put_state(d, 100, 50, true)
    local a, b = assert(connect(p)), assert(connect(p))
    -- two requests on one connection, a third on another in between
    a:write("GET /index.html HTTP/1.1\r\nHost: x\r\n\r\n")
    local h1, body1 = response(a)
    T.match(h1, "^HTTP/1%.1 200 OK"); T.match(h1, "\r\nConnection: keep%-alive\r\n"); T.match(body1, 'src="app%.js%?v=' .. md5_8(d .. "/www/app.js") .. '"')
    for _, h in ipairs(SEC) do T.eq(count(h1, h), 1, "static " .. h) end
    b:write("GET /api/x?op=state HTTP/1.1\r\nHost: x\r\n" .. COOKIE .. "\r\n")
    local h2, body2 = response(b)
    T.match(h2, "^HTTP/1%.1 200 OK"); T.match(body2, '"ts":100'); T.match(body2, '"you":{"ip":"127%.0%.0%.1"}')
    T.match(h2, "\r\nX%-Lookout%-Push: 1\r\n", "the daemon says it can push")
    for _, h in ipairs(SEC) do T.eq(count(h2, h), 1, "api " .. h) end
    a:write("GET /api/x?op=doctor HTTP/1.1\r\nHost: x\r\n" .. COOKIE .. "\r\n")
    T.match((response(a)), "^HTTP/1%.1 404", "the second request on the first connection")
    -- two requests sent at once are answered in order
    b:write("GET /app.js HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\nGET /nope.js HTTP/1.1\r\nHost: x\r\n\r\n")
    local h3, rest = response(b)
    T.match(h3, "^HTTP/1%.1 200 OK"); T.match(h3, "\r\nContent%-Encoding: gzip\r\n")
    local cl = tonumber(h3:match("Content%-Length: (%d+)"))
    local tail = rest:sub(cl + 1)
    if not tail:find("\r\n\r\n", 1, true) then tail = tail .. select(1, response(b)) end
    T.match(tail, "^HTTP/1%.1 404 Not Found")
    a:close(); b:close()
    -- the page addresses, a POST through a child, and what is refused
    T.match((get(p, "GET /devices HTTP/1.0\r\n\r\n")), "^HTTP/1.0 200 OK.*Content%-Type: text/html")
    local body = '{"key":"k3y"}'
    local out = get(p, "POST /api/x?op=login HTTP/1.0\r\nContent-Type: application/json\r\nContent-Length: " .. #body .. "\r\n\r\n" .. body)
    T.match(out, "^HTTP/1.0 200 OK"); T.match(out, "Set%-Cookie: lookout_key=k3y;"); T.match(out, "HttpOnly; SameSite=Strict")
    for _, h in ipairs(SEC) do T.eq(count(out, h), 1, "child " .. h) end
    T.match((get(p, "POST /api/x?op=login HTTP/1.0\r\nContent-Type: text/plain\r\nContent-Length: " .. #body .. "\r\n\r\n" .. body)), "^HTTP/1.0 403", "a POST without the JSON type or X-Lookout")
    T.match((get(p, "POST /index.html HTTP/1.0\r\nContent-Length: 0\r\n\r\n")), "^HTTP/1.0 405")
    T.match((get(p, "GET /../lookout.conf HTTP/1.0\r\n\r\n")), "^HTTP/1.0 404")
    T.match((get(p, "GET /%2e%2e/lookout.conf HTTP/1.0\r\n\r\n")), "^HTTP/1.0 404")
    T.match((get(p, "GET /" .. string.rep("a", 9000) .. " HTTP/1.0\r\n\r\n")), "^HTTP/1.0 414")
    T.match((get(p, "GET / HTTP/1.0\r\nX-Big: " .. string.rep("b", 9000) .. "\r\n\r\n")), "^HTTP/1.0 431")
    T.match((get(p, "GET / HTTP/1.1\r\n\r\n")), "^HTTP/1%.[01] 400", "HTTP/1.1 without Host")
    T.match((get(p, "POST /api/x?op=login HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n")), "^HTTP/1%.[01] 501")
    local smuggled = "GET /index.html HTTP/1.1\r\nHost: x\r\n\r\n"
    out = get(p, "GET /index.html HTTP/1.1\r\nHost: x\r\nContent-Length: " .. #smuggled .. "\r\n\r\n" .. smuggled)
    T.match(out, "^HTTP/1%.1 400 Bad Request\r\n"); T.ok(not out:find("HTTP/1.1 200", 1, true), "a GET's body is not read as a request")
    T.match((get(p, "POST /api/x?op=login HTTP/1.0\r\nContent-Type: application/json\r\nContent-Length: 20000\r\n\r\n" .. string.rep("x", 20000))), "^HTTP/1.0 413")
    T.ok(nixio.kill(pid, 0), "still the same process")
    T.eq(T.readf(d .. "/daemon.log"), "", "nothing on stderr")
  end)
end)

T.test("httpd daemon: a wrong key's delay, a stale state's wait and a child do not hold up other connections", function()
  daemon(bundle(), "", function(p, d)
    put_state(d, 100, 50, false)
    local good = "GET /api/x?op=state HTTP/1.0\r\n" .. COOKIE .. "\r\n"
    T.match((get(p, good)), "^HTTP/1.0 200 OK")
    -- (1) a wrong cookie: 401 after a second, in-process
    local slow = assert(connect(p)); local t0 = now()
    slow:write("GET /api/x?op=state HTTP/1.0\r\nCookie: lookout_key=wrong\r\n\r\n")
    -- (2) a wrong key at sign-in: 401 after a second, in a child
    local child = assert(connect(p))
    local body = '{"key":"nope"}'
    child:write("POST /api/x?op=login HTTP/1.0\r\nContent-Type: application/json\r\nContent-Length: " .. #body .. "\r\n\r\n" .. body)
    nap(0.1)
    for i = 1, 5 do
      local out, took = get(p, i % 2 == 0 and good or "GET /kit.js HTTP/1.0\r\n\r\n")
      T.match(out, "^HTTP/1.0 200 OK"); T.ok(took < 0.5, "answered in " .. took .. " s while two slow requests wait")
    end
    local out = recv(slow, nil, 5)
    T.match(out, "^HTTP/1.0 401"); T.ok(now() - t0 >= 0.9, "the wrong key waited: " .. (now() - t0))
    T.match((recv(child, nil, 5)), "^HTTP/1.0 401")
    slow:close(); child:close()
    -- (3) a state document the collector has not refreshed: the wait for a new one (up to 2.5 s)
    fs.utimes(d .. "/run/state.json", os.time() - 30, os.time() - 30)
    local stale = assert(connect(p)); t0 = now()
    stale:write(good)
    nap(0.1)
    local o2, took = get(p, "GET /kit.js HTTP/1.0\r\n\r\n")
    T.match(o2, "^HTTP/1.0 200 OK"); T.ok(took < 0.5, "a page file in " .. took .. " s during the wait")
    T.match((recv(stale, nil, 6)), "^HTTP/1.0 200 OK"); T.ok(now() - t0 >= 2, "waited for a fresh document: " .. (now() - t0))
    stale:close()
    -- a client that sends half a head holds nothing but its own connection
    local half = assert(connect(p))
    half:write("GET / HTTP/1.1\r\nHost: x\r\n")
    T.match((get(p, good)), "^HTTP/1.0 200 OK")
    half:close()
  end)
end)

T.test("httpd daemon: since=<id> answers the delta, 204 or the document; no fork on the way", function()
  daemon(bundle(), "", function(p, d)
    put_state(d, 100, 50, true)
    local s = assert(connect(p))
    local function ask(query)
      s:write("GET /api/x?op=state" .. query .. " HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n" .. COOKIE .. "\r\n")
      return response(s)
    end
    local h, body = ask("&since=98-48")
    T.match(h, "^HTTP/1%.1 200 OK"); T.match(h, "\r\nX%-Lookout%-Delta: 1\r\n")
    T.ok(not h:find("Content-Encoding", 1, true), "a small delta is sent as it is")
    T.eq(body, T.readf(d .. "/run/state-delta.json"))
    h = ask("&since=100-50")
    T.match(h, "^HTTP/1%.1 204 "); T.ok(not h:find("\r\nETag:", 1, true), "204 for the delta's target names no document revision")
    h, body = ask("&since=1-1")
    T.match(h, "^HTTP/1%.1 200 OK"); T.ok(not h:find("X-Lookout-Delta", 1, true)); T.match(body, '^{"you":')
    local etag = h:match("\r\nETag: (%S+)\r\n")
    T.ok(etag, "the document has a revision")
    -- a delta older than the document is not offered
    fs.utimes(d .. "/run/state-delta.json", os.time() - 5, os.time() - 5)
    h = ask("&since=98-48")
    T.ok(not h:find("X-Lookout-Delta", 1, true), "an old delta is left alone")
    -- unfinished bytes are never a delta
    T.writef(d .. "/run/state-delta.json", '{"delta":1,"from":"98-48","to":"100-50","set":{"ts":1')
    h = ask("&since=98-48")
    T.ok(not h:find("X-Lookout-Delta", 1, true), "a cut-off delta is left alone")
    -- 60 polls of each kind: not one process started
    put_state(d, 102, 52, true)
    ask("&since=100-50")
    local before = forks()
    for _ = 1, 60 do
      h = ask("&since=100-50"); T.match(h, "X%-Lookout%-Delta: 1")
      h = ask("&since=102-52"); T.match(h, "^HTTP/1%.1 204 ")
      s:write("GET /kit.js HTTP/1.1\r\nHost: x\r\nIf-None-Match: \"x\"\r\n\r\n"); T.match((response(s)), "^HTTP/1%.1 200 OK")
    end
    T.eq(forks() - before, 0, "forks during 180 hot-path requests")
    s:close()
  end)
end)

T.test("httpd daemon: op=events streams each delta, says resync when there is none, and is closed to a wrong key", function()
  daemon(bundle(), "LOOKOUT_HTTPD_MAX_STREAMS=1", function(p, d)
    put_state(d, 100, 50, true)
    local s = assert(connect(p))
    -- the page holds the document before this one: the stream opens with the tick it missed
    s:write("GET /api/x?op=events&since=98-48 HTTP/1.1\r\nHost: x\r\n" .. COOKIE .. "\r\n")
    local head = recv(s, function(b) return b:find("event: delta\ndata: {[^\n]*}\n\n") end, 3)
    T.match(head, "^HTTP/1%.1 200 OK"); T.match(head, "\r\nContent%-Type: text/event%-stream\r\n"); T.match(head, "\r\nCache%-Control: no%-store\r\n")
    for _, h in ipairs(SEC) do T.eq(count(head, h), 1, "stream " .. h) end
    T.match(head, 'event: delta\ndata: {"delta":1,"from":"98%-48","to":"100%-50"')
    put_state(d, 102, 52, true)
    local ev = recv(s, function(b) return b:find("event: delta\ndata: {[^\n]*}\n\n") end, 4)
    T.match(ev, 'event: delta\ndata: {"delta":1,"from":"100%-50","to":"102%-52"')
    put_state(d, 104, 54, false)
    ev = recv(s, function(b) return b:find("event: resync\n", 1, true) end, 4)
    T.match(ev, "event: resync\ndata: {}\n\n")
    -- a second stream is refused while the first is open; other requests are not
    local out = get(p, "GET /api/x?op=events HTTP/1.0\r\n" .. COOKIE .. "\r\n", 3)
    T.match(out, "^HTTP/1.0 503"); T.match(out, '"error":"busy"')
    T.match((get(p, "GET /api/x?op=state HTTP/1.0\r\n" .. COOKIE .. "\r\n")), "^HTTP/1.0 200 OK")
    s:close()
    T.match((get(p, "GET /api/x?op=events HTTP/1.0\r\nCookie: lookout_key=wrong\r\n\r\n", 4)), "^HTTP/1.0 401")
    -- the stream's place is free again once the client has gone
    put_state(d, 106, 56, true)
    nap(1.2)
    local s2 = assert(connect(p))
    s2:write("GET /api/x?op=events&since=1-1 HTTP/1.1\r\nHost: x\r\n" .. COOKIE .. "\r\n")
    local o2 = recv(s2, function(b) return b:find("event: resync\n", 1, true) end, 3)
    T.match(o2, "^HTTP/1%.1 200 OK"); T.match(o2, "event: resync\n", "a page holding some other document is told to ask again")
    s2:close()
  end)
  -- behind tcpsvd there is no stream to hold: the page keeps asking op=state
  local d = bundle()
  T.writef(d .. "/req", "GET /api/x?op=events HTTP/1.0\r\n" .. COOKIE .. "\r\n")
  local out = T.sh("cd " .. q(d) .. " && env -i PATH=$PATH LOOKOUT_BASE=" .. q(d) .. " lua httpd.lua < " .. q(d .. "/req") .. " 2>&1")
  T.match(out, "^HTTP/1.0 404"); T.match(out, '"error":"push"')
end)

-- a www/ whose larger files exist only compressed, as the package ships them
local function gz_www(d)
  local w = d .. "/gzwww"
  os.execute("mkdir -p " .. q(w))
  local js = "/* big */\n" .. string.rep("function f(a, b) { return a + b; }\n", 200)
  T.writef(w .. "/big.js", js)
  T.writef(w .. "/big.css", string.rep("a { color: red; }\n", 200))
  T.writef(w .. "/small.js", "var x = 1;\n")
  T.writef(w .. "/index.html", '<html><script src="big.js?v=abcd1234"></script><script src="small.js"></script><link rel="stylesheet" href="big.css"></html>\n' .. string.rep("<!-- pad -->\n", 100))
  os.execute("cd " .. q(w) .. " && gzip -9 big.js big.css")
  return w, js
end

T.test("httpd daemon: a file that exists only as <file>.gz is served compressed as it is, unpacked for a client that needs it", function()
  local d = bundle()
  local w, js = gz_www(d)
  daemon(d, "LOOKOUT_WWW=" .. q(w), function(p)
    local gz = T.readf(w .. "/big.js.gz")
    local v = md5_8(w .. "/big.js.gz")
    T.eq(fs.stat(w .. "/big.js"), nil)
    local s = assert(connect(p))
    s:write("GET /big.js HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip, deflate\r\n\r\n")
    local h, body = response(s)
    T.match(h, "^HTTP/1%.1 200 OK"); T.match(h, "\r\nContent%-Encoding: gzip\r\n"); T.match(h, "\r\nVary: Accept%-Encoding\r\n")
    T.match(h, "\r\nContent%-Type: text/javascript"); T.match(h, "\r\nCache%-Control: no%-cache\r\n")
    T.eq(body, gz, "the file's own bytes")
    for _, name in ipairs(SEC) do T.eq(count(h, name), 1, name) end
    local etag = h:match("\r\nETag: (%S+)\r\n")
    local lm = h:match("\r\nLast%-Modified: ([^\r]+)\r\n")
    -- before a page named it, no address of the file is known to be its version
    s:write("GET /big.js?v=" .. v .. " HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\n")
    T.match((response(s)), "\r\nCache%-Control: no%-cache\r\n")
    s:write("GET /big.js HTTP/1.1\r\nHost: x\r\nIf-None-Match: " .. etag .. "\r\n\r\n")
    T.match((response(s)), "^HTTP/1%.1 304 ")
    -- the file's time alone does not make it the same file (two releases of a package can share
    -- it): with a tag sent, only the tag decides
    s:write("GET /big.js HTTP/1.1\r\nHost: x\r\nIf-None-Match: \"other\"\r\nIf-Modified-Since: " .. lm .. "\r\n\r\n")
    T.match((response(s)), "^HTTP/1%.1 200 ")
    s:write("GET /big.js HTTP/1.1\r\nHost: x\r\nIf-Modified-Since: " .. lm .. "\r\n\r\n")
    T.match((response(s)), "^HTTP/1%.1 304 ")
    s:write("HEAD /big.js HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\n")
    h = recv(s, function(b) return b:find("\r\n\r\n", 1, true) end, 3)
    T.match(h, "\r\nContent%-Length: " .. #gz .. "\r\n"); T.ok(h:match("\r\n\r\n$"), "HEAD has no body")
    -- no Accept-Encoding: the plain text (twice: the second from the cache)
    for _ = 1, 2 do
      s:write("GET /big.js HTTP/1.1\r\nHost: x\r\n\r\n")
      h, body = response(s)
      T.match(h, "^HTTP/1%.1 200 OK"); T.ok(not h:find("Content-Encoding", 1, true), "plain for a client without gzip")
      T.eq(body, js)
    end
    -- the page names each file by its content (the .gz's when that is all there is), in place of
    -- what the build wrote; that address, and no other, never changes
    local f0 = forks()
    s:write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    h, body = response(s)
    T.match(body, 'src="big%.js%?v=' .. v .. '"'); T.match(body, 'href="big%.css%?v=' .. md5_8(w .. "/big.css.gz") .. '"')
    T.match(body, 'src="small%.js%?v=' .. md5_8(w .. "/small.js") .. '"')
    s:write("GET /big.js?v=" .. v .. " HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\n")
    T.match((response(s)), "\r\nCache%-Control: public, max%-age=31536000, immutable\r\n", "a versioned address never changes")
    for _, wrong in ipairs({ "abcd1234", tostring(fs.stat(w .. "/big.js.gz", "mtime")), v .. "0" }) do
      s:write("GET /big.js?v=" .. wrong .. " HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\n")
      T.match((response(s)), "\r\nCache%-Control: no%-cache\r\n", wrong)
    end
    -- the same content with the same time and size, in a new file: the old address is not it
    f0 = forks()
    for _ = 1, 3 do
      s:write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
      h, body = response(s)
      T.match(body, 'src="big%.js%?v=' .. v .. '"')
    end
    T.eq(forks() - f0, 0, "the versions are worked out once, not per page")
    local mt = fs.stat(w .. "/big.js.gz", "mtime")
    local changed = js:gsub("a %+ b", "a - b")
    T.writef(w .. "/new.js", changed)
    os.execute("cd " .. q(w) .. " && gzip -9 new.js && mv new.js.gz big.js.gz")
    fs.utimes(w .. "/big.js.gz", mt, mt)
    local v2 = md5_8(w .. "/big.js.gz")
    T.ok(v2 ~= v, "another content")
    s:write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
    h, body = response(s)
    T.match(body, 'src="big%.js%?v=' .. v2 .. '"', "a replaced file with the old one's time gets a new address")
    s:write("GET /big.js?v=" .. v .. " HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\n")
    T.match((response(s)), "\r\nCache%-Control: no%-cache\r\n")
    s:write("GET /big.js HTTP/1.1\r\nHost: x\r\nIf-None-Match: " .. etag .. "\r\n\r\n")
    h, body = response(s)
    T.match(h, "^HTTP/1%.1 200 ", "and the old tag is not it either")
    js = changed
    s:write("GET /small.js HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\n")
    h, body = response(s)
    T.eq(body, "var x = 1;\n"); T.ok(not h:find("Content-Encoding", 1, true))
    s:write("GET /missing.js HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\n")
    T.match((response(s)), "^HTTP/1%.1 404 ")
    s:close()
  end)
  -- the same files behind tcpsvd (one connection on stdin)
  T.writef(d .. "/req", "GET /big.js HTTP/1.0\r\nAccept-Encoding: gzip\r\n\r\n")
  local out = T.sh("cd " .. q(d) .. " && env -i PATH=$PATH LOOKOUT_BASE=" .. q(d) .. " LOOKOUT_WWW=" .. q(w) .. " lua httpd.lua < " .. q(d .. "/req") .. " 2>&1")
  T.match(out, "^HTTP/1.0 200 OK"); T.match(out, "\r\nContent%-Encoding: gzip\r\n")
  T.eq(out:match("\r\n\r\n(.*)$"), T.readf(w .. "/big.js.gz"))
  T.writef(d .. "/req", "GET /big.js HTTP/1.0\r\n\r\n")
  out = T.sh("cd " .. q(d) .. " && env -i PATH=$PATH LOOKOUT_BASE=" .. q(d) .. " LOOKOUT_WWW=" .. q(w) .. " lua httpd.lua < " .. q(d .. "/req") .. " 2>&1")
  T.eq(out:match("\r\n\r\n(.*)$"), js)
end)

T.test("httpd daemon: the limits: a slow head, an idle connection, connections per client, children at once", function()
  daemon(bundle(), "LOOKOUT_HTTPD_HEAD_S=1 LOOKOUT_HTTPD_KEEP_S=1 LOOKOUT_HTTPD_MAX_PER_IP=3 LOOKOUT_HTTPD_MAX_CHILDREN=1", function(p, d)
    put_state(d, 100, 50, false)
    -- the head must arrive within HEAD_S: 408, while another connection is served
    local slow = assert(connect(p)); local t0 = now()
    slow:write("GET / HTTP/1.0\r\nHost: x\r\n")
    T.match((get(p, "GET /kit.js HTTP/1.0\r\n\r\n")), "^HTTP/1.0 200 OK")
    local out = recv(slow, nil, 4)
    T.match(out, "^HTTP/1.0 408"); T.ok(now() - t0 < 3, "cut off after " .. (now() - t0) .. " s")
    slow:close()
    -- an idle keep-alive connection is closed after KEEP_S, without an answer
    local idle = assert(connect(p))
    idle:write("GET /kit.js HTTP/1.1\r\nHost: x\r\n\r\n")
    local h = response(idle)
    T.match(h, "\r\nKeep%-Alive: timeout=1, max=%d+\r\n")
    local rest, closed = recv(idle, nil, 4)
    T.eq(rest, ""); T.ok(closed, "closed by the server")
    idle:close()
    -- at most MAX_PER_IP connections from one address: the next is closed at once
    local held = {}
    local other = "127.0.0.2"
    for i = 1, 3 do held[i] = assert(connect(p, other)); held[i]:write("GET /kit.js HTTP/1.1\r\nHost: x\r\n\r\n"); T.match((response(held[i])), "^HTTP/1%.1 200") end
    local extra = assert(connect(p, other))
    extra:write("GET /kit.js HTTP/1.0\r\n\r\n")
    local got, gone = recv(extra, nil, 2)
    T.eq(got, ""); T.ok(gone, "the fourth connection is closed")
    extra:close()
    -- this router itself (a tunnel or a proxy on it brings every remote viewer from 127.0.0.1) is
    -- not held to that number
    local own = {}
    for i = 1, 5 do own[i] = assert(connect(p)); own[i]:write("GET /kit.js HTTP/1.1\r\nHost: x\r\n\r\n"); T.match((response(own[i])), "^HTTP/1%.1 200") end
    for i = 1, 5 do own[i]:close() end
    for i = 1, 3 do held[i]:close() end
    nap(0.3)
    local again = assert(connect(p, other))
    again:write("GET /kit.js HTTP/1.0\r\n\r\n")
    T.match((recv(again, nil, 3)), "^HTTP/1.0 200 OK", "room again once they are closed")
    again:close()
    -- one child at a time here: a second slow request is told to come back, not queued
    local body = '{"key":"nope"}'
    local login = "POST /api/x?op=login HTTP/1.0\r\nContent-Type: application/json\r\nContent-Length: " .. #body .. "\r\n\r\n" .. body
    local a = assert(connect(p)); a:write(login)
    nap(0.2)
    out = get(p, login, 3)
    T.match(out, "^HTTP/1.0 503"); T.match(out, "\r\nRetry%-After: 1\r\n"); T.match(out, '"error":"busy"')
    T.match((recv(a, nil, 4)), "^HTTP/1.0 401")
    a:close()
    nap(0.5)
    T.match((get(p, login, 4)), "^HTTP/1.0 401", "the child was reaped: the next one runs")
    -- quick requests one after another: a child that has answered and left no longer counts, even
    -- before the loop's own sweep (every 0.2 s) has come round
    nap(0.5)
    for i = 1, 6 do
      out = get(p, "GET /api/x?op=nosuch HTTP/1.0\r\n" .. COOKIE .. "\r\n", 3)
      T.ok(out ~= "" and not out:find('"error":"busy"', 1, true), "request " .. i .. " of a quick run answered: " .. out:sub(1, 40))
      nap(0.05)
    end
  end)
end)

T.test("httpd daemon: settings changed under it are read again", function()
  local d = bundle()
  daemon(d, "", function(p)
    put_state(d, 100, 50, false)
    local good = "GET /api/x?op=state&fast=1 HTTP/1.0\r\n" .. COOKIE .. "\r\n"
    T.match((get(p, good)), '"ts":100')
    os.execute("mkdir -p " .. q(d .. "/run2"))
    T.writef(d .. "/run2/state.json", '{"schema":2,"ts":777,"router":{"uptime_s":1},"devices":[]}')
    nap(1.1)
    T.writef(d .. "/lookout.conf", ("config lookout 'main'\n\toption profile 'generic'\n\toption run_dir '%s/run2'\n\toption data_dir '%s/data'\n\nconfig setup 'setup'\n\toption state 'complete'\n"):format(d, d))
    nap(1.1)
    T.match((get(p, good)), '"ts":777', "the new run directory")
  end)
end)
