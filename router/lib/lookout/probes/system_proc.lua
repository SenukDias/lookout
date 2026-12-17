-- probes/system_proc: CPU, memory, storage, uptime and load from /proc and df.
-- Probe interface (plan section 4): detect(ctx) -> score, reason; new(ctx) -> sys_p with
--   sys_p:board()        -> { model, vendor, firmware, openwrt, target, soc, kernel, hostname, board_name }
--   sys_p:sample()       -> { cpu_total, cpu_idle, mem_total, mem_avail, load1, uptime, temp_c }  jiffies, bytes, s
--   sys_p:storage(paths) -> { [path] = { total, used, free } }                                  bytes
-- Unknown values are nil, never 0 (plan 5.1). The plain functions below are the parsers the
-- object uses (and tests pin):
--   cpu()          -> total jiffies, idle jiffies
--   meminfo()      -> MemTotal kB, MemAvailable kB (0 when unknown)
--   df(path)       -> { total, used, free } kB (0 when unknown)
--   rss(pid)       -> VmRSS kB of a process ("self" for us), 0 if unknown
--   uptime()       -> seconds since boot, or nil
--   loadavg()      -> 1-minute load as text, or nil
--   temp()         -> first thermal zone in degrees C, or nil
--   cpus()         -> number of processors in /proc/cpuinfo, or nil
local sys = require "lookout.sys"
local readf, sh = sys.readf, sys.sh
local head = sys.readf_head or readf
local smatch, sgmatch, sbyte = string.match, string.gmatch, string.byte
local floor = math.floor
local tonumber, ipairs, type, setmetatable = tonumber, ipairs, type, setmetatable

local M = { DOMAIN = "system", SRC = "proc" }

function M.stat_head()
  local s = head("/proc/stat", 256)
  if s and #s == 256 and not s:find("\n", 1, true) then s = readf("/proc/stat") end
  return s
end

-- Zero-table, zero-substring /proc/stat first-line parser.
function M.cpu()
  local s = M.stat_head()
  if not s then return 0, 0 end
  local b1, b2, b3, b4 = sbyte(s, 1, 4)
  if b1 ~= 99 or b2 ~= 112 or b3 ~= 117 or (b4 ~= 32 and b4 ~= 9) then return 0, 0 end
  local tot, idle, idx = 0, 0, 0
  local pos, len = 5, #s
  while pos <= len do
    local b = sbyte(s, pos)
    if b == 10 then break end
    if b >= 48 and b <= 57 then
      local v = b - 48
      pos = pos + 1
      while pos <= len do
        b = sbyte(s, pos)
        if b < 48 or b > 57 then break end
        v = v * 10 + (b - 48)
        pos = pos + 1
      end
      idx = idx + 1
      tot = tot + v
      if idx == 4 or idx == 5 then idle = idle + v end
    else
      pos = pos + 1
    end
  end
  return tot, idle
end

function M.meminfo()
  local m = head("/proc/meminfo", 512)
  if m and #m == 512 and not smatch(m, "MemAvailable:%s*%d+%s+kB") then m = readf("/proc/meminfo") end
  if not m then return 0, 0 end
  return tonumber(smatch(m, "MemTotal:%s*(%d+)")) or 0, tonumber(smatch(m, "MemAvailable:%s*(%d+)")) or 0
end

function M.df(path)
  if sys.replay == false and type(sys.statvfs) == "function" then
    local st = sys.statvfs(path)
    if st then
      return {
        total = floor((st.total or 0) / 1024),
        used = floor((st.used or 0) / 1024),
        free = floor((st.free or 0) / 1024),
      }
    end
    return { total = 0, used = 0, free = 0 }
  end
  local o = sh("df -k " .. path)
  local tot, used, avail = smatch(o, "\n%S+%s+(%d+)%s+(%d+)%s+(%d+)")
  return { total = tonumber(tot) or 0, used = tonumber(used) or 0, free = tonumber(avail) or 0 }
end

function M.rss(pid)
  local st = pid and readf("/proc/" .. pid .. "/status")
  return st and tonumber(smatch(st, "VmRSS:%s*(%d+)")) or 0
end

function M.uptime()
  local s = readf("/proc/uptime")
  return s and tonumber(smatch(s, "^(%S+)")) or nil
end

function M.loadavg()
  local s = readf("/proc/loadavg")
  return s and smatch(s, "^(%S+)") or nil
end

local function parse_temp(raw)
  if not raw then return nil end
  local v = tonumber(smatch(raw, "^%s*(%-?%d+%.?%d*)") or "")
  if not v then return nil end
  if v >= 200 or v <= -200 then v = floor(v / 100 + 0.5) / 10 end
  if v > -40 and v < 200 and v ~= 0 then return v end
  return nil
end

local cached_temp_paths   -- nil = undiscovered; {} = none found; { path1, ... } = working paths

