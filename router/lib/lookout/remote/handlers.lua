-- remote/handlers: the root side of remote access. Its actions (COMMANDS, run through
-- commands.lua: by the collector, or in the request on a tarball install, which runs the API as
-- root), plus a once-a-minute tick for the Health items and the daily re-check of the
-- Cloudflare Tunnel.
--
--   COMMANDS, KINDS   remote_apply, remote_job, remote_authkey, remote_logs, with their answers
--   handlers(ctx) -> new(ctx).handlers
--   R = new{ cfg, base, run, data, scriptenv, sys }
--   R.handlers   remote_apply, remote_job, remote_authkey, remote_logs  (args already validated)
--   R.tick(now)  health items and the daily verification (never in replay or one-shot runs)
--   R.health     the current health items (a list; lookoutd adds them to state.health)
local C = require "lookout.remote.common"
local JOBS = require "lookout.remote.jobs"
local M = {}

M.MOD = { tailscale = "lookout.remote.tailscale", cloudflare = "lookout.remote.cloudflare" }
M.VERBS = { check = true, verify = true, connect = true, disconnect = true, remove = true, run_anyway = true }
M.TICK_S = 60

function M.mod(kind) return require(M.MOD[kind]) end

------------------------------------------------------------------ actions (commands.lua)
-- which tool, which job, and its inputs
M.KINDS = {}
local K = M.KINDS
function K.rkind(v)
  if v == "tailscale" or v == "cloudflare" then return v end
  return nil, "kind"
end
function K.rverb(v)
  if type(v) == "string" and M.VERBS[v] then return v end
  return nil, "verb"
end
function K.hostname(v)
  if type(v) == "string" and #v <= 253 and v:match("^[%w][%w%-%.]*%.[%a][%w%-]*$") and not v:find("..", 1, true) then return v:lower() end
  return nil, "hostname"
end
function K.secret(v)   -- a tunnel token or an auth key: one word of URL-safe characters
  if type(v) == "string" and #v >= 8 and #v <= 4096 and v:match("^[%w%+/=_%-]+$") then return v end
  return nil, "secret"
