-- packaging/openwrt/lookout/files/api-cgi (www/api/x under uhttpd: the generic tarball): its short
-- way for GET op=state answers without loading api.lua. It must answer exactly what api.lua
-- would, for exactly the callers api.lua would answer; everyone else gets api.lua itself.
local T = ...
local sys = require "lookout.sys"
local live = require "lookout.live_state"
local json = sys.json
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local CONF = "config lookout 'main'\n\toption profile 'generic'\n\toption run_dir '%s/run'\n\toption data_dir '%s/data'\n\nconfig setup 'setup'\n\toption state '%s'\n"
-- a bundle with www/api/x in it. stub: api.lua is replaced by one line that says it ran, so a
-- request the short way did not answer shows as "599".
local function bundle(stub)
  local d = T.tmpdir()
  os.execute("for f in " .. q(T.ROOT .. "/router") .. "/*; do ln -s \"$f\" " .. q(d) .. "/; done; rm " .. q(d .. "/www") .. "; mkdir -p " .. q(d .. "/www/api") .. " " .. q(d .. "/run") .. " " .. q(d .. "/data"))
  os.execute("cp " .. q(T.ROOT .. "/packaging/openwrt/lookout/files/api-cgi") .. " " .. q(d .. "/www/api/x"))
  if stub then
    os.execute("rm " .. q(d .. "/api.lua"))
    T.writef(d .. "/api.lua", 'io.write("Status: 599 api.lua\\r\\n\\r\\n")\n')
  end
  T.writef(d .. "/lookout.conf", CONF:format(d, d, "complete"))
  T.writef(d .. "/data/key", "k3y\n")
  T.writef(d .. "/run/config.json", json.stringify({ run_dir = d .. "/run", data_dir = d .. "/data", base = d, setup_state = "complete" }))
  return d
end
-- two ticks of a document with events: state.json, state-slim.json, state.ev, state-delta.json
local function ticks(d)
  local cache = {}
  local s = { schema = 2, ts = 1000, router = { uptime_s = 500 }, devices = { { mac = "02:00:5e:00:00:01", rx = 1 } },
              events = { { 999, "router", "boot", "started" } }, pad = ("p"):rep(2000) }
  live.write(cache, d .. "/run", s, 0, 1)
  s.ts, s.router.uptime_s, s.devices[1].rx = 1002, 502, 2
  live.write(cache, d .. "/run", s, 0, 1)
  return "1000-500", "1002-502", (T.readf(d .. "/run/state.ev") or ""):gsub("%s+$", "")
end
-- one CGI request -> status, headers (lower-case names), body
local function ask(d, query, cookie, env)
  local cmd = "env -i PATH=$PATH REQUEST_METHOD=GET SCRIPT_NAME=/api/x REMOTE_ADDR=192.168.77.5 QUERY_STRING=" .. q(query or "")
    .. (cookie and (" HTTP_COOKIE=" .. q(cookie)) or "") .. " " .. (env or "") .. " lua " .. q(d .. "/www/api/x") .. " 2>&1"
  local out = T.sh(cmd)
  local head, body = out:match("^(.-)\r\n\r\n(.*)$")
  local h = {}
  for k, v in (head or ""):gmatch("([%w%-]+): ([^\r\n]*)") do h[k:lower()] = v end
  return h.status or out:sub(1, 80), h, body or ""
end
local KEY = "lookout_key=k3y"

