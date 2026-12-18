local T = ...
local sys = require "lookout.sys"
local S = require "lookout.store"
local H = require "lookout.analytics.history"
local Days = require "lookout.analytics.days"
local I = require "lookout.analytics.insights"
local E = require "lookout.analytics.events"
local D = require "lookout.analytics.devices"
local DNS = require "lookout.analytics.dnsstate"
local US = require "lookout.analytics.using"
local BX = require "lookout.analytics.blackbox"
local Q = require "lookout.sync.queue"
local R = require "lookout.roaming"
local Privacy = require "lookout.analytics.privacy"
local A, B = "02:00:5e:00:00:01", "02:00:5e:00:00:02"
local IP1, IP2 = "192.168.1.11", "192.168.1.12"

local function start(dir)
  sys.setup({})
  local cfg = { base = dir, run_dir = dir .. "/run", data_dir = dir .. "/data", storage_mode = "flash", quirks = {} }
  sys.exec("mkdir -p " .. cfg.run_dir .. " " .. cfg.data_dir)
  S.setup(cfg)
  local L = { cfg = cfg, P = H.load(cfg.data_dir), privacy = sys.loadjson(cfg.data_dir .. Privacy.FILE, {}),
    ip2mac = { [IP1] = A, [IP2] = B }, mac2ip = { [A] = IP1, [B] = IP2 }, ip2name = {},
    blocked = {}, names = {}, prev = {}, probes = {},
    live = { devspark = {}, retry = {}, lastip = {}, sigwarn = {}, heavy = {}, present = {} } }
  Q.init(L); Days.init(L); I.init(L); E.init(L); D.init(L); BX.init(L)
  R.init(L.P, { event = E.event, private = L.privacy })
  return L
end

