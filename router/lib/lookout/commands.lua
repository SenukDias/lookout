-- commands: every privileged action the web side asks for, one way (plan section 10).
--
-- The web server asks for an action by name with its arguments; this module checks them against
-- the fixed list and the action's argument kinds, then runs it where it can run:
--
--   * root adapter: the API runs as root (tarball installs, vendor firmware): the handler runs in the
--     request itself;
--   * spool adapter: the API is the unprivileged web user (package installs): the request goes
--     into the command spool (spool.lua) for the root collector, and the API waits up to WAIT_S
--     for the outcome before it answers 202 (the page asks again with the id).
--
-- Either way the answer is the same: the action's reply turns the outcome into an HTTP status
-- and body. Each feature declares its actions next to its own code:
--
--   feature.COMMANDS = { name = { args = { arg = "kind" | "kind?" }, queue = true?,
--                                 background = true | "lock"?, reply = fn(outcome) -> status, body ? } }
--   feature.KINDS    = { kind = fn(value) -> clean | nil, why }     argument kinds of its own
--   feature.handlers(ctx) -> { name = fn(args, req) -> result | nil, why }
--
-- queue: the action always goes to the collector, root or not (setup needs the collector's
-- doctor report and restarts it). background: from the spool, the collector hands it to its own
-- process (command-job.lua, spool.starter), so a slow network or package manager never holds up
-- its cycle; a string names a lock (one at a time). An outcome is { ok, result, error } or { queued = id }.
--
--   LIST                       action -> feature module (the fixed allowlist, loaded once)
--   spec(action) -> spec | nil
--   validate(action, args) -> clean | nil, why
--   reply(action, outcome) -> status, body
--   handlers(ctx, have) -> H, errs   every feature's handlers (the collector); a name declared by
--                                    a feature it is not listed for raises. have[module] = a
--                                    handler table the caller built already
--   new(o) -> D   o = { run, sys, root = bool, ctx = handler ctx (root adapter), handlers = H?,
--                       wait = s, transport = spool-like (submit, result, pending, newid) }
--     D.call(action, args[, wait]) -> outcome
--     D.dispatch(action, args) -> status, body
--     D.result(id) -> status, body       a queued action's answer (202 { queued } while pending)
--     D.outcome(id) -> outcome | nil     D.pending(id) -> bool (not taken by the collector yet)
local M = {}

M.WAIT_S = 15

local A, SY, SU, R, WE, VP = "lookout.actions", "lookout.sync.admin", "lookout.setupd", "lookout.remote.handlers", "lookout.wifienv", "lookout.vpn.handlers"
local AG = "lookout.adguard_connection"
M.FEATURES = { A, SY, SU, R, WE, VP, AG }
M.LIST = {
  -- the dashboard (actions.lua): block, unblock, kick, capture, ad block, rename, Wi-Fi rooms, switches
  block = A, unblock = A, kick = A, rename = A, capture = A, adblock = A, adblock_update = A, adblock_allow = A, adblock_deny = A, geo_update = A, update_check = A, update_install = A, adguard_install = A, adguard_drop_list = A, adguard_remove = A, adguard_login = A, dns_provider = A,
  wifi_save = A, wifi_del = A, reload = A, features = A, peer_confirm = A, ap_add = A, ap_rename = A, ap_addr = A, ap_remove = A,
  device_privacy = A, erase_history = A, reset_all = A,
  ap_setup = A, ap_check = A, ap_probe = A, ap_unlink = A, ap_pair = A, feed_pair = A, feed_unpair = A,
  adguard_connection = AG,
  -- Settings → Cloud sync (sync/admin.lua)
  sync_apply = SY, sync_client = SY, sync_remove = SY, sync_test = SY, sync_history = SY,
  -- the setup wizard (setupd.lua)
  setup_detect = SU, setup_apply = SU, setup_retry = SU, setup_skip = SU,
  -- remote access (remote/handlers.lua)
  remote_apply = R, remote_job = R, remote_authkey = R, remote_logs = R,
  -- the Channels page (wifienv.lua): switch a radio's channel and width, or restore its set width
  chan_set = WE,
  -- the VPN page and the device page (vpn/handlers.lua): send a device through a connection, a
  -- connection's name and choices; add, change, remove a connection (jobs, vpn/setup.lua), a new key; use a tunnel
  -- already on the router or a Tailscale exit node
  vpn_device = VP, vpn_conn = VP, vpn_apply = VP, vpn_job = VP, vpn_keygen = VP, vpn_adopt = VP,
}

-- Argument kinds every feature may use. Each returns the cleaned value, or nil and a reason.
local KIND = {}
M.KIND = KIND
function KIND.mac(v)
  v = type(v) == "string" and v:lower() or nil
  if v and v:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") then return v end
  return nil, "mac"
