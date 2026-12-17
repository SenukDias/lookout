-- analytics/perf.lua: the Performance page's parsers, grouping, accounting and history rings,
-- then one real scan of this container's /proc.
local T = ...
local PF = require "lookout.analytics.perf"

T.test("perf: /proc/<pid>/stat, a name with spaces and parentheses, a kernel thread", function()
  local p = PF.parse_stat("1532 (hostapd) S 1 1532 1532 0 -1 4194560 412 0 0 0 1200 345 7 3 20 0 1 0 2510 4562944 520 4294967295")
  T.eq(p.pid, 1532); T.eq(p.comm, "hostapd"); T.eq(p.ppid, 1); T.eq(p.ticks, 1545); T.eq(p.cticks, 10); T.eq(p.start, 2510); T.eq(p.kthread, false)
  local q = PF.parse_stat("77 (we (are) odd) R 1 77 77 0 -1 0 0 0 0 0 5 6 0 0 20 0 1 0 99 0 0 0")
  T.eq(q.comm, "we (are) odd"); T.eq(q.ticks, 11)
  local k = PF.parse_stat("9 (ksoftirqd/0) S 2 0 0 0 -1 69238848 0 0 0 0 0 830 0 0 20 0 1 0 3 0 0 0")
  T.eq(k.kthread, true)
  T.eq(PF.parse_stat("garbage"), nil); T.eq(PF.parse_stat(nil), nil)
end)

T.test("perf: statm, /proc/stat and meminfo", function()
  T.eq(PF.parse_statm("1114 520 210 1 0 300 0\n"), (520 - 210) * 4096)
  T.eq(PF.parse_statm(""), nil)
  T.eq(PF.parse_status_private("VmRSS: 64 kB\nRssAnon: 11 kB\n"), 11 * 1024)
  T.eq(PF.parse_status_private("VmRSS: 64 kB\nRssFile: 20 kB\nRssShmem: 4 kB\n"), 40 * 1024)
  T.eq(PF.parse_status_private("VmRSS: 64 kB\n"), nil)
  local c = PF.parse_cpu("cpu  100 5 50 800 10 3 12 0 0 0\ncpu0 50 2 25 400 5 1 6 0 0 0\ncpu1 50 3 25 400 5 2 6 0 0 0\nintr 1\n")
  T.eq(c.total, 980); T.eq(c.busy, 170); T.eq(c.irq, 15); T.eq(c.cores, 2)
  local m = PF.parse_mem("MemTotal:         488448 kB\nMemFree:          150000 kB\nMemAvailable:     220000 kB\nBuffers:            2000 kB\nCached:            60000 kB\nShmem:             20000 kB\nSReclaimable:       8000 kB\n")
  T.eq(m.total, 488448 * 1024); T.eq(m.avail, 220000 * 1024); T.eq(m.files, 20000 * 1024); T.eq(m.cache, (2000 + 60000 - 20000 + 8000) * 1024)
  T.eq(PF.parse_mem(""), nil)
  -- SwapCached before Cached is not Cached; no MemAvailable (kernels before 3.14): free + cache
  local o = PF.parse_mem("MemTotal: 1000 kB\nMemFree: 300 kB\nSwapCached: 77 kB\nBuffers: 10 kB\nCached: 100 kB\nShmem: 20 kB\n")
  T.eq(o.cache, 90 * 1024); T.eq(o.avail, 390 * 1024)
end)

T.test("perf: a script's name, never its arguments", function()
  T.eq(PF.script("/usr/bin/lua\0/usr/lib/lookout/lookoutd.lua\0"), "lookoutd.lua")
  T.eq(PF.script("sh\0/tmp/x/turso-send.sh\0--token\0s3cret\0"), "turso-send.sh")
  T.eq(PF.script("lua\0-e\0print(1)\0"), nil)
  -- code, not a file: nothing from it, even when it names a script
  T.eq(PF.script("sh\0-c\0PASS=hunter2 backup.sh\0"), nil)
  T.eq(PF.script("sh\0PASS=hunter2 backup.sh\0"), nil)
  T.eq(PF.script("/bin/sh\0/etc/rc.common\0/etc/init.d/lookout\0start\0"), nil)
  T.eq(PF.script("ucode\0-S\0/usr/share/x/run.uc\0"), "run.uc")
  T.eq(PF.script("lua\0"), nil)
end)

