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

local M = { SCHEMA = 2 }

-- names a device sends that are not names: its own Wi-Fi or wired interface name (many smart
-- plugs and cameras send that) or localhost. Hidden on every router, so the device shows as its type;
-- a profile adds its firmware's own (quirks.hostname_ignore).
M.JUNK_NAMES = { "^wlan%d+$", "^eth%d+$", "^br%-lan$", "^localhost$", "^localhost%.localdomain$" }
M.clean_name = U.clean_name
M.junk_name = U.junk_name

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
  local best, over
  for _, c in ipairs(cands or {}) do
    local p = c.path or ""
    if p == "/overlay" then over = c end
    if (path == p or path:sub(1, #p + 1) == p .. "/" or p == "/") and (not best or #p > #best.path) then best = c end
  end
  best = best or over
  return best and (TIER[best.kind] or "other") or nil
end

local function mdns(md)
  if not md then return nil end
  return { name = md.n, model = md.m, maker = md.mf, services = md.s }
end

-- IPv6 addresses of a device (its key: the IPv4 address, or the MAC of a device with IPv6 only)
-- from /etc/hosts names and the last neighbour scan
local function ip6_of(L, ip4)
  if not ip4 then return nil end
  local l = {}
  for a, v4 in pairs(L.v6nb or {}) do if v4 == ip4 then l[#l + 1] = a end end
  table.sort(l)
  return #l > 0 and l or nil
end

-- [[app, bytes]] biggest first, at most n (Days app -> bytes maps)
local function topbytes(m, n)
  if type(m) ~= "table" then return nil end
  local l = {}
  for k, v in pairs(m) do l[#l + 1] = { k, floor(v) } end
  table.sort(l, function(a, b) if a[2] ~= b[2] then return a[2] > b[2] end; return a[1] < b[1] end)
  while #l > n do table.remove(l) end
  return #l > 0 and l or nil
end
M.topbytes = topbytes
local function flow_bytes_ok(L) return L.caps and L.caps.flow_bytes and L.caps.flow_bytes.ok end
local function dev_app_bytes(L, mac)
  if not flow_bytes_ok(L) then return nil end
  local dd = Days.DAY.dev and Days.DAY.dev[mac]
  return dd and topbytes(dd.ab, 10) or nil
end

local function using_of(L, u, key)
  local o = { apps = u.apps, sites = u.sites, ips = u.ips, p2p = u.p2p,
              cast = u.cast and { from = u.cast.from, kind = u.cast.kind } or nil,
              castto = u.castto and { to = u.castto.to, kind = u.castto.kind } or nil }
  if u.media then o.media = u.media end
  if u.fresh and #u.fresh > 0 then o.fresh = u.fresh end
  if key and flow_bytes_ok(L) then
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
  for _, g in ipairs(topo and topo.segments or {}) do if g.ifname == L.cfg.lan and g.id then return g.id end end
  return "lan"
end

-- a device's moves between this router and the access points (24 h), then its moves today and its
-- signal on each (roaming.lua): on any device with moves, Wi-Fi now or not, online or not
local function roam_of(e)
  local F = require("lookout.apfeed")
  local roams = F.roams(e.mac)
  if roams and #roams > 0 then e.roams, e.roams_today, e.roam_sig = roams, F.roams_today(e.mac) or 0, F.roam_sig(e.mac) end
  return e
end

local function rad_for_ifname(L, ifn)
  if not ifn then return nil end
  for _, r in ipairs(L.rad or {}) do
    for _, b in ipairs(r.bss or {}) do
      if b.ifname == ifn then
        return { id = r.id, band = r.band, channel = r.channel, width_mhz = r.width_mhz, ssid = b.ssid }
      end
    end
  end
  return nil
end

local function hop_latencies(L, d_lat, via_label)
  local lat = L.lat
  if not (d_lat or (lat and (lat.isp or lat.lan))) then return nil end
  return {
    { hop = "wan_gateway", target = L.isp_peer, latency_ms = lat and lat.isp or nil },
    { hop = "router", target = L.cfg and L.cfg.lan_ip or nil, latency_ms = lat and lat.lan or nil },
    { hop = "link", target = via_label, latency_ms = d_lat },
  }
end

local function wifi_device(L, d, perdom)
  local lk = { type = "wifi", radio = d.radio, ifname = d.ifname, ssid = nz(d.ssid), band = bandstr(d.band), channel = d.channel,
               signal_dbm = d.sig, tx_rate_bps = d.ltx_bps or bps(d.link_tx), rx_rate_bps = d.lrx_bps or bps(d.link_rx),
               retry_pct = d.retry, inactive_ms = d.inactive, connected_s = d.conn, standard = d.standard }
  if d.width_mhz then lk.width_mhz = d.width_mhz end
  if d.latency_ms ~= nil then lk.latency_ms = d.latency_ms end
  local e = {
    mac = d.mac, ip4 = d.ip, ip6 = ip6_of(L, d.key or d.ip), host = d.host, name = d.name, segment = bss_segment(L, not d.node and d.ifname or nil, d.mac),
    first_seen = d.first, blocked = d.blocked,
    link = lk,
    down_bps = d.down, up_bps = d.up, rate_src = "station",
    spark_down_mbps = d.spark, act = d.act, sig_hist = d.sigh,
    dns = { domains = perdom and d.doms or nil, apps = d.apps, blocked_today = d.blk },
    flows = d.flows, using = using_of(L, d.using, d.key or d.ip), mdns = mdns(d.md), app_bytes = dev_app_bytes(L, d.mac),
  }
  if d.latency_ms ~= nil then e.latency_ms = d.latency_ms end
  local hl = hop_latencies(L, d.latency_ms, (d.band and (bandstr(d.band) .. " GHz radio")) or d.ifname)
  if hl then e.hops = hl end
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
  return roam_of(e)
end
M.wifi_device = wifi_device   -- for the unit tests

-- the bridge port a MAC sits behind, when it is a wired port (hosts_fdb); nil otherwise
local function wired_port(L, x, mac)
  local port = x.ports and x.ports[mac]
  if not port then return nil end
  local meta = x.portmeta or {}
  if meta.wifi and meta.wifi[port] then return nil end
  for _, i in ipairs(L.cfg.wifi or {}) do if i == port then return nil end end
  for _, r in ipairs(L.rad or {}) do for _, b in ipairs(r.bss or {}) do if b.ifname == port then return nil end end end
  if require("lookout.probes.hosts_fdb").is_wifi(port) then return nil end
  return port
end

-- LAN hosts that are not Wi-Fi stations of this router: from the neighbour table. With a bridge
-- forwarding table (hosts_fdb) a host behind a wired port is "wired", with that port's rate when
-- it is alone on the port. Without one, the type is "unknown" (wired, or behind another access
-- point), and anything seen on our Wi-Fi in the last 24 h is left out (an ARP entry outlives a
-- Wi-Fi device that just left).
local function other_devices(L, x, perdom, MD)
  local out, macs, ports = {}, {}, {}
  local st = x.stations or {}
  -- access point: the main router is not one of its devices (state.uplink has it)
  local up = L.cfg.topology == "ap" and x.uplink or {}
  local ap = L.cfg.topology == "ap"
  -- access point with a bridge table: a neighbour entry outlives a device that left (nothing
  -- here ever asks for it again), so a host is listed only while the bridge saw it lately
  local function still(mac)
    if not ap or not x.ports then return true end
    local seen = x.portseen and x.portseen[mac]
    return x.ports[mac] ~= nil or (seen ~= nil and x.t - seen < 900)
  end
  -- the port to the main router, and any VLAN of it ("lan1" and "lan1.20" are one cable)
  local function base(p) return p and (tostring(p):gsub("%.%d+$", "")) or nil end
  local upbase = base(up.port)
  for mac in pairs(L.mac2ip or {}) do
    if not st[mac] and mac ~= up.mac and still(mac) then
      ports[mac] = wired_port(L, x, mac)
      -- (seen on an access point that no longer shares its devices: listed from the neighbour table;
      -- one whose list is good and lacks it, it left)
      -- (L.apseen is this run's; after a restart the access point kept with its history, until
      -- that one answers again: a device on it is still on the network, not offline)
      local on_ap = (L.apseen and L.apseen[mac]) or (L.P.dev and L.P.dev[mac] and L.P.dev[mac].n)
      if ports[mac] or not (L.P.seen and L.P.seen[mac]) or (on_ap and not require("lookout.apfeed").feed_ok(on_ap)) then macs[#macs + 1] = mac end
    end
  end
  -- a router that reads every network it serves (lans.lua): devices seen with IPv6 addresses only
  for mac in pairs(L.v6only or {}) do
    if not (L.mac2ip or {})[mac] and not st[mac] then
      ports[mac] = wired_port(L, x, mac)
      if ports[mac] or not (L.P.seen and L.P.seen[mac]) then macs[#macs + 1] = mac end
    end
  end
  -- access point: a device cabled to this box shows before its address is known (on a network
  -- this box has no address on, it never is): it is in the bridge's table, behind a port that
  -- is not the one to the main router
  local bare = {}
  if ap and up.port and x.ports then
    for mac, p in pairs(x.ports) do
      if not (L.mac2ip or {})[mac] and not st[mac] and mac ~= up.mac and base(p) ~= upbase then
        ports[mac] = wired_port(L, x, mac)
        if ports[mac] then macs[#macs + 1] = mac; bare[mac] = true end
      end
    end
  end
  table.sort(macs)
  local ct, dns = US.ct, DNS.dns
  local own = own_segment(L, x.topo)
  local pm = x.portmeta or {}
  local vlan, brof = pm.vlan or {}, pm.bridge or {}
  -- With an address it answered on this box's own network. With none, the network is the one
  -- on the bridge (and VLAN) its entry was learned in; nil when that cannot be told: several
  -- networks share the bridge and the table gives no VLAN (busybox brctl), or it is none of
  -- the networks listed.
  local function seg_of(mac)
    if not bare[mac] then return (L.netof and L.netof[mac]) or (L.v6only and L.v6only[mac]) or own end
    local br, v = brof[mac], vlan[mac]
    local on = {}
    for _, g in ipairs(x.topo and x.topo.segments or {}) do
      local gb = g.bridge and g.ifname or g.bridge_dev
      if gb and (not br or gb == br) then
        on[#on + 1] = g
        if v and g.vlan == v and g.id then return g.id end
      end
    end
    if #on == 0 then return own end                 -- a probe that knows no bridges (vendor firmware): the one LAN
    if #on == 1 and (not v or on[1].bridge) then return on[1].id end
    return nil
  end
  for _, mac in ipairs(macs) do
    local ip = L.mac2ip[mac]
    local key = ip or (L.v6only and L.v6only[mac] and mac)   -- what the tables below are keyed by
    local ign = L.cfg.quirks.hostname_ignore
    local dhcp_hn = (L.dhcp_mac2name and L.dhcp_mac2name[mac]) or (ip and L.dhcp_ip2name and L.dhcp_ip2name[ip])
    local arp_hn = ip and ((L.arp_ip2name and L.arp_ip2name[ip]) or (L.ip2name and L.ip2name[ip]))
    local hn = U.clean_name(dhcp_hn, ign) or U.clean_name(arp_hn, ign)
    local cu = key and ct.using[key] or {}
    local ua = {}
    for _, a in ipairs(cu.apps or {}) do ua[#ua + 1] = { a[1], a[2], floor(x.t), 0 } end
    local dq = key and dns.byip[key]
    local doms, apps = {}, {}
    if dq then
      for k, v in pairs(dq) do
        if k:sub(1, 1) == "@" then apps[#apps + 1] = { k:sub(2), floor(v + 0.5) } else doms[#doms + 1] = { k, floor(v + 0.5) } end
      end
      table.sort(doms, function(a, b) return a[2] > b[2] end); while #doms > 10 do table.remove(doms) end
      table.sort(apps, function(a, b) return a[2] > b[2] end)
    end
    local dd = Days.DAY.dev and Days.DAY.dev[mac]
    local dl = L.devlat and L.devlat[mac] or nil
    local d = {
      mac = mac, ip4 = ip, ip6 = ip6_of(L, key), host = hn, name = L.names[mac], segment = seg_of(mac), blocked = (L.cfg.topology ~= "ap" and L.blocked[mac]) or false,
      link = { type = "unknown" }, rate_src = nil,
      dns = { domains = perdom and doms or nil, apps = apps, blocked_today = dd and dd.blk or 0 },
      flows = key and ct.byip[key] or {}, using = using_of(L, { apps = ua, sites = cu.sites or {}, ips = cu.ips or 0, p2p = cu.p2p, media = cu.media, fresh = cu.fresh }, key),
      mdns = mdns(MD.info(ip)),
    }
    local raw_port = x.ports and x.ports[mac]
    local port = ports[mac]
    local ri = raw_port and rad_for_ifname(L, raw_port)
    if ri then
      d.link = { type = "wifi", radio = ri.id, ifname = raw_port, ssid = nz(ri.ssid), band = bandstr(ri.band), channel = ri.channel, width_mhz = ri.width_mhz }
      L.link_cache = L.link_cache or {}
      L.link_cache[mac] = { type = "wifi", radio = ri.id, ifname = raw_port, ssid = ri.ssid, band = ri.band, channel = ri.channel, width_mhz = ri.width_mhz, ts = x.t }
    -- access point whose way to the main router is a Wi-Fi link (a wireless bridge): hosts
    -- behind that interface are on the main router's side, neither wired here nor its stations
    elseif not port and up.port and raw_port == up.port then
      d.link = { type = "unknown", via = "uplink" }
    elseif port then
      local spd = L.port_speeds and L.port_speeds[port] or nil
      d.link = { type = "wired", port = port, speed_mbps = spd }
      -- access point: behind the uplink port means connected to the main router (or to something
      -- else on its side), not to this box
      if upbase and base(port) == upbase then d.link.via = "uplink" end
      L.link_cache = L.link_cache or {}
      L.link_cache[mac] = { type = "wired", port = port, speed_mbps = spd, via = d.link.via, ts = x.t }
      local r = x.port_rates and x.port_rates[port]
      if r then d.down_bps, d.up_bps, d.rate_src = floor(r.down), floor(r.up), "port" end
    elseif L.link_cache and L.link_cache[mac] and (x.t - L.link_cache[mac].ts) <= 120 then
      local c = L.link_cache[mac]
      if c.type == "wifi" then
        d.link = { type = "wifi", radio = c.radio, ifname = c.ifname, ssid = nz(c.ssid), band = bandstr(c.band), channel = c.channel, width_mhz = c.width_mhz, node = c.node }
      elseif c.type == "wired" then
        d.link = { type = "wired", port = c.port, speed_mbps = c.speed_mbps or (L.port_speeds and c.port and L.port_speeds[c.port]) or nil, via = c.via }
      end
    elseif not ap and not bare[mac] and type(L.ports) == "table" and next(L.ports) ~= nil and not (L.prev and L.prev.st and L.prev.st[mac]) then
      -- Active LAN neighbour when FDB shows no wireless BSS and host isn't on an AP uplink
      local lan_if = L.cfg and L.cfg.lan or "br-lan"
      d.link = { type = "wired", port = lan_if }
    end
    if dl ~= nil then d.link.latency_ms, d.latency_ms = dl, dl end
    local via_lbl = d.link.type == "wifi" and (d.link.band and (d.link.band .. " GHz radio") or d.link.ifname)
      or d.link.type == "wired" and ("Wired · " .. (d.link.port or "LAN")) or nil
    local hl = via_lbl and hop_latencies(L, dl, via_lbl)
    if hl then d.hops = hl end
    -- no port of its own: conntrack byte deltas when they are usable, else nlbwmon (plan 8.1)
    if not d.rate_src then
      local r = key and flow_bytes_ok(L) and L.flowrate and L.flowrate[key]
      if r then d.down_bps, d.up_bps, d.rate_src = floor(r.down), floor(r.up), "flows"
      else
        r = L.nlbwrate and L.nlbwrate[mac]
        if r then d.down_bps, d.up_bps, d.rate_src = floor(r.down), floor(r.up), "nlbwmon" end
      end
    end
    if d.rate_src then
      local pd = L.P and L.P.dev and L.P.dev[mac]
      local sp = L.live and L.live.devspark and L.live.devspark[mac]
      if sp then d.spark_down_mbps = sp end
      if pd and pd.act then d.act = pd.act end
      if pd and pd.first then d.first_seen = pd.first end
    end
    d.app_bytes = dev_app_bytes(L, mac)
    out[#out + 1] = d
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
  for _, g in ipairs(topo and topo.segments or {}) do
    local s = { id = g.id, ifname = g.ifname, role = ROLE[g.role] or "other", ip4 = g.ip4, cidr4 = g.cidr4, prefixes6 = g.prefixes6 or {} }
    -- (set after: the vendor firmware's documents keep their key order, byte for byte)
    if lans and g.ifname and lans.byif[g.ifname] then s.listed = true end
    out[#out + 1] = s
  end
  return out
end

function M.build(L, x)
  local MD = require "lookout.analytics.mdns"
  local cfg, P, rsys, live, ct = L.cfg, L.P, L.rsys, L.live, US.ct
  local t = x.t
  local b = L.board or {}
  local sample = x.sample or {}
  local perdom = truthy(cfg.per_device_domains)

  -- router
  local stor, BASE = rsys.storage or {}, cfg.base
  local ss = ST.state
  local dp = (ss and ss.fallback and ss.ram_dir)
          or (ss and ss.mode == "ram" and ss.snapshot_dir)
          or (ss and ss.path)
          or cfg.data_dir
          or BASE
  local spath = (not dp or dp == BASE or dp:sub(1, #BASE + 1) == BASE .. "/") and BASE or dp
  local data_tier = cfg.data_tier or tier_of(L.storage, spath)
  local sd, sr = stor[spath] or stor[BASE] or {}, stor["/tmp"] or {}
  local router = {
    model = b.model, vendor = b.vendor, soc = b.soc, firmware = L.vcall("firmware") or b.firmware, openwrt = b.openwrt,
    target = b.target, kernel = b.kernel, hostname = b.hostname,
    uptime_s = floor(x.up_s), cpu_pct = U.r1(x.cpu_pct), load1 = sample.load1, temp_c = sample.temp_c,
    latency_ms = L.lat and L.lat.lan or nil,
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
  router.storage[1].mode = ST.state.mode
  if ST.state.fallback then router.storage[1].fallback = true end
  router.self.write_budget_bytes = ST.budget_bytes()

  -- WAN
  local tw = x.topo and x.topo.wan or {}
  local lat = L.lat or {}
  local wan = {
    ifname = cfg.wan, l3_ifname = tw.l3_ifname, phys_ifname = tw.phys_ifname, proto = tw.proto or cfg.wan_proto, up = tw.up, since = tw.since,
    ip4 = tw.ip4, ip6 = tw.ip6, prefix6 = tw.prefix6, peer = L.isp_peer, isp = nz(cfg.isp_name) or L.isp_auto,
    down_bps = floor(x.down_bps), up_bps = floor(x.up_bps), today_rx_bytes = P.today.rx, today_tx_bytes = P.today.tx,
    spark_down_mbps = live.spark, latency_ms = { cloudflare = lat.cf, google = lat.g, isp = lat.isp, lan = lat.lan },
  }
  -- the home country for the data map: config, else the WAN address's geo lookup (geoprobe.lua)
  wan.home_cc = L.home_cc

  -- radios (copies: the probe's list is reused between refreshes)
  local nsta = {}
  for _, d in ipairs(x.devs) do if d.ifname and not d.node then nsta[d.ifname] = (nsta[d.ifname] or 0) + 1 end end
  local radios = {}
  for _, r in ipairs(L.rad or {}) do
    local bss = {}
    for _, s in ipairs(r.bss or {}) do
      bss[#bss + 1] = { ifname = s.ifname, ssid = s.ssid, bssid = s.bssid, segment = s.segment, hidden = s.hidden, stations = nsta[s.ifname] or 0 }
    end
    radios[#radios + 1] = { id = r.id, phy = r.phy, band = r.band, channel = r.channel, freq_mhz = r.freq_mhz, width_mhz = r.width_mhz,
                            widths_mhz = r.widths_mhz, txpower_dbm = r.txpower_dbm, noise_dbm = r.noise_dbm, standard = r.standard, mesh = r.mesh, bss = bss }
  end
  -- the connected access points' radios (apfeed.lua), after this router's: node says whose
  if x.nodes then for _, r in ipairs(require("lookout.apfeed").radios(x.stations)) do radios[#radios + 1] = r end end

  -- devices: Wi-Fi stations, then other LAN hosts
  local devices = {}
  for _, d in ipairs(x.devs) do devices[#devices + 1] = wifi_device(L, d, perdom) end
  if L.caps and L.caps.wired_hosts and L.caps.wired_hosts.ok then
    for _, d in ipairs(other_devices(L, x, perdom, MD)) do devices[#devices + 1] = roam_of(d) end
  end
  for _, d in ipairs(devices) do
    if L.privacy and L.privacy[d.mac] then
      d.private = true
      d.first_seen, d.act, d.sig_hist, d.spark_down_mbps = nil, nil, nil, nil
      d.roams, d.roams_today, d.roam_sig = nil, nil, nil
      d.dns, d.flows, d.using, d.app_bytes = nil, nil, nil, nil
    end
  end
  -- A device that left this box's Wi-Fi and is still on the network (it moved to the main
  -- router's Wi-Fi, or to a cable) is listed above as connected: not as offline too.
  local listed = {}
  for _, d in ipairs(devices) do listed[d.mac] = true end
  -- a device sent through a VPN connection (vpn.lua): which one and what is true now
  local vpn = L.vpn
  if vpn then for _, d in ipairs(devices) do d.vpn = vpn:device(d.mac) end end
  -- the port forwards that reach it (lookoutd's L.fwd, portfwd.lua: only while a VPN connection
  -- exists), so the VPN can say which stop working; none, no key
  local fwd = L.fwd
  if fwd then for _, d in ipairs(devices) do d.fwd = fwd[d.mac] end end
  local offline = {}
  for _, o in ipairs(x.offline) do
    if not listed[o.mac] then
      -- segment: on a router that reads every network it serves (lans.lua), the network it was
      -- last on (analytics/devices.lua keeps it with the device's history, every tick)
      local e = { mac = o.mac, last_seen = o.last, name = o.name, ip4 = o.ip, blocked = o.blocked, mdns = mdns(o.md) }
      if L.lans then e.segment = o.seg end   -- (set after: the vendor documents keep their key order)
      if vpn then e.vpn = vpn:device(o.mac) end
      if fwd then e.fwd = fwd[o.mac] end
      if L.privacy and L.privacy[o.mac] then
        e.private, e.last_seen = true, nil
      else
        local la, lw = require("lookout.aplive").left(o.mac, o.last)
        if la then e.left_at, e.left_why = la, lw end
        roam_of(e)
      end
      offline[#offline + 1] = e
    end
  end

  local rh = {}
  for k, v in pairs(x.retryhist) do rh[bandstr(k)] = v end

  local ds = x.dns_status or {}
  local st = AB.st or {}
  local tot = {}
  for k, v in pairs(H.totals(t)) do tot[k] = { rx_bytes = v.rx, tx_bytes = v.tx, wifi_bytes = v.w, span_s = v.span } end
  local ss = x.sync_state or {}

  local vendor = {}
  for _, v in ipairs(L.VENDOR or {}) do
    if v.cap and v.state then local ok, s = pcall(v.state); if ok and s ~= nil then vendor[v.cap] = s end end
  end
  local setup = L.report and { topology = L.report.topology, tier = L.report.tier } or nil

  if tw.kind then wan.kind = tw.kind end
  if tw.gateway then wan.gateway = tw.gateway end
  -- access point: no internet link here. wan keeps the byte and latency figures (what passes
  -- through this box; latency_ms.isp is the main router), uplink says where they were counted
  local uplink
  if cfg.topology == "ap" then
    local u, tu = x.uplink or {}, x.topo and x.topo.uplink or {}
    wan.ifname, wan.l3_ifname, wan.phys_ifname, wan.proto, wan.up, wan.since, wan.ip4, wan.ip6, wan.prefix6, wan.peer, wan.kind, wan.gateway =
      nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil
    -- shared: without a switch that shows each port (portmeta.dsa), the uplink "port" is the one
    -- wired interface, and this box's own cabled devices sit behind it too
    local pm = x.portmeta or {}
    -- kind "bridge": a modem in bridge mode, counted on its internet-side port (all of the home's
    -- internet traffic); gateway_ip4 only when the owner named the router (option gateway)
    uplink = { ifname = u.port, counted = u.counted, bridge = cfg.uplink or tu.ifname, ip4 = tu.ip4 or cfg.lan_ip, kind = (cfg.bridge and u.port == cfg.bridge) and "bridge" or nil,
               gateway_ip4 = u.gateway or tu.gateway or cfg.gateway, gateway_mac = u.mac, latency_ms = lat.isp,
               shared = (u.port ~= nil and u.counted == "port" and u.port ~= cfg.bridge and not pm.dsa and not (pm.wifi and pm.wifi[u.port])) or nil }
  end

  if not sys.replay and L._ver == nil then
    L._ver = (sys.readf((cfg.base or "") .. "/VERSION") or ""):match("^%s*(%d+%.%d+%.%d+)") or false
  end
  local health = require("lookout.health").items({ data_free = sd.free, t = math.floor(t), dns_status = ds })
  local doc = {
    schema = M.SCHEMA, version = (not sys.replay and L._ver) or nil, ts = floor(t), interval_s = x.interval_s,
    caps = L.caps,
    router = router, wan = wan, lan = { segments = segments(x.topo, L.lans) },
    radios = radios, devices = devices, offline = offline,
    wifi_health = { retry_hist = rh },
    dns = { source = ds.source, logging = ds.logging, all_clients = ds.covers_all_clients,
            today = { queries = P.today.dns, cached = P.today.cached, forwarded = P.today.fwd, failed = P.today.fail, blocked = P.today.blocked },
            apps = x.apps },
    adblock = { on = st.on, managed = st.managed, count = st.count, updated = st.updated, busy = st.busy, msg = st.msg, allow = st.allow, deny = st.deny,
                blocked_today = AB.ab.today, top = AB.ab.top, link = st.link, engine = st.engine, lists = st.lists,
                extra_list = st.extra_list, rss_bytes = st.rss_bytes, adguard = AB.ab.adguard },
    feed = ct.feed,
    history = { h1 = P.h1, d1 = P.d1, w1 = P.w1, m1 = P.m1, totals = tot },
    days = Days.list(), events = P.events,
    sync = { on = ss.on, queued = ss.queued, last_ok = ss.last_ok, err = ss.err },
    setup = setup, health = health, vendor = vendor,
  }
  -- (added here, not in the constructor above: a router's document keeps its key order)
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
    require("lookout.nodes").attach(doc, x.nodes, require("lookout.apfeed").own())
    -- whether this box can ask access points for their station lists (only a router does)
    local c = {}
    for k, v in pairs(doc.caps or {}) do c[k] = v end
    c.aps = cfg.topology == "ap" and { ok = false, why = "ap_mode" } or { ok = true }
    doc.caps = c
    -- today's moves between this router and the access points that share their devices
    doc.roaming = require("lookout.apfeed").roaming(t)
  end
  -- whether this router can send single devices through a VPN (lookoutd: nftables, not an access
  -- point), and its connections (vpn.lua; none until one is added)
  if L.vpn_caps then
    local c = {}
    for k, v in pairs(doc.caps or {}) do c[k] = v end
    c.vpn = L.vpn_caps
    doc.caps = c
    if L.vpn_caps.ok then doc.vpn = L.vpn and L.vpn:doc() or { max = 4, conns = {} } end
  end
  -- per-app bytes today, measured from connection byte deltas; only while caps.flow_bytes.ok
  -- (otherwise app figures are the estimated ones: lookups and open connections)
  if flow_bytes_ok(L) then doc.app_bytes = topbytes(Days.DAY.ab, 20) or {} end
  -- Settings switches as in effect (the UI's switch state; api.lua op=features changes them)
  doc.features = { per_device_domains = perdom }
  -- every WAN, when there is more than one (net_ubus); wan is the primary one
  local tws = x.topo and x.topo.wans
  if type(tws) == "table" and #tws > 1 then
    local l = {}
    for _, w in ipairs(tws) do
      l[#l + 1] = { id = w.id, ifname = w.ifname, l3_ifname = w.l3_ifname, phys_ifname = w.phys_ifname, proto = w.proto, kind = w.kind,
                    up = w.up, since = w.since, ip4 = w.ip4, ip6 = w.ip6, prefix6 = w.prefix6, gateway = w.gateway, peer = w.peer,
                    metric = w.metric, primary = w.primary }
    end
    doc.wans = l
  end
  return doc
end

return M