end
function KIND.ip4(v)
  if type(v) ~= "string" then return nil, "ip" end
  local a, b, c, d = v:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not d then return nil, "ip" end
  for _, o in ipairs({ a, b, c, d }) do if not o or tonumber(o) > 255 or (#o > 1 and o:sub(1, 1) == "0") then return nil, "ip" end end
  return v
end
function KIND.bool(v)
  if v == true or v == false then return v end
  return nil, "bool"
end
function KIND.num(v)
  v = tonumber(v)
  if v and v == v and v > -1e9 and v < 1e9 then return v end
  return nil, "number"
end
function KIND.date(v)
  if type(v) == "string" and v:match("^%d%d%d%d%-%d%d%-%d%d$") then return v end
  return nil, "date"
end
function KIND.consents(v)   -- consents a page gave (the feature checks which it needs)
  if type(v) ~= "table" then return nil, "consents" end
  local o = {}
  for i, c in ipairs(v) do
    if i > 16 or type(c) ~= "string" or #c > 40 or not c:match("^[%w_:%-]+$") then return nil, "consents" end
    o[#o + 1] = c
  end
  return o
end
function KIND.jobid(v)
  if type(v) == "string" and #v <= 64 and v:match("^[%w%-]+$") then return v end
  return nil, "job"
end

local specs = {}
local function feature(action)
  local mod = type(action) == "string" and M.LIST[action]
  return mod and require(mod), mod
end

function M.spec(action)
  if specs[action] then return specs[action] end
  local F = feature(action)
  local s = F and F.COMMANDS and F.COMMANDS[action]
  if not s then return nil end
  specs[action] = s
  return s
end

function M.validate(action, args)
  local spec = M.spec(action)
  if not spec then return nil, "action" end
  if args ~= nil and type(args) ~= "table" then return nil, "args" end
  args = args or {}
  local kinds = feature(action).KINDS or {}
  local out = {}
  for k, kind in pairs(spec.args or {}) do
    local opt = kind:sub(-1) == "?"
    if opt then kind = kind:sub(1, -2) end
    local v = args[k]
    if not (v == nil and opt) then
      local fn = kinds[kind] or KIND[kind]
      local c, why = fn(v)
      if c == nil then return nil, why or k end
      out[k] = c
    end
  end
  return out
end

-- the answer for an outcome: the action's own reply, else 200 with the result, 400 with the
-- error, 202 { queued } while the collector has not run it
function M.reply(action, o)
  local spec = M.spec(action)
  if spec and spec.reply then
    local st, body = spec.reply(o)
    if st then return st, body end
  end
  if o.status then return o.status, { error = o.error } end
  if o.queued then return "202 Accepted", { queued = o.queued } end
  if not o.ok then return "400 Bad Request", { error = tostring(o.error or "failed") } end
  return "200 OK", type(o.result) == "table" and o.result or {}
end

-- every feature's handlers, for the collector (and the root adapter: only the feature asked for)
local function build(mod, ctx, have, H)
  local h = have and have[mod] or require(mod).handlers(ctx)
  for name, fn in pairs(h) do
    if type(fn) == "function" and not name:match("^_") then
      if M.LIST[name] ~= mod then error("command " .. name .. ": handled by " .. mod .. " but listed for " .. tostring(M.LIST[name]), 0) end
      if H[name] then error("command " .. name .. ": two handlers", 0) end
      H[name] = fn
    end
  end
end
function M.handlers(ctx, have)
  local H, errs = {}, {}
  for _, mod in ipairs(M.FEATURES) do
    local ok, err = pcall(function() local F = require(mod); for name in pairs(F.COMMANDS or {}) do
      if M.LIST[name] ~= mod then error("command " .. name .. ": declared by " .. mod .. " but listed for " .. tostring(M.LIST[name]), 0) end end end)
    if not ok then error(err, 0) end
    local okh, e = pcall(build, mod, ctx, have, H)
    if not okh then
      if tostring(e):match("^command ") then error(e, 0) end
      errs[#errs + 1] = mod .. ": " .. tostring(e)
    end
  end
  return H, errs
end

-- run one handler: the outcome as the spool records it
function M.run(h, args, req)
  if not h then return { ok = false, error = "unsupported" } end
  local ok, res, err = pcall(h, args, req)
  if not ok then return { ok = false, error = "failed: " .. tostring(res):sub(1, 200) } end
  if res == nil or res == false then return { ok = false, error = tostring(err or "failed") } end
  return { ok = true, result = type(res) == "table" and res or nil }
end

function M.new(o)
  local sys = o.sys or require "lookout.sys"
  local T = o.transport or require "lookout.spool"
  local run = o.run
  local D = {}
  local built, done = o.handlers or {}, {}
  local function handler(action)   -- the root adapter builds only the feature it needs
    local mod = M.LIST[action]
    if not o.handlers and not done[mod] then done[mod] = true; build(mod, o.ctx or {}, nil, built) end
    return built[action]
  end

  function D.call(action, args, wait)
    local clean, why = M.validate(action, args)
    if not clean then return { ok = false, error = why } end
    if o.root and not M.spec(action).queue then
      return M.run(handler(action), clean, { id = T.newid(), action = action })
    end
    local id, e = T.submit(run, action, clean)
    if not id then return { ok = false, error = e, status = "503 Service Unavailable" } end
    if sys.touch then sys.touch(run .. "/viewer") end   -- someone is looking: the collector runs its next cycle within a second
    local t0, limit = sys.now(), wait or o.wait or M.WAIT_S
    while true do
      local r = T.result(run, id)
      if r then return { ok = r.ok, result = r.result, error = r.error, id = id } end
      if sys.now() - t0 >= limit then return { queued = id } end
      sys.sleep(0.2)
    end
  end

  function D.dispatch(action, args) return M.reply(action, D.call(action, args)) end

  function D.outcome(id)
    local r = T.result(run, id)
    return r and { ok = r.ok, result = r.result, error = r.error, id = id, action = r.action }
  end
  function D.pending(id) return T.pending(run, id) end
  function D.result(id)
    if type(id) ~= "string" or not id:match("^[%w%-]+$") or #id > 64 then return "400 Bad Request", { error = "id" } end
    local r = D.outcome(id)
    if not r then return "202 Accepted", { queued = id } end
    return M.reply(r.action, r)
  end
  return D
end

return M
