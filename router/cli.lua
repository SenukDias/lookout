#!/usr/bin/lua
-- lookout command line. /usr/bin/lookout on a package install (a wrapper that runs this file);
-- `lua <dir>/cli.lua ...` in a tarball install. Plan sections 11 and 16.2.
--
--   lookout status                 service, setup state, address, directories
--   lookout doctor [--json]        what was detected, what is missing (lib/lookout/doctor.lua)
--   lookout doctor --report [--no-redact]   the shareable router report (JSON, redacted; plan 16.11)
--   lookout setup                  set up without a browser (lib/lookout/setup_cli.lua): asks, or
--                                  --auto [--consent a,b] [--password-file F], --answers FILE,
--                                  --print-defaults; without a terminal: the setup state and code
--   lookout setup --show-token     print the one-time setup code (xxxxx-xxxxx-xxxxx-xxxxx-xxxxxx)
--   lookout setup --reset          new setup code, back to setup mode (also "forgot the password")
--   lookout geo update [--url U] [--sha256 HEX | --no-verify]   download geo.bin to the data dir
--   lookout geo status             which location database the collector uses
--   lookout sync [status]          cloud sync destinations (sinks), their level and queue
--   lookout sync test [ID]         reach a destination; libSQL: report its table layout
--   lookout sync upgrade [ID] [--yes] [--old-rows-router ID]   libSQL layout 2 (asks first)
--   lookout sync migrate [--dry-run]   turso.env -> the sink "turso" in the settings (level full)
--   lookout sync preview [ID] [--level L], lookout sync estimate [ID]
--   lookout logs [-f] [-n N]       the service's log lines
--   lookout config                 the effective configuration and where each value came from
--   lookout key [--new]            the dashboard access key
--   lookout url                    the dashboard address(es)
--   lookout oneshot                take two samples and print the state document
--   lookout update [check] [--json]   is a newer lookout out; `check` asks the download site now
--   lookout version
--   lookout feeder <code> [--force]  this access point shares its devices with the main router: the
--                                  command the Access points page gives there pastes this (the code
--                                  is the hash of the main router's token); role feeder, no dashboard.
--                                  Refused on a box set up as a router or with access points of its
--                                  own (it would lose its dashboard) unless --force
--   lookout feeder off             stop sharing: the hash and the role go, lookout starts over (and
--                                  says how to remove it, when it had no dashboard)
--   lookout feeder                 whether it is paired, and who asked last
-- Internal, for the init script and the tarball's start.sh:
--   lookout _listen                one "addr:port" per line (httpd.lua --daemon and uhttpd -p take it) from server.listen
--   lookout _get <section>.<opt>   one value from /etc/config/lookout or <base>/lookout.conf
--   lookout _vpn_clean             remove the VPN connections lookout made (rules, tables, firewall and
--                                  network sections, records); _uninstall does this too
--   lookout _init-token            create the setup code if setup is not complete and none exists
--   lookout _feed <since> [boot]   the feed's answer for the main router over SSH (one JSON line; the
--                                  box's read-only user runs it from aplink.lua's report): what
--                                  GET op=feed answers, without the token (SSH checked the key)
--   lookout _handoff               JSON for luci-app-lookout's rpcd plugin (root): a one-time sign-in code
--                                  for the dashboard (60 s), or the setup code while setup is not finished
local HERE = (arg and arg[0] or ""):match("^(.*)/[^/]*$") or "."
local BASE = (os.getenv("LOOKOUT_BASE") or HERE):gsub("/+$", "")
package.path = BASE .. "/lib/?.lua;" .. package.path
local sys = require "lookout.sys"
local C = require "lookout.config"

local GEO_URL = "https://raw.githubusercontent.com/TheRohit/lookout/dist/geo.bin"   -- the latest release's files (release workflow)
local ETC = "/etc/lookout"          -- tier 2 on a package install (plan 9.1)
local WEB_USER = "lookout"          -- the unprivileged web server user (plan 10)

local function say(...) io.write(table.concat({ ... }), "\n") end
local function err(...) io.stderr:write("lookout: ", table.concat({ ... }), "\n") end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
-- a program on PATH (minimal vendor busybox sh builds have no `command -v`)
local function have(cmd)
  for d in ((sys.getenv("PATH") or "") .. ":/usr/sbin:/sbin:/usr/bin:/bin"):gmatch("[^:]+") do
    if sys.exists(d .. "/" .. cmd) then return true end
  end
  return false
end
local function okexec(r) return r == 0 or r == true end   -- os.execute: 0 (Lua 5.1) or true

------------------------------------------------------------------ settings (UCI or lookout.conf)
-- settings.lua decides where they live and edits them (comments in lookout.conf stay)
local S = require "lookout.settings"
local S_cache
local function settings() S_cache = S_cache or S.load(BASE); return S_cache end
local function get(sec, opt) return S.get(settings(), sec, opt) end
local function list(sec, opt) return S.list(settings(), sec, opt) end
local function set(sec, typ, opt, val)
  local st = settings()
  S.set(st, sec, typ, opt, val)
  S_cache = nil
  return S.commit(st)
end

local function cfgload() return C.load({ base = BASE }) end
local function setup_state() return S.setup_state(settings()) end
local function version()
  local v = sys.readf(BASE .. "/VERSION")
  return v and v:gsub("%s+$", "") or "dev"
end

------------------------------------------------------------------ listen addresses (plan 10)
local function is4(a) return a:match("^%d+%.%d+%.%d+%.%d+$") ~= nil end
local function present4(ip)
  return sys.sh("ip -o -4 addr show"):find(" inet " .. ip:gsub("%.", "%%.") .. "/", 1) ~= nil
