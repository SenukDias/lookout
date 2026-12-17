-- router/httpd.lua (the web server on firmware without uhttpd; root on the Airtel tarball): the
-- request is read with limits (line length, header count, a deadline for the head), and every
-- answer carries edge.HEADERS once, static files and API answers alike.
local T = ...
local nixio = require "nixio"
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

-- a bundle dir: the repository's router/ files, with settings of its own
local function bundle()
  local d = T.tmpdir()
  os.execute("for f in " .. q(T.ROOT .. "/router") .. "/*; do ln -s \"$f\" " .. q(d) .. "/; done; mkdir -p " .. q(d .. "/run") .. " " .. q(d .. "/data"))
  T.writef(d .. "/lookout.conf", ("config lookout 'main'\n\toption profile 'generic'\n\toption run_dir '%s/run'\n\toption data_dir '%s/data'\n\nconfig setup 'setup'\n\toption state 'complete'\n"):format(d, d))
  T.writef(d .. "/data/key", "k3y\n")
  return d
end
-- send raw bytes (a file) to httpd.lua; returns the answer and the seconds it took
local function serve(d, raw, env)
  local f = d .. "/req"; T.writef(f, raw)
  local t0 = nixio.gettimeofday()
  local out = T.sh("cd " .. q(d) .. " && env -i PATH=$PATH LOOKOUT_BASE=" .. q(d) .. " " .. (env or "") .. " lua httpd.lua < " .. q(f) .. " 2>&1")
  return out, nixio.gettimeofday() - t0
end
local function count(out, name)
  local head = out:match("^(.-)\r\n\r\n") or out
  local n = 0; for _ in ("\n" .. head):gmatch("\n" .. name:gsub("%-", "%%-") .. ": ") do n = n + 1 end
  return n
end
local SEC = { "X-Frame-Options", "X-Content-Type-Options", "Referrer-Policy" }

