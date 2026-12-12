-- setup_api: /api/setup/* for the setup wizard (www/setup.js; the API is documented at the top
-- of that file, and dev/mock_setup.py is the reference for every answer's shape).
--
-- Runs inside api.lua, as the web server's user (`lookout` on package installs). It never
-- changes the router: reading is done here, and every step that needs root goes to the collector
-- through the command module (setup_detect, setup_apply, setup_retry, setup_skip; setupd.lua;
-- always queued, never waited for). The collector writes what it found to <run>/setup/ and how a
-- job is going to its job store there (jobs.lua), which this module reads.
--
-- Its own files live in <run>/websetup (the web user's, 0700): setup sessions (setupcode.lua),
-- the wrong-code counter, the last netdev sample and which spool request carries which job.
--
-- Access: status and claim are open; everything else needs the setup session cookie
-- (lookout_setup, from claim with the setup code) while setup is not complete, or, once it is,
-- the dashboard's lookout_key cookie ("Run setup again", the banner's Fix links). The browser
-- that finished setup collects its dashboard cookie with its setup session (GET apply for that
-- job, briefly); that answer ends every setup session, and `lookout setup --reset` does too.
--
--   handle(req, x) -> res   (edge.lua)   x = { cfg, base, key, keyfile, commands = the dispatcher }
local sys = require "lookout.sys"
local json = sys.json
local SETUP = require "lookout.setup"
local CODE = require "lookout.setupcode"
local EDGE = require "lookout.edge"
local S = require "lookout.settings"
local SPOOL = require "lookout.spool"
local M = {}
local NULLQ = '"' .. SETUP.NULL .. '"'

-- JSON with setup.NULL written as null (luci.jsonc cannot put a null inside a table).
-- luci.jsonc also writes a table it meets a second time as null (the report's caps share each
-- check's `install` offer), so the answer is copied into a tree first.
local function tree(v, d)
  if type(v) ~= "table" or d > 32 then return v end
  local o = {}
  for k, x in pairs(v) do o[k] = tree(x, d + 1) end
  return setmetatable(o, getmetatable(v))
end
function M.encode(o) return (json.stringify(tree(o, 0)):gsub(NULLQ:gsub("%p", "%%%0"), "null")) end

-- the network devices step 2 shows, with rates from the last call's sample
function M.netdevs(ws, inv)
  local now = sys.now()
  local prev = sys.loadjson(ws .. "/netdev.json", nil)
  if type(prev) ~= "table" or type(prev.d) ~= "table" then prev = nil end
  local wan, lanb, wifi = {}, {}, {}
  for _, w in ipairs(((inv or {}).interfaces or {}).wan or {}) do if w.device then wan[w.device] = true end; if w.phys then wan[w.phys] = true end end
  for _, l in ipairs(((inv or {}).interfaces or {}).lan or {}) do if l.device then lanb[l.device] = true end end
  for _, w in ipairs(((inv or {}).interfaces or {}).wifi or {}) do if w.name then wifi[w.name] = true end end
  local addrs = {}
  for line in sys.sh("ip -o addr show"):gmatch("[^\n]+") do
    local dev, a = line:match("^%d+:%s+([^%s@:]+)%S*%s+inet6?%s+(%S+)")
    if dev and not a:match("^fe80") then addrs[dev] = addrs[dev] or {}; table.insert(addrs[dev], a) end
  end
  local devs, cur = {}, {}
  for line in (sys.readf("/proc/net/dev") or ""):gmatch("[^\n]+") do
    local name, rest = line:match("^%s*([^:%s]+):%s*(.*)$")
    if name and name ~= "lo" then
      local n = {}; for x in rest:gmatch("%d+") do n[#n + 1] = tonumber(x) end
      local rx, tx = n[1] or 0, n[9] or 0
      cur[name] = { rx, tx }
      local d = "/sys/class/net/" .. name
      local ue = sys.readf(d .. "/uevent") or ""
      local devtype = ue:match("DEVTYPE=(%S+)")
      local kind = (sys.lstat(d .. "/bridge") and "bridge") or ((sys.lstat(d .. "/wireless") or sys.lstat(d .. "/phy80211") or devtype == "wlan") and "wifi")
                   or (devtype == "vlan" and "vlan") or (devtype == "dsa" and "port") or ((sys.readf(d .. "/type") or ""):match("^512") and "ppp")
                   or (sys.lstat(d .. "/device") and "ethernet") or "virtual"
      local master
      for _, f in ipairs(sys.ls(d)) do local m = f:match("^upper_(.+)$"); if m then master = m end end
      local sp = tonumber((sys.readf(d .. "/speed") or ""):match("%-?%d+"))
      local up = (sys.readf(d .. "/operstate") or ""):match("^(%a+)")
      local p = prev and prev.d[name]
      local dt = prev and (now - (tonumber(prev.t) or 0)) or 0
      local rbps, tbps = 0, 0
      if p and dt > 0.2 and dt < 30 then rbps = math.max(0, (rx - p[1]) * 8 / dt); tbps = math.max(0, (tx - p[2]) * 8 / dt) end
      local guess = (wan[name] and "wan") or (lanb[name] and "lan") or (master and lanb[master] and "lan") or (wifi[name] and "lan") or SETUP.NULL
      devs[#devs + 1] = { name = name, kind = kind, up = up == "up" or up == "unknown", carrier = (sys.readf(d .. "/carrier") or ""):match("^1") ~= nil,
                          speed_mbps = (sp and sp > 0) and sp or SETUP.NULL, master = master or SETUP.NULL, addrs = addrs[name] or {},
                          rx_bps = math.floor(rbps), tx_bps = math.floor(tbps), rx_bytes = rx, tx_bytes = tx, guess = guess, note = SETUP.NULL }
    end
  end
  table.sort(devs, function(a, b) return a.name < b.name end)
  sys.writef(ws .. "/netdev.json", json.stringify({ t = now, d = cur }))
  return { ts = sys.time(), devs = devs }
end

-- what the wizard shows after apply (step 7): each item { ok (NULL: does not apply), value, hint }
local function rate(bps)
  bps = tonumber(bps) or 0
  if bps >= 1e6 then return ("%.1f Mb/s"):format(bps / 1e6) end
  return ("%d kb/s"):format(math.floor(bps / 1e3 + .5))
end
function M.firstdata(cfg, inv, job, completed)
  local run = cfg.run_dir
  local st = sys.loadjson(run .. "/state.json", nil) or {}
  local now = sys.time()
  local el = completed and math.max(0, now - completed) or 0
  local ap = (inv.topology or "router") == "ap"
  local function item(ok, value, hint) return { ok = ok, value = value, hint = (not ok and el > 60) and hint or SETUP.NULL } end
  local wan = st.wan or {}
  local devs = type(st.devices) == "table" and st.devices or {}
  local nwifi = 0; for _, d in ipairs(devs) do if type(d.link) == "table" and d.link.type == "wifi" then nwifi = nwifi + 1 end end
  local nradio = type(st.radios) == "table" and #st.radios or #((inv.interfaces or {}).wifi or {})
  local dns = st.dns or {}
  local function step(id) for _, s in ipairs((job or {}).steps or {}) do if s.id == id then return s end end end
  local ds = step("data_dir")
  local hist, hwhy = sys.exists_checked(cfg.data_dir .. "/hist.json")
  local r = {
    elapsed_s = el,
    wan = ap and { ok = SETUP.NULL, value = "No internet link on an access point", hint = SETUP.NULL }
          or ((wan.down_bps or wan.up_bps) and item(true, rate(wan.down_bps) .. " down, " .. rate(wan.up_bps) .. " up")
          or item(false, "Waiting for internet counters", "No traffic on the internet interface yet.")),
    devices = #devs > 0 and item(true, #devs .. (#devs == 1 and " device found" or " devices found")) or item(false, "Looking for devices", "No devices seen yet."),
    wifi = nradio == 0 and { ok = SETUP.NULL, value = "No Wi-Fi on this router", hint = SETUP.NULL }
           or (nwifi > 0 and item(true, ("%d Wi-Fi device%s on %d radio%s"):format(nwifi, nwifi == 1 and "" or "s", nradio, nradio == 1 and "" or "s"))
           or item(false, "Reading Wi-Fi devices", "No Wi-Fi devices read yet.")),
    dns = ap and { ok = SETUP.NULL, value = "DNS runs on the main router", hint = SETUP.NULL }
          or (dns.logging == false and { ok = false, value = "Waiting for query logging to be turned on", hint = SETUP.NULL })
          or ((type(dns.today) == "table" and (tonumber(dns.today.queries) or 0) > 0) and item(true, ("%d lookups so far today"):format(dns.today.queries))
          or item(false, "Waiting for the first DNS lookup", "No lookups yet. Is query logging on?")),
    storage = (ds and ds.status == "ok") and item(true, "Write test passed in " .. cfg.data_dir) or item(false, "Testing storage", "The write test has not finished."),
    history = hist and item(true, "First history saved in " .. cfg.data_dir)
              or (hwhy == "unreadable" and item(false, "Cannot read " .. cfg.data_dir .. "/hist.json", "Check permissions on the history folder and its parent directories.")
                  or item(false, "Waiting for the first history save")),
    installs = {},
  }
  for _, s in ipairs((job or {}).steps or {}) do
    local p = s.id:match("^install:(.+)$")
    if p then r.installs[#r.installs + 1] = { pkg = p, ok = s.status == "ok", failed = s.status ~= "ok",
      value = s.status == "ok" and (p .. " installed.") or "Not installed. Install it later from Settings → Health." } end
  end
  return r
end

function M.handle(req, x)
  local cfg, method = x.cfg, req.method
  local RUN = cfg.run_dir
  local WS = RUN .. "/websetup"
  local SD = RUN .. "/setup"
  local function reply(code, obj, cookies)
    return { status = code, json = type(obj) == "string" and obj or M.encode(obj), cookies = cookies }
  end
  local name = req.name
  if not name then return reply("404 Not Found", { error = "unknown setup call" }) end
  if not sys.lstat(WS) then sys.exec("mkdir -p '" .. WS .. "' && chmod 0700 '" .. WS .. "'") end
  local q = req.q
  local now = sys.time()
  local st = S.load(x.base)
  local state = S.setup_state(st)
  local sid = req.cookie("lookout_setup")
  -- Once setup is complete a setup session opens nothing (the dashboard key does), except the
  -- one answer that hands the browser that ran setup its dashboard cookie: GET apply for the job
  -- that finished setup, for HANDOFF_S after it finished. That answer ends every setup session.
  local sess = CODE.session_ok(WS, sid, now)
  local has_sess = sess and state ~= "complete"
  local done_at = tonumber(S.get(st, "setup", "completed") or "")
  local handoff = sess and state == "complete" and name == "apply" and method == "GET" and done_at ~= nil and now - done_at <= CODE.HANDOFF_S
                  and req.q("job") ~= nil and req.q("job") == (sys.readf(WS .. "/last-job") or ""):match("^%x+")
  local key = x.key or ""
  local dash_ok = key ~= "" and EDGE.same(req.cookie("lookout_key") or "", key)
  local body = req.body or {}
  local tokenp = CODE.token_path(cfg)

  if name == "status" then
    local v = (sys.readf(x.base .. "/VERSION") or "dev"):gsub("%s+$", "")
    return reply("200 OK", { state = state, wizard_version = SETUP.WIZARD_VERSION, version = v,
      auth = { token = state ~= "complete" and CODE.read(tokenp) ~= nil, luci = sys.exists("/usr/share/luci/menu.d/luci-app-lookout.json") },
      session = has_sess or (state == "complete" and dash_ok) })
  end

  if name == "claim" then
    if method ~= "POST" then return reply("405 Method Not Allowed", { error = "POST" }) end
    local addr = req.remote_addr
    local wait = CODE.limit(WS, now, addr)
    if wait then return reply("429 Too Many Requests", { ok = false, error = "rate_limited", retry_s = wait }) end
    local t = CODE.norm(body.token)
    local code = state ~= "complete" and CODE.read(tokenp) or nil
    if code and CODE.valid(t) and EDGE.same(t, code) then
      CODE.ok(WS, addr, now)
      local id = CODE.session_new(WS)
      if not id then return reply("500 Internal Server Error", { error = "session" }) end
      return reply("200 OK", { ok = true }, { EDGE.cookie("lookout_setup", id, nil, req.secure) })
    end
    -- a browser that holds a session already is not guessing: its typo does not count
    if has_sess then return reply("403 Forbidden", { ok = false, error = "bad_token", left = CODE.LIMIT_N }) end
    local left, retry = CODE.fail(WS, now, addr)
    if retry then return reply("429 Too Many Requests", { ok = false, error = "rate_limited", retry_s = retry }) end
    return reply("403 Forbidden", { ok = false, error = "bad_token", left = left })
  end

  if not (has_sess or handoff or (state == "complete" and dash_ok)) then return reply("401 Unauthorized", { error = "setup" }) end

  local rep = sys.loadjson(RUN .. "/doctor.json", nil)
  local inv = sys.loadjson(SD .. "/inventory.json", nil)
  -- the collector's actions: queued, never waited for (the page follows the job)
  local D = x.commands
  local function submit(action, args)
    local o = D.call(action, args, 0)
    if o.queued then return o.queued end
    if o.id then return o.id end   -- the collector answered at once
    return nil, o.status and "spool" or o.error
  end

  if name == "detect" then
    local clock = sys.now()
    local reqf = WS .. "/detect.req"
    local reqt = tonumber(sys.readf(reqf) or "")
    if q("refresh") == "1" or (not inv and not reqt) then
      local id = submit("setup_detect", {})
      if not id then return reply("503 Service Unavailable", { error = "collector not reachable" }) end
      sys.writef(reqf, tostring(clock)); reqt = clock
    end
    local running = not rep or not inv or (reqt ~= nil and (tonumber(inv.ts) or 0) < reqt)
    if running and reqt and clock - reqt > 90 then
      if not (rep and inv) then return reply("503 Service Unavailable", { error = "collector not running" }) end
      running = false   -- the collector did not answer the refresh: serve what it found last
    end
    if running then
      return reply("200 OK", { v = 1, ts = now, running = true, duration_ms = SETUP.NULL, total = rep and #(rep.checks or {}) or 26,
                               router = (rep or {}).router or {}, topology = (rep or {}).topology or "unknown", tier = (rep or {}).tier or "standard", checks = {} })
    end
    local e = SETUP.enrich(rep, inv, st, cfg)
    e.running = false
    return reply("200 OK", e)
  end

  if not inv or not rep then return reply("503 Service Unavailable", { error = "not detected yet" }) end

  if name == "interfaces" then
    local nd = M.netdevs(WS, inv)
    local by = {}; for _, d in ipairs(nd.devs) do by[d.name] = d end
    local o = { wan = {}, lan = inv.interfaces.lan or {}, wifi = inv.interfaces.wifi or {} }
    for _, w in ipairs(inv.interfaces.wan or {}) do
      local d = by[w.device] or {}
      local c = {}; for k, v in pairs(w) do c[k] = v end
      c.rx_bps, c.tx_bps = d.rx_bps or 0, d.tx_bps or 0
      o.wan[#o.wan + 1] = c
    end
    return reply("200 OK", o)
  end
  if name == "netdevs" then return reply("200 OK", M.netdevs(WS, inv)) end
  if name == "storage" then return reply("200 OK", { candidates = inv.storage or {} }) end

  local function draft_of(d)
    local c, why = SETUP.clean_draft(d)
    if not c then return nil, { field = why, step = "review", why = "This setting has a value the router does not accept (" .. tostring(why) .. ")." } end
    return c
  end
  if name == "estimate" then
    if method ~= "POST" then return reply("405 Method Not Allowed", { error = "POST" }) end
    local d, e = draft_of(body)
    if not d then return reply("400 Bad Request", { error = "invalid", errors = { e } }) end
    return reply("200 OK", SETUP.estimate(d, inv))
  end
  if name == "plan" then
    if method ~= "POST" then return reply("405 Method Not Allowed", { error = "POST" }) end
    local d, e = draft_of(body)
    if not d then return reply("200 OK", { valid = false, errors = { e }, actions = {}, config_preview = "" }) end
    return reply("200 OK", SETUP.plan(d, rep, inv, { state = state, settings = st, cfg = cfg }))
  end

  if name == "apply" then
    local JS = require("lookout.jobs").store({ dir = SD })
    local function jobfile(id) local j = JS:read(id); return j and SETUP.job_public(j) end
    local function valid_job(id) return type(id) == "string" and id:match("^%x+$") and #id >= 8 and #id <= 32 and id or nil end
    if method == "POST" then
      if body.retry or body.skip then
        local id = valid_job(body.job)
        if not id then return reply("400 Bad Request", { error = "job" }) end
        local j = jobfile(id) or { steps = {} }
        if body.skip then   -- the same check the collector makes, so the page hears it now
          for _, s in ipairs(j.steps or {}) do
            if s.status == "failed" and s.required then return reply("409 Conflict", { error = "required", step = s.id }) end
          end
        end
        local sp = submit(body.skip and "setup_skip" or "setup_retry", { job = id })
        if not sp then return reply("503 Service Unavailable", { error = "collector not reachable" }) end
        sys.writef(WS .. "/job-" .. id, sp)
        for _, s in ipairs(j.steps or {}) do
          if s.status == "failed" then s.status, s.detail = body.skip and "skipped" or "pending", SETUP.NULL end
        end
        return reply("200 OK", { job = id, done = false, ok = false, steps = j.steps or {} })
      end
      local d, e = draft_of(body.draft)
      if not d then return reply("400 Bad Request", { error = "invalid", errors = { e } }) end
      local p = SETUP.plan(d, rep, inv, { state = state, settings = st, cfg = cfg })
      if not p.valid then return reply("400 Bad Request", { error = "invalid", errors = p.errors }) end
      local id = CODE.hex(8)
      if not id then return reply("500 Internal Server Error", { error = "no random source" }) end
      local consents = {}
      for i, c in ipairs(type(body.consents) == "table" and body.consents or {}) do if i <= 16 then consents[#consents + 1] = c end end
      local sched = type(body.schedule) == "table" and { dns_restart = body.schedule.dns_restart } or nil
      local sp, why = submit("setup_apply", { job = id, draft = d, consents = consents, schedule = sched })
      if not sp then return reply(why == "spool" and "503 Service Unavailable" or "400 Bad Request", { error = tostring(why) }) end
      sys.writef(WS .. "/job-" .. id, sp)
      sys.writef(WS .. "/last-job", id)
      return reply("200 OK", { job = id })
    end
    local id = valid_job(q("job"))
    if not id then return reply("400 Bad Request", { error = "job" }) end
    local request = WS .. "/job-" .. id
    local sp = sys.readf(request)
    if not sp then return reply("404 Not Found", { error = "no such job" }) end
    local res = D.outcome(sp)
    local j = jobfile(id)
    if res and res.ok == false and (not j or not j.done) then
      return reply("200 OK", { done = true, ok = false, steps = (j or {}).steps or {}, error = res.error })
    end
    if not j then return reply("200 OK", { done = false, ok = false, steps = {} }) end
    -- The spool outcome arrives after the job is saved. A recent request without an outcome
    -- may have been taken already, but the failed job on disk can still be from the last run.
    local stamp = j.done and not j.ok and not j.error and not res and sys.stat(request)
    if stamp and now - stamp.mtime < SPOOL.KEEP_S then
      for _, s in ipairs(j.steps or {}) do if s.status == "failed" then s.status, s.detail = "pending", SETUP.NULL end end
      j.done, j.ok, j.error = false, false, nil
    end
    local cookies
    if j.done and j.ok then
      -- the browser that ran setup is signed in to the dashboard (plan 16.2); the setup session ends
      local k = (sys.readf(x.keyfile()) or ""):gsub("%s", "")
      if k ~= "" then
        -- the stale setup cookie is harmless once its session file is gone
        cookies = { EDGE.cookie("lookout_key", k, 31536000, req.secure) }
        if state == "complete" then CODE.sessions_clear(WS) end
      end
    end
    return reply("200 OK", { done = j.done, ok = j.ok, steps = j.steps or {}, error = j.error }, cookies)
  end

  if name == "firstdata" then
    local id = (sys.readf(WS .. "/last-job") or ""):match("^%x+")
    local j = id and require("lookout.jobs").store({ dir = SD }):read(id) or nil
    local completed = tonumber(S.get(st, "setup", "completed") or "")
    sys.touch(RUN .. "/viewer")   -- someone is looking: the collector builds state.json again (as for the dashboard)
    return reply("200 OK", M.firstdata(cfg, inv, j, completed))
  end

  return reply("404 Not Found", { error = "unknown setup call" })
end

return M
