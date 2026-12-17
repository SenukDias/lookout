-- Standards in the core runtime: a monotonic clock for deadlines (sys.mono), shell quoting and a
-- shell-free mkdir, plain-HTTP request hardening (no CR/LF splitting, a response size cap, a
-- defensive chunked decoder), RFC 4291 address forms (util.full6), 32-bit counter wraps
-- (util.delta), RFC 6265 cookie parsing and RFC 9110 repeated headers (edge.lua, httpd.lua), and
-- /proc/net/tcp addresses on either byte order.
local T = ...
local nixio = require "nixio"
local sys = require "lookout.sys"
local U = require "lookout.util"
local EDGE = require "lookout.edge"

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local function replay(fn)
  local tmp = T.tmpdir()
  os.execute("mkdir -p " .. tmp .. "/base/data/days " .. tmp .. "/run")
  sys.setup({ replay = T.fixture("airtel"), own = { BASE = tmp .. "/base", RUN = tmp .. "/run" }, trace = tmp .. "/trace" })
  local ok, err = pcall(fn, tmp)
  sys.setup({})
  os.execute("rm -rf " .. q(tmp))
  if not ok then error(err, 0) end
end

-- a one-connection HTTP server on 127.0.0.1 in a child process: reads the request, sends `resp`
-- (after `delay` seconds), closes. Returns the port and the child's pid.
local function server(resp, delay)
  local srv = assert(nixio.socket("inet", "stream"))
  srv:setopt("socket", "reuseaddr", 1)
  assert(srv:bind("127.0.0.1", 0)); assert(srv:listen(1))
  local _, port = srv:getsockname()
  local pid = nixio.fork()
  if pid == 0 then
    local c = srv:accept()
    if c then
      c:recv(65536)
      if delay then nixio.nanosleep(delay, 0) end
      if resp then pcall(c.writeall, c, resp) end
      c:close()
    end
    nixio.exec("/bin/true")   -- not os.exit: the parent's buffered output must not be flushed twice
    os.exit(0)
  end
  srv:close()
  return port, pid
end

------------------------------------------------------------------ sys.mono
T.test("mono: seconds since boot live, the frozen clock in replay", function()
  sys.setup({})
  local f = io.open("/proc/uptime"); local up = tonumber(f:read("*l"):match("^([%d%.]+)")); f:close()
  local m = sys.mono()
  T.near(m, up, 2, "mono follows /proc/uptime")
  T.ok(m < sys.now() / 2, "not the wall clock")
  nixio.nanosleep(0, 30000000)
  T.ok(sys.mono() >= m, "never goes back")
  replay(function()
    local t0 = sys.mono()
    T.eq(t0, sys.now(), "replay: the frozen clock")
    sys.sleep(2)
    T.eq(sys.mono(), t0 + 2, "advanced by sleep()")
  end)
end)

T.test("mono: run_for and ask keep their deadlines when the wall clock jumps", function()
  sys.setup({})
  local real, n = sys.now, 0
  -- NTP on a router without a clock battery: 1970, then decades later, then back
  sys.now = function() n = n + 1; return (n % 2 == 0) and 4e9 or 0 end
  local ok, out, why = pcall(sys.run_for, "echo hi", 5)
  sys.now = real
  T.ok(ok, tostring(out))
  T.eq(out, "hi\n"); T.eq(why, nil, "no spurious timeout")
  -- a box that accepts and never answers: ask gives up after its wait, by the monotonic clock
  local port, pid = server(nil, 3)
  local t0 = sys.mono()
  local got, w = sys.ask("127.0.0.1", port, "ping", { wait = 1 })
  T.eq(got, nil); T.eq(w, "timeout")
  T.ok(sys.mono() - t0 < 2.5, "returned after its wait")
  nixio.kill(pid, 9); nixio.waitpid(pid)
end)

