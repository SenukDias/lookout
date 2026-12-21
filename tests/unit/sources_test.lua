-- Phase 8, pluggable sources and storage: the AdGuard Home probes (dns_adguard, adblock_adguard),
-- flows_nlbwmon, byte-coverage measurement, storage modes (store.lua) and the seek-based geo lookup.
-- Replay against tests/fixtures/generic/jio-adguard (synthetic, dev/fixtures/gen_phase8.py).
local T = ...
local sys = require "lookout.sys"
local json = require "luci.jsonc"
local G = "generic/"

local function replay(fixture, fn)
  local tmp = T.tmpdir()
  sys.setup({ replay = T.fixture(fixture), own = { RUN = tmp } })
  require("lookout.probes.adguard").reset()
  local ok, err = pcall(fn, tmp)
  sys.setup({})
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end

------------------------------------------------------------------ AdGuard Home (pure)
T.test("adguard: RFC 3339 times with fractions and offsets; basic auth encoding", function()
  local A = require "lookout.probes.adguard"
  T.eq(A.parse_time("1970-01-01T00:00:00Z"), 0)
  T.eq(A.parse_time("2026-12-04T11:20:48.123456Z"), 1796383248.123456)
  T.eq(A.parse_time("2026-12-04T16:50:48+05:30"), 1796383248)
  T.eq(A.parse_time("2026-12-04T05:50:48-05:30"), 1796383248)
  T.eq(A.parse_time("2000-02-29T00:00:00Z"), 951782400)
  T.eq(A.parse_time("yesterday"), nil); T.eq(A.parse_time(nil), nil)
  T.eq(A.b64("admin:secret"), "YWRtaW46c2VjcmV0"); T.eq(A.b64("a"), "YQ=="); T.eq(A.b64("ab"), "YWI=")
end)

