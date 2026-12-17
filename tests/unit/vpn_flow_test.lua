-- Adding, changing and removing a VPN connection end to end inside a sandbox (tests/lib/sandbox.lua
-- with the fakes in tests/fixtures/vpn and the remote-access package managers): the vpn_* actions
-- start jobs through remote access's job runner, the jobs drive the fake network service, wg and
-- firewall. Every hard failure is undone; the private key ends up only in /etc/config/network.
-- Keys are made-up test values, not credentials.
local T = ...
local SB = require "sandbox"
local CMD = require "lookout.commands"

if not io.open("/sbin/uci") then T.test("vpn flow", function() T.skip("needs the OpenWrt test image (uci)") end); return end

local PRIV = "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk="
local PSK = "FpCyhws9cxwWoV4xELtfJvjJN+zQVRPISllRWgeopVE="
local PUB = "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg="
local GEN = "Zml4dHVyZS1nZW5lcmF0ZWQta2V5LW5vdC1yZWFsLTA="   -- what the fake `wg genkey` prints
local A, B, C3 = "02:00:5e:50:00:0a", "02:00:5e:50:00:0b", "02:00:5e:50:00:0c"

local function with(o, fn)
  return function()
    local sb = SB.new(T, o)
    local ok, err = pcall(fn, sb)
    sb:close()
    if not ok then error(err, 0) end
  end
end
local function conf(o)
  local f = { private_key = PRIV, addresses = { "10.2.0.2/32" }, dns4 = { "10.2.0.1" }, public_key = PUB, preshared_key = PSK,
              endpoint_host = "nl1.vpn.example.net", endpoint_port = 51820, allowed_all = true, PostUp = "touch /tmp/pwned" }
  for k, v in pairs(o or {}) do if v == "nil" then f[k] = nil else f[k] = v end end
  return f
end
local function ctx(sb) return { sys = sb.sys, cfg = sb.cfg, base = sb.cfg.base, run = sb.run, data = sb.cfg.data_dir, fw = { SRC = "nft" } } end
-- an action as the collector (or a root API) runs it: validated, then the handler
local function act(sb, action, args, id)
  local clean, why = CMD.validate(action, args)
  if not clean then return nil, why end
  return require("lookout.vpn.handlers").new(ctx(sb))[action](clean, { id = id })
end
local function job(sb, action, args, id)
  local r, why = act(sb, action, args, id)
  if not r then return nil, why end
  return sb:finish(r.job or id)
end
local function steps(j) local o = {}; for _, s in ipairs(j.steps) do o[s.id] = s.status end; return o end
local function step(j, id) for _, s in ipairs(j.steps) do if s.id == id then return s end end end
local function get(sb, k) return sb:uci("get " .. k) end
local function fake(sb, n) return sb:fakef(n) or "" end
local function devices(sb) return sb.sys.loadjson(sb.cfg.data_dir .. "/vpn.json", {}).devices or {} end
local function nothing_left(sb, what)
  T.eq(get(sb, "network.lkvpn1"), "", what .. ": no interface")
  T.eq(get(sb, "network.lkvpn1_peer"), "", what .. ": no peer")
  T.eq(get(sb, "lookout.c1"), "", what .. ": no record")
  T.eq(get(sb, "firewall.lookout_vpn"), "", what .. ": no zone")
  T.eq(get(sb, "firewall.lookout_vpn_lan"), "", what .. ": no forwarding")
end
-- the private key is in /etc/config/network and nowhere else: no file in the run dir (job files,
-- the private request, spool results), no log, no settings, no command line
local function no_leak(sb, key)
  for f in T.sh("grep -rlF -- '" .. key .. "' '" .. sb.root .. "' 2>/dev/null"):gmatch("[^\n]+") do
    T.eq(f, sb.root .. "/etc/config/network", "a file holding the key")
  end
  for _, c in ipairs(sb.calls) do T.ok(not c:find(key, 1, true), "a command line carried the key: " .. c) end
  T.eq(fake(sb, "wg.forbidden"), "", "no wg command that prints a private key")
end

------------------------------------------------------------------ check and plan

T.test("vpn flow: check sizes the install; the plan asks for each change that needs an OK", with({ vpn = true }, function(sb)
  local SET = require "lookout.vpn.setup"
  local chk = SET.check(sb.E)
  T.eq(chk.why, nil, tostring(chk.why_text)); T.eq(chk.ok, true)
  T.eq(chk.installed, false); T.eq(chk.proto, false); T.eq(chk.can_install, true)
  T.eq(chk.install.manager, "apk"); T.eq(#chk.install.packages, 2, "kmod-wireguard and wireguard-tools")
  T.eq(chk.install.download_bytes, 36412 + 29364)
  T.same(chk.zones, { "lan", "guest" }); T.eq(chk.zone, false); T.eq(chk.slots_free, 4); T.eq(chk.lan_zone, true)
  local p = SET.plan(sb.E, { conf_has_dns = true }, chk)
  local ids = {}
  for _, a in ipairs(p.actions) do ids[#ids + 1] = a.id end
  T.same(ids, { "install", "net_restart", "conn", "fw_zone" })
  T.same(p.consents, { "install", "net_restart", "fw_zone" })
  T.match(p.actions[1].impact, "Downloads 65 KB and uses about 176 KB of storage")
  T.match(p.actions[4].impact, "%(guest%)", "the other home networks are named")
  -- sentences talk about the task; command lines and names only in tech
  for _, a in ipairs(p.actions) do
    for _, w in ipairs({ "uci", "netifd", "nft", "fw4", "ubus", "apk", "opkg", "lkvpn", "lookout_vpn", "wireguard%-tools", "masq" }) do
      T.ok(not (a.text .. " " .. a.impact):find(w), a.id .. " names " .. w)
    end
    T.ok(a.tech and a.tech ~= "", a.id .. " has tech")
  end
  -- installed already, network service knows it: only the connection and the zone
  sb:fake("proto-wg", ""); os.execute("cp '" .. sb.repo .. "/tests/fixtures/vpn/bin/wg' '" .. sb.root .. "/usr/bin/wg'")
  chk = SET.check(sb.E)
  T.eq(chk.installed, true); T.eq(chk.proto, true)
  T.same(SET.plan(sb.E, {}, chk).consents, { "fw_zone" })
end))

T.test("vpn flow: opkg sizes are estimated; refusals (offline, no nftables, vendor firmware, no lan zone)", function()
  local SET = require "lookout.vpn.setup"
  local function sbx(o, fn) local sb = SB.new(T, o); local ok, err = pcall(fn, sb); sb:close(); if not ok then error(err, 0) end end
  sbx({ vpn = true, pm = "opkg" }, function(sb)
    local chk = SET.check(sb.E)
    T.eq(chk.why, nil); T.eq(chk.install.estimated, true); T.eq(chk.install.manager, "opkg")
  end)
  sbx({ vpn = true }, function(sb) sb:fake("pm", "offline"); T.eq(SET.check(sb.E).why, "offline") end)
  sbx({}, function(sb) local c = SET.check(sb.E); T.eq(c.why, "needs_nftables"); T.match(c.why_text, "OpenWrt 24%.10") end)
  sbx({ vpn = true, pm = false }, function(sb)
    T.eq(SET.check(sb.E).why, "vendor_firmware")
    T.eq(select(2, act(sb, "vpn_apply", { name = "Home VPN", conf = conf() })), "vendor_firmware")
    local st, body = require("lookout.vpn.api").view(ctx(sb))
    T.eq(st, "200 OK"); T.eq(body.check.why, "vendor_firmware"); T.eq(body.job, nil)
  end)
  sbx({ vpn = true }, function(sb)
    sb:uci("delete firewall.lan"); sb:uci("commit firewall")
    T.eq(SET.check(sb.E).why, "no_lan_zone")
  end)
  -- a multi-WAN balancer enabled: its rules run first and send marked packets to a WAN table
  sbx({ vpn = true }, function(sb)
    os.execute("mkdir -p '" .. sb.root .. "/etc/rc.d' && : > '" .. sb.root .. "/etc/rc.d/S19mwan3'")
    local c = SET.check(sb.E)
    T.eq(c.why, "marks_in_use"); T.eq(c.multiwan, true); T.eq(c.other, true); T.match(c.why_text, "Another tool")
  end)
  -- a policy-routing tool that keeps to its own bits: the notice only
  sbx({ vpn = true }, function(sb)
    os.execute("mkdir -p '" .. sb.root .. "/etc/rc.d' && : > '" .. sb.root .. "/etc/rc.d/S94pbr'")
    local c = SET.check(sb.E)
    T.eq(c.why, nil); T.eq(c.other, true); T.eq(c.multiwan, false)
  end)
  -- the firewall set not to load added files: the boot guard is off, said in the technical details
  sbx({ vpn = true }, function(sb)
    sb:uci("set firewall.d=defaults"); sb:uci("set firewall.d.auto_includes=0"); sb:uci("commit firewall")
    local c = SET.check(sb.E)
    T.eq(c.ok, true); T.eq(c.guard_off, true)
    local p = SET.plan(sb.E, {}, c)
    local conn
    for _, a in ipairs(p.actions) do if a.id == "conn" then conn = a end end
    T.match(conn.tech, "auto_includes 0%): the boot guard is off")
    T.ok(not conn.impact:find("auto_includes", 1, true), "only in the technical details")
  end)
end)

T.test("vpn flow: other tools' fwmark rules (ip -4 rule show)", function()
  local SET = require "lookout.vpn.setup"
  local function pr(t) return { SET.parse_rules(t) } end
  T.same(pr("0:\tfrom all lookup local\n32766:\tfrom all lookup main\n"), { false, false })
  -- lookout's own rules are not another tool's
  T.same(pr("8110:\tfrom all fwmark 0x1000000/0xf000000 lookup main suppress_prefixlength 1\n8111:\tfrom all fwmark 0x1000000/0xf000000 lookup 781\n"), { false, false })
  -- the policy-routing package (mask 0xff0000, 29745-30001) and the mesh VPN (5210-5270): fine
  T.same(pr("29999:\tfrom all fwmark 0x10000/0xff0000 lookup pbr_wan\n5210:\tfrom all fwmark 0x80000/0xff0000 lookup main\n"), { true, false })
  -- remote access's own mesh VPN rules alone (lookout installs it): not another tool
  T.same(pr("5210:\tfrom all fwmark 0x80000/0xff0000 lookup main\n5230:\tfrom all fwmark 0x80000/0xff0000 lookup default\n"
    .. "5250:\tfrom all fwmark 0x80000/0xff0000 unreachable\n5270:\tfrom all lookup 52\n"), { false, false })
  T.same(pr("5210:\tfrom all fwmark 0x40000/0xff0000 lookup main\n"), { true, false }, "another mark at those prefs is another tool's")
  -- a multi-WAN balancer's rules (bits 8-13, before lookout's): per-device VPN can't work
  T.same(pr("1001:\tfrom all iif eth0 lookup 1\n2001:\tfrom all fwmark 0x100/0x3f00 lookup 1\n2254:\tfrom all fwmark 0xfe00/0x3f00 unreachable\n"), { true, true })
  -- the same bits after lookout's rules: not in the way
  T.same(pr("9001:\tfrom all fwmark 0x100/0x3f00 lookup 1\n"), { true, false })
  -- lookout's bits used by anyone
  T.same(pr("30000:\tfrom all fwmark 0x2000000/0xff000000 lookup 9\n"), { true, true })
  T.same(pr("100:\tfrom all fwmark 0x3000000 lookup 9\n"), { true, true })
  T.same(pr("100:\tfrom all fwmark 0x100 lookup 9\n"), { true, false }, "a whole-mark match of another value never sees lookout's packets")
  -- the whole list on a router with an exit-node connection: lookout's exit rules (5261-5268, its
  -- own bits), Tailscale's, two slots' (ip-full, as the lookout-test images print it)
  local FULL = "0:\tfrom all lookup local\n5210:\tfrom all fwmark 0x80000/0xff0000 lookup main\n5230:\tfrom all fwmark 0x80000/0xff0000 lookup default\n"
    .. "5250:\tfrom all fwmark 0x80000/0xff0000 unreachable\n5261:\tfrom all lookup 52 suppress_prefixlength 0\n5262:\tfrom all fwmark 0/0xf000000 lookup main\n"
    .. "5263:\tfrom all lookup main suppress_prefixlength 1\n5264:\tfrom all fwmark 0/0xf000000 unreachable\n"
    .. "5265:\tfrom all fwmark 0x1000000/0xf000000 lookup 781\n5266:\tfrom all fwmark 0x2000000/0xf000000 lookup 782\n"
    .. "5267:\tfrom all fwmark 0x3000000/0xf000000 lookup 783\n5268:\tfrom all fwmark 0x4000000/0xf000000 lookup 784\n5270:\tfrom all lookup 52\n"
    .. "8110:\tfrom all fwmark 0x1000000/0xf000000 lookup main suppress_prefixlength 1\n8111:\tfrom all fwmark 0x1000000/0xf000000 lookup 781\n"
    .. "8120:\tfrom all fwmark 0x2000000/0xf000000 lookup main suppress_prefixlength 1\n8121:\tfrom all fwmark 0x2000000/0xf000000 lookup 782\n"
    .. "32766:\tfrom all lookup main\n32767:\tfrom all lookup default\n"
  T.same(pr(FULL), { false, false }, "lookout's and Tailscale's rules only: no other tool")
  -- busybox's form of the same (trailing spaces, "lookup main unreachable")
  T.same(pr((FULL:gsub("5264:[^\n]*", "5264:\tfrom all fwmark 0/0xf000000 lookup main unreachable"):gsub("\n", " \n"))), { false, false })
  -- another tool's rule at one of those prefs, or with lookout's bits: still seen
  T.same(pr(FULL .. "29999:\tfrom all fwmark 0x10000/0xff0000 lookup pbr_wan\n"), { true, false })
  T.same(pr((FULL:gsub("5266:[^\n]*", "5266:\tfrom all fwmark 0x2000000/0xf000000 lookup 99"))), { true, true })
end)