------------------------------------------------------------------ sys.shquote, mkdir, uci_show
T.test("shquote: one shell word whatever the string holds", function()
  T.eq(sys.shquote("abc"), "'abc'")
  T.eq(sys.shquote("a b"), "'a b'")
  T.eq(sys.shquote("it's"), "'it'\\''s'")
  T.eq(sys.shquote(""), "''")
  T.eq(sys.shquote(42), "'42'")
  for _, s in ipairs({ "plain", "a b  c", "it's", "''", "$(touch /tmp/pwned)", "`id`", "a;b|c&d", "x\ny", "\\'" }) do
    T.eq(T.sh("printf %s " .. sys.shquote(s)), s, "round trip " .. s)
  end
end)

T.test("mkdir: no shell live (odd names are one dir each), the same exec line in replay", function()
  sys.setup({})
  local tmp = T.tmpdir()
  local odd = tmp .. "/a b/it's/$(touch " .. tmp .. "/pwned)"
  T.eq(sys.mkdir(odd, tmp .. "/x/y/z"), true)
  T.eq(sys.stat(odd).type, "dir"); T.eq(sys.stat(tmp .. "/x/y/z").type, "dir")
  T.eq(sys.stat(tmp .. "/pwned"), nil, "nothing ran")
  T.eq(sys.mkdir(tmp .. "/x/y/z"), true, "an existing dir is fine")
  T.writef(tmp .. "/file", "")
  T.eq(sys.mkdir(tmp .. "/file"), false, "a file in the way fails")
  -- redirected like every path
  sys.redirect(tmp .. "/data", tmp .. "/ram")
  sys.mkdir(tmp .. "/data/days")
  sys.redirect(nil)
  T.eq(sys.stat(tmp .. "/ram/days").type, "dir"); T.eq(sys.stat(tmp .. "/data"), nil)
  os.execute("rm -rf " .. q(tmp))
  replay(function(rt)
    -- own dirs are made; a system dir is only noted, as the same `mkdir -p` line as before
    sys.mkdir(rt .. "/run/a", rt .. "/run/b")
    T.eq(T.sh("test -d " .. q(rt .. "/run/a") .. " && test -d " .. q(rt .. "/run/b") .. " && echo y"), "y\n")
    sys.mkdir("/srv/lookout-replay-a", "/srv/lookout-replay-b")
    local tr = T.readf(rt .. "/trace") or ""
    T.ok(tr:find("exec mkdir -p /srv/lookout-replay-a /srv/lookout-replay-b", 1, true), "the replay trace keeps the command: " .. tr)
    T.eq(T.sh("test -d /srv/lookout-replay-a && echo y"), "", "not made in replay")
  end)
end)

T.test("uci_show: a plain name as it is, anything else quoted", function()
  local real, got = sys.sh, nil
  sys.sh = function(c) got = c; return "" end
  local ok, err = pcall(function()
    sys.uci_show("firewall"); T.eq(got, "uci -q show firewall")
    sys.uci_show("my_conf-2"); T.eq(got, "uci -q show my_conf-2")
    sys.uci_show("dhcp; reboot"); T.eq(got, "uci -q show 'dhcp; reboot'")
    sys.uci_show("a'b"); T.eq(got, "uci -q show 'a'\\''b'")
  end)
  sys.sh = real
  if not ok then error(err, 0) end
  replay(function()
    T.eq(sys.uci_show("firewall"), sys.sh("uci -q show firewall"), "the replay fixture still answers")
  end)
end)

