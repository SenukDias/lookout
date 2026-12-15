-- router/ap-poll.lua against real daemons: the test image's ubusd, rpcd (session, ACLs, crypt) and
-- uhttpd with uhttpd-mod-ubus, set up by aps.setup_command exactly as the owner would paste it.
-- The images have no radios and no hostapd, so the system, iwinfo and hostapd.* objects come from
-- tests/lib/fake-ap.uc (synthetic answers in tests/fixtures/aps/). Both test images run it
-- standalone. Images without uloop can load it in rpcd and use rpcd's real iwinfo instead.
-- What is real here: sign-in
-- with the generated $5$ hash, the ACL file and its wildcard, session expiry and the -32002 that
-- follows, the legacy POST /ubus answers and batches, a missing hostapd object (-32000), a wrong
-- password ([6]), no ubus plugin (404), redirect_https (307), the unsigned `list`.
-- Runs only inside a container (/.dockerenv), as root, with the daemons installed: it rewrites
-- /etc/config/rpcd and /etc/sysupgrade.conf. Elsewhere every test here is skipped.
-- The helper's own limits (deadlines, size cap, several access points at once) are checked
-- against small Lua servers and need nothing but nixio.
local T = ...
local A = require "lookout.aps"
local json = require "luci.jsonc"
local nixio = require "nixio"

local MAC = "02:00:5e:30:ff:00"
local function sleep(s) nixio.nanosleep(math.floor(s), math.floor((s % 1) * 1e9)) end
local function have(c) return T.sh("command -v " .. c .. " 2>/dev/null") ~= "" end
local function mode(p) return require("nixio.fs").stat(p, "modedec") end

local E, why_not   -- the environment, set up once
local function bg(cmd, pidfile) os.execute("(" .. cmd .. ") >/dev/null 2>&1 & echo $! > " .. pidfile) end
local function pid(f) return tonumber((T.readf(f) or ""):match("%d+")) end
local function wait(cond, secs)
  for _ = 1, (secs or 5) * 10 do if cond() then return true end; sleep(0.1) end
  return false
end
local function port() return 30000 + (os.time() * 13 + math.random(0, 9999)) % 20000 end

