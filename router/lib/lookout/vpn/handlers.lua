-- vpn/handlers: the VPN page's and the device page's write actions (commands.lua runs them: in
-- the collector on a package install, in the request where the API runs as root), and the VPN
-- Health items. The two device and connection actions only change what is stored (lookout's
-- settings, <data>/vpn.json) and touch <run>/reload; lookoutd re-reads both and applies them
-- (vpn.lua) within its cycle. Adding, changing and removing a connection is a job (vpn/setup.lua)
-- in its own root process, through remote access's job runner (remote/jobs.lua, kind "vpn"):
-- the page follows it with GET /api/remote/job?id=.
--
--   vpn_device { mac | macs, via?, down?, dns? }   send a device (or up to MAX_DEVS at once: macs,
--                                           one rewrite of vpn.json and one table rebuild) through a
--                                           connection, change its own choices, or (no via) back to the
--                                           normal connection
--   vpn_conn   { id, name?, down?, dns?, dns4? }   a connection's name and choices
--   vpn_apply  { id?, name, conf, newkey?, down?, dns?, consents? } -> 202 { job }   add (no id) or
--                                           change a connection lookout made
--   vpn_adopt  { name, dev | exit, down?, dns?, dns4?, consents? } -> 202 { job }   a tunnel already
--                                           on the router (dev: its device), or a Tailscale exit node
--                                           (exit: its Tailscale IPv4), becomes a connection; lookout
--                                           never changes the tunnel itself (vpn/setup.lua adopt)
--   vpn_job    { verb, id?, uninstall?, consents? } -> 202 { job }   check | remove | firewall |
--                                           reinstall | restart (not for a tunnel set up outside lookout:
--                                           outside; an exit node is chosen again in Tailscale)
--   vpn_keygen { forget? } -> { public_key }   a new key pair; the private half waits, root only, in
--                                           /etc/lookout/vpn-key.new for vpn_apply { newkey = true } (a
--                                           day at most; used once). forget: delete it ({ ok }), the
--                                           dialog was closed without using it
--   health_items(V) -> { item }             vpn_down, vpn_rules, vpn_missing (lookoutd registers them)
-- Refusals: the argument kinds (id, mac, down, dns, name, dns4, conf, verb, consents); vpn_gone
-- (no such connection), vpn_not_ready (its firewall change or its packages are missing, as the
-- collector last saw it in <run>/state.json), vpn_full (MAX_DEVS devices, or 4 connections),
-- vpn_key (a new connection without a key), vpn_no_wg (no WireGuard tools for a new key), outside
-- (Restart of a tunnel lookout didn't set up), dev / exit (vpn_adopt: neither or both, or a bad one),
-- vpn_unsupported (not nftables), vendor_firmware and busy (409), the access point sentence.
--
-- Nothing heavy is loaded here until an action runs: the collector loads every feature's
-- handlers at start, and a router with no VPN connection must not pay for the engine.
local M = {}

M.AP_MODE = "this is an access point: the main router does that"
M.KEYFILE = "/etc/lookout/vpn-key.new"
M.KEY_MAX_AGE = 86400   -- a day: time to register the public key with the provider
M.MAX_CONNS = 4

local function slot(id) return type(id) == "string" and tonumber(id:match("^c([1-4])$")) or nil end
local function ip4(v)
  if type(v) ~= "string" then return nil end
  local a, b, c, d = v:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not d then return nil end
  for _, x in ipairs({ a, b, c, d }) do if #x > 3 or tonumber(x) > 255 or (#x > 1 and x:sub(1, 1) == "0") then return nil end end
  return v
end

M.KINDS = {}
local K = M.KINDS
function K.vpn_id(v)
  if slot(v) then return v end
  return nil, "id"
end
function K.vpn_down(v)   -- a device's own choice; inherit: the connection's
  if v == "block" or v == "direct" or v == "inherit" then return v end
  return nil, "down"
end
function K.vpn_cdown(v)  -- a connection's choice
  if v == "block" or v == "direct" then return v end
  return nil, "down"
end
function K.vpn_tri(v)    -- a device's DNS: through the VPN, through this router, or the connection's choice
  if v == "vpn" or v == "router" or v == "inherit" then return v end
  return nil, "dns"
end
function K.vpn_name(v)
  local n = require("lookout.nodes").check_name(v)
  if not n or n:find("'", 1, true) or #n > 32 then return nil, "name" end
  return n
end
function K.vpn_macs(v)   -- several devices at once (the VPN page's Add devices), MAX_DEVS at most
  if type(v) ~= "table" or #v == 0 or #v > require("lookout.vpn").MAX_DEVS then return nil, "macs" end
  local out, seen = {}, {}
  for _, m in ipairs(v) do
    local c = type(m) == "string" and m:lower() or nil
    if not (c and c:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$")) then return nil, "mac" end
    if not seen[c] then seen[c] = true; out[#out + 1] = c end
  end
  return out
end
function K.vpn_dns4(v)
  if type(v) ~= "table" or #v > 2 then return nil, "dns4" end
  local out = {}
  for _, a in ipairs(v) do
    if not ip4(a) then return nil, "dns4" end
    out[#out + 1] = a
  end
  return out
end
M.VERBS = { check = true, remove = true, firewall = true, reinstall = true, restart = true, enable = true, disable = true }
function K.vpn_verb(v)
  if type(v) == "string" and M.VERBS[v] then return v end
  return nil, "verb"
end
local CONSENTS = { install = true, net_restart = true, fw_zone = true, fw_forward = true }
function K.vpn_consents(v)
  if type(v) ~= "table" or #v > 8 then return nil, "consents" end
  local out = {}
  for _, c in ipairs(v) do if CONSENTS[c] then out[#out + 1] = c else return nil, "consents" end end
  return out
end
function K.vpn_dev(v)    -- a tunnel's device: the names the engine takes (15 at most), starting with a letter or digit (no "-", ".", "..")
  local d = require("lookout.vpn").devname(v)
  if not d or d == "lo" or not d:match("^[%w]") then return nil, "dev" end
  return d
end
function K.vpn_exit(v)   -- a Tailscale exit node's address (100.64.0.0/10)
  local a = require("lookout.vpn.setup").exit_ip(v)
  if not a then return nil, "exit" end
  return a
end
-- a WireGuard connection's fields, as the page parsed them from the provider's file (vpn/conf.lua)
function K.vpn_conf(v)
  local c = require("lookout.vpn.conf").check(v)
  if not c then return nil, "conf" end
  return c
end

-- answers: a refusal the page explains is 409 (as remote access), a started job 202 { job }
-- (while the collector has not taken the request, its id is the job's id)
local CONFLICT = { busy = true, vendor_firmware = true }
local function job(o)
  if o.status then return nil end
  if o.queued then return "202 Accepted", { job = o.queued } end
  if not o.ok then return CONFLICT[o.error] and "409 Conflict" or "400 Bad Request", { error = o.error } end
  return "202 Accepted", o.result or {}
end

M.COMMANDS = {
  vpn_device = { args = { mac = "mac?", macs = "vpn_macs?", via = "vpn_id?", down = "vpn_down?", dns = "vpn_tri?" } },
  vpn_conn = { args = { id = "vpn_id", name = "vpn_name?", down = "vpn_cdown?", dns = "bool?", dns4 = "vpn_dns4?" } },
  vpn_apply = { args = { id = "vpn_id?", name = "vpn_name", conf = "vpn_conf", newkey = "bool?", down = "vpn_cdown?", dns = "bool?",
                         consents = "vpn_consents?" }, reply = job },
  vpn_adopt = { args = { name = "vpn_name", dev = "vpn_dev?", exit = "vpn_exit?", down = "vpn_cdown?", dns = "bool?", dns4 = "vpn_dns4?",
                         consents = "vpn_consents?" }, reply = job },
  vpn_job = { args = { verb = "vpn_verb", id = "vpn_id?", uninstall = "bool?", consents = "vpn_consents?" }, reply = job },
  vpn_keygen = { args = { forget = "bool?" } },
}

------------------------------------------------------------------ health (lookoutd)
local function plural(n, one, many) return n == 1 and ("1 " .. one) or (n .. " " .. many) end
local function names(l)
  if #l == 1 then return l[1] end
  return table.concat(l, ", ", 1, #l - 1) .. " and " .. l[#l]
end

-- V: the engine (vpn.lua new()). vpn_down: a connection that is down or not answering while
-- devices on it have no internet; vpn_missing: WireGuard is gone (a firmware upgrade). The count is
-- what the connection's card counts: devices connected now (V.online; without it, every device),
-- not blocked by the owner (V.blocked), whose effective choice is "block". None: no item.
function M.health_items(V)
  local out = {}
  local down, dn, dsince, missing, msince, ours, tsoff = {}, 0, nil, {}, nil, true, false
  local online, held = V.online, {}
  if V.blocked then for _, m in ipairs(V.blocked() or {}) do held[m] = true end end
  for _, c in ipairs(V.conns or {}) do
    local h = (V.health or {})[c.id] or {}
    if h.state == "missing" then
      missing[#missing + 1] = c.name
      msince = math.min(msince or h.since or 0, h.since or 0)
    elseif h.state == "down" or h.state == "stalled" then
      local n = 0
      for mac, d in pairs(V.devs or {}) do
        if d.via == c.id and (d.down or c.down) == "block" and not held[mac] and (not online or online(mac)) then n = n + 1 end
      end
      if n > 0 then
        down[#down + 1] = c.name; dn = dn + n
        if c.owner == "outside" and c.kind ~= "exit" then ours = false end   -- (lookout doesn't restart those)
        if c.kind == "exit" and h.why == "ts_off" then tsoff = true end      -- (Tailscale itself is off)
        dsince = math.min(dsince or h.since or 0, h.since or 0)
      end
    end
  end
  if #down > 0 then
    out[#out + 1] = { id = "vpn_down", level = "error", since = dsince, action = "view:vpn",
      text = names(down) .. (#down > 1 and " aren't" or " isn't") .. " working, so " .. plural(dn, "device has", "devices have")
             .. " no internet until " .. (#down > 1 and "they're" or "it's") .. " back.",
      fix = not ours and "Start the tunnel again where it was set up, or let these devices use the normal connection on the VPN page."
        or tsoff and "Turn Tailscale on in remote access, or let these devices use the normal connection on the VPN page."
        or "Restart the connection on the VPN page, or let these devices use the normal connection there." }
  end
  -- the firewall refused the VPN part (vpn.lua V.failed): devices on a connection that is up are
  -- not going through it (the others are counted by vpn_down, or use the normal connection anyway)
  if V.failed then
    local n = 0
    for mac, d in pairs(V.devs or {}) do
      local h = (V.health or {})[d.via] or {}
      if h.state == "up" and not held[mac] and (not online or online(mac)) then n = n + 1 end
    end
    if n > 0 then
      out[#out + 1] = { id = "vpn_rules", level = "error", since = V.failed.since, action = "view:vpn",
        text = "The router's firewall didn't accept the VPN settings, so " .. plural(n, "device isn't", "devices aren't") .. " going through the VPN.",
        fix = "lookout tries again every few seconds. If this message stays, restart the router." }
    end
  end
  if #missing > 0 then
    out[#out + 1] = { id = "vpn_missing", level = "warn", since = msince, action = "view:vpn",
      text = "WireGuard is no longer installed, so " .. names(missing) .. (#missing > 1 and " are" or " is") .. " off. Firmware upgrades remove added packages.",
      fix = "Reinstall WireGuard on the VPN page." }
  end
  return out
end

------------------------------------------------------------------ actions
function M.new(ctx)
  local sys = ctx.sys or require "lookout.sys"
  local cfg = ctx.cfg or {}
  local BASE = ctx.base or cfg.base or "."
  local DATA = ctx.data or cfg.data_dir or (BASE .. "/data")
  local RUN = ctx.run or cfg.run_dir or "/tmp/lookout"
  local H = {}

  local function S() return require "lookout.settings" end
  local function V() return require "lookout.vpn" end
  local function load() return S().load(BASE, { sys = sys }) end
  local function fw_src()
    local ok, p = pcall(function()
      if ctx.fw then return ctx.fw end
      if ctx.probe then return ctx.probe("fw") end
      return require("lookout.runtime").open(BASE, { cfg = cfg }):probe("fw")
    end)
    return ok and type(p) == "table" and p.SRC or nil
  end
  local function refuse()
    if cfg.topology == "ap" then return M.AP_MODE end
    if fw_src() ~= "nft" then return "vpn_unsupported" end
  end
  local function touch() sys.writef(RUN .. "/reload", "1") end
  local function conn(st, id)
    for _, c in ipairs(V().conns(st)) do if c.id == id then return c end end
  end
  local function env()
    return require("lookout.remote.common").env({ sys = sys, cfg = cfg, base = BASE, run = RUN, data = DATA, scriptenv = ctx.scriptenv })
  end
  -- the state the collector last wrote for a connection (<run>/state.json); nil when unknown
  local function seen_state(id)
    local doc = sys.loadjson(RUN .. "/state.json", nil)
    local v = type(doc) == "table" and type(doc.vpn) == "table" and doc.vpn.conns
    for _, c in ipairs(type(v) == "table" and v or {}) do if type(c) == "table" and c.id == id then return c.state end end
  end

  -- one device (mac: { ok, vpn }) or several (macs: { ok, devices = { mac = vpn } }; none with no via), with one
  -- write of vpn.json and one reload either way
  function H.vpn_device(a)
    local why = refuse(); if why then return nil, why end
    if (a.mac == nil) == (a.macs == nil) then return nil, "mac" end
    local list = a.macs or { a.mac }
    local doc, rwhy = sys.loadjson_checked(DATA .. "/" .. V().FILE)
    if not doc then return nil, rwhy end
    local devs = V().devices(doc)
    if a.via then
      if not conn(load(), a.via) then return nil, "vpn_gone" end
      local moving = false
      for _, mac in ipairs(list) do local prev = devs[mac]; if not (prev and prev.via == a.via) then moving = true end end
      if moving then
        local st = seen_state(a.via)
        if st == "needs_firewall" or st == "missing" then return nil, "vpn_not_ready" end
      end
      local n, mine = 0, {}
      for _, mac in ipairs(list) do mine[mac] = true end
      for mac in pairs(devs) do if not mine[mac] then n = n + 1 end end
      if n + #list > V().MAX_DEVS then return nil, "vpn_full" end
      for _, mac in ipairs(list) do
        local d = devs[mac] or {}
        -- a move to another connection keeps the device's own choices
        d.via = a.via
        if a.down then d.down = a.down ~= "inherit" and a.down or nil end
        if a.dns then if a.dns == "inherit" then d.dns = nil else d.dns = a.dns == "vpn" end end
        devs[mac] = d
      end
    else
      for _, mac in ipairs(list) do devs[mac] = nil end
    end
    if not sys.writef(DATA .. "/" .. V().FILE, sys.json.stringify({ v = 1, devices = devs })) then return nil, "storage_write" end
    touch()
    local function one(mac) local d = devs[mac]; return d and { via = d.via, down = d.down, dns = d.dns } or nil end
    if a.mac then return { ok = true, vpn = one(a.mac) } end
    if not a.via then return { ok = true } end
    local out = {}
    for _, mac in ipairs(list) do out[mac] = one(mac) end
    return { ok = true, devices = out }
  end

  function H.vpn_conn(a)
    local why = refuse(); if why then return nil, why end
    local st = load()
    local c = conn(st, a.id)
    if not c then return nil, "vpn_gone" end
    if a.dns and #(a.dns4 or c.dns4) == 0 then return nil, "dns4" end
    if a.name then S().set(st, a.id, "vpn", "name", a.name) end
    if a.down then S().set(st, a.id, "vpn", "down", a.down) end
    if a.dns4 then S().set(st, a.id, "vpn", "dns4", #a.dns4 > 0 and a.dns4 or nil) end
    if a.dns ~= nil then S().set(st, a.id, "vpn", "dns", a.dns) end
    local ok, err = S().commit(st)
    if not ok then return nil, err end
    touch()
    return { ok = true }
  end

  -- the root side of a job: refusals that need no work, then the job (vpn/setup.lua)
  -- (the router's check of itself reads only, so it runs under its own lock, kind vpn_check: an
  -- Add pressed while the page's check runs is not "busy"; the package manager has its own lock)
  local function start(verb, args, id)
    local E = env()
    local SET = require "lookout.vpn.setup"
    local jid, why = require("lookout.remote.jobs").start(E, verb, verb == "check" and SET.CHECK_KIND or "vpn", args, id, SET.steps(verb, args))
    if not jid then return nil, why end
    return { job = jid }
  end
  local function key_ready()
    local st = sys.stat(M.KEYFILE)
    if not st then return false end
    if sys.time() - (st.mtime or 0) > M.KEY_MAX_AGE then sys.remove(M.KEYFILE); return false end
    return true
  end

  function H.vpn_apply(a, req)
    local why = refuse(); if why then return nil, why end
    if require("lookout.remote.common").platform(env()).firmware == "vendor" then return nil, "vendor_firmware" end
    local st = load()
    if a.id then
      local c = conn(st, a.id)
      if not c or c.owner ~= "lookout" then return nil, "vpn_gone" end
    else
      if #V().conns(st) >= M.MAX_CONNS then return nil, "vpn_full" end
      if not a.conf.private_key and not a.newkey then return nil, "vpn_key" end
    end
    if a.newkey and not key_ready() then return nil, "vpn_key" end
    if a.dns and #(a.conf.dns4 or {}) == 0 then return nil, "dns4" end
    return start("apply", { id = a.id, name = a.name, conf = a.conf, newkey = a.newkey == true or nil, down = a.down, dns = a.dns,
                            consents = a.consents or {} }, req and req.id)
  end

  function H.vpn_job(a, req)
    local why = refuse(); if why then return nil, why end
    if a.verb ~= "check" and require("lookout.remote.common").platform(env()).firmware == "vendor" then return nil, "vendor_firmware" end
    local c
    if a.verb == "remove" or a.verb == "firewall" or a.verb == "restart" or a.verb == "enable" or a.verb == "disable" then
      if not a.id then return nil, "id" end
      c = conn(load(), a.id)
      if not c then return nil, "vpn_gone" end
      -- lookout never stops or starts a tunnel it didn't set up (an exit node is only chosen again)
      if a.verb == "restart" and c.owner == "outside" and c.kind ~= "exit" then return nil, "outside" end
    end
    if a.verb == "reinstall" and a.id and not conn(load(), a.id) then return nil, "vpn_gone" end
    local outside = c and c.owner == "outside" or nil
    return start(a.verb, { id = a.id, uninstall = a.uninstall == true or nil, consents = a.consents or {}, outside = outside,
                           exit = c and c.kind == "exit" or nil }, req and req.id)
  end

  -- a tunnel already on the router, or a Tailscale exit node (the job checks that it is there)
  function H.vpn_adopt(a, req)
    local why = refuse(); if why then return nil, why end
    if (a.dev == nil) == (a.exit == nil) then return nil, "dev" end
    if require("lookout.remote.common").platform(env()).firmware == "vendor" then return nil, "vendor_firmware" end
    local cs = V().conns(load())
    if #cs >= M.MAX_CONNS then return nil, "vpn_full" end
    for _, c in ipairs(cs) do
      if a.dev and c.dev == a.dev then return nil, "dev" end
      if a.exit and c.kind == "exit" then return nil, "exit_one" end
    end
    if a.dns and #(a.dns4 or {}) == 0 then return nil, "dns4" end
    return start("adopt", { name = a.name, dev = a.dev, exit = a.exit, down = a.down, dns = a.dns, dns4 = a.dns4, consents = a.consents or {} }, req and req.id)
  end

  -- `wg genkey` as root into a root-only file; only the public half leaves it
  function H.vpn_keygen(a)
    local why = refuse(); if why then return nil, why end
    if a and a.forget then
      if sys.exists(M.KEYFILE) then sys.remove(M.KEYFILE) end
      return { ok = true }
    end
    if not sys.exists(require("lookout.vpn").WG) then return nil, "vpn_no_wg" end
    local f = M.KEYFILE
    sys.exec("mkdir -p '/etc/lookout'; umask 077; rm -f '" .. f .. ".tmp'; wg genkey > '" .. f .. ".tmp' 2>/dev/null && mv -f '" .. f .. ".tmp' '" .. f .. "'")
    local pub = (sys.sh("wg pubkey < '" .. f .. "'") or ""):gsub("%s+$", "")
    if not require("lookout.vpn.conf").key(pub) then sys.remove(f); return nil, "vpn_no_wg" end
    return { public_key = pub }
  end

  return H
end

function M.handlers(ctx) return M.new(ctx) end

return M