------------------------------------------------------------------ sys.http
T.test("http: CR, LF or NUL in the url, method or a header is refused before sending", function()
  sys.setup({})
  T.same({ sys.http("http://127.0.0.1:1/a\r\nX-Evil: 1") }, { nil, "bad_url" })
  T.same({ sys.http("http://127.0.0.1:1/a\nb") }, { nil, "bad_url" })
  T.same({ sys.http("http://127.0.0.1:1/a%00b\0") }, { nil, "bad_url" })
  T.same({ sys.http("http://127.0.0.1:1/", { method = "GET /x HTTP/1.1\r\nHost: y\r\n\r\nGET" }) }, { nil, "bad_url" })
  T.same({ sys.http("http://127.0.0.1:1/", { headers = { Authorization = "Bearer x\r\nX-Evil: 1" } }) }, { nil, "bad_header" })
  T.same({ sys.http("http://127.0.0.1:1/", { headers = { ["X-A\r\nX-B"] = "1" } }) }, { nil, "bad_header" })
  T.same({ sys.http("http://127.0.0.1:1/", { headers = { ["X-A: 1\nX"] = "1" } }) }, { nil, "bad_header" })
  T.same({ sys.http("http://127.0.0.1:1/", { headers = { ["X-A:B"] = "1" } }) }, { nil, "bad_header" })
  T.same({ sys.http("ftp://x/") }, { nil, "bad_url" })
  -- replay is checked the same way
  replay(function() T.same({ sys.http("http://127.0.0.1/a\r\nb") }, { nil, "bad_url" }) end)
end)

T.test("http: a body over max_bytes is dropped, one under it read; chunked decoded", function()
  sys.setup({})
  local big = string.rep("x", 3000)
  local resp = "HTTP/1.1 200 OK\r\nContent-Length: " .. #big .. "\r\nConnection: close\r\n\r\n" .. big
  local port, pid = server(resp)
  T.same({ sys.http("http://127.0.0.1:" .. port .. "/", { max_bytes = 1000 }) }, { nil, "too_large" })
  nixio.waitpid(pid)
  port, pid = server(resp)
  local st, body, h = sys.http("http://127.0.0.1:" .. port .. "/", { max_bytes = 4096 })
  nixio.waitpid(pid)
  T.eq(st, 200); T.eq(body, big); T.eq(h["content-length"], "3000")
  T.eq(sys.HTTP_MAX, 524288, "the default cap")
  port, pid = server("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n5;ext=1\r\npedia\r\n0\r\n\r\n")
  st, body = sys.http("http://127.0.0.1:" .. port .. "/x")
  nixio.waitpid(pid)
  T.eq(st, 200); T.eq(body, "Wikipedia")
end)

T.test("dechunk: well-formed, extensions; malformed or truncated rejected per RFC 9112", function()
  local D = sys._dechunk
  T.eq(D("3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n"), "abcde")
  T.eq(D("A\r\n0123456789\r\n0\r\n\r\n"), "0123456789", "upper-case hex")
  T.eq(D("3;name=v\r\nabc\r\n0\r\n\r\n"), "abc", "a chunk extension")
  T.eq(D("3\r\nabc\r\n0\r\nX-Trail: 1\r\n\r\n"), "abc", "trailer header")
  T.same({ D("5\r\nab") }, { nil, "bad_chunk" }, "truncated chunk rejected")
  T.same({ D("3\r\nabc") }, { nil, "bad_chunk" }, "missing chunk CRLF & zero chunk rejected")
  T.same({ D("3\r\nabcX2\r\nde\r\n0\r\n\r\n") }, { nil, "bad_chunk" }, "missing CRLF rejected")
  T.same({ D("3xyz\r\nabc\r\n0\r\n\r\n") }, { nil, "bad_chunk" }, "invalid chunk-size suffix rejected")
  T.same({ D("zz\r\nabc") }, { nil, "bad_chunk" }, "not a size")
  T.same({ D("") }, { nil, "bad_chunk" }, "empty chunked body rejected")
  T.same({ D("ffffffffffffffffff\r\nx") }, { nil, "bad_chunk" }, "an absurd size")
  T.same({ D("3\r\nabc\r\n") }, { nil, "bad_chunk" }, "ends without the 0 chunk")
end)

