-- api.lua as httpd.lua runs it: config from lookout.conf / run_dir/config.json, the key
-- cookie under the new name, and the old nd_key cookie accepted once and replaced (rename-shim).
local T = ...

local function api(env, state, files, body, old, extra)
  local tmp = T.tmpdir()
  local base, run = tmp .. "/base", tmp .. "/run"
  os.execute("mkdir -p " .. base .. "/data " .. run)
  T.writef(base .. "/lookout.conf", "config lookout 'main'\n\toption profile 'airtel-aot5222zy'\n\toption run_dir '" .. run .. "'\n" .. (extra or ""))
  T.writef(base .. "/data/key", "k3y\n")
  T.writef(run .. "/state.json", state or '{"v":1,"devices":[]}')
  for k, v in pairs(files or {}) do T.writef(run .. "/" .. k, v) end
  for _, k in ipairs(old or {}) do os.execute("touch -t 200001010000 " .. run .. "/" .. k) end   -- written long ago
  local e = { "LOOKOUT_BASE=" .. base, "REQUEST_METHOD=GET" }
  for k, v in pairs(env) do e[#e + 1] = k .. "='" .. v .. "'" end
  T.writef(tmp .. "/body", body or "")
  local out = T.sh("env -i PATH=$PATH " .. table.concat(e, " ") .. " lua " .. T.ROOT .. "/router/api.lua < " .. tmp .. "/body 2>&1")
  local viewer = T.readf(run .. "/viewer") ~= nil
  local want = T.readf(run .. "/channels.want") ~= nil
  local pwant = T.readf(run .. "/perf.want") ~= nil
  os.execute("rm -rf " .. tmp)
  return out, viewer, want, pwant
end

T.test("api: lookout_key cookie opens the state", function()
  local out, viewer = api({ QUERY_STRING = "op=state", HTTP_COOKIE = "lookout_key=k3y" })
  T.match(out, "^Status: 200 OK")
  T.match(out, '{"v":1,"devices":%[%]}$')
  T.ok(not out:find("Set-Cookie", 1, true), "no cookie change")
  T.ok(viewer, "viewer file touched in the run dir from lookout.conf")
end)

T.test("api: old nd_key cookie still works and is swapped for lookout_key", function()
  local out = api({ QUERY_STRING = "op=state", HTTP_COOKIE = "theme=x; nd_key=k3y" })
  T.match(out, "^Status: 200 OK")
  T.match(out, "Set%-Cookie: lookout_key=k3y; Path=/; Max%-Age=31536000; HttpOnly; SameSite=Strict\r\n")
end)

T.test("api: wrong or missing key is refused", function()
  T.match(api({ QUERY_STRING = "op=state", HTTP_COOKIE = "lookout_key=nope" }), "^Status: 401")
  T.match(api({ QUERY_STRING = "op=state" }), "^Status: 401")
  T.match(api({ QUERY_STRING = "op=state", HTTP_COOKIE = "xnd_key=k3y" }), "^Status: 401")
end)

-- schema v2 (phase 3): op=state serves the collector's v2 document with "you" as an object;
-- op=state&v=1 serves the v1 document built from it (lib/lookout/v1.lua), for one release.
local V2 = T.ROOT .. "/tests/golden/airtel-v2/oneshot/stdout.json"
local V1 = T.ROOT .. "/tests/golden/airtel/oneshot/stdout.json"

T.test("api: op=state serves v2 with you = { ip }", function()
  local v2 = T.readf(V2)
  local out = api({ QUERY_STRING = "op=state", HTTP_COOKIE = "lookout_key=k3y", REMOTE_ADDR = "192.0.2.9" }, v2)
  T.match(out, "^Status: 200 OK")
  local body = out:match("\r\n\r\n(.*)$")
  T.eq(body, '{"you":{"ip":"192.0.2.9"},' .. v2:sub(2))
end)

T.test("api: op=state&v=1 serves the v1 document built from v2, byte-identical to golden v1", function()
  local out = api({ QUERY_STRING = "op=state&v=1", HTTP_COOKIE = "lookout_key=k3y" }, T.readf(V2))
  T.match(out, "^Status: 200 OK")
  T.eq(out:match("\r\n\r\n(.*)$"), T.readf(V1))
  out = api({ QUERY_STRING = "op=state&v=1", HTTP_COOKIE = "lookout_key=k3y", REMOTE_ADDR = "192.0.2.9" }, T.readf(V2))
  T.eq(out:match("\r\n\r\n(.*)$"), '{"you":"192.0.2.9",' .. T.readf(V1):sub(2))
  -- a v1 file from an older collector passes through unchanged
  out = api({ QUERY_STRING = "op=state&v=1", HTTP_COOKIE = "lookout_key=k3y" }, '{"v":1,"devices":[]}')
  T.match(out, '{"v":1,"devices":%[%]}$')
end)

T.test("api: op=channels serves channels.json and asks the collector to keep it fresh", function()
  local doc = '{"v":1,"t":1,"radios":[],"radar_week":[]}'
  local out, viewer, want = api({ QUERY_STRING = "op=channels", HTTP_COOKIE = "lookout_key=k3y" }, nil, { ["channels.json"] = doc })
  T.match(out, "^Status: 200 OK")
  T.ok(out:find(doc, 1, true), "the collector's document as it is")
  T.ok(viewer and want, "viewer and channels.want touched")
  T.match(api({ QUERY_STRING = "op=channels" }), "^Status: 401")
end)

T.test("api: op=perf serves perf.json and asks the collector to keep it fresh; pending before the first one", function()
  local doc = '{"v":1,"t":1,"groups":[]}'
  local out, viewer, _, pwant = api({ QUERY_STRING = "op=perf", HTTP_COOKIE = "lookout_key=k3y" }, nil, { ["perf.json"] = doc })
  T.match(out, "^Status: 200 OK")
  T.ok(viewer and pwant, "viewer and perf.want touched")
  T.ok(out:find(doc, 1, true), "the collector's document as it is")
  T.match(api({ QUERY_STRING = "op=perf", HTTP_COOKIE = "lookout_key=k3y" }), '{"pending":true,"v":1}$')
  T.match(api({ QUERY_STRING = "op=perf" }), "^Status: 401")
  -- a file from long ago (the collector stopped): pending, not hours-old numbers
  T.match(api({ QUERY_STRING = "op=perf", HTTP_COOKIE = "lookout_key=k3y" }, nil, { ["perf.json"] = doc }, nil, { "perf.json" }), '{"pending":true,"v":1}$')
end)

T.test("api: disabled performance ignores an old reading and never requests a scan", function()
  local out, viewer, _, want = api({ QUERY_STRING = "op=perf", HTTP_COOKIE = "lookout_key=k3y" }, nil,
    { ["perf.json"] = '{"v":1,"t":123}' }, nil, nil, "config features 'features'\n\toption performance '0'\n")
  T.match(out, "^Status: 200 OK")
  T.match(out, '"disabled":true')
  T.ok(not viewer and not want, "neither viewer nor perf.want touched")
end)

T.test("api: op=doctor serves doctor.json, 404 before the first run", function()
  T.match(api({ QUERY_STRING = "op=doctor", HTTP_COOKIE = "lookout_key=k3y" }), "^Status: 404")
  local out = api({ QUERY_STRING = "op=doctor", HTTP_COOKIE = "lookout_key=k3y" }, nil, { ["doctor.json"] = '{"v":1,"checks":[]}' })
  T.match(out, '^Status: 200 OK.*{"v":1,"checks":%[%]}$')
end)

-- op=features (Settings switch for per-device site lists): authenticated POST, a boolean,
-- written to the lookout config (here lookout.conf: the test image has no /etc/config/lookout),
-- and the collector told to reload.
local function features(body, opts)
  opts = opts or {}
  local tmp = T.tmpdir()
  local base, run = tmp .. "/base", tmp .. "/run"
  os.execute("mkdir -p " .. base .. "/data " .. run)
  local conf = "config lookout 'main'\n\toption profile 'airtel-aot5222zy'\n\toption run_dir '" .. run .. "'\n"
  T.writef(base .. "/lookout.conf", conf .. (opts.extra or ""))
  T.writef(base .. "/data/key", "k3y\n")
  local e = { "LOOKOUT_BASE=" .. base, "REQUEST_METHOD=" .. (opts.method or "POST"), "QUERY_STRING=op=features",
              "HTTP_COOKIE=lookout_key=" .. (opts.key or "k3y"), "CONTENT_LENGTH=" .. #body }
  if not opts.noheader then e[#e + 1] = "HTTP_X_LOOKOUT=1" end
  T.writef(tmp .. "/body", body)
  local out = T.sh("env -i PATH=$PATH " .. table.concat(e, " ") .. " lua " .. T.ROOT .. "/router/api.lua < " .. tmp .. "/body 2>&1")
  local res = { out = out, conf = T.readf(base .. "/lookout.conf"), reload = T.readf(run .. "/reload") ~= nil }
  local CONFIG = require "lookout.config"
  res.read = CONFIG.read_features(base).per_device_domains
  os.execute("rm -rf " .. tmp)
  return res
end

T.test("api: op=features stores per_device_domains and asks the collector to reload", function()
  local r = features('{"per_device_domains":true}')
  T.match(r.out, "^Status: 200 OK")
  T.match(r.out, '"per_device_domains":true')
  T.eq(r.read, true); T.eq(r.reload, true)
  T.match(r.conf, "^config lookout 'main'\n\toption profile 'airtel%-aot5222zy'\n")   -- the rest of the file is kept
  T.match(r.conf, "\nconfig features 'features'\n\toption per_device_domains '1'\n$")
  -- switching it off rewrites the same option, wherever the section is
  r = features('{"per_device_domains":false}', { extra = "\nconfig features 'features'\n\toption per_device_domains '1'\n\nconfig network 'n'\n\toption isp_name 'X'\n" })
  T.match(r.out, "^Status: 200 OK")
  T.eq(r.read, false)
  local _, n = r.conf:gsub("per_device_domains", "")
  T.eq(n, 1, "one option, replaced in place")
  T.match(r.conf, "config features 'features'\n\toption per_device_domains '0'\n\nconfig network 'n'\n\toption isp_name 'X'\n")
end)

T.test("api: performance can be disabled and enabled without changing site lists", function()
  for _, on in ipairs({ false, true }) do
    local r = features('{"performance":' .. tostring(on) .. '}', {
      extra = "config features 'features'\n\toption per_device_domains '1'\n" })
    T.match(r.out, "^Status: 200 OK")
    T.match(r.conf, "option performance '" .. (on and "1" or "0") .. "'")
    T.eq(r.read, true)
    T.ok(r.reload, "reload requested")
  end
end)

T.test("api: op=features validates and needs the key and POST", function()
  local function refused(body, opts, status, why)
    local r = features(body, opts)
    T.match(r.out, "^Status: " .. status)
    if why then T.match(r.out, why) end
    T.eq(r.reload, false, "no reload on " .. body)
    T.ok(not r.conf:find("features", 1, true), "config untouched on " .. body)
  end
  refused('{"per_device_domains":"yes"}', nil, "400", "must be a boolean")
  refused('{"per_device_domains":1}', nil, "400", "must be a boolean")
  refused('{"performance":"false"}', nil, "400", "must be a boolean")
  refused('{"sites":true}', nil, "400", "unknown feature")
  refused('{}', nil, "400", "no feature")
  refused('{"per_device_domains":true}', { key = "nope" }, "401")
  refused('{"per_device_domains":true}', { method = "GET" }, "405")
end)

------------------------------------------------------------------ sign-in (plan 10)
-- POST op=<op> with a JSON body; files = { [path under run] = { data, age_s } }
local function post(op, body, opts)
  opts = opts or {}
  local tmp = T.tmpdir()
  local base, run = tmp .. "/base", tmp .. "/run"
  os.execute("mkdir -p " .. base .. "/data " .. run .. "/handoff")
  T.writef(base .. "/lookout.conf", "config lookout 'main'\n\toption profile 'generic'\n\toption run_dir '" .. run .. "'\n")
  if opts.key ~= false then T.writef(base .. "/data/key", "k3y\n") end
  for k, v in pairs(opts.files or {}) do
    T.writef(run .. "/" .. k, v[1])
    if v[2] then os.execute("touch -d @" .. (os.time() - v[2]) .. " " .. run .. "/" .. k) end
  end
  local e = { "LOOKOUT_BASE=" .. base, "REQUEST_METHOD=" .. (opts.method or "POST"), "QUERY_STRING=op=" .. op, "CONTENT_LENGTH=" .. #body }
  if not opts.noheader then e[#e + 1] = "HTTP_X_LOOKOUT=1" end
  if opts.cookie then e[#e + 1] = "HTTP_COOKIE='" .. opts.cookie .. "'" end
  if opts.proto then e[#e + 1] = "HTTP_X_FORWARDED_PROTO=" .. opts.proto end
  if opts.ctype then e[#e + 1] = "CONTENT_TYPE='" .. opts.ctype .. "'" end
  if opts.origin then e[#e + 1] = "HTTP_ORIGIN='" .. opts.origin .. "'" end
  T.writef(tmp .. "/body", body)
  local t0 = os.time()
  local out = T.sh("env -i PATH=$PATH " .. table.concat(e, " ") .. " lua " .. T.ROOT .. "/router/api.lua < " .. tmp .. "/body 2>&1")
  local left = T.sh("ls " .. run .. "/handoff")
  os.execute("rm -rf " .. tmp)
  return out, os.time() - t0, left
end
local HC = "Set%-Cookie: lookout_key=k3y; Path=/; Max%-Age=31536000; HttpOnly; SameSite=Strict\r\n"

T.test("api: login sets an HttpOnly, SameSite=Strict cookie; a wrong key waits and fails", function()
  local out = post("login", '{"key":"k3y"}')
  T.match(out, "^Status: 200 OK"); T.match(out, HC)
  T.match(post("login", '{"key":" k3y\\n"}'), HC, "surrounding space ignored")
  T.match(post("login", '{"key":"k3y"}', { proto = "https" }), "SameSite=Strict; Secure\r\n", "Secure behind an HTTPS tunnel")
  T.match(post("login", '{"key":"k3y"}', { origin = "https://dash.example.com" }), "SameSite=Strict; Secure\r\n", "Secure when the page is https (uhttpd passes Origin)")
  T.match(post("login", '{"key":"k3y"}', { origin = "http://192.168.1.1:8080" }), HC, "not Secure on plain http")
  local bad, took = post("login", '{"key":"k3x"}')
  T.match(bad, "^Status: 401"); T.ok(not bad:find("Set-Cookie", 1, true), "no cookie"); T.ok(took >= 1, "delay after a failure")
  T.match(post("login", '{"key":"k3"}'), "^Status: 401", "a prefix is not the key")
  T.match(post("login", '{"key":""}'), "^Status: 401")
  T.match(post("login", '{"key":"k3y"}', { key = false }), "^Status: 503", "no key file yet")
  T.match(post("login", '{"key":"k3y"}', { method = "GET" }), "^Status: 405")
end)

T.test("api: every POST needs X-Lookout: 1 or a JSON content type (both force a CORS preflight)", function()
  local out = post("login", '{"key":"k3y"}', { noheader = true })
  T.match(out, "^Status: 403"); T.ok(not out:find("Set-Cookie", 1, true))
  T.match(features('{"per_device_domains":true}', { noheader = true }).out, "^Status: 403")
  T.match(post("rename", '{"mac":"02:00:5e:00:00:01","name":"x"}', { noheader = true, cookie = "lookout_key=k3y" }), "^Status: 403")
  -- what a cross-site form can send: no preflight, so refused
  for _, ct in ipairs({ "text/plain", "application/x-www-form-urlencoded", "multipart/form-data; boundary=x" }) do
    T.match(post("login", '{"key":"k3y"}', { noheader = true, ctype = ct }), "^Status: 403", ct)
  end
  -- uhttpd drops X-Lookout from the CGI environment; the page's JSON content type carries the check there
  T.match(post("login", '{"key":"k3y"}', { noheader = true, ctype = "application/json" }), "^Status: 200 OK")
  T.match(post("login", '{"key":"k3y"}', { noheader = true, ctype = "Application/JSON; charset=utf-8" }), "^Status: 200 OK")
end)

T.test("api: logout clears the cookie", function()
  local out = post("logout", "{}", { cookie = "lookout_key=k3y" })
  T.match(out, "^Status: 200 OK")
  T.match(out, "Set%-Cookie: lookout_key=; Path=/; Max%-Age=0; HttpOnly; SameSite=Strict\r\n")
end)

T.test("api: a LuCI handoff code signs in once, within 60 s", function()
  local code = string.rep("ab", 16)
  local out, _, left = post("login", '{"handoff":"' .. code .. '"}', { files = { ["handoff/" .. code] = { "" } } })
  T.match(out, "^Status: 200 OK"); T.match(out, HC)
  T.eq(left, "", "used up")
  out, _, left = post("login", '{"handoff":"' .. code .. '"}', { files = { ["handoff/" .. code] = { "", 120 } } })
  T.match(out, "^Status: 401", "expired"); T.eq(left, "", "an expired code is removed too")
  T.match(post("login", '{"handoff":"' .. code .. '"}'), "^Status: 401", "unknown code")
  T.match(post("login", '{"handoff":"../../data/key"}'), "^Status: 401", "not a code")
end)

T.test("api: a wrong cookie waits before 401", function()
  local t0 = os.time()
  T.match(api({ QUERY_STRING = "op=state", HTTP_COOKIE = "lookout_key=guess" }), "^Status: 401")
  T.ok(os.time() - t0 >= 1, "delay")
end)

------------------------------------------------------------------ write actions, both paths
-- As root (tarball installs) api.lua runs an action itself; unprivileged (package install,
-- forced here with LOOKOUT_API_SPOOL=1) it only queues it for the collector (spool.lua) and
-- reads the outcome back. LOOKOUT_API_WAIT=0: answer 202 at once instead of waiting.
local spool = require "lookout.spool"
local function site()
  local tmp = T.tmpdir()
  local base, run = tmp .. "/base", tmp .. "/run"
  os.execute("mkdir -p " .. base .. "/data " .. run .. "/cmd")
  T.writef(base .. "/lookout.conf", "config lookout 'main'\n\toption profile 'generic'\n\toption run_dir '" .. run .. "'\n\toption data_dir '" .. base .. "/data'\n")
  T.writef(base .. "/data/key", "k3y\n")
  local S = { tmp = tmp, base = base, run = run, data = base .. "/data" }
  function S.call(op, body, env)
    local e = { "LOOKOUT_BASE=" .. base, "REQUEST_METHOD=" .. (body and "POST" or "GET"), "QUERY_STRING='op=" .. op .. "'",
                "HTTP_COOKIE=lookout_key=k3y", "CONTENT_TYPE=application/json", "CONTENT_LENGTH=" .. #(body or "") }
    for k, v in pairs(env or {}) do e[#e + 1] = k .. "=" .. v end
    T.writef(tmp .. "/body", body or "")
    local out = T.sh("env -i PATH=$PATH " .. table.concat(e, " ") .. " lua " .. T.ROOT .. "/router/api.lua < " .. tmp .. "/body 2>&1")
    return out, out:match("^Status: (%d+)"), out:match("\r\n\r\n(.*)$")
  end
  function S.spooled(op, body) return S.call(op, body, { LOOKOUT_API_SPOOL = 1, LOOKOUT_API_WAIT = 0 }) end
  function S.pending() return #T.sh("ls " .. run .. "/cmd"):gsub("%s+$", "") > 0 and select(2, T.sh("ls " .. run .. "/cmd"):gsub("%S+", "")) or 0 end
  function S.collector()   -- what lookoutd does each cycle
    local cfg = require("lookout.config").load({ base = base })
    return spool.process(run, require("lookout.commands").handlers({ cfg = cfg, base = base, data = S.data, run = run,
      report = function() return {} end, probes = function() return {} end }))
  end
  return S
end

T.test("api: distinguish missing history, unreadable history and failed room writes", function()
  local S = site()
  local day = "day&date=2026-12-12"
  T.match(S.call(day), "^Status: 404")
  T.match(S.call("ins"), "^Status: 404")
  os.execute("mkdir -p " .. S.data .. "/days/2026-12-12.json " .. S.data .. "/ins.json " .. S.data .. "/wifi.json.tmp " .. S.data .. "/names.json.tmp " .. S.data .. "/blocked.json.tmp")
  T.match(S.call(day), '"storage_read"')
  T.match(S.call("ins"), '"storage_read"')
  T.match(S.call("wifi_save", '{"room":"Hall","only":true}'), '"storage_write"')
  T.match(S.call("rename", '{"mac":"02:00:5e:00:00:01","name":"TV"}'), '"storage_write"')
  T.match(S.call("block", '{"mac":"02:00:5e:00:00:01"}'), '"storage_write"')
  T.match(S.call("unblock", '{"mac":"02:00:5e:00:00:01"}'), '"storage_write"')
  T.writef(S.data .. "/wifi.json", "broken")
  T.writef(S.data .. "/names.json", "broken")
  T.writef(S.data .. "/blocked.json", "broken")
  T.match(S.call("wifi"), '"storage_read"')
  T.match(S.call("wifi_save", '{"room":"Hall","only":true}'), '"storage_read"')
  T.match(S.call("rename", '{"mac":"02:00:5e:00:00:01","name":"TV"}'), '"storage_read"')
  T.match(S.call("block", '{"mac":"02:00:5e:00:00:01"}'), '"storage_read"')
  T.match(S.call("unblock", '{"mac":"02:00:5e:00:00:01"}'), '"storage_read"')
  T.eq(T.readf(S.data .. "/wifi.json"), "broken", "never replace unreadable rooms with a new list")
  T.eq(T.readf(S.data .. "/names.json"), "broken", "never clobber unreadable names.json")
  T.eq(T.readf(S.data .. "/blocked.json"), "broken", "never clobber unreadable blocked.json")
  -- empty file is treated as empty object rather than permanent lockout
  os.execute("rmdir " .. S.data .. "/names.json.tmp")
  T.writef(S.data .. "/names.json", "")
  T.match(S.call("rename", '{"mac":"02:00:5e:00:00:01","name":"TV"}'), '"name":"TV"')
  -- exists_checked classifies missing vs unreadable directory without reading file contents
  local sys = require "lookout.sys"
  local ex1, w1 = sys.exists_checked(S.data .. "/no-such-hist.json")
  T.eq(ex1, false); T.eq(w1, "missing")
  local ex2, w2 = sys.exists_checked(S.data .. "/ins.json")
  T.eq(ex2, false); T.eq(w2, "unreadable")
  local ex3 = sys.exists_checked(S.data .. "/names.json")
  T.eq(ex3, true)
  -- A private write owns only the temporary file it created.
  local private = S.data .. "/secret"
  local tmp = private .. "." .. sys.getpid() .. ".tmp"
  os.execute("mkdir -p " .. tmp)
  T.ok(sys.writef_private(private, "x"))
  T.eq(sys.lstat(tmp).type, "dir")
  os.execute("rmdir " .. tmp)
  local other = private .. "." .. (sys.getpid() + 1) .. ".tmp"
  T.writef(other, "in flight")
  T.ok(sys.writef_private(private, "complete"))
  T.eq(sys.readf(other), "in flight")
  T.eq(sys.lstat(private).modestr, "rw-------")
  T.writef(tmp, "occupied")
  T.ok(sys.writef_private(private, "replacement"))
  T.eq(sys.readf(tmp), "occupied")
  T.eq(sys.readf(private), "replacement")
  T.eq(sys.lstat(private).modestr, "rw-------")
  -- setup_api.firstdata reports unreadable hist.json distinctly from waiting for first save
  local SA = require "lookout.setup_api"
  local fd1 = SA.firstdata({ run_dir = S.run, data_dir = S.data }, {}, nil, nil)
  T.match(fd1.history.value, "Waiting for the first history save")
  os.execute("mkdir -p " .. S.data .. "/hist.json")
  local fd2 = SA.firstdata({ run_dir = S.run, data_dir = S.data }, {}, nil, nil)
  T.eq(fd2.history.ok, false); T.match(fd2.history.value, "Cannot read")
  -- block rolls back blocked.json if firewall probe throws
  os.execute("rmdir " .. S.data .. "/blocked.json.tmp")
  T.writef(S.data .. "/blocked.json", "{}")
  local ACT = require "lookout.actions"
  local h = ACT.new({ cfg = { data_dir = S.data, run_dir = S.run }, base = S.tmp, data = S.data, run = S.run,
    probe = function(d)
      if d == "fw" then return { block = function() error("nft failed") end } end
      return { kick = function() end }
    end })
  local okb = pcall(h.block, { mac = "02:00:5e:00:00:01" })
  T.eq(okb, false)
  T.same(sys.loadjson(S.data .. "/blocked.json", nil), {}, "blocked.json rolled back after fw failure")
  os.execute("rm -rf " .. S.tmp)
end)

T.test("api: a device icon stays through a rename and clears separately through the spool", function()
  local S, json = site(), require("lookout.sys").json
  local mac, png = "02:00:5e:00:00:01", "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAZElEQVR4nO3PMQ0AIADAMCQhC_0YABEcDcmO_d2Ya5-fGxrQgAY0oAENaEADGtCABjSgAQ1oQAMa0IAGNKABDWhAAxrQgAY0oAENaEADGtCABjSgAQ1oQAMa0IAGNKABDWjAaxeV0NJLd7ddhAAAAABJRU5ErkJggg=="
  local function icons()
    local _, status, body = S.call("device_icons")
    T.eq(status, "200")
    return json.parse(body).icons
  end
  T.eq(select(2, S.call("device_icons", nil, { HTTP_COOKIE = "" })), "401")
  T.eq(select(2, S.call("rename", json.stringify({ mac = mac, name = "TV", icon = png }))), "200")
  T.same(icons(), { [mac] = png })
  S.call("rename", json.stringify({ mac = mac, name = "Screen" }))
  T.same(icons(), { [mac] = png })
  for _, bad in ipairs({ "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8_9hAAAAGUlEQVR4nGMwyPj0nxLMMGrAqAGjBgwXAwAdu4kfOp2sAAAAAABJRU5ErkJggg==", png .. "!!!!", png .. string.rep("a", 13312), true }) do
    T.eq(select(2, S.call("rename", json.stringify({ mac = mac, icon = bad }))), "400")
  end
  T.same(icons(), { [mac] = png })
  T.eq(select(2, S.spooled("rename", json.stringify({ mac = mac, name = "Screen", icon = "" }))), "202")
  S.collector()
  T.same(icons(), {})
  T.same(json.parse(T.readf(S.data .. "/names.json")), { [mac] = "Screen" })
  os.execute("rm -rf " .. S.tmp)
end)

T.test("api: write actions as root run in the request (tarball path)", function()
  local S = site()
  local _, st, body = S.call("rename", '{"mac":"02:00:5E:00:00:01","name":"TV <x>"}')
  T.eq(st, "200"); T.same(require("lookout.sys").json.parse(body), { ok = true, name = "TV x" })
  T.same(require("lookout.sys").loadjson(S.data .. "/names.json"), { ["02:00:5e:00:00:01"] = "TV x" })
  _, st = S.call("rename", '{"mac":"02:00:5E:00:00:01","name":"","device_type":"camera"}')
  T.eq(st, "200")
  T.same(require("lookout.sys").loadjson(S.data .. "/names.json"), { ["type:02:00:5e:00:00:01"] = "camera" })
  T.eq(S.pending(), 0, "nothing queued")
  _, st, body = S.call("wifi_save", '{"room":"Hall","only":true,"band":"5","sig":-50}')
  T.eq(st, "200"); T.match(body, '"n":"Hall"')
  _, st, body = S.call("features", '{"per_device_domains":true}')
  T.eq(st, "200"); T.match(body, '"per_device_domains":true')
  _, st, body = S.call("block", '{"mac":"02:00:5e:00:00; reboot"}')
  T.eq(st, "400"); T.match(body, '"mac"')
  os.execute("rm -rf " .. S.tmp)
end)

T.test("api: unprivileged, write actions go through the spool; op=result answers as the direct path", function()
  local S = site()
  local J = require("lookout.sys").json
  local _, st, body = S.spooled("rename", '{"mac":"02:00:5E:00:00:01","name":"TV","shell":"reboot"}')
  T.eq(st, "202"); local id = J.parse(body).queued; T.match(id, "^[%w%-]+$")
  T.eq(require("lookout.sys").readf(S.data .. "/names.json"), nil, "the web server wrote nothing itself")
  local req = J.parse(T.readf(S.run .. "/cmd/" .. id .. ".json"))
  T.same(req.args, { mac = "02:00:5e:00:00:01", name = "TV" }, "only validated arguments are queued")
  _, st = S.spooled("result&id=" .. id); T.eq(st, "202", "still pending")
  T.eq(S.collector(), 1)
  _, st, body = S.spooled("result&id=" .. id)
  T.eq(st, "200"); T.same(J.parse(body), { ok = true, name = "TV" })
  T.same(require("lookout.sys").loadjson(S.data .. "/names.json"), { ["02:00:5e:00:00:01"] = "TV" })
  -- every dashboard write: queued (202), none acted on by the web server
  local ids = {}
  for _, c in ipairs({ { "block", '{"mac":"02:00:5e:00:00:02"}' }, { "unblock", '{"mac":"02:00:5e:00:00:02"}' },
                       { "capture", '{"mac":"02:00:5e:00:00:02","ip":"192.168.1.20"}' }, { "adblock", '{"on":true}' },
                       { "adblock_update", '{}' }, { "adblock_allow", '{"domain":"ads.example"}' },
                       { "wifi_save", '{"room":"Hall","only":true}' }, { "wifi_del", '{"room":"Hall"}' },
                       { "features", '{"per_device_domains":true}' }, { "chan_set", '{"band":"5","restore":true}' },
                       { "sync_apply", '{"sink":{"id":"m","type":"metrics"}}' }, { "sync_remove", '{"id":"m"}' },
                       { "sync_test", '{"sink":{"type":"webhook","url":"https://h.example/x"}}' },
                       { "peer_confirm", '{"id":"0123456789abcdef","addr":"192.168.1.3","on":true,"url":"http://192.168.1.3:8080/"}' },
                       { "ap_add", '{"name":"Upstairs","mac":"02:00:5e:00:00:0a"}' } }) do
    _, st, body = S.spooled(c[1], c[2])
    T.eq(st, "202", c[1]); T.match(body, '^{"queued":"', c[1])
    ids[c[1]] = J.parse(body).queued
  end
  _, st = S.spooled("history&from=2026-01-01"); T.eq(st, "202", "history read-back through the collector (it reads the token)")
  T.eq(require("lookout.sys").readf(S.data .. "/blocked.json"), nil); T.ok(not T.readf(S.data .. "/wifi.json")); T.ok(not T.readf(S.data .. "/peers.json"))
  -- (the box to confirm is one the collector lists: <run>/peers.found.json)
  T.writef(S.run .. "/peers.found.json", '{"found":[{"id":"0123456789abcdef","addr":"192.168.1.3","port":8080,"path":"/"}]}')
  T.ok(not T.readf(S.base .. "/lookout.conf"):find("features", 1, true), "config untouched by the web server")
  T.eq(S.collector(), 16)
  T.ok(T.readf(S.base .. "/lookout.conf"):find("per_device_domains '1'", 1, true), "the collector saved the switch")
  T.ok(T.readf(S.base .. "/lookout.conf"):find("option name 'Upstairs'", 1, true), "the collector saved the access point")
  for op, i in pairs(ids) do
    local _, s2, b2 = S.spooled("result&id=" .. i)
    T.ok(s2 ~= "202" and not b2:find("unsupported", 1, true), op .. " ran: " .. tostring(s2) .. " " .. tostring(b2))
  end
  local _, s3, b3 = S.spooled("result&id=" .. ids.sync_apply)
  T.eq(s3, "200"); T.match(b3, '"ok":true', "the metrics destination was saved (and removed after)")
  T.match(b3, '"token":"%x+"', "its generated token comes back once")
  T.eq(select(2, S.spooled("result&id=" .. ids.sync_remove)), "200")
  T.eq(select(2, S.spooled("result&id=" .. ids.capture)), "400", "capture refused: no LAN in this test config")
  -- the confirmation waits in <run> for the collector's peers module, the one writer of peers.json
  local sys, r = require("lookout.sys"), nil
  for _, f in ipairs(sys.ls(S.run)) do if f:match("^peers%.req%.") then r = sys.loadjson(S.run .. "/" .. f) end end
  T.same(r, { id = "0123456789abcdef", addr = "192.168.1.3", on = true, port = 8080, path = "/" }, "the port and path the collector lists")
  T.ok(not T.readf(S.data .. "/peers.json"))
  os.execute("rm -rf " .. S.tmp)
end)

T.test("api: unprivileged, bad arguments are refused before anything is queued", function()
  local S = site()
  for _, c in ipairs({ { "block", '{"mac":"02:00:5e:00:00:02; reboot"}', "mac" }, { "capture", '{"mac":"02:00:5e:00:00:02","ip":"1.2.3.4 -w /etc/passwd"}', "ip" },
                       { "adblock", '{"on":"yes"}', "bool" }, { "adblock_allow", '{"domain":"$(reboot)"}', "domain" },
                       { "wifi_save", '{"room":""}', "room" }, { "features", '{"debug":true}', "unknown feature" },
                       { "sync_apply", '{"sink":{"id":"x","type":"webhook","url":"https://a.example/`id`"}}', "url" },
                       { "sync_apply", '{"sink":{"id":"x"},"token":"a b"}', "token" }, { "sync_remove", '{"id":"x;y"}', "id" },
                       { "chan_set", '{"band":"5; reboot"}', "band" }, { "chan_set", '{"band":"5","ch":"36; reboot"}', "number" },
                       { "peer_confirm", '{"id":"../../x","addr":"192.168.1.3","on":true}', "id" }, { "peer_confirm", '{"id":"0123456789abcdef","addr":"192.168.1.3 -x","on":true}', "ip" },
                       { "ap_add", '{"name":"<script>","mac":"02:00:5e:00:00:0a"}', "name" }, { "ap_add", '{"name":"Upstairs","addr":"192.168.1.2; reboot"}', "ip" },
                       { "ap_rename", '{"id":"../../x","name":"Hall"}', "id" }, { "ap_remove", '{"id":"0a0b0c0d0e"}', "id" } }) do
    local _, st, body = S.spooled(c[1], c[2])
    T.eq(st, "400", c[1]); T.match(body, c[3], c[1])
  end
  local _, st = S.spooled("history&from=yesterday"); T.eq(st, "400")
  _, st = S.spooled("result&id=../../etc/passwd"); T.eq(st, "400")
  _, st = S.spooled("shell", '{"cmd":"reboot"}'); T.eq(st, "400")
  T.eq(S.pending(), 0, "nothing queued")
  os.execute("rm -rf " .. S.tmp)
end)

T.test("api: the VPN actions are queued with only their checked fields; readers answer in the request", function()
  local S = site()
  local J = require("lookout.sys").json
  local PRIV = "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk="
  local body = J.stringify({ name = "Home VPN", consents = { "install" }, conf = { private_key = PRIV, addresses = { "10.2.0.2/32" },
    public_key = "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=", endpoint_host = "vpn.example.net", endpoint_port = 51820, allowed_all = true,
    PostUp = "touch /tmp/pwned" } })
  local _, st, b = S.spooled("vpn_apply", body)
  T.eq(st, "202"); local id = J.parse(b).job; T.match(id, "^[%w%-]+$", "a job id the page follows")
  local req = J.parse(T.readf(S.run .. "/cmd/" .. id .. ".json"))
  T.eq(req.args.conf.PostUp, nil, "lines that run commands never reach the router's side")
  T.eq(req.args.conf.private_key, PRIV, "the key travels only in the spool request")
  for _, c in ipairs({ { "vpn_device", '{"mac":"02:00:5e:00:00:02","via":"c1"}' }, { "vpn_conn", '{"id":"c1","down":"direct"}' },
                       { "vpn_job", '{"verb":"remove","id":"c1"}' }, { "vpn_keygen", '{}' } }) do
    local _, s2, b2 = S.spooled(c[1], c[2])
    T.eq(s2, "202", c[1]); T.match(b2, '^{"', c[1])
  end
  T.eq(S.pending(), 5)
  for _, c in ipairs({ { "vpn_device", '{"mac":"02:00:5e:00:00:02","via":"$(reboot)"}', "id" }, { "vpn_conn", '{"id":"c1","down":"maybe"}', "down" },
                       { "vpn_apply", '{"name":"x","conf":{"private_key":"a\'b"}}', "conf" }, { "vpn_job", '{"verb":"reboot"}', "verb" } }) do
    local _, s3, b3 = S.spooled(c[1], c[2])
    T.eq(s3, "400", c[1]); T.match(b3, c[3], c[1])
  end
  T.eq(S.pending(), 5, "refused before anything is queued")
  -- the readers: GET op=vpn and POST op=vpn_plan (a GET of the plan or a POST of the view: 405)
  local _, s4, b4 = S.spooled("vpn")
  T.eq(s4, "200"); T.ok(J.parse(b4).check ~= nil, b4)
  local _, s5, b5 = S.spooled("vpn_plan", '{"conf_has_dns":true}')
  T.eq(s5, "200"); T.ok(type(J.parse(b5).actions) == "table", b5)
  T.eq(select(2, S.spooled("vpn_plan")), "405"); T.eq(select(2, S.spooled("vpn", "{}")), "405")
  os.execute("rm -rf " .. S.tmp)
end)

T.test("api: on vendor firmware every VPN write is refused vpn_unsupported", function()
  for _, op in ipairs({ "vpn_device", "vpn_conn", "vpn_apply", "vpn_job", "vpn_keygen", "vpn_adopt" }) do
    local body = ({ vpn_device = '{"mac":"02:00:5e:00:00:02","via":"c1"}', vpn_conn = '{"id":"c1"}', vpn_job = '{"verb":"check"}', vpn_keygen = '{}',
      vpn_adopt = '{"name":"x","dev":"tun0"}',
      vpn_apply = '{"name":"x","conf":{"private_key":"yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=","addresses":["10.2.0.2/32"],"public_key":"xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=","endpoint_host":"h.example","endpoint_port":1,"allowed_all":true}}' })[op]
    local out = api({ REQUEST_METHOD = "POST", QUERY_STRING = "op=" .. op, HTTP_COOKIE = "lookout_key=k3y", CONTENT_TYPE = "application/json", CONTENT_LENGTH = tostring(#body) }, nil, nil, body)
    T.match(out, "^Status: 400", op); T.match(out, '"error":"vpn_unsupported"', op)
  end
  local out = api({ QUERY_STRING = "op=vpn", HTTP_COOKIE = "lookout_key=k3y" })
  T.match(out, "^Status: 200"); T.match(out, '"why":"needs_nftables"')
end)

------------------------------------------------------------------ in process (edge.lua): req -> res
-- api.lua loaded as httpd.lua loads it: a handler from request tables to response tables
local EDGE = require "lookout.edge"
local function inproc(base)
  local handle = assert(loadfile(T.ROOT .. "/router/api.lua"))("module", { base = base, spool = true, wait = 0 })
  return function(env, body)
    local e = { REQUEST_METHOD = body and "POST" or "GET", CONTENT_TYPE = "application/json", CONTENT_LENGTH = body and tostring(#body) or nil }
    for k, v in pairs(env) do e[k] = v end
    local res = handle(EDGE.request(function(k) return e[k] end, function(n) return body:sub(1, n) end))
    local j = res.json
    if type(j) == "string" then local ok, v = pcall(require("lookout.sys").json.parse, j); j = ok and v or j end
    return res.status, j, res
  end
end

T.test("edge: one body limit for every route; a long token is read, a body over the limit is 413", function()
  local S = site()
  local call = inproc(S.base)
  -- a 4090-character token (the spool takes up to 4096): the body is over 4 KB and still read
  local body = '{"sink":{"id":"t","type":"webhook","url":"https://h.example/x"},"token":"' .. string.rep("t", 4090) .. '"}'
  T.ok(#body > 4096)
  local st, j = call({ QUERY_STRING = "op=sync_apply", HTTP_COOKIE = "lookout_key=k3y" }, body)
  T.eq(st, "202 Accepted", "queued with its token"); T.ok(j.queued)
  local big = '{"pad":"' .. string.rep("x", EDGE.MAX_BODY) .. '"}'
  for _, env in ipairs({ { QUERY_STRING = "op=rename", HTTP_COOKIE = "lookout_key=k3y" }, { SCRIPT_NAME = "/api/setup", PATH_INFO = "/apply" },
                         { SCRIPT_NAME = "/api/remote", PATH_INFO = "/apply", HTTP_COOKIE = "lookout_key=k3y" } }) do
    st, j = call(env, big)
    T.eq(st, "413 Payload Too Large", env.SCRIPT_NAME or "x"); T.same(j, { error = "too large" })
  end
  os.execute("rm -rf " .. S.tmp)
end)

T.test("edge: the route table (no PATH_INFO fallback to setup), the op table, cookies as a list", function()
  local S = site()
  local call = inproc(S.base)
  local st, j = call({ SCRIPT_NAME = "/api/x", PATH_INFO = "/status", QUERY_STRING = "op=doctor" })
  T.eq(st, "401 Unauthorized", "a dashboard call with a path is still the dashboard's"); T.same(j, { error = "key" })
  T.eq((call({ SCRIPT_NAME = "/api/other" })), "404 Not Found")
  st, j = call({ SCRIPT_NAME = "/api/setup", PATH_INFO = "/status" })
  T.eq(st, "200 OK"); T.eq(j.state, "complete")
  T.eq((call({ SCRIPT_NAME = "/api/remote", PATH_INFO = "/probe", QUERY_STRING = "n=" .. string.rep("a", 32) })), "404 Not Found", "the probe needs no sign-in")
  T.eq((call({ SCRIPT_NAME = "/api/remote", PATH_INFO = "/status" })), "401 Unauthorized")
  T.same({ call({ QUERY_STRING = "op=bogus", HTTP_COOKIE = "lookout_key=k3y" }) }, { "400 Bad Request", { error = "op" }, { status = "400 Bad Request", json = { error = "op" } } })
  T.eq((call({ QUERY_STRING = "op=rename", HTTP_COOKIE = "lookout_key=k3y" })), "405 Method Not Allowed", "a write op needs POST")
  st, j = call({ QUERY_STRING = "op=result&id=1-2-3-abc", HTTP_COOKIE = "lookout_key=k3y" })
  T.eq(st, "202 Accepted"); T.same(j, { queued = "1-2-3-abc" })
  local _, _, res = call({ QUERY_STRING = "op=doctor", HTTP_COOKIE = "nd_key=k3y" })
  T.eq(res.status, "404 Not Found"); T.same(res.cookies, { "lookout_key=k3y; Path=/; Max-Age=31536000; HttpOnly; SameSite=Strict" })
  _, _, res = call({ QUERY_STRING = "op=login", HTTP_X_FORWARDED_PROTO = "https" }, '{"key":"k3y"}')
  T.same(res.cookies, { "lookout_key=k3y; Path=/; Max-Age=31536000; HttpOnly; SameSite=Strict; Secure" })
  os.execute("rm -rf " .. S.tmp)
end)

T.test("sign-in: a password with %XX, ; or = signs in and stays signed in (the cookie is encoded)", function()
  local S = site()
  local call = inproc(S.base)
  for _, pw in ipairs({ "abc%41defgh1", "pa=ss%%word9", "x+y%2Bz 0123" }) do
    T.writef(S.data .. "/key", pw:gsub("%s", "") .. "\n")
    local key = pw:gsub("%s", "")
    local st, _, res = call({ QUERY_STRING = "op=login" }, require("lookout.sys").json.stringify({ key = key }))
    T.eq(st, "200 OK", pw)
    local v = res.cookies[1]:match("^lookout_key=([^;]*);")
    T.ok(v, pw)
    T.eq(v:find("=", 1, true), nil, "no = in the cookie value: " .. v)
    -- the browser sends the cookie back as it was set
    st = call({ QUERY_STRING = "op=doctor", HTTP_COOKIE = "theme=dark; lookout_key=" .. v })
    T.eq(st, "404 Not Found", "signed in with " .. pw .. " (doctor.json missing, not 401)")
  end
  os.execute("rm -rf " .. S.tmp)
end)

T.test("state: coalesces viewer touches while state is fresh, wakes immediately when stale", function()
  local S = site()
  T.writef(S.run .. "/state.json", '{"t":1,"router":{}}')
  local sys = require("lookout.sys")
  local orig_time, orig_stat, orig_touch = sys.time, sys.stat, sys.touch
  local now_s, state_mt, viewer_mt, touches = 1700000000, 1700000000, nil, 0
  sys.time = function() return now_s end
  sys.stat = function(p)
    if p == S.run .. "/viewer" then return viewer_mt and { mtime = viewer_mt, size = 0 } or nil end
    if p == S.run .. "/state.json" then return { mtime = state_mt, size = 20 } end
    return orig_stat(p)
  end
  sys.touch = function(p)
    if p == S.run .. "/viewer" then touches = touches + 1; viewer_mt = now_s end
    return orig_touch(p)
  end
  local call = inproc(S.base)
  local ok, err = pcall(function()
    T.eq(call({ QUERY_STRING = "op=state", HTTP_COOKIE = "lookout_key=k3y" }), "200 OK")
    T.eq(touches, 1, "first poll touches viewer")
    now_s = now_s + 2; state_mt = now_s
    T.eq(call({ QUERY_STRING = "op=state", HTTP_COOKIE = "lookout_key=k3y" }), "200 OK")
    T.eq(touches, 1, "fresh poll within 10 s skips touch")
    now_s = now_s + 8; state_mt = now_s
    T.eq(call({ QUERY_STRING = "op=state", HTTP_COOKIE = "lookout_key=k3y" }), "200 OK")
    T.eq(touches, 2, "touch resumes at 10 s")
    -- stale state wakes immediately even within 10 s
    now_s = now_s + 2; state_mt = now_s - 10
    local orig_sleep = sys.sleep
    sys.sleep = function() state_mt = now_s end
    T.eq(call({ QUERY_STRING = "op=state", HTTP_COOKIE = "lookout_key=k3y" }), "200 OK")
    sys.sleep = orig_sleep
    T.eq(touches, 3, "stale state touches immediately")
  end)
  sys.time, sys.stat, sys.touch = orig_time, orig_stat, orig_touch
  os.execute("rm -rf " .. S.tmp)
  if not ok then error(err, 0) end
end)

T.test("api: conditional rev returns 204 when unchanged, fast=1 skips stale wait, gzip compresses JSON", function()
  local S = site()
  local big = '{"schema":2,"ts":1700000000,"devices":[],"events":[' .. string.rep('{"a":"hello-world-lookout"},', 80) .. '{}]}'
  T.writef(S.run .. "/state.json", big)
  -- 1) gzip compression on CGI when Accept-Encoding includes gzip
  local out = api({ QUERY_STRING = "op=state", HTTP_COOKIE = "lookout_key=k3y", HTTP_ACCEPT_ENCODING = "gzip, br" }, big)
  T.match(out, "^Status: 200 OK")
  T.match(out, "\r\nContent%-Encoding: gzip\r\n")
  T.match(out, "\r\nVary: Accept%-Encoding\r\n")
  local etag = out:match('\r\nETag: "([^"]+)"\r\n')
  T.ok(etag, "ETag header present")
  local gzbody = out:match("\r\n\r\n(.*)$")
  T.ok(#gzbody < #big / 2, "gzipped body much smaller: " .. #gzbody .. " vs " .. #big)
  local tmpf = S.tmp .. "/resp.gz"
  T.writef(tmpf, gzbody)
  local plain = T.sh("gzip -dc '" .. tmpf .. "'")
  T.eq(plain, big, "gzipped body decompresses to exact JSON")
  -- 2) conditional ?rev=<etag> returns 204 No Content with empty body
  local call = inproc(S.base)
  local st1, _, r1 = call({ QUERY_STRING = "op=state", HTTP_COOKIE = "lookout_key=k3y" })
  T.eq(st1, "200 OK"); T.ok(r1.headers and r1.headers.ETag, "inproc ETag")
  local rev = r1.headers.ETag:gsub('"', '')
  local st2, _, r2 = call({ QUERY_STRING = "op=state&rev=" .. rev, HTTP_COOKIE = "lookout_key=k3y" })
  T.eq(st2, "204 No Content"); T.eq(r2.raw, "", "204 has empty body"); T.eq(r2.headers.ETag, r1.headers.ETag)
  -- 3) fast=1 returns stale state immediately without sleeping
  local sys = require("lookout.sys")
  local orig_time, orig_stat, orig_sleep = sys.time, sys.stat, sys.sleep
  local slept = 0
  sys.time = function() return 1700000100 end
  sys.stat = function(p)
    if p == S.run .. "/state.json" then return { mtime = 1700000000, size = #big } end
    return orig_stat(p)
  end
  sys.sleep = function() slept = slept + 1 end
  local ok, err = pcall(function()
    local st3, _, r3 = call({ QUERY_STRING = "op=state&fast=1", HTTP_COOKIE = "lookout_key=k3y" })
    T.eq(st3, "200 OK")
    T.eq(r3.headers["X-Lookout-Stale"], "1")
    T.eq(slept, 0, "fast=1 skipped stale sleep")
  end)
  sys.time, sys.stat, sys.sleep = orig_time, orig_stat, orig_sleep
  -- 4) spooled op=history_hello returns 404 immediately when no libSQL destination is configured
  local hcall = inproc(S.base, { spool = true, wait = 0 })
  local hst, hbody = hcall({ QUERY_STRING = "op=history_hello", HTTP_COOKIE = "lookout_key=k3y" })
  T.eq(hst, "404 Not Found", "instant 404 without spooling: " .. tostring(hbody and hbody.error))
  -- 5) ?ev=<evrev> serves state-slim.json (events omitted) when events are unchanged
  T.writef(S.run .. "/state-slim.json", '{"schema":2,"ts":1700000000,"devices":[]}')
  T.writef(S.run .. "/state.ev", "81-1-2-warn-5")
  local st4, j4, r4 = call({ QUERY_STRING = "op=state&ev=81-1-2-warn-5", HTTP_COOKIE = "lookout_key=k3y" })
  T.eq(st4, "200 OK"); T.eq(r4.headers["X-Lookout-Ev"], "81-1-2-warn-5"); T.eq(j4.events, nil, "slim state omits unchanged events")
  local st5, j5 = call({ QUERY_STRING = "op=state&ev=old-rev", HTTP_COOKIE = "lookout_key=k3y" })
  T.eq(st5, "200 OK"); T.ok(type(j5.events) == "table", "mismatched ev returns full state with events")
  os.execute("rm -rf " .. S.tmp)
  if not ok then error(err, 0) end
end)

T.test("api: op=wifi reads local station from collector wifi-live.json in spooled mode and resolves IPv4-mapped/IPv6 clients", function()
  local J = require "luci.jsonc"
  local S = site()
  local now = os.time()
  local MAC = "02:00:5e:00:11:22"
  T.writef(S.run .. "/state.json", J.stringify({
    v = 2, ts = now,
    devices = { { mac = MAC, ip4 = "192.168.1.44", ip6 = { "fd00::44" },
                  link = { type = "wifi", band = "5", ssid = "Home5G", signal_dbm = -58, tx_rate_bps = 433e6, rx_rate_bps = 390e6 } } },
  }))
  T.writef(S.run .. "/wifi-live.json", J.stringify({
    t = now, sta = { [MAC] = { sig = -54, band = "5", ssid = "Home5G", link = 433, rx = 390, txp = 100, txr = 2, idle = 50 } },
  }))
  local call = inproc(S.base, { spool = true, wait = 0 })
  local st1, j1 = call({ QUERY_STRING = "op=wifi", HTTP_COOKIE = "lookout_key=k3y", REMOTE_ADDR = "::ffff:192.168.1.44" })
  T.eq(st1, "200 OK")
  T.eq(j1.ip, "192.168.1.44"); T.eq(j1.mac, MAC)
  T.ok(j1.sta ~= nil and j1.sta.sig == -54 and j1.sta.band == "5", "local station read from wifi-live.json")
  T.ok(require("lookout.sys").stat(S.run .. "/wifi.want") ~= nil, "wifi.want touched for collector")
  os.remove(S.run .. "/wifi-live.json")
  local st2, j2 = call({ QUERY_STRING = "op=wifi", HTTP_COOKIE = "lookout_key=k3y", REMOTE_ADDR = "fd00::44" })
  T.eq(st2, "200 OK")
  T.eq(j2.mac, MAC)
  T.ok(j2.sta ~= nil and j2.sta.sig == -58, "falls back to state.json on first poll")
  os.execute("rm -rf " .. S.tmp)
end)

T.test("api: authenticated USB history pages follow the drive across reconnects", function()
  local sys = require "lookout.sys"
  local S = site()
  local conf = S.base .. "/lookout.conf"
  T.writef(conf, T.readf(conf) .. "config history 'history'\n\toption insights_days '365'\n")
  T.writef(S.run .. "/ins.json", '{"days":{},"out":[]}')
  sys.mkdir(S.data .. "/ins-days")
  local day = sys.date("%Y-%m-%d", sys.time() - 100 * 86400)
  local path = S.data .. "/ins-days/" .. day .. ".json"
  T.writef(path, '{"day":{"rx":123},"out":[]}')
  local call = inproc(S.base)
  local function get(op) return call({ QUERY_STRING = "op=" .. op, HTTP_COOKIE = "lookout_key=k3y" }) end
  local op = "ins_archive&from=" .. day
  T.eq(call({ QUERY_STRING = "op=" .. op }), "401 Unauthorized")
  T.eq(get("ins_archive&from=bad"), "400 Bad Request")
  T.writef(S.run .. "/store.json", '{"mode":"usb","fallback":true}')
  T.eq(get(op), "503 Service Unavailable")
  local _, j, r = get("ins")
  T.eq(j.local_days, nil)
  T.writef(S.run .. "/store.json", '{"mode":"usb","fallback":false}')
  local status, current = get("ins&rev=" .. r.headers.ETag:gsub('"', ''))
  T.eq(status, "200 OK"); T.eq(current.local_days, 365); T.eq(current.archive, true)
  local st, page = get(op)
  T.eq(st, "200 OK"); T.eq(page.days[day].rx, 123); T.eq(S.pending(), 0)
  T.writef(path, "{broken")
  T.eq(get(op), "503 Service Unavailable")
end)
