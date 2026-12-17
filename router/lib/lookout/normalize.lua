-- normalize: probe output and analytics state -> the schema v2 state document (plan section 5,
-- docs/schema.md, docs/schema/state.v2.schema.json). The only place that knows the v2 layout on
-- the router side; v1.lua turns a v2 document back into v1 for `api.lua?op=state&v=1`.
--
-- Rules (plan 5.1): units in the field names; unknown is nil (absent), never 0 or ""; MACs
-- lower-case; bands "2.4" / "5" / "6"; direction from the device's point of view.
--
-- Public:
--   SCHEMA = 2
--   build(L, x) -> state table
--     L  lookoutd's shared state (cfg, P, rsys, rad, isp_peer, lat, live, names, blocked, mac2ip,
--        ip2name, caps, board, VENDOR, vcall, v6nb, v6map; on a router that reads every network it
--        serves (lans.lua): lans, netof (mac -> segment id off the main LAN), v6only (mac ->
--        segment id of a device with IPv6 addresses only))
--     x  this cycle: t, interval_s, up_s, cpu_pct, sample, down_bps, up_bps, devs, offline, apps,
--        uplink (access point: { gateway, mac, port, counted }, lookoutd),
--        retryhist, sync_state, topo (net_p:topology()), dns_status, stations, ports (hosts_p:ports()
--        mac -> port), portmeta, port_rates (port -> { down, up } bit/s, ports with one MAC),
--        lookouts (peers.list(): the other lookouts found; nil when finding them is off),
--        lookouts_more (peers.more(): how many more answered than the list holds),
--        feeding (an access point paired with its main router: { paired, router?, last? }),
--        lookouts_unlisted (peers.unlisted(): the latest of those),
--        lookouts_missing (peers.missing(): confirmed boxes not in the list),
--        nodes (nodes.list(): this box, the access points named and the lookouts confirmed; nil when none)
--     L.storage: storage_p:candidates() (data dir tier when the config does not set one)
local sys = require "lookout.sys"
local U = require "lookout.util"
local H = require "lookout.analytics.history"
local Days = require "lookout.analytics.days"
local US = require "lookout.analytics.using"
local AB = require "lookout.analytics.adblock"
local DNS = require "lookout.analytics.dnsstate"
local ST = require "lookout.store"
local floor = math.floor
local smatch, ssub, sgsub, sbyte, sfind = string.match, string.sub, string.gsub, string.byte, string.find
local tsort = table.sort
local pairs, ipairs, next, type, tostring, tonumber, pcall, require = pairs, ipairs, next, type, tostring, tonumber, pcall, require
local loaded = package.loaded
local clean_name, r1 = U.clean_name, U.r1
local EMPTY = {}   -- shared read-only fallback for input tables only (never put into output doc)

local M = { SCHEMA = 2 }

-- names a device sends that are not names: its own Wi-Fi or wired interface name (many smart
-- plugs and cameras send that) or localhost. Hidden on every router, so the device shows as its type;
-- a profile adds its firmware's own (quirks.hostname_ignore).
local DEFAULT_JUNK_NAMES = { "^wlan%d+$", "^eth%d+$", "^br%-lan$", "^localhost$", "^localhost%.localdomain$" }
M.JUNK_NAMES = DEFAULT_JUNK_NAMES
local junk_base, junk_base_n = {}, 0
local junk_ext, junk_ext_n, junk_ext_ref, junk_ext_len = {}, 0, nil, 0

function M.junk_name(hn, extra)
  if type(hn) ~= "string" then return true end
  local jn = M.JUNK_NAMES
  local elen = extra and #extra or 0
  if jn == DEFAULT_JUNK_NAMES and #jn == 5 then
    if elen == 0 then
      local c = junk_base[hn]
      if c ~= nil then return c end
      local res = not clean_name(hn)
      local cap = sys.low_mem == true and 128 or 256
      if junk_base_n >= cap then junk_base, junk_base_n = {}, 0 end
      junk_base[hn] = res; junk_base_n = junk_base_n + 1
      return res
    end
    if extra == junk_ext_ref and elen == junk_ext_len then
      local c = junk_ext[hn]
      if c ~= nil then return c end
    else
      junk_ext, junk_ext_n, junk_ext_ref, junk_ext_len = {}, 0, extra, elen
    end
    local res = false
    if not clean_name(hn) then
      res = true
    else
      for i = 1, elen do
        if smatch(hn, extra[i]) then res = true; break end
      end
    end
    local cap = sys.low_mem == true and 128 or 256
    if junk_ext_n >= cap then junk_ext, junk_ext_n = {}, 0 end
    junk_ext[hn] = res; junk_ext_n = junk_ext_n + 1
    return res
  end
  if not clean_name(hn) then return true end
  for i = 1, #jn do if smatch(hn, jn[i]) then return true end end
  if elen > 0 then
    for i = 1, elen do if smatch(hn, extra[i]) then return true end end
  end
  return false
end

