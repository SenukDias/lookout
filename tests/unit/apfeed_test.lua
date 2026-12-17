-- Access points that share their station lists (Round C): lib/lookout/apfeed.lua (when each is
-- asked, the background round and what it wrote, the merge with this router's own stations, owners,
-- roams, devices held while their access point fails, the node fields and the banner), the actions
-- behind Settings › Access points (ap_setup, ap_check, ap_unlink, ap_remove's sign-in), nodes.lua's
-- side (ubus_list, ubus_state, the merged node) and what normalize.lua puts in the state document.
local T = ...
local sys = require "lookout.sys"
local C = require "lookout.commands"
local A = require "lookout.aps"
local json = sys.json

local function fresh(name)
  package.loaded[name] = nil
  local m = require(name)
  return m
end

local ID, ID2 = "0a0b0c0d", "0e0f1011"
local APMAC, APMAC2 = "02:00:5e:00:00:0a", "02:00:5e:00:00:0b"
local PHONE, LAPTOP, TV = "02:00:5e:00:00:77", "02:00:5e:00:00:78", "02:00:5e:00:00:79"

-- a collector's view of apfeed: a temp run directory, a clock, a fake exec that records the line
local function rig(o)
  o = o or {}
  local F = fresh("lookout.apfeed")
  local tmp = o.tmp or T.tmpdir()
  local R = { tmp = tmp, cmds = {}, events = {}, clock = 0, F = F }
  F.init({ cfg = { run_dir = tmp, base = tmp } }, { on = o.on ~= false, run = tmp, base = tmp, pass_dir = tmp .. "/pass", idle = o.idle,
    mono = function() return R.clock end,
    exec = function(cmd) R.cmds[#R.cmds + 1] = cmd; if R.answer then R.answer(cmd) end end,
    event = function(who, kind, text) R.events[#R.events + 1] = { who, kind, text } end })
  R.tick = function(m, live, list) R.clock = m; F.tick(os.time(), live ~= false, list) end
  return R
end
local function ap_entry(id, name, mac, addr) return { id = id or ID, name = name or "Upstairs", mac = mac or APMAC, addr = addr or "10.0.0.2", how = "neigh", user = "lookout", port = 80 } end

-- an answer as ap-poll.lua writes it (aps.lua C:result)
local function doc(o)
  o = o or {}
  local up = o.up or 0
  local d = { v = 1, id = o.id or ID, t = o.t or (os.time() - 1), up = up, state = o.state or "ok", why = o.why }
  if d.state == "ok" or o.stations then
    d.last_ok = o.last_ok or up
    d.node = { uptime_s = 7200, load1 = 0.25, mem_total_bytes = 256e6, mem_avail_bytes = 150e6, firmware = "OpenWrt 24.10.4", model = "Example AP" }
    d.radios = { { id = "phy0", phy = "phy0", band = "2.4", channel = 6, busy_pct = 41, bss = { { ifname = "phy0-ap0", ssid = "Home", bssid = "02:00:5e:00:10:00" } } },
                 { id = "phy1", phy = "phy1", band = "5", channel = 44, width_mhz = 80, busy_pct = 23, bss = { { ifname = "phy1-ap0", ssid = "Home", bssid = "02:00:5e:00:10:01" } } } }
    d.stations = o.stations or {}
  end
  return d
end
local function sta(o)
  local s = { ifname = "phy1-ap0", radio = "phy1", ssid = "Home", band = "5", channel = 44, signal = -58, noise = -95, tx_rate = 866000, rx_rate = 650000,
              connected_s = 100, inactive_ms = 200, standard = "ax", tx_packets = 1000, tx_retries = 10, tx_failed = 0, assoc_id = 7000 }
  for k, v in pairs(o or {}) do s[k] = v end
  return s
end
-- an access point's run state, its last answer read (what finish_round leaves); ever: it has
-- answered with its devices before (false: set up, never answered yet)
local function have(F, id, name, d, ever) F.state.aps[id] = { name = name, fails = d.state == "ok" and 0 or 1, doc = d, polled = os.time(), ever = ever ~= false } end

------------------------------------------------------------------ the schedule
T.test("apfeed: the wait grows after failed polls; due follows the clock, a check and whether anyone looks", function()
  local F = fresh("lookout.apfeed")
  T.eq(F.wait(0), 10); T.eq(F.wait(nil), 10); T.eq(F.wait(1), 10); T.eq(F.wait(2), 30); T.eq(F.wait(3), 60); T.eq(F.wait(4), 120)
  T.eq(F.wait(5), 300); T.eq(F.wait(50), 300, "never slower than 5 min")
  T.eq(F.due({}, 0, true), true, "never asked: now")
  T.eq(F.due({ check = true, next = 1e9 }, 0, false, false), true, "the owner's Check: at once, idle polling off or not")
  T.eq(F.due({ next = 0 }, 100, false, false), false, "nobody looking, idle polling off: not asked")
  T.eq(F.due({ next = 0 }, 100, false, nil), true)
  T.eq(F.due({ next = 100 }, 50, true), false)
  T.eq(F.due({ next = 100 }, 100, true), true)
  T.eq(F.due({ next = 100, fails = 0, ok_m = 40 }, 50, true), true, "an idle-paced one is asked at the watched pace once someone looks")
  T.eq(F.due({ next = 100, fails = 0, ok_m = 45 }, 50, true), false)
  T.eq(F.due({ next = 100, fails = 2, ok_m = 0 }, 50, true), false, "a failing one keeps its back-off")
end)

T.test("apfeed: the job holds only checked values; neighbour evidence only from the table or the leases", function()
  local F = fresh("lookout.apfeed")
  local j = F.job({ ap_entry(), { id = "../x", name = "Bad", mac = APMAC2, addr = "10.0.0.3" }, { id = ID2, name = "No address", mac = APMAC2 },
                    { id = "0c0c0c0c", name = "Typed", mac = "02:00:5e:00:00:0c", addr = "10.0.0.4", how = "memory", dev = "br-lan; reboot" },
                    { id = "0d0d0d0d", name = "Leased", mac = "02:00:5e:00:00:0d", addr = "10.0.0.5", how = "lease", dev = "br-lan", port = 8080 } },
                  { run = "/tmp/run", pass_dir = "/etc/lookout" })
  T.eq(#j.aps, 3); T.eq(j.run, "/tmp/run"); T.eq(j.pass_dir, "/etc/lookout"); T.eq(j.deadline_s, F.DEADLINE_S)
  T.same(j.aps[1], { id = ID, addr = "10.0.0.2", port = 80, mac = APMAC, user = "lookout" })
  T.eq(j.aps[2].dev, nil, "a bad interface name is left out")
  T.eq(j.aps[3].dev, "br-lan"); T.eq(j.aps[3].port, 8080)
  T.same(j.neigh, { ["10.0.0.2"] = APMAC, ["10.0.0.5"] = "02:00:5e:00:00:0d" }, "a remembered or typed address is no evidence")
  T.eq(F.job({}, {}), nil)
  local many = {}
  for i = 1, 12 do many[i] = { id = string.format("%08x", i), name = "AP", mac = string.format("02:00:5e:00:01:%02x", i), addr = "10.0.0." .. (10 + i) } end
  T.eq(#F.job(many, {}).aps, F.MAX, "at most 8 a round")
end)

T.test("apfeed: the background line writes its output only when done; odd paths give none", function()
  local F = fresh("lookout.apfeed")
  T.eq(F.cmd("/usr/share/lookout", "/tmp/lookout/ap/job.json", "/tmp/lookout/ap/round.1"),
       "(lua /usr/share/lookout/ap-poll.lua /tmp/lookout/ap/job.json > /tmp/lookout/ap/round.1.tmp 2>/dev/null; mv /tmp/lookout/ap/round.1.tmp /tmp/lookout/ap/round.1) </dev/null >/dev/null 2>&1 &")
  T.eq(F.cmd("/usr/share/lookout", "/tmp/x;reboot", "/tmp/o"), nil)
  T.eq(F.cmd("/usr/share/lookout", "/tmp/../etc/job", "/tmp/o"), nil)
  T.eq(F.cmd("relative", "/tmp/j", "/tmp/o"), nil)
end)

------------------------------------------------------------------ the round
T.test("apfeed (collector): a round starts in the background, is read back the next cycle, and a Check asks at once", function()
  local R = rig()
  R.answer = function(cmd)
    local out = cmd:match("> (%S+)%.tmp ")
    T.writef(R.tmp .. "/ap/" .. ID .. ".json", json.stringify(doc({ up = R.clock, stations = { [PHONE] = sta() } })))
    T.writef(out, ID .. " ok\n")
  end
  R.tick(0, true, { ap_entry() })
  T.eq(#R.cmds, 1); T.match(R.cmds[1], "ap%-poll%.lua " .. R.tmp:gsub("%-", "%%-") .. "/ap/job%.json")
  local job = json.parse(T.readf(R.tmp .. "/ap/job.json"))
  T.eq(job.aps[1].id, ID); T.eq(job.pass_dir, R.tmp .. "/pass"); T.eq(job.neigh["10.0.0.2"], APMAC)
  T.ok(R.F.state.round, "a round is out")
  R.tick(2, true, { ap_entry() })
  local a = R.F.state.aps[ID]
  T.eq(R.F.state.round, nil); T.eq(a.doc.state, "ok"); T.eq(a.fails, 0); T.eq(a.next, 12, "watched: every 10 s")
  T.eq(#R.cmds, 1, "not due again yet")
  R.tick(5, true, { ap_entry() }); T.eq(#R.cmds, 1)
  T.writef(R.tmp .. "/ap/" .. ID .. ".check", "1")
  R.tick(6, true, { ap_entry() })
  T.eq(#R.cmds, 2, "the owner's Check: asked at once")
  T.eq(sys.stat(R.tmp .. "/ap/" .. ID .. ".check"), nil, "the marker is taken")
  R.tick(8, false, { ap_entry() })
  T.eq(a.next, 8 + R.F.IDLE, "nobody looking: once a minute")
  R.tick(9, true, {})
  T.eq(R.F.state.aps[ID], nil, "one no longer on the list leaves its state behind")
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed (collector): a round not finished in time is given up; its access points count as not answering, then back off", function()
  local R = rig()
  R.tick(0, true, { ap_entry() })
  T.eq(#R.cmds, 1)
  R.tick(10, true, { ap_entry() }); T.ok(R.F.state.round, "still waited for"); T.eq(#R.cmds, 1)
  R.tick(21, true, { ap_entry() })
  local a = R.F.state.aps[ID]
  T.eq(R.F.state.round, nil); T.eq(a.doc.state, "down"); T.eq(a.fails, 1); T.eq(a.next, 31)
  T.eq(R.F.node(ID, os.time()).state, "down")
  -- a second failure waits longer
  R.tick(31, true, { ap_entry() }); T.eq(#R.cmds, 2)
  R.tick(52, true, { ap_entry() }); T.eq(a.fails, 2); T.eq(a.next, 52 + 30)
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed (collector): a missed poll after a good one keeps its stations (stale), an answer that says nothing is invalid", function()
  local R = rig()
  local n = 0
  R.answer = function(cmd)
    n = n + 1
    local out = cmd:match("> (%S+)%.tmp ")
    if n == 1 then T.writef(R.tmp .. "/ap/" .. ID .. ".json", json.stringify(doc({ up = R.clock, stations = { [PHONE] = sta() } }))); T.writef(out, ID .. " ok\n")
    elseif n == 3 then T.writef(out, "") end   -- done, but nothing new written for it
  end
  R.tick(0, true, { ap_entry() }); R.tick(2, true, { ap_entry() })
  R.tick(12, true, { ap_entry() }); R.tick(33, true, { ap_entry() })   -- the second round: given up
  local a = R.F.state.aps[ID]
  T.eq(a.doc.state, "down"); T.ok(a.doc.stations and a.doc.stations[PHONE], "carried for aps.GRACE")
  T.eq(R.F.node(ID, os.time()).state, "stale")
  R.tick(43, true, { ap_entry() }); R.tick(44, true, { ap_entry() })
  T.eq(a.doc.state, "down", "a run that wrote nothing for it: this router's failure")
  T.eq(a.doc.code, "helper"); T.ok(a.doc.stations and a.doc.stations[PHONE], "its devices carried as after a missed answer")
  local nd = R.F.node(ID, os.time())
  T.eq(nd.state, "stale"); T.eq(nd.code, "helper")
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed (collector): an answer is this round's by the uptime it was written at, whatever the wall clock did", function()
  local R = rig()
  local n = 0
  R.answer = function(cmd)
    n = n + 1
    local out = cmd:match("> (%S+)%.tmp ")
    -- 1: the wall clock stepped back an hour since the round began, the uptime is this round's
    -- 2: a wall-clock time from this round but written before it began (uptime): an old one
    local d = n == 1 and doc({ up = R.clock, t = os.time() - 3600, stations = { [PHONE] = sta() } })
           or doc({ up = R.clock - 5, t = os.time() + 5, stations = { [LAPTOP] = sta() } })
    T.writef(R.tmp .. "/ap/" .. ID .. ".json", json.stringify(d)); T.writef(out, ID .. " ok\n")
  end
  R.tick(100, true, { ap_entry() }); R.tick(102, true, { ap_entry() })
  local a = R.F.state.aps[ID]
  T.eq(a.doc.state, "ok", "taken: written during this round"); T.ok(a.doc.stations[PHONE])
  R.tick(112, true, { ap_entry() }); R.tick(114, true, { ap_entry() })
  T.eq(a.doc.code, "helper", "not taken: written before the round began"); T.eq(a.doc.stations[LAPTOP], nil)
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed (collector): one not asked (no address; idle polling off, nobody looking) keeps its list only for aps.GRACE", function()
  local R = rig({ idle = false })
  local F = R.F
  local x = ap_entry(); x.addr = nil
  R.tick(0, true, { x })
  have(F, ID, "Upstairs", doc({ up = 0, stations = { [PHONE] = sta() } })); F.merge(0, {}, { now = 1000 })
  R.tick(A.GRACE, true, { x })
  T.eq(F.state.aps[ID].doc.state, "ok", "within aps.GRACE: as it was"); T.eq(#R.cmds, 0, "no address: not asked")
  R.tick(A.GRACE + 1, true, { x })
  local a = F.state.aps[ID]
  T.eq(a.doc.state, "down"); T.eq(a.doc.code, "not_asked"); T.eq(a.doc.last_ok, 0); T.eq(a.doc.stations, nil)
  local nd = F.node(ID, os.time())
  T.eq(nd.state, "stale"); T.eq(nd.code, "not_asked")
  local out = F.merge(A.GRACE + 1, {}, { mac2ip = { [PHONE] = "10.0.0.77" }, now = 2000 })
  T.ok(out[PHONE] and out[PHONE].held, "its devices held as for one that stopped answering, then they go")
  T.eq(F.feed_ok(ID), false)
  R.tick(A.GRACE + 50, true, { x }); T.eq(a.doc.up, A.GRACE + 1, "aged once, not again")
  -- with an address, idle polling off and nobody looking: the same cut-off; someone looks: asked
  have(F, ID, "Upstairs", doc({ up = 1000, stations = { [PHONE] = sta() } }))
  F.state.aps[ID].next = 0
  R.tick(1000 + A.GRACE + 1, false, { ap_entry() })
  T.eq(F.state.aps[ID].doc.code, "not_asked"); T.eq(#R.cmds, 0)
  have(F, ID, "Upstairs", doc({ up = 2000, stations = { [PHONE] = sta() } }))
  F.state.aps[ID].next = 0
  R.tick(2000 + A.GRACE + 1, true, { ap_entry() })
  T.eq(#R.cmds, 1, "someone looks: asked"); T.eq(F.state.aps[ID].doc.state, "ok", "not aged while it is asked")
  -- a failing one with an address keeps its own outcome (down, not not_asked)
  local R2 = rig()
  have(R2.F, ID, "Upstairs", { v = 1, id = ID, state = "down", up = 0, last_ok = 0 })
  R2.F.state.aps[ID].fails, R2.F.state.aps[ID].next = 4, 1e9
  R2.tick(A.GRACE + 10, true, { ap_entry() })
  T.eq(R2.F.state.aps[ID].doc.code, nil)
  os.execute("rm -rf " .. R.tmp .. " " .. R2.tmp)
end)

T.test("apfeed (collector): a refused sign-in before any good answer is the setup command not run yet, not the banner", function()
  local R = rig()
  local n = 0
  R.answer = function(cmd)
    n = n + 1
    local out = cmd:match("> (%S+)%.tmp ")
    local d = (n == 1 or n == 3) and { v = 1, id = ID, t = os.time(), up = R.clock, state = "auth", why = "sign-in refused" } or doc({ up = R.clock })
    T.writef(R.tmp .. "/ap/" .. ID .. ".json", json.stringify(d)); T.writef(out, ID .. " " .. d.state .. "\n")
  end
  R.tick(0, true, { ap_entry() }); R.tick(2, true, { ap_entry() })
  T.eq(R.F.node(ID, os.time()).state, "setup"); T.same(R.F.health(), {}, "no banner: it never shared its devices")
  T.eq(sys.stat(R.tmp .. "/ap/" .. ID .. ".ever"), nil)
  T.eq(R.F.state.seen, nil, "no unused state")
  R.F.state.aps[ID].next = 0; R.tick(20, true, { ap_entry() }); R.tick(22, true, { ap_entry() })
  T.eq(R.F.node(ID, os.time()).state, "ok"); T.ok(sys.stat(R.tmp .. "/ap/" .. ID .. ".ever"), "kept across a restart")
  R.F.state.aps[ID].next = 0; R.tick(40, true, { ap_entry() }); R.tick(42, true, { ap_entry() })
  T.eq(R.F.node(ID, os.time()).state, "auth", "after a good answer: its sign-in went away")
  T.eq(R.F.health()[1].id, "ap_feed")
  -- a restarted collector reads the marker
  local R2 = rig({ tmp = R.tmp })
  R2.tick(0, false, { ap_entry() })
  T.eq(R2.F.state.aps[ID].ever, true)
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed (collector): after this router restarts (the run directory empty) a refused sign-in still reads as one that went away", function()
  local R = rig()
  os.execute("mkdir -p " .. R.tmp .. "/pass")
  local n = 0
  R.answer = function(cmd)
    n = n + 1
    local out = cmd:match("> (%S+)%.tmp ")
    local d = n == 1 and doc({ up = R.clock }) or { v = 1, id = ID, t = os.time(), up = R.clock, state = "auth", why = "sign-in refused" }
    T.writef(R.tmp .. "/ap/" .. ID .. ".json", json.stringify(d)); T.writef(out, ID .. " " .. d.state .. "\n")
  end
  R.tick(0, true, { ap_entry() }); R.tick(2, true, { ap_entry() })
  T.eq(R.F.node(ID, os.time()).state, "ok")
  local kept = R.tmp .. "/pass/ap-" .. ID .. ".ever"
  T.eq(T.readf(kept), "1\n", "kept next to its password")
  T.writef(kept, "kept\n")
  R.F.state.aps[ID].next = 0; R.tick(20, true, { ap_entry() }); R.tick(22, true, { ap_entry() })
  -- the reboot: /tmp is empty, the collector starts again
  os.execute("rm -rf " .. R.tmp .. "/ap")
  local R2 = rig({ tmp = R.tmp }); R2.answer = R.answer
  R2.tick(0, true, { ap_entry() }); R2.tick(2, true, { ap_entry() })
  T.eq(R2.F.node(ID, os.time()).state, "auth", "not the setup command never run")
  T.eq(R2.F.health()[1].id, "ap_feed", "the banner says it stopped sharing")
  T.eq(T.readf(kept), "kept\n", "written once, never again")
  -- removed: the marker goes with the password
  A.forget(ID, R.tmp, R.tmp .. "/pass"); T.eq(sys.stat(kept), nil)
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: a quiet device on an access point takes its address from this router's lease, never another device's", function()
  local F = fresh("lookout.apfeed")
  local st = { [PHONE] = { node = ID }, [LAPTOP] = { node = ID }, [TV] = { node = ID, held = true }, ["02:00:5e:00:00:7a"] = {} }
  local mac2ip, ip2mac = { [LAPTOP] = "10.0.0.78" }, { ["10.0.0.78"] = LAPTOP, ["10.0.0.99"] = "02:00:5e:00:00:99" }
  F.lease_fill(st, mac2ip, ip2mac, { [PHONE] = "10.0.0.77", [LAPTOP] = "10.0.0.50", [TV] = "10.0.0.79", ["02:00:5e:00:00:7a"] = "10.0.0.80" })
  T.eq(mac2ip[PHONE], "10.0.0.77"); T.eq(ip2mac["10.0.0.77"], PHONE)
  T.eq(mac2ip[LAPTOP], "10.0.0.78", "a neighbour entry wins"); T.eq(mac2ip[TV], nil, "held: its access point does not answer")
  T.eq(mac2ip["02:00:5e:00:00:7a"], nil, "only an access point's station")
  local st2, m2 = { ["02:00:5e:00:00:7b"] = { node = ID } }, {}
  F.lease_fill(st2, m2, { ["10.0.0.99"] = "02:00:5e:00:00:99" }, { ["02:00:5e:00:00:7b"] = "10.0.0.99" })
  T.eq(m2["02:00:5e:00:00:7b"], nil, "the address is another device's now")
  F.lease_fill(st2, m2, {}, nil); T.same(m2, {})
end)

T.test("apfeed: coverage reads how strongly an access point hears a phone from its last good answer", function()
  local F = fresh("lookout.apfeed")
  local tmp = T.tmpdir(); os.execute("mkdir -p " .. tmp .. "/ap")
  local function put(id, d) T.writef(tmp .. "/ap/" .. id .. ".json", json.stringify(d)) end
  put(ID, doc({ up = 100, stations = { [PHONE] = sta({ signal = -61, assoc_at = 50, tx_rate = 866000000 }) } }))
  put(ID2, doc({ id = ID2, up = 104, stations = { [PHONE] = sta({ signal = -70, band = "2.4", assoc_at = 40 }), [LAPTOP] = sta({ uplink = true }) } }))
  local h = F.heard(tmp, PHONE, 106)
  T.eq(h.node, ID, "the newest association"); T.eq(h.signal, -61); T.eq(h.band, "5"); T.eq(h.tx_rate, 866000000); T.eq(h.age_s, 6)
  T.eq(F.heard(tmp, LAPTOP, 106), nil, "an uplink is not a phone")
  T.eq(F.heard(tmp, PHONE, 100 + F.HEARD_S + 2).node, ID2, "an answer older than HEARD_S is not read")
  T.eq(F.heard(tmp, PHONE, 104 + F.HEARD_S + 1), nil)
  put(ID, { v = 1, id = ID, up = 105, state = "auth" })
  T.eq(F.heard(tmp, PHONE, 106).node, ID2, "only good answers")
  T.eq(F.heard(tmp, TV, 106), nil); T.eq(F.heard(nil, PHONE, 106), nil)
  os.execute("rm -rf " .. tmp)
end)

T.test("apfeed: what an access point's answer says about itself (its BSSIDs, a feeder's own MACs, its host name)", function()
  local R = rig()
  local d = doc({ up = 0 }); d.node.hostname = "OpenWrt"; d.node.macs = { "02:00:5e:00:10:0f" }
  R.F.state.aps[ID] = { doc = d }
  local o = R.F.own()[ID]
  T.eq(o.host, "OpenWrt"); T.ok(o.bss["02:00:5e:00:10:00"] and o.bss["02:00:5e:00:10:01"]); T.ok(o.macs["02:00:5e:00:10:0f"])
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed (collector): checked is the start of the round a Check asked for, never an earlier one", function()
  local R = rig()
  local pending
  R.answer = function(cmd) pending = cmd:match("> (%S+)%.tmp ") end
  local function done() T.writef(R.tmp .. "/ap/" .. ID .. ".json", json.stringify(doc({ up = R.clock }))); T.writef(pending, ID .. " ok\n") end
  R.tick(0, true, { ap_entry() })
  -- the owner presses Check while that round is out
  local asked = os.time()
  T.writef(R.tmp .. "/ap/" .. ID .. ".check", "1")
  done(); R.tick(2, true, { ap_entry() })
  T.eq(R.F.node(ID, os.time()).state, "ok"); T.eq(R.F.node(ID, os.time()).checked, nil, "the round out already is not the Check's")
  T.ok(R.F.state.round, "the Check's round starts at once")
  local started = R.F.state.round.t
  done(); R.tick(3, true, { ap_entry() })
  local nd = R.F.node(ID, os.time())
  T.eq(nd.checked, started); T.ok(nd.checked >= asked, "asked <= checked: the page knows this answer is the Check's")
  R.F.state.aps[ID].next = 0; R.tick(20, true, { ap_entry() }); done(); R.tick(21, true, { ap_entry() })
  T.eq(R.F.node(ID, os.time()).checked, started, "a later round that no Check asked for leaves it")
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed (collector): one no longer connected loses its files with its state", function()
  local R = rig()
  R.tick(0, true, { ap_entry() })
  for _, e in ipairs({ ".json", ".session", ".ever" }) do T.writef(R.tmp .. "/ap/" .. ID .. e, "x") end
  T.writef(R.tmp .. "/ap/round.1", "")
  R.tick(2, true, {})
  T.eq(R.F.state.aps[ID], nil)
  for _, e in ipairs({ ".json", ".session", ".ever" }) do T.eq(sys.stat(R.tmp .. "/ap/" .. ID .. e), nil, e) end
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: off (replay, one shot, an access point's own lookout) does nothing and merges nothing", function()
  local R = rig({ on = false })
  R.tick(0, true, { ap_entry() }); T.eq(#R.cmds, 0)
  local mine = { [PHONE] = { ifname = "wlan0", signal = -50 } }
  T.eq(R.F.merge(0, mine, {}), mine)
  T.same(R.F.health(), {})
  os.execute("rm -rf " .. R.tmp)
  local F = fresh("lookout.apfeed")
  F.init({ cfg = { run_dir = "/tmp/none", base = "/tmp", topology = "ap" } }, { exec = function() error("asked") end, mono = function() return 0 end, event = function() end })
  T.eq(F.on(), false, "an access point's lookout reads its own radios")
end)

------------------------------------------------------------------ the merge
T.test("apfeed: logical and physical radio names across two SSIDs resolve to one radio", function()
  local F = rig().F
  local d = doc({ up = 95, stations = { [PHONE] = sta({ radio = "radio0" }),
    [LAPTOP] = sta({ ifname = "phy1-ap1", radio = "phy1", ssid = "Guest" }) } })
  d.radios[2].id, d.radios[2].mesh = "radio0", true
  d.radios[2].bss[2] = { ifname = "phy1-ap1", ssid = "Guest" }
  have(F, ID, "Upstairs", d)
  local out = F.merge(100, {}, { now = 1000 })
  local r = F.radios(out)[2]
  T.eq(out[PHONE].radio, r.id); T.eq(out[LAPTOP].radio, r.id)
  T.eq(r.bss[1].stations, 1); T.eq(r.bss[2].stations, 1); T.eq(r.mesh, true)
end)

T.test("apfeed: an access point's stations join this router's; link fields, age and its radios with node and busy", function()
  local R = rig()
  local F = R.F
  have(F, ID, "Upstairs", doc({ up = 95, stations = { [PHONE] = sta({ assoc_at = 0, seen_at = 95 }), [LAPTOP] = sta({ ifname = "phy0-ap0", radio = "phy0", band = "2.4", channel = 6, signal = -66 }) } }))
  local mine = { [TV] = { ifname = "wlan0", signal = -47, connected_s = 300, inactive_ms = 10 } }
  local out = F.merge(100, mine, { now = 1000 })
  T.eq(out[TV], mine[TV], "this router's own station as it was")
  local p = out[PHONE]
  T.eq(p.node, ID); T.eq(p.node_name, "Upstairs"); T.eq(p.radio, ID .. ":phy1"); T.eq(p.ifname, "phy1-ap0"); T.eq(p.band, "5"); T.eq(p.channel, 44)
  T.eq(p.signal, -58); T.eq(p.tx_rate, 866000); T.eq(p.age_s, 5, "the answer is 5 s old"); T.eq(p.held, nil)
  T.eq(out[LAPTOP].radio, ID .. ":phy0")
  local rs = F.radios(out)
  T.eq(#rs, 2)
  T.eq(rs[1].id, ID .. ":phy0"); T.eq(rs[1].node, ID); T.eq(rs[1].busy_pct, 41); T.eq(rs[1].bss[1].stations, 1)
  T.eq(rs[2].id, ID .. ":phy1"); T.eq(rs[2].band, "5"); T.eq(rs[2].width_mhz, 80); T.eq(rs[2].bss[1].stations, 1)
  local nd = F.node(ID, 1000)
  T.eq(nd.stations, 2); T.eq(nd.radios, 2); T.eq(nd.firmware, "OpenWrt 24.10.4"); T.eq(nd.model, "Example AP"); T.eq(nd.load1, 0.25)
  T.eq(nd.mem_total_bytes, 256e6); T.eq(nd.mem_avail_bytes, 150e6); T.eq(nd.why, nil)
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: a WDS station is the access point's uplink, never a device", function()
  local R = rig()
  have(R.F, ID, "Upstairs", doc({ up = 100, stations = { [APMAC2] = sta({ uplink = true, signal = -61 }) } }))
  local out = R.F.merge(100, {}, { now = 1000 })
  T.eq(out[APMAC2], nil)
  T.same(R.F.uplinks()[APMAC2], { node = ID, band = "5", signal_dbm = -61 })
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: one owner a device (newest association); a move between merges is a roam, timed by its association, logged when it settles", function()
  local R = rig()
  local F = R.F
  local IP = { [PHONE] = "10.0.0.77" }
  have(F, ID, "Upstairs", doc({ up = 100, stations = {} }))
  local mine = { [PHONE] = { ifname = "wlan0", band = "5", signal = -70, connected_s = 500, inactive_ms = 100 } }
  local out = F.merge(100, mine, { now = 1000, mac2ip = IP })
  T.eq(out[PHONE], mine[PHONE]); T.eq(#R.events, 0); T.eq(F.roams(PHONE), nil, "a first sighting is not a move")
  -- it associates with the access point (and the router still lists it for a moment)
  have(F, ID, "Upstairs", doc({ up = 110, stations = { [PHONE] = sta({ assoc_at = 105, seen_at = 110, signal = -55 }) } }))
  mine[PHONE].connected_s, mine[PHONE].inactive_ms = 510, 9000
  out = F.merge(110, mine, { now = 1010, mac2ip = IP })
  T.eq(out[PHONE].node, ID, "the newest association wins")
  T.same(F.roams(PHONE), { { 1005, "self", ID, "5", -55, -70 } }, "when it associated (5 s before this merge), band, signal after and before")
  T.eq(#R.events, 0, "not logged before it settles")
  F.merge(170, mine, { now = 1070, mac2ip = IP })
  T.same(R.events, { { PHONE, "roam", "Moved from this router to Upstairs · 5 GHz, -55 dBm." } })
  T.eq(F.roams(TV), nil)
  -- there and back within a minute: kept, one line when it settles
  R.events = {}
  have(F, ID, "Upstairs", doc({ up = 180, stations = {} }))
  mine[PHONE].connected_s, mine[PHONE].inactive_ms = 5, 10
  F.merge(180, mine, { now = 1080, mac2ip = IP })
  have(F, ID, "Upstairs", doc({ up = 200, stations = { [PHONE] = sta({ assoc_at = 198, seen_at = 200, signal = -60 }) } }))
  mine[PHONE].inactive_ms = 15000
  F.merge(200, mine, { now = 1100, mac2ip = IP })
  T.eq(#F.roams(PHONE), 3); T.eq(#R.events, 0)
  F.merge(300, {}, { now = 1200, mac2ip = IP })
  T.same(R.events, { { PHONE, "roam", "Switched between Upstairs and this router 2 times in 23 s, then stayed on Upstairs." } })
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: gone from one node and on another within REJOIN_S is a move; back on the same one is not", function()
  local R = rig()
  local F = R.F
  local IP = { [PHONE] = "10.0.0.77" }
  have(F, ID, "Upstairs", doc({ up = 100, stations = {} }))
  local mine = { [PHONE] = { ifname = "wlan0", band = "5", signal = -70, connected_s = 500, inactive_ms = 100 } }
  F.merge(100, mine, { now = 1000, mac2ip = IP })
  -- it leaves this router's radio; the access point's next answer lists it 8 s later
  F.merge(102, {}, { now = 1002, mac2ip = IP })
  F.merge(104, {}, { now = 1004, mac2ip = IP })
  have(F, ID, "Upstairs", doc({ up = 110, stations = { [PHONE] = sta({ assoc_at = 103, seen_at = 110, signal = -57 }) } }))
  F.merge(110, {}, { now = 1010, mac2ip = IP })
  T.same(F.roams(PHONE), { { 1003, "self", ID, "5", -57, -70 } })
  -- it drops off the access point and comes back to it: a reconnection
  have(F, ID, "Upstairs", doc({ up = 120, stations = {} }))
  F.merge(120, {}, { now = 1020, mac2ip = IP })
  have(F, ID, "Upstairs", doc({ up = 130, stations = { [PHONE] = sta({ assoc_at = 128, seen_at = 130 }) } }))
  F.merge(130, {}, { now = 1030, mac2ip = IP })
  T.eq(#F.roams(PHONE), 1, "the same node: not a move")
  -- gone longer than REJOIN_S, then on this router: a new sighting
  have(F, ID, "Upstairs", doc({ up = 140, stations = {} }))
  F.merge(140, {}, { now = 1040, mac2ip = IP })
  F.merge(140 + F.REJOIN_S + 1, {}, { now = 1041 + F.REJOIN_S, mac2ip = IP })
  F.merge(142 + F.REJOIN_S, mine, { now = 1042 + F.REJOIN_S, mac2ip = IP })
  T.eq(#F.roams(PHONE), 1)
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: with no access point connected any more, a pending move is still logged and the moves still age out", function()
  local R = rig()
  local F = R.F
  local IP = { [PHONE] = "10.0.0.77" }
  have(F, ID, "Upstairs", doc({ up = 100, stations = {} }))
  local mine = { [PHONE] = { ifname = "wlan0", band = "5", signal = -70, connected_s = 500, inactive_ms = 100 } }
  F.merge(100, mine, { now = 1000, mac2ip = IP })
  have(F, ID, "Upstairs", doc({ up = 110, stations = { [PHONE] = sta({ assoc_at = 109, seen_at = 110, signal = -55 }) } }))
  F.merge(110, {}, { now = 1010, mac2ip = IP })
  T.eq(#F.roams(PHONE), 1); T.eq(#R.events, 0)
  -- the access point is removed in Settings: no access point left
  F.state.aps[ID] = nil
  F.merge(180, mine, { now = 1080, mac2ip = IP })
  T.same(R.events, { { PHONE, "roam", "Moved from this router to an access point · 5 GHz, -55 dBm." } }, "the run settles anyway")
  F.merge(200, mine, { now = 1009 + 86400 + 2, mac2ip = IP })
  T.eq(F.roams(PHONE), nil, "24 h later: gone")
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: an access point removed in Settings: dropping off it is no move, and its counts leave the Wi-Fi page", function()
  local R = rig()
  local F = R.F
  local IP = { [PHONE] = "10.0.0.77", [LAPTOP] = "10.0.0.78" }
  have(F, ID, "Upstairs", doc({ up = 100, stations = {} })); have(F, ID2, "Den", doc({ id = ID2, up = 100, stations = {} }))
  local mine = { [PHONE] = { ifname = "wlan0", band = "5", signal = -70, connected_s = 500, inactive_ms = 100 } }
  F.merge(100, mine, { now = 1000, mac2ip = IP })
  have(F, ID, "Upstairs", doc({ up = 110, stations = { [PHONE] = sta({ assoc_at = 109, seen_at = 110 }) } }))
  F.merge(110, {}, { now = 1010, mac2ip = IP })
  T.eq(#F.roams(PHONE), 1)
  T.ok((function() for _, n in ipairs(F.roaming(1010).nodes) do if n.id == ID then return true end end end)(), "Upstairs counted")
  -- Upstairs is removed; a minute later the phone is on this router's radio
  F.state.aps[ID] = nil
  F.merge(120, {}, { now = 1020, mac2ip = IP })
  mine[PHONE].connected_s = 5
  F.merge(170, mine, { now = 1070, mac2ip = IP })
  T.eq(#F.roams(PHONE), 1, "not a move from an access point that is gone")
  for _, n in ipairs(F.roaming(1070).nodes) do T.ok(n.id ~= ID, "Upstairs's counts are gone") end
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: a move whose association is older than a few minutes keeps that time, no earlier than the old node last heard it", function()
  local R = rig()
  local F = R.F
  local IP = { [PHONE] = "10.0.0.77" }
  have(F, ID, "Upstairs", doc({ up = 100, stations = {} }))
  F.merge(100, { [PHONE] = { ifname = "wlan0", band = "5", signal = -70, connected_s = 50, inactive_ms = 100 } }, { now = 1000, mac2ip = IP })
  -- the access point's first answer in a while: associated 650 s ago; this router last heard it 300 s ago
  have(F, ID, "Upstairs", doc({ up = 800, stations = { [PHONE] = sta({ assoc_at = 150, seen_at = 799 }) } }))
  F.merge(800, { [PHONE] = { ifname = "wlan0", band = "5", signal = -80, connected_s = 750, inactive_ms = 300000 } }, { now = 1700, mac2ip = IP })
  T.eq(F.roams(PHONE)[1][1], 1700 - 300, "not stamped 'just moved'")
  -- with nothing heard on the old one since: the association's own time
  local R2 = rig()
  local F2 = R2.F
  have(F2, ID, "Upstairs", doc({ up = 100, stations = {} }))
  F2.merge(100, { [PHONE] = { ifname = "wlan0", band = "5", signal = -70, connected_s = 50, inactive_ms = 100 } }, { now = 1000, mac2ip = IP })
  have(F2, ID, "Upstairs", doc({ up = 800, stations = { [PHONE] = sta({ assoc_at = 150, seen_at = 799 }) } }))
  F2.merge(800, {}, { now = 1700, mac2ip = IP })
  T.eq(F2.roams(PHONE)[1][1], 1700 - 650, "the association's own time")
  os.execute("rm -rf " .. R.tmp .. " " .. R2.tmp)
end)

T.test("apfeed: a device with no address on this router gets no moves or signal; one on the router's radios does", function()
  local R = rig()
  local F = R.F
  have(F, ID, "Upstairs", doc({ up = 100, stations = {} }))
  local mine = { [PHONE] = { ifname = "wlan0", band = "5", signal = -70, connected_s = 500, inactive_ms = 100 } }
  F.merge(100, mine, { now = 1000 })
  have(F, ID, "Upstairs", doc({ up = 110, stations = { [PHONE] = sta({ assoc_at = 109, seen_at = 110 }) } }))
  F.merge(110, {}, { now = 1010 })
  T.eq(F.roams(PHONE), nil, "an access point could list any MAC")
  -- with an IPv6 address only, it counts
  have(F, ID, "Upstairs", doc({ up = 120, stations = {} }))
  F.merge(120, mine, { now = 1020 })
  have(F, ID, "Upstairs", doc({ up = 130, stations = { [PHONE] = sta({ assoc_at = 129, seen_at = 130 }) } }))
  F.merge(130, {}, { now = 1030, v6only = { [PHONE] = PHONE } })
  T.eq(#F.roams(PHONE), 1)
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: poll skew is no move: two answers of different ages that both list a device associated within JITTER keep its owner", function()
  local R = rig()
  local F = R.F
  local IP = { [PHONE] = "10.0.0.77" }
  have(F, ID, "Upstairs", doc({ up = 100, stations = {} }))
  local mine = { [PHONE] = { ifname = "wlan0", band = "5", signal = -62, connected_s = 50, inactive_ms = 100 } }
  F.merge(100, mine, { now = 1000, mac2ip = IP })
  -- the access point's answer (8 s old by now) lists it too, associated 2 s apart (rounding on both sides), heard earlier
  for i = 1, 10 do
    have(F, ID, "Upstairs", doc({ up = 100 + i * 10 - 8, stations = { [PHONE] = sta({ assoc_at = 52, seen_at = 100 + i * 10 - 9 }) } }))
    mine[PHONE].connected_s, mine[PHONE].inactive_ms = 50 + i * 10, 300
    local out = F.merge(100 + i * 10, mine, { now = 1000 + i * 10, mac2ip = IP })
    T.eq(out[PHONE], mine[PHONE])
  end
  T.eq(F.roams(PHONE), nil); F.merge(300, mine, { now = 1300, mac2ip = IP }); T.eq(#R.events, 0)
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: at most 512 access-point stations are taken in all", function()
  local R = rig()
  local F = R.F
  local function many(base, k) local s = {}; for i = 1, k do s[string.format("02:%02x:00:00:%02x:%02x", base, math.floor(i / 256), i % 256)] = sta() end; return s end
  have(F, ID, "Upstairs", doc({ up = 100, stations = many(1, 400) }))
  have(F, ID2, "Garage", doc({ id = ID2, up = 100, stations = many(2, 400) }))
  local out = F.merge(100, { [PHONE] = { ifname = "wlan0", signal = -50 } }, { now = 1000 })
  local n = 0
  for _, s in pairs(out) do if s.node then n = n + 1 end end
  T.eq(n, F.MAX_STATIONS); T.ok(out[PHONE], "this router's own are never cut")
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: an access point that is not ours to read any more holds its devices (link unknown) while they keep an address, for 30 min", function()
  local R = rig()
  local F = R.F
  have(F, ID, "Upstairs", doc({ up = 100, stations = { [PHONE] = sta(), [LAPTOP] = sta({ signal = -70 }) } }))
  F.merge(100, {}, { now = 1000 })
  have(F, ID, "Upstairs", doc({ up = 110, state = "auth", why = "sign-in refused" }))
  local out = F.merge(110, {}, { mac2ip = { [PHONE] = "10.0.0.77" }, now = 1010 })
  local p = out[PHONE]
  T.ok(p, "held with its access point"); T.eq(p.held, true); T.eq(p.node, ID); T.eq(p.signal, nil); T.eq(p.tx_rate, nil); T.eq(p.band, "5")
  T.eq(p.age_s, 10)
  T.eq(out[LAPTOP], nil, "no address on this router: gone")
  T.eq(F.node(ID, 1010).state, "auth")
  out = F.merge(100 + F.HOLD_S - 1, {}, { mac2ip = { [PHONE] = "10.0.0.77" }, now = 2800 })
  T.ok(out[PHONE] and out[PHONE].held, "still within 30 min of its last claim")
  out = F.merge(100 + F.HOLD_S + 5, {}, { mac2ip = { [PHONE] = "10.0.0.77" }, now = 2900 })
  T.eq(out[PHONE], nil, "after 30 min: gone")
  -- this router hears it meanwhile: its own again
  have(F, ID, "Upstairs", doc({ up = 3000, stations = { [PHONE] = sta() } }))
  F.merge(3000, {}, { now = 4000 })
  have(F, ID, "Upstairs", doc({ up = 3010, state = "auth" }))
  local mine = { [PHONE] = { ifname = "wlan0", signal = -60, connected_s = 2, inactive_ms = 10 } }
  out = F.merge(3010, mine, { mac2ip = { [PHONE] = "10.0.0.77" }, now = 4010 })
  T.eq(out[PHONE], mine[PHONE])
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: a stopped access point's devices stay put for aps.GRACE (no roam), with the age of the last answer", function()
  local R = rig()
  local F = R.F
  local IP = { [PHONE] = "10.0.0.77" }
  have(F, ID, "Upstairs", doc({ up = 100, stations = { [PHONE] = sta({ assoc_at = 50, seen_at = 100 }) } }))
  F.merge(100, {}, { now = 1000, mac2ip = IP })
  -- no answer: the poll carries the last good stations (aps.carry)
  local d = A.carry({ v = 1, id = ID, state = "down", up = 160, t = os.time() }, doc({ up = 100, stations = { [PHONE] = sta({ assoc_at = 50, seen_at = 100 }) } }))
  have(F, ID, "Upstairs", d)
  -- (and this router's radio still has a stale entry for it, from before it moved)
  local out = F.merge(160, { [PHONE] = { ifname = "wlan0", signal = -80, connected_s = 3000, inactive_ms = 90000 } }, { now = 1060, mac2ip = IP })
  T.eq(out[PHONE].node, ID); T.eq(out[PHONE].age_s, 60, "as old as the last good answer"); T.eq(#R.events, 0)
  F.merge(230, {}, { now = 1130, mac2ip = IP })
  T.eq(F.roams(PHONE), nil, "held while its access point is down: not a move"); T.eq(#R.events, 0)
  T.eq(F.node(ID, 1060).state, "stale")
  os.execute("rm -rf " .. R.tmp)
end)

------------------------------------------------------------------ speeds from the access point's counters
-- a kept sample (apfeed's st.rate entry) and a station of the next answer, 10 s later on both clocks
local function sample(o)
  local p = { at = 100, ap = 1000, rx = 1e6, tx = 5e6, ifn = "phy1-ap0", aid = 7000, txr = 866e6, rxr = 650e6 }
  for k, v in pairs(o or {}) do p[k] = v end
  return p
end
local function over(base, o) local t = {}; for k, v in pairs(base) do t[k] = v end; for k, v in pairs(o or {}) do t[k] = v end; return sta(t) end
local function later(o)
  -- 12.5 MB to the device (10 Mbit/s) and 1.25 MB from it (1 Mbit/s) in 10 s
  return over({ read_at = 110, read_ap = 1010, rx_bytes = 1e6 + 1.25e6, tx_bytes = 5e6 + 12.5e6, tx_rate = 866e6, rx_rate = 650e6 }, o)
end
local function with(o) local s = later(); for k, v in pairs(o) do s[k] = v end; return s end

T.test("apfeed speeds: bytes between two answers over the access point's clock; download is what it sent", function()
  local F = fresh("lookout.apfeed")
  T.same({ F.ap_rate(sample(), later()) }, { 10e6, 1e6, 10 }, "10 Mbit/s down, 1 up, over 10 s")
  T.same({ F.ap_rate(nil, later()) }, { nil, "first" }, "the first answer: nothing to compare")
  -- a slow answer: this router got it 3 s late, the access point's clock says 10 s
  T.same({ F.ap_rate(sample(), with({ read_at = 113 })) }, { 10e6, 1e6, 10 })
  -- the access point's clock is in whole seconds: this router's finer times when they agree
  local d, u, w = F.ap_rate(sample(), with({ read_at = 110.5, read_ap = 1011 }))
  T.eq(w, 10.5); T.eq(d, math.floor(12.5e6 * 8 / 10.5 + 0.5)); T.eq(u, math.floor(1.25e6 * 8 / 10.5 + 0.5))
  -- no clock of its own (an older document): this router's
  T.same({ F.ap_rate(sample({ ap = false }), with({ read_ap = false })) }, { 10e6, 1e6, 10 })
  T.same({ F.ap_rate(sample(), with({ read_at = 100.5, read_ap = 1000 })) }, { nil, "too close" })
  T.same({ F.ap_rate(sample(), with({ tx_bytes = 5e6 })) }, { 0, 1e6, 10 }, "nothing sent to it: 0, not none")
end)

T.test("apfeed speeds: none after a counter reset, a restart, a new association, a band change, or a jump past 10 Gbit/s", function()
  local F = fresh("lookout.apfeed")
  T.same({ F.ap_rate(sample(), with({ tx_bytes = 4e6 })) }, { nil, "went back" }, "counters started again")
  T.same({ F.ap_rate(sample(), with({ rx_bytes = 1e5 })) }, { nil, "went back" })
  T.same({ F.ap_rate(sample(), with({ read_ap = 30 })) }, { nil, "restarted" }, "its clock went back: it restarted")
  T.same({ F.ap_rate(sample(), with({ read_ap = 30, assoc_id = 20 })) }, { nil, "association" }, "a restart is a new association too")
  T.same({ F.ap_rate(sample(), with({ assoc_id = 7400 })) }, { nil, "association" }, "it associated again in between")
  T.same({ F.ap_rate(sample(), with({ assoc_id = 7002 })) }, { 10e6, 1e6, 10 }, "the same association, rounded on its side")
  T.same({ F.ap_rate(sample({ aid = false }), later()) }, { nil, "association" }, "one side cannot tell: none")
  T.same({ F.ap_rate(sample(), with({ ifname = "phy0-ap0", band = "2.4" })) }, { nil, "interface" }, "a band change")
  T.same({ F.ap_rate(sample(), with({ tx_bytes = 5e6 + 13e9 })) }, { nil, "too large" }, "13 GB in 10 s is a glitch")
  -- above its link rate (the higher of the two answers'): held to it
  T.same({ F.ap_rate(sample({ txr = 4e6 }), with({ tx_rate = 6e6 })) }, { 6e6, 1e6, 10 })
  T.same({ F.ap_rate(sample({ rxr = 0 }), with({ rx_rate = 5e5 })) }, { 10e6, 5e5, 10 })
  T.same({ F.ap_rate(sample({ txr = 4e6 }), with({ tx_rate = 6e6, links = { { id = 0 }, { id = 1 } } })) }, { 10e6, 1e6, 10 }, "MLO: its links add up")
  T.same({ F.ap_rate(sample(), with({ rx_bytes = false })) }, { nil, "no counters" }, "a station the live feed added")
end)

T.test("apfeed speeds: the merge gives the speed of the answer the station comes from, while it is fresh; one sample per station", function()
  local R = rig()
  local F = R.F
  local function s1(o) return over({ read_at = 100, read_ap = 1000, rx_bytes = 1e6, tx_bytes = 5e6, tx_rate = 866e6, rx_rate = 650e6 }, o) end
  have(F, ID, "Upstairs", doc({ up = 100, stations = { [PHONE] = s1(), [LAPTOP] = s1({ ifname = "phy0-ap0", band = "2.4" }) } }))
  local out = F.merge(100, {}, { now = 1000 })
  T.eq(out[PHONE].ap_down, nil, "first answer: no speed")
  have(F, ID, "Upstairs", doc({ up = 110, stations = { [PHONE] = later(), [LAPTOP] = later({ ifname = "phy0-ap0", band = "2.4", tx_bytes = 1e5 }) } }))
  out = F.merge(111, {}, { now = 1011 })
  T.eq(out[PHONE].ap_down, 10e6); T.eq(out[PHONE].ap_up, 1e6)
  T.eq(out[LAPTOP].ap_down, nil, "its counter went back: none this round")
  out = F.merge(130, {}, { now = 1030 })
  T.eq(out[PHONE].ap_down, 10e6, "the same answer, merged again: the same speed")
  out = F.merge(136, {}, { now = 1036 })
  T.eq(out[PHONE].ap_down, nil, "older than 2.5 windows of 10 s: none rather than an old one")
  local n = 0; for _ in pairs(F.state.rate[ID]) do n = n + 1 end
  T.eq(n, 2, "one sample per station")
  -- the next answer no longer lists the laptop: its sample goes; the phone's is replaced
  local s3 = later({ read_at = 140, read_ap = 1040, tx_bytes = 5e6 + 12.5e6 + 3.75e7 })
  have(F, ID, "Upstairs", doc({ up = 140, stations = { [PHONE] = s3 } }))
  out = F.merge(140, {}, { now = 1040 })
  T.eq(out[PHONE].ap_down, 10e6, "37.5 MB over 30 s")
  T.eq(F.state.rate[ID][LAPTOP], nil); T.eq(F.state.rate[ID][PHONE].at, 140)
  -- an idle-paced window (60 s) stays shown for 2.5 of them
  have(F, ID, "Upstairs", doc({ up = 200, stations = { [PHONE] = later({ read_at = 200, read_ap = 1100, tx_bytes = 5e6 + 5e7 + 7.5e7 }) } }))
  T.eq(F.merge(200, {}, { now = 1100 })[PHONE].ap_down, 10e6)
  T.eq(F.merge(349, {}, { now = 1249 })[PHONE].ap_down, 10e6); T.eq(F.merge(351, {}, { now = 1251 })[PHONE].ap_down, nil)
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed speeds: none after a move between access points, for a held device, or for a station the live feed changed", function()
  local R = rig()
  local F = R.F
  local s1 = sta({ read_at = 100, read_ap = 1000, rx_bytes = 1e6, tx_bytes = 5e6, tx_rate = 866e6, rx_rate = 650e6 })
  have(F, ID, "Upstairs", doc({ up = 100, stations = { [PHONE] = s1 } }))
  have(F, ID2, "Garden", doc({ id = ID2, up = 100, stations = {} }))
  F.merge(100, {}, { now = 1000 })
  -- it moved to the other one, with counters that happen to be higher: that access point has no sample for it
  have(F, ID, "Upstairs", doc({ up = 110, stations = {} }))
  have(F, ID2, "Garden", doc({ id = ID2, up = 110, stations = { [PHONE] = later({ assoc_id = 7000, connected_s = 5 }) } }))
  local out = F.merge(110, {}, { now = 1010, mac2ip = { [PHONE] = "10.0.0.77" } })
  T.eq(out[PHONE].node, ID2); T.eq(out[PHONE].ap_down, nil, "a move: no speed this round")
  T.eq(F.state.rate[ID][PHONE], nil, "the one it left forgets it")
  -- held while its access point is not answering: no speed
  local R2 = rig()
  local G = R2.F
  have(G, ID, "Upstairs", doc({ up = 100, stations = { [PHONE] = s1 } }))
  G.merge(100, {}, { now = 1000 })
  have(G, ID, "Upstairs", doc({ up = 110, stations = { [PHONE] = later() } }))
  T.eq(G.merge(110, {}, { now = 1010 })[PHONE].ap_down, 10e6)
  have(G, ID, "Upstairs", { v = 1, id = ID, state = "auth", up = 120, last_ok = 110 })
  out = G.merge(120, {}, { now = 1020, mac2ip = { [PHONE] = "10.0.0.77" } })
  T.eq(out[PHONE].held, true); T.eq(out[PHONE].ap_down, nil); T.eq(out[PHONE].ap_up, nil)
  T.eq(G.state.rate[ID], nil, "nothing kept for an access point whose answer has no stations")
  -- the live feed: a join after the answer (the station associated again since its counters were read)
  local R3 = rig()
  local H = R3.F
  have(H, ID, "Upstairs", doc({ up = 100, stations = { [PHONE] = s1 } })); H.merge(100, {}, { now = 1000 })
  have(H, ID, "Upstairs", doc({ up = 110, stations = { [PHONE] = later({ assoc_at = 109 }) } }))
  T.eq(H.merge(110, {}, { now = 1010 })[PHONE].ap_down, nil, "associated after its counters were read")
  have(H, ID, "Upstairs", doc({ up = 120, stations = { [PHONE] = { ifname = "phy1-ap0", band = "5", assoc_at = 118, seen_at = 118, src = "live" } } }))
  T.eq(H.merge(120, {}, { now = 1020 })[PHONE].ap_down, nil, "added by the live feed: no counters")
  T.eq(H.state.rate[ID][PHONE], nil)
  for _, r in ipairs({ R, R2, R3 }) do os.execute("rm -rf " .. r.tmp) end
end)

------------------------------------------------------------------ node states and the banner
T.test("apfeed: each poll outcome gives the node its state", function()
  local R = rig()
  local F = R.F
  R.clock = 1000
  local function st(d) have(F, ID, "Upstairs", d); return F.node(ID, os.time()).state end
  T.eq(st(doc({ up = 990 })), "ok")
  T.eq(st(doc({ up = 1000 - F.STALE_S - 1 })), "stale", "a good answer older than 3 min")
  T.eq(st({ v = 1, id = ID, state = "down", up = 1000 }), "down")
  T.eq(st(doc({ up = 1000, state = "down", stations = {} })), "stale", "down, its last stations carried")
  for _, s in ipairs({ "auth", "unsupported", "https_only", "moved", "invalid" }) do T.eq(st({ v = 1, id = ID, state = s, up = 1000, why = "x" }), s) end
  have(F, ID, "Upstairs", { v = 1, id = ID, state = "auth", up = 1000, why = "x" }, false)
  T.eq(F.node(ID, os.time()).state, "setup", "refused before any good answer: the setup command not run yet")
  have(F, ID, "Upstairs", { v = 1, id = ID, state = "auth", up = 1000, why = "x" })
  local nd = F.node(ID, os.time())
  T.eq(nd.why, "x"); T.ok(nd.last_poll)
  F.state.aps[ID2] = { name = "New", fails = 0 }
  T.eq(F.node(ID2, os.time()).state, nil, "not asked yet: the ping's word")
  T.eq(F.node("ffffffff", 0), nil)
  os.execute("rm -rf " .. R.tmp)
end)

T.test("apfeed: one banner names the ones that shared their devices once and no longer can", function()
  local R = rig()
  local F = R.F
  T.same(F.health(), {})
  have(F, ID, "Upstairs", { v = 1, id = ID, state = "auth", up = 0 })
  have(F, ID2, "Garage", { v = 1, id = ID2, state = "auth", up = 0 })
  have(F, "0c0c0c0c", "Loft", { v = 1, id = "0c0c0c0c", state = "https_only", up = 0 })
  have(F, "0d0d0d0d", "Shed", { v = 1, id = "0d0d0d0d", state = "down", up = 0 })
  have(F, "0e0e0e0e", "Attic", { v = 1, id = "0e0e0e0e", state = "auth", up = 0 }, false)
  local h = F.health()
  T.eq(#h, 1)
  T.eq(h[1].id, "ap_feed"); T.eq(h[1].level, "warn")
  T.eq(h[1].text, "Garage, Loft and Upstairs stopped sharing which devices are on them.", "not Attic: the setup command not run yet")
  T.match(h[1].fix, "The Access points page"); T.match(h[1].fix, "setup command")
  F.state.aps[ID2], F.state.aps["0c0c0c0c"] = nil, nil
  T.eq(F.health()[1].text, "Upstairs stopped sharing which devices are on it.")
  local IDS = require("lookout.health").IDS
  T.eq(IDS.ap_feed, "aps"); T.eq(IDS.ap_auth, nil); T.eq(IDS.ap_unsupported, nil)
  os.execute("rm -rf " .. R.tmp)
end)

------------------------------------------------------------------ nodes.lua's side
T.test("nodes: the connected state says more than the ping; ubus_list leaves out the ones a lookout stands for", function()
  local N = fresh("lookout.nodes")
  T.eq(N.ubus_state("ok", nil), "ok"); T.eq(N.ubus_state("down", nil), "down")
  for _, s in ipairs({ "ok", "auth", "unsupported", "https_only", "moved", "invalid", "setup" }) do T.eq(N.ubus_state("down", { state = s }), s) end
  T.eq(N.ubus_state("down", { state = "down" }), "down"); T.eq(N.ubus_state("ok", { state = "down" }), "unsupported", "pings answered, its admin page not, nothing kept")
  T.eq(N.ubus_state("ok", { state = "stale" }), "stale")
  local self = { id = "self", kind = "router", name = "gateway", self = true, source = "self", state = "ok" }
  local aps = { { id = ID, name = "Upstairs", mac = APMAC, ip4 = "10.0.0.2", state = "ok", source = "ubus", latency_ms = 2 },
                { id = ID2, name = "Garage", mac = APMAC2, ip4 = "10.0.0.3", state = "down", why = "no_answer", source = "none" } }
  local feed = { [ID] = { state = "auth", last_poll = 1000, why = "sign-in refused" } }
  local out = N.merge(self, aps, {}, { t = 1000, feed = function(id) return feed[id] end, uplinks = { [APMAC2] = { node = ID, band = "5", signal_dbm = -61 } } })
  T.eq(out[2].source, "ubus"); T.eq(out[2].state, "auth"); T.eq(out[2].last_poll, 1000); T.eq(out[2].why, nil, "why stays the ping's word")
  T.eq(out[3].source, "manual"); T.eq(out[3].state, "down"); T.eq(out[3].last_poll, nil)
  T.same(out[3].uplink, { node = ID, band = "5", signal_dbm = -61 }, "a repeater hangs off Upstairs")
  feed[ID] = { state = "ok", last_poll = 1000, uptime_s = 7200, load1 = 0.2, mem_total_bytes = 1, mem_avail_bytes = 1, firmware = "OpenWrt", stations = 3, radios = 2, model = "AP", last_ok = 999 }
  out = N.merge(self, aps, {}, { t = 1000, feed = function(id) return feed[id] end })
  T.eq(out[2].state, "ok"); T.eq(out[2].stations, 3); T.eq(out[2].radios, 2); T.eq(out[2].model, "AP"); T.eq(out[2].last_ok, 999); T.eq(out[2].latency_ms, 2)
  -- stale for this router's sake: why says which; checked passes through
  feed[ID] = { state = "stale", code = "helper", why = "no answer written", last_poll = 1000, checked = 990 }
  out = N.merge(self, aps, {}, { t = 1000, feed = function(id) return feed[id] end })
  T.eq(out[2].state, "stale"); T.eq(out[2].why, "helper"); T.eq(out[2].checked, 990)
  feed[ID] = { state = "stale", code = "not_asked" }
  T.eq(N.merge(self, aps, {}, { t = 1000, feed = function(id) return feed[id] end })[2].why, "not_asked")
  feed[ID] = { state = "stale" }
  T.eq(N.merge(self, aps, {}, { t = 1000, feed = function(id) return feed[id] end })[2].why, nil, "old list kept after a missed answer: no code")
end)

T.test("nodes: a repeater's uplink is found by its radio's MAC, a few apart from its own (one match only)", function()
  local N = fresh("lookout.nodes")
  T.eq(N.near_mac("02:00:5e:00:00:0b", "02:00:5e:00:00:0d"), true)
  T.eq(N.near_mac("00:00:5e:00:00:0b", "02:00:5e:00:00:0b"), true, "the locally administered bit may differ")
  T.eq(N.near_mac("02:00:5e:00:00:0b", "02:00:5e:00:00:20"), false, "too far apart")
  T.eq(N.near_mac("02:00:5e:00:00:0b", "02:00:5e:00:01:0b"), false)
  T.eq(N.near_mac("03:00:5e:00:00:0b", "02:00:5e:00:00:0b"), false, "the multicast bit is not ignored")
  T.eq(N.near_mac("nope", "02:00:5e:00:00:0b"), false)
  local self = { id = "self", kind = "router", name = "gateway", self = true, source = "self", state = "ok" }
  local aps = { { id = ID, name = "Upstairs", mac = APMAC, state = "ok", source = "none" }, { id = ID2, name = "Garage", mac = APMAC2, state = "ok", source = "none" } }
  local up = { node = ID, band = "5", signal_dbm = -61 }
  local out = N.merge(self, aps, {}, { t = 1000, uplinks = { ["00:00:5e:00:00:0d"] = up } })
  T.same(out[3].uplink, up, "Garage's radio MAC"); T.eq(out[2].uplink, nil, "never its own access point")
  out = N.merge(self, aps, {}, { t = 1000, uplinks = { ["02:00:5e:00:00:0c"] = up, ["02:00:5e:00:00:0e"] = { node = ID } } })
  T.eq(out[3].uplink, nil, "two close ones: neither is taken")
end)

T.test("nodes (collector): ubus_list has the connected ones with a MAC, their address, interface and sign-in", function()
  local N = fresh("lookout.nodes")
  local tmp = T.tmpdir()
  local secs = { { type = "ap", o = { id = ID, name = "Upstairs", mac = APMAC, address = "10.0.0.2", source = "ubus", port = "8080" } },
                 { type = "ap", o = { id = ID2, name = "Garage", mac = APMAC2, address = "10.0.0.3" } },
                 { type = "ap", o = { id = "0c0c0c0c", name = "By address", address = "10.0.0.4", source = "ubus" } },
                 { type = "ap", o = { id = "0d0d0d0d", name = "A lookout", mac = "02:00:5e:00:00:0d", address = "10.0.0.5", source = "ubus" } } }
  local L = { cfg = { run_dir = tmp, base = tmp, lan_ip = "10.0.0.1" }, mac2ip = { [APMAC] = "10.0.0.2", ["02:00:5e:00:00:0d"] = "10.0.0.5" },
              ip2mac = { ["10.0.0.2"] = APMAC, ["10.0.0.5"] = "02:00:5e:00:00:0d" }, mac2dev = { [APMAC] = "br-lan" } }
  N.init(L, { on = true, settings = function() return secs end, leases = function() return {} end, mono = function() return 0 end,
              exec = function() end, event = function() end, save = function() return true end })
  N.reload()
  local lk = { { id = "0123456789abcdef", name = "Box", mode = "ap", url = "http://10.0.0.5:8080/", confirmed = true } }
  N.tick(0, true, lk)
  local l = N.ubus_list(lk)
  T.eq(#l, 1, "not the one without a MAC, not the one a confirmed lookout stands for")
  T.eq(l[1].id, ID); T.eq(l[1].addr, "10.0.0.2"); T.eq(l[1].how, "neigh"); T.eq(l[1].dev, "br-lan"); T.eq(l[1].user, "lookout"); T.eq(l[1].port, 8080)
  T.eq(#N.ubus_list({}), 2, "no lookout there: asked over ubus")
  os.execute("rm -rf " .. tmp)
end)

------------------------------------------------------------------ the actions
local function site(conf, o)
  o = o or {}
  local tmp = T.tmpdir()
  T.writef(tmp .. "/lookout.conf", conf or "config lookout 'main'\n\toption profile 'generic'\n")
  local H = require("lookout.actions").new({ cfg = { base = tmp, data_dir = tmp, run_dir = tmp, lan_ip = "10.0.0.1", lan_mask = "24", topology = o.topology },
    base = tmp, data = tmp, run = tmp, pass_dir = tmp .. "/pass", ssh = o.ssh or false })
  return H, tmp
end
local UPSTAIRS = "config lookout 'main'\n\nconfig ap 'ap_0a0b0c0d'\n\toption id '0a0b0c0d'\n\toption name 'Upstairs'\n\toption mac '02:00:5e:00:00:0a'\n\toption address '10.0.0.2'\n\toption source 'none'\n"
local function mode(p) return require("nixio.fs").stat(p, "modedec") end

T.test("ap actions (Round C): arguments checked; setup runs in its own process, one at a time", function()
  for _, op in ipairs({ "ap_setup", "ap_check", "ap_unlink" }) do
    T.same({ C.validate(op, { id = "../../x" }) }, { nil, "id" }, op)
    T.same(C.validate(op, { id = "0A0B0C0D", extra = 1 }), { id = "0a0b0c0d" }, op)
    T.eq(C.LIST[op], "lookout.actions")
  end
  local spec = require("lookout.actions").COMMANDS.ap_setup
  T.eq(spec.queue, true); T.eq(spec.background, "ap_setup", "the hash is never made in the request")
  T.eq(require("lookout.actions").COMMANDS.ap_check.background, nil)
end)

T.test("ap actions (Round C): setup writes a password only root reads and answers with the command; settings untouched", function()
  local H, tmp = site(UPSTAIRS)
  os.execute("mkdir -p " .. tmp .. "/ap"); T.writef(tmp .. "/ap/" .. ID .. ".session", "old")
  local r = H.ap_setup({ id = ID })
  T.ok(r and r.ok, "set up"); T.eq(r.id, ID); T.eq(r.user, "lookout")
  local pass = T.readf(tmp .. "/pass/ap-" .. ID .. ".pass")
  T.match(pass, "^%x+\n$"); T.eq(#pass, 33, "128 random bits")
  T.eq(mode(tmp .. "/pass/ap-" .. ID .. ".pass"), 600)
  T.match(r.command, "^sh %-e <<'EOF'\n%[ %-f /etc/config/rpcd %]"); T.match(r.command, "uci set rpcd%.lookout%.password='%$5%$[^']+'")
  T.match(r.command, "uci set rpcd%.lookout%.username='lookout'"); T.match(r.command, "\necho 'lookout: access point ready'\nEOF$")
  T.eq(r.command:find(pass:sub(1, 32), 1, true), nil, "the password itself is never shown")
  T.eq(sys.stat(tmp .. "/ap/" .. ID .. ".session"), nil, "the old session goes")
  T.eq(T.readf(tmp .. "/lookout.conf"), UPSTAIRS, "nothing changes until Check")
  -- shown again: the same password (a new hash), the working session kept
  T.writef(tmp .. "/ap/" .. ID .. ".session", "good")
  local again = H.ap_setup({ id = ID })
  T.ok(again and again.ok, "shown again"); T.eq(T.readf(tmp .. "/pass/ap-" .. ID .. ".pass"), pass, "the password stays")
  T.ok(again.command ~= r.command, "a new salt"); T.eq(T.readf(tmp .. "/ap/" .. ID .. ".session"), "good", "a sign-in that works keeps working")
  local A = require "lookout.aps"
  T.eq(A.credentials(pass:sub(1, 32)).password, pass:sub(1, 32)); T.ok(A.credentials("nothex").password ~= "nothex")
  T.same({ H.ap_setup({ id = "ffffffff" }) }, { nil, "gone" })
  local H2, tmp2 = site("config lookout 'main'\n\nconfig ap 'ap_0a0b0c0d'\n\toption id '0a0b0c0d'\n\toption name 'By address'\n\toption address '10.0.0.2'\n")
  T.same({ H2.ap_setup({ id = ID }) }, { nil, "mac" }, "not before its MAC is known")
  local H3, tmp3 = site(UPSTAIRS, { topology = "ap" })
  local r3, why = H3.ap_setup({ id = ID })
  T.eq(r3, nil); T.match(why, "access point")
  os.execute("rm -rf " .. tmp .. " " .. tmp2 .. " " .. tmp3)
end)

T.test("ap actions (Round C): setup looks the access point up again under the lock before it writes a password", function()
  local H, tmp = site(UPSTAIRS)
  local A2 = require "lookout.aps"
  local cred = A2.credentials
  -- a Remove runs while the hash is made
  A2.credentials = function(...) T.writef(tmp .. "/lookout.conf", "config lookout 'main'\n"); return cred(...) end
  local ok, r, why = pcall(H.ap_setup, { id = ID })
  A2.credentials = cred
  T.ok(ok, r)
  T.eq(r, nil); T.eq(why, "gone"); T.eq(sys.stat(tmp .. "/pass/ap-" .. ID .. ".pass"), nil, "no password outlives it")
  os.execute("rm -rf " .. tmp)
end)

T.test("ap actions (Round C): check needs the sign-in, connects it (source ubus, user, port) and asks at once", function()
  local H, tmp = site(UPSTAIRS)
  T.same({ H.ap_check({ id = ID }) }, { nil, "setup" }, "no sign-in made yet")
  T.ok(H.ap_setup({ id = ID }))
  local r = H.ap_check({ id = ID })
  T.ok(r.ok); T.eq(r.id, ID); T.ok(math.abs(r.asked - os.time()) <= 2)
  T.match(T.readf(tmp .. "/lookout.conf"), "\toption source 'ubus'\n\toption user 'lookout'\n\toption port '80'")
  T.eq(T.readf(tmp .. "/ap/" .. ID .. ".check"), "1"); T.eq(T.readf(tmp .. "/reload"), "1")
  local N = fresh("lookout.nodes")
  local S = require "lookout.settings"
  T.same(N.read_aps(S.sections(S.load(tmp, { backend = "file" }), "ap")),
         { { id = ID, name = "Upstairs", mac = APMAC, address = "10.0.0.2", source = "ubus", user = "lookout", port = 80, transport = "http" } })
  T.ok(H.ap_check({ id = ID }), "again: only asks")
  T.same({ H.ap_check({ id = "ffffffff" }) }, { nil, "setup" })
  os.execute("rm -rf " .. tmp)
end)

T.test("ap actions (Round C): stop sharing and remove take the sign-in off this router and hand back the removal command", function()
  local H, tmp = site(UPSTAIRS)
  T.ok(H.ap_setup({ id = ID })); T.ok(H.ap_check({ id = ID }))
  T.writef(tmp .. "/ap/" .. ID .. ".json", "{}"); T.writef(tmp .. "/ap/" .. ID .. ".session", "s")
  local r = H.ap_unlink({ id = ID })
  T.same(r, { ok = true, id = ID, removal = A.removal_command() })
  T.match(T.readf(tmp .. "/lookout.conf"), "\toption source 'none'\n?$")
  T.eq(T.readf(tmp .. "/lookout.conf"):find("option user", 1, true), nil, "its sign-in options go")
  for _, p in ipairs({ "/pass/ap-" .. ID .. ".pass", "/ap/" .. ID .. ".json", "/ap/" .. ID .. ".session", "/ap/" .. ID .. ".check" }) do T.eq(sys.stat(tmp .. p), nil, p) end
  T.same({ H.ap_unlink({ id = "ffffffff" }) }, { nil, "gone" })
  -- remove: with a sign-in, the command; without, none
  T.ok(H.ap_setup({ id = ID }))
  T.same(H.ap_remove({ id = ID }), { ok = true, id = ID, removed = true, removal = A.removal_command() })
  T.eq(sys.stat(tmp .. "/pass/ap-" .. ID .. ".pass"), nil)
  local H2, tmp2 = site(UPSTAIRS)
  T.same(H2.ap_remove({ id = ID }), { ok = true, id = ID, removed = true })
  os.execute("rm -rf " .. tmp .. " " .. tmp2)
end)

T.test("ap actions: over SSH when this router has dropbear's client: a key, a one-time secret, then Check", function()
  if T.sh("command -v dbclient dropbearkey 2>/dev/null"):gsub("%s", "") == "" then T.skip("no dropbear client here") end
  local H, tmp = site(UPSTAIRS, { ssh = { dbclient = T.sh("command -v dbclient"):gsub("%s+$", ""), keygen = T.sh("command -v dropbearkey"):gsub("%s+$", "") } })
  local L = require "lookout.aplink"
  local r = H.ap_setup({ id = ID })
  T.ok(r and r.ok, "set up"); T.eq(r.transport, "ssh")
  T.eq(mode(tmp .. "/pass/" .. L.KEY), 600, "this router's key, root's alone")
  local secret = T.readf(tmp .. "/pass/ap-" .. ID .. ".pair"):match("^(%x+)\n$")
  T.eq(#secret, 32); T.eq(mode(tmp .. "/pass/ap-" .. ID .. ".pair"), 600)
  T.ok(r.command:find("S=" .. secret, 1, true), "the secret is in the command")
  T.match(r.command, "ssh%-ed25519 AAAA")
  T.eq(sys.stat(tmp .. "/pass/ap-" .. ID .. ".pass"), nil, "no password")
  -- shown again: the same secret; renew: a new one and the pinned key goes
  T.ok(H.ap_setup({ id = ID }).command:find("S=" .. secret, 1, true))
  T.writef(tmp .. "/pass/ap-" .. ID .. ".hostkey", "ssh-ed25519 AAAAC3Nz\n")
  local r2 = H.ap_setup({ id = ID, renew = true })
  T.ok(not r2.command:find("S=" .. secret, 1, true), "a new secret"); T.eq(r2.renewed, true)
  T.eq(sys.stat(tmp .. "/pass/ap-" .. ID .. ".hostkey"), nil)
  -- Check with an older password and the secret not proven yet: it stays on HTTP, password kept
  -- (showing the command never breaks a sign-in that works)
  T.writef(tmp .. "/pass/ap-" .. ID .. ".pass", "abc\n")
  T.ok(H.ap_check({ id = ID }))
  local conf = T.readf(tmp .. "/lookout.conf")
  T.eq(conf:find("transport", 1, true), nil, "still HTTP"); T.match(conf, "\toption port '80'")
  T.ok(sys.stat(tmp .. "/pass/ap-" .. ID .. ".pass"), "the password stays")
  -- the box proved it (ap-poll.lua pinned its key): nodes reads it over SSH at once, on SSH's port
  T.writef(tmp .. "/pass/ap-" .. ID .. ".hostkey", "ssh-ed25519 AAAAC3Nz\n")
  -- Check then writes it down: transport ssh, port 22, no user; the password goes
  T.ok(H.ap_check({ id = ID }))
  conf = T.readf(tmp .. "/lookout.conf")
  T.match(conf, "\toption source 'ubus'"); T.match(conf, "\toption transport 'ssh'"); T.match(conf, "\toption port '22'")
  T.eq(conf:find("option user", 1, true), nil)
  T.eq(sys.stat(tmp .. "/pass/ap-" .. ID .. ".pass"), nil, "the password goes")
  local N = fresh("lookout.nodes")
  local S = require "lookout.settings"
  T.same(N.read_aps(S.sections(S.load(tmp, { backend = "file" }), "ap")),
         { { id = ID, name = "Upstairs", mac = APMAC, address = "10.0.0.2", source = "ubus", port = 22, transport = "ssh" } })
  -- stop and remove hand back the SSH removal command, and the key files go
  T.same(H.ap_unlink({ id = ID }), { ok = true, id = ID, removal = L.removal_command() })
  T.eq(sys.stat(tmp .. "/pass/ap-" .. ID .. ".pair"), nil)
  T.eq(T.readf(tmp .. "/lookout.conf"):find("transport", 1, true), nil, "back to a ping: no transport")
  T.ok(H.ap_setup({ id = ID }))
  T.same(H.ap_remove({ id = ID }), { ok = true, id = ID, removed = true, removal = L.removal_command() })
  os.execute("rm -rf " .. tmp)
end)

------------------------------------------------------------------ what normalize puts in the document
T.test("normalize: another access point's station has link.node, age, the rate source and its roams; one held has no retries", function()
  local N = require "lookout.normalize"
  local F = fresh("lookout.apfeed")
  local tmp = T.tmpdir()
  F.init({ cfg = { run_dir = tmp, base = tmp } }, { on = true, run = tmp, base = tmp, exec = function() end, mono = function() return 100 end, event = function() end })
  local RM = require "lookout.roaming"
  RM.move(PHONE, 900, "self", ID, { band = "5", sig_to = -55 }, 900)
  RM.sample(PHONE, ID, -55, 900); RM.tick(1200)
  local L = { cfg = {}, ip6 = {}, rad = {}, lans = {} }
  local base = { mac = PHONE, ip = "10.0.0.77", ifname = "phy1-ap0", radio = ID .. ":phy1", band = "5", channel = 44, sig = -58, retry = 2.5, down = 1000, up = 10, using = {} }
  local function dev(o) local d = {}; for k, v in pairs(base) do d[k] = v end; for k, v in pairs(o or {}) do d[k] = v end; return N.wifi_device(L, d, false) end
  local mine = dev()
  T.eq(mine.link.node, nil, "this router's own: no node"); T.eq(mine.rate_src, "station"); T.same(mine.roams, { { 900, "self", ID, "5", -55 } })
  T.same(mine.roam_sig, { step = 300, t = 900, len = 1, nodes = { { id = ID, v = { -55 } } } }, "its signal on each node it was on"); T.eq(mine.roams_today, 1)
  local e = dev({ node = ID, age_s = 3, rsrc = "flows" })
  T.eq(e.link.node, ID); T.eq(e.link.age_s, 3); T.eq(e.link.radio, ID .. ":phy1"); T.eq(e.rate_src, "flows"); T.eq(e.down_bps, 1000); T.eq(e.link.retry_pct, 2.5)
  e = dev({ node = ID, age_s = 3, rsrc = "ap", down = 2e7, up = 1e6 })
  T.eq(e.rate_src, "ap", "from its counters on the access point"); T.eq(e.down_bps, 2e7); T.eq(e.up_bps, 1e6)
  e = dev({ node = ID, age_s = 600, held = true, sig = nil })
  T.eq(e.link.held, true); T.eq(e.link.retry_pct, nil); T.eq(e.rate_src, nil); T.eq(e.down_bps, nil, "held, no usable counters here: no rate")
  os.execute("rm -rf " .. tmp)
end)

T.test("normalize: a device last seen on an access point is listed from the neighbour table only while that one's list is not good", function()
  local N = require "lookout.normalize"
  local F = fresh("lookout.apfeed")
  local tmp = T.tmpdir()
  F.init({ cfg = { run_dir = tmp, base = tmp } }, { on = true, run = tmp, base = tmp, exec = function() end, mono = function() return 100 end, event = function() end })
  local MD = { info = function() return nil end }
  local L = { cfg = { quirks = {}, wifi = {} }, P = { seen = { [PHONE] = 9000, [LAPTOP] = 9000 } }, names = {}, ip2name = {}, rad = {}, blocked = {},
              mac2ip = { [PHONE] = "10.0.0.77", [LAPTOP] = "10.0.0.78" }, apseen = { [PHONE] = ID } }
  local function listed() local o = {}; for _, d in ipairs(N.other_devices(L, { t = 10000, stations = {} }, false, MD)) do o[d.mac] = true end; return o end
  local Days = require "lookout.analytics.days"
  local day = Days.DAY
  Days.DAY = day or {}
  local ok, err = pcall(function()
    have(F, ID, "Upstairs", doc({ up = 100, stations = {} }))
    T.eq(listed()[PHONE], nil, "its access point's list is good and lacks it: it left")
    T.eq(listed()[LAPTOP], nil, "seen on this router's own Wi-Fi: offline")
    have(F, ID, "Upstairs", { v = 1, id = ID, state = "auth", up = 100 })
    T.ok(listed()[PHONE], "its access point no longer shares its devices: listed from the neighbour table")
    F.state.aps[ID] = nil
    T.ok(listed()[PHONE], "its access point gone altogether")
  end)
  Days.DAY = day
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

T.test("devices: a join on an access point is logged once its address arrives; a leave names the access point; where it was is kept", function()
  local tmp = T.tmpdir()
  local Days = require "lookout.analytics.days"
  local day = Days.DAY
  local ok, err = pcall(function()
    local L = { cfg = { run_dir = tmp, data_dir = tmp, base = tmp, oneshot = true, quirks = {} }, names = {}, ip2name = {}, blocked = {}, mac2ip = { [TV] = "10.0.0.79" } }
    require("lookout.sync.queue").init(L)
    L.P = require("lookout.analytics.history").load(tmp)
    require("lookout.analytics.events").init(L)
    Days.init(L)
    require("lookout.analytics.insights").init(L)
    require("lookout.analytics.blackbox").init(L)
    L.live = { spark = {}, devspark = {}, sigwarn = {}, heavy = {}, present = {}, lastip = {}, retry = {} }
    L.prev = { t = 0 }
    local DV = fresh("lookout.analytics.devices")
    DV.init(L)
    local t = 1800000000
    local function step(st) DV.step(t, 10, st); L.prev.st = st; t = t + 10 end
    local on = function(o) local x = sta({ node = ID, node_name = "Upstairs", signal = -60 }); for k, v in pairs(o or {}) do x[k] = v end; return x end
    step({ [TV] = on() })
    -- the phone joins (no address yet), the laptop has been on for an hour with none
    step({ [TV] = on(), [PHONE] = on({ connected_s = 5 }), [LAPTOP] = on({ connected_s = 3600 }) })
    L.mac2ip[PHONE], L.mac2ip[LAPTOP] = "10.0.0.77", "10.0.0.78"
    step({ [TV] = on(), [PHONE] = on({ connected_s = 15 }), [LAPTOP] = on({ connected_s = 3610 }) })
    local text = {}
    for _, e in ipairs(L.P.events) do if e[3] == "join" then text[e[2]] = e[4] end end
    T.match(text[PHONE] or "", "^Connected to Home on Upstairs", "joined just now: logged when its address arrives")
    T.eq(text[LAPTOP], nil, "on for an hour: not a join")
    T.eq(L.P.dev[PHONE].n, ID, "the access point it is on, kept with its history")
    step({ [TV] = on(), [LAPTOP] = on() })
    local left
    for _, e in ipairs(L.P.events) do if e[2] == PHONE and e[3] == "leave" then left = e[4] end end
    T.eq(left, "Disconnected from Wi-Fi on Upstairs.")
    -- this router restarts: the access point has not answered yet; the phone is still in the neighbour table
    local N = require "lookout.normalize"
    local MD = require "lookout.analytics.mdns"
    local F = fresh("lookout.apfeed")
    F.init({ cfg = { run_dir = tmp, base = tmp } }, { on = true, run = tmp, base = tmp, exec = function() end, mono = function() return 0 end })
    local L2 = { cfg = { lan = "br-lan", wifi = {}, quirks = {} }, P = L.P, names = {}, ip2name = {}, blocked = {}, mac2ip = { [PHONE] = "10.0.0.77" } }
    local l = N.other_devices(L2, { t = t, stations = {} }, false, MD)
    T.eq(l[1] and l[1].mac, PHONE, "still on the network, not offline")
  end)
  Days.DAY = day
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

T.test("devices: another access point's station with no address here is listed, with no history, events or offline entry", function()
  local tmp = T.tmpdir()
  local Days = require "lookout.analytics.days"
  local day = Days.DAY
  local ok, err = pcall(function()
    local L = { cfg = { run_dir = tmp, data_dir = tmp, base = tmp, oneshot = true, quirks = {} }, names = {}, ip2name = {}, blocked = {},
                mac2ip = { [PHONE] = "10.0.0.77", [TV] = "10.0.0.79" } }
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
    local t = 1800000000
    local function step(st) DV.step(t, 10, st); L.prev.st = st; t = t + 10 end
    local weak = { node = ID, node_name = "Upstairs", signal = -80 }
    step({ [TV] = sta(weak) })                                     -- its access point is seen
    local devs = DV.step(t, 10, { [TV] = sta(weak), [PHONE] = sta(weak), [LAPTOP] = sta(weak) })
    L.prev.st = { [TV] = sta(weak), [PHONE] = sta(weak), [LAPTOP] = sta(weak) }; t = t + 10
    local by = {}
    for _, d in ipairs(devs) do by[d.mac] = d end
    T.ok(by[LAPTOP], "listed while it is there"); T.ok(by[PHONE])
    local about = {}
    for _, e in ipairs(L.P.events) do about[e[2]] = (about[e[2]] or "") .. e[3] .. " " end
    T.match(about[PHONE] or "", "join"); T.match(about[PHONE] or "", "warn")
    T.eq(about[LAPTOP], nil, "no join, no weak-signal warning")
    T.eq(L.P.seen[LAPTOP], nil); T.eq(L.P.dev[LAPTOP], nil); T.eq(Days.DAY.dev[LAPTOP], nil, "no history")
    T.ok(L.P.seen[PHONE] and L.P.dev[PHONE] and Days.DAY.dev[PHONE])
    T.eq(L.apseen[LAPTOP], ID)
    -- it goes: no leave, no offline entry, nothing kept
    local _, offline = DV.step(t, 10, { [TV] = sta(weak) })
    for _, o in ipairs(offline) do T.ok(o.mac ~= LAPTOP, "not in the offline list") end
    T.eq(L.live.present[LAPTOP], nil); T.eq(L.live.devspark[LAPTOP], nil); T.eq(L.apseen[LAPTOP], nil, "its access point's id let go")
    T.eq(L.apseen[PHONE], ID, "kept while it is in the offline list")
    local leaves = 0
    for _, e in ipairs(L.P.events) do if e[2] == LAPTOP then leaves = leaves + 1 end end
    T.eq(leaves, 0)
  end)
  Days.DAY = day
  os.execute("rm -rf " .. tmp)
  if not ok then error(err, 0) end
end)

T.test("apfeed: take_wifi_bytes aggregates validated AP station download bytes and drains cleanly", function()
  local F = require "lookout.apfeed"
  local tmp = T.tmpdir()
  F.init({ cfg = { run_dir = tmp, base = tmp } }, { exec = function() end, mono = function() return 100 end, event = function() end, on = true })
  local MAC = "02:00:5e:00:00:11"
  local UP = "02:00:5e:00:00:99"
  F.rate_step("ap1", { stations = {
    [MAC] = { read_at = 100, read_ap = 100, rx_bytes = 1000, tx_bytes = 10000, ifname = "wlan0", assoc_id = 1, tx_rate = 866e6, rx_rate = 866e6 },
    [UP]  = { read_at = 100, read_ap = 100, rx_bytes = 1000, tx_bytes = 10000, ifname = "wlan0", assoc_id = 1, uplink = true },
  } })
  T.eq(F.take_wifi_bytes(), 0, "first reading has no prior sample")
  F.rate_step("ap1", { stations = {
    [MAC] = { read_at = 110, read_ap = 110, rx_bytes = 2000, tx_bytes = 5010000, ifname = "wlan0", assoc_id = 1, tx_rate = 866e6, rx_rate = 866e6 },
    [UP]  = { read_at = 110, read_ap = 110, rx_bytes = 2000, tx_bytes = 9010000, ifname = "wlan0", assoc_id = 1, uplink = true },
  } })
  T.eq(F.take_wifi_bytes(), 5000000, "validated client TX bytes counted, uplink ignored")
  T.eq(F.take_wifi_bytes(), 0, "drained to zero")
  -- Wireless-backhaul AP (WDS/repeater with uplink station in st.up) is excluded to avoid double-counting
  have(F, "ap2", "Repeater", doc({ up = 120, stations = {
    [UP] = sta({ uplink = true, read_at = 110, read_ap = 110 }),
  } }))
  F.merge(120, {}, { now = 120 })
  F.rate_step("ap2", { stations = {
    [MAC] = { read_at = 100, read_ap = 100, rx_bytes = 1000, tx_bytes = 10000, ifname = "wlan0", assoc_id = 1, tx_rate = 866e6, rx_rate = 866e6 },
  } })
  F.rate_step("ap2", { stations = {
    [MAC] = { read_at = 110, read_ap = 110, rx_bytes = 2000, tx_bytes = 3010000, ifname = "wlan0", assoc_id = 1, tx_rate = 866e6, rx_rate = 866e6 },
  } })
  T.eq(F.take_wifi_bytes(), 0, "wireless-backhaul AP bytes excluded so main router Wi-Fi TX is not double-counted")
  os.execute("rm -rf " .. tmp)
end)