end
-- addresses of one server.listen entry: a literal address, or a segment (netifd interface) id
local function addrs_of(seg)
  if is4(seg) then return { seg } end
  if seg:find(":", 1, true) then return { "[" .. seg:gsub("^%[", ""):gsub("%]$", "") .. "]" } end
  if not seg:match("^[%w_%-%.]+$") then return {} end
  local out = {}
  local s = sys.ubus("network.interface." .. seg, "status")
  for _, a in ipairs(s and s["ipv4-address"] or {}) do if a.address then out[#out + 1] = a.address end end
  if #out == 0 then
    -- netifd not answering (early boot, firmware without ubus): the configured address, but only
    -- if it is actually on an interface, so the web server does not fail to bind
    local ip = (sys.sh("uci -q get network." .. seg .. ".ipaddr"):match("(%d+%.%d+%.%d+%.%d+)"))
    if ip and present4(ip) then out[#out + 1] = ip end
  end
  -- a device name (the setup wizard's "Use as" on a port: eth1, br-lan), then br-lan for "lan"
  for _, dev in ipairs({ seg, seg == "lan" and "br-lan" or nil }) do
    if #out > 0 then break end
    if sys.exists("/sys/class/net/" .. dev) then
      for ip in sys.sh("ip -4 addr show dev " .. dev):gmatch("inet (%d+%.%d+%.%d+%.%d+)/") do out[#out + 1] = ip end
    end
  end
  return out
end
local function port() return tonumber(get("server", "port") or "") or 8080 end
local function listen()
  local l = list("server", "listen")
  if #l == 0 then l = { "lan" } end
  local out, seen, missing = {}, {}, {}
  for _, seg in ipairs(l) do
    local a = addrs_of(seg)
    if #a == 0 then missing[#missing + 1] = seg end
    for _, x in ipairs(a) do if not seen[x] then seen[x] = true; out[#out + 1] = x end end
  end
  return out, missing
end
local function urls()
  local a = listen()
  local o = {}
  for _, x in ipairs(a) do
    local host = x
    if x == "0.0.0.0" or x == "[::]" then host = "<router address>" end
    o[#o + 1] = "http://" .. host .. ":" .. port() .. "/"
  end
  return o
end

-- is something listening on TCP port p (any address)?
local function listening(p)
  local hex = string.format(":%04X ", p)
  for _, f in ipairs({ "/proc/net/tcp", "/proc/net/tcp6" }) do
    for line in (sys.readf(f) or ""):gmatch("[^\n]+") do
      local la, st = line:match("^%s*%d+:%s+(%x+:%x+)%s+%x+:%x+%s+(%x%x)")
      if la and st == "0A" and (la .. " "):find(hex, 1, true) then return true end
    end
  end
  return false
end

------------------------------------------------------------------ setup code (plan 16.2)
local function token_path(cfg) return require("lookout.setupcode").token_path(cfg or cfgload()) end
-- 32 hex characters (LuCI sign-in hand-off codes, the generated access key)
local function newtoken() return require("lookout.setupcode").hex(16) end
local function user_exists(u) return ("\n" .. (sys.readf("/etc/passwd") or "")):find("\n" .. u .. ":", 1, true) ~= nil end
-- the setup code: 26 Crockford base32 characters (lib/lookout/setupcode.lua), mode 600; the web
-- server checks it, so on a package install it owns the file
local function write_token(p)
  return require("lookout.setupcode").write(p, (settings().src == "uci" and user_exists(WEB_USER)) and WEB_USER or nil)
end
local function read_token(p) return require("lookout.setupcode").read(p) end
local function pretty(t) return require("lookout.setupcode").pretty(t) end

local function restart_service()
  if sys.exists("/etc/init.d/lookout") then sys.exec("/etc/init.d/lookout restart >/dev/null 2>&1") return "restarted" end
  if sys.exists(BASE .. "/stop.sh") and sys.exists(BASE .. "/start.sh") then
    sys.exec(BASE .. "/stop.sh >/dev/null 2>&1; " .. BASE .. "/start.sh >/dev/null 2>&1"); return "restarted"
  end
  return nil
end

------------------------------------------------------------------ doctor
local function basic_checks()
  local cfg = cfgload()
  local function ok(v, a, b) return v and { "ok", a } or { "missing", b or a } end
  local c = {
    { "lua", ok(_VERSION == "Lua 5.1", _VERSION, _VERSION .. " (lookout needs Lua 5.1)") },
    { "luci-lib-jsonc, luci-lib-nixio", { "ok", "loaded" } },
    { "iw", ok(have("iw"), "found", "not found: Wi-Fi details are off (install iw)") },
    { "web server", ok(sys.exists(BASE .. "/httpd.lua") or have("uhttpd"), sys.exists(BASE .. "/httpd.lua") and "lookout's own (httpd.lua)" or "uhttpd",
                       "not found: no web server for the dashboard") },
    { "uci", ok(have("uci"), "found", "not found: settings come from lookout.conf") },
    { "conntrack", ok(sys.exists("/proc/net/nf_conntrack"), "readable", "/proc/net/nf_conntrack missing: live connections are off") },
    { "firewall", ok(have("nft") or have("iptables"), have("nft") and "nft" or "iptables", "neither nft nor iptables: device blocking is off") },
    { "tcpdump", ok(have("tcpdump"), "found", "not found: packet capture is off (optional: tcpdump-mini)") },
    { "downloads", (function()
        local t = require("lookout.fetch").tool()
        local ca = sys.exists("/etc/ssl/certs/ca-certificates.crt")
        return ok(t and ca, tostring(t) .. " and CA certificates",
          not t and "no working download tool (uclient-fetch, wget, or a curl that runs)" or "no CA certificates (optional: ca-bundle)")
      end)() },
    { "WAN", ok(cfg.wan, tostring(cfg.wan) .. " (" .. tostring(cfg.src.wan) .. ")", "no default route found") },
    { "LAN", ok(cfg.lan, tostring(cfg.lan) .. " " .. tostring(cfg.lan_ip or ""), "no LAN interface with a private address found") },
    { "Wi-Fi", ok(cfg.wifi and #cfg.wifi > 0, table.concat(cfg.wifi or {}, " "), "no access-point interfaces found") },
    { "profile", { "ok", tostring(cfg.profile) .. " (" .. tostring(cfg.src.profile) .. ")" } },
  }
  local bad = 0
  for _, x in ipairs(c) do
    say(string.format("  %-8s %-32s %s", x[2][1], x[1], x[2][2]))
    if x[2][1] ~= "ok" then bad = bad + 1 end
  end
  return bad
end

local MARK = { ok = "ok", degraded = "degraded", unavailable = "missing", info = "info" }
local function render(rep)
  local r = rep.router or {}
  local p = r.profile or {}
  say("Router:   ", tostring(r.model or r.board_name or "unknown"), r.release and (", " .. r.release) or "", r.target and (" (" .. r.target .. ")") or "")
  if p.id then say("Profile:  ", tostring(p.name or p.id), p.confidence and (" [" .. p.confidence .. "]") or "") end
  if rep.topology or rep.tier then say("Topology: ", tostring(rep.topology or "?"), "   tier: ", tostring(rep.tier or "?")) end
  say("")
  local bad = 0
  for _, c in ipairs(rep.checks or {}) do
    local st = tostring(c.status or "?")
    if st ~= "ok" and st ~= "info" then bad = bad + 1 end
    say(string.format("  %-9s %-20s %s", MARK[st] or st, tostring(c.id or "?"), tostring(c.summary or c.why or "")))
    local fx = type(c.fix) == "table" and c.fix or nil
    if fx and fx.text then say(string.format("  %-9s %-20s fix: %s", "", "", fx.text)) end
    if fx and fx.cmd then say(string.format("  %-9s %-20s     %s", "", "", fx.cmd)) end
  end
  return bad
end

local function doctor(a)
  local ok, D = pcall(require, "lookout.doctor")
  if not ok or type(D) ~= "table" then
    if tostring(D):find("module 'lookout.doctor' not found", 1, true) then
      err("the detection engine (lib/lookout/doctor.lua) is not part of this build yet; showing basic checks only.")
    else
      err("the detection engine failed to load: ", tostring(D):match("[^\n]*"), "; showing basic checks only.")
    end
    say("lookout ", version(), " basic checks:")
    return basic_checks() == 0 and 0 or 1
  end
  if type(D.run) ~= "function" then err("lib/lookout/doctor.lua has no run() function; showing basic checks only."); return basic_checks() == 0 and 0 or 1 end
  -- --report: record what the probes read while the doctor runs (lib/lookout/report.lua)
  local REP, rec
  if a.report then
    REP = require "lookout.report"
    rec = REP.record(sys, { base = BASE })
    D = require "lookout.doctor"   -- reloaded, so its probes read through the recorder
  end
  local cfg = cfgload()
  if rec then rec.own({ run = cfg.run_dir, data = cfg.data_dir, etc = ETC }); rec.skip(cfg.P and cfg.P.report_skip) end
  -- the same runtime lookoutd opens at start-up (vendor modules answer vendor-only checks)
  local RT = require("lookout.runtime").open(BASE, { cfg = cfg })
  local okr, rep = pcall(RT.doctor, RT)
  if rec then rec.stop() end
  if not okr or type(rep) ~= "table" then err("doctor failed: ", tostring(rep)); return 1 end
  if a.report then
    if a.no_redact then err("warning: --no-redact: this report shows MAC and IP addresses, network and device names. Do not post it publicly.") end
    local doc = REP.build(rec, rep, { version = version(), date = sys.date("%Y-%m-%d"), redact = not a.no_redact })
    say(sys.json.stringify(doc, true))
    if not a.no_redact then
      err("Router report written. Addresses, network and device names are replaced; read it before sharing.")
      err("Attach it to a \"Router report\" issue: https://github.com/TheRohit/lookout/issues/new?template=router-report.yml")
    end
    return 0
  end
  if a.json then say(sys.json.stringify(rep, true)); return 0 end
  local bad = 0
  if type(D.text) == "function" then
    local t = D.text(rep); io.write(t, t:sub(-1) == "\n" and "" or "\n")
    for _, c in ipairs(rep.checks or {}) do local st = tostring(c.status or "?"); if st ~= "ok" and st ~= "info" then bad = bad + 1 end end
  else bad = render(rep) end
  return bad == 0 and 0 or 1
end

------------------------------------------------------------------ geo update (plan 9.4)
-- uclient-fetch, wget, or a curl that runs (lookout/fetch.lua: some vendor curls cannot start)
local function fetch(url, out)
  local F = require "lookout.fetch"
  local name, prog = F.tool()
  if not name then return nil, "no working download tool (uclient-fetch, wget, or a curl that runs)" end
  local api, asset = F.github(url)   -- GitHub release links go through the API (fetch.lua says why)
  if api then
    local j = out .. ".release.json"
    local r = sys.exec(F.cmd(name, prog, api, j))
    local u = okexec(r) and F.asset_url(sys.readf(j), asset)
    sys.remove(j)
    if not u then return nil, "could not find " .. asset .. " in the release (" .. api .. ")" end
    return sys.exec(F.cmd(name, prog, u, out, "Accept: application/octet-stream"))
  end
  return sys.exec(F.cmd(name, prog, url, out))
end
local function sha256(p)
  local o = sys.sh("sha256sum " .. q(p)); local h = o:match("^(%x+)")
  if not h then o = sys.sh("openssl dgst -sha256 -r " .. q(p)); h = o:match("^(%x+)") end
  return h and h:lower()
end
local function geo_update(a)
  local cfg = cfgload()
  local url = a.url or get("geo", "url") or GEO_URL
  if not url:match("^https?://[%w%-%._~:/%?#%[%]@!%$&%(%)%*%+,;=%%]+$") then err("not a usable URL: ", url); return 1 end
  local dir = cfg.data_dir
  sys.exec("mkdir -p " .. q(dir))
  local part, dest = dir .. "/geo.bin.part", dir .. "/geo.bin"
  local want = a.sha256 and a.sha256:lower()
  if not want and not a.no_verify then
    local sf = dir .. "/geo.bin.sha256.part"
    local r = fetch(url .. ".sha256", sf)
    want = okexec(r) and (sys.readf(sf) or ""):match("^%s*(%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x)")
    sys.remove(sf)
    if not want then err("no checksum at ", url, ".sha256; pass --sha256 <hex>, or --no-verify to skip the check"); return 1 end
    want = want:lower()
  end
  say("downloading ", url, " ...")
  local r, why = fetch(url, part)
  if not okexec(r) then sys.remove(part); err("download failed", why and (": " .. why) or ""); return 1 end
  local f = sys.open(part, "rb"); local magic = f and f:read(7); if f then f:close() end
  if magic ~= "LKGEO1\n" and magic ~= "NDGEO1\n" then sys.remove(part); err("the file is not a lookout geo database"); return 1 end
  if want then
    local got = sha256(part)
    if got ~= want then sys.remove(part); err("checksum mismatch (expected ", want, ", got ", tostring(got), ")"); return 1 end
  end
  sys.rename(part, dest)
  local st = sys.stat(dest)
  say("saved ", dest, " (", tostring(st and st.size or "?"), " bytes", want and ", checksum verified" or "", ")")
  -- the collector reads <data dir>/geo.bin (analytics/geo.lua, phase 8) and reopens it when
  -- <run dir>/geo.reload appears; no restart. (Before phase 8 this linked it next to the program.)
  say("Location data: IP Geolocation by DB-IP (https://db-ip.com, CC BY 4.0) and iptoasn (https://iptoasn.com).")
  if sys.writef(cfg.run_dir .. "/geo.reload", "1") then say("the collector loads it within a few seconds")
  else say("Restart lookout to load it: ", sys.exists("/etc/init.d/lookout") and "/etc/init.d/lookout restart" or (BASE .. "/stop.sh; " .. BASE .. "/start.sh")) end
  return 0
end

-- lookout geo status: which file the collector uses, its size, age and magic
local function geo_status()
  local cfg = cfgload()
  local p = require("lookout.analytics.geo").path(cfg)
  if not p then say("no location database (", cfg.data_dir, "/geo.bin); `lookout geo update` downloads it"); return 1 end
  local st = sys.stat(p)
  local f = sys.open(p, "rb"); local magic = f and f:read(7); if f then f:close() end
  say(p, ": ", tostring(st and st.size or "?"), " bytes, ", st and st.mtime and sys.date("%Y-%m-%d", st.mtime) or "?",
      ", ", (magic == "LKGEO1\n" or magic == "NDGEO1\n") and (magic:sub(1, 6) .. " format") or "NOT a lookout geo database")
  if p ~= cfg.data_dir .. "/geo.bin" then say("(found next to the program; `lookout geo update` puts the next one in ", cfg.data_dir, ")") end
  return 0
end

------------------------------------------------------------------ cloud sync (plan 17.5-17.7, phases 8 and 11)
-- lookout sync status                  every destination: type, level, last upload, queue
-- lookout sync test [ID]               reach a destination; for libSQL also its table layout
-- lookout sync upgrade [ID] [--yes] [--old-rows-router ID]
--   libSQL layout 2, in one transaction: router column everywhere, devices/router/days rebuilt
--   with the router in the primary key, meta.layout = 2. Asks first (type "upgrade") unless
--   --yes. Rows already in the database get --old-rows-router (default: this router's id).
--   Queued batches are held (the sink's send lock) and rewritten for the new layout.
-- lookout sync migrate [--dry-run]     <data>/turso.env -> the libsql sink "turso" (level full)
-- lookout sync preview [ID] [--level L]   exactly what the next batch would carry
-- lookout sync estimate [ID]           rows and megabytes a day at each level
local function sink_pick(cfg, id, typ)
  local SK = require "lookout.sync.sinks"
  for _, s in ipairs(SK.list(cfg)) do
    if (id and s.id == id) or (not id and (not typ or s.type == typ) and s.enabled) then return s end
  end
  if not id then for _, s in ipairs(SK.list(cfg)) do if not typ or s.type == typ then return s end end end
end

local function sync_conn(id)
  local cfg = cfgload()
  local s = sink_pick(cfg, id, "libsql")
  if not s or s.type ~= "libsql" then
    err("no libSQL destination", id and (" named '" .. id .. "'") or "", " (Settings → Cloud sync, or ", cfg.data_dir, "/turso.env)"); return nil
  end
  local SK, LIB = require "lookout.sync.sinks", require "lookout.sync.sink_libsql"
  local c = LIB.conn(s, SK.read_token(s), cfg.run_dir)
  local o = LIB.new(s, { cfg = cfg, run = cfg.run_dir, data = cfg.data_dir, base = BASE, scriptenv = "", persist = SK.settings(cfg).queue_persist })
  return cfg, require("lookout.sync.libsql"), c, o
end

local function layout_text(info)
  if info.layout == 0 then return "empty (`lookout sync upgrade` creates the layout 2 tables)" end
  if info.layout >= 2 then return "layout 2 (router column, meta table)" end
  return "layout 1 (before phase 8): no router column in " .. table.concat(info.missing_router, ", ")
end

local function sync_test(id)
  local cfg0 = cfgload()
  local s = sink_pick(cfg0, id)
  if s and s.type ~= "libsql" then
    local r = require("lookout.sync.admin").test(cfg0, { id = s.id }, nil)
    say(s.label or s.id, " [", s.id, "]: ", r.detail)
    if r.scrape then say(r.scrape) end
    return r.ok and 0 or 1
  end
  local cfg, LS, c, o = sync_conn(id); if not cfg then return 1 end
  local r, why = LS.execute(c, "SELECT 1")
  if not r then err("cannot reach the database: ", why); return 1 end
  say("connection: ok (", c.url:gsub("^(https?://[^/]+).*$", "%1"), ")")
  local info, w2 = LS.inspect(c)
  if not info then err("cannot read the table layout: ", w2); return 1 end
  say("tables: ", layout_text(info))
  say("this router writes layout ", tostring(o:layout()), "; its id is ", require("lookout.ident").router_id(cfg))
  if info.layout <= 1 then say("run `lookout sync upgrade` to move to layout 2 (asks before changing anything)")
  elseif info.layout >= 2 and o:layout() < 2 then LS.save_layout(cfg, 2, o.layout_file); say("now writing layout 2 rows") end
  return 0
end

local function hold_send_lock(cfg, lock)
  sys.exec("mkdir -p " .. q(cfg.run_dir))
  for _ = 1, 120 do
    local fd = sys.try_lock(lock .. ".lk")
    if fd then
      local pid = tonumber((sys.readf(lock) or ""):match("%d+") or "")
      if not pid or not sys.kill(pid, 0) then
        sys.writef(lock, tostring(sys.getpid()))
        return { path = lock, fd = fd }
      end
      fd:close()
    end
    sys.sleep(1)
  end
  return nil
end

local function release_send_lock(lk)
  if not lk then return end
  sys.remove(lk.path)
  if lk.fd then lk.fd:close() end
end

local function sync_upgrade(a)
  local cfg, LS, c, o = sync_conn(a[2]); if not cfg then return 1 end
  local ID = require "lookout.ident"
  local old = a.old_rows_router or ID.router_id(cfg)
  if not ID.valid(old) then err("not a usable router id: ", tostring(old)); return 2 end
  local info, why = LS.inspect(c)
  if not info then err("cannot read the table layout: ", why); return 1 end
  say("tables: ", layout_text(info))
  if info.layout >= 2 then LS.save_layout(cfg, 2, o.layout_file); say("nothing to do") return 0 end
  local p = info.layout == 0 and { summary = { "create every table in layout 2" } } or LS.plan(info, old)
  say("The upgrade will, in one transaction:")
  for _, l in ipairs(p.summary) do say("  - ", l) end
  say("  - record layout 2 in a new meta table")
  if info.layout == 1 then
    say("Export the database first (for Turso: turso db shell <db> .dump > lookout-backup.sql).")
    say("Rows already in the database are labelled '", old, "'. If they came from another router, stop and pass --old-rows-router <its id>.")
  end
  if not a.yes then
    io.write("Type upgrade to continue: "); io.flush()
    local ans = io.read("*l")
    if ans ~= "upgrade" then say("nothing changed"); return 1 end
  end
  local lock = hold_send_lock(cfg, o.lock)
  if not lock then err("an upload is still running; try again in a minute"); return 1 end
  local ok, res = LS.upgrade(c, cfg, old, o.layout_file)
  if not ok then release_send_lock(lock); err("upgrade failed, nothing was changed (the transaction was rolled back): ", res); return 1 end
  local n = LS.convert_queue(o.outbox, ID.router_id(cfg))
  release_send_lock(lock)
  say("done: layout 2", n > 0 and (", " .. n .. " queued batch(es) rewritten") or "")
  return 0
end

local function sync_status()
  local cfg = cfgload()
  local v = require("lookout.sync.admin").view(cfg)
  if #v.sinks == 0 then say("Nothing leaves this router. Add a destination in Settings → Cloud sync."); return 0 end
  local KIND = { libsql = "database", webhook = "webhook", metrics = "Prometheus scrape" }
  local LVL = require("lookout.sync.levels").LABEL
  for i, s in ipairs(v.sinks) do
    local st = s.status or {}
    if i > 1 then say("") end
    say(s.label or s.id, "  [", s.id, "]  ", KIND[s.type] or s.type, ", ", s.enabled and "on" or "off", ", ", LVL[s.level] or s.level,
        s.migrated_from and ", moved from " .. s.migrated_from or "")
    if s.type ~= "metrics" then
      say("  last upload: ", st.last_ok and os.date("%Y-%m-%d %H:%M", st.last_ok) or "none yet",
          "; waiting: ", tostring(st.queued_rows or 0), " rows in ", tostring(st.queued_batches or 0), " batches")
      if st.err then say("  failing: ", (tostring(st.err):gsub("^%d+%s*", ""):gsub("%s+$", "")), " (retries on its own)") end
      if (st.dropped or 0) > 0 then say("  dropped: ", st.dropped, " rows while it was behind") end
    end
  end
  if not v.collector then say("The collector hasn't reported its sync status yet. It does once a minute.") end
  return 0
end

local function sync_migrate(a)
  local cfg = cfgload()
  local SK = require "lookout.sync.sinks"
  local r, why = SK.migrate(cfg, { dry = a.dry_run })
  if not r then err(why); return 1 end
  if r.already then say("Nothing to move: turso.env is already a destination (Turso) in the settings."); return 0 end
  say(a.dry_run and "Would add to " or "Added to ", r.where == "uci" and "/etc/config/lookout" or (cfg.base .. "/lookout.conf"), ":")
  io.write(r.text)
  if not a.dry_run then sys.writef(cfg.run_dir .. "/sync.reload", "1") end
  return 0
end

local function sync_preview(a)
  local cfg = cfgload()
  local s = sink_pick(cfg, a[2])
  local d = { id = s and s.id, type = s and s.type or "libsql", level = a.level or (s and s.level) }
  local p = require("lookout.sync.admin").preview(cfg, d)
  say(require("lookout.sync.levels").LABEL[p.level] or p.level, " (", p.level, ")", s and (", as " .. (s.label or s.id) .. " sends it") or "")
  for _, t in ipairs(p.order) do
    local x = p.tables[t]
    say(string.format("  %-8s %s%s", t, x.note == "Not sent at this level" and "not sent" or (#x.rows .. " sample rows"), x.note and x.note ~= "Not sent at this level" and (" (" .. x.note .. ")") or ""))
  end
  if not p.collector then say("No sample rows yet. The collector writes them once a minute.") end
  if p.body_sample ~= "" then say(""); say(p.body_sample) end
  return 0
end

local function sync_estimate(a)
  local cfg = cfgload()
  local s = sink_pick(cfg, a[2])
  local e = require("lookout.sync.admin").estimate(cfg, { id = s and s.id, type = s and s.type or "libsql", level = s and s.level })
  say(e.basis == "measured" and ("Measured over the last " .. e.hours .. " hours:") or ("Estimated from " .. e.devices .. " devices:"))
  for _, l in ipairs(require("lookout.sync.levels").LEVELS) do
    local x = e.levels[l]
    say(string.format("  %-22s %8d rows  %7.2f MB a day", require("lookout.sync.levels").LABEL[l] .. " (" .. l .. ")", x.rows_day, x.mb_day))
  end
  return 0
end

------------------------------------------------------------------ commands
local CMD = {}

function CMD.sync(a)
  if a[1] == "test" then return sync_test(a[2]) end
  if a[1] == "status" or a[1] == nil then return sync_status() end
  if a[1] == "upgrade" then return sync_upgrade(a) end
  if a[1] == "migrate" then return sync_migrate(a) end
  if a[1] == "preview" then return sync_preview(a) end
  if a[1] == "estimate" then return sync_estimate(a) end
  err("usage: lookout sync [status] | test [ID] | upgrade [ID] [--yes] [--old-rows-router ID] | migrate [--dry-run] | preview [ID] [--level L] | estimate [ID]"); return 2
end

function CMD.version() say("lookout ", version()); return 0 end

-- an access point that shares its devices with its main router (lib/lookout/feeder.lua)
function CMD.feeder(a)
  local FD = require "lookout.feeder"
  local cfg = cfgload()
  local path = FD.hash_path(cfg)
  local x, force = a[1], a.force == true
  if x == nil then
    local h = FD.read_hash(path)
    local seen = FD.seen(cfg.run_dir)
    say("role: ", get("main", "role") == "feeder" and "feeder (no dashboard)" or "normal")
    say("paired: ", h and "yes" or "no")
    if type(seen) == "table" and seen.ip then say("last asked by ", tostring(seen.ip), " ", os.date("%Y-%m-%d %H:%M:%S", tonumber(seen.t) or 0)) end
    return 0
  end
  if x == "off" then
    local was = get("main", "role") == "feeder"
    sys.remove(path)
    local ok, why = set("main", "lookout", "role", nil)
    if not ok then err("settings: ", tostring(why)); return 1 end
    restart_service()
    say("lookout: this access point no longer shares its devices")
    if was then
      -- (it had no dashboard: lookout now waits to be set up, which is rarely what is wanted here)
      say("lookout is still installed here and now waits to be set up. To remove it from this access point:")
      say("  wget -qO- ", require("lookout.feedc").INSTALL, " | sh -s -- --uninstall")
    end
    return 0
  end
  local code = tostring(x):lower()
  if not FD.code_ok(code) then err("that is not a pairing code (64 hex digits from the main router's Access points page)"); return 2 end
  local role = get("main", "role")
  -- a lookout already set up as an access point keeps its own dashboard and also shares its devices
  -- (the same as op=feed_pair there); any other becomes a feeder: no dashboard, nothing written to flash
  local keep = role ~= "feeder" and cfg.topology == "ap" and setup_state() == "complete"
  -- the wrong box: one set up as a router, one that reads access points of its own, or one with an
  -- internet link of its own (not set up yet: the main router just installed) would lose its
  -- dashboard and history. Nothing changes unless asked again with --force
  local aps = #S.sections(settings(), "ap")
  local wrong = not force and FD.wrong_box({ role = role, keep = keep, setup = setup_state(), aps = aps, seen = cfg.topology_seen })
  if wrong == "wan" then
    err("this box has an internet link of its own, so it looks like the main router. Pairing it would leave it without a dashboard, so nothing was changed.")
  elseif wrong then
    err("this box runs lookout as a router", aps > 0 and (" with " .. aps .. " access point" .. (aps == 1 and "" or "s") .. " of its own") or "",
        ". Pairing it would turn its dashboard off and stop its history, so nothing was changed.")
  end
  if wrong then
    err("Run the command on the access point instead. If this really is the access point, add --force at the end.")
    return 1
  end
  local group = (settings().src == "uci" and user_exists(WEB_USER)) and WEB_USER or nil
  local ok, why = FD.store(path, code, group)
  if not ok then err("could not store the code: ", tostring(why)); return 1 end
  if not keep then
    ok, why = set("main", "lookout", "role", "feeder")
    if not ok then err("settings: ", tostring(why)); return 1 end
  end
  if sys.exists("/etc/init.d/lookout") then sys.exec("/etc/init.d/lookout enable >/dev/null 2>&1") end
  restart_service()
  say("lookout: access point ready", keep and " (its own dashboard stays)" or "")
  return 0
end

-- (run by the box's read-only SSH user, not root: reads only the settings and feed.json; writes
-- only who asked, <run>/feed/ssh/seen.json, in the directory lookoutd made for that user)
function CMD._feed(a)
  local FD = require "lookout.feeder"
  local json = sys.json
  -- (the quick load: run_dir/config.json as lookoutd wrote it, not a profile detection per read)
  local cfg = C.load({ base = BASE, quick = true })
  local run = cfg.run_dir
  local since = tonumber((a[1] or ""):match("^%d+$") or "") or 0
  local boot = (a[2] or ""):match("^%x+$")
  local age = sys.age(run .. "/feed.json")
  local f = age and age >= -5 and age <= FD.FRESH_S and sys.loadjson(run .. "/feed.json", nil)
  if type(f) ~= "table" or type(f.doc) ~= "table" then say('{"error":"collector"}'); return 1 end
  local up = tonumber((sys.readf("/proc/uptime") or ""):match("^([%d%.]+)"))
  local ip = (os.getenv("SSH_CLIENT") or ""):match("^(%d+%.%d+%.%d+%.%d+) ")
  local dash = tonumber((a[3] or ""):match("^%d%d?%d?%d?%d?$") or "")
  if ip and sys.stat(run .. FD.SSH_SEEN) then
    sys.writef(run .. FD.SSH_SEEN .. "/seen.json", json.stringify({ ip = ip, t = os.time(), dash = dash and dash >= 1 and dash <= 65535 and dash or nil }))
  end
  say(json.stringify(FD.answer(f.doc, f.ring, since, boot, up)))
  return 0
end

function CMD.status()
  local cfg = cfgload()
  local state = setup_state()
  local run, data = cfg.run_dir, cfg.data_dir
  local pid = tonumber((sys.readf(run .. "/collector.pid") or ""):match("%d+") or "")
  local alive = pid and sys.kill(pid, 0)
  local age = sys.age(run .. "/state.json")
  local p = port()
  local addrs, missing = listen()
  say("lookout ", version(), "  (settings: ", settings().path, ", profile ", tostring(cfg.profile), ")")
  say("  setup:      ", state, state ~= "complete" and "  (nothing is recorded until setup is finished: lookout setup)" or "")
  if alive then say("  collector:  running, pid ", tostring(pid), age and (", state written " .. age .. " s ago") or "")
  else say("  collector:  not running", state ~= "complete" and " (starts when setup is complete)" or "") end
  local server = get("server", "server") or "own"
  if server ~= "own" then say("  web:        server '", server, "' (not started by lookout)")
  else
    say("  web:        ", listening(p) and "listening" or "not listening", " on port ", tostring(p),
        #addrs > 0 and (" (" .. table.concat(addrs, ", ") .. ")") or "", #missing > 0 and ("; no address for: " .. table.concat(missing, ", ")) or "")
    for _, u in ipairs(urls()) do say("  open:       ", u) end
  end
  say("  data:       ", data, " (", tostring(sys.dirkb(data)), " kB)")
  say("  run:        ", run, " (", tostring(sys.dirkb(run)), " kB)")
  return 0
end

CMD.doctor = doctor

-- lookout update [check]: is a newer lookout out (lib/lookout/update.lua). `check` asks the
-- download site now and writes <run>/update.json (the collector runs it every 6 hours while
-- features.update_check is on; Settings › Updates "Check now" too); without it, the last answer.
-- LOOKOUT_UPDATE_SITE / LOOKOUT_UPDATE_RAW: another site and dist branch (tests).
function CMD.update(a)
  local U = require "lookout.update"
  if a[1] and a[1] ~= "check" then err("usage: lookout update [check]"); return 2 end
  local cfg = cfgload()
  local run, cur = cfg.run_dir, version()
  local path = run .. "/update.json"
  if a[1] == "check" then
    if not U.ver(cur) then err("this is a development copy (no VERSION file): nothing to compare"); return 1 end
    local F = require "lookout.fetch"
    local name, prog = F.tool()
    sys.exec("mkdir -p " .. q(run))
    local o = { current = cur, now = sys.time(), prev = sys.loadjson(path, nil),
                site = os.getenv("LOOKOUT_UPDATE_SITE"), raw = os.getenv("LOOKOUT_UPDATE_RAW") }
    if not name then
      -- written all the same, so the collector waits an hour before it starts this again
      sys.writef(path, sys.json.stringify(U.failed(o, "no_tool")))
      err("no working download tool (uclient-fetch, wget, or a curl that runs)"); return 1
    end
    -- its own file: the collector's check and Check now may run at the same time
    local part = run .. "/update." .. sys.getpid() .. ".part"
    function o.get(url)
      local r = sys.exec(F.cmd(name, prog, url, part, nil, 20))
      local f = okexec(r) and sys.open(part, "rb")
      local t = f and f:read(U.MAX_NOTES); if f then f:close() end
      sys.remove(part)
      return t
    end
    sys.writef(path, sys.json.stringify(U.check(o)))
  end
  local ok, f = pcall(C.read_features, BASE)
  local v = U.view(sys.loadjson(path, nil), cur, { auto = not (ok and f.update_check == false), base = BASE, finds = cfg.P and cfg.P.installer_finds })
  if a.json then say(sys.json.stringify(v, true)); return v.status == "error" and 1 or 0 end
  say("installed: ", v.current)
  if v.status == "dev" then say("a development copy: no update checks"); return 0 end
  if v.status == "never" then say("not checked yet (lookout update check)")
  elseif v.status == "error" then say("the download site did not answer", v.tried and (" (" .. sys.date("%Y-%m-%d %H:%M", v.tried) .. ")") or "") end
  if v.latest then say("latest:    ", v.latest, v.checked and (" (checked " .. sys.date("%Y-%m-%d %H:%M", v.checked) .. ")") or "") end
  if v.newer then
    for _, r in ipairs(v.notes) do say("  ", r.version, r.title and (": " .. r.title) or "") end
    say("update: run this on the router as root (settings and history are kept):")
    say("  ", v.command)
    say("release notes: ", v.link)
  elseif v.latest then say("up to date") end
  if not v.auto then say("automatic checks are off (features.update_check)") end
  return v.status == "error" and 1 or 0
end

function CMD.setup(a)
  local p = token_path()
  if a.reset then
    local t, why = write_token(p)
    if not t then err(why); return 1 end
    set("setup", "setup", "state", "new")
    -- setup sessions claimed before the reset end with it (the new code starts over)
    require("lookout.setupcode").sessions_clear(cfgload().run_dir .. "/websetup")
    say("setup reset: lookout is back in setup mode and records nothing until setup is finished.")
    say("New setup code: ", pretty(t))
    for _, u in ipairs(urls()) do say("Open ", u, "#setup=", pretty(t)) end
    local r = restart_service()
    if r then say("service ", r) end
    return 0
  end
  if a.show_token then
    local t = read_token(p)
    if not t then err("no setup code (", setup_state() == "complete" and "setup is complete" or ("missing: " .. p), "); create one with lookout setup --reset"); return 1 end
    say(pretty(t)); return 0
  end
  if a.auto or a.answers or a.print_defaults or a.interactive or okexec(sys.exec("test -t 0")) then
    local cfg = cfgload()
    require("lookout.migrate").run(BASE, { data_dir = cfg.data_dir, key_file = cfg.key_file })
    S_cache = nil
    return require("lookout.setup_cli").run(a, { base = BASE, cfg = cfgload(), say = say, err = err, restart = restart_service })
  end
  local state = setup_state()
  say("  setup state: ", state)
  if state ~= "complete" then
    say("  setup code:  ", read_token(p) and ("in " .. p .. " (lookout setup --show-token)") or "none yet (lookout setup --reset)")
    for _, u in ipairs(urls()) do say("  wizard:      ", u, "setup.html") end
    say("Or set up here: lookout setup --auto (detected defaults), or --answers FILE (see --print-defaults).")
  end
  return 0
end

function CMD._init_token()
  if setup_state() == "complete" then return 0 end
  local p = token_path()
  if read_token(p) then return 0 end
  local t, why = write_token(p)
  if not t then err(why); return 1 end
  return 0
end

-- The shared login (plan 11.1, luci-app-lookout): rpcd runs this as root for a LuCI user whose
-- ACL allows it. It writes <run>/handoff/<code> (an empty file; its age is the expiry) into a
-- directory the web user owns, so api.lua (op=login {handoff}) can check and delete it.
function CMD._handoff()
  local function out(t) say(sys.json.stringify(t)) return t.error and 1 or 0 end
  local p = port()
  if setup_state() ~= "complete" then
    local t = read_token(token_path())
    if not t then return out({ error = "setup code missing: run lookout setup --reset", port = p }) end
    return out({ setup = true, port = p, code = t })
  end
  local cfg = cfgload()
  if (sys.readf(C.key_path(cfg)) or ""):match("^%s*$") then return out({ error = "no access key yet: run lookout key --new", port = p }) end
  local dir = cfg.run_dir .. "/handoff"
  local web = get("server", "user") or (settings().src == "uci" and WEB_USER or "root")
  sys.exec("mkdir -p " .. q(dir) .. " && chmod 0700 " .. q(dir))
  if web ~= "root" and user_exists(web) then sys.exec("chown " .. q(web) .. " " .. q(dir)) end
  -- old codes go (they are refused after 60 s anyway)
  for _, n in ipairs(sys.ls(dir)) do local a = sys.age(dir .. "/" .. n); if not a or a > 120 then sys.remove(dir .. "/" .. n) end end
  local c = newtoken()
  if not c then return out({ error = "no random source" }) end
  local f = sys.open(dir .. "/" .. c, "w")
  if not f then return out({ error = "cannot write " .. dir }) end
  f:close()
  return out({ port = p, code = c })
end

function CMD.geo(a)
  if a[1] == "status" then return geo_status() end
  if a[1] ~= "update" then err("usage: lookout geo update [--url URL] [--sha256 HEX | --no-verify] | lookout geo status"); return 2 end
  return geo_update(a)
end

function CMD.logs(a)
  local n = tonumber(a.n or "") or 50
  if have("logread") then
    if a.f then return okexec(sys.exec("logread -f -e lookout")) and 0 or 1 end
    io.write(sys.sh("logread -e lookout | tail -n " .. n))
  end
  local cfg = cfgload()
  local e = cfg.run_dir .. "/err.log"
  if sys.exists(e) then
    say("== ", e)
    if a.f then return okexec(sys.exec("tail -n " .. n .. " -f " .. q(e))) and 0 or 1 end
    io.write(sys.sh("tail -n " .. n .. " " .. q(e)))
  end
  return 0
end

function CMD.config()
  local cfg = cfgload()
  say(sys.json.stringify(C.public(cfg), true))
  return 0
end

function CMD.key(a)
  local cfg = cfgload()
  -- server.key_file (package installs: /etc/lookout/key), else <data_dir>/key (config.key_path)
  local p = a.new and (cfg.key_file or (cfg.data_dir .. "/key")) or C.key_path(cfg)
  if a.new then
    local t = newtoken(); if not t then err("no random source"); return 1 end
    sys.exec("mkdir -p " .. q(p:match("^(.*)/[^/]+$") or cfg.data_dir))
    if not sys.writef_private(p, t:sub(1, 24)) then err("cannot write ", p); return 1 end
    -- the web server reads it: group lookout on a package install
    if settings().src == "uci" and user_exists(WEB_USER) then sys.exec("chgrp " .. WEB_USER .. " " .. q(p) .. " && chmod 640 " .. q(p)) end
  end
  local k = sys.readf(p)
  if not k or k:match("^%s*$") then err("no access key yet (", p, "); create one with lookout key --new"); return 1 end
  say((k:gsub("%s", "")))
  return 0
end

function CMD.url() for _, u in ipairs(urls()) do say(u) end; return 0 end

function CMD.oneshot()
  return okexec(sys.exec("LOOKOUT_ONESHOT=1 lua " .. q(BASE .. "/lookoutd.lua"))) and 0 or 1
end

-- the VPN connections lookout made (vpn/setup.lua clean): every ip rule and routing table of the
-- per-device VPN, the firewall and network sections (lookout_vpn*, lkvpn<N>), lookout's records
-- of them and the device list. Returns whether there was anything; says when Tailscale couldn't
-- let go of an exit node lookout chose (it was not running).
local function vpn_clean(cfg)
  local okv, found, warn = pcall(function()
    local E = require("lookout.remote.common").env({ sys = sys, cfg = cfg, base = BASE, run = cfg.run_dir, data = cfg.data_dir })
    return require("lookout.vpn.setup").clean(E)
  end)
  if not okv then err("vpn: ", tostring(found)); return false end
  if warn then say(warn) end
  return found
end
function CMD._vpn_clean()
  if vpn_clean(cfgload()) then say("VPN connections removed.") end
  return 0
end

-- package removal (prerm): lookout's own firewall rules and RAM directory, and the VPN
-- connections it made. History and settings stay, so a reinstall needs no setup.
function CMD._uninstall()
  local cfg = cfgload()
  if vpn_clean(cfg) then say("The VPN connections lookout added are removed; their devices use the normal connection.") end
  local chain = cfg.fw_chain or "LOOKOUT_BLOCK"
  if chain:match("^[%w_]+$") then
    for _, t in ipairs({ "iptables", "ip6tables" }) do
      if have(t) then sys.exec(t .. " -D FORWARD -j " .. chain .. " 2>/dev/null; " .. t .. " -F " .. chain .. " 2>/dev/null; " .. t .. " -X " .. chain .. " 2>/dev/null") end
    end
  end
  if have("nft") then sys.exec("nft delete table inet lookout 2>/dev/null; nft delete table inet lookout_guard 2>/dev/null") end
  -- the per-device VPN's boot guard (vpn.lua; also when its module failed to load above)
  sys.remove("/usr/share/nftables.d/ruleset-post/40-lookout-vpn.nft")
  local run = cfg.run_dir
  if run:match("^/tmp/") or run:match("^/var/run/") then sys.exec("rm -rf " .. q(run)) end
  -- the ad block list outside the run dir (/tmp/hosts on OpenWrt): dnsmasq would keep blocking
  local ab = cfg.adblock_hosts
  if type(ab) == "string" and ab:match("^/tmp/hosts/[%w%._%-]+$") and sys.exists(ab) then
    sys.exec("rm -f " .. q(ab) .. " " .. q(ab .. ".tmp") .. "; for p in $(pidof dnsmasq); do kill -HUP $p; done")
  end
  local g = sys.lstat(BASE .. "/geo.bin")
  if g and g.type == "lnk" then sys.remove(BASE .. "/geo.bin") end   -- the link `geo update` makes
  if cfg.adguard_managed == true then
    say("AdGuard Home, which lookout installed, stays and keeps blocking ads. To remove it too, switch back")
    say("to the built-in list in Settings before removing lookout, or: apk del adguardhome (opkg remove on 24.10)")
  end
  say("lookout removed. History in ", cfg.data_dir, " and settings in ", ETC, " and /etc/config/lookout are kept;")
  say("delete them by hand to remove everything: rm -rf ", cfg.data_dir, " ", ETC, " /etc/config/lookout")
  return 0
end

function CMD._listen()
  local a, missing = listen()
  for _, seg in ipairs(missing) do err("no address found for listen '", seg, "'") end
  for _, x in ipairs(a) do say(x, ":", port()) end
  return #a > 0 and 0 or 1
end

function CMD._get(a)
  local sec, opt = tostring(a[1] or ""):match("^([%w_]+)%.([%w_]+)$")
  if not sec then err("usage: lookout _get <section>.<option>"); return 2 end
  local v = get(sec, opt)
  if v == nil then return 1 end
  say(type(v) == "table" and table.concat(v, " ") or v)
  return 0
end

local function help()
  say("usage: lookout <command>")
  say("  status                 service, setup state, address, directories")
  say("  doctor [--json]        what was detected on this router and what is missing")
  say("  doctor --report        a redacted report to attach to a \"Router report\" issue (--no-redact: unredacted)")
  say("  setup                  set up here (asks; --auto: detected defaults; --answers FILE; --print-defaults)")
  say("  setup [--show-token | --reset]   the one-time setup code for the browser wizard")
  say("  geo update [--url URL] [--sha256 HEX | --no-verify]   download the location database")
  say("  geo status                     which location database is in use")
  say("  sync [status]                  cloud sync destinations: level, last upload, queue")
  say("  sync test [ID]                 reach a destination (libSQL: show its table layout)")
  say("  sync upgrade [ID] [--yes] [--old-rows-router ID]   move libSQL tables to layout 2 (asks first)")
  say("  sync migrate [--dry-run]       move turso.env into the settings (level full, same rows)")
  say("  sync preview [ID] [--level L]  what the next batch carries at a privacy level")
  say("  sync estimate [ID]             rows and megabytes a day at each level")
  say("  logs [-f] [-n N]       recent log lines")
  say("  config                 the effective configuration")
  say("  key [--new]            the dashboard access key")
  say("  url                    the dashboard address")
  say("  oneshot                sample twice and print the state document")
  say("  update [check] [--json]   is a newer lookout out (check: ask now) and how to update")
  say("  version")
  say("  feeder <code> | off    share this access point's devices with the main router (no dashboard here), or stop")
  return 0
end
CMD.help = help

------------------------------------------------------------------ main
local function parse(argv)
  local a = {}
  local i = 1
  while i <= #argv do
    local x = argv[i]
    if x == "--json" then a.json = true
    elseif x == "--reset" then a.reset = true
    elseif x == "--show-token" then a.show_token = true
    elseif x == "--no-verify" then a.no_verify = true
    elseif x == "--report" then a.report = true
    elseif x == "--no-redact" then a.no_redact = true
    elseif x == "--new" then a.new = true
    elseif x == "--yes" then a.yes = true
    elseif x == "--auto" then a.auto = true
    elseif x == "--interactive" then a.interactive = true
    elseif x == "--print-defaults" then a.print_defaults = true
    elseif x == "--answers" or x == "--consent" or x == "--password-file" then a[(x:gsub("^%-+", ""):gsub("%-", "_"))] = argv[i + 1]; i = i + 1
    elseif x == "--old-rows-router" then a.old_rows_router = argv[i + 1]; i = i + 1
    elseif x == "--dry-run" then a.dry_run = true
    elseif x == "--force" then a.force = true
    elseif x == "--level" then a.level = argv[i + 1]; i = i + 1
    elseif x == "-f" then a.f = true
    elseif x == "--url" or x == "--sha256" or x == "-n" then a[x:gsub("^%-+", "")] = argv[i + 1]; i = i + 1
    elseif x:match("^%-") then a.bad = x
    else a[#a + 1] = x end
    i = i + 1
  end
  return a
end

local argv = {}
for i = 1, #(arg or {}) do argv[i] = arg[i] end
local name = table.remove(argv, 1) or "help"
if name == "-h" or name == "--help" then name = "help" end
local fn = CMD[(name:gsub("%-", "_"))]
local a = parse(argv)
if not fn then err("unknown command '", name, "'"); help(); os.exit(2) end
if a.bad then err("unknown option '", a.bad, "' for ", name); os.exit(2) end
os.exit(fn(a) or 0)
