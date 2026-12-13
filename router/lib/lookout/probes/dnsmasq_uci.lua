-- probes/dnsmasq_uci: what UCI says about dnsmasq on stock OpenWrt, and what lookout would have to
-- change to read its query log. Only wire_adblock() changes anything (the ad block list); setup()
-- returns the `uci` commands and says whether a restart would be needed (plan sections 4
-- dns_p:status()/setup(), 8.5, 10). The query log itself is read by probes/dns_dnsmasq.lua
-- from log_path(); this module tells it where that is.
--
-- Facts from dnsmasq.init (openwrt-25.12): `logqueries 1` adds --log-queries=extra; `logfacility`
-- set to an absolute path makes dnsmasq log to that file (created, and mounted into the jail);
-- `addnhosts` is a list of extra hosts files, on top of every file in /tmp/hosts (where lookout's ad
-- block list goes; `ignore_hosts_dir 1` turns that off); `confdir` defaults to /tmp/dnsmasq.<cfg>.d where
-- <cfg> is the section's real id: the name for a named section, the generated cfgXXXXXX id for the
-- usual anonymous one (seen in the 25.12.6 lab: /tmp/dnsmasq.cfg01411c.d), which only
-- `uci -X show` reveals; confdir is nil when that id cannot be found; `port 0` disables DNS.
--
--   detect(ctx) -> score, reason   70 when `uci show dhcp` has a dnsmasq section, else 0
--   new(ctx) -> dnsmasq_p
--     dnsmasq_p:instances() -> { { section, logqueries, logfacility, logfile, confdir, addnhosts = {}, port,
--                                  leasefile, noresolv, servers = {}, interfaces = {} } }
--     dnsmasq_p:status() -> { logging, source = "dnsmasq", covers_all_clients, note, running, log_path,
--                             port, adblock_listed }
--        logging: query log to a file lookout can read; covers_all_clients: false when dnsmasq does not
--        answer DNS on port 53 (port 0 / another port: another server, e.g. AdGuard Home, owns it)
--     dnsmasq_p:pids() -> { pid, ... }, { every pid pidof listed } the main dnsmasq daemons (one
--        `pidof`, /proc reads, no UCI read); see daemons()
--     dnsmasq_p:setup(on) -> plan = { changes = { "uci set ...", ... }, needs_restart = bool, restart = cmd }
--        nil, reason when there is nothing to change. Nothing is executed.
--     dnsmasq_p:log_path() -> the file dnsmasq writes queries to, or nil (syslog / off)
--     dnsmasq_p:wire_adblock() -> true when it named the ad block list in UCI (only for a list
--        dnsmasq does not read already; see reads())
--   pure (tests): daemons(pidof_text, readf)  instances(uci_secs, ids) section_ids(uci_X_text) status_from(instances, want_log, adblock_file, running) plan(instances, on, want_log, adblock_file)
local sys = require "lookout.sys"
local U = require "lookout.probes.putil"

local M = { DOMAIN = "dns_setup", SRC = "uci" }

