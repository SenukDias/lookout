-- setup_cli: `lookout setup` without a browser (plan 16.10). The same draft, plan and steps as the
-- wizard (setup.lua); run as root, so the steps run here directly instead of through the spool.
--
--   lookout setup                      interactive: asks the few questions the wizard asks
--   lookout setup --auto [--consent a,b] [--password-file F]
--                                      the detected defaults; a password is generated and printed
--                                      once unless --password-file gives one. Nothing that needs
--                                      consent (downloads, installs, the dnsmasq restart) runs
--                                      unless --consent names it (ids from --print-defaults).
--   lookout setup --answers FILE       a JSON file { draft: {...}, consents: [...], schedule: {...} };
--                                      draft fields replace the detected ones (features merge per
--                                      feature). --print-defaults writes such a file to start from.
--   lookout setup --print-defaults     the detected draft, the consent ids and the schedule, as JSON
--
--   run(a, env) -> exit code      env = { base, cfg, say, err, restart }
local sys = require "lookout.sys"
local json = sys.json
local SETUP = require "lookout.setup"
local SETUPD = require "lookout.setupd"
local S = require "lookout.settings"
local M = {}

local function encode(o, pretty) return (json.stringify(o, pretty):gsub('"' .. SETUP.NULL:gsub("%p", "%%%0") .. '"', "null")) end

-- a password of 20 characters from the setup code alphabet (no look-alike characters)
function M.password()
  local c = require("lookout.setupcode").new()
  return c and c:sub(1, 20):lower() or nil
end

-- the doctor as lookoutd runs it, vendor hooks included (runtime.lua)
local function detect(cfg, base)
  local rep, probes = require("lookout.runtime").open(base, { cfg = cfg }):doctor()
  local inv = SETUP.inventory({ cfg = cfg, probes = probes, report = rep, base = base })
  return rep, probes, inv
end