T.test("http: truncated Content-Length rejected; exact max_bytes body succeeds", function()
  sys.setup({})
  local port, pid = server("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nabcd")
  T.same({ sys.http("http://127.0.0.1:" .. port .. "/") }, { nil, "truncated" })
  nixio.waitpid(pid)
  port, pid = server("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nabcd")
  local st, body = sys.http("http://127.0.0.1:" .. port .. "/", { max_bytes = 4 })
  nixio.waitpid(pid)
  T.eq(st, 200); T.eq(body, "abcd")
end)

T.test("http: socket receive timeout returns nil, timeout instead of crashing on nixio false", function()
  sys.setup({})
  local s = nixio.socket("inet", "stream")
  s:setopt("socket", "reuseaddr", 1)
  assert(s:bind("127.0.0.1", 0) and s:listen(1))
  local _, port = s:getsockname()
  local pid = nixio.fork()
  if pid == 0 then
    local c = s:accept()
    if c then
      c:read(4096)
      nixio.nanosleep(3, 0)
      c:close()
    end
    s:close(); os.exit(0)
  end
  s:close()
  local st, why = sys.http("http://127.0.0.1:" .. port .. "/", { timeout = 1 })
  nixio.kill(pid, 9); nixio.waitpid(pid)
  T.eq(st, nil); T.eq(why, "timeout")
end)

T.test("http: strict RFC 9112 response parser rejects malformed status, headers, TE, CL+TE, and bad trailers", function()
  local P = sys._parse_http
  T.same({ P("HTTP/1.1 2000 OK\r\n\r\nok") }, { nil, "bad_answer" }, "4-digit status rejected")
  T.same({ P("HTTP/1.1 200 OK\r\nContent-Length : 2\r\n\r\nok") }, { nil, "bad_answer" }, "space before colon rejected")
  T.same({ P("HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\nok") }, { nil, "bad_answer" }, "unknown transfer coding rejected")
  T.same({ P("HTTP/1.1 200 OK\r\nTransfer-Encoding: notchunked\r\n\r\n2\r\nok\r\n0\r\n\r\n") }, { nil, "bad_answer" }, "notchunked rejected")
  T.same({ P("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 2\r\n\r\n2\r\nok\r\n0\r\n\r\n") }, { nil, "bad_answer" }, "CL + TE conflict rejected")
  T.same({ P("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\nnot a header\r\n\r\n") }, { nil, "bad_chunk" }, "invalid trailer rejected")
  T.same({ P("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\nextra") }, { nil, "bad_chunk" }, "trailing garbage after 0 chunk rejected")
  local st, b = P("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\nX-Check: 1\r\n\r\n")
  T.eq(st, 200); T.eq(b, "ok")
  local out, why = sys.run_for("printf '%0500d' 0", 5, 100)
  T.eq(out, ""); T.eq(why, "too_large", "run_for respects max_bytes")
end)

------------------------------------------------------------------ util
T.test("full6: compressed, full, zone ids, IPv4-mapped; IPv4 unchanged", function()
  T.eq(U.full6("2404:6800::5c"), "2404:6800:0000:0000:0000:0000:0000:005c")
  T.eq(U.full6("2404:6800:4009:0823:0000:0000:0000:200e"), "2404:6800:4009:0823:0000:0000:0000:200e")
  T.eq(U.full6("2001:DB8:0:0:1:0:0:1"), "2001:0db8:0000:0000:0001:0000:0000:0001")
  T.eq(U.full6("::"), "0000:0000:0000:0000:0000:0000:0000:0000")
  T.eq(U.full6("::1"), "0000:0000:0000:0000:0000:0000:0000:0001")
  T.eq(U.full6("fe80::"), "fe80:0000:0000:0000:0000:0000:0000:0000")
  T.eq(U.full6("fe80::1%br-lan"), "fe80:0000:0000:0000:0000:0000:0000:0001", "zone id dropped")
  T.eq(U.full6("fe80::a:b%eth0.2"), "fe80:0000:0000:0000:0000:0000:000a:000b")
  T.eq(U.full6("::ffff:192.0.2.1"), "0000:0000:0000:0000:0000:ffff:c000:0201", "IPv4-mapped")
  T.eq(U.full6("::FFFF:10.0.0.255"), "0000:0000:0000:0000:0000:ffff:0a00:00ff")
  T.eq(U.full6("64:ff9b::198.51.100.7"), "0064:ff9b:0000:0000:0000:0000:c633:6407", "NAT64 prefix")
  T.eq(U.full6("0:0:0:0:0:ffff:1.2.3.4"), "0000:0000:0000:0000:0000:ffff:0102:0304", "full form with a dotted tail")
  T.eq(U.full6("192.0.2.1"), "192.0.2.1", "IPv4 passes through")
  T.eq(U.full6("host.lan"), "host.lan")
end)