T.test("perf: grouping by service, parent, name and kernel thread", function()
  local procs = {
    [1] = { pid = 1, ppid = 0, comm = "procd" },
    [900] = { pid = 900, ppid = 1, comm = "dnsmasq" },
    [901] = { pid = 901, ppid = 900, comm = "dnsmasq" },
    [950] = { pid = 950, ppid = 1, comm = "nlbwmon" },
    [960] = { pid = 960, ppid = 1, comm = "lua" },
    [961] = { pid = 961, ppid = 960, comm = "sh" },
    [970] = { pid = 970, ppid = 1, comm = "AdGuardHome" },
    [980] = { pid = 980, ppid = 1, comm = "lua" },
    [9] = { pid = 9, ppid = 2, comm = "ksoftirqd/0", kthread = true },
    [40] = { pid = 40, ppid = 2, comm = "mt76-tx phy0", kthread = true },
    [41] = { pid = 41, ppid = 2, comm = "kworker/0:1", kthread = true },
  }
  local cmds = { [960] = "/usr/bin/lua\0/opt/lookout/lookoutd.lua\0", [980] = "lua\0/root/other.lua\0" }
  local ctx = { svc = { [900] = "dnsmasq", [950] = "nlbwmon" }, procs = procs, cmd = function(pid) return cmds[pid] or "" end }
  local g = function(pid) return PF.group(procs[pid], ctx) end
  T.eq(g(1), "sys"); T.eq(g(900), "dns"); T.eq(g(901), "dns"); T.eq(g(950), "svc:nlbwmon")
  T.eq(g(960), "lookout"); T.eq(g(961), "lookout"); T.eq(g(970), "ads"); T.eq(g(980), "sys")
  T.eq(g(9), "net"); T.eq(g(40), "wifi"); T.eq(g(41), "sys")
end)

T.test("perf: split charges interrupts to net, scales double-counted ticks down, leaves the rest to sys", function()
  local P = function(pid, comm, group, ticks, start) return { pid = pid, comm = comm, group = group, ticks = ticks, cticks = 0, start = start or 10 } end
  local prev = { cpu = { total = 1000, busy = 100, irq = 20 }, boot_ticks = 5000,
    procs = { [1] = P(1, "hostapd", "wifi", 100), [2] = P(2, "lua", "lookout", 50), [9] = P(9, "ksoftirqd/0", "net", 300) } }
  -- 200 ticks pass: 80 busy, 30 of them interrupts; the processes add 70 (more than the 50 left)
  local cur = { cpu = { total = 1200, busy = 180, irq = 50 },
    procs = { [1] = P(1, "hostapd", "wifi", 140), [2] = P(2, "lua", "lookout", 70), [9] = P(9, "ksoftirqd/0", "net", 340), [3] = P(3, "sh", "lookout", 10, 5100) } }
  prev.procs[9].kthread, cur.procs[9].kthread = true, true   -- a user program by that name would count
  local w = PF.split(cur, prev)
  T.eq(w.el, 200); T.eq(w.busy, 80); T.eq(w.g.net, 30)
  T.near(w.g.wifi + w.g.lookout, 50, 1e-9)
  T.near(w.g.wifi, 40 * 50 / 70, 1e-9)
  T.eq(w.g.sys, nil)
  -- fewer process ticks than busy time: nothing scaled up, the rest is sys
  cur.procs[1].ticks, cur.procs[2].ticks, cur.procs[3] = 110, 55, nil
  w = PF.split(cur, prev)
  T.eq(w.g.wifi, 10); T.eq(w.g.lookout, 5); T.eq(w.g.sys, 35)
  -- a pid reused by another program counts from its start only when it started after the last scan
  cur.procs[2] = P(2, "lua", "lookout", 4, 100)
  T.eq(PF.split(cur, prev).g.lookout, nil)
  T.eq(PF.split(cur, nil), nil)
end)