local function discover_temp_paths()
  local paths, best = {}, nil
  local zones = sys.ls and sys.ls("/sys/class/thermal") or {}
  if #zones == 0 then zones = { "thermal_zone0", "thermal_zone1", "thermal_zone2", "thermal_zone3" } end
  for _, z in ipairs(zones) do
    if smatch(z, "^thermal_zone%d+$") then
      local p = "/sys/class/thermal/" .. z .. "/temp"
      local v = parse_temp(readf(p))
      if v then
        paths[#paths + 1] = p
        if not best or v > best then best = v end
      end
    end
  end
  if best then return paths, best end
  local hwmons = sys.ls and sys.ls("/sys/class/hwmon") or {}
  if #hwmons == 0 then hwmons = { "hwmon0", "hwmon1", "hwmon2", "hwmon3" } end
  for _, h in ipairs(hwmons) do
    if smatch(h, "^hwmon%d+$") then
      local dir = "/sys/class/hwmon/" .. h
      local entries = sys.ls and sys.ls(dir) or { "temp1_input", "temp2_input" }
      for _, f in ipairs(entries) do
        if smatch(f, "^temp%d+_input$") then
          local p = dir .. "/" .. f
          local v = parse_temp(readf(p))
          if v then
            paths[#paths + 1] = p
            if not best or v > best then best = v end
          end
        end
      end
    end
  end
  return paths, best
end

function M.temp()
  if sys.replay ~= false then
    local _, best = discover_temp_paths()
    return best
  end
  if cached_temp_paths then
    if #cached_temp_paths == 0 then return nil end
    local best
    for i = 1, #cached_temp_paths do
      local v = parse_temp(readf(cached_temp_paths[i]))
      if v and (not best or v > best) then best = v end
    end
    if best then return best end
    cached_temp_paths = nil
  end
  local paths, best = discover_temp_paths()
  cached_temp_paths = paths
  return best
end

function M.cpus()
  local n = 0
  for line in sgmatch(readf("/proc/cpuinfo") or "", "[^\n]+") do if smatch(line, "^processor%s*:") then n = n + 1 end end
  return n > 0 and n or nil
end

local function trim(s) s = s and smatch(s, "^%s*(.-)%s*$"); return s ~= "" and s or nil end

------------------------------------------------------------------ probe interface
local P = {}
P.__index = P

function M.detect()
  if not readf("/proc/stat") then return 0, "no_proc_stat" end
  if not readf("/proc/meminfo") then return 5, "no_meminfo" end
  return 10, "proc"
end

function M.new(ctx) return setmetatable({ cfg = ctx.cfg }, P) end

-- identity strings: the profile's board values win on a vendor profile (they are what the
-- vendor firmware calls itself); on the generic profile what the router reports wins
function P:board()
  local cfg = self.cfg
  local rel = readf("/etc/openwrt_release") or ""
  local cpu = readf("/proc/cpuinfo") or ""
  local b = {
    model = trim(readf("/tmp/sysinfo/model")) or trim((readf("/proc/device-tree/model") or ""):gsub("%z", "")),
    board_name = trim(readf("/tmp/sysinfo/board_name")),
    openwrt = rel:match("DISTRIB_RELEASE='([^']*)'"),
    target = rel:match("DISTRIB_TARGET='([^']*)'"),
    firmware = rel:match("DISTRIB_DESCRIPTION='([^']*)'"),
    kernel = (readf("/proc/version") or ""):match("^Linux version (%S+)"),
    hostname = trim(readf("/proc/sys/kernel/hostname")),
    soc = trim(cpu:match("\nHardware%s*:%s*([^\n]+)") or cpu:match("system type%s*:%s*([^\n]+)") or cpu:match("model name%s*:%s*([^\n]+)")),
  }
  local pb = cfg.board or {}
  local vendor_profile = cfg.P and cfg.P.id ~= "generic"
  if vendor_profile then
    b.model, b.soc, b.firmware = pb.model or b.model, (pb.soc ~= "" and pb.soc) or b.soc, pb.fw or b.firmware
  else
    b.model = b.model or pb.model
    b.soc = b.soc or ((pb.soc ~= "" and pb.soc) or nil)
    b.firmware = b.firmware or (b.openwrt and ("OpenWrt " .. b.openwrt)) or pb.fw
  end
  b.vendor = pb.vendor
  return b
end

function P:sample()
  local tot, idle = M.cpu()
  local mt, ma = M.meminfo()
  return { cpu_total = tot > 0 and tot or nil, cpu_idle = tot > 0 and idle or nil,
           mem_total = mt > 0 and mt * 1024 or nil, mem_avail = mt > 0 and ma * 1024 or nil,
           load1 = tonumber(M.loadavg() or ""), uptime = M.uptime(), temp_c = M.temp() }
end

function P:storage(paths)
  local out = {}
  for _, p in ipairs(paths or {}) do
    local d = M.df(p)
    if d.total > 0 then out[p] = { total = d.total * 1024, used = d.used * 1024, free = d.free * 1024 } end
  end
  return out
end

return M