T.test("delta: growth, a 32-bit wrap, a reset, nil/zero resets, 64-bit counters", function()
  T.eq(U.delta(150, 100), 50)
  T.eq(U.delta(100, 100), 0)
  T.eq(U.delta(0x10, 0xffffffff), 0x11, "wrapped past 2^32")
  T.eq(U.delta(5, 4294967000), 301)
  T.eq(U.delta(10, 1000000000), 0, "a big drop is a reset, not a wrap")
  T.eq(U.delta(0, 123456), 0, "counter back to zero: reset")
  T.eq(U.delta(nil, 3000000000), 0, "missing current counter is not a wrap")
  T.eq(U.delta(0, 3000000000), 0, "zero counter after 3 GB is a reset, not a wrap")
  T.eq(U.delta(500, 3000000000), 0, "drop from 3 GB to 500 bytes exceeds default max_wrap")
  T.eq(U.delta(10, 1000000000, 4e9), 3294967306, "a larger max_wrap allows it")
  T.eq(U.delta(6e12, 5e12), 1e12, "64-bit growth")
  T.eq(U.delta(5, 5e12), 0, "a 64-bit counter never wraps at 2^32: reset")
  T.eq(U.delta(5e12, 5), 5e12 - 5)
  T.eq(U.delta(nil, 10), 0); T.eq(U.delta("20", "5"), 15)
end)

T.test("sum_delta: per-interface reset, wrap, and newly appeared interface stay isolated", function()
  local prev = { wlan0 = { tx = 4294967000, rx = 1000 }, wlan1 = { tx = 500000, rx = 200000 } }
  -- wlan0 wraps past 2^32 (+301), wlan1 resets to 0 (+0), wlan2 appears mid-run (+0, not 999999)
  local cur  = { wlan0 = { tx = 5, rx = 1500 }, wlan1 = { tx = 0, rx = 0 }, wlan2 = { tx = 999999, rx = 888888 } }
  T.eq(U.sum_delta(cur, prev, "tx"), 301, "wrap on wlan0 preserved while wlan1 reset and wlan2 appeared")
  T.eq(U.sum_delta(cur, prev, "rx"), 500)
  T.eq(U.sum_delta(cur, nil, "tx"), 0)
end)

