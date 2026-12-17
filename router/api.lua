#!/usr/bin/lua
-- lookout API. uhttpd runs this as a CGI program for /api/x, /api/setup/<name> and
-- /api/remote/<name>; httpd.lua (firmware without uhttpd) loads it as a module and calls the
-- returned handler. The HTTP plumbing (request, response, cookies, the body limit, the
-- cross-site rule) is lib/lookout/edge.lua; every privileged action goes through
-- lib/lookout/commands.lua, which runs it here as root (tarball installs) or queues it for the
-- root collector and waits for the outcome (package installs: uhttpd runs this as `lookout`).
--
-- /api/setup/<name> is the setup wizard's (lib/lookout/setup_api.lua), /api/remote/<name> guided
-- remote access (lib/lookout/remote/api.lua; probe needs no sign-in). /api/x?op=<op> is the
-- dashboard: OPS below is the whole list. Every op needs the access key in the lookout_key cookie,
-- except login and logout (open), hello (open, read-only: what this node tells the other lookouts
-- on its LAN, lib/lookout/peers.lua) and metrics (the metrics sink's bearer token, never the
-- cookie), and until setup is complete the dashboard ops answer 403 { error = "setup" }.
-- Sign-in (plan 10): POST op=login { key } or { handoff } sets lookout_key as an HttpOnly,
-- SameSite=Strict cookie (compared in constant time, 1 s delay after a wrong key); POST op=logout
-- clears it. A handoff is a one-time code (60 s) that `lookout _handoff` makes for a LuCI admin
-- (luci-app-lookout): the shared login. Every POST must carry X-Lookout: 1 or a JSON content type.
-- op=channels serves the Channels page's document (<run>/channels.json, lib/lookout/wifienv.lua);
-- POST op=chan_set { band, ch?, width?, restore? } changes a radio (wifienv.plan checks it).
-- op=state serves the schema v2 document (docs/schema.md) with "you": { ip, mac } added;
-- op=state&v=1 serves the old v1 document, built from v2 by lib/lookout/v1.lua (one release).
-- Device blocking, Wi-Fi kicks, the coverage reading and the ad blocker go through the probes
-- the collector's doctor chose (<run>/doctor.json "probes"; the profile pin or caps.FALLBACK
-- when the collector has not written it yet). A queued action not done within the wait answers
-- 202 { queued = id }; the page asks op=result&id= until the collector has run it.
-- Loaded as a module: ("module", { base, spool, wait }) -> handler(req) -> res (edge.lua).
local MODE, OPT = ...
OPT = type(OPT) == "table" and OPT or {}
local HERE = (debug.getinfo(1, "S").source:match("^@(.*)/api%.lua$")) or "."
if not package.path:find(HERE .. "/lib/?.lua", 1, true) then package.path = HERE .. "/lib/?.lua;" .. package.path end
local sys = require "lookout.sys"
local BASE = OPT.base or sys.getenv("LOOKOUT_BASE") or HERE
local EDGE = require "lookout.edge"
local jsonc = sys.json
local CONFIG = require "lookout.config"
local RUNTIME = require("lookout.runtime").open(BASE, { quick = true })
local cfg = RUNTIME.cfg
require("lookout.store").attach(cfg)   -- the collector's storage mode: RAM data dir, or a missing USB stick's redirect
local DATA = cfg.data_dir
local RUN = cfg.run_dir
-- helper scripts need the paths when they are not the defaults (as in lookoutd.lua)
local SCRIPTENV = RUNTIME.scriptenv
local readf = sys.readf
local function keyfile() return CONFIG.key_path(cfg) end
local function thekey() return (readf(keyfile()) or ""):gsub("%s", "") end

-- the probe object the collector chose for a domain (plan section 4)
local function probe(dom) return RUNTIME:probe(dom) end

-- privileged actions: run here as root; unprivileged, queued for the root collector.
-- LOOKOUT_API_SPOOL=1 forces the queue and LOOKOUT_API_WAIT the wait (tests); a request cannot set them.
local SPOOLED = OPT.spool or sys.getenv("LOOKOUT_API_SPOOL") == "1" or sys.getuid() ~= 0
local D = require("lookout.commands").new({ run = RUN, sys = sys, root = not SPOOLED,
  wait = OPT.wait or tonumber(sys.getenv("LOOKOUT_API_WAIT") or ""),
  ctx = { cfg = cfg, base = BASE, data = DATA, run = RUN, scriptenv = SCRIPTENV, probe = probe, sys = sys } })

local function res(status, json, o)
  o = o or {}
  o.status, o.json = status, json
  return o
