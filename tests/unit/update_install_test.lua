-- lib/lookout/update_install.lua: one-click "Update now". Real files in a temp dir; the outside
-- world (downloads, install.sh, the health checks) is a fake that records what was run.
local T = ...
local sys = require "lookout.sys"
local UI = require "lookout.update_install"
local UP = require "lookout.update"

-- a standalone install of `ver` in a temp dir, with the last check's answer `latest`
local function env(ver, latest)
  local d = T.tmpdir()
  local E = { sys = sys, base = d .. "/opt/lookout", run = d .. "/run" }
  sys.mkdir(E.base, E.run)
  if ver then sys.writef(E.base .. "/VERSION", ver .. "\n") end
  sys.writef(E.base .. "/start.sh", "#!/bin/sh\n"); sys.writef(E.base .. "/stop.sh", "#!/bin/sh\n")
  local doc = latest and { latest = latest, status = "ok" } or nil
  return E, doc
end

-- the fake world: install.sh "installs" by writing VERSION; o says what fails
local function world(E, o)
  o = o or {}
  local d = { ran = {}, t = 1000 }
  d.now = function() return d.t end
  d.sleep = function(s) d.t = d.t + s end
  d.get = function(url, out)
    d.ran[#d.ran + 1] = "get " .. url
    -- the latest release as the site says it now (o.latest; nil: the site doesn't answer)
    if url:match("/latest/VERSION$") or url:match("/dist/VERSION$") then
      if not o.latest then return false end
      sys.writef(out, o.latest .. "\n"); return true
    end
    if o.no_installer then return false end
    sys.writef(out, UI.MARK .. "\n")
    return true
  end
  d.sh = function(c)
    d.ran[#d.ran + 1] = c
    if c:match("%-%-list%-files") then return (o.files or "lookout-0.9.9-generic.tgz") .. "\n", 0 end
    local v, to = c:match("%-%-version (%S+) %-%-download%-to '([^']+)'")
    if v then
      if o.no_old and to:match("/old$") then return "lookout: could not download lookout-" .. v .. "-generic.tgz of release " .. v .. "\n", 1 end
      return "  saved in " .. to .. "\n", 0
    end
    local from, ver = c:match("LOOKOUT_FROM='([^']+)' sh '[^']+' %-%-version (%S+)$")
    if from then
      if from:match("/new$") and o.refuse then return "lookout: not enough flash: / has 10 KB free; nothing was changed\n", 1 end
      if from:match("/new$") and o.locked then return "lookout: another lookout install is running (process 99); nothing was changed. Wait for it to finish, then run this again\n", 1 end
      sys.writef(E.base .. "/VERSION", ver .. "\n")
      d.installed = d.t
      return "installed " .. ver .. "\nlookout running: http://192.168.1.1:8080/ key: 08ce345e26b7ee08c3738b8f\n", 0
    end
    return "", 0
  end
  -- the collector's pid; o.dead: that release's collector never runs; o.dies: it runs for 5 s
  -- after the install, then procd starts it again and again (a new pid each time)
  d.collector = function()
    local v = sys.readf(E.base .. "/VERSION")
    if o.dead and v:match(o.dead) then return nil end
    if o.dies and v:match(o.dies) then return 4000 + math.floor((d.t - (d.installed or 0)) / 5) end
    return 4242
  end
  d.dashboard = function() return "http://192.168.1.1:8080/" end
  d.http = function() return true end
  return d
end

local function steps(j) local m = {}; for _, s in ipairs(j.steps) do m[s.id] = s.status end; return m end

T.test("update_install: can() says why Update now is not offered", function()
  local E, doc = env(nil, "0.9.9")
  T.eq(select(2, UI.can(E, { doc = doc })), "dev", "no VERSION: a development copy")
  E, doc = env("0.9.9", "0.9.9")
  T.eq(select(2, UI.can(E, { doc = doc })), "no_update")
  T.eq(select(2, UI.can(E, {})), "no_update", "never checked")
  E, doc = env("0.9.8", "0.9.9")
  T.eq(select(2, UI.can(E, { doc = doc, setup_done = false })), "setup")
  T.eq(UI.can(E, { doc = doc }), true)
  sys.remove(E.base .. "/start.sh")
  T.eq(select(2, UI.can(E, { doc = doc })), "kind", "neither a package nor a standalone install")
end)

T.test("update_install: how() names a standalone install's kind and folder, not a bundle the installer finds", function()
  local E = env("0.9.8")
  T.eq(UI.how(E).kind, "standalone")
  T.eq(UI.how(E).env, "LOOKOUT_KIND=generic LOOKOUT_DIR='" .. E.base .. "' ")
  T.eq(UI.how(E, true).env, "", "the Airtel bundle: install.sh finds it")
  T.eq(UI.how({ sys = sys, base = "/usr/lib/lookout" }) and UI.how({ sys = sys, base = "/usr/lib/lookout" }).kind,
    sys.exists("/etc/init.d/lookout") and "package" or nil)
end)

T.test("update_install: a good update downloads both releases first, installs, checks, and finishes", function()
  local E, doc = env("0.9.8", "0.9.9")
  local S = UI.store(E)
  local j = assert(S:create("u1", UI.KIND, { from = "0.9.8", to = "0.9.9", steps = {} }))
  T.eq(select(2, UI.can(E, { doc = doc })), "running", "one update at a time")
  sys.writef(E.base .. "/VERSION", "0.9.9\n")
  T.eq(select(2, UI.can(E, { doc = doc })), "running", "running wins over the version already installed")
  sys.writef(E.base .. "/VERSION", "0.9.8\n")
  local d = world(E)
  UI.run(E, "u1", d)
  j = S:read("u1")
  T.eq(j.done, true); T.eq(j.ok, true); T.same(j.result, { from = "0.9.8", to = "0.9.9" })
  T.same(steps(j), { download = "ok", install = "ok", start = "ok" })
  T.eq(d.ran[1], "get " .. UP.SITE .. "/latest/VERSION", "the latest release is asked for again first")
  T.eq(d.ran[3], "get " .. UP.SITE .. "/v0.9.9/install.sh", "no answer: the last check's release, with its installer")
  -- both releases are downloaded before anything is installed
  local order = {}
  for _, c in ipairs(d.ran) do
    if c:match("%-%-download%-to") then order[#order + 1] = c:match("%-%-version (%S+)") .. " dl"
    elseif c:match("LOOKOUT_FROM") then order[#order + 1] = c:match("%-%-version (%S+)") .. " install" end
  end
  T.same(order, { "0.9.9 dl", "0.9.8 dl", "0.9.9 install" })
  T.ok(d.ran[4]:find("LOOKOUT_KIND=generic LOOKOUT_DIR='" .. E.base .. "'", 1, true), "the standalone folder is named")
  T.ok(d.ran[4]:find("LOOKOUT_SITE='" .. UP.SITE .. "'", 1, true))
  T.eq(d.ran[#d.ran], "'" .. E.base .. "/start.sh'", "always started at the end")
  T.eq(S:busy(UI.KIND), nil, "the lock is free again")
  T.eq(select(2, UI.can(E, { doc = doc })), "no_update", "this install now runs the latest")
  local v = UI.view(E, { doc = doc })
  T.eq(v.job.ok, true); T.eq(v.job.to, "0.9.9"); T.eq(v.job.tail, nil)
  T.ok(d.t - d.installed >= UI.STABLE_S, "the new collector was watched for STABLE_S")
end)

T.test("update_install: a release out since the last check is the one installed", function()
  local E = env("0.9.8", "0.9.9")
  local S = UI.store(E)
  assert(S:create("u1", UI.KIND, { from = "0.9.8", to = "0.9.9", steps = {
    { id = "download", text = UI.STEP.download("0.9.9"), status = "pending" },
    { id = "install", text = UI.STEP.install("0.9.9"), status = "pending" },
    { id = "start", text = UI.STEP.start("0.9.9"), status = "pending" } } }))
  local d = world(E, { latest = "0.9.10" })
  UI.run(E, "u1", d)
  local j = S:read("u1")
  T.eq(j.ok, true); T.eq(j.to, "0.9.10"); T.same(j.result, { from = "0.9.8", to = "0.9.10" })
  T.eq(sys.readf(E.base .. "/VERSION"), "0.9.10\n")
  T.eq(d.ran[2], "get " .. UP.SITE .. "/v0.9.10/install.sh")
  local texts = {}
  for _, s in ipairs(j.steps) do texts[#texts + 1] = s.text end
  T.same(texts, { "Download lookout 0.9.10", "Install 0.9.10", "Start lookout 0.9.10" })
  T.eq(sys.exists(UI.dir(E) .. "/VERSION"), false, "the answer is not left behind")
end)

T.test("update_install: an older or unreadable answer keeps the last check's release", function()
  for _, latest in ipairs({ "0.9.8", "<html>portal</html>" }) do
    local E = env("0.9.8", "0.9.9")
    local S = UI.store(E)
    assert(S:create("u1", UI.KIND, { from = "0.9.8", to = "0.9.9", steps = {} }))
    UI.run(E, "u1", world(E, { latest = latest }))
    local j = S:read("u1")
    T.eq(j.ok, true, latest); T.eq(j.to, "0.9.9", latest)
  end
end)

T.test("update_install: the installer refuses (its checks): nothing to undo, its reason is kept", function()
  local E = env("0.9.8", "0.9.9")
  local S = UI.store(E)
  assert(S:create("u2", UI.KIND, { from = "0.9.8", to = "0.9.9", steps = {} }))
  local d = world(E, { refuse = true })
  UI.run(E, "u2", d)
  local j = S:read("u2")
  T.eq(j.ok, false); T.eq(j.error, "install")
  T.eq(j.reason, "not enough flash: / has 10 KB free; nothing was changed")
  T.eq(steps(j).rollback, nil, "no rollback: the old version still runs")
  T.ok(#j.tail > 0, "the log's last lines")
  for _, l in ipairs(j.tail) do T.ok(not l:find("08ce345e", 1, true), "no key in the log") end
  for _, c in ipairs(d.ran) do T.ok(not c:find("LOOKOUT_FROM='[^']*/old'"), "the old release is not installed") end
end)

T.test("update_install: a release whose collector keeps dying after a few seconds is not taken for working", function()
  local E = env("0.9.8", "0.9.9")
  local S = UI.store(E)
  assert(S:create("u7", UI.KIND, { from = "0.9.8", to = "0.9.9", steps = {} }))
  sys.writef(E.run .. "/update.json", '{"latest":"0.9.9","notes":[1]}')
  UI.run(E, "u7", world(E, { dies = "0%.9%.9" }))
  local j = S:read("u7")
  T.eq(j.ok, false); T.eq(j.error, "start"); T.eq(j.result.rolled_back, true)
  T.eq(sys.readf(E.base .. "/VERSION"), "0.9.8\n")
  T.eq(sys.readf(E.run .. "/update.json"), '{"latest":"0.9.9","notes":[1]}', "the last check's answer is back (its notes)")
end)

T.test("update_install: another install holds the lock: nothing undone, nothing started over it", function()
  local E = env("0.9.8", "0.9.9")
  local S = UI.store(E)
  assert(S:create("u8", UI.KIND, { from = "0.9.8", to = "0.9.9", steps = {} }))
  local d = world(E, { locked = true })
  UI.run(E, "u8", d)
  local j = S:read("u8")
  T.eq(j.error, "busy"); T.match(j.reason, "^another lookout install is running")
  for _, c in ipairs(d.ran) do
    T.ok(not c:find("/old' sh", 1, true), "no rollback")
    T.ok(c ~= "'" .. E.base .. "/start.sh'", "start.sh is not run in the middle of the other install")
  end
end)

T.test("update_install: the installer would pick another kind of install: stop before downloading", function()
  local E = env("0.9.8", "0.9.9")
  local S = UI.store(E)
  assert(S:create("u9", UI.KIND, { from = "0.9.8", to = "0.9.9", steps = {} }))
  local d = world(E, { files = "lookout-0.9.9-r1.apk" })
  UI.run(E, "u9", d)
  T.eq(S:read("u9").error, "kind")
  for _, c in ipairs(d.ran) do T.ok(not c:find("download-to", 1, true), "nothing downloaded") end
end)

T.test("update_install: the installer's output never shows the dashboard key or a setup code", function()
  T.eq(UI.mask("lookout running: http://192.168.1.1:8080/ key: 08ce345e26b7ee08c3738b8f"), "lookout running: http://192.168.1.1:8080/ key: <hidden>")
  T.eq(UI.mask("  Open: http://x:8080/#setup=w1739-7vbh6-g22ep"), "  Open: http://x:8080/#setup=<hidden>")
  T.eq(UI.mask("  Setup code:  W1739ABCDEFGHJKMNPQRSTVWXY"), "  Setup code:  <hidden>")
  T.eq(UI.mask("sha 0123456789abcdef0123"), "sha <hidden>")
end)

T.test("update_install: the new version does not start: the old one is put back from the saved files", function()
  local E = env("0.9.8", "0.9.9")
  local S = UI.store(E)
  assert(S:create("u3", UI.KIND, { from = "0.9.8", to = "0.9.9", steps = {} }))
  local d = world(E, { dead = "0%.9%.9" })
  UI.run(E, "u3", d)
  local j = S:read("u3")
  T.eq(j.ok, false); T.eq(j.error, "start"); T.eq(j.result.rolled_back, true)
  T.same(steps(j), { download = "ok", install = "ok", start = "failed", rollback = "ok" })
  for _, st in ipairs(j.steps) do if st.id == "rollback" then T.eq(st.detail, nil, "a rollback that worked says nothing more") end end
  T.eq(sys.readf(E.base .. "/VERSION"), "0.9.8\n")
  local back = false
  for _, c in ipairs(d.ran) do if c:find("LOOKOUT_FROM='" .. UI.dir(E) .. "/old' sh", 1, true) then back = true end end
  T.ok(back, "installed from the files downloaded before the update")
  T.eq(UI.view(E, {}).job.rolled_back, true)
end)

T.test("update_install: the running release can't be downloaded: the update does not start", function()
  local E = env("0.9.8", "0.9.9")
  local S = UI.store(E)
  assert(S:create("u4", UI.KIND, { from = "0.9.8", to = "0.9.9", steps = {} }))
  local d = world(E, { no_old = true })
  UI.run(E, "u4", d)
  local j = S:read("u4")
  T.eq(j.ok, false); T.eq(j.error, "download"); T.eq(steps(j).install, nil, "never started")
  for _, c in ipairs(d.ran) do T.ok(not c:find("LOOKOUT_FROM", 1, true), "nothing installed") end
  T.eq(sys.readf(E.base .. "/VERSION"), "0.9.8\n")
  -- no installer at all
  assert(S:create("u5", UI.KIND, { from = "0.9.8", to = "0.9.9", steps = {} }))
  UI.run(E, "u5", world(E, { no_installer = true }))
  T.eq(S:read("u5").error, "download")
end)

T.test("update_install: a job whose runner is gone shows as stopped, and the root side finishes it", function()
  local E, doc = env("0.9.8", "0.9.9")
  local S = UI.store(E)
  local j = assert(S:create("u6", UI.KIND, { from = "0.9.8", to = "0.9.9", steps = {} }))
  j.pid = tonumber(T.sh("sh -c 'echo $$'"):match("%d+")); S:save(j)
  local v = UI.view(E, { doc = doc })
  T.eq(v.job.done, true); T.eq(v.job.error, "stopped"); T.eq(v.can, true, "a dead runner does not block a new update")
  UI.finalize(E)
  T.eq(S:read("u6").error, "stopped")
end)

T.test("update_install: Check now answers with install too, so the dialog shows Update now at once", function()
  local E = env("0.9.9")
  sys.writef(E.run .. "/update.json", sys.json.stringify({ latest = "0.9.10", status = "ok" }))
  local real = sys.run_for
  local cmd
  sys.run_for = function(c) cmd = c; return '{"v":1,"current":"0.9.9","latest":"0.9.10","newer":true,"status":"ok"}' end
  local ok, err = pcall(function()
    local H = require("lookout.actions").new({ cfg = {}, base = E.base, run = E.run })
    local r = H.update_check()
    T.match(cmd, "update check %-%-json")
    T.eq(r.latest, "0.9.10"); T.eq(type(r.install), "table", "the answer carries install, as op=update's does")
    T.eq(r.install.can, true)
    sys.writef(E.run .. "/update.json", sys.json.stringify({ latest = "0.9.9", status = "ok" }))
    T.eq(H.update_check().install.can, false, "nothing newer: no Update now")
  end)
  sys.run_for = real
  if not ok then error(err, 0) end
end)