end
local RCONSENTS = { install = true, fw_zone = true, routes = true }
function K.rconsents(v)   -- a fixed set
  if type(v) ~= "table" then return nil, "consents" end
  local out = {}
  for _, c in ipairs(v) do if RCONSENTS[c] then out[#out + 1] = c else return nil, "consents" end end
  return out
end
function K.ropts(v)   -- Tailscale options: what to make reachable (remote/tailscale.lua)
  if type(v) ~= "table" then return nil, "options" end
  local out = {}
  for _, k in ipairs({ "dashboard", "ssh", "routes" }) do
    if v[k] ~= nil then if type(v[k]) ~= "boolean" then return nil, "options" end; out[k] = v[k] end
  end
  if v.expose ~= nil then if v.expose ~= "serve" and v.expose ~= "bind" then return nil, "options" end; out.expose = v.expose end
  return out
end

-- answers (/api/remote/*): a refusal the page explains is 409, a started job is 202 { job }
-- (while the collector has not taken the request, its id is the job's id)
local CONFLICT = { outside = true, not_set_up = true, busy = true, vendor_firmware = true }
local function fail(o) return CONFLICT[o.error] and "409 Conflict" or "400 Bad Request", { error = o.error } end
local function job(o)
  if o.status then return nil end
  if o.queued then return "202 Accepted", { job = o.queued } end
  if not o.ok then return fail(o) end
  return "202 Accepted", o.result or {}
end
M.COMMANDS = {
  remote_apply = { args = { kind = "rkind", options = "ropts?", consents = "rconsents?", token = "secret?", hostname = "hostname?" }, reply = job },
  remote_job = { args = { kind = "rkind", verb = "rverb", uninstall = "bool?", hostname = "hostname?" }, reply = job },
  remote_authkey = { args = { kind = "rkind", job = "jobid", authkey = "secret" }, reply = function(o)
    if o.status then return nil end
    if o.queued or o.ok then return "200 OK", { ok = true } end
    return fail(o)
  end },
  remote_logs = { args = { kind = "rkind" }, reply = function(o)
    if o.status then return nil end
    if o.queued then return "202 Accepted", { lines = {}, pending = true } end
    if not o.ok then return fail(o) end
    return "200 OK", { lines = (o.result or {}).lines or {} }
  end },
}

-- health items from the stored settings (no commands, a few file checks)
function M.health_items(E, now)
  local sys = E.sys
  local out = {}
  local ts, cf = C.section(E, "tailscale"), C.section(E, "cloudflare")
  -- one item for both (the banner keys items by id)
  local gone = {}
  if ts.owner == "lookout" and ts.enabled == "1" and not M.mod("tailscale").bin(E) then gone[#gone + 1] = "Tailscale" end
  if cf.owner == "lookout" and cf.enabled == "1" then
    local bin = cf.bin ~= "" and cf.bin or nil
    if not (bin and sys.exists(bin)) and not sys.exists("/usr/bin/cloudflared") then gone[#gone + 1] = "Cloudflare Tunnel" end
  end
  if #gone > 0 then
    out[#out + 1] = { id = "remote_missing", level = "warn", since = now, action = "view:remote", fix = (#gone > 1 and "Reinstall them" or "Reinstall it") .. " from Settings → Remote access.",
      text = table.concat(gone, " and ") .. (#gone > 1 and " are" or " is") .. " no longer installed, so remote access through " .. (#gone > 1 and "them" or "it") .. " is off. Firmware upgrades remove added packages." }
  end
  if cf.owner == "lookout" and cf.verify == "exposed" then
    local paused = cf.public_stopped == "1" and cf.allow_public ~= "1"
    local host = cf.hostname ~= "" and cf.hostname or "your hostname"
    out[#out + 1] = { id = "remote_public", level = "error", since = tonumber(cf.checked_at) or now, action = "view:remote",
      fix = "Add a Cloudflare Access application for " .. host .. ", then check again in Settings → Remote access.",
      text = paused and "lookout stopped the Cloudflare Tunnel because anyone on the internet could reach your dashboard's sign-in page."
                    or "Anyone on the internet can reach your dashboard's sign-in page at " .. host .. " without a Cloudflare Access sign-in." }
  end
  return out
end

function M.new(ctx)
  local E = C.env(ctx)
  local R = { E = E, health = {} }
  local H = {}

  local S = JOBS.store(E)
  local function start(verb, kind, args, id)
    local mod = M.mod(kind)
    local jid, why = JOBS.start(E, verb, kind, args, id, mod.steps(verb, args.options))
    if not jid then return nil, why end
    return { job = jid }
  end

  function H.remote_apply(a, req)
    E = C.env(ctx); R.E = E
    local mod = M.mod(a.kind)
    local st = mod.status(E)
    if st.installed and not st.managed then return nil, "outside" end
    if C.platform(E).firmware == "vendor" then return nil, "vendor_firmware" end
    return start("apply", a.kind, { options = a.options or {}, consents = a.consents or {}, token = a.token, hostname = a.hostname }, req.id)
  end

  function H.remote_job(a, req)
    E = C.env(ctx); R.E = E
    if not M.VERBS[a.verb] then return nil, "verb" end
    local st = M.mod(a.kind).status(E)
    if st.installed and not st.managed and a.verb ~= "check" and not (a.verb == "verify" and a.kind == "cloudflare") then return nil, "outside" end
    if a.verb ~= "check" and a.verb ~= "verify" and not st.managed then return nil, "not_set_up" end
    if a.verb == "run_anyway" and a.kind ~= "cloudflare" then return nil, "verb" end
    return start(a.verb, a.kind, { uninstall = a.uninstall, hostname = a.hostname }, req.id)
  end

  -- "I have an auth key" while a sign-in is waiting: the running job picks the file up
  function H.remote_authkey(a)
    if a.kind ~= "tailscale" then return nil, "kind" end
    S = JOBS.store(E)
    local j = S:read(a.job)
    if not j or j.done or j.kind ~= "tailscale" then return nil, "job" end
    if not tostring(a.authkey):match("^tskey%-[%w%-]+$") then return nil, "authkey" end
    S:prepare()
    local f = E.pdir .. "/" .. a.job .. ".authkey.new"
    E.sys.exec("umask 077; : > '" .. f .. "'")
    local h = E.sys.open(f, "w"); if not h then return nil, "write" end
    h:write(a.authkey); h:close()
    return { ok = true }
  end

  function H.remote_logs(a)
    local st = M.mod(a.kind).status(E)
    if not st.installed then return { lines = {} } end
    return M.mod(a.kind).logs(E)
  end

  R.handlers = H

  -- every TICK_S, and as soon as the settings change (a job that stops a public tunnel writes
  -- them), so the dashboard's Health items follow within a cycle
  local last, seen = 0, nil
  local function settings_mtime()
    local _, path = require("lookout.settings").where(E.base, E.sys)
    local st = E.sys.stat(path)
    return st and st.mtime
  end
  function R.tick(now)
    local m = settings_mtime()
    if now - last < M.TICK_S and m == seen then return end
    last, seen = now, m
    E = C.env(ctx); R.E = E; S = JOBS.store(E)
    R.health = M.health_items(E, now)
    -- daily re-check of a tunnel lookout runs (not while it is stopped for being public)
    local cf = C.section(E, "cloudflare")
    if cf.owner == "lookout" and cf.enabled == "1" and not (cf.public_stopped == "1" and cf.allow_public ~= "1") and cf.hostname and cf.hostname ~= "" then
      local due = now - (tonumber(cf.checked_at) or 0) >= M.mod("cloudflare").RECHECK_S
      if due and not S:running("cloudflare") then
        start("verify", "cloudflare", {}, string.format("daily-%.0f", math.floor(now)))
      end
    end
    S:prune(JOBS.PRUNE)
  end
  return R
end

function M.handlers(ctx) return M.new(ctx).handlers end

return M
