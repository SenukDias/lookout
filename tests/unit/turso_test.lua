-- Cloud table layout 2 (plan 17.5, phase 8): sync/libsql.lua, the queue's layout 2 rows, the
-- `lookout sync` commands. The pure parts always run; the migration runs against a local
-- libSQL stand-in (dev/libsql-standin.py: SQLite behind the Hrana-over-HTTP API) that
-- dev/test.sh starts and passes as LOOKOUT_LIBSQL_URL. No real database is ever contacted.
local T = ...
local REPO = T.ROOT
package.path = REPO .. "/router/lib/?.lua;" .. package.path
local sys = require "lookout.sys"
sys.setup({})   -- live: real files and commands in temporary directories
local json = sys.json
local LS = require "lookout.sync.libsql"
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

------------------------------------------------------------------ pure
T.test("plan: three tables rebuilt with (router, key), four gain a defaulted router column, meta last", function()
  local info = { tables = {}, columns = {} }
  for _, t in ipairs(LS.ORDER) do info.tables[t] = true; info.columns[t] = { ts = true } end
  local p = LS.plan(info, "airtel")
  local sqls = {}
  for _, s in ipairs(p.steps) do sqls[#sqls + 1] = type(s) == "table" and s.sql or s end
  local all = table.concat(sqls, "\n")
  for _, t in ipairs({ "devices", "router", "days" }) do
    T.match(all, "CREATE TABLE " .. t .. "_v2 %(", t .. " rebuilt")
    T.match(all, "ALTER TABLE " .. t .. "_v2 RENAME TO " .. t)
  end
  for _, t in ipairs({ "dns", "flows", "traffic", "events" }) do
    T.match(all, "ALTER TABLE " .. t .. " ADD COLUMN router TEXT NOT NULL DEFAULT 'airtel'")
  end
  T.match(sqls[#sqls - 2], "VALUES %('layout', '2'%)")
  T.eq(#p.summary, 7)
  T.ok(not pcall(LS.plan, info, "x'; DROP TABLE dns; --"), "an id that is not [%w._-] is refused")
end)

T.test("batch: BEGIN, each step conditioned on the one before, COMMIT, ROLLBACK unless COMMIT ran", function()
  local b = LS.batch({ "A", { sql = "B", args = { "x", 3 } } })
  local s = b.batch.steps
  T.eq(#s, 5)
  T.eq(s[1].stmt.sql, "BEGIN IMMEDIATE"); T.eq(s[1].condition, nil)
  T.same(s[2].condition, { type = "ok", step = 0 })
  T.same(s[3].condition, { type = "ok", step = 1 })
  T.same(s[3].stmt.args, { { type = "text", value = "x" }, { type = "integer", value = "3" } })
  T.eq(s[4].stmt.sql, "COMMIT"); T.same(s[4].condition, { type = "ok", step = 2 })
  T.eq(s[5].stmt.sql, "ROLLBACK"); T.same(s[5].condition, { type = "not", cond = { type = "ok", step = 3 } })
end)

T.test("convert_stmt: queued layout 1 inserts gain the router; quoted '),(' and '' survive", function()
  local st = { sql = "INSERT INTO dns(ts,mac,ip,domain,app) VALUES (1,'aa','1.1.1.1','a),(b.com','x'),(2,NULL,'it''s','c.com',NULL)" }
  T.eq(LS.convert_stmt(st, "jio").sql,
    "INSERT INTO dns(ts,mac,ip,domain,app,router) VALUES (1,'aa','1.1.1.1','a),(b.com','x','jio'),(2,NULL,'it''s','c.com',NULL,'jio')")
  local d = { sql = "INSERT INTO devices(mac,name,host,ip,first_seen,last_seen) VALUES ('aa','n','h','i',1,2) ON CONFLICT(mac) DO UPDATE SET name=excluded.name" }
  T.eq(LS.convert_stmt(d, "jio").sql,
    "INSERT INTO devices(mac,name,host,ip,first_seen,last_seen,router) VALUES ('aa','n','h','i',1,2,'jio') ON CONFLICT(router, mac) DO UPDATE SET name=excluded.name")
  local r = { sql = "INSERT INTO router(ts,wan_rx,wan_tx,cpu,mem,conns,clients) VALUES (5,1,2,0.50,0.25,3,4) ON CONFLICT(ts) DO NOTHING" }
  T.match(LS.convert_stmt(r, "jio").sql, "ON CONFLICT%(router, ts%) DO NOTHING$")
  local days = { sql = "INSERT OR REPLACE INTO days(day, v, j, ts) VALUES (?, ?, ?, ?)", args = { { type = "text", value = "2026-12-01" }, 1, 2, 3 } }
  local c = LS.convert_stmt(days, "jio")
  T.eq(c.sql, "INSERT OR REPLACE INTO days(day, v, j, ts, router) VALUES (?, ?, ?, ?, ?)")
  T.same(c.args[5], { type = "text", value = "jio" })
  T.ok(LS.convert_stmt(c, "jio") == c, "already layout 2: unchanged")
  T.match(LS.convert_stmt({ sql = "CREATE TABLE IF NOT EXISTS days (day TEXT PRIMARY KEY, v INTEGER, j TEXT NOT NULL, ts INTEGER)" }, "jio").sql, "PRIMARY KEY %(router, day%)")
end)

T.test("queue: layout 1 output unchanged; layout 2 rows carry the router and keyed upserts", function()
  local d = T.tmpdir()
  local Q = dofile(REPO .. "/router/lib/lookout/sync/queue.lua")
  T.writef(d .. "/turso.env", "TURSO_URL=http://127.0.0.1:1\n")
  local cfg = { data_dir = d, run_dir = d .. "/run", router_id = "jio" }
  Q.init({ cfg = cfg })
  Q.uprow("devices", "aa:bb", "phone", "h", "1.2.3.4", 1, 2)
  Q.uprow("router", 10, 1, 2, 0.5, 0.25, 3, 4)
  Q.spill()
  local f1 = sys.ls(d .. "/run/q")[1]
  local r1 = json.parse(T.readf(d .. "/run/q/" .. f1)).requests
  local s1 = {}
  for _, r in ipairs(r1) do if r.stmt then s1[#s1 + 1] = r.stmt.sql end end
  table.sort(s1)
  T.eq(s1[1], "INSERT INTO devices(mac,name,host,ip,first_seen,last_seen) VALUES ('aa:bb','phone','h','1.2.3.4',1,2) ON CONFLICT(mac) DO UPDATE SET name=excluded.name, host=excluded.host, ip=excluded.ip, last_seen=excluded.last_seen")
  T.eq(s1[2], "INSERT INTO router(ts,wan_rx,wan_tx,cpu,mem,conns,clients) VALUES (10,1,2,0.50,0.25,3,4) ON CONFLICT(ts) DO NOTHING")
  -- the layout changes: the next spill writes layout 2 and rewrites what is still queued
  LS.save_layout(cfg, 2)
  os.rename(d .. "/run/q/" .. f1, d .. "/run/q/1.json")   -- both spills may share a millisecond name
  Q.uprow("events", 11, "aa:bb", "join", "x")
  Q.spill()
  local all = {}
  for _, f in ipairs(sys.ls(d .. "/run/q")) do
    for _, r in ipairs(json.parse(T.readf(d .. "/run/q/" .. f)).requests) do if r.stmt then all[#all + 1] = r.stmt.sql end end
  end
  table.sort(all)
  T.match(all[1], "^INSERT INTO devices%(mac,name,host,ip,first_seen,last_seen,router%) VALUES %(.*,'jio'%) ON CONFLICT%(router, mac%)")
  T.eq(all[2], "INSERT INTO events(ts,mac,kind,text,router) VALUES (11,'aa:bb','join','x','jio')")
  T.match(all[3], "ON CONFLICT%(router, ts%) DO NOTHING$")
end)

------------------------------------------------------------------ against the stand-in
local URL = os.getenv("LOOKOUT_LIBSQL_URL"); if URL == "" then URL = nil end
local function need() if not URL then T.skip("no libSQL stand-in (dev/test.sh starts one)") end end
local function ctl(path, body)
  local st, b = sys.http(URL .. path, { method = "POST", headers = { ["Content-Type"] = "application/json" }, body = body or "" })
  assert(st == 200, "stand-in " .. path .. ": " .. tostring(b))
  return b
end
local function query(sql, args) return json.parse(ctl("/_query", json.stringify({ sql = sql, args = args or {} }))).rows end
local function count(t, where) return query("SELECT count(*) FROM " .. t .. (where and (" WHERE " .. where) or ""))[1][1] end
local function cols(t)
  local o = {}
  for _, r in ipairs(query("SELECT name, pk FROM pragma_table_info('" .. t .. "') ORDER BY cid")) do o[#o + 1] = r[1] .. (r[2] > 0 and "*" .. r[2] or "") end
  return table.concat(o, ",")
end

-- a layout 1 database as the Airtel router has filled it: router/schema.sql plus the day uploads
local SEED = T.readf(REPO .. "/router/schema.sql") .. [[
CREATE TABLE IF NOT EXISTS days (day TEXT PRIMARY KEY, v INTEGER, j TEXT NOT NULL, ts INTEGER);
INSERT INTO devices VALUES ('aa:aa:aa:aa:aa:01','tv','tv.lan','192.168.1.10',100,200),('aa:aa:aa:aa:aa:02','phone',NULL,'192.168.1.11',110,210);
INSERT INTO router VALUES (1000,1,2,0.5,0.25,3,4),(1060,5,6,0.6,0.3,7,8),(1120,9,10,0.7,0.35,11,12);
INSERT INTO days VALUES ('2026-12-01',1,'{"rx":1}',2000),('2026-12-02',1,'{"rx":2}',3000);
INSERT INTO dns VALUES (1000,'aa:aa:aa:aa:aa:01','192.168.1.10','example.com','web'),(1001,NULL,'192.168.1.11','a.com',NULL);
INSERT INTO flows VALUES (1000,'aa:aa:aa:aa:aa:01','192.168.1.10','1.1.1.1','tcp',443,1234);
INSERT INTO traffic VALUES (1000,'aa:aa:aa:aa:aa:01',10,20,-50);
INSERT INTO events VALUES (1000,'aa:aa:aa:aa:aa:01','join','tv joined');
]]

local function base(extra)
  local d = T.tmpdir()
  os.execute("cp -R " .. q(REPO .. "/router/lib") .. " " .. q(d .. "/lib") .. " && mkdir -p " .. q(d .. "/run/q") .. " " .. q(d .. "/data"))
  T.writef(d .. "/lookout.conf", ("config lookout 'main'\n\toption profile 'generic'\n\toption run_dir '%s/run'\n\toption data_dir '%s/data'\n%s"):format(d, d, extra or ""))
  T.writef(d .. "/data/turso.env", "TURSO_URL=" .. URL .. "\nTURSO_TOKEN=test-token\n")
  return d
end
local function cli(d, args, stdin)
  local o = T.sh("cd " .. q(d) .. " && " .. (stdin and ("printf '%s\\n' " .. q(stdin) .. " | ") or "") ..
    "LOOKOUT_BASE=" .. q(d) .. " lua " .. q(REPO .. "/router/cli.lua") .. " " .. args .. (stdin and "" or " </dev/null") .. " 2>&1; echo \"rc=$?\"")
  local rc = tonumber(o:match("rc=(%d+)%s*$"))
  return (o:gsub("rc=%d+%s*$", "")), rc
end

T.test("sync upgrade: layout 1 -> 2 in one transaction; every row kept and labelled", function()
  need()
  ctl("/_reset", SEED)
  local d = base("\toption router_id 'jio1'\n")
  local o, rc = cli(d, "sync test")
  T.eq(rc, 0, o); T.match(o, "connection: ok"); T.match(o, "layout 1 %(before phase 8%)")
  T.match(o, "run `lookout sync upgrade`")
  T.eq(T.readf(d .. "/data/turso.layout"), nil, "sync test changes nothing on layout 1")
  o, rc = cli(d, "sync upgrade --yes --old-rows-router airtel")
  T.eq(rc, 0, o); T.match(o, "done: layout 2")
  T.match(o, "devices: rebuilt with %(router, mac%)")
  T.eq(T.readf(d .. "/data/turso.layout"), "2\n")
  -- keys and columns
  T.eq(cols("devices"), "router*1,mac*2,name,host,ip,first_seen,last_seen")
  T.eq(cols("router"), "router*1,ts*2,wan_rx,wan_tx,cpu,mem,conns,clients")
  T.eq(cols("days"), "router*1,day*2,v,j,ts")
  for _, t in ipairs({ "dns", "flows", "traffic", "events" }) do T.match(cols(t), ",router$", t) end
  -- rows: same counts, all labelled airtel, values intact
  local want = { devices = 2, router = 3, days = 2, dns = 2, flows = 1, traffic = 1, events = 1 }
  for t, n in pairs(want) do
    T.eq(count(t), n, t .. " rows")
    T.eq(count(t, "router = 'airtel'"), n, t .. " labelled")
  end
  T.same(query("SELECT mac, name, host, ip, first_seen, last_seen FROM devices ORDER BY mac"),
    { { "aa:aa:aa:aa:aa:01", "tv", "tv.lan", "192.168.1.10", 100, 200 }, { "aa:aa:aa:aa:aa:02", "phone", nil, "192.168.1.11", 110, 210 } })
  T.same(query("SELECT j FROM days WHERE day = '2026-12-02'"), { { '{"rx":2}' } })
  T.same(query("SELECT k, v FROM meta ORDER BY k")[1], { "layout", "2" })
  T.same(query("SELECT v FROM meta WHERE k = 'old_rows_router'"), { { "airtel" } })
  T.eq(count("sqlite_master", "name LIKE '%_v2'"), 0, "no leftover *_v2 tables")
  T.eq(count("sqlite_master", "type = 'index' AND name = 'dns_router_ts'"), 1)
  -- a second router can now write the same MAC and timestamp without a clash
  local c = LS.conf({ data_dir = d .. "/data", run_dir = d .. "/run" })
  T.ok(LS.execute(c, "INSERT INTO devices(router, mac, name) VALUES ('jio1', 'aa:aa:aa:aa:aa:01', 'tv')"))
  T.ok(LS.execute(c, "INSERT INTO router(router, ts) VALUES ('jio1', 1000)"))
  T.eq(count("devices"), 3)
  -- a layout 1 straggler (the old router before it learns the layout): plain rows get its id ...
  T.ok(LS.execute(c, "INSERT INTO dns(ts,mac,ip,domain,app) VALUES (2000,NULL,'x','late.com',NULL)"))
  T.same(query("SELECT router FROM dns WHERE domain = 'late.com'"), { { "airtel" } })
  -- ... keyed upserts are rejected with the text turso-send.sh looks for
  local ok, why = LS.execute(c, "INSERT INTO router(ts) VALUES (3000) ON CONFLICT(ts) DO NOTHING")
  T.ok(not ok); T.match(why, "ON CONFLICT clause")
  -- once more: nothing to do
  o, rc = cli(d, "sync upgrade --yes")
  T.eq(rc, 0, o); T.match(o, "nothing to do")
end)

T.test("sync upgrade: a failing step rolls everything back", function()
  need()
  ctl("/_reset", SEED)
  local before = {}
  for _, t in ipairs(LS.ORDER) do before[t] = cols(t) end
  ctl("/_fail", "^ALTER TABLE router_v2 RENAME")   -- late in the transaction: after devices was rebuilt
  local d = base()
  local o, rc = cli(d, "sync upgrade --yes --old-rows-router airtel")
  T.eq(rc, 1, o); T.match(o, "upgrade failed, nothing was changed"); T.match(o, "injected failure")
  for _, t in ipairs(LS.ORDER) do T.eq(cols(t), before[t], t .. " unchanged") end
  T.eq(count("sqlite_master", "name = 'meta' OR name LIKE '%_v2'"), 0, "no meta, no *_v2")
  T.eq(count("devices"), 2); T.eq(count("router"), 3); T.eq(count("days"), 2)
  T.eq(T.readf(d .. "/data/turso.layout"), nil)
  T.eq(sys.exists(d .. "/run/send.lock"), false, "send lock released")
  local _, log = sys.http(URL .. "/_log", {})
  T.match(log, "\nROLLBACK\n", "the batch ended in ROLLBACK")
  -- and with the failure cleared it goes through
  ctl("/_fail", "")
  o, rc = cli(d, "sync upgrade --yes --old-rows-router airtel")
  T.eq(rc, 0, o)
  T.eq(count("router", "router = 'airtel'"), 3)
end)

T.test("sync upgrade: asks first; anything but 'upgrade' changes nothing", function()
  need()
  ctl("/_reset", SEED)
  local d = base()
  local o, rc = cli(d, "sync upgrade --old-rows-router airtel", "yes")
  T.eq(rc, 1, o); T.match(o, "Type upgrade to continue"); T.match(o, "Export the database first"); T.match(o, "nothing changed")
  T.eq(count("sqlite_master", "name = 'meta'"), 0)
  o, rc = cli(d, "sync upgrade --old-rows-router airtel", "upgrade")
  T.eq(rc, 0, o); T.match(o, "done: layout 2")
end)

T.test("sync upgrade: an empty database gets layout 2 tables; queued batches are rewritten and accepted", function()
  need()
  ctl("/_reset", "")
  local d = base("\toption router_id 'jio1'\n")
  -- a layout 1 batch queued before the upgrade (as sync/queue.lua and insights.cloud write them)
  T.writef(d .. "/run/q/100.json", json.stringify({ requests = {
    { type = "execute", stmt = { sql = "INSERT INTO devices(mac,name,host,ip,first_seen,last_seen) VALUES ('aa:aa:aa:aa:aa:09','x',NULL,NULL,1,2) ON CONFLICT(mac) DO UPDATE SET name=excluded.name" } },
    { type = "execute", stmt = { sql = "INSERT INTO dns(ts,mac,ip,domain,app) VALUES (5,NULL,'1.2.3.4','q.com',NULL)" } },
    { type = "close" } } }))
  T.writef(d .. "/run/q/101d.json", json.stringify({ requests = {
    { type = "execute", stmt = { sql = "CREATE TABLE IF NOT EXISTS days (day TEXT PRIMARY KEY, v INTEGER, j TEXT NOT NULL, ts INTEGER)" } },
    { type = "execute", stmt = { sql = "INSERT OR REPLACE INTO days(day, v, j, ts) VALUES (?, ?, ?, ?)", args = {
      { type = "text", value = "2026-12-03" }, { type = "integer", value = "1" }, { type = "text", value = "{}" }, { type = "integer", value = "9" } } } },
    { type = "close" } } }))
  local o, rc = cli(d, "sync upgrade --yes")
  T.eq(rc, 0, o); T.match(o, "2 queued batch%(es%) rewritten")
  T.same(query("SELECT v FROM meta WHERE k = 'layout'"), { { "2" } })
  local c = LS.conf({ data_dir = d .. "/data", run_dir = d .. "/run" })
  for _, f in ipairs({ "100.json", "101d.json" }) do
    local r = LS.post(c, json.parse(T.readf(d .. "/run/q/" .. f)))
    for i, x in ipairs(r.results) do T.eq(x.type, "ok", f .. " request " .. i .. ": " .. json.stringify(x.error or {})) end
  end
  T.same(query("SELECT router, mac FROM devices"), { { "jio1", "aa:aa:aa:aa:aa:09" } })
  T.same(query("SELECT router, day FROM days"), { { "jio1", "2026-12-03" } })
  T.same(query("SELECT router FROM dns"), { { "jio1" } })
end)

T.test("sync test: a wrong token is an error, not a layout", function()
  need()
  ctl("/_reset", SEED)
  local d = base()
  T.writef(d .. "/data/turso.env", "TURSO_URL=" .. URL .. "\nTURSO_TOKEN=wrong\n")
  local o, rc = cli(d, "sync test")
  T.eq(rc, 1, o); T.match(o, "cannot reach the database: http_401")
end)

------------------------------------------------------------------ turso-send.sh on the Airtel-like PATH
-- The sender runs on the Airtel router's busybox-minimal firmware: no dirname, xargs, sort, ... It
-- is run here from a copy of the bundle layout (no LOOKOUT_BASE, so the base comes from $0) with
-- only the tools of tests/lib/minpath.lua on PATH and a stub `openssl` that answers like Turso.
local MP = require "minpath"
local function sender(resp)
  local d = T.tmpdir()
  os.execute("mkdir -p " .. q(d .. "/b/data") .. " " .. q(d .. "/run/q/bad") .. " " .. q(d .. "/stub"))
  os.execute("cp " .. q(REPO .. "/router/turso-send.sh") .. " " .. q(d .. "/b/turso-send.sh"))
  T.writef(d .. "/b/data/turso.env", "TURSO_URL=https://fixture.invalid\nTURSO_TOKEN=fixture-not-a-token\n")
  T.writef(d .. "/resp", resp)
  T.writef(d .. "/stub/openssl", "#!/bin/sh\n[ \"$1\" = version ] && { echo 'OpenSSL stub'; exit 0; }\necho \"$*\" > " .. q(d .. "/args") .. "\ncat > " .. q(d .. "/req") .. "\ncat " .. q(d .. "/resp") .. "\n")
  T.writef(d .. "/stub/logger", "#!/bin/sh\necho \"$*\" >> " .. q(d .. "/logger.out") .. "\n")
  os.execute("chmod 755 " .. q(d .. "/stub/openssl") .. " " .. q(d .. "/stub/logger"))
  local bin = MP.dir(nil, { openssl = d .. "/stub/openssl", logger = d .. "/stub/logger" })
  os.remove(bin .. "/curl")
  local function run(mode)
    return T.sh("cd " .. q(d) .. " && env -i LOOKOUT_HTTPS_CLIENT=" .. q(mode or "auto") .. " PATH=" .. q(bin) .. " LOOKOUT_RUN=" .. q(d .. "/run") ..
      " " .. q(bin .. "/sh") .. " b/turso-send.sh 2>&1; echo rc=$?")
  end
  local function ls(p) return T.sh("ls " .. q(d .. "/" .. p) .. " 2>/dev/null | tr '\\n' ' '") end
  return d, run, ls, bin
end
local OK_EXEC = '{"type":"ok","response":{"type":"execute","result":{"cols":[],"rows":[]}}}'
local OK_CLOSE = '{"type":"ok","response":{"type":"close"}}'
local REQ1 = '{"requests":[{"type":"execute"}]}'
local ERR2 = "HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[{"type":"error","error":{"message":"ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint"}}]}'

T.test("turso-send.sh (Airtel-like PATH): a layout 2 rejection switches the layout; bad/ keeps 5", function()
  local d, run, ls = sender(ERR2)
  for i = 1, 7 do T.writef(d .. "/run/q/bad/" .. i .. ".json", "{}"); os.execute("touch -d @" .. (1000 + i) .. " " .. q(d .. "/run/q/bad/" .. i .. ".json") .. " 2>/dev/null") end
  T.writef(d .. "/run/q/200.json", REQ1)
  local o = run()
  T.match(o, "rc=0", o); T.eq(o:gsub("rc=0%s*$", ""), "", "no error output (a missing tool prints 'not found')")
  T.eq(T.readf(d .. "/b/data/turso.layout"), "2\n")
  T.eq(ls("run/q/*.json"), "", "the batch left the queue")
  T.eq(#(T.sh("ls " .. q(d .. "/run/q/bad")):gsub("%s+$", "") .. "\n"):gsub("[^\n]", ""), 5, "bad/ pruned to 5 (no xargs)")
  T.match(T.readf(d .. "/logger.out") or "", "table layout 2")
  T.ok(not T.readf(d .. "/run/send.lock"), "lock removed")
end)

T.test("turso-send.sh (Airtel-like PATH): a day batch is kept for the next run; success removes a batch", function()
  local d, run = sender(ERR2)
  T.writef(d .. "/run/q/300d.json", REQ1)
  local o = run()
  T.eq(o:gsub("rc=0%s*$", ""), "", o)
  T.ok(T.readf(d .. "/run/q/300d.json"), "day batch kept")
  T.writef(d .. "/resp", "HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[' .. OK_EXEC .. ']}')
  o = run()
  T.eq(o:gsub("rc=0%s*$", ""), "", o)
  T.ok(not T.readf(d .. "/run/q/300d.json"), "sent and removed")
  T.match(T.readf(d .. "/run/sent.ok") or "", "^%d+")
end)

T.test("turso-send.sh (Airtel-like PATH): the certificate must match the host; port, prefix, and IPv4 verify_ip work", function()
  local d, run = sender("HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[' .. OK_EXEC .. ']}')
  T.writef(d .. "/run/q/400.json", REQ1)
  T.eq(run():gsub("rc=0%s*$", ""), "")
  T.match(T.readf(d .. "/args"), "%-connect fixture%.invalid:443 %-servername fixture%.invalid %-verify_hostname fixture%.invalid ")
  T.match(T.readf(d .. "/req"), "^POST /v2/pipeline HTTP/1%.1\r\nHost: fixture%.invalid\r\n")
  T.writef(d .. "/b/data/turso.env", "TURSO_URL=libsql://fixture.invalid:8443/sub\nTURSO_TOKEN=fixture-not-a-token\n")
  T.writef(d .. "/run/q/401.json", REQ1)
  T.eq(run():gsub("rc=0%s*$", ""), "")
  T.match(T.readf(d .. "/args"), "%-connect fixture%.invalid:8443 %-servername fixture%.invalid %-verify_hostname fixture%.invalid ")
  T.match(T.readf(d .. "/req"), "^POST /sub/v2/pipeline HTTP/1%.1\r\nHost: fixture%.invalid:8443\r\n")
  T.ok(not T.readf(d .. "/run/q/401.json"), "sent")
  -- IPv4 literal uses -verify_ip without -servername (RFC 6066 §3)
  T.writef(d .. "/b/data/turso.env", "TURSO_URL=https://127.0.0.1:8443\nTURSO_TOKEN=fixture-not-a-token\n")
  T.writef(d .. "/run/q/402.json", REQ1)
  T.eq(run():gsub("rc=0%s*$", ""), "")
  T.match(T.readf(d .. "/args"), "%-connect 127%.0%.0%.1:8443 %-verify_ip 127%.0%.0%.1 ")
  T.ok(not T.readf(d .. "/args"):find("%-servername"), "RFC 6066: no SNI for IPv4 literal")
end)

T.test("turso-send.sh (Airtel-like PATH): truncated, malformed, or invalid Hrana 200 responses keep the batch", function()
  local cases = {
    { "truncated content-length", "HTTP/1.1 200 OK\r\nContent-Length: 999\r\n\r\n" .. '{"results":[' .. OK_EXEC .. ',' .. OK_CLOSE .. ']}' },
    { "truncated chunked", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1b\r\n" .. '{"results":[' .. OK_EXEC .. ']}\r\n' },
    { "malformed json", "HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[{"type":"ok"' },
    { "short result count", "HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[' .. OK_EXEC .. ']}' },
    { "null result entry", "HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[null,' .. OK_CLOSE .. ']}' },
    { "bare ok without response", "HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[{"type":"ok"},{"type":"ok"}]}' },
    { "mismatched response type", "HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[' .. OK_CLOSE .. ',' .. OK_CLOSE .. ']}' },
    { "duplicate json key", "HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[{"type":"error","type":"ok","response":{"type":"execute"}},' .. OK_CLOSE .. ']}' },
    { "incomplete error response not moved to bad", "HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[{"type":"error","error":{"message":"half"}}]}' },
    { "4-digit status code", "HTTP/1.1 2000 OK\r\n\r\n" .. '{"results":[' .. OK_EXEC .. ',' .. OK_CLOSE .. ']}' },
    { "unsupported transfer-encoding", "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\n" .. '{"results":[' .. OK_EXEC .. ',' .. OK_CLOSE .. ']}' },
    { "invalid json number 01", "HTTP/1.1 200 OK\r\n\r\n" .. '{"x":01,"results":[' .. OK_EXEC .. ',' .. OK_CLOSE .. ']}' },
    { "deep nesting > 32", "HTTP/1.1 200 OK\r\n\r\n" .. string.rep("[", 40) .. string.rep("]", 40) },
    { "missing execute result", "HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[{"type":"ok","response":{"type":"execute"}},' .. OK_CLOSE .. ']}' },
    { "null execute result", "HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[{"type":"ok","response":{"type":"execute","result":null}},' .. OK_CLOSE .. ']}' },
    { "non-array execute cols", "HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[{"type":"ok","response":{"type":"execute","result":{"cols":{},"rows":[]}}},' .. OK_CLOSE .. ']}' },
    { "empty error object not quarantined", "HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[{"type":"error","error":{}},' .. OK_CLOSE .. ']}' },
    { "invalid utf-8 string bytes", "HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[{"type":"ok","response":{"type":"execute","result":{"cols":[],"rows":[["\255"]]}}},' .. OK_CLOSE .. ']}' },
    { "empty Transfer-Encoding with Content-Length", "HTTP/1.1 200 OK\r\nTransfer-Encoding: ,\r\nContent-Length: 2\r\n\r\n{}" },
  }
  for _, c in ipairs(cases) do
    local d, run = sender(c[2])
    T.writef(d .. "/run/q/500.json", '{"requests":[{"type":"execute"},{"type":"close"}]}')
    local o = run()
    T.eq(o:gsub("rc=0%s*$", ""), "", c[1])
    T.ok(T.readf(d .. "/run/q/500.json") ~= nil, c[1] .. ": batch must be kept")
    T.ok(T.readf(d .. "/run/q/bad/500.json") == nil, c[1] .. ": must not be quarantined to bad/")
    T.ok(T.readf(d .. "/run/sent.err") ~= nil, c[1] .. ": err written")
    T.ok(not T.readf(d .. "/run/send.lock"), c[1] .. ": lock released")
  end
  -- empty or malformed request batch must NOT be accepted/deleted
  for _, bad_req in ipairs({ '{"requests":[]}', '{malformed' }) do
    local d, run = sender("HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[' .. OK_EXEC .. ']}')
    T.writef(d .. "/run/q/501.json", bad_req)
    T.eq(run():gsub("rc=0%s*$", ""), "")
    T.ok(T.readf(d .. "/run/q/501.json") ~= nil, "bad batch file kept: " .. bad_req)
  end
end)

T.test("turso-send.sh (Airtel-like PATH): spaced JSON errors, errors past 64 KiB, valid chunked, and data-only turso.env", function()
  local d, run = sender("HTTP/1.1 200 OK\r\n\r\n" .. '{"results": [ { "type" : "error" , "error" : { "message" : "spaced fail" } } ]}')
  T.writef(d .. "/run/q/600.json", REQ1)
  T.eq(run():gsub("rc=0%s*$", ""), "")
  T.ok(T.readf(d .. "/run/q/bad/600.json") ~= nil, "spaced JSON error moved to bad/")
  T.match(T.readf(d .. "/logger.out") or "", "spaced fail")

  -- response > 64 KiB with an error at the end (old head -c 65536 missed this and deleted the batch!)
  local n = 1100
  local pad = string.rep(OK_EXEC .. ",", n)
  local big = '{"results":[' .. pad .. '{"type":"error","error":{"message":"late error"}}]}'
  T.ok(#big > 70000, "test payload exceeds 64 KiB")
  local d2, run2 = sender("HTTP/1.1 200 OK\r\n\r\n" .. big)
  T.writef(d2 .. "/run/q/601.json", '{"requests":[' .. string.rep('{"type":"execute"},', n) .. '{"type":"execute"}]}')
  T.eq(run2():gsub("rc=0%s*$", ""), "")
  T.ok(T.readf(d2 .. "/run/q/bad/601.json") ~= nil, "late error past 64 KiB caught")
  T.match(T.readf(d2 .. "/logger.out") or "", "late error")

  -- valid chunked 200 response succeeds and removes batch
  local body = '{"results":[' .. OK_EXEC .. ',' .. OK_CLOSE .. ']}'
  local chunked = string.format("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n%x\r\n%s\r\n0\r\n\r\n", #body, body)
  local d3, run3 = sender(chunked)
  T.writef(d3 .. "/run/q/602.json", '{"requests":[{"type":"execute"},{"type":"close"}]}')
  T.eq(run3():gsub("rc=0%s*$", ""), "")
  T.ok(not T.readf(d3 .. "/run/q/602.json"), "valid chunked batch removed")
  T.match(T.readf(d3 .. "/run/sent.ok") or "", "^%d+")

  -- turso.env is parsed as data, never sourced as shell code
  local d4, run4 = sender("HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[' .. OK_EXEC .. ']}')
  T.writef(d4 .. "/b/data/turso.env", "TURSO_URL=https://fixture.invalid\nTURSO_TOKEN=tok\ntouch " .. d4 .. "/pwned\n")
  T.writef(d4 .. "/run/q/603.json", REQ1)
  T.eq(run4():gsub("rc=0%s*$", ""), "")
  T.ok(not T.readf(d4 .. "/pwned"), "turso.env must not execute shell lines")
end)

T.test("turso-send.sh (Airtel-like PATH): IPv6 bracketed authority and process-group deadline cleanup", function()
  local d, run = sender("HTTP/1.1 200 OK\r\n\r\n" .. '{"results":[' .. OK_EXEC .. ']}')
  T.writef(d .. "/b/data/turso.env", "TURSO_URL=https://[fd00::1]:8443\nTURSO_TOKEN=fixture-not-a-token\n")
  T.writef(d .. "/run/q/700.json", REQ1)
  T.eq(run():gsub("rc=0%s*$", ""), "")
  T.match(T.readf(d .. "/args"), "%-connect %[fd00::1%]:8443 %-verify_ip fd00::1 ")
  T.ok(not T.readf(d .. "/args"):find("%-servername"), "RFC 6066: no SNI for IPv6 literal")
  T.match(T.readf(d .. "/req"), "\r\nHost: %[fd00::1%]:8443\r\n")

  -- hung openssl + spawned descendant are BOTH terminated by LOOKOUT_SEND_WAIT process-group kill
  T.writef(d .. "/stub/openssl", "#!/bin/sh\n[ \"$1\" = version ] && { echo 'OpenSSL stub'; exit 0; }\nsleep 20 &\necho $! > " .. q(d .. "/child.pid") .. "\nwait\n")
  T.writef(d .. "/run/q/701.json", REQ1)
  local bin = MP.dir(nil, { openssl = d .. "/stub/openssl", logger = d .. "/stub/logger" })
  os.remove(bin .. "/curl")
  local o = T.sh("cd " .. q(d) .. " && env -i PATH=" .. q(bin) .. " LOOKOUT_RUN=" .. q(d .. "/run") ..
    " LOOKOUT_SEND_WAIT=1 " .. q(bin .. "/sh") .. " b/turso-send.sh 2>&1; echo rc=$?")
  T.match(o, "rc=0", o)
  T.ok(T.readf(d .. "/run/q/701.json") ~= nil, "timed-out batch kept")
  T.ok(not T.readf(d .. "/run/send.lock"), "lock cleaned after deadline")
  local cpid = (T.readf(d .. "/child.pid") or ""):match("^(%d+)")
  T.ok(cpid ~= nil, "stub spawned descendant")
  local alive = T.sh("kill -0 " .. cpid .. " 2>/dev/null && echo yes || echo no"):gsub("%s+$", "")
  T.eq(alive, "no", "descendant sleep process killed with process group")
end)

T.test("turso-send.sh: curl alone, rejected and interrupted transfers stay queued", function()
  local d, run, _, bin = sender("")
  os.remove(bin .. "/openssl")
  T.writef(d .. "/b/data/turso.env", "TURSO_URL=turso://fixture.invalid:8443/db/\nTURSO_TOKEN=fixture-not-a-token\n")
  T.writef(d .. "/run/q/500.json", REQ1)
  run()
  T.match(T.readf(d .. "/run/sent.err"), "HTTPS client unavailable")
  T.writef(bin .. "/curl", [=[#!/bin/sh
if [ "$2" = "--version" ]; then echo "curl stub"; echo "Protocols: http https"; exit 0; fi
echo "$*" > args
cat > req
cat resp
[ ! -f fail ]
]=])
  os.execute("chmod 755 " .. q(bin .. "/curl"))
  T.writef(d .. "/resp", '{"results":[' .. OK_EXEC .. ']}\n200')
  run("openssl")
  T.ok(not T.readf(d .. "/args"), "forced OpenSSL never tries curl")
  T.writef(d .. "/resp", 'not a database\n200')
  run()
  T.match(T.readf(d .. "/run/sent.err"), "Invalid database response")
  T.writef(d .. "/resp", '{"results":[]}' .. string.rep(" ", 65536) .. '\n200')
  run()
  T.match(T.readf(d .. "/run/sent.err"), "Response too large")
  T.writef(d .. "/resp", 'denied\n401')
  run()
  T.match(T.readf(d .. "/run/sent.err"), "HTTP 401")
  T.ok(T.readf(d .. "/run/q/500.json"))
  T.writef(d .. "/resp", '{"results":[' .. OK_EXEC .. ']}\n200')
  T.writef(d .. "/fail", "yes")
  run()
  T.ok(T.readf(d .. "/run/q/500.json"))
  os.remove(d .. "/fail")
  run("curl")
  T.ok(not T.readf(d .. "/run/q/500.json"))
  T.match(T.readf(d .. "/args"), "https://fixture.invalid:8443/db/v2/pipeline")
  T.ok(not T.readf(d .. "/args"):find("fixture-not-a-token", 1, true))
  T.match(T.readf(d .. "/req"), "Authorization: Bearer fixture%-not%-a%-token")
  T.ok(T.readf(d .. "/run/sent.ok"))
end)

T.test("turso-send.sh: 5-arg mode with id 'turso' uses sent-turso.* and send-turso.lock, handles 1xx interim, stdout-close hang, and exact 64 KiB curl body", function()
  local d, _, _, bin = sender("HTTP/1.1 103 Early Hints\r\nLink: </x>\r\n\r\nHTTP/1.1 200 OK\r\n\r\n" .. '{"results":[' .. OK_EXEC .. ']}')
  T.writef(d .. "/b/data/sink-turso.tok", "tok-from-settings\n")
  T.writef(d .. "/run/q/800.json", REQ1)
  local o = T.sh("cd " .. q(d) .. " && env -i PATH=" .. q(bin) .. " LOOKOUT_RUN=" .. q(d .. "/run") ..
    " " .. q(bin .. "/sh") .. " b/turso-send.sh " .. q(d .. "/run/q") .. " " .. q(d .. "/b/data/sink-turso.tok") ..
    " https://fixture.invalid turso " .. q(d .. "/b/data/turso.layout") .. " 2>&1; echo rc=$?")
  T.match(o, "rc=0", o)
  T.ok(not T.readf(d .. "/run/q/800.json"), "5-arg turso batch sent across 103 Early Hints")
  T.ok(T.readf(d .. "/run/sent-turso.ok") ~= nil, "5-arg id=turso writes sent-turso.ok")
  T.ok(T.readf(d .. "/run/sent.ok") == nil, "5-arg id=turso does not write legacy sent.ok")
  T.ok(not T.readf(d .. "/run/send-turso.lock"), "send-turso.lock released")

  -- openssl closing stdout early and hanging must still hit LOOKOUT_SEND_WAIT deadline
  T.writef(d .. "/stub/openssl", "#!/bin/sh\n[ \"$1\" = version ] && { echo 'OpenSSL stub'; exit 0; }\nexec >/dev/null\nsleep 20 &\necho $! > " .. q(d .. "/hang.pid") .. "\nwait\n")
  T.writef(d .. "/run/q/801.json", REQ1)
  local t0 = os.time()
  local o2 = T.sh("cd " .. q(d) .. " && env -i PATH=" .. q(bin) .. " LOOKOUT_RUN=" .. q(d .. "/run") ..
    " LOOKOUT_SEND_WAIT=1 " .. q(bin .. "/sh") .. " b/turso-send.sh 2>&1; echo rc=$?")
  T.match(o2, "rc=0", o2)
  T.ok(os.time() - t0 <= 5, "deadline enforced after stdout closes")
  T.ok(T.readf(d .. "/run/q/801.json") ~= nil, "post-EOF hang batch kept")
  local hpid = (T.readf(d .. "/hang.pid") or ""):match("^(%d+)")
  if hpid then
    local alive = T.sh("kill -0 " .. hpid .. " 2>/dev/null && echo yes || echo no"):gsub("%s+$", "")
    T.eq(alive, "no", "post-EOF hang descendant killed")
  end

  -- exact 65536-byte curl body succeeds (4-byte status trailer allowed separately)
  local d2, run2, _, bin2 = sender("")
  os.remove(bin2 .. "/openssl")
  T.writef(bin2 .. "/curl", "#!/bin/sh\nif [ \"$2\" = \"--version\" ]; then echo 'curl stub'; echo 'Protocols: http https'; exit 0; fi\ncat >/dev/null\ncat resp\n")
  os.execute("chmod 755 " .. q(bin2 .. "/curl"))
  local core = '{"results":[' .. OK_EXEC .. ']}'
  local exact = core .. string.rep(" ", 65536 - #core)
  T.eq(#exact, 65536)
  T.writef(d2 .. "/resp", exact .. "\n200")
  T.writef(d2 .. "/run/q/802.json", REQ1)
  run2("curl")
  T.ok(not T.readf(d2 .. "/run/q/802.json"), "exact 65536-byte curl body accepted")
end)
