-- analytics/perf: the Performance page (api op=perf, <run>/perf.json). Processor time and memory
-- per service, read from /proc: every process's ticks (/proc/<pid>/stat) and private memory
-- (/proc/<pid>/statm), grouped into services by procd's service list (`ubus call service list`),
-- the process's parents, its name and, for scripts, its script's name.
--
-- Public:
--   init(L)                 load the last history from <run>/perf-hist.json (a restart of lookout
--                           keeps it; a reboot starts over: the run dir is in RAM)
--   stop()                  release process snapshots and rings without writing history
--   save()                  write the history to <run>/perf-hist.json: every minute from tick, and
--                           on a clean stop, so a restart loses only the minute it stopped in
--   tick(t)                 a scan when due: every SCAN_LIVE s while the page keeps <run>/perf.want
--                           fresh, else every SCAN_IDLE s (under a minute apart, so no minute of the
--                           hour's history is skipped); while the page is open it also writes
--                           <run>/perf.json, at once from the last scan when the page has just
--                           opened. Off in replay and one-shot runs (lookoutd skips it).
--   doc(t)                  the document op=perf serves
--   pure helpers (tests): parse_stat(text), parse_statm(text), parse_cpu(text), parse_mem(text),
--   script(cmdline), group(p, ctx), split(scan, prev), push(ring, spec, bucket)
--
-- Groups: net (packets: the kernel's interrupt and softirq time, from /proc/stat, plus its
-- threaded-interrupt and NAPI threads), wifi, ads, lookout, dns, sys (the router's own system:
-- procd, netifd, ubusd, logd, rpcd, uhttpd, dropbear, kernel threads, short-lived programs);
-- any other procd service is "svc:<name>". The page names them; ids never change, so a chart
-- colour follows its service.
--
-- Accounting. The kernel's interrupt and softirq time is "net". Without IRQ time accounting the
-- kernel also charges a softirq tick to whatever task it interrupted, so process ticks can add up
-- to more than the busy time: they are scaled down to busy - net (never up). What is left over
-- (programs that started and ended between two scans with nobody waiting for them) is "sys".
-- ksoftirqd's own ticks are softirq time already counted in "net" and are skipped.
-- A parent's waited-for-children ticks jump by a child's whole life when it reaps the child; what
-- the last scan already saw of that child is taken back, so only its last moments count again.
--
-- History percentages (hist.*.cpu and hist.*.g) are whole tenths of a percent: 123 is 12.3%. The
-- JSON encoder writes a fraction with 17 digits, so integers keep the document a quarter the size.
local sys = require "lookout.sys"
local U = require "lookout.util"
local SP = require "lookout.probes.system_proc"
local json = sys.json
local r1 = U.r1
local floor, max, min = math.floor, math.max, math.min

local M = { SCAN_LIVE = 10, SCAN_IDLE = 30, SVC_EVERY = 120, SAVE_EVERY = 60, PAGE = 4096, TOP = 8 }
-- the two histories: the last hour by minute, the last 24 hours by 5 minutes
M.SPECS = { { k = "h", sec = 60, n = 60 }, { k = "d", sec = 300, n = 288 } }

-- procd service -> group (a service not here is its own group, "svc:<name>")
M.SERVICE = {
  wpad = "wifi", hostapd = "wifi", wpa_supplicant = "wifi",
  adguardhome = "ads",
  lookout = "lookout", ["lookout-tunnel"] = "lookout",
  dnsmasq = "dns", odhcpd = "dns",
  network = "sys", log = "sys", rpcd = "sys", uhttpd = "sys", dropbear = "sys", firewall = "sys",
  sysntpd = "sys", cron = "sys", system = "sys", ubus = "sys", procd = "sys", urngd = "sys",
  boot = "sys", done = "sys", gpio_switch = "sys", led = "sys", sysfixtime = "sys", umount = "sys",
}
-- process name -> group, for a process no service claims (vendor firmware, tarball installs)
M.COMM = {
  hostapd = "wifi", wpa_supplicant = "wifi", AdGuardHome = "ads", dnsmasq = "dns", odhcpd = "dns",
  procd = "sys", ubusd = "sys", netifd = "sys", logd = "sys", logread = "sys", rpcd = "sys", uhttpd = "sys",
  dropbear = "sys", ntpd = "sys", crond = "sys", cloudflared = "lookout",
}
-- kernel threads: packets and Wi-Fi drivers; any other kernel thread is "sys"
local KNET = { "^ksoftirqd/", "^napi/", "^irq/" }
local KWIFI = { "^mt76", "^mt79", "^ath", "^rtw", "^rtk", "^wl%d", "^phy%d", "^cfg80211", "^RtmpCmdQ", "^RtmpTimer", "^wifi", "^brcm", "^ieee80211" }

------------------------------------------------------------------ parsers (pure)
-- /proc/<pid>/stat: the name sits in parentheses and may hold spaces or parentheses itself
function M.parse_stat(s)
  if type(s) ~= "string" then return nil end
  local pid, comm, rest = s:match("^(%d+) %((.*)%) (.*)$")
  if not pid then return nil end
  local f = {}; for w in rest:gmatch("%S+") do f[#f + 1] = w end
  -- f[1] is field 3 (state): field k is f[k - 2]
  local flags = tonumber(f[7]) or 0
  return { pid = tonumber(pid), comm = comm, ppid = tonumber(f[2]) or 0,
           ticks = (tonumber(f[12]) or 0) + (tonumber(f[13]) or 0),     -- utime + stime
           cticks = (tonumber(f[14]) or 0) + (tonumber(f[15]) or 0),    -- children waited for
           start = tonumber(f[20]) or 0,
           kthread = floor(flags / 0x200000) % 2 == 1 }                -- PF_KTHREAD
end
-- /proc/<pid>/statm: pages; private = resident - shared (what the process holds of its own)
function M.parse_statm(s)
  local _, res, shr = (s or ""):match("^(%d+) (%d+) (%d+)")
  if not res then return nil end
  return max(0, tonumber(res) - tonumber(shr)) * M.PAGE
end
-- Match statm's resident-minus-shared estimate. VmRSS alone includes mapped files
-- and shared memory and would count the same pages in multiple services.
function M.parse_status_private(s)
  s = s or ""
  local function kb(key) return tonumber(s:match(key .. ":%s*(%d+)") or "") end
  local anon = kb("RssAnon")
  if anon then return anon * 1024 end
  local rss, files, shared = kb("VmRSS"), kb("RssFile"), kb("RssShmem")
  if rss and files and shared then return max(0, rss - files - shared) * 1024 end
end
-- /proc/stat: total and busy ticks, interrupt + softirq ticks, per-core ticks, intr counter, and core count
function M.parse_cpu(s)
  s = s or ""
  local l = s:match("^cpu%s+([^\n]+)"); if not l then return nil end
  local f = {}; for n in l:gmatch("%d+") do f[#f + 1] = tonumber(n) end
  local tot = 0; for i = 1, min(8, #f) do tot = tot + f[i] end
  local user = (f[1] or 0) + (f[2] or 0)
  local sys_t = f[3] or 0
  local idle = (f[4] or 0) + (f[5] or 0)
  local irq = (f[6] or 0) + (f[7] or 0)
  local per_core = {}
  for rest in s:gmatch("\ncpu%d+%s+([^\n]+)") do
    local cf = {}; for n in rest:gmatch("%d+") do cf[#cf + 1] = tonumber(n) end
    local ctot = 0; for i = 1, min(8, #cf) do ctot = ctot + cf[i] end
    local cbusy = ctot - (cf[4] or 0) - (cf[5] or 0)
    per_core[#per_core + 1] = { total = ctot, busy = cbusy }
  end
  local cores = #per_core
  local intr = tonumber(s:match("\nintr%s+(%d+)"))
  return { total = tot, busy = tot - idle, irq = irq, user = user, sys = sys_t, idle = idle,
           intr = intr, per_core = per_core, cores = cores > 0 and cores or nil }
end
-- /proc/meminfo, in bytes: total, available, free, cache (handed back when needed), files (tmpfs
-- and shared memory), slab, buffers/cached breakdown, and swap
function M.parse_mem(s)
  s = s or ""
  s = "\n" .. s   -- each key at a line start: "Cached" is not "SwapCached"
  local function kb(k) return (tonumber(s:match("\n" .. k .. ":%s*(%d+)")) or 0) * 1024 end
  local total = kb("MemTotal"); if total <= 0 then return nil end
  local shm, free = kb("Shmem"), kb("MemFree")
  local buffers, cached, sreclaim = kb("Buffers"), kb("Cached"), kb("SReclaimable")
  local cache = max(0, buffers + cached - shm + sreclaim)
  -- kernels before 3.14 have no MemAvailable: free plus what the cache hands back
  local avail = s:find("\nMemAvailable:") and kb("MemAvailable") or free + cache
  return { total = total, avail = avail, free = free, files = shm, cache = cache,
           buffers = buffers, cached = cached, sreclaim = sreclaim,
           slab = kb("Slab"), sunreclaim = kb("SUnreclaim"),
           swap_total = kb("SwapTotal"), swap_free = kb("SwapFree") }
end
-- a script's name from /proc/<pid>/cmdline (NUL-separated): the interpreter's first argument that
-- is not an option, when it is a plain path to a script; its last part only. Never anything else:
-- arguments can hold passwords, and `sh -c` / `lua -e` take code, not a file.
function M.script(cmd)
  local i = 0
  for a in (cmd or ""):gmatch("[^%z]+") do
    i = i + 1
    if i > 1 then
      if a:match("^%-[ce]") then return nil end
      if not a:match("^%-") then
        if not a:match("^[%w%._/%-]+$") then return nil end
        local b = a:match("([^/]+%.lua)$") or a:match("([^/]+%.uc)$") or a:match("([^/]+%.sh)$")
        return b
      end
    end
  end
end
-- the kernel's page size, from this process's own memory both ways (16K and 64K pages exist)
local function pagesize()
  local rss = tonumber((sys.readf("/proc/self/status") or ""):match("VmRSS:%s*(%d+)"))
  local res = tonumber((sys.readf("/proc/self/statm") or ""):match("^%d+ (%d+)"))
  if not (rss and res and res > 0) then return 4096 end
  local r, best = rss * 1024 / res, 4096
  for _, n in ipairs({ 4096, 16384, 65536 }) do if math.abs(r - n) < math.abs(r - best) then best = n end end
  return best
end

------------------------------------------------------------------ grouping
local function any(s, pats) for _, p in ipairs(pats) do if s:find(p) then return true end end return false end
-- ctx = { svc = {[pid] = service}, procs = {[pid] = p}, cmd = function(pid) -> cmdline }
function M.group(p, ctx, depth)
  if p.kthread or p.pid == 2 or p.ppid == 2 then
    if any(p.comm, KNET) then return "net" end
    if any(p.comm, KWIFI) then return "wifi" end
    return "sys"
  end
  -- the nearest parent (or itself) that procd started as a service
  local q, hops = p, 0
  while q and hops < 32 do
    local s = ctx.svc[q.pid]
    if s then return M.SERVICE[s] or ("svc:" .. s) end
    if q.ppid <= 1 then break end
    q, hops = ctx.procs[q.ppid], hops + 1
  end
  local g = M.COMM[p.comm]; if g then return g end
  -- a script: lookout's own programs are Lua or shell scripts under a lookout directory
  if p.comm == "lua" or p.comm == "sh" or p.comm == "ash" or p.comm == "tcpsvd" or p.comm:find("^lookout") then
    local c = ctx.cmd and ctx.cmd(p.pid) or ""
    if c:find("lookout", 1, true) then return "lookout" end
  end
  -- else what its parent is (a shell a program started belongs to that program)
  local up = p.ppid > 1 and ctx.procs[p.ppid]
  if up and (depth or 0) < 16 then return M.group(up, ctx, (depth or 0) + 1) end
  return "sys"
end

------------------------------------------------------------------ one scan
local L, RUN, HIST, st, acc

local function read_svc()
  local out = {}
  local v = sys.ubus("service", "list")
  if type(v) ~= "table" then return out end
  for name, s in pairs(v) do
    if type(s) == "table" and type(s.instances) == "table" then
      for _, i in pairs(s.instances) do if type(i) == "table" and tonumber(i.pid) then out[tonumber(i.pid)] = name end end
    end
  end
  return out
end

-- every process now: { [pid] = p } with p.mem (private bytes, nil for kernel threads)
local function read_procs()
  local procs = {}
  for _, n in ipairs(sys.ls("/proc")) do
    if n:match("^%d+$") then
      local p = M.parse_stat(sys.readf("/proc/" .. n .. "/stat"))
      if p then
        if not (p.kthread or p.ppid == 2 or p.pid == 2) then
          p.mem = M.parse_statm(sys.readf("/proc/" .. n .. "/statm"))
            or M.parse_status_private(sys.readf("/proc/" .. n .. "/status"))
        end
        procs[p.pid] = p
      end
    end
  end
  return procs
end

--[[ split(scan, prev) -> window, from two scans { cpu = parse_cpu, procs } (pure):
  { el = elapsed ticks, busy, g = {[group] = ticks}, p = {[pid] = ticks} } or nil (no previous scan,
  or nothing elapsed). Each process needs .group. A process new since prev that started after
  it counts all its ticks; one that was there counts what it added (its own and its waited-for
  children's). ]]
function M.split(cur, prev)
  if not (prev and cur.cpu and prev.cpu) then return nil end
  local el = cur.cpu.total - prev.cpu.total
  if el <= 0 then return nil end
  local busy = max(0, cur.cpu.busy - prev.cpu.busy)
  local net = min(busy, max(0, cur.cpu.irq - prev.cpu.irq))
  -- processes gone since prev: their parent (or init, which takes orphans) has their whole life in
  -- its waited-for ticks now; take back what prev already saw of them
  local back = {}
  for pid, o in pairs(prev.procs) do
    local p = cur.procs[pid]
    if not (p and p.start == o.start) then
      local up, was = cur.procs[o.ppid], prev.procs[o.ppid]
      local to = (up and was and up.start == was.start) and o.ppid or 1
      back[to] = (back[to] or 0) + o.ticks + o.cticks
    end
  end
  local raw, sum = {}, 0
  for pid, p in pairs(cur.procs) do
    local o = prev.procs[pid]
    local d
    if o and o.start == p.start then d = max(0, p.ticks - o.ticks) + max(0, p.cticks - o.cticks - (back[pid] or 0))
    elseif p.start >= (prev.boot_ticks or math.huge) then d = p.ticks + p.cticks end
    if d and d > 0 and not (p.kthread and p.comm:find("^ksoftirqd/")) then raw[pid] = d; sum = sum + d end
  end
  local room = busy - net
  local k = sum > room and sum > 0 and room / sum or 1
  local g, pt = { net = net }, {}
  local used = 0
  for pid, d in pairs(raw) do
    local v = d * k; pt[pid] = v; used = used + v
    local id = cur.procs[pid].group; g[id] = (g[id] or 0) + v
  end
  if room - used > 0.5 then g.sys = (g.sys or 0) + (room - used) end
  local split_pct
  if cur.cpu.user and prev.cpu.user then
    split_pct = {
      user = r1(max(0, cur.cpu.user - prev.cpu.user) / el * 100),
      sys  = r1(max(0, cur.cpu.sys - prev.cpu.sys) / el * 100),
      irq  = r1(net / el * 100),
      idle = r1(max(0, cur.cpu.idle - prev.cpu.idle) / el * 100),
    }
  end
  local core_pct
  if cur.cpu.per_core and prev.cpu.per_core and #cur.cpu.per_core > 0 then
    core_pct = {}
    for i = 1, #cur.cpu.per_core do
      local c1, c0 = cur.cpu.per_core[i], prev.cpu.per_core[i]
      if c1 and c0 and c1.total > c0.total then
        core_pct[i] = r1(min(100, max(0, c1.busy - c0.busy) / (c1.total - c0.total) * 100))
      else
        core_pct = nil -- no valid interval after a core comes online
        break
      end
    end
  end
  local dt = cur.t and prev.t and (cur.t - prev.t)
  local intr_s = (cur.cpu.intr and prev.cpu.intr and dt and dt > 0) and floor(max(0, cur.cpu.intr - prev.cpu.intr) / dt + 0.5) or nil
  return { el = el, busy = busy, g = g, p = pt, split_pct = split_pct, core_pct = core_pct, intr_s = intr_s }
end

-- add a closed bucket to a history ring (pure): every series stays as long as h.t
function M.push(h, spec, b)
  local n = #h.t
  local function ten(v) return b.el > 0 and floor(v / b.el * 1000 + 0.5) or 0 end   -- tenths of a percent
  U.ring(h.t, b.start, spec.n); U.ring(h.cpu, ten(b.busy), spec.n)
  U.ring(h.mem, b.memn > 0 and floor(b.mem / b.memn / 1024 + 0.5) or 0, spec.n)   -- kB used
  for id in pairs(b.g) do if not h.g[id] then local a = {}; for i = 1, n do a[i] = 0 end; h.g[id] = a end end
  for id, a in pairs(h.g) do U.ring(a, ten(b.g[id] or 0), spec.n) end
  -- a service that used nothing in the whole window leaves
  for id, a in pairs(h.g) do local z = true; for _, v in ipairs(a) do if v > 0 then z = false; break end end; if z then h.g[id] = nil end end
end

local function newhist() local o = {}; for _, s in ipairs(M.SPECS) do o[s.k] = { t = {}, cpu = {}, mem = {}, g = {} } end; return o end
local function fresh(start) return { start = start, el = 0, busy = 0, g = {}, mem = 0, memn = 0 } end

local function scan(t)
  if t - st.svc_t >= M.SVC_EVERY then st.svc, st.svc_t, st.gcache = read_svc(), t, {} end
  local cpu = M.parse_cpu(sys.readf("/proc/stat"))
  local mem = M.parse_mem(sys.readf("/proc/meminfo"))
  local procs = read_procs()
  local cmds = {}
  local ctx = { svc = st.svc, procs = procs, cmd = function(pid) if cmds[pid] == nil then cmds[pid] = sys.readf("/proc/" .. pid .. "/cmdline") or "" end return cmds[pid] end }
  local gc = {}
  for pid, p in pairs(procs) do
    local key = pid .. ":" .. p.start .. ":" .. p.comm   -- a new name is a new program (exec)
    p.group = st.gcache[key] or M.group(p, ctx); gc[key] = p.group
  end
  st.gcache = gc
  local up = SP.uptime()
  local cur = { cpu = cpu, procs = procs, mem = mem, t = t, boot_ticks = up and floor(up * 100) or nil }
  local w = M.split(cur, st.prev)
  st.prev, st.now = cur, w
  if not (w or mem) then return end
  for _, s in ipairs(M.SPECS) do
    local b = floor(t / s.sec) * s.sec
    local a = acc[s.k]
    if a and a.start ~= b then if a.el > 0 then M.push(HIST[s.k], s, a) end; a = nil end
    a = a or fresh(b); acc[s.k] = a
    if w then a.el = a.el + w.el; a.busy = a.busy + w.busy; for id, v in pairs(w.g) do a.g[id] = (a.g[id] or 0) + v end end
    if mem then a.mem = a.mem + (mem.total - mem.avail); a.memn = a.memn + 1 end
  end
end

------------------------------------------------------------------ the document
local function loadavg()
  local a, b, c = (sys.readf("/proc/loadavg") or ""):match("^(%S+) (%S+) (%S+)")
  return a and { tonumber(a), tonumber(b), tonumber(c) } or nil
end

function M.doc(t)
  local cur, w = st.prev, st.now
  local out = { v = 1, t = floor(t), every = M.SCAN_LIVE, hist = {} }
  if cur then
    out.cores = cur.cpu and cur.cpu.cores
    local m = cur.mem
    if m then
      local svc = 0
      for _, p in pairs(cur.procs) do svc = svc + (p.mem or 0) end
      out.mem = { total = m.total, avail = m.avail, free = m.free, cache = m.cache, files = m.files, services = svc,
                  core = max(0, m.total - m.free - m.cache - m.files - svc),
                  buffers = m.buffers, cached = m.cached, sreclaim = m.sreclaim,
                  slab = m.slab, sunreclaim = m.sunreclaim,
                  swap_total = m.swap_total, swap_free = m.swap_free }
    end
    -- every group with time or memory, and its busiest processes
    local G = {}
    local function gg(id) local g = G[id]; if not g then g = { id = id, ticks = 0, mem = 0, n = 0, procs = {} }; G[id] = g end; return g end
    if w then for id, v in pairs(w.g) do gg(id).ticks = v end end
    for pid, p in pairs(cur.procs) do
      local g = gg(p.group); g.n = g.n + 1; g.mem = g.mem + (p.mem or 0)
      local v = w and w.p[pid] or 0
      if v > 0 or (p.mem or 0) > 0 then g.procs[#g.procs + 1] = { p = p, v = v } end
    end
    out.groups = {}
    for id, g in pairs(G) do
      if g.ticks > 0 or g.mem > 0 or id == "net" then
        table.sort(g.procs, function(a, b) if a.v ~= b.v then return a.v > b.v end return (a.p.mem or 0) > (b.p.mem or 0) end)
        local pl = {}
        for i = 1, min(M.TOP, #g.procs) do
          local x = g.procs[i].p
          local name = x.comm
          if x.comm == "lua" or x.comm == "sh" or x.comm == "ash" or x.comm == "ucode" then name = M.script(sys.readf("/proc/" .. x.pid .. "/cmdline")) or x.comm end
          pl[i] = { pid = x.pid, name = name, cpu_pct = w and r1(g.procs[i].v / w.el * 100) or nil, mem_bytes = x.mem }
        end
        out.groups[#out.groups + 1] = { id = id, svc = id:match("^svc:(.+)$"), cpu_pct = w and r1(g.ticks / w.el * 100) or nil,
          mem_bytes = id ~= "net" and g.mem or nil, n = id ~= "net" and g.n or nil, top = pl }
      end
    end
    table.sort(out.groups, function(a, b) return a.id < b.id end)
    out.cpu_pct = w and r1(w.busy / w.el * 100) or nil
    if w then
      out.cpu_split = w.split_pct
      out.cpu_cores = w.core_pct
      out.intr_s = w.intr_s
    end
  end
  out.load = loadavg()
  out.temp_c = SP.temp()
  out.uptime_s = SP.uptime()
  local ct_c = tonumber(sys.readf("/proc/sys/net/netfilter/nf_conntrack_count") or "")
  local ct_m = tonumber(sys.readf("/proc/sys/net/netfilter/nf_conntrack_max") or "")
  if ct_c or ct_m then out.conntrack = { count = ct_c, max = ct_m } end
  if sys.statvfs then
    local ov = sys.statvfs("/overlay")
    local dp = (L and L.cfg and L.cfg.data_dir) or "/srv/lookout"
    local usb = sys.statvfs(dp)
    if ov or usb then out.storage = { overlay = ov, data = usb, data_path = dp } end
  end
  for _, s in ipairs(M.SPECS) do local h = HIST[s.k]; out.hist[s.k] = { sec = s.sec, t = h.t, cpu = h.cpu, mem = h.mem, g = h.g } end
  return out
end

------------------------------------------------------------------ loop
function M.stop()
  L, RUN, HIST, M.HIST, st, acc = nil, nil, nil, nil, nil, nil
end

function M.init(L_)
  L, RUN = L_, L_.cfg.run_dir
  st = { svc = {}, svc_t = -1e9, gcache = {}, last = -1e9, saved = 0 }
  acc = {}
  M.PAGE = pagesize()
  local h = sys.loadjson(RUN .. "/perf-hist.json", nil)
  HIST = newhist()
  -- a series of numbers as long as n (anything else and that history starts over)
  local function nums(a, n)
    if type(a) ~= "table" or #a ~= n then return false end
    for i = 1, n do if type(a[i]) ~= "number" then return false end end
    return true
  end
  if type(h) == "table" and h.v == 2 then
    for _, s in ipairs(M.SPECS) do
      local x = h[s.k]
      local n = type(x) == "table" and type(x.t) == "table" and #x.t or -1
      if n >= 0 and n <= s.n and nums(x.t, n) and nums(x.cpu, n) and nums(x.mem, n) then
        local ok = true; local g = type(x.g) == "table" and x.g or {}
        for id, a in pairs(g) do if type(id) ~= "string" or not nums(a, n) then ok = false end end
        if ok then HIST[s.k] = { t = x.t, cpu = x.cpu, mem = x.mem, g = g } end
      end
    end
  end
  M.HIST = HIST
end

function M.tick(t)
  if t < st.last then st.last, st.saved = -1e9, t end   -- the clock went back (time set after boot)
  local want = sys.stat(RUN .. "/perf.want")
  local open = want and t - want.mtime < 30
  local due = t - st.last >= (open and M.SCAN_LIVE or M.SCAN_IDLE) - 0.5
  if due then st.last = t; scan(t) end
  if open and st.prev then
    -- the page just opened: answer from the last scan now rather than after the next one
    local f = not due and sys.stat(RUN .. "/perf.json")
    if due or not f or t - f.mtime > M.SCAN_LIVE + 1 then sys.writef(RUN .. "/perf.json", json.stringify(M.doc(t))) end
  end
  if not due then return end
  if t - st.saved >= M.SAVE_EVERY then st.saved = t; M.save() end
end

-- the closed buckets only: the one still filling is lost, so a restart within the same minute
-- cannot add that minute twice. RAM, so saving every minute costs no flash.
function M.save()
  if not HIST then return end
  local o = { v = 2 }; for _, s in ipairs(M.SPECS) do o[s.k] = HIST[s.k] end
  sys.writef(RUN .. "/perf-hist.json", json.stringify(o))
end

return M
