-- router/ap-listen.lua, the live join/leave feed's helper: against tests/lib/fake-ap-http.lua (a
-- stock access point's web server as the helper sees it: sign-in, system info, event streams
-- chunked as uhttpd sends them, refusals as HTTP 200 + JSON) and, in the 25.12 image, against the
-- real ubusd, rpcd and uhttpd-mod-ubus with hostapd objects that notify (tests/lib/fake-ap.uc).
-- Spool, reconnects and back-off, session renewal, the refusal that means "no permission", the
-- address check, the caps, a restart of the access point, a clean stop; and what it costs.
-- Needs nixio and a writable /tmp; the processes it starts are stopped at the end of each test.
local T = ...
local nixio = require "nixio"
local json = require "luci.jsonc"
local A = require "lookout.aps"
local EV = require "lookout.apevents"

local MAC = "02:00:5e:30:ff:00"
local PW = "0123456789abcdef0123456789abcdef"
local function sleep(s) nixio.nanosleep(math.floor(s), math.floor((s % 1) * 1e9)) end
local function wait(cond, secs)
  for _ = 1, (secs or 5) * 20 do if cond() then return true end; sleep(0.05) end
  return false
end
local function port() return 20000 + (os.time() * 7 + math.random(0, 9999)) % 20000 end
local function bg(cmd) return tonumber(T.sh("(" .. cmd .. ") >/dev/null 2>&1 & echo $!")) end
local function alive(pid) return pid and io.open("/proc/" .. pid .. "/stat") ~= nil end
local function stop(pid) if pid then nixio.kill(pid, 15); wait(function() return not alive(pid) end, 2) end end

