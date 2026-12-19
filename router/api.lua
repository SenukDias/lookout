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
-- op=state&since=<id> answers the collector's delta (<run>/state-delta.json, lib/lookout/live_state.lua)
-- when the caller holds the document the delta starts from, 204 when it holds the one it leads to,
-- else the whole document. id is "<ts>-<router.uptime_s>" of the document the caller holds.
-- op=events (the built-in server's daemon mode only) is the same as a stream of server-sent events.
-- Loaded as a module: ("module", { base, spool, wait, sleep, stream }) -> handler(req) -> res
-- (edge.lua), info { run, data }. sleep: the server's own wait (httpd.lua's daemon gives one that
-- lets other connections run; called only from check_auth, state and the event stream, where no
-- protected call sits between it and the server). stream: the server can hold event streams.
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
local sbyte, sfind, ssub, smatch, sgsub, slower, sformat =
  string.byte, string.find, string.sub, string.match, string.gsub, string.lower, string.format
local mfloor, mabs = math.floor, math.abs
local type, tonumber, tostring, pcall, require = type, tonumber, tostring, pcall, require

local readf = sys.readf
local nap = type(OPT.sleep) == "function" and OPT.sleep or sys.sleep
local STATE_PATH = RUN .. "/state.json"
local DELTA_PATH = RUN .. "/state-delta.json"
local SLIM_PATH = RUN .. "/state-slim.json"
local EV_PATH = RUN .. "/state.ev"
local VIEWER_PATH = RUN .. "/viewer"
local DOCTOR_PATH = RUN .. "/doctor.json"
local FIXED_KEY_PATH = (not cfg.key_file or cfg.key_file == "") and ((cfg.data_dir or ".") .. "/key") or nil
local function keyfile() return FIXED_KEY_PATH or CONFIG.key_path(cfg) end

local KEY_CACHE = {}
local function thekey(fresh)
  local kf = keyfile()
  local st = sys.stat(kf)
  if not fresh and st and st.ino and st.size and KEY_CACHE.val ~= nil and KEY_CACHE.path == kf
     and KEY_CACHE.mt == st.mtime and KEY_CACHE.sz == st.size and KEY_CACHE.ino == st.ino then
    return KEY_CACHE.val, true
  end
  local v = sgsub(readf(kf) or "", "%s", "")
  if st and st.ino and st.size then
    KEY_CACHE.path, KEY_CACHE.mt, KEY_CACHE.sz, KEY_CACHE.ino, KEY_CACHE.val = kf, st.mtime, st.size, st.ino, v
  else
    KEY_CACHE.val = nil
  end
  return v, false
end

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
    local iplen = #ip
    for line in arp:gmatch("[^\n]+") do
      if ssub(line, 1, iplen) == ip then
        local b = sbyte(line, iplen + 1)
        if b == 32 or b == 9 then
          local _, flags, mac = smatch(line, "^%s+(%S+)%s+(%S+)%s+(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)", iplen + 1)
          if flags and flags ~= "0x0" and mac ~= "00:00:00:00:00:00" then return mac end
        end
      end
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
local function validmac(m) return m and smatch(m, "^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") and slower(m) end
local function valid_octet(x)
  local n = #x
  if n > 3 or (n > 1 and sbyte(x, 1) == 48) then return false end
  return tonumber(x) <= 255
