-- update_install: one-click "Update now" (the update dialog, Settings › Updates). The router
-- installs the newer lookout that its last check found (update.lua, <run>/update.json) with the
-- installer every release publishes (install.sh), the same one the copy-paste command runs.
--
-- The install stops and restarts lookout (a package upgrade restarts the service; a standalone
-- upgrade runs stop.sh), so it cannot run inside lookout: the action starts update-run.lua as a
-- process of its own and returns. On OpenWrt that is a short-lived procd service
-- (ubus call service set, name lookout-update): procd keeps each service in its own group, and
-- stopping lookout never reaches it. Without procd (vendor firmware) it
-- is a process in a session of its own (sys.detach); stop.sh there kills only its own pids.
--
-- What the runner does (run()), as a job in <run>/update (jobs.lua; the page reads it):
--   1. download   install.sh of the new release, then (install.sh --download-to) the new
--                 release's files and the running one's, each checked against its SHA256SUMS.
--                 Nothing changes on the router until both are here: putting the old version
--                 back must not need the network at the moment the new one fails.
--   2. install    LOOKOUT_FROM=<new files> install.sh --version <new> (its own checks: free
--                 space, a dry run of the package manager, its own lock against an SSH install)
--   3. start      the new version answers: VERSION is the new one, the collector runs, and the
--                 dashboard's web server answers HTTP (HEALTH_S at most)
--   4. rollback   only when 2 or 3 failed and something changed: the old version's files, the
--                 same way, then the same check for the old version
--   always        lookout (and lookout-tunnel when it ran before) is started at the end, whatever
--                 happened: a failed opkg upgrade leaves both stopped, and someone who clicked
--                 Update over remote access could not reach the router otherwise
--
--   E: remote/common env(): { sys, cfg, base, run, web_user }
--   how(E, finds) -> { kind = "package" | "standalone", env = "LOOKOUT_KIND=... " } | nil
--   can(E, o) -> true | nil, why     o = { doc (update.json), current, finds, setup_done }
--       why: dev | no_update | setup | kind | running
--   start(E, o) -> id | nil, why     the action: a job, then the runner (spawn)
--   run(E, id, d) -> job             the runner's body; d (tests) replaces the outside world:
--       { get(url, out) -> ok, sh(cmd, secs) -> output, rc, sleep(s), now(), http(url) -> ok,
--         collector() -> running, dashboard() -> url | nil }
--   view(E, o) -> { can, why?, job? }   what op=update adds as "install" (any side)
--   finalize(E)                      root side: a job whose runner is gone is finished as stopped
local JOBS = require "lookout.jobs"
local UP = require "lookout.update"
local M = {}

M.KIND = "update"              -- the jobs store's kind (its lock: one update at a time)
M.SERVICE = "lookout-update"   -- the procd service the runner runs as
M.DL_S = 600                   -- downloading both releases
M.INSTALL_S = 900              -- one install.sh run (package lists, the dry run, the install)
M.HEALTH_S = 180               -- the new version must answer within this
M.TAIL = 15                    -- log lines kept on a failed job (the page shows them)
M.MARK = "# lookout: install or upgrade"   -- install.sh's first comment line

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function short(v)
  local a, b, c, d = tostring(v or ""):match("^%s*v?(%d+)%.(%d+)%.(%d+)%.?(%d*)")
  if not a then return nil end
  return d ~= "" and (a .. "." .. b .. "." .. c .. "." .. d) or (a .. "." .. b .. "." .. c)
end
local function newer(a, b) local c = UP.cmp(a, b); return c ~= nil and c > 0 end

function M.dir(E) return E.run .. "/update" end
function M.store(E)
  local g = type(E.web_user) == "string" and E.web_user:match("^[%w_%-]+$") and E.web_user or nil
  return JOBS.store({ sys = E.sys, dir = M.dir(E), group = g })
end