------------------------------------------------------------------ apply

T.test("vpn flow: refusals before a job starts (kinds, key, full, not nftables, access point)", with({ vpn = "installed" }, function(sb)
  T.eq(select(2, act(sb, "vpn_apply", { name = "Home VPN", conf = conf({ private_key = "nil" }) })), "vpn_key")
  T.eq(select(2, act(sb, "vpn_apply", { name = "Home VPN", conf = conf({ private_key = "nil" }), newkey = true })), "vpn_key", "no key made yet")
  T.eq(select(2, act(sb, "vpn_apply", { name = "Home VPN", conf = conf({ private_key = PRIV:sub(1, 42) .. "'=" }) })), "conf")
  T.eq(select(2, act(sb, "vpn_apply", { name = "Home VPN", conf = conf({ endpoint_host = "$(reboot)" }) })), "conf")
  T.eq(select(2, act(sb, "vpn_apply", { name = "Home 'VPN'", conf = conf() })), "name")
  T.eq(select(2, act(sb, "vpn_apply", { id = "c2", name = "Home VPN", conf = conf() })), "vpn_gone")
  T.eq(select(2, act(sb, "vpn_apply", { name = "Home VPN", conf = conf({ dns4 = "nil" }), dns = true })), "dns4")
  T.eq(select(2, act(sb, "vpn_apply", { name = "Home VPN", conf = conf(), consents = { "everything" } })), "consents")
  T.eq(select(2, act(sb, "vpn_job", { verb = "remove" })), "id")
  T.eq(select(2, act(sb, "vpn_job", { verb = "remove", id = "c1" })), "vpn_gone")
  T.eq(select(2, act(sb, "vpn_job", { verb = "reboot" })), "verb")
  T.eq(select(2, act(sb, "vpn_device", { mac = A, via = "c1" })), "vpn_gone")
  for i = 1, 4 do sb:uci("set lookout.c" .. i .. "=vpn"); sb:uci("set lookout.c" .. i .. ".iface=lkvpn" .. i) end
  sb:uci("commit lookout")
  T.eq(select(2, act(sb, "vpn_apply", { name = "Fifth", conf = conf() })), "vpn_full")
  local c = ctx(sb); c.fw = { SRC = "iptables" }
  T.eq(select(2, require("lookout.vpn.handlers").new(c).vpn_apply({ name = "x", conf = conf() }, {})), "vpn_unsupported")
  c.fw = { SRC = "nft" }; c.cfg = { topology = "ap", run_dir = sb.run }
  T.match(select(2, require("lookout.vpn.handlers").new(c).vpn_device({ mac = A }, {})), "access point")
  -- the answers the page gets: 409 for busy and vendor firmware, 400 for the rest, 202 { job }
  local spec = CMD.spec("vpn_apply")
  T.same({ spec.reply({ ok = false, error = "busy" }) }, { "409 Conflict", { error = "busy" } })
  T.same({ spec.reply({ ok = false, error = "vendor_firmware" }) }, { "409 Conflict", { error = "vendor_firmware" } })
  T.same({ spec.reply({ ok = false, error = "vpn_full" }) }, { "400 Bad Request", { error = "vpn_full" } })
  T.same({ spec.reply({ queued = "q-1" }) }, { "202 Accepted", { job = "q-1" } })
  T.same({ spec.reply({ ok = true, result = { job = "j-1" } }) }, { "202 Accepted", { job = "j-1" } })
end))

T.test("vpn flow: a missing OK stops the job before anything changes", with({ vpn = true }, function(sb)
  local j = job(sb, "vpn_apply", { name = "Home VPN", conf = conf(), consents = { "install", "fw_zone" } }, "m1")
  T.eq(j.ok, false); T.eq(j.error, "consent"); T.match(step(j, "check").tech, "net_restart")
  nothing_left(sb, "consent")
  T.ok(not sb.sys.exists("/usr/bin/wg"), "nothing installed")
end))

