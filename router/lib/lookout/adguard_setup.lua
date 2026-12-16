-- adguard_setup: AdGuard Home as the ad blocker, installed by lookout from the firmware's own
-- package feed (`apk add adguardhome` / `opkg install adguardhome`; lookout ships none of it) and
-- taken back out again. The Ad blocker card offers it where it fits.
--
-- After the switch: AdGuard Home answers DNS on port 53 (IPv4 and IPv6) for every device; dnsmasq
-- keeps DHCP and the local names and answers AdGuard on 127.0.0.1:54 (so lookups go where they
-- went before, through the same upstream servers) and still names the router as the DNS server
-- in its DHCP answers (option 6, which it drops by itself once it is off port 53); its query log
-- is turned off (lookout reads AdGuard's). AdGuard's own page is on port 3000, sign-in "lookout"
-- with a generated password in /etc/lookout/adguard.pass (600). lookout reads it through
-- dns_adguard / adblock_adguard, and drives it (on/off, list refresh, allowed domains) because it
-- set it up (UCI lookout.adblock.adguard_managed). An AdGuard Home somebody set up themselves
-- stays theirs: read-only, never reconfigured.
--
-- Crash-safe: the dhcp changes stay uncommitted (staged in /tmp/.uci, which dnsmasq's init reads)
-- and AdGuard Home is started, not enabled, until it answers; a reboot halfway brings the router
-- back as it was. What lookout changed in dhcp is recorded (lookout.adblock.adguard_opt6,
-- adguard_dnslog) so the way back undoes only that.
--
-- Public:
--   offer(cfg[, o]) -> { ok, why?, download_bytes?, installed_bytes?, free_bytes?, estimated? }
--       why: ap | vendor | no_pkg_manager | settings_file | dnsmasq_many | running |
--            installed | configured | dns_port | firewall | port_3000 | ram | flash | memory.
--       o.probe_sizes: ask the package manager for the sizes (it may fetch its index)
--   install(ctx) -> { ok, user, link } | nil, why, detail
--       why: (offer's) | install_failed | configured | no_answer | api | random
--   remove(ctx) -> { ok } | nil, why        why: not_managed | dns_no_answer
--   login(cfg) -> { user, pass, link } | nil, "not_managed"
--   ctx = { cfg, base, data, run }
local sys = require "lookout.sys"
local A = require "lookout.probes.adguard"
local PL = require "lookout.platform"
local json = sys.json

local M = {
  PKG = "adguardhome", USER = "lookout", URL = "http://127.0.0.1:3000", WEB_PORT = 3000, DNSMASQ_PORT = 54,
  -- the package's settings file (UCI adguardhome.config.config_file says which: 25.12 and 24.10 differ)
  YAMLS = { "/etc/adguardhome/adguardhome.yaml", "/etc/adguardhome.yaml" }, WORK = "/var/lib/adguardhome",
  MIN_RAM_KB = 230000,           -- a "256 MB" router
  -- AdGuard Home with its own list (about 200,000 rules) takes about 80 MB, and more for a moment
  -- while it refreshes the list: it is offered while 120 MB is free
  -- (about 200,000 rules: AdGuard DNS filter, 202,849 on 2026-12-10)
  USE_KB = 80 * 1024, FREE_KB = 120 * 1024,
  GC = 25,                       -- GOGC for OpenWrt's adguardhome init script
  SPARE_BYTES = 8 * 1048576,     -- flash left over after the install
  EST_DOWNLOAD = 12 * 1048576, EST_INSTALLED = 34 * 1048576,   -- when the feed cannot say (OpenWrt 25.12, aarch64)
  INSTALL_S = 240, WAIT_S = 20, LOOKUP_S = 4,
  OPT6 = "6,0.0.0.0",            -- DHCP option 6: "this server" (dnsmasq puts in its own address)
  -- AdGuard blocks with its own DNS filter (on by default). The built-in blocker's list is not added
  -- on top: it mostly repeats that filter and costs about 50 MB of memory. Before 0.9.10 it was; the
  -- card offers to take it off (drop_extra).
  EXTRA = { name = "StevenBlack Unified", url = "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts" },
}

local function sh(c) return sys.run(c .. " 2>/dev/null") or "" end
local function ok_exec(c) local r = sys.exec(c); return r == 0 or r == true end
local function q(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end
local function passfile(cfg) return (cfg.adguard_pass_file and cfg.adguard_pass_file ~= "") and cfg.adguard_pass_file or A.PASS_FILE end

-- uci show text -> { [section] = { [option] = value or { list values } }, types = { [section] = type } }
local function uci_secs(show)
  local o, types = {}, {}
  for line in (show or ""):gmatch("[^\n]+") do
    local sec, typ = line:match("^[%w_]+%.([^.=]+)=([%w_]+)$")
    if sec then types[sec] = typ; o[sec] = o[sec] or {} else
      local s2, k, rest = line:match("^[%w_]+%.([^.=]+)%.([%w_]+)=(.*)$")
      if s2 then
        local vals = {}
        for v in rest:gmatch("'([^']*)'") do vals[#vals + 1] = v end
        o[s2] = o[s2] or {}; o[s2][k] = #vals > 1 and vals or vals[1]
      end
    end
  end
  return o, types
end
M.uci_secs = uci_secs

-- every zone that leads out (the wan zone, any masquerading zone) drops what comes in: AdGuard
-- listens on every address, as dnsmasq does
function M.firewall_closed(show)
  local zones, types = uci_secs(show)
  local seen = false
  for sec, z in pairs(zones) do
    if types[sec] == "zone" and (z.name == "wan" or z.masq == "1") then
      seen = true
      if z.input ~= "REJECT" and z.input ~= "DROP" then return false end
    end
  end
  return seen
end
-- a TCP port something already listens on (/proc/net/tcp and tcp6: local address, state 0A)
function M.listening(port, tables)
  local hex = string.format(":%04X ", port)
  for _, t in ipairs(tables) do
    for line in (t or ""):gmatch("[^\n]+") do
      local loc, st = line:match("^%s*%d+:%s+(%S+)%s+%S+%s+(%x%x)")
      if loc and st == "0A" and (loc .. " "):find(hex, 1, true) then return true end
    end
  end
  return false
end

-- something bound to a UDP port (/proc/net/udp and udp6: the local address, any state)
function M.udp_bound(port, tables)
  local hex = string.format(":%04X ", port)
  for _, t in ipairs(tables) do
    for line in (t or ""):gmatch("[^\n]+") do
      local loc = line:match("^%s*%d+:%s+(%S+)")
      if loc and (loc .. " "):find(hex, 1, true) then return true end
    end
  end
  return false
end
local function port53_free() return not M.udp_bound(53, { sys.readf("/proc/net/udp"), sys.readf("/proc/net/udp6") }) end

local function dhcp() return uci_secs(sh("uci -q show dhcp")) end
local function dnsmasq_secs()
  local secs, types = dhcp()
  local l = {}
  for sec, typ in pairs(types) do if typ == "dnsmasq" then l[#l + 1] = sec end end
  return l, secs
end

-- the package's settings file and work dir (from its UCI once installed)
local function yaml_path()
  local u = sh("uci -q get adguardhome.config.config_file"):match("^%s*(/%S+)")
  if u then return u end
  for _, y in ipairs(M.YAMLS) do if sys.exists(y) then return y end end
  return M.YAMLS[1]
end
local function work_dir() return sh("uci -q get adguardhome.config.work_dir"):match("^%s*(/%S+)") or M.WORK end
-- A custom UCI path or an old password file does not grant us ownership.
function M.existing_yaml()
  local path = yaml_path()
  if sys.exists(path) then return path end
  for _, y in ipairs(M.YAMLS) do if sys.exists(y) then return y end end
  -- Common manual installs outside the package manager.
  for _, y in ipairs({ "/opt/AdGuardHome/AdGuardHome.yaml", "/etc/AdGuardHome.yaml" }) do
    if sys.exists(y) then return y end
  end
end

-- Only a new install writes this private file. The generated password ties
-- an interrupted first run to its own passfile. An old passfile alone, or
-- *any* existing server configuration, is never permission to resume.
local PENDING = "/etc/lookout/adguard-install.pending"
function M.pending(cfg)
  if cfg.adguard_managed then return nil end
  local st = sys.lstat(PENDING)
  if not st or st.type ~= "reg" or st.uid ~= 0 or st.modestr ~= "rw-------" or st.size ~= 25 then return nil end
  return (sys.readf(PENDING) or ""):match("^(%w+)\n$")
end

-- Older versions had only a password file. It is a reason to explain why
-- install is blocked, never evidence that we own a server.
function M.leftover(cfg)
  return not cfg.adguard_managed and (cfg.adguard_user or "") == ""
    and passfile(cfg) == A.PASS_FILE and sys.exists(A.PASS_FILE)
end

function M.can_resume(cfg)
  local password = M.pending(cfg)
  if not password or #password ~= 24 or M.existing_yaml() or require("lookout.adguard_connection").saved(cfg)
    or (cfg.adguard_user or "") ~= "" or (cfg.adguard_url and cfg.adguard_url ~= "" and cfg.adguard_url ~= M.URL)
    or passfile(cfg) ~= A.PASS_FILE then return false end
  if sys.lstat(passfile(cfg)) and sys.readf(passfile(cfg)) ~= password .. "\n" then return false end
  return PL.open({sys=sys, cfg=cfg}):installed(M.PKG) == true
end

function M.disable_querylog_file(yaml)
  if type(yaml) ~= "string" then return nil end
  local out, in_ql, changed = {}, false, false
  for line in (yaml .. "\n"):gmatch("([^\n]*)\n") do
    if line:match("^querylog:%s*$") then in_ql = true
    elseif line:match("^%S") then in_ql = false end
    if in_ql and line:match("^%s+file_enabled:%s*true%s*$") then
      line = line:gsub("true", "false", 1)
      changed = true
    end
    out[#out + 1] = line
  end
  return changed and table.concat(out, "\n") or nil
end

local size_cache
function M.offer(cfg, o)
  cfg = cfg or {}; o = o or {}
  if cfg.topology == "ap" then return { ok = false, why = "ap" } end
  local pl = PL.open({ sys = sys, cfg = cfg })
  if pl.firmware ~= "openwrt" then return { ok = false, why = "vendor" } end
  if pl.manager == "none" then return { ok = false, why = "no_pkg_manager" } end
  -- lookout's settings in a file, not UCI (a tarball install): the switch is recorded in UCI
  if not sys.exists("/etc/config/lookout") then return { ok = false, why = "settings_file" } end
  local mine = cfg.adguard_managed == true
  if mine then return { ok = false, why = "installed" } end
  local resume = M.can_resume(cfg)
  -- An interrupted install may be serving its initial setup wizard. A
  -- configured server, even with a leftover marker, is always left alone.
  local st, why = A.status(cfg)
  if st or why == "auth" then return { ok = false, why = "running" } end
  if not resume and (sys.exists(passfile(cfg)) or require("lookout.adguard_connection").present(cfg) or pl:installed(M.PKG)) then
    return { ok = false, why = "configured" }
  end
  local inst, secs = dnsmasq_secs()
  if #inst ~= 1 then return { ok = false, why = "dnsmasq_many" } end
  if (tonumber(secs[inst[1]].port or "53") or 53) ~= 53 then return { ok = false, why = "dns_port" } end
  if not M.firewall_closed(sh("uci -q show firewall")) then return { ok = false, why = "firewall" } end
  if M.listening(M.WEB_PORT, { sys.readf("/proc/net/tcp"), sys.readf("/proc/net/tcp6") }) then
    if not resume or sys.http(M.URL .. "/control/install/get_addresses", {timeout=2}) ~= 200 then
      return { ok = false, why = "port_3000" }
    end
  end
  local mi = sys.readf("/proc/meminfo") or ""
  local mem = tonumber(mi:match("MemTotal:%s*(%d+)") or "")
  if mem and mem < M.MIN_RAM_KB then return { ok = false, why = "ram" } end
  local avail = tonumber(mi:match("MemAvailable:%s*(%d+)") or "")
  local r = { ok = true, download_bytes = M.EST_DOWNLOAD, installed_bytes = M.EST_INSTALLED, estimated = true }
  if o.probe_sizes then
    local d = pl:dry_run(M.PKG)
    if d and d.already then size_cache = { download_bytes = 0, installed_bytes = 0 }
    elseif d then size_cache = { download_bytes = d.download_bytes, installed_bytes = d.installed_bytes, estimated = d.estimated } end
  end
  if size_cache then r.download_bytes, r.installed_bytes, r.estimated = size_cache.download_bytes, size_cache.installed_bytes, size_cache.estimated or nil end
  if resume then r.download_bytes, r.installed_bytes, r.resume = 0, 0, true end
  local fs = sys.statvfs(sys.exists("/overlay") and "/overlay" or "/")
  r.free_bytes = fs and fs.free or nil
  if fs and fs.free < r.installed_bytes + M.SPARE_BYTES then r.ok = false; r.why = "flash" end
  r.mem_bytes, r.mem_free_bytes, r.mem_need_bytes = M.USE_KB * 1024, avail and avail * 1024 or nil, M.FREE_KB * 1024
  if r.ok and avail and avail < M.FREE_KB then r.ok = false; r.why = "memory" end
  return r
end

-- a password from the kernel's random source (letters and digits, 24 of them); nil without one
local CH = "abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789"
function M.newpass(bytes)
  bytes = bytes or sh("head -c 24 /dev/urandom")
  if #bytes < 24 then return nil end
  local out = {}
  for i = 1, 24 do local k = bytes:byte(i) % #CH + 1; out[i] = CH:sub(k, k) end
  return table.concat(out)
end

local function api(cfg, method, path, body, timeout)
  local c = A.conf(cfg)
  local h = { ["Content-Type"] = "application/json" }
  if c.user then h.Authorization = "Basic " .. A.b64(c.user .. ":" .. (c.pass or "")) end
  local status, out = sys.http(c.url .. path, { method = method, headers = h, body = body and json.stringify(body) or nil, timeout = timeout or 10 })
  if status == 200 then return out or "" end
  return nil, status and ("http_" .. status) or out
end
M.api = api

-- an answer with an address for a name (busybox nslookup: the server's own lines come first,
-- the answer's after "Name:"; "** server can't find" for NXDOMAIN, SERVFAIL, REFUSED)
function M.answered(out)
  local after = (out or ""):match("\nName:.*$")
  if not after then return false end
  for a in after:gmatch("Address[^\n]-:%s*([%x%.:]+)") do
    if a ~= "0.0.0.0" and a ~= "::" then return true end
  end
  return false
end
-- port 53 answers an outside name (its first upstream needs the internet)
local function answers()
  return M.answered((sys.run_for("nslookup openwrt.org 127.0.0.1 2>/dev/null", M.LOOKUP_S)))
end
local function wait_for(fn, secs)
  local stop = sys.time() + secs
  repeat
    if fn() then return true end
    sys.exec("sleep 1")
  until sys.time() >= stop
  return fn()
end

-- lookout's own settings for the switch (committed only once AdGuard answers)
local function lookout_uci(on, opt6, dnslog)
  local c
  if on then
    c = { "uci -q get lookout.dns >/dev/null || uci set lookout.dns=dns", "uci set lookout.dns.source='adguard'",
          "uci set lookout.dns.adguard_url='" .. M.URL .. "'", "uci set lookout.dns.adguard_user='" .. M.USER .. "'",
          "uci -q get lookout.adblock >/dev/null || uci set lookout.adblock=adblock", "uci set lookout.adblock.engine='adguard'",
          "uci set lookout.adblock.adguard_managed='1'", "uci -q delete lookout.adblock.adguard_opt6", "uci -q delete lookout.adblock.adguard_dnslog" }
    for _, sec in ipairs(opt6 or {}) do c[#c + 1] = "uci add_list lookout.adblock.adguard_opt6=" .. q(sec) end
    if dnslog then c[#c + 1] = "uci set lookout.adblock.adguard_dnslog=" .. q(dnslog) end
  else
    c = { "uci -q delete lookout.dns.source", "uci -q delete lookout.dns.adguard_url", "uci -q delete lookout.dns.adguard_user",
          "uci -q delete lookout.adblock.engine", "uci -q delete lookout.adblock.adguard_managed",
          "uci -q delete lookout.adblock.adguard_opt6", "uci -q delete lookout.adblock.adguard_dnslog" }
  end
  return ok_exec(table.concat(c, "; ") .. "; uci commit lookout")
end

-- dnsmasq off port 53, staged (not committed): the port, option 6 in every DHCP pool that does
-- not set its own, the query log off. Returns the uci commands and what to record.
function M.dhcp_away(show, port)
  local secs, types = uci_secs(show)
  local c, opt6, dnslog = {}, {}, nil
  local dm
  for sec, typ in pairs(types) do if typ == "dnsmasq" then dm = sec end end
  local ref = "dhcp." .. (dm or "@dnsmasq[0]")
  c[#c + 1] = "uci set " .. ref .. ".port='" .. port .. "'"
  local d = dm and secs[dm] or {}
  if d.logqueries or d.logfacility then
    dnslog = (d.logqueries or "") .. "|" .. (d.logfacility or "")
    c[#c + 1] = "uci -q delete " .. ref .. ".logqueries"; c[#c + 1] = "uci -q delete " .. ref .. ".logfacility"
  end
  local names = {}
  for sec, typ in pairs(types) do if typ == "dhcp" then names[#names + 1] = sec end end
  table.sort(names)
  for _, sec in ipairs(names) do
    local o = secs[sec]
    local own = false
    local l = type(o.dhcp_option) == "table" and o.dhcp_option or { o.dhcp_option }
    for _, v in ipairs(l) do if type(v) == "string" and v:match("^%s*6%s*,") then own = true end end
    if o.ignore ~= "1" and not own and sec:match("^[%w_]+$") then
      opt6[#opt6 + 1] = sec
      c[#c + 1] = "uci add_list dhcp." .. sec .. ".dhcp_option='" .. M.OPT6 .. "'"
    end
  end
  return c, opt6, dnslog
end
-- and back, from what was recorded (ref: the dnsmasq section, dhcp.<name> or dhcp.@dnsmasq[0])
function M.dhcp_back(opt6, dnslog, ref)
  ref = (ref and ref:match("^dhcp%.[%w_@%[%]]+$")) and ref or "dhcp.@dnsmasq[0]"
  local c = { "uci -q delete " .. ref .. ".port" }
  for _, sec in ipairs(opt6 or {}) do
    if sec:match("^[%w_]+$") then c[#c + 1] = "uci -q del_list dhcp." .. sec .. ".dhcp_option='" .. M.OPT6 .. "'" end
  end
  local lq, lf = (dnslog or ""):match("^([^|]*)|(.*)$")
  if lq and lq:match("^[01]$") then c[#c + 1] = "uci set " .. ref .. ".logqueries=" .. q(lq) end
  if lf and lf ~= "" and lf:match("^[%w%._/%-]+$") then c[#c + 1] = "uci set " .. ref .. ".logfacility=" .. q(lf) end
  return c
end
local function dnsmasq_restart() sys.exec("/etc/init.d/dnsmasq restart >/dev/null 2>&1") end

local function restart_lookout(cfg)
  local SD = require "lookout.setupd"
  local p = SD.paths(cfg)
  sys.exec("mkdir -p " .. q(p.dir))
  SD.ask_restart(p)
end

local function link(cfg) return require("lookout.probes.adblock_adguard").link({ adguard_url = M.URL, lan_ip = cfg.lan_ip }) end
-- adblock.sh on | off with this install's directories
local function builtin(ctx, cmd)
  local cfg = ctx.cfg or {}
  local data, run = ctx.data or cfg.data_dir, ctx.run or cfg.run_dir
  if not (ctx.base and data and run) then return end
  if cmd == "on" then sys.writef(data .. "/adblock.on", "1") else sys.remove(data .. "/adblock.on") end
  local ab = cfg.adblock_hosts and ("LOOKOUT_ABHOSTS=" .. q(cfg.adblock_hosts) .. " ") or ""
  sys.exec(ab .. "LOOKOUT_DATA=" .. q(data) .. " LOOKOUT_RUN=" .. q(run) .. " " .. q(ctx.base .. "/adblock.sh") .. " " .. cmd .. " </dev/null >/dev/null 2>&1 &")
end

local function svc(cmd) sys.exec("/etc/init.d/adguardhome " .. cmd .. " >/dev/null 2>&1") end

-- a failed switch: everything this run changed goes back (st: what it did so far)
local function undo(pl, st)
  svc("stop"); svc("disable")
  if st.staged then sys.exec("uci revert dhcp"); dnsmasq_restart() end
  sys.remove(st.yaml); sys.remove(st.pf)
  pl:remove(M.PKG)
  if not pl:installed(M.PKG) then sys.remove(PENDING) end
  sys.exec("rm -rf " .. q(st.work))
end

function M.install(ctx)
  local cfg = ctx.cfg or {}
  local off = M.offer(cfg)
  if not off.ok then return nil, off.why end
  local pl = PL.open({ sys = sys, cfg = cfg })
  local pf = passfile(cfg)
  local st = { pf = pf }
  local pass
  if off.resume then
    pass = M.pending(cfg)
    if not pass or not M.can_resume(cfg) then return nil, "configured" end
  else
    pass = M.newpass()
    if not pass then return nil, "random" end
    if not sys.writef_private(PENDING, pass .. "\n") then return nil, "api", "pending" end
    local out = pl:install(M.PKG, { update = true, timeout = M.INSTALL_S }) or ""
    if not pl:installed(M.PKG) then
      sys.remove(PENDING)
      local last = (out:match("([^\n]+)\n*$") or ""):sub(1, 160)
      return nil, "install_failed", last
    end
  end
  -- Recheck after package installation, before any service or DNS change.
  if M.existing_yaml() then return nil, "configured" end
  svc("disable")
  st.yaml, st.work = yaml_path(), work_dir()
  if not sys.writef_private(pf, pass .. "\n") then undo(pl, st); return nil, "api", "password" end
  local acfg = { adguard_url = M.URL, adguard_user = M.USER, adguard_pass_file = pf }
  sys.exec("uci -q get adguardhome.config >/dev/null && uci set adguardhome.config.gc='" .. M.GC .. "' && uci commit adguardhome")
  svc("restart")
  if not wait_for(function() return (sys.http(M.URL .. "/control/install/get_addresses", { timeout = 2 })) == 200 end, M.WAIT_S) then
    undo(pl, st); return nil, "no_answer"
  end
  -- detect dnsmasq's current upstream before moving it off port 53
  local DP = require "lookout.dns_provider"
  local dm_before = DP.read_dnsmasq()
  local prov = dm_before and dm_before.provider or "isp"
  -- dnsmasq leaves port 53 (DNS pauses until AdGuard Home takes it, a few seconds)
  local cmds, opt6, dnslog = M.dhcp_away(sh("uci -q show dhcp"), M.DNSMASQ_PORT)
  st.staged = true
  if not ok_exec(table.concat(cmds, " && ")) then undo(pl, st); return nil, "api", "dhcp" end
  dnsmasq_restart()
  wait_for(port53_free, 5)
  local okc = api({ adguard_url = M.URL }, "POST", "/control/install/configure",
    { web = { ip = "0.0.0.0", port = M.WEB_PORT }, dns = { ip = "0.0.0.0", port = 53 }, username = M.USER, password = pass }, 20)
  if not okc then undo(pl, st); return nil, "api", "configure" end
  if not wait_for(answers, M.WAIT_S) then undo(pl, st); return nil, "no_answer" end
  A.reset()
  -- set LAN-safe defaults (no 20 qps /24 ratelimit, optimistic cache, ECS, no redundant DNSSEC)
  -- and carry over the router's upstream provider; local names and PTR still go to dnsmasq on 54
  if not api(acfg, "POST", "/control/dns_config", DP.adguard_dns_config(prov, M.DNSMASQ_PORT, dm_before and dm_before.domain)) then
    undo(pl, st); return nil, "api", "dns_config"
  end
  if not wait_for(answers, 8) then undo(pl, st); return nil, "no_answer" end
  -- best effort from here: AdGuard works without them, and the card shows what it has
  -- the query log stays a day (it is in memory)
  api(acfg, "PUT", "/control/querylog/config/update", { enabled = true, interval = 86400000, anonymize_client_ip = false, ignored = {} })
  -- the domains allowed in the built-in blocker stay allowed
  local rules = {}
  for d in (sys.readf((ctx.data or cfg.data_dir or "") .. "/adblock.allow") or ""):gmatch("[^\n]+") do
    if d:match("^[%w%.%-_]+$") then rules[#rules + 1] = "@@||" .. d .. "^" end
  end
  if #rules > 0 then api(acfg, "POST", "/control/filtering/set_rules", { rules = rules }) end
  local patched = M.disable_querylog_file(sys.readf(st.yaml))
  if patched then
    svc("stop")
    wait_for(port53_free, 5)
    sys.writef_private(st.yaml, patched)
    sys.exec("rm -f " .. q(st.work .. "/data/querylog.json") .. " " .. q(st.work .. "/data/querylog.json.1"))
    svc("start")
    if not wait_for(answers, M.WAIT_S) then undo(pl, st); return nil, "no_answer" end
  end
  if not lookout_uci(true, opt6, dnslog) then undo(pl, st); return nil, "api", "lookout settings" end
  -- it answers: the switch is kept from now on, at boot too
  sys.exec("uci commit dhcp"); svc("enable")
  sys.remove(PENDING)
  -- the built-in list stops (dnsmasq no longer answers the devices)
  builtin(ctx, "off")
  restart_lookout(cfg)
  return { ok = true, user = M.USER, link = link(cfg) }
end

local function uci_list(key)
  local l = {}
  for v in sh("uci -q get " .. key):gmatch("%S+") do l[#l + 1] = v:gsub("^'", ""):gsub("'$", "") end
  return l
end

function M.remove(ctx)
  local cfg = ctx.cfg or {}
  if cfg.adguard_managed ~= true then return nil, "not_managed" end
  local pl = PL.open({ sys = sys, cfg = cfg })
  local yaml, work = yaml_path(), work_dir()
  local inst = dnsmasq_secs()
  local dm_ref = inst[1] and ("dhcp." .. inst[1]) or nil
  local back = M.dhcp_back(uci_list("lookout.adblock.adguard_opt6"), sh("uci -q get lookout.adblock.adguard_dnslog"):match("^%s*(.-)%s*$"), dm_ref)
  -- preserve the DNS provider selected in AdGuard Home when handing port 53 back to dnsmasq
  local DP = require "lookout.dns_provider"
  local ag_up = DP.read_adguard(cfg)
  if ag_up and DP.VALID[ag_up.provider] then
    local dm_now = DP.read_dnsmasq()
    for _, cmd in ipairs(DP.dnsmasq_uci_cmds(dm_ref, ag_up.provider, dm_now and dm_now.inst and dm_now.inst.servers)) do
      back[#back + 1] = cmd
    end
  end
  -- the domains allowed in AdGuard Home (here or on its own page) stay allowed in the built-in list
  local f, data = A.get(cfg, "/control/filtering/status"), ctx.data or cfg.data_dir
  if f and type(f.user_rules) == "table" and data then
    local allow = A.filtering(f).allow
    sys.writef(data .. "/adblock.allow", table.concat(allow, "\n") .. (#allow > 0 and "\n" or ""))
  end
  svc("stop")
  wait_for(port53_free, 5)
  sys.exec(table.concat(back, "; "))
  dnsmasq_restart()
  if not wait_for(answers, M.WAIT_S) then
    -- dnsmasq did not come back on 53: AdGuard Home again, so the network keeps working
    sys.exec("uci revert dhcp"); dnsmasq_restart(); wait_for(port53_free, 5); svc("start")
    return nil, "dns_no_answer"
  end
  sys.exec("uci commit dhcp"); svc("disable")
  pl:remove(M.PKG)
  sys.exec("rm -rf " .. q(yaml) .. " " .. q(work))
  if yaml:match("^/etc/adguardhome/") then sys.exec("rmdir /etc/adguardhome 2>/dev/null") end
  sys.remove(passfile(cfg))
  sys.remove(PENDING)
  lookout_uci(false)
  -- the built-in list back on
  builtin(ctx, "on")
  restart_lookout(cfg)
  return { ok = true }
end

-- take off the list lookout added before 0.9.10 (EXTRA), from an AdGuard Home lookout installed
function M.drop_extra(cfg)
  cfg = cfg or {}
  if cfg.adguard_managed ~= true then return nil, "not_managed" end
  local ok, why = A.send(cfg, "POST", "/control/filtering/remove_url", { url = M.EXTRA.url, whitelist = false }, 20)
  if not ok then
    -- already gone (a second click, or taken off on AdGuard's own page): done
    local f = A.get(cfg, "/control/filtering/status")
    if not (f and not A.filtering(f).urls[M.EXTRA.url]) then return nil, tostring(why) end
  end
  return { ok = true }
end

function M.login(cfg)
  cfg = cfg or {}
  if cfg.adguard_managed ~= true then return nil, "not_managed" end
  local pass = (sys.readf(passfile(cfg)) or ""):gsub("%s+$", "")
  if pass == "" then return nil, "not_managed" end
  return { user = M.USER, pass = pass, link = link(cfg) }
end

return M
