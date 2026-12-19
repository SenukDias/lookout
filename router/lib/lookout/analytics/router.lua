-- analytics/router: router status for state.router: CPU and memory history, flash and RAM
-- disk use, our own memory, the data and run dir sizes, and (RAM only) the flash-write
-- accounting of sys.lua in <run>/writes.json.
-- Public: init(L); step(st, ctot, cidle, mt, ma, up_s) -> cpu_pct, uptime_s   (status in L.rsys;
-- rsys.storage = sys_p:storage{base, "/tmp"} in bytes)
local sys = require "lookout.sys"
local U = require "lookout.util"
local H = require "lookout.analytics.history"
local SP = require "lookout.probes.system_proc"
local ST = require "lookout.store"
local json = sys.json
local readf, writef = sys.readf, sys.writef
local ring, r1 = U.ring, U.r1

local M = {}
local L, rsys, BASE, RUN
function M.init(L_) L, rsys = L_, L_.rsys; BASE, RUN = L.cfg.base, L.cfg.run_dir end

local function data_path()
  local s = ST.state
  local p = (s and s.fallback and s.ram_dir)
         or (s and s.mode == "ram" and s.snapshot_dir)
         or (s and s.path)
         or (L.cfg and L.cfg.data_dir)
         or BASE
  if not p or p == BASE or p:sub(1, #BASE + 1) == BASE .. "/" then return BASE end
  return p
end

local function sys_step(st, ctot, cidle, mt, ma, up_s)
  local cpu_pct = 0
  if L.prev.ctot and ctot > L.prev.ctot then cpu_pct = 100 * (1 - (cidle - L.prev.cidle) / (ctot - L.prev.ctot)) end
  H.minute.cpu = H.minute.cpu + cpu_pct; H.minute.mem = H.minute.mem + (mt > 0 and (mt - ma) / mt * 100 or 0); H.minute.n = H.minute.n + 1
  local ncl = 0; for _ in pairs(st) do ncl = ncl + 1 end; H.minute.clients = math.max(H.minute.clients, ncl)
  ring(rsys.cpuh, r1(cpu_pct), 60); ring(rsys.memh, mt > 0 and r1((mt - ma) / mt * 100) or 0, 60)
  local dp = data_path()
  if L.tickn % 5 == 1 then
    rsys.self_kb = SP.rss("self")
    local hpid = (readf(RUN .. "/httpd.pid") or ""):match("%d+") or rsys.httpd_pid
    local httpd_kb = hpid and SP.rss(hpid) or 0
    if httpd_kb == 0 then
      -- lookout's own web server (httpd.lua --daemon: the lowest pid is the server, a higher one a
      -- child answering one request), or the uhttpd a tarball started for it
      hpid = nil
      local low
      for _, p in ipairs(sys.ls("/proc")) do
        if p:match("^%d+$") then
          local cmd = readf("/proc/" .. p .. "/cmdline") or ""
          if cmd:find("lookout", 1, true) then
            if cmd:find("httpd.lua\0--daemon", 1, true) then
              local n = tonumber(p)
              if not low or n < low then low = n; hpid = p end
            elseif not low and cmd:find("uhttpd", 1, true) then hpid = p; break end
          end
        end
      end
      rsys.httpd_pid = hpid
      if hpid then httpd_kb = SP.rss(hpid) end
    end
    rsys.httpd_kb = httpd_kb
  end
  if L.tickn % 15 == 1 then
    local paths = dp == "/tmp" and { "/tmp" } or { dp, "/tmp" }
    rsys.storage = L.probes.system:storage(paths)
  end
  if L.tickn % 150 == 1 then rsys.data_kb = sys.dirkb(dp); rsys.tmp_kb = sys.dirkb(RUN) end
  -- flash writes so far today, per data-dir file (plan 9.3); RAM only, never in replay
  if L.tickn % 150 == 2 and not sys.replay then writef(RUN .. "/writes.json", json.stringify({ day = sys.writes_day, bytes = sys.written, files = sys.writes })) end
  return cpu_pct, up_s or 0
end
M.step = sys_step

return M