T.test("vpn flow: add a connection with the install and a network restart (through the spool)", with({ vpn = true }, function(sb)
  -- the web user's request goes into the spool; the collector starts the job
  local D = CMD.new({ run = sb.run, sys = sb.sys, wait = 0 })
  local st, body = D.dispatch("vpn_apply", { name = "Home VPN", conf = conf(), down = "block", consents = { "install", "net_restart", "fw_zone" } })
  T.eq(st, "202 Accepted"); local id = body.job; T.match(id, "^[%w%-]+$")
  local H = require("lookout.vpn.handlers").new(ctx(sb))
  T.eq(require("lookout.spool").process(sb.run, H), 1)
  T.same(sb.sys.ls(sb.run .. "/cmd"), {}, "the request was taken")
  sb:fake("wg.hs", "1765400000")
  local j = sb:finish(id)
  T.eq(j.ok, true, "job: " .. tostring(j.error)); T.eq(j.kind, "vpn")
  T.same(steps(j), { check = "ok", install = "ok", network = "ok", conn = "ok", firewall = "ok", contact = "ok" })
  T.same(j.result, { id = "c1", contact = true })
  T.match(fake(sb, "init-calls.log"), "network restart"); T.match(fake(sb, "init-calls.log"), "firewall reload")
  -- the connection
  T.eq(get(sb, "network.lkvpn1"), "interface"); T.eq(get(sb, "network.lkvpn1.proto"), "wireguard")
  T.eq(get(sb, "network.lkvpn1.private_key"), PRIV); T.eq(get(sb, "network.lkvpn1.addresses"), "10.2.0.2/32")
  T.eq(get(sb, "network.lkvpn1.dns"), "", "the router keeps its own DNS")
  T.eq(get(sb, "network.lkvpn1_peer"), "wireguard_lkvpn1"); T.eq(get(sb, "network.lkvpn1_peer.public_key"), PUB)
  T.eq(get(sb, "network.lkvpn1_peer.preshared_key"), PSK); T.eq(get(sb, "network.lkvpn1_peer.endpoint_host"), "nl1.vpn.example.net")
  T.eq(get(sb, "network.lkvpn1_peer.route_allowed_ips"), "0"); T.eq(get(sb, "network.lkvpn1_peer.persistent_keepalive"), "25")
  T.ok(not T.readf(sb.root .. "/etc/config/network"):find("PostUp", 1, true) and not T.readf(sb.root .. "/etc/config/network"):find("pwned", 1, true))
  -- the firewall: one zone, forwardings from both home networks
  T.eq(get(sb, "firewall.lookout_vpn.network"), "lkvpn1"); T.eq(get(sb, "firewall.lookout_vpn.input"), "REJECT")
  T.eq(get(sb, "firewall.lookout_vpn_lan.src"), "lan"); T.eq(get(sb, "firewall.lookout_vpn_f2.src"), "guest")
  -- lookout's record, what it installed, and the engine told
  T.eq(get(sb, "lookout.c1"), "vpn"); T.eq(get(sb, "lookout.c1.name"), "Home VPN"); T.eq(get(sb, "lookout.c1.owner"), "lookout")
  T.eq(get(sb, "lookout.c1.iface"), "lkvpn1"); T.eq(get(sb, "lookout.c1.down"), "block"); T.eq(get(sb, "lookout.c1.dns"), "0")
  T.eq(get(sb, "lookout.c1.dns4"), "10.2.0.1"); T.eq(get(sb, "lookout.c1.server"), "nl1.vpn.example.net"); T.eq(get(sb, "lookout.c1.fw"), "zone")
  T.eq(get(sb, "lookout.vpn.installed"), "1")
  T.ok(sb.sys.exists(sb.run .. "/reload"))
  local V = require "lookout.vpn"
  T.eq(V.fw_ready(require("lookout.probes.putil").uci(sb.sys.uci_show("firewall")), { iface = "lkvpn1", dev = "lkvpn1" }), true, "the engine sees the firewall ready")
  -- the page's view after a reload: the last job
  local _, v = require("lookout.vpn.api").view(ctx(sb))
  T.eq(v.last.id, id); T.eq(v.last.pid, nil); T.eq(v.check.ok, true, "the job cached its check")
  no_leak(sb, PRIV); no_leak(sb, PSK)
end))

T.test("vpn flow: opkg, the network service picks WireGuard up without a restart", with({ vpn = true, pm = "opkg" }, function(sb)
  sb:fake("vpn.proto", "install"); sb:fake("wg.hs", "1765400000")
  local j = job(sb, "vpn_apply", { name = "Office", conf = conf({ preshared_key = "nil" }), consents = { "install", "net_restart", "fw_zone" } }, "o1")
  T.eq(j.ok, true, tostring(j.error))
  T.eq(steps(j).install, "ok"); T.eq(steps(j).network, "skipped")
  T.ok(not fake(sb, "init-calls.log"):find("network restart", 1, true), "no restart")
  no_leak(sb, PRIV)
end))

T.test("vpn flow: saved but the server never answers: not a failure", with({ vpn = "installed" }, function(sb)
  local j = job(sb, "vpn_apply", { name = "Home VPN", conf = conf(), consents = { "fw_zone" } }, "s1")
  T.eq(j.ok, true); T.same(j.result, { id = "c1", contact = false })
  T.eq(steps(j).contact, "warn"); T.match(step(j, "contact").detail, "hasn't answered")
  T.eq(steps(j).install, "skipped"); T.eq(steps(j).network, "skipped")
  T.eq(get(sb, "lookout.c1.owner"), "lookout"); T.eq(get(sb, "firewall.lookout_vpn.network"), "lkvpn1")
  no_leak(sb, PRIV)
end))

------------------------------------------------------------------ hard failures, rolled back

T.test("vpn flow: each hard failure undoes the job's own steps", function()
  local function case(o, prep, args, code, stepid)
    local sb = SB.new(T, o)
    local ok, err = pcall(function()
      if prep then prep(sb) end
      local j = job(sb, "vpn_apply", args or { name = "Home VPN", conf = conf(), consents = { "install", "net_restart", "fw_zone" } }, "f1")
      T.eq(j.ok, false, code); T.eq(j.error, code)
      T.eq(steps(j)[stepid], "failed", code .. ": the failed step")
      T.ok(step(j, stepid).detail and step(j, stepid).detail ~= "", code .. ": a sentence")
      nothing_left(sb, code)
      T.ok(not sb.sys.exists("/sys/class/net/lkvpn1"), code .. ": no device left")
      no_leak(sb, PRIV)
    end)
    sb:close()
    if not ok then error(err, 0) end
  end
  case({ vpn = true }, function(sb) sb:fake("pm", "noinstall") end, nil, "install", "install")
  case({ vpn = true }, function(sb) sb:fake("vpn.proto", "never") end, nil, "no_proto", "network")
  case({ vpn = "installed" }, function(sb) sb:fake("vpn.iface", "fail") end, nil, "iface", "conn")
  case({ vpn = "installed" }, function(sb) sb:fake("firewall.fail", "") end, nil, "firewall", "firewall")
  case({ vpn = "installed" }, function(sb)
    sb:uci("set firewall.myvpn=zone"); sb:uci("set firewall.myvpn.name=myvpn"); sb:uci("add_list firewall.myvpn.network=lkvpn1"); sb:uci("commit firewall")
  end, nil, "zone_conflict", "check")
end)

------------------------------------------------------------------ edit, key, remove, reinstall, restart, firewall

T.test("vpn flow: edit keeps the key; a new key from the router", with({ vpn = "installed" }, function(sb)
  sb:fake("wg.hs", "1765400000")
  T.eq(job(sb, "vpn_apply", { name = "Home VPN", conf = conf(), consents = { "fw_zone" } }, "e1").ok, true)
  local idx = T.readf(sb.root .. "/sys/class/net/lkvpn1/ifindex")
  local j = job(sb, "vpn_apply", { id = "c1", name = "Holiday VPN", conf = conf({ private_key = "nil", endpoint_host = "es1.vpn.example.net",
    addresses = { "10.2.0.9/32" }, dns4 = "nil" }), dns = false }, "e2")
  T.eq(j.ok, true, tostring(j.error)); T.eq(steps(j).firewall, "skipped", "already in the zone")
  T.eq(get(sb, "network.lkvpn1.private_key"), PRIV, "the stored key stays")
  T.eq(get(sb, "network.lkvpn1_peer.endpoint_host"), "es1.vpn.example.net"); T.eq(get(sb, "network.lkvpn1.addresses"), "10.2.0.9/32")
  T.eq(get(sb, "lookout.c1.name"), "Holiday VPN"); T.eq(get(sb, "lookout.c1.server"), "es1.vpn.example.net"); T.eq(get(sb, "lookout.c1.dns4"), "")
  T.eq(get(sb, "lookout.c1.fw"), "zone", "what lookout added is remembered")
  T.eq(T.readf(sb.root .. "/sys/class/net/lkvpn1/ifindex"), idx, "the same device")
  -- Make a new key: the private half stays on the router, root only; the second connection uses it
  local k = act(sb, "vpn_keygen", {})
  T.same(k, { public_key = "Zml4dHVyZS1wdWJsaWMtaGFsZi1vZi1nZW5rZXktMDE=" })
  T.match(T.sh("ls -l '" .. sb.root .. "/etc/lookout/vpn-key.new'"), "^%-rw%-%-%-%-%-%-%- ")
  j = job(sb, "vpn_apply", { name = "Second", conf = conf({ private_key = "nil", endpoint_host = "us1.vpn.example.net" }), newkey = true, consents = { "fw_zone" } }, "e3")
  T.eq(j.ok, true, tostring(j.error)); T.eq(j.result.id, "c2")
  T.eq(get(sb, "network.lkvpn2.private_key"), GEN)
  T.ok(not sb.sys.exists("/etc/lookout/vpn-key.new"), "used once, then gone")
  T.eq(get(sb, "firewall.lookout_vpn.network"), "lkvpn1 lkvpn2", "one zone for both")
  no_leak(sb, PRIV)
  T.eq(T.sh("grep -rlF -- '" .. GEN .. "' '" .. sb.root .. "' | grep -v '/usr/bin/wg$'"):gsub("%s+$", ""), sb.root .. "/etc/config/network", "the generated key (the fake wg prints it)")
  -- no tools: no key
  os.remove(sb.root .. "/usr/bin/wg")
  T.eq(select(2, act(sb, "vpn_keygen", {})), "vpn_no_wg")
end))