local function bandstr(b) return b == 5 and "5" or b == 2.4 and "2.4" or b and tostring(b) or nil end
local function bps(mbit) return mbit and floor(mbit * 1e6 + 0.5) or nil end
local function kb2b(kb) return (kb and kb > 0) and kb * 1024 or nil end
local function nz(s) return (s ~= nil and s ~= "") and s or nil end
local function truthy(v) return v == true or v == "1" or v == 1 or v == "true" or v == "yes" or v == "on" end
M.truthy = truthy

-- storage probe kind -> schema tier
local TIER = { ram = "ram", flash_nand = "flash", flash_nor = "flash", emmc = "flash", extroot = "flash", vendor = "flash",
               usb = "usb", usb_fat = "usb" }
-- the tier of the storage a path is on: the candidate mount with the longest matching prefix
-- (the overlay's upper directory for paths in the root file system)
local function tier_of(cands, path)
  local best, best_len, over
  if cands then
    local path_len = path and #path or 0
    for i = 1, #cands do
      local c = cands[i]
      local p = c.path or ""
      local plen = #p
      if p == "/overlay" then over = c end
      if (path == p or p == "/" or (path_len > plen and sbyte(path, plen + 1) == 47 and ssub(path, 1, plen) == p))
          and (not best or plen > best_len) then
        best, best_len = c, plen
      end
    end
  end
  best = best or over
  return best and (TIER[best.kind] or "other") or nil
end

local function mdns(md)
  if not md then return nil end
  local info = { name = clean_name(md.n), model = md.m, maker = md.mf, services = md.s }
  if md.category then info.category = md.category end
  return info
end

-- IPv6 addresses of a device (its key: the IPv4 address, or the MAC of a device with IPv6 only)
-- from /etc/hosts names and the last neighbour scan
local EMPTY_V6 = {}
local function build_v6by4(v6nb)
  if not v6nb or not next(v6nb) then return EMPTY_V6 end
  local by4 = {}
  for a, v4 in pairs(v6nb) do
    local l = by4[v4]
    if not l then by4[v4] = { a } else l[#l + 1] = a end
  end
  for _, l in pairs(by4) do if #l > 1 then tsort(l) end end
  return by4
end

local function ip6_of(L, ip4, v6by4)
  if not ip4 then return nil end
  if v6by4 then return v6by4[ip4] end
  local v6nb = L.v6nb
  if not v6nb then return nil end
  local l = {}
  for a, v4 in pairs(v6nb) do if v4 == ip4 then l[#l + 1] = a end end
  if #l > 1 then tsort(l) end
  return #l > 0 and l or nil
end

-- [[app, bytes]] biggest first, at most n (Days app -> bytes maps)
local function cmp_topbytes(a, b) if a[2] ~= b[2] then return a[2] > b[2] end; return a[1] < b[1] end
local function cmp_desc2(a, b) return a[2] > b[2] end

local function topbytes(m, n)
  if type(m) ~= "table" then return nil end
  local l, ln = {}, 0
  for k, v in pairs(m) do ln = ln + 1; l[ln] = { k, floor(v) } end
  if ln == 0 then return nil end
  if ln > 1 then tsort(l, cmp_topbytes) end
  if ln > n then for i = n + 1, ln do l[i] = nil end end
  return l
end
M.topbytes = topbytes
local function flow_bytes_ok(L) return L.caps and L.caps.flow_bytes and L.caps.flow_bytes.ok end
local function dev_app_bytes(L, mac, fb_ok)
  if fb_ok == nil then fb_ok = flow_bytes_ok(L) end
  if not fb_ok then return nil end
  local dd = Days.DAY.dev and Days.DAY.dev[mac]
  return dd and topbytes(dd.ab, 10) or nil
end

local function using_of(L, u, key, fb_ok)
  local o = { apps = u.apps, sites = u.sites, ips = u.ips, p2p = u.p2p,
              cast = u.cast and { from = u.cast.from, kind = u.cast.kind } or nil,
              castto = u.castto and { to = u.castto.to, kind = u.castto.kind } or nil }
  if u.media then o.media = u.media end
  if u.fresh and #u.fresh > 0 then o.fresh = u.fresh end
  if key and (fb_ok == true or (fb_ok == nil and flow_bytes_ok(L))) then
    local r = US.ct.urates and US.ct.urates[key]
    if r and #r > 0 then o.rates = r end
  end
  return o
end

-- lan.segments[].id of the network a Wi-Fi interface belongs to (the wifi probe knows it where
-- the firmware says; else the network its address is on, on a router that reads every network;
-- "lan" otherwise)
local bss_segment = require("lookout.lans").wifi_segment
-- ... and of the network this box's own address is on (where the neighbour table is read)
local function own_segment(L, topo)
  local segs = topo and topo.segments
  if segs then
    local lan = L.cfg.lan
    for i = 1, #segs do local g = segs[i]; if g.ifname == lan and g.id then return g.id end end
  end
  return "lan"
end

-- a device's moves between this router and the access points (24 h), then its moves today and its
-- signal on each (roaming.lua): on any device with moves, Wi-Fi now or not, online or not.
-- Lazy: only consults apfeed when already loaded (never force-loads the apfeed stack on single routers).
local function roam_of(e, F)
  if F == false then return e end
  F = F or loaded["lookout.apfeed"]
  if not F then return e end
  local roams = F.roams(e.mac)
  if roams and #roams > 0 then e.roams, e.roams_today, e.roam_sig = roams, F.roams_today(e.mac) or 0, F.roam_sig(e.mac) end
  return e
end

local function wifi_device(L, d, perdom, v6by4, F, fb_ok)
  local key = d.key or d.ip
  local e = {
    mac = d.mac, ip4 = d.ip, ip6 = ip6_of(L, key, v6by4), host = d.host, name = d.name, segment = bss_segment(L, not d.node and d.ifname or nil, d.mac),
    first_seen = d.first, blocked = d.blocked,
    link = { type = "wifi", radio = d.radio, ifname = d.ifname, ssid = nz(d.ssid), band = bandstr(d.band), channel = d.channel,
             signal_dbm = d.sig, tx_rate_bps = d.ltx_bps or bps(d.link_tx), rx_rate_bps = d.lrx_bps or bps(d.link_rx),
             retry_pct = d.retry, inactive_ms = d.inactive, connected_s = d.conn, standard = d.standard },
    down_bps = d.down, up_bps = d.up, rate_src = "station",
    spark_down_mbps = d.spark, act = d.act, sig_hist = d.sigh,
    dns = { domains = perdom and d.doms or nil, apps = d.apps, blocked_today = d.blk },
    flows = d.flows, using = using_of(L, d.using, key, fb_ok), mdns = mdns(d.md), app_bytes = dev_app_bytes(L, d.mac, fb_ok),
  }
  -- (set after: this router's own stations keep their key order, byte for byte)
  if d.node then
    -- a station of another access point (apfeed.lua): which one, how old its answer is; rates from
    -- its byte counters there ("ap"), else this router's connection counters (devices.lua), none
    -- when neither is usable
    e.link.node, e.link.age_s = d.node, d.age_s
    if d.held then e.link.held, e.link.retry_pct = true, nil end
    e.rate_src = d.rsrc
    if not d.rsrc then e.down_bps, e.up_bps = nil, nil end
  end
  return roam_of(e, F)
end
M.wifi_device = wifi_device   -- for the unit tests

-- the bridge port a MAC sits behind, when it is a wired port (hosts_fdb); nil otherwise
local function wired_port(L, x, mac, fdb)
  local port = x.ports and x.ports[mac]
  if not port then return nil end
  local meta = x.portmeta
  if meta and meta.wifi and meta.wifi[port] then return nil end
  local cwifi = L.cfg.wifi
  if cwifi then for i = 1, #cwifi do if cwifi[i] == port then return nil end end end
  local rad = L.rad
  if rad then
    for i = 1, #rad do
      local bss = rad[i].bss
      if bss then for j = 1, #bss do if bss[j].ifname == port then return nil end end end
    end
  end
  if (fdb or loaded["lookout.probes.hosts_fdb"] or require("lookout.probes.hosts_fdb")).is_wifi(port) then return nil end
  return port
end
M.wired_port = wired_port

-- the port to the main router, and any VLAN of it ("lan1" and "lan1.20" are one cable)
local function base_port(p)
  if not p then return nil end
  local s = type(p) == "string" and p or tostring(p)
  if not sfind(s, ".", 1, true) then return s end
  return (sgsub(s, "%.%d+$", ""))
end

-- With no address on a bare AP port, the network is the one on the bridge (and VLAN) its entry was
-- learned in; nil when that cannot be told: several networks share the bridge and the table gives
-- no VLAN (busybox brctl), or it is none of the networks listed.
local function bare_seg(mac, brof, vlan, topo_segs, own)
  local br, v = brof and brof[mac], vlan and vlan[mac]
  local n, first = 0, nil
  if topo_segs then
    for i = 1, #topo_segs do
      local g = topo_segs[i]
      local gb = g.bridge and g.ifname or g.bridge_dev
      if gb and (not br or gb == br) then
        n = n + 1
        if n == 1 then first = g end
        if v and g.vlan == v and g.id then return g.id end
      end
    end
  end
  if n == 0 then return own end                 -- a probe that knows no bridges (vendor firmware): the one LAN
  if n == 1 and (not v or first.bridge) then return first.id end
  return nil
end

-- LAN hosts that are not Wi-Fi stations of this router: from the neighbour table. With a bridge
-- forwarding table (hosts_fdb) a host behind a wired port is "wired", with that port's rate when
-- it is alone on the port. Without one, the type is "unknown" (wired, or behind another access
-- point), and anything seen on our Wi-Fi in the last 24 h is left out (an ARP entry outlives a
-- Wi-Fi device that just left).
local function other_devices(L, x, perdom, MD, v6by4, F, fb_ok)
  local out, macs, ports = {}, {}, {}
  local mn = 0
  local st = x.stations or EMPTY
  local ap = L.cfg.topology == "ap"
  -- access point: the main router is not one of its devices (state.uplink has it)
  local up = ap and x.uplink or nil
  local up_mac = up and up.mac
  local up_port = up and up.port
  local xports = x.ports
  local xportseen = x.portseen
  local xt = x.t
  local fdb = xports and (loaded["lookout.probes.hosts_fdb"] or require("lookout.probes.hosts_fdb")) or nil
  local ap_bridge_filter = ap and xports ~= nil
  local upbase = base_port(up_port)
  local mac2ip = L.mac2ip
  local lp = L.P
  local lp_seen = lp and lp.seen
  local lp_dev = lp and lp.dev
  local apseen = L.apseen
  local apf = F == false and nil or (F or loaded["lookout.apfeed"])
  if mac2ip then
    for mac in pairs(mac2ip) do
      if not st[mac] and mac ~= up_mac then
        -- access point with a bridge table: a neighbour entry outlives a device that left (nothing
        -- here ever asks for it again), so a host is listed only while the bridge saw it lately
        local keep = true
        if ap_bridge_filter and xports[mac] == nil then
          local seen = xportseen and xportseen[mac]
          keep = seen ~= nil and xt - seen < 900
        end
        if keep then
          local wp = xports and wired_port(L, x, mac, fdb) or nil
          if wp then ports[mac] = wp end
          -- (seen on an access point that no longer shares its devices: listed from the neighbour table;
          -- one whose list is good and lacks it, it left)
          -- (L.apseen is this run's; after a restart the access point kept with its history, until
          -- that one answers again: a device on it is still on the network, not offline)
          local on_ap = (apseen and apseen[mac]) or (lp_dev and lp_dev[mac] and lp_dev[mac].n)
          if wp or not (lp_seen and lp_seen[mac]) or (on_ap and not (apf and apf.feed_ok(on_ap))) then
            mn = mn + 1; macs[mn] = mac
          end
        end
      end
    end
  end
  -- a router that reads every network it serves (lans.lua): devices seen with IPv6 addresses only
  local v6only = L.v6only
  if v6only then
    for mac in pairs(v6only) do
      if not (mac2ip and mac2ip[mac]) and not st[mac] then
        local wp = xports and wired_port(L, x, mac, fdb) or nil
        if wp then ports[mac] = wp end
        if wp or not (lp_seen and lp_seen[mac]) then mn = mn + 1; macs[mn] = mac end
      end
    end
  end
  -- access point: a device cabled to this box shows before its address is known (on a network
  -- this box has no address on, it never is): it is in the bridge's table, behind a port that
  -- is not the one to the main router
  local bare
  if ap and up_port and xports then
    bare = {}
    for mac, p in pairs(xports) do
      if not (mac2ip and mac2ip[mac]) and not st[mac] and mac ~= up_mac and base_port(p) ~= upbase then
        local wp = wired_port(L, x, mac, fdb)
        if wp then ports[mac] = wp; mn = mn + 1; macs[mn] = mac; bare[mac] = true end
      end
    end
  end
  if mn == 0 then return out end
  if mn > 1 then tsort(macs) end
  local ct, dns = US.ct, DNS.dns
  local ct_using, ct_byip, ct_urates = ct.using, ct.byip, ct.urates
  local dns_byip = dns.byip
  local own = own_segment(L, x.topo)
  local pm = x.portmeta
  local vlan, brof = pm and pm.vlan, pm and pm.bridge
  local topo_segs = x.topo and x.topo.segments
  local netof = L.netof
  local ft = floor(xt)
  if fb_ok == nil then fb_ok = flow_bytes_ok(L) and true or false end
  local hn_ignore = L.cfg.quirks.hostname_ignore
  local ip2name, names, blocked = L.ip2name, L.names, L.blocked
  local day_dev = Days.DAY.dev
  local flowrate, nlbwrate = L.flowrate, L.nlbwrate
  local devspark = L.live and L.live.devspark
  local port_rates = x.port_rates
  local md_info = MD.info
  for i = 1, mn do
    local mac = macs[i]
    local ip = mac2ip and mac2ip[mac]
    local key = ip or (v6only and v6only[mac] and mac)   -- what the tables below are keyed by
    local hn = ip and ip2name[ip]
    if hn and M.junk_name(hn, hn_ignore) then hn = nil end
    local cu = key and ct_using[key]
    local ua = {}
    if cu and cu.apps then
      local ca = cu.apps
      for j = 1, #ca do local a = ca[j]; ua[j] = { a[1], a[2], ft, 0 } end
    end
    local dq = key and dns_byip[key]
    local doms, apps = {}, {}
    if dq then
      local dn, an = 0, 0
      for k, v in pairs(dq) do
        if sbyte(k, 1) == 64 then an = an + 1; apps[an] = { ssub(k, 2), floor(v + 0.5) }
        else dn = dn + 1; doms[dn] = { k, floor(v + 0.5) } end
      end
      if dn > 1 then tsort(doms, cmp_desc2) end
      if dn > 10 then for j = 11, dn do doms[j] = nil end end
      if an > 1 then tsort(apps, cmp_desc2) end
    end
    local dd = day_dev and day_dev[mac]
    local port = ports[mac]
    local link
    if port then
      link = { type = "wired", port = port }
      -- access point: behind the uplink port means connected to the main router (or to something
      -- else on its side), not to this box
      if upbase and base_port(port) == upbase then link.via = "uplink" end
    elseif up_port and xports and xports[mac] == up_port then
      -- access point whose way to the main router is a Wi-Fi link (a wireless bridge): hosts
      -- behind that interface are on the main router's side, neither wired here nor its stations
      link = { type = "unknown", via = "uplink" }
    else
      link = { type = "unknown" }
    end
    local seg
    if bare and bare[mac] then seg = bare_seg(mac, brof, vlan, topo_segs, own)
    else seg = (netof and netof[mac]) or (v6only and v6only[mac]) or own end
    local using = { apps = ua, sites = (cu and cu.sites) or {}, ips = (cu and cu.ips) or 0, p2p = cu and cu.p2p, cast = nil, castto = nil }
    if cu then
      if cu.media then using.media = cu.media end
      if cu.fresh and #cu.fresh > 0 then using.fresh = cu.fresh end
    end
    if key and fb_ok then
      local r = ct_urates and ct_urates[key]
      if r and #r > 0 then using.rates = r end
    end
    local d = {
      mac = mac, ip4 = ip, ip6 = ip6_of(L, key, v6by4), host = hn, name = names[mac], segment = seg, blocked = (not ap and blocked[mac]) or false,
      link = link, rate_src = nil,
      dns = { domains = perdom and doms or nil, apps = apps, blocked_today = dd and dd.blk or 0 },
      flows = key and ct_byip[key] or {}, using = using,
      mdns = mdns(md_info(ip)),
    }
    if port then
      local r = port_rates and port_rates[port]
      if r then d.down_bps, d.up_bps, d.rate_src = floor(r.down), floor(r.up), "port" end
    end
    -- no port of its own: conntrack byte deltas when they are usable, else nlbwmon (plan 8.1)
    if not d.rate_src then
      local r = key and fb_ok and flowrate and flowrate[key]
      if r then d.down_bps, d.up_bps, d.rate_src = floor(r.down), floor(r.up), "flows"
      else
        r = nlbwrate and nlbwrate[mac]
        if r then d.down_bps, d.up_bps, d.rate_src = floor(r.down), floor(r.up), "nlbwmon" end
      end
    end
    if d.rate_src then
      local pd = lp_dev and lp_dev[mac]
      local sp = devspark and devspark[mac]
      if sp then d.spark_down_mbps = sp end
      if pd and pd.act then d.act = pd.act end
      if pd and pd.first then d.first_seen = pd.first end
    end
    if fb_ok and dd then d.app_bytes = topbytes(dd.ab, 10) end
    out[i] = d
  end
  return out
end

M.other_devices = other_devices   -- for the unit tests

-- lan.segments: the plan's fields only (net_ubus adds zone, dhcp, bridge, members ...);
-- roles outside the schema's list become "other"
local ROLE = { lan = "lan", guest = "guest", iot = "iot", vpn = "vpn", uplink = "uplink" }
-- listed: devices on it are listed (a router that reads every network it serves, lans.lua)
local function segments(topo, lans)
  local out = {}
  local segs = topo and topo.segments
  if segs then
    for i = 1, #segs do
      local g = segs[i]
      local s = { id = g.id, ifname = g.ifname, role = ROLE[g.role] or "other", ip4 = g.ip4, cidr4 = g.cidr4, prefixes6 = g.prefixes6 or {} }
      -- (set after: the vendor firmware's documents keep their key order, byte for byte)
      if lans and g.ifname and lans.byif[g.ifname] then s.listed = true end
      out[i] = s
    end
  end
  return out
end

function M.build(L, x)
  local MD = loaded["lookout.analytics.mdns"] or require("lookout.analytics.mdns")
  local identity = loaded["lookout.analytics.identity"] or require("lookout.analytics.identity")
  local F = loaded["lookout.apfeed"]
  local cfg, P, rsys, live, ct = L.cfg, L.P, L.rsys, L.live, US.ct
  local f_state = F and rawget(F, "state") or nil
  local roam_F = F and ((P and P.roam ~= nil) or (type(x.nodes) == "table" and #x.nodes > 1) or (f_state and next(f_state.aps) ~= nil)) and F or false
  local t = x.t
  local ft = floor(t)
  local b = L.board or EMPTY
  local sample = x.sample or EMPTY
  local perdom = truthy(cfg.per_device_domains)
  local fb_ok = flow_bytes_ok(L) and true or false
  local v6by4 = build_v6by4(L.v6nb)

  -- router
  local stor, BASE = rsys.storage or EMPTY, cfg.base
  local ss = ST.state
  local dp = (ss and ss.fallback and ss.ram_dir)
          or (ss and ss.mode == "ram" and ss.snapshot_dir)
          or (ss and ss.path)
          or cfg.data_dir
          or BASE
  local spath
  if not dp or dp == BASE then
    spath = BASE
  elseif BASE and #dp > #BASE and sbyte(dp, #BASE + 1) == 47 and ssub(dp, 1, #BASE) == BASE then
    spath = BASE
  else
    spath = dp
  end
  local data_tier = cfg.data_tier or tier_of(L.storage, spath)
  local sd, sr = stor[spath] or stor[BASE] or EMPTY, stor["/tmp"] or EMPTY
  local router = {
    model = b.model, vendor = b.vendor, soc = b.soc, firmware = L.vcall("firmware") or b.firmware, openwrt = b.openwrt,
    target = b.target, kernel = b.kernel, hostname = b.hostname,
    uptime_s = floor(x.up_s), cpu_pct = r1(x.cpu_pct), load1 = sample.load1, temp_c = sample.temp_c,
    mem_total_bytes = sample.mem_total, mem_avail_bytes = sample.mem_avail,
    conntrack = { count = ct.count, max = (ct.max or 0) > 0 and ct.max or nil },
    cpu_hist = rsys.cpuh, mem_hist = rsys.memh,
    storage = {
      { role = "data", path = spath, tier = data_tier, total_bytes = sd.total, used_bytes = sd.used, free_bytes = sd.free },
      { role = "run", path = "/tmp", tier = "ram", total_bytes = sr.total, used_bytes = sr.used, free_bytes = sr.free },
    },
    self = { collector_rss_bytes = kb2b(rsys.self_kb), httpd_rss_bytes = kb2b(rsys.httpd_kb),
             data_bytes = rsys.data_kb and rsys.data_kb * 1024 or nil, run_bytes = rsys.tmp_kb and rsys.tmp_kb * 1024 or nil,
             written_today_bytes = sys.written },
  }
  -- storage mode (store.lua) and the day's write budget (plan 9.2, 9.3)
  router.storage[1].mode = ss.mode
  router.storage[1].history_days = ST.days()
  if ss.fallback then router.storage[1].fallback = true end
  router.self.write_budget_bytes = ST.budget_bytes()

  -- WAN
  local tw = x.topo and x.topo.wan or EMPTY
  local lat = L.lat or EMPTY
  local wan = {
    ifname = cfg.wan, l3_ifname = tw.l3_ifname, phys_ifname = tw.phys_ifname, proto = tw.proto or cfg.wan_proto, up = tw.up, since = tw.since,
    ip4 = tw.ip4, ip6 = tw.ip6, prefix6 = tw.prefix6, peer = L.isp_peer, isp = nz(cfg.isp_name) or L.isp_auto,
    down_bps = floor(x.down_bps), up_bps = floor(x.up_bps), today_rx_bytes = P.today.rx, today_tx_bytes = P.today.tx,
    spark_down_mbps = live.spark, latency_ms = { cloudflare = lat.cf, google = lat.g, isp = lat.isp },
  }
  -- the home country for the data map: config, else the WAN address's geo lookup (geoprobe.lua)
  wan.home_cc = L.home_cc

  -- radios (copies: the probe's list is reused between refreshes)
  local nsta = {}
  local xdevs = x.devs
  for i = 1, #xdevs do
    local d = xdevs[i]
    if d.ifname and not d.node then nsta[d.ifname] = (nsta[d.ifname] or 0) + 1 end
  end
  local radios = {}
  local lrad = L.rad
  if lrad then
    for i = 1, #lrad do
      local r = lrad[i]
      local bss = {}
      local rbss = r.bss
      if rbss then
        for j = 1, #rbss do
          local s = rbss[j]
          bss[j] = { ifname = s.ifname, ssid = s.ssid, bssid = s.bssid, segment = s.segment, hidden = s.hidden, stations = nsta[s.ifname] or 0 }
        end
      end
      radios[i] = { id = r.id, phy = r.phy, band = r.band, channel = r.channel, freq_mhz = r.freq_mhz, width_mhz = r.width_mhz,
                    widths_mhz = r.widths_mhz, txpower_dbm = r.txpower_dbm, noise_dbm = r.noise_dbm, standard = r.standard, mesh = r.mesh, bss = bss }
    end
  end
  -- the connected access points' radios (apfeed.lua), after this router's: node says whose
  if x.nodes then
    if not F then F = require("lookout.apfeed"); roam_F = F end
    local apr = F.radios(x.stations)
    local rn = #radios
    for i = 1, #apr do rn = rn + 1; radios[rn] = apr[i] end
  end

  -- collect manual device_type overrides once (avoids per-device "type:" .. mac allocations)
  local type_by_mac
  local lnames = L.names
  if lnames and next(lnames) ~= nil then
    for k, v in pairs(lnames) do
      if type(k) == "string" and sbyte(k, 1) == 116 and ssub(k, 1, 5) == "type:" then
        if not type_by_mac then type_by_mac = {} end
        type_by_mac[ssub(k, 6)] = v
      end
    end
  end

  -- devices: Wi-Fi stations, then other LAN hosts
  local devices = {}
  for i = 1, #xdevs do devices[i] = wifi_device(L, xdevs[i], perdom, v6by4, roam_F, fb_ok) end
  if L.caps and L.caps.wired_hosts and L.caps.wired_hosts.ok then
    local od = other_devices(L, x, perdom, MD, v6by4, F or false, fb_ok)
    local dn = #devices
    if roam_F then
      for i = 1, #od do dn = dn + 1; devices[dn] = roam_of(od[i], roam_F) end
    else
      for i = 1, #od do dn = dn + 1; devices[dn] = od[i] end
    end
  end
  local priv, devlat, listed = L.privacy, L.devlat, {}
  local fill_id = identity.fill
  local vpn, fwd = L.vpn, L.fwd
  for i = 1, #devices do
    local d = devices[i]
    local mac = d.mac
    listed[mac] = true
    fill_id(L, d, ft)
    local is_priv = priv and priv[mac]
    local dls = devlat and devlat[mac]
    if dls and not is_priv and dls.ip == d.ip4 and t >= dls.at and t - dls.at < 60 then d.link.latency_ms = dls.ms end
    if is_priv then
      d.private = true
      d.first_seen, d.act, d.sig_hist, d.spark_down_mbps = nil, nil, nil, nil
      d.roams, d.roams_today, d.roam_sig = nil, nil, nil
      d.dns, d.flows, d.using, d.app_bytes = nil, nil, nil, nil
    end
    if vpn then d.vpn = vpn:device(mac) end
    if fwd then d.fwd = fwd[mac] end
    if type_by_mac and not is_priv then
      local choice = type_by_mac[mac]
      if choice then d.device_type = choice end
    end
  end
  -- A device that left this box's Wi-Fi and is still on the network (it moved to the main
  -- router's Wi-Fi, or to a cable) is listed above as connected: not as offline too.
  local offline = {}
  local xoff = x.offline
  if #xoff > 0 then
    local aplive = loaded["lookout.aplive"]
    local llans = L.lans
    local on = 0
    for i = 1, #xoff do
      local o = xoff[i]
      local mac = o.mac
      if not listed[mac] then
        -- segment: on a router that reads every network it serves (lans.lua), the network it was
        -- last on (analytics/devices.lua keeps it with the device's history, every tick)
        local e = { mac = mac, last_seen = o.last, name = o.name, ip4 = o.ip, blocked = o.blocked, mdns = mdns(o.md) }
        fill_id(L, e, ft)
        if llans then e.segment = o.seg end   -- (set after: the vendor documents keep their key order)
        if vpn then e.vpn = vpn:device(mac) end
        if fwd then e.fwd = fwd[mac] end
        local is_priv = priv and priv[mac]
        if is_priv then
          e.private, e.last_seen = true, nil
        else
          if aplive then
            local la, lw = aplive.left(mac, o.last)
            if la then e.left_at, e.left_why = la, lw end
          end
          if roam_F then roam_of(e, roam_F) end
          if type_by_mac then
            local choice = type_by_mac[mac]
            if choice then e.device_type = choice end
          end
        end
        on = on + 1; offline[on] = e
      end
    end
  end

  local rh = {}
  for k, v in pairs(x.retryhist) do rh[bandstr(k)] = v end

  local ds = x.dns_status or EMPTY
  local st = AB.st or EMPTY
  local tot = {}
  for k, v in pairs(H.totals(t)) do tot[k] = { rx_bytes = v.rx, tx_bytes = v.tx, wifi_bytes = v.w, span_s = v.span } end
  local syncs = x.sync_state or EMPTY

  local vendor = {}
  local lvend = L.VENDOR
  if lvend then
    for i = 1, #lvend do
      local v = lvend[i]
      if v.cap and v.state then local ok, s = pcall(v.state); if ok and s ~= nil then vendor[v.cap] = s end end
    end
  end
  local setup = L.report and { topology = L.report.topology, tier = L.report.tier } or nil

  if tw.kind then wan.kind = tw.kind end
  if tw.gateway then wan.gateway = tw.gateway end
  -- access point: no internet link here. wan keeps the byte and latency figures (what passes
  -- through this box; latency_ms.isp is the main router), uplink says where they were counted
  local uplink
  if cfg.topology == "ap" then
    local u, tu = x.uplink or EMPTY, x.topo and x.topo.uplink or EMPTY
    wan.ifname, wan.l3_ifname, wan.phys_ifname, wan.proto, wan.up, wan.since, wan.ip4, wan.ip6, wan.prefix6, wan.peer, wan.kind, wan.gateway =
      nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil
    -- shared: without a switch that shows each port (portmeta.dsa), the uplink "port" is the one
    -- wired interface, and this box's own cabled devices sit behind it too
    local pm = x.portmeta or EMPTY
    -- kind "bridge": a modem in bridge mode, counted on its internet-side port (all of the home's
    -- internet traffic); gateway_ip4 only when the owner named the router (option gateway)
    uplink = { ifname = u.port, counted = u.counted, bridge = cfg.uplink or tu.ifname, ip4 = tu.ip4 or cfg.lan_ip, kind = (cfg.bridge and u.port == cfg.bridge) and "bridge" or nil,
               gateway_ip4 = u.gateway or tu.gateway or cfg.gateway, gateway_mac = u.mac, latency_ms = lat.isp,
               shared = (u.port ~= nil and u.counted == "port" and u.port ~= cfg.bridge and not pm.dsa and not (pm.wifi and pm.wifi[u.port])) or nil }
  end

  if not sys.replay and L._ver == nil then
    L._ver = smatch(sys.readf((cfg.base or "") .. "/VERSION") or "", "^%s*(%d+%.%d+%.%d+)") or false
  end
  local health = (loaded["lookout.health"] or require("lookout.health")).items({ data_free = sd.free, t = ft, dns_status = ds })
  local doc = {
    schema = M.SCHEMA, version = (not sys.replay and L._ver) or nil, ts = ft, interval_s = x.interval_s,
    caps = L.caps,
    router = router, wan = wan, lan = { segments = segments(x.topo, L.lans) },
    radios = radios, devices = devices, offline = offline,
    wifi_health = { retry_hist = rh },
    dns = { source = ds.source, logging = ds.logging, all_clients = ds.covers_all_clients,
            today = { queries = P.today.dns, cached = P.today.cached, forwarded = P.today.fwd, failed = P.today.fail, blocked = P.today.blocked },
            apps = x.apps },
    adblock = { on = st.on, managed = st.managed, count = st.count, updated = st.updated, busy = st.busy, msg = st.msg, allow = st.allow,
                blocked_today = AB.ab.today, top = AB.ab.top, link = st.link, engine = st.engine, lists = st.lists,
                extra_list = st.extra_list, rss_bytes = st.rss_bytes, adguard = AB.ab.adguard },
    feed = ct.feed,
    history = { h1 = P.h1, d1 = P.d1, w1 = P.w1, m1 = P.m1, totals = tot },
    days = Days.list(), events = P.events,
    sync = { on = syncs.on, queued = syncs.queued, last_ok = syncs.last_ok, err = syncs.err },
    setup = setup, health = health, vendor = vendor,
  }
  -- (added here, not in the constructor above: a router's document keeps its key order)
  if st.deny then doc.adblock.deny = st.deny end
  if AB.upstream then doc.dns.upstream = AB.upstream end
  if uplink then doc.uplink = uplink end
  -- the other lookouts found on this network (peers.lua); absent when finding them is off
  if x.lookouts then doc.lookouts = x.lookouts end
  -- an access point that shares its devices with its main router (feeder.lua): { paired, router?, last? }
  if type(x.feeding) == "table" then doc.feeding = x.feeding end
  if x.lookouts and type(x.lookouts_more) == "number" and x.lookouts_more > 0 then doc.lookouts_more = x.lookouts_more end
  if x.lookouts and type(x.lookouts_unlisted) == "table" and #x.lookouts_unlisted > 0 then doc.lookouts_unlisted = x.lookouts_unlisted end
  if x.lookouts and type(x.lookouts_missing) == "table" and #x.lookouts_missing > 0 then doc.lookouts_missing = x.lookouts_missing end
  -- this box and the access points (nodes.lua); those leave the device list
  if x.nodes then
    if not F then F = require("lookout.apfeed") end
    local nodes_mod = loaded["lookout.nodes"] or require("lookout.nodes")
    nodes_mod.attach(doc, x.nodes, F.own())
    -- whether this box can ask access points for their station lists (only a router does)
    local c = {}
    for k, v in pairs(doc.caps or EMPTY) do c[k] = v end
    c.aps = cfg.topology == "ap" and { ok = false, why = "ap_mode" } or { ok = true }
    doc.caps = c
    -- today's moves between this router and the access points that share their devices
    doc.roaming = F.roaming(t)
  end
  -- whether this router can send single devices through a VPN (lookoutd: nftables, not an access
  -- point), and its connections (vpn.lua; none until one is added)
  if L.vpn_caps then
    local c = {}
    for k, v in pairs(doc.caps or EMPTY) do c[k] = v end
    c.vpn = L.vpn_caps
    doc.caps = c
    if L.vpn_caps.ok then doc.vpn = L.vpn and L.vpn:doc() or { max = 4, conns = {} } end
  end
  -- per-app bytes today, measured from connection byte deltas; only while caps.flow_bytes.ok
  -- (otherwise app figures are the estimated ones: lookups and open connections)
  if fb_ok then doc.app_bytes = topbytes(Days.DAY.ab, 20) or {} end
  -- Settings switches as in effect (the UI's switch state; api.lua op=features changes them)
  doc.features = { per_device_domains = perdom }
  -- every WAN, when there is more than one (net_ubus); wan is the primary one
  local tws = x.topo and x.topo.wans
  if type(tws) == "table" and #tws > 1 then
    local l = {}
    for i = 1, #tws do
      local w = tws[i]
      l[i] = { id = w.id, ifname = w.ifname, l3_ifname = w.l3_ifname, phys_ifname = w.phys_ifname, proto = w.proto, kind = w.kind,
               up = w.up, since = w.since, ip4 = w.ip4, ip6 = w.ip6, prefix6 = w.prefix6, gateway = w.gateway, peer = w.peer,
               metric = w.metric, primary = w.primary }
    end
    doc.wans = l
  end
  return doc
end

return M