end
local function valid_ip4(v)
  local a, b, c, d = smatch(v, "^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not d then return nil end
  if valid_octet(a) and valid_octet(b) and valid_octet(c) and valid_octet(d) then return v end
  return nil
end
local YOU_CACHE = {}
local function you(req)
  local ip = req.remote_addr
  if type(ip) ~= "string" or ip == "" or #ip > 45 then return nil end
  if YOU_CACHE.inp == ip then return YOU_CACHE.out, YOU_CACHE.v6, YOU_CACHE.lo end
  local out, is_v6, is_lo = nil, false, false
  if not sfind(ip, ":", 1, true) then
    out = valid_ip4(ip)
  else
    local literal = require "lookout.vpn.conf"
    -- A dotted tail occupies the last two IPv6 groups. Validate before expanding:
    -- full6 normalizes addresses but does not reject malformed input.
    local norm = ip
    local prefix, tail = smatch(norm, "^(.*:)(%d+%.%d+%.%d+%.%d+)$")
    if prefix then
      if valid_ip4(tail) then
        local a, b, c, d = smatch(tail, "^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
        norm = prefix .. sformat("%x:%x", a * 256 + b, c * 256 + d)
      else
        norm = nil
      end
    end
    if norm and literal.ip6(norm) then
      local f6 = require("lookout.util").full6(norm)
      if f6 ~= "0000:0000:0000:0000:0000:0000:0000:0001" then
        local hi, lo = smatch(f6, "^0000:0000:0000:0000:0000:ffff:(%x+):(%x+)$")
        if hi then
          hi, lo = tonumber(hi, 16), tonumber(lo, 16)
          out = sformat("%d.%d.%d.%d", mfloor(hi / 256), hi % 256, mfloor(lo / 256), lo % 256)
        else
          out = norm
          is_v6 = true
        end
      end
    end
  end
  if out and not is_v6 then
    is_lo = (sbyte(out, 1) == 49 and sbyte(out, 2) == 50 and sbyte(out, 3) == 55 and sbyte(out, 4) == 46)
  end
  YOU_CACHE.inp, YOU_CACHE.out, YOU_CACHE.v6, YOU_CACHE.lo = ip, out, is_v6, is_lo
  return out, is_v6, is_lo
end

-- Keep the collector's bytes (including empty objects and arrays). Only parse when a
-- top-level "you" might already exist. jsonc drops null fields, so mark them for this check.
local function with_you_raw(s, encoded)
  local pos, comma
  if sbyte(s, 1) == 123 then
    pos = 2
    local b2 = sbyte(s, 2)
    if b2 == 34 then
      comma = ","
    elseif b2 == 125 then
      comma = ""
    end
  else
    pos = smatch(s, "^%s*{()")
    if not pos then return s end
  end
  if sfind(s, '"you"', 1, true) or sfind(s, "\\u", 1, true) then
    local ok, doc = pcall(jsonc.parse, (sgsub(s, ":%s*null", ":false")))
    if not ok or type(doc) ~= "table" or doc.you ~= nil then return s end
  end
  if not comma then comma = smatch(s, "^%s*{%s*}") and "" or "," end
  return ssub(s, 1, pos - 1) .. '"you":' .. encoded .. comma .. ssub(s, pos)
end
local function with_you(s, value) return with_you_raw(s, jsonc.stringify(value)) end
local function key_cookie(req, v, age) return EDGE.cookie("lookout_key", v, age, req.secure) end
local function rev_of(st, extra) return st and (tostring(st.mtime) .. "-" .. tostring(st.size) .. (extra or "")) or nil end
local function clean_rev(v)
  if type(v) ~= "string" then return nil end
  v = sgsub(sgsub(sgsub(v, "^%s*W/", ""), '^%s*"(.-)"%s*$', "%1"), "^%s*(.-)%s*$", "%1")
  return v ~= "" and v or nil
end
local function rev_match(req, rev, etag)
  if not rev then return false end
  local q = req.q("rev")
  if q and (q == rev or clean_rev(q) == rev) then return true end
  local inm = req.if_none_match
  if not inm then return false end
  if inm == etag or inm == rev then return true end
  if not etag and #inm == #rev + 2 and sbyte(inm, 1) == 34 and sbyte(inm, #inm) == 34 and ssub(inm, 2, #inm - 1) == rev then
    return true
  end
  return clean_rev(inm) == rev
end
local function unchanged(rev, etag)
  return { status = "204 No Content", raw = "", headers = { ETag = etag or ('"' .. rev .. '"') } }
end

------------------------------------------------------------------ ops
local function login(req)
  local key, body = thekey(true), req.body
  if key == "" then return res("503 Service Unavailable", { error = "no key yet" }) end
  local ok = false
  if type(body.handoff) == "string" and smatch(body.handoff, "^%x+$") and #body.handoff == 32 then
    -- one-time code from `lookout _handoff` (root, for a LuCI admin): valid for 60 s, used once
    local f = RUN .. "/handoff/" .. body.handoff
    local st = sys.lstat(f)
    if st and st.type == "reg" then
      ok = sys.time() - st.mtime <= 60
      sys.remove(f)
    end
  else
    ok = EDGE.same(sgsub(tostring(body.key or ""), "%s", ""), key)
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
  local state = sys.loadjson(STATE_PATH, nil)
  return res("200 OK", MET.render(state, sys.loadjson(RUN .. "/sync.json", nil), { router_id = require("lookout.ident").router_id(cfg) }), { ctype = MET.CONTENT_TYPE })
end

local LOW_MEM_FALLBACK
local function state_cache_cap()
  if sys.low_mem ~= nil then return sys.low_mem == true and 131072 or 524288 end
  if LOW_MEM_FALLBACK == nil then
    local f = sys.open and sys.open("/proc/meminfo", "r")
    local kb
    if f then
      local head = f:read(512); f:close()
      kb = head and tonumber(smatch(head, "MemTotal:%s*(%d+)")) or nil
    end
    LOW_MEM_FALLBACK = (kb ~= nil and kb > 0 and kb <= 131072)
  end
  return LOW_MEM_FALLBACK and 131072 or 524288
end

-- The collector's delta for the tick that wrote state.json (st): { from, to, body }, read once
-- per file. Its first bytes are fixed ('{"delta":1,"from":"<id>","to":"<id>"'), so nothing is
-- parsed. The collector writes the delta right after the document, so one with an earlier time
-- belongs to an earlier tick and is left alone (ticks are a second or more apart).
-- Small deltas are sent as they are: compressing one costs a fork, and saves a few hundred bytes.
local DELTA_PLAIN = 16384
local DELTA_CACHE = {}
local function delta_for(st)
  local dst = sys.stat(DELTA_PATH)
  if not dst or not st or not dst.ino or not dst.size or dst.mtime < st.mtime or dst.mtime - st.mtime > 1 then return nil end
  local c = DELTA_CACHE
  if c.mt ~= dst.mtime or c.sz ~= dst.size or c.ino ~= dst.ino then
    local s = dst.size <= state_cache_cap() and readf(DELTA_PATH) or nil
    local from, to
    if s then from, to = smatch(s, '^{"delta":1,"from":"(%d+%-%d+)","to":"(%d+%-%d+)"') end
    c.mt, c.sz, c.ino = dst.mtime, dst.size, dst.ino
    c.from, c.to, c.body = from, to, (from and sbyte(s, #s) == 125) and s or nil
  end
  if not c.body then return nil end
  return c
end

local STATE_CACHE = {}
local function state(req)
  -- mark that someone is watching; the collector speeds up from 10 s to 2 s cycles and
  -- writes fresh state within about a second, so wait briefly instead of serving old data.
  -- Coalesce viewer touches while state is fresh (the collector's viewer window is 30 s).
  local now_s = sys.time()
  local st = sys.stat(STATE_PATH)
  local stale = not st or now_s - st.mtime > 4
  local lvt = STATE_CACHE.viewer_t
  if stale then
    sys.touch(VIEWER_PATH)
    STATE_CACHE.viewer_t = now_s
  elseif not lvt or now_s < lvt or now_s - lvt >= 10 then
    local vw = sys.stat(VIEWER_PATH)
    if not vw or now_s - vw.mtime >= 10 then
      sys.touch(VIEWER_PATH)
      STATE_CACHE.viewer_t = now_s
    else
      STATE_CACHE.viewer_t = vw.mtime
    end
  end
  local served_stale = false
  if stale and st then
    if req.q("fast") == "1" and now_s - st.mtime <= 600 then
      served_stale = true
    else
      for _ = 1, 25 do nap(0.1); local n = sys.stat(STATE_PATH); if n and n.mtime ~= st.mtime then st = n; break end end
    end
  end
  local ip, ip_v6, ip_lo = you(req)
  local v1 = req.q("v") == "1"
  local rev, etag
  if st then
    local st_sz = st.size or false
    if STATE_CACHE.rev_mt == st.mtime and STATE_CACHE.rev_sz == st_sz
       and STATE_CACHE.rev_ip == ip and STATE_CACHE.rev_v1 == v1 then
      rev, etag = STATE_CACHE.rev, STATE_CACHE.etag
    else
      rev = tostring(st.mtime) .. "-" .. tostring(st.size)
      if ip and v1 then
        rev = rev .. ":" .. ip .. ":1"
      elseif ip then
        rev = rev .. ":" .. ip
      elseif v1 then
        rev = rev .. ":1"
      end
      etag = '"' .. rev .. '"'
      STATE_CACHE.rev_mt, STATE_CACHE.rev_sz, STATE_CACHE.rev_ip, STATE_CACHE.rev_v1 = st.mtime, st_sz, ip, v1
      STATE_CACHE.rev, STATE_CACHE.etag = rev, etag
    end
  end
  if not served_stale and rev_match(req, rev, etag) then return unchanged(rev, etag) end
  -- a caller that names the document it holds gets only what changed since
  local since = not v1 and not served_stale and st and req.q("since") or nil
  if since then
    local d = delta_for(st)
    if d and since == d.to then return { status = "204 No Content", raw = "" } end
    if d and since == d.from then
      -- (with the tag of the document it leads to: the page's next request names that one)
      return { status = "200 OK", json = d.body, nogzip = #d.body < DELTA_PLAIN, headers = { ["X-Lookout-Delta"] = "1", ETag = etag } }
    end
  end
  -- tell the page which device is looking at it, so it can mark "You"
  if v1 then
    local s = readf(STATE_PATH)
    if not s then return res("503 Service Unavailable", { error = "collector not running" }) end
    local ok, doc = pcall(jsonc.parse, s)
    if not ok or type(doc) ~= "table" then return res("503 Service Unavailable", { error = "state not readable" }) end
    if doc.schema ~= nil then s = jsonc.stringify(require("lookout.v1").from_v2(doc)) end   -- (a v1 file from an old collector passes through)
    if ip then s = with_you(s, ip) end
    local hdrs = {}
    if etag then hdrs.ETag = etag end
    if served_stale then hdrs["X-Lookout-Stale"] = "1" end
    return { status = "200 OK", json = s, headers = hdrs }
  end
  local evrev
  local est = sys.stat(EV_PATH)
  if est then
    if est.ino and est.size and STATE_CACHE.ev_val ~= nil and est.mtime == STATE_CACHE.ev_mt and est.size == STATE_CACHE.ev_sz and est.ino == STATE_CACHE.ev_ino then
      evrev = STATE_CACHE.ev_val or nil
    else
      local raw = readf(EV_PATH)
      if raw and raw ~= "" then
        evrev = (sbyte(raw, #raw) > 32) and raw or sgsub(raw, "%s+$", "")
        if evrev == "" then evrev = nil end
      end
      if est.ino and est.size and est.size <= 256 then
        STATE_CACHE.ev_mt, STATE_CACHE.ev_sz, STATE_CACHE.ev_ino, STATE_CACHE.ev_val = est.mtime, est.size, est.ino, evrev or false
      end
    end
  end
  local src_path, src_st = STATE_PATH, st
  if evrev ~= nil and req.q("ev") == evrev then
    local sst = sys.stat(SLIM_PATH)
    if sst and st and mabs(sst.mtime - st.mtime) <= 1 then src_path, src_st = SLIM_PATH, sst end
  end
  local mac
  if ip and not ip_lo then
    -- an IPv6 viewer's MAC costs a neighbour-table read through the probe: kept longer once found
    local keep_s = (ip_v6 and STATE_CACHE.arp_mac) and 30 or 5
    if STATE_CACHE.arp_t and now_s >= STATE_CACHE.arp_t and now_s - STATE_CACHE.arp_t < keep_s and STATE_CACHE.arp_ip == ip then
      mac = STATE_CACHE.arp_mac or nil
    else
      mac = validmac(mac_of(ip))
      STATE_CACHE.arp_t, STATE_CACHE.arp_ip, STATE_CACHE.arp_mac = now_s, ip, mac or false
    end
  end
  local s
  if src_st and src_st.ino and src_st.size and STATE_CACHE.r_body and STATE_CACHE.r_path == src_path
     and STATE_CACHE.r_mt == src_st.mtime and STATE_CACHE.r_sz == src_st.size and STATE_CACHE.r_ino == src_st.ino
     and STATE_CACHE.r_ip == ip and STATE_CACHE.r_mac == mac then
    s = STATE_CACHE.r_body
  else
    s = readf(src_path)
    if not s and src_path == SLIM_PATH then
      src_path, src_st = STATE_PATH, st
      s = readf(STATE_PATH)
    end
    if not s then return res("503 Service Unavailable", { error = "collector not running" }) end
    if ip then
      local yj = mac and ('{"ip":"' .. ip .. '","mac":"' .. mac .. '"}') or ('{"ip":"' .. ip .. '"}')
      s = with_you_raw(s, yj)
    end
    if src_st and src_st.ino and src_st.size and #s <= state_cache_cap() then
      STATE_CACHE.r_path, STATE_CACHE.r_mt, STATE_CACHE.r_sz, STATE_CACHE.r_ino = src_path, src_st.mtime, src_st.size, src_st.ino
      STATE_CACHE.r_ip, STATE_CACHE.r_mac, STATE_CACHE.r_body = ip, mac, s
    else
      STATE_CACHE.r_body = nil
    end
  end
  local hdrs = {}
  if etag then hdrs.ETag = etag end
  if served_stale then hdrs["X-Lookout-Stale"] = "1" end
  if evrev then hdrs["X-Lookout-Ev"] = evrev end
  if OPT.stream then hdrs["X-Lookout-Push"] = "1" end
  return { status = "200 OK", json = s, headers = hdrs }
end

-- op=events: each tick's delta as a server-sent event, for a page that already holds the
-- document (it checks every delta's "from" against what it holds, and asks op=state again when
-- they differ). "resync": this tick has no delta, ask op=state. Only where the server can hold a
-- stream open without a process of its own (httpd.lua's daemon); anywhere else 404, and the page
-- keeps asking op=state. The stream ends after STREAM_S; the browser opens the next one.
-- emit(text) -> false once the client is gone; pause(seconds) -> false likewise.
-- Every look at the file wakes this process, and a wake costs more than the look. The collector
-- sleeps a whole tick after it writes, so after a document nothing is looked for until the next
-- one can be there (the tick, in the file times' whole seconds: never longer than the real one),
-- then every STREAM_LOOK_S (every second once it is overdue). A tick is found at most one look
-- late, and usually with one wake or two.
local STREAM_S, STREAM_BEAT_S, STREAM_LOOK_S = 600, 15, 0.25
local function events(req)
  if not OPT.stream then return res("404 Not Found", { error = "push" }) end
  return { status = "200 OK", stream = function(emit, pause)
    local seen_mt, seen_sz, sent_to
    local gap, last_gap = 2, 2   -- seconds between documents
    local started, touched, beat = sys.mono(), 0, sys.mono()
    local changed = started
    if not emit("retry: 2000\n\n") then return end
    -- since=<id>: what the page holds as it opens the stream. A tick between its last request
    -- and now is sent at once, so the stream never starts one tick behind.
    local first = sys.stat(STATE_PATH)
    if first then
      seen_mt, seen_sz = first.mtime, first.size
      local since = req.q("since")
      if since then
        local d = delta_for(first)
        if d and d.to == since then
          sent_to = d.to
        elseif d and d.from == since then
          if not emit("event: delta\ndata: " .. d.body .. "\n\n") then return end
          sent_to = d.to
        elseif not emit("event: resync\ndata: {}\n\n") then
          return
        end
      end
    end
    while true do
      local m = sys.mono()
      if m - started >= STREAM_S then return end
      -- a stream keeps the collector at its live pace, as asking op=state does
      if m - touched >= 10 or m < touched then sys.touch(VIEWER_PATH); touched = m end
      local st = sys.stat(STATE_PATH)
      -- (a collector that has stopped, or is slow: no need to look four times a second)
      local rest = (m - changed > gap + 2) and 1 or STREAM_LOOK_S
      if st and (st.mtime ~= seen_mt or st.size ~= seen_sz) then
        local d = delta_for(st)
        if not d then
          -- the delta is written right after the document
          if pause(0.05) == false then return end
          st = sys.stat(STATE_PATH) or st
          d = delta_for(st)
        end
        -- (file times are whole seconds: ticks 2.1 s apart read as 2, 2, ... and now and then 3.
        -- The shorter of the last two is the tick.)
        local since = seen_mt and st.mtime - seen_mt or 0
        if since >= 1 and since <= 5 then gap = since < last_gap and since or last_gap; last_gap = since end
        rest = gap
        changed = m
        seen_mt, seen_sz = st.mtime, st.size
        local ok
        if d and d.to ~= sent_to then
          ok = emit("event: delta\ndata: " .. d.body .. "\n\n")
          sent_to = d.to
        else
          ok = emit("event: resync\ndata: {}\n\n")
        end
        if not ok then return end
        beat = m
      elseif m - beat >= STREAM_BEAT_S then
        if not emit(": beat\n\n") then return end
        beat = m
      end
      if pause(rest) == false then return end
    end
  end }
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
  local st = sys.stat(DOCTOR_PATH)
  local rev = rev_of(st)
  if rev_match(req, rev) then return unchanged(rev) end
  local s = readf(DOCTOR_PATH)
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
  -- The built-in server can keep this handler across collector reloads.
  local current = MODE == "module" and sys.loadjson(RUN .. "/config.json", cfg) or cfg
  if current.performance == false then return res("200 OK", { v = 1, disabled = true }) end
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
  events = { method = "GET", why = "GET", run = events },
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
local SETTINGS
local UCI_PATH = "/etc/config/lookout"
local CONF_PATH = BASE:gsub("/+$", "") .. "/lookout.conf"
local SETUP_CACHE = {}
local function setup_is_complete()
  -- until setup is complete the dashboard has nothing to show (the collector records nothing):
  -- app.js sends the browser to setup.html. Read from the settings file itself: the quick config
  -- (run_dir/config.json) is the collector's last copy and can be older than `lookout setup --reset`.
  local ust = sys.stat(UCI_PATH)
  local fst = sys.stat(CONF_PATH)
  local umt, usz, uino = ust and ust.mtime or -1, ust and ust.size or -1, ust and ust.ino or -1
  local fmt, fsz, fino = fst and fst.mtime or -1, fst and fst.size or -1, fst and fst.ino or -1
  if SETUP_CACHE.ok ~= nil
     and SETUP_CACHE.umt == umt and SETUP_CACHE.usz == usz and SETUP_CACHE.uino == uino
     and SETUP_CACHE.fmt == fmt and SETUP_CACHE.fsz == fsz and SETUP_CACHE.fino == fino then
    return SETUP_CACHE.ok
  end
  if not SETTINGS then SETTINGS = require "lookout.settings" end
  local ok = SETTINGS.setup_state(SETTINGS.load(BASE)) == "complete"
  SETUP_CACHE.umt, SETUP_CACHE.usz, SETUP_CACHE.uino = umt, usz, uino
  SETUP_CACHE.fmt, SETUP_CACHE.fsz, SETUP_CACHE.fino = fmt, fsz, fino
  SETUP_CACHE.ok = ok
  return ok
end

local function check_auth(req)
  if not setup_is_complete() then return res("403 Forbidden", { error = "setup" }) end
  local key, cached = thekey()
  local ck = req.cookie("lookout_key")
  local old = not ck and req.cookie("nd_key")   -- rename-shim: accepted for one release
  ck = ck or old
  if not EDGE.same(ck, key) then
    if cached and ck and ck ~= "" then
      key = thekey(true)
      if EDGE.same(ck, key) then return nil, old and key or nil end
    end
    if ck and ck ~= "" then nap(1) end   -- a wrong key: slow down guessing
    return res("401 Unauthorized", { error = "key" })
  end
  return nil, old and key or nil
end

local function signed_in(req, fn)
  local err, old_key = check_auth(req)
  if err then return err end
  local r = fn()
  -- rename-shim (one release): nd_key, or an old cookie the page set itself, becomes the HttpOnly one
  if old_key then r.cookies = r.cookies or {}; r.cookies[#r.cookies + 1] = key_cookie(req, old_key, 31536000) end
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
  local old_key
  if not (o and (o.auth == "open" or o.auth == "bearer")) then
    local err
    err, old_key = check_auth(req)
    if err then return err end
  end
  local r
  if not o then r = res("400 Bad Request", { error = "op" })
  elseif o.method and req.method ~= o.method then r = res("405 Method Not Allowed", { error = o.why or "POST required" })
  elseif o.action then r = res(D.dispatch(o.action, o.args and o.args(req) or req.body))
  else r = o.run(req) end
  -- rename-shim (one release): nd_key, or an old cookie the page set itself, becomes the HttpOnly one
  if old_key then r.cookies = r.cookies or {}; r.cookies[#r.cookies + 1] = key_cookie(req, old_key, 31536000) end
  return r
end
function ROUTES.setup(req)
  if FEEDER then return feeder_only(req) end
  return require("lookout.setup_api").handle(req, { cfg = cfg, base = BASE, key = thekey(true), keyfile = keyfile, commands = D })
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

if MODE == "module" then return function(req) return EDGE.serve(req, ROUTES) end, { run = RUN, data = DATA } end
EDGE.cgi(ROUTES)