T.test("vpn flow: a new key waits a day, and goes when the dialog is closed without it", with({ vpn = "installed" }, function(sb)
  sb:fake("wg.hs", "1765400000")
  local KF = "/etc/lookout/vpn-key.new"
  T.ok(act(sb, "vpn_keygen", {}).public_key)
  sb.clock = sb.clock + 5 * 3600   -- registered with the provider some hours later
  local j = job(sb, "vpn_apply", { name = "Home VPN", conf = conf({ private_key = "nil" }), newkey = true, consents = { "fw_zone" } }, "k1")
  T.eq(j.ok, true, tostring(j.error)); T.eq(get(sb, "network.lkvpn1.private_key"), GEN)
  T.ok(not sb.sys.exists(KF), "used, then gone")
  T.ok(act(sb, "vpn_keygen", {}).public_key); T.ok(sb.sys.exists(KF))
  T.same(act(sb, "vpn_keygen", { forget = true }), { ok = true }); T.ok(not sb.sys.exists(KF), "the dialog closed: gone")
  T.same(act(sb, "vpn_keygen", { forget = true }), { ok = true }, "nothing to forget is fine")
  T.ok(act(sb, "vpn_keygen", {}).public_key)
  sb.clock = sb.clock + 25 * 3600
  T.eq(select(2, act(sb, "vpn_apply", { name = "Second", conf = conf({ private_key = "nil" }), newkey = true })), "vpn_key", "older than a day")
  T.ok(not sb.sys.exists(KF), "an expired key is removed")
end))

T.test("vpn flow: remove sends its devices back and takes everything lookout added", with({ vpn = true }, function(sb)
  sb:fake("wg.hs", "1765400000")
  T.eq(job(sb, "vpn_apply", { name = "Home VPN", conf = conf(), consents = { "install", "net_restart", "fw_zone" } }, "r1").ok, true)
  T.eq(job(sb, "vpn_apply", { name = "Work", conf = conf({ endpoint_host = "w.example.net" }), consents = { "fw_zone" } }, "r2").ok, true)
  T.same(act(sb, "vpn_device", { mac = A, via = "c1" }), { ok = true, vpn = { via = "c1" } })
  T.ok(act(sb, "vpn_device", { mac = B, via = "c1", down = "direct", dns = "router" }))
  T.ok(act(sb, "vpn_device", { mac = C3, via = "c2" }))
  T.same(devices(sb)[B], { via = "c1", down = "direct", dns = false })
  -- the boot guard lookoutd wrote stays while a connection is left
  local G = require("lookout.vpn").GUARD
  os.execute("mkdir -p '" .. sb.root .. G:match("^(.*)/") .. "' && echo 'table inet lookout_guard' > '" .. sb.root .. G .. "'")
  local j = job(sb, "vpn_job", { verb = "remove", id = "c1", uninstall = true }, "r3")
  T.eq(j.ok, true, tostring(j.error))
  T.ok(sb.sys.exists(G), "the guard stays for the other connection (lookoutd rewrites it)")
  T.match(step(j, "devices").detail, "2 devices use the normal connection again")
  T.same(devices(sb), { [C3] = { via = "c2" } })
  T.eq(get(sb, "network.lkvpn1"), ""); T.eq(get(sb, "network.lkvpn1_peer"), ""); T.eq(get(sb, "lookout.c1"), "")
  T.eq(get(sb, "firewall.lookout_vpn.network"), "lkvpn2", "the zone keeps the other connection")
  T.eq(steps(j).uninstall, "skipped"); T.match(step(j, "uninstall").detail, "other VPN connections")
  -- the last one, with the uninstall
  j = job(sb, "vpn_job", { verb = "remove", id = "c2", uninstall = true }, "r4")
  T.ok(not sb.sys.exists(G), "the guard goes with the last connection")
  T.ok(table.concat(sb.calls, "\n"):find("nft delete table inet lookout_guard", 1, true), "with its table")
  T.eq(j.ok, true, tostring(j.error)); T.eq(steps(j).uninstall, "ok", T.show(j.steps))
  T.eq(get(sb, "firewall.lookout_vpn"), ""); T.eq(get(sb, "firewall.lookout_vpn_lan"), ""); T.eq(get(sb, "firewall.lookout_vpn_f2"), "")
  T.eq(get(sb, "network.lkvpn2"), ""); T.ok(not sb.sys.exists("/usr/bin/wg"), "WireGuard uninstalled"); T.eq(get(sb, "lookout.vpn.installed"), "")
  T.same(devices(sb), {})
  T.ok(not sb.sys.exists("/sys/class/net/lkvpn2"), "the device is gone")
  no_leak(sb, PRIV)
end))

T.test("vpn flow: remove whose firewall change is refused leaves the connection whole", with({ vpn = "installed" }, function(sb)
  sb:fake("wg.hs", "1765400000")
  T.eq(job(sb, "vpn_apply", { name = "Home VPN", conf = conf(), consents = { "fw_zone" } }, "x1").ok, true)
  T.ok(act(sb, "vpn_device", { mac = A, via = "c1" }))
  sb:fake("firewall.fail", "")
  local j = job(sb, "vpn_job", { verb = "remove", id = "c1" }, "x2")
  T.eq(j.ok, false); T.eq(j.error, "firewall")
  T.same({ j.steps[1].id, j.steps[2].id, j.steps[3].id }, { "devices", "firewall", "conn" }, "the firewall before the connection")
  T.eq(steps(j).firewall, "failed"); T.eq(steps(j).conn, "skipped")
  T.eq(get(sb, "lookout.c1.owner"), "lookout", "the record stays"); T.eq(get(sb, "network.lkvpn1.proto"), "wireguard", "the interface stays")
  T.eq(get(sb, "firewall.lookout_vpn.network"), "lkvpn1", "its place in the zone stays (put back)")
  T.same(devices(sb), {}, "its devices use the normal connection (the devices step says so)")
  no_leak(sb, PRIV)
end))