T.test("ring stays a plain 1..n array", function()
  local t = {}
  for i = 1, 5 do U.ring(t, i, 3) end
  T.same(t, { 3, 4, 5 }); T.eq(#t, 3)
  T.eq(sys.json.stringify(t), "[3,4,5]")
end)

------------------------------------------------------------------ edge: cookies, headers, addresses
local function req(cookie) return EDGE.request(function(k) return ({ HTTP_COOKIE = cookie })[k] end, function() return "" end) end

T.test("cookies: exact names, no prefix or suffix collisions", function()
  T.eq(req("lookout_key=abc").cookie("lookout_key"), "abc")
  T.eq(req("a_lookout_key=evil; lookout_key=good").cookie("lookout_key"), "good")
  T.eq(req("a-lookout_key=evil; lookout_key=good").cookie("lookout_key"), "good", "a hyphen before the name")
  T.eq(req("a.lookout_key=evil").cookie("lookout_key"), nil)
  T.eq(req("x-lookout_key=evil").cookie("lookout_key"), nil)
  T.eq(req("lookout_key2=x").cookie("lookout_key"), nil)
  T.eq(req("lookout_keyx=x; lookout_key=y").cookie("lookout_key"), "y")
  T.eq(req("lookout_setup=s1; lookout_key=k").cookie("lookout_setup"), "s1")
  T.eq(req(nil).cookie("lookout_key"), nil)
  T.eq(req("").cookie("lookout_key"), nil)
end)

T.test("cookies: hyphens and dots in names, whitespace, encoding, empty values", function()
  T.eq(req("my-cookie=v1; my.cookie=v2").cookie("my-cookie"), "v1")
  T.eq(req("my-cookie=v1; my.cookie=v2").cookie("my.cookie"), "v2")
  T.eq(req("mycookie=x; my-cookie=v1").cookie("my-cookie"), "v1")
  T.eq(req("  theme=dark ;   lookout_key = k3y  ").cookie("lookout_key"), "k3y")
  T.eq(req("theme=dark;lookout_key=k3y").cookie("lookout_key"), "k3y")
  T.eq(req("lookout_key=a%3Bb%3Dc%25d").cookie("lookout_key"), "a;b=c%d", "percent-decoded")
  T.eq(req('lookout_key="quoted"').cookie("lookout_key"), "quoted")
  T.eq(req("lookout_key=a=b").cookie("lookout_key"), "a=b", "= inside the value")
  T.eq(req("lookout_key=").cookie("lookout_key"), nil, "a cleared cookie")
  T.eq(req("lookout_key=; lookout_key=k").cookie("lookout_key"), "k")
  -- what edge.cookie sets, req.cookie reads back
  local pw = "p%a;s=s w"
  local set = EDGE.cookie("lookout_key", pw):match("^lookout_key=([^;]*)")
  T.eq(req("other=1; lookout_key=" .. set).cookie("lookout_key"), pw)
end)

T.test("add_header: list headers joined, singleton duplicates rejected", function()
  local h = {}
  T.ok(EDGE.add_header(h, "Cookie", "a=1")); T.ok(EDGE.add_header(h, "cookie", "lookout_key=k"))
  T.ok(EDGE.add_header(h, "Accept", "text/html")); T.ok(EDGE.add_header(h, "ACCEPT", "application/json"))
  T.ok(EDGE.add_header(h, "Host", "x"))
  T.same({ EDGE.add_header(h, "Host", "y") }, { nil, "duplicate" })
  T.ok(EDGE.add_header(h, "Content-Length", "10"))
  T.same({ EDGE.add_header(h, "Content-Length", "10") }, { nil, "duplicate" })
  T.same(h, { cookie = "a=1; lookout_key=k", accept = "text/html, application/json", host = "x", ["content-length"] = "10" })
  T.eq(EDGE.cookies(h.cookie, "lookout_key"), "k")
  -- malformed whitespace-heavy cookie stays linear O(n)
  local t0 = sys.mono()
  T.eq(EDGE.cookies(string.rep(" ", 10000) .. "a=1", "lookout_key"), nil)
  T.ok(sys.mono() - t0 < 0.2, "linear cookie scan")
end)

T.test("ip4_hex: /proc/net/tcp addresses on little- and big-endian CPUs", function()
  T.eq(EDGE.ip4_hex("0100007F", true), "127.0.0.1")
  T.eq(EDGE.ip4_hex("7F000001", false), "127.0.0.1")
  T.eq(EDGE.ip4_hex("0101A8C0", true), "192.168.1.1")
  T.eq(EDGE.ip4_hex("C0A80101", false), "192.168.1.1")
  T.eq(EDGE.ip4_hex("0a01a8c0", true), "192.168.1.10")
  T.eq(EDGE.ip4_hex("xyz", true), nil); T.eq(EDGE.ip4_hex(nil), nil)
  T.eq(EDGE.LE, string.dump(function() end):byte(7) == 1, "byte order from the bytecode header")
  -- this machine's own table: a socket listening on 127.0.0.1 reads back as 127.0.0.1
  local srv = assert(nixio.socket("inet", "stream"))
  assert(srv:bind("127.0.0.1", 0)); assert(srv:listen(1))
  local _, port = srv:getsockname()
  local found
  for l in io.lines("/proc/net/tcp") do
    local a, p = l:match("^%s*%d+:%s+(%x+):(%x+)")
    if a and tonumber(p, 16) == port then found = EDGE.ip4_hex(a) end
  end
  srv:close()
  T.eq(found, "127.0.0.1", "decoded with this CPU's byte order")
end)

------------------------------------------------------------------ httpd.lua
local function bundle()
  local d = T.tmpdir()
  os.execute("for f in " .. q(T.ROOT .. "/router") .. "/*; do ln -s \"$f\" " .. q(d) .. "/; done; mkdir -p " .. q(d .. "/run") .. " " .. q(d .. "/data"))
  T.writef(d .. "/lookout.conf", ("config lookout 'main'\n\toption profile 'generic'\n\toption run_dir '%s/run'\n\toption data_dir '%s/data'\n\nconfig setup 'setup'\n\toption state 'complete'\n"):format(d, d))
  T.writef(d .. "/data/key", "k3y\n")
  return d
end
local function serve(d, raw)
  local f = d .. "/req"; T.writef(f, raw)
  return T.sh("cd " .. q(d) .. " && env -i PATH=$PATH LOOKOUT_BASE=" .. q(d) .. " lua httpd.lua < " .. q(f) .. " 2>&1")
end

T.test("httpd: a second Cookie header is joined, not dropped", function()
  local d = bundle()
  local status = function(out) return out:match("^HTTP/1.0 (%d+)") end
  local unauth = status(serve(d, "GET /api/x?op=state HTTP/1.0\r\nCookie: theme=dark\r\n\r\n"))
  local one = status(serve(d, "GET /api/x?op=state HTTP/1.0\r\nCookie: theme=dark; lookout_key=k3y\r\n\r\n"))
  T.eq(unauth, "401"); T.ok(one ~= "401", "signed in with one header: " .. tostring(one))
  -- the key in the first of two Cookie headers (a replaced header would leave only theme=dark)
  T.eq(status(serve(d, "GET /api/x?op=state HTTP/1.0\r\nCookie: lookout_key=k3y\r\nCookie: theme=dark\r\n\r\n")), one)
  T.eq(status(serve(d, "GET /api/x?op=state HTTP/1.0\r\nCookie: theme=dark\r\nCookie: lookout_key=k3y\r\n\r\n")), one)
  -- a look-alike name is not the key
  T.eq(status(serve(d, "GET /api/x?op=state HTTP/1.0\r\nCookie: x-lookout_key=k3y\r\n\r\n")), "401")
  -- duplicate singleton header is 400 Bad Request (RFC 9112)
  T.eq(status(serve(d, "GET /api/x?op=state HTTP/1.0\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\n")), "400")
  os.execute("rm -rf " .. q(d))
end)

T.test("writef_private: creates mode 0600 file directly via nixio", function()
  local d = T.tmpdir()
  sys.setup({ DATA = d })
  local p = d .. "/secret.tok"
  T.eq(sys.writef_private(p, "s3cr3t"), true)
  T.eq(sys.readf(p), "s3cr3t")
  local st = nixio.fs.stat(p)
  T.eq(st.modedec, 600, "private file mode is 0600")
  os.execute("rm -rf " .. q(d))
end)

T.test("sinks: private_host rejects public IPv6 and allows local IPv6 ranges", function()
  local SINKS = require "lookout.sync.sinks"
  T.eq(SINKS.private_host("[2001:db8::42]"), false)
  T.eq(SINKS.private_host("[2606:4700:4700::1111]"), false)
  T.eq(SINKS.private_host("[::ffff:8.8.8.8]"), false)
  T.eq(SINKS.private_host("[::1]"), true)
  T.eq(SINKS.private_host("[fd00::1]"), true)
  T.eq(SINKS.private_host("[fe80::1]"), true)
  T.eq(SINKS.private_host("[::ffff:192.168.1.10]"), true)
end)

------------------------------------------------------------------ /proc/net/route endianness & libsql cap
T.test("uci & feeder: /proc/net/route decoding works on both little- and big-endian CPUs", function()
  local UCI = require "lookout.uci"
  local FD = require "lookout.feeder"
  local le_route = "Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\n" ..
    "eth0\t00000000\t0101A8C0\t0003\t0\t0\t0\t00000000\n" ..
    "br-lan\t0001A8C0\t00000000\t0001\t0\t0\t0\t00FFFFFF\n" ..
    "br-iot\t8002A8C0\t00000000\t0001\t0\t0\t0\t80FFFFFF\n"
  local be_route = "Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\n" ..
    "eth0\t00000000\tC0A80101\t0003\t0\t0\t0\t00000000\n" ..
    "br-lan\tC0A80100\t00000000\t0001\t0\t0\t0\tFFFFFF00\n" ..
    "br-iot\tC0A80280\t00000000\t0001\t0\t0\t0\tFFFFFF80\n"
  T.same(UCI.parse_proc_route(le_route, true), { ifname = "eth0", gateway = "192.168.1.1", metric = 0 })
  T.same(UCI.parse_proc_route(be_route, false), { ifname = "eth0", gateway = "192.168.1.1", metric = 0 })
  T.same(FD.nets(le_route, true), { { "192.168.1.0", 24 }, { "192.168.2.128", 25 } })
  T.same(FD.nets(be_route, false), { { "192.168.1.0", 24 }, { "192.168.2.128", 25 } })
  T.eq(FD.default_gw(le_route, true), "192.168.1.1")
  T.eq(FD.default_gw(be_route, false), "192.168.1.1")
end)

T.test("libsql: plain-HTTP post raises max_bytes above 512 KB for history restores", function()
  local LS = require "lookout.sync.libsql"
  T.ok(LS.MAX_BYTES and LS.MAX_BYTES >= 2 * 1024 * 1024, "MAX_BYTES >= 2 MiB: " .. tostring(LS.MAX_BYTES))
end)

T.test("sys._parse_http: rejects empty Transfer-Encoding and skips 1xx interim responses", function()
  local st, why = sys._parse_http("HTTP/1.1 200 OK\r\nTransfer-Encoding: ,\r\nContent-Length: 2\r\n\r\nok")
  T.eq(st, nil); T.eq(why, "bad_answer")
  local st2, why2 = sys._parse_http("HTTP/1.1 200 OK\r\nTransfer-Encoding: \r\n\r\nok")
  T.eq(st2, nil); T.eq(why2, "bad_answer")
  local st3, body3 = sys._parse_http("HTTP/1.1 103 Early Hints\r\nLink: </a.js>\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
  T.eq(st3, 200); T.eq(body3, "ok")
end)

T.test("sys.run_for: enforces deadline even after child closes stdout", function()
  local t0 = sys.mono()
  local _, why = sys.run_for("exec >/dev/null; sleep 5", 0.25)
  local dt = sys.mono() - t0
  T.eq(why, "timeout")
  T.ok(dt < 1.5, "timeout fired promptly after stdout closed (dt=" .. tostring(dt) .. ")")
end)
