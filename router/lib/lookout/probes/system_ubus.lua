-- probes/system_ubus: router identity, CPU/memory/load and storage on stock OpenWrt, from
-- `ubus call system board` / `ubus call system info` (procd), with /proc/stat for CPU jiffies
-- (ubus has none) and the thermal zones for temperature. Plan section 4, "system".
--
--   detect(ctx) -> score, reason       80 when `system board` answers with a release, else 0
--   new(ctx) -> sys_p
--     sys_p:board()        -> { model, vendor, firmware, openwrt, target, soc, kernel, hostname, board_name, rootfs }
--     sys_p:sample()       -> { cpu_total, cpu_idle, mem_total, mem_avail, load1, uptime, temp_c }
--                             jiffies, bytes, 1-minute load, seconds, degrees C (nil when no sensor)
--     sys_p:storage(paths) -> { [path] = { total, used, free } }   bytes; paths that fail are absent
--   parsers (pure, tests): parse_board(board_json, compatible_text) parse_info(info_json, stat_text)
--     parse_stat(text) -> total, idle    soc_name(compatible_text) -> "MediaTek MT7986A" | nil
--     temp(millideg_texts) -> highest zone in degrees C, or nil
local sys = require "lookout.sys"

local M = { DOMAIN = "system", SRC = "ubus" }

local VENDORS = { mediatek = "MediaTek", qcom = "Qualcomm", ralink = "MediaTek", brcm = "Broadcom", realtek = "Realtek",
                  marvell = "Marvell", rockchip = "Rockchip", allwinner = "Allwinner", airoha = "Airoha", econet = "EcoNet",
                  ti = "TI", lantiq = "Lantiq", intel = "Intel", bcm = "Broadcom", ipq = "Qualcomm", amlogic = "Amlogic" }

