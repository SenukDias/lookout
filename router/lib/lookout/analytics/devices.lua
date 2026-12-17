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
local NZ = require "lookout.device_fields"
local C = require "lookout.analytics.cast"
local LANS = require "lookout.lans"
local ring, r1, r2, delta = U.ring, U.r1, U.r2, U.delta
local now = sys.now
local mdns, BB, ct, dns = MD.state, BX.BB, US.ct, DNS.dns
local floor, abs, min = math.floor, math.abs, math.min
local sort = table.sort
local format, sbyte, ssub = string.format, string.byte, string.sub
local pairs, pcall, tonumber, tostring, type, next, require = pairs, pcall, tonumber, tostring, type, next, require
local loaded = package.loaded
local junk_name, wired_port = NZ.junk_name, NZ.wired_port
local daydev, now_for, md_info = Days.daydev, US.now_for, MD.info
local lans_wifi_segment = LANS.wifi_segment
local function desc2(a, b) return a[2] > b[2] end
local ERASE_KEYS = { "devspark", "retry", "lastip", "sigwarn", "heavy" }
local EMPTY_DD = { b = 0 }

local M = {}
M.JOIN_QUIET_S = 120   -- a device first listed with no address that gets one this soon after joining: its join is logged
local L, cfg, P, live, insq
local DEVB = 900  -- per-device 15-min buckets, 96 per day
local devacc
function M.init(L_)
  L, cfg, P, live, insq = L_, L_.cfg, L_.P, L_.live, I.q
  live.wired = {}
  devacc = { start = floor(now() / DEVB) * DEVB, b = {} }
end

function M.erase(mac)
  devacc.b[mac], live.wired[mac] = nil, nil
  for i = 1, 5 do live[ERASE_KEYS[i]][mac] = nil end
end

local function wired_acct(mac, key, ports, prates, flow_ok, flowrate, nlbwrate, dt, dt8, t_floor, min_dev, P_dev, devacc_b, devspark, bsince, usince)
  local port = ports and ports[mac]
  local r = (port and prates and prates[port])
            or (key and flow_ok and flowrate and flowrate[key])
            or (nlbwrate and nlbwrate[mac])
  if not r then
    -- Keep 15-min activity buckets time-aligned during idle intervals for tracked wired devices
    local pd = P_dev[mac]
    if pd and pd.wlast then
      pd.wlast = t_floor
      if not devacc_b[mac] then devacc_b[mac] = { bytes = 0, sig = 0, n = 0 } end
    end
    return
  end
  local down, up = r.down or 0, r.up or 0
  local mm = min_dev[mac]
  if not mm then mm = { d = 0, u = 0 }; min_dev[mac] = mm end
  mm.d = mm.d + down * dt8; mm.u = mm.u + up * dt8
  local b_tot = (down + up) * dt8
  if (down + up) / 8 > 2000 then mm.a = (mm.a or 0) + dt end
  local sp = devspark[mac]
  if not sp then sp = {}; devspark[mac] = sp end
  ring(sp, r2(down / 1e6), 30)
  local pd = P_dev[mac]
  if not pd then pd = { act = {}, sig = {}, first = t_floor }; P_dev[mac] = pd end
  pd.wlast = t_floor
  local da = devacc_b[mac]
  if not da then da = { bytes = 0, sig = 0, n = 0 }; devacc_b[mac] = da end
  bsince[mac] = (bsince[mac] or 0) + b_tot; usince[mac] = (usince[mac] or 0) + up * dt8
  da.bytes = da.bytes + b_tot
  local dd = daydev(mac); dd.b = dd.b + floor(b_tot)
end

