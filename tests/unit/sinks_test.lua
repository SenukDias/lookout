-- Phase 11, cloud-sync sinks (plan 17.5-17.7, docs/cloud-sync.md): SHA-256/HMAC, privacy levels (no
-- MAC, IP, name or domain leaves at "totals"), the queue's per-sink cursors, outbox limits, ring
-- overflow and backoff, the sinks config and the turso.env migration (proved byte-identical on
-- the Airtel golden run), /metrics, and, against local stand-ins that dev/test.sh starts
-- (dev/libsql-standin.py, dev/webhook-receiver.py), the libSQL and webhook senders end to end.
-- No real database or endpoint is ever contacted.
local T = ...
local REPO = T.ROOT
package.path = REPO .. "/router/lib/?.lua;" .. REPO .. "/tests/lib/?.lua;" .. package.path
local sys = require "lookout.sys"
sys.setup({})
local json = sys.json
local SHA = require "lookout.sync.sha256"
local LV = require "lookout.sync.levels"
local SK = require "lookout.sync.sinks"
local LIB = require "lookout.sync.sink_libsql"
local HOOK = require "lookout.sync.sink_webhook"
local MET = require "lookout.sync.metrics"
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local MACP = "%x%x:%x%x:%x%x:%x%x:%x%x:%x%x"
local MAC1, MAC2 = "aa:bb:cc:dd:ee:01", "aa:bb:cc:dd:ee:09"

------------------------------------------------------------------ helpers
local function base(conf, opts)
  opts = opts or {}
  local d = T.tmpdir()
  os.execute("mkdir -p " .. q(d .. "/data") .. " " .. q(d .. "/run"))
  T.writef(d .. "/lookout.conf", ("config lookout 'main'\n\toption profile 'generic'\n\toption run_dir '%s/run'\n\toption data_dir '%s/data'\n\toption router_id 't1'\n%s"):format(d, d, conf or ""))
  if opts.scripts then os.execute("cp " .. q(REPO .. "/router/turso-send.sh") .. " " .. q(d .. "/") .. " && chmod 755 " .. q(d .. "/turso-send.sh")) end
  local cfg = { base = d, data_dir = d .. "/data", run_dir = d .. "/run", router_id = "t1", send_every = 3600, per_device_domains = opts.perdom }
  return d, cfg
