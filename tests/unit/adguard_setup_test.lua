-- adguard_setup: AdGuard Home from the firmware's package feed in place of the built-in list, and
-- back. The router is scripted: sys.run/exec/http/readf and the package manager answer from tables
-- here, and every command and API call is recorded, so the order of the switch can be checked.
local T = ...
local sys = require "lookout.sys"

local function rig(o)
  o = o or {}
  local R = { exec = {}, http = {}, files = o.files or {}, installed = o.installed or false, removed = false }
  local real = { lstat = sys.lstat, run = sys.run, run_for = sys.run_for, exec = sys.exec, http = sys.http, readf = sys.readf, writef = sys.writef,
                 writef_private = sys.writef_private, exists = sys.exists, statvfs = sys.statvfs, remove = sys.remove, time = sys.time }
  local clock = 1000
  sys.time = function() clock = clock + 1; return clock end
  local d = T.tmpdir()
  os.execute("mkdir -p " .. d .. "/run/setup " .. d .. "/data")
  R.cfg = { run_dir = d .. "/run", data_dir = d .. "/data", lan_ip = "192.168.10.1", adguard_managed = o.managed, key_file = d .. "/key" }
  R.dir = d
  local adguard_up = o.adguard_up or false
  local dhcp = "dhcp.@dnsmasq[0]=dnsmasq\ndhcp.@dnsmasq[0].logqueries='1'\ndhcp.@dnsmasq[0].logfacility='/tmp/lookout/dns.log'\n" ..
    (o.port and ("dhcp.@dnsmasq[0].port='" .. o.port .. "'\n") or "") .. (o.dnsmasq2 and "dhcp.@dnsmasq[1]=dnsmasq\n" or "") ..
    "dhcp.lan=dhcp\ndhcp.lan.interface='lan'\ndhcp.wan=dhcp\ndhcp.wan.ignore='1'\n" ..
    "dhcp.guest=dhcp\ndhcp.guest.dhcp_option='3,10.0.0.1' '6,1.1.1.1'\n"
  local function run(c)
    if c:match("uci %-q show dhcp") then return dhcp end
    if c:match("uci %-q get adguardhome%.config%.config_file") then return R.installed and "/etc/adguardhome/adguardhome.yaml\n" or "" end
    if c:match("uci %-q get lookout%.adblock%.adguard_opt6") then return o.opt6 or "" end
    if c:match("uci %-q get lookout%.adblock%.adguard_dnslog") then return o.dnslog or "" end
    if c:match("uci %-q show firewall") then return o.firewall or "firewall.@zone[1]=zone\nfirewall.@zone[1].name='wan'\nfirewall.@zone[1].input='REJECT'\n" end
    if c:match("^nslookup") then return o.dns_dead and "Server:\t\t127.0.0.1\nAddress:\t127.0.0.1:53\n\n** server can't find openwrt.org: SERVFAIL\n" or "Server:\t\t127.0.0.1\nAddress:\t127.0.0.1:53\n\nName:\topenwrt.org\nAddress: 64.226.122.113\n" end
    if c:match("head %-c 24 /dev/urandom") then return o.no_random and "" or string.rep("\7", 24) end
    return ""
  end
  sys.run = run
  sys.run_for = function(c) return run(c) end
  sys.exec = function(c)
    R.exec[#R.exec + 1] = c
    if c:match("adguardhome restart") or c:match("adguardhome start") then adguard_up = true end
    if c:match("adguardhome stop") then adguard_up = false end
    return 0
  end
  sys.http = function(url, h)
    R.http[#R.http + 1] = { h.method or "GET", url:match("^http://[^/]+(.*)$"), h.body and sys.json.parse(h.body) or nil }
    if not adguard_up then return nil, "refused" end
    local path = url:match("^http://[^/]+(.*)$")
    if o.fail and o.fail[path] then return o.fail[path], "{}" end
    if path == "/control/install/configure" and o.created_yaml then R.files["/etc/adguardhome/adguardhome.yaml"] = o.created_yaml end
    if o.http and o.http[path] then return 200, o.http[path] end
    return 200, "{}"
  end
  sys.readf = function(p) if p == "/etc/config/lookout" and o.uci ~= false then return "config lookout" end; if R.files[p] ~= nil then return R.files[p] or nil end; if p == "/proc/meminfo" then return "MemTotal: 495728 kB\n" .. (o.avail ~= false and ("MemAvailable: " .. (o.avail or 182272) .. " kB\n") or "") end; return real.readf(p) end
  sys.writef = function(p, s) if p:match("^/etc/") then R.files[p] = s; return true end; return real.writef(p, s) end
  sys.writef_private = function(p, s) if p:match("^/etc/") then R.files[p] = s; R.private = p; return true end; return real.writef_private(p, s) end
  sys.remove = function(p) if p:match("^/etc/") then R.files[p] = false; return true end; return real.remove(p) end
  sys.lstat = function(p)
    if R.files[p] then return {type="reg",size=#R.files[p],uid=0,modestr="rw-------"} end
    return real.lstat(p)
  end
  sys.exists = function(p)
    if R.files[p] then return true end
    if p == "/etc/adguardhome/adguardhome.yaml" then return o.yaml or false end
    if p == "/etc/adguardhome.yaml" then return false end
    if p == "/overlay" then return true end
    if p == "/etc/config/lookout" then return o.uci ~= false end
    return real.exists(p)
  end
  sys.statvfs = function() return { total = 100 * 1048576, used = 0, free = o.free or 90 * 1048576 } end
  -- modules that keep the real package manager: loaded before the stand-in goes in
  local real_pl = require "lookout.platform"
  require "lookout.setupd"
  package.loaded["lookout.platform"] = { open = function()
    return { firmware = o.firmware or "openwrt", manager = o.manager or "apk",
      installed = function() return R.installed end,
      install = function(_, pkg) R.pkg = pkg; R.installed = not o.install_fails; return o.install_fails and "ERROR: unable to select packages" or "OK" end,
      remove = function() R.removed = true; R.installed = false; return "" end,
      dry_run = function() return { download_bytes = 11706936, installed_bytes = 33761293, packages = {} } end }
  end }
  package.loaded["lookout.adguard_setup"] = nil
  require("lookout.probes.adguard").reset()
  R.M = require "lookout.adguard_setup"
  function R.done() for k, v in pairs(real) do sys[k] = v end; package.loaded["lookout.platform"] = real_pl; package.loaded["lookout.adguard_setup"] = nil end
  function R.ran(pat) for i, c in ipairs(R.exec) do if c:match(pat) then return i end end end
  function R.called(path) for i, h in ipairs(R.http) do if h[2] == path then return i, h end end end
  return R
end
local function with(o, fn) local R = rig(o); local ok, err = pcall(fn, R); R.done(); if not ok then error(err, 0) end end

T.test("adguard_setup: the zones that lead out must drop what comes in; a port somebody listens on", function()
  local M = require "lookout.adguard_setup"
  T.eq(M.firewall_closed("firewall.@zone[0]=zone\nfirewall.@zone[0].name='lan'\nfirewall.@zone[0].input='ACCEPT'\nfirewall.@zone[1]=zone\nfirewall.@zone[1].name='wan'\nfirewall.@zone[1].input='REJECT'\n"), true)
  T.eq(M.firewall_closed("firewall.wan=zone\nfirewall.wan.name='wan'\nfirewall.wan.input='DROP'\n"), true)
  T.eq(M.firewall_closed("firewall.wan=zone\nfirewall.wan.name='wan'\nfirewall.wan.input='ACCEPT'\n"), false)
  T.eq(M.firewall_closed(""), false, "no wan zone: not known to be closed")
  T.eq(M.firewall_closed("firewall.wan=zone\nfirewall.wan.name='wan'\nfirewall.wan.input='REJECT'\nfirewall.w2=zone\nfirewall.w2.name='lte'\nfirewall.w2.masq='1'\nfirewall.w2.input='ACCEPT'\n"), false,
       "a second way out that lets connections in")
  T.eq(M.answered("Server:\t\t127.0.0.1\nAddress:\t127.0.0.1:53\n\n** server can't find x: SERVFAIL\n"), false, "the server's own address is no answer")
  T.eq(M.answered("Server:\t\t127.0.0.1\nAddress:\t127.0.0.1:53\n\nName:\tads.example\nAddress: 0.0.0.0\n"), false, "a blocked name is no answer")
  T.eq(M.newpass("short"), nil)
  local tcp = "  sl  local_address rem_address   st\n   0: 00000000:0BB8 00000000:0000 0A 00000000:00000000\n   1: 0100007F:0035 00000000:0000 01 0\n"
  T.eq(M.listening(3000, { tcp }), true); T.eq(M.listening(53, { tcp }), false, "port 53 there is not listening (state 01)")
  T.eq(#M.newpass(string.rep("\255", 24)), 24)
end)

T.test("adguard_setup: offered on OpenWrt with room for it, with the feed's sizes; why not otherwise", function()
  with({}, function(R)
    local r = R.M.offer(R.cfg, { probe_sizes = true })
    T.same(r, { ok = true, download_bytes = 11706936, installed_bytes = 33761293, free_bytes = 90 * 1048576,
                mem_bytes = 80 * 1048576, mem_free_bytes = 182272 * 1024, mem_need_bytes = 120 * 1048576 })
  end)
  -- it takes about 80 MB and more while it refreshes its list: offered from 120 MB free
  with({ avail = 72704 }, function(R)
    local r = R.M.offer(R.cfg)
    T.eq(r.ok, false); T.eq(r.why, "memory"); T.eq(r.mem_free_bytes, 72704 * 1024); T.eq(r.mem_bytes, 80 * 1048576)
  end)
  with({ avail = 122880 }, function(R) T.eq(R.M.offer(R.cfg).ok, true, "120 MB free is enough") end)
  with({ avail = false }, function(R) local r = R.M.offer(R.cfg); T.eq(r.ok, true, "no MemAvailable: not refused"); T.eq(r.mem_free_bytes, nil) end)
  with({ free = 30 * 1048576 }, function(R) T.eq(R.M.offer(R.cfg, { probe_sizes = true }).why, "flash") end)
  with({ firmware = "vendor" }, function(R) T.eq(R.M.offer(R.cfg).why, "vendor") end)
  with({ manager = "none" }, function(R) T.eq(R.M.offer(R.cfg).why, "no_pkg_manager") end)
  with({ port = "54" }, function(R) T.eq(R.M.offer(R.cfg).why, "dns_port") end)
  with({ firewall = "" }, function(R) T.eq(R.M.offer(R.cfg).why, "firewall") end)
  with({ adguard_up = true }, function(R) T.eq(R.M.offer(R.cfg).why, "running", "somebody's own AdGuard Home") end)
  with({ managed = true }, function(R) T.eq(R.M.offer(R.cfg).why, "installed") end)
  with({}, function(R) R.cfg.topology = "ap"; T.eq(R.M.offer(R.cfg).why, "ap") end)
  with({ uci = false }, function(R) T.eq(R.M.offer(R.cfg).why, "settings_file", "a tarball install: settings in a file") end)
  with({ dnsmasq2 = true }, function(R) T.eq(R.M.offer(R.cfg).why, "dnsmasq_many") end)
end)

T.test("adguard_setup: install from the feed, dnsmasq to 54, AdGuard on 53, lookout switched over", function()
  with({}, function(R)
    sys.writef(R.cfg.data_dir .. "/adblock.allow", "shop.example\n")
    local r = R.M.install({ cfg = R.cfg, base = "/usr/lib/lookout", data = R.cfg.data_dir, run = R.cfg.run_dir })
    T.same(r, { ok = true, user = "lookout", link = "http://192.168.10.1:3000" })
    T.eq(R.pkg, "adguardhome", "the firmware's own package")
    T.eq(#R.files["/etc/lookout/adguard.pass"], 25, "a generated password, kept on the router")
    T.eq(R.private, "/etc/lookout/adguard.pass", "written private (600) from the start")
    -- the order: AdGuard's first-run setup answers, dnsmasq moves, then AdGuard takes 53
    local wiz, move = R.called("/control/install/get_addresses"), R.ran("dhcp%.@dnsmasq%[0%]%.port='54'")
    local conf, h = R.called("/control/install/configure")
    T.ok(wiz and move and conf, "all three happen")
    T.same(h[3].dns, { ip = "0.0.0.0", port = 53 }); T.eq(h[3].username, "lookout"); T.eq(#h[3].password, 24)
    local _, up = R.called("/control/dns_config")
    T.same(up[3].upstream_dns, { "127.0.0.1:54" }, "lookups go on to dnsmasq as before")
    T.eq(up[3].ratelimit, 0, "LAN bursts are never rate-limited at 20 qps")
    T.eq(up[3].cache_optimistic, true, "optimistic cache keeps hot records warm")
    T.eq(up[3].edns_cs_enabled, true, "ECS enabled for CDN geo-routing")
    T.eq(up[3].dnssec_enabled, false, "no redundant DNSSEC lookups on misses")
    T.ok(not R.called("/control/filtering/add_url"), "AdGuard's own list only")
    local _, rules = R.called("/control/filtering/set_rules")
    T.same(rules[3].rules, { "@@||shop.example^" }, "the allowed domains come along")
    T.ok(R.ran("uci set lookout%.dns%.source='adguard'")); T.ok(R.ran("uci set lookout%.adblock%.adguard_managed='1'"))
    T.ok(R.ran("adblock%.sh' off"), "the built-in list stops")
    -- dnsmasq still names the router as DNS server in DHCP (pools without their own option 6)
    local i6 = R.ran("uci add_list dhcp%.lan%.dhcp_option='6,0%.0%.0%.0'")
    T.ok(i6); T.eq(R.ran("dhcp%.wan%.dhcp_option"), nil, "not on a pool that hands out nothing")
    T.eq(R.ran("dhcp%.guest%.dhcp_option='6"), nil, "a pool with its own DNS server keeps it")
    T.ok(R.ran("uci %-q delete dhcp%.@dnsmasq%[0%]%.logqueries"), "dnsmasq's query log off: AdGuard's is read")
    T.ok(R.ran("uci add_list lookout%.adblock%.adguard_opt6='lan'")); T.ok(R.ran("adguard_dnslog='1|/tmp/lookout/dns%.log'"))
    -- crash-safe: committed and enabled at boot only once AdGuard answers
    local commit, enable, disable = R.ran("^uci commit dhcp$"), R.ran("adguardhome enable"), R.ran("adguardhome disable")
    T.ok(commit and enable and disable); T.ok(disable < move and move < commit and conf < commit, "staged until it answers")
    T.eq(R.ran("uci commit dhcp &&"), nil, "dnsmasq's move is not committed with it")
    T.ok(R.ran("uci set adguardhome%.config%.gc='25'"), "Go GC tightened for router RAM")
    T.ok(sys.exists(R.cfg.run_dir .. "/setup/restart"), "lookout restarts with AdGuard as its DNS source")
  end)
  -- querylog file_enabled is flipped to false so querylog.json does not fill /var tmpfs
  local sample = "dns:\n  file_enabled: true\nquerylog:\n  size_memory: 1000\n  enabled: true\n  file_enabled: true\nstatistics:\n  enabled: true\n"
  local want = "dns:\n  file_enabled: true\nquerylog:\n  size_memory: 1000\n  enabled: true\n  file_enabled: false\nstatistics:\n  enabled: true\n"
  with({ created_yaml = sample }, function(R)
    T.eq(R.M.disable_querylog_file(sample), want)
    T.eq(R.M.disable_querylog_file(want), nil)
    T.eq(R.M.disable_querylog_file(nil), nil)
    local r = R.M.install({ cfg = R.cfg, base = "/usr/lib/lookout", data = R.cfg.data_dir, run = R.cfg.run_dir })
    T.eq(r.ok, true)
    T.eq(R.files["/etc/adguardhome/adguardhome.yaml"], want)
    T.ok(R.ran("rm %-f '/var/lib/adguardhome/data/querylog%.json' '/var/lib/adguardhome/data/querylog%.json%.1'"))
    T.ok(R.ran("adguardhome stop") < R.ran("adguardhome start") and R.ran("adguardhome start") < R.ran("^uci commit dhcp$"))
  end)
end)

T.test("adguard_setup: when AdGuard Home does not answer, everything goes back", function()
  with({ dns_dead = true }, function(R)
    local r, why = R.M.install({ cfg = R.cfg, base = "/b", data = R.cfg.data_dir, run = R.cfg.run_dir })
    T.eq(r, nil); T.eq(why, "no_answer")
    T.ok(R.ran("^uci revert dhcp$"), "dnsmasq back on 53: the staged change dropped")
    T.eq(R.ran("^uci commit dhcp$"), nil); T.eq(R.ran("adguardhome enable"), nil, "never enabled at boot")
    T.ok(R.ran("adguardhome disable")); T.eq(R.removed, true, "the package this run installed is removed")
    T.eq(R.ran("uci set lookout%.dns"), nil, "lookout's settings untouched")
  end)
  with({ install_fails = true }, function(R)
    local r, why, detail = R.M.install({ cfg = R.cfg })
    T.eq(r, nil); T.eq(why, "install_failed"); T.match(detail, "unable to select")
    T.eq(R.ran("dnsmasq"), nil, "DNS never touched")
  end)
  with({ installed = true, yaml = true }, function(R)
    T.same({ R.M.install({ cfg = R.cfg }) }, { nil, "configured" })
  end)
  with({ installed = true, yaml = true, files = { ["/etc/lookout/adguard.pass"] = "old" } }, function(R)
    T.same({ R.M.install({ cfg = R.cfg }) }, { nil, "configured" })
    T.eq(#R.exec,0); T.eq(R.removed,false)
  end)
  with({ installed = true }, function(R)
    T.eq(R.M.offer(R.cfg).why, "configured", "never take over an offline package")
  end)
  with({ no_random = true }, function(R)
    T.same({ R.M.install({ cfg = R.cfg }) }, { nil, "random" }, "no weak password when the kernel gives no random bytes")
    T.eq(R.ran("dnsmasq"), nil)
  end)
end)

T.test("adguard_setup: only retry our own unfinished first run", function()
  local pending,pass="/etc/lookout/adguard-install.pending","/etc/lookout/adguard.pass"
  local own=string.rep("a",24).."\n"
  with({installed=true,files={[pending]=own,[pass]=own}},function(R)
    T.ok(R.M.offer(R.cfg).resume)
    T.ok(R.M.install({cfg=R.cfg}))
    T.eq(R.pkg,nil); T.eq(R.files[pending],false); T.eq(R.files[pass],own)
  end)
  for _,o in ipairs({
    {installed=true,yaml=true,files={[pending]=own,[pass]=own}},
    {installed=true,files={[pending]=own,[pass]="someone else"}},
    {installed=true,files={[pending]=own,["/etc/lookout/adguard-connection.json"]="saved"}},
    {installed=true,files={[pending]="bad"}}
  }) do
    with(o,function(R)
      T.eq(select(2,R.M.install({cfg=R.cfg})),"configured")
      T.eq(#R.exec,0); T.eq(R.removed,false)
    end)
  end
end)

T.test("adguard_setup: the list an earlier lookout added on top of AdGuard's own comes off", function()
  with({ managed = true, installed = true, adguard_up = true }, function(R)
    T.same(R.M.drop_extra(R.cfg), { ok = true })
    local _, h = R.called("/control/filtering/remove_url")
    T.same(h[3], { url = "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts", whitelist = false })
    T.eq(h[1], "POST")
  end)
  with({ managed = true, installed = true }, function(R) T.same({ R.M.drop_extra(R.cfg) }, { nil, "refused" }, "AdGuard Home not answering") end)
  -- refused because it is already gone (a second click, or taken off on AdGuard's own page): done
  local SB = '{"filters":[{"enabled":true,"name":"StevenBlack Unified","url":"https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts"}]}'
  with({ managed = true, installed = true, adguard_up = true, fail = { ["/control/filtering/remove_url"] = 400 },
         http = { ["/control/filtering/status"] = '{"filters":[]}' } }, function(R) T.same(R.M.drop_extra(R.cfg), { ok = true }) end)
  with({ managed = true, installed = true, adguard_up = true, fail = { ["/control/filtering/remove_url"] = 400 },
         http = { ["/control/filtering/status"] = SB } }, function(R) T.same({ R.M.drop_extra(R.cfg) }, { nil, "http_400" }) end)
  with({ adguard_up = true }, function(R)
    T.same({ R.M.drop_extra(R.cfg) }, { nil, "not_managed" }, "an AdGuard Home lookout did not install keeps its lists")
    T.ok(not R.called("/control/filtering/remove_url"))
  end)
end)

T.test("adguard_setup: back to the built-in list: dnsmasq on 53, the package removed, the list on", function()
  with({ managed = true, installed = true, adguard_up = true, files = { ["/etc/lookout/adguard.pass"] = "pw\n" },
          opt6 = "'lan'\n", dnslog = "1|/tmp/lookout/dns.log\n",
          http = { ["/control/filtering/status"] = '{"user_rules":["@@||a.example^","||ads.example^","@@||b.example^"]}' } }, function(R)
    T.same(R.M.login(R.cfg), { user = "lookout", pass = "pw", link = "http://192.168.10.1:3000" })
    T.same(R.M.remove({ cfg = R.cfg, base = "/b", data = R.cfg.data_dir, run = R.cfg.run_dir }), { ok = true })
    T.ok(R.ran("adguardhome stop")); T.ok(R.ran("uci %-q delete dhcp%.@dnsmasq%[0%]%.port")); T.eq(R.removed, true)
    T.ok(R.ran("uci %-q del_list dhcp%.lan%.dhcp_option='6,0%.0%.0%.0'"), "only the option lookout added goes")
    T.ok(R.ran("logqueries='1'") and R.ran("logfacility='/tmp/lookout/dns%.log'"), "dnsmasq's query log as it was")
    T.ok(R.ran("adguardhome stop") < R.ran("^uci commit dhcp$"), "committed once dnsmasq answers on 53")
    T.ok(R.ran("uci %-q delete lookout%.adblock%.adguard_managed")); T.ok(R.ran("adblock%.sh' on"))
    T.eq(R.files["/etc/lookout/adguard.pass"], false, "its password goes too")
    T.eq(sys.readf(R.cfg.data_dir .. "/adblock.allow"), "a.example\nb.example\n", "the domains allowed in AdGuard Home stay allowed")
    T.ok(sys.exists(R.cfg.data_dir .. "/adblock.on"))
  end)
  with({}, function(R)
    T.same({ R.M.remove({ cfg = R.cfg }) }, { nil, "not_managed" }, "an AdGuard Home lookout did not install stays")
    T.same({ R.M.login(R.cfg) }, { nil, "not_managed" })
  end)
end)

T.test("adblock analytics: AdGuard's lists empty after a reboot are asked for again, every 5 minutes", function()
  package.loaded["lookout.analytics.adblock"] = nil
  local AB = require "lookout.analytics.adblock"
  local asked = 0
  local st = { on = true, managed = true, engine = "adguard", lists = { "AdGuard DNS filter" }, count = 0,
               updated = 1000, busy = false, allow = {} }
  local L = { cfg = { topology = "ap" }, P = { today = {} },
              probes = { adblock = { status = function() return st end, update = function() asked = asked + 1 end } } }
  AB.init(L)
  local Days = require "lookout.analytics.days"
  local day = Days.DAY; Days.DAY = Days.DAY or { blk = {} }
  AB.tick(2000); T.eq(asked, 1, "no rules though the dates look fresh")
  AB.tick(2200); T.eq(asked, 1, "not again within 5 minutes")
  AB.tick(2400); T.eq(asked, 2)
  AB.tick(3000); T.eq(asked, 2, "then after 15 minutes")
  AB.tick(3301); T.eq(asked, 3)
  AB.tick(6000); T.eq(asked, 3, "then hourly")
  AB.tick(6902); T.eq(asked, 4)
  st.count = 80000
  AB.tick(9000); T.eq(asked, 4, "lists loaded: back to the daily refresh")
  Days.DAY = day
  package.loaded["lookout.analytics.adblock"] = nil
end)

T.test("adblock analytics: the offer reads free memory every time, refused below 120 MB, offered again above 135", function()
  package.loaded["lookout.analytics.adblock"] = nil
  local AB = require "lookout.analytics.adblock"
  local AG = require "lookout.adguard_setup"
  local real_offer, real_readf = AG.offer, sys.readf
  local avail = 182272
  AG.offer = function() return { ok = true, download_bytes = 1, installed_bytes = 2, free_bytes = 3, mem_bytes = 80 * 1048576,
                                 mem_free_bytes = avail * 1024, mem_need_bytes = 120 * 1048576 } end
  sys.readf = function(p) if p == "/proc/meminfo" then return "MemTotal: 495728 kB\nMemAvailable: " .. avail .. " kB\n" end; return real_readf(p) end
  local st = { on = true, engine = "hosts", allow = {}, updated = 1000 }
  local L = { cfg = {}, P = { today = {} }, probes = { adblock = { status = function() return st end, update = function() end } } }
  local Days = require "lookout.analytics.days"
  local day = Days.DAY; Days.DAY = Days.DAY or { blk = {} }
  local ok, err = pcall(function()
    AB.init(L)
    AB.tick(2000); T.eq(AB.ab.adguard.can, true)
    avail = 100 * 1024; AB.tick(2010)
    T.eq(AB.ab.adguard.can, false); T.eq(AB.ab.adguard.why, "memory"); T.eq(AB.ab.adguard.mem_free_bytes, 100 * 1048576, "read now, not 10 minutes ago")
    avail = 125 * 1024; AB.tick(2020); T.eq(AB.ab.adguard.can, false, "125 MB: not yet offered again")
    avail = 136 * 1024; AB.tick(2030); T.eq(AB.ab.adguard.can, true); T.eq(AB.ab.adguard.why, nil)
    avail = 125 * 1024; AB.tick(2040); T.eq(AB.ab.adguard.can, true, "offered: stays offered down to 120 MB")
  end)
  AG.offer, sys.readf, Days.DAY = real_offer, real_readf, day
  package.loaded["lookout.analytics.adblock"] = nil
  if not ok then error(err, 0) end
end)