local function lines(p) local t = {}; for l in (T.readf(p) or ""):gmatch("[^\n]+") do t[#t + 1] = l end; return t end
local function count(p, pat) local n = 0; for _, l in ipairs(lines(p)) do if l:find(pat) then n = n + 1 end end; return n end

-- one fake access point and one listener for it
local function rig(o)
  o = o or {}
  local tmp = T.tmpdir()
  local r = { tmp = tmp, port = port(), log = tmp .. "/ap.log", ctl = tmp .. "/ctl.json", run = tmp .. "/run" }
  os.execute("mkdir -p " .. tmp .. "/pass " .. r.run)
  T.writef(tmp .. "/pass/ap-attic.pass", PW .. "\n"); os.execute("chmod 600 " .. tmp .. "/pass/ap-attic.pass")
  local cfg = { port = r.port, log = r.log, password = PW, ctl = r.ctl }
  for k, v in pairs(o.server or {}) do cfg[k] = v end
  T.writef(tmp .. "/srv.json", json.stringify(cfg))
  T.writef(r.log, "")
  r.srv = bg("lua " .. T.ROOT .. "/tests/lib/fake-ap-http.lua " .. tmp .. "/srv.json")
  wait(function() local s = nixio.socket("inet", "stream"); local ok = s:connect("127.0.0.1", r.port); s:close(); return ok end, 3)
  r.job = { v = 1, run = r.run, pass_dir = tmp .. "/pass", parent = o.parent, renew_s = o.renew_s, retry_s = o.retry_s, beat_s = o.beat_s or 1,
            missing_s = o.missing_s, quiet_s = o.quiet_s, quick_s = o.quick_s,
            arp_file = o.arp_file, neigh = { ["127.0.0.1"] = MAC },
            aps = { { id = "attic", addr = "127.0.0.1", port = r.port, mac = MAC, ifaces = o.ifaces or { "phy1-ap0" } } } }
  r.jobf = tmp .. "/listen.json"
  r.write = function() T.writef(r.jobf .. ".tmp", json.stringify(r.job)); os.rename(r.jobf .. ".tmp", r.jobf) end
  r.write()
  r.start = function() r.pid = bg("lua " .. T.ROOT .. "/router/ap-listen.lua " .. r.jobf); return r.pid end
  r.spool = function() return EV.decode(T.readf(r.run .. "/ap/attic.live") or "", "attic") end
  r.ctl_ = function(v) T.writef(r.ctl .. ".tmp", json.stringify(v)); os.rename(r.ctl .. ".tmp", r.ctl) end
  r.done = function() stop(r.pid); stop(r.srv); os.execute("rm -rf " .. tmp) end
  if o.start ~= false then r.start() end
  return r
end
-- the fixture's events, as the access point sent them
local function fixture_events()
  local out = {}
  for t, d in T.readf(T.fixture("aps/live-stream.txt")):gmatch("event: (%S+)\ndata: ([^\n]*)\n\n") do out[#out + 1] = { at = 0.2 + #out * 0.02, type = t, data = d } end
  return out
end

T.test("ap-listen: the real stream's joins and leaves reach the spool; probes never do", function()
  local r = rig({ server = { events = fixture_events() } })
  local ok = wait(function() local s = r.spool(); return s and s.seq >= 7 end, 6)
  local s, text = r.spool(), T.readf(r.run .. "/ap/attic.live") or ""
  local mode = require("nixio.fs").stat(r.run .. "/ap/attic.live", "modedec")
  r.done()
  T.ok(ok, "seven events kept: " .. text)
  T.eq(s.state, "on"); T.same(s.ifaces, { ["phy1-ap0"] = "on" })
  local k = {}; for _, e in ipairs(s.events) do k[#k + 1] = e.k .. ":" .. e.e .. (e.r and (":" .. e.r) or "") end
  T.same(k, { "try:auth", "try:assoc", "join:sta-authorized", "leave:disassoc", "leave:disassoc", "leave:inactive-deauth:out_of_range", "leave:disassoc" })
  T.eq(s.events[3].m, "02:00:5e:40:00:11"); T.eq(s.events[3].i, "phy1-ap0"); T.ok(s.events[3].u > 0 and s.events[3].t > 1e9)
  T.ok(not text:find("probe", 1, true), "no probe written"); T.ok(not text:find("02:00:5e:40:00:2", 1, true), "no passer-by's address written")
  T.ok(not text:find(PW, 1, true))
  T.eq(mode, 600, "owner-only")
end)

T.test("ap-listen: refused with a fresh session too: needs permission, after one more sign-in only", function()
  local r = rig({ server = { sub = "denied" }, retry_s = 3 })
  local ok = wait(function() local s = r.spool(); return s and s.state == "needs_permission" end, 5)
  local logins, subs = count(r.log, "^login ok"), count(r.log, "^sub phy1%-ap0 denied")
  T.ok(ok, "needs_permission")
  T.eq(logins, 2, "the first session, and one fresh one"); T.eq(subs, 2)
  sleep(1.5)
  T.eq(count(r.log, "^login"), 2, "then it waits (retry_s)")
  -- asked again after retry_s; and at once when the owner presses Check (the job's chk)
  wait(function() return count(r.log, "^sub") >= 4 end, 5)
  T.ok(count(r.log, "^sub") >= 4, "asked again after a while")
  r.ctl_({ set = { sub = "ok" } })
  r.job.aps[1].chk = 1700000000; r.write()
  ok = wait(function() local s = r.spool(); return s and s.state == "on" end, 6)
  r.done()
  T.ok(ok, "on once the permission is there and Check was pressed")
end)

T.test("ap-listen: a session that is gone is refused the same way: one new sign-in, then the stream", function()
  local r = rig({ server = { sub = "denied_once" } })
  local ok = wait(function() local s = r.spool(); return s and s.state == "on" end, 5)
  local logins = count(r.log, "^login ok")
  r.done()
  T.ok(ok); T.eq(logins, 2)
end)

T.test("ap-listen: renewal keeps the session; one that expired is signed in again, the stream stays", function()
  local r = rig({ server = { renew = "expired_once" }, renew_s = 1 })
  local ok = wait(function() return count(r.log, "^renew ok") >= 2 end, 6)
  local log = T.readf(r.log)
  r.done()
  T.ok(ok, log)
  T.match(log, "renew expired\nlogin ok\n")
  local subs = 0; for _ in log:gmatch("sub phy1%-ap0 ok") do subs = subs + 1 end
  T.eq(subs, 1, "the open stream was not opened again")
end)

T.test("ap-listen: an access point that restarted (its uptime went back): its streams are opened again", function()
  local r = rig({ server = { uptime = 5000 }, renew_s = 1 })
  wait(function() return count(r.log, "^renew ok") >= 1 end, 4)
  r.ctl_({ set = { uptime = 20 } })
  local ok = wait(function() return count(r.log, "^sub phy1%-ap0 ok") >= 2 end, 5)
  wait(function() local x = r.spool(); return x and x.state == "on" end, 3)
  local s = r.spool()
  r.done()
  T.ok(ok, "opened again"); T.eq(s and s.state, "on")
end)

T.test("ap-listen: a stream that ends is opened again after a growing wait", function()
  local r = rig({ server = { close_s = 0.3 } })
  sleep(8)
  local subs, ends = count(r.log, "^sub phy1%-ap0 ok"), count(r.log, "^end ")
  local s = r.spool()
  r.done()
  -- open at 0, ended at 0.3, again ~2 s later, ended, again ~5 s later: 3 in 8 s, not dozens
  T.ok(subs >= 2 and subs <= 3, "subscribed " .. subs .. " times in 8 s"); T.ok(ends >= 2)
  T.ok(s and s.state ~= "needs_permission")
end)

-- uhttpd closes a stream nothing was sent on for its network timeout (-T, 30 s by default; measured
-- on OpenWrt 25.12: 30 s after the last event, no last empty chunk). Here: idle 1.5 s, quiet_s 1.
local function idle_close(abrupt)
  local r = rig({ server = { idle_s = 1.5, abrupt = abrupt }, quiet_s = 1, quick_s = 1 })
  local function subs() return count(r.log, "^sub phy1%-ap0 ok") end
  T.ok(wait(function() local x = r.spool(); return x and x.state == "on" end, 4), "on")
  -- watch for 8 s: every idle end, how soon the stream is back; the spool never says anything but on
  local ends, gaps, off, emitted = 0, {}, {}, false
  local stop_at = nixio.gettimeofday() + 8
  local ended_at
  while nixio.gettimeofday() < stop_at do
    local n = count(r.log, "^idle phy1%-ap0")
    if n > ends then ends, ended_at = n, nixio.gettimeofday() end
    if ended_at and subs() > ends then gaps[#gaps + 1] = nixio.gettimeofday() - ended_at; ended_at = nil end
    -- right after the second reopen: a join, sent at once
    if not emitted and subs() >= 3 then
      emitted = true
      r.ctl_({ emit = { { type = "sta-authorized", data = { address = "02:00:5e:40:00:31", ifname = "phy1-ap0", ["auth-alg"] = "psk" } } } })
    end
    local x = r.spool()
    if x and (x.state ~= "on" or x.ifaces["phy1-ap0"] ~= "on") then off[#off + 1] = tostring(x.state) .. "/" .. tostring(x.ifaces["phy1-ap0"]) end
    sleep(0.05)
  end
  local x = r.spool()
  r.done()
  local worst = 0; for _, g in ipairs(gaps) do worst = math.max(worst, g) end
  T.ok(ends >= 3, "the access point ended the stream " .. ends .. " times")
  T.ok(#gaps >= 3 and worst <= 1, "opened again within 1 s each time (" .. #gaps .. ", worst " .. string.format("%.2f", worst) .. " s)")
  T.eq(#off, 0, "on all along, not " .. table.concat(off, " "))
  local joined = false
  for _, e in ipairs(x and x.events or {}) do if e.k == "join" and e.m == "02:00:5e:40:00:31" then joined = true end end
  T.ok(joined, "the join sent right after a reopen is in the spool")
end

T.test("ap-listen: uhttpd's idle close (no last chunk): opened again at once, still on, no back-off", function()
  idle_close(true)
end)

T.test("ap-listen: uhttpd's idle close (last empty chunk sent): opened again at once, still on, no back-off", function()
  idle_close(false)
end)

T.test("ap-listen: at most one quick reopen a stream every quick_s; a stream that ends soon after its head still backs off", function()
  -- ends 1.5 s after each open; quick_s 10: the first end reopens at once, the next waits its back-off (2 s)
  local r = rig({ server = { idle_s = 1.5 }, quiet_s = 1, quick_s = 10 })
  sleep(6.5)
  local subs = count(r.log, "^sub phy1%-ap0 ok")
  r.done()
  -- opened at 0, ended 1.5, again ~1.5 (quick), ended 3, again ~5 (back-off): 3, not 4
  T.eq(subs, 3, "subscribed " .. subs .. " times in 6.5 s")
end)

T.test("ap-listen: no such interface (its radio is off): missing, not a failure of the others", function()
  local r = rig({ server = { sub = "missing" } })
  local ok = wait(function() local s = r.spool(); return s and s.ifaces["phy1-ap0"] == "missing" end, 4)
  sleep(1)
  local subs = count(r.log, "^sub")
  r.done()
  T.ok(ok); T.eq(subs, 1, "not asked again soon")
end)

T.test("ap-listen: missing right after a Wi-Fi reload: not on, asked again after 5 s, on again", function()
  local r = rig({ server = { sub = "missing" } })
  local ok = wait(function() local s = r.spool(); return s and s.ifaces["phy1-ap0"] == "missing" end, 4)
  local s = r.spool()
  local t0 = os.time()
  r.ctl_({ set = { sub = "ok" } })
  local back = wait(function() local x = r.spool(); return x and x.state == "on" end, 9)
  local took, subs = os.time() - t0, count(r.log, "^sub")
  r.done()
  T.ok(ok); T.ok(s.state ~= "on", "a stream waiting on its object is not on: " .. tostring(s.state))
  T.ok(back, "on again"); T.eq(subs, 2, "asked once more"); T.ok(took >= 3 and took <= 8, "after about 5 s, not 300: " .. took)
end)

T.test("ap-listen: missing at every wait: its radio is off, the other interface's stream makes it on", function()
  local r = rig({ server = { missing_if = { ["phy1-ap0"] = true } }, ifaces = { "phy0-ap0", "phy1-ap0" }, missing_s = { 0.5, 0.5, 0.5, 300 } })
  local first = wait(function() local s = r.spool(); return s and s.ifaces["phy0-ap0"] == "on" and s.ifaces["phy1-ap0"] == "missing" end, 4)
  local s1 = r.spool()
  local ok = wait(function() local s = r.spool(); return s and s.state == "on" end, 6)
  local misses = count(r.log, "^sub phy1%-ap0 missing")
  sleep(1)
  local later = count(r.log, "^sub phy1%-ap0 missing")
  r.done()
  T.ok(first); T.ok(s1.state ~= "on", "not on while the waits are short: " .. tostring(s1.state))
  T.ok(ok, "on once the longest wait is reached"); T.eq(misses, 4); T.eq(later, 4, "then the longest wait")
end)

T.test("ap-listen: nothing signed goes to an address that another device holds now", function()
  local tmp = T.tmpdir()
  T.writef(tmp .. "/arp", "IP address       HW type     Flags       HW address            Mask     Device\n127.0.0.1        0x1         0x2         02:00:5e:99:99:99     *        lo\n")
  local r = rig({ arp_file = tmp .. "/arp" })
  local ok = wait(function() local s = r.spool(); return s and s.state == "off" end, 4)
  local s, log = r.spool(), T.readf(r.log)
  r.done(); os.execute("rm -rf " .. tmp)
  T.ok(ok); T.match(s.why, "another device"); T.eq(log, "", "no sign-in, no stream")
end)

T.test("ap-listen: at most 10 events an access point a second; a huge line and garbage change nothing", function()
  local r = rig({ server = { raw = "event: sta-authorized\ndata: " .. string.rep("z", 100000) .. "\n\n" .. string.rep("\0\255garbage", 2000) .. "\n\n" } })
  wait(function() local s = r.spool(); return s and s.state == "on" end, 4)
  sleep(5)   -- (118 KB at BYTES_S, 32 KB a second: read through before the burst)
  local burst = {}
  for i = 1, 50 do burst[i] = { type = "sta-authorized", data = { address = string.format("02:00:5e:40:01:%02x", i), ifname = "phy1-ap0" } } end
  r.ctl_({ emit = burst })
  sleep(1.5)
  local s = r.spool()
  local rss = tonumber((T.readf("/proc/" .. r.pid .. "/status") or ""):match("VmRSS:%s*(%d+)"))
  r.done()
  T.eq(s.seq, 10, "ten kept"); T.eq(s.dropped, 40, "the rest counted")
  T.ok(rss and rss < 8192, "resident memory " .. tostring(rss) .. " kB")
end)

T.test("ap-listen: at most 32 KB read a second from one stream (a flood waits its turn)", function()
  local flood = string.rep("event: probe\ndata: {\"address\":\"02:00:5e:40:00:21\",\"x\":\"" .. string.rep("y", 3000) .. "\"}\n\n", 66)
  local join = "event: sta-authorized\ndata: {\"address\":\"02:00:5e:40:00:11\",\"ifname\":\"phy1-ap0\",\"auth-alg\":\"open\"}\n\n"
  local r = rig({ server = { raw = flood .. join } })
  wait(function() local s = r.spool(); return s and s.state == "on" end, 4)
  sleep(2.5)
  local early = r.spool()
  local got = wait(function() local s = r.spool(); return s and s.seq == 1 end, 9)
  r.done()
  T.eq(early.seq, 0, "200 KB is not read through in 2.5 s"); T.ok(got, "then the join comes through")
end)

T.test("ap-listen: it stops when its job goes, when its parent is gone, or when another takes over", function()
  local r = rig()
  wait(function() local s = r.spool(); return s and s.state == "on" end, 4)
  os.remove(r.jobf)
  local ok = wait(function() return not alive(r.pid) end, 4)
  local s = r.spool()
  T.ok(ok, "stopped"); T.eq(s.state, "off"); T.eq(io.open(r.run .. "/ap/listen.pid"), nil, "its heartbeat file gone")
  -- its parent (the collector) gone
  local parent = bg("sleep 30")
  r.job.parent = parent; r.write(); r.start()
  wait(function() local x = r.spool(); return x and x.state == "on" end, 4)
  stop(parent)
  T.ok(wait(function() return not alive(r.pid) end, 5), "stopped with its parent")
  -- a second listener: the first one goes
  r.job.parent = nil; r.write()
  local first = r.start()
  wait(function() return T.readf(r.run .. "/ap/listen.pid") ~= nil end, 3)
  local second = r.start()
  T.ok(wait(function() return not alive(first) end, 5), "the first one gave way")
  T.ok(alive(second))
  r.done()
end)

T.test("ap-listen: giving way to another listener leaves the spools alone (they are the new one's)", function()
  local r = rig({ beat_s = 30 })   -- (its own heartbeat would write over the other's at once)
  T.ok(wait(function() local s = r.spool(); return s and s.state == "on" end, 4))
  -- another listener's heartbeat (as a newer one writes it); the first gives way within 2 s
  T.writef(r.run .. "/ap/listen.pid", json.stringify({ pid = 1, boot = 1, up = 1 }))
  T.ok(wait(function() return not alive(r.pid) end, 5), "gave way")
  local s = r.spool()
  r.done()
  T.eq(s.state, "on", "not written over as off"); T.eq(s.why, nil)
end)

T.test("ap-listen: what it costs (memory and CPU, measured)", function()
  -- a busy street: 50 probes and a join or leave a second, for 20 s, on two interfaces
  local evs = {}
  local probe = T.readf(T.fixture("aps/live-stream.txt")):match("event: probe\ndata: ([^\n]*)\n")
  for i = 0, 999 do
    evs[#evs + 1] = { at = i * 0.02, type = "probe", data = probe }
    if i % 50 == 0 then evs[#evs + 1] = { at = i * 0.02, type = i % 100 == 0 and "sta-authorized" or "disassoc", data = { address = "02:00:5e:40:00:11" } } end
  end
  local r = rig({ server = { events = evs }, ifaces = { "phy0-ap0", "phy1-ap0" } })
  wait(function() local s = r.spool(); return s and s.state == "on" end, 4)
  local function cpu() local f = T.readf("/proc/" .. r.pid .. "/stat") or ""; local u, s = f:match("^%d+ %b() %S+" .. string.rep(" %S+", 10) .. " (%d+) (%d+)"); return (tonumber(u) or 0) + (tonumber(s) or 0) end
  local c0, t0 = cpu(), nixio.gettimeofday()
  sleep(20)
  local c1, t1 = cpu(), nixio.gettimeofday()
  local st = T.readf("/proc/" .. r.pid .. "/status") or ""
  local rss, peak = tonumber(st:match("VmRSS:%s*(%d+)")), tonumber(st:match("VmHWM:%s*(%d+)"))
  local s = r.spool()
  r.done()
  local pct = (c1 - c0) / 100 / (t1 - t0) * 100
  io.write(string.format("  info  ap-listen: 2 streams, 100 probes/s dropped + 2 kept events/s for %.0f s: CPU %.1f%%, RSS %d kB (peak %d kB), spool %d events\n",
    t1 - t0, pct, rss or -1, peak or -1, s and #s.events or -1))
  T.ok(s and s.seq >= 20, "kept events")
  T.ok(rss and rss < 8192)
end)

------------------------------------------------------------------ the real daemons (25.12: hostapd objects that notify)
T.test("ap-listen: real uhttpd: the stream with ':subscribe', needs_permission without it", function()
  if not T.readf("/.dockerenv") then T.skip("not in a container") end
  if T.sh("id -u"):match("^%d+") ~= "0" then T.skip("not root") end
  for _, c in ipairs({ "ubusd", "rpcd", "uhttpd", "ucode", "uci" }) do if T.sh("command -v " .. c .. " 2>/dev/null") == "" then T.skip(c .. " not installed") end end
  if os.execute("ucode -e \"require('uloop')\" >/dev/null 2>&1") ~= 0 then T.skip("no ucode uloop (24.10): hostapd objects that notify need it") end
  local tmp = T.tmpdir()
  local sock, p = tmp .. "/ubus.sock", port()
  os.execute("mkdir -p " .. tmp .. "/www " .. tmp .. "/run " .. tmp .. "/pass /var/run/ubus /var/lock")
  local pids = {}
  local function start(cmd) pids[#pids + 1] = bg(cmd) end
  local function listed(name) return T.sh("ubus -s " .. sock .. " list 2>/dev/null"):find(name, 1, true) end
  start("ubusd -s " .. sock)
  wait(function() return io.open(sock) ~= nil or require("nixio.fs").stat(sock) ~= nil end, 3)
  start("ucode " .. T.ROOT .. "/tests/lib/fake-ap.uc " .. sock)
  wait(function() return listed("lookout_test") end, 4)
  start("rpcd -s " .. sock .. " -t 30")
  wait(function() return listed("session") end, 4)
  local rpcd = pids[#pids]
  local cred = A.credentials()
  local saved_rpcd, saved_keep = T.readf("/etc/config/rpcd"), T.readf("/etc/sysupgrade.conf")
  local function paste(acl)
    local cmd = A.setup_command({ hash = cred.hash })
    if acl then cmd = cmd:gsub(A.ACL:gsub("%p", "%%%0"), (acl:gsub("%%", "%%%%"))) end
    T.writef(tmp .. "/paste.sh", (cmd:gsub("/etc/init%.d/rpcd reload", "kill -HUP " .. rpcd)))
    local out = T.sh("sh " .. tmp .. "/paste.sh 2>&1")
    sleep(0.5)
    return out
  end
  local function cleanup()
    for _, x in ipairs(pids) do stop(x) end
    os.remove(A.ACL_PATH)
    if saved_rpcd then T.writef("/etc/config/rpcd", saved_rpcd) end
    if saved_keep then T.writef("/etc/sysupgrade.conf", saved_keep) end
    os.execute("rm -rf " .. tmp)
  end
  local ok, err = pcall(function()
    -- set up as before this feed (no ":subscribe"): polling works, the feed says it needs permission
    T.match(paste(A.ACL:gsub(', ":subscribe"', "")), "access point ready")
    start("uhttpd -f -h " .. tmp .. "/www -p 127.0.0.1:" .. p .. " -u /ubus -U " .. sock)
    wait(function() local s = nixio.socket("inet", "stream"); local c = s:connect("127.0.0.1", p); s:close(); return c end, 3)
    T.writef(tmp .. "/pass/ap-attic.pass", cred.password .. "\n"); os.execute("chmod 600 " .. tmp .. "/pass/ap-attic.pass")
    local job = { v = 1, run = tmp .. "/run", pass_dir = tmp .. "/pass", beat_s = 1, neigh = { ["127.0.0.1"] = MAC },
                  aps = { { id = "attic", addr = "127.0.0.1", port = p, mac = MAC, ifaces = { "phy0-ap0", "phy1-ap0" } } } }
    T.writef(tmp .. "/listen.json", json.stringify(job))
    start("lua " .. T.ROOT .. "/router/ap-listen.lua " .. tmp .. "/listen.json")
    local function spool() return EV.decode(T.readf(tmp .. "/run/ap/attic.live") or "", "attic") end
    T.ok(wait(function() local s = spool(); return s and s.state == "needs_permission" end, 6), "needs_permission without :subscribe")
    -- the owner runs the setup command again (now with :subscribe) and presses Check
    T.match(paste(), "access point ready")
    job.aps[1].chk = 1; T.writef(tmp .. "/listen.json.tmp", json.stringify(job)); os.rename(tmp .. "/listen.json.tmp", tmp .. "/listen.json")
    T.ok(wait(function() local s = spool(); return s and s.state == "on" end, 6), "on")
    local function emit(ifn, typ, data) os.execute("ubus -s " .. sock .. " call lookout_test emit '" .. json.stringify({ ifname = ifn, type = typ, data = data }) .. "' >/dev/null 2>&1") end
    emit("phy1-ap0", "probe", { address = "02:00:5e:40:00:21", signal = -80 })
    emit("phy1-ap0", "sta-authorized", { address = "02:00:5e:40:00:11", ifname = "phy1-ap0", ["auth-alg"] = "psk" })
    emit("phy0-ap0", "deauth", { address = "02:00:5e:40:00:12", ifname = "phy0-ap0" })
    T.ok(wait(function() local s = spool(); return s and s.seq >= 2 end, 4), "events arrive")
    local s = spool()
    -- Each interface has its own stream. Either socket can become readable first.
    T.eq(#s.events, 2)
    local by_iface = {}
    for _, event in ipairs(s.events) do by_iface[event.i] = event end
    local join, leave = by_iface["phy1-ap0"], by_iface["phy0-ap0"]
    T.ok(join and leave, "one event from each interface")
    T.eq(join.k, "join"); T.eq(join.m, "02:00:5e:40:00:11")
    T.eq(leave.k, "leave"); T.eq(leave.m, "02:00:5e:40:00:12"); T.eq(leave.r, "left")
    T.ok(not T.readf(tmp .. "/run/ap/attic.live"):find("02:00:5e:40:00:21", 1, true), "the probe was dropped")
  end)
  cleanup()
  if not ok then error(err, 0) end
end)