T.test("api-cgi: the short way answers a signed-in viewer's op=state itself, and nobody else", function()
  local d = bundle(true)
  local from, to = ticks(d)
  local st, h, body = ask(d, "op=state", KEY)
  T.eq(st, "200 OK"); T.match(body, '^{"you":{"ip":"192%.168%.77%.5"},'); T.match(body, '"ts":1002')
  T.eq(h["x-frame-options"], "DENY"); T.eq(h["x-content-type-options"], "nosniff"); T.eq(h["cache-control"], "no-store")
  T.eq((ask(d, "", "other=1; lookout_key=k3y; x=y")), "200 OK", "no query is op=state; the cookie among others")
  T.eq((ask(d, "op=state&since=" .. from, KEY)), "200 OK")
  -- everything else is api.lua's to answer (599 here: the stub)
  T.eq((ask(d, "op=state", "lookout_key=k3yy")), "599 api.lua", "a wrong key")
  T.eq((ask(d, "op=state", "lookout_key=k3")), "599 api.lua", "a shorter one")
  T.eq((ask(d, "op=state", nil)), "599 api.lua", "no cookie")
  T.eq((ask(d, "op=state", "xlookout_key=k3y")), "599 api.lua", "another cookie's name")
  T.eq((ask(d, "op=doctor", KEY)), "599 api.lua", "another op")
  T.eq((ask(d, "op=state&v=1", KEY)), "599 api.lua", "the schema 1 document")
  T.eq((ask(d, "op=state", KEY, "REQUEST_METHOD=POST")), "599 api.lua", "a POST")
  T.eq((ask(d, "op=state", KEY, "REMOTE_ADDR=fd00::5")), "599 api.lua", "an IPv6 viewer")
  T.eq((ask(d, "op=state", KEY, "LOOKOUT_API_SLOW=1")), "599 api.lua", "switched off")
  -- setup not complete: api.lua answers 403 setup, whatever the key
  T.writef(d .. "/lookout.conf", CONF:format(d, d, "new"))
  T.eq((ask(d, "op=state", KEY)), "599 api.lua", "setup is not complete")
  T.writef(d .. "/lookout.conf", CONF:format(d, d, "complete"):gsub("config setup 'setup'\n\toption state 'complete'\n", ""))
  T.eq((ask(d, "op=state", KEY)), "200 OK", "no setup section: an install from before setup")
  T.writef(d .. "/lookout.conf", CONF:format(d, d, "complete"))
  -- the collector's copy of the settings decides the rest, as in api.lua
  local function cfg(o)
    local c = { run_dir = d .. "/run", data_dir = d .. "/data", base = d, setup_state = "complete" }
    for k, v in pairs(o) do c[k] = v end
    T.writef(d .. "/run/config.json", json.stringify(c))
  end
  cfg({ role = "feeder" });                    T.eq((ask(d, "op=state", KEY)), "599 api.lua", "an access point that only feeds its main router")
  cfg({ setup_state = "in_progress" });        T.eq((ask(d, "op=state", KEY)), "599 api.lua")
  cfg({ base = "/somewhere/else" });           T.eq((ask(d, "op=state", KEY)), "599 api.lua", "another install's copy")
  cfg({ run_dir = d .. "/run2" });             T.eq((ask(d, "op=state", KEY)), "599 api.lua", "not this run directory's")
  os.remove(d .. "/run/config.json");          T.eq((ask(d, "op=state", KEY)), "599 api.lua", "the collector has not started yet")
  -- the key file the settings name, not an old key left at the default place
  os.execute("mkdir -p " .. q(d .. "/alt"))
  T.writef(d .. "/alt/key", "n3wkey\n")
  cfg({ key_file = d .. "/alt/key" })
  T.eq((ask(d, "op=state", KEY)), "599 api.lua", "the old key, still in data/key, opens nothing")
  T.eq((ask(d, "op=state", "lookout_key=n3wkey")), "200 OK")
  os.remove(d .. "/alt/key")
  T.eq((ask(d, "op=state", KEY)), "200 OK", "the named file is gone: data/key, as lib/lookout/config.lua key_path says")
  T.eq(to, "1002-502")
  os.execute("rm -rf " .. q(d))
end)

T.test("api-cgi: the short way and api.lua give the same answer", function()
  local d = bundle(false)
  local from, to, ev = ticks(d)
  T.ok(ev ~= "", "the events revision")
  local st0, h0 = ask(d, "op=state", KEY)
  T.eq(st0, "200 OK")
  local etag = h0.etag
  T.ok(etag, "a tag")
  local rev = etag:gsub('"', "")
  local cases = {
    { "op=state", "200 OK" }, { "", "200 OK" },
    { "op=state&rev=" .. rev, "204 No Content" },
    { "op=state&ev=" .. ev, "200 OK" },                              -- the document without events
    { "op=state&since=" .. from, "200 OK" },                         -- the delta
    { "op=state&since=" .. to, "204 No Content" },
    { "op=state&since=7-7", "200 OK" },                              -- another document: the whole one
    { "op=state&since=" .. from .. "&ev=" .. ev, "200 OK" },
    { "op=state&since=7-7&ev=" .. ev, "200 OK" },
    { "op=state&fast=1", "200 OK" },
  }
  for _, c in ipairs(cases) do
    local fs_, fh, fb = ask(d, c[1], KEY)
    local ss, sh, sb = ask(d, c[1], KEY, "LOOKOUT_API_SLOW=1")
    T.eq(fs_, c[2], c[1]); T.eq(ss, c[2], c[1] .. " (api.lua)")
    T.eq(fb, sb, c[1] .. ": body")
    for _, name in ipairs({ "etag", "x-lookout-delta", "x-lookout-ev", "x-lookout-stale", "content-type", "content-encoding",
                            "x-frame-options", "x-content-type-options", "referrer-policy", "cache-control" }) do
      T.eq(fh[name], sh[name], c[1] .. ": " .. name)
    end
  end
  local _, dh, db = ask(d, "op=state&since=" .. from, KEY)
  T.eq(dh["x-lookout-delta"], "1"); T.eq(dh.etag, etag, "the delta carries the tag of the document it leads to")
  local delta = json.parse(db)
  T.eq(delta.from, from); T.eq(delta.to, to); T.eq(delta.lists.devices.set["02:00:5e:00:00:01"].rx, 2)
  local _, _, slim = ask(d, "op=state&ev=" .. ev, KEY)
  T.eq(json.parse(slim).events, nil); T.eq(json.parse(slim).ts, 1002)
  -- a delta that belongs to an earlier document is not offered
  os.execute("touch -d @" .. (os.time() - 30) .. " " .. q(d .. "/run/state-delta.json") .. " 2>/dev/null || touch -t 200001010000 " .. q(d .. "/run/state-delta.json"))
  for _, env in ipairs({ "", "LOOKOUT_API_SLOW=1" }) do
    local st, h, body = ask(d, "op=state&since=" .. from, KEY, env)
    T.eq(st, "200 OK"); T.eq(h["x-lookout-delta"], nil, "an old delta file (" .. env .. ")"); T.eq(json.parse(body).ts, 1002)
  end
  os.execute("rm -rf " .. q(d))
end)