T.test("privacy: survives restart and keeps a connected station live without recording it", function()
  local dir = T.tmpdir()
  local L = start(dir)
  T.ok(Privacy.set(L, A, true))
  L = start(dir)
  T.eq(L.privacy[A], true)
  local t = sys.now()
  L.prev.st = { [A] = { tx_bytes = 0 }, [B] = { tx_bytes = 0 } }
  local live = D.step(t, 2, { [A] = { tx_bytes = 200000, band = 5 }, [B] = { tx_bytes = 100000, band = 5 } })
  local listed = {}
  for _, d in ipairs(live) do listed[d.mac] = d.down end
  T.eq(listed[A], 800000)
  E.event(A, "warn", "private")
  R.move(A, t, "self", "test", {}, t)
  T.eq(L.P.dev[A], nil); T.eq(L.P.seen[A], nil)
  T.eq(Days.DAY.dev[A], nil); T.eq(I.q.bsince[A], nil)
  T.eq(H.minute.dev[A], nil); T.eq(R.moves(A), nil)
  T.eq(#L.P.events, 1); T.eq(L.P.events[1][2], B)
  T.eq(Days.DAY.dev[B].b, 100000)
end)

T.test("privacy: a previously seen offline device stays manageable without exposing its last seen time", function()
  local L = start(T.tmpdir())
  L.rsys, L.lat, L.rad, L.vcall = {}, {}, {}, function() end
  local now = math.floor(sys.now())
  L.P.seen[A] = now - 60
  L.names[A] = "Offline device"
  L.names["type:" .. A] = "printer"
  local function state(offline)
    return require("lookout.normalize").build(L, { t = now, up_s = 100, cpu_pct = 1, down_bps = 0, up_bps = 0,
      devs = {}, stations = {}, apps = {}, retryhist = {}, offline = offline })
  end
  local _, offline = D.step(now, 1, {})
  local doc = state(offline)
  T.eq(doc.offline[1].last_seen, now - 60)
  T.eq(doc.offline[1].device_type, "printer")
  local path = L.cfg.run_dir .. "/state.json"
  T.ok(sys.writef(path, sys.json.stringify(doc)))
  T.ok(Privacy.set(L, A, true))
  for _, d in ipairs({ sys.loadjson(path, {}).offline[1], state(offline).offline[1] }) do
    T.eq(d.mac, A); T.eq(d.name, "Offline device"); T.eq(d.private, true)
    T.eq(d.last_seen, nil); T.eq(d.roams, nil); T.eq(d.device_type, nil)
  end
  T.ok(Privacy.set(L, A, false))
  T.eq(sys.loadjson(path, {}).offline[1].last_seen, now - 60)
  T.eq(state(offline).offline[1].last_seen, now - 60)
  T.eq(sys.loadjson(path, {}).offline[1].device_type, "printer")
  T.ok(Privacy.erase(L, A))
  T.eq(#sys.loadjson(path, {}).offline, 0)
end)

T.test("privacy: hide manual type in the immediate and rebuilt live state, restore on resume", function()
  local L = start(T.tmpdir())
  L.rsys, L.lat, L.rad, L.vcall = {}, {}, {}, function() end
  L.names["type:" .. A] = "light"
  local function state()
    return require("lookout.normalize").build(L, { t = sys.time(), up_s = 100, cpu_pct = 1, down_bps = 0, up_bps = 0,
      devs = { { mac = A, ip = IP1, band = 5, using = {} } }, stations = {}, apps = {}, retryhist = {}, offline = {} })
  end
  local path = L.cfg.run_dir .. "/state.json"
  T.ok(sys.writef(path, sys.json.stringify(state())))
  T.eq(state().devices[1].device_type, "light")
  local slim, rev = L.cfg.run_dir .. "/state-slim.json", L.cfg.run_dir .. "/state.ev"
  T.ok(sys.writef(slim, sys.readf(path))); T.ok(sys.writef(rev, "old"))
  T.ok(Privacy.set(L, A, true))
  T.eq(sys.readf(slim), nil); T.eq(sys.readf(rev), nil)
  T.eq(sys.loadjson(path).devices[1].device_type, nil)
  T.eq(state().devices[1].device_type, nil)
  T.ok(Privacy.set(L, A, false))
  T.eq(sys.loadjson(path).devices[1].device_type, "light")
  T.eq(state().devices[1].device_type, "light")
end)

T.test("privacy: resumed flows exclude paused bytes and do not log existing connections as new", function()
  local L = start(T.tmpdir())
  local a = { proto = "tcp", src = IP1, dst = "198.51.100.1", sport = 1000, dport = 443, bytes_out = 100 }
  local b = { proto = "tcp", src = IP2, dst = "198.51.100.2", sport = 2000, dport = 443, bytes_out = 100 }
  L.probes.flows = { scan = function(_, visit) visit(a); visit(b); return 2 end, limits = function() return {} end }
  US.init(L)
  US.scan({})
  T.ok(Privacy.set(L, A, true))
  a.sport, a.bytes_out = 1001, 200
  US.scan({})
  T.eq(US.ct.byip[IP1], nil)
  T.ok(Privacy.set(L, A, false))
  a.bytes_out = 350
  US.scan({})
  T.eq(US.ct.byip[IP1], nil)
  a.bytes_out, b.bytes_out = 375, 125
  US.scan({})
  T.eq(US.ct.byip[IP1][1][4], 25)
  T.eq(US.ct.byip[IP2][1][4], 125)
  T.eq(US.ct.dbytes[IP1].up, 25)
  for _, f in ipairs(US.ct.feed) do T.ok(f[2] ~= IP1) end
  a.sport, a.bytes_out = 1002, 50
  US.scan({})
  T.eq(US.ct.byip[IP1][1][4], 50)
  T.eq(US.ct.feed[#US.ct.feed][2], IP1)
end)

T.test("erase: clears saved and live device history, preserves other devices and totals", function()
  local dir = T.tmpdir()
  local L = start(dir)
  local now = sys.now()
  L.P.today.rx, L.P.today.dns = 500, 12
  local ins = I.day(now)
  ins.rx = 500
  for _, mac in ipairs({ A, B }) do
    local ip = L.mac2ip[mac]
    L.P.dev[mac], L.P.seen[mac] = { act = { 1 }, sig = {} }, now
    H.minute.dev[mac], ins.dev[mac] = { d = 10 }, { h = { 1 } }
    Days.daydev(mac).b = 10
    DNS.dns.byip[ip], US.ct.byip[ip] = { example = 2 }, { 1 }
    E.event(mac, "warn", "device")
    R.move(mac, now, "self", "test", {}, now)
  end
  Days.save()
  sys.writef(L.cfg.data_dir .. "/days/2000-01-01.json", sys.json.stringify(Days.DAY))
  I.save(now, true, true)
  local data = L.cfg.data_dir
  local snap = { now, { { A, 5, -90 }, { B, 5, -85 } } }
  local log = { { now, "Disassoc " .. A }, { now, "Disassoc " .. B } }
  local box = sys.json.stringify({ saved = now, snaps = { snap }, klog = log })
  sys.exec("mkdir -p " .. data .. "/crashes")
  local files = { "blackbox.json", "blackbox-prev.json", "crashes/20000101-000000-blackbox.json" }
  for _, f in ipairs(files) do T.ok(sys.writef(data .. "/" .. f, box)) end
  BX.BB.snaps, BX.BB.klog = { snap }, log
  L.P.events[#L.P.events + 1] = { now, A:upper(), 'join', 'Legacy event' }
  T.ok(Privacy.erase(L, A))
  T.eq(#snap[2], 1); T.eq(snap[2][1][1], B); T.eq(#log, 1)
  for _, f in ipairs(files) do
    local bb = sys.loadjson(data .. "/" .. f, {})
    T.eq(bb.saved, now)
    T.same(bb.snaps[1][2], { { B, 5, -85 } })
    T.same(bb.klog, log)
  end
  T.eq(H.minute.dev[A], nil); T.eq(H.minute.dev[B].d, 10)
  T.eq(DNS.dns.byip[IP1], nil); T.eq(DNS.dns.byip[IP2].example, 2)
  T.eq(US.ct.byip[IP1], nil); T.eq(US.ct.byip[IP2][1], 1)
  T.eq(ins.dev[A], nil); T.ok(ins.dev[B])
  Days.save(); I.save(now, true, true)
  L = start(dir)
  T.eq(L.P.dev[A], nil); T.eq(L.P.seen[A], nil); T.eq(R.moves(A), nil)
  T.ok(L.P.dev[B]); T.ok(L.P.seen[B]); T.eq(#R.moves(B), 1)
  for _, e in ipairs(L.P.events) do T.eq(e[2], B) end
  T.eq(L.P.today.rx, 500); T.eq(L.P.today.dns, 12)
  for _, p in ipairs({ Days.DIR .. "/" .. Days.DAY.day .. ".json", Days.DIR .. "/2000-01-01.json" }) do
    local d = sys.loadjson(p, {})
    T.eq(d.dev[A], nil); T.eq(d.dev[B].b, 10); T.eq(d.rx, 500); T.eq(d.dns, 12)
  end
  for _, p in ipairs({ L.cfg.run_dir, L.cfg.data_dir }) do
    local d = sys.loadjson(p .. "/ins.json", {}).days[Days.DAY.day]
    T.eq(d.dev[A], nil); T.ok(d.dev[B]); T.eq(d.rx, 500)
  end
end)

T.test("erase: report unreadable days, scrub the others and allow a retry", function()
  local L = start(T.tmpdir())
  local broken, invalid, good = Days.DIR .. "/2000-01-01.json", Days.DIR .. "/2000-01-02.json", Days.DIR .. "/2000-01-03.json"
  sys.writef(broken, "{broken")
  sys.writef(invalid, '{"dev":42}')
  sys.writef(good, sys.json.stringify({ dev = { [A] = { b = 1 }, [B] = { b = 2 } } }))
  local result, reason = Privacy.erase(L, A)
  T.eq(result, nil); T.eq(reason, "erase_days_incomplete")
  T.eq(sys.readf(broken), "{broken"); T.eq(sys.readf(invalid), '{"dev":42}')
  local saved = sys.loadjson(good, {})
  T.eq(saved.dev[A], nil); T.eq(saved.dev[B].b, 2)
  sys.writef(broken, sys.json.stringify({ dev = { [A] = { b = 3 } } }))
  sys.writef(invalid, '{"dev":{}}')
  T.ok(Privacy.erase(L, A))
  T.eq(sys.loadjson(broken, {}).dev[A], nil)
end)

T.test("erase: a restart does not recreate a Wi-Fi join from before erasure", function()
  local dir = T.tmpdir()
  local L = start(dir)
  E.event(A, "join", "Connected")
  T.ok(Privacy.erase(L, A))
  L = start(dir)
  D.step(sys.now(), 1, { [A] = { band = 5, connected_s = 120, tx_bytes = 0 } })
  T.eq(#L.P.events, 0)
end)

T.test("erase: removes device rows from unsent SQL and webhook files, not network totals", function()
  local L = start(T.tmpdir())
  local run = L.cfg.run_dir
  local json = sys.json
  local LS = require "lookout.sync.sink_libsql"
  local W = require "lookout.sync.sink_webhook"
  local l = LS.new({ id = "test" }, { cfg = L.cfg, run = run, data = L.cfg.data_dir })
  local b = { kind = "rows", order = { "devices", "router", "dns", "events" }, ms = 1000,
    tables = { devices = { { n = 5, A, "first", "private", IP1, 1 }, { n = 5, B, "A'),(B", "other", IP2, 2 } },
      router = { { n = 3, 1, 500, 10 } },
      events = { { n = 4, 1, A:upper(), "join", "old" }, { n = 4, 1, B, "join", "keep" } },
      dns = { { n = 5, 1, nil, IP1, "first.example" }, { n = 5, 1, B, IP2, "other.example" } } } }
  local day = { kind = "days", ms = 2000, days = { { day = "2000-01-01", ts = "1",
    j = json.stringify({ rx = 500, dev = { [A] = { h = { 1 } }, [B] = { h = { 2 } } } }) } } }
  sys.exec("mkdir -p " .. l.outbox .. " " .. run .. "/q-web")
  for _, batch in ipairs({ b, day }) do
    local body, f = l:serialise(batch, "full")
    T.ok(sys.writef(l.outbox .. "/" .. f, body))
    T.ok(sys.writef(run .. "/q-web/" .. f, W.body(batch, "full", "router", 1, 1)))
  end
  Q.uprow("devices", A, "first", "private", IP1, 1)
  Q.uprow("devices", B, "second", "other", IP2, 2)
  T.ok(Privacy.erase(L, A))
  local batch = sys.loadjson(l.outbox .. "/1000.json", {})
  T.match(batch.requests[1].stmt.sql, "%) ON CONFLICT%(")
  T.ok(batch.requests[1].stmt.sql:find(B, 1, true))
  T.ok(not batch.requests[1].stmt.sql:find(A, 1, true))
  T.match(batch.requests[2].stmt.sql, "500")
  T.ok(not batch.requests[3].stmt.sql:find(IP1, 1, true))
  local hook = sys.loadjson(run .. "/q-web/1000.json", {}).tables
  T.eq(#hook.devices.rows, 1); T.eq(hook.devices.rows[1][1], B)
  T.eq(hook.router.rows[1][2], 500)
  T.ok(not batch.requests[4].stmt.sql:find(A:upper(), 1, true))
  T.eq(#hook.events.rows, 1); T.eq(hook.events.rows[1][2], B)
  T.eq(#hook.dns.rows, 1); T.eq(hook.dns.rows[1][3], IP2)
  local sql_day = sys.loadjson(l.outbox .. "/2000d.json", {}).requests[2].stmt.args[3].value
  local web_day = sys.loadjson(run .. "/q-web/2000d.json", {}).tables.days.rows[1][3]
  for _, d in ipairs({ json.parse(sql_day), web_day }) do
    T.eq(d.dev[A], nil); T.eq(d.dev[B].h[1], 2); T.eq(d.rx, 500)
  end
  local sample = sys.loadjson(run .. "/sync.json", {}).sample.devices
  T.eq(#sample, 1); T.eq(sample[1].v[1], B)
end)

T.test("identity: fresh fields survive a restart and IP change without being renewed by reads", function()
  local ID = require "lookout.analytics.identity"
  local dir, now = T.tmpdir(), sys.time()
  local L = start(dir)
  ID.leases(L, { { mac = A, ip = "2001:db8::1", hostname = "Office-iPad" },
    { mac = A, ip = IP1 }, { ip = IP2, hostname = "Unknown" } }, now)
  ID.announce(L, A, { name = "Office tablet", services = { "airplay" } }, now)
  ID.announce(L, A, { model = "iPad14,3", services = { "companion" } }, now + 60)
  T.ok(sys.writef(dir .. "/data/hist.json", sys.json.stringify(L.P)))
  L = start(dir)
  ID.leases(L, {}, now + 90)
  local d = { mac = A, ip4 = IP2, name = "My tablet" }
  ID.fill(L, d, now + 90)
  T.eq(d.name, "My tablet"); T.eq(d.host, "Office-iPad")
  T.same(d.mdns, { name = "Office tablet", model = "iPad14,3", services = { "airplay", "companion" } })
  local changed = { mac = A, host = "New host", mdns = { name = "New name", services = {} } }
  ID.fill(L, changed, now + 91)
  T.eq(changed.host, "New host"); T.eq(changed.mdns.name, "New name"); T.eq(changed.mdns.model, nil)
  d = { mac = A }; ID.fill(L, d, now + 86400)
  T.eq(d.host, nil); T.same(d.mdns, { model = "iPad14,3", services = { "companion" } })
  ID.prune(L, now + 86460)
  T.eq(L.P.device_meta[A], nil)
end)

T.test("identity: prefer current DHCPv4, skip expired and private data, erase remembered metadata", function()
  local ID = require "lookout.analytics.identity"
  local L, now = start(T.tmpdir()), sys.time()
  local hosts, _, addresses = ID.leases(L, { { mac = A, hostname = "Office", ip = IP1 }, { mac = A, hostname = "Other", ip = "2001:db8::2" },
    { mac = B, hostname = "Expired", ip = IP2, expires = now - 10 } }, now)
  T.eq(hosts[IP2], nil); T.eq(addresses[B], nil)
  local d = { mac = A }; ID.fill(L, d, now); T.eq(d.host, "Office")
  local other = { mac = B, ip4 = IP1, host = "Office" }
  ID.fill(L, other, now); T.eq(other.host, nil)
  T.ok(Privacy.set(L, A, true)); T.eq(L.P.device_meta[A], nil)
  ID.announce(L, A, { name = "Private" }, now); T.eq(L.P.device_meta[A], nil)
  ID.announce(L, B, { name = "Bedroom" }, now); T.ok(L.P.device_meta[B])
  T.ok(Privacy.erase(L, B)); T.eq(L.P.device_meta[B], nil)
  T.eq(sys.loadjson(L.cfg.data_dir .. "/hist.json", {}).device_meta[B], nil)
end)

T.test("identity: conflicting device details retire old services at the same MAC", function()
  local ID = require "lookout.analytics.identity"
  local L, now = start(T.tmpdir()), sys.time()
  local function lease(host, ip)
    ID.leases(L, { { mac = A, hostname = host, ip = ip } }, now)
    local d = { mac = A, ip4 = ip }
    ID.fill(L, d, now)
    return d
  end
  lease("Office", IP1)
  ID.announce(L, A, { model = "Printer", services = { "printer" } }, now)
  T.eq(lease("office", IP2).mdns.model, "Printer")
  T.eq(lease("iPhone", IP2).mdns, nil)
  ID.announce(L, A, { model = "Printer", services = { "printer" } }, now)
  ID.announce(L, A, { model = "iPhone15,2" }, now)
  local d = { mac = A }
  ID.fill(L, d, now)
  T.same(d.mdns, { model = "iPhone15,2", services = {} })
end)

T.test("site history: only opted-in measured increments, with the remote address and a fresh baseline after erase", function()
  local L = start(T.tmpdir())
  local a = { proto = "tcp", src = IP1, dst = "198.51.100.1", sport = 1000, dport = 443, bytes_out = 100, bytes_in = 200 }
  L.probes.flows = { scan = function(_, visit) visit(a); return 1 end, limits = function() return {} end }
  local coverage = require "lookout.analytics.coverage"
  local good = coverage.good
  coverage.good = function() return true end
  US.init(L)
  L.perdom = false
  US.scan({}); a.bytes_out = 200; US.scan({})
  T.eq(Days.DAY.dev[A], nil)
  L.perdom = true
  a.bytes_out, a.bytes_in = 220, 240
  US.scan({})
  T.eq(Days.DAY.dev[A].flw, nil, "rows are kept beside the record, not in it")
  local f = Days.flows(A)[1]
  T.eq(f[4], a.dst); T.eq(f[7], 40); T.eq(f[8], 20)
  local reduced = require("lookout.sync.levels").day("devices", Days.DAY)
  T.eq(reduced.dev[A].flw, nil); T.eq(reduced.dev[A].dom, nil)
  T.ok(Privacy.erase(L, A))
  a.bytes_out = 500; US.scan({})
  T.eq(Days.DAY.dev[A], nil)
  a.bytes_out = 503; US.scan({})
  coverage.good = good
  T.eq(Days.flows(A)[1][8], 3)
end)

T.test("earlier day records keep host labels without exposing client IPs as destinations", function()
  start(T.tmpdir())
  local d = Days.daydev(A)
  d.dst2, d.ab2, d.dom2 = {}, { ["host.example"] = {} }, {}
  d.flw = { { 25, "", "host.example", IP1, "tcp", 443, 3, 1 }, { 10, "", "old.example", IP1, "tcp", 80, 1, 1 } }
  Days.rec_flow(A, "host.example", "198.51.100.1", "", "tcp", 443, 4, 2, 30)
  Days.rec_flow(A, "host.example", "198.51.100.1", "", "tcp", 443, 1, 2, 31)
  local rows = Days.flows(A)
  T.eq(rows[1][1], 10); T.eq(rows[2][4], "")
  T.eq(rows[3][4], "198.51.100.1"); T.eq(rows[3][7], 5)
  T.eq(d.remote_flows, true)
  local reduced = require("lookout.sync.levels").day("devices", Days.DAY).dev[A]
  T.eq(reduced.dst2, nil); T.eq(reduced.ab2, nil); T.eq(reduced.dom2, nil)
end)

T.test("full reset: refuse fallback, clear unsent uploads and keep only active device overrides", function()
  local L = start(T.tmpdir())
  local run, data = L.cfg.run_dir, L.cfg.data_dir
  sys.exec("mkdir -p " .. run .. "/q " .. data .. "/ins-days " .. data .. "/outbox/q-test/bad")
  sys.writef(run .. "/state.json", sys.json.stringify({ devices = { { mac = A } } }))
  sys.writef(data .. "/names.json", sys.json.stringify({ [A] = "Phone", ["icon:" .. A] = "icon", [B] = "Laptop" }))
  local paths = { run .. "/q/1.json", data .. "/outbox/q-test/bad/2.json", data .. "/days/2026-12-01.json", data .. "/ins-days/2026-01-01.json" }
  for _, p in ipairs(paths) do sys.writef(p, "{}") end
  S.state.fallback = true
  T.eq(Privacy.erase_all(L), nil)
  T.eq(sys.readf(paths[1]), "{}")
  S.state.fallback = false
  L.P.crash_sig = "previous dump"
  T.ok(Privacy.erase_all(L))
  for _, p in ipairs(paths) do T.eq(sys.readf(p), nil) end
  T.same(sys.loadjson(data .. "/names.json"), { [A] = "Phone", ["icon:" .. A] = "icon" })
  T.ok(sys.loadjson(data .. "/hist.json").reboot_ts)
  T.eq(sys.loadjson(data .. "/hist.json").crash_sig, "previous dump")
  T.ok(L.reset_restart)
end)
