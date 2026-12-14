-- analytics/devices: one cycle of per-device work. Rates from the Wi-Fi counters, retry rate,
-- join / leave / IP / weak signal / heavy download events, 15-min activity buckets, the
-- black box snapshot, "using now", the offline list and the global app ranking.
-- Public:
--   init(L)
--   step(t, dt, st) -> devs, offline, apps, retryhist     (st: wifi_p:stations(), plan section 4 shape,
--                     with the connected access points' stations merged in: apfeed.merge, s.node set)
-- A station of another access point (s.node): its rates come from that access point's byte
-- counters (apfeed.lua: s.ap_down / s.ap_up, the average between its last two answers; rate source
-- "ap"), else from this router's connection counters (L.flowrate, else nlbwmon), which miss what the
-- hardware forwards on its own; its retries count only between two answers of the same association. One held
-- by an access point that stopped answering (s.held) has no signal; when it goes, no "Disconnected"
-- is logged (nobody knows it left).
-- The device records are internal (normalize.lua turns them into schema v2 devices).
local sys = require "lookout.sys"
local U = require "lookout.util"
local E = require "lookout.analytics.events"
local H = require "lookout.analytics.history"
local Days = require "lookout.analytics.days"
local I = require "lookout.analytics.insights"
local MD = require "lookout.analytics.mdns"
local BX = require "lookout.analytics.blackbox"
local US = require "lookout.analytics.using"
local DNS = require "lookout.analytics.dnsstate"
local NZ = require "lookout.normalize"
local C = require "lookout.analytics.cast"
local LANS = require "lookout.lans"
local LIVE = require "lookout.aplive"   -- live feed: why a device left (aplive.lua)
local ring, r1, r2 = U.ring, U.r1, U.r2
local now = sys.now
local mdns, BB, ct, dns = MD.state, BX.BB, US.ct, DNS.dns

local M = {}
M.JOIN_QUIET_S = 120   -- a device first listed with no address that gets one this soon after joining: its join is logged
local L, cfg, P, live, insq
local DEVB = 900  -- per-device 15-min buckets, 96 per day
local devacc
function M.init(L_)
  L, cfg, P, live, insq = L_, L_.cfg, L_.P, L_.live, I.q
  devacc = { start = math.floor(now() / DEVB) * DEVB, b = {} }
end

function M.erase(mac)
  devacc.b[mac] = nil
  for _, k in ipairs({ "devspark", "retry", "lastip", "sigwarn", "heavy" }) do live[k][mac] = nil end
end

local LINK_CACHE_TTL = 120
local function rad_meta(L, radio_id, ifname)
  for _, r in ipairs(L.rad or {}) do
    if radio_id and r.id == radio_id then return r.band, r.channel, r.width_mhz end
    for _, b in ipairs(r.bss or {}) do
      if ifname and b.ifname == ifname then return r.band, r.channel, r.width_mhz end
    end
  end
end

local function devices_step(t, dt, st, ports, prates, flow_ok)
  pcall(MD.tick, t)
  L.link_cache = L.link_cache or {}
  -- devices
  local b = math.floor(t / DEVB) * DEVB
  local roll = b ~= devacc.start
  local devs = {}
  local retryhist = { [5] = { 0, 0, 0, 0, 0, 0, 0 }, [2.4] = { 0, 0, 0, 0, 0, 0, 0 } }
  local bbs = {}
  for mac, s in pairs(st) do
    local p = L.prev.st and L.prev.st[mac]
    -- (another access point's counters, or another association's: no difference to take)
    -- (an access point's association time is rounded to the second on its side and in its poll:
    -- a few seconds apart is the same association)
    if p and (p.node ~= s.node or (p.assoc_id ~= s.assoc_id and not (tonumber(p.assoc_id) and tonumber(s.assoc_id)
      and math.abs(p.assoc_id - s.assoc_id) <= 3))) then p = nil end
    local band = tonumber(s.band)                    -- 5 or 2.4: the retry histogram and black box keys
    local sig = s.signal
    local link_tx, link_rx = s.tx_rate and s.tx_rate / 1e6, s.rx_rate and s.rx_rate / 1e6   -- Mbit/s as iw printed them
    local down, up = 0, 0
    local ip = L.mac2ip[mac]
    local key = ip or LANS.key(L, mac)   -- the tables below: its IPv4 address, or its MAC with IPv6 only
    -- another access point's station with no address on this router: listed while it is there,
    -- but no history, no events and no offline entry (an access point could list any MAC)
    local private = L.privacy and L.privacy[mac]
    local quiet = private or (s.node ~= nil and not ip and not (L.v6only and L.v6only[mac]))
    local rsrc = "station"
    if s.node then
      -- another access point's station: its byte counters there, else this router's connection
      -- counters, like a device behind a switch
      rsrc = nil
      local fr = key and L.flowrate and L.flowrate[key] or (L.nlbwrate and L.nlbwrate[mac])
      if s.ap_down and s.ap_up and not s.held then down, up, rsrc = s.ap_down, s.ap_up, "ap"
      elseif fr then down, up, rsrc = fr.down or 0, fr.up or 0, (L.flowrate and L.flowrate[key]) and "flows" or "nlbwmon" end
      if p and dt > 0 then
        local dp, dr = math.max(0, (s.tx_packets or 0) - (p.tx_packets or 0)), math.max(0, (s.tx_retries or 0) - (p.tx_retries or 0))
        if dp + dr > 0 then
          local r = live.retry[mac] or { p = 0, r = 0 }
          r.p = r.p * 0.9 + dp; r.r = r.r * 0.9 + dr; live.retry[mac] = r
        end
      end
    elseif p and dt > 0 then
      down = math.max(0, (s.tx_bytes or 0) - (p.tx_bytes or 0)) * 8 / dt
      up = math.max(0, (s.rx_bytes or 0) - (p.rx_bytes or 0)) * 8 / dt
      local dp, dr = math.max(0, (s.tx_packets or 0) - (p.tx_packets or 0)), math.max(0, (s.tx_retries or 0) - (p.tx_retries or 0))
      local r = live.retry[mac] or { p = 0, r = 0 }
      r.p = r.p * 0.97 + dp; r.r = r.r * 0.97 + dr; live.retry[mac] = r
    end
    local r = live.retry[mac]
    local pct = (r and r.p > 20) and (r.r / (r.p + r.r) * 100) or 0
    local bin = pct >= 35 and 1 or pct >= 25 and 2 or pct >= 20 and 3 or pct >= 15 and 4 or pct >= 10 and 5 or pct >= 5 and 6 or 7
    if band then
      local rh = retryhist[band]
      if not rh then rh = { 0, 0, 0, 0, 0, 0, 0 }; retryhist[band] = rh end
      rh[bin] = rh[bin] + 1
    end

    if not private then bbs[#bbs + 1] = { mac, band, sig or 0, s.inactive_ms or 0, math.floor(down / 1e3), math.floor(up / 1e3) } end
    local extra_ign = cfg.quirks.hostname_ignore
    local dhcp_hn = (L.dhcp_mac2name and L.dhcp_mac2name[mac]) or (ip and L.dhcp_ip2name and L.dhcp_ip2name[ip])
    local arp_hn = ip and ((L.arp_ip2name and L.arp_ip2name[ip]) or (L.ip2name and L.ip2name[ip]))
    local hn = U.clean_name(dhcp_hn, extra_ign) or U.clean_name(arp_hn, extra_ign)
    local r_band, r_ch, r_width = rad_meta(L, s.radio, s.ifname)
    if not band and r_band then band = tonumber(r_band) or band end
    local eff_ch = s.channel or r_ch
    L.link_cache[mac] = {
      type = "wifi", radio = s.radio, ifname = s.ifname, ssid = s.ssid,
      band = band or r_band, channel = eff_ch, width_mhz = r_width,
      node = s.node, ts = t,
    }
    if not quiet then
      local mm = H.minute.dev[mac] or { d = 0, u = 0 }; H.minute.dev[mac] = mm
      mm.d = mm.d + down * dt / 8; mm.u = mm.u + up * dt / 8; mm.sig = sig
      if (down + up) / 8 > 2000 then mm.a = (mm.a or 0) + dt end  -- seconds with real traffic
    end
    local sp = live.devspark[mac] or {}
    if not private then ring(sp, r2(down / 1e6), 30); live.devspark[mac] = sp end

    local pd = (not private and P.dev[mac]) or { act = {}, sig = {}, first = not private and math.floor(t) or nil }
    if not quiet then P.dev[mac] = pd end
    -- (the access point it was last on, kept with its history: after a restart, before that one
    -- answers, the device is still listed from the neighbour table, normalize.lua other_devices)
    if not quiet then pd.n = s.node end
    -- a router that reads every network it serves: the network it is on, kept with its history
    -- (hist.json) so the offline list still says which network it was on
    if L.lans then pd.seg = LANS.wifi_segment(L, not s.node and s.ifname or nil, mac) end
    local dd = quiet and { b = 0 } or nil
    if not quiet then
      local da = devacc.b[mac] or { bytes = 0, sig = 0, n = 0 }; devacc.b[mac] = da
      insq.bsince[mac] = (insq.bsince[mac] or 0) + (down + up) * dt / 8; insq.usince[mac] = (insq.usince[mac] or 0) + up * dt / 8
      da.bytes = da.bytes + (down + up) * dt / 8; dd = Days.daydev(mac); dd.b = dd.b + math.floor((down + up) * dt / 8); if sig then da.sig = da.sig + sig; da.n = da.n + 1 end
    end

    -- events
    live.lastband = live.lastband or {}
    live.seeded = live.seeded or {}
    local function has_mac_event(m)
      local ml = tostring(m or ""):lower()
      for i = #(P.events or {}), 1, -1 do
        local ev = P.events[i]
        if ev and tostring(ev[2] or ""):lower() == ml then return true end
      end
      return false
    end
    if quiet then
      live.present[mac] = "quiet"
    elseif live.present[mac] ~= true then
      local fresh_join = live.present[mac] == "quiet" and s.connected_s and s.connected_s <= M.JOIN_QUIET_S
      local where = s.node and (" on " .. tostring(s.node_name or "an access point")) or ""
      if (not live.present[mac] or fresh_join) and L.prev.st and not (s.node and not (live.nodeseen or {})[s.node]) then
        E.event(mac, "join", string.format("Connected to %s%s%s%s.", tostring(s.ssid or "Wi-Fi"), where, (sig or not s.node) and (" at " .. (sig or "?") .. " dBm") or "", s.channel and (" on channel " .. math.floor(s.channel)) or ""))
      elseif not live.present[mac] and not live.seeded[mac] and not (s.node and not (live.nodeseen or {})[s.node]) then
        if not has_mac_event(mac) then
          local at = s.connected_s and math.floor(t - math.min(s.connected_s, 86400 * 7)) or (pd.first or math.floor(t))
          E.event(mac, "join", string.format("Connected to %s%s%s%s.", tostring(s.ssid or "Wi-Fi"), where, (sig or not s.node) and (" at " .. (sig or "?") .. " dBm") or "", s.channel and (" on channel " .. math.floor(s.channel)) or ""), at)
        end
      end
      live.seeded[mac] = true
      mdns.last = math.min(mdns.last, t - 880)  -- ask who it is in about 20 s
      live.present[mac] = true
    end
    if not quiet and band then
      if live.lastband[mac] and live.lastband[mac] ~= band then
        E.event(mac, "roam", string.format("Switched Wi-Fi band from %s GHz to %s GHz%s.", tostring(live.lastband[mac]), tostring(band), eff_ch and (" on channel " .. math.floor(eff_ch)) or ""))
      end
      live.lastband[mac] = band
    end
    if quiet then -- (no events, no history)
    elseif ip and live.lastip[mac] ~= ip then
      if live.lastip[mac] then E.event(mac, "ip", cfg.topology == "ap" and ("Has IP address " .. ip .. ".") or ("Got IP address " .. ip .. " from the router.")) end
      live.lastip[mac] = ip
    end
    if quiet then -- (as above)
    elseif sig and sig <= -75 and not live.sigwarn[mac] then
      E.event(mac, "warn", string.format("Weak signal: %d dBm. Link rate %s Mbps.", sig, link_tx or "?")); live.sigwarn[mac] = t
    elseif sig and sig > -70 and live.sigwarn[mac] and t - live.sigwarn[mac] > 600 then live.sigwarn[mac] = nil end
    if quiet then -- (as above)
    elseif down > 100e6 and not live.heavy[mac] then
      E.event(mac, "warn", string.format("Heavy download: %d Mbps.", math.floor(down / 1e6))); live.heavy[mac] = t
    elseif down < 20e6 and live.heavy[mac] and t - live.heavy[mac] > 900 then live.heavy[mac] = nil end
    if not quiet then P.seen[mac] = math.floor(t) end
    -- (one on another access point is not on this box's Wi-Fi: once that one no longer shares its
    -- devices, it is listed from the neighbour table again, normalize.lua other_devices; the
    -- access point's id, so one whose list is good does not bring back a device that left it)
    L.apseen = L.apseen or {}; L.apseen[mac] = s.node

    local ua, cu = US.now_for(not private and key, t)   -- "using now"
    local dq = not private and key and dns.byip[key]
    local doms, apps = {}, {}
    if dq then
      for k, v in pairs(dq) do
        if k:sub(1, 1) == "@" then apps[#apps + 1] = { k:sub(2), math.floor(v + 0.5) }
        else doms[#doms + 1] = { k, math.floor(v + 0.5) } end
      end
      table.sort(doms, function(a, b2) return a[2] > b2[2] end); while #doms > 10 do table.remove(doms) end
      table.sort(apps, function(a, b2) return a[2] > b2[2] end)
    end

    devs[#devs + 1] = {
      mac = mac, ip = ip, key = key, host = hn, name = L.names[mac], band = band, channel = eff_ch, width_mhz = r_width, ssid = s.ssid,
      sig = sig, link_tx = link_tx, link_rx = link_rx, inactive = s.inactive_ms, conn = s.connected_s,
      down = math.floor(down), up = math.floor(up), retry = r1(pct), spark = sp,
      act = pd.act, sigh = pd.sig, first = pd.first, blocked = (cfg.topology ~= "ap" and L.blocked[mac]) or false,
      doms = doms, apps = apps, flows = key and ct.byip[key] or {}, blk = dd.blk or 0,
      using = { apps = ua, sites = cu.sites or {}, ips = cu.ips or 0, p2p = cu.p2p, media = cu.media, fresh = cu.fresh },
      md = MD.info(ip),
      ifname = s.ifname, radio = s.radio, standard = s.standard, ltx_bps = s.tx_rate, lrx_bps = s.rx_rate,
      node = s.node, age_s = s.age_s, held = s.held, rsrc = rsrc,
      latency_ms = L.devlat and L.devlat[mac] or nil,
    }
  end
  -- the access points whose devices are in this tick (an access point gone altogether: stopped
  -- sharing, or held too long; its devices did not leave)
  local nodes_now = {}
  for _, s in pairs(st) do if s.node then nodes_now[s.node] = true end end
  live.nodeseen = nodes_now
  for mac, how in pairs(live.present) do
    if not st[mac] then
      live.present[mac] = nil
      local was = L.prev.st and L.prev.st[mac]
      if how == "quiet" then live.devspark[mac], live.retry[mac] = nil, nil
      elseif not (was and (was.held or (was.node and not nodes_now[was.node]))) then
        -- (live feed: why, when it said; on an access point, which one: its page lists its leaves)
        local text = LIVE.leave_text(mac) or "Disconnected from Wi-Fi."
        if was and was.node then text = text:gsub("^Disconnected from Wi%-Fi", function() return "Disconnected from Wi-Fi on " .. tostring(was.node_name or "an access point") end, 1) end
        E.event(mac, "leave", text)
      end
      BB.dirty = true
    end
  end
  -- (a device seen on an access point: kept while it is listed or in the offline list)
  for mac in pairs(L.apseen or {}) do if not st[mac] and not P.seen[mac] then L.apseen[mac] = nil end end
  -- wired / non-Wi-Fi LAN hosts with a live rate source (switch/bridge port, conntrack flows, or nlbwmon):
  -- accumulate daily bytes, 15-min activity buckets, per-minute history, and sparklines just like Wi-Fi stations
  if dt > 0 then
    local seen_w = {}
    live.w_present = live.w_present or {}
    live.seeded = live.seeded or {}
    local function wired_acct(mac, key)
      if st[mac] or seen_w[mac] or (L.privacy and L.privacy[mac]) then return end
      seen_w[mac] = true
      local ip = L.mac2ip and L.mac2ip[mac]
      local port = ports and ports[mac]
      if not live.w_present[mac] then
        if not live.seeded[mac] then
          local found = false
          local ml = tostring(mac or ""):lower()
          for i = #(P.events or {}), 1, -1 do
            local ev = P.events[i]
            if ev and tostring(ev[2] or ""):lower() == ml then found = true; break end
          end
          if not found then
            local at = (P.dev[mac] and P.dev[mac].first) or math.floor(t)
            E.event(mac, "join", string.format("Connected via Wired LAN%s%s.", port and (" (" .. tostring(port) .. ")") or "", ip and (" · " .. ip) or ""), at)
          end
          live.seeded[mac] = true
        elseif L.prev.st then
          E.event(mac, "join", string.format("Connected via Wired LAN%s%s.", port and (" (" .. tostring(port) .. ")") or "", ip and (" · " .. ip) or ""))
        end
        live.w_present[mac] = true
      end
      if ip and live.lastip[mac] ~= ip then
        if live.lastip[mac] then E.event(mac, "ip", cfg.topology == "ap" and ("Has IP address " .. ip .. ".") or ("Got IP address " .. ip .. " from the router.")) end
        live.lastip[mac] = ip
      end
      local r = (port and prates and prates[port])
                or (key and flow_ok and L.flowrate and L.flowrate[key])
                or (L.nlbwrate and L.nlbwrate[mac])
      if not r then
        -- Keep 15-min activity buckets time-aligned during idle intervals for tracked wired devices
        if P.dev[mac] and P.dev[mac].wlast then
          P.dev[mac].wlast = math.floor(t)
          if not devacc.b[mac] then devacc.b[mac] = { bytes = 0, sig = 0, n = 0 } end
        end
        return
      end
      local down, up = r.down or 0, r.up or 0
      local mm = H.minute.dev[mac] or { d = 0, u = 0 }; H.minute.dev[mac] = mm
      mm.d = mm.d + down * dt / 8; mm.u = mm.u + up * dt / 8
      if (down + up) / 8 > 2000 then mm.a = (mm.a or 0) + dt end
      local sp = live.devspark[mac] or {}
      ring(sp, r2(down / 1e6), 30); live.devspark[mac] = sp
      local pd = P.dev[mac] or { act = {}, sig = {}, first = math.floor(t) }
      pd.wlast = math.floor(t)
      P.dev[mac] = pd
      local da = devacc.b[mac] or { bytes = 0, sig = 0, n = 0 }; devacc.b[mac] = da
      local b_tot = (down + up) * dt / 8
      insq.bsince[mac] = (insq.bsince[mac] or 0) + b_tot; insq.usince[mac] = (insq.usince[mac] or 0) + up * dt / 8
      da.bytes = da.bytes + b_tot
      local dd = Days.daydev(mac); dd.b = dd.b + math.floor(b_tot)
    end
    for mac, ip in pairs(L.mac2ip or {}) do wired_acct(mac, ip) end
    for mac in pairs(L.v6only or {}) do wired_acct(mac, mac) end
  end
  BX.push(t, bbs)
  if roll then
    for mac, da in pairs(devacc.b) do
      local pd = P.dev[mac]
      if pd then
        ring(pd.act, r2(da.bytes * 8 / DEVB / 1e6), 96)
        ring(pd.sig, da.n > 0 and math.floor(da.sig / da.n) or 0, 96)
      end
    end
    devacc = { start = b, b = {} }
  end

  -- offline devices seen in the last store.days() days (and prune stale wired P.dev entries)
  local offline = {}
  for mac, ts in pairs(P.seen) do
    if not st[mac] then
      if t - ts > (require("lookout.store").days() * 86400) then P.seen[mac] = nil; P.dev[mac] = nil
      else offline[#offline + 1] = { mac = mac, last = ts, name = L.names[mac], ip = L.mac2ip[mac], blocked = (cfg.topology ~= "ap" and L.blocked[mac]) or false, md = MD.info(L.mac2ip[mac]),
                                     seg = P.dev[mac] and P.dev[mac].seg } end
    end
  end
  for mac, pd in pairs(P.dev) do
    if not st[mac] and not P.seen[mac] and type(pd) == "table" and pd.wlast and t - pd.wlast > 86400 then
      P.dev[mac] = nil
    end
  end
  for mac, lc in pairs(L.link_cache) do
    if t - lc.ts > LINK_CACHE_TTL then L.link_cache[mac] = nil end
  end

  C.guess(devs, t, live)   -- AirPlay / Cast: sets using.cast / using.castto

  -- global apps
  local apps = {}
  for k, v in pairs(dns.apps) do apps[#apps + 1] = { k, math.floor(v + 0.5) } end
  table.sort(apps, function(a, b2) return a[2] > b2[2] end)
  return devs, offline, apps, retryhist
end
M.step = devices_step

return M
