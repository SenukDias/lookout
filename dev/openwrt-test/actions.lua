-- actions.lua <base url> <key>: every dashboard write action through the package's web server, which
-- runs api.lua as the unprivileged user `lookout`. api.lua must hand each one to the root collector
-- through the command spool (lib/lookout/spool.lua, lib/lookout/actions.lua); this checks the
-- answers the page gets, what root wrote, and that nothing a request carries reaches a shell.
-- Run as root inside the test container by smoke-package.sh, after the setup wizard. Prints
-- "PASS <what>" / "FAIL <what>" lines (smoke-package.sh counts them) and other lines as notes.
-- Nothing here leaves the container: the webhook points at a closed local port, and the ad block
-- list download is a stub that fails (smoke-package.sh puts it in place).
local jsonc = require "luci.jsonc"
local fs = require "nixio.fs"
local nixio = require "nixio"
local URL, KEY = arg[1], arg[2]
local RUN, DATA = "/tmp/lookout", "/srv/lookout"
local D = "/tmp/actions." .. tostring(os.time())
os.execute("mkdir -p " .. D)
local function readf(p) local f = io.open(p); if not f then return nil end; local s = f:read("*a"); f:close(); return s end
local function writef(p, s) local f = io.open(p, "w"); f:write(s); f:close() end
local function sh(c) local p = io.popen(c); local s = p:read("*a"); p:close(); return s end
local function check(what, cond, note) print((cond and "PASS " or "FAIL ") .. what .. ((not cond and note) and (" (" .. note .. ")") or "")) end

-- one call as the page makes it; returns status, parsed body, raw body, seconds
local function call(op, body, hdr)
  local cmd = "curl -s -o " .. D .. "/b -w '%{http_code} %{time_total}' -b lookout_key=" .. KEY .. " " .. (hdr or "")
  if body then
    writef(D .. "/in", body)
    cmd = cmd .. "-X POST -H 'Content-Type: application/json' --data-binary @" .. D .. "/in "
  end
  local st, t = sh(cmd .. "'" .. URL .. "/api/x?op=" .. op .. "'"):match("^(%d+) ([%d%.]+)")
  local raw = readf(D .. "/b") or ""
  return tonumber(st), jsonc.parse(raw) or {}, raw, tonumber(t)
end
local function queue_empty() return sh("ls " .. RUN .. "/cmd"):match("^%s*$") ~= nil end
local function owner(p) local st = fs.stat(p); return st and st.uid, st and st.gid, st and st.modedec end
local function lsl(p) local m, u, g = sh("ls -ln " .. p .. " 2>/dev/null"):match("^(%S+)%s+%S+%s+(%d+)%s+(%d+)"); return (m or "?") .. " " .. (u or "?") .. ":" .. (g or "?") end
local WEB = tonumber(sh("id -u lookout"):match("%d+") or "")
local WEBG = tonumber(sh("id -g lookout"):match("%d+") or "")

check("the web server is httpd.lua --daemon running as lookout (uid " .. tostring(WEB) .. ")", sh("ps ww | grep -v grep | grep 'httpd.lua --daemon'"):match("^%s*%d+ lookout ") ~= nil)
-- the web user cannot write what the actions change
local probe = sh("lua -e 'local n = require \"nixio\"; n.setgid(" .. WEBG .. "); n.setuid(" .. WEB .. "); " ..
                 "local ok = {}; for _, p in ipairs({ \"" .. DATA .. "/x\", \"/etc/lookout/x\", \"" .. RUN .. "/x\", \"/etc/config/x\" }) do " ..
                 "local f = io.open(p, \"w\"); if f then f:close(); os.remove(p); ok[#ok + 1] = p end end; print(#ok == 0 and \"none\" or table.concat(ok, \" \"))' 2>&1")
check("as lookout, the data dir, /etc/lookout, the run dir and /etc/config are not writable", probe:match("^none") ~= nil, probe)

local slow = 0
-- every write action: the page's request, the answer it expects, what root changed
local function act(what, op, body, want_status, test)
  local st, j, raw, t = call(op, body)
  if t and t > slow then slow = t end
  local ok = st == want_status and (not test or test(j, raw))
  check(what .. " -> " .. tostring(st) .. string.format(" in %.1f s", t or -1), ok, raw:sub(1, 160))
  return j, raw