T.test("httpd: static files and API answers carry the security headers once each", function()
  local d = bundle()
  local out = serve(d, "GET /index.html HTTP/1.0\r\nHost: x\r\n\r\n")
  T.match(out, "^HTTP/1.0 200 OK")
  for _, h in ipairs(SEC) do T.eq(count(out, h), 1, "static " .. h) end
  T.match(out, "\r\nX%-Frame%-Options: DENY\r\n"); T.match(out, "\r\nReferrer%-Policy: same%-origin\r\n")
  out = serve(d, "GET /api/x?op=doctor HTTP/1.0\r\nCookie: lookout_key=k3y\r\n\r\n")
  T.match(out, "^HTTP/1.0 404")
  for _, h in ipairs(SEC) do T.eq(count(out, h), 1, "api " .. h) end
  -- a POST body is read through the same bounded reader
  local body = '{"key":"k3y"}'
  out = serve(d, "POST /api/x?op=login HTTP/1.0\r\nContent-Type: application/json\r\nContent-Length: " .. #body .. "\r\n\r\n" .. body)
  T.match(out, "^HTTP/1.0 200 OK"); T.match(out, "Set%-Cookie: lookout_key=k3y;")
  out = serve(d, "GET /nope.html HTTP/1.0\r\n\r\n")
  T.match(out, "^HTTP/1.0 404"); T.eq(count(out, "X-Frame-Options"), 1)
end)

-- the dashboard's pages have their own addresses (/devices, /settings: www/app.js SLUG); like uhttpd's
-- -E /index.html, an address with no file and no dot is the dashboard, which reads the page from it
T.test("httpd: a page address is the dashboard, a missing file is still 404", function()
  local d = bundle()
  for _, p in ipairs({ "/devices", "/settings", "/devices/" }) do
    local out = serve(d, "GET " .. p .. " HTTP/1.0\r\nHost: x\r\n\r\n")
    T.match(out, "^HTTP/1.0 200 OK", p); T.match(out, "Content%-Type: text/html", p); T.match(out, 'src="app%.js%?v=%d+"', p)
  end
  T.match(serve(d, "GET /app.js HTTP/1.0\r\n\r\n"), "Content%-Type: text/javascript")
  T.match(serve(d, "GET /nope.js HTTP/1.0\r\n\r\n"), "^HTTP/1.0 404")
end)

T.test("httpd: a long request line, a long header, too many headers are refused", function()
  local d = bundle()
  T.match((serve(d, "GET /" .. string.rep("a", 9000) .. " HTTP/1.0\r\n\r\n")), "^HTTP/1.0 414")
  T.match((serve(d, "GET / HTTP/1.0\r\nX-Big: " .. string.rep("b", 9000) .. "\r\n\r\n")), "^HTTP/1.0 431")
  local many = {}; for i = 1, 70 do many[i] = "X-H" .. i .. ": v" end
  T.match((serve(d, "GET / HTTP/1.0\r\n" .. table.concat(many, "\r\n") .. "\r\n\r\n")), "^HTTP/1.0 431")
  -- no line end at all (a stream of bytes) stops at the line limit too
  T.match((serve(d, string.rep("G", 20000))), "^HTTP/1.0 414")
  -- RFC 9112 framing guards: Transfer-Encoding, invalid Content-Length, HTTP/1.1 Host, truncated body
  T.match((serve(d, "GET / HTTP/1.1\r\n\r\n")), "^HTTP/1%.[01] 400", "HTTP/1.1 without Host")
  T.match((serve(d, "POST /api/x?op=login HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n")), "^HTTP/1%.[01] 501", "Transfer-Encoding rejected")
  T.match((serve(d, "POST /api/x?op=login HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\nhello")), "^HTTP/1%.[01] 400", "TE+CL conflict rejected")
  T.match((serve(d, "POST /api/x?op=login HTTP/1.0\r\nContent-Length: 12abc\r\n\r\nhello")), "^HTTP/1%.[01] 400", "invalid Content-Length rejected")
  T.match((serve(d, "POST /api/x?op=login HTTP/1.0\r\nContent-Type: application/json\r\nContent-Length: 20\r\n\r\n{\"key\":\"k3y\"}")), "^HTTP/1%.[01] 400", "truncated POST body rejected")
end)

T.test("httpd: a client that stops sending the head is cut off after the deadline", function()
  local d = bundle()
  local f = d .. "/done"
  local t0 = nixio.gettimeofday()
  -- the client sends the request line, then nothing for 4 s, keeping the connection open
  os.execute("cd " .. q(d) .. " && { printf 'GET / HTTP/1.0\\r\\nHost: x\\r\\n'; sleep 4; } | (env -i PATH=$PATH LOOKOUT_BASE=" .. q(d) ..
             " LOOKOUT_HTTPD_HEAD_S=1 lua httpd.lua > " .. q(d .. "/out") .. " 2>&1; date +%s > " .. q(f) .. ")")
  local took = tonumber((T.readf(f) or ""):match("%d+")) - t0
  T.match(T.readf(d .. "/out") or "", "^HTTP/1.0 408")
  T.ok(took <= 3, "answered after " .. took .. " s, not when the client gave up")
end)

-- S4/S6: op=hello behind busybox tcpsvd, which sets no TCPREMOTEIP: httpd.lua finds the caller's
-- address itself for hello (as for state and wifi), reads the op exactly as api.lua does, and
-- passes the Host header on. A real socket on stdin, like tcpsvd gives it.
local SVD = [[
local nixio = require "nixio"
local s = nixio.socket("inet", "stream"); s:setopt("socket", "reuseaddr", 1)
assert(s:bind(os.getenv("IP"), tonumber(os.getenv("P")))); s:listen(8)
local f = io.open(os.getenv("READY"), "w"); f:write("x"); f:close()
for _ = 1, tonumber(os.getenv("N")) do
  local c = s:accept()
  if c then
    local pid = nixio.fork()
    if pid == 0 then nixio.dup(c, nixio.stdin); nixio.dup(c, nixio.stdout); c:close(); s:close(); nixio.exec("/usr/bin/env", "lua", os.getenv("B") .. "/httpd.lua") end
    c:close(); nixio.waitpid(pid)
  end
end
s:close()
]]
T.test("S4 httpd: op=hello gets the caller's address without TCPREMOTEIP; the op is matched exactly; the Host is passed on", function()
  local ip = T.sh("ip -4 -o addr show dev eth0 2>/dev/null | sed -n 's/.* inet \\([0-9.]*\\)\\/.*/\\1/p' | head -1"):gsub("%s+", "")
  local P = require "lookout.peers"
  if not P.private(ip) then T.skip("no private IPv4 address on eth0 here") end
  local d = bundle()
  local port = 21000 + (os.time() * 13 + math.random(0, 999)) % 9000
  T.writef(d .. "/run/hello.json", '{"hello":{"lookout":1,"id":"0123456789abcdef","name":"attic","mode":"ap","port":8080,"path":"/"},"nets":[["' .. ip .. '",24]]}')
  T.writef(d .. "/svd.lua", SVD)
  local cases = {
    { "GET /api/x?op=hello HTTP/1.0\r\nHost: " .. ip .. ":" .. port .. "\r\n\r\n", "^HTTP/1.0 200", "hello, from the LAN, by the LAN address" },
    { "GET /api/x?op=hello&x=op=state HTTP/1.0\r\nHost: " .. ip .. "\r\n\r\n", "^HTTP/1.0 200", "op is hello, whatever else the query holds" },
    { "GET /api/x?op=hello HTTP/1.0\r\nHost: attacker.example:" .. port .. "\r\n\r\n", "^HTTP/1.0 404", "another name for this node" },
    { "GET /api/x?op=hello HTTP/1.0\r\n\r\n", "^HTTP/1.0 404", "no Host" },
    { "GET /api/x?xop=hello HTTP/1.0\r\nHost: " .. ip .. "\r\n\r\n", "^HTTP/1.0 [45]%d%d", "not op=hello" },
  }
  os.execute("cd " .. q(d) .. " && IP=" .. ip .. " P=" .. port .. " N=" .. #cases .. " B=" .. q(d) .. " READY=" .. q(d .. "/ready") ..
             " LOOKOUT_BASE=" .. q(d) .. " lua svd.lua >/dev/null 2>&1 &")
  for _ = 1, 50 do if T.readf(d .. "/ready") then break end; nixio.nanosleep(0, 100000000) end
  for _, c in ipairs(cases) do
    local s = nixio.socket("inet", "stream")
    T.ok(s:connect(ip, port), "connected")
    s:send(c[1])
    local buf = ""
    while true do local x = s:recv(4096); if not x or x == "" then break end; buf = buf .. x end
    s:close()
    T.match(buf, c[2], c[3] .. ": " .. (buf:match("^[^\r\n]*") or ""))
    if c[2]:find("200") then T.match(buf, '"name":"attic"') end
  end
end)

T.test("httpd: HTTP/1.1 keep-alive serves multiple requests and gzips static assets", function()
  local d = bundle()
  local reqs = "GET /app.js HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\n\r\n"
    .. "GET /api/x?op=doctor HTTP/1.1\r\nHost: x\r\nCookie: lookout_key=k3y\r\nConnection: close\r\n\r\n"
  local out = serve(d, reqs)
  local h1, rest = out:match("^(HTTP/1%.1 200 OK.-)\r\n\r\n(.*)$")
  T.ok(h1, "first response is HTTP/1.1 200")
  T.match(h1, "\r\nConnection: keep%-alive\r\n")
  T.match(h1, "\r\nContent%-Encoding: gzip\r\n")
  local cl1 = tonumber(h1:match("\r\nContent%-Length: (%d+)"))
  T.ok(cl1 and cl1 > 1000 and cl1 < 120000, "gzipped app.js size: " .. tostring(cl1))
  local r2 = rest:sub(cl1 + 1)
  T.match(r2, "^HTTP/1%.1 404 Not Found", "second response on same keep-alive socket")
  T.match(r2, "\r\nConnection: close\r\n")
end)

T.test("httpd: rejects non-POST requests with nonzero Content-Length and closes keep-alive (RFC 9112 §9.3)", function()
  local d = bundle()
  local smuggled = "GET /index.html HTTP/1.1\r\nHost: x\r\n\r\n"
  for _, meth in ipairs({ "GET", "HEAD" }) do
    local req = meth .. " /index.html HTTP/1.1\r\nHost: x\r\nContent-Length: " .. #smuggled .. "\r\n\r\n" .. smuggled
    local out = serve(d, req)
    T.match(out, "^HTTP/1%.1 400 Bad Request\r\n", meth .. " with body -> 400")
    T.match(out, "\r\nConnection: close\r\n", meth .. " with body closes connection")
    T.ok(not out:find("HTTP/1%.1 200", 1, true), meth .. " body not parsed as second request")
  end
end)