-- /proc/device-tree/compatible is NUL separated, most specific first: "jio,jidu6101\0mediatek,mt7986a\0"
-- The SoC is the last entry that is not the board itself.
function M.soc_name(compat)
  if type(compat) ~= "string" or compat == "" then return nil end
  local l = {}
  for e in compat:gmatch("[^%z\n]+") do l[#l + 1] = e end
  if #l < 2 then return nil end
  local v, chip = l[#l]:match("^([%w%-]+),([%w%-_]+)$")
  if not v then return nil end
  return (VENDORS[v] or v) .. " " .. chip:upper()
end

function M.parse_board(b, compat)
  if type(b) ~= "table" then return nil end
  local r = type(b.release) == "table" and b.release or {}
  local bn = b.board_name
  return {
    model = b.model, board_name = bn,
    vendor = type(bn) == "string" and bn:match("^([^,]+),") or nil,
    firmware = r.description or (r.distribution and r.version and (r.distribution .. " " .. r.version)) or nil,
    openwrt = r.version, target = r.target,
    soc = M.soc_name(compat) or b.system,
    kernel = b.kernel, hostname = b.hostname, rootfs = b.rootfs_type,
  }
end

function M.parse_stat(text)
  local l = (text or ""):match("^cpu%s+([^\n]+)")
  if not l then return nil end
  local f, tot = {}, 0
  for n in l:gmatch("%d+") do f[#f + 1] = tonumber(n); tot = tot + f[#f] end
  return tot, (f[4] or 0) + (f[5] or 0)
end

function M.temp(texts)
  local best
  for _, t in ipairs(texts or {}) do
    local v = tonumber((t or ""):match("^%s*(%-?%d+%.?%d*)"))
    if v then
      if v >= 200 or v <= -200 then v = math.floor(v / 100 + 0.5) / 10 end
      if v > -40 and v < 200 and v ~= 0 and (not best or v > best) then best = v end
    end
  end
  return best
end

-- info: `ubus call system info` (memory in bytes; load scaled by 65536)
function M.parse_info(info, stat, temps)
  local s = {}
  if type(info) == "table" then
    local m = type(info.memory) == "table" and info.memory or {}
    s.mem_total = tonumber(m.total)
    s.mem_avail = tonumber(m.available) or (m.free and ((tonumber(m.free) or 0) + (tonumber(m.buffered) or 0) + (tonumber(m.cached) or 0)))
    s.load1 = type(info.load) == "table" and tonumber(info.load[1]) and math.floor(info.load[1] / 65536 * 100 + 0.5) / 100 or nil
    s.uptime = tonumber(info.uptime)
  end
  s.cpu_total, s.cpu_idle = M.parse_stat(stat)
  s.temp_c = M.temp(temps)
  return s
end

M.THERMAL = { "/sys/class/thermal/thermal_zone0/temp", "/sys/class/thermal/thermal_zone1/temp",
              "/sys/class/thermal/thermal_zone2/temp", "/sys/class/thermal/thermal_zone3/temp" }

function M.detect()
  local b = sys.ubus("system", "board")
  if type(b) == "table" and type(b.release) == "table" then return 80, "ubus system board" end
  return 0, "no ubus system object"
end

function M.new()
  local o = {}
  function o:board()
    local b = sys.ubus("system", "board")
    if not b then return nil, "ubus system board failed" end
    return M.parse_board(b, sys.readf("/proc/device-tree/compatible"))
  end
  function o:sample()
    local temps = {}
    local zones = sys.ls and sys.ls("/sys/class/thermal") or {}
    if #zones > 0 then
      for _, z in ipairs(zones) do
        if z:match("^thermal_zone%d+$") then temps[#temps + 1] = sys.readf("/sys/class/thermal/" .. z .. "/temp") end
      end
    else
      for _, p in ipairs(M.THERMAL) do temps[#temps + 1] = sys.readf(p) end
    end
    if not M.temp(temps) then
      local hwmons = sys.ls and sys.ls("/sys/class/hwmon") or { "hwmon0", "hwmon1", "hwmon2", "hwmon3" }
      for _, h in ipairs(hwmons) do
        if h:match("^hwmon%d+$") then
          local dir = "/sys/class/hwmon/" .. h
          local entries = sys.ls and sys.ls(dir) or { "temp1_input", "temp2_input" }
          for _, f in ipairs(entries) do
            if f:match("^temp%d+_input$") then temps[#temps + 1] = sys.readf(dir .. "/" .. f) end
          end
        end
      end
    end
    local stat = sys.readf("/proc/stat")
    local meminfo = sys.readf("/proc/meminfo")
    local loadavg = sys.readf("/proc/loadavg")
    local s
    if meminfo and meminfo ~= "" then
      local mt = tonumber(meminfo:match("MemTotal:%s*(%d+)"))
      local ma = tonumber(meminfo:match("MemAvailable:%s*(%d+)"))
      if not ma then
        local mf = tonumber(meminfo:match("\nMemFree:%s*(%d+)")) or 0
        local bf = tonumber(meminfo:match("\nBuffers:%s*(%d+)")) or 0
        local ca = tonumber(meminfo:match("\nCached:%s*(%d+)")) or 0
        local sh = tonumber(meminfo:match("\nShmem:%s*(%d+)")) or 0
        local sr = tonumber(meminfo:match("\nSReclaimable:%s*(%d+)")) or 0
        ma = mf + math.max(0, bf + ca - sh + sr)
      end
      s = {
        mem_total = mt and mt * 1024 or nil,
        mem_avail = (mt and ma) and ma * 1024 or nil,
        load1 = loadavg and tonumber(loadavg:match("^(%S+)")) or nil,
        uptime = tonumber((sys.readf("/proc/uptime") or ""):match("^(%S+)")),
      }
      s.cpu_total, s.cpu_idle = M.parse_stat(stat)
      s.temp_c = M.temp(temps)
    else
      s = M.parse_info(sys.ubus("system", "info"), stat, temps)
    end
    if not s.mem_total and not s.cpu_total then return nil, "no system info" end
    return s
  end
  function o:storage(paths)
    local out = {}
    for _, p in ipairs(paths or {}) do
      local st = sys.statvfs(p)
      if st then out[p] = st end
    end
    return out
  end
  return o
end

return M
