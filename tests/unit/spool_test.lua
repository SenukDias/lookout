-- lib/lookout/commands.lua (the privileged actions: the fixed list, argument kinds, the root and
-- spool adapters), lib/lookout/spool.lua (the command spool, plan section 10) and
-- lib/lookout/actions.lua. Real files in a temp run dir; no replay (lookout's own files only).
local T = ...
local sys = require "lookout.sys"
local spool = require "lookout.spool"
local actions = require "lookout.actions"
local CMD = require "lookout.commands"
local validate = CMD.validate

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function fresh()
  local d = T.tmpdir()
  os.execute("mkdir -p " .. d .. "/run/cmd " .. d .. "/data")
  return d, d .. "/run", d .. "/data"
end
local function files(dir) local o = {}; for _, n in ipairs(sys.ls(dir)) do o[#o + 1] = n end; return o end

T.test("validate: the fixed list, argument kinds, optional and dropped arguments", function()
  T.same(validate("block", { mac = "02:00:5E:00:00:0A", extra = "x" }), { mac = "02:00:5e:00:00:0a" })
  T.eq(select(2, validate("block", { mac = "02:00:5e:00:00" })), "mac")
  T.eq(select(2, validate("shell", { cmd = "reboot" })), "action")
  T.eq(select(2, validate(nil, {})), "action")
  T.eq(select(2, validate("block", "02:00:5e:00:00:0a")), "args")
  T.same(validate("rename", { mac = "02:00:5e:00:00:0a", name = 'TV <"living">\n' }), { mac = "02:00:5e:00:00:0a", name = "TV living" })
  T.same(validate("rename", { mac = "02:00:5e:00:00:0a" }), { mac = "02:00:5e:00:00:0a" })
  T.eq(select(2, validate("rename", { mac = "02:00:5e:00:00:0a", device_type = "bogus" })), "device_type")
  T.same(validate("capture", { mac = "02:00:5e:00:00:0a", ip = "10.0.0.7" }), { mac = "02:00:5e:00:00:0a", ip = "10.0.0.7" })
  for _, ip in ipairs({ "10.0.0.256", "10.0.0", "010.0.0.1", "10.0.0.1; reboot" }) do
    T.eq(select(2, validate("capture", { mac = "02:00:5e:00:00:0a", ip = ip })), "ip", ip)
  end
  T.same(validate("adblock", { on = true }), { on = true })
  T.eq(select(2, validate("adblock", { on = "yes" })), "bool")
  T.same(validate("adblock_allow", { domain = " Ads.Example.COM " }), { domain = "ads.example.com" })
  T.eq(select(2, validate("adblock_allow", { domain = "a.com; rm -rf /" })), "domain")
  T.same(validate("adblock_update"), {})
  T.same(validate("wifi_save", { room = "  Kitchen ", band = "5", sig = "-61" }), { room = "Kitchen", band = "5", sig = -61 })
  T.eq(select(2, validate("wifi_save", { room = "", band = "5" })), "room")
end)

T.test("validate: Settings (features, cloud sync): typed, shape-checked, the rest dropped", function()
  T.same(validate("features", { set = { per_device_domains = true } }), { set = { per_device_domains = true } })
  T.eq(select(2, validate("features", { set = { per_device_domains = "1" } })), "per_device_domains must be a boolean")
  T.match(select(2, validate("features", { set = { ["sites; reboot"] = true } })), "^unknown feature sitesreboot")
  T.eq(select(2, validate("features", { set = {} })), "no feature given")
  T.eq(select(2, validate("features", {})), "features")
  local sink = { id = "home_db", label = "Home DB", type = "libsql", url = "libsql://db.example.com", level = "aggregate",
                 interval = "3600", enabled = true, header = "X-Extra: 1", token_file = "/etc/shadow", migrated_from = "x", extra = { 1 } }
  T.same(validate("sync_apply", { sink = sink, token = "abc.def-123", consents = { "sync_migrate" }, other = 1 }),
         { sink = { id = "home_db", label = "Home DB", type = "libsql", url = "libsql://db.example.com", level = "totals", interval = 3600,
                    enabled = true, header = "X-Extra: 1" }, token = "abc.def-123", consents = { "sync_migrate" } })
  T.same(validate("sync_test", { sink = { type = "metrics", enabled = "0" } }), { sink = { type = "metrics", enabled = false } })
  local function bad(field, value, why, extra)
    local s = { id = "a", type = "webhook", url = "https://h.example/x" }
    s[field] = value
    local args = { sink = s }
    for k, v in pairs(extra or {}) do args[k] = v end
    T.eq(select(2, validate("sync_apply", args)), why, field .. "=" .. tostring(value))
  end
  bad("id", "a; reboot", "id"); bad("id", string.rep("a", 25), "id"); bad("id", 7, "id")
  bad("type", "shell", "type"); bad("type", true, "type")
  bad("url", "https://h.example/$(reboot)", "url"); bad("url", "https://a b", "url"); bad("url", "no-scheme", "url")
  bad("url", string.rep("a", 301), "url"); bad("url", { "x" }, "url")
  bad("label", "line\nbreak", "label"); bad("label", string.rep("x", 41), "label")
  bad("header", "X-A: 1\r\nHost: evil", "header"); bad("header", "a\\b", "header")
  bad("level", "everything", "level"); bad("interval", "soon", "interval"); bad("enabled", "yes", "enabled")
  bad("id", "a", "token", { token = "has space" }); bad("id", "a", "token", { token = "tab\tch" })
  bad("id", "a", "token", { token = string.rep("t", 4097) }); bad("id", "a", "token", { token = "" })
  bad("id", "a", "consents", { consents = { "$(x)" } })
  T.eq(select(2, validate("sync_apply", { token = "t" })), "sink", "a draft is required")
  T.same(validate("sync_remove", { id = "home_db", forget_queue = true }), { id = "home_db", forget_queue = true })
  T.eq(select(2, validate("sync_remove", { id = "../x" })), "id")
  T.same(validate("sync_history", { from = "2026-01-02" }), { from = "2026-01-02" })
  T.same(validate("sync_history", {}), {})
  T.eq(select(2, validate("sync_history", { from = "2026-01-02; x" })), "date")
end)

T.test("validate: the VPN actions (device, connection, apply with its fields, jobs, key)", function()
  local PRIV, PUB = "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=", "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg="
  local M1 = "02:00:5e:00:00:0a"
  T.same(validate("vpn_device", { mac = M1:upper(), via = "c1", down = "inherit", dns = "vpn", x = 1 }), { mac = M1, via = "c1", down = "inherit", dns = "vpn" })
  T.same(validate("vpn_device", { mac = M1 }), { mac = M1 })
  T.eq(select(2, validate("vpn_device", { mac = M1, via = "$(reboot)" })), "id")
  T.eq(select(2, validate("vpn_device", { mac = M1, via = "c5" })), "id")
  T.eq(select(2, validate("vpn_device", { mac = M1, via = "c1", down = "maybe" })), "down")
  T.eq(select(2, validate("vpn_device", { mac = M1, via = "c1", dns = true })), "dns")
  T.same(validate("vpn_conn", { id = "c2", name = " Work ", down = "direct", dns = false, dns4 = { "10.0.0.1" } }),
         { id = "c2", name = "Work", down = "direct", dns = false, dns4 = { "10.0.0.1" } })
  T.eq(select(2, validate("vpn_conn", { id = "c2", down = "inherit" })), "down")
  T.eq(select(2, validate("vpn_conn", { id = "c2", dns4 = { "10.0.0.1; reboot" } })), "dns4")
  T.eq(select(2, validate("vpn_conn", { id = "c2", name = "it's" })), "name")
  local conf = { private_key = PRIV, addresses = { "10.2.0.2/32" }, public_key = PUB, endpoint_host = "vpn.example.net", endpoint_port = 51820,
                 allowed_all = true, PostUp = "iptables -F", Table = "off" }
  local c = validate("vpn_apply", { name = "Home VPN", conf = conf, consents = { "install", "fw_zone" }, newkey = false, shell = "x" })
  T.same(c, { name = "Home VPN", newkey = false, consents = { "install", "fw_zone" }, conf = { private_key = PRIV, addresses = { "10.2.0.2/32" }, dns4 = {},
              public_key = PUB, endpoint_host = "vpn.example.net", endpoint_port = 51820, allowed_all = true } }, "only the known fields go on")
  conf.private_key = PRIV:sub(1, 42) .. "'="
  T.eq(select(2, validate("vpn_apply", { name = "Home VPN", conf = conf })), "conf")
  conf.private_key = PRIV; conf.endpoint_host = "h`id`"
  T.eq(select(2, validate("vpn_apply", { name = "Home VPN", conf = conf })), "conf")
  T.eq(select(2, validate("vpn_apply", { name = "Home VPN" })), "conf")
  conf.endpoint_host = "vpn.example.net"
  T.eq(select(2, validate("vpn_apply", { name = "Home VPN", conf = conf, consents = { "routes" } })), "consents")
  T.same(validate("vpn_job", { verb = "remove", id = "c1", uninstall = true }), { verb = "remove", id = "c1", uninstall = true })
  T.eq(select(2, validate("vpn_job", { verb = "rm -rf" })), "verb")
  T.same(validate("vpn_keygen", { anything = 1 }), {})
end)

T.test("allowlist: one fixed list; every feature declares exactly its own actions, with handlers", function()
  local declared = {}
  for _, mod in ipairs(CMD.FEATURES) do
    for name in pairs(require(mod).COMMANDS) do
      T.eq(CMD.LIST[name], mod, name .. " declared by its listed feature")
      T.ok(not declared[name], name .. " declared once"); declared[name] = true
    end
  end
  for name, mod in pairs(CMD.LIST) do T.ok(declared[name], name .. " declared by " .. mod) end
  local H = CMD.handlers({ cfg = { run_dir = T.tmpdir() }, report = function() return {} end, probes = function() return {} end })
  for name in pairs(CMD.LIST) do T.eq(type(H[name]), "function", name .. " has a handler") end
  -- a feature that hands in a handler for a name it is not listed for stops the merge
  local ok, err = pcall(CMD.handlers, { cfg = { run_dir = T.tmpdir() } }, { ["lookout.remote.handlers"] = { block = function() end } })
  T.eq(ok, false); T.match(err, "^command block: handled by lookout.remote.handlers but listed for lookout.actions")
end)

-- The same actions through both adapters: the root one runs the handler in the request, the
-- spool one queues it in an in-memory transport whose "collector" runs the same handlers.
local function memory(H, collector_runs)
  local reqs, done, n = {}, {}, 0
  local Tm = {}
  function Tm.newid() n = n + 1; return "m-" .. n end
  function Tm.submit(_, action, args) local id = Tm.newid(); reqs[#reqs + 1] = { id = id, action = action, args = args }; return id end
  function Tm.pending(_, id) for _, r in ipairs(reqs) do if r.id == id then return true end end; return false end
  function Tm.result(_, id)
    if collector_runs then
      for _, r in ipairs(reqs) do local o = CMD.run(H[r.action], r.args, r); o.action = r.action; done[r.id] = o end
      reqs = {}
    end
    return done[id]
  end
  return Tm
end
local function clock()
  local t = 0
  return { now = function() return t end, sleep = function(s) t = t + s end, touch = function() return true end }
end

T.test("contract: the root and spool adapters answer every action the same way", function()
  local calls = {}
  local H = {
    rename = function(a) calls[#calls + 1] = "rename " .. a.mac; return { ok = true, name = a.name } end,
    kick = function() return nil, "station not found" end,
    block = function() error("boom") end,
    wifi_del = function() return { rooms = {} } end,
    sync_apply = function(a) return a.sink.id == "bad" and { ok = false, detail = "Enter the database token." } or { ok = false, need_consent = "sync_migrate" } end,
    sync_history = function(a) return a.from and { answer = { n = 3 } } or { status = "404 Not Found", error = "no libSQL destination" } end,
    remote_job = function(a) return a.kind == "cloudflare" and { job = "j-1" } or nil, "not_set_up" end,
    remote_logs = function() return { lines = { "a" } } end,
    remote_authkey = function() return { ok = true } end,
  }
  local root = CMD.new({ run = "/nonexistent", sys = clock(), root = true, handlers = H, transport = memory(H) })
  local queued = CMD.new({ run = "/nonexistent", sys = clock(), handlers = H, transport = memory(H, true) })
  local cases = {
    { "rename", { mac = "02:00:5E:00:00:0A", name = "TV <x>" }, "200 OK", { ok = true, name = "TV x" } },
    { "kick", { mac = "02:00:5e:00:00:0a" }, "400 Bad Request", { error = "station not found" } },
    { "block", { mac = "02:00:5e:00:00:0a" }, "400 Bad Request" },
    { "block", { mac = "nope" }, "400 Bad Request", { error = "mac" } },
    { "shell", { cmd = "reboot" }, "400 Bad Request", { error = "action" } },
    { "unblock", { mac = "02:00:5e:00:00:0a" }, "400 Bad Request", { error = "unsupported" } },
    { "wifi_del", { room = "Hall" }, "200 OK", { rooms = {} } },
    { "sync_apply", { sink = { id = "bad" } }, "400 Bad Request", { ok = false, detail = "Enter the database token." } },
    { "sync_apply", { sink = { id = "x" } }, "200 OK", { ok = false, need_consent = "sync_migrate" } },
    { "sync_history", {}, "404 Not Found", { error = "no libSQL destination" } },
    { "sync_history", { from = "2026-01-02" }, "200 OK", { n = 3 } },
    { "remote_job", { kind = "cloudflare", verb = "check" }, "202 Accepted", { job = "j-1" } },
    { "remote_job", { kind = "tailscale", verb = "connect" }, "409 Conflict", { error = "not_set_up" } },
    { "remote_job", { kind = "zerotier", verb = "connect" }, "400 Bad Request", { error = "kind" } },
    { "remote_logs", { kind = "tailscale" }, "200 OK", { lines = { "a" } } },
    { "remote_authkey", { kind = "tailscale", job = "j-1", authkey = "tskey-a-1" }, "200 OK", { ok = true } },
  }
  for _, c in ipairs(cases) do
    local s1, b1 = root.dispatch(c[1], c[2])
    local s2, b2 = queued.dispatch(c[1], c[2])
    T.eq(s1, c[3], c[1] .. " (root)"); T.eq(s2, c[3], c[1] .. " (spool)")
    T.same(b1, b2, c[1] .. ": the same body either way")
    if c[4] then T.same(b1, c[4], c[1]) end
  end
  T.match(select(2, root.dispatch("block", { mac = "02:00:5e:00:00:0a" })).error, "^failed: .*boom")
  T.same(calls, { "rename 02:00:5e:00:00:0a", "rename 02:00:5e:00:00:0a" })
end)

T.test("contract: not run within the wait, each action answers 202 its own way; op=result follows up", function()
  local H = { rename = function(a) return { ok = true, name = a.name } end }
  local Tm = memory(H)
  local D = CMD.new({ run = "/nonexistent", sys = clock(), handlers = H, transport = Tm, wait = 1 })
  local st, b = D.dispatch("rename", { mac = "02:00:5e:00:00:0a", name = "TV" })
  T.eq(st, "202 Accepted"); T.match(b.queued, "^m%-")
  T.eq(D.pending(b.queued), true)
  T.same({ D.result(b.queued) }, { "202 Accepted", { queued = b.queued } })
  T.same({ D.dispatch("remote_job", { kind = "tailscale", verb = "check" }) }, { "202 Accepted", { job = "m-2" } })
  T.same({ D.dispatch("remote_logs", { kind = "tailscale" }) }, { "202 Accepted", { lines = {}, pending = true } })
  T.same({ D.dispatch("remote_authkey", { kind = "tailscale", job = "m-1", authkey = "tskey-a-1" }) }, { "200 OK", { ok = true } })
  local ran = Tm.result(nil, "none")   -- nothing ran yet
  T.eq(ran, nil)
  local Tr = memory(H, true)
  local D2 = CMD.new({ run = "/nonexistent", sys = clock(), handlers = H, transport = Tr, wait = 0 })
  local id = Tr.submit(nil, "rename", { mac = "02:00:5e:00:00:0a", name = "TV" })
  T.same({ D2.result(id) }, { "200 OK", { ok = true, name = "TV" } })
  T.same({ D2.result("../x") }, { "400 Bad Request", { error = "id" } })
  -- setup's actions always go to the collector, even as root
  local D3 = CMD.new({ run = "/nonexistent", sys = clock(), root = true, handlers = {}, transport = memory({}), wait = 0 })
  T.ok(D3.call("setup_detect", {}).queued, "queued, not run in the request")
  -- an unwritable queue
  local D4 = CMD.new({ run = "/nonexistent", sys = clock(), transport = { submit = function() return nil, "spool" end } })
  T.same({ D4.dispatch("rename", { mac = "02:00:5e:00:00:0a" }) }, { "503 Service Unavailable", { error = "spool" } })
end)

T.test("contract: the VPN jobs answer 202 { job }, 409 busy / vendor firmware, 400 the rest, both adapters", function()
  local H = {
    vpn_apply = function(a) if a.name == "busy" then return nil, "busy" end; if a.name == "full" then return nil, "vpn_full" end; return { job = "j-9" } end,
    vpn_job = function() return nil, "vendor_firmware" end,
    vpn_keygen = function() return { public_key = "k" } end,
    vpn_device = function() return nil, "vpn_not_ready" end,
  }
  local root = CMD.new({ run = "/nonexistent", sys = clock(), root = true, handlers = H, transport = memory(H) })
  local queued = CMD.new({ run = "/nonexistent", sys = clock(), handlers = H, transport = memory(H, true) })
  local conf = { private_key = "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=", addresses = { "10.2.0.2/32" }, public_key = "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=",
                 endpoint_host = "vpn.example.net", endpoint_port = 51820, allowed_all = true }
  for _, c in ipairs({
    { "vpn_apply", { name = "Home", conf = conf }, "202 Accepted", { job = "j-9" } },
    { "vpn_apply", { name = "busy", conf = conf }, "409 Conflict", { error = "busy" } },
    { "vpn_apply", { name = "full", conf = conf }, "400 Bad Request", { error = "vpn_full" } },
    { "vpn_apply", { name = "Home", conf = { private_key = "x" } }, "400 Bad Request", { error = "conf" } },
    { "vpn_job", { verb = "check" }, "409 Conflict", { error = "vendor_firmware" } },
    { "vpn_keygen", {}, "200 OK", { public_key = "k" } },
    { "vpn_device", { mac = "02:00:5e:00:00:0a", via = "c1" }, "400 Bad Request", { error = "vpn_not_ready" } },
  }) do
    local s1, b1 = root.dispatch(c[1], c[2])
    local s2, b2 = queued.dispatch(c[1], c[2])
    T.eq(s1, c[3], c[1] .. " (root)"); T.eq(s2, c[3], c[1] .. " (spool)"); T.same(b1, c[4], c[1]); T.same(b2, c[4], c[1])
  end
  local D = CMD.new({ run = "/nonexistent", sys = clock(), handlers = H, transport = memory(H), wait = 0 })
  local st, b = D.dispatch("vpn_job", { verb = "check" })
  T.eq(st, "202 Accepted"); T.match(b.job, "^m%-", "not taken yet: the request's id is the job's")
end)

T.test("submit -> take: atomic files, oldest first, deleted after reading", function()
  local _, run = fresh()
  local a = assert(spool.submit(run, "block", { mac = "02:00:5e:00:00:0a" }))
  local b = assert(spool.submit(run, "adblock", { on = false }))
  T.ok(a ~= b, "ids differ")
  T.match(a, "^[%w%-]+$")
  T.eq(spool.submit(run, "block", { mac = "nope" }), nil, "invalid requests are not queued")
  T.eq(#files(run .. "/cmd"), 2)
  T.eq(spool.pending(run, a), true, "waiting for the collector")
  T.eq(spool.pending(run, "../x"), false)
  local reqs, bad = spool.take(run)
  T.eq(spool.pending(run, a), false, "taken")
  T.eq(#reqs, 2); T.eq(#bad, 0)
  T.eq(reqs[1].id, a); T.eq(reqs[1].action, "block"); T.same(reqs[1].args, { mac = "02:00:5e:00:00:0a" })
  T.eq(reqs[2].action, "adblock"); T.eq(reqs[2].args.on, false)
  T.eq(#files(run .. "/cmd"), 0, "spool emptied")
end)

T.test("take: refuses what the web user could plant", function()
  local d, run = fresh()
  local cmd = run .. "/cmd"
  T.writef(d .. "/secret", "root:x:0:0")
  os.execute("ln -s " .. q(d .. "/secret") .. " " .. q(cmd .. "/1-link.json"))
  T.writef(cmd .. "/2-bad.json", "{not json")
  T.writef(cmd .. "/3-evil.json", '{"action":"shell","args":{"cmd":"reboot"}}')
  T.writef(cmd .. "/4-args.json", '{"action":"block","args":{"mac":"02:00:5e:00:00:0a; reboot"}}')
  T.writef(cmd .. "/5-big.json", '{"action":"reload","pad":"' .. string.rep("x", spool.MAX_BYTES) .. '"}')
  T.writef(cmd .. "/6-half.json.tmp", '{"action":"rel')
  T.writef(cmd .. "/7-old.json", '{"action":"reload"}')
  os.execute("touch -d '2000-01-01 00:00:00' " .. q(cmd .. "/7-old.json") .. " 2>/dev/null || touch -t 200001010000 " .. q(cmd .. "/7-old.json"))
  os.execute("mkdir " .. q(cmd .. "/8-dir.json"))
  T.writef(cmd .. "/9-ok.json", '{"action":"reload"}')
  local reqs, bad = spool.take(run)
  T.eq(#reqs, 1); T.eq(reqs[1].id, "9-ok")
  local why = {}
  for _, b in ipairs(bad) do why[b.id] = b.error end
  T.same(why, { ["2-bad"] = "json", ["3-evil"] = "action", ["4-args"] = "mac", ["5-big"] = "too_large", ["7-old"] = "expired" })
  T.ok(T.readf(d .. "/secret") == "root:x:0:0", "the symlink target is untouched")
  T.same(files(cmd), { "6-half.json.tmp" }, "only a fresh temporary file waits (being written)")
end)

T.test("process: handlers, results for the API, failures recorded, unsupported refused", function()
  local _, run = fresh()
  local ok_id = spool.submit(run, "rename", { mac = "02:00:5e:00:00:0a", name = "Phone" })
  local fail_id = spool.submit(run, "kick", { mac = "02:00:5e:00:00:0a" })
  local raise_id = spool.submit(run, "block", { mac = "02:00:5e:00:00:0b" })
  local none_id = spool.submit(run, "reload", {})
  T.writef(run .. "/cmd/0-bad.json", "[]")
  local seen = {}
  local n = spool.process(run, {
    rename = function(a, req) seen[#seen + 1] = req.id; return { name = a.name } end,
    kick = function() return nil, "station not found" end,
    block = function() error("boom") end,
  })
  T.eq(n, 5)
  T.same(seen, { ok_id })
  T.same(spool.result(run, ok_id).result, { name = "Phone" }); T.eq(spool.result(run, ok_id).ok, true)
  T.eq(spool.result(run, fail_id).ok, false); T.eq(spool.result(run, fail_id).error, "station not found")
  T.match(spool.result(run, raise_id).error, "^failed: .*boom")
  T.eq(spool.result(run, none_id).error, "unsupported")
  T.eq(spool.result(run, "0-bad").error, "action")
  T.eq(spool.result(run, "../../etc/passwd"), nil, "ids are checked before use as a path")
  T.eq(spool.process(run, {}), 0, "nothing pending")
end)

T.test("process: background actions go to their own process (command-job.lua); the cycle does not run them", function()
  local d, run = fresh()
  T.writef(d .. "/lookout.conf", ("config lookout 'main'\n\toption profile 'generic'\n\toption run_dir '%s'\n\toption data_dir '%s/data'\n"):format(run, d))
  -- a webhook nobody listens on: the test fails fast, in the child
  local sink = { id = "h1", type = "webhook", url = "http://127.0.0.1:9/in" }
  local bg = spool.submit(run, "sync_test", { sink = sink, token = "s3cret-token" })
  local fg = spool.submit(run, "rename", { mac = "02:00:5e:00:00:0a", name = "Phone" })
  local started, ran = {}, {}
  local real = spool.starter({ run = run, base = d, script = T.ROOT .. "/router/command-job.lua" })
  local n = spool.process(run, { rename = function() ran[#ran + 1] = "rename"; return {} end,
                                 sync_test = function() ran[#ran + 1] = "sync_test"; return {} end },
                         { start = function(r) started[#started + 1] = r.action; return real(r) end })
  T.eq(n, 2); T.same(started, { "sync_test" }); T.same(ran, { "rename" }, "only the quick one ran in the cycle")
  T.eq(spool.result(run, fg).ok, true)
  local r
  for _ = 1, 100 do r = spool.result(run, bg); if r then break end; sys.sleep(0.1) end
  T.ok(r, "the background process recorded its result")
  T.eq(r.action, "sync_test"); T.eq(r.ok, true); T.eq(type(r.result), "table"); T.eq(r.result.ok, false, "nothing listens there")
  T.eq(#files(run .. "/cmd-done/private"), 0, "the request (with its token) is gone")
  T.ok(not T.sh("grep -rl s3cret-token " .. q(run) .. " 2>/dev/null"):find("%S"), "the token is nowhere in the run dir")
  -- a start that cannot hand it over: the cycle runs it after all
  local id = spool.submit(run, "sync_test", { sink = sink })
  spool.process(run, { sync_test = function() ran[#ran + 1] = "inline"; return { ok = true } end }, { start = function() return false end })
  T.eq(ran[#ran], "inline"); T.eq(spool.result(run, id).ok, true)
end)

T.test("process: a locked background action is refused busy while its process lives", function()
  local d, run = fresh()
  local start = spool.starter({ run = run, base = d, script = "/nonexistent/command-job.lua" })
  os.execute("mkdir -p " .. q(run .. "/cmd-done/private"))
  T.writef(run .. "/cmd-done/private/sync_apply.lock", "pid " .. sys.getpid())   -- this process: alive
  local id = spool.submit(run, "sync_apply", { sink = { id = "h1", type = "webhook", url = "https://h.example.test/x" }, token = "t" })
  spool.process(run, {}, { start = start })
  T.eq(spool.result(run, id).error, "busy")
  T.eq(#files(run .. "/cmd-done/private"), 1, "nothing handed over")
  -- a lock whose process is gone does not block
  T.writef(run .. "/cmd-done/private/sync_apply.lock", "pid 999999")
  id = spool.submit(run, "sync_apply", { sink = { id = "h1", type = "webhook", url = "https://h.example.test/x" }, token = "t" })
  spool.process(run, {}, { start = start })
  T.eq(spool.result(run, id), nil, "handed over (the script does not exist here, so no answer)")
  T.eq(T.readf(run .. "/cmd-done/private/sync_apply.lock"), "start " .. id)
  T.writef(run .. "/cmd-done/private/sync_apply.lock", "start x")   -- just started, no pid yet: busy
  id = spool.submit(run, "sync_apply", { sink = { id = "h1", type = "webhook", url = "https://h.example.test/x" }, token = "t" })
  spool.process(run, {}, { start = start })
  T.eq(spool.result(run, id).error, "busy")
end)

T.test("process: no spool directory (tarball install as root) is a no-op", function()
  local d = T.tmpdir()
  T.eq(spool.process(d .. "/run", {}), 0)
  T.eq(sys.lstat(d .. "/run/cmd-done"), nil)
end)

-- fake probe objects with the probes' method shape (fw_p:block(mac), wifi_p:kick(mac), ab_p:set(on))
local function fakes(log, ro)
  local function rec(what) return function(_, ...) log[#log + 1] = what .. " " .. table.concat({ ... }, " "); return true end end
  return { fw = { block = rec("block"), unblock = rec("unblock") }, wifi = { kick = rec("kick") },
           adblock = ro and { read_only = true } or { set = function(_, on) log[#log + 1] = "adblock " .. tostring(on); return true end,
                                                      update = rec("update"),
                                                      allow = function(_, d, yes) log[#log + 1] = "allow " .. d .. " " .. tostring(yes); return d ~= "bad" end } }
end

T.test("actions: a full icon store refuses a new icon without changing the name", function()
  local _, run, data = fresh()
  local H = actions.new({ cfg = {}, base = "/nonexistent", data = data, run = run })
  local mac, path = "02:00:5e:00:00:01", data .. "/names.json"
  local full = { [mac] = "Old", ["icon:02:00:5e:00:00:02"] = string.rep("a", 256 * 1024) }
  T.writef(path, sys.json.stringify(full))
  T.eq(select(2, H.rename({ mac = mac, name = "New", icon = "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAZElEQVR4nO3PMQ0AIADAMCQhC_0YABEcDcmO_d2Ya5-fGxrQgAY0oAENaEADGtCABjSgAQ1oQAMa0IAGNKABDWhAAxrQgAY0oAENaEADGtCABjSgAQ1oQAMa0IAGNKABDWjAaxeV0NJLd7ddhAAAAABJRU5ErkJggg==" })), "icons_full")
  T.eq(sys.loadjson(path)[mac], "Old")
  H.rename({ mac = "02:00:5e:00:00:02", icon = "" })
  T.same(sys.loadjson(path), { [mac] = "Old" })
end)

T.test("actions: names, blocks and kicks through the chosen probes, ad block, Wi-Fi rooms, capture", function()
  local _, run, data = fresh()
  local ran = {}
  local P = fakes(ran)
  local H = actions.new({ cfg = { wifi = {}, lan4 = "^10%.0%.0%.", lan = "br-lan" }, base = "/nonexistent", data = data, run = run,
                          probe = function(dom) return P[dom] end })
  T.same(H.rename({ mac = "02:00:5e:00:00:0a", name = "Phone" }), { ok = true, name = "Phone" })
  T.same(sys.loadjson(data .. "/names.json"), { ["02:00:5e:00:00:0a"] = "Phone" })
  local mac = "02:00:5e:00:00:0a"
  H.rename({ mac = mac, device_type = "light" })
  H.rename({ mac = mac, name = "Desk" })
  T.same(sys.loadjson(data .. "/names.json"), { [mac] = "Desk", ["type:" .. mac] = "light" })
  H.rename({ mac = mac, name = "Desk", device_type = "auto" })
  T.same(sys.loadjson(data .. "/names.json"), { [mac] = "Desk" })
  T.ok(sys.exists(run .. "/reload"), "reload requested")
  H.rename({ mac = "02:00:5e:00:00:0a" })
  T.same(sys.loadjson(data .. "/names.json"), {})
  T.same(H.block({ mac = "02:00:5e:00:00:0b" }), { ok = true, blocked = true })
  T.same(sys.loadjson(data .. "/blocked.json"), { ["02:00:5e:00:00:0b"] = true })
  T.same(H.unblock({ mac = "02:00:5e:00:00:0b" }), { ok = true, blocked = false })
  T.same(sys.loadjson(data .. "/blocked.json"), {})
  T.same(H.adblock({ on = true }), { ok = true, on = true })
  T.same(H.adblock_update({}), { ok = true })
  T.same(H.adblock_allow({ domain = "a.example" }), { ok = true, allowed = true })
  T.same({ H.adblock_allow({ domain = "bad" }) }, { nil, "domain" })
  T.same(ran, { "block 02:00:5e:00:00:0b", "kick 02:00:5e:00:00:0b", "unblock 02:00:5e:00:00:0b", "adblock true", "update ", "allow a.example true", "allow bad true" })
  T.eq(select(2, H.capture({ mac = "02:00:5e:00:00:0b", ip = "192.0.2.9" })), "ip", "capture only inside the LAN")
  -- the LAN check is by subnet, not by text: 110.0.0.5 and 10.0.0.5x are not in 10.0.0.0/24
  local IN = require("lookout.config").in_lan
  for _, c in ipairs({ { lan4 = "^10%.0%.0%." }, { lan4 = "10.0.0." }, { lan_ip = "10.0.0.1", lan_mask = 24 }, { lan_ip = "10.0.0.1", lan_mask = "255.255.255.0" } }) do
    T.ok(IN(c, "10.0.0.5"), T.show(c)); T.ok(not IN(c, "110.0.0.5"), T.show(c)); T.ok(not IN(c, "10.0.1.5"), T.show(c))
    T.ok(not IN(c, "10.0.0.5 -w /x"), T.show(c)); T.ok(not IN(c, "10.0.0.256"), T.show(c))
  end
  T.ok(IN({ lan_ip = "172.16.4.1", lan_mask = 22 }, "172.16.7.200")); T.ok(not IN({ lan_ip = "172.16.4.1", lan_mask = 22 }, "172.16.8.1"))
  T.ok(not IN({}, "10.0.0.5"), "no LAN known: nothing is inside")
  local H3 = actions.new({ cfg = { wifi = {}, lan4 = "10.0.0.", lan = "br-lan" }, base = "/nonexistent", data = data, run = run, probe = function(dom) return P[dom] end })
  T.eq(select(2, H3.capture({ mac = "02:00:5e:00:00:0b", ip = "110.0.0.5" })), "ip", "an unanchored lan4 is a literal prefix")
  local W = H.wifi_save({ room = "Kitchen", band = "5", sig = -61.4, link = 866.7, rt = 2.44 })
  T.eq(W.rooms[1].n, "Kitchen"); T.eq(W.rooms[1].r["5"].sig, -61); T.eq(W.rooms[1].r["5"].link, 866); T.eq(W.rooms[1].r["5"].rt, 2.4)
  T.eq(select(2, H.wifi_save({ room = "Hall", band = "5" })), "reading")
  T.eq(#H.wifi_save({ room = "Hall", only = true }).rooms, 2)
  T.eq(#H.wifi_del({ room = "Kitchen" }).rooms, 1)
  -- AdGuard Home manages the blocking: every ad block action is refused, nothing runs
  local RO = fakes({}, true)
  local H2 = actions.new({ cfg = {}, data = data, run = run, probe = function(dom) return RO[dom] end })
  for _, a in ipairs({ { "adblock", { on = true } }, { "adblock_update", {} }, { "adblock_allow", { domain = "a.example" } } }) do
    T.match(select(2, H2[a[1]](a[2])), "AdGuard Home", a[1])
  end
end)

T.test("actions: the real ad block probe and the default probe choice (doctor.json, then the fallback)", function()
  local d, run, data = fresh()
  T.writef(run .. "/doctor.json", '{"probes":{"adblock":"adblock_hosts"}}')
  local H = actions.new({ cfg = { run_dir = run, data_dir = data, profile = "generic" }, base = d, data = data, run = run })
  T.same(H.adblock_allow({ domain = "a.example" }), { ok = true, allowed = true })
  H.adblock_allow({ domain = "b.example" }); H.adblock_allow({ domain = "a.example", allow = false })
  T.eq(T.readf(data .. "/adblock.allow"), "b.example\n")
  T.same(H.adblock({ on = true }), { ok = true, on = true }); T.ok(sys.exists(data .. "/adblock.on"))
  T.same(H.adblock({ on = false }), { ok = true, on = false }); T.ok(not sys.exists(data .. "/adblock.on"))
end)

T.test("actions: features", function()
  local d, run, data = fresh()
  T.writef(d .. "/lookout.conf", "config lookout 'main'\n\toption run_dir '" .. run .. "'\n")
  local H = actions.new({ cfg = { run_dir = run, data_dir = data }, base = d, data = data, run = run })
  T.same(H.features({ set = { per_device_domains = true } }), { ok = true, features = { per_device_domains = true } })
  T.eq(require("lookout.config").read_features(d).per_device_domains, true)
end)

T.test("spool + actions end to end, as lookoutd would run it", function()
  local _, run, data = fresh()
  local id = spool.submit(run, "rename", { mac = "02:00:5E:00:00:0C", name = "Laptop" })
  spool.process(run, CMD.handlers({ cfg = { run_dir = run, data_dir = data }, data = data, run = run }))
  T.eq(spool.result(run, id).ok, true)
  T.same(sys.loadjson(data .. "/names.json"), { ["02:00:5e:00:00:0c"] = "Laptop" })
end)

T.test("spool: only the reserved worker may take a shared job lock", function()
  local d, run = fresh()
  local store = require("lookout.jobs").store({sys=sys, dir=run .. "/cmd-done"})
  local lock = store.pdir .. "/update.lock"
  local function reserve()
    local id = spool.newid()
    assert(store:put_secret(id, {id=id, action="update_install", lock="update"}))
    return id
  end
  for _, owner in ipairs({false, "start other", "pid 1"}) do
    local id = reserve()
    if owner then T.writef(lock, owner) end
    T.eq(spool.claim(run, id), nil)
    T.eq(spool.result(run, id).error, "busy")
    T.eq(sys.readf(lock) or false, owner)
  end
  local id = reserve()
  T.writef(lock, "start " .. id)
  local r = assert(spool.claim(run, id))
  T.eq(sys.readf(lock), "pid " .. sys.getpid())
  spool.release(run, r)
  T.ok(not sys.exists(lock))
  id = reserve()
  T.writef(lock, "start " .. id)
  local write = sys.writef
  sys.writef = function(p, s) if p ~= lock then return write(p, s) end end
  local ok, result = pcall(spool.claim, run, id)
  sys.writef = write
  assert(ok, result)
  T.eq(result, nil)
  T.eq(spool.result(run, id).error, "spool")
  os.execute("rm -rf " .. d)
end)

T.test("reset: remaining commands in a claimed batch cannot write old history back", function()
  local _, run = fresh()
  local reset = assert(spool.submit(run, "reset_all", {}))
  local erase = assert(spool.submit(run, "erase_history", { mac = "02:00:5e:00:00:0a" }))
  local collector, called = {}, false
  spool.process(run, {
    reset_all = function() collector.reset_restart = true; return { ok = true } end,
    erase_history = function() called = true; return { ok = true } end,
  }, { collector = collector })
  T.eq(spool.result(run, reset).ok, true)
  T.eq(called, false)
  T.eq(spool.result(run, erase).ok, false)
  T.match(spool.result(run, erase).error, "Retry")
end)

T.test("spool: command IDs from one sender stay ordered across decimal boundaries", function()
  local previous = spool.newid()
  for _ = 1, 100 do
    local current = spool.newid()
    T.ok(previous < current)
    previous = current
  end
end)
