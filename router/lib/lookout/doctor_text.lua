-- doctor_text: the wording of doctor checks (plan 16.3), keyed by check id and reason code,
-- so it can be reviewed and later translated without touching doctor.lua.
--   TEXT[id][why or "ok"] = { summary, fix = { text, cmd, consent, doc } }   "%s" takes the check's arg
--   AFFECTS[id] = { dashboard parts that lose data when the check is not ok }
--   CONFIDENCE[confidence] = sentence for the router identity
local M = {}

M.TEXT = {
  ["wan.detect"] = {
    ok = { summary = "Internet connection on %s." },
    no_wan = { summary = "No internet connection found on this router. It may be an access point." },
    ap_mode = { summary = "This is an access point: %s connects to the internet and hands out addresses." },
    bridge_mode = { summary = "Bridge mode: the internet line passes through this box to %s, which connects and hands out addresses." },
  },
  ["wan.counters"] = {
    ok = { summary = "Counting internet traffic on %s." },
    not_counted = { summary = "The internet interface %s has no traffic counters." },
    offload_no_ethtool = { summary = "Hardware offloading is on, so most internet traffic passes the counters lookout reads and speeds show too low. The port's own counters need ethtool.",
                           fix = { text = "Install it.", cmd = "%s" } },
    ap_mode = { summary = "No internet link to count here. lookout counts what passes through this access point." },
    bridge_mode = { summary = "Counting the whole home's internet traffic where the line enters this box (%s)." },
  },
  ["lan.segments"] = {
    ok = { summary = "Local network on %s." },
    no_lan = { summary = "No local network found. Add it in Settings." },
  },
  ["hosts.neigh"] = {
    ok = { summary = "Reading the neighbour table: %s." },
    no_proc_net_arp = { summary = "The neighbour table cannot be read, so devices are not listed." },
  },
  ["hosts.leases"] = {
    ok = { summary = "Device names from %s." },
    no_names = { summary = "No device names found (no DHCP leases or hosts entries). Names come from mDNS only." },
  },
  ["hosts.ports"] = {
    ok = { summary = "Wired devices are matched to switch ports." },
    no_fdb = { summary = "Wired devices are listed but have no speed figure." },
  },
  ["wifi.radios"] = {
    ok = { summary = "%s Wi-Fi radio(s) found." },
    no_radios = { summary = "No Wi-Fi radios (wired-only router)." },
  },
  ["wifi.stations"] = {
    ok = { summary = "Reading Wi-Fi devices with %s." },
    no_wifi_ifaces = { summary = "No Wi-Fi interfaces to read." },
    iw_no_answer = { summary = "`iw` did not answer for the Wi-Fi interfaces.", fix = { text = "Install iw.", cmd = "%s" } },
    fallback = { summary = "No way to read Wi-Fi devices was found." },
  },
  ["flows.table"] = {
    ok = { summary = "Reading connection tracking." },
    conntrack_unreadable = { summary = "Connection tracking is not readable. Live connections and 'using now' are off." },
    fallback = { summary = "Connection tracking is not readable. Live connections and 'using now' are off." },
    ap_mode = { summary = "Traffic is bridged here, not routed, so there is no connection table to read. Runs on the router that connects to the internet. Install lookout there to get it." },
  },
  ["flows.offload"] = {
    ok = { summary = "No flow offload: connection byte counts are complete." },
    not_measured = { summary = "Flow offload state checked; byte coverage is not measured yet, so per-app data is estimated." },
    hw_fastpath = { summary = "The hardware fast path leaves connection byte counters stale. Per-app data is estimated." },
    hw_offload = { summary = "Hardware offload is on. Per-app data will be estimated until lookout has measured how much the counters see." },
    sw_offload = { summary = "Software offload is on. Per-app data will be estimated until lookout has measured how much the counters see." },
    measured_ok = { summary = "Connection counters saw %s%% of internet traffic: per-app data is measured." },
    ap_mode = { summary = "Per-app data comes from the connection table, which an access point does not have." },
    partial_coverage = { summary = "Connection counters saw only %s%% of internet traffic. Per-app data is estimated.",
                         fix = { text = "Turn off hardware flow offload (Network → Firewall) for exact per-app data. Software offload usually keeps counters complete.", doc = "offload" } },
    low_coverage = { summary = "Connection counters saw %s%% of internet traffic: offload hides most of it. Per-app data is estimated.",
                     fix = { text = "Turn off hardware flow offload (Network → Firewall) for exact per-app data; it costs CPU at high speeds.", doc = "offload" } },
    acct_off = { summary = "Connection byte accounting is off (nf_conntrack_acct). Per-app data is estimated.",
                 fix = { text = "Turn it on: sysctl -w net.netfilter.nf_conntrack_acct=1 (add it to /etc/sysctl.d/ to keep it).", cmd = "sysctl -w net.netfilter.nf_conntrack_acct=1" } },
  },
  ["dns.source"] = {
    ok = { summary = "DNS lookups from the %s query log." },
    logging_off = { summary = "dnsmasq is running but query logging is off.",
                    fix = { text = "Turn on query logging. This restarts dnsmasq (a few seconds without DNS).", consent = "dns_restart", doc = "dns" } },
    no_dns_source = { summary = "No DNS source found (no dnsmasq query log, no AdGuard Home)." },
    no_dnsmasq = { summary = "dnsmasq is not installed." },
    no_adguard = { summary = "No AdGuard Home answers at the configured address." },
    adguard_auth = { summary = "AdGuard Home refused the login.",
                     fix = { text = "Put the AdGuard Home user in Settings and its password in /etc/lookout/adguard.pass (mode 600).", doc = "adguard" } },
    querylog_off = { summary = "AdGuard Home's query log is off, so lookups cannot be read.",
                     fix = { text = "Turn on the query log in AdGuard Home (Settings → General settings → Logs).", doc = "adguard" } },
    adguard_not_running = { summary = "AdGuard Home answers but its DNS server is not running." },
    adguard_not_on_53 = { summary = "AdGuard Home is not on port 53: it sees the router, not each device.",
                          fix = { text = "Let devices use AdGuard Home directly (port 53), or keep dnsmasq's query log as lookout's source.", doc = "adguard" } },
    only_router_queries = { summary = "Every lookup %s sees comes from the router itself, so it cannot tell devices apart.",
                            fix = { text = "Let devices use AdGuard Home directly (port 53), or keep dnsmasq's query log as lookout's source.", doc = "adguard" } },
    clients_anonymized = { summary = "AdGuard Home anonymizes client addresses, so lookups cannot be matched to devices.",
                           fix = { text = "Turn off 'Anonymize client IP' in AdGuard Home's log settings.", doc = "adguard" } },
    not_all_clients = { summary = "The %s log does not see every device's lookups." },
    ap_mode = { summary = "Devices ask the main router for names, not this one. Runs on the router that connects to the internet. Install lookout there to get it." },
  },
  ["adblock.engine"] = {
    ok = { summary = "Ad blocking with a dnsmasq hosts file." },
    read_only = { summary = "Ad blocking by AdGuard Home. lookout shows its state; change it in AdGuard Home." },
    needs_dnsmasq = { summary = "The ad blocker needs dnsmasq as the DNS server." },
    fallback = { summary = "The ad blocker needs dnsmasq as the DNS server." },
    ap_mode = { summary = "The ad blocker works where devices ask for names. Runs on the router that connects to the internet. Install lookout there to get it." },
  },
  ["fw.block"] = {
    ok = { summary = "Blocking devices with %s." },
    iptables_missing = { summary = "No firewall tool found, so 'block internet' is off." },
    fallback = { summary = "No firewall tool found, so 'block internet' is off." },
    ap_mode = { summary = "Blocking a device is done where traffic is routed. Runs on the router that connects to the internet. Install lookout there to get it." },
  },
  ["capture.tool"] = {
    ok = { summary = "Packet capture with tcpdump." },
    tcpdump_missing = { summary = "Packet capture needs tcpdump.", fix = { text = "Install it.", cmd = "%s" } },
  },
  ["mdns.socket"] = {
    ok = { summary = "Asking devices for their names over mDNS." },
    off = { summary = "Device discovery is switched off (data/mdns.off)." },
  },
  ["crash.pstore"] = {
    ok = { summary = "The kernel keeps a crash record across restarts." },
    crash_kept = { summary = "The kernel keeps a crash record across restarts; one is stored now." },
    pstore_not_mounted = { summary = "pstore exists but is not mounted, so crash records are not kept." },
    no_pstore = { summary = "This router keeps no crash record across restarts." },
  },
  ["geo.db"] = {
    ok = { summary = "Location table present (data map)." },
    geo_db_missing = { summary = "No location table, so the data map is off.", fix = { text = "Download it from the Map page (about 5 MB), or run: lookout geo update", consent = "download_geo" } },
    ap_mode = { summary = "The data map is drawn from the connection table. Runs on the router that connects to the internet. Install lookout there to get it." },
  },
  ["sync.config"] = {
    ok = { summary = "Cloud sync is configured (%s)." },
    not_configured = { summary = "Cloud sync is not set up." },
  },
  ["net.ipv6"] = {
    ok = { summary = "IPv6 neighbours are visible." },
    no_ipv6 = { summary = "No IPv6 neighbours seen; IPv6 addresses are not tracked." },
  },
  ["sys.ram"] = {
    ok = { summary = "%s MB RAM." },
    low_ram = { summary = "%s MB RAM: light mode recommended." },
    very_low_ram = { summary = "%s MB RAM: lookout is unlikely to be stable." },
    unknown = { summary = "Memory size could not be read." },
  },
  ["sys.cpu"] = {
    ok = { summary = "%s CPU core(s)." },
    unknown = { summary = "CPU count could not be read." },
  },
  ["sys.clock"] = {
    ok = { summary = "The clock is set." },
    clock_unset = { summary = "The clock is not set yet. History starts when the time is known." },
  },
  ["sys.runtime"] = {
    ok = { summary = "Lua runtime and CA certificates present." },
    no_ca_certs = { summary = "No CA certificates: downloads (block list, map data) will fail.", fix = { text = "Install them.", cmd = "%s" } },
  },
}

