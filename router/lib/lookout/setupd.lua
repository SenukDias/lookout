-- setupd: the collector's side of setup (plan 16). The collector is the only part of lookout
-- that runs as root, so every step of the wizard that changes the router runs here, asked for
-- through the command spool by /api/setup/* (setup_api.lua; COMMANDS below, commands.lua):
--
--   setup_detect {}                              run the doctor again and rebuild the inventory
--   setup_apply  { job, draft, consents, schedule }   plan again from this side, then run the steps
--   setup_retry  { job }                         run the failed steps of that job again
--   setup_skip   { job }                         leave the failed optional steps out and finish
--
-- Files (all under <run>/setup, root:lookout 0750 on package installs, so the web server reads
-- them and cannot write them): inventory.json (setup.inventory) and the jobs (jobs.lua, the job
-- store: job-<id>.json is what GET /api/setup/apply?job= serves through setup.job_public). The
-- draft, password included, waits in the store's private directory (root only) while the job
-- may still need it (until it has finished without a failed step), so a job survives a restart
-- of lookout: retry and "continue without it" work after one. A job the collector was running
-- when it stopped is found out by the store (its process is gone) and finished as "stopped".
-- The doctor report stays <run>/doctor.json.
--
-- Two places use it:
--   * setup mode: while setup is not complete lookoutd records nothing and only runs serve(),
--     which answers the spool once a second; after the final step it returns "restart" and
--     lookoutd starts over in normal mode.
--   * normal mode ("Run setup again", a Fix link): lookoutd's spool hands setup_apply, _retry and
--     _skip to command-job.lua (spec.background), which builds these handlers with its own doctor
--     run; a finished setup leaves <run>/setup/restart (ask_restart) and lookoutd restarts
--     (restart_asked). setup_detect still runs in the collector (it refreshes its doctor report).
--
--   paths(cfg) -> { dir, inventory, sched, baseline, backup, key, token, web_group }
--   jobs(paths) -> the job store for setup jobs
--   step_ctx(cfg, base, run, draft, probes, report, progress) -> the context setup.run_job takes
--   COMMANDS, KINDS, handlers(ctx) -> { setup_detect, setup_apply, setup_retry, setup_skip }
--     ctx = { cfg, base, run, report = fn, probes = fn, refresh = fn }
--   serve(ctx) -> "restart" | "stop" | "running" (another collector has the pid file)
--   due(paths, probes, now)                       the 04:00 dnsmasq restart, when it is time
--   ask_restart(paths) / restart_asked(paths) -> bool   a setup finished in command-job.lua
--   health(report, baseline, o) -> { { id, level, text, action? } }  items for the dashboard banner (state.health)
local sys = require "lookout.sys"
local json = sys.json
local SETUP = require "lookout.setup"
local SPOOL = require "lookout.spool"
local C = require "lookout.config"
local S = require "lookout.settings"
local CODE = require "lookout.setupcode"
local JOBS = require "lookout.jobs"
local M = {}

M.WEB_USER = "lookout"
M.restart_wanted = false

local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

-- the web server's group, when this is a package install that has one
local function web_group()
  if S.load(nil).src ~= "uci" then return nil end
  return ("\n" .. (sys.readf("/etc/group") or "")):find("\n" .. M.WEB_USER .. ":", 1, true) and M.WEB_USER or nil
end

function M.paths(cfg)
  local key = C.key_path(cfg)
  local keydir = key:match("^(.*)/[^/]+$") or cfg.data_dir
  local run = cfg.run_dir
  return { dir = run .. "/setup", inventory = run .. "/setup/inventory.json", sched = keydir .. "/scheduled.json",
           baseline = keydir .. "/baseline.json", backup = keydir .. "/backup", key = key,
           token = CODE.token_path(cfg), web_group = web_group() }
end

function M.jobs(p) return JOBS.store({ sys = sys, dir = p.dir, group = p.web_group }) end
local function prepdir(p)
  sys.mkdir(p.dir)
  if p.web_group then sys.exec("chgrp " .. p.web_group .. " " .. q(p.dir) .. " && chmod 0750 " .. q(p.dir)) end
  M.jobs(p):prepare()
end

-- what setup.run_job needs (also `lookout setup`, which runs the steps itself as root)
function M.step_ctx(cfg, base, run, draft, probes, report, progress)
  local p = M.paths(cfg)
  return { cfg = cfg, base = base, run = run, draft = draft, probes = probes, report = report,
           settings_backup = p.backup,
           -- the key goes to server.key_file (package installs), else into the data dir the draft chose
           key_path = cfg.key_file or (draft and draft.storage and draft.storage.data_dir and (draft.storage.data_dir .. "/key")) or p.key, token_path = p.token, web_group = p.web_group,
           web_user = (cfg and cfg.server_user) or p.web_group,
           old_key_path = p.key,   -- the key the dashboard uses now (setup.lua's password step carries it over)
           sched_path = p.sched, baseline_path = p.baseline, progress = progress }
end

-- argument kinds of the wizard's actions: a job id, the wizard's draft (setup.clean_draft checks
-- every field and drops the rest) and when the dnsmasq restart may happen
M.KINDS = {}
function M.KINDS.job(v)
  if type(v) == "string" and #v >= 8 and #v <= 32 and v:match("^%x+$") then return v end
  return nil, "job"
end
function M.KINDS.draft(v)
  local d, why = SETUP.clean_draft(v)
  if not d then return nil, "draft: " .. tostring(why) end
  return d
end
function M.KINDS.schedule(v)
  if type(v) ~= "table" then return nil, "schedule" end
  local w = v.dns_restart
  if w ~= nil and w ~= "now" and w ~= "04:00" and w ~= "never" then return nil, "schedule" end
  return { dns_restart = w }
end
-- always the collector's (queue): it has the doctor report and the probes, and it restarts.
-- In normal mode the steps run in their own process (background; one at a time), which asks the
-- collector to restart through ask_restart; setup mode (serve) runs them itself.
M.COMMANDS = {
  setup_detect = { args = {}, queue = true },
  setup_apply = { args = { job = "job", draft = "draft", consents = "consents?", schedule = "schedule?" }, queue = true, background = "setup" },
  setup_retry = { args = { job = "job" }, queue = true, background = "setup" },
  setup_skip = { args = { job = "job" }, queue = true, background = "setup" },
}

-- a setup job that ran in command-job.lua finished with "restart": the collector picks it up
-- (restart_asked, once per cycle) and starts over with the new settings
function M.ask_restart(p) sys.writef(p.dir .. "/restart", tostring(sys.time())) end
function M.restart_asked(p)
  if not M.restart_wanted and sys.exists(p.dir .. "/restart") then sys.remove(p.dir .. "/restart"); M.restart_wanted = true end
  return M.restart_wanted
end

function M.handlers(ctx)
  local cfg = ctx.cfg
  local p = M.paths(cfg)
  local JS = M.jobs(p)
  local inv
  JS:running("setup")   -- a job this collector's predecessor was running is finished as "stopped"
  local function inventory(fresh)
    if inv and not fresh then return inv end
    inv = SETUP.inventory({ cfg = cfg, probes = ctx.probes(), report = ctx.report(), base = ctx.base })
    prepdir(p)
    sys.writef(p.inventory, json.stringify(inv))
    return inv
  end
  -- run the job's pending steps here, in the collector; the draft comes from the store's private
  -- file and goes back there while a failed step may still be retried
  local function run(job)
    local sec = JS:take_secret(job.id)
    if type(sec) ~= "table" or type(sec.draft) ~= "table" then
      JS:finish(job, false, "lost")
      return nil, "the settings for that job are gone; apply again"
    end
    JS:claim(job)
    local c = M.step_ctx(cfg, ctx.base, ctx.run, sec.draft, ctx.probes(), ctx.report(), function(j) JS:save(j) end)
    c.inventory = inventory()
    SETUP.run_job(job, c)
    JS:save(job)
    local pub = SETUP.job_public(job)
    if not (pub.done and pub.ok) then JS:put_secret(job.id, sec) end
    if c.restart then M.restart_wanted = true end
    -- an installed package changes what the doctor finds (the wizard reads detect again)
    for _, s in ipairs(job.steps) do
      if s.id:match("^install:") and s.status == "ok" then if ctx.refresh then ctx.refresh() end; inventory(true); break end
    end
    return pub
  end
  local function open(id)
    local j = JS:read(id)
    if j and j.kind == "setup" and not j.errors then return j end
  end
  local H = {}
  function H.setup_detect()
    if ctx.refresh then ctx.refresh() end
    local i = inventory(true)
    return { ts = i.ts }
  end
  function H.setup_apply(a)
    local settings = S.load(ctx.base)
    local st = S.setup_state(settings)
    local pl = SETUP.plan(a.draft, ctx.report(), inventory(a.draft.storage.preset == "year"), { state = st, settings = settings, cfg = cfg })
    if not pl.valid then
      prepdir(p)
      JS:save({ id = a.job, kind = "setup", done = true, ok = false, steps = {}, error = "invalid", errors = pl.errors })
      return nil, "invalid"
    end
    if not a.draft.server.password and st ~= "complete" then return nil, "password" end
    local job = SETUP.job_new(a.job, pl, a.consents, a.schedule)
    local j, why = JS:create(a.job, "setup", { steps = job.steps, ts = job.ts })
    if not j then return nil, why end
    JS:put_secret(j.id, { draft = a.draft })
    return run(j)
  end
  function H.setup_retry(a)
    local j = open(a.job)
    if not j then return nil, "no such job; apply again" end
    SETUP.retry(j)
    j.error = nil
    JS:save(j)
    return run(j)
  end
  function H.setup_skip(a)
    local j = open(a.job)
    if not j then return nil, "no such job; apply again" end
    local ok, why = SETUP.skip(j)
    if not ok then return nil, why end
    j.error = nil
    JS:save(j)
    return run(j)
  end
  H._inventory = inventory
  return H
end

-- setup mode: no recording; answer the spool until setup is complete (or stop is asked for)
-- ctx = { cfg, base, run, doctor = fn() -> report, probes, ticks }
function M.serve(ctx)
  local RUN = ctx.run
  local p = M.paths(ctx.cfg)
  sys.mkdir(RUN, RUN .. "/" .. SPOOL.CMD)
  prepdir(p)
  local PIDF = RUN .. "/collector.pid"
  local old = tonumber((sys.readf(PIDF) or ""):match("%d+") or "")
  if old and old ~= sys.getpid() and sys.kill(old, 0) then return "running" end
  sys.writef(PIDF, tostring(sys.getpid()))
  local report, probes
  local function refresh()
    local r, pr = ctx.doctor()
    if r then report = r; probes = probes or pr; sys.writef(RUN .. "/doctor.json", json.stringify(r)) end
  end
  refresh()
  local H = M.handlers({ cfg = ctx.cfg, base = ctx.base, run = RUN, refresh = refresh,
                         report = function() return report or {} end, probes = function() return probes or {} end })
  pcall(H._inventory, true)
  local n = 0
  while true do
    local ok, err = pcall(SPOOL.process, RUN, H)
    if not ok then io.stderr:write("lookout: setup: " .. tostring(err) .. "\n") end
    if M.restart_wanted then sys.remove(PIDF); return "restart" end
    n = n + 1
    if sys.readf(RUN .. "/stop") or (ctx.ticks and n >= ctx.ticks) then sys.remove(RUN .. "/stop"); sys.remove(PIDF); return "stop" end
    sys.sleep(1)
  end
end

-- the dnsmasq restart the wizard scheduled for 04:00 (setup.lua STEP.dns_restart), run by the
-- collector itself: no cron entry is added
function M.due(p, probes, now)
  local j = sys.loadjson(p.sched, nil)
  if type(j) ~= "table" or not tonumber(j.dns_restart) or now < tonumber(j.dns_restart) then return nil end
  j.dns_restart = nil
  sys.writef(p.sched, json.stringify(j))
  local st, detail = SETUP.dns_logging_on(probes)
  io.stderr:write("lookout: scheduled dnsmasq restart: " .. tostring(st) .. ": " .. tostring(detail) .. "\n")
  return st, detail
end

-- banner items (state.health): what changed since setup finished, and what needs attention
-- o = { since, migrate = migrate.run result, setup_state }
function M.health(report, baseline, o)
  o = o or {}
  local out = {}
  -- action "setup:<step>": the banner's Fix opens that wizard step (app.js hstep)
  local function add(id, level, text, step) out[#out + 1] = { id = id, level = level, text = text, action = step and ("setup:" .. step) or nil, since = o.since } end
  local r, b = type(report) == "table" and report or {}, type(baseline) == "table" and baseline or nil
  if o.migrate and o.migrate.status == "newer" then
    add("config_newer", "warn", "The settings file was written by a newer lookout. Settings stay as they are until lookout is updated.")
  end
  if o.setup_state == "in_progress" then add("setup_unfinished", "warn", "Setup was not finished.", "review") end
  local rr = r.router or {}
  if b and b.router then
    local br = b.router
    if br.release and rr.release and br.release ~= rr.release then
      add("firmware_changed", "info", ("The router's firmware changed (%s, was %s). Run setup again to check what still works."):format(rr.release, br.release), "router")
    end
    local seen = {}
    for _, c in ipairs(r.checks or {}) do seen[c.id] = c end
    for _, c in ipairs(b.checks or {}) do
      local now_c = seen[c.id]
      if c.status == "ok" and now_c and now_c.status == "unavailable" then
        add("lost_" .. c.id:gsub("%.", "_"), "warn", (SETUP.LABEL[c.id] or c.id) .. ": " .. tostring(now_c.summary or "no longer available."), "router")
      end
    end
  end
  for _, c in ipairs(r.checks or {}) do
    if c.id == "sys.clock" and c.status ~= "ok" then add("clock_unset", "info", "The router's clock is not set yet. History starts when the time is known.") end
    if c.id == "sys.ram" and c.why == "very_low_ram" then add("low_memory", "warn", "This router has very little memory. lookout keeps less history here.", "features") end
  end
  return out
end

return M
