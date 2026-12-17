-- analytics/adblock: ad blocker status for the state document, from the ad block probe
-- (L.probes.adblock: ab_p:status() / update(), plan section 4), the day's top blocked
-- domains, and the daily list refresh around 4 AM.
-- Public: init(L); tick(t); st (the probe's status, replaced every tick);
--         ab (st with today's counts: { on, count (0 if unknown), updated, busy, msg, allow, today, top,
--             adguard = { can, why, download_bytes, installed_bytes, free_bytes, mem_bytes, mem_free_bytes, mem_need_bytes } | nil })
local sys = require "lookout.sys"
local Days = require "lookout.analytics.days"

local M = { ab = { on = false }, st = { on = false }, upstream = nil }
local L, P, ONESHOT
local up_at = -1e9
function M.init(L_)
  L, P = L_, L_.P
  ONESHOT = L.cfg.oneshot
  M.upstream, up_at = nil, -1e9
end
function M.reload() up_at = -1e9 end

local ab_try, wired, empty_n = 0, false, 0
local EMPTY_WAIT = { 300, 900, 3600 }
local SHOWN_WHY = { flash = 1, ram = 1, memory = 1, firewall = 1, dns_port = 1, port_3000 = 1 }
local function cmp_desc2(a, b) return a[2] > b[2] end
-- AdGuard Home in place of the built-in list (adguard_setup.lua): can this router take it, and how
-- big is it (the package feed's figures, asked every 6 hours; the checks themselves are cheap)
local offer, offer_at, sized_at, free_kb = nil, -1e9, -1e9, nil
local function adguard_offer(t, s)
  if ONESHOT or L.cfg.topology == "ap" then return nil end
  if s.engine == "adguard" then return nil end
  if t - offer_at < 600 then
    if not offer then return nil end
    -- free memory changes by the minute: read it every time (the other checks every 10 minutes).
    -- Refused below 120 MB free, offered again above 135, so it does not flip near the line
    if offer.can or offer.why == "memory" then
      local kb = tonumber(((sys.readf("/proc/meminfo") or ""):match("MemAvailable:%s*(%d+)")) or "")
      if kb then
        local fk = free_kb or require("lookout.adguard_setup").FREE_KB
        local ok = kb >= fk + (offer.can and 0 or 15 * 1024)
        offer.mem_free_bytes, offer.can, offer.why = kb * 1024, ok, (not ok) and "memory" or nil
      end
    end
    return offer
  end
  local AG = require "lookout.adguard_setup"
  free_kb = AG.FREE_KB
  local sizes = t - sized_at > 21600
  local ok, r = pcall(AG.offer, L.cfg, { probe_sizes = sizes })
  if sizes then sized_at = t end
  offer_at = t
  -- shown on OpenWrt with a package manager only: elsewhere it is never possible, nothing to say
  local shown = ok and r and (r.ok or SHOWN_WHY[r.why or ""])
  offer = shown and { can = r.ok == true, why = r.why, download_bytes = r.download_bytes, installed_bytes = r.installed_bytes, free_bytes = r.free_bytes,
                     mem_bytes = r.mem_bytes, mem_free_bytes = r.mem_free_bytes, mem_need_bytes = r.mem_need_bytes } or nil
  if not sys.replay then
    package.loaded["lookout.adguard_setup"] = nil
    package.loaded["lookout.platform"] = nil
    if not package.loaded["lookout.probes.dns_adguard"] and not package.loaded["lookout.probes.adblock_adguard"] then
      package.loaded["lookout.probes.adguard"] = nil
    end
  end
  return offer
end
local function adblock_tick(t)
  local s = L.probes.adblock:status() or { on = false, allow = {} }
  -- an install set up before the list was in dnsmasq's config: wire it once, when it is on
  if not wired and not ONESHOT and (s.on or (s.deny and #s.deny > 0)) and L.probes.adblock.wire then wired = true; pcall(L.probes.adblock.wire, L.probes.adblock) end
  local top = {}
  for d, n in pairs(Days.DAY.blk or {}) do top[#top + 1] = { d, n } end
  table.sort(top, cmp_desc2); while #top > 10 do table.remove(top) end
  local upd = s.updated
  M.st = s
  if not sys.replay and not ONESHOT and L.cfg.topology ~= "ap" and t - up_at >= 60 then
    up_at = t
    local ok, u = pcall(require("lookout.dns_provider").read, L.cfg)
    if ok then M.upstream = u end
    package.loaded["lookout.dns_provider"] = nil
  end
  M.ab = { on = s.on, count = s.count or 0, updated = upd, busy = s.busy,
         msg = s.msg, allow = s.allow, deny = s.deny, today = P.today.blocked or 0, top = top, adguard = adguard_offer(t, s) }
  -- AdGuard Home keeps its lists in RAM on OpenWrt but their dates in its settings: after a
  -- reboot it has no rules yet looks fresh, and its own retry at boot (before the WAN is up)
  -- fails, then waits a day. Empty lists are asked for again after 5, 15, then every 60 minutes
  -- (a list that stays empty: its address is gone, or the line is down for long).
  local empty = s.engine == "adguard" and s.lists and #s.lists > 0 and s.count == 0
  if not empty then empty_n = 0 end
  local wait = empty and (EMPTY_WAIT[math.max(empty_n, 1)] or EMPTY_WAIT[#EMPTY_WAIT]) or 1800
  if M.ab.on and not M.ab.busy and s.managed ~= false and not ONESHOT and t - ab_try > wait and
     (empty or not upd or t - upd > 172800 or (t - upd > 72000 and sys.date("%H") == "04")) then
    ab_try = t; if empty then empty_n = empty_n + 1 end
    L.probes.adblock:update()
  end
end
M.tick = adblock_tick

return M