-- one blocking POST /ubus, for the unsigned probe and the ACL check
local function post(p, body)
  local s = nixio.socket("inet", "stream")
  if not s:connect("127.0.0.1", p) then s:close(); return { err = "refused" } end
  s:setopt("socket", "rcvtimeo", 3)
  s:send(A.http_request("127.0.0.1", p, body))
  local buf = {}
  while true do local d = s:recv(65536); if not d or d == "" then break end; buf[#buf + 1] = d end
  s:close()
  return A.http_response(table.concat(buf))
end

local function setup()
  if E or why_not then return end
  if not T.readf("/.dockerenv") then why_not = "not in a container"; return end
  if T.sh("id -u"):match("^%d+") ~= "0" then why_not = "not root"; return end
  for _, c in ipairs({ "ubusd", "rpcd", "uhttpd", "ucode", "uci" }) do if not have(c) then why_not = c .. " not installed"; return end end
  if not io.open("/usr/lib/uhttpd_ubus.so") then why_not = "no uhttpd-mod-ubus"; return end
  local tmp = T.tmpdir()
  local e = { tmp = tmp, sock = tmp .. "/ubus.sock", port = port(), pids = {} }
  e.port404, e.port307, e.portssl = e.port + 1, e.port + 2, e.port + 3
  os.execute("mkdir -p " .. tmp .. "/www " .. tmp .. "/run " .. tmp .. "/pass /var/run/ubus /var/lock")
  local function start(name, cmd) bg(cmd, tmp .. "/" .. name .. ".pid"); e.pids[#e.pids + 1] = tmp .. "/" .. name .. ".pid" end
  E = e
  start("ubusd", "ubusd -s " .. e.sock)
  if not wait(function() return require("nixio.fs").stat(e.sock) ~= nil end) then why_not = "ubusd did not start"; return end
  local function listed(name) return T.sh("ubus -s " .. e.sock .. " list 2>/dev/null"):find(name, 1, true) end
  -- the fake objects: on their own (iwinfo too) where ucode has uloop, else inside rpcd (whose
  -- real iwinfo then answers: no wireless interfaces in a container)
  if os.execute("ucode -e \"require('uloop')\" >/dev/null 2>&1") == 0 then
    e.fake = "ubus"
    start("fake", "ucode " .. T.ROOT .. "/tests/lib/fake-ap.uc " .. e.sock)
    if not wait(function() return listed("hostapd.phy1-ap0") end) then why_not = "fake objects not published"; return end
  elseif io.open("/usr/lib/rpcd/ucode.so") then
    e.fake, e.link = "rpcd", "/usr/share/rpcd/ucode/zz-lookout-test-fake-ap.uc"
    os.execute("mkdir -p /usr/share/rpcd/ucode && ln -sf " .. T.ROOT .. "/tests/lib/fake-ap.uc " .. e.link)
  else why_not = "neither ucode uloop nor rpcd-mod-ucode"; return end
  start("rpcd", "rpcd -s " .. e.sock .. " -t 30")
  if not wait(function() return listed("session") and listed("hostapd.phy1-ap0") end) then why_not = "rpcd did not start"; return end
  start("uhttpd", "uhttpd -f -h " .. tmp .. "/www -p 127.0.0.1:" .. e.port .. " -u /ubus -U " .. e.sock)
  start("uhttpd404", "uhttpd -f -h " .. tmp .. "/www -p 127.0.0.1:" .. e.port404)
  if not wait(function() local r = post(e.port, A.probe_body()); return r and r.status == 200 end) then why_not = "uhttpd did not start"; return end
  -- redirect_https: needs a certificate and uhttpd's TLS; left out (that check skipped) when either is missing
  if have("px5g") then
    os.execute("px5g selfsigned -der -days 2 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -keyout " .. tmp .. "/k -out " .. tmp .. "/c -subj /CN=ap >/dev/null 2>&1")
    start("uhttpd307", "uhttpd -f -h " .. tmp .. "/www -p 127.0.0.1:" .. e.port307 .. " -s 127.0.0.1:" .. e.portssl .. " -C " .. tmp .. "/c -K " .. tmp .. "/k -q -u /ubus -U " .. e.sock)
    e.https = wait(function() local r = post(e.port307, A.probe_body()); return r and r.status and r.status ~= 0 end, 3)
  end
  e.rpcd_pid = pid(tmp .. "/rpcd.pid")
end
local function env() setup(); if why_not then T.skip(why_not) end; return E end

-- the owner's paste, with procd's reload (no procd here) done by hand: SIGHUP, as procd sends
local function paste(cmd)
  local e = E
  T.writef(e.tmp .. "/paste.sh", (cmd:gsub("/etc/init%.d/rpcd reload", "kill -HUP " .. e.rpcd_pid)))
  local out = T.sh("sh " .. e.tmp .. "/paste.sh 2>&1; echo rc=$?")
  wait(function() return T.sh("ubus -s " .. e.sock .. " list 2>/dev/null"):find("session", 1, true) end)
  return out
end

local function poll(aps, o)
  o = o or {}
  local e = E
  local job = { run = e.tmp .. "/run", pass_dir = e.tmp .. "/pass", deadline_s = o.deadline or 6, session_timeout = o.timeout,
                aps = aps, neigh = o.neigh or { ["127.0.0.1"] = MAC } }
  T.writef(e.tmp .. "/job.json", json.stringify(job))
  local t0 = nixio.gettimeofday()
  local out = T.sh("lua " .. T.ROOT .. "/router/ap-poll.lua " .. e.tmp .. "/job.json 2>&1")
  local docs = {}
  for _, ap in ipairs(aps) do docs[ap.id] = json.parse(T.readf(e.tmp .. "/run/ap/" .. ap.id .. ".json") or "null") end
  return docs, out, nixio.gettimeofday() - t0
end
local function ap(over)
  local a = { id = "attic", addr = "127.0.0.1", port = E.port, mac = MAC }
  for k, v in pairs(over or {}) do a[k] = v end
  return a
end
local function setpass(id, pw, m)
  local p = E.tmp .. "/pass/ap-" .. id .. ".pass"
  T.writef(p, pw .. "\n"); os.execute("chmod " .. (m or "600") .. " " .. p)
end
local function session(id) return (json.parse(T.readf(E.tmp .. "/run/ap/" .. id .. ".session") or "{}") or {}).session end
local function forget(id) os.remove(E.tmp .. "/run/ap/" .. id .. ".session") end

local CRED
T.test("live: the setup command, pasted twice, gives one sign-in that rpcd accepts", function()
  local e = env()
  CRED = A.credentials()
  local cmd = A.setup_command({ hash = CRED.hash })
  -- pasted where there is no rpcd config: it says so and changes nothing
  os.rename("/etc/config/rpcd", "/etc/config/rpcd.away")
  local out = paste(cmd)
  os.rename("/etc/config/rpcd.away", "/etc/config/rpcd")
  T.match(out, "^" .. A.NOT_HERE:gsub("%p", "%%%0") .. "\nrc=1\n$")
  T.ok(not io.open(A.ACL_PATH), "no ACL file left behind")
  -- a sysupgrade.conf whose last line has no newline
  T.writef("/etc/sysupgrade.conf", "/etc/keepme")
  T.match(paste(cmd), "lookout: access point ready\nrc=0\n$")
  T.match(paste(cmd), "rc=0\n$")
  T.eq(T.readf("/etc/sysupgrade.conf"), "/etc/keepme\n" .. A.ACL_PATH .. "\n", "its own line, once")
  local conf = T.readf("/etc/config/rpcd")
  local n = 0; for _ in conf:gmatch("config login 'lookout'") do n = n + 1 end
  T.eq(n, 1, "one login section"); T.ok(conf:find("$p$root", 1, true), "root's login is untouched")
  T.ok(not conf:find(CRED.password, 1, true), "the AP keeps the hash only")
  n = 0; for l in T.readf("/etc/sysupgrade.conf"):gmatch("[^\n]+") do if l == A.ACL_PATH then n = n + 1 end end
  T.eq(n, 1, "kept across upgrades, listed once")
  T.ok(json.parse(T.readf(A.ACL_PATH))["lookout-read"], "the ACL file")
  -- rpcd checks the generated $5$rounds=1000$ hash with musl's crypt
  local r = post(e.port, string.format('{"jsonrpc":"2.0","id":1,"method":"call","params":["%s","session","login",{"username":"lookout","password":"%s"}]}', A.NULL, CRED.password))
  local v = json.parse(r.body)
  T.eq(v.result[1], 0, "signed in: " .. tostring(r.body)); T.match(v.result[2].ubus_rpc_session, "^%x+$")
  -- read-only: hostapd's del_client and uci are refused to that session
  local sid = v.result[2].ubus_rpc_session
  local d = json.parse(post(e.port, string.format('[{"jsonrpc":"2.0","id":1,"method":"call","params":["%s","hostapd.phy0-ap0","del_client",{"addr":"02:00:5e:30:00:01"}]},'
    .. '{"jsonrpc":"2.0","id":2,"method":"call","params":["%s","uci","get",{"config":"wireless"}]},'
    .. '{"jsonrpc":"2.0","id":3,"method":"call","params":["%s","system","board",{}]}]', sid, sid, sid)).body)
  T.eq(d[1].error.code, -32002); T.eq(d[2].error.code, -32002); T.eq(d[3].result[1], 0)
end)

T.test("live: a poll reads radios and stations; a missing hostapd object is not a failure", function()
  env(); if not CRED then T.skip("no sign-in") end
  setpass("attic", CRED.password); forget("attic")
  local docs, out = poll({ ap() })
  T.eq(out, "attic ok\n", docs.attic.why)
  local d = docs.attic
  T.eq(d.state, "ok"); T.eq(d.id, "attic"); T.ok(d.latency_ms >= 0); T.ok(d.up > 0)
  T.eq(d.node.model, "Example AX3000"); T.eq(d.node.uptime_s, 86400)
  if E.fake == "rpcd" then
    -- rpcd's own iwinfo in a container: no wireless interfaces, so nothing to ask hostapd
    T.same(d.radios, {}); T.same(d.stations, {})
  else
    T.eq(#d.radios, 2); T.eq(d.radios[1].busy_pct, 44); T.eq(#d.radios[2].bss, 2)
    local st = d.stations
    T.ok(st["02:00:5e:30:00:01"] and st["02:00:5e:30:00:03"] and st["02:00:5e:30:00:04"])
    T.eq(st["02:00:5e:30:00:04"].uplink, true); T.eq(st["02:00:5e:30:00:02"], nil, "not authorized")
    T.eq(st["02:00:5e:30:00:05"], nil, "only hostapd.phy1-ap1 knew it, and that object is missing")
    T.eq(st["02:00:5e:30:00:06"].src, "iwinfo")
    T.eq(st["02:00:5e:30:00:01"].src, "hostapd+iwinfo"); T.eq(st["02:00:5e:30:00:01"].connected_s, 3600)
    T.ok(math.abs(st["02:00:5e:30:00:01"].assoc_at - (d.up - 3600)) < 1)
  end
  -- what is kept between runs: owner-only, the session and the interfaces, never the password
  local sf = E.tmp .. "/run/ap/attic.session"
  T.eq(mode(sf), 600); T.match(session("attic"), "^%x+$")
  T.ok(not T.readf(sf):find(CRED.password, 1, true)); T.ok(not T.readf(E.tmp .. "/run/ap/attic.json"):find(CRED.password, 1, true))
  T.ok(not out:find(CRED.password, 1, true))
  -- the next run: the same session, one request
  local s1 = session("attic")
  docs = poll({ ap() })
  T.eq(docs.attic.state, "ok"); T.eq(session("attic"), s1)
  -- an AP interface remembered from before that is gone: iwinfo answers [4] for it and its
  -- hostapd object is not found (-32000) inside the batch; it is dropped, the poll is fine
  local sf2 = E.tmp .. "/run/ap/attic.session"
  local c = json.parse(T.readf(sf2)); c.ifaces["phy9-ap0"] = "Master"; T.writef(sf2, json.stringify(c))
  docs = poll({ ap() })
  T.eq(docs.attic.state, "ok", docs.attic.why); T.eq(json.parse(T.readf(sf2)).ifaces["phy9-ap0"], nil)
end)

T.test("live: an expired session is signed in again once", function()
  env(); if not CRED then T.skip("no sign-in") end
  setpass("attic", CRED.password); forget("attic")
  local docs = poll({ ap() }, { timeout = 2 })
  T.eq(docs.attic.state, "ok")
  local s1 = session("attic")
  sleep(4)
  docs = poll({ ap() })
  T.eq(docs.attic.state, "ok", "after -32002, a new sign-in and the batch again")
  T.ok(session("attic") ~= s1, "a new session")
end)

T.test("live: wrong password, a password file others can read, an address that moved", function()
  env(); if not CRED then T.skip("no sign-in") end
  setpass("attic", "0123456789abcdef0123456789abcdef"); forget("attic")
  local docs = poll({ ap() })
  T.eq(docs.attic.state, "auth"); T.eq(docs.attic.why, "password not accepted")
  T.eq(docs.attic.stations, nil, "auth: the last good stations are not kept"); T.eq(docs.attic.last_ok, nil)
  setpass("attic", CRED.password, "644"); forget("attic")
  docs = poll({ ap() })
  T.eq(docs.attic.state, "auth"); T.eq(docs.attic.why, "no password stored")
  setpass("attic", CRED.password)
  docs = poll({ ap() }, { neigh = { ["127.0.0.1"] = "02:00:5e:99:99:99" } })
  T.eq(docs.attic.state, "moved"); T.match(docs.attic.why, "another device")
  docs = poll({ ap() }, { neigh = {} })
  T.eq(docs.attic.state, "moved")
end)

T.test("live: no ubus plugin (404), HTTPS only (307), nobody there", function()
  local e = env(); if not CRED then T.skip("no sign-in") end
  setpass("a404", CRED.password); setpass("a307", CRED.password); setpass("none", CRED.password)
  local aps = { ap({ id = "a404", port = e.port404 }), ap({ id = "none", port = e.port + 9 }) }
  if e.https then aps[#aps + 1] = ap({ id = "a307", port = e.port307 }) end
  local docs = poll(aps)
  T.eq(docs.a404.state, "unsupported"); T.eq(docs.a404.why, "no ubus web plugin")
  T.eq(docs.none.state, "down")
  if e.https then T.eq(docs.a307.state, "https_only") end
  -- finding access points: the unsigned list, against the same three
  T.same({ A.classify_probe(post(e.port, A.probe_body())) }, { "ubus", 2 }, "list works without a session")
  T.same({ A.classify_probe(post(e.port404, A.probe_body())) }, { "unsupported", 0 })
  T.same({ A.classify_probe(post(e.port + 9, A.probe_body())) }, { "down", 0 })
  if e.https then T.same({ A.classify_probe(post(e.port307, A.probe_body())) }, { "https_only", 0 }) end
  if not e.https then T.skip("no TLS in this uhttpd: the 307 check did not run") end
end)

T.test("live: the removal command takes the sign-in away", function()
  env(); if not CRED then T.skip("no sign-in") end
  T.match(paste(A.removal_command()), "lookout: sign%-in removed\nrc=0\n$")
  T.ok(not io.open(A.ACL_PATH), "ACL file removed")
  T.eq(T.readf("/etc/sysupgrade.conf"), "/etc/keepme\n", "and its line in sysupgrade.conf, nothing else")
  T.ok(not T.readf("/etc/config/rpcd"):find("lookout", 1, true)); T.ok(T.readf("/etc/config/rpcd"):find("$p$root", 1, true))
  setpass("attic", CRED.password); forget("attic")
  T.eq(poll({ ap() }).attic.state, "auth")
  T.match(paste(A.removal_command()), "rc=0\n$", "removing twice is fine")
end)

-- The owner pastes the command into root's shell over SSH: busybox ash -i on a terminal, whose
-- line editor keeps 511 characters of a line (OpenWrt's FEATURE_EDITING_MAX_LEN=512). Same
-- text, written into a pseudo-terminal in one go; then `echo rc=$?` and `exit`, typed ahead.
local P = require "pty"
local function term(cmd, secs)
  local ok, why = P.available(); if not ok then T.skip(why) end
  local text = cmd:gsub("/etc/init%.d/rpcd reload", "kill -HUP " .. E.rpcd_pid) .. "\necho rc=$?\nexit\n"
  local out = assert(P.paste(text, { secs = secs or 20 }))
  if os.getenv("LOOKOUT_SHOW_PASTE") then io.stderr:write(out, "\n-----\n") end
  wait(function() return T.sh("ubus -s " .. E.sock .. " list 2>/dev/null"):find("session", 1, true) end)
  return out
end
local function said(out, line) return ("\n" .. out):find("\n" .. line .. "\n", 1, true) ~= nil end
local function logins() local n = 0; for _ in (T.readf("/etc/config/rpcd") or ""):gmatch("config login 'lookout'") do n = n + 1 end; return n end
-- the command as it was until 0.9.6: one line, steps joined with &&
local function one_line(hash)
  local K = "/etc/sysupgrade.conf"
  return table.concat({
    "{ [ -f /etc/config/rpcd ] && [ -x /sbin/rpcd ] || { echo '" .. A.NOT_HERE .. "' >&2; false; }; }",
    "mkdir -p /usr/share/rpcd/acl.d", "printf '%s\\n' '" .. A.ACL:gsub("\n%s*", " ") .. "' > " .. A.ACL_PATH,
    "{ uci -q delete rpcd.lookout || :; }", "uci set rpcd.lookout=login", "uci set rpcd.lookout.username='lookout'",
    "uci set rpcd.lookout.password='" .. hash .. "'", "uci add_list rpcd.lookout.read='lookout-read'", "uci commit rpcd",
    "{ [ ! -s " .. K .. " ] || [ -z \"$(tail -c 1 " .. K .. ")\" ] || echo >> " .. K .. "; }",
    "{ grep -qxF '" .. A.ACL_PATH .. "' " .. K .. " 2>/dev/null || echo '" .. A.ACL_PATH .. "' >> " .. K .. "; }",
    "/etc/init.d/rpcd reload", "echo 'lookout: access point ready'" }, " && ")
end

T.test("live: pasted into the access point's shell on a terminal, the commands run whole", function()
  env(); if not CRED then T.skip("no sign-in") end
  T.eq(logins(), 0, "the removal before this took it off")
  -- the wrong machine: it says so, exits 1 and writes nothing
  os.rename("/etc/config/rpcd", "/etc/config/rpcd.away")
  local out = term(A.setup_command({ hash = CRED.hash }))
  os.rename("/etc/config/rpcd.away", "/etc/config/rpcd")
  T.ok(said(out, A.NOT_HERE), out); T.ok(said(out, "rc=1"), out); T.ok(not said(out, "lookout: access point ready"), out)
  T.ok(not io.open(A.ACL_PATH), "no ACL file left behind")
  -- the access point: every line read, then run; twice gives one sign-in
  for i = 1, 2 do
    out = term(A.setup_command({ hash = CRED.hash }))
    T.ok(said(out, "lookout: access point ready"), out); T.ok(said(out, "rc=0"), out)
  end
  T.eq(logins(), 1, "one login section")
  T.same(json.parse(T.readf(A.ACL_PATH)), json.parse(A.ACL), "the ACL file")
  local n = 0; for l in T.readf("/etc/sysupgrade.conf"):gmatch("[^\n]+") do if l == A.ACL_PATH then n = n + 1 end end
  T.eq(n, 1, "kept across upgrades, listed once")
  setpass("attic", CRED.password); forget("attic")
  T.eq(poll({ ap() }).attic.state, "ok", "rpcd takes the sign-in")
  -- and the removal, the same way
  out = term(A.removal_command())
  T.ok(said(out, "lookout: sign-in removed"), out); T.ok(said(out, "rc=0"), out)
  T.eq(logins(), 0); T.ok(not io.open(A.ACL_PATH), "ACL file removed")
  forget("attic"); T.eq(poll({ ap() }).attic.state, "auth")
end)

T.test("live: the old one-line command is cut by the same shell and never runs", function()
  env(); if not CRED then T.skip("no sign-in") end
  local cmd = one_line(CRED.hash)
  T.ok(#cmd > 1000, #cmd)
  -- the shell kept the line's first 511 characters, inside a { group: it waits at "> " for the
  -- rest, and the lines typed after it (echo rc=$?, exit) only add to the unfinished command
  local out = term(cmd, 4)
  T.ok(not said(out, "lookout: access point ready"), out); T.ok(not out:find("\nrc=", 1, true), out)
  T.ok(out:find("\n> echo rc=$?\n> exit\n", 1, true), out)
  T.ok(out:find("|| :; } && uci set rpcd.lookout=login", 1, true) == nil, "cut before the sign-in steps: " .. out)
  T.ok(not io.open(A.ACL_PATH), "nothing written"); T.eq(logins(), 0)
end)

T.test("live: cleanup", function()
  if not E then T.skip(why_not or "not set up") end
  for _, f in ipairs(E.pids) do local p = pid(f); if p then nixio.kill(p, 15) end end
  if E.link then os.remove(E.link) end
  os.execute("rm -rf " .. E.tmp)
end)

------------------------------------------------------------------ the helper's limits, against small servers
-- a server that answers each connection with the text in ANSWER ("hang": says nothing); it
-- logs each request body it got on a line of LOG ("-" when the connection carried nothing),
-- and after the first one replaces the file ARP with ARP2 (a lease that moves mid-poll)
local SERVER = [[
local nixio = require "nixio"
pcall(nixio.signal, nixio.const.SIGPIPE, "ign")
local s = nixio.socket("inet", "stream"); s:setopt("socket", "reuseaddr", 1)
assert(s:bind("127.0.0.1", tonumber(os.getenv("P")))); s:listen(8)
s:setopt("socket", "rcvtimeo", 15)
local f = io.open(os.getenv("READY"), "w"); f:write("x"); f:close()
local a = io.open(os.getenv("ANSWER"), "rb"); local d = a:read("*a"); a:close()
local log, arp, arp2 = os.getenv("LOG"), os.getenv("ARP"), os.getenv("ARP2")
for i = 1, tonumber(os.getenv("N") or "4") do
  local c = s:accept()
  if not c then break end
  c:setopt("socket", "rcvtimeo", 2)
  local got = c:recv(8192) or ""
  if log then
    local l = io.open(log, "a"); l:write((got:match("\r\n\r\n(.*)$") or "") ~= "" and got:match("\r\n\r\n(.*)$") or "-", "\n"); l:close()
  end
  if i == 1 and arp then local w = io.open(arp, "w"); w:write(arp2); w:close() end
  if d == "hang" then nixio.nanosleep(8, 0) else
    local at = 1
    while at <= #d do local n = c:send(d, at - 1, 65536); if not n then break end; at = at + n end
  end
  c:close()
end
]]
local function server(answer, envs)
  local tmp = T.tmpdir()
  local p = port()
  T.writef(tmp .. "/server.lua", SERVER); T.writef(tmp .. "/answer", answer)
  local extra = ""
  for k, v in pairs(envs or {}) do T.writef(tmp .. "/env." .. k, v); extra = extra .. k .. "=\"$(cat " .. tmp .. "/env." .. k .. ")\" " end
  os.execute("P=" .. p .. " READY=" .. tmp .. "/ready ANSWER=" .. tmp .. "/answer LOG=" .. tmp .. "/log " .. extra .. "lua " .. tmp .. "/server.lua >/dev/null 2>&1 &")
  wait(function() return T.readf(tmp .. "/ready") end)
  return p, tmp
end
local function lines(p) local l = {}; for x in (T.readf(p) or ""):gmatch("[^\n]+") do l[#l + 1] = x end; return l end
-- o = { nopass, prep = function(tmp) before the run, arp_file, keep }
local function run(aps, deadline, o)
  o = o or {}
  local tmp = T.tmpdir()
  os.execute("mkdir -p " .. tmp .. "/pass " .. tmp .. "/ap")
  for _, a in ipairs(aps) do
    if a.id:match("^[%w_-]+$") and not o.nopass then T.writef(tmp .. "/pass/ap-" .. a.id .. ".pass", "pw\n"); os.execute("chmod 600 " .. tmp .. "/pass/ap-" .. a.id .. ".pass") end
  end
  if o.prep then o.prep(tmp) end
  T.writef(tmp .. "/job.json", json.stringify({ run = tmp, pass_dir = tmp .. "/pass", deadline_s = deadline, aps = aps,
    neigh = { ["127.0.0.1"] = MAC, ["192.0.2.1"] = MAC }, arp_file = o.arp_file, clock_file = o.clock_file }))
  local t0 = nixio.gettimeofday()
  local out = T.sh("lua " .. T.ROOT .. "/router/ap-poll.lua " .. tmp .. "/job.json 2>&1")
  local secs = nixio.gettimeofday() - t0
  local docs = {}
  for _, a in ipairs(aps) do docs[a.id] = json.parse(T.readf(tmp .. "/ap/" .. a.id .. ".json") or "null") end
  if not o.keep then os.execute("rm -rf " .. tmp) end
  return docs, out, secs, tmp
end
local function uptime() return tonumber(T.readf("/proc/uptime"):match("^[%d%.]+")) end
local SID = string.rep("5a", 16)
local LOGIN_OK = 'HTTP/1.0 200 OK\r\n\r\n{"jsonrpc":"2.0","id":1,"result":[0,{"ubus_rpc_session":"' .. SID .. '"}]}'
local REFUSED = 'HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n{"jsonrpc":"2.0","id":1,"result":[6]}'
local function arpline(mac, dev)
  return "IP address       HW type     Flags       HW address            Mask     Device\n"
    .. "127.0.0.1        0x1         0x2         " .. mac .. "     *        " .. dev .. "\n"
end

T.test("ap-poll.lua: 512 KB of empty arrays is refused before it is parsed", function()
  local p, t1 = server("HTTP/1.0 200 OK\r\n\r\n[" .. string.rep("[],", 170000) .. "[]]")
  local docs = run({ { id = "arrays", addr = "127.0.0.1", port = p, mac = MAC } })
  T.eq(docs.arrays.state, "invalid"); T.eq(docs.arrays.why, "answer has too many parts")
  os.execute("rm -rf " .. t1)
end)

T.test("ap-poll.lua: deadlines on /proc/uptime, not the wall clock", function()
  local src = T.readf(T.ROOT .. "/router/ap-poll.lua")
  T.ok(not src:find("gettimeofday", 1, true), "no wall-clock time for deadlines")
  T.ok(src:find('local function now() return uptime()', 1, true))
  local before = uptime()
  local docs = run({ { id = "none", addr = "127.0.0.1", port = port(), mac = MAC } })
  T.eq(docs.none.state, "down"); T.ok(docs.none.up >= before and docs.none.up <= uptime(), "up is this router's uptime")
end)

T.test("ap-poll.lua: the password file must be a regular file, root's, mode 600 or 400", function()
  local p, t1 = server(REFUSED, { N = "8" })
  local ap = { { id = "pw", addr = "127.0.0.1", port = p, mac = MAC } }
  local pf = function(tmp) return tmp .. "/pass/ap-pw.pass" end
  local cases = {
    { "a link to a good file", function(tmp) T.writef(tmp .. "/real", "pw\n"); os.execute("chmod 600 " .. tmp .. "/real; ln -s " .. tmp .. "/real " .. pf(tmp)) end },
    { "owned by another user", function(tmp) T.writef(pf(tmp), "pw\n"); os.execute("chmod 600 " .. pf(tmp) .. "; chown 1000 " .. pf(tmp)) end },
    { "group-readable", function(tmp) T.writef(pf(tmp), "pw\n"); os.execute("chmod 640 " .. pf(tmp)) end },
    { "a directory", function(tmp) os.execute("mkdir " .. pf(tmp) .. "; chmod 700 " .. pf(tmp)) end },
  }
  for _, c in ipairs(cases) do
    local docs = run(ap, nil, { nopass = true, prep = c[2] })
    T.eq(docs.pw.state, "auth", c[1]); T.eq(docs.pw.why, "no password stored", c[1])
  end
  T.eq(#lines(t1 .. "/log"), 0, "nothing was sent")
  local docs = run(ap, nil, { nopass = true, prep = function(tmp) T.writef(pf(tmp), "pw\n"); os.execute("chmod 400 " .. pf(tmp)) end })
  T.eq(docs.pw.why, "password not accepted", "mode 400 is fine")
  local l = lines(t1 .. "/log")
  T.eq(#l, 1); T.match(l[1], '"session","login"')
  os.execute("rm -rf " .. t1)
end)

T.test("ap-poll.lua: the address is checked again before every signed connection, on the AP's interface", function()
  local tmp = T.tmpdir()
  local arp = tmp .. "/arp"
  -- the lease moves to another device between the sign-in and the batch
  T.writef(arp, arpline(MAC, "br-lan"))
  local p, t1 = server(LOGIN_OK, { ARP = arp, ARP2 = arpline("02:00:5e:99:99:99", "br-lan") })
  local docs = run({ { id = "mv", addr = "127.0.0.1", port = p, mac = MAC, dev = "br-lan" } }, nil, { arp_file = arp })
  T.eq(docs.mv.state, "moved"); T.match(docs.mv.why, "another device")
  wait(function() return #lines(t1 .. "/log") >= 2 end, 3)
  local l = lines(t1 .. "/log")
  T.match(l[1], '"session","login"'); T.eq(l[2], "-", "the second connection carried nothing")
  T.eq(#l, 2)
  -- the address in ARP on another interface only: refused, though neigh (the collector's map) says MAC
  T.writef(arp, arpline(MAC, "wg0"))
  local p2, t2 = server(LOGIN_OK)
  docs = run({ { id = "other", addr = "127.0.0.1", port = p2, mac = MAC, dev = "br-lan" } }, nil, { arp_file = arp })
  T.eq(docs.other.state, "moved"); T.match(docs.other.why, "another interface")
  T.writef(arp, arpline("02:00:5e:99:99:99", "br-lan"))
  docs = run({ { id = "other", addr = "127.0.0.1", port = p2, mac = MAC, dev = "br-lan" } }, nil, { arp_file = arp })
  T.eq(docs.other.state, "moved")
  wait(function() return #lines(t2 .. "/log") >= 2 end, 3)
  for _, x in ipairs(lines(t2 .. "/log")) do T.eq(x, "-", "nothing sent to it") end
  os.execute("rm -rf " .. tmp .. " " .. t1 .. " " .. t2)
end)

T.test("ap-poll.lua: the clock gone mid-run ends the round cleanly; the others' files are written", function()
  local tmp = T.tmpdir()
  local clock = tmp .. "/uptime"
  T.writef(clock, "1000.00 2000.00\n")
  -- the first connection makes the clock unreadable
  local p, t1 = server(LOGIN_OK, { ARP = clock, ARP2 = "gone" })
  local docs, out = run({ { id = "slow", addr = "127.0.0.1", port = p, mac = MAC }, { id = "none", addr = "127.0.0.1", port = port(), mac = MAC } },
    nil, { clock_file = clock })
  T.eq(docs.none.state, "down"); T.eq(docs.none.why, "connection refused", "finished before: its own result")
  T.eq(docs.slow.state, "down"); T.match(docs.slow.why, "clock")
  T.ok(not out:find("traceback", 1, true) and not out:find("error", 1, true), out)
  T.match(out, "slow down"); T.match(out, "none down")
  T.eq(docs.slow.up, 1000, "the last good reading")
  -- unreadable at the start: nothing to do, exit 1
  T.writef(clock, "x")
  T.writef(tmp .. "/job.json", json.stringify({ run = tmp, aps = {}, clock_file = clock }))
  T.match(T.sh("lua " .. T.ROOT .. "/router/ap-poll.lua " .. tmp .. "/job.json 2>&1; echo rc=$?"), "no /proc/uptime\nrc=1")
  os.execute("rm -rf " .. tmp .. " " .. t1)
end)

T.test("ap-poll.lua: a failed poll keeps the last good stations for GRACE; the session belongs to one MAC and address", function()
  local good = function(age) return function(tmp)
    local u = uptime()
    T.writef(tmp .. "/ap/gone.json", json.stringify({ v = 1, id = "gone", state = "ok", up = u - age, last_ok = u - age, t = 1,
      node = { model = "Example AX3000" }, radios = { { id = "phy0" } }, stations = { ["02:00:5e:30:00:01"] = { ifname = "phy0-ap0", seen_at = u - age } } }))
  end end
  local ap = { { id = "gone", addr = "127.0.0.1", port = port(), mac = MAC } }
  local docs = run(ap, nil, { prep = good(10) })
  local d = docs.gone
  T.eq(d.state, "down"); T.ok(d.stations["02:00:5e:30:00:01"], "kept"); T.ok(d.up - d.last_ok >= 10, "and how old")
  T.eq(d.node.model, "Example AX3000")
  docs = run(ap, nil, { prep = good(A.GRACE + 5) })
  T.eq(docs.gone.state, "down"); T.eq(docs.gone.stations, nil, "too old: given up")
  -- a session stored for another MAC (the address went to another box) is never sent
  local p, t1 = server(REFUSED, { N = "2" })
  local function sess(mac) return function(tmp)
    T.writef(tmp .. "/ap/s.session", json.stringify({ mac = mac, addr = "127.0.0.1", session = SID, ifaces = { ["phy0-ap0"] = "Master" } }))
  end end
  local ap2 = { { id = "s", addr = "127.0.0.1", port = p, mac = MAC } }
  run(ap2, nil, { prep = sess("02:00:5e:99:99:99") })
  local l = lines(t1 .. "/log")
  T.match(l[1], '"session","login"'); T.ok(not l[1]:find(SID, 1, true), "signed in afresh")
  run(ap2, nil, { prep = sess(MAC) })
  l = lines(t1 .. "/log")
  T.ok(l[2]:find(SID, 1, true), "its own session is used")
  os.execute("rm -rf " .. t1)
end)

T.test("ap-poll.lua: the password file gone by the end of the run (Stop, Remove): nothing written for it", function()
  local docs, out = run({ { id = "kept", addr = "127.0.0.1", port = port(), mac = MAC }, { id = "dropped", addr = "127.0.0.1", port = port(), mac = MAC } },
    nil, { prep = function(tmp) os.remove(tmp .. "/pass/ap-dropped.pass") end })
  T.eq(docs.kept.state, "down"); T.eq(docs.dropped, nil, "no answer written again after it was deleted")
  T.match(out, "dropped gone"); T.match(out, "kept down")
  T.match(T.readf(T.ROOT .. "/router/ap-poll.lua"), "local CONNECT, PER_AP, LIMIT, MAX_APS = 2, 6, 10, 8")
end)

T.test("ap-poll.lua: an answer too large is cut off while it is read; a silent one is left", function()
  local big, t1 = server("HTTP/1.0 200 OK\r\n\r\n[" .. string.rep(" ", A.MAX_ANSWER + 10000) .. "]")
  local quiet, t2 = server("hang")
  local docs, _, secs = run({ { id = "big", addr = "127.0.0.1", port = big, mac = MAC }, { id = "quiet", addr = "127.0.0.1", port = quiet, mac = MAC } })
  T.eq(docs.big.state, "invalid"); T.eq(docs.big.why, "answer too large")
  T.eq(docs.quiet.state, "down")
  T.ok(secs < 7.5, "all at once, within the per-AP limit: " .. secs)
  os.execute("rm -rf " .. t1 .. " " .. t2)
end)

T.test("ap-poll.lua: several access points at once, the overall deadline holds", function()
  local quiet1, t1 = server("hang")
  local quiet2, t2 = server("hang")
  local ok, t3 = server('HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n{"jsonrpc":"2.0","id":1,"result":[6]}')
  local docs, out, secs = run({
    { id = "q1", addr = "127.0.0.1", port = quiet1, mac = MAC }, { id = "q2", addr = "127.0.0.1", port = quiet2, mac = MAC },
    { id = "no", addr = "127.0.0.1", port = ok, mac = MAC }, { id = "gone", addr = "192.0.2.1", port = 80, mac = MAC },
    { id = "bad id/..", addr = "127.0.0.1", port = ok, mac = MAC }, { id = "badaddr", addr = "example.com", port = ok, mac = MAC } }, 3)
  T.ok(secs < 4.5, "three dead ones cost no more than one: " .. secs)
  T.eq(docs.q1.state, "down"); T.eq(docs.q2.state, "down"); T.eq(docs.gone.state, "down")
  T.eq(docs.no.state, "auth", "the live one answered meanwhile")
  T.eq(docs["bad id/.."], nil); T.eq(docs.badaddr, nil); T.ok(not out:find("bad", 1, true), "entries that fail their checks are skipped")
  os.execute("rm -rf " .. t1 .. " " .. t2 .. " " .. t3)
  -- no job, or a job that is not one
  T.match(T.sh("lua " .. T.ROOT .. "/router/ap-poll.lua /nonexistent 2>&1; echo rc=$?"), "rc=1")
end)