-- every consent the plan for this draft could ask for
local function consent_ids(p)
  local o = {}
  for _, a in ipairs(p.actions or {}) do if a.consent ~= SETUP.NULL and a.consent then o[#o + 1] = a.consent end end
  return o
end

local function merge(base, over)
  local d = {}
  for k, v in pairs(base) do d[k] = v end
  for k, v in pairs(over or {}) do
    if k == "features" and type(v) == "table" then
      local f = {}; for a, b in pairs(base.features or {}) do f[a] = b end; for a, b in pairs(v) do f[a] = b end; d.features = f
    elseif k == "server" and type(v) == "table" then
      local s = {}; for a, b in pairs(base.server or {}) do s[a] = b end; for a, b in pairs(v) do s[a] = b end; d.server = s
    else d[k] = v end
  end
  return d
end

-- the wizard's names for features and check states (setup.js), so the prompts match the browser
local FEATURE_NAME = { dns = "DNS activity", per_device_domains = "per-device site lists", adblock = "the ad blocker",
  geo_map = "the data map", mdns = "device discovery", insights = "insights", blackbox = "the crash black box",
  block_devices = "device blocking", capture = "packet capture" }
local STATUS_NAME = { ok = "working", degraded = "limited", unavailable = "not available", failed = "failed" }

local function ask(say, prompt, default)
  io.write(prompt, default and default ~= "" and (" [" .. default .. "]") or "", ": "); io.flush()
  local l = io.read("*l")
  if l == nil then return nil end
  l = l:gsub("^%s+", ""):gsub("%s+$", "")
  if l == "" then return default end
  return l
end
local function yes(say, prompt, default)
  local a = ask(say, prompt .. " (y/n)", default and "y" or "n")
  return a and a:lower():sub(1, 1) == "y"
end

function M.run(a, env)
  local say, err, cfg, base = env.say, env.err, env.cfg, env.base
  local st = S.load(base)
  local state = S.setup_state(st)
  local rep, probes, inv = detect(cfg, base)
  local e = SETUP.enrich(rep, inv, st)
  local prop = e.proposal
  local consents, schedule = {}, { dns_restart = "never" }
  local draft = prop
  local generated

  if a.print_defaults then
    local d = SETUP.clean_draft(prop) or prop
    local p = SETUP.plan(d, rep, inv, { state = "complete", settings = st })
    say(encode({ draft = prop, consents = consent_ids(p), schedule = { dns_restart = "never" } }, true))
    return 0
  end

  if a.answers then
    local ok, j = pcall(json.parse, sys.readf(a.answers) or "")
    if not ok or type(j) ~= "table" then err("cannot read ", a.answers, " as JSON"); return 2 end
    draft = merge(prop, j.draft or {})
    consents = type(j.consents) == "table" and j.consents or {}
    if type(j.schedule) == "table" and j.schedule.dns_restart then schedule.dns_restart = j.schedule.dns_restart end
  elseif a.auto then
    draft = merge(prop, {})
  else
    -- interactive
    say("lookout setup. Detected on this router (", tostring((rep.router or {}).model or "unknown model"), "):")
    for _, c in ipairs(e.checks or {}) do say(("  %-14s %-18s %s"):format(STATUS_NAME[c.status] or c.status, c.label, tostring(c.summary or ""))) end
    say("")
    local d = merge(prop, {})
    local cands = {}
    for _, c in ipairs(inv.storage or {}) do if c.offered then cands[#cands + 1] = c end end
    if #cands > 1 then
      say("Where to keep history:")
      for i, c in ipairs(cands) do say(("  %d) %s  %s, %d MB free%s"):format(i, c.path, c.label or c.kind, math.floor((c.free_bytes or 0) / 1048576), c.recommended and "  (recommended)" or "")) end
      local n = tonumber(ask(say, "Choose", "1") or "")
      if not n or not cands[n] then err("no such choice"); return 2 end
      d.storage = { mode = cands[n].kind, data_dir = cands[n].path, preset = d.storage.preset }
    end
    local choices = "Keep history for: short (7 days), standard (31), long (90)"
    for _, c in ipairs(SETUP.estimate(d, inv).candidates) do
      if c.path == d.storage.data_dir and c.presets.year.ok then choices = choices .. ", year (365)" end
    end
    local pr = ask(say, choices, d.storage.preset)
    if pr == nil then return 2 end
    d.storage.preset = pr
    for _, f in ipairs(SETUP.FEATURES) do
      local c = e.caps[f]
      if c and c.ok then d.features[f] = yes(say, "  Turn on " .. (FEATURE_NAME[f] or (f:gsub("_", " "))) .. "?", d.features[f] == true) end
    end
    if state ~= "complete" or yes(say, "Change the dashboard password?", false) then
      sys.exec("stty -echo 2>/dev/null")
      local p = ask(say, "Dashboard password (10 characters or more; empty: generate one)", "")
      sys.exec("stty echo 2>/dev/null"); say("")
      if p == nil then return 2 end
      if p == "" then p = M.password(); generated = p end
      d.server = merge(d.server, { password = p })
    end
    draft = d
  end

  if a.consent then for c in a.consent:gmatch("[^,%s]+") do consents[#consents + 1] = c end end
  if a.password_file then
    local p = (sys.readf(a.password_file) or ""):gsub("[\r\n]+$", "")
    draft = merge(draft, { server = { password = p } })
  end
  if (a.auto or a.answers) and not (draft.server or {}).password and state ~= "complete" then
    generated = M.password()
    if not generated then err("no random source"); return 1 end
    draft = merge(draft, { server = { password = generated } })
  end

  local d, why = SETUP.clean_draft(draft)
  if not d then err("the answers have a value lookout does not accept: ", tostring(why)); return 2 end
  local p = SETUP.plan(d, rep, inv, { state = state, settings = st })
  if not p.valid then
    for _, x in ipairs(p.errors) do err(x.why, " (", x.field, ")") end
    return 2
  end
  local has_dns = false
  for _, c in ipairs(consents) do if c == "dns_restart" then has_dns = true end end
  for _, x in ipairs(p.actions) do
    if x.id == "dns_restart" and not a.auto and not a.answers and not has_dns then
      local w = ask(say, "DNS activity restarts DNS once (a few seconds without DNS). When: now, 04:00 or never", "04:00")
      if w == "now" or w == "04:00" then consents[#consents + 1] = "dns_restart"; schedule.dns_restart = w end
    elseif x.consent ~= SETUP.NULL and x.consent and x.kind == "install" and not a.auto and not a.answers then
      if yes(say, x.text .. "?", false) then consents[#consents + 1] = x.consent end
    elseif x.consent ~= SETUP.NULL and x.consent and not a.auto and not a.answers and (x.id == "fw_table" or x.id:match("^download_")) then
      consents[#consents + 1] = x.consent   -- turning the feature on is the consent (as in the wizard)
    end
  end
  if has_dns and schedule.dns_restart == "never" then schedule.dns_restart = "now" end
  local job = SETUP.job_new("cli" .. sys.time(), p, consents, schedule)
  say("lookout will:")
  for _, s in ipairs(job.steps) do say("  ", s.status == "skipped" and "skip  " or "do    ", s.text) end
  if not a.auto and not a.answers and not a.yes and not yes(say, "Apply?", true) then say("Nothing was changed."); return 1 end
  local ctx = SETUPD.step_ctx(cfg, base, cfg.run_dir, d, probes, rep, nil)
  ctx.inventory = inv
  ctx.cli = true   -- no Retry here: setup.lua's dns_restart step keeps no memory and words its failures for a second run
  ctx.progress = function(j)
    for _, s in ipairs(j.steps) do if s.status == "running" and not s.said then s.said = true; io.write("  ", s.text, " ... "); io.flush() end
      if s.said and s.status ~= "running" and not s.done_said then s.done_said = true; say(s.status, s.detail and s.detail ~= SETUP.NULL and (": " .. s.detail) or "") end end
  end
  SETUP.run_job(job, ctx)
  local okall = true
  for _, s in ipairs(job.steps) do if s.status == "failed" then okall = false end end
  if generated then say("Dashboard password: ", generated, "   (shown once; `lookout key` prints it again)") end
  if not okall then err("some steps failed; nothing after them was done. Run lookout setup again to try them again."); return 1 end
  if ctx.restart and env.restart then local r = env.restart(); if r then say("service ", r) end end
  say("Setup complete.")
  return 0
end

return M