M.AFFECTS = {
  ["wan.detect"] = { "Internet", "History" }, ["wan.counters"] = { "Internet", "History" },
  ["lan.segments"] = { "Devices" }, ["hosts.neigh"] = { "Devices" }, ["hosts.leases"] = { "Device names" },
  ["hosts.ports"] = { "Devices: wired speed" }, ["wifi.radios"] = { "Radios" }, ["wifi.stations"] = { "Devices", "Radios" },
  ["flows.table"] = { "Live connections", "Using now", "Data map" }, ["flows.offload"] = { "Using now", "Insights" },
  ["dns.source"] = { "Using now", "DNS", "Insights" }, ["adblock.engine"] = { "Ad blocker" }, ["fw.block"] = { "Device page: Block" },
  ["capture.tool"] = { "Device page: Capture" }, ["mdns.socket"] = { "Device names" }, ["crash.pstore"] = { "Crash reports" },
  ["geo.db"] = { "Data map" }, ["sync.config"] = { "Cloud sync" }, ["net.ipv6"] = { "Devices: IPv6" },
}

M.CONFIDENCE = {
  exact = "Supported router detected: %s.",
  family = "Looks like a %s. Similar routers work. Not tested on this exact model.",
  generic = "Unknown router, using generic mode. Everything below was detected on this router directly.",
  unsupported = "This firmware is not supported. lookout will try; expect gaps.",
}

-- { summary, fix } for a check; arg fills "%s"
function M.say(id, why, arg)
  local t = M.TEXT[id] and (M.TEXT[id][why or "ok"] or M.TEXT[id].ok) or nil
  if not t then return nil, nil end
  local function f(s) if not s then return nil end; local ok, r = pcall(string.format, s, tostring(arg or "")); return ok and r or s end
  local fix
  if t.fix then
    fix = { text = f(t.fix.text), cmd = f(t.fix.cmd), consent = t.fix.consent, doc = t.fix.doc }
    -- an install fix with no package command (vendor firmware: nothing can be installed)
    if t.fix.cmd == "%s" and (arg == nil or arg == "") then fix.cmd, fix.text = nil, "This firmware cannot install packages." end
  end
  return f(t.summary), fix
end

return M
