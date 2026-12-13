local T = ...
local sys = require "lookout.sys"
local setup = require "lookout.setup"

local COMMIT, RESTART, START = "uci commit dhcp", "/etc/init.d/dnsmasq restart >/dev/null 2>&1", "/etc/init.d/dnsmasq start >/dev/null 2>&1"

-- A fake dnsmasq: its pids change when restart/start run and at scripted times after them.
-- o.before: pids before the step; o.restart / o.start: pids right after that command, then
-- o.restart_at / o.start_at = { { tenths after the command, pids }, ... }. The clock only moves
-- in sleep(), in tenths of a second, so a check that polls once cannot see a late process.
-- o.mem: the wizard's step table, passed on (and changed) like STEP.dns_restart does.
-- o.ctx + o.step: run the step through setup.run_job with that context instead.
-- o.others: pids pidof also lists that are not daemons; then pids() returns both lists, as the
-- probe does (without it, one value, like an older probe). o.churn: from the restart on, every
-- pids() call shows one new daemon that is gone by the next call (a respawn loop).
-- o.jump: seconds the wall clock jumps when the restart (or start) runs.
local function run(o)
  local calls, clock, events, pids, n, jump = {}, 0, {}, o.before or { 100 }, 0, 0
  local probe = {}
  function probe:setup()
    if o.why then return nil, o.why end
    return { changes = o.changes or { COMMIT }, restart = not o.no_restart and "/etc/init.d/dnsmasq restart" or nil }
  end
  if not o.no_pids then
    function probe:pids()
      if o.churning then n = n + 1; pids = { 1000 + n } end
      local c, all = {}, {}
      for i, p in ipairs(pids) do c[i] = p; all[i] = p end
      if not o.others then return c end
      for _, p in ipairs(o.others) do if not o.has(all, p) then all[#all + 1] = p end end
      return c, all
    end
  end
  local function after(now, at)
    events = {}
    for _, e in ipairs(at or {}) do events[#events + 1] = { clock + e[1], e[2] } end
    pids = now
  end
  local exec, sleep, now = sys.exec, sys.sleep, sys.now
  o.has = function(l, v) for _, x in ipairs(l) do if x == v then return true end end end
  sys.now = function() return clock / 10 + jump end
  sys.sleep = function(s)
    clock = clock + math.floor(s * 10 + 0.5)
    while events[1] and events[1][1] <= clock do pids = table.remove(events, 1)[2] end
  end
  sys.exec = function(cmd)
    calls[#calls + 1] = cmd
    if cmd == table.concat(o.changes or { COMMIT }, " && ") then return o.commit or 0 end
    if cmd == RESTART or cmd == START then jump = jump + (o.jump or 0); o.churning = o.churn end
    if cmd == RESTART then after(o.restart or {}, o.restart_at); return o.restart_rc or 0 end
    if cmd == START then o.started_at = clock; after(o.start or {}, o.start_at); return 0 end
    return 127
  end
  local ok, st, detail
  if o.ctx then   -- through the step itself: the wizard (ctx = {}) or the CLI (ctx = { cli = true })
    o.ctx.probes = { dns_setup = probe }
    ok, st = pcall(setup.run_job, { steps = { o.step } }, o.ctx)
    if ok then st, detail = o.step.status, o.step.detail end
  else
    ok, st, detail = pcall(setup.dns_logging_on, { dns_setup = probe }, o.mem)
  end
  sys.exec, sys.sleep, sys.now = exec, sleep, now
  assert(ok, st)
  return st, detail, calls, clock
end

local function has(detail, cmd) T.ok(detail:find(cmd, 1, true), "names " .. cmd .. ": " .. detail) end
local function has_start(detail) has(detail, "/etc/init.d/dnsmasq start") end

T.test("setup dns: a restart that kills dnsmasq gets one start, after the whole wait", function()
  for _, rc in ipairs({ 0, 1 }) do
    local o = { restart_rc = rc, start = { 200 } }
    local st, detail, calls, clock = run(o)
    T.eq(st, "ok"); T.eq(detail, "dnsmasq stopped during the restart and was started again.")
    T.same(calls, { COMMIT, RESTART, START })
    T.ok(o.started_at >= 20, "start only after the 2 s wait")
    T.ok(clock - o.started_at >= 5, "the new process is checked again after the settle wait")
  end
  local st, detail, calls = run({ start = {} })
  T.eq(st, "failed"); T.match(detail, "did not start again"); has_start(detail)
  T.eq(detail, "dnsmasq stopped and did not start again, so new devices cannot get an address. Run /etc/init.d/dnsmasq start on the router.")
  T.same(calls, { COMMIT, RESTART, START })
end)

T.test("setup dns: a restart that exits non-zero but brings up a new daemon is ok", function()
  local st, detail, calls = run({ restart_rc = 1, restart = { 201 } })
  T.eq(st, "ok"); T.eq(detail, "dnsmasq restarted in 0.0 s."); T.same(calls, { COMMIT, RESTART })
end)

T.test("setup dns: no start for a daemon that was stopped before setup", function()
  local st, detail, calls = run({ before = {} })
  T.eq(st, "failed")
  T.eq(detail, "dnsmasq was not running before this step and is still stopped. To start it, run /etc/init.d/dnsmasq start on the router.")
  T.same(calls, { COMMIT, RESTART })
  st, detail, calls = run({ before = {}, restart = { 300 } })
  T.eq(st, "ok"); T.match(detail, "restarted in"); T.same(calls, { COMMIT, RESTART })
end)

T.test("setup dns: the old process alone does not count as restarted", function()
  local st, detail, calls, clock = run({ restart = { 100 } })
  T.eq(st, "failed"); T.match(detail, "previous settings"); T.match(detail, "query logging is not on yet")
  has(detail, "/etc/init.d/dnsmasq restart")
  T.same(calls, { COMMIT, RESTART }, "never a start while the old dnsmasq runs")
  T.ok(clock >= 20 and clock <= 25, "the wait stays near 2 s, got " .. clock)
  -- the old one still exiting, the new one up a little later; the time is until it was first seen
  st, detail, calls = run({ restart = { 100 }, restart_at = { { 4, {} }, { 8, { 201 } } } })
  T.eq(st, "ok"); T.eq(detail, "dnsmasq restarted in 0.8 s."); T.same(calls, { COMMIT, RESTART })
  -- two daemons before, one survives: still the previous settings
  local mem = {}
  st, detail, calls = run({ before = { 100, 101 }, restart = { 101 }, mem = mem })
  T.eq(st, "failed"); T.match(detail, "previous settings"); T.same(calls, { COMMIT, RESTART })
  T.same(mem.dns_retry, { restart = { 101 } })
end)

T.test("setup dns: a new process late in the window counts", function()
  local st, detail, calls, clock = run({ restart_at = { { 16, { 201 } } } })
  T.eq(st, "ok"); T.eq(detail, "dnsmasq restarted in 1.6 s."); T.same(calls, { COMMIT, RESTART })
  T.ok(clock >= 21, "seen at 1.6 s, then the settle wait")
  -- a short-lived one at the end of the window, the real one while it was settling
  st, detail, calls = run({ restart_at = { { 18, { 201 } }, { 20, { 202 } } } })
  T.eq(st, "ok"); T.eq(detail, "dnsmasq restarted in 2.3 s."); T.same(calls, { COMMIT, RESTART }, "no needless start")
end)

T.test("setup dns: a new process that dies in the settle wait does not count", function()
  local st, detail, calls = run({ restart = { 201 }, restart_at = { { 2, {} } }, start = { 202 } })
  T.eq(st, "ok"); T.match(detail, "started again"); T.same(calls, { COMMIT, RESTART, START })
  -- and after the start too (a respawn loop)
  st, detail, calls = run({ restart = { 201 }, restart_at = { { 2, {} } }, start = { 202 }, start_at = { { 2, {} } } })
  T.eq(st, "failed"); T.match(detail, "did not start again"); has_start(detail)
  T.same(calls, { COMMIT, RESTART, START })
end)

T.test("setup dns: Retry restarts a daemon that survived, unless it was restarted by hand", function()
  local mem = {}
  local st, detail = run({ restart = { 100 }, mem = mem })
  T.eq(st, "failed"); T.same(mem.dns_retry, { restart = { 100 } })
  T.eq(detail, "dnsmasq did not restart and still runs with its previous settings, so query logging is not on yet. Retry to run it again. If that fails too, run /etc/init.d/dnsmasq restart on the router, then retry.")
  local calls
  st, detail, calls = run({ why = "nothing to change", before = { 100 }, restart = { 300 }, mem = mem })
  T.eq(st, "ok"); T.match(detail, "restarted in"); T.same(calls, { RESTART }); T.eq(mem.dns_retry, nil)
  -- it survives the Retry as well: remembered again, no start
  mem = { dns_retry = { restart = { 100 } } }
  st, detail, calls = run({ why = "nothing to change", before = { 100 }, restart = { 100 }, mem = mem })
  T.eq(st, "failed"); T.match(detail, "previous settings"); T.same(calls, { RESTART }); T.same(mem.dns_retry, { restart = { 100 } })
  -- restarted by hand: a new pid, nothing to do
  mem = { dns_retry = { restart = { 100 } } }
  st, detail, calls = run({ why = "nothing to change", before = { 300 }, mem = mem })
  T.eq(st, "ok"); T.eq(detail, "Query logging was already on."); T.same(calls, {}); T.eq(mem.dns_retry, nil)
end)

T.test("setup dns: Retry starts a daemon this step stopped, and nothing else", function()
  local mem = {}
  local st, detail = run({ start = {}, mem = mem })
  T.eq(st, "failed"); T.same(mem.dns_retry, { start = true })
  T.eq(detail, "dnsmasq stopped and did not start again, so new devices cannot get an address. Retry to run it again. If that fails too, run /etc/init.d/dnsmasq start on the router, then retry.")
  local calls
  st, detail, calls = run({ why = "nothing to change", before = {}, start = { 400 }, mem = mem })
  T.eq(st, "ok"); T.match(detail, "dnsmasq started in"); T.same(calls, { START }); T.eq(mem.dns_retry, nil)
  mem = { dns_retry = { start = true } }
  st, detail, calls = run({ why = "nothing to change", before = {}, start = {}, mem = mem })
  T.eq(st, "failed"); T.match(detail, "did not start again"); T.same(calls, { START }); T.same(mem.dns_retry, { start = true })
  -- started by hand meanwhile
  mem = { dns_retry = { start = true } }
  st, detail, calls = run({ why = "nothing to change", before = { 500 }, mem = mem })
  T.eq(st, "ok"); T.same(calls, {}); T.eq(mem.dns_retry, nil)
  -- no memory (first run, a daemon stopped before setup, the 04:00 path): no action
  for _, m in ipairs({ {}, false }) do
    st, detail, calls = run({ why = "nothing to change", before = {}, mem = m or nil })
    T.eq(st, "failed"); T.match(detail, "not running"); has_start(detail); T.same(calls, {})
  end
  -- a stopped-before failure leaves nothing for Retry to do
  mem = {}
  run({ before = {}, mem = mem }); T.eq(mem.dns_retry, nil)
end)

T.test("setup dns: commit failure, no restart in the plan, other reasons, odd commands", function()
  local st, detail, calls = run({ commit = 1 })
  T.eq(st, "failed"); T.eq(detail, "dnsmasq's settings could not be saved, so dnsmasq was not restarted or changed."); T.same(calls, { COMMIT })
  st, detail, calls = run({ no_restart = true })
  T.eq(st, "ok"); T.match(detail, "Query logging configured"); T.same(calls, { COMMIT })
  st, detail, calls = run({ why = "no dnsmasq section" })
  T.eq(st, "failed"); T.eq(detail, "no dnsmasq section"); T.same(calls, {})
  st, detail, calls = run({ changes = { "uci set dhcp.x=1; reboot" } })
  T.eq(st, "failed"); T.eq(detail, "unexpected command"); T.same(calls, {})
end)

T.test("setup dns: nothing to change reports a stopped dnsmasq, and does not start it", function()
  local st, detail, calls = run({ why = "nothing to change" })
  T.eq(st, "ok"); T.eq(detail, "Query logging was already on."); T.same(calls, {})
  st, detail, calls = run({ why = "nothing to change", before = {} })
  T.eq(st, "failed")
  T.eq(detail, "Query logging is on, but dnsmasq is not running, so new devices cannot get an address. Run /etc/init.d/dnsmasq start on the router.")
  T.same(calls, {})
  -- the wizard has a Retry button, so its text names it
  st, detail, calls = run({ why = "nothing to change", before = {}, mem = {} })
  T.eq(detail, "Query logging is on, but dnsmasq is not running, so new devices cannot get an address. Run /etc/init.d/dnsmasq start on the router, then retry.")
  T.same(calls, {})
end)

T.test("setup dns: the wizard's step keeps a Retry memory, the CLI's step does not", function()
  local step = { id = "dns_restart", status = "pending" }
  local st, detail, calls = run({ restart = { 100 }, ctx = {}, step = step })
  T.eq(st, "failed"); T.match(detail, "Retry to run it again"); T.same(step.dns_retry, { restart = { 100 } })
  T.same(calls, { COMMIT, RESTART })
  -- the CLI has no Retry: a second run is a new job
  step = { id = "dns_restart", status = "pending" }
  st, detail, calls = run({ restart = { 100 }, ctx = { cli = true }, step = step })
  T.eq(st, "failed"); T.eq(step.dns_retry, nil); T.same(calls, { COMMIT, RESTART })
  T.eq(detail, "dnsmasq did not restart and still runs with its previous settings, so query logging is not on yet. Run /etc/init.d/dnsmasq restart on the router.")
end)

T.test("setup dns: a probe without pids() falls back to the restart's exit code", function()
  local st, detail, calls, clock = run({ no_pids = true, restart = {} })
  T.eq(st, "ok"); T.match(detail, "restarted in"); T.same(calls, { COMMIT, RESTART }); T.eq(clock, 0)
  st, detail, calls = run({ no_pids = true, restart_rc = 1 })
  T.eq(st, "failed")
  T.eq(detail, "The dnsmasq restart reported an error. If dnsmasq is not running, new devices cannot get an address: run /etc/init.d/dnsmasq start on the router.")
  T.same(calls, { COMMIT, RESTART })
  st, detail = run({ no_pids = true, restart_rc = 1, mem = {} })
  T.match(detail, "on the router, then retry%.$")
  st, detail, calls = run({ no_pids = true, why = "nothing to change" })
  T.eq(st, "ok"); T.same(calls, {})
end)

T.test("setup dns: the Retry memory survives the job file and Retry, and is not served", function()
  local job = setup.job_new("0123abcd", { actions = { { id = "dns_restart", text = "Turn on DNS query logging", consent = "dns_restart" } } }, { "dns_restart" })
  local s = job.steps[1]
  s.status, s.detail, s.dns_retry = "failed", "x", { restart = { 100 } }
  job.done = true
  job = sys.json.parse(sys.json.stringify(job))
  setup.retry(job)
  T.eq(job.steps[1].status, "pending"); T.same(job.steps[1].dns_retry, { restart = { 100 } })
  local pub = setup.job_public(job)
  T.eq(pub.steps[1].dns_retry, nil)
  T.eq(sys.json.stringify(pub):find("dns_retry", 1, true), nil)
end)

T.test("setup dns: a pid pidof listed before the restart never counts as new", function()
  -- 150: a TCP child of the old daemon, reparented when it died, now looks like a daemon
  local st, detail, calls = run({ others = { 150 }, restart = { 150 }, start = { 150 } })
  T.eq(st, "failed"); T.match(detail, "did not start again"); T.same(calls, { COMMIT, RESTART, START })
  st, detail, calls = run({ others = { 150 }, restart = { 150 }, start = { 150, 202 } })
  T.eq(st, "ok"); T.match(detail, "started again"); T.same(calls, { COMMIT, RESTART, START })
end)

T.test("setup dns: a respawn loop ends the check after one more look", function()
  local o = { churn = true }
  local st, detail, calls, clock = run(o)
  T.eq(st, "failed"); T.match(detail, "did not start again"); T.same(calls, { COMMIT, RESTART, START })
  T.ok(o.started_at <= 30, "the restart check ends within 3 s, took " .. o.started_at / 10)
  T.ok(clock - o.started_at <= 30, "so does the start check, took " .. (clock - o.started_at) / 10)
end)

T.test("setup dns: no duration after the clock jumped", function()
  for _, j in ipairs({ 100000, -50 }) do
    local st, detail = run({ restart = { 201 }, jump = j })
    T.eq(st, "ok"); T.eq(detail, "dnsmasq restarted.")
    st, detail = run({ why = "nothing to change", before = {}, start = { 400 }, jump = j, mem = { dns_retry = { start = true } } })
    T.eq(st, "ok"); T.eq(detail, "dnsmasq started.")
    st, detail = run({ no_pids = true, jump = j })
    T.eq(st, "ok"); T.eq(detail, "dnsmasq restarted.")
  end
  local _, detail = run({ restart = { 201 }, restart_at = { { 0, { 201 } } }, jump = 0 })
  T.eq(detail, "dnsmasq restarted in 0.0 s.")
end)

T.test("setup dns: Retry chains a failed restart into a start, and never starts unasked", function()
  local mem = { dns_retry = { restart = { 100 } } }
  local st, detail, calls = run({ why = "nothing to change", before = { 100 }, restart = {}, start = {}, mem = mem })
  T.eq(st, "failed"); T.match(detail, "did not start again"); T.same(calls, { RESTART, START })
  T.same(mem.dns_retry, { start = true })
  st, detail, calls = run({ why = "nothing to change", before = {}, start = { 400 }, mem = mem })
  T.eq(st, "ok"); T.match(detail, "dnsmasq started in"); T.same(calls, { START }); T.eq(mem.dns_retry, nil)
  -- remembered a restart, but the daemon is gone and nothing runs: no start
  mem = { dns_retry = { restart = { 100 } } }
  st, detail, calls = run({ why = "nothing to change", before = {}, mem = mem })
  T.eq(st, "failed"); T.match(detail, "not running"); T.same(calls, {}); T.eq(mem.dns_retry, nil)
end)

T.test("setup dns: Continue without it drops the Retry memory", function()
  local job = { steps = { { id = "dns_restart", status = "failed", detail = "x", dns_retry = { start = true } }, { id = "restart", status = "pending" } } }
  setup.skip(job)
  T.eq(job.steps[1].status, "skipped"); T.eq(job.steps[1].dns_retry, nil)
end)

T.test("setup dns: Continue without it says what to run, with no Retry advice", function()
  local P = "Left out: "
  local cases = {
    { { restart = { 100 } }, "dnsmasq did not restart and still runs with its previous settings, so query logging is not on yet. Run /etc/init.d/dnsmasq restart on the router." },
    { { start = {} }, "dnsmasq stopped and did not start again, so new devices cannot get an address. Run /etc/init.d/dnsmasq start on the router." },
    { { why = "nothing to change", before = {} }, "Query logging is on, but dnsmasq is not running, so new devices cannot get an address. Run /etc/init.d/dnsmasq start on the router." },
    { { no_pids = true, restart_rc = 1 }, "The dnsmasq restart reported an error. If dnsmasq is not running, new devices cannot get an address: run /etc/init.d/dnsmasq start on the router." },
    -- failures without Retry advice keep their text
    { { commit = 1 }, "dnsmasq's settings could not be saved, so dnsmasq was not restarted or changed." },
    { { before = {} }, "dnsmasq was not running before this step and is still stopped. To start it, run /etc/init.d/dnsmasq start on the router." },
  }
  for i, c in ipairs(cases) do
    local o, step = c[1], { id = "dns_restart", text = "Turn on DNS query logging", status = "pending" }
    o.ctx, o.step = {}, step
    local st, detail = run(o)
    T.eq(st, "failed")
    -- the plain text stays on the router: the job file keeps it, GET apply?job= does not serve it
    local job = sys.json.parse(sys.json.stringify({ steps = { step, { id = "restart", status = "pending" } }, done = true }))
    T.eq(sys.json.stringify(setup.job_public(job)):find("dns_plain", 1, true), nil)
    setup.skip(job)
    local s = job.steps[1]
    T.eq(s.status, "skipped"); T.eq(s.detail, P .. c[2]); T.eq(s.dns_plain, nil); T.eq(s.dns_retry, nil)
    T.eq(s.detail:find("etry", 1, true), nil, "no Retry advice: " .. s.detail)
    if i <= 4 then T.match(detail, "then retry%.$") else T.eq(detail, c[2]) end
  end
  -- a failure with Retry advice, then one without: the left-out text is the latest failure's
  local step = { id = "dns_restart", status = "pending" }
  run({ restart = { 100 }, ctx = {}, step = step }); T.ok(step.dns_plain)
  step.status = "pending"
  run({ commit = 1, ctx = {}, step = step }); T.eq(step.dns_plain, nil)
  local job = { steps = { step } }
  setup.skip(job)
  T.eq(job.steps[1].detail, "Left out: dnsmasq's settings could not be saved, so dnsmasq was not restarted or changed.")
end)