end
-- MAC of a LAN address from ARP / IPv6 neighbour table; optional state.json fallback (wifi() only)
local function mac_of(ip, allow_state)
  if type(ip) ~= "string" or ip == "" then return nil end
  if ip:find(":", 1, true) then
    local full6 = require("lookout.util").full6
    local target, hosts = full6(ip), probe("hosts")
    local neighbours = hosts and hosts.neighbours and hosts:neighbours({ family = 6 })
    for _, n in ipairs(neighbours or {}) do
      if n.ip and n.mac and n.mac ~= "00:00:00:00:00:00" and full6(n.ip) == target then return n.mac end
    end
  else
    local arp = readf("/proc/net/arp") or ""
    for line in arp:gmatch("[^\n]+") do
      local a, _, flags, mac = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)")
      if a == ip and flags ~= "0x0" and mac ~= "00:00:00:00:00:00" then return mac end
    end
  end
  if not allow_state then return nil end
  local st = sys.loadjson(RUN .. "/state.json", nil)
  if type(st) == "table" and type(st.devices) == "table" then
    local full6 = ip:find(":", 1, true) and require("lookout.util").full6 or nil
    local target = full6 and full6(ip) or ip
    for _, d in ipairs(st.devices) do
      if type(d) == "table" and d.mac then
        if not full6 and d.ip4 == ip then return d.mac end
        if full6 and type(d.ip6) == "table" then
          for _, a in ipairs(d.ip6) do if type(a) == "string" and full6(a) == target then return d.mac end end
        end
      end
    end
  end
  return nil
end
local function validmac(m) return m and m:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") and m:lower() end
local function you(req)
  local ip = req.remote_addr
  if type(ip) ~= "string" or ip == "" or #ip > 45 then return nil end
  local literal = require "lookout.vpn.conf"
  if not ip:find(":", 1, true) then return literal.ip4(ip) end
  -- A dotted tail occupies the last two IPv6 groups. Validate before expanding:
  -- full6 normalizes addresses but does not reject malformed input.
  local prefix, tail = ip:match("^(.*:)(%d+%.%d+%.%d+%.%d+)$")
  if prefix then
    if not literal.ip4(tail) then return nil end
    local a, b, c, d = tail:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    ip = prefix .. string.format("%x:%x", a * 256 + b, c * 256 + d)
  end
  if not literal.ip6(ip) then return nil end
  local f6 = require("lookout.util").full6(ip)
  if f6 == "0000:0000:0000:0000:0000:0000:0000:0001" then return nil end
  local hi, lo = f6:match("^0000:0000:0000:0000:0000:ffff:(%x+):(%x+)$")
  if hi then
    hi, lo = tonumber(hi, 16), tonumber(lo, 16)
    return string.format("%d.%d.%d.%d", math.floor(hi / 256), hi % 256, math.floor(lo / 256), lo % 256)
  end
  return ip
end

-- Keep the collector's bytes (including empty objects and arrays). Only parse when a
-- top-level "you" might already exist. jsonc drops null fields, so mark them for this check.
local function with_you(s, value)
  local pos = s:match("^%s*{()")
  if not pos then return s end
  if s:find('"you"', 1, true) or s:find("\\u", 1, true) then
    local ok, doc = pcall(jsonc.parse, (s:gsub(":%s*null", ":false")))
    if not ok or type(doc) ~= "table" or doc.you ~= nil then return s end
  end
  local comma = s:match("^%s*{%s*}") and "" or ","
  return s:sub(1, pos - 1) .. '"you":' .. jsonc.stringify(value) .. comma .. s:sub(pos)
end
local function key_cookie(req, v, age) return EDGE.cookie("lookout_key", v, age, req.secure) end
local function rev_of(st, extra) return st and (tostring(st.mtime) .. "-" .. tostring(st.size) .. (extra or "")) or nil end
local function clean_rev(v)
  if type(v) ~= "string" then return nil end
  v = v:gsub("^%s*W/", ""):gsub('^%s*"(.-)"%s*$', "%1"):gsub("^%s*(.-)%s*$", "%1")
  return v ~= "" and v or nil
end
local function rev_match(req, rev)
  if not rev then return false end
  local q = clean_rev(req.q("rev"))
  if q and q == rev then return true end
  local inm = clean_rev(req.if_none_match)
  return inm ~= nil and inm == rev
end
local function unchanged(rev) return res("204 No Content", nil, { raw = "", headers = { ETag = '"' .. rev .. '"' } }) end

------------------------------------------------------------------ ops
local function login(req)
  local key, body = thekey(), req.body
  if key == "" then return res("503 Service Unavailable", { error = "no key yet" }) end
  local ok = false
  if type(body.handoff) == "string" and body.handoff:match("^%x+$") and #body.handoff == 32 then
    -- one-time code from `lookout _handoff` (root, for a LuCI admin): valid for 60 s, used once
    local f = RUN .. "/handoff/" .. body.handoff
    local st = sys.lstat(f)
    if st and st.type == "reg" then
      ok = sys.time() - st.mtime <= 60
      sys.remove(f)
    end
  else
    ok = EDGE.same(tostring(body.key or ""):gsub("%s", ""), key)
  end
  if not ok then sys.sleep(1); return res("401 Unauthorized", { error = "key" }) end
  return res("200 OK", { ok = true }, { cookies = { key_cookie(req, key, 31536000) } })
end

local function logout(req) return res("200 OK", { ok = true }, { cookies = { key_cookie(req, "", 0) } }) end