end
local function sinkconf(id, o)
  local l = { "config sink '" .. id .. "'" }
  for _, k in ipairs({ "type", "enabled", "url", "token_file", "level", "interval", "header" }) do
    if o[k] ~= nil then l[#l + 1] = "\toption " .. k .. " '" .. tostring(o[k]) .. "'" end
  end
  return table.concat(l, "\n") .. "\n"
end
-- a fresh queue module (module state is per run) with sender commands recorded, not run
local function queue(cfg)
  local Q = dofile(REPO .. "/router/lib/lookout/sync/queue.lua")
  local cmds = {}
  local real = sys.exec
  sys.exec = function(c) if c:find("turso%-send") or c:find("sink%-send") then cmds[#cmds + 1] = c; return 0 end; return real(c) end
  local ok, err = pcall(Q.init, { cfg = cfg, SCRIPTENV = "" })
  sys.exec = real
  assert(ok, err)
  local function run(fn, ...)
    local r = sys.exec
    sys.exec = function(c) if c:find("turso%-send") or c:find("sink%-send") then cmds[#cmds + 1] = c; return 0 end; return r(c) end
    local okr, e = pcall(fn, ...)
    sys.exec = r
    assert(okr, e)
  end
  return Q, cmds, run
end
local function files(dir, pat)
  local l = {}
  for _, f in ipairs(sys.ls(dir)) do if f:match(pat or "%.json$") then l[#l + 1] = f end end
  table.sort(l)
  return l
end

-- one row of every table, with a MAC, a LAN address, a device name and domains in it
local function rows_batch()
  local function r(...) return { n = select("#", ...), ... } end
  return { kind = "rows", ms = 1796488866000, seq = 7, order = { "dns", "router", "flows", "events", "traffic", "devices" },
    tables = {
      dns = { r(100, MAC1, "192.168.7.21", "secret-domain.example", "YouTube"), r(101, MAC1, "192.168.7.21", "tracker.example", nil) },
      router = { r(60, 128000000, 4480000, 30.4, 55.1, 26, 6) },
      flows = { r(100, MAC1, "192.168.7.21", "dest.example", "tcp", 443, 52300) },
      events = { r(100, MAC1, "join", "Kitchen-iPad joined (" .. MAC1 .. ")"),
                 r(101, "router", "wan", "Internet dropped; gateway 192.168.7.1 " .. MAC2 .. " fe80::1 2001:db8::7 at 14:02:33") },
      traffic = { r(100, MAC1, 10, 20, -50), r(160, MAC1, 11, 21, nil) },
      devices = { r(MAC1, "Kitchen-iPad", "kitchen-ipad.lan", "192.168.7.21", 1, 2) },
    }, nrows = 9, bytes = 900 }
end
local DAY = { p = { 40, 41 }, pn = { 10, 10 }, pl = { 0, 0 }, i = { 3, 4 }, ia = { 1, 1 }, rx = 81000, tx = 4000,
              dev = { [MAC1] = { h = { 5, 5 }, s = { YouTube = 3600, Netflix = 60 } }, [MAC2] = { h = { 1, 0 }, s = { YouTube = 40 } } },
              geo = { v = 2, c = { US = 100 }, o = { ["Example Org"] = 100 }, dg = { [MAC1] = { c = { US = 100 } } } }, out = { { 1796400000, "drop", "line", 60 } } }
local function days_batch() return { kind = "days", ms = 1796488850000, seq = 8, nrows = 1, bytes = 100, days = { { day = "2026-12-04", j = json.stringify(DAY), ts = "1796488850" } } } end

local LEAKS = { MACP, "Kitchen", "kitchen", "secret%-domain", "tracker%.example", "dest%.example", "192%.168%.", "fe80", "2001:db8", "Example Org" }
local function no_leaks(text, what)
  for _, p in ipairs(LEAKS) do T.ok(not text:find(p), what .. ": nothing matching " .. p .. " leaves at totals") end
end

------------------------------------------------------------------ SHA-256, HMAC
T.test("sha256 / hmac-sha256: standard vectors (FIPS 180-2, RFC 4231)", function()
  T.eq(SHA.hex(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
  T.eq(SHA.hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
  T.eq(SHA.hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"), "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
  T.eq(SHA.hex(string.rep("a", 1000)), "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
  T.eq(SHA.hmac_hex(string.rep("\11", 20), "Hi There"), "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7")
  T.eq(SHA.hmac_hex("Jefe", "what do ya want for nothing?"), "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
  T.eq(SHA.hmac_hex(string.rep("\170", 131), "Test Using Larger Than Block-Size Key - Hash Key First"), "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54")
  T.ok(SHA.equal("abc", "abc") and not SHA.equal("abc", "abd") and not SHA.equal("abc", "ab"), "constant-time compare")
end)

------------------------------------------------------------------ levels
T.test("levels: names, the old 'aggregate' spelling, full needs per-device site lists", function()
  T.eq(LV.norm("aggregate"), "totals"); T.eq(LV.norm("TOTALS"), "totals"); T.eq(LV.norm("devices"), "devices"); T.eq(LV.norm("x"), nil)
  T.ok(LV.allowed("totals", false)); T.ok(LV.allowed("devices", false))
  local ok, why = LV.allowed("full", false); T.ok(not ok); T.match(why, "per%-device site lists")
  T.ok(LV.allowed("full", true))
  T.eq(LV.scrub("gw 10.0.0.1 " .. MAC2 .. " fe80::1 at 14:02:33"), "gw <ip> <mac> <ip> at 14:02:33")
end)

T.test("privacy: at totals no MAC, address, name or domain leaves, in either sink's format", function()
  local d, cfg = base()
  local lib = LIB.new({ id = "x", type = "libsql", url = "https://db.example", token_file = d .. "/t" }, { cfg = cfg, run = cfg.run_dir, data = cfg.data_dir, base = d, scriptenv = "" })
  for _, layout in ipairs({ 1, 2 }) do
    T.writef(lib.layout_file, tostring(layout))
    local sql = lib:serialise(rows_batch(), "totals")
    no_leaks(sql, "libsql rows, layout " .. layout)
    T.match(sql, "INSERT INTO router%(ts,wan_rx,wan_tx,cpu,mem,conns,clients" .. (layout == 2 and ",router" or "") .. "%) VALUES %(60,128000000,4480000,30%.40,55%.10,26,6")
    T.match(sql, "'router','wan','Internet dropped; gateway <ip> <mac> <ip> <ip> at 14:02:33'")
    for _, t in ipairs({ "dns", "flows", "traffic", "devices" }) do T.ok(not sql:find("INSERT INTO " .. t, 1, true), t .. " not sent at totals") end
    local days = lib:serialise(days_batch(), "totals")
    no_leaks(days, "libsql days, layout " .. layout)
    local j = json.parse(json.parse(days).requests[2].stmt.args[3].value)
    T.eq(j.rx, 81000); T.same(j.apps, { YouTube = 3640, Netflix = 60 }); T.eq(j.dev, nil); T.eq(j.geo, nil); T.eq(#j.out, 1)
  end
  local body = HOOK.body(rows_batch(), "totals", "t1", 7, 1)
  no_leaks(body, "webhook rows")
  local b = json.parse(body)
  T.eq(b.level, "totals"); T.eq(b.router_id, "t1"); T.eq(b.seq, 7)
  T.same(b.tables.router.cols, { "ts", "wan_rx", "wan_tx", "cpu", "mem", "conns", "clients" })
  T.eq(#b.tables.events.rows, 1, "router events only")
  T.eq(b.tables.dns, nil); T.eq(b.tables.devices, nil); T.eq(b.tables.traffic, nil); T.eq(b.tables.flows, nil)
  no_leaks(HOOK.body(days_batch(), "totals", "t1", 8, 1), "webhook days")
  -- every value the preview would show at totals, too
  T.writef(cfg.run_dir .. "/sync.json", json.stringify({ t = 1, since = 0, sample = {
    dns = { { n = 5, v = { 100, MAC1, "192.168.7.21", "secret-domain.example", "YouTube" } } },
    events = { { n = 4, v = { 100, MAC1, "join", "Kitchen-iPad joined" } } },
    devices = { { n = 6, v = { MAC1, "Kitchen-iPad", "kitchen-ipad.lan", "192.168.7.21", 1, 2 } } } } }))
  local p = require("lookout.sync.admin").preview(cfg, { type = "webhook", level = "totals" })
  no_leaks(json.stringify(p.tables), "preview tables"); no_leaks(p.body_sample, "preview body")
  T.eq(p.tables.dns.note, "Not sent at this level"); T.same(p.tables.dns.removed_cols, { "app", "domain", "ip", "mac", "ts" })
end)

T.test("privacy: devices adds devices, traffic and device events, never domains or destinations; full sends everything", function()
  local d, cfg = base()
  local lib = LIB.new({ id = "x", type = "libsql", url = "https://db.example" }, { cfg = cfg, run = cfg.run_dir, data = cfg.data_dir, base = d, scriptenv = "" })
  local sql = lib:serialise(rows_batch(), "devices")
  T.match(sql, "Kitchen%-iPad"); T.match(sql, MACP); T.match(sql, "INSERT INTO traffic"); T.match(sql, "INSERT INTO devices")
  for _, p in ipairs({ "secret%-domain", "tracker%.example", "dest%.example", "INSERT INTO dns", "INSERT INTO flows" }) do T.ok(not sql:find(p), "devices: no " .. p) end
  local j = json.parse(json.parse(lib:serialise(days_batch(), "devices")).requests[2].stmt.args[3].value)
  T.ok(j.dev and j.dev[MAC1], "per-device day figures"); T.eq(j.geo, nil, "no server locations")
  local full = lib:serialise(rows_batch(), "full")
  T.match(full, "secret%-domain%.example"); T.match(full, "dest%.example")
  T.eq(json.parse(lib:serialise(days_batch(), "full")).requests[2].stmt.args[3].value, json.stringify(DAY), "the day record unchanged at full")
  -- a trailing nil (no app, no signal) stays a column in the webhook's rows
  local hb = HOOK.body(rows_batch(), "full", "t1", 1, 1)
  T.match(hb, '%[101,"' .. MAC1 .. '","192%.168%.7%.21","tracker%.example",null%]')
  T.match(hb, '%[160,"' .. MAC1 .. '",11,21,null%]')
end)

------------------------------------------------------------------ sinks config, migration
T.test("sinks: turso.env stands for sink 'turso' (full, hourly) until migrated; migrate writes it once", function()
  local d, cfg = base()
  T.writef(d .. "/data/turso.env", "TURSO_URL=https://fixture.invalid\nTURSO_TOKEN=fixture-not-a-token\n")
  local l = SK.list(cfg)
  T.eq(#l, 1); T.eq(l[1].id, "turso"); T.ok(l[1].legacy); T.eq(l[1].level, "full"); T.eq(l[1].interval, 3600)
  T.eq(SK.read_token(l[1]), "fixture-not-a-token")
  local dry = SK.migrate(cfg, { dry = true })
  T.eq(T.readf(d .. "/lookout.conf"):find("config sink", 1, true), nil, "dry run writes nothing")
  T.match(dry.text, "option level 'full'")
  local r = SK.migrate(cfg)
  T.ok(r.done); T.eq(r.where, "file")
  local conf = T.readf(d .. "/lookout.conf")
  T.match(conf, "config sink 'turso'\n\toption id 'turso'\n\toption label 'Turso'\n\toption type 'libsql'\n\toption enabled '1'\n\toption url 'https://fixture.invalid'\n\toption token_file '" .. d:gsub("%p", "%%%0") .. "/data/turso.env'\n\toption level 'full'\n\toption interval '3600'\n\toption migrated_from 'turso.env'\n$")
  T.match(conf, "^config lookout 'main'", "the rest of the file is kept")
  l = SK.list(cfg)
  T.eq(#l, 1); T.ok(not l[1].legacy); T.eq(l[1].src, "file"); T.eq(l[1].level, "full"); T.eq(l[1].label, "Turso")
  T.ok(SK.migrate(cfg).already, "a second run changes nothing")
  T.eq(T.readf(d .. "/lookout.conf"), conf)
end)

T.test("sinks: check() refuses bad ids, plain http to the internet, full without site lists", function()
  local _, cfg = base()
  T.ok(not SK.check({ id = "a-b", type = "libsql", url = "https://x.example" }, cfg, true), "UCI names have no hyphen")
  T.ok(not SK.check({ id = "a", type = "libsql", url = "http://db.example.com" }, cfg, true), "plain http to a public host")
  T.ok(SK.check({ id = "a", type = "libsql", url = "http://192.168.1.5:8080" }, cfg, true), "plain http on the LAN")
  T.ok(SK.check({ id = "a", type = "libsql", url = "http://sqld.lan:8080" }, cfg, true))
  T.ok(not SK.check({ id = "a", type = "webhook", url = "https://x.example/h'; rm -rf /" }, cfg, true), "quotes in the URL")
  T.ok(not SK.check({ id = "a", type = "webhook", url = "https://x.example", level = "full" }, cfg, false))
  T.ok(SK.check({ id = "a", type = "webhook", url = "https://x.example", level = "full" }, cfg, true))
  T.ok(not SK.check({ id = "a", type = "webhook", url = "https://x.example", header = "Host: evil" }, cfg, true))
  local m = SK.check({ id = "m", type = "metrics", level = "full" }, cfg, true)
  T.eq(m.level, "totals", "/metrics is totals only")
  -- a label names it on the page and in `lookout sync`; one by kind when none is given
  T.eq(m.label, "Prometheus metrics")
  T.eq(SK.check({ id = "a", type = "libsql", url = "libsql://x.turso.io" }, cfg, true).label, "Turso")
  T.eq(SK.check({ id = "a", type = "libsql", url = "https://sqld.example" }, cfg, true).label, "Database")
  T.eq(SK.check({ id = "a", type = "webhook", url = "https://x.example", label = "  Home webhook " }, cfg, true).label, "Home webhook")
  local okq, whyq = SK.check({ id = "a", type = "webhook", url = "https://x.example", label = "it's" }, cfg, true)
  T.ok(not okq); T.match(whyq, "without quotes")
end)

------------------------------------------------------------------ queue
T.test("queue: per-sink cursors; a full outbox holds one sink back without blocking the other", function()
  local d, cfg = base(sinkconf("one", { type = "libsql", enabled = 1, url = "https://a.example", token_file = "/dev/null", level = "full" }) ..
                      sinkconf("two", { type = "webhook", enabled = 1, url = "https://b.example", token_file = "/dev/null", level = "totals", interval = 300 }))
  local Q, cmds, run = queue(cfg)
  T.ok(Q.SYNC); T.eq(#Q.SINKS, 2)
  T.eq(Q.SINKS[1].outbox, d .. "/run/q-one"); T.eq(Q.SINKS[2].outbox, d .. "/run/q-two")
  Q.uprow("router", 60, 1, 2, 3, 4, 5, 6); Q.uprow("dns", 61, MAC1, "192.168.7.21", "secret-domain.example", "Web")
  run(Q.spill)
  T.eq(#files(d .. "/run/q-one"), 1); T.eq(#files(d .. "/run/q-two"), 1)
  T.match(T.readf(d .. "/run/q-one/" .. files(d .. "/run/q-one")[1]), "secret%-domain")
  T.ok(not T.readf(d .. "/run/q-two/" .. files(d .. "/run/q-two")[1]):find("secret%-domain"), "the totals sink got no dns row")
  -- sink one delivered; sink two's outbox is "full" (cap 1 byte): it holds, sink one keeps taking
  for _, f in ipairs(files(d .. "/run/q-one")) do os.remove(d .. "/run/q-one/" .. f) end
  Q.OUTBOX_CAP = 1
  Q.uprow("router", 120, 1, 2, 3, 4, 5, 6); run(Q.spill)
  T.eq(#files(d .. "/run/q-one"), 1); T.eq(#files(d .. "/run/q-two"), 1)
  local st = Q.status()
  T.ok(st[2].held); T.eq(st[2].queued_rows, 1); T.eq(st[1].queued_rows, 0)
  -- it drains: the next tick catches it up from its cursor
  for _, f in ipairs(files(d .. "/run/q-two")) do os.remove(d .. "/run/q-two/" .. f) end
  Q.OUTBOX_CAP = 16e6
  run(Q.tick, sys.now())
  T.eq(#files(d .. "/run/q-two"), 1); T.eq(Q.status()[2].queued_rows, 0)
  T.eq(#cmds, 0, "no sender started before its interval")
  run(Q.tick, sys.now() + 301)
  T.eq(#cmds, 1); T.match(cmds[1], "lua " .. d:gsub("%p", "%%%0") .. "/sink%-send%.lua 'two'")
  run(Q.tick, sys.now() + 3601)
  T.eq(#cmds, 3, "both due after an hour")
  T.match(cmds[2], "turso%-send%.sh '" .. d:gsub("%p", "%%%0") .. "/run/q%-one' '/dev/null' 'https://a%.example' 'one' '")
end)

T.test("queue: the ring is capped at queue_mb; a held sink counts dropped rows; sync_backlog appears", function()
  local d, cfg = base("config sync 'sync'\n\toption queue_mb '1'\n" ..
    sinkconf("one", { type = "webhook", enabled = 1, url = "https://a.example", level = "devices" }))
  local Q, _, run = queue(cfg)
  Q.OUTBOX_CAP = 1
  -- the first batch is taken (outbox empty), later ones wait in the ring
  local big = string.rep("x", 600)   -- 1200 rows a spill: about 0.7 MB
  for i = 1, 1200 do Q.uprow("events", i, MAC1, "join", big) end
  run(Q.spill)
  for i = 1, 1200 do Q.uprow("events", i, MAC1, "join", big) end
  run(Q.spill)
  T.eq(#Q.health(), 0)
  for i = 1, 1200 do Q.uprow("events", i, MAC1, "join", big) end
  run(Q.spill)
  local st = Q.status()[1]
  T.ok(st.dropped >= 1200, "rows dropped: " .. tostring(st.dropped))
  local h = Q.health()
  T.eq(h[1].id, "sync_backlog"); T.eq(h[1].level, "warn")
end)

T.test("queue: failures are retried with backoff, 1 min doubling to 1 h, with jitter", function()
  local Q = dofile(REPO .. "/router/lib/lookout/sync/queue.lua")
  for _ = 1, 50 do
    local b1, b2, b7 = Q.backoff(1), Q.backoff(2), Q.backoff(9)
    T.ok(b1 >= 48 and b1 <= 72, "1st: " .. b1); T.ok(b2 >= 96 and b2 <= 144, "2nd: " .. b2); T.ok(b7 >= 2880 and b7 <= 4320, "capped: " .. b7)
  end
  local d, cfg = base(sinkconf("one", { type = "webhook", enabled = 1, url = "https://a.example" }))
  local Q2, cmds, run = queue(cfg)
  Q2.uprow("router", 60, 1, 2, 3, 4, 5, 6); run(Q2.spill)
  local t0 = sys.now()
  T.writef(d .. "/run/sent-one.err", string.format("%d HTTP 503", sys.time()))
  run(Q2.tick, t0)
  local s = Q2.status()[1]
  T.eq(s.fails, 1); T.ok(s.next_retry and s.next_retry >= t0 + 47 and s.next_retry <= t0 + 73, "retry in about a minute")
  run(Q2.tick, t0 + 30); T.eq(#cmds, 0, "not yet")
  run(Q2.tick, t0 + 80); T.eq(#cmds, 1, "retried")
  T.writef(d .. "/run/sent-one.err", string.format("%d HTTP 503", sys.time() + 1))
  run(Q2.tick, t0 + 81); T.eq(Q2.status()[1].fails, 2)
  T.writef(d .. "/run/sent-one.ok", tostring(sys.time() + 5))
  run(Q2.tick, t0 + 82); T.eq(Q2.status()[1].fails, 0); T.eq(Q2.status()[1].next_retry, nil)
end)

T.test("queue: without sinks rows are only observed (estimate, preview); one-shot observes nothing", function()
  local d, cfg = base()
  local Q, _, run = queue(cfg)
  T.ok(not Q.SYNC); T.ok(Q.OBS)
  Q.uprow("router", 60, 1, 2, 3, 4, 5, 6); Q.uprow("events", 61, "router", "wan", "down")
  T.eq(Q.pending(), 0)
  run(Q.write_status, sys.now(), true)
  local sj = json.parse(T.readf(d .. "/run/sync.json"))
  T.eq(sj.stats.router.rows, 1); T.eq(sj.stats.events_router.rows, 1); T.eq(#sj.sample.router, 1)
  local e = require("lookout.sync.admin").estimate(cfg, { type = "libsql", level = "devices" })
  T.eq(e.basis, "estimated"); T.ok(e.levels.totals.mb_day < e.levels.devices.mb_day and e.levels.devices.mb_day < e.levels.full.mb_day)
  cfg.oneshot = true
  local Q1 = queue(cfg)
  T.ok(not Q1.OBS)
end)

------------------------------------------------------------------ the migration keeps sending the same rows
local G = require "golden"
local function golden_run(setup)
  local golden = G.load(REPO .. "/tests/golden/airtel/loop")
  local r = G.run("native", "loop", T.fixture("airtel"), { setup = setup })
  T.eq(r.stderr, "", "stderr")
  local snap = G.snapshot(r)
  require("golden2").split(snap, r)
  snap["base/lookout.conf"] = nil   -- the input of this run, not something it wrote
  G.cleanup(r)
  return golden, snap
end
local NORM = { { "NETDASH_BLOCK", "LOOKOUT_BLOCK" }, { "exec %$BASE/([%w%-]+)%.sh", "exec LOOKOUT_RUN=$RUN $BASE/%1.sh" } }   -- rename-shim: golden_test.lua's NORM

T.test("libsql: the status files read are the ones turso-send.sh writes for that command line", function()
  local d, cfg = base()
  local ctx = { cfg = cfg, run = cfg.run_dir, data = cfg.data_dir, base = d, scriptenv = "" }
  -- Settings saves the token in its own file: the sender gets arguments and writes sent-turso.*
  local o = LIB.new({ id = "turso", type = "libsql", url = "https://fixture.invalid", token_file = d .. "/data/sink-turso.token" }, ctx)
  T.eq(o.plain_cmd, false); T.match(o:command(), "'turso' ")
  T.eq(o.status_ok, d .. "/run/sent-turso.ok"); T.eq(o.status_err, d .. "/run/sent-turso.err"); T.eq(o.lock, d .. "/run/send-turso.lock")
  T.eq(o.outbox, d .. "/run/q"); T.eq(o.layout_file, d .. "/data/turso.layout")
  -- turso.env with its own URL: the no-argument form and the old paths
  T.writef(d .. "/data/turso.env", "TURSO_URL=https://fixture.invalid\nTURSO_TOKEN=fixture-not-a-token\n")
  local p = LIB.new({ id = "turso", type = "libsql", url = "https://fixture.invalid", token_file = d .. "/data/turso.env" }, ctx)
  T.ok(p.plain_cmd); T.eq(p.status_ok, d .. "/run/sent.ok"); T.eq(p.status_err, d .. "/run/sent.err"); T.eq(p.lock, d .. "/run/send.lock")
  -- any other id
  local n = LIB.new({ id = "own", type = "libsql", url = "https://fixture.invalid", token_file = d .. "/data/sink-own.token" }, ctx)
  T.eq(n.status_ok, d .. "/run/sent-own.ok"); T.eq(n.outbox, d .. "/run/q-own")
end)

T.test("migration: Airtel's batches and upload command are byte-identical after turso.env moves to lookout.conf", function()
  local conf
  local golden, snap = golden_run(function(b)
    T.writef(b .. "/lookout.conf", "")
    local ok, r = pcall(SK.migrate, { base = b, data_dir = b .. "/data", run_dir = b .. "/../run", send_every = 3600 })
    assert(ok and r and r.done, "migrate: " .. tostring(r))
    conf = T.readf(b .. "/lookout.conf")
  end)
  T.match(conf, "config sink 'turso'"); T.match(conf, "option level 'full'")
  local qn = 0
  for k, v in pairs(golden) do
    if k:match("^run/q/") then qn = qn + 1; T.eq(snap[k], v, k .. " byte-identical") end
  end
  T.eq(qn, 2, "the golden run has an hourly batch and a day batch")
  -- the one expected change: lookout.conf now sits in the base dir, so the collector's own
  -- disk-use figure (state.router.self.data_bytes, v1 nd.data_kb) can grow by a block
  local function nokb(t) local o = {}; for k, v in pairs(t) do o[k] = v:gsub('"data_kb":%d+', '"data_kb":N'):gsub('"data_bytes":%d+', '"data_bytes":N') end; return o end
  local d = G.diff(nokb(golden), nokb(snap), NORM)
  if #d > 0 then error(#d .. " difference(s) from golden airtel/loop:\n  " .. table.concat(d, "\n  "), 0) end
end)

T.test("migration: with the token in its own file the batches are still byte-identical (only the command line differs)", function()
  local golden, snap = golden_run(function(b)
    T.writef(b .. "/data/sink-turso.token", "fixture-not-a-token\n")
    T.writef(b .. "/lookout.conf", sinkconf("turso", { type = "libsql", enabled = 1, url = "https://fixture.invalid", token_file = b .. "/data/sink-turso.token", level = "full" }))
  end)
  for k, v in pairs(golden) do if k:match("^run/q/") then T.eq(snap[k], v, k .. " byte-identical") end end
  T.match(snap["exec.log"], "turso%-send%.sh '%$RUN/q' '%$BASE/data/sink%-turso%.token' 'https://fixture%.invalid' 'turso' '%$BASE/data/turso%.layout'")
end)

------------------------------------------------------------------ /metrics
T.test("metrics: Prometheus text, totals only (no MAC, address, SSID, name or domain)", function()
  local st = json.parse(T.readf(REPO .. "/tests/golden/airtel-v2/loop/run/state.json"))
  local txt = MET.render(st, { sinks = { { id = "turso", type = "libsql", queued_rows = 3, queued_batches = 1, dropped = 0, last_ok = 1796485000 } } },
                         { router_id = "airtel", version = "0.9.0", now = st.ts + 5 })
  local names = {}
  for line in txt:gmatch("[^\n]+") do
    if line:sub(1, 1) == "#" then
      local kind, name = line:match("^# (%u+) ([%w_]+) ")
      T.ok(kind == "HELP" or kind == "TYPE", line)
      if kind == "TYPE" then T.eq(names[name], nil, "one TYPE per name: " .. name); names[name] = true end
    else
      T.ok(line:match('^[a-z_%d]+%b{} %-?[%d%.e%+%-]+$') or line:match("^[a-z_%d]+ %-?[%d%.e%+%-]+$"), "sample line: " .. line)
    end
  end
  T.match(txt, "\nlookout_cpu_percent 38\n"); T.match(txt, '\nlookout_latency_milliseconds{target="isp"} 2%.931\n')
  T.match(txt, '\nlookout_clients 6\n'); T.match(txt, '\nlookout_state_age_seconds 5\n')
  T.match(txt, 'lookout_sync_queued_rows{sink="turso",type="libsql"} 3')
  for _, p in ipairs({ MACP, "192%.168%.", "100%.64%.", "ExampleNet", "Laptop", "github", "%.lan" }) do T.ok(not txt:find(p), "nothing matching " .. p) end
end)

local function api(b, env)
  local e = { "LOOKOUT_BASE=" .. b, "REQUEST_METHOD=GET" }
  for k, v in pairs(env) do e[#e + 1] = k .. "=" .. q(v) end
  return T.sh("env -i PATH=$PATH " .. table.concat(e, " ") .. " lua " .. REPO .. "/router/api.lua 2>&1")
end

T.test("metrics: GET op=metrics needs the metrics sink's bearer token; 404 without the sink", function()
  local d = base(sinkconf("prom", { type = "metrics", enabled = 1 }) .. "\toption token_file '" .. "/TOKEN'\n")
  local conf = T.readf(d .. "/lookout.conf"):gsub("/TOKEN", d .. "/data/metrics.token")
  T.writef(d .. "/lookout.conf", conf)
  T.writef(d .. "/data/metrics.token", "m3trics\n"); T.writef(d .. "/data/key", "k3y\n")
  T.writef(d .. "/run/state.json", T.readf(REPO .. "/tests/golden/airtel-v2/loop/run/state.json"))
  local ok = api(d, { QUERY_STRING = "op=metrics", HTTP_AUTHORIZATION = "Bearer m3trics" })
  T.match(ok, "^Status: 200 OK\r\nContent%-Type: text/plain; version=0%.0%.4")
  T.match(ok, "\nlookout_up 1\n")
  T.match(api(d, { QUERY_STRING = "op=metrics", HTTP_AUTHORIZATION = "Bearer nope" }), "^Status: 401")
  T.match(api(d, { QUERY_STRING = "op=metrics", HTTP_COOKIE = "lookout_key=k3y" }), "^Status: 401", "the dashboard cookie is not enough")
  local d2 = base(); T.writef(d2 .. "/data/key", "k3y\n")
  T.match(api(d2, { QUERY_STRING = "op=metrics", HTTP_AUTHORIZATION = "Bearer m3trics" }), "^Status: 404")
end)

T.test("api: op=sync lists sinks without secrets; sync_preview / sync_estimate answer", function()
  local d = base(sinkconf("hook", { type = "webhook", enabled = 1, url = "https://h.example/in", level = "devices", header = "Authorization: Bearer zzz-secret" }))
  local conf = T.readf(d .. "/lookout.conf") .. "\toption token_file '" .. d .. "/data/hook.secret'\n"
  T.writef(d .. "/lookout.conf", conf); T.writef(d .. "/data/hook.secret", "s3cret-value\n"); T.writef(d .. "/data/key", "k3y\n")
  local out = api(d, { QUERY_STRING = "op=sync", HTTP_COOKIE = "lookout_key=k3y" })
  T.match(out, "^Status: 200")
  T.ok(not out:find("s3cret", 1, true) and not out:find("zzz%-secret"), "no secret in the answer")
  local v = json.parse(out:match("\r\n\r\n(.*)$"))
  T.eq(v.sinks[1].id, "hook"); T.eq(v.sinks[1].header_name, "Authorization"); T.ok(v.sinks[1].has_token)
  local body = json.stringify({ sink = { id = "hook", level = "totals" } })
  local p = T.sh("printf %s " .. q(body) .. " | env -i PATH=$PATH LOOKOUT_BASE=" .. q(d) .. " REQUEST_METHOD=POST CONTENT_TYPE=application/json CONTENT_LENGTH=" .. #body ..
                 " QUERY_STRING=op=sync_preview HTTP_COOKIE=lookout_key=k3y lua " .. REPO .. "/router/api.lua")
  T.match(p, "^Status: 200"); T.match(p, '"level":"totals"')
end)

------------------------------------------------------------------ against the stand-ins (dev/test.sh)
local HOOKURL = os.getenv("LOOKOUT_WEBHOOK_URL"); if HOOKURL == "" then HOOKURL = nil end
local LIBURL = os.getenv("LOOKOUT_LIBSQL_URL"); if LIBURL == "" then LIBURL = nil end
local function ctl(url, path, body)
  local st, b = sys.http(url .. path, { method = body and "POST" or "GET", headers = { ["Content-Type"] = "application/json" }, body = body })
  assert(st == 200, path .. ": " .. tostring(b)); return b
end

T.test("webhook: signed batches verified by a local receiver; tampering, stale timestamps and 4xx/5xx handled", function()
  if not HOOKURL then T.skip("no webhook receiver (dev/test.sh starts one)") end
  ctl(HOOKURL, "/_reset", "")
  local d, cfg = base()
  local s = { id = "hook", type = "webhook", url = HOOKURL .. "/in", level = "devices", header = "X-Extra: 1" }
  local o = HOOK.new(s, { cfg = cfg, run = cfg.run_dir, data = cfg.data_dir, base = d, scriptenv = "" })
  os.execute("mkdir -p " .. q(o.outbox))
  local body1 = HOOK.body(rows_batch(), "devices", "t1", 7, sys.time())
  T.writef(o.outbox .. "/1.json", body1); T.writef(o.outbox .. "/2d.json", HOOK.body(days_batch(), "devices", "t1", 8, sys.time()))
  local sent, err = HOOK.send_dir(s, "test-secret", o)
  T.eq(sent, 2); T.eq(err, nil); T.eq(#files(o.outbox), 0)
  local log = json.parse(ctl(HOOKURL, "/_log")).received
  T.eq(#log, 2); T.ok(log[1].ok and log[2].ok, "both verified by the receiver"); T.eq(log[1].body, body1)
  T.eq(log[1].headers["X-Lookout-Router"], "t1"); T.eq(log[1].headers["X-Extra"], "1")
  T.ok(T.readf(o.status_ok) ~= nil); T.eq(T.readf(o.status_err), nil)
  -- a wrong secret is refused (401): kept, retried twice more, then dropped into bad/
  ctl(HOOKURL, "/_reset", "")
  T.writef(o.outbox .. "/3.json", body1)
  for i = 1, 3 do
    local n, e = HOOK.send_dir(s, "wrong-secret", o)
    T.eq(n, 0); T.match(e, "HTTP 401")
    T.eq(#files(o.outbox), i < 3 and 1 or 0, "try " .. i)
  end
  T.eq(#files(o.outbox .. "/bad"), 1)
  T.eq(json.parse(ctl(HOOKURL, "/_log")).received[1].why, "bad signature")
  -- a stale timestamp (replay) is refused by the receiver
  local st = HOOK.post(s, "test-secret", body1, sys.time() - 1000)
  T.eq(st, 401); T.eq(json.parse(ctl(HOOKURL, "/_log")).received[4].why, "timestamp outside the window")
  -- 5xx: kept for a retry with backoff
  ctl(HOOKURL, "/_status", "503")
  T.writef(o.outbox .. "/4.json", body1)
  local _, e5 = HOOK.send_dir(s, "test-secret", o)
  T.match(e5, "HTTP 503"); T.eq(#files(o.outbox), 1); T.match(T.readf(o.status_err), "^%d+ HTTP 503")
  ctl(HOOKURL, "/_status", "200")
  -- the background sender itself (secret from its file, never on the command line)
  T.writef(d .. "/data/hook.secret", "test-secret\n")
  T.writef(d .. "/lookout.conf", T.readf(d .. "/lookout.conf") .. sinkconf("hook", { type = "webhook", enabled = 1, url = HOOKURL .. "/in", level = "devices", token_file = d .. "/data/hook.secret" }))
  os.execute("cd " .. q(d) .. " && LOOKOUT_BASE=" .. q(d) .. " lua " .. q(REPO .. "/router/sink-send.lua") .. " hook")
  T.eq(#files(o.outbox), 0, "sink-send.lua sent the retried batch")
  local t = HOOK.test(s, "test-secret", "t1"); T.ok(t.ok, t.detail)
  T.ok(not HOOK.test(s, "nope", "t1").ok)
  -- the same check in Lua (docs/cloud-sync.md's receiver logic)
  local ts = sys.time()
  T.ok(HOOK.verify("k", ts, "b", HOOK.sign("k", ts, "b"), ts))
  T.ok(not HOOK.verify("k", ts, "b2", HOOK.sign("k", ts, "b"), ts))
  T.ok(not HOOK.verify("k", ts - 400, "b", HOOK.sign("k", ts - 400, "b"), ts))
end)

local function wait_empty(dir)
  for _ = 1, 50 do if #files(dir) == 0 then return true end; sys.sleep(0.2) end   -- busybox sleep takes whole seconds only
  return false
end

T.test("libsql: apply creates the tables; the queue's batches reach the stand-in through turso-send.sh (both forms)", function()
  if not LIBURL then T.skip("no libSQL stand-in (dev/test.sh starts one)") end
  ctl(LIBURL, "/_reset", "")
  local d, cfg = base(nil, { scripts = true })
  local ADM = require "lookout.sync.admin"
  local r = ADM.apply(cfg, { sink = { id = "own", type = "libsql", url = LIBURL, level = "devices" }, token = "test-token" })
  T.ok(r.ok, r.detail)
  T.match(T.readf(d .. "/lookout.conf"), "config sink 'own'")
  T.match(T.sh("ls -l " .. q(d .. "/data/sink-own.token")), "^%-rw%-%-%-%-%-%-%- ", "token file mode 600")
  T.eq(T.readf(d .. "/data/sink-own.layout"), "2\n")
  local tr = ADM.test(cfg, { id = "own" }); T.ok(tr.ok); T.eq(tr.layout, "current")
  -- rows through the queue and the real sender (args form, http:// through nc)
  local Q = dofile(REPO .. "/router/lib/lookout/sync/queue.lua")
  Q.init({ cfg = cfg, SCRIPTENV = "LOOKOUT_RUN=" .. cfg.run_dir .. " LOOKOUT_DATA=" .. cfg.data_dir .. " " })
  Q.uprow("router", 60, 1, 2, 3.5, 4.25, 5, 6); Q.uprow("devices", MAC1, "Kitchen-iPad", "k.lan", "192.168.7.21", 1, 2)
  Q.uprow("dns", 61, MAC1, "192.168.7.21", "secret-domain.example", "Web")
  Q.flush()
  T.ok(wait_empty(d .. "/run/q-own"), "outbox sent")
  local function query(sql) return json.parse(ctl(LIBURL, "/_query", json.stringify({ sql = sql, args = {} }))).rows end
  T.same(query("SELECT router, ts, cpu FROM router"), { { "t1", 60, 3.5 } })
  T.same(query("SELECT router, mac, name FROM devices"), { { "t1", MAC1, "Kitchen-iPad" } })
  T.eq(query("SELECT count(*) FROM dns")[1][1], 0, "no dns rows at level devices")
  T.ok(T.readf(d .. "/run/sent-own.ok") ~= nil)
  -- read-back through the router (plan 17.6), cached
  Q.days({ { day = "2026-12-04", j = json.stringify(DAY), ts = "1796488850" } }); Q.flush()
  T.ok(wait_empty(d .. "/run/q-own"))
  local h = ADM.history(cfg, "2026-12-01")
  T.ok(h and h.days["2026-12-04"], "the day came back"); T.eq(h.days["2026-12-04"].geo, nil); T.eq(#h.out, 1)
  T.eq(ADM.hello(cfg).n, 1)
  -- the old form: turso.env, `turso-send.sh` without arguments, the old paths
  local d2, cfg2 = base(nil, { scripts = true })
  T.writef(d2 .. "/data/turso.env", "TURSO_URL=" .. LIBURL .. "\nTURSO_TOKEN=test-token\n")
  T.writef(d2 .. "/data/turso.layout", "2\n")
  local Q2 = dofile(REPO .. "/router/lib/lookout/sync/queue.lua")
  Q2.init({ cfg = cfg2, SCRIPTENV = "LOOKOUT_RUN=" .. cfg2.run_dir .. " LOOKOUT_DATA=" .. cfg2.data_dir .. " " })
  T.eq(Q2.QDIR, d2 .. "/run/q"); T.ok(Q2.SINKS[1].plain_cmd)
  T.match(Q2.SINKS[1]:command(), "turso%-send%.sh </dev/null")
  Q2.uprow("router", 120, 1, 2, 3, 4, 5, 6); Q2.flush()
  T.ok(wait_empty(d2 .. "/run/q"), "sent by the no-argument form")
  T.eq(#query("SELECT ts FROM router WHERE ts = 120"), 1)
end)

T.test("e2e: lookoutd (replay, generic fixture) queues for two sinks at their levels; the senders deliver", function()
  if not HOOKURL or not LIBURL then T.skip("no stand-ins (dev/test.sh starts them)") end
  ctl(HOOKURL, "/_reset", ""); ctl(LIBURL, "/_reset", "")
  local B
  local r = G.run("native", "loop", T.fixture("generic-synthetic"), { setup = function(b)
    B = b
    T.writef(b .. "/data/hook.secret", "test-secret\n"); T.writef(b .. "/data/db.token", "test-token\n"); T.writef(b .. "/data/sink-db.layout", "2\n")
    T.writef(b .. "/lookout.conf", "config sync 'sync'\n\toption queue_mb '4'\n" ..
      sinkconf("db", { type = "libsql", enabled = 1, url = LIBURL, token_file = b .. "/data/db.token", level = "devices" }) ..
      sinkconf("hook", { type = "webhook", enabled = 1, url = HOOKURL .. "/in", token_file = b .. "/data/hook.secret", level = "totals" }))
  end })
  T.eq(r.stderr, "", "stderr")
  local ex = {}
  for line in r.trace:gmatch("[^\n]+") do if line:match("^exec ") and line:find("send", 1, true) then ex[#ex + 1] = line end end
  T.eq(#ex, 2, "one sender per sink at the clean stop: " .. table.concat(ex, " | "))
  local qdb, qhook = files(r.run .. "/q-db"), files(r.run .. "/q-hook")
  T.ok(#qdb >= 1 and #qhook >= 1, "both outboxes have a batch")
  local hb = T.readf(r.run .. "/q-hook/" .. qhook[1])
  no_leaks(hb, "collector batch at totals")
  T.match(T.readf(r.run .. "/q-db/" .. qdb[1]), "INSERT INTO router")
  -- deliver them for real
  ctl(LIBURL, "/_reset", T.readf(REPO .. "/router/schema.sql"):gsub("%s*$", "") .. "\n")
  local LS = require "lookout.sync.libsql"
  local c = { url = LIBURL, token = "test-token" }
  assert(LS.upgrade(c, { data_dir = B .. "/data" }, "t1", B .. "/data/sink-db.layout"))
  os.execute("cp " .. q(REPO .. "/router/turso-send.sh") .. " " .. q(B .. "/"))
  os.execute("cd " .. q(B) .. " && LOOKOUT_BASE=" .. q(B) .. " LOOKOUT_RUN=" .. q(r.run) .. " LOOKOUT_DATA=" .. q(B .. "/data") ..
    " sh turso-send.sh " .. q(r.run .. "/q-db") .. " " .. q(B .. "/data/db.token") .. " " .. q(LIBURL) .. " db " .. q(B .. "/data/sink-db.layout"))
  os.execute("LOOKOUT_BASE=" .. q(B) .. " LOOKOUT_RUN=" .. q(r.run) .. " LOOKOUT_DATA=" .. q(B .. "/data") .. " lua " .. q(REPO .. "/router/sink-send.lua") .. " hook")
  T.eq(#files(r.run .. "/q-db"), 0, "libsql outbox delivered"); T.eq(#files(r.run .. "/q-hook"), 0, "webhook outbox delivered")
  local log = json.parse(ctl(HOOKURL, "/_log")).received
  T.ok(#log >= 1 and log[1].ok, "the receiver verified the collector's batch")
  T.ok(#json.parse(ctl(LIBURL, "/_query", json.stringify({ sql = "SELECT ts FROM router", args = {} }))).rows >= 1, "router rows in the database")
  G.cleanup(r)
end)

T.test("libsql Test button: reason codes in words", function()
  local SL = require "lookout.sync.sink_libsql"
  T.eq(SL.words("no_answer"), "no answer from that address")
  T.eq(SL.words("http_401"), "the token was refused (HTTP 401)")
  T.eq(SL.words("http_500"), "the server answered HTTP 500")
  T.eq(SL.words("step 2: no such table"), "step 2: no such table")
end)

------------------------------------------------------------------ https through openssl s_client
-- A stub `openssl` first on PATH records its arguments and the request it was given; the real
-- one is never run. The senders must check the certificate against the host name, use the port
-- in the URL, and give up on a server that never answers.
local nixio = require "nixio"
local function stub_openssl(mode)
  local d = T.tmpdir()
  local body = mode == "hang" and "exec sleep 30\n" or
    ("echo \"$*\" > " .. q(d .. "/args") .. "\ncat > " .. q(d .. "/req") .. "\nprintf 'HTTP/1.1 200 OK\\r\\n\\r\\n%s' " .. q('{"results":[]}') .. "\n")
  T.writef(d .. "/openssl", "#!/bin/sh\n[ \"$1\" = version ] && { echo 'OpenSSL stub'; exit 0; }\n" .. body)
  T.writef(d .. "/curl", "#!/bin/sh\nexit 1\n")
  os.execute("chmod 755 " .. q(d .. "/curl"))
  os.execute("chmod 755 " .. q(d .. "/openssl"))
  local old = os.getenv("PATH")
  nixio.setenv("PATH", d .. ":" .. old)
  return d, function() nixio.setenv("PATH", old) end
end
local function with_stub(mode, fn)
  local d, restore = stub_openssl(mode)
  local ok, err = pcall(fn, d)
  restore()
  if not ok then error(err, 0) end
end
local LSQL = require "lookout.sync.libsql"

T.test("Turso dashboard URLs work for testing, saving and reusing a token at the same origin", function()
  local ADM = require "lookout.sync.admin"
  local d, cfg = base()
  local url = "turso://example-org.aws-ap-south-1.turso.io:8443/db/"
  local sink = { id = "turso", type = "libsql", enabled = false, url = url }
  local r = ADM.apply(cfg, { sink = sink, token = "test-token" })
  T.ok(r.ok, r.detail)
  T.eq(SK.get(cfg, "turso").url, url)
  T.eq(ADM.origin(url), ADM.origin("libsql://example-org.aws-ap-south-1.turso.io:8443"))
  T.eq(ADM.origin("turso://db.turso.io"), ADM.origin("https://db.turso.io:443/"))
  for _, invalid in ipairs({ "ftp://db.turso.io", "not a URL", "" }) do
    local test = ADM.test(cfg, { id = "turso", url = invalid })
    T.eq(test.ok, false)
    T.eq(test.error, nil, "invalid URLs should not prompt for a token")
    T.eq(test.detail, select(2, SK.check_url(invalid, "libsql")))
  end
  T.eq(ADM.test(cfg, { id = "turso", url = "turso://other.turso.io" }).error, "secret_again")
  T.eq(ADM.test(cfg, { id = "turso", url = "turso://example-org.aws-ap-south-1.turso.io" }).error, "secret_again")
  with_stub("ok", function(dir)
    local test = ADM.test(cfg, sink)
    T.ok(test.ok, test.detail)
    T.match(T.readf(dir .. "/args"), "%-connect example%-org%.aws%-ap%-south%-1%.turso%.io:8443 ")
    T.match(T.readf(dir .. "/req"), "^POST /db/v2/pipeline HTTP/1%.1")
    T.match(T.readf(dir .. "/req"), "Authorization: Bearer test%-token")
  end)
  T.writef(d .. "/data/turso.env", "TURSO_URL=" .. url .. "\nTURSO_TOKEN=test-token\n")
  T.eq(LSQL.conf(cfg).url, "https://example-org.aws-ap-south-1.turso.io:8443/db")
  T.ok(not SK.check({ id = "hook", type = "webhook", url = url }, cfg, true))
  T.ok(not ADM.test(cfg, { type = "webhook", url = url }, "example").ok)
  T.ok(not SK.check({ id = "db", type = "libsql", url = "ftp://db.turso.io" }, cfg, true))
end)

T.test("cloud HTTPS choice persists independently, with working curl preferred and no silent override", function()
  with_stub("ok", function(d)
    local ADM = require "lookout.sync.admin"
    local H = require "lookout.sync.https"
    local _, cfg = base("config sync 'sync'\n option queue_mb '8'\nconfig sink 'db'\n option type 'libsql'\n option url 'libsql://db.example.test'\n")
    local save = ADM.handlers({ cfg = cfg }).sync_client
    T.eq(ADM.view(cfg).clients.active, "openssl", "broken vendor curl")
    local poll = ADM.view(cfg, "auto")
    T.eq(poll.clients, nil); T.eq(poll.can_install, nil); T.eq(poll.sinks[1].id, "db")
    T.eq(save({ client = "curl" }).ok, false)
    T.eq(save({ client = "invalid" }).ok, false)
    T.writef(d .. "/curl", "#!/bin/sh\necho 'curl stub'\necho 'Protocols: http'\n")
    T.eq(H.clients().active, "openssl", "curl without TLS")
    T.writef(d .. "/curl", "#!/bin/sh\necho 'curl stub'\necho 'Protocols: http https'\n")
    T.eq(ADM.view(cfg).clients.active, "curl")
    T.eq(save({ client = "openssl" }).ok, true)
    T.eq(SK.settings(cfg).queue_mb, 8)
    T.eq(ADM.view(cfg, "auto").clients.active, "openssl", "mode change refreshes capability data")
    T.eq(SK.get(cfg, "db").https_client, "openssl")
    T.ok(T.readf(cfg.run_dir .. "/sync.reload"))
    T.eq(save({ client = "auto" }).clients.active, "curl")
    T.writef(d .. "/openssl", "#!/bin/sh\nexit 1\n")
    T.eq(H.clients("openssl").active, nil)
    T.eq(save({ client = "curl" }).ok, true)
    T.writef(d .. "/curl", "#!/bin/sh\nexit 1\n")
    T.eq(H.clients().active, nil)
    T.eq(save({ client = "auto" }).ok, true)
    T.match(LIB.test(SK.get(cfg, "db"), "token", d).detail, "Install curl")
  end)
end)

T.test("HTTPS installation needs explicit consent and a working client before changing mode", function()
  with_stub("ok", function(d)
    local ADM = require "lookout.sync.admin"
    local PL = require "lookout.platform"
    local _, cfg = base()
    local save = ADM.handlers({ cfg = cfg }).sync_client
    T.writef(d .. "/openssl", "#!/bin/sh\nexit 1\n")
    T.writef(d .. "/curl", "#!/bin/sh\necho 'curl stub'\necho 'Protocols: http https'\n")
    local open, calls = PL.open, 0
    local pl = { manager = "none", install = function(_, pkg, opts)
      T.eq(pkg, "openssl-util"); T.eq(opts.update, true); T.ok(opts.timeout > 0)
      calls = calls + 1
      if calls == 1 then return "", "busy" end
      if calls == 2 then return "No space left on device" end
      T.writef(d .. "/openssl", "#!/bin/sh\necho 'OpenSSL stub'\n")
      return ""
    end }
    PL.open = function() return pl end
    local ok, err = pcall(function()
      local install = { client = "openssl", install = true }
      T.eq(ADM.view(cfg).can_install, false)
      T.eq(save(install).ok, false)
      pl.manager = "apk"
      T.eq(ADM.view(cfg).can_install, true)
      T.eq(save({ client = "openssl" }).ok, false)
      T.eq(save({ client = "auto", install = true }).ok, false)
      T.eq(save({ client = "other", install = true }).ok, false)
      T.eq(calls, 0)
      T.eq(save(install).detail, PL.BUSY_TEXT)
      T.match(save(install).detail, "space")
      T.eq(SK.settings(cfg).https_client, "auto")
      T.eq(ADM.view(cfg).clients.active, "curl")
      T.eq(save(install).clients.active, "openssl")
      T.eq(SK.settings(cfg).https_client, "openssl")
      T.eq(save(install).ok, true)
      T.eq(calls, 3, "already available")
    end)
    PL.open = open
    if not ok then error(err, 0) end
  end)
end)

T.test("switching off keeps the saved destination even with missing credentials", function()
  local ADM = require "lookout.sync.admin"
  local _, cfg = base()
  local s = { id = "hook", type = "webhook", url = "https://hook.example.test/in", enabled = true,
              level = "devices", interval = 900, header = "X-Test: secret" }
  T.ok(ADM.apply(cfg, { sink = s, token = "test-token" }).ok)
  local function disable() return ADM.apply(cfg, { sink = { id = "hook", enabled = false } }) end
  T.ok(disable().ok)
  local saved = SK.get(cfg, "hook")
  T.eq(saved.enabled, false); T.eq(saved.url, s.url); T.eq(saved.interval, 900)
  T.eq(saved.header, s.header); T.eq(SK.read_token(saved), "test-token")
  s.header = nil
  T.ok(ADM.apply(cfg, { sink = s }).ok)
  T.eq(SK.get(cfg, "hook").enabled, true); T.eq(SK.get(cfg, "hook").header, "X-Test: secret")
  os.remove(saved.token_file)
  T.ok(disable().ok)
  T.eq(SK.get(cfg, "hook").enabled, false)
  T.eq(ADM.apply(cfg, { sink = s }).ok, false)
  T.eq(SK.get(cfg, "hook").enabled, false)
end)

T.test("curl posts private headers and JSON, reads status, and never replays a failed POST", function()
  with_stub("ok", function(d)
    T.writef(d .. "/curl", [=[#!/bin/sh
if [ "$2" = "--version" ]; then echo 'curl stub'; echo 'Protocols: http https'; exit 0; fi
dir=${0%/*}
echo "$*" > "$dir/args"
while [ $# -gt 0 ]; do
  case $1 in
    -H) shift; cat "${1#@}" > "$dir/h" ;;
    --data-binary) shift; cat "${1#@}" > "$dir/b" ;;
  esac
  shift
done
cat "$dir/reply"
[ ! -f "$dir/fail" ]
]=])
    T.writef(d .. "/reply", '{"results":[]}\n200')
    local c = { url = "https://db.example.test:8443/prefix", token = "private-token", run = d }
    T.ok(LSQL.post(c, { requests = {} }))
    T.match(T.readf(d .. "/args"), "https://db.example.test:8443/prefix/v2/pipeline")
    T.match(T.readf(d .. "/h"), "Authorization: Bearer private%-token")
    T.ok(not T.readf(d .. "/h"):find("\r"), "curl supplies the CRLF")
    T.match(T.readf(d .. "/b"), "requests")
    T.ok(not T.readf(d .. "/args"):find("private", 1, true))
    T.writef(d .. "/reply", 'denied\n401')
    T.eq(select(2, LSQL.post(c, {})), "http_401")
    T.writef(d .. "/reply", '\n204')
    T.eq(HOOK.post({url="https://hook.example.test/in",header="Authorization: private"}, "secret", '{"seq":1}', 123, d), 204)
    T.match(T.readf(d .. "/h"), "X%-Lookout%-Signature: sha256=")
    T.match(T.readf(d .. "/h"), "Authorization: private")
    T.ok(not T.readf(d .. "/args"):find("private", 1, true))
    T.writef(d .. "/fail", "yes")
    T.writef(d .. "/reply", '{"results":[]}\n200')
    T.eq(select(2, LSQL.post(c, {})), "no_answer")
    T.ok(not T.readf(d .. "/req"), "no OpenSSL retry")
    T.ok(not T.sh("ls " .. q(d)):find("sync%-req"), "private files removed")
  end)
end)

T.test("https senders: the certificate must match the host name; the URL's port is used", function()
  with_stub("ok", function(d)
    local r = LSQL.post({ url = "https://db.example.test", token = "tok", run = d }, { requests = {} })
    T.ok(r, "parsed answer")
    T.match(T.readf(d .. "/args"), "%-connect db%.example%.test:443 %-servername db%.example%.test %-verify_hostname db%.example%.test ")
    T.match(T.readf(d .. "/req"), "^POST /v2/pipeline HTTP/1%.1\r\nHost: db%.example%.test\r\n")
    T.ok(LSQL.post({ url = "https://db.example.test:8443", token = "tok", run = d }, { requests = {} }))
    T.match(T.readf(d .. "/args"), "%-connect db%.example%.test:8443 %-servername db%.example%.test %-verify_hostname db%.example%.test ")
    T.match(T.readf(d .. "/req"), "\r\nHost: db%.example%.test:8443\r\n")
    T.ok(not (T.readf(d .. "/args") or ""):find("tok", 1, true), "the token is not on the command line")
    local st = HOOK.post({ url = "https://hook.example.test:9443/in" }, "s3cret", '{"seq":1}', nil, d)
    T.eq(st, 200)
    T.match(T.readf(d .. "/args"), "%-connect hook%.example%.test:9443 %-servername hook%.example%.test %-verify_hostname hook%.example%.test ")
    T.match(T.readf(d .. "/req"), "^POST /in HTTP/1%.1\r\nHost: hook%.example%.test:9443\r\n")
    T.eq(HOOK.post({ url = "https://hook.example.test/in" }, "s3cret", '{"seq":1}', nil, d), 200)
    T.match(T.readf(d .. "/req"), "\r\nHost: hook%.example%.test\r\n")
  end)
end)

T.test("https senders: a server that never answers is given up on (no `timeout` binary needed)", function()
  with_stub("hang", function(d)
    local t1, t2 = LSQL.TIMEOUT_S, HOOK.TIMEOUT_S
    LSQL.TIMEOUT_S, HOOK.TIMEOUT_S = 1, 1
    local t0 = sys.now()
    local r, why = LSQL.post({ url = "https://db.example.test", token = "tok", run = d }, { requests = {} })
    local st, why2 = HOOK.post({ url = "https://hook.example.test/in" }, "s3cret", "{}", nil, d)
    LSQL.TIMEOUT_S, HOOK.TIMEOUT_S = t1, t2
    T.eq(r, nil); T.eq(why, "timeout"); T.eq(st, nil); T.eq(why2, "timeout")
    T.ok(sys.now() - t0 < 6, "both returned within their time")
    T.eq(T.sh("ps w | grep 'sleep 30' | grep -v grep"), "", "the stuck command was killed")
    T.ok(not T.sh("ls " .. q(d)):find("req", 1, true), "request files removed")
  end)
end)

T.test("admin: a saved secret, token or extra header is used only at the address it was saved for", function()
  local ADM = require "lookout.sync.admin"
  local CMD = require "lookout.commands"
  local _, cfg = base()
  local URL = "https://hook.example.test/in"
  local r = ADM.apply(cfg, { sink = { id = "h", type = "webhook", url = URL, header = "Authorization: Bearer hdr-secret" }, token = "saved-secret" })
  T.eq(r.ok, true, r.detail)
  with_stub("ok", function(d)
    local function sent() local a = T.readf(d .. "/args"); os.remove(d .. "/args"); return a, T.readf(d .. "/req") or "" end
    -- same place (another path, libsql/https spelling aside): the saved secret and header go
    T.eq(ADM.test(cfg, { id = "h", url = "https://HOOK.example.test:443/other" }).ok, true)
    local a, req = sent(); T.ok(a, "sent"); T.match(req, "Authorization: Bearer hdr%-secret")
    -- another host, port or scheme: refused before anything is sent
    local invalid = ADM.test(cfg, { id = "h", url = "http://hook.example.test/in" })
    T.eq(invalid.ok, false); T.match(invalid.detail, "Use https://")
    T.eq(sent(), nil, "invalid URL never receives a request")
    for _, u in ipairs({ "https://evil.example.test/in", "https://hook.example.test:8443/in", "http://192.168.1.2/in" }) do
      local t = ADM.test(cfg, { id = "h", url = u })
      T.eq(t.ok, false, u); T.eq(t.error, "secret_again", u); T.match(t.detail, "shared secret again")
      T.eq(sent(), nil, "nothing sent to " .. u)
      local st, body = CMD.reply("sync_test", { ok = true, result = t })
      T.eq(st, "400 Bad Request"); T.eq(body.error, "secret_again")
    end
    -- with the secret typed again it goes, without the header saved for the old address
    T.eq(ADM.test(cfg, { id = "h", url = "https://new.example.test/in" }, "new-secret").ok, true)
    a, req = sent(); T.match(a, "%-connect new%.example%.test:443 ")
    T.ok(not req:find("hdr-secret", 1, true), "the old header stays with the old address")
  end)
  -- saving: the same rule
  r = ADM.apply(cfg, { sink = { id = "h", type = "webhook", url = "https://evil.example.test/in" } })
  T.eq(r.ok, false); T.eq(r.error, "secret_again")
  T.eq((CMD.reply("sync_apply", { ok = true, result = r })), "400 Bad Request")
  T.eq(SK.get(cfg, "h").url, URL, "nothing saved")
  T.eq(ADM.apply(cfg, { sink = { id = "h", type = "webhook", url = URL .. "/x" } }).ok, true, "same address: the saved secret is kept")
  r = ADM.apply(cfg, { sink = { id = "h", type = "webhook", url = "https://new.example.test/in" }, token = "new-secret" })
  T.eq(r.ok, true, r.detail); T.eq(SK.get(cfg, "h").url, "https://new.example.test/in")
  T.eq(ADM.origin("libsql://DB.example.test"), ADM.origin("https://db.example.test:443/"))
end)

T.test("queue: lowering a sink's privacy level deletes what it queued at the higher level, unsent", function()
  local conf = function(level) return sinkconf("one", { type = "webhook", enabled = 1, url = "https://a.example", level = level, interval = 300 }) end
  local d, cfg = base(conf("full"), { perdom = true })
  local Q, _, run = queue(cfg)
  local q1 = d .. "/run/q-one"
  Q.uprow("dns", 61, MAC1, "192.168.7.21", "secret-domain.example", "Web"); run(Q.spill)
  T.eq(#files(q1), 1); T.match(T.readf(q1 .. "/" .. files(q1)[1]), "secret%-domain")
  T.eq(T.readf(q1 .. "/level"), nil, "a full sink writes no marker")
  os.execute("mkdir -p " .. q(q1 .. "/bad")); T.writef(q1 .. "/bad/x.json", "{}")
  -- Settings: down to totals while the batch still waits (the destination is down)
  T.writef(d .. "/lookout.conf", T.readf(d .. "/lookout.conf"):gsub("option level 'full'", "option level 'totals'"))
  run(Q.reload, { cfg = cfg })
  T.eq(#files(q1), 0, "the full batch is gone"); T.eq(T.readf(q1 .. "/level"), "totals\n")
  T.ok(T.readf(q1 .. "/bad/x.json"), "refused batches are left for a person to read")
  Q.uprow("dns", 62, MAC1, "192.168.7.21", "secret-domain.example", "Web"); Q.uprow("router", 62, 1, 2, 3, 4, 5, 6); run(Q.spill)
  T.eq(#files(q1), 1); T.ok(not T.readf(q1 .. "/" .. files(q1)[1]):find("secret%-domain"), "new batches are cut to totals")
  -- up to devices: kept; down again to totals: what was queued at devices goes
  T.writef(d .. "/lookout.conf", T.readf(d .. "/lookout.conf"):gsub("option level 'totals'", "option level 'devices'"))
  run(Q.reload, { cfg = cfg })
  T.eq(#files(q1), 1, "raising keeps the queue")
  sys.sleep(0.01)   -- batch files are named by the millisecond
  Q.uprow("router", 63, 1, 2, 3, 4, 5, 6); run(Q.spill)
  T.eq(#files(q1), 2); T.eq(T.readf(q1 .. "/level"), "devices\n")
  -- the collector stopped meanwhile: a new process sees the marker too
  T.writef(d .. "/lookout.conf", T.readf(d .. "/lookout.conf"):gsub("option level 'devices'", "option level 'totals'"))
  queue(cfg)
  T.eq(#files(q1), 0); T.eq(T.readf(q1 .. "/level"), "totals\n")
end)