T.test("vpn flow: reinstall after a firmware upgrade, restart, and the firewall change on its own", with({ vpn = true }, function(sb)
  sb:fake("wg.hs", "1765400000")
  T.eq(job(sb, "vpn_apply", { name = "Home VPN", conf = conf(), consents = { "install", "net_restart", "fw_zone" } }, "u1").ok, true)
  -- the upgrade removed the package; the settings in /etc/config stayed
  os.execute("rm -rf '" .. sb.root .. "/usr/bin/wg' '" .. sb.root .. "/usr/lib/fakepkg/wireguard-tools' '" .. sb.root .. "/usr/lib/fakepkg/kmod-wireguard' '"
    .. sb.root .. "/var/fake/proto-wg' '" .. sb.root .. "/sys/class/net/lkvpn1'")
  local j = job(sb, "vpn_job", { verb = "reinstall", consents = { "install" } }, "u2")
  T.eq(j.ok, false); T.eq(j.error, "consent", "the restart needs its OK too")
  j = job(sb, "vpn_job", { verb = "reinstall", id = "c1", consents = { "install", "net_restart" } }, "u3")
  T.eq(j.ok, true, tostring(j.error))
  T.same(steps(j), { check = "ok", install = "ok", network = "ok", conn = "ok", contact = "ok" })
  T.ok(sb.sys.exists("/sys/class/net/lkvpn1/ifindex"), "the connection is back")
  T.eq(get(sb, "network.lkvpn1.private_key"), PRIV)
  -- restart the connection
  local before = fake(sb, "ubus.log")
  j = job(sb, "vpn_job", { verb = "restart", id = "c1" }, "u4")
  T.eq(j.ok, true); T.same(steps(j), { conn = "ok", contact = "ok" })
  T.match(fake(sb, "ubus.log"):sub(#before + 1), "network%.interface%.lkvpn1 down.*network%.interface%.lkvpn1 up")
  -- someone removed the zone: the firewall change again, with its OK
  sb:uci("delete firewall.lookout_vpn"); sb:uci("delete firewall.lookout_vpn_lan"); sb:uci("commit firewall")
  j = job(sb, "vpn_job", { verb = "firewall", id = "c1" }, "u5")
  T.eq(j.ok, false); T.eq(j.error, "consent")
  j = job(sb, "vpn_job", { verb = "firewall", id = "c1", consents = { "fw_zone" } }, "u6")
  T.eq(j.ok, true, tostring(j.error)); T.eq(get(sb, "firewall.lookout_vpn.network"), "lkvpn1"); T.eq(get(sb, "firewall.lookout_vpn_lan.dest"), "lookout_vpn")
  no_leak(sb, PRIV)
end))

T.test("vpn flow: the device action refuses a connection that isn't ready", with({ vpn = "installed" }, function(sb)
  sb:fake("wg.hs", "1765400000")
  T.eq(job(sb, "vpn_apply", { name = "Home VPN", conf = conf(), consents = { "fw_zone" } }, "n1").ok, true)
  sb.sys.writef(sb.run .. "/state.json", '{"vpn":{"max":4,"conns":[{"id":"c1","state":"needs_firewall"}]}}')
  T.eq(select(2, act(sb, "vpn_device", { mac = A, via = "c1" })), "vpn_not_ready")
  sb.sys.writef(sb.run .. "/state.json", '{"vpn":{"max":4,"conns":[{"id":"c1","state":"down"}]}}')
  T.ok(act(sb, "vpn_device", { mac = A, via = "c1" }), "down is fine (the device's choice decides)")
  sb.sys.writef(sb.run .. "/state.json", '{"vpn":{"max":4,"conns":[{"id":"c1","state":"missing"}]}}')
  T.ok(act(sb, "vpn_device", { mac = A, via = "c1", down = "direct" }), "a device already on it may change its choices")
  T.same(act(sb, "vpn_device", { mac = A }), { ok = true }, "back to the normal connection")
  T.same(devices(sb), {})
end))

T.test("vpn flow: several devices in one request (one write, one reload)", with({ vpn = "installed" }, function(sb)
  sb:fake("wg.hs", "1765400000")
  T.eq(job(sb, "vpn_apply", { name = "Home VPN", conf = conf(), consents = { "fw_zone" } }, "m1").ok, true)
  T.ok(act(sb, "vpn_device", { mac = C3, via = "c1", down = "direct" }))
  os.remove(sb.run .. "/reload")
  local r = act(sb, "vpn_device", { macs = { A, B:upper(), A, C3 }, via = "c1" })
  T.same(r, { ok = true, devices = { [A] = { via = "c1" }, [B] = { via = "c1" }, [C3] = { via = "c1", down = "direct" } } }, "a device already on it keeps its choice")
  T.same(devices(sb), { [A] = { via = "c1" }, [B] = { via = "c1" }, [C3] = { via = "c1", down = "direct" } })
  T.ok(sb.sys.exists(sb.run .. "/reload"))
  T.same(act(sb, "vpn_device", { macs = { A, B } }), { ok = true }, "back to the normal connection")
  T.same(devices(sb), { [C3] = { via = "c1", down = "direct" } })
  -- the arguments: one of mac and macs; a list of MACs, the device limit at most
  T.eq(select(2, act(sb, "vpn_device", { via = "c1" })), "mac")
  T.eq(select(2, act(sb, "vpn_device", { mac = A, macs = { B }, via = "c1" })), "mac")
  T.eq(select(2, act(sb, "vpn_device", { macs = { A, "x; reboot" }, via = "c1" })), "mac")
  T.eq(select(2, act(sb, "vpn_device", { macs = {}, via = "c1" })), "macs")
  T.eq(select(2, act(sb, "vpn_device", { macs = "02:00:5e:50:00:0a", via = "c1" })), "macs")
  local many = {}
  for i = 1, 65 do many[i] = string.format("02:00:5e:51:00:%02x", i) end
  T.eq(select(2, act(sb, "vpn_device", { macs = many, via = "c1" })), "macs", "more than the device limit")
  many[65] = nil
  T.eq(select(2, act(sb, "vpn_device", { macs = many, via = "c1" })), "vpn_full", "64 new ones next to the one there")
  T.same(devices(sb), { [C3] = { via = "c1", down = "direct" } }, "nothing written on a refusal")
end))

------------------------------------------------------------------ the readers, clean-up

T.test("vpn flow: GET op=vpn starts a check when none is fresh; op=vpn_plan", with({ vpn = true }, function(sb)
  local c = ctx(sb)
  c.commands = CMD.new({ run = sb.run, sys = sb.sys, root = true, ctx = c })
  local API = require "lookout.vpn.api"
  local st, v = API.view(c)
  T.eq(st, "200 OK"); T.eq(v.check, nil); T.match(v.job, "^[%w%-]+$")
  local j = sb:finish(v.job)
  T.eq(j.ok, true); T.eq(j.result.kind, "vpn"); T.eq(j.verb, "check")
  st, v = API.view(c)
  T.eq(v.check.ok, true); T.eq(v.job, nil, "fresh: no new check"); T.eq(v.last, nil, "a check is not an action")
  T.eq(v.check.install.manager, "apk")
  local _, p = API.plan(c, { conf_has_dns = true })
  T.same(p.consents, { "install", "net_restart", "fw_zone" }); T.eq(p.check.ok, true)
  _, p = API.plan(c, { verb = "firewall", id = "c1" })
  T.same(p.consents, { "fw_zone" })
  _, p = API.plan(c, { id = "c9; reboot", verb = "rm" })
  T.eq(p.actions[1].id, "install", "a bad id or verb reads as a new connection")
  -- the job is followed like remote access's: GET /api/remote/job?id=
  local RA = require "lookout.remote.api"
  local res = RA.handle({ name = "job", method = "GET", q = function(k) return k == "id" and j.id or nil end, body = {} }, c)
  T.eq(res.status, "200 OK"); T.eq(res.json.kind, "vpn_check", "a check: its own kind and lock"); T.eq(res.json.pid, nil)
end))

T.test("vpn flow: the page's check of the router never makes an Add answer busy", with({ vpn = "installed" }, function(sb)
  sb:fake("wg.hs", "1765400000")
  local c = ctx(sb)
  c.commands = CMD.new({ run = sb.run, sys = sb.sys, root = true, ctx = c })
  local _, v = require("lookout.vpn.api").view(c)
  T.match(v.job, "^[%w%-]+$", "a check runs")
  T.eq(sb:job(v.job).kind, "vpn_check")
  local r = act(sb, "vpn_apply", { name = "Home VPN", conf = conf(), consents = { "fw_zone" } }, "b1")
  T.eq(r and r.job, "b1", "the Add starts while the check runs")
  T.eq(select(2, act(sb, "vpn_apply", { name = "Two", conf = conf(), consents = { "fw_zone" } }, "b2")), "busy", "a second change waits for the first")
  T.eq(sb:finish("b1").ok, true); T.eq(sb:finish(v.job).ok, true)
  T.ok(sb.sys.exists(sb.run .. "/remote/check-vpn.json"))
end))

T.test("vpn flow: clean (uninstall) takes every rule, section and record lookout made", with({ vpn = "installed" }, function(sb)
  T.eq(job(sb, "vpn_apply", { name = "Home VPN", conf = conf(), consents = { "fw_zone" } }, "c1").ok, true)
  T.eq(job(sb, "vpn_apply", { name = "Work", conf = conf(), consents = { "fw_zone" } }, "c2").ok, true)
  T.ok(act(sb, "vpn_device", { mac = A, via = "c2" }))
  sb:uci("set firewall.mine=zone"); sb:uci("set firewall.mine.name=mine"); sb:uci("commit firewall")
  local G = require("lookout.vpn").GUARD
  os.execute("mkdir -p '" .. sb.root .. G:match("^(.*)/") .. "' && echo 'table inet lookout_guard' > '" .. sb.root .. G .. "'")
  T.eq(require("lookout.vpn.setup").clean(sb.E), true)
  T.ok(not sb.sys.exists(G), "the boot guard file"); T.ok(table.concat(sb.calls, "\n"):find("nft delete table inet lookout_guard", 1, true), "its table")
  local fw, net = T.readf(sb.root .. "/etc/config/firewall"), T.readf(sb.root .. "/etc/config/network")
  T.ok(not fw:find("lookout_vpn", 1, true), "no lookout_vpn section"); T.ok(fw:find("'mine'", 1, true), "the owner's own zone stays")
  T.ok(not net:find("lkvpn", 1, true), "no lkvpn section"); T.ok(net:find("'lan'", 1, true))
  T.eq(get(sb, "lookout.c1"), ""); T.eq(get(sb, "lookout.c2"), ""); T.eq(get(sb, "lookout.vpn"), "")
  T.ok(not sb.sys.exists(sb.cfg.data_dir .. "/vpn.json"))
  local calls = table.concat(sb.calls, "\n")
  for n = 1, 4 do T.ok(calls:find("ip rule del pref 81" .. n .. "0", 1, true), "rules of slot " .. n) end
  T.eq(require("lookout.vpn.setup").clean(sb.E), false, "nothing left the second time")
end))

------------------------------------------------------------------ set up outside lookout
-- a tunnel device the kernel has (an OpenVPN client's tun, a WireGuard interface made by hand)
local function tundev(sb, dev, o)
  o = o or {}
  local d = sb.root .. "/sys/class/net/" .. dev
  os.execute("mkdir -p '" .. d .. "/statistics'")
  T.writef(d .. "/ifindex", (o.idx or 30) .. "\n"); T.writef(d .. "/flags", (o.flags or "0x1091") .. "\n")
  T.writef(d .. "/operstate", "unknown\n")
  if o.wg then T.writef(d .. "/uevent", "DEVTYPE=wireguard\nINTERFACE=" .. dev .. "\n") else T.writef(d .. "/tun_flags", "0x1001\n") end
end
local function cfg(sb, cmds) for _, c in ipairs(cmds) do sb:uci(c) end end
-- lookout's Tailscale (remote access), signed in, with other nodes that offer to be an exit node
local function tailnet(sb, peers)
  for _, n in ipairs({ "tailscale", "tailscaled" }) do os.execute("cp '" .. sb.fx .. "/bin/" .. n .. "' '" .. sb.root .. "/usr/sbin/" .. n .. "'") end
  os.execute("cp '" .. sb.fx .. "/init/tailscale' '" .. sb.root .. "/etc/init.d/tailscale'")
  sb:fake("ts.state", "Running"); sb:fake("ts.peers", peers or "100.90.1.2 lisbon-pi 1\n100.90.1.3 berlin 0\n")
  sb.sys.exec("/etc/init.d/tailscale start")
  cfg(sb, { "set lookout.tailscale.owner=lookout", "set lookout.tailscale.enabled=1", "commit lookout",
            "set firewall.lookout_ts=zone", "set firewall.lookout_ts.name=lookout_ts", "add_list firewall.lookout_ts.device=tailscale0",
            "set firewall.lookout_ts.input=REJECT", "set firewall.lookout_ts.forward=REJECT", "commit firewall" })
  tundev(sb, "tailscale0", { idx = 40 })
end
local function words_ok(p)
  for _, a in ipairs(p.actions) do
    for _, w in ipairs({ "uci", "nft", "fw4", "ubus", "lkvpn", "lookout_vpn", "OpenVPN", "openvpn", "ip rule", "masq" }) do
      T.ok(not (a.text .. " " .. a.impact):find(w, 1, true), a.id .. " names " .. w)
    end
  end
end

T.test("vpn flow: a tunnel already on the router, in no zone: its device joins lookout's zone; remove leaves the tunnel", with({ vpn = true }, function(sb)
  T.writef(sb.root .. "/etc/config/openvpn", "config openvpn 'office'\n\toption enabled '1'\n\toption client '1'\n\toption dev 'tun0'\n\toption config '/etc/openvpn/office.ovpn'\n")
  tundev(sb, "tun0")
  local SET = require "lookout.vpn.setup"
  local chk = SET.check(sb.E)
  T.eq(chk.adopt_ok, true, "WireGuard isn't needed to use a tunnel")
  T.eq(#chk.tunnels, 1); T.eq(chk.tunnels[1].dev, "tun0"); T.eq(chk.tunnels[1].ok, true); T.eq(chk.tunnels[1].fw, "zone")
  T.eq(chk.ts.state, "none")
  local p = SET.plan(sb.E, { verb = "adopt", dev = "tun0" }, chk)
  T.same(p.consents, { "fw_zone" }); words_ok(p)
  T.match(p.actions[1].impact, "doesn't change the tunnel itself")
  -- refusals before a job
  T.eq(select(2, act(sb, "vpn_adopt", { name = "Office" })), "dev", "a tunnel or an exit node")
  T.eq(select(2, act(sb, "vpn_adopt", { name = "Office", dev = "tun0", exit = "100.90.1.2" })), "dev", "not both")
  T.eq(select(2, act(sb, "vpn_adopt", { name = "Office", dev = "tun0; reboot" })), "dev")
  T.eq(select(2, act(sb, "vpn_adopt", { name = "Office", dev = "tun0", dns = true })), "dns4", "DNS needs the addresses typed")
  T.eq(select(2, act(sb, "vpn_adopt", { name = "Office", dev = "tun0", consents = { "everything" } })), "consents")
  -- no OK: nothing changes
  local fw0 = T.readf(sb.root .. "/etc/config/firewall")
  local j = job(sb, "vpn_adopt", { name = "Office", dev = "tun0" }, "o1")
  T.eq(j.ok, false); T.eq(j.error, "consent"); T.eq(T.readf(sb.root .. "/etc/config/firewall"), fw0); T.eq(get(sb, "lookout.c1"), "")
  j = job(sb, "vpn_adopt", { name = "Office", dev = "tun0", down = "direct", dns = true, dns4 = { "10.8.0.1" }, consents = { "fw_zone" } }, "o2")
  T.eq(j.ok, true, tostring(j.error)); T.same(steps(j), { check = "ok", firewall = "ok", conn = "ok" })
  T.eq(get(sb, "lookout.c1.owner"), "outside"); T.eq(get(sb, "lookout.c1.dev"), "tun0"); T.eq(get(sb, "lookout.c1.kind"), "tunnel")
  T.eq(get(sb, "lookout.c1.down"), "direct"); T.eq(get(sb, "lookout.c1.dns"), "1"); T.eq(get(sb, "lookout.c1.dns4"), "10.8.0.1")
  T.eq(get(sb, "firewall.lookout_vpn.device"), "tun0"); T.eq(get(sb, "firewall.lookout_vpn.network"), "")
  T.eq(get(sb, "firewall.lookout_vpn_lan.src"), "lan")
  T.ok(not T.readf(sb.root .. "/etc/config/network"):find("lkvpn", 1, true), "no network of lookout's")
  T.ok(not sb.sys.exists("/usr/bin/wg"), "nothing installed")
  -- the found list leaves it out now; the device action takes it
  T.eq(#SET.check(sb.E).tunnels, 0)
  T.ok(act(sb, "vpn_device", { mac = A, via = "c1" }))
  -- lookout never restarts it
  T.eq(select(2, act(sb, "vpn_job", { verb = "restart", id = "c1" })), "outside")
  T.eq(select(2, act(sb, "vpn_adopt", { name = "Again", dev = "tun0" })), "dev", "already a connection")
  -- stop using it: lookout's routing and sections go, the tunnel stays
  local ov = T.readf(sb.root .. "/etc/config/openvpn")
  local n0 = #sb.calls
  j = job(sb, "vpn_job", { verb = "remove", id = "c1", uninstall = true }, "o3")
  T.eq(j.ok, true, tostring(j.error)); T.same(steps(j), { devices = "ok", firewall = "ok", conn = "ok" })
  T.eq(get(sb, "lookout.c1"), ""); T.eq(get(sb, "firewall.lookout_vpn"), ""); T.eq(get(sb, "firewall.lookout_vpn_lan"), "")
  T.same(devices(sb), {})
  T.ok(sb.sys.exists("/sys/class/net/tun0/ifindex"), "the tunnel is still there")
  T.eq(T.readf(sb.root .. "/etc/config/openvpn"), ov, "its settings untouched")
  for i = n0 + 1, #sb.calls do
    local c = sb.calls[i]
    T.ok(not c:find("tun0", 1, true) or c:find("^uci") or c:find("ip route") or c:find("ip rule"), "nothing run on the tunnel: " .. c)
    T.ok(not c:find("openvpn", 1, true) and not c:find("network.interface", 1, true), c)
  end
end))

T.test("vpn flow: a tunnel in a zone of its own gets forwardings; one the home networks reach needs none", with({ vpn = "installed" }, function(sb)
  sb:fake("wg.hs", "1765400000")
  T.eq(job(sb, "vpn_apply", { name = "Home VPN", conf = conf(), consents = { "fw_zone" } }, "w1").ok, true)
  tundev(sb, "tun0"); tundev(sb, "wg0", { idx = 31, flags = "0x91", wg = true })
  cfg(sb, { "set network.vpn=interface", "set network.vpn.proto=none", "set network.vpn.device=tun0",
            "set network.wg0=interface", "set network.wg0.proto=wireguard", "commit network",
            "set firewall.vpn=zone", "set firewall.vpn.name=vpn", "add_list firewall.vpn.network=vpn",
            "add_list firewall.@zone[1].network=wg0", "commit firewall" })
  local SET = require "lookout.vpn.setup"
  local chk = SET.check(sb.E)
  local by = {}
  for _, t in ipairs(chk.tunnels) do by[t.dev] = t end
  T.eq(by.lkvpn1, nil, "lookout's own")
  T.eq(by.tun0.fw, "forward"); T.same(by.tun0.from, { "lan", "guest" }); T.eq(by.tun0.zone, "vpn")
  T.eq(by.wg0.fw, nil, "in wan: every home network goes there already"); T.eq(by.wg0.zone, "wan")
  local p = SET.plan(sb.E, { verb = "adopt", dev = "tun0" }, chk)
  T.same(p.consents, { "fw_forward" }); T.match(p.actions[2].impact, "your home networks %(lan, guest%)"); T.match(p.actions[2].tech, "%-> vpn"); words_ok(p)
  T.same(SET.plan(sb.E, { verb = "adopt", dev = "wg0" }, chk).consents, {})
  local zone0 = sb:uci("show firewall.vpn")
  local j = job(sb, "vpn_adopt", { name = "Office", dev = "tun0", consents = { "fw_forward" } }, "w2")
  T.eq(j.ok, true, tostring(j.error))
  T.eq(get(sb, "lookout.c2.dev"), "tun0"); T.eq(get(sb, "lookout.c2.iface"), "vpn")
  T.eq(get(sb, "firewall.lookout_vpn_c2_1.src"), "lan"); T.eq(get(sb, "firewall.lookout_vpn_c2_1.dest"), "vpn")
  T.eq(get(sb, "firewall.lookout_vpn_c2_2.src"), "guest")
  T.eq(sb:uci("show firewall.vpn"), zone0, "its zone stays as it is")
  T.eq(get(sb, "firewall.lookout_vpn.network"), "lkvpn1", "lookout's zone keeps its own connection only")
  j = job(sb, "vpn_adopt", { name = "Lab", dev = "wg0" }, "w3")
  T.eq(j.ok, true, tostring(j.error)); T.eq(steps(j).firewall, "skipped")
  T.eq(get(sb, "lookout.c3.kind"), "wireguard"); T.eq(get(sb, "lookout.c3.owner"), "outside")
  -- the firewall row of an adopted tunnel, if someone removes its forwardings
  sb:uci("delete firewall.lookout_vpn_c2_1"); sb:uci("delete firewall.lookout_vpn_c2_2"); sb:uci("commit firewall")
  chk = SET.check(sb.E)
  T.eq(chk.conn_fw.c2.fw, "forward")
  T.same(SET.plan(sb.E, { verb = "firewall", id = "c2" }, chk).consents, { "fw_forward" })
  j = job(sb, "vpn_job", { verb = "firewall", id = "c2", consents = { "fw_forward" } }, "w4")
  T.eq(j.ok, true, tostring(j.error)); T.eq(get(sb, "firewall.lookout_vpn_c2_1.dest"), "vpn")
  -- stop using it
  j = job(sb, "vpn_job", { verb = "remove", id = "c2" }, "w5")
  T.eq(j.ok, true, tostring(j.error))
  T.eq(get(sb, "firewall.lookout_vpn_c2_1"), ""); T.eq(get(sb, "firewall.lookout_vpn_c2_2"), "")
  T.eq(sb:uci("show firewall.vpn"), zone0); T.eq(get(sb, "network.vpn.device"), "tun0")
  T.eq(get(sb, "firewall.lookout_vpn.network"), "lkvpn1"); T.eq(get(sb, "network.lkvpn1.proto"), "wireguard", "lookout's own connection untouched")
  -- uninstall: lookout's sections only; the tunnels stay
  T.eq(SET.clean(sb.E), true)
  T.eq(get(sb, "network.wg0.proto"), "wireguard"); T.eq(get(sb, "firewall.vpn.name"), "vpn"); T.eq(get(sb, "lookout.c3"), "")
  no_leak(sb, PRIV)
end))

local function ex(sb) return (fake(sb, "ts.exit"):gsub("%s+$", "")) end
T.test("vpn flow: a Tailscale exit node: only without one in use, set and unset in Tailscale, the rules with it", with({ vpn = true }, function(sb)
  local SET = require "lookout.vpn.setup"
  -- no Tailscale of lookout's: the job says so
  T.eq(SET.check(sb.E).ts.state, "none")
  local j = job(sb, "vpn_adopt", { name = "Lisbon", exit = "100.90.1.2" }, "x0")
  T.eq(j.ok, false); T.eq(j.error, "ts_none")
  T.eq(select(2, act(sb, "vpn_adopt", { name = "Lisbon", exit = "8.8.8.8" })), "exit", "only a Tailscale address")
  T.eq(select(2, act(sb, "vpn_adopt", { name = "Lisbon", exit = "100.90.1.2'; reboot" })), "exit")
  tailnet(sb)
  local chk = SET.check(sb.E)
  T.eq(chk.ts.state, "ready"); T.eq(#chk.ts.nodes, 2); T.same(chk.ts.nodes[1], { ip = "100.90.1.2", name = "lisbon-pi", online = true })
  T.eq(chk.ts.fw, "forward"); T.same(chk.ts.from, { "lan", "guest" }); T.eq(chk.ts.zone, "lookout_ts")
  local p = SET.plan(sb.E, { verb = "adopt", exit = "100.90.1.2" }, chk)
  T.same(p.consents, { "fw_forward" }); T.match(p.actions[1].text, "lisbon%-pi"); words_ok(p)
  T.match(p.actions[1].impact, "The router and every other device keep the normal connection")
  -- an exit node set in Tailscale by someone else carries the whole router: lookout leaves it
  sb:fake("ts.exit", "100.90.1.3")
  T.eq(SET.check(sb.E).ts.why, "exit_in_use")
  j = job(sb, "vpn_adopt", { name = "Lisbon", exit = "100.90.1.2", consents = { "fw_forward" } }, "x1")
  T.eq(j.error, "exit_in_use"); T.eq(ex(sb), "100.90.1.3", "left as it is")
  os.remove(sb.root .. "/var/fake/ts.exit")
  -- Tailscale refuses: the firewall change is undone
  sb:fake("ts.set-fail", "1")
  j = job(sb, "vpn_adopt", { name = "Lisbon", exit = "100.90.1.2", consents = { "fw_forward" } }, "x2")
  T.eq(j.ok, false); T.eq(j.error, "exit_set"); T.eq(get(sb, "firewall.lookout_vpn_c1_1"), ""); T.eq(get(sb, "lookout.c1"), "")
  T.eq(get(sb, "network.lookout_vpn_exit4_5262"), "", "the rules' sections go too")
  os.remove(sb.root .. "/var/fake/ts.set-fail")
  -- another tool chooses connections for devices: no exit node (its rules would override it)
  os.execute("mkdir -p '" .. sb.root .. "/etc/rc.d'"); T.writef(sb.root .. "/etc/rc.d/S90pbr", "")
  T.eq(SET.check(sb.E).ts.why, "other_routing")
  j = job(sb, "vpn_adopt", { name = "Lisbon", exit = "100.90.1.2", consents = { "fw_forward" } }, "x2b")
  T.eq(j.error, "other_routing"); T.eq(ex(sb), ""); T.match(step(j, "check").detail, "^Another tool on this router chooses")
  os.remove(sb.root .. "/etc/rc.d/S90pbr")
  -- an unknown node
  j = job(sb, "vpn_adopt", { name = "Nowhere", exit = "100.90.9.9", consents = { "fw_forward" } }, "x3")
  T.eq(j.error, "exit_gone")
  -- set
  j = job(sb, "vpn_adopt", { name = "Lisbon", exit = "100.90.1.2", down = "direct", consents = { "fw_forward" } }, "x4")
  T.eq(j.ok, true, tostring(j.error)); T.same(steps(j), { check = "ok", firewall = "ok", conn = "ok", contact = "ok" })
  T.eq(j.result.contact, true)
  T.match(fake(sb, "ts.set-args"), "%-%-exit%-node=100%.90%.1%.2 %-%-exit%-node%-allow%-lan%-access=true")
  T.eq(ex(sb), "100.90.1.2")
  local calls = table.concat(sb.calls, "\n")
  T.ok(calls:find("ip rule add fwmark 0x0/0x0f000000 lookup main pref 5262", 1, true), "the router keeps the normal connection at once")
  -- the rules before Tailscale takes the exit node (never the whole router through it, not even
  -- for a moment), and as netifd sections, in place from boot before Tailscale starts
  local function first(pat) for i, c in ipairs(sb.calls) do if c:find(pat, 1, true) then return i end end end
  T.ok(first("lookup main pref 5262") < first("set --exit-node=100.90.1.2"), "rules first")
  T.eq(get(sb, "network.lookout_vpn_exit4_5262"), "rule"); T.eq(get(sb, "network.lookout_vpn_exit4_5262.priority"), "5262")
  T.eq(get(sb, "network.lookout_vpn_exit4_5262.mark"), "0x0/0x0f000000"); T.eq(get(sb, "network.lookout_vpn_exit4_5262.lookup"), "main")
  T.eq(get(sb, "network.lookout_vpn_exit4_5264.action"), "unreachable"); T.eq(get(sb, "network.lookout_vpn_exit4_5261.suppress_prefixlength"), "0")
  T.eq(get(sb, "network.lookout_vpn_exit4_5266.lookup"), "782"); T.eq(get(sb, "network.lookout_vpn_exit4_5266.mark"), "0x02000000/0x0f000000")
  T.eq(get(sb, "network.lookout_vpn_exit6_5263"), "rule6"); T.eq(get(sb, "network.lookout_vpn_exit6_5263.action"), "unreachable")
  T.eq(get(sb, "lookout.c1.kind"), "exit"); T.eq(get(sb, "lookout.c1.exit"), "100.90.1.2"); T.eq(get(sb, "lookout.c1.server"), "lisbon-pi")
  T.eq(get(sb, "lookout.c1.dev"), "tailscale0"); T.eq(get(sb, "lookout.c1.owner"), "outside")
  T.eq(get(sb, "firewall.lookout_vpn_c1_1.src"), "lan"); T.eq(get(sb, "firewall.lookout_vpn_c1_1.dest"), "lookout_ts")
  T.eq(get(sb, "firewall.lookout_vpn"), "", "no zone of lookout's for it")
  T.eq(select(2, act(sb, "vpn_adopt", { name = "Berlin", exit = "100.90.1.3" })), "exit_one", "one exit connection at a time")
  T.ok(act(sb, "vpn_device", { mac = A, via = "c1" }))
  -- a sign-in that reset Tailscale's settings drops it; Restart chooses it again
  os.remove(sb.root .. "/var/fake/ts.exit")
  j = job(sb, "vpn_job", { verb = "restart", id = "c1" }, "x5")
  T.eq(j.ok, true, tostring(j.error)); T.same(steps(j), { conn = "ok", contact = "ok" }); T.eq(ex(sb), "100.90.1.2")
  -- stop using it: unset in Tailscale, the rules and forwardings go; remote access's zone stays
  local n0 = #sb.calls
  j = job(sb, "vpn_job", { verb = "remove", id = "c1" }, "x6")
  T.eq(j.ok, true, tostring(j.error)); T.eq(step(j, "conn").text, "Stop using the exit node"); T.eq(steps(j).conn, "ok")
  T.eq(ex(sb), "", "unset"); T.match(fake(sb, "ts.set-args"), "%-%-exit%-node= %-%-exit%-node%-allow%-lan%-access=false\n$", "LAN access back to its default")
  calls = table.concat(sb.calls, "\n", n0 + 1)
  T.ok(calls:find("while ip rule del pref 5262", 1, true)); T.ok(not calls:find("ip rule add", 1, true))
  local unset_at, del_at
  for i = n0 + 1, #sb.calls do
    if not unset_at and sb.calls[i]:find("set --exit-node= ", 1, true) then unset_at = i end
    if not del_at and sb.calls[i]:find("while ip rule del pref 5262", 1, true) then del_at = i end
  end
  T.ok(unset_at < del_at, "Tailscale lets go first, then the rules go")
  T.eq(get(sb, "network.lookout_vpn_exit4_5262"), ""); T.eq(get(sb, "network.lookout_vpn_exit6_5261"), "")
  T.eq(get(sb, "firewall.lookout_vpn_c1_1"), ""); T.eq(get(sb, "firewall.lookout_ts.device"), "tailscale0")
  T.eq(fake(sb, "ts.state"), "Running", "Tailscale itself untouched"); T.same(devices(sb), {})
  -- an offline node: saved, with a warning
  j = job(sb, "vpn_adopt", { name = "Berlin", exit = "100.90.1.3", consents = { "fw_forward" } }, "x7")
  T.eq(j.ok, true, tostring(j.error)); T.eq(steps(j).contact, "warn"); T.eq(j.result.contact, false)
  -- uninstall unsets it too, before the rules go, and takes the rules' sections
  T.eq(get(sb, "network.lookout_vpn_exit4_5261"), "rule")
  n0 = #sb.calls
  T.eq(SET.clean(sb.E), true); T.eq(ex(sb), ""); T.eq(get(sb, "lookout.c1"), "")
  T.eq(get(sb, "network.lookout_vpn_exit4_5261"), ""); T.eq(get(sb, "network.lookout_vpn_exit6_5263"), "")
  unset_at, del_at = nil, nil
  for i = n0 + 1, #sb.calls do
    if not unset_at and sb.calls[i]:find("set --exit-node= ", 1, true) then unset_at = i end
    if not del_at and sb.calls[i]:find("ip rule del pref 526", 1, true) then del_at = i end
  end
  T.ok(unset_at and del_at and unset_at < del_at, "unset first")
end))

T.test("vpn flow: an exit node lookout let go of: never another one, never a Tailscale it doesn't own; a failed unset is said", with({ vpn = true }, function(sb)
  local SET = require "lookout.vpn.setup"
  tailnet(sb)
  local j = job(sb, "vpn_adopt", { name = "Lisbon", exit = "100.90.1.2", consents = { "fw_forward" } }, "y1")
  T.eq(j.ok, true, tostring(j.error))
  -- someone chose another exit node by hand: Stop using leaves it
  sb:fake("ts.exit", "100.90.1.3")
  j = job(sb, "vpn_job", { verb = "remove", id = "c1" }, "y2")
  T.eq(j.ok, true); T.eq(ex(sb), "100.90.1.3", "not ours: left as it is")
  os.remove(sb.root .. "/var/fake/ts.exit")
  -- Tailscale not running: the unset fails, and the job says so (the record goes all the same)
  j = job(sb, "vpn_adopt", { name = "Lisbon", exit = "100.90.1.2", consents = { "fw_forward" } }, "y3")
  T.eq(j.ok, true, tostring(j.error))
  sb.sys.exec("/etc/init.d/tailscale stop")
  j = job(sb, "vpn_job", { verb = "remove", id = "c1" }, "y4")
  T.eq(j.ok, true); T.eq(steps(j).conn, "warn"); T.eq(step(j, "conn").detail, SET.UNSET_TEXT)
  T.eq(get(sb, "lookout.c1"), ""); T.eq(ex(sb), "100.90.1.2", "Tailscale still has it saved")
  T.eq(get(sb, "network.lookout_vpn_exit4_5262"), "", "lookout's rules go all the same")
  -- back on, Tailscale still uses it for the whole router: lookout won't take it as its own again
  sb.sys.exec("/etc/init.d/tailscale start")
  T.eq(SET.check(sb.E).ts.why, "exit_in_use")
  -- (turning Tailscale on in remote access signs in with --reset, which clears it)
  os.remove(sb.root .. "/var/fake/ts.exit")
  -- the uninstall says it too
  j = job(sb, "vpn_adopt", { name = "Lisbon", exit = "100.90.1.2", consents = { "fw_forward" } }, "y5")
  T.eq(j.ok, true, tostring(j.error))
  sb.sys.exec("/etc/init.d/tailscale stop")
  j = job(sb, "vpn_job", { verb = "restart", id = "c1" }, "y5b")
  T.eq(j.error, "ts_off", "Use it again while Tailscale is off: says so")
  local found, warn = SET.clean(sb.E)
  T.eq(found, true); T.eq(warn, SET.UNSET_CLI)
  -- remote access removed, Tailscale set up again by the owner: lookout neither sets nor unsets
  sb.sys.exec("/etc/init.d/tailscale start"); os.remove(sb.root .. "/var/fake/ts.exit")
  j = job(sb, "vpn_adopt", { name = "Lisbon", exit = "100.90.1.2", consents = { "fw_forward" } }, "y6")
  T.eq(j.ok, true, tostring(j.error))
  cfg(sb, { "set lookout.tailscale.owner=owner", "commit lookout" })
  os.remove(sb.root .. "/var/fake/ts.set-args")
  j = job(sb, "vpn_job", { verb = "restart", id = "c1" }, "y7")
  T.eq(j.ok, false); T.eq(j.error, "ts_outside")
  j = job(sb, "vpn_job", { verb = "remove", id = "c1" }, "y8")
  T.eq(j.ok, true); T.eq(fake(sb, "ts.set-args"), "", "no tailscale set at all"); T.eq(ex(sb), "100.90.1.2")
end))

T.test("vpn flow: op=vpn lists the tunnels and exit nodes; op=vpn_plan for adopt", with({ vpn = true }, function(sb)
  tundev(sb, "tun0"); tundev(sb, "tap0", { idx = 33, flags = "0x1003" })
  tailnet(sb)
  local c = ctx(sb)
  c.commands = CMD.new({ run = sb.run, sys = sb.sys, root = true, ctx = c })
  local API = require "lookout.vpn.api"
  local _, v = API.view(c)
  T.eq(sb:finish(v.job).ok, true)
  _, v = API.view(c)
  T.same(v.tunnels, { { dev = "tun0", kind = "tunnel", up = true, ok = true }, { dev = "tap0", kind = "tunnel", up = true, ok = false, why = "not_p2p" } })
  T.eq(v.ts.state, "ready"); T.eq(#v.ts.nodes, 2); T.eq(v.check.adopt_ok, true)
  -- up read again on each view
  T.writef(sb.root .. "/sys/class/net/tun0/operstate", "down\n")
  _, v = API.view(c)
  T.eq(v.tunnels[1].up, false)
  local _, p = API.plan(c, { verb = "adopt", dev = "tun0" })
  T.same(p.consents, { "fw_zone" }); T.eq(p.check.ok, true, "nothing to install for a tunnel")
  _, p = API.plan(c, { verb = "adopt", exit = "100.90.1.2" })
  T.same(p.consents, { "fw_forward" }); T.eq(p.actions[1].id, "exit")
  _, p = API.plan(c, { verb = "adopt", exit = "8.8.8.8", dev = "tun0; reboot" })
  T.same(p.actions[1].id, "conn", "a bad address or device: nothing taken from it")
  T.ok(not p.actions[2] or not tostring(p.actions[2].tech):find("reboot", 1, true))
end))

T.test("vpn flow: disable keeps config and devices, stops interface, and enable brings it back", with({ vpn = "installed" }, function(sb)
  sb:fake("wg.hs", "1765400000")
  T.eq(job(sb, "vpn_apply", { name = "Home VPN", conf = conf(), consents = { "fw_zone" } }, "d1").ok, true)
  T.ok(act(sb, "vpn_device", { mac = A, via = "c1" }))
  local j = job(sb, "vpn_job", { verb = "disable", id = "c1" }, "d2")
  T.eq(j.ok, true, tostring(j.error))
  T.eq(get(sb, "lookout.c1.enabled"), "0", "saved disabled in lookout settings")
  T.eq(get(sb, "network.lkvpn1.disabled"), "1", "network interface disabled across reboot")
  T.ok(table.concat(sb.calls, "\n"):find("ubus call network.interface.lkvpn1 down", 1, true))
  T.same(devices(sb), { [A] = { via = "c1" } }, "device assignment kept")
  -- enable brings interface back and clears disabled
  j = job(sb, "vpn_job", { verb = "enable", id = "c1" }, "d3")
  T.eq(j.ok, true, tostring(j.error))
  T.eq(get(sb, "lookout.c1.enabled"), "", "enabled cleared back to default")
  T.eq(get(sb, "network.lkvpn1.disabled"), "", "network disabled cleared")
  T.ok(table.concat(sb.calls, "\n"):find("ubus call network.interface.lkvpn1 up", 1, true))
  -- outside tunnel: disable/enable toggles lookout routing without touching tunnel
  tundev(sb, "tun0")
  j = job(sb, "vpn_adopt", { name = "Office", dev = "tun0", consents = { "fw_zone" } }, "d4")
  T.eq(j.ok, true, tostring(j.error))
  j = job(sb, "vpn_job", { verb = "disable", id = "c2" }, "d5")
  T.eq(j.ok, true); T.eq(get(sb, "lookout.c2.enabled"), "0")
  j = job(sb, "vpn_job", { verb = "enable", id = "c2" }, "d6")
  T.eq(j.ok, true); T.eq(get(sb, "lookout.c2.enabled"), "")
end))

T.test("vpn flow: corrupt vpn.json returns storage_read and stays untouched, collector keeps previous devs", with({ vpn = "installed" }, function(sb)
  sb:fake("wg.hs", "1765400000")
  T.eq(job(sb, "vpn_apply", { name = "Home VPN", conf = conf(), consents = { "fw_zone" } }, "c1").ok, true)
  local okA = act(sb, "vpn_device", { mac = A, via = "c1" })
  T.eq(okA.ok, true)
  local V = require("lookout.vpn").new({ sys = sb.sys, cfg = sb.cfg, base = "/etc/lookout", data = "/srv/lookout", run = "/tmp/lookout" })
  V:load()
  T.eq(V.loaded, true); T.eq(V.devs[A] and V.devs[A].via, "c1")
  sb.sys.writef("/srv/lookout/vpn.json", "broken")
  local ok, why = act(sb, "vpn_device", { mac = A, via = "c1" })
  T.eq(ok, nil); T.eq(why, "storage_read")
  T.eq(sb.sys.readf("/srv/lookout/vpn.json"), "broken", "corrupt vpn.json not overwritten")
  V:load()
  T.eq(V.devs[A] and V.devs[A].via, "c1", "collector keeps previous VPN devices on corrupt vpn.json")
end))
