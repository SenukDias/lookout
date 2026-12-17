-- Stock access points over ubus HTTP (lib/lookout/aps.lua): one poll as a conversation with a
-- simulated uhttpd + rpcd serving the synthetic answers in tests/fixtures/aps/ (shapes from the
-- upstream sources), the error map, untrusted input, the caps, the tie-break for a device
-- several nodes claim, the sign-in hash and the setup command. The real daemons: ap_poll_test.lua.
local T = ...
local json = require "luci.jsonc"
local A = require "lookout.aps"
local WH = require "lookout.probes.wifi_hostapd"

local function fx(name) return json.parse(T.readf(T.fixture("aps/" .. name))) end
local INFO, ASSOC, CLIENTS, STATUS = fx("iwinfo-info.json"), fx("iwinfo-assoclist.json"), fx("hostapd-get-clients.json"), fx("hostapd-get-status.json")
local SYSINFO, BOARD, DEVICES = fx("system-info.json"), fx("system-board.json"), fx("iwinfo-devices.json")
local function copy(t) return json.parse(json.stringify(t)) end

-- a simulated access point: uhttpd-mod-ubus answering POST /ubus in the legacy format, rpcd's
-- session object and ACL check, and the objects below. o.iwinfo = false: no iwinfo plugin
local function sim(o)
  o = o or {}
  local S = { sessions = {}, logins = 0, bodies = {}, password = o.password or "pw", acl = o.acl ~= false, n = 0 }
  local devices = o.devices or DEVICES.devices
  local INFO = o.info or INFO
  local ASSOC = o.assoc or ASSOC
  local objs = {
    system = function(fn) if fn == "info" then return 0, o.sysinfo or SYSINFO elseif fn == "board" then return 0, o.board or BOARD end end,
  }
  local function has(d) for _, x in ipairs(devices) do if x == d then return true end end; return false end
  if o.iwinfo ~= false then
    objs.iwinfo = function(fn, args)
      if fn == "devices" then return 0, { devices = devices } end
      if not has(args.device) or not INFO[args.device] then return 4 end
      if fn == "info" then return 0, INFO[args.device] end
      if fn == "assoclist" then return 0, ASSOC[args.device] or { results = {} } end
    end
  end
  for _, d in ipairs(devices) do
    if CLIENTS[d] and not (o.no_hostapd or {})[d] then
      objs["hostapd." .. d] = function(fn)
        if fn == "get_clients" then return 0, (o.clients or {})[d] or CLIENTS[d] end
        if fn == "get_status" then return 0, STATUS[d] end
      end
    end
  end
  local function one(r)
    local out = { jsonrpc = "2.0", id = r.id }
    if r.method == "list" then
      out.result = {}
      for k in pairs(objs) do if k:match("^hostapd%.") then out.result[k] = { get_clients = {} } end end
      return out
    end
    local sid, obj, fn, args = r.params[1], r.params[2], r.params[3], r.params[4]
    if obj == "session" and fn == "login" then
      if args.username == "lookout" and args.password == S.password then
        S.n = S.n + 1
        local s = string.format("%032x", S.n)
        S.sessions[s] = true; S.logins = S.logins + 1; S.timeout = args.timeout
        out.result = { 0, { ubus_rpc_session = s, timeout = args.timeout, expires = args.timeout } }
      else out.result = { 6 } end
      return out
    end
    if not objs[obj] then out.error = { code = -32000, message = "Object not found" }; return out end
    if not S.sessions[sid] or not S.acl then out.error = { code = -32002, message = "Access denied" }; return out end
    local st, d = objs[obj](fn, args or {})
    if st == nil then out.error = { code = -32601, message = "Method not found" }
    elseif st ~= 0 then out.result = { st }
    else out.result = { 0, d } end
    return out
  end
  function S.handle(body)
    S.bodies[#S.bodies + 1] = body
    local v = json.parse(body)
    local out
    if v[1] then out = {}; for i, r in ipairs(v) do out[i] = one(r) end else out = one(v) end
    return { status = 200, body = json.stringify(out) }
  end
  return S
end

-- run one poll against a simulated AP (or a function that answers each body)
local function run(S, cache, o)
  o = o or {}
  local c = A.poll({ cache = cache, password = o.password or function() return "pw" end, timeout = o.timeout, mac = o.mac, addr = o.addr })
  local n, signed = 0, {}
  while true do
    local body, s = c:request()
    if not body then break end
    n = n + 1; signed[n] = s
    local resp = type(S) == "function" and S(body, n) or S.handle(body)
    resp.up, resp.t = (o.up or 5000) + n * 0.1, 1796900000
    c:answer(resp)
    T.ok(n < 10, "a poll ends")
  end
  local doc, cache2 = c:result()
  return doc, cache2, n, signed, c
end

local function count(t) local n = 0; for _ in pairs(t or {}) do n = n + 1 end; return n end

------------------------------------------------------------------ one poll
T.test("stock AP: an 802.11s backhaul marks only its own physical radio", function()
  local info = copy(INFO)
  info["phy1-mesh0"] = { mode = "Mesh Point", phy = "phy1" }
  local doc = run(sim({ info = info, devices = { "phy0-ap0", "phy1-ap0", "phy1-mesh0" } }))
  T.eq(doc.radios[1].mesh, nil); T.eq(doc.radios[2].mesh, true); T.eq(#doc.radios[2].bss, 1)
end)

T.test("first poll: sign in, interfaces, their modes, the AP interfaces' stations", function()
  local S = sim()
  local doc, cache, n, signed = run(S)
  T.eq(doc.state, "ok"); T.eq(n, 4, "login, batch, modes of the new interfaces, their stations")
  T.same(signed, { true, true, true, true })
  T.eq(S.timeout, 900, "the session is asked for 15 minutes")
  T.same(cache.ifaces, { ["phy0-ap0"] = "Master", ["phy1-ap0"] = "Master", ["phy1-ap1"] = "Master", ["phy1-sta0"] = "Client" })
  T.match(cache.session, "^%x+$")
  -- hostapd is never asked about the client uplink
  for _, b in ipairs(S.bodies) do T.ok(not b:find("hostapd.phy1-sta0", 1, true), "no hostapd call for a client interface") end
  -- the node
  T.same(doc.node, { hostname = "ExampleAP-attic", model = "Example AX3000", board = "example,ax3000",
    firmware = "OpenWrt 25.12.6 r32000-0123456789", uptime_s = 86400, load1 = 0.2, mem_total_bytes = 254000000,
    mem_avail_bytes = 150000000, stations = 5, flash_total_kb = 9000, flash_avail_kb = 8000, target = "mediatek/filogic",
    rootfs_type = "squashfs", os_version = "25.12.6" })
  -- radios by phy, the wifi probe's fields, channel busy from hostapd (0..255 -> %)
  T.eq(#doc.radios, 2)
  local r0, r1 = doc.radios[1], doc.radios[2]
  T.eq(r0.id, "phy0"); T.eq(r0.band, "2.4"); T.eq(r0.channel, 6); T.eq(r0.freq_mhz, 2437); T.eq(r0.width_mhz, 20)
  T.eq(r0.standard, "ax"); T.eq(r0.txpower_dbm, 20); T.eq(r0.noise_dbm, -95); T.eq(r0.busy_pct, 44)
  T.same(r0.bss, { { ifname = "phy0-ap0", ssid = "ExampleNet", bssid = "02:00:5e:30:ff:01" } })
  T.eq(r1.band, "5"); T.eq(r1.width_mhz, 80); T.eq(r1.busy_pct, 15); T.eq(#r1.bss, 2)
  T.same(r1.bss[2], { ifname = "phy1-ap1", ssid = "ExampleNet-guest", bssid = "02:00:5e:30:ff:03" })
  -- stations
  local st = doc.stations
  T.eq(count(st), 5); T.eq(st["02:00:5e:30:00:02"], nil, "not authorized: left out")
  T.eq(st["02:00:5e:30:ee:01"], nil, "the uplink's own AP is not a station")
  local a = st["02:00:5e:30:00:01"]
  T.eq(a.src, "hostapd+iwinfo"); T.eq(a.ifname, "phy0-ap0"); T.eq(a.radio, "phy0"); T.eq(a.ssid, "ExampleNet"); T.eq(a.band, "2.4"); T.eq(a.channel, 6)
  T.eq(a.signal, -56, "hostapd's signal first"); T.eq(a.signal_avg, -54); T.eq(a.noise, -95)
  T.eq(a.rx_bytes, 650100, "hostapd's counters"); T.eq(a.tx_rate, 72200000); T.eq(a.connected_s, 3600); T.eq(a.inactive_ms, 120)
  T.eq(a.tx_retries, 40); T.eq(a.tx_failed, 3); T.eq(a.mcs, 7); T.eq(a.nss, 1); T.eq(a.width_mhz, 20); T.eq(a.standard, "n")
  T.eq(a.airtime_tx_us, 340000); T.eq(a.authorized, nil); T.eq(a.uplink, nil)
  local h = st["02:00:5e:30:00:03"]
  T.eq(h.standard, "ax"); T.eq(h.nss, 2); T.eq(h.mcs, 11); T.eq(h.width_mhz, 80); T.eq(h.tx_rate, 1201000000)
  T.eq(st["02:00:5e:30:00:04"].uplink, true, "a WDS station is a repeater")
  T.eq(st["02:00:5e:30:00:04"].rx_bytes, 5000000100, "64-bit counters")
  T.eq(st["02:00:5e:30:00:05"].src, "hostapd"); T.eq(st["02:00:5e:30:00:05"].connected_s, nil)
  T.eq(st["02:00:5e:30:00:06"].src, "iwinfo"); T.eq(st["02:00:5e:30:00:06"].ssid, "ExampleNet-guest")
  T.eq(st["02:00:5e:30:00:06"].busy_pct, nil)
  -- times on this router's clock and on the AP's
  T.near(a.assoc_at, (5000 + 0.4) - 3600, 1e-6, "router uptime at receipt - connected_s")
  T.near(a.seen_at, (5000 + 0.4) - 0.12, 1e-6)
  T.eq(a.assoc_id, 86400 + 0 - 3600, "AP uptime - connected_s (the detail batch came 0.2 s after system info)")
  T.eq(doc.up, 5000.4); T.eq(doc.t, 1796900000)
end)

-- stock OpenWrt 23.05 to 25.12: hostapd's rates in 10 bit/s (tests/fixtures/aps/README.md). iwinfo's
-- (kbit/s on every build) win in the merge; a 2.4 GHz answer of slow stations only cannot be told
-- from a kbit/s one by its numbers, so hostapd alone would be 100 times too high there.
T.test("rates: stock 24.10/25.12 get_clients (10 bit/s) through the merge; iwinfo's rate wins", function()
  local STOCK = fx("hostapd-get-clients-stock.json")
  local assoc = copy(ASSOC)
  for _, r in ipairs(assoc["phy1-ap0"].results) do
    if r.mac == "02:00:5E:30:00:03" then r.rx.rate, r.tx.rate = 260000, 263300 end   -- iwinfo: 260.0 / 263.3 MBit/s
  end
  local doc = run(sim({ clients = { ["phy0-ap0"] = STOCK["phy0-ap0"], ["phy1-ap0"] = STOCK["phy1-ap0"] }, assoc = assoc }))
  T.eq(doc.state, "ok")
  local fast, slow = doc.stations["02:00:5e:30:00:03"], doc.stations["02:00:5e:30:00:01"]
  T.eq(fast.tx_rate, 263300000, "263.3 Mbit/s"); T.eq(fast.rx_rate, 260000000)
  T.eq(slow.tx_rate, 72200000, "72.2 Mbit/s: iwinfo's, not hostapd's guess"); T.eq(slow.rx_rate, 65000000)
  T.eq(slow.src, "hostapd+iwinfo")
  -- hostapd alone (no iwinfo plugin): the fast answer is still read right from its size
  local h = run(sim({ iwinfo = false, clients = { ["phy1-ap0"] = STOCK["phy1-ap0"] } }))
  T.eq(h.stations["02:00:5e:30:00:03"].tx_rate, 263300000)
  -- the Archer's 2.4 GHz numbers (hostapd tx 13000000 / rx 8670000, iwinfo 130.0 / 86.7 MBit/s) with a station iwinfo
  -- does not list, on firmware that says nothing: iwinfo's ratio gives the unit for both
  local a24 = copy(ASSOC)
  for _, r in ipairs(a24["phy0-ap0"].results) do if r.mac == "02:00:5E:30:00:01" then r.rx.rate, r.tx.rate = 86700, 130000 end end
  local cl = copy(STOCK["phy0-ap0"])
  cl.clients["02:00:5e:30:00:01"].rate = { rx = 8670000, tx = 13000000 }
  cl.clients["02:00:5e:30:00:07"] = { authorized = true, ht = true, rate = { rx = 600000, tx = 7220000 }, signal = -70 }
  local r24 = run(sim({ board = { model = "Vendor AP" }, clients = { ["phy0-ap0"] = cl }, assoc = a24 }))
  T.eq(r24.stations["02:00:5e:30:00:01"].tx_rate, 130000000); T.eq(r24.stations["02:00:5e:30:00:01"].rx_rate, 86700000)
  T.eq(r24.stations["02:00:5e:30:00:07"].tx_rate, 72200000, "hostapd only: 72.2 Mbit/s, not 7.2 Gbit/s")
  -- no common station (phy1-ap1: iwinfo lists another one): the board's release (25.12.6) says 10 bit/s
  T.eq(run(sim()).stations["02:00:5e:30:00:05"].tx_rate, 433300000)
  -- a rate past 50 Gbit/s is a unit gone wrong: dropped
  local c = copy(STOCK["phy1-ap0"]); c.clients["02:00:5e:30:00:03"].rate = { rx = 8667000000, tx = 8667000000 }
  local bad = run(sim({ iwinfo = false, clients = { ["phy1-ap0"] = c } }))
  T.eq(bad.stations["02:00:5e:30:00:03"].tx_rate, nil)
end)

-- whether lookout fits on an access point, from what its device list sign-in reads (system info's
-- root: the writable overlay in KB; memory in bytes; board's release)
local ARCHER = { flash_total_kb = 384, flash_avail_kb = 144, mem_total_bytes = 124 * 1048576, mem_avail_bytes = 70 * 1048576,
                 target = "ath79/generic", rootfs_type = "squashfs", os_version = "25.12.6" }
local NAND = { flash_total_kb = 98304, flash_avail_kb = 12 * 1024, mem_total_bytes = 256 * 1048576, mem_avail_bytes = 180 * 1048576,
               target = "mediatek/filogic", rootfs_type = "ubifs", os_version = "24.10.4" }
T.test("can_host: an 8 MB-flash Archer C6 v2 has no room; a 128 MB NAND box does; memory, release, unknown", function()
  local n = A.parse_system({ uptime = 100, memory = { total = 130023424, available = 73400320 }, root = { total = 384, free = 144, used = 240, avail = 144 },
                             tmp = { total = 61000, free = 60000 } },
                           { model = "TP-Link Archer C6 v2", rootfs_type = "squashfs", release = { version = "25.12.6", target = "ath79/generic" } })
  T.eq(n.flash_avail_kb, 144); T.eq(n.flash_total_kb, 384); T.eq(n.target, "ath79/generic"); T.eq(n.rootfs_type, "squashfs"); T.eq(n.os_version, "25.12.6")
  T.same(A.can_host(n), { ok = false, code = "storage", why = "Not enough room for lookout: it needs about 2 MB of free storage and this one has 144 KB." })
  T.same(A.can_host(ARCHER), A.can_host(n))
  T.same(A.can_host(NAND), { ok = true, why = "Has room for lookout (12 MB free)." })
  local low = copy(NAND); low.mem_avail_bytes = 9 * 1048576
  -- (free memory moves a lot on a small box between two reads: a warning, never a refusal)
  T.same(A.can_host(low), { ok = true, code = "memory", why = "Has room for lookout (12 MB free). Its free memory was low when last read (9 MB; lookout needs about 16 MB), so it may run slowly there." })
  T.same(A.can_host({ mem_avail_bytes = 9 * 1048576 }), { ok = nil, code = "memory", why = "Its free storage is not known yet. The command checks it before it installs anything. Its free memory was low when last read (9 MB; lookout needs about 16 MB), so it may run slowly there." })
  local old = copy(NAND); old.os_version = "23.05.5"
  T.same(A.can_host(old), { ok = false, code = "os", why = "lookout installs itself on OpenWrt 24.10 or newer; this one runs 23.05.5." })
  T.eq(A.can_host(nil).ok, nil, "nothing known: the command checks"); T.eq(A.can_host({ os_version = "25.12.6" }).ok, nil)
  -- hostile specs are dropped
  local h = A.parse_system({ root = { total = -1, avail = "lots" } }, { rootfs_type = "squash fs;", release = { target = "../x", version = "1; reboot" } })
  T.same({ h.flash_total_kb, h.flash_avail_kb, h.target, h.rootfs_type, h.os_version }, {})
end)

T.test("steady poll: one batch with the session kept; the same answer", function()
  local S = sim()
  local first, cache = run(S)
  local doc, cache2, n, _, c = run(S, cache)
  T.eq(doc.state, "ok"); T.eq(n, 1); T.eq(c.logins, 0)
  -- the same, but received 0.3 s earlier on this router's clock (one request instead of four)
  local function strip(s)
    local o = copy(s)
    for _, e in pairs(o) do
      if e.assoc_at then e.assoc_at = math.floor(e.assoc_at * 10 + 0.5) end
      if e.seen_at then e.seen_at = math.floor(e.seen_at * 10 + 0.5) end
      if e.read_at then e.read_at = math.floor(e.read_at * 10 + 0.5) end
    end
    return o
  end
  local shifted = copy(first.stations)
  for _, e in pairs(shifted) do
    if e.assoc_at then e.assoc_at = e.assoc_at - 0.3 end
    if e.seen_at then e.seen_at = e.seen_at - 0.3 end
    if e.read_at then e.read_at = e.read_at - 0.3 end
  end
  T.same(strip(doc.stations), strip(shifted), "same stations")
  T.eq(doc.stations["02:00:5e:30:00:01"].assoc_id, first.stations["02:00:5e:30:00:01"].assoc_id, "the same association id")
  T.eq(cache2.session, cache.session)
  local calls = json.parse(S.bodies[#S.bodies])
  T.eq(#calls, 3 + 4 + 3 * 3, "system x2, devices, info x4, (assoclist, get_clients, get_status) x3")
end)

T.test("expired session: -32002 -> sign in once and ask again", function()
  local S = sim()
  local _, cache = run(S)
  S.sessions = {}
  local doc, cache2, n, _, c = run(S, cache)
  T.eq(doc.state, "ok"); T.eq(n, 3); T.eq(c.logins, 1); T.ok(cache2.session ~= cache.session)
  T.eq(count(doc.stations), 5)
end)

T.test("wrong password -> auth; a fresh session still refused (ACL gone) -> auth; no password -> auth", function()
  local doc, cache, n = run(sim({ password = "other" }))
  T.eq(doc.state, "auth"); T.eq(doc.why, "password not accepted"); T.eq(n, 1); T.eq(cache.session, nil)
  T.eq(doc.stations, nil)
  doc, _, n = run(sim({ acl = false }))
  T.eq(doc.state, "auth"); T.match(doc.why, "access list"); T.eq(n, 2, "signs in once only")
  -- a cached session refused, then a fresh one refused too: still one sign-in
  local S = sim(); local _, c0 = run(S); S.acl = false
  doc, _, n = run(S, c0)
  T.eq(doc.state, "auth"); T.eq(n, 3)
  doc, _, n = run(sim(), nil, { password = function() return nil end })
  T.eq(doc.state, "auth"); T.eq(doc.why, "no password stored"); T.eq(n, 0, "nothing sent")
end)

T.test("an interface that went away is dropped; a new one is asked about; hostapd missing is not a failure", function()
  local S = sim()
  local _, cache = run(S)
  -- phy1-ap1 gone (its iwinfo info is [4], its hostapd object -32000 in the batch)
  local S2 = sim({ devices = { "phy0-ap0", "phy1-ap0", "phy1-sta0" } })
  S2.sessions = S.sessions; S2.n = S.n
  local doc, cache2, n = run(S2, cache)
  T.eq(doc.state, "ok"); T.eq(n, 1)
  T.eq(cache2.ifaces["phy1-ap1"], nil); T.eq(doc.stations["02:00:5e:30:00:05"], nil); T.eq(#doc.radios[2].bss, 1)
  -- it comes back: one request for its mode, one for its stations
  local doc3, cache3, n3 = run(S, cache2)
  T.eq(doc3.state, "ok"); T.eq(n3, 3); T.eq(cache3.ifaces["phy1-ap1"], "Master"); T.ok(doc3.stations["02:00:5e:30:00:05"])
  -- an AP interface whose hostapd object is missing: iwinfo's stations only, the rest as usual
  local S4 = sim({ no_hostapd = { ["phy1-ap1"] = true } })
  local doc4 = run(S4)
  T.eq(doc4.state, "ok"); T.eq(doc4.stations["02:00:5e:30:00:05"], nil); T.eq(doc4.stations["02:00:5e:30:00:06"].src, "iwinfo")
  T.eq(doc4.stations["02:00:5e:30:00:03"].src, "hostapd+iwinfo")
end)

T.test("no iwinfo plugin: hostapd objects found with list, hostapd's stations only", function()
  local S = sim({ iwinfo = false })
  local doc, cache, n, signed = run(S)
  T.eq(doc.state, "ok"); T.eq(n, 4, "login, batch, list, hostapd batch")
  T.eq(signed[3], false, "list is sent without the session")
  T.same(cache.ifaces, { ["phy0-ap0"] = "Master", ["phy1-ap0"] = "Master", ["phy1-ap1"] = "Master" })
  T.eq(doc.stations["02:00:5e:30:00:01"].src, "hostapd"); T.eq(doc.stations["02:00:5e:30:00:06"], nil)
  T.eq(doc.radios[1].channel, 6, "channel and band from get_status"); T.eq(doc.radios[1].band, "2.4")
  T.eq(doc.radios[1].busy_pct, 44)
  local doc2, _, n2 = run(S, cache)
  T.eq(doc2.state, "ok"); T.eq(n2, 2, "batch, list"); T.eq(count(doc2.stations), 4)
end)

------------------------------------------------------------------ what a failure means
T.test("transport: refused/timeout -> down, 404 -> unsupported, 3xx -> https_only, too big / not JSON-RPC -> invalid", function()
  local function first(resp) return (run(function() return resp end)) end
  T.eq(first({ err = "refused" }).state, "down"); T.eq(first({ err = "timeout" }).state, "down")
  local d = first({ status = 404, body = "" }); T.eq(d.state, "unsupported"); T.eq(d.why, "no ubus web plugin")
  T.eq(first({ status = 307, location = "https://10.0.0.2/ubus", body = "" }).state, "https_only")
  T.eq(first({ status = 302, body = "" }).state, "https_only")
  T.eq(first({ status = 500, body = "" }).state, "unsupported")
  T.eq(first({ err = "too_big" }).state, "invalid")
  T.eq(first({ status = 200, body = "<html>" }).state, "invalid")
  T.eq(first({ status = 200, body = '{"jsonrpc":"2.0","id":1,"result":[0,{"ubus_rpc_session":"../../etc"}]}' }).state, "invalid")
  -- a batch answer with an id that was not sent, or one twice: the whole answer refused
  local S = sim(); local _, cache = run(S)
  local function batch(fix)
    return function(body)
      local r = S.handle(body); local v = json.parse(r.body); fix(v); r.body = json.stringify(v); return r
    end
  end
  T.eq((run(batch(function(v) v[1].id = 999 end), cache)).state, "invalid")
  T.eq((run(batch(function(v) v[2].id = v[1].id end), cache)).state, "invalid")
  T.eq((run(batch(function(v) v[1] = nil; v.x = 1 end), cache)).state, "invalid")
  T.eq((run(function() return { status = 200, body = '{"jsonrpc":"2.0","id":null,"error":{"code":-32700}}' } end, cache)).state, "invalid")
  -- the result of a failure carries no data
  local f = first({ err = "refused" }); T.eq(f.node, nil); T.eq(f.stations, nil)
end)

T.test("http_response: status, Location, Content-Length, chunks; the request is plain HTTP/1.0", function()
  local r = A.http_response("HTTP/1.1 307 Temporary Redirect\r\nLocation: https://10.0.0.2/ubus\r\nContent-Length: 0\r\n\r\n")
  T.eq(r.status, 307); T.eq(r.location, "https://10.0.0.2/ubus"); T.eq(r.body, "")
  r = A.http_response("HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n[1]")
  T.eq(r.status, 200); T.eq(r.body, "[1]")
  r = A.http_response("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\n[1,\r\n2\r\n2]\r\n0\r\n\r\n")
  T.eq(r.body, "[1,2]")
  T.eq(A.http_response("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n"), nil)
  T.eq(A.http_response("garbage\r\n\r\n"), nil); T.eq(A.http_response("HTTP/1.0 200 OK\r\n"), nil)
  T.eq(A.http_response("HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\n[]xyz").body, "[]")
  local q = A.http_request("10.0.0.2", 80, "[]")
  T.eq(q, "POST /ubus HTTP/1.0\r\nHost: 10.0.0.2:80\r\nUser-Agent: lookout\r\nAccept: application/json\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n[]")
end)

T.test("finding access points: unsigned list hostapd.*, classified", function()
  T.eq(A.probe_body(), '{"jsonrpc":"2.0","id":1,"method":"list","params":["hostapd.*"]}')
  local function cls(r) return A.classify_probe(r) end
  T.same({ cls({ status = 200, body = '{"jsonrpc":"2.0","id":1,"result":{"hostapd.phy0-ap0":{},"hostapd.phy1-ap0":{},"hostapd.x/../y":{}}}' }) }, { "ubus", 2 })
  T.same({ cls({ status = 200, body = '{"jsonrpc":"2.0","id":1,"result":{}}' }) }, { "ubus", 0 })
  T.same({ cls({ status = 200, body = '{"jsonrpc":"2.0","id":1,"result":[]}' }) }, { "ubus", 0 })
  T.same({ cls({ err = "refused" }) }, { "down", 0 }); T.same({ cls({ err = "timeout" }) }, { "down", 0 })
  T.same({ cls({ status = 404, body = "" }) }, { "unsupported", 0 })
  T.same({ cls({ status = 307, body = "" }) }, { "https_only", 0 })
  T.same({ cls({ status = 200, body = "<html>LuCI</html>" }) }, { "not_ubus", 0 })
  T.same({ cls({ status = 200, body = '{"x":1}' }) }, { "not_ubus", 0 })
end)

------------------------------------------------------------------ untrusted input, caps
T.test("every field is checked: wrong types and ranges are dropped, bad MACs and names too", function()
  local bad = copy(CLIENTS)
  local c = bad["phy0-ap0"].clients["02:00:5e:30:00:01"]
  c.signal = "-500"; c.bytes = { rx = -5, tx = 1e300 }; c.rate = { rx = "fast", tx = 72200 }; c.airtime = "x"; c.wds = "true"
  bad["phy0-ap0"].clients["not a mac"] = { authorized = true }
  bad["phy0-ap0"].clients["02:00:5e:30:00:09"] = "x"
  local S = sim({ clients = { ["phy0-ap0"] = bad["phy0-ap0"].clients and bad["phy0-ap0"] } })
  local doc = run(S)
  local a = doc.stations["02:00:5e:30:00:01"]
  T.eq(a.signal, -55, "a signal out of range is not taken (iwinfo's is)")
  T.eq(a.rx_bytes, 650000, "a negative counter is not taken"); T.eq(a.tx_bytes, 2100000, "nor an absurd one")
  T.eq(a.tx_rate, 72200000); T.eq(a.uplink, nil, "wds must be true, not \"true\"")
  T.eq(doc.stations["not a mac"], nil); T.eq(doc.stations["02:00:5e:30:00:09"], nil)
  -- info and status
  local i = A.parse_info({ phy = "../x", ssid = "Evil\nNet", bssid = "zz", mode = "Root", channel = 999, frequency = "2437",
                           txpower = 1000, noise = 0, htmode = string.rep("H", 100) })
  T.same(i, {})
  T.eq(A.parse_info({ ssid = "<script>" }).ssid, nil); T.eq(A.parse_info({ ssid = "ExampleNet 5G" }).ssid, "ExampleNet 5G")
  local s = A.parse_status({ airtime = { time = 1, utilization = 300 } }); T.eq(s.busy_pct, nil)
  T.eq(A.parse_status({ airtime = { time = 0, utilization = 0 } }).busy_pct, nil, "never measured is not 0 %")
  T.eq(A.parse_status({ airtime = { time = 5, utilization = 255 } }).busy_pct, 100)
  local n = A.parse_system({ uptime = -1, load = { "x" }, memory = { total = "1" } }, { hostname = string.rep("a", 65), model = "\1x" })
  T.same(n, {})
  T.same(A.check_cache({ session = "x; rm -rf", ifaces = { ["../../x"] = "Master", ["phy0-ap0"] = "Boss", ["phy1-ap0"] = "Master" } }),
         { ifaces = { ["phy1-ap0"] = "Master" }, seen = {} })
  T.same(A.check_cache({ seen = { ["02:00:5e:30:00:01"] = { rx = 5, at = 9 }, ["02:00:5E:30:00:02"] = { rx = 1 },
                                  ["02:00:5e:30:00:03"] = { rx = -1 }, x = { rx = 1 } } }).seen,
         { ["02:00:5e:30:00:01"] = { rx = 5, at = 9 } }, "packet counts: lower-case MACs and counts in range only")
  -- assoclist entries that are not tables, or have no MAC
  local l = A.parse_assoclist({ results = { "x", { mac = "1" }, { mac = "02:00:5E:30:00:07", signal = 5, inactive = -1, connected_time = 1.5 } } })
  T.same(l, { ["02:00:5e:30:00:07"] = {} })
end)

T.test("caps: 256 stations (the most recently active kept), 16 AP interfaces, 32 interfaces", function()
  local many = { freq = 5180, clients = {} }
  for i = 1, 300 do
    many.clients[string.format("02:00:5e:31:%02x:%02x", math.floor(i / 256), i % 256)] = { authorized = true, signal = -50 }
  end
  local res = {}
  for i = 1, 300 do res[i] = { mac = string.format("02:00:5E:31:%02X:%02X", math.floor(i / 256), i % 256), inactive = 1000 - i, authorized = true } end
  local saved = ASSOC["phy1-ap0"]; ASSOC["phy1-ap0"] = { results = res }
  local ok, err = pcall(function()
    local doc = run(sim({ clients = { ["phy1-ap0"] = many } }))
    T.eq(count(doc.stations), 256); T.same(doc.truncated, { stations = 303 }, "300 here, 3 on the other interfaces")
    T.ok(doc.stations["02:00:5e:31:01:2c"], "inactive 700 ms: kept"); T.eq(doc.stations["02:00:5e:31:00:01"], nil, "inactive 999 ms: left out")
    T.eq(doc.node.stations, 256)
  end)
  ASSOC["phy1-ap0"] = saved
  assert(ok, err)
  -- 40 interfaces, all AP: 32 looked at, 16 asked about stations
  local devs = {}
  -- (copies: luci.jsonc writes a table it has already written as null)
  for i = 1, 40 do local d = string.format("phy0-ap%02d", i); devs[i] = d; INFO[d] = copy(INFO["phy0-ap0"]); CLIENTS[d] = copy(CLIENTS["phy0-ap0"]); STATUS[d] = copy(STATUS["phy0-ap0"]) end
  ok, err = pcall(function()
    local S = sim({ devices = devs })
    local doc, cache = run(S)
    T.eq(count(cache.ifaces), 32); T.eq(#doc.radios[1].bss, 16)
    local last = json.parse(S.bodies[#S.bodies])
    T.eq(#last, 16 * 3)
  end)
  for i = 1, 40 do local d = string.format("phy0-ap%02d", i); INFO[d], CLIENTS[d], STATUS[d] = nil, nil, nil end
  assert(ok, err)
end)

------------------------------------------------------------------ multi-link (OpenWrt main)
T.test("MLO: an MLD listed once under its MLD address, links by id, address and BSSID", function()
  local mld = fx("hostapd-get-clients-mld.json")
  local c = WH.parse_clients(mld)["02:00:5e:30:00:41"]
  T.eq(c.mld, "02:00:5e:30:ff:a0"); T.eq(c.assoc_link, 1)
  T.same(c.links, { { id = 0, address = "02:00:5e:30:00:42", bssid = "02:00:5e:30:ff:a1" }, { id = 1, address = "02:00:5e:30:00:43", bssid = "02:00:5e:30:ff:a2" } })
  T.eq(c.tx_rate, 5764700000); T.eq(c.signal, -41)
  -- 24.10 / 25.12: no MLD fields at all
  for _, cl in pairs(WH.parse_clients(CLIENTS["phy1-ap0"])) do T.eq(cl.links, nil); T.eq(cl.mld, nil) end
  -- through a poll: a link on one of the access point's BSSIDs gets that radio's band
  local m2 = copy(mld); m2.clients["02:00:5e:30:00:41"].links[1].bssid = "02:00:5e:30:ff:02"
  local doc = run(sim({ clients = { ["phy1-ap0"] = m2 } }))
  local s = doc.stations["02:00:5e:30:00:41"]
  T.eq(s.mld, "02:00:5e:30:ff:a0"); T.eq(s.links[1].band, "5"); T.eq(s.links[2].band, nil); T.eq(s.src, "hostapd")
  -- junk links are dropped
  local j = WH.parse_clients({ clients = { ["02:00:5e:30:00:41"] = { links = { { link_id = 99 }, "x", { link_id = "a" } }, ap_mld_address = "x" } } })
  T.eq(j["02:00:5e:30:00:41"].links, nil); T.eq(j["02:00:5e:30:00:41"].mld, nil)
end)

------------------------------------------------------------------ several nodes claim one device
T.test("pick: newest association beyond 3 s, else the one that heard it last; this router is a peer", function()
  -- the review's ghost: an old entry on the main router, a fresh one on the access point
  local w = A.pick({ { node = "router", assoc_at = 1000 - 3600, seen_at = 1000 - 85 }, { node = "ap2", assoc_at = 1000 - 4, seen_at = 1000 - 0.1 } }, "router")
  T.eq(w.node, "ap2")
  -- both associated within 3 s (a flap, or rounding): the one that heard the station last
  w = A.pick({ { node = "ap1", assoc_at = 100, seen_at = 140 }, { node = "ap2", assoc_at = 102, seen_at = 120 } })
  T.eq(w.node, "ap1")
  -- beyond 3 s, the newer one even if the older one heard it more recently
  w = A.pick({ { node = "ap1", assoc_at = 100, seen_at = 140 }, { node = "ap2", assoc_at = 104, seen_at = 120 } })
  T.eq(w.node, "ap2")
  -- a claim that cannot tell when it associated (hostapd only) competes on last heard: its
  -- seen_at as the poll makes it (the received-packet count moved since the poll before)
  local cl = copy(CLIENTS["phy0-ap0"])
  local S = sim({ iwinfo = false, clients = { ["phy0-ap0"] = cl } })
  local _, cache = run(S, nil, { up = 6000 })
  cl.clients["02:00:5e:30:00:01"].packets.rx = 1300
  local doc = run(S, cache, { up = 7000 })
  local ho = doc.stations["02:00:5e:30:00:01"]
  T.eq(ho.src, "hostapd"); T.eq(ho.assoc_at, nil); T.ok(ho.seen_at)
  w = A.pick({ { node = "router", assoc_at = 7000 - 3600, seen_at = 7000 - 85 }, { node = "ap3", assoc_at = ho.assoc_at, seen_at = ho.seen_at } }, "router")
  T.eq(w.node, "ap3", "the ghost on the router loses to the access point that hears the device now")
  -- a full tie keeps the owner before, then the smallest id
  w = A.pick({ { node = "b", assoc_at = 100, seen_at = 110 }, { node = "a", assoc_at = 100, seen_at = 110 } }, "b"); T.eq(w.node, "b")
  w = A.pick({ { node = "b", assoc_at = 100, seen_at = 110 }, { node = "a", assoc_at = 100, seen_at = 110 } }); T.eq(w.node, "a")
  T.eq(A.pick({}), nil); T.eq(A.pick({ { node = "x" } }).node, "x")
end)

T.test("owners: a change of owner between polls is a roam", function()
  local claims = {
    ["02:00:5e:30:00:01"] = { { node = "router", assoc_at = 10, seen_at = 50 }, { node = "ap1", assoc_at = 40, seen_at = 49 } },
    ["02:00:5e:30:00:02"] = { { node = "ap1", assoc_at = 10, seen_at = 50 } },
    ["02:00:5e:30:00:03"] = { { node = "ap2", assoc_at = 10, seen_at = 50 } },
  }
  local owners, roams = A.owners(claims, { ["02:00:5e:30:00:01"] = "router", ["02:00:5e:30:00:02"] = "ap1" })
  T.same(owners, { ["02:00:5e:30:00:01"] = "ap1", ["02:00:5e:30:00:02"] = "ap1", ["02:00:5e:30:00:03"] = "ap2" })
  T.same(roams, { { mac = "02:00:5e:30:00:01", from = "router", to = "ap1" } }, "a device seen the first time is not a roam")
end)

T.test("addr_ok: a password goes only to the address the access point's MAC holds", function()
  local mac = "02:00:5e:30:ff:00"
  T.eq(A.addr_ok(mac, "10.0.0.2", {}, { ["10.0.0.2"] = { ["br-lan"] = "02:00:5E:30:FF:00" } }), true)
  T.eq(A.addr_ok(mac, "10.0.0.2", { ["10.0.0.2"] = mac }, {}), true, "the collector's map when ARP has nothing yet")
  local ok, why = A.addr_ok(mac, "10.0.0.2", { ["10.0.0.2"] = mac }, { ["10.0.0.2"] = { ["br-lan"] = "02:00:5e:99:99:99" } })
  T.eq(ok, nil); T.match(why, "another device", "ARP, read after connecting, wins over the older map")
  ok, why = A.addr_ok(mac, "10.0.0.2", {}, {}); T.eq(ok, nil); T.match(why, "not seen")
  ok, why = A.addr_ok(nil, "10.0.0.2", { ["10.0.0.2"] = mac }, {}); T.eq(ok, nil); T.match(why, "no MAC")
end)

------------------------------------------------------------------ the sign-in for the access point
-- expected values from `openssl passwd -5 -salt '<rounds=N$>salt' password` (OpenSSL 4.1.1)
T.test("crypt_sha256: Drepper's vectors as OpenSSL computes them, and the minimum rounds", function()
  T.eq(A.crypt_sha256("Hello world!", "saltstring"), "$5$saltstring$5B8vYYiY.CVt1RlTTf8KbXBH3hsxY/GNooZaBBGWEc5")
  T.eq(A.crypt_sha256("000102030405060708090a0b0c0d0eff", "abcdefghijklmnop", 1000),
       "$5$rounds=1000$abcdefghijklmnop$1U4Q/8dCyggj/hYauJZ/n7veeH2Gqpw4eO/1/c0KKvB", "the shape credentials() makes")
  T.eq(A.crypt_sha256("Hello world!", "saltstringsaltstring", 10000),
       "$5$rounds=10000$saltstringsaltst$3xv.VbSHBb41AL9AvLeujZkZRBAwqFMz2.opqey6IcA")
  T.eq(A.crypt_sha256("This is just a test", "toolongsaltstring", 5000),
       "$5$rounds=5000$toolongsaltstrin$Un/5jzAHMgOGZ5.mWJpuVolil07guHPvOW8mGRcvxa5")
  T.eq(A.crypt_sha256("a very much longer text to encrypt.  This one even stretches over morethan one line.", "anotherlongsaltstring", 1400),
       "$5$rounds=1400$anotherlongsalts$Rx.j8H.h8HjEDGomFU8bDkXm3XIUnzyxf12oP84Bnq1")
  T.eq(A.crypt_sha256("the minimum number is still observed", "roundstoolow", 10),
       "$5$rounds=1000$roundstoolow$yfvwcWrQ8l/K0DAWyuPMDNHpIVlTQebY9l/gL972bIC")
  -- what the verification run's image made for "secret5" (rpcd accepted it there)
  T.eq(A.crypt_sha256("secret5", "abcdefgh"), "$5$abcdefgh$AVKsPBNtNFkXXKvvkrPMobKUZbm0i7P2XfVbwGW9BS/")
end)

T.test("credentials: 128 bits from /dev/urandom read inside, a 16-character salt, rounds=1000; no source, none", function()
  local c, c2 = A.credentials(), A.credentials()
  T.match(c.password, "^%x+$"); T.eq(#c.password, 32)
  T.ok(c.password ~= c2.password, "two sign-ins, two passwords")
  T.match(c.hash, "^%$5%$rounds=1000%$[./%w]+%$[./%w]+$"); T.eq(#c.hash:match("^%$5%$rounds=1000%$([^$]+)"), 16)
  T.eq(c.hash, A.crypt_sha256(c.password, c.hash:match("^%$5%$rounds=1000%$([^$]+)"), 1000))
  -- what a caller passes is not used
  local c3 = A.credentials(string.rep("\0", 32))
  T.ok(c3.password ~= string.rep("0", 32))
  -- no /dev/urandom, or a short read: no credentials (never a weaker source)
  local real = io.open
  local ok, err = pcall(function()
    io.open = function(p, m) if p == "/dev/urandom" then return nil end; return real(p, m) end
    local n, why = A.credentials(); T.eq(n, nil); T.eq(why, "no random source")
    io.open = function(p, m)
      if p == "/dev/urandom" then return { read = function() return "short" end, close = function() end } end
      return real(p, m)
    end
    n, why = A.credentials(); T.eq(n, nil); T.eq(why, "no random source")
  end)
  io.open = real
  assert(ok, err)
end)

T.test("setup and removal commands: short lines, fixed text and the checked hash only", function()
  local h = "$5$rounds=1000$abcdefghijklmnop$AVKsPBNtNFkXXKvvkrPMobKUZbm0i7P2XfVbwGW9BS/"
  local cmd = A.setup_command({ hash = h })
  -- OpenWrt's shell keeps 511 characters of a pasted line: every line of every pasted command is
  -- at most MAX_LINE, with no tab (the line editor completes on it) and no carriage return
  local long = A.setup_command({ hash = "$5$rounds=999999999$" .. string.rep("a", 16) .. "$" .. string.rep("b", 43), user = string.rep("u", 32) })
  for _, c in ipairs({ cmd, long, A.removal_command() }) do
    for l in (c .. "\n"):gmatch("([^\n]*)\n") do T.ok(#l <= A.MAX_LINE, #l .. ": " .. l) end
    T.ok(not c:find("[\t\r]"), "no tab or carriage return")
  end
  T.eq(A.MAX_LINE, 200)
  -- a script for `sh -e` in a here-document: nothing runs before the last line is in, and the first
  -- step that fails stops it
  T.eq(cmd:sub(1, 14), "sh -e <<'EOF'\n"); T.eq(cmd:sub(-4), "\nEOF")
  local n = 0; for l in (cmd .. "\n"):gmatch("([^\n]*)\n") do if l == "EOF" then n = n + 1 end end; T.eq(n, 1, "one EOF line, the last")
  T.ok(cmd:find("\nuci set rpcd.lookout.password='" .. h .. "'\n", 1, true))
  T.ok(cmd:find("\nuci set rpcd.lookout.username='lookout'\n", 1, true)); T.ok(cmd:find("\nuci add_list rpcd.lookout.read='lookout-read'\n", 1, true))
  T.ok(cmd:find("\ncat > /usr/share/rpcd/acl.d/lookout-read.json <<'ACL'\n", 1, true))
  T.ok(cmd:find("\ngrep -qxF '/usr/share/rpcd/acl.d/lookout-read.json' /etc/sysupgrade.conf", 1, true), "kept across upgrades, once")
  T.match(cmd, "\n/etc/init%.d/rpcd reload\necho 'lookout: access point ready'\nEOF$")
  -- the ACL inside it is the exact one, and valid JSON as the file gets it
  local acl = cmd:match("<<'ACL'\n(.-)\nACL\n")
  T.eq(acl, A.ACL)
  local v = json.parse(acl)
  T.same(v, { ["lookout-read"] = { description = "Station lists for the main router's dashboard",
    read = { ubus = { ["hostapd.*"] = { "get_clients", "get_status", ":subscribe" }, iwinfo = { "devices", "info", "assoclist" }, system = { "board", "info" } } } } })
  -- only single-quoted text and fixed words: no quote can be closed by a value
  n = 0; for _ in cmd:gmatch("'") do n = n + 1 end; T.eq(n % 2, 0)
  for _, bad in ipairs({ "x", "$5$a'b$c", "$5$a$b; reboot", "$1$$`id`", "$5$a$b\nEOF", string.rep("a", 300) }) do T.eq(A.setup_command({ hash = bad }), nil, bad) end
  T.eq(A.setup_command({ hash = h, user = "root'" }), nil); T.eq(A.setup_command({ hash = h, user = "Lookout" }), nil)
  T.ok(A.setup_command({ hash = "$1$$abcdefghijklmnopqrstuv" }), "uhttpd -m's unsalted MD5 is accepted too")
  -- never root's login (LuCI's), nor another system account's
  for _, u in ipairs({ "root", "admin", "nobody", "daemon", "network" }) do T.eq(A.setup_command({ hash = h, user = u }), nil, u) end
  T.ok(A.setup_command({ hash = h, user = "lookout_attic" }))
  -- pasted on a machine that is not an OpenWrt box with rpcd: the first check fails, it says so
  -- and exits before anything is written
  T.eq(cmd:find("\n[ -f /etc/config/rpcd ] && [ -x /sbin/rpcd ] || { echo '", 1, true), 14, "the check comes first")
  T.ok(cmd:find("echo '" .. A.NOT_HERE .. "' >&2; exit 1; }\nmkdir", 1, true))
  local tmp = T.tmpdir()
  local fake = cmd:gsub("/etc/config/rpcd", tmp .. "/rpcd"):gsub("/usr/share/rpcd", tmp .. "/acl"):gsub("/etc/sysupgrade%.conf", tmp .. "/keep")
  T.writef(tmp .. "/s.sh", fake)
  T.match(T.sh("sh " .. tmp .. "/s.sh 2>&1; echo rc=$?"), "^" .. A.NOT_HERE:gsub("%p", "%%%0") .. "\nrc=1\n$")
  T.ok(not io.open(tmp .. "/acl/acl.d/lookout-read.json"), "nothing written")
  -- a step that fails stops it: nothing after it runs, and no "ready"
  T.writef(tmp .. "/rpcd", "")
  local stop = fake:gsub("%[ %-x /sbin/rpcd %]", "true"):gsub("\nACL\nuci ", "\nACL\nfalse\nuci ")
  T.writef(tmp .. "/f.sh", stop)
  local out = T.sh("sh " .. tmp .. "/f.sh 2>&1; echo rc=$?")
  T.ok(stop:find("\nACL\nfalse\nuci ", 1, true)); T.eq(out, "rc=1\n")
  T.ok(io.open(tmp .. "/acl/acl.d/lookout-read.json"), "the steps before it ran")
  T.ok(not io.open(tmp .. "/keep"), "the steps after it did not")
  -- sysupgrade.conf that does not end in a newline: the path goes on a line of its own
  local keep = cmd:match("\n(%[ ! %-s /etc/sysupgrade%.conf %].-\ngrep[^\n]*)\n")
  T.ok(keep, "the sysupgrade.conf part")
  keep = "set -e\n" .. keep:gsub("/etc/sysupgrade%.conf", tmp .. "/keep")
  T.writef(tmp .. "/k.sh", keep)
  for _, case in ipairs({ { "/etc/keepme", "/etc/keepme\n" }, { "/etc/keepme\n", "/etc/keepme\n" }, { "", "" }, { nil, "" } }) do
    os.remove(tmp .. "/keep")
    if case[1] then T.writef(tmp .. "/keep", case[1]) end
    T.sh("sh " .. tmp .. "/k.sh; sh " .. tmp .. "/k.sh")
    T.eq(T.readf(tmp .. "/keep"), case[2] .. A.ACL_PATH .. "\n", "once, on its own line, from " .. tostring(case[1]))
  end
  -- and the removal's sed takes exactly that line out again
  local sed = A.removal_command():match("\n(sed [^\n]-) 2>/dev/null")
  T.writef(tmp .. "/keep", "/etc/keepme\n" .. A.ACL_PATH .. "\n/etc/other\n")
  T.sh((sed:gsub("/etc/sysupgrade%.conf", tmp .. "/keep")))
  T.eq(T.readf(tmp .. "/keep"), "/etc/keepme\n/etc/other\n")
  os.execute("rm -rf " .. tmp)
  local rm = A.removal_command()
  T.eq(rm:sub(1, 14), "sh -e <<'EOF'\n"); T.eq(rm:sub(-4), "\nEOF")
  T.match(rm, "\nuci %-q delete rpcd%.lookout || :\n"); T.match(rm, "\nrm %-f /usr/share/rpcd/acl%.d/lookout%-read%.json\n")
  T.match(rm, "\nsed %-i"); T.match(rm, "\n/etc/init%.d/rpcd reload\necho 'lookout: sign%-in removed'\nEOF$")
end)

T.test("every command the pages give the owner to paste fits OpenWrt's shell", function()
  -- the router's own shell has the same 511-character line: the fix commands of the checks too
  local DT, PL = require "lookout.doctor_text", require "lookout.platform"
  local n = 0
  for id, whys in pairs(DT.TEXT) do
    if type(whys) == "table" then
      for why, t in pairs(whys) do
        if type(t) == "table" and t.fix and t.fix.cmd then
          for _, mgr in ipairs({ "apk", "opkg" }) do
            local _, fix = DT.say(id, why, PL.install_cmd(mgr, { "ca-bundle", "ca-certificates", "tcpdump-mini", "iw-full" }))
            T.ok(fix.cmd and #fix.cmd <= A.MAX_LINE and not fix.cmd:find("\n"), id .. "." .. why .. ": " .. tostring(fix.cmd)); n = n + 1
          end
        end
      end
    end
  end
  T.ok(n >= 6, "fix commands looked at: " .. n)
  -- the access point's commands: the sign-in and its removal, the pairing (each release form) and unpairing
  local FC = require "lookout.feedc"
  local code = string.rep("ab", 32)
  local cmds = { A.setup_command({ hash = "$5$rounds=1000$" .. string.rep("s", 16) .. "$" .. string.rep("h", 43) }), A.removal_command(), FC.removal_command() }
  for _, v in ipairs({ "0.9.6", "0.9.5", "10.20.30" }) do cmds[#cmds + 1] = FC.setup_command({ code = code, version = v }) end
  cmds[#cmds + 1] = FC.setup_command({ code = code })
  for _, c in ipairs(cmds) do
    T.ok(c and c:sub(1, 14) == "sh -e <<'EOF'\n" and c:sub(-4) == "\nEOF", tostring(c))
    T.eq(c:find("[\t\r]"), nil, "no tab or carriage return")
    for l in (c .. "\n"):gmatch("([^\n]*)\n") do T.ok(#l <= A.MAX_LINE, #l .. ": " .. l) end
  end
end)

------------------------------------------------------------------ the review's findings
T.test("decode: arrays and objects counted before parsing; 512 KB of [] is refused without building it", function()
  local body = "[" .. string.rep("[],", 170000) .. "[]]"
  T.ok(#body <= A.MAX_ANSWER)
  collectgarbage(); collectgarbage()
  local before = collectgarbage("count")
  local v, why = A.decode(body)
  local grew = collectgarbage("count") - before
  T.eq(v, nil); T.eq(why, "answer has too many parts")
  -- (what is left is the counting's string copies, not yet collected; parsing it would be ~45 MB)
  T.ok(grew < 4096, "no tables built (KB): " .. grew)
  T.eq(A.decode(string.rep(" ", A.MAX_ANSWER + 1)), nil)
  -- scalars too: 512 KB of "1," would be 260 000 Lua values
  local ones = "[" .. string.rep("1,", 250000) .. "1]"
  T.ok(#ones <= A.MAX_ANSWER)
  collectgarbage(); collectgarbage()
  before = collectgarbage("count")
  v, why = A.decode(ones)
  T.eq(v, nil); T.eq(why, "answer has too many parts")
  local grew2 = collectgarbage("count") - before
  T.ok(grew2 < 4096, "no values built (KB; parsing it would be ~28 MB): " .. grew2)
  T.eq(#A.decode("[" .. string.rep("1,", A.MAX_VALUES) .. "1]"), A.MAX_VALUES + 1, "up to MAX_VALUES is parsed")
  T.eq(A.decode("[" .. string.rep("1,", A.MAX_VALUES + 1) .. "1]"), nil)
  T.eq(#A.decode("[" .. string.rep("{},", A.MAX_TABLES - 2) .. "{}]"), A.MAX_TABLES - 1, "up to MAX_TABLES is parsed")
  -- in a conversation and in finding access points
  local S = sim(); local _, cache = run(S)
  local doc = run(function() return { status = 200, body = body } end, cache)
  T.eq(doc.state, "invalid"); T.eq(doc.why, "answer has too many parts")
  T.same({ A.classify_probe({ status = 200, body = body }) }, { "not_ubus", 0 })
  -- a real first poll of this simulated access point is far below the bound
  local most = 0
  local S2 = sim()
  local h = S2.handle
  local commas = 0
  S2.handle = function(b)
    local r = h(b); local _, n = r.body:gsub("[%[{]", ""); most = math.max(most, n)
    local _, c = r.body:gsub(",", ""); commas = math.max(commas, c); return r
  end
  run(S2)
  T.ok(most > 50 and most * 10 < A.MAX_TABLES, "5 stations: " .. most)
  T.ok(commas > 200 and commas / 5 * 256 < A.MAX_VALUES, "256 stations at this size fit: " .. commas)
end)

T.test("seen_at for hostapd-only stations: received packets moved since the last poll -> heard at receipt", function()
  local cl = copy(CLIENTS["phy0-ap0"])
  local S = sim({ iwinfo = false, clients = { ["phy0-ap0"] = cl } })
  local doc, cache = run(S, nil, { up = 6000 })
  T.eq(doc.stations["02:00:5e:30:00:01"].seen_at, nil, "first sight: cannot tell")
  T.eq(cache.seen["02:00:5e:30:00:01"].rx, 1201)
  -- moved: heard when the answer about its interface came (the first request, the batch)
  cl.clients["02:00:5e:30:00:01"].packets.rx = 1300
  doc, cache = run(S, cache, { up = 7000 })
  T.near(doc.stations["02:00:5e:30:00:01"].seen_at, 7000.1, 1e-6)
  T.eq(doc.stations["02:00:5e:30:00:04"].seen_at, nil, "unchanged and never moved: unknown")
  -- standing still: keeps when it was last heard
  doc, cache = run(S, cache, { up = 8000 })
  T.near(doc.stations["02:00:5e:30:00:01"].seen_at, 7000.1, 1e-6)
  T.near(cache.seen["02:00:5e:30:00:01"].at, 7000.1, 1e-6)
  -- a counter that went back (a new association, or a wrap) is activity too
  cl.clients["02:00:5e:30:00:01"].packets.rx = 5
  doc = run(S, cache, { up = 9000 })
  T.near(doc.stations["02:00:5e:30:00:01"].seen_at, 9000.1, 1e-6)
  -- with iwinfo, inactive time decides as before
  local d2 = run(sim())
  T.near(d2.stations["02:00:5e:30:00:01"].seen_at, 5000.4 - 0.12, 1e-6)
end)

T.test("carry: a failed poll keeps the last good stations for GRACE seconds", function()
  local good = run(sim())
  T.eq(good.last_ok, good.up)
  local function failed(up) return (run(function() return { err = "refused" } end, nil, { up = up })) end
  local f = A.carry(failed(5100), good)
  T.eq(f.state, "down"); T.eq(f.why, "connection refused", "still says what went wrong")
  T.eq(f.last_ok, good.up); T.eq(count(f.stations), 5); T.eq(f.node.model, "Example AX3000"); T.eq(#f.radios, 2)
  T.eq(f.stations["02:00:5e:30:00:01"].seen_at, good.stations["02:00:5e:30:00:01"].seen_at, "with their own times")
  -- a second failure carries from the same good answer, not from the carried copy's up
  local f2 = A.carry(failed(5250), f)
  T.eq(f2.last_ok, good.up); T.eq(count(f2.stations), 5)
  -- after GRACE, nothing is carried
  local f3 = A.carry(failed(good.up + A.GRACE + 1), f2)
  T.eq(f3.stations, nil); T.eq(f3.last_ok, nil)
  -- a clock that went back (this router restarted) or no document before: nothing
  T.eq(A.carry(failed(10), good).stations, nil); T.eq(A.carry(failed(5100), nil).stations, nil)
  T.eq(A.carry(failed(5100), { last_ok = "x", stations = {} }).stations, nil)
  -- a good poll is never replaced
  local g2 = run(sim(), nil, { up = 5200 })
  T.eq(A.carry(g2, good), g2); T.eq(g2.last_ok, g2.up)
  -- a garbled answer is passing too; an access point that is no longer ours to read is not
  local inv = A.carry(run(function() return { status = 200, body = "<html>" } end, nil, { up = 5100 }), good)
  T.eq(inv.state, "invalid"); T.eq(count(inv.stations), 5)
  for _, resp in ipairs({ { status = 404, body = "" }, { status = 307, body = "" } }) do
    local d = A.carry(run(function() return resp end, nil, { up = 5100 }), good)
    T.ok(d.state == "unsupported" or d.state == "https_only"); T.eq(d.stations, nil, d.state); T.eq(d.node, nil)
  end
  local au = A.carry(run(sim({ password = "other" }), nil, { up = 5100 }), good)
  T.eq(au.state, "auth"); T.eq(au.stations, nil, "auth: given up at once")
  T.eq(A.carry({ state = "moved", up = 5100 }, good).stations, nil, "moved: given up at once")
end)

T.test("owners: a device stays with an access point that stopped answering, for GRACE, unless it associated elsewhere since", function()
  local m = "02:00:5e:30:00:01"
  local ghost = { node = "router", assoc_at = 1000 - 3600, seen_at = 1000 - 85 }
  local owners, roams = A.owners({ [m] = { ghost } }, { [m] = "ap1" }, { down = { ap1 = 1000 }, now = 1100 })
  T.same(owners, { [m] = "ap1" }); T.same(roams, {}, "a missed poll moves nobody")
  owners = A.owners({}, { [m] = "ap1" }, { down = { ap1 = 1000 }, now = 1100 })
  T.same(owners, { [m] = "ap1" }, "held even when nobody claims it")
  owners, roams = A.owners({ [m] = { ghost } }, { [m] = "ap1" }, { down = { ap1 = 1000 }, now = 1000 + A.GRACE + 1 })
  T.same(owners, { [m] = "router" }); T.same(roams, { { mac = m, from = "ap1", to = "router" } }, "after GRACE, it is given up")
  owners = A.owners({}, { [m] = "ap1" }, { down = { ap1 = 1000 }, now = 1000 + A.GRACE + 1 })
  T.same(owners, {})
  -- associated with another access point after ap1 went quiet: a real move, at once
  owners, roams = A.owners({ [m] = { ghost, { node = "ap2", assoc_at = 1010, seen_at = 1090 } } }, { [m] = "ap1" }, { down = { ap1 = 1000 }, now = 1100 })
  T.same(owners, { [m] = "ap2" }); T.same(roams, { { mac = m, from = "ap1", to = "ap2" } })
  -- or heard by one without iwinfo (no assoc_at) after ap1 went quiet: moved too
  owners, roams = A.owners({ [m] = { ghost, { node = "ap3", seen_at = 1050 } } }, { [m] = "ap1" }, { down = { ap1 = 1000 }, now = 1100 })
  T.same(owners, { [m] = "ap3" }); T.same(roams, { { mac = m, from = "ap1", to = "ap3" } })
  -- heard only before ap1 went quiet (or within JITTER of it): still held
  owners = A.owners({ [m] = { ghost, { node = "ap3", seen_at = 1002 } } }, { [m] = "ap1" }, { down = { ap1 = 1000 }, now = 1100 })
  T.same(owners, { [m] = "ap1" })
  -- an access point that answers is not held
  owners = A.owners({ [m] = { ghost } }, { [m] = "ap1" }, { down = {}, now = 1100 })
  T.same(owners, { [m] = "router" })
  -- with carry, the failed access point's own claim is still there and wins as before
  owners, roams = A.owners({ [m] = { ghost, { node = "ap1", assoc_at = 990, seen_at = 999 } } }, { [m] = "ap1" })
  T.same(owners, { [m] = "ap1" }); T.same(roams, {})
end)

T.test("the cache is bound to the access point's MAC and address; forget removes its files", function()
  local MAC, MAC2 = "02:00:5e:30:ff:00", "02:00:5e:30:ff:99"
  local S = sim()
  local _, cache = run(S, nil, { mac = MAC, addr = "10.0.0.2" })
  T.eq(cache.mac, MAC); T.eq(cache.addr, "10.0.0.2"); T.match(cache.session, "^%x+$")
  local stored = json.parse(json.stringify(cache))
  T.eq(A.check_cache(stored, { mac = "02:00:5E:30:FF:00", addr = "10.0.0.2" }).session, cache.session)
  for _, b in ipairs({ { mac = MAC2, addr = "10.0.0.2" }, { mac = MAC, addr = "10.0.0.3" }, {} }) do
    local c = A.check_cache(stored, b)
    T.eq(c.session, nil); T.same(c.ifaces, {}); T.same(c.seen, {})
  end
  T.eq(A.check_cache({ session = cache.session }, { mac = MAC, addr = "10.0.0.2" }).session, nil, "a cache that names no access point")
  -- through a poll: another access point at that address is signed in to afresh; the old session is never sent
  local before = #S.bodies
  local doc, c2, n = run(S, stored, { mac = MAC2, addr = "10.0.0.2" })
  T.eq(doc.state, "ok"); T.eq(n, 4); T.ok(c2.session ~= cache.session); T.eq(c2.mac, MAC2)
  for i = before + 1, #S.bodies do T.ok(not S.bodies[i]:find(cache.session, 1, true), "request " .. i) end
  -- forget
  local tmp = T.tmpdir()
  os.execute("mkdir -p " .. tmp .. "/run/ap " .. tmp .. "/pass")
  for _, p in ipairs({ "/run/ap/attic.json", "/run/ap/attic.session", "/run/ap/attic.session.tmp", "/pass/ap-attic.pass", "/run/ap/other.json",
                      "/pass/ap-attic.token", "/run/ap/attic.cursor", "/run/ap/attic.specs" }) do
    T.writef(tmp .. p, "x")
  end
  local gone = A.forget("attic", tmp .. "/run", tmp .. "/pass")
  table.sort(gone)
  T.same(gone, { tmp .. "/pass/ap-attic.pass", tmp .. "/pass/ap-attic.token", tmp .. "/run/ap/attic.cursor", tmp .. "/run/ap/attic.json",
                 tmp .. "/run/ap/attic.session", tmp .. "/run/ap/attic.session.tmp", tmp .. "/run/ap/attic.specs" })
  T.ok(T.readf(tmp .. "/run/ap/other.json"), "another access point's files stay")
  T.same(A.forget("attic", tmp .. "/run", tmp .. "/pass"), {})
  T.eq(A.forget("../attic", tmp .. "/run"), nil); T.eq(A.forget("attic", tmp .. "/../run"), nil); T.eq(A.forget("attic", "run"), nil)
  os.execute("rm -rf " .. tmp)
end)

T.test("parse_arp and addr_ok: the whole table, the access point's interface column", function()
  local text = "IP address       HW type     Flags       HW address            Mask     Device\n"
    .. "10.0.0.2         0x1         0x2         02:00:5E:30:FF:00     *        br-lan\n"
    .. "10.0.0.2         0x1         0x2         02:00:5e:99:99:99     *        wg0\n"
    .. "10.0.0.3         0x1         0x0         00:00:00:00:00:00     *        br-lan\n"
    .. "10.0.0.4         0x1         0x2         02:00:5e:30:ff:04     *        ../x\n"
  local t = A.parse_arp(text)
  T.same(t, { ["10.0.0.2"] = { ["br-lan"] = "02:00:5e:30:ff:00", wg0 = "02:00:5e:99:99:99" } })
  local mac = "02:00:5e:30:ff:00"
  T.eq(A.addr_ok(mac, "10.0.0.2", {}, t, "br-lan"), true, "its own interface's entry")
  local ok, why = A.addr_ok(mac, "10.0.0.2", {}, t, "wg0"); T.eq(ok, nil); T.match(why, "another device")
  ok, why = A.addr_ok(mac, "10.0.0.2", {}, t); T.eq(ok, nil); T.match(why, "another device", "no interface given: every entry must agree")
  ok, why = A.addr_ok(mac, "10.0.0.2", { ["10.0.0.2"] = mac }, t, "eth9")
  T.eq(ok, nil, "in ARP on other interfaces only: refused, the collector's map is not asked"); T.match(why, "another interface")
  T.eq(A.addr_ok(mac, "10.0.0.9", { ["10.0.0.9"] = mac }, t, "br-lan"), true, "not in ARP at all: the collector's map")
  -- a table bigger than the old 64 KB read: the entry at the end is found
  local big = { "IP address       HW type     Flags       HW address            Mask     Device" }
  for i = 1, 2000 do big[#big + 1] = string.format("10.1.%d.%d      0x1         0x2         02:00:5e:40:%02x:%02x     *        br-lan", math.floor(i / 250), i % 250, math.floor(i / 256), i % 256) end
  big[#big + 1] = "10.0.0.2         0x1         0x2         02:00:5e:30:ff:00     *        br-lan"
  local bt = table.concat(big, "\n") .. "\n"
  T.ok(#bt > 65536)
  T.eq(A.addr_ok(mac, "10.0.0.2", {}, A.parse_arp(bt), "br-lan"), true)
end)

T.test("MLO links: at most 15 per station, each link id once (the wifi probe's parser and this one)", function()
  local links = {}
  for r = 1, 3 do for id = 0, 14 do links[#links + 1] = { link_id = id, address = string.format("02:00:5e:30:%02x:%02x", r, id), bssid = "02:00:5e:30:ff:02" } end end
  links[#links + 1] = { link_id = 15 }
  local c = WH.parse_clients({ clients = { ["02:00:5e:30:00:41"] = { links = links, ap_mld_address = "02:00:5e:30:ff:a0", assoc_link_id = 2 } } })["02:00:5e:30:00:41"]
  T.eq(#c.links, 15)
  local ids = {}
  for _, l in ipairs(c.links) do T.ok(not ids[l.id], "id " .. l.id .. " once"); ids[l.id] = true end
  T.eq(c.links[1].address, "02:00:5e:30:01:00", "a repeated id keeps its first entry")
  -- this module checks again whatever the probe's parser hands it
  local real = WH.parse_clients
  local ok, err = pcall(function()
    WH.parse_clients = function()
      local l = {}
      for i = 1, 40 do l[i] = { id = i % 20, address = "02:00:5e:30:00:42" } end
      return { ["02:00:5e:30:00:41"] = { authorized = true, links = l, mld = "02:00:5e:30:ff:a0", assoc_link = 99 } }
    end
    local doc = run(sim())
    local s = doc.stations["02:00:5e:30:00:41"]
    T.eq(#s.links, 15); T.eq(s.assoc_link, nil, "link id out of range"); T.eq(s.mld, "02:00:5e:30:ff:a0")
    local seen = {}
    for _, l in ipairs(s.links) do T.ok(l.id <= 14 and not seen[l.id]); seen[l.id] = true end
  end)
  WH.parse_clients = real
  assert(ok, err)
end)

------------------------------------------------------------------ speeds, end to end
T.test("speeds: two polls of the access point -> apfeed -> devices -> the state document, rate source ap", function()
  local PH, ID = "02:00:5e:30:00:03", "0a0b0c0d"   -- on phy1-ap0, listed by hostapd and iwinfo
  local doc1, cache = run(sim())
  T.eq(doc1.stations[PH].read_at, 5000.4, "when its counters arrived (the fourth request)"); T.eq(doc1.stations[PH].read_ap, 86400)
  -- 10 s later on both clocks: 156.25 MB sent to it (125 Mbit/s), 6.25 MB from it, the same association
  local clients, assoc, info = copy(CLIENTS), copy(ASSOC), copy(SYSINFO)
  info.uptime = info.uptime + 10
  for _, l in pairs(assoc) do for _, r in ipairs(l.results or {}) do r.connected_time = r.connected_time + 10 end end
  local c = clients["phy1-ap0"].clients[PH]
  c.bytes = { rx = c.bytes.rx + 6250000, tx = c.bytes.tx + 156250000 }
  local doc2 = run(sim({ clients = clients, assoc = assoc, sysinfo = info }), cache, { up = 5010.1 })   -- (a new session: sign-in, then the counters with the third request)
  local s2 = doc2.stations[PH]
  T.eq(s2.tx_bytes, 920000500 + 156250000, "hostapd's counters"); T.ok(math.abs(s2.read_at - 5010.4) < 1e-6); T.eq(s2.read_ap, 86410)
  T.eq(s2.assoc_id, doc1.stations[PH].assoc_id, "the same association")
  -- the collector: the two answers one after the other
  package.loaded["lookout.apfeed"] = nil
  local F = require "lookout.apfeed"
  local tmp = T.tmpdir()
  local clock = 5000.4
  F.init({ cfg = { run_dir = tmp, base = tmp } }, { on = true, run = tmp, base = tmp, exec = function() end, mono = function() return clock end, event = function() end })
  doc1.id, doc2.id = ID, ID
  local t = 1800000000
  local ctx = { now = t, mac2ip = { [PH] = "10.0.0.33" } }
  F.state.aps[ID] = { name = "Attic", fails = 0, doc = doc1, ever = true }
  T.eq(F.merge(5001, {}, ctx)[PH].ap_down, nil, "one answer: no speed yet")
  F.state.aps[ID].doc = doc2
  local st = F.merge(5011, {}, ctx)
  T.eq(st[PH].ap_down, 125000000); T.eq(st[PH].ap_up, 5000000)
  -- devices.lua and normalize.lua: the device's speed, its source and its sparkline
  local Days = require "lookout.analytics.days"
  local day = Days.DAY
  local ok, err = pcall(function()
    local L = { cfg = { run_dir = tmp, data_dir = tmp, base = tmp, oneshot = true, quirks = {} }, names = {}, ip2name = {}, blocked = {},
                mac2ip = { [PH] = "10.0.0.33" }, flowrate = { ["10.0.0.33"] = { down = 1000, up = 10 } }, rad = {}, lans = {} }
    require("lookout.sync.queue").init(L)
    L.P = require("lookout.analytics.history").load(tmp)
    require("lookout.analytics.events").init(L)
    Days.init(L)
    require("lookout.analytics.insights").init(L)
    require("lookout.analytics.blackbox").init(L)
    L.live = { spark = {}, devspark = {}, sigwarn = {}, heavy = {}, present = {}, lastip = {}, retry = {} }
    L.prev = { t = 0 }
    local DV = require "lookout.analytics.devices"
    DV.init(L)
    local d
    L.prev.st = {}
    for _, x in ipairs(DV.step(t, 10, st)) do if x.mac == PH then d = x end end
    T.eq(d.rsrc, "ap", "before this router's connection counters, which miss what the hardware forwards")
    local e = require("lookout.normalize").wifi_device(L, d, false)
    T.eq(e.rate_src, "ap"); T.eq(e.down_bps, 125000000); T.eq(e.up_bps, 5000000)
    T.eq(e.link.node, ID); T.eq(e.spark_down_mbps[#e.spark_down_mbps], 125, "the sparkline")
    -- everything per device that the speed feeds: this minute (activity, online minutes), data
    -- today, the 15-min activity bucket, Top devices, the heavy-download line
    local H = require "lookout.analytics.history"
    T.eq(H.minute.dev[PH].d, 125000000 * 10 / 8); T.eq(H.minute.dev[PH].u, 5000000 * 10 / 8)
    T.eq(Days.daydev(PH).b, 130000000 * 10 / 8, "data today")
    T.ok((L.P.dev[PH].act[#L.P.dev[PH].act] or 0) > 0, "the 24-hour activity line")
    T.eq(require("lookout.analytics.insights").q.bsince[PH], 130000000 * 10 / 8, "Top devices")
    local heavy
    for _, ev in ipairs(L.P.events) do if ev[2] == PH and tostring(ev[4]):match("Heavy download: 125 Mbps") then heavy = true end end
    T.ok(heavy, "the heavy-download line")
    -- its answer goes stale (no poll for 30 s): this router's connection counters again
    clock = 5040
    local st3 = F.merge(5040, {}, ctx)
    T.eq(st3[PH].ap_down, nil)
    for _, x in ipairs(DV.step(t + 30, 2, st3)) do if x.mac == PH then d = x end end
    T.eq(d.rsrc, "flows"); T.eq(d.down, 1000)
  end)
  Days.DAY = day
  os.execute("rm -rf " .. tmp)
  assert(ok, err)
end)