-- how this install is updated: a package (install.sh picks apk or opkg itself), a vendor bundle
-- install.sh finds by itself (the profile's installer_finds), or a standalone copy, which must
-- name its kind and folder (update.lua command())
function M.how(E, finds)
  local base = tostring(E.base or ""):gsub("/+$", "")
  if base == UP.PACKAGE then
    if not E.sys.exists("/etc/init.d/lookout") then return nil end
    return { kind = "package", env = "" }
  end
  if not E.sys.exists(base .. "/start.sh") or not E.sys.exists(base .. "/stop.sh") then return nil end
  if finds then return { kind = "standalone", env = "" } end
  if not base:match("^/[%w%._/%-]+$") then return nil end
  return { kind = "standalone", env = "LOOKOUT_KIND=generic LOOKOUT_DIR=" .. q(base) .. " " }
end

local function current(E)
  local v = E.sys.readf(E.base .. "/VERSION")
  return v and short(v) or nil
end

-- a job whose process is gone: the root side finishes it (jobs.lua), the web server only sees
-- that /proc has no such process (it may not signal root's processes)
local function gone(E, j)
  local pid = tonumber(j.pid)
  if pid then return not E.sys.exists("/proc/" .. math.floor(pid) .. "/stat") end
  return E.sys.time() - (tonumber(j.t0) or 0) > JOBS.START_S
end

-- the job that holds the lock and is still running, whatever its age (jobs.lua's busy() stops
-- trusting a job after STALE_S; a slow update with a rollback can take longer)
local function running(E)
  local S = M.store(E)
  local id = (E.sys.readf(M.dir(E) .. "/" .. M.KIND .. ".lock") or ""):match("^([%w%-]+)")
  local j = id and S:read(id)
  if j and not j.done and not gone(E, j) then return j end
end

function M.can(E, o)
  o = o or {}
  local cur = o.current or current(E)
  if not cur then return nil, "dev" end
  -- first: while one runs, VERSION may already name the new release
  if running(E) then return nil, "running" end
  local doc = type(o.doc) == "table" and o.doc or {}
  if not short(doc.latest) or not newer(doc.latest, cur) then return nil, "no_update" end
  if o.setup_done == false then return nil, "setup" end
  if not M.how(E, o.finds) then return nil, "kind" end
  return true
end

------------------------------------------------------------------ starting it
-- how lookout is started, whatever state it is in (both commands do nothing when it runs)
function M.start_cmd(E, how)
  if how and how.kind == "package" then return "/etc/init.d/lookout enabled && /etc/init.d/lookout start" end
  return q(E.base .. "/start.sh")
end

-- the runner's command line (one shell string: procd's command and sys.detach both take it).
-- The shell outlives the runner: when the runner dies in any way (killed for memory in the middle
-- of the package manager, a bug), lookout is started all the same.
function M.command(E, id, how)
  local env = "LOOKOUT_BASE=" .. q(E.base) .. " LOOKOUT_RUN=" .. q(E.run) .. " "
  return env .. "lua " .. q(E.base .. "/update-run.lua") .. " " .. id .. " </dev/null >/dev/null 2>&1; "
    .. M.start_cmd(E, how) .. " </dev/null >/dev/null 2>&1"
end

-- procd answers on ubus (OpenWrt, also a standalone install there)
local function procd(sys)
  return sys.exists("/sbin/procd") and sys.exists("/bin/ubus") and
    (sys.sh("ubus -t 3 list service") or ""):match("service") ~= nil
end

local function done0(r) return r == 0 or r == true end
M.CLAIM_S = 8   -- the runner records its pid within this, or procd did not start it

function M.spawn(E, id, how)
  local sys, c = E.sys, M.command(E, id, how)
  if procd(sys) then
    local del = "ubus -t 5 call service delete " .. q(sys.json.stringify({ name = M.SERVICE })) .. " >/dev/null 2>&1"
    sys.exec(del)
    local doc = { name = M.SERVICE, instances = { run = { command = { "/bin/sh", "-c", c } } } }
    if done0(sys.exec("ubus -t 5 call service set " .. q(sys.json.stringify(doc)) .. " >/dev/null 2>&1")) then
      -- a firmware whose procd takes the call but runs nothing: the job never gets a pid
      for _ = 1, M.CLAIM_S do
        local j = M.store(E):read(id)
        if j and j.pid then return "procd" end
        sys.sleep(1)
      end
      sys.exec(del)
    end
  end
  if sys.detach and sys.detach(c) then return "detached" end
  return nil
end

function M.start(E, o)
  o = o or {}
  local ok, why = M.can(E, o)
  if not ok then return nil, why end
  local sys, S = E.sys, M.store(E)
  local from, to = o.current or current(E), short(o.doc.latest)
  local id = "u" .. sys.time() .. "-" .. sys.getpid()
  local j, err = S:create(id, M.KIND, { from = from, to = to, finds = o.finds and true or nil,
    asset_api = type(o.doc.asset_api) == "string" and o.doc.asset_api or nil,
    asset_url = type(o.doc.asset_url) == "string" and o.doc.asset_url or nil,
    asset_name = type(o.doc.asset_name) == "string" and o.doc.asset_name or nil,
    steps = {
    { id = "download", text = "Download Lookout Mxv " .. to, status = "pending" },
    { id = "install", text = "Install " .. to, status = "pending" },
    { id = "start", text = "Start Lookout Mxv " .. to, status = "pending" } } })
  if not j then return nil, err == "busy" and "running" or err end
  if not M.spawn(E, id, M.how(E, o.finds)) then S:finish(j, false, "spawn", nil, true); return nil, "spawn" end
  return id
end

------------------------------------------------------------------ the runner
M.STABLE_S = 20   -- the new collector must keep running this long (several of its cycles)

-- installer output the page shows: the dashboard key and setup codes it prints are hidden
function M.mask(line)
  return (tostring(line or ""):gsub("(key:%s*)%x+", "%1<hidden>"):gsub("%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x+", "<hidden>")
    :gsub("(#setup=)%S+", "%1<hidden>"):gsub("([Ss]etup code:%s*)%S+", "%1<hidden>"))
end

local function tail(text, n)
  local l = {}
  for line in tostring(text or ""):gmatch("[^\n]+") do
    line = M.mask(line):gsub("%s+$", "")
    if line ~= "" then l[#l + 1] = #line > 200 and line:sub(1, 197) .. "..." or line end
  end
  local out = {}
  for i = math.max(1, #l - n + 1), #l do out[#out + 1] = l[i] end
  return out
end
-- the installer's own reason: its last "lookout: ..." line (die()), without the prefix
local function reason(text)
  local r
  for line in tostring(text or ""):gmatch("[^\n]+") do
    local m = M.mask(line):match("^lookout: (.+)$")
    if m then r = m end
  end
  return r and (#r > 300 and r:sub(1, 297) .. "..." or r) or nil
end

-- the collector's pid when its pid file names a live lookoutd (not a pid reused by something else)
local function collector(E)
  local pid = tonumber((E.sys.readf(E.run .. "/collector.pid") or ""):match("%d+") or "")
  if not pid then return nil end
  local cmd = E.sys.readf("/proc/" .. pid .. "/cmdline") or ""
  return cmd:find("lookoutd", 1, true) and pid or nil
end

-- where the dashboard answers: the first of server.listen (cli.lua _listen)
local function dashboard(E)
  local out = E.sys.run_for("LOOKOUT_BASE=" .. q(E.base) .. " lua " .. q(E.base .. "/cli.lua") .. " _listen 2>/dev/null", 30) or ""
  local a = out:match("([^\n]+)")
  return a and a:match("^[%w%.%-:%[%]]+$") and ("http://" .. a .. "/") or nil
end

-- the default outside world (d in run())
local function world(E)
  local sys, F = E.sys, require "lookout.fetch"
  local name, prog = F.tool()
  return {
    get = function(url, out, header)
      if not name then return false end
      sys.run_for(F.cmd(name, prog, url, out, header, 120), 150)
      local st = sys.stat(out)
      return st ~= nil and (st.size or 0) > 0
    end,
    -- a command's output (stdout and stderr) and its exit code
    sh = function(c, secs)
      local out, why = sys.run_for("{ " .. c .. "; } 2>&1; echo \"rc=$?\"", secs)
      local rc = tonumber((out or ""):match("rc=(%d+)%s*$"))
      out = (out or ""):gsub("rc=%d+%s*$", "")
      return out, why == "timeout" and 124 or rc or 1
    end,
    sleep = function(s) sys.sleep(s) end,
    -- seconds since boot: a clock that NTP does not step
    now = function() return tonumber((sys.readf("/proc/uptime") or ""):match("^(%d+)")) or sys.time() end,
    http = function(url)
      if not name then return false end
      local out = M.dir(E) .. "/probe"
      sys.remove(out)
      sys.run_for(F.cmd(name, prog, url, out, nil, 5), 10)
      local st = sys.stat(out)   -- (some wget builds create the file even when the request fails)
      return st ~= nil and (st.size or 0) > 0
    end,
    collector = function() return collector(E) end,
    dashboard = function() return dashboard(E) end,
  }
end

-- the version `want` answers within secs: VERSION, the same collector process for STABLE_S (a
-- release that dies after a few seconds, or that procd keeps respawning, does not pass), and the
-- dashboard at `web` (the address that answered before the install; nil: not asked, so an
-- unusual server.listen never undoes a good update)
function M.healthy(E, d, want, secs, web, stable)
  stable = stable or M.STABLE_S
  local deadline, why, pid, since = d.now() + secs, "version", nil, nil
  repeat
    local p = current(E) == want and d.collector() or nil
    if current(E) ~= want then why, pid = "version", nil
    elseif not p then why, pid = "collector", nil
    elseif web and not d.http(web) then why, pid = "web", nil
    else
      if p ~= pid then pid, since = p, d.now() end
      if d.now() - since >= stable then return true end
      why = "collector"
    end
    d.sleep(3)
  until d.now() >= deadline
  return false, why
end

-- start lookout (and the tunnel when it ran before), whatever state the install left
local function ensure_started(E, d, how, tunnel)
  if how.kind == "package" then
    -- a pid file naming a live process that is not the collector stops a new collector at once
    local pid = tonumber((E.sys.readf(E.run .. "/collector.pid") or ""):match("%d+") or "")
    if pid and not collector(E) then E.sys.remove(E.run .. "/collector.pid") end
    d.sh("/etc/init.d/lookout enabled && /etc/init.d/lookout start", 60)
    if tunnel then d.sh("/etc/init.d/lookout-tunnel running || /etc/init.d/lookout-tunnel start", 60) end
  else
    d.sh(q(E.base .. "/start.sh"), 60)
  end
end

function M.run(E, id, d)
  d = d or world(E)
  local sys, S = E.sys, M.store(E)
  local j = S:read(id)
  if not j then return nil, "no such job" end
  S:claim(j)
  local U, from, to = M.dir(E), j.from, j.to
  local how = M.how(E, j.finds)
  local log = {}
  local function sh(c, secs)
    local out, rc = d.sh(c, secs)
    log[#log + 1] = "$ " .. c:gsub(" LOOKOUT_[%u_]+='[^']*'", ""):sub(1, 200)
    log[#log + 1] = out
    return out, rc
  end
  -- what the runner downloaded goes when it ends (RAM; a retry downloads again)
  local function tidy()
    for _, p in ipairs({ "install.sh", "VERSION", "probe", "new", "old" }) do sys.exec("rm -rf " .. q(U .. "/" .. p)) end
  end
  local function fail(err, detail, rolled)
    tidy()
    j.tail = tail(table.concat(log, "\n"), M.TAIL)
    j.reason = detail
    S:finish(j, false, err, { from = from, to = to, rolled_back = rolled or nil, now = current(E) }, true)
    return j
  end
  if not how or not short(from) or not short(to) then return fail("kind") end
  -- Direct .ipk asset update path (GitHub Releases rvcool5/Lookout-Mxv)
  if how.kind == "package" and (j.asset_api or j.asset_url) then
    local ipk = U .. "/new.ipk"
    local function tidy_ipk()
      for _, p in ipairs({ ipk, U .. "/probe" }) do sys.remove(p) end
    end
    local function fail_ipk(err_code, detail)
      tidy_ipk()
      j.tail = tail(table.concat(log, "\n"), M.TAIL)
      j.reason = detail
      S:finish(j, false, err_code, { from = from, to = to, now = current(E) }, true)
      return j
    end

    S:step(j, "download", "running")
    sys.remove(ipk)
    local dl_url = j.asset_api or j.asset_url
    local hdr = j.asset_api and "Accept: application/octet-stream" or nil
    local got = d.get(dl_url, ipk, hdr)
    if not got and j.asset_url and dl_url ~= j.asset_url then
      got = d.get(j.asset_url, ipk)
    end
    local head_bytes = got and sys.open(ipk, "rb")
    local magic = head_bytes and head_bytes:read(2) or ""
    if head_bytes then head_bytes:close() end
    local st_ipk = sys.stat(ipk)
    if not got or not st_ipk or (st_ipk.size or 0) < 10240 or magic ~= "\031\139" then
      S:step(j, "download", "failed", "Couldn't download the .ipk package for " .. to .. ".")
      return fail_ipk("download", "could not download valid .ipk asset")
    end
    S:step(j, "download", "ok")

    local tunnel = select(2, d.sh("/etc/init.d/lookout-tunnel running", 10)) == 0
    local web = d.dashboard()
    if web and not d.http(web) then web = nil end

    S:step(j, "install", "running")
    local PL = require "lookout.platform"
    if not PL.pkg_lock(sys) then
      S:step(j, "install", "failed", PL.BUSY_TEXT)
      return fail_ipk("busy", PL.BUSY_TEXT)
    end
    local out, rc = sh("opkg install --force-reinstall " .. q(ipk), M.INSTALL_S)
    PL.pkg_unlock(sys)
    local r = rc ~= 0 and reason(out) or nil
    S:step(j, "install", rc == 0 and "ok" or "failed", nil, nil, r)
    if rc ~= 0 then
      ensure_started(E, d, how, tunnel)
      return fail_ipk("install", r or "opkg install failed")
    end

    S:step(j, "start", "running")
    ensure_started(E, d, how, tunnel)
    local ok, why = M.healthy(E, d, to, M.HEALTH_S, web)
    local said = not ok and ({ version = "Lookout Mxv " .. to .. " was not installed.",
      collector = "Lookout Mxv " .. to .. " didn't start.", web = "The dashboard of " .. to .. " didn't answer." })[why] or nil
    S:step(j, "start", ok and "ok" or "failed", said)
    if ok then
      S:finish(j, true, nil, { from = from, to = to }, true)
      tidy_ipk()
      return j
    end
    return fail_ipk("start", said or "health check failed")
  end

  local env = how.env .. "LOOKOUT_SITE=" .. q(UP.SITE) .. " LOOKOUT_RAW=" .. q(UP.RAW) .. " "
  local inst = U .. "/install.sh"

  -- 1. download: nothing on the router changes until both releases are here and checked
  S:step(j, "download", "running")
  for _, p in ipairs({ inst, U .. "/new", U .. "/old" }) do sys.exec("rm -rf " .. q(p)) end
  local got = d.get(UP.SITE .. "/v" .. to .. "/install.sh", inst)
  if not got or not (sys.readf(inst) or ""):find(M.MARK, 1, true) then
    -- the dist branch holds the latest release only
    local rv = U .. "/VERSION"
    if d.get(UP.RAW .. "/VERSION", rv) and short(sys.readf(rv)) == to then got = d.get(UP.RAW .. "/install.sh", inst) end
  end
  if not got or not (sys.readf(inst) or ""):find(M.MARK, 1, true) then
    S:step(j, "download", "failed", "Couldn't download the installer of lookout " .. to .. ".")
    return fail("download", "could not download install.sh")
  end
  -- the installer must pick the same kind of install as this one (a package on a router where it
  -- would pick the standalone bundle would get a second copy)
  local lf, lrc = sh(env .. "sh " .. q(inst) .. " --version " .. to .. " --list-files", 60)
  local want = how.kind == "package" and "%.[ai]pk" or "%.tgz"
  if lrc ~= 0 or not lf:match(want) then
    local r = lrc ~= 0 and reason(lf) or nil
    S:step(j, "download", "failed", "The installer would install lookout differently here. Update over SSH instead.", nil, r)
    return fail("kind", r)
  end
  for _, x in ipairs({ { to, "new" }, { from, "old" } }) do
    local out, rc = sh(env .. "sh " .. q(inst) .. " --version " .. x[1] .. " --download-to " .. q(U .. "/" .. x[2]), M.DL_S)
    if rc ~= 0 then
      local r = reason(out)
      S:step(j, "download", "failed", x[2] == "new" and ("Couldn't download lookout " .. to .. ".")
        or ("Couldn't download lookout " .. from .. ", which is needed to undo the update if it fails."), nil, r)
      return fail("download", r)
    end
  end
  -- the installer itself, checked against the release's SHA256SUMS (when it lists it)
  local sum = (sys.readf(U .. "/new/SHA256SUMS") or ""):match("(%x+)%s+%*?install%.sh\n")
  if sum then
    local got2 = d.sh("{ sha256sum " .. q(inst) .. " 2>/dev/null || openssl dgst -sha256 -r " .. q(inst) .. "; } | cut -d' ' -f1", 30)
    if not got2:find(sum, 1, true) then
      S:step(j, "download", "failed", "The installer of lookout " .. to .. " doesn't match the release's checksums.")
      return fail("download", "install.sh does not match SHA256SUMS")
    end
  end
  S:step(j, "download", "ok")

  -- 2. install (procd: was the tunnel running? an opkg upgrade stops it with lookout). Before:
  -- which dashboard address answers (the same one must answer after), and the last check's
  -- answer (the new collector moves its notes to "what changed"; a rollback puts it back)
  local tunnel = how.kind == "package" and select(2, d.sh("/etc/init.d/lookout-tunnel running", 10)) == 0
  local web = d.dashboard()
  if web and not d.http(web) then web = nil end
  local checked = sys.readf(E.run .. "/update.json")
  S:step(j, "install", "running")
  -- a package upgrade runs the package manager: not while one of lookout's own jobs runs it
  -- (WireGuard, remote access, the ad blocker; platform.lua's package lock)
  local PL = require "lookout.platform"
  local pkg = how.kind == "package"
  if pkg and not PL.pkg_lock(sys) then
    S:step(j, "install", "failed", PL.BUSY_TEXT)
    return fail("busy", PL.BUSY_TEXT)
  end
  local out, rc = sh(env .. "LOOKOUT_FROM=" .. q(U .. "/new") .. " sh " .. q(inst) .. " --version " .. to, M.INSTALL_S)
  if pkg then PL.pkg_unlock(sys) end
  local r = rc ~= 0 and reason(out) or nil
  S:step(j, "install", rc == 0 and "ok" or "failed", nil, nil, r)
  -- another install holds the installer's lock (someone over SSH): it is theirs to finish
  if r and r:match("^another lookout install is") then return fail("busy", r) end

  -- 3. the new version answers
  local ok, why
  if rc == 0 then
    S:step(j, "start", "running")
    ok, why = M.healthy(E, d, to, M.HEALTH_S, web)
    local said = not ok and ({ version = "lookout " .. to .. " was not installed.",
      collector = "lookout " .. to .. " didn't start.", web = "The dashboard of lookout " .. to .. " didn't answer." })[why] or nil
    S:step(j, "start", ok and "ok" or "failed", said)
  end
  if ok then
    ensure_started(E, d, how, tunnel)
    S:finish(j, true, nil, { from = from, to = to }, true)
    tidy()
    return j
  end

  -- 4. undo: the installer stopped before changing anything (its checks), or the old version is put back
  ensure_started(E, d, how, tunnel)
  if current(E) == from and M.healthy(E, d, from, 30, web, 6) then
    return fail(rc ~= 0 and "install" or "start", r)
  end
  S:step(j, "rollback", "running", nil, "Put lookout " .. from .. " back")
  local out2, rc2 = sh(env .. "LOOKOUT_FROM=" .. q(U .. "/old") .. " sh " .. q(inst) .. " --version " .. from, M.INSTALL_S)
  ensure_started(E, d, how, tunnel)
  local back = rc2 == 0 and M.healthy(E, d, from, M.HEALTH_S, web)
  if back and checked then sys.writef(E.run .. "/update.json", checked) end
  local said = not back and ("lookout " .. from .. " couldn't be put back.") or nil
  S:step(j, "rollback", back and "ok" or "failed", said, nil, rc2 ~= 0 and reason(out2) or nil)
  return fail(rc ~= 0 and "install" or "start", r, back and true or nil)
end

------------------------------------------------------------------ what the page reads
-- the job the page shows: the running one, or the last one (a day)
function M.job(E)
  local S = M.store(E)
  local id = (E.sys.readf(M.dir(E) .. "/" .. M.KIND .. ".lock") or ""):match("^([%w%-]+)")
  local j = id and S:read(id)
  if not j or j.done then j = S:last(M.KIND, 86400) end
  if not j then return nil end
  local v = { id = j.id, done = j.done and true or false, ok = j.ok, from = j.from, to = j.to, t0 = j.t0, t1 = j.t1,
              error = j.error, reason = j.reason, steps = {}, tail = j.done and not j.ok and j.tail or nil }
  if not j.done and gone(E, j) then v.done, v.ok, v.error = true, false, "stopped" end
  if type(j.result) == "table" then v.rolled_back = j.result.rolled_back end
  for _, s in ipairs(type(j.steps) == "table" and j.steps or {}) do
    v.steps[#v.steps + 1] = { id = s.id, text = s.text, status = s.status, detail = s.detail, tech = s.tech }
  end
  return v
end

function M.view(E, o)
  local ok, why = M.can(E, o)
  return { can = ok and true or false, why = why, job = M.job(E) }
end

function M.finalize(E) M.store(E):running(M.KIND) end

return M