T.test("adguard: a query log entry becomes the events dnsmasq would have logged", function()
  local A = require "lookout.probes.adguard"
  local ev = A.events({ question = { name = "WWW.YouTube.com.", type = "A" }, client = "192.168.1.21", status = "NOERROR",
    reason = "NotFilteredNotFound", cached = false, upstream = "https://dns10.quad9.net:443/dns-query",
    answer = { { type = "CNAME", value = "x.google.com." }, { type = "A", value = "142.250.183.14" }, { type = "A", value = "142.250.183.15" } } }, 100)
  T.same(ev, {
    { ts = 100, kind = "query", client = "192.168.1.21", name = "www.youtube.com", qtype = "A" },
    { ts = 100, kind = "forwarded" },
    { ts = 100, kind = "answer", name = "www.youtube.com", value = "142.250.183.14" },
    { ts = 100, kind = "answer", name = "www.youtube.com", value = "142.250.183.15" } })
  local c = A.events({ question = { name = "a.com" }, cached = true, upstream = "", answer = { { type = "A", value = "1.2.3.4" } } }, 5)
  T.eq(#c, 2); T.eq(c[2].cached, true)
  local b = A.events({ question = { name = "ads.x.com" }, client = "c", reason = "FilteredBlackList", answer = { { type = "A", value = "0.0.0.0" } } }, 5)
  T.same(b[2], { ts = 5, kind = "blocked", name = "ads.x.com", value = "0.0.0.0", client = "c" })
  T.eq(A.events({ question = { name = "s.com" }, status = "SERVFAIL", reason = "NotFilteredError" }, 5)[2].kind, "failed")
  T.same(A.events({ question = {} }, 5), {})
end)

T.test("adguard: filtering status -> rule count of enabled lists, newest update, allow rules", function()
  local A = require "lookout.probes.adguard"
  local f = A.filtering({ enabled = true, filters = {
    { enabled = true, rules_count = 100, last_updated = "2026-12-04T06:00:00+05:30" },
    { enabled = false, rules_count = 999, last_updated = "2026-12-05T06:00:00+05:30" },
    { enabled = true, rules_count = 20, last_updated = "2026-12-03T00:00:00Z" } },
    user_rules = { "@@||Shop.Example.com^", "||ads.com^", "@@||b.org", "# c" } })
  T.same(f, { on = true, count = 120, updated = 1796344200, allow = { "shop.example.com", "b.org" }, lists = {}, urls = {} })
  T.same(A.filtering(nil), { on = true, count = 0, allow = {}, lists = {}, urls = {} })
  T.same(A.filtering({ filters = { { enabled = true, name = "AdGuard DNS filter" }, { enabled = false, name = "Off" } } }).lists, { "AdGuard DNS filter" })
end)

------------------------------------------------------------------ AdGuard Home (replay)
T.test("dns_adguard: detect 90 on the Jio AdGuard fixture; seed returns the log oldest first", function()
  local D = require "lookout.probes.dns_adguard"
  replay(G .. "jio-adguard", function()
    local s, why = D.detect({ cfg = {} })
    T.eq(s, 90); T.eq(why, "adguard")
    local p = D.new({ cfg = { lan_ip = "192.168.1.1" } })
    local ev = p:seed()
    T.eq(ev[1].kind, "query"); T.eq(ev[1].name, "www.youtube.com"); T.eq(ev[1].qtype, "AAAA")
    local kinds = {}
    for _, e in ipairs(ev) do kinds[e.kind] = (kinds[e.kind] or 0) + 1 end
    T.same(kinds, { query = 5, forwarded = 2, answer = 3, blocked = 1, failed = 1 })
    T.eq(p.last, 1796488848.123456)
    T.same(p:poll(), {}, "nothing newer than the seed")
    T.same(p:status(), { logging = true, source = "adguard", covers_all_clients = true })
    T.eq(p:activity(), 127)
    local _, e = p:setup(true); T.eq(e, "managed_in_adguard")
  end)
end)

T.test("dns_adguard: no AdGuard, wrong port, query log off, only the router as client", function()
  local D = require "lookout.probes.dns_adguard"
  local A = require "lookout.probes.adguard"
  replay(G .. "jio-pppoe", function()
    T.same({ D.detect({ cfg = {} }) }, { 0, "no_adguard" })
  end)
  replay(G .. "jio-adguard", function()
    local real = A.get
    A.get = function(cfg, path)
      local v, why = real(cfg, path)
      if path == "/control/status" then v.dns_port = 5353 end
      if path == "/control/querylog/config" and cfg.off then v.enabled = false end
      return v, why
    end
    local ok, err = pcall(function()
      T.same({ D.detect({ cfg = {} }) }, { 8, "adguard_not_on_53" })
      A.reset(); T.same({ D.detect({ cfg = { off = true } }) }, { 3, "querylog_off" })
      A.reset()
      local p = D.new({ cfg = { lan_ip = "192.168.1.1" } })
      p.clients = { ["127.0.0.1"] = true }
      T.same(p:status(), { logging = true, source = "adguard", covers_all_clients = false, note = "adguard_not_on_53" })
    end)
    A.get = real
    if not ok then error(err, 0) end
  end)
end)

T.test("adblock_adguard: read-only status from AdGuard; actions refused", function()
  local B = require "lookout.probes.adblock_adguard"
  replay(G .. "jio-adguard", function()
    T.same({ B.detect({ cfg = {}, probes = { dns = { SRC = "adguard" } } }) }, { 90, "adguard" })
    T.same({ B.detect({ cfg = {}, probes = { dns = { SRC = "dnsmasq" } } }) }, { 20, "adguard_present" })
    local p = B.new({ cfg = { lan_ip = "192.168.1.1" } })
    T.eq(p.read_only, true)
    T.same(p:status(), { on = true, count = 61534, updated = 1796344200, busy = false, allow = { "cdn.example-shop.com" },
      managed = false, link = "http://192.168.1.1:3000", engine = "adguard", lists = { "AdGuard DNS filter" } })
    T.same({ p:set(true) }, { nil, "read_only" }); T.same({ p:update() }, { nil, "read_only" }); T.same({ p:allow("a.com") }, { nil, "read_only" })
  end)
  -- the AdGuard Home lookout installed (adguard_managed): protection, refresh and allow rules through its API
  local A = require "lookout.probes.adguard"
  local sent, real_send, real_get = {}, A.send, A.get
  A.send = function(_, m, path, body) sent[#sent + 1] = { m, path, body }; return "OK" end
  A.get = function(_, path) if path == "/control/filtering/status" then return { user_rules = { "||ads.example^", "@@||old.example^" } } end end
  local ok, err = pcall(function()
    local p = B.new({ cfg = { adguard_managed = true } })
    T.eq(p.read_only, false)
    T.eq(p:set(false), true); T.same(sent[1], { "POST", "/control/protection", { enabled = false } })
    T.eq(p:update(), true); T.same(sent[2], { "POST", "/control/filtering/refresh", { whitelist = false } })
    T.eq(p:allow("New.Example"), true)
    T.same(sent[3], { "POST", "/control/filtering/set_rules", { rules = { "||ads.example^", "@@||old.example^", "@@||new.example^" } } })
    T.eq(p:allow("old.example", false), true)
    T.same(sent[4][3], { rules = { "||ads.example^" } }, "allowed again: its rule goes, the others stay")
    T.same({ p:allow("bad domain!") }, { nil, "domain" })
    A.send = function() return nil, "auth" end
    T.same({ p:set(true) }, { nil, "adguard_auth" })
  end)
  A.send, A.get = real_send, real_get
  if not ok then error(err, 0) end
  replay(G .. "jio-pppoe", function() T.same({ B.detect({ cfg = {} }) }, { 0, "no_adguard" }) end)
end)

T.test("adblock_adguard: the list an earlier lookout added, and AdGuard Home's memory", function()
  local B, A, sys = require "lookout.probes.adblock_adguard", require "lookout.probes.adguard", require "lookout.sys"
  local SB = "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts"
  local real = { status = A.status, get = A.get, sh = sys.sh, readf = sys.readf }
  local lists = { { enabled = true, name = "AdGuard DNS filter", url = "https://adguardteam.github.io/x.txt", rules_count = 200 },
                  { enabled = true, name = "StevenBlack Unified", url = SB, rules_count = 80 } }
  A.status = function() return { protection_enabled = true } end
  A.get = function(_, path) if path == "/control/filtering/status" then return { enabled = true, filters = lists } end end
  local pids = 0
  sys.sh = function(c) if c == "pidof AdGuardHome" then pids = pids + 1; return "4242\n" end; return real.sh(c) end
  sys.readf = function(p) if p == "/proc/4242/status" then return "Name:\tAdGuardHome\nVmRSS:\t  131076 kB\n" end; return real.readf(p) end
  local ok, err = pcall(function()
    local mine = B.new({ cfg = { adguard_managed = true } })
    local s = mine:status()
    T.eq(s.extra_list, true); T.eq(s.rss_bytes, 131076 * 1024); T.eq(s.count, 280)
    mine:status(); T.eq(pids, 1, "the pid is kept between reads")
    T.eq(B.new({ cfg = {} }):status().extra_list, nil, "somebody else's AdGuard Home: its lists are theirs")
    lists[2] = nil
    T.eq(mine:status().extra_list, nil, "taken off")
  end)
  A.status, A.get, sys.sh, sys.readf = real.status, real.get, real.sh, real.readf
  if not ok then error(err, 0) end
end)

T.test("actions: a read-only ad blocker refuses the ad block actions", function()
  local tmp = T.tmpdir()
  local H = require("lookout.actions").new({ data = tmp, run = tmp, base = tmp, scriptenv = "", adblock = { read_only = true } })
  for _, a in ipairs({ "adblock", "adblock_update", "adblock_allow" }) do
    local r, e = H[a]({ on = true, domain = "x.com" })
    T.eq(r, nil); T.match(e, "managed by AdGuard Home")
  end
  T.eq(T.readf(tmp .. "/adblock.on"), nil, "nothing written")
  os.execute("rm -rf " .. tmp)
end)

------------------------------------------------------------------ nlbwmon
T.test("flows_nlbwmon: nlbw JSON by column name; MACs merged across families; detect", function()
  local N = require "lookout.probes.flows_nlbwmon"
  local r = N.parse('{"columns":["mac","rx_bytes","ip","tx_bytes"],"data":[["02:00:5E:00:00:01",10,"192.168.1.5",1],["02:00:5e:00:00:01",5,"fd00::5",2],["00:00:00:00:00:00",1,"x",1],["bad",1,"y",1]]}')
  T.same(r, { ["02:00:5e:00:00:01"] = { rx_bytes = 15, tx_bytes = 3, ip = "192.168.1.5" } })
  T.eq(N.parse("not json"), nil); T.eq(N.parse('{"columns":["ip"],"data":[]}'), nil)
  replay(G .. "jio-adguard", function()
    T.same({ N.detect() }, { 15, "nlbwmon" })
    local p = N.new({ cfg = {} })
    local hb = p:host_bytes()
    T.same(hb["02:00:5e:20:00:30"], { rx_bytes = 52428800 + 1048576, tx_bytes = 3145728 + 65536, ip = "192.168.1.30" })
    local n = 0
    T.ok(p:scan(function() n = n + 1 end) ~= nil); T.eq(n, 3, "conntrack through flows_procfs")
  end)
  replay(G .. "jio-pppoe", function() T.same({ N.detect() }, { 0, "nlbwmon_missing" }) end)
end)

T.test("caps.select: the AdGuard fixture picks adguard for dns and adblock, nlbwmon for flows", function()
  local C = require "lookout.caps"
  replay(G .. "jio-adguard", function()
    local sel = C.select({ cfg = {} })
    T.eq(sel.dns.SRC, "adguard"); T.eq(sel.adblock.SRC, "adguard"); T.eq(sel.flows.SRC, "procfs+nlbwmon")
  end)
end)

------------------------------------------------------------------ byte coverage
T.test("coverage: windows of WAN vs conntrack growth; baseline, quiet windows, no accounting", function()
  local COV = dofile(T.ROOT .. "/router/lib/lookout/analytics/coverage.lua")
  COV.init({ cfg = {} })
  T.eq(COV.after_scan(0), false, "first scan is the baseline"); T.eq(COV.state(), nil)
  COV.wan(10e6); COV.flows(9.5e6, true)
  T.eq(COV.after_scan(100), false, "window not over")
  T.eq(COV.after_scan(300), true)
  T.same(COV.state(), { pct = 95, at = 300, wan_bytes = 10000000, flow_bytes = 9500000, acct = true }); T.eq(COV.good(), true)
  COV.wan(1e6); COV.flows(0, true)
  T.eq(COV.after_scan(600), false, "quiet window keeps the last result"); T.eq(COV.state().pct, 95)
  COV.wan(20e6); COV.flows(4e6, true); COV.after_scan(900)
  T.eq(COV.state().pct, 20); T.eq(COV.good(), false)
  COV.wan(20e6); COV.flows(0, false); COV.after_scan(1200)
  T.same(COV.state(), { pct = 0, at = 1200, wan_bytes = 20000000, flow_bytes = 0, acct = false })
  COV.init({ cfg = { quirks = { flow_bytes = false } } })
  COV.after_scan(0); COV.wan(1e9); COV.flows(1e9, true)
  T.eq(COV.after_scan(1000), false, "quirk: never measured"); T.eq(COV.state(), nil)
end)

T.test("doctor + caps: flow_bytes usable only when measured at >= 90 %", function()
  local DOC = require "lookout.doctor"
  local C = require "lookout.caps"
  local function report(cov)
    local fo = DOC.coverage({ id = "flows.offload", status = "degraded", why = "hw_offload", offload = { hardware = true } }, cov)
    return C.reduce({ checks = { { id = "flows.table", status = "ok", src = "procfs" }, fo } }).flow_bytes, fo
  end
  local fb, fo = report({ pct = 96, at = 300, acct = true })
  T.eq(fo.status, "ok"); T.eq(fo.why, "measured_ok"); T.eq(fb.ok, true); T.eq(fb.coverage_pct, 96); T.eq(fb.measured, 300)
  fb, fo = report({ pct = 60, at = 300, acct = true })
  T.eq(fo.why, "partial_coverage"); T.eq(fb.ok, false); T.eq(fb.why, "partial_coverage"); T.eq(fb.coverage_pct, 60)
  fb, fo = report({ pct = 5, at = 300, acct = true }); T.eq(fb.why, "low_coverage")
  fb, fo = report({ pct = 0, at = 300, acct = false }); T.eq(fb.why, "acct_off"); T.eq(fb.coverage_pct, nil)
  fb = report(nil); T.eq(fb.ok, false); T.eq(fb.why, "hw_offload", "unmeasured: the offload reason stands")
  T.match(DOC.coverage({ id = "flows.offload", status = "ok" }, { pct = 50, at = 1, acct = true }).summary, "50")
end)

------------------------------------------------------------------ storage modes
local function fake_mounts(text, fn)
  local real = sys.readf
  sys.readf = function(p, ...) if p == "/proc/mounts" then return text end; return real(p, ...) end
  local ok, err = pcall(fn)
  sys.readf = real
  if not ok then error(err, 0) end
end

T.test("store: mount_of picks the longest mount point, unescapes, reads ro", function()
  local ST = require "lookout.store"
  local m = "/dev/root /rom squashfs ro 0 0\noverlayfs:/overlay / overlay rw 0 0\ntmpfs /tmp tmpfs rw 0 0\n" ..
            "/dev/sda1 /mnt/usb\\040stick ext4 rw,noatime 0 0\n/dev/sdb1 /mnt/ro vfat ro,relatime 0 0\n"
  T.same(ST.mount_of("/mnt/usb stick/lookout", m), { point = "/mnt/usb stick", device = "/dev/sda1", fstype = "ext4", ro = false })
  T.eq(ST.mount_of("/tmp/lookout", m).fstype, "tmpfs")
  T.eq(ST.mount_of("/etc/lookout", m).point, "/")
  T.eq(ST.mount_of("/mnt/ro/x", m).ro, true)
  T.eq(ST.mount_of("/x", ""), nil)
end)

T.test("store: auto mode; retention 31 / 7 days; write budget stretches saves", function()
  local ST = require "lookout.store"
  local tmp = T.tmpdir()
  fake_mounts("overlayfs:/overlay / overlay rw 0 0\ntmpfs /tmp tmpfs rw 0 0\n", function()
    local cfg = { data_dir = "/etc/lookout/data", run_dir = tmp .. "/run", storage_mode = "auto" }
    T.eq(ST.setup(cfg).mode, "flash")
    T.eq(ST.days(), 31); T.eq(ST.insights_days(), 35)
    ST.state.tier = "light"; T.eq(ST.days(), 7); T.eq(ST.insights_days(), 7)
    cfg.history_days = 14; T.eq(ST.days(), 14)
    T.eq(ST.setup({ data_dir = tmp .. "/d", run_dir = tmp .. "/run" }).mode, "ram", "a data dir on tmpfs")
    T.eq(ST.days(), 7)
    -- budget: 1 MB a day
    ST.setup({ data_dir = "/etc/lookout/data", run_dir = tmp .. "/run", storage_mode = "flash", write_budget_mb = 1 })
    sys.written = 0
    T.eq(ST.every(600), 600); T.same(ST.health(), {})
    sys.written = 2 * 1048576
    T.eq(ST.every(600), 1200)
    local ev = {}
    ST.budget_tick(1796488850, function(...) ev[#ev + 1] = { ... } end)
    ST.budget_tick(1796488900, function(...) ev[#ev + 1] = { ... } end)
    T.eq(#ev, 1, "one event a day"); T.match(ev[1][3], "write budget %(1 MB%)")
    local h = ST.health()
    T.eq(#h, 1); T.eq(h[1].id, "write_budget"); T.eq(h[1].level, "warn")
    sys.written = 0
  end)
  os.execute("rm -rf " .. tmp)
end)

T.test("store: USB stick removed -> RAM + health item; the same stick back -> moved back", function()
  local ST = require "lookout.store"
  local tmp = T.tmpdir()
  local usb = tmp .. "/mnt/usb"
  os.execute("mkdir -p " .. usb .. "/lookout " .. tmp .. "/run")
  local data = usb .. "/lookout"
  local plugged = "overlayfs:/overlay / overlay rw 0 0\n/dev/sda1 " .. usb .. " ext4 rw 0 0\n"
  local gone = "overlayfs:/overlay / overlay rw 0 0\n"
  local cfg = { data_dir = data, run_dir = tmp .. "/run", storage_mode = "usb", router_id = "r1" }
  local ok, err = pcall(function()
    fake_mounts(plugged, function()
      T.eq(ST.setup(cfg).mode, "usb"); T.eq(ST.state.fallback, nil)
      T.eq(T.readf(data .. "/.lookout-store"), "r1\n", "marker written")
      T.eq(ST.check(100), nil)
    end)
    fake_mounts(gone, function()
      T.eq(ST.check(200), "lost")
      T.eq(ST.state.fallback, true)
      sys.writef(data .. "/hist.json", "{}")
      T.eq(T.readf(tmp .. "/run/data-usb-missing/hist.json"), "{}", "written to RAM")
      T.eq(T.readf(data .. "/hist.json"), nil, "nothing written to the empty mount point")
      T.eq(sys.readf(data .. "/hist.json"), "{}", "reads follow the redirect")
      local h = ST.health()
      T.eq(h[1].id, "storage_missing"); T.eq(h[1].level, "error"); T.eq(h[1].since, 200)
      local st = json.parse(T.readf(tmp .. "/run/store.json"))
      T.eq(st.fallback, true); T.eq(st.redirect_to, tmp .. "/run/data-usb-missing")
      T.eq(ST.check(250), nil, "still gone")
    end)
    -- a different stick at the same place: stays in RAM
    T.writef(data .. "/.lookout-store", "other\n")
    fake_mounts(plugged, function()
      T.eq(ST.check(300), nil); T.eq(ST.state.wrong, true)
      T.match(ST.health()[1].text, "different USB stick")
    end)
    T.writef(data .. "/.lookout-store", "r1\n")
    fake_mounts(plugged, function()
      T.eq(ST.check(400), "back")
      T.eq(T.readf(data .. "/hist.json"), "{}", "RAM copy moved back")
      T.eq(sys.redirected(), nil); T.same(ST.health(), {})
    end)
  end)
  sys.redirect(nil)
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

T.test("store: unreadable_dir catches a 0700 USB mount point blocking the web user and clears after chmod a+x", function()
  local ST = require "lookout.store"
  local pw = "root:x:0:0:root:/root:/bin/ash\nlookout:x:383:383:lookout:/var/run/lookout:/bin/false\n"
  local gr = "root:x:0:\nlookout:x:383:\n"
  local stats = {
    ["/mnt"] = { type = "dir", uid = 0, gid = 0, modestr = "rwxr-xr-x" },
    ["/mnt/usb"] = { type = "dir", uid = 1000, gid = 1000, modestr = "rwx------" },
    ["/mnt/usb/lookout"] = { type = "dir", uid = 0, gid = 383, modestr = "rwxr-x---" },
  }
  local stat = function(p) return stats[p] end
  T.eq(ST.unreadable_dir("/mnt/usb/lookout", "lookout", pw, gr, stat), "/mnt/usb")
  T.eq(ST.unreadable_dir("/mnt/usb/lookout", "root", pw, gr, stat), nil)
  stats["/mnt/usb"].modestr = "rwx-----x"
  T.eq(ST.unreadable_dir("/mnt/usb/lookout", "lookout", pw, gr, stat), nil, "chmod a+x allows traverse")
  -- supplementary group access counts too
  stats["/mnt/usb"].modestr = "rwxr-x---"
  T.eq(ST.unreadable_dir("/mnt/usb/lookout", "lookout", pw, gr .. "usb:x:1000:lookout\n", stat), nil)
  -- health raises storage_perms and setup data_dir refuses when a parent dir blocks the web user
  local tmp = T.tmpdir()
  local parent, data = tmp .. "/usb", tmp .. "/usb/lookout"
  os.execute("chmod 0755 " .. tmp .. " && mkdir -p " .. data .. " " .. tmp .. "/run && chmod 0700 " .. parent)
  local real_passwd = T.readf("/etc/passwd") or ""
  if real_passwd:find("\nnobody:", 1, true) then
    ST.setup({ data_dir = data, run_dir = tmp .. "/run", storage_mode = "flash", server_user = "nobody" })
    local h = ST.health()
    T.eq(h[1] and h[1].id, "storage_perms"); T.eq(h[1] and h[1].level, "error")
    T.match(h[1] and h[1].fix or "", "chmod a%+x " .. parent:gsub("%-", "%%-"))
    local SETUP = require "lookout.setup"
    local j1 = { id = "t1", status = "running", steps = { { id = "data_dir", status = "pending" } } }
    SETUP.run_job(j1, { draft = { storage = { data_dir = data } }, web_user = "nobody", cfg = {} })
    T.eq(j1.steps[1].status, "failed"); T.match(j1.steps[1].detail, "chmod a%+x " .. parent:gsub("%-", "%%-"))
    os.execute("chmod 0711 " .. parent .. " && chmod 0755 " .. data)
    T.same(ST.health(), {})
    local j2 = { id = "t2", status = "running", steps = { { id = "data_dir", status = "pending" } } }
    SETUP.run_job(j2, { draft = { storage = { data_dir = data } }, web_user = "nobody", cfg = {} })
    T.eq(j2.steps[1].status, "ok")
  end
  os.execute("rm -rf " .. tmp)
end)

T.test("store: ram mode keeps history in the run dir and snapshots to the data dir", function()
  local ST = require "lookout.store"
  local tmp = T.tmpdir()
  local ok, err = pcall(function()
    fake_mounts("overlayfs:/overlay / overlay rw 0 0\n", function()
      local cfg = { data_dir = tmp .. "/flash", run_dir = tmp .. "/run", storage_mode = "ram", ram_snapshot_hours = 1 }
      ST.setup(cfg)
      T.eq(cfg.data_dir, tmp .. "/run/data"); T.eq(cfg.snapshot_dir, tmp .. "/flash")
      T.eq(sys.acct_root, tmp .. "/flash", "only snapshots count as flash writes")
      T.writef(tmp .. "/run/data/hist.json", "[1]")
      T.eq(ST.snapshot(1000), false, "first call starts the clock")
      T.eq(ST.snapshot(2000), false)
      T.eq(ST.snapshot(4700), true)
      T.ok(sys.exists(tmp .. "/flash/snapshot.tar.gz"))
      -- a reboot: RAM is empty, the snapshot is unpacked
      os.execute("rm -rf " .. tmp .. "/run/data")
      ST.setup({ data_dir = tmp .. "/flash", run_dir = tmp .. "/run", storage_mode = "ram" })
      T.eq(T.readf(tmp .. "/run/data/hist.json"), "[1]")
    end)
  end)
  sys.acct_root = nil
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

------------------------------------------------------------------ geo: seek-based lookup
-- a geo.bin in the LKGEO1 layout (dev/build-geodb.py), built here from random ranges, checked
-- against a linear search for many addresses
local function R32() return math.random(0, 65535) * 65536 + math.random(0, 65535) end
local function be(n, w) local t = {}; for i = w, 1, -1 do t[i] = string.char(n % 256); n = math.floor(n / 256) end; return table.concat(t) end
T.test("geo: seek + page cache answers like a full scan; home country from the WAN address", function()
  local tmp = T.tmpdir()
  math.randomseed(8)
  local ccs = { "IN", "US", "DE", "SG", "JP" }
  local orgs = { "", "Google", "Meta", "Akamai" }
  local secs = {}
  for k = 1, 4 do
    local n = k <= 2 and 3000 or 1500
    local starts, used = {}, {}
    while #starts < n do
      local hi = R32()
      local lo = k > 2 and R32() or 0
      local key = hi .. ":" .. lo
      if not used[key] then used[key] = true; starts[#starts + 1] = { hi, lo } end
    end
    table.sort(starts, function(a, b) return a[1] < b[1] or (a[1] == b[1] and a[2] < b[2]) end)
    for _, s in ipairs(starts) do s[3] = math.random(0, k % 2 == 1 and #ccs - 1 or #orgs - 1) end
    secs[k] = starts
  end
  local out = { "LKGEO1\n", be(#ccs, 2) }
  for _, c in ipairs(ccs) do out[#out + 1] = c end
  out[#out + 1] = be(#orgs, 2)
  for _, o in ipairs(orgs) do out[#out + 1] = string.char(#o) .. o end
  for k = 1, 4 do
    local s = secs[k]
    out[#out + 1] = be(#s, 4)
    for _, x in ipairs(s) do out[#out + 1] = be(x[1], 4) .. (k > 2 and be(x[2], 4) or "") end
    for _, x in ipairs(s) do out[#out + 1] = string.char(x[3]) end
  end
  T.writef(tmp .. "/geo.bin", table.concat(out))
  local function ref(k, hi, lo)
    local v = 0
    for _, x in ipairs(secs[k]) do
      if x[1] < hi or (x[1] == hi and x[2] <= lo) then v = x[3] else break end
    end
    return v
  end
  local GEO = require "lookout.analytics.geo"
  local I = require "lookout.analytics.insights"
  local saved = { I.INS, I.q }
  I.INS, I.q = I.INS or {}, I.q or {}
  local L = { cfg = { data_dir = tmp, base = tmp } }
  GEO.init(L)
  local PAGES = GEO.PAGES
  GEO.PAGES = 3   -- force page cache evictions
  GEO.geoinit()
  T.ok(I.q.geo ~= nil, "opened"); T.eq(I.q.geo.path, tmp .. "/geo.bin")
  local bad = 0
  for i = 1, 400 do
    local v = R32()
    local ip = string.format("%d.%d.%d.%d", math.floor(v / 16777216), math.floor(v / 65536) % 256, math.floor(v / 256) % 256, v % 256)
    local cc, og = GEO.where(ip)
    if cc ~= ccs[ref(1, v, 0) + 1] or og ~= orgs[ref(2, v, 0) + 1] then bad = bad + 1 end
  end
  for i = 1, 200 do
    local h = {}
    for j = 1, 8 do h[j] = string.format("%04x", math.random(0, 65535)) end
    local hi = tonumber(h[1], 16) * 65536 + tonumber(h[2], 16)
    local lo = tonumber(h[3], 16) * 65536 + tonumber(h[4], 16)
    local cc, og = GEO.where(table.concat(h, ":"))
    if cc ~= ccs[ref(3, hi, lo) + 1] or og ~= orgs[ref(4, hi, lo) + 1] then bad = bad + 1 end
  end
  T.eq(bad, 0, "lookups that differ from a full scan")
  T.ok(I.q.geo.npages <= 3, "page cache bounded")
  -- every exact range start answers its own value
  local x = secs[1][1500]
  local ip = string.format("%d.%d.%d.%d", math.floor(x[1] / 16777216), math.floor(x[1] / 65536) % 256, math.floor(x[1] / 256) % 256, x[1] % 256)
  T.eq((GEO.where(ip)), ccs[x[3] + 1])
  -- the cache holds one packed number per address: a cached answer is the full answer
  local want_og = orgs[ref(2, x[1], 0) + 1]
  T.eq(type(I.q.geo.cache[ip]), "number", "packed")
  local cc2, og2 = GEO.where(ip)
  T.eq(cc2, ccs[x[3] + 1], "cached country"); T.eq(og2, want_og, "cached owner")
  -- home: a CGNAT WAN address is skipped; config wins
  -- (the first range that starts on a public address: 0/8, private, CGNAT and multicast never are)
  local ISP = require "lookout.isp"
  local pip, want
  for _, r in ipairs(secs[1]) do
    local s = string.format("%d.%d.%d.%d", math.floor(r[1] / 16777216), math.floor(r[1] / 65536) % 256, math.floor(r[1] / 256) % 256, r[1] % 256)
    if ISP.public4(s) and ccs[r[3] + 1] ~= "--" then pip, want = s, ccs[r[3] + 1]; break end
  end
  T.ok(pip, "a public range in the table")
  T.eq(GEO.sethome({ ip4 = pip }), want); T.eq(L.home_cc, want)
  L.home_cc = nil
  T.eq(GEO.sethome({ ip4 = "100.64.1.2" }), nil, "CGNAT: unknown")
  L.cfg.home_cc = "NP"; T.eq(GEO.sethome({ ip4 = pip }), "NP"); L.cfg.home_cc = nil
  GEO.PAGES = PAGES
  pcall(I.q.geo.f.close, I.q.geo.f); I.q.geo = nil
  I.INS, I.q = saved[1], saved[2]
  os.execute("rm -rf " .. tmp)
end)

T.test("geo: path finds geo.bin next to the program when the data dir has none and no snapshot dir is set", function()
  local tmp = T.tmpdir()
  os.execute("mkdir -p " .. tmp .. "/base " .. tmp .. "/data")
  T.writef(tmp .. "/base/geo.bin", "x")
  local GEO = require "lookout.analytics.geo"
  T.eq(GEO.path({ data_dir = tmp .. "/data", base = tmp .. "/base" }), tmp .. "/base/geo.bin")   -- the Airtel tarball layout
  T.writef(tmp .. "/data/geo.bin", "y")
  T.eq(GEO.path({ data_dir = tmp .. "/data", base = tmp .. "/base" }), tmp .. "/data/geo.bin")   -- `lookout geo update` wins
  os.execute("rm -rf " .. tmp)
end)

T.test("USB: a rolling year fits in 35 live summaries and paged daily files, with no sync", function()
  local ST = require "lookout.store"
  local I = require "lookout.analytics.insights"
  local archive = require "lookout.ins_archive"
  local Days = require "lookout.analytics.days"
  local tmp = T.tmpdir()
  local cfg = { data_dir = tmp .. "/usb/data", run_dir = tmp .. "/run", storage_mode = "usb", history_days = 365, insights_days = 365 }
  sys.setup({}); sys.mkdir(cfg.data_dir, cfg.run_dir)
  local mounted = "/dev/sda1 " .. tmp .. "/usb ext4 rw 0 0\n"
  local L = { cfg = cfg, P = {} }
  local t = sys.time()
  local function date(n) return ST.first_day(t, n + 1) end
  local dir = cfg.data_dir .. archive.DIR
  fake_mounts(mounted, function()
    ST.setup(cfg); Days.init(L); I.init(L)
    for i = 365, 0, -1 do
      local day = date(i)
      I.INS.days[day] = { rx = i, geo = { v = 2, dg = { a = {}, b = {} } }, dev = { a = {}, b = {} } }
      T.ok(sys.writef(Days.DIR .. "/" .. day .. ".json", "{}"))
    end
    I.INS.out = { { t - 360 * 86400, t - 360 * 86400 + 80, "drop" } }
    I.save(t, false, true); Days.prune()
    T.eq(#Days.list(), 365); T.eq(#sys.ls(dir), 364)
    local hot = sys.loadjson(cfg.run_dir .. "/ins.json")
    T.ok(hot.days[date(34)]); T.eq(hot.days[date(35)], nil)
    T.eq(sys.loadjson(cfg.data_dir .. "/ins.json").days[date(35)], nil)
    local cursor, count, outages = date(370), 0, 0
    repeat
      local page = archive.page(cfg.data_dir, cursor, 365)
      local n = 0
      for k in pairs(page.days) do T.ok(k >= cursor and k >= date(364)); n = n + 1 end
      T.ok(n > 0 and n <= 31)
      cursor, count, outages = page.next, count + n, outages + #page.out
    until not cursor
    T.eq(count, 364); T.eq(outages, 1)
    I.init(L)
    T.ok(I.erase("a", require("lookout.analytics.privacy").day))
    local old = sys.loadjson(dir .. "/" .. date(364) .. ".json").day
    T.eq(old.rx, 364); T.eq(old.dev.a, nil); T.eq(old.geo.dg.a, nil); T.ok(old.dev.b)
  end)
  fake_mounts("", function()
    T.eq(ST.check(t), "lost"); T.eq(ST.days(), 7)
    I.save(t, false, true)
    T.eq(#Days.list(), 1, "the USB file list must not leak into the temporary store")
    T.eq(sys.stat(dir), nil, "no archive in the temporary RAM store")
  end)
  fake_mounts(mounted, function()
    T.eq(ST.check(t), "back"); T.eq(ST.days(), 365)
    T.eq(#Days.list(), 365, "reconnected drive is visible immediately")
    cfg.insights_days = 90
    I.save(t, false, true)
    T.eq(#sys.ls(dir), 89); T.ok(sys.exists(dir .. "/" .. date(89) .. ".json"))
    cfg.insights_days = 35; I.init(L); I.save(t, false, true)
    T.eq(#sys.ls(dir), 0)
  end)
  sys.setup({}); ST.setup({ data_dir = tmp .. "/data", run_dir = tmp .. "/run", storage_mode = "flash" })
  sys.exec("rm -rf " .. tmp)
end)