end
local MAC, MAC2 = "02:00:5e:00:00:61", "02:00:5e:00:00:62"

act("rename", "rename", jsonc.stringify({ mac = MAC:upper(), name = "Smoke <TV>" }), 200, function(j) return j.ok and j.name == "Smoke TV" end)
local names = jsonc.parse(readf(DATA .. "/names.json") or "") or {}
check("names.json has the name, written by root", names[MAC] == "Smoke TV" and owner(DATA .. "/names.json") == 0)
act("block", "block", '{"mac":"' .. MAC2 .. '"}', 200, function(j) return j.ok and j.blocked == true end)
check("blocked.json lists it (root's file)", (readf(DATA .. "/blocked.json") or ""):find(MAC2, 1, true) and owner(DATA .. "/blocked.json") == 0)
print("  note: nft table after block: " .. (sh("nft list table inet lookout 2>/dev/null | grep -c " .. MAC2):gsub("%s", "")) .. " rule line(s) for the MAC")
act("unblock", "unblock", '{"mac":"' .. MAC2 .. '"}', 200, function(j) return j.ok and j.blocked == false end)
check("blocked.json no longer lists it", not (readf(DATA .. "/blocked.json") or ""):find(MAC2, 1, true))
-- the container has no LAN: the collector refuses an address outside it (the check runs as root)
act("capture (no LAN here: refused by the collector)", "capture", '{"mac":"' .. MAC2 .. '","ip":"192.168.1.20"}', 400, function(j) return j.error == "ip" or j.error == "no_lan" end)
act("wifi_save (a room without a reading)", "wifi_save", '{"room":"Smoke hall","only":true,"band":"5","sig":-50}', 200,
    function(j) return type(j.rooms) == "table" and j.rooms[1] and j.rooms[1].n == "Smoke hall" end)
