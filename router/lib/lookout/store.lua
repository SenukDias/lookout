-- store: where durable history lives and how often it is written (plan sections 9.2, 9.3, 16.5).
--
-- Modes (cfg.storage_mode, UCI `storage.mode`):
--   flash  the data dir is on the router's own flash (or a vendor's persistent area): as before
--   usb    the data dir is on a USB stick or SD card. Before the data dir is first created, and
--          before every periodic save, check() makes sure it is still that mount. When the stick
--          is gone, files under the data dir are redirected (sys.redirect) to <run>/data-usb-missing
--          in RAM, an event is logged and a health item raised; nothing is ever written into the
--          empty mount directory on the root file system. When the same file system comes back
--          (the marker file .lookout-store holds this router's id), the RAM copy is moved back.
--   ram    history lives in <run>/data (RAM); a compressed snapshot goes to the configured data
--          dir (flash) every cfg.ram_snapshot_hours and on a clean stop, and is unpacked at start
--          when the RAM copy is empty. A power cut loses up to that many hours.
--   auto   the default: usb when the data dir is (or is meant to be: /mnt/..., /media/...) on a
--          removable mount, ram when it is on tmpfs, flash otherwise.
-- Write budget (cfg.write_budget_mb a day): sys.lua counts every byte written under the data dir
-- (sys.written, reset at midnight). Over budget, every() stretches periodic save intervals to
-- twice their length and one event is logged per day. Black-box writes after a disconnect and
-- clean-stop saves never go through every(): they are the reason the data exists.
-- Retention (owner's decision, plan 18.1 onboarding #7): 31 days of history on flash or USB,
-- 7 days in RAM mode or on the light tier, unless cfg.history_days / cfg.insights_days say otherwise.
--
-- Public:
--   setup(cfg) -> state         once, right after config.load (may change cfg.data_dir: ram mode)
--   state                       { mode, path, ram_dir, snapshot_dir, fallback, since, wrong, marker_ok,
--                                 tier (lookoutd sets it from the doctor report: retention) }
--   check(t) -> "lost" | "back" | nil     USB guard; call before periodic saves
--   every(seconds) -> seconds   a periodic save interval, doubled while over budget
--   over_budget() budget_bytes()
--   budget_tick(t, event_fn)    logs the over-budget event once a day
--   days() insights_days()      retention in days
--   snapshot(t, force) -> true when a snapshot was written (ram mode)
--   health(o) -> { { id, level, since, text, fix } }   o = { data_free }; health.lua's storage source
--   mount_of(path, mounts_text) -> { point, device, fstype } (pure; /proc/mounts layout)
--   attach(cfg)                 other processes (api.lua): use the collector's data dir (ram mode)
--                               and apply its redirect (USB stick missing), if any
local sys = require "lookout.sys"
local json = sys.json

local M = { MARKER = ".lookout-store" }
local S = { mode = "flash" }
M.state = S
local cfg

------------------------------------------------------------------ mounts
local function unesc(s) return (s:gsub("\\(%d%d%d)", function(o) return string.char(tonumber(o, 8)) end)) end
function M.mount_of(path, text)
  local best
  for line in (text or ""):gmatch("[^\n]+") do
    local dev, point, fstype, opts = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
    if point then
      point = unesc(point)
      if point == path or point == "/" or path:sub(1, #point + 1) == point .. "/" then
        if not best or #point >= #best.point then best = { point = point, device = dev, fstype = fstype, ro = (opts .. ","):find("^ro,") ~= nil } end
      end
    end
  end
  return best
end
local function mounts() return sys.readf("/proc/mounts") or "" end

local ROOTISH = { ["/"] = true, ["/overlay"] = true, ["/rom"] = true, ["/tmp"] = true }
local RAMFS = { tmpfs = true, ramfs = true }
-- the data dir is on a removable mount of its own (not the root file system or the overlay)
local function on_removable(path)
  local m = M.mount_of(path, mounts())
  return m ~= nil and not ROOTISH[m.point] and not RAMFS[m.fstype] and not m.ro, m
end
M.on_removable = on_removable
local function meant_removable(path) return path:match("^/mnt/") ~= nil or path:match("^/media/") ~= nil end

------------------------------------------------------------------ setup
local function marker_id() return tostring(cfg.router_id or "lookout") end

function M.setup(c)
  cfg = c
  S = { mode = "flash" }; M.state = S
  local want = cfg.storage_mode or "auto"
  local data = cfg.data_dir
  if want == "auto" then
    local m = M.mount_of(data, mounts())
    if m and RAMFS[m.fstype] then want = "ram_only"
    elseif on_removable(data) or meant_removable(data) then want = "usb"
    else want = "flash" end
  end
  S.path = data
  if want == "ram" then
    -- tier 1 in RAM; the configured data dir keeps the compressed snapshot
    S.mode, S.snapshot_dir = "ram", data
    S.ram_dir = cfg.run_dir .. "/data"
    cfg.snapshot_dir, cfg.data_dir = data, S.ram_dir
    sys.acct_root = data   -- only the snapshots reach flash
    S.path = S.ram_dir
    if not sys.exists(S.ram_dir .. "/hist.json") then M.restore() end
  elseif want == "ram_only" then
    S.mode = "ram"   -- the data dir already is RAM (no snapshot destination)
  elseif want == "usb" then
    S.mode = "usb"
    local ok = on_removable(data)
    if not ok then M.lose(sys.time()) else M.mark() end
  else
    S.mode = "flash"
  end
  M.publish()
  return S
end

-- the marker that tells this router's stick from another one at the same mount point
function M.mark()
  local f = S.path .. "/" .. M.MARKER
  local have = sys.readf(f)
  if not have then sys.exec("mkdir -p " .. S.path); sys.writef(f, marker_id() .. "\n"); have = marker_id() .. "\n" end
  S.marker_ok = have:gsub("%s+$", "") == marker_id()
  return S.marker_ok
end

-- the stick is gone: files under the data dir go to RAM from now on
function M.lose(t)
  if S.fallback then return end
  S.fallback, S.since = true, math.floor(t)
  S.ram_dir = cfg.run_dir .. "/data-usb-missing"
  sys.redirect(nil)
  sys.exec("mkdir -p " .. S.ram_dir .. "/days " .. S.ram_dir .. "/crashes")
  sys.redirect(S.path, S.ram_dir)
  M.publish()
end

-- the same file system is back: move what was written meanwhile onto it, stop redirecting
function M.back()
  sys.redirect(nil)
  local have = on_removable(S.path) and sys.readf(S.path .. "/" .. M.MARKER)
  local ok = have and have:gsub("%s+$", "") == marker_id()
  if not ok then sys.redirect(S.path, S.ram_dir); S.wrong = true; return false end
  sys.exec("cp -a " .. S.ram_dir .. "/. " .. S.path .. "/ && rm -rf " .. S.ram_dir)
  S.fallback, S.since, S.wrong = nil, nil, nil
  M.publish()
  return true
end

function M.check(t)
  if S.mode ~= "usb" then return nil end
  if not S.fallback then
    if on_removable(S.path) then return nil end
    M.lose(t); return "lost"
  end
  if on_removable(S.path) and M.back() then return "back" end
  return nil
end

-- <run>/store.json: the mode and the redirect, for api.lua and `lookout status`
function M.publish()
  if sys.replay then return end
  local from, to = sys.redirected()
  sys.writef(cfg.run_dir .. "/store.json", json.stringify({ mode = S.mode, path = S.path, fallback = S.fallback or false,
    since = S.since, redirect_from = from, redirect_to = to, snapshot_dir = S.snapshot_dir }))
end

function M.attach(c)
  local st = sys.loadjson((c.run_dir or "/tmp/lookout") .. "/store.json", nil)
  if type(st) ~= "table" then return nil end
  if st.mode == "ram" and type(st.snapshot_dir) == "string" and st.snapshot_dir == c.data_dir and type(st.path) == "string" then
    c.snapshot_dir, c.data_dir = st.snapshot_dir, st.path   -- ram mode: history lives in the run dir
  end
  if st.redirect_from and st.redirect_to then sys.redirect(st.redirect_from, st.redirect_to)
  elseif st.mode == "usb" then sys.redirect(nil) end
  return st
end

------------------------------------------------------------------ ram mode snapshots
local function snapfile() return (S.snapshot_dir or "") .. "/snapshot.tar.gz" end
function M.restore()
  if not S.snapshot_dir or not sys.exists(snapfile()) then sys.exec("mkdir -p " .. S.ram_dir); return false end
  sys.exec("mkdir -p " .. S.ram_dir .. " && tar -xzf " .. snapfile() .. " -C " .. S.ram_dir)
  return true
end
function M.snapshot(t, force)
  if S.mode ~= "ram" or not S.snapshot_dir then return false end
  local every = (tonumber(cfg.ram_snapshot_hours) or 6) * 3600
  if not force and t - (S.snap_at or t) < M.every(every) then S.snap_at = S.snap_at or t; return false end
  S.snap_at = t
  local f = snapfile()
  if sys.exec("mkdir -p " .. S.snapshot_dir .. " && tar -czf " .. f .. ".tmp -C " .. S.ram_dir .. " . && mv " .. f .. ".tmp " .. f) ~= 0 then return false end
  local st = sys.stat(f)
  if st and st.size then sys.count_write(f, st.size) end
  return true
end

------------------------------------------------------------------ write budget
function M.budget_bytes() return (tonumber(cfg and cfg.write_budget_mb) or 25) * 1048576 end
function M.over_budget() return (sys.written or 0) > M.budget_bytes() end
function M.every(s) return M.over_budget() and s * 2 or s end
function M.budget_tick(t, event)
  if not M.over_budget() then return end
  local day = sys.date("%Y-%m-%d", t)
  if S.budget_day == day then return end
  S.budget_day = day
  if event then event("router", "storage", string.format("Over today's write budget (%d MB): history is saved half as often until midnight.",
    math.floor(M.budget_bytes() / 1048576))) end
end

------------------------------------------------------------------ retention
-- Inclusive local calendar window. Midnight minus whole 24-hour periods
-- skips dates when a daylight saving change falls inside a long range.
function M.first_day(t, days)
  local d = sys.date("*t", t)
  d.day, d.hour, d.min, d.sec, d.isdst = d.day - days + 1, 12, 0, 0, nil
  return sys.date("%Y-%m-%d", sys.mktime(d))
end
local function short() return S.mode == "ram" or S.tier == "light" end
function M.days()
  local n = tonumber(cfg and cfg.history_days) or (short() and 7 or 31)
  return S.fallback and math.min(n, 7) or n
end
function M.insights_days() return tonumber(cfg and cfg.insights_days) or (short() and 7 or 35) end

------------------------------------------------------------------ permissions
-- Find the first directory along `path` that `user` cannot traverse (or read, for `path` itself).
-- Catches USB mounts like `/mnt/usb` formatted 0700 on another machine where root writes fine but
-- the unprivileged web server (`lookout`) gets EACCES on days/ and wifi.json.
local function has_x(c) return c == "x" or c == "s" or c == "t" end
function M.unreadable_dir(path, user, passwd, group, stat_fn)
  if type(path) ~= "string" or path:sub(1, 1) ~= "/" then return nil end
  if type(user) ~= "string" or user == "" or user == "root" then return nil end
  passwd = passwd or sys.readf("/etc/passwd") or ""
  local uid, gid
  for line in passwd:gmatch("[^\n]+") do
    local nm, u, g = line:match("^([^:]+):[^:]*:(%d+):(%d+):")
    if nm == user then uid, gid = tonumber(u), tonumber(g); break end
  end
  if not uid or uid == 0 then return nil end
  local gids = { [gid] = true }
  group = group or sys.readf("/etc/group") or ""
  for line in group:gmatch("[^\n]+") do
    local g, members = line:match("^[^:]+:[^:]*:(%d+):([^:\n]*)")
    if g and members ~= "" then
      for m in members:gmatch("[^,]+") do if m == user then gids[tonumber(g)] = true end end
    end
  end
  stat_fn = stat_fn or sys.stat
  local clean = path:gsub("/+$", "")
  if clean == "" then return nil end
  local cur = ""
  for seg in clean:gmatch("[^/]+") do
    cur = cur .. "/" .. seg
    local st = stat_fn(cur)
    if st and st.type == "dir" and type(st.modestr) == "string" and #st.modestr >= 9 then
      local off = st.uid == uid and 1 or (gids[st.gid] and 4 or 7)
      local can_x = has_x(st.modestr:sub(off + 2, off + 2))
      local can_r = st.modestr:sub(off, off) == "r"
      if not can_x or (cur == clean and not can_r) then return cur end
    end
  end
  return nil
end

------------------------------------------------------------------ health (plan 16.8)
-- o = { data_free = bytes free where history is kept } (health.lua's storage source)
M.FULL_BYTES = 5 * 1048576
function M.health(o)
  o = o or {}
  local h = {}
  if S.fallback then
    h[#h + 1] = { id = "storage_missing", level = "error", since = S.since,
      text = S.wrong and "A different USB stick is mounted where history is kept. New history is kept in memory and will be lost on reboot."
                     or "History storage is missing. New history is kept in memory and will be lost on reboot.",
      fix = "Plug the USB stick back in (lookout moves the history back by itself), or choose another place in Settings → Storage." }
  end
  if not S.fallback and not sys.replay and S.path then
    local u = cfg and cfg.server_user
    local bad = M.unreadable_dir(S.path, u)
    if bad then
      local cmd = bad == S.path and ("chmod a+rx " .. bad) or ("chmod a+x " .. bad)
      h[#h + 1] = { id = "storage_perms", level = "error",
        text = string.format("The dashboard cannot read saved history in %s because %s blocks access for the %s user.", S.path, bad, u),
        fix = string.format("Run %s on the router, or choose another folder in Settings → Storage.", cmd) }
    end
  end
  if M.over_budget() then
    h[#h + 1] = { id = "write_budget", level = "warn", since = S.budget_day and sys.mktime({ year = tonumber(S.budget_day:sub(1, 4)), month = tonumber(S.budget_day:sub(6, 7)), day = tonumber(S.budget_day:sub(9, 10)), hour = 0 }) or nil,
      text = string.format("More than %d MB written to storage today; periodic saves are stretched until midnight.", math.floor(M.budget_bytes() / 1048576)),
      fix = "Raise the daily write budget in Settings → Storage, or keep history on a USB stick." }
  end
  if not S.fallback and tonumber(o.data_free) and o.data_free < M.FULL_BYTES then
    h[#h + 1] = { id = "storage_full", level = "warn",
      text = string.format("Less than 5 MB is free where history is kept (%.1f MB). When it is full, new history is not saved.", o.data_free / 1048576),
      fix = "Free some space, or choose another place in Settings → Storage." }
  end
  return h
end

return M