T.test("perf: a reaped child's life is not charged to its parent twice", function()
  local P = function(pid, ppid, group, ticks, cticks, start) return { pid = pid, ppid = ppid, comm = "x", group = group, ticks = ticks, cticks = cticks or 0, start = start or 10 } end
  -- hostapd ran for an hour (360000 ticks, counted while it ran); procd reaps it in this window
  local prev = { cpu = { total = 1000, busy = 100, irq = 0 }, boot_ticks = 5000,
    procs = { [1] = P(1, 0, "sys", 50, 1000), [7] = P(7, 1, "wifi", 359990), [8] = P(8, 1, "lookout", 100) } }
  local cur = { cpu = { total = 1200, busy = 300, irq = 0 },
    procs = { [1] = P(1, 0, "sys", 52, 1000 + 360000), [8] = P(8, 1, "lookout", 250) } }
  local w = PF.split(cur, prev)
  -- lookout's 150 stand; procd gets its own 2 and hostapd's last 10; the rest (38) is sys's
  T.eq(w.g.lookout, 150); T.eq(w.g.sys, 50)
  -- a child that came and went between two readings counts in full
  cur.procs[1].cticks = 1000 + 359990 + 25
  T.eq(PF.split(cur, prev).p[1], 2 + 25)
  -- an orphan's life lands on init when its parent is gone too
  prev.procs[9] = P(9, 8, "lookout", 40)
  cur.procs[8] = nil; cur.procs[1].cticks = 1000 + 359990 + 100 + 40
  T.eq(PF.split(cur, prev).p[1], 2)
end)

T.test("perf: history rings stay aligned; a service that used nothing in the window leaves", function()
  local h, spec = { t = {}, cpu = {}, mem = {}, g = {} }, { n = 3 }
  PF.push(h, spec, { start = 60, el = 100, busy = 20, g = { net = 10, wifi = 10 }, mem = 2 * 104857600, memn = 2 })
  PF.push(h, spec, { start = 120, el = 100, busy = 10, g = { net = 5, ["svc:x"] = 5 }, mem = 0, memn = 0 })
  -- shares in tenths of a percent
  T.same(h.t, { 60, 120 }); T.same(h.cpu, { 200, 100 }); T.same(h.mem, { 102400, 0 })
  T.same(h.g.wifi, { 100, 0 }); T.same(h.g["svc:x"], { 0, 50 })
  PF.push(h, spec, { start = 180, el = 100, busy = 1, g = { net = 1 }, mem = 0, memn = 0 })
  PF.push(h, spec, { start = 240, el = 100, busy = 1, g = { net = 1 }, mem = 0, memn = 0 })
  T.same(h.t, { 120, 180, 240 }); T.eq(h.g.wifi, nil); T.same(h.g.net, { 50, 10, 10 })
end)

