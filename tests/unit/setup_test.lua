-- Phase 7: the setup code (setupcode.lua), settings versions (migrate.lua), the wizard's draft,
-- plan and steps (setup.lua), the collector side (setupd.lua) and /api/setup/* (setup_api.lua)
-- against the shapes www/setup.js documents. The end-to-end test runs api.lua as uhttpd would and
-- a stand-in collector that answers the spool with setupd's handlers (the real doctor, in this
-- container), from claim to a finished apply.
local T = ...
local sys = require "lookout.sys"
local CODE = require "lookout.setupcode"
local SETUP = require "lookout.setup"
local S = require "lookout.settings"
local SPOOL = require "lookout.spool"
local MG = require "lookout.migrate"
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local json = sys.json
-- file mode as ls shows it (the images have no stat)
local function mode(p) return (T.sh("ls -l " .. q(p)):match("^(%S+)")) end

------------------------------------------------------------------ setup code
T.test("setup code: 128 bits as 26 Crockford base32 characters, printed in groups of five", function()
  T.eq(CODE.encode(string.rep("\0", 16)), string.rep("0", 26))
  T.eq(CODE.encode(string.rep("\255", 16)), string.rep("Z", 25) .. "W")   -- last character: 3 bits 111, padded: 11100
  local seen = {}
  for _ = 1, 20 do
    local c = CODE.new()
    T.ok(CODE.valid(c), c); T.eq(#c, 26)
    T.ok(c:match("^[0-9A-HJKMNP-TV-Z]+$"), "the UI's regex accepts it")
    T.ok(not seen[c], "random"); seen[c] = true
  end
  local c = "7KQ2M9XD4WFPR3TZH8CNV6JEP2"
  T.eq(CODE.pretty(c), "7kq2m-9xd4w-fpr3t-zh8cn-v6jep2")
  T.eq(CODE.norm("7kq2m-9xd4w fpr3t-zh8cn-v6jep2"), c)
  T.eq(CODE.norm("o1L"), "011")                      -- O, I, L read as 0, 1, 1
  local same = require("lookout.edge").same
  T.ok(same(c, c)); T.ok(not same(c, c:sub(1, 25) .. "3")); T.ok(not same("", ""))
end)

T.test("setup code file: mode 600, the old 32-hex format reads as no code", function()
  local d = T.tmpdir()
  local c = CODE.write(d .. "/etc/setup-token")
  T.ok(CODE.valid(c))
  T.eq(CODE.read(d .. "/etc/setup-token"), c)
  T.eq(mode(d .. "/etc/setup-token"), "-rw-------")
  T.writef(d .. "/old", string.rep("ab", 16) .. "\n")
  T.eq(CODE.read(d .. "/old"), nil)
end)

T.test("wrong codes: 5 within a minute from one address, then that address waits 60 s", function()
  local d = T.tmpdir()
  local A, B = "192.168.1.50", "192.168.1.60"
  T.eq(CODE.limit(d, 1000, A), nil)
  for i = 1, 4 do local left, r = CODE.fail(d, 1000 + i, A); T.eq(left, 5 - i); T.eq(r, nil) end
  local left, r = CODE.fail(d, 1005, A); T.eq(left, 0); T.eq(r, 60)
  T.eq(CODE.limit(d, 1006, A), 59)
  T.eq(CODE.limit(d, 1006, B), nil, "another device on the LAN is not locked out")
  T.eq((CODE.fail(d, 1006, B)), 4)
  T.eq(CODE.limit(d, 1065, A), nil)
  CODE.ok(d, B, 1066); T.eq((CODE.fail(d, 1067, B)), 4, "a right code clears that address")
  -- failures older than a minute do not count
  local d2 = T.tmpdir()
  for i = 1, 4 do CODE.fail(d2, 1000 + i, A) end
  local l2, r2 = CODE.fail(d2, 1100, A); T.eq(l2, 4); T.eq(r2, nil)
  -- bounded: many addresses keep at most LIMIT_CLIENTS entries, the newest
  local d3 = T.tmpdir()
  for i = 1, CODE.LIMIT_CLIENTS + 10 do CODE.fail(d3, 2000 + i, "10.0.0." .. i) end
  local n = 0; for _ in pairs(json.parse(T.readf(d3 .. "/limit.json"))) do n = n + 1 end
  T.eq(n, CODE.LIMIT_CLIENTS)
  T.eq((CODE.fail(d3, 2050, "10.0.0." .. (CODE.LIMIT_CLIENTS + 10))), 3, "the newest kept")
  -- the file of an older lookout (one global entry) reads as nothing counted
  T.writef(d2 .. "/limit.json", '{"fails":[1,2,3],"until":99999}')
  T.eq(CODE.limit(d2, 1000, A), nil)
end)

T.test("setup sessions: random ids as files, expire after 12 h", function()
  local d = T.tmpdir()
  local id = CODE.session_new(d)
  T.ok(id and #id == 32)
  T.ok(CODE.session_ok(d, id))
  T.ok(not CODE.session_ok(d, id, sys.time() + 13 * 3600))
  T.ok(not CODE.session_ok(d, "../../etc/passwd"))
  T.ok(not CODE.session_ok(d, string.rep("0", 32)))
  CODE.sessions_clear(d)
  T.ok(not CODE.session_ok(d, id))
end)

------------------------------------------------------------------ migration
local OLD = [[
# lookout settings (kept)
config lookout 'main'
	option profile 'airtel-aot5222zy'
	option data_dir '%s/data'

config server 'server'
	option port '8080'
]]

T.test("migrate: an install from before setup becomes setup complete (version 1), comments kept", function()
  local b = T.tmpdir()
  T.writef(b .. "/lookout.conf", OLD:format(b))
  local r = MG.run(b, { data_dir = b .. "/data", now = 1700000000, backup_dir = b .. "/backup" })
  T.eq(r.status, "migrated"); T.eq(r.from, 0); T.eq(r.to, 1)
  local t = T.readf(b .. "/lookout.conf")
  T.ok(t:find("# lookout settings (kept)", 1, true))
  local cfg = require("lookout.config").load({ base = b, quick = true })
  T.eq(cfg.setup_state, "complete"); T.eq(cfg.config_version, "1")
  T.ok(require("lookout.config").setup_complete(cfg))
  T.eq(T.readf(b .. "/backup/lookout.conf.v0"), OLD:format(b))
  -- a second run changes nothing
  T.eq(MG.run(b, { data_dir = b .. "/data" }).status, "current")
  -- a newer file is left alone
  T.writef(b .. "/lookout.conf", "config lookout 'main'\n\toption config_version '9'\n")
  T.eq(MG.run(b, {}).status, "newer")
  T.eq(T.readf(b .. "/lookout.conf"), "config lookout 'main'\n\toption config_version '9'\n")
end)

T.test("migrate: a new install keeps setup state new; the key moves to server.key_file", function()
  local b = T.tmpdir()
  os.execute("mkdir -p " .. q(b .. "/data") .. " " .. q(b .. "/etc"))
  T.writef(b .. "/lookout.conf", "config lookout 'main'\n\nconfig setup 'setup'\n\toption state 'new'\n")
  T.writef(b .. "/data/key", "abc123\n")
  local r = MG.run(b, { data_dir = b .. "/data", key_file = b .. "/etc/key" })
  T.eq(r.status, "migrated")
  local cfg = require("lookout.config").load({ base = b, quick = true })
  T.eq(cfg.setup_state, "new"); T.ok(not require("lookout.config").setup_complete(cfg))
  T.eq(T.readf(b .. "/etc/key"), "abc123\n")
  T.eq(mode(b .. "/etc/key"), "-rw-------")
end)

------------------------------------------------------------------ draft, plan, steps
local function inv_fixture(o)
  o = o or {}
  return {
    ts = 1, topology = "router",
    router = { firmware = "openwrt", pkg = o.pkg or "apk", online = o.online ~= false, overlay_free_kb = o.free or 50000, config_path = "/etc/config/lookout" },
    interfaces = { wan = { { name = "wan", device = "eth1", up = true, primary = true } }, lan = { { name = "lan", device = "br-lan", role = "lan" } }, wifi = {} },
    storage = { { path = o.dir or "/srv/lookout", kind = "flash", persistent = true, offered = true, recommended = true, free_bytes = 200 * 1048576, total_bytes = 400 * 1048576, warnings = {} },
                { path = "/tmp/lookout", kind = "ram", persistent = false, offered = true, free_bytes = 100 * 1048576, warnings = {} },
                { path = "/mnt/nor", kind = "flash_nor", persistent = true, offered = false, warnings = { "Small flash with limited rewrites." } } },
    installs = o.installs or {
      ["tcpdump-mini"] = { pkg = "tcpdump-mini", allowed = true, download_kb = 180, installed_kb = 420, restarts = {} },
      iw = { pkg = "iw", allowed = false, why = "offline", why_text = "Needs an internet connection." } },
  }
end
local REPORT = { tier = "full", topology = "router", router = {}, checks = {
  { id = "dns.source", status = "degraded", why = "logging_off", src = "dnsmasq", summary = "dnsmasq is running but query logging is off." },
  { id = "fw.block", status = "ok" }, { id = "capture.tool", status = "unavailable", summary = "No tcpdump.", fix = { cmd = "apk add tcpdump-mini" } },
  { id = "sys.runtime", status = "ok" } } }
local function draft(o)
  o = o or {}
  local d = { topology = "router", interfaces = { { name = "wan", role = "wan", primary = true }, { name = "lan", role = "lan" } },
              storage = { data_dir = o.dir or "/srv/lookout", preset = "standard", mode = "flash" },
              dns = { source = "dnsmasq", logging = true }, features = o.features or { dns = true },
              installs = o.installs or {}, downloads = o.downloads or { "geo" }, server = { port = 8080, listen = { "lan" }, password = o.password, auth = "key" }, tier = "full" }
  return d
end

T.test("clean_draft: every field checked; nothing a shell could misread gets through", function()
  T.ok(SETUP.clean_draft(draft({ password = "correct-horse-1" })))
  local function bad(mut, why)
    local d = draft({ password = "correct-horse-1" }); mut(d)
    local c, w = SETUP.clean_draft(d)
    T.eq(c, nil, why); T.ok(w, why)
  end
  bad(function(d) d.interfaces[1].name = "wan; reboot" end, "interface name")
  bad(function(d) d.interfaces[1].role = "root" end, "role")
  bad(function(d) d.storage.data_dir = "/srv/../etc" end, "data dir with ..")
  bad(function(d) d.storage.data_dir = "/srv/$(reboot)" end, "data dir with $()")
  bad(function(d) d.installs = { "dropbear" } end, "package not on the list")
  bad(function(d) d.server.password = "short" end, "short password")
  bad(function(d) d.server.password = "has'quote-0123" end, "quote in the password")
  bad(function(d) d.server.port = "80; x" end, "port")
  bad(function(d) d.features.dns = "yes" end, "feature not a bool")
  bad(function(d) d.downloads = { "firmware" } end, "download not on the list")
  local c = SETUP.clean_draft(draft({ features = { dns = true, made_up = true } }))
  T.eq(c.features.made_up, nil, "unknown features dropped")
  -- a page from before the switches went: the old ones are dropped, not refused
  c = SETUP.clean_draft(draft({ features = { dns = true, capture = true, block_devices = true, mdns = false, geo_map = true, insights = true, blackbox = true } }))
  T.ok(c, "an old draft still applies")
  T.same(c.features, { dns = true })
  T.eq(c.sync.enabled, false, "the wizard never turns sync on")
end)

T.test("plan: errors carry the step; installs refused when not offered or not allowed", function()
  local p = SETUP.plan(SETUP.clean_draft(draft()), REPORT, inv_fixture(), { state = "new" })
  T.eq(p.valid, false)
  T.eq(p.errors[1].field, "server.password"); T.eq(p.errors[1].step, "privacy")
  -- "Run setup again": no password keeps the current one
  p = SETUP.plan(SETUP.clean_draft(draft()), REPORT, inv_fixture(), { state = "complete" })
  T.eq(p.valid, true)
  p = SETUP.plan(SETUP.clean_draft(draft({ password = "correct-horse-1", dir = "/mnt/nor" })), REPORT, inv_fixture(), {})
  T.eq(p.valid, false); T.eq(p.errors[1].step, "storage")
  p = SETUP.plan(SETUP.clean_draft(draft({ password = "correct-horse-1", installs = { "iw" } })), REPORT, inv_fixture(), {})
  T.eq(p.valid, false); T.eq(p.errors[1].step, "router"); T.ok(p.errors[1].why:find("internet", 1, true))
  p = SETUP.plan(SETUP.clean_draft(draft({ password = "correct-horse-1", installs = { "tcpdump-mini" } })), REPORT, inv_fixture({ free = 300 }), {})
  T.eq(p.valid, false); T.ok(p.errors[1].why:find("only 300 KB", 1, true))
end)

T.test("plan: actions in the shape setup.js reads, restart last", function()
  local p = SETUP.plan(SETUP.clean_draft(draft({ password = "correct-horse-1", installs = { "tcpdump-mini" } })), REPORT, inv_fixture(), { state = "new" })
  T.eq(p.valid, true)
  local ids, by = {}, {}
  for _, a in ipairs(p.actions) do ids[#ids + 1] = a.id; by[a.id] = a; T.ok(a.text and a.impact, a.id) end
  T.eq(table.concat(ids, " "), "write_config data_dir password install:tcpdump-mini download_geo dns_restart restart")
  T.eq(by.write_config.consent, SETUP.NULL)
  T.eq(by["install:tcpdump-mini"].kind, "install"); T.eq(by["install:tcpdump-mini"].pkg, "tcpdump-mini")
  T.eq(by["install:tcpdump-mini"].consent, "install:tcpdump-mini")
  T.eq(table.concat(by.dns_restart.when, ","), "now,04:00,never")
  T.ok(p.config_preview:find("option state 'complete'", 1, true))
  T.ok(p.config_preview:find("option data_dir '/srv/lookout'", 1, true))
  T.ok(not p.config_preview:find("correct-horse", 1, true), "no password in the preview")
end)

T.test("estimate: a figure for every candidate and preset", function()
  local e = SETUP.estimate(SETUP.clean_draft(draft()), inv_fixture())
  T.eq(#e.candidates, 3)
  T.ok(e.flash_mb_day > 0)
  T.eq(e.candidates[2].presets.standard.ok, false, "memory only keeps 7 days")
  T.ok(e.candidates[1].presets.short.space_mb > 0)
end)

T.test("switches: only what changes what lookout does; the map data is a download, packet capture an install", function()
  -- the router decides three switches; nothing else is offered as one
  local rep = { tier = "full", topology = "router", router = { firmware = "openwrt", pkg = "apk" }, checks = {
    { id = "dns.source", status = "ok", src = "dnsmasq" }, { id = "adblock.engine", status = "ok" },
    { id = "fw.block", status = "ok" }, { id = "mdns.socket", status = "ok" }, { id = "crash.pstore", status = "ok" },
    { id = "capture.tool", status = "unavailable", summary = "No tcpdump." },
    { id = "geo.db", status = "unavailable", why = "geo_db_missing" }, { id = "sys.runtime", status = "ok" } } }
  local inv = inv_fixture()
  local r = SETUP.enrich(rep, inv)
  local keys = {}; for k in pairs(r.caps) do keys[#keys + 1] = k end; table.sort(keys)
  T.eq(table.concat(keys, " "), "adblock dns per_device_domains")
  T.same(r.proposal.features, { dns = true, per_device_domains = false, adblock = false })
  T.same(r.proposal.downloads, {})
  local geo; for _, c in ipairs(r.checks) do if c.id == "geo.db" then geo = c end end
  T.same(geo.download, { id = "geo", mb = 5 })
  -- no offer where the download cannot work: an access point, or no CA certificates
  inv.topology = "ap"
  for _, c in ipairs(SETUP.enrich(rep, inv).checks) do if c.id == "geo.db" then T.eq(c.download, nil); T.match(c.fix.text, "connects to the internet") end end
  inv.topology = "router"; rep.checks[8].status = "degraded"
  for _, c in ipairs(SETUP.enrich(rep, inv).checks) do if c.id == "geo.db" then T.eq(c.download, nil); T.match(c.fix.text, "ca%-bundle") end end
  -- the plan: the download only when chosen; no firewall table step (the collector makes it)
  local p = SETUP.plan(SETUP.clean_draft(draft({ password = "correct-horse-1", downloads = {} })), REPORT, inv_fixture(), {})
  for _, a in ipairs(p.actions) do T.ok(a.id ~= "download_geo" and a.id ~= "fw_table", a.id) end
  local e0 = SETUP.estimate(SETUP.clean_draft(draft({ downloads = {} })), inv_fixture())
  local e1 = SETUP.estimate(SETUP.clean_draft(draft({ downloads = { "geo" } })), inv_fixture())
  T.eq(e1.ram_mb - e0.ram_mb, 5); T.ok(e1.candidates[1].presets.short.space_mb > e0.candidates[1].presets.short.space_mb)
  -- the settings it writes: per-device site lists, and nothing for the removed switches
  local cfgtext = SETUP.plan(SETUP.clean_draft(draft({ password = "correct-horse-1", features = { dns = true, per_device_domains = true, capture = true, mdns = false } })), REPORT, inv_fixture(), {}).config_preview
  T.match(cfgtext, "option per_device_domains '1'")
  for _, k in ipairs({ "capture", "block_devices", "mdns", "geo_map", "insights", "blackbox" }) do T.ok(not cfgtext:find("option " .. k .. " ", 1, true), k) end
end)

T.test("switches: a config written by the old wizard still loads", function()
  local b = T.tmpdir()
  os.execute("mkdir -p " .. q(b .. "/data"))
  T.writef(b .. "/lookout.conf", ("config lookout 'main'\n\toption profile 'generic'\n\toption data_dir '%s/data'\n\toption config_version '1'\n\nconfig setup 'setup'\n\toption state 'complete'\n\nconfig features 'features'\n\toption per_device_domains '1'\n\toption capture '0'\n\toption block_devices '1'\n\toption mdns '1'\n\toption geo_map '1'\n\toption insights '0'\n\toption blackbox '1'\n"):format(b))
  local C = require "lookout.config"
  local cfg = C.load({ base = b })
  T.ok(C.setup_complete(cfg))
  T.same(C.read_features(b), { per_device_domains = true })
end)

-- a temporary tarball-style install for the steps: settings in <base>/lookout.conf
local function install(state)
  local b = T.tmpdir()
  os.execute("mkdir -p " .. q(b .. "/run/cmd") .. " " .. q(b .. "/data"))
  T.writef(b .. "/lookout.conf", ("config lookout 'main'\n\toption profile 'generic'\n\toption data_dir '%s/data'\n\toption run_dir '%s/run'\n\toption config_version '1'\n\nconfig setup 'setup'\n\toption state '%s'\n"):format(b, b, state or "new"))
  return b
end

T.test("plan: a completed setup can still turn on skipped DNS query logging", function()
  local b = install("complete")
  local st = S.load(b)
  S.set(st, "dns", "dns", "source", "dnsmasq")
  local inv = inv_fixture({ dir = b .. "/data" })
  local d = SETUP.clean_draft(SETUP.proposal(REPORT, inv, st))
  T.eq(d.features.dns, true); T.eq(d.dns.logging, false)
  local p = SETUP.plan(d, REPORT, inv, { state = "complete", settings = st })
  T.eq(p.valid, true)
  local job = SETUP.job_new("0123abcd", p, { "dns_restart" }, { dns_restart = "04:00" })
  local steps = {}; for _, s in ipairs(job.steps) do steps[s.id] = s end
  T.ok(steps.dns_restart, "offer to turn on query logging again")
  T.eq(steps.dns_restart.at, "04:00")
end)

T.test("steps: moving history keeps ad blocking enabled in the new folder", function()
  local b = install("complete")
  local st = S.load(b)
  S.set(st, "adblock", "adblock", "enabled", "1")
  T.ok(S.commit(st))
  T.writef(b .. "/data/adblock.on", "1")
  T.writef(b .. "/data/adblock.allow", "allowed.example\n")
  T.writef(b .. "/data/key", "correct-horse-1")
  local cfg = require("lookout.config").load({ base = b, quick = true })
  local inv = inv_fixture({ dir = b .. "/data2" })
  local d = SETUP.clean_draft(SETUP.proposal(REPORT, inv, st))
  local opts = { state = "complete", settings = st }
  for _, a in ipairs(SETUP.plan(d, REPORT, inv, opts).actions) do T.ok(a.id ~= "download_adblock") end
  d.storage.data_dir = b .. "/data2"
  local plan = SETUP.plan(d, REPORT, inv, opts)
  T.eq(plan.valid, true)
  local job = SETUP.job_new("0123abcd", plan, { "download_adblock" })
  local ctx = require("lookout.setupd").step_ctx(cfg, b, b .. "/run", d, {}, REPORT)
  ctx.inventory = inv
  SETUP.run_job(job, ctx)
  T.ok(SETUP.job_public(job).ok)
  local probe = require("lookout.probes.adblock_hosts")
  T.eq(probe.new({ cfg = { data_dir = d.storage.data_dir, run_dir = ctx.run } }):status().on, true)
  T.same(probe.new({ cfg = { data_dir = d.storage.data_dir, run_dir = ctx.run } }):status().allow, { "allowed.example" })

  local moved_cfg = require("lookout.config").load({ base = b, quick = true })
  T.ok(probe.new({ cfg = moved_cfg }):allow("allowed.example", false))
  local moved = S.load(b)
  inv = inv_fixture({ dir = b .. "/data" })
  d = SETUP.clean_draft(SETUP.proposal(REPORT, inv, moved))
  d.storage.data_dir = b .. "/data"
  plan = SETUP.plan(d, REPORT, inv, { state = "complete", settings = moved })
  T.eq(plan.valid, true)
  job = SETUP.job_new("0123abce", plan, { "download_adblock" })
  ctx = require("lookout.setupd").step_ctx(moved_cfg, b, b .. "/run", d, {}, REPORT)
  ctx.inventory = inv
  SETUP.run_job(job, ctx)
  T.ok(SETUP.job_public(job).ok)
  T.same(probe.new({ cfg = cfg }):status().allow, {}, "moving back must not unblock a re-blocked domain")
end)

T.test("steps: moving storage carries custom rules even with the download off", function()
  local b = install("complete")
  local old, data = b .. "/data", b .. "/new"
  T.writef(old .. "/adblock.deny", "blocked.example\n")
  local job = SETUP.job_new("0123abcd", { actions = {
    { id = "data_dir", text = "Create the data folder" },
  } }, {})
  SETUP.run_job(job, { base = b, run = b .. "/run", cfg = { data_dir = old },
    draft = { storage = { data_dir = data } } })
  T.ok(SETUP.job_public(job).ok)
  T.eq(T.readf(data .. "/adblock.deny"), "blocked.example\n")
  T.eq(T.readf(data .. "/adblock.on"), nil)
end)

T.test("steps: a missing history drive leaves the destination ad blocker allowlist intact", function()
  local b = install("complete")
  local data = b .. "/data"
  T.writef(data .. "/adblock.allow", "allowed.example\n")
  local job = SETUP.job_new("0123abcd", { actions = {
    { id = "download_adblock", text = "Download the block list", consent = "download_adblock" },
  } }, { "download_adblock" })
  SETUP.run_job(job, { base = b, run = b .. "/run", cfg = { data_dir = b .. "/missing-usb" },
    draft = { storage = { data_dir = data } } })
  T.ok(SETUP.job_public(job).ok)
  T.eq(T.readf(data .. "/adblock.allow"), "allowed.example\n")
end)

T.test("steps: reachable history with no allowlist clears stale destination exceptions", function()
  local b = install("complete")
  local old, data = b .. "/data", b .. "/new"
  sys.mkdir(data)
  T.writef(data .. "/adblock.allow", "allowed.example\n")
  local job = SETUP.job_new("0123abcd", { actions = {
    { id = "download_adblock", text = "Download the block list", consent = "download_adblock" },
  } }, { "download_adblock" })
  SETUP.run_job(job, { base = b, run = b .. "/run", cfg = { data_dir = old },
    draft = { storage = { data_dir = data } } })
  T.ok(SETUP.job_public(job).ok)
  T.eq(T.readf(data .. "/adblock.allow"), nil)
end)

T.test("steps: consent decides, 04:00 is scheduled (no cron), restart only after the rest", function()
  local b = install()
  local tok = CODE.write(b .. "/data/setup-token")
  T.ok(tok)
  local cfg = require("lookout.config").load({ base = b, quick = true })
  local d = SETUP.clean_draft(draft({ password = "correct-horse-1", dir = b .. "/data2", features = { dns = true } }))
  local inv = inv_fixture({ dir = b .. "/data2", installs = {} })
  local p = SETUP.plan(d, REPORT, inv, { state = "new" })
  T.eq(p.valid, true)
  local job = SETUP.job_new("0123abcd", p, { "dns_restart" }, { dns_restart = "04:00" })
  local ctx = require("lookout.setupd").step_ctx(cfg, b, b .. "/run", d, {}, REPORT, nil)
  T.eq(ctx.key_path, b .. "/data2/key", "tarball: the key goes into the chosen data dir")
  SETUP.run_job(job, ctx)
  local st = {}; for _, s in ipairs(job.steps) do st[s.id] = s.status end
  T.eq(st.write_config, "ok"); T.eq(st.data_dir, "ok"); T.eq(st.password, "ok")
  T.eq(st.dns_restart, "scheduled"); T.eq(st.restart, "ok")
  T.eq(T.readf(b .. "/data2/key"), "correct-horse-1")
  T.eq(mode(b .. "/data2/key"), "-rw-------")
  T.ok(not sys.exists(b .. "/data/setup-token"), "the setup code is deleted")
  local sched = json.parse(T.readf(b .. "/data/scheduled.json") or T.readf(ctx.sched_path))
  T.ok(sched.dns_restart > sys.time() and sched.dns_restart - sys.time() <= 86400)
  T.ok(ctx.restart)
  local c2 = require("lookout.config").load({ base = b, quick = true })
  T.eq(c2.setup_state, "complete"); T.eq(c2.data_dir, b .. "/data2")
  T.ok(T.readf(ctx.baseline_path), "baseline saved for the health banner")
  local pub = SETUP.job_public(job)
  T.eq(pub.done, true); T.eq(pub.ok, true)
  T.ok(not json.stringify(pub):find("correct-horse", 1, true), "no password in the job file")
end)

T.test("steps: a failed step holds the restart back; retry runs both again", function()
  local b = install()
  local cfg = require("lookout.config").load({ base = b, quick = true })
  local d = SETUP.clean_draft(draft({ password = "correct-horse-1", dir = "/proc/lookout-cannot", features = {} }))
  local inv = inv_fixture({ dir = "/proc/lookout-cannot", installs = {} })
  local job = SETUP.job_new("0123abce", SETUP.plan(d, REPORT, inv, {}), {}, nil)
  local ctx = require("lookout.setupd").step_ctx(cfg, b, b .. "/run", d, {}, REPORT, nil)
  ctx.key_path = b .. "/key"
  SETUP.run_job(job, ctx)
  local st = {}; for _, s in ipairs(job.steps) do st[s.id] = s end
  T.eq(st.data_dir.status, "failed"); T.eq(st.restart.status, "pending")
  T.ok(not ctx.restart)
  T.eq(require("lookout.config").load({ base = b, quick = true }).setup_state, "in_progress")
  local pub = SETUP.job_public(job)
  T.eq(pub.done, true, "the waiting restart does not keep the job open"); T.eq(pub.ok, false)
  for _, s in ipairs(pub.steps) do if s.id == "data_dir" then T.eq(s.required, true) end end
  T.eq(select(2, SETUP.skip(job)), "required", "the data folder cannot be left out")
  T.eq(st.data_dir.status, "failed")
  SETUP.retry(job)
  T.eq(st.data_dir.status, "pending"); T.eq(st.restart.status, "pending")
end)

T.test("steps: Continue without it leaves the failed optional step out and lets the restart run", function()
  local job = SETUP.run_job({ steps = { { id = "install:dropbear", status = "pending" }, { id = "restart", status = "pending" } } }, {})
  T.eq(job.steps[1].status, "failed"); T.eq(job.steps[2].status, "pending")
  T.eq(SETUP.job_public(job).done, true)
  T.ok(SETUP.skip(job))
  T.eq(job.steps[1].status, "skipped"); T.eq(job.steps[1].detail, "Left out: Not on the list of packages lookout installs.")
  T.eq(job.steps[2].status, "pending")
  local pub = SETUP.job_public(job)
  T.eq(pub.done, false, "the restart runs next"); T.eq(pub.ok, false)
end)

T.test("steps: a left-out DNS step names the command to run, not the Retry that is gone", function()
  -- a dnsmasq that keeps its old pid (survived) or is gone after the restart and the start (stopped)
  local function dns_job(after)
    local pids = { 100 }
    local probe = {}
    function probe:setup() return { changes = { "uci commit dhcp" }, restart = "/etc/init.d/dnsmasq restart" } end
    function probe:pids() local c = {}; for i, p in ipairs(pids) do c[i] = p end; return c end
    local exec, sleep, now, clock = sys.exec, sys.sleep, sys.now, 0
    sys.exec = function(cmd) if cmd:match("^/etc/init%.d/dnsmasq ") then pids = after end; return 0 end
    sys.sleep = function(s) clock = clock + s end
    sys.now = function() return clock end
    local ok, job = pcall(SETUP.run_job, { steps = { { id = "dns_restart", status = "pending" }, { id = "restart", status = "pending" } } }, { probes = { dns_setup = probe } })
    sys.exec, sys.sleep, sys.now = exec, sleep, now
    assert(ok, job)
    T.eq(job.steps[1].status, "failed"); T.match(job.steps[1].detail, "then retry%.$")
    T.ok(SETUP.skip(job))
    T.eq(job.steps[1].status, "skipped"); T.eq(job.steps[2].status, "pending")
    return job.steps[1].detail
  end
  T.eq(dns_job({ 100 }), "Left out: dnsmasq did not restart and still runs with its previous settings, so query logging is not on yet. Run /etc/init.d/dnsmasq restart on the router.")
  T.eq(dns_job({}), "Left out: dnsmasq stopped and did not start again, so new devices cannot get an address. Run /etc/init.d/dnsmasq start on the router.")
end)

T.test("install step: only packages on the list", function()
  local j = SETUP.run_job({ steps = { { id = "install:dropbear", status = "pending" } } }, {})
  T.eq(j.steps[1].status, "failed")
  T.eq(table.concat(SETUP.INSTALL_ALLOW, " "), "tcpdump-mini iw ca-bundle block-mount ethtool")
end)

T.test("package offers: refused on read-only vendor firmware; sizes from the package manager's dry run", function()
  local b = install()
  local rep = { checks = { { id = "capture.tool", status = "unavailable" } } }
  local inv = SETUP.inventory({ cfg = { base = b, data_dir = b .. "/data", run_dir = b .. "/run", P = { id = "acme", vendor = "Acme" } }, probes = {}, report = rep, base = b })
  T.eq(inv.router.firmware, "vendor")
  local o = inv.installs["tcpdump-mini"]
  T.eq(o.allowed, false); T.eq(o.why, "no_pkg_manager")
  -- on these images (apk on 25.12, opkg on 24.10) the dry run gives real sizes when the lists are there
  local pl = require("lookout.platform").open({ cfg = {} })
  T.ok(pl.manager == "apk" or pl.manager == "opkg")
  local sz = SETUP.pkg_sizes(pl, "tcpdump-mini")
  if sz and not sz.installed then T.ok(sz.download_kb > 0 and sz.installed_kb >= sz.download_kb, json.stringify(sz)) end
  T.eq(SETUP.pkg_sizes(pl, "dropbear"), nil, "only packages on the list")
end)

------------------------------------------------------------------ spool
T.test("spool: setup actions validate the draft on both sides", function()
  local b = install()
  local run = b .. "/run"
  local d = draft({ password = "correct-horse-1" })
  T.ok(SPOOL.submit(run, "setup_apply", { job = "0123abcd", draft = d, consents = { "dns_restart" }, schedule = { dns_restart = "now" } }))
  d.interfaces[1].name = "wan`id`"
  local id, why = SPOOL.submit(run, "setup_apply", { job = "0123abcd", draft = d })
  T.eq(id, nil); T.ok(tostring(why):find("draft", 1, true))
  T.eq((SPOOL.submit(run, "setup_apply", { job = "../x", draft = draft() })), nil)
  T.eq((SPOOL.submit(run, "setup_apply", { job = "0123abcd", draft = draft(), consents = { "a;b" } })), nil)
  T.eq((SPOOL.submit(run, "setup_apply", { job = "0123abcd", draft = draft(), schedule = { dns_restart = "03:00" } })), nil)
  -- a request written by hand that bypasses submit is refused by the collector too
  T.writef(run .. "/cmd/1-1-1-000001.json", json.stringify({ v = 1, action = "setup_apply", args = { job = "0123abcd", draft = { storage = { data_dir = "/x;y" } } } }))
  local reqs, bad = SPOOL.take(run)
  T.eq(#reqs, 1, "the valid one"); T.eq(#bad, 1)
end)

------------------------------------------------------------------ API (as uhttpd runs it) + a stand-in collector
local COLLECTOR = [[
package.path = os.getenv("REPO") .. "/router/lib/?.lua;" .. package.path
local sys = require "lookout.sys"
local base = os.getenv("LOOKOUT_BASE")
sys.setup({ own = { BASE = base } })
local cfg = require("lookout.config").load({ base = base })
local SD = require "lookout.setupd"
local RT = require("lookout.runtime").open(base, { cfg = cfg })
local report, probes
local function refresh()
  -- REPORT_FILE: a fixed doctor report and no probes (steps that need a probe fail)
  if os.getenv("REPORT_FILE") then report, probes = sys.loadjson(os.getenv("REPORT_FILE")), {}
  else report, probes = RT:doctor() end
  sys.writef(cfg.run_dir .. "/doctor.json", sys.json.stringify(report))
end
refresh()
local H = SD.handlers({ cfg = cfg, base = base, run = cfg.run_dir, refresh = refresh, report = function() return report end, probes = function() return probes end })
local SP = require "lookout.spool"
if os.getenv("BG") then
  -- as lookoutd in normal mode: the steps run in command-job.lua; wait for its answer
  local ids = {}
  local start = SP.starter({ run = cfg.run_dir, base = base, script = os.getenv("REPO") .. "/router/command-job.lua" })
  local n = SP.process(cfg.run_dir, H, { start = function(r) ids[#ids + 1] = r.id; return start(r) end })
  for _, id in ipairs(ids) do for _ = 1, 600 do if SP.result(cfg.run_dir, id) then break end; sys.sleep(0.1) end end
  print(n, #ids, SD.restart_wanted, SD.restart_asked(SD.paths(cfg)))
else
  print(SP.process(cfg.run_dir, H), SD.restart_wanted)
end
]]

local function env_api(b, method, name, o)
  o = o or {}
  local e = { "LOOKOUT_BASE=" .. q(b), "REQUEST_METHOD=" .. method, "SCRIPT_NAME=/api/setup", "PATH_INFO=/" .. name }
  if o.cookie then e[#e + 1] = "HTTP_COOKIE=" .. q(o.cookie) end
  if o.addr then e[#e + 1] = "REMOTE_ADDR=" .. q(o.addr) end
  if o.query then e[#e + 1] = "QUERY_STRING=" .. q(o.query) end
  local body = o.body and json.stringify(o.body) or ""
  if method == "POST" then e[#e + 1] = "CONTENT_TYPE=application/json"; e[#e + 1] = "CONTENT_LENGTH=" .. #body end
  local f = T.tmpdir() .. "/body"; T.writef(f, body)
  local out = T.sh("env -i PATH=$PATH " .. table.concat(e, " ") .. " lua " .. q(T.ROOT .. "/router/api.lua") .. " < " .. q(f) .. " 2>&1")
  local head, rest = out:match("^(.-)\r\n\r\n(.*)$")
  local ok, j = pcall(json.parse, rest or "")
  return tonumber((out:match("^Status: (%d+)"))), ok and j or rest, head or out
end
local function collector(b, report_file, bg)
  local sf = T.tmpdir() .. "/c.lua"; T.writef(sf, COLLECTOR)
  return T.sh((report_file and ("REPORT_FILE=" .. q(report_file) .. " ") or "") .. (bg and "BG=1 " or "") .. "REPO=" .. q(T.ROOT) .. " LOOKOUT_BASE=" .. q(b) .. " lua " .. q(sf) .. " 2>&1")
end

T.test("api: status and claim (403 left, 429 retry_s, 200 + HttpOnly cookie), POSTs need JSON", function()
  local b = install()
  local tok = CODE.write(b .. "/data/setup-token")
  local c, j = env_api(b, "GET", "status")
  T.eq(c, 200); T.eq(j.state, "new"); T.eq(j.wizard_version, 1); T.eq(j.auth.token, true); T.eq(j.session, false)
  T.ok(type(j.version) == "string" and type(j.auth.luci) == "boolean")
  c, j = env_api(b, "POST", "claim", { body = { token = "0000000000000000000000000Z" } })
  T.eq(c, 403); T.eq(j.error, "bad_token"); T.eq(j.left, 4)
  -- the dashboard API is closed until setup is complete
  local out = T.sh("env -i PATH=$PATH LOOKOUT_BASE=" .. q(b) .. " REQUEST_METHOD=GET QUERY_STRING=op=state lua " .. q(T.ROOT .. "/router/api.lua"))
  T.ok(out:match("^Status: 403"), out)
  local head
  c, j, head = env_api(b, "POST", "claim", { body = { token = CODE.pretty(tok):upper():gsub("0", "O") } })
  T.eq(c, 200, tostring(head)); T.eq(j.ok, true)
  local sid = head:match("Set%-Cookie: lookout_setup=(%x+); Path=/; HttpOnly; SameSite=Strict")
  T.ok(sid, head)
  c, j = env_api(b, "GET", "status", { cookie = "lookout_setup=" .. sid })
  T.eq(j.session, true)
  -- a browser with a session that mistypes is not counted
  for _ = 1, 6 do c, j = env_api(b, "POST", "claim", { cookie = "lookout_setup=" .. sid, body = { token = "nope" } }) end
  T.eq(c, 403); T.eq(j.left, 5)
  for _ = 1, 4 do env_api(b, "POST", "claim", { addr = "192.168.1.66", body = { token = "nope" } }) end
  c, j = env_api(b, "POST", "claim", { addr = "192.168.1.66", body = { token = "nope" } })
  T.eq(c, 429); T.eq(j.error, "rate_limited"); T.eq(j.retry_s, 60)
  c, j = env_api(b, "POST", "claim", { addr = "192.168.1.66", body = { token = tok } })
  T.eq(c, 429, "even the right code waits"); T.ok(j.retry_s > 0 and j.retry_s <= 60)
  c, j = env_api(b, "POST", "claim", { addr = "192.168.1.20", body = { token = tok } })
  T.eq(c, 200, "the owner's own device is not locked out by another one's guesses")
  -- no session, no setup calls
  c = env_api(b, "GET", "detect")
  T.eq(c, 401)
end)

T.test("api end to end: detect, interfaces, netdevs, storage, estimate, plan, apply, firstdata", function()
  local b = install()
  local tok = CODE.write(b .. "/data/setup-token")
  local _, _, head = env_api(b, "POST", "claim", { body = { token = tok } })
  local ck = "lookout_setup=" .. head:match("lookout_setup=(%x+)")
  -- detect: the API asks the collector (spool) and reports running until it has answered
  local c, j = env_api(b, "GET", "detect", { cookie = ck })
  T.eq(c, 200); T.eq(j.running, true); T.ok(j.total > 0)
  T.eq(#sys.ls(b .. "/run/cmd"), 1, "one spool request")
  collector(b)
  c, j = env_api(b, "GET", "detect", { cookie = ck })
  T.eq(c, 200); T.eq(j.running, false)
  T.eq(j.total, #j.checks)
  for _, x in ipairs(j.checks) do T.ok(type(x.label) == "string", x.id) end
  T.ok(j.router.firmware == "openwrt" or j.router.firmware == "vendor")
  T.ok(j.router.pkg == "apk" or j.router.pkg == "opkg")
  T.eq(type(j.router.online), "boolean"); T.ok(j.router.config_path)
  for _, f in ipairs(SETUP.FEATURES) do T.eq(type(j.caps[f].ok), "boolean", f) end
  T.ok(j.proposal and j.proposal.storage and j.proposal.storage.data_dir)
  c, j = env_api(b, "GET", "interfaces", { cookie = ck })
  T.eq(c, 200); T.ok(j.wan and j.lan and j.wifi)
  c, j = env_api(b, "GET", "netdevs", { cookie = ck })
  T.eq(c, 200); T.ok(#j.devs >= 1); T.ok(j.devs[1].name and j.devs[1].kind and j.devs[1].rx_bytes)
  c, j = env_api(b, "GET", "storage", { cookie = ck })
  T.eq(c, 200); T.ok(#j.candidates >= 1)
  local cand
  for _, x in ipairs(j.candidates) do if x.offered then cand = x; break end end
  T.ok(cand, "an offered storage place")
  for _, k in ipairs({ "path", "kind", "persistent", "writable", "recommended", "warnings", "label", "offered" }) do T.ok(cand[k] ~= nil, k) end
  -- the wizard's draft: the proposal, a password, and the data dir inside this test's install
  local _, det = env_api(b, "GET", "detect", { cookie = ck })
  local d = det.proposal
  d.server.password = "correct-horse-1"
  d.storage.data_dir = cand.path
  d.features = { dns = false, adblock = false }
  if #d.interfaces == 0 or not (function() for _, i in ipairs(d.interfaces) do if i.role == "wan" then return true end end end)() then
    d.interfaces[#d.interfaces + 1] = { name = "wan", kind = "logical", role = "wan", primary = true, origin = "manual" }
  end
  if not (function() for _, i in ipairs(d.interfaces) do if i.role == "lan" then return true end end end)() then
    d.interfaces[#d.interfaces + 1] = { name = "lan", kind = "logical", role = "lan", origin = "manual" }
  end
  c, j = env_api(b, "POST", "estimate", { cookie = ck, body = d })
  T.eq(c, 200); T.ok(j.candidates and j.flash_mb_day ~= nil)
  c, j = env_api(b, "POST", "plan", { cookie = ck, body = d })
  T.eq(c, 200); T.eq(j.valid, true, json.stringify(j.errors))
  T.eq(j.actions[#j.actions].id, "restart")
  -- a draft the router refuses comes back as plan errors, not a 500
  local bad = json.parse(json.stringify(d)); bad.interfaces[1].name = "x;y"
  c, j = env_api(b, "POST", "plan", { cookie = ck, body = bad })
  T.eq(c, 200); T.eq(j.valid, false)
  -- apply: a job id now, the steps through the collector, then the dashboard cookie
  c, j = env_api(b, "POST", "apply", { cookie = ck, body = { draft = d, consents = {}, schedule = { dns_restart = "now" } } })
  T.eq(c, 200); local job = j.job; T.ok(job and job:match("^%x+$"))
  c, j = env_api(b, "GET", "apply", { cookie = ck, query = "job=" .. job })
  T.eq(j.done, false)
  local spooled = T.readf(b .. "/run/cmd/" .. sys.ls(b .. "/run/cmd")[1])
  T.ok(spooled and spooled:find("correct-horse", 1, true) ~= nil, "the password travels in the spool file (RAM, the web user's dir)")
  local o = collector(b)
  T.ok(o:find("true", 1, true), "the collector wants a restart: " .. o)
  T.eq(#sys.ls(b .. "/run/cmd"), 0, "the request was read and deleted")
  local job_file = T.readf(b .. "/run/setup/job-" .. job .. ".json")
  T.ok(job_file and not job_file:find("correct-horse", 1, true))
  local head2
  c, j, head2 = env_api(b, "GET", "apply", { cookie = ck, query = "job=" .. job })
  T.eq(c, 200); T.eq(j.done, true); T.eq(j.ok, true, json.stringify(j.steps))
  for _, s in ipairs(j.steps) do T.ok(s.id and s.text and s.status, s.id) end
  T.ok(head2:find("Set-Cookie: lookout_key=correct-horse-1; Path=/; Max-Age=31536000; HttpOnly; SameSite=Strict", 1, true), head2)
  T.eq(require("lookout.config").load({ base = b, quick = true }).setup_state, "complete")
  T.ok(not sys.exists(b .. "/data/setup-token"))
  -- the handoff ended every setup session: the old cookie opens nothing now, not even the job
  for _, n in ipairs(sys.ls(b .. "/run/websetup")) do T.ok(not n:match("^s%-"), "session file left: " .. n) end
  T.eq((env_api(b, "GET", "detect", { cookie = ck })), 401)
  T.eq((env_api(b, "GET", "apply", { cookie = ck, query = "job=" .. job })), 401)
  c, j = env_api(b, "GET", "status", { cookie = ck }); T.eq(j.session, false)
  -- after setup: the dashboard cookie opens the setup calls ("Run setup again"); firstdata
  c, j = env_api(b, "GET", "status", { cookie = "lookout_key=correct-horse-1" })
  T.eq(j.state, "complete"); T.eq(j.session, true)
  c, j = env_api(b, "GET", "firstdata", { cookie = "lookout_key=correct-horse-1" })
  T.eq(c, 200)
  for _, k in ipairs({ "wan", "devices", "wifi", "dns", "storage", "history" }) do T.ok(j[k] and j[k].value, k) end
  T.eq(j.storage.ok, true)
  T.eq(type(j.installs), "table")
  local out = T.sh("env -i PATH=$PATH LOOKOUT_BASE=" .. q(b) .. " REQUEST_METHOD=GET QUERY_STRING=op=doctor HTTP_COOKIE=lookout_key=correct-horse-1 lua " .. q(T.ROOT .. "/router/api.lua"))
  T.ok(out:match("^Status: 200"), "the dashboard API opens after setup: " .. out:sub(1, 80))
end)

T.test("api: no-op and narrow Apply preserve completed Airtel setup settings", function()
  local b = install("complete")
  local st = S.load(b)
  S.set(st, "main", "lookout", "profile", "airtel-aot5222zy")
  S.set(st, "server", "server", "port", "8081")
  S.set(st, "server", "server", "listen", { "br0" })
  S.set(st, "history", "history", "days", "60")
  S.set(st, "history", "history", "insights_days", "47")
  S.set(st, "adblock", "adblock", "enabled", "1")
  T.writef(b .. "/data/adblock.on", "1")
  S.set(st, "wifi", "wifi", "ifname", { "wlan1" })
  S.add(st, "interface", nil, { name = "ppp111", role = "wan", kind = "device", primary = "1" })
  S.add(st, "interface", nil, { name = "br0", role = "lan", kind = "device", label = "Home" })
  T.ok(S.commit(st))
  T.writef(b .. "/data/key", "correct-horse-1\n")
  local before = T.readf(b .. "/lookout.conf")
  local rf = T.tmpdir() .. "/report.json"
  T.writef(rf, json.stringify(REPORT))
  local ck = "lookout_key=correct-horse-1"
  T.eq((env_api(b, "GET", "detect", { cookie = ck })), 200)
  collector(b, rf)
  local c, j = env_api(b, "GET", "detect", { cookie = ck })
  T.eq(c, 200); T.eq(j.running, false); T.eq(j.router.firmware, "vendor")
  local d = j.proposal
  T.eq(d.server.port, 8081); T.eq(d.server.listen[1], "br0")
  T.eq(d.interfaces[1].name, "ppp111"); T.eq(d.wifi[1].name, "wlan1")
  T.eq(d.storage.mode, "vendor"); T.eq(d.storage.data_dir, b .. "/data")
  T.eq(d.storage.preset, "current"); T.eq(d.storage.days, 60); T.eq(d.storage.insights_days, 47)
  T.eq(d.features.adblock, true)
  local function apply()
    c, j = env_api(b, "POST", "plan", { cookie = ck, body = d })
    T.eq(c, 200); T.eq(j.valid, true, json.stringify(j.errors))
    for _, a in ipairs(j.actions) do T.ok(a.id ~= "download_adblock" and a.id ~= "dns_restart") end
    c, j = env_api(b, "POST", "apply", { cookie = ck, body = { draft = d } })
    T.eq(c, 200)
    local job = j.job
    collector(b, rf)
    c, j = env_api(b, "GET", "apply", { cookie = ck, query = "job=" .. job })
    T.eq(c, 200); T.eq(j.ok, true, json.stringify(j))
  end
  apply()
  T.eq(T.readf(b .. "/lookout.conf"), before)
  d.storage.preset = "short"
  apply()
  local expected = before:gsub("days '60'", "days '7'"):gsub("insights_days '47'", "insights_days '7'")
  T.eq(T.readf(b .. "/lookout.conf"), expected)
end)

T.test("api: Run setup again with the dashboard key; a failed optional step keeps the wizard and the dashboard open", function()
  local b = install("complete")
  T.writef(b .. "/data/key", "correct-horse-1\n")
  T.writef(b .. "/run/state.json", '{"schema":2,"devices":[]}')
  local rf = T.tmpdir() .. "/report.json"
  T.writef(rf, json.stringify(REPORT))   -- dnsmasq with query logging off; no probes, so turning it on fails
  local ck = { cookie = "lookout_key=correct-horse-1" }
  local function dash() return (T.sh("env -i PATH=$PATH LOOKOUT_BASE=" .. q(b) .. " REQUEST_METHOD=GET QUERY_STRING=op=state HTTP_COOKIE=lookout_key=correct-horse-1 lua " .. q(T.ROOT .. "/router/api.lua")):match("^Status: (%d+)")) end
  local c = env_api(b, "GET", "detect", ck); T.eq(c, 200)
  collector(b, rf)
  local j
  c, j = env_api(b, "GET", "detect", ck); T.eq(c, 200); T.eq(j.running, false)
  local d = j.proposal
  d.interfaces = { { name = "wan", kind = "logical", role = "wan", primary = true, origin = "manual" }, { name = "lan", kind = "logical", role = "lan", origin = "manual" } }
  d.features = { dns = true }
  local _, sto = env_api(b, "GET", "storage", ck)
  for _, x in ipairs(sto.candidates) do if x.offered then d.storage.data_dir = x.path; break end end
  d.server.password = nil   -- the current password stays
  c, j = env_api(b, "POST", "plan", { cookie = ck.cookie, body = d })
  T.eq(c, 200); T.eq(j.valid, true, json.stringify(j.errors))
  local acts = {}; for _, a in ipairs(j.actions) do acts[a.id] = a end
  T.ok(acts.dns_restart, "the plan turns on query logging")
  c, j = env_api(b, "POST", "apply", { cookie = ck.cookie, body = { draft = d, consents = { "dns_restart" }, schedule = { dns_restart = "now" } } })
  T.eq(c, 200); local job = j.job
  collector(b, rf)
  c, j = env_api(b, "GET", "apply", { cookie = ck.cookie, query = "job=" .. job })
  T.eq(c, 200); T.eq(j.done, true); T.eq(j.ok, false)
  local st = {}; for _, s in ipairs(j.steps) do st[s.id] = s.status end
  T.eq(st.write_config, "ok"); T.eq(st.dns_restart, "failed"); T.eq(st.restart, "pending")
  T.eq(require("lookout.config").load({ base = b, quick = true }).setup_state, "complete", "a re-run keeps setup complete")
  -- the key still opens everything: status, detect, the job, retry, skip, and the dashboard
  c, j = env_api(b, "GET", "status", ck); T.eq(j.session, true)
  T.eq((env_api(b, "GET", "detect", ck)), 200)
  T.eq(dash(), "200", "the dashboard is not sent back to setup")
  c, j = env_api(b, "POST", "apply", { cookie = ck.cookie, body = { job = job, retry = true } }); T.eq(c, 200)
  collector(b, rf)
  c, j = env_api(b, "GET", "apply", { cookie = ck.cookie, query = "job=" .. job }); T.eq(c, 200); T.eq(j.ok, false)
  c, j = env_api(b, "POST", "apply", { cookie = ck.cookie, body = { job = job, skip = true } }); T.eq(c, 200)
  collector(b, rf)
  c, j = env_api(b, "GET", "apply", { cookie = ck.cookie, query = "job=" .. job })
  T.eq(c, 200); T.eq(j.done, true); T.eq(j.ok, true, json.stringify(j.steps))
  T.eq(dash(), "200")
end)

T.test("api: Run setup again in normal mode: the steps run in their own process, which asks the collector to restart", function()
  local b = install("complete")
  T.writef(b .. "/data/key", "correct-horse-1\n")
  T.writef(b .. "/run/state.json", '{"schema":2,"devices":[]}')
  local ck = { cookie = "lookout_key=correct-horse-1" }
  T.eq((env_api(b, "GET", "detect", ck)), 200)
  collector(b)
  local c, j = env_api(b, "GET", "detect", ck); T.eq(c, 200)
  local d = j.proposal
  d.interfaces = { { name = "wan", kind = "logical", role = "wan", primary = true, origin = "manual" }, { name = "lan", kind = "logical", role = "lan", origin = "manual" } }
  d.features = {}
  local _, sto = env_api(b, "GET", "storage", ck)
  for _, x in ipairs(sto.candidates) do if x.offered then d.storage.data_dir = x.path; break end end
  d.server.password = nil
  c, j = env_api(b, "POST", "apply", { cookie = ck.cookie, body = { draft = d, consents = {}, schedule = {} } })
  T.eq(c, 200); local job = j.job
  local out = collector(b, nil, true)
  T.match(out, "^1\t1\tfalse\ttrue", "handed over; this process did not run setup itself; the restart was asked for: " .. out)
  c, j = env_api(b, "GET", "apply", { cookie = ck.cookie, query = "job=" .. job })
  T.eq(c, 200); T.eq(j.done, true); T.eq(j.ok, true, json.stringify(j.steps))
  T.ok(not sys.exists(b .. "/run/setup/restart"), "the request to restart is taken once")
  T.eq(#(sys.ls(b .. "/run/cmd-done/private") or {}), 0, "the draft (password and all) is not left behind")
end)

T.test("api: after setup a setup session only collects the cookie for the job that finished it, briefly", function()
  local b = install("complete")
  T.writef(b .. "/data/key", "correct-horse-1\n")
  T.writef(b .. "/lookout.conf", T.readf(b .. "/lookout.conf") .. "\toption completed '" .. sys.time() .. "'\n")
  os.execute("mkdir -p " .. q(b .. "/run/websetup") .. " " .. q(b .. "/run/setup"))
  local sid = CODE.session_new(b .. "/run/websetup")
  local ck = "lookout_setup=" .. sid
  T.writef(b .. "/run/doctor.json", json.stringify(REPORT)); T.writef(b .. "/run/setup/inventory.json", json.stringify(inv_fixture()))
  T.writef(b .. "/run/websetup/last-job", "0123abcd")
  T.writef(b .. "/run/websetup/job-0123abcd", "1-2-3-abc")
  T.writef(b .. "/run/setup/job-0123abcd.json", json.stringify({ id = "0123abcd", kind = "setup", done = true, steps = { { id = "restart", text = "Restart", status = "ok" } } }))
  T.eq((env_api(b, "GET", "detect", { cookie = ck })), 401, "a session opens nothing once setup is complete")
  T.eq((env_api(b, "GET", "apply", { cookie = ck, query = "job=feedbeef" })), 401, "only the job that finished setup")
  local c, j, head = env_api(b, "GET", "apply", { cookie = ck, query = "job=0123abcd" })
  T.eq(c, 200); T.eq(j.ok, true)
  T.ok(head:find("Set-Cookie: lookout_key=correct-horse-1;", 1, true), head)
  T.ok(not CODE.session_ok(b .. "/run/websetup", sid), "the handoff ends the session")
  -- too late: a session left over from a setup that finished long ago
  local sid2 = CODE.session_new(b .. "/run/websetup")
  T.writef(b .. "/lookout.conf", (T.readf(b .. "/lookout.conf"):gsub("option completed '%d+'", "option completed '" .. (sys.time() - CODE.HANDOFF_S - 5) .. "'")))
  T.eq((env_api(b, "GET", "apply", { cookie = "lookout_setup=" .. sid2, query = "job=0123abcd" })), 401)
end)

------------------------------------------------------------------ lookoutd
T.test("lookoutd before setup records nothing; an old install migrates and records", function()
  local b = install()
  os.execute("cp -R " .. q(T.ROOT .. "/router/lib") .. " " .. q(b .. "/lib") .. " && cp " .. q(T.ROOT .. "/router/lookoutd.lua") .. " " .. q(b .. "/"))
  local o = T.sh("cd " .. q(b) .. " && LOOKOUT_BASE=" .. q(b) .. " LOOKOUT_TICKS=2 lua lookoutd.lua 2>&1")
  T.ok(not sys.exists(b .. "/run/state.json"), "no state document: " .. o)
  T.ok(not sys.exists(b .. "/data/hist.json"), "no history")
  T.ok(sys.exists(b .. "/run/doctor.json"), "the doctor ran for the wizard")
  T.ok(sys.exists(b .. "/run/setup/inventory.json"), "the inventory too")
  T.ok(not sys.exists(b .. "/run/collector.pid"), "pid file removed on a clean stop")
  -- an install from before setup (no setup section): migrated to complete, records
  local b2 = T.tmpdir()
  os.execute("mkdir -p " .. q(b2 .. "/data") .. " && cp -R " .. q(T.ROOT .. "/router/lib") .. " " .. q(b2 .. "/lib") .. " && cp " .. q(T.ROOT .. "/router/lookoutd.lua") .. " " .. q(b2 .. "/"))
  T.writef(b2 .. "/lookout.conf", ("config lookout 'main'\n\toption profile 'generic'\n\toption run_dir '%s/run'\n"):format(b2))
  os.execute("mkdir -p " .. q(b2 .. "/run") .. " && touch " .. q(b2 .. "/run/viewer"))   -- someone is looking: state.json is written
  o = T.sh("cd " .. q(b2) .. " && LOOKOUT_BASE=" .. q(b2) .. " LOOKOUT_TICKS=1 lua lookoutd.lua 2>&1")
  T.ok(sys.exists(b2 .. "/run/state.json"), "records: " .. o)
  T.ok(T.readf(b2 .. "/lookout.conf"):find("option state 'complete'", 1, true))
  T.ok(T.readf(b2 .. "/lookout.conf"):find("option config_version '1'", 1, true))
end)

T.test("setupd: a job lives in the job store, so retry and skip work after lookout restarts", function()
  local b = install()
  local cfg = require("lookout.config").load({ base = b, quick = true })
  local SD = require "lookout.setupd"
  local function handlers() return SD.handlers({ cfg = cfg, base = b, run = cfg.run_dir, report = function() return REPORT end, probes = function() return {} end }) end
  local JS = SD.jobs(SD.paths(cfg))
  -- what an apply left behind: an optional step failed, the restart waits for it; the draft
  -- (password included) waits in the store's private directory
  local j = assert(JS:create("0123abcd", "setup", { steps = { { id = "install:iw", text = "Install iw", status = "failed", detail = "no network" },
                                                           { id = "restart", text = "Restart", status = "pending", detail = "Waits for the steps that failed." } } }))
  j.done = true; JS:save(j)
  T.ok(JS:put_secret("0123abcd", { draft = SETUP.clean_draft(draft({ password = "correct-horse-1", dir = b .. "/data" })) }))
  T.ok(not T.readf(b .. "/run/setup/job-0123abcd.json"):find("correct-horse", 1, true), "the job file never holds the password")
  -- a new collector: no memory of the job, and it is not "restarted" away
  local H = handlers()
  T.eq(JS:read("0123abcd").error, nil)
  SD.restart_wanted = false
  local r = assert(H.setup_skip({ job = "0123abcd" }))
  T.eq(r.done, true); T.eq(r.ok, true, json.stringify(r.steps))
  T.eq(r.steps[1].status, "skipped"); T.eq(r.steps[2].status, "ok")
  T.eq(SD.restart_wanted, true); SD.restart_wanted = false
  T.eq(require("lookout.config").load({ base = b, quick = true }).setup_state, "complete")
  T.eq(JS:take_secret("0123abcd"), nil, "finished: the draft and its password are gone")
  T.eq(select(2, H.setup_retry({ job = "feedbeef" })), "no such job; apply again")
  -- a job the last collector was running when it stopped: finished as stopped, not left spinning
  local k = assert(JS:create("0123abce", "setup", { steps = { { id = "write_config", text = "Save", status = "running" } } }))
  k.pid = tonumber(T.sh("sh -c 'echo $$'"):match("%d+")); JS:save(k)
  handlers()
  local pub = SETUP.job_public(JS:read("0123abce"))
  T.eq(pub.done, true); T.eq(pub.ok, false); T.eq(pub.error, "stopped")
end)

T.test("api: Continue without it keeps polling after the collector takes the request", function()
  local b = install("complete")
  T.writef(b .. "/data/key", "correct-horse-1\n")
  local cfg = require("lookout.config").load({ base = b, quick = true })
  local SD = require "lookout.setupd"
  local JS = SD.jobs(SD.paths(cfg))
  local id = "0123abcd"
  local j = assert(JS:create(id, "setup", { steps = {
    { id = "download_geo", text = "Download map data", status = "failed" },
    { id = "restart", text = "Restart", status = "pending" },
  } }))
  j.done = true; JS:save(j)
  T.ok(JS:put_secret(id, { draft = SETUP.clean_draft(draft({ dir = b .. "/data" })) }))
  T.writef(b .. "/run/doctor.json", json.stringify(REPORT))
  T.writef(SD.paths(cfg).inventory, json.stringify(inv_fixture({ dir = b .. "/data" })))
  local ck = "lookout_key=correct-horse-1"
  local c, r = env_api(b, "POST", "apply", { cookie = ck, body = { job = id, skip = true } })
  T.eq(c, 200); T.eq(r.done, false)
  local function poll()
    local status, result = env_api(b, "GET", "apply", { cookie = ck, query = "job=" .. id })
    T.eq(status, 200)
    return result
  end
  local H = SD.handlers({ cfg = cfg, base = b, run = cfg.run_dir, report = function() return REPORT end, probes = function() return {} end })
  T.eq(SPOOL.process(cfg.run_dir, H, { start = function(req)
    T.eq(req.action, "setup_skip")
    T.eq(poll().done, false, "the old failed job is not the result of this skip")
    return false
  end }), 1)
  r = poll()
  T.eq(r.done, true); T.eq(r.ok, true)
  T.eq(r.steps[1].status, "skipped"); T.eq(r.steps[2].status, "ok")
  SD.restart_wanted = false
end)

T.test("health: changes since setup become banner items with the wizard step", function()
  local SD = require "lookout.setupd"
  local base = { router = { release = "24.10.4" }, checks = { { id = "wifi.stations", status = "ok" } } }
  local now_ = { router = { release = "25.12.6" }, checks = { { id = "wifi.stations", status = "unavailable", summary = "No Wi-Fi driver answers." },
                                                              { id = "sys.clock", status = "degraded" } } }
  local h = SD.health(now_, base, { migrate = { status = "newer" } })
  local by = {}; for _, x in ipairs(h) do by[x.id] = x end
  T.eq(by.firmware_changed.action, "setup:router")
  T.eq(by.lost_wifi_stations.level, "warn")
  T.ok(by.clock_unset); T.ok(by.config_newer)
  T.eq(#SD.health(base, base, {}), 0)
end)

------------------------------------------------------------------ lookout setup (no browser)
local function cli(b, args)
  local o = T.sh("cd " .. q(b) .. " && LOOKOUT_BASE=" .. q(b) .. " lua " .. q(T.ROOT .. "/router/cli.lua") .. " " .. args .. " </dev/null 2>&1; echo \"rc=$?\"")
  return (o:gsub("rc=%d+%s*$", "")), tonumber(o:match("rc=(%d+)%s*$"))
end
local function cli_install()
  local b = install()
  os.execute("cp -R " .. q(T.ROOT .. "/router/lib") .. " " .. q(b .. "/lib"))
  return b
end

-- the containers have no LAN: the answers name the interfaces (the plan refuses a draft without one)
local IFACES = { { name = "wan", kind = "logical", role = "wan", primary = true, origin = "manual" }, { name = "lan", kind = "logical", role = "lan", origin = "manual" } }

T.test("lookout setup --print-defaults, then --answers: the same draft and plan as the wizard", function()
  local b = cli_install()
  local o, rc = cli(b, "setup --print-defaults")
  T.eq(rc, 0, o)
  local j = json.parse(o)
  T.ok(j.draft and j.draft.storage and j.draft.storage.data_dir and j.draft.server, o)
  T.eq(j.schedule.dns_restart, "never")
  j.draft.server.password = "correct-horse-1"
  j.draft.interfaces = IFACES
  j.draft.features = { dns = false, adblock = false }
  j.consents = {}
  T.writef(b .. "/answers.json", json.stringify(j))
  local o2, rc2 = cli(b, "setup --answers " .. q(b .. "/answers.json"))
  T.eq(rc2, 0, o2)
  T.ok(o2:find("Setup complete", 1, true), o2)
  T.ok(not o2:find("correct-horse", 1, true), "a given password is not printed")
  local cfg = require("lookout.config").load({ base = b, quick = true })
  T.eq(cfg.setup_state, "complete"); T.eq(cfg.data_dir, j.draft.storage.data_dir)
  T.eq(T.readf(cfg.data_dir .. "/key"), "correct-horse-1")
end)

T.test("lookout setup: refuses what the plan refuses; without a password one is generated and shown once", function()
  local b = cli_install()
  local j = json.parse((cli(b, "setup --print-defaults")))
  local good = j.draft.storage.data_dir
  j.draft.interfaces = IFACES
  j.draft.features = { dns = false, adblock = false }
  j.draft.storage.data_dir = "/proc/nowhere"
  T.writef(b .. "/answers.json", json.stringify(j))
  local o2, rc2 = cli(b, "setup --answers " .. q(b .. "/answers.json"))
  T.eq(rc2, 2, o2); T.ok(o2:find("(storage)", 1, true), o2)
  T.eq(require("lookout.config").load({ base = b, quick = true }).setup_state, "new", "nothing changed")
  j.draft.storage.data_dir = good
  T.writef(b .. "/answers.json", json.stringify(j))
  local o3, rc3 = cli(b, "setup --answers " .. q(b .. "/answers.json"))
  T.eq(rc3, 0, o3)
  local pw = o3:match("Dashboard password: (%S+)")
  T.ok(pw and #pw == 20, o3)
  T.eq(T.readf(good .. "/key"), pw)
  -- --auto takes the detected draft as it is: here (no LAN in the container) the plan refuses it
  local b2 = cli_install()
  local o4, rc4 = cli(b2, "setup --auto")
  local haslan = false
  for _, i in ipairs(json.parse((cli(b2, "setup --print-defaults"))).draft.interfaces or {}) do if i.role == "lan" then haslan = true end end
  if haslan then T.eq(rc4, 0, o4)
  else T.eq(rc4, 2, o4); T.ok(o4:find("local network", 1, true), o4) end
end)

T.test("api: the setup gate reads the settings file, not the collector's config.json copy", function()
  local b = install("complete")
  T.writef(b .. "/data/key", "k3y-0123456789")
  -- the collector's copy says complete; the file says new (lookout setup --reset since)
  T.writef(b .. "/run/config.json", json.stringify({ run_dir = b .. "/run", data_dir = b .. "/data", base = b, setup_state = "complete" }))
  T.writef(b .. "/lookout.conf", (T.readf(b .. "/lookout.conf"):gsub("option state 'complete'", "option state 'new'")))
  local out = T.sh("env -i PATH=$PATH LOOKOUT_BASE=" .. q(b) .. " REQUEST_METHOD=GET QUERY_STRING=op=doctor HTTP_COOKIE=lookout_key=k3y-0123456789 lua " .. q(T.ROOT .. "/router/api.lua"))
  T.ok(out:match("^Status: 403"), out)
end)

T.test("setup api JSON: a table the answer holds twice is written both times (caps share a check's install offer)", function()
  local API = require "lookout.setup_api"
  local offer = { pkg = "tcpdump-mini", allowed = true, restarts = {} }
  local o = json.parse(API.encode({ checks = { { id = "capture.tool", install = offer } }, caps = { capture = { ok = false, install = offer, fix_text = SETUP.NULL } } }))
  T.eq(o.checks[1].install.pkg, "tcpdump-mini")
  T.eq(o.caps.capture.install.pkg, "tcpdump-mini")
  T.eq(o.caps.capture.install.allowed, true)
  T.eq(o.caps.capture.fix_text, nil)
end)

T.test("setup review fixes: adblock.on truth, disable_adblock, cfg.data_dir fallback, and unmasked stopped job", function()
  local b = install("complete")
  local alt = b .. "/usb-data"
  T.sh("mkdir -p " .. q(alt))
  -- Bug 5: no main.data_dir in settings; recommended USB stick must NOT steal data_dir on re-run
  local st = S.load(b)
  S.set(st, "main", "lookout", "data_dir", nil)
  S.set(st, "adblock", "adblock", "enabled", "0")
  T.ok(S.commit(st))
  -- Bug 2: dashboard toggled adblock.on on disk while settings still says enabled='0'
  T.writef(b .. "/data/adblock.on", "1")
  local cfg = { data_dir = b .. "/data", run_dir = b .. "/run", base = b }
  local inv = {
    topology = "router",
    interfaces = { wan = { { name = "wan", up = true, primary = true } }, lan = { { name = "lan", role = "lan" } }, wifi = {} },
    storage = {
      { path = alt, kind = "usb", persistent = true, offered = true, recommended = true, warnings = {} },
      { path = b .. "/data", kind = "flash", persistent = true, offered = true, recommended = false, warnings = {} },
    },
  }
  local prop = SETUP.proposal(REPORT, inv, S.load(b), cfg)
  T.eq(prop.storage.data_dir, b .. "/data", "falls back to cfg.data_dir instead of recommended USB")
  T.eq(prop.features.adblock, true, "reads adblock.on instead of adblock.enabled")

  -- Moving data_dir while adblock is on still schedules download_adblock
  local moved = SETUP.clean_draft(prop)
  moved.storage.data_dir = alt
  local has_dl = false
  for _, a in ipairs(SETUP.plan(moved, REPORT, inv, { state = "complete", settings = S.load(b), cfg = cfg }).actions) do
    if a.id == "download_adblock" then has_dl = true end
  end
  T.eq(has_dl, true, "moving data_dir schedules download_adblock")

  -- Bug 3: turning adblock off schedules disable_adblock and runs adblock.sh off
  local off_draft = SETUP.clean_draft(prop)
  off_draft.features.adblock = false
  local off_plan = SETUP.plan(off_draft, REPORT, inv, { state = "complete", settings = S.load(b), cfg = cfg })
  local has_dis = false
  for _, a in ipairs(off_plan.actions) do if a.id == "disable_adblock" then has_dis = true end end
  T.eq(has_dis, true, "turning adblock off plans disable_adblock")
  local ab_log = b .. "/ab.log"
  T.writef(b .. "/adblock.sh", "#!/bin/sh\necho \"$1:$LOOKOUT_DATA\" >> " .. q(ab_log) .. "\nrm -f \"$LOOKOUT_DATA/adblock.on\"\n")
  T.sh("chmod +x " .. q(b .. "/adblock.sh"))
  local job = SETUP.job_new("0123abcf", { actions = { { id = "disable_adblock", text = "Turn off the ad blocker", consent = SETUP.NULL } } }, {})
  SETUP.run_job(job, { cfg = cfg, base = b, run = b .. "/run", draft = off_draft, report = REPORT })
  T.eq(job.steps[1].status, "ok", job.steps[1].detail)
  T.eq(T.readf(b .. "/data/adblock.on"), nil, "adblock.on removed")
  T.eq(T.readf(ab_log), "off:" .. b .. "/data\n", "adblock.sh off ran")

  -- Bug 1: a job with error='stopped' and no spool outcome is NOT masked as pending
  local JS = require("lookout.jobs").store({ dir = b .. "/run/setup" })
  JS:prepare()
  JS:save({ id = "deadbeef", kind = "setup", done = true, ok = false, steps = { { id = "write_config", text = "Save settings", status = "ok" } }, error = "stopped" })
  T.sh("mkdir -p " .. q(b .. "/run/websetup"))
  T.writef(b .. "/run/websetup/job-deadbeef", "spool-id-missing")
  T.writef(b .. "/data/key", "correct-horse-1\n")
  T.writef(b .. "/run/doctor.json", json.stringify(REPORT))
  T.writef(b .. "/run/setup/inventory.json", json.stringify(inv))
  local c, j = env_api(b, "GET", "apply", { cookie = "lookout_key=correct-horse-1", query = "job=deadbeef" })
  T.eq(c, 200)
  T.eq(j.done, true, "stopped job stays done")
  T.eq(j.error, "stopped", "stopped job keeps error")
end)

T.test("steps: a data dir visible under a missing USB mount keeps the destination allowlist", function()
  local b = install("complete")
  local old = "/mnt/lookout-test-unmounted"
  sys.exec("mkdir -p " .. old)   -- the mountpoint dir exists on the root fs, the stick is absent
  local data = b .. "/data"
  T.writef(data .. "/adblock.allow", "allowed.example\n")
  local job = SETUP.job_new("0123abcd", { actions = {
    { id = "download_adblock", text = "Download the block list", consent = "download_adblock" },
  } }, { "download_adblock" })
  SETUP.run_job(job, { base = b, run = b .. "/run", cfg = { data_dir = old },
    draft = { storage = { data_dir = data } } })
  T.ok(SETUP.job_public(job).ok)
  T.eq(T.readf(data .. "/adblock.allow"), "allowed.example\n")
  sys.exec("rmdir " .. old)
end)

T.test("setup: one year needs a writable USB candidate and room for the selected features", function()
  local path = "/mnt/usb/lookout"
  local inv, d = inv_fixture({ dir = path }), draft({ dir = path, password = "correct-horse-1" })
  local c = inv.storage[1]
  d.storage.mode, d.storage.preset = "usb", "year"
  d = assert(SETUP.clean_draft(d))
  local function plan() return SETUP.plan(d, REPORT, inv, { state = "new" }) end
  c.free_bytes = 700 * 1048576
  T.eq(plan().valid, false, "a claimed USB mode cannot turn flash into a drive")
  c.kind = "usb"
  local est = SETUP.estimate(d, inv)
  T.ok(est.candidates[1].presets.year.ok)
  T.eq(est.candidates[2].presets.year.ok, false)
  T.eq(est.space_mb, 479.5)
  T.ok(plan().valid)
  d.features.per_device_domains = true
  T.eq(plan().valid, false, "larger per-device history no longer fits")
  c.free_bytes = 16000 * 1048576
  c.writable = false; T.eq(plan().valid, false)
  c.writable, c.kind = true, "usb_fat"
  T.ok(plan().valid)
  local st = SETUP.apply_config(S.load(nil, { backend = "memory" }), d)
  S.set(st, "setup", "setup", "state", "complete")
  T.eq(S.get(st, "history", "days"), "365")
  T.eq(S.get(st, "history", "insights_days"), "365")
  T.eq(S.get(st, "storage", "mode"), "usb")
  T.eq(SETUP.proposal(REPORT, inv, st).storage.preset, "year")
  T.eq(SETUP.proposal(REPORT, inv).storage.preset, "standard")
  d.storage.data_dir, d.storage.mode = inv.storage[2].path, "ram"
  T.eq(plan().valid, false)
end)