check("wifi.json written by root", (readf(DATA .. "/wifi.json") or ""):find("Smoke hall", 1, true) and owner(DATA .. "/wifi.json") == 0)
act("wifi_del", "wifi_del", '{"room":"Smoke hall"}', 200, function(j) return type(j.rooms) == "table" and #j.rooms == 0 end)
act("features: per-device site lists on", "features", '{"per_device_domains":true}', 200, function(j) return j.ok and j.features and j.features.per_device_domains == true end)
check("UCI lookout.features.per_device_domains=1", sh("uci -q get lookout.features.per_device_domains"):match("^1") ~= nil)
act("features: off again", "features", '{"per_device_domains":false}', 200)
check("UCI lookout.features.per_device_domains=0", sh("uci -q get lookout.features.per_device_domains"):match("^0") ~= nil)
act("adblock on", "adblock", '{"on":true}', 200, function(j) return j.ok and j.on == true end)
check("adblock.on written by root", owner(DATA .. "/adblock.on") == 0)
act("adblock_allow", "adblock_allow", '{"domain":"Ads.Example"}', 200, function(j) return j.ok and j.allowed == true end)
check("adblock.allow has the domain", (readf(DATA .. "/adblock.allow") or ""):find("ads.example\n", 1, true) ~= nil)
act("adblock_update", "adblock_update", "{}", 200, function(j) return j.ok end)
local ab
for _ = 1, 10 do ab = readf(RUN .. "/adblock.status") or ""; if ab:find("busy=0", 1, true) then break end; nixio.nanosleep(0, 500000000) end
check("adblock.sh ran as root (status written; the stub download failed)", ab:find("Could not download", 1, true) ~= nil and owner(RUN .. "/adblock.status") == 0, ab)
act("adblock off", "adblock", '{"on":false}', 200, function(j) return j.ok and j.on == false end)
check("adblock.on removed", fs.stat(DATA .. "/adblock.on") == nil)

-- Settings → Cloud sync
local m = act("sync_apply: Prometheus", "sync_apply", '{"sink":{"id":"smoke_prom","label":"Smoke Prometheus","type":"metrics","enabled":true}}', 200,
              function(j) return j.ok and type(j.token) == "string" and #j.token == 32 end)
check("sink saved in UCI by root", sh("uci -q get lookout.smoke_prom.type"):match("^metrics") ~= nil)
check("metrics token file root:lookout 0640 (the web server checks it)", lsl("/etc/lookout/sink-smoke_prom.token") == "-rw-r----- 0:" .. WEBG, lsl("/etc/lookout/sink-smoke_prom.token"))
local st, _, raw = call("metrics", nil, "-H 'Authorization: Bearer " .. tostring(m.token) .. "' ")
check("GET op=metrics with that bearer token: 200, Prometheus text", st == 200 and raw:find("\nlookout_up 1", 1, true) ~= nil, raw:sub(1, 80))
st = call("metrics", nil, "-H 'Authorization: Bearer 00000000000000000000000000000000' ")
check("a wrong bearer token: 401", st == 401)
act("sync_apply: webhook with a secret", "sync_apply",
    '{"sink":{"id":"smoke_hook","label":"Smoke hook","type":"webhook","url":"http://127.0.0.1:9/hook","level":"totals","interval":300,"enabled":true},"token":"smoke-secret-1"}', 200,
    function(j) return j.ok and j.token == nil end)
check("webhook secret file root-only 0600", lsl("/etc/lookout/sink-smoke_hook.token") == "-rw------- 0:0", lsl("/etc/lookout/sink-smoke_hook.token"))
local _, v = call("sync")
local hook
for _, x in ipairs(v.sinks or {}) do if x.id == "smoke_hook" then hook = x end end
check("op=sync (read as lookout) shows the secret is saved without reading it", hook and hook.has_token == true)
act("sync_test: webhook (nothing listens: ok=false, said why)", "sync_test", '{"sink":{"id":"smoke_hook","type":"webhook","url":"http://127.0.0.1:9/hook"}}', 200,
    function(j) return j.ok == false and type(j.detail) == "string" end)
act("sync_preview (read only, answered by the web server)", "sync_preview", '{"sink":{"type":"webhook","url":"http://127.0.0.1:9/hook","level":"totals"}}', 200,
    function(j) return j.level == "totals" and type(j.tables) == "table" end)
act("sync_estimate", "sync_estimate", '{"sink":{"type":"webhook","url":"http://127.0.0.1:9/hook","level":"totals"}}', 200, function(j) return j.level == "totals" end)
act("history_hello: no database destination (404 from the collector)", "history_hello", nil, 404, function(j) return j.error == "no libSQL destination" end)
act("history&from=: same", "history&from=2026-01-01", nil, 404)
act("sync_remove: webhook", "sync_remove", '{"id":"smoke_hook","forget_queue":true}', 200, function(j) return j.ok end)
check("its secret file is gone, the UCI section too", fs.stat("/etc/lookout/sink-smoke_hook.token") == nil and sh("uci -q get lookout.smoke_hook"):match("^%s*$") ~= nil)
act("sync_remove: Prometheus", "sync_remove", '{"id":"smoke_prom","forget_queue":true}', 200)
act("sync_apply refused by the collector's own checks (400, its reason)", "sync_apply", '{"sink":{"id":"smoke_x","type":"webhook","url":"http://8.8.8.8/x"},"token":"t"}', 400,
    function(j) return j.ok == false and (j.detail or ""):find("https", 1, true) ~= nil end)
check("every queued request was taken", queue_empty())
check("each answer came back within 15 s", slow < 15, string.format("slowest %.1f s", slow))

-- nothing a request carries reaches a shell; refused before anything is queued
local evil = {
  { "block", '{"mac":"02:00:5e:00:00:63; touch /tmp/pwned"}' }, { "capture", '{"mac":"02:00:5e:00:00:63","ip":"1.2.3.4$(touch /tmp/pwned)"}' },
  { "adblock_allow", '{"domain":"$(touch /tmp/pwned)"}' }, { "rename", '{"mac":"`touch /tmp/pwned`"}' },
  { "features", '{"$(touch /tmp/pwned)":true}' }, { "sync_apply", '{"sink":{"id":"x","type":"webhook","url":"https://a.example/$(touch /tmp/pwned)"},"token":"t"}' },
  { "sync_apply", '{"sink":{"id":"x;touch /tmp/pwned","type":"metrics"}}' }, { "sync_remove", '{"id":"x$(touch /tmp/pwned)"}' },
  { "shell", '{"cmd":"touch /tmp/pwned"}' } }
local refused = 0
for _, e in ipairs(evil) do local s2 = call(e[1], e[2]); if s2 == 400 then refused = refused + 1 else print("  note: " .. e[1] .. " answered " .. tostring(s2)) end end
check(#evil .. " requests with shell text refused (400), nothing queued, nothing ran", refused == #evil and queue_empty() and fs.stat("/tmp/pwned") == nil)
st = call("result&id=1-2-3-abcdef")
check("op=result for an id the collector has not answered: 202", st == 202)
st = call("result&id=../../etc/shadow")
check("op=result with a path for an id: 400", st == 400)

-- the per-device VPN (lib/lookout/vpn*, plan round 2): the page's reader, refusals before
-- anything is queued, a key with a quote and an endpoint with shell text, nothing ran
local st2, vj = call("vpn")
check("GET op=vpn (read as lookout): 200 with the router's check or the check job", st2 == 200 and (vj.check ~= nil or type(vj.job) == "string"), tostring(st2))
local st3, pj = call("vpn_plan", '{"conf_has_dns":true}')
check("POST op=vpn_plan: 200 with a list of changes", st3 == 200 and type(pj.actions) == "table", tostring(st3))
-- op=vpn may queue the router check; let the collector take it before the refusal checks below
for _ = 1, 20 do if queue_empty() then break end; os.execute("sleep 0.5") end
act("vpn_device for a connection that does not exist: refused by the collector", "vpn_device", '{"mac":"' .. MAC .. '","via":"c1"}', 400,
    function(j) return j.error == "vpn_gone" or j.error == "vpn_unsupported" end)
local KEY, PUBK = "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=", "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg="
local function vconf(k, host) return '{"name":"Smoke VPN","conf":{"private_key":"' .. k .. '","addresses":["10.2.0.2/32"],"public_key":"' .. PUBK ..
  '","endpoint_host":"' .. host .. '","endpoint_port":51820,"allowed_all":true}}' end
local vevil = { { "vpn_apply", vconf(KEY:sub(1, 42) .. "'=", "h.example") }, { "vpn_apply", vconf(KEY, "$(touch /tmp/pwned)") },
  { "vpn_device", '{"mac":"' .. MAC .. '","via":"$(touch /tmp/pwned)"}' }, { "vpn_job", '{"verb":"touch /tmp/pwned"}' },
  { "vpn_conn", '{"id":"c1","dns4":["1.1.1.1; touch /tmp/pwned"]}' },
  { "vpn_adopt", '{"name":"x","dev":"tun0;touch /tmp/pwned"}' }, { "vpn_adopt", '{"name":"x","exit":"100.64.0.1;touch /tmp/pwned"}' } }
local vref = 0
for _, e in ipairs(vevil) do local s4 = call(e[1], e[2]); if s4 == 400 then vref = vref + 1 else print("  note: " .. e[1] .. " answered " .. tostring(s4)) end end
check(#vevil .. " VPN requests with a quote or shell text refused (400), nothing queued, nothing ran", vref == #vevil and queue_empty() and fs.stat("/tmp/pwned") == nil)
check("the refused key is in no file of the run dir", not sh("grep -rlF -- '" .. KEY:sub(1, 30) .. "' " .. RUN .. " 2>/dev/null"):match("%S"))

-- the rule commands with busybox's ip applet and the generated table (needs --cap-add NET_ADMIN;
-- without it, a note)
package.path = "/usr/lib/lookout/lib/?.lua;" .. package.path
local okV, VPN = pcall(require, "lookout.vpn")
if okV and sh("/bin/busybox ip rule add fwmark 0x0e000000/0x0f000000 lookup main pref 8199 2>&1; echo rc=$?"):match("rc=0") then
  sh("/bin/busybox ip rule del pref 8199")
  local bb = function(c) return (c:gsub("ip rule ", "/bin/busybox ip rule "):gsub("ip route ", "/bin/busybox ip route ")) end
  sh(bb(VPN.route_cmd(1, "lo")))
  local rules = sh("ip rule show")
  check("busybox ip: the rule pair of slot 1 (suppress_prefixlength 1, then table 781)", rules:find("8110:", 1, true) and rules:find("8111:", 1, true)
        and rules:find("lookup 781", 1, true) and rules:find("suppress_prefixlength 1", 1, true), rules)
  local t781 = sh("ip route show table 781")
  check("busybox ip: table 781 has its default route and the unreachable one under it", t781:find("default dev lo", 1, true) ~= nil
        and t781:find("unreachable default", 1, true) ~= nil and t781:find("metric 65535", 1, true) ~= nil, t781)
  check("the route check reads busybox's table listing", VPN.has_route(sh(bb("ip route show table 781")), "lo"), t781)
  sh(bb(VPN.rule_off_cmd(1)))
  check("busybox ip: the rules and the table go again", not sh("ip rule show"):find("81[01][01]:") and not sh("ip route show table 781"):match("%S"))
  -- the exit node's rules (plan round 7c): busybox's `type unreachable`, read back by both ip
  -- programs as in place, none of them "another tool" (vpn/setup.lua parse_rules), then gone
  sh(bb((VPN.exit_cmd():gsub("ip %-6 rule ", "/bin/busybox ip -6 rule "))))
  local r4, r6 = sh("ip rule show"), sh("ip -6 rule show")
  check("busybox ip: every exit rule is in place (ip-full reads them)", #VPN.exit_missing(r4, r6) == 0, r4 .. r6)
  check("busybox ip: and busybox reads them", #VPN.exit_missing(sh("/bin/busybox ip rule show"), sh("/bin/busybox ip -6 rule show")) == 0)
  check("lookout's exit rules are not another tool's", not require("lookout.vpn.setup").parse_rules(r4), r4)
  sh(bb((VPN.exit_off_cmd():gsub("ip %-6 rule ", "/bin/busybox ip -6 rule "))))
  check("busybox ip: the exit rules go again", not sh("ip rule show"):find("526%d:") and not sh("ip -6 rule show"):find("526%d:"))
  local FN = require "lookout.probes.fw_nft"
  writef(D .. "/vpn.nft", FN.script({ MAC2 }, { lans = { "br-lan" }, conns = { { slot = 1, dev = "lkvpn1", macs = { MAC }, dns = { MAC }, dns4 = "10.2.0.1" } } }))
  local out = sh("nft -c -f " .. D .. "/vpn.nft 2>&1; echo rc=$?")
  check("nft accepts the table with the VPN part (sets, guards, marks, NAT, DNS)", out:match("rc=0%s*$") ~= nil, out:sub(1, 200))
  -- the boot guard (plan round 7a): the file the system firewall includes by itself; written by
  -- the probe as lookoutd does (checked, renamed into place, loaded), loaded twice, kept by a
  -- firewall reload, and fw4 check passes with it in place; then removed with its table
  local text = FN.guard_script({ lans = { "br-lan" }, conns = { { slot = 1, dev = "lkvpn1", macs = { MAC } } } })
  local had = fs.stat(FN.GUARD) ~= nil
  if had then print("  note: " .. FN.GUARD .. " was there already: the boot guard checks were skipped")
  else
    local p = FN.new({ cfg = { run_dir = D } })
    local ok, err = p:guard_sync(text)
    check("the boot guard file is checked, put in place and loaded", ok == true and readf(FN.GUARD) == text and p:tables().guard, tostring(err))
    out = sh("nft -f " .. FN.GUARD .. " 2>&1; echo rc=$?")
    check("the boot guard loads a second time", out:match("rc=0%s*$") ~= nil, out:sub(1, 200))
    if fs.stat("/sbin/fw4") then
      out = sh("fw4 check 2>&1; echo rc=$?")
      check("fw4 check passes with the boot guard in place", out:match("rc=0%s*$") ~= nil, out:sub(-200))
      check("fw4 print includes it", sh("fw4 print 2>/dev/null"):find(FN.GUARD, 1, true) ~= nil)
      sh("nft -f " .. D .. "/vpn.nft")
      sh("fw4 reload >/dev/null 2>&1")
      local t = p:tables()
      check("a firewall reload keeps lookout's table and the guard's", t.table and t.guard, sh("nft list tables"))
      sh("nft delete table inet " .. FN.TABLE .. " 2>/dev/null")
    end
    check("the boot guard goes with its table", p:guard_sync(nil) == true and fs.stat(FN.GUARD) == nil and not p:tables().guard)
  end
else
  print("  note: no NET_ADMIN in this container: the busybox ip and nft checks of the VPN rules were skipped")
end
os.execute("rm -rf " .. D)