-- Prometheus metrics (plan 17.5): only the metrics sink's own bearer token, never the cookie
local function metrics(req)
  local MET = require "lookout.sync.metrics"
  local ok, st, why = MET.check(cfg, req.auth)
  if not ok then if st:match("^401") then sys.sleep(1) end; return res(st, { error = why }) end
  local state = sys.loadjson(RUN .. "/state.json", nil)
  return res("200 OK", MET.render(state, sys.loadjson(RUN .. "/sync.json", nil), { router_id = require("lookout.ident").router_id(cfg) }), { ctype = MET.CONTENT_TYPE })
end

local function state(req)
  -- mark that someone is watching; the collector speeds up from 10 s to 2 s cycles and
  -- writes fresh state within about a second, so wait briefly instead of serving old data.
  -- Coalesce viewer touches while state is fresh (the collector's viewer window is 30 s).
  local now_s = sys.time()
  local st = sys.stat(RUN .. "/state.json")
  local stale = not st or now_s - st.mtime > 4
  local vw = sys.stat(RUN .. "/viewer")
  if stale or not vw or now_s - vw.mtime >= 10 then sys.touch(RUN .. "/viewer") end
  local fast = req.q("fast") == "1"
  local served_stale = false
  if st and now_s - st.mtime > 4 then
    if fast and now_s - st.mtime <= 600 then
      served_stale = true
    else
      for _ = 1, 25 do sys.sleep(0.1); local n = sys.stat(RUN .. "/state.json"); if n and n.mtime ~= st.mtime then st = n; break end end
    end
  end
  local ip = you(req)
  local v1 = req.q("v") == "1"
  local rev = rev_of(st, (ip and (":" .. ip) or "") .. (v1 and ":1" or ""))
  if not served_stale and rev_match(req, rev) then return unchanged(rev) end
  local evrev = not v1 and readf(RUN .. "/state.ev") or nil
  if evrev then evrev = evrev:gsub("%s+$", ""); if evrev == "" then evrev = nil end end
  local want_slim = not v1 and evrev ~= nil and req.q("ev") == evrev
  local s
  if want_slim then
    local sst = sys.stat(RUN .. "/state-slim.json")
    if sst and st and math.abs(sst.mtime - st.mtime) <= 1 then s = readf(RUN .. "/state-slim.json") end
  end
  if not s then s = readf(RUN .. "/state.json") end
  if not s then return res("503 Service Unavailable", { error = "collector not running" }) end
  local hdrs = {}
  if rev then hdrs.ETag = '"' .. rev .. '"' end
  if served_stale then hdrs["X-Lookout-Stale"] = "1" end
  if evrev then hdrs["X-Lookout-Ev"] = evrev end
  -- tell the page which device is looking at it, so it can mark "You"
  if v1 then
    local ok, doc = pcall(jsonc.parse, s)
    if not ok or type(doc) ~= "table" then return res("503 Service Unavailable", { error = "state not readable" }) end
    if doc.schema ~= nil then s = jsonc.stringify(require("lookout.v1").from_v2(doc)) end   -- (a v1 file from an old collector passes through)
    if ip then s = with_you(s, ip) end
    return res("200 OK", s, { headers = hdrs })
  end
  if ip then
    local mac = not ip:match("^127%.") and validmac(mac_of(ip)) or nil
    s = with_you(s, { ip = ip, mac = mac })
  end
  return res("200 OK", s, { headers = hdrs })
end

local function day(req)
  local d = req.q("date") or ""
  if not d:match("^%d%d%d%d%-%d%d%-%d%d$") then return res("400 Bad Request", { error = "date" }) end
  local s, why = sys.read_checked(DATA .. "/days/" .. d .. ".json")
  if why == "unreadable" then return res("503 Service Unavailable", { error = "storage_read" }) end
  if not s then return res("404 Not Found", { error = "no data for that day" }) end
  return res("200 OK", s)
end

-- the collector's doctor report (plan 16.3): checks with status, reason and fix
local function doctor(req)
  local st = sys.stat(RUN .. "/doctor.json")
  local rev = rev_of(st)
  if rev_match(req, rev) then return unchanged(rev) end
  local s = readf(RUN .. "/doctor.json")
  if not s then return res("404 Not Found", { error = "no doctor report yet" }) end
  return res("200 OK", s, rev and { headers = { ETag = '"' .. rev .. '"' } } or nil)
end

-- The active store, including auto-detected USB, comes from the collector.
local retention = math.min(365, tonumber(cfg.insights_days) or 0)
local function ins_store()
  -- The standalone server can reuse this handler across disconnects.
  local storage = require("lookout.store").attach(cfg)
  local archived = storage and storage.mode == "usb" and retention >= 90
  if archived and storage.fallback then return 35, false end
  return retention, archived
end
local function ins_archive(req)
  local from = req.q("from") or ""
  if not from:match("^%d%d%d%d%-%d%d%-%d%d$") then return res("400 Bad Request", { error = "from=YYYY-MM-DD" }) end
  local _, archived = ins_store()
  if not archived then return res("503 Service Unavailable", { error = "storage_read" }) end
  local page = require("lookout.ins_archive").page(DATA, from, retention)
  if not page then return res("503 Service Unavailable", { error = "storage_read" }) end
  return res("200 OK", page)
end

-- Insights rollups (see "insights" in lookoutd.lua): the /tmp copy is the freshest
local function ins(req)
  local local_days, archived = ins_store()
  local map = req.q("map") == "1"
  local pqst
  if map then
    sys.touch(RUN .. "/mapview")
    pqst = sys.stat(RUN .. "/probe.json")
  end
  local hcc = type(cfg.home_cc) == "string" and cfg.home_cc:match("^%u%u$") and cfg.home_cc or nil
  local p = RUN .. "/ins.json"
  local st = sys.stat(p)
  local from_data = false
  if not st then p = DATA .. "/ins.json"; st = sys.stat(p); from_data = true end
  local extra = local_days >= 90 and (":d" .. local_days .. (archived and "u" or "")) or ""
  local rev = rev_of(st, extra .. (pqst and (":p" .. pqst.mtime .. "-" .. pqst.size) or "") .. (hcc and (":" .. hcc) or ""))
  if rev_match(req, rev) then return unchanged(rev) end
  local s, why
  if from_data then
    s, why = sys.read_checked(p)
    if why == "unreadable" then return res("503 Service Unavailable", { error = "storage_read" }) end
  else
    s = readf(p)
    if not s then
      s, why = sys.read_checked(DATA .. "/ins.json")
      if why == "unreadable" then return res("503 Service Unavailable", { error = "storage_read" }) end
    end
  end
  if not s then return res("404 Not Found", { error = "no insights yet" }) end
  if local_days >= 90 then
    s = s:gsub("^{", '{"local_days":' .. local_days .. ',' .. (archived and '"archive":true,' or ''), 1)
  end
  -- the map page asks with map=1: the collector measures server locations only while it's open
  if map then
    local pq = readf(RUN .. "/probe.json")
    if pq and pq:match("^{[%w\":,]*}$") then s = s:gsub("^{", '{"pq":' .. pq .. ',', 1) end
  end
  -- the configured home country for the map (www/map.js); without one the map uses wan.home_cc
  if hcc then s = s:gsub("^{", '{"home_cc":"' .. hcc .. '",', 1) end
  return res("200 OK", s, rev and { headers = { ETag = '"' .. rev .. '"' } } or nil)
end

local function sta_from_collector(mac)
  local now = sys.time()
  local wl = sys.loadjson(RUN .. "/wifi-live.json", nil)
  if type(wl) == "table" and tonumber(wl.t) and now - wl.t <= 10 and type(wl.sta) == "table" then
    local s = wl.sta[mac]
    if type(s) == "table" and s.sig then return s end
  end
  local st = sys.loadjson(RUN .. "/state.json", nil)
  if type(st) == "table" and tonumber(st.ts) and now - st.ts <= 15 and type(st.devices) == "table" then
    for _, d in ipairs(st.devices) do
      if type(d) == "table" and d.mac == mac and not d.node and type(d.link) == "table" and d.link.type == "wifi" and d.link.signal_dbm then
        local lk = d.link
        return { sig = lk.signal_dbm, band = lk.band or "2.4", ssid = lk.ssid,
                 link = lk.tx_rate_bps and lk.tx_rate_bps / 1e6, rx = lk.rx_rate_bps and lk.rx_rate_bps / 1e6,
                 idle = lk.inactive_ms }
      end
    end
  end
  return nil
end

local function sta_from_probe(mac)
  local ok, e = pcall(function() return probe("wifi"):station(mac) end)
  if ok and e and e.signal then
    return { sig = e.signal, avg = e.signal_avg, band = e.band or "2.4", ssid = e.ssid,
             link = e.tx_rate and e.tx_rate / 1e6, rx = e.rx_rate and e.rx_rate / 1e6,
             txp = e.tx_packets, txr = e.tx_retries, idle = e.inactive_ms }
  end
  return nil
end

-- Wi-Fi coverage (www/wifi.js): the saved rooms plus the requesting device's link as the router
-- hears it (one reading; the page takes ten, a second apart, and keeps the median). Only works
-- on the home LAN, where the router can tell which device is asking.
local function wifi(req)
  local W, why = require("lookout.actions").read_rooms(DATA)
  if not W then return res("503 Service Unavailable", { error = why }) end
  pcall(sys.touch, RUN .. "/wifi.want")
  local r = { rooms = W.rooms }
  local ip = you(req)
  if ip then
    r.ip = ip
    local mac = validmac(mac_of(ip, true))
    if mac then
      r.mac = mac
      -- Unprivileged package installs (SPOOLED) lack ubus ACLs for hostapd.<ifname>; read from the
      -- root collector's live station snapshot first, falling back to the probe (root / tarball).
      if SPOOLED then
        r.sta = sta_from_collector(mac) or sta_from_probe(mac)
      else
        r.sta = sta_from_probe(mac) or sta_from_collector(mac)
      end
      if not r.sta and cfg.topology ~= "ap" then
        -- not on this router's radios: on an access point that shares its devices, that one's
        -- reading (the last poll's, so a new value every 10 s; node and age say whose and how old)
        local up = tonumber((readf("/proc/uptime") or ""):match("^([%d%.]+)"))
        local ok, h = pcall(function() return require("lookout.apfeed").heard(RUN, mac, up) end)
        if ok and h then
          r.sta = { sig = h.signal, band = h.band or "2.4", ssid = h.ssid, link = h.tx_rate and h.tx_rate / 1e6, rx = h.rx_rate and h.rx_rate / 1e6,
                    txp = h.tx_packets, txr = h.tx_retries, node = h.node, age = h.age_s }
        end
      end
    end
  end
  return res("200 OK", r)
end

local function pcap(req)
  local m = validmac(req.q("mac")); if not m then return res("400 Bad Request", { error = "mac" }) end
  local id = m:gsub(":", "")
  local d = readf(RUN .. "/cap-" .. id .. ".pcap")
  if not d then return res("404 Not Found", { error = "no capture" }) end
  return res("200 OK", nil, { raw = d, ctype = "application/vnd.tcpdump.pcap", headers = { ["Content-Disposition"] = 'attachment; filename="' .. id .. '.pcap"' } })
end

-- remote access: the older read-only answer (lib/lookout/remote_status.lua)
local function remote_status() return res("200 OK", require("lookout.remote_status").read(sys, {})) end

-- the VPN page (lib/lookout/vpn/api.lua): GET op=vpn (the router's check, a running job, the last
-- one; starts a check when none is fresh) and POST op=vpn_plan (what adding or changing a
-- connection would change). Read-only; the changes are the vpn_* actions below.
local function vpn_ctx()
  return { sys = sys, cfg = cfg, base = BASE, run = RUN, data = DATA, commands = D,
           fw_src = function() local ok, p = pcall(probe, "fw"); return ok and type(p) == "table" and p.SRC or nil end }
end
local function vpn_view() return res(require("lookout.vpn.api").view(vpn_ctx())) end
local function vpn_plan(req) return res(require("lookout.vpn.api").plan(vpn_ctx(), req.body)) end

-- the outcome of a queued action (202 { queued } while the collector has not run it yet)
local function result(req) return res(D.result(req.q("id") or "")) end

-- Settings → Cloud sync (plan 17.7; lib/lookout/sync/admin.lua): sync lists the sinks; preview
-- and estimate only read. history_hello / history&from= read old days back through the router
-- (the Worker's answers): the collector's copy of the last answer (an hour) when it may be
-- served, else the sync_history action (it reads the token).
local function ADM() return require "lookout.sync.admin" end
local function sync_view(req) return res("200 OK", ADM().view(cfg, req.q("known_client"))) end
local function history(req)
  local from = req.q("op") == "history" and (req.q("from") or "") or nil
  if from and not from:match("^%d%d%d%d%-%d%d%-%d%d$") then return res("400 Bad Request", { error = "from=YYYY-MM-DD" }) end
  if SPOOLED then
    local v, st, why = ADM().peek(cfg, from)
    if v then return res("200 OK", v) end
    if st and not from then return res(st, { error = why }) end
  end
  return res(D.dispatch("sync_history", { from = from }))
end
local function reader(fn)
  return function(req)
    local ok, r = pcall(fn, cfg, req.body.sink)
    if not ok then return res("500 Internal Server Error", { error = tostring(r):sub(1, 200) }) end
    return res("200 OK", r)
  end
end

-- the Channels page (lib/lookout/wifienv.lua): <run>/channels.json, which the collector rebuilds
-- about once a minute while this keeps <run>/channels.want fresh. The first ask waits up to 3 s.
local function channels(req)
  if not require("lookout.wifienv").source(cfg) then return res("200 OK", { v = 1, unsupported = true, radios = {} }) end
  sys.touch(RUN .. "/viewer"); sys.touch(RUN .. "/channels.want")
  local st = sys.stat(RUN .. "/channels.json")
  if not st or sys.time() - st.mtime > 90 then   -- none yet, or from an earlier visit: wait for a fresh one
    for _ = 1, 30 do sys.sleep(0.1); local n = sys.stat(RUN .. "/channels.json"); if n and (not st or n.mtime ~= st.mtime) then st = n; break end end
  end
  local rev = rev_of(st)
  if rev_match(req, rev) then return unchanged(rev) end
  local s = readf(RUN .. "/channels.json")
  if not s then return res("200 OK", { v = 1, pending = true, radios = {} }) end
  return res("200 OK", s, rev and { headers = { ETag = '"' .. rev .. '"' } } or nil)
end

-- the Performance page (lib/lookout/analytics/perf.lua): <run>/perf.json, which the collector
-- rewrites every 10 s while this keeps <run>/perf.want fresh. The first ask waits up to 3 s.
local function perf(req)
  sys.touch(RUN .. "/viewer"); sys.touch(RUN .. "/perf.want")
  local st = sys.stat(RUN .. "/perf.json")
  if not st or sys.time() - st.mtime > 30 then   -- none yet, or from an earlier visit: wait for a fresh one
    for _ = 1, 30 do sys.sleep(0.1); local n = sys.stat(RUN .. "/perf.json"); if n and (not st or n.mtime ~= st.mtime) then st = n; break end end
  end
  -- none, or one from long ago (the collector stopped): say the numbers are on their way
  local n = sys.stat(RUN .. "/perf.json")
  local fresh = n and sys.time() - n.mtime <= 120
  local rev = fresh and rev_of(n) or nil
  if rev_match(req, rev) then return unchanged(rev) end
  local s = fresh and readf(RUN .. "/perf.json")
  if not s then return res("200 OK", { v = 1, pending = true }) end
  return res("200 OK", s, rev and { headers = { ETag = '"' .. rev .. '"' } } or nil)
end

-- Updates (lib/lookout/update.lua): this install's version and what the collector's last check
-- of the download site found (<run>/update.json; it checks every 6 hours while features.update_check
-- is on), plus "install": whether "Update now" can start and how the last one went. Read-only;
-- POST op=update_check asks again now, POST op=update_install starts the update.
local function update()
  local U = require "lookout.update"
  local v = readf(BASE .. "/VERSION")
  local ok, f = pcall(CONFIG.read_features, BASE)
  -- the quick config (the collector's config.json) names the profile but does not carry it
  local P = cfg.P or (type(cfg.profile) == "string" and CONFIG.profile(cfg.profile)) or nil
  local doc = sys.loadjson(RUN .. "/update.json", nil)
  local out = U.view(doc, v and v:gsub("%s+$", "") or "dev", { auto = not (ok and f.update_check == false), base = BASE, finds = P and P.installer_finds })
  -- "Update now" (lib/lookout/update_install.lua): whether it can start, and the running or last job
  local ok2, inst = pcall(function()
    local E = require("lookout.remote.common").env({ sys = sys, cfg = cfg, base = BASE, run = RUN })
    return require("lookout.update_install").view(E, { doc = doc, finds = P and P.installer_finds, setup_done = CONFIG.setup_complete(cfg) })
  end)
  if ok2 then out.install = inst end
  return res("200 OK", out)
end

-- What this node tells the other lookouts on its network (lib/lookout/peers.lua): its id, name,
-- model, mode and where its dashboard is. No sign-in, so nothing else, ever: the collector
-- writes the answer (<run>/hello.json) and this only hands it to a caller inside one of this
-- node's LAN networks that asked for this node by its own address there (the Host header: a
-- page that points a name of its own at this node gets nothing). Anyone else, a stopped
-- collector and `option discovery '0'` get the same 404. Nothing is written here and no
-- argument is read.
local function hello(req)
  local doc = require("lookout.peers").answer(sys.loadjson(RUN .. "/hello.json", nil), req.remote_addr, sys.age(RUN .. "/hello.json"), req.host)
  if not doc then return res("404 Not Found", { error = "not found" }) end
  return res("200 OK", doc)
end

-- An access point that shares its devices with the main router (lib/lookout/feeder.lua): the
-- document its collector keeps in <run>/feed.json, with the join/leave events after `since`. Only
-- to a caller inside one of this box's own private networks (never through a remote-access tunnel:
-- those arrive from 127.0.0.1), and only with the main router's token as a bearer (its SHA-256 is
-- all this box keeps, compared in constant time). The token is checked before anything is counted:
-- a request that has it is always answered. Wrong ones are counted in <run>/feed/gate.json (RAM)
-- and past FD.FAIL_N in FD.FAIL_S answered 429 with nothing written; there is no lockout and no
-- sleep (a stranger must not be able to shut the main router out, or hold uhttpd's few CGI slots).
-- The token is never written anywhere. The caller's address, the time and the port of its
-- dashboard (`dash`) go to <run>/feed/seen.json (RAM): the one-line page and `feeding`. `now`: this
-- box's uptime as it answers, so the main router times events by the answer, not by when the
-- document was written.
-- LOOKOUT_ROUTE_FILE (tests; a request cannot set it) is read instead of /proc/net/route.
local ROUTEF = sys.getenv("LOOKOUT_ROUTE_FILE") or "/proc/net/route"
local function feed(req)
  local FD = require "lookout.feeder"
  local ip = FD.caller_ok(req.remote_addr, readf(ROUTEF))
  if not ip then return res("404 Not Found", { error = "not found" }) end
  local want = FD.read_hash(FD.hash_path(cfg))
  if not want then return res("403 Forbidden", { error = "unpaired" }) end
  local dir = RUN .. "/feed"
  local now = sys.time()
  if not FD.check(req.auth, want) then
    local over, gate = FD.fail(sys.loadjson(dir .. "/gate.json", {}), now)
    if over then return res("429 Too Many Requests", { error = "busy" }) end
    if not sys.stat(dir) then sys.mkdir(dir) end
    sys.writef(dir .. "/gate.json", jsonc.stringify(gate))
    return res("401 Unauthorized", { error = "token" })
  end
  local age = sys.age(RUN .. "/feed.json")
  local f = age and age >= -5 and age <= FD.FRESH_S and sys.loadjson(RUN .. "/feed.json", nil)
  if type(f) ~= "table" or type(f.doc) ~= "table" then return res("503 Service Unavailable", { error = "collector" }) end
  local since = tonumber((req.q("since") or ""):match("^%d+$") or "") or 0
  local boot = (req.q("boot") or ""):match("^%x+$")
  local dash = tonumber((req.q("dash") or ""):match("^%d%d?%d?%d?%d?$") or "")
  if dash and (dash < 1 or dash > 65535) then dash = nil end
  if not sys.stat(dir) then sys.mkdir(dir) end
  sys.writef(dir .. "/seen.json", jsonc.stringify({ ip = ip, t = now, dash = dash }))
  local up = tonumber((readf("/proc/uptime") or ""):match("^([%d%.]+)"))
  return res("200 OK", FD.answer(f.doc, f.ring, since, boot, up))
end

-- Load custom icons once per dashboard session, outside the two-second state feed.
local function device_icons()
  local names, why = sys.loadjson_checked(DATA .. "/names.json")
  if not names then return res("503 Service Unavailable", { error = why }) end
  local icons, check = {}, require("lookout.actions").KINDS.device_icon
  for key, value in pairs(names) do
    local mac = type(key) == "string" and validmac(key:match("^icon:(.+)$"))
    if mac and value ~= "" and check(value) then icons[mac] = value end
  end
  return res("200 OK", { icons = icons })
end

-- The op table: op -> { method (when only one is accepted), auth ("open", "bearer"; default the
-- key cookie), run(req) -> res | action (commands.lua) with args(req) (default the JSON body) }
local function features(req) return { set = req.body } end
local OPS = {
  login = { method = "POST", why = "POST", auth = "open", run = login },
  logout = { method = "POST", why = "POST", auth = "open", run = logout },
  hello = { method = "GET", why = "GET", auth = "open", run = hello },
  metrics = { auth = "bearer", run = metrics },
  feed = { method = "GET", why = "GET", auth = "bearer", run = feed },
  device_icons = { method = "GET", why = "GET", run = device_icons },
  state = { run = state }, day = { run = day }, doctor = { run = doctor }, ins = { run = ins }, ins_archive = { run = ins_archive },
  wifi = { run = wifi }, channels = { run = channels }, perf = { run = perf }, pcap = { run = pcap }, remote = { run = remote_status }, result = { run = result },
  update = { method = "GET", why = "GET", run = update },
  sync = { run = sync_view }, history = { run = history }, history_hello = { run = history },
  sync_preview = { method = "POST", run = reader(function(c, s) return ADM().preview(c, s) end) },
  sync_estimate = { method = "POST", run = reader(function(c, s) return ADM().estimate(c, s) end) },
  -- privileged: Settings switches (stored in UCI, else lookout.conf), cloud sync destinations,
  -- names, blocks, capture, the ad blocker, Wi-Fi coverage rooms, a radio's channel (Channels page)
  features = { method = "POST", action = "features", args = features },
  sync_apply = { method = "POST", action = "sync_apply" }, sync_remove = { method = "POST", action = "sync_remove" },
  sync_client = { method = "POST", action = "sync_client" },
  sync_test = { method = "POST", action = "sync_test" },
  rename = { method = "POST", action = "rename" }, block = { method = "POST", action = "block" },
  device_privacy = { method = "POST", action = "device_privacy" }, erase_history = { method = "POST", action = "erase_history" }, reset_all = { method = "POST", action = "reset_all" },
  unblock = { method = "POST", action = "unblock" }, capture = { method = "POST", action = "capture" },
  adblock = { method = "POST", action = "adblock" }, adblock_update = { method = "POST", action = "adblock_update" },
  adblock_allow = { method = "POST", action = "adblock_allow" }, adblock_deny = { method = "POST", action = "adblock_deny" },
  -- the Map page's location table; AdGuard Home in place of the built-in list, back, its sign-in
  geo_update = { method = "POST", action = "geo_update" },
  -- Settings › Updates: check the download site for a newer lookout now
  update_check = { method = "POST", action = "update_check" },
  -- the update dialog's "Update now": install that version (the router restarts lookout)
  update_install = { method = "POST", action = "update_install" },
  adguard_install = { method = "POST", action = "adguard_install" }, adguard_remove = { method = "POST", action = "adguard_remove" },
  adguard_connection = { method = "POST", action = "adguard_connection", args = function(req) return { connection = req.body } end },
  adguard_login = { method = "POST", action = "adguard_login" },
  adguard_drop_list = { method = "POST", action = "adguard_drop_list" },
  dns_provider = { method = "POST", action = "dns_provider" },
  wifi_save = { method = "POST", action = "wifi_save" }, wifi_del = { method = "POST", action = "wifi_del" },
  chan_set = { method = "POST", action = "chan_set" },
  -- Settings › Other lookouts: confirm a box (it then shows in the header menu) or forget it
  peer_confirm = { method = "POST", action = "peer_confirm" },
  -- Settings › Access points: name a device as an access point, rename one, take one off the list
  ap_add = { method = "POST", action = "ap_add" }, ap_rename = { method = "POST", action = "ap_rename" },
  ap_addr = { method = "POST", action = "ap_addr" },
  ap_remove = { method = "POST", action = "ap_remove" },
  -- ... and let one share which devices are on it: make its sign-in (the command to run on it),
  -- check it, stop it (apfeed.lua)
  ap_setup = { method = "POST", action = "ap_setup" }, ap_check = { method = "POST", action = "ap_check" },
  ap_unlink = { method = "POST", action = "ap_unlink" },
  -- (Add: what the box at an address runs, before a way to connect it is offered)
  ap_probe = { method = "POST", action = "ap_probe" },
  -- ... or install lookout on it (the token stays here; the command carries its hash)
  ap_pair = { method = "POST", action = "ap_pair" },
  -- on an access point with its dashboard: share its devices with the main router, or stop
  feed_pair = { method = "POST", action = "feed_pair" }, feed_unpair = { method = "POST", action = "feed_unpair" },
  -- the VPN page and the device page: send a device through a VPN connection (or back), a
  -- connection's name, what its devices do while it is down, DNS through it
  vpn_device = { method = "POST", action = "vpn_device" }, vpn_conn = { method = "POST", action = "vpn_conn" },
  -- ... add or change a connection, remove / reinstall / restart it or let the firewall carry it
  -- (jobs: 202 { job }, followed with GET /api/remote/job?id=), and a new key for one
  vpn_apply = { method = "POST", action = "vpn_apply" }, vpn_job = { method = "POST", action = "vpn_job" },
  vpn_keygen = { method = "POST", action = "vpn_keygen" },
  -- ... or let a tunnel already on the router, or a Tailscale exit node, carry chosen devices
  vpn_adopt = { method = "POST", action = "vpn_adopt" },
  vpn = { method = "GET", why = "GET", run = vpn_view }, vpn_plan = { method = "POST", run = vpn_plan },
}

------------------------------------------------------------------ routes
-- the key cookie (and the setup gate) in front of fn; returns fn's answer
local function signed_in(req, fn)
  -- until setup is complete the dashboard has nothing to show (the collector records nothing):
  -- app.js sends the browser to setup.html. Read from the settings file itself: the quick config
  -- (run_dir/config.json) is the collector's last copy and can be older than `lookout setup --reset`.
  local S = require "lookout.settings"
  if S.setup_state(S.load(BASE)) ~= "complete" then return res("403 Forbidden", { error = "setup" }) end
  local key = thekey()
  local ck = req.cookie("lookout_key")
  local old = not ck and req.cookie("nd_key")   -- rename-shim: accepted for one release
  ck = ck or old
  if not EDGE.same(ck, key) then
    if ck and ck ~= "" then sys.sleep(1) end   -- a wrong key: slow down guessing
    return res("401 Unauthorized", { error = "key" })
  end
  local r = fn()
  -- rename-shim (one release): nd_key, or an old cookie the page set itself, becomes the HttpOnly one
  if old then r.cookies = r.cookies or {}; table.insert(r.cookies, key_cookie(req, key, 31536000)) end
  return r
end

-- lookout in the feeder role (an access point paired with its main router): no dashboard. Every
-- op but feed answers 403 { error = "feeder", main, port } and the page says in one line where this
-- access point's devices show. main: the main router's address from this box's own settings
-- (`option gateway`) or its default route, never from a request; port: the dashboard port the main
-- router named when it last read the feed with the right token (else the page's default). Both
-- only to a caller inside this box's own networks.
local function feeder_only(req)
  local FD = require "lookout.feeder"
  local route = readf(ROUTEF)
  if not FD.caller_ok(req.remote_addr, route) then return res("403 Forbidden", { error = "feeder" }) end
  local main = cfg.gateway or FD.default_gw(route)
  local seen = sys.loadjson(RUN .. "/feed/seen.json", nil)
  local port = type(seen) == "table" and tonumber(seen.dash) or nil
  if port and (port < 1 or port > 65535 or port ~= math.floor(port)) then port = nil end
  return res("403 Forbidden", { error = "feeder", main = main, port = main and port or nil })
end
local FEEDER = cfg.role == "feeder"

local ROUTES = {}
function ROUTES.x(req)
  local op = req.q("op") or "state"
  local o = OPS[op]
  if FEEDER and op ~= "feed" then return feeder_only(req) end
  local function call()
    if not o then return res("400 Bad Request", { error = "op" }) end
    if o.method and req.method ~= o.method then return res("405 Method Not Allowed", { error = o.why or "POST required" }) end
    if o.action then return res(D.dispatch(o.action, o.args and o.args(req) or req.body)) end
    return o.run(req)
  end
  if o and (o.auth == "open" or o.auth == "bearer") then return call() end
  return signed_in(req, call)
end
function ROUTES.setup(req)
  if FEEDER then return feeder_only(req) end
  return require("lookout.setup_api").handle(req, { cfg = cfg, base = BASE, key = thekey(), keyfile = keyfile, commands = D })
end
function ROUTES.remote(req)
  if FEEDER then return feeder_only(req) end
  local RA = require "lookout.remote.api"
  local ctx = { sys = sys, cfg = cfg, base = BASE, run = RUN, commands = D }
  -- the Cloudflare Tunnel check (remote/verify.lua) asks for this as an anonymous visitor from
  -- the internet: it answers only a nonce the running check wrote, and reveals nothing
  if req.name == "probe" then return res(RA.probe(require("lookout.remote.common").env(ctx), req.q("n"))) end
  if not req.name then return res("404 Not Found", { error = "not found" }) end
  return signed_in(req, function() return RA.handle(req, ctx) end)
end

if MODE == "module" then return function(req) return EDGE.serve(req, ROUTES) end end
EDGE.cgi(ROUTES)
