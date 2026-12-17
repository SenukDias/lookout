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
    local v = tonumber(tostring(t or ""):match("^%s*(%-?%d+%.?%d*)"))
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
    local proc = require "lookout.probes.system_proc"
    local s = M.parse_info(sys.ubus("system", "info"), proc.stat_head(), {})
    s.temp_c = proc.temp()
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