local function devices_step(t, dt, st, ports, prates, flow_ok)
  pcall(MD.tick, t)
  -- devices
  local b = floor(t / DEVB) * DEVB
  local roll = b ~= devacc.start
  local devs, dn_devs = {}, 0
  local retryhist = { [5] = { 0, 0, 0, 0, 0, 0, 0 }, [2.4] = { 0, 0, 0, 0, 0, 0, 0 } }
  local bbs, bbn = {}, 0
  local prev_st = L.prev.st
  local initial = not prev_st and #P.events == 0
  local mac2ip = L.mac2ip
  local ip2name = L.ip2name
  local privacy = L.privacy
  local v6only = L.v6only
  local flowrate = L.flowrate
  local nlbwrate = L.nlbwrate
  local names = L.names
  local blocked = L.blocked
  local lans = L.lans
  local perdom = L.perdom
  local is_ap = cfg.topology == "ap"
  local hn_ignore = cfg.quirks.hostname_ignore
  local min_dev = H.minute.dev
  local devspark = live.devspark
  local live_retry = live.retry
  local live_present = live.present
  local live_lastip = live.lastip
  local live_sigwarn = live.sigwarn
  local live_heavy = live.heavy
  local live_nodeseen = live.nodeseen
  local P_dev = P.dev
  local P_seen = P.seen
  local devacc_b = devacc.b
  local bsince, usince = insq.bsince, insq.usince
  local dns_byip = dns.byip
  local ct_byip = ct.byip
  local t_floor = floor(t)
  local dt8 = dt / 8
  local apseen = L.apseen
  local nodes_now

  for mac, s in pairs(st) do
    local snode = s.node
    if snode then
      if not nodes_now then nodes_now = {} end
      nodes_now[snode] = true
    end
    local old = prev_st and prev_st[mac]
    local p = old
    -- (another access point's counters, or another association's: no difference to take)
    -- (an access point's association time is rounded to the second on its side and in its poll:
    -- a few seconds apart is the same association)
    if p and (p.node ~= snode or (p.assoc_id ~= s.assoc_id and not (tonumber(p.assoc_id) and tonumber(s.assoc_id)
      and abs(p.assoc_id - s.assoc_id) <= 3))) then p = nil end
    local band = tonumber(s.band)                    -- 5 or 2.4: the retry histogram and black box keys
    local sig = s.signal
    local link_tx, link_rx = s.tx_rate and s.tx_rate / 1e6, s.rx_rate and s.rx_rate / 1e6   -- Mbit/s as iw printed them
    local down, up = 0, 0
    local ip = mac2ip[mac]
    local has_v6 = v6only and v6only[mac]
    local key = ip or (has_v6 and mac) or nil   -- the tables below: its IPv4 address, or its MAC with IPv6 only
    -- another access point's station with no address on this router: listed while it is there,
    -- but no history, no events and no offline entry (an access point could list any MAC)
    local private = privacy and privacy[mac]
    local quiet = private or (snode ~= nil and not ip and not has_v6)
    local rsrc = "station"
    if snode then
      -- another access point's station: its byte counters there, else this router's connection
      -- counters, like a device behind a switch
      rsrc = nil
      local fkey = key and flowrate and flowrate[key]
      local fr = fkey or (nlbwrate and nlbwrate[mac])
      if s.ap_down and s.ap_up and not s.held then down, up, rsrc = s.ap_down, s.ap_up, "ap"
      elseif fr then down, up, rsrc = fr.down or 0, fr.up or 0, fkey and "flows" or "nlbwmon" end
      if p and dt > 0 then
        local dp, dr = delta(s.tx_packets or 0, p.tx_packets or 0), delta(s.tx_retries or 0, p.tx_retries or 0)
        if dp + dr > 0 then
          local r = live_retry[mac]
          if not r then r = { p = 0, r = 0 }; live_retry[mac] = r end
          r.p = r.p * 0.9 + dp; r.r = r.r * 0.9 + dr
        end
      end
    elseif p and dt > 0 then
      down = delta(s.tx_bytes or 0, p.tx_bytes or 0) * 8 / dt
      up = delta(s.rx_bytes or 0, p.rx_bytes or 0) * 8 / dt
      local dp, dr = delta(s.tx_packets or 0, p.tx_packets or 0), delta(s.tx_retries or 0, p.tx_retries or 0)
      local r = live_retry[mac]
      if not r then r = { p = 0, r = 0 }; live_retry[mac] = r end
      r.p = r.p * 0.97 + dp; r.r = r.r * 0.97 + dr
    end
    local r = live_retry[mac]
    local pct = (r and r.p > 20) and (r.r / (r.p + r.r) * 100) or 0
    local bin = pct >= 35 and 1 or pct >= 25 and 2 or pct >= 20 and 3 or pct >= 15 and 4 or pct >= 10 and 5 or pct >= 5 and 6 or 7
    if band then
      local rh = retryhist[band]
      if not rh then rh = { 0, 0, 0, 0, 0, 0, 0 }; retryhist[band] = rh end
      rh[bin] = rh[bin] + 1
    end

    if not private then bbn = bbn + 1; bbs[bbn] = { mac, band, sig or 0, s.inactive_ms or 0, floor(down / 1e3), floor(up / 1e3) } end
    local hn = ip and ip2name[ip]
    if hn and junk_name(hn, hn_ignore) then hn = nil end
    if not quiet then
      local mm = min_dev[mac]
      if not mm then mm = { d = 0, u = 0 }; min_dev[mac] = mm end
      mm.d = mm.d + down * dt8; mm.u = mm.u + up * dt8; mm.sig = sig
      if (down + up) / 8 > 2000 then mm.a = (mm.a or 0) + dt end  -- seconds with real traffic
    end
    local sp = devspark[mac]
    if not private then
      if not sp then sp = {}; devspark[mac] = sp end
      ring(sp, r2(down / 1e6), 30)
    elseif not sp then
      sp = {}
    end

    local pd = (not private and P_dev[mac]) or { act = {}, sig = {}, first = not private and t_floor or nil }
    if not quiet then
      P_dev[mac] = pd
      -- (the access point it was last on, kept with its history: after a restart, before that one
      -- answers, the device is still listed from the neighbour table, normalize.lua other_devices)
      pd.n = snode
    end
    -- a router that reads every network it serves: the network it is on, kept with its history
    -- (hist.json) so the offline list still says which network it was on
    if lans then pd.seg = lans_wifi_segment(L, not snode and s.ifname or nil, mac) end
    local dd = quiet and EMPTY_DD or nil
    if not quiet then
      local da = devacc_b[mac]
      if not da then da = { bytes = 0, sig = 0, n = 0 }; devacc_b[mac] = da end
      local b_tot = (down + up) * dt8
      bsince[mac] = (bsince[mac] or 0) + b_tot; usince[mac] = (usince[mac] or 0) + up * dt8
      da.bytes = da.bytes + b_tot; dd = daydev(mac); dd.b = dd.b + floor(b_tot); if sig then da.sig = da.sig + sig; da.n = da.n + 1 end
    end

    -- events
    if quiet then
      live_present[mac] = "quiet"
    elseif live_present[mac] ~= true then
      -- (an access point's first good answer, after a restart or after it was gone: its devices
      -- were there already, they are not joining; nor is one that just got an address, unless it
      -- joined just now: the access point's join comes before its DHCP request and neighbour entry)
      local fresh_join = live_present[mac] == "quiet" and s.connected_s and s.connected_s <= M.JOIN_QUIET_S
      if (not live_present[mac] or fresh_join) and prev_st and not (snode and not (live_nodeseen and live_nodeseen[snode])) then
        local where = snode and (" on " .. tostring(s.node_name or "an access point")) or ""
        -- (a device on an access point with no signal yet, a join the live feed saw before the next poll: none is written)
        E.event(mac, "join", format("Connected to %s%s%s%s.", tostring(s.ssid or "Wi-Fi"), where, (sig or not snode) and (" at " .. (sig or "?") .. " dBm") or "", s.channel and (" on channel " .. floor(s.channel)) or ""))
      end
      if initial and not snode and s.connected_s and s.connected_s >= 0
          and floor(t - s.connected_s) > (P.reset_at or 0) then
        E.event(mac, "join", "Connected to " .. tostring(s.ssid or "Wi-Fi") .. ".", t - s.connected_s)
      end
      mdns.last = min(mdns.last, t - 880)  -- ask who it is in about 20 s
      live_present[mac] = true
    end
    if not quiet and old and old.node == snode and old.band ~= s.band and band then
      local ob = tonumber(old.band)
      if ob and ob ~= band then
        E.event(mac, "roam", format("Switched from %g GHz to %g GHz.", ob, band))
      end
    end
    if not quiet then
      if ip and live_lastip[mac] ~= ip then
        if live_lastip[mac] then E.event(mac, "ip", is_ap and ("Has IP address " .. ip .. ".") or ("Got IP address " .. ip .. " from the router.")) end
        live_lastip[mac] = ip
      end
      if sig and sig <= -75 and not live_sigwarn[mac] then
        E.event(mac, "warn", format("Weak signal: %d dBm. Link rate %s Mbps.", sig, link_tx or "?")); live_sigwarn[mac] = t
      elseif sig and sig > -70 and live_sigwarn[mac] and t - live_sigwarn[mac] > 600 then live_sigwarn[mac] = nil end
      if down > 100e6 and not live_heavy[mac] then
        E.event(mac, "warn", format("Heavy download: %d Mbps.", floor(down / 1e6))); live_heavy[mac] = t
      elseif down < 20e6 and live_heavy[mac] and t - live_heavy[mac] > 900 then live_heavy[mac] = nil end
      P_seen[mac] = t_floor
    end
    -- (one on another access point is not on this box's Wi-Fi: once that one no longer shares its
    -- devices, it is listed from the neighbour table again, normalize.lua other_devices; the
    -- access point's id, so one whose list is good does not bring back a device that left it)
    if snode then
      if not apseen then apseen = {}; L.apseen = apseen end
      apseen[mac] = snode
    elseif apseen then
      apseen[mac] = nil
    end

    local ua, cu = now_for(not private and key, t)   -- "using now"
    local dq = not private and key and dns_byip[key]
    local doms, apps = {}, {}
    if dq then
      local an = 0
      if perdom ~= false then
        local dn = 0
        for k, v in pairs(dq) do
          if sbyte(k, 1) == 64 then an = an + 1; apps[an] = { ssub(k, 2), floor(v + 0.5) }
          else dn = dn + 1; doms[dn] = { k, floor(v + 0.5) } end
        end
        if dn > 1 then sort(doms, desc2) end
        for i = dn, 11, -1 do doms[i] = nil end
      else
        for k, v in pairs(dq) do
          if sbyte(k, 1) == 64 then an = an + 1; apps[an] = { ssub(k, 2), floor(v + 0.5) } end
        end
      end
      if an > 1 then sort(apps, desc2) end
    end

    dn_devs = dn_devs + 1
    devs[dn_devs] = {
      mac = mac, ip = ip, key = key, host = hn, name = names[mac], band = band, channel = s.channel, ssid = s.ssid,
      sig = sig, link_tx = link_tx, link_rx = link_rx, inactive = s.inactive_ms, conn = s.connected_s,
      down = floor(down), up = floor(up), retry = r1(pct), spark = sp,
      act = pd.act, sigh = pd.sig, first = pd.first, blocked = (not is_ap and blocked[mac]) or false,
      doms = doms, apps = apps, flows = key and ct_byip[key] or {}, blk = dd.blk or 0,
      using = { apps = ua, sites = cu.sites or {}, ips = cu.ips or 0, p2p = cu.p2p, media = cu.media, fresh = cu.fresh },
      md = md_info(ip),
      ifname = s.ifname, radio = s.radio, standard = s.standard, ltx_bps = s.tx_rate, lrx_bps = s.rx_rate,
      node = snode, age_s = s.age_s, held = s.held, rsrc = rsrc,
    }
  end
  -- the access points whose devices are in this tick (an access point gone altogether: stopped
  -- sharing, or held too long; its devices did not leave)
  live.nodeseen = nodes_now
  local live_mod
  for mac, how in pairs(live_present) do
    if not st[mac] then
      live_present[mac] = nil
      local was = prev_st and prev_st[mac]
      if how == "quiet" then devspark[mac], live_retry[mac] = nil, nil
      elseif not (was and (was.held or (was.node and not (nodes_now and nodes_now[was.node])))) then
        -- (live feed: why, when it said; on an access point, which one: its page lists its leaves)
        if live_mod == nil then live_mod = loaded["lookout.aplive"] or false end
        local text = (live_mod and live_mod.leave_text(mac)) or "Disconnected from Wi-Fi."
        if was and was.node and ssub(text, 1, 23) == "Disconnected from Wi-Fi" then
          text = "Disconnected from Wi-Fi on " .. tostring(was.node_name or "an access point") .. ssub(text, 24)
        end
        E.event(mac, "leave", text)
      end
      BB.dirty = true
    end
  end
  -- (a device seen on an access point: kept while it is listed or in the offline list)
  if apseen then
    for mac in pairs(apseen) do if not st[mac] and not P_seen[mac] then apseen[mac] = nil end end
  end
  -- Neighbour entries alone cannot distinguish cables from a quiet Wi-Fi station.
  -- A missing scan means unknown. A successful scan with no entry ends the session.
  if ports then
    local wired = {}
    if next(ports) ~= nil then
      local scan = { ports = ports, portmeta = L.portmeta }
      local fdb = loaded["lookout.probes.hosts_fdb"] or require("lookout.probes.hosts_fdb")
      local uplink_port = L.uplink and L.uplink.port
      local live_wired, wired_ready = live.wired, live.wired_ready
      for mac in pairs(ports) do
        if not st[mac] and not (privacy and privacy[mac]) and
            (mac2ip[mac] or (v6only and v6only[mac]) or is_ap) then
          local port = wired_port(L, scan, mac, fdb)
          if port and port ~= uplink_port then
            local ip, old = mac2ip[mac], live_wired[mac]
            if not old or old.port ~= port then
              if initial or wired_ready then
                E.event(mac, "join", "Connected by cable on " .. port .. (ip and " · " .. ip or "") .. ".")
              end
            elseif ip and old.ip ~= ip then
              E.event(mac, "ip", "IP address is now " .. ip .. ".")
            end
            wired[mac] = { port = port, ip = ip }
          end
        end
      end
    end
    live.wired, live.wired_ready = wired, true
  end

  -- wired / non-Wi-Fi LAN hosts with a live rate source (switch/bridge port, conntrack flows, or nlbwmon):
  -- accumulate daily bytes, 15-min activity buckets, per-minute history, and sparklines just like Wi-Fi stations
  if dt > 0 then
    local has_v6only = v6only and next(v6only) ~= nil
    if mac2ip then
      for mac, ip in pairs(mac2ip) do
        if not st[mac] and not (privacy and privacy[mac]) then
          wired_acct(mac, ip, ports, prates, flow_ok, flowrate, nlbwrate, dt, dt8, t_floor, min_dev, P_dev, devacc_b, devspark, bsince, usince)
        end
      end
    end
    if has_v6only then
      for mac in pairs(v6only) do
        if not (mac2ip and mac2ip[mac]) and not st[mac] and not (privacy and privacy[mac]) then
          wired_acct(mac, mac, ports, prates, flow_ok, flowrate, nlbwrate, dt, dt8, t_floor, min_dev, P_dev, devacc_b, devspark, bsince, usince)
        end
      end
    end
  end
  BX.push(t, bbs)
  if roll then
    for mac, da in pairs(devacc_b) do
      local pd = P_dev[mac]
      if pd then
        ring(pd.act, r2(da.bytes * 8 / DEVB / 1e6), 96)
        ring(pd.sig, da.n > 0 and floor(da.sig / da.n) or 0, 96)
      end
    end
    devacc = { start = b, b = {} }
  end

  -- offline devices seen in the last 24 h (and prune stale wired P.dev entries)
  local offline, on = {}, 0
  for mac, ts in pairs(P_seen) do
    if not st[mac] then
      if t - ts > 86400 then P_seen[mac] = nil; P_dev[mac] = nil
      else
        local ip = mac2ip[mac]
        local pd = P_dev[mac]
        on = on + 1
        offline[on] = { mac = mac, last = ts, name = names[mac], ip = ip, blocked = (not is_ap and blocked[mac]) or false, md = md_info(ip),
                        seg = pd and pd.seg }
      end
    end
  end
  for mac, pd in pairs(P_dev) do
    if not st[mac] and not P_seen[mac] and type(pd) == "table" and pd.wlast and t - pd.wlast > 86400 then
      P_dev[mac] = nil
    end
  end

  C.guess(devs, t, live)   -- AirPlay / Cast: sets using.cast / using.castto

  -- global apps
  local apps, gan = {}, 0
  for k, v in pairs(dns.apps) do gan = gan + 1; apps[gan] = { k, floor(v + 0.5) } end
  if gan > 1 then sort(apps, desc2) end
  return devs, offline, apps, retryhist
end
M.step = devices_step

return M