T.test("perf: a saved history that does not add up is dropped, the other kept", function()
  local tmp = T.tmpdir()
  local sys = require "lookout.sys"
  sys.setup({ own = { RUN = tmp } })
  T.writef(tmp .. "/perf-hist.json", '{"v":2,"h":{"t":[60,120],"cpu":[10,"x"],"mem":[1,2],"g":{}},'
    .. '"d":{"t":[300],"cpu":[10],"mem":[5],"g":{"net":[10]}}}')
  PF.init({ cfg = { run_dir = tmp } })
  T.eq(#PF.HIST.h.t, 0); T.same(PF.HIST.d.g.net, { 10 })
  T.writef(tmp .. "/perf-hist.json", '{"v":2,"h":{"t":[60],"cpu":[10],"mem":[1],"g":{"net":[1,2]}}}')
  PF.init({ cfg = { run_dir = tmp } }); T.eq(#PF.HIST.h.t, 0)
  os.execute("rm -rf " .. tmp)
end)

T.test("perf: save() keeps the closed minutes for the next start (a clean stop calls it)", function()
  local tmp = T.tmpdir()
  local sys = require "lookout.sys"
  sys.setup({ own = { RUN = tmp } })
  PF.init({ cfg = { run_dir = tmp } })
  PF.push(PF.HIST.h, { n = 60 }, { start = 60, el = 100, busy = 20, g = { net = 10 }, mem = 1048576, memn = 1 })
  PF.save()
  PF.init({ cfg = { run_dir = tmp } })
  T.same(PF.HIST.h.t, { 60 }); T.same(PF.HIST.h.cpu, { 200 }); T.same(PF.HIST.h.g.net, { 100 })
  T.eq(PF.SAVE_EVERY, 60)
  os.execute("rm -rf " .. tmp)
end)

T.test("perf: a real scan of this machine", function()
  local tmp = T.tmpdir()
  local sys = require "lookout.sys"
  sys.setup({ own = { RUN = tmp } })
  PF.init({ cfg = { run_dir = tmp } })
  PF.tick(1000)
  T.writef(tmp .. "/perf.want", "")
  local x = 0; for i = 1, 3e6 do x = x + i end   -- some processor time to see
  os.execute("sleep 1")
  PF.tick(1011)
  local d = sys.loadjson(tmp .. "/perf.json", nil)
  T.ok(d and d.v == 1, "perf.json written while the page is open")
  T.ok(d.mem and d.mem.total > 0 and d.mem.services > 0, "memory split")
  T.ok(type(d.groups) == "table" and #d.groups > 0, "groups")
  local ids = {}; for _, g in ipairs(d.groups) do ids[g.id] = g end
  T.ok(ids.net ~= nil, "net always listed")
  T.ok(d.cpu_pct ~= nil and d.cpu_pct >= 0 and d.cpu_pct <= 100, "processor now")
  os.execute("rm -rf " .. tmp)
end)

T.test("perf: stop releases the process baseline and skips clean-stop writes until re-enabled", function()
  local tmp = T.tmpdir()
  local sys = require "lookout.sys"
  sys.setup({ own = { RUN = tmp } })
  local ctx = { cfg = { run_dir = tmp } }
  PF.init(ctx)
  PF.tick(1000)
  PF.tick(1061)
  PF.stop()
  T.eq(PF.HIST, nil)
  os.remove(tmp .. "/perf-hist.json")
  PF.save()
  T.eq(T.readf(tmp .. "/perf-hist.json"), nil)
  PF.init(ctx)
  PF.tick(1200)
  T.eq(PF.doc(1200).cpu_pct, nil, "first scan after enabling has no earlier CPU sample")
  T.eq(#PF.HIST.h.t, 0, "no partial bucket from before the pause")
  os.execute("rm -rf " .. tmp)
end)

T.test("perf: per-core activity and interrupts use the elapsed interval", function()
  local a = { cpu = PF.parse_cpu("cpu  20 0 10 70 0 0 0 0\ncpu0 20 0 10 70 0 0 0 0\nintr 100\n"), t = 5, procs = {} }
  local b = { cpu = PF.parse_cpu("cpu  40 0 20 135 0 2 3 0\ncpu0 40 0 20 135 0 2 3 0\nintr 150\n"), t = 10, procs = {} }
  local w = PF.split(b, a)
  T.eq(w.intr_s, 10)
  T.eq(w.core_pct[1], 35)
  T.same(w.split_pct, { user = 20, sys = 10, irq = 5, idle = 65 })
  T.eq(PF.parse_statm("10 5 5"), 0)
end)