-- the main dnsmasq daemons among what `pidof dnsmasq` lists: a process running the dnsmasq binary
-- (argv[0] of /proc/<pid>/cmdline) whose parent does not. pidof also lists the procd jail wrapper
-- (ujail names itself after the jail) and init script shells, which run other binaries, and the
-- daemon's own children (one per open TCP DNS connection, the DHCP script helper). Fails closed: a
-- pid whose own or parent's cmdline is missing or empty is left out (a TCP child whose daemon just
-- exited must not count). Also returns every pid pidof listed. The jail's pidfile holds the pid in
-- its own namespace, so it is no use.
function M.daemons(text, readf)
  local bin = {}
  -- true / false, or nil when the cmdline is missing or empty (gone, a zombie): unknown, not counted
  local function is_bin(pid)
    if bin[pid] == nil then
      local a0 = (readf("/proc/" .. pid .. "/cmdline") or ""):match("^[^%z]*")
      if a0 ~= "" then bin[pid] = a0:match("([^/]*)$") == "dnsmasq" else bin[pid] = "?" end
    end
    if bin[pid] ~= "?" then return bin[pid] end
  end
  local out, all = {}, {}
  for p in (text or ""):gmatch("%d+") do
    local pid = tonumber(p)
    all[#all + 1] = pid
    if is_bin(pid) then
      -- comm (field 2) may hold spaces and parentheses: the parent pid is the 2nd field after the last ")"
      local ppid = tonumber(((readf("/proc/" .. pid .. "/stat") or ""):match(".*%)(.*)$") or ""):match("^%s*%S+%s+(%d+)") or "")
      if ppid and is_bin(ppid) == false then out[#out + 1] = pid end
    end
  end
  return out, all
end

-- the real ids of the dnsmasq sections, in order, from `uci -X show dhcp`
function M.section_ids(text)
  local ids = {}
  for id in (text or ""):gmatch("%f[^\n%z]dhcp%.([%w_]+)=dnsmasq%f[\n%z]") do ids[#ids + 1] = id end
  return ids
end

-- ids: section_ids() (optional) to name the conf-dir of anonymous sections
function M.instances(secs, ids)
  local out = {}
  local n = 0
  for _, s in ipairs(secs or {}) do
    if s.type == "dnsmasq" then
      local o = s.o
      local ref = s.name and ("dhcp." .. s.name) or ("dhcp.@dnsmasq[" .. n .. "]")
      n = n + 1
      local fac = o.logfacility
      out[#out + 1] = {
        section = ref, logqueries = o.logqueries == "1", logfacility = fac,
        logfile = type(fac) == "string" and fac:sub(1, 1) == "/" and fac or nil,
        confdir = o.confdir or ((s.name or (ids and ids[n])) and ("/tmp/dnsmasq." .. (s.name or ids[n]) .. ".d") or nil),
        addnhosts = U.list(o.addnhosts), port = tonumber(o.port) or 53, leasefile = o.leasefile,
        noresolv = o.noresolv == "1", servers = U.list(o.server), interfaces = U.list(o.interface),
        ignore_hosts_dir = o.ignore_hosts_dir == "1",
      }
    end
  end
  return out
end

local function has(l, v) for _, x in ipairs(l or {}) do if x == v then return true end end; return false end
-- dnsmasq reads every file in /tmp/hosts unless ignore_hosts_dir is set, plus each addnhosts entry
function M.reads(i, file)
  return has(i.addnhosts, file) or (not i.ignore_hosts_dir and file:match("^/tmp/hosts/[^/]+$") ~= nil)
end

function M.status_from(inst, want_log, adblock_file, running)
  local i = inst[1]
  if not i then return { logging = false, source = "dnsmasq", covers_all_clients = false, running = running, note = "no_dnsmasq_config" } end
  local logging = i.logqueries and i.logfile ~= nil
  local st = { source = "dnsmasq", running = running, port = i.port, log_path = logging and i.logfile or nil,
               logging = logging, covers_all_clients = i.port == 53,
               adblock_listed = adblock_file and M.reads(i, adblock_file) or nil }
  if i.port ~= 53 then st.note = i.port == 0 and "dns_disabled" or "not_on_port_53"
  elseif not i.logqueries then st.note = "logqueries_off"
  elseif not i.logfile then st.note = "logs_to_syslog"
  elseif want_log and i.logfile ~= want_log then st.note = "log_elsewhere" end
  if running == false then st.note = st.note or "not_running" end
  return st
end

-- the uci commands that turn query logging (and the ad block hosts file) on or off
function M.plan(inst, on, want_log, adblock_file)
  local i = inst[1]
  if not i then return nil, "no dnsmasq section in /etc/config/dhcp" end
  local c = {}
  if on then
    if not i.logqueries then c[#c + 1] = "uci set " .. i.section .. ".logqueries='1'" end
    if want_log and i.logfacility ~= want_log then c[#c + 1] = "uci set " .. i.section .. ".logfacility='" .. want_log .. "'" end
    if adblock_file and not M.reads(i, adblock_file) then c[#c + 1] = "uci add_list " .. i.section .. ".addnhosts='" .. adblock_file .. "'" end
  else
    if i.logqueries then c[#c + 1] = "uci delete " .. i.section .. ".logqueries" end
    if want_log and i.logfacility == want_log then c[#c + 1] = "uci delete " .. i.section .. ".logfacility" end
    if adblock_file and has(i.addnhosts, adblock_file) then c[#c + 1] = "uci del_list " .. i.section .. ".addnhosts='" .. adblock_file .. "'" end
  end
  if #c == 0 then return nil, "nothing to change" end
  c[#c + 1] = "uci commit dhcp"
  return { changes = c, needs_restart = true, restart = "/etc/init.d/dnsmasq restart" }
end

function M.detect()
  local inst = M.instances(U.uci(sys.uci_show("dhcp")))
  if #inst > 0 then return 70, #inst .. " dnsmasq section(s) in UCI" end
  return 0, "no dnsmasq configuration in UCI"
end

function M.new(ctx)
  local cfg = ctx and ctx.cfg or {}
  local want = cfg.dns_log or ((cfg.run_dir or "/tmp/lookout") .. "/dns.log")
  -- the ad block hosts file adblock.sh writes (empty while the ad block is off)
  local ab = cfg.adblock_hosts or ((cfg.run_dir or "/tmp/lookout") .. "/adblock.hosts")
  local o = {}
  function o:instances() return M.instances(U.uci(sys.uci_show("dhcp")), M.section_ids(sys.sh("uci -q -X show dhcp"))) end
  function o:pids() return M.daemons(sys.sh("pidof dnsmasq"), sys.readf) end
  function o:status()
    local running = sys.sh("pidof dnsmasq"):match("%d") ~= nil
    return M.status_from(self:instances(), want, ab, running)
  end
  function o:setup(on) return M.plan(self:instances(), on, want, ab) end
  -- make dnsmasq read the ad block list when it does not (a list outside /tmp/hosts, or
  -- ignore_hosts_dir set): one uci change and a dnsmasq restart. true when it was changed.
  function o:wire_adblock()
    local i = self:instances()[1]
    if not i or M.reads(i, ab) then return false end
    if not (i.section:match("^[%w_@%[%]%.%-]+$") and ab:match("^/[%w_%./%-]+$")) then return false end
    local r = sys.exec("uci add_list " .. i.section .. ".addnhosts='" .. ab .. "' && uci commit dhcp && /etc/init.d/dnsmasq restart >/dev/null 2>&1")
    return r == 0 or r == true
  end
  function o:log_path()
    local i = self:instances()[1]
    return i and i.logqueries and i.logfile or nil
  end
  return o
end

return M
