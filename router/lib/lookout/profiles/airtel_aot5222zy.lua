-- Airtel Xstream AOT5222ZY (vendor OpenWrt 22.03, Realtek RTL9607F, rtk_wifi6 driver).
-- Everything that is true only of this router lives here and in vendor/airtel/ (plan section 7).
-- The values are exactly what the pre-refactor collector hard-coded, so the Airtel install
-- behaves as before (tests/golden/airtel).
local P = {
  id = "airtel-aot5222zy",
  name = "Airtel Xstream AOT5222ZY",
  defaults = {
    run_dir = "/tmp/lookout",          -- RAM
    wan = "ppp111", wan_kind = "device",
    lan = "br0", lan_kind = "device",
    lan_ip = "192.168.1.1", lan_mask = 24,
    wifi = { "wlan0", "wlan1" },
    wifi_band = { wlan1 = "5" },        -- api.lua's guess when `iw info` shows no channel (pre-refactor value, kept)
    home_cc = "IN",
    isp_org = "Airtel",                 -- geo.bin owner name of the ISP's own network
    reboot_log = "/tmp/app/rebootHistory",
    isp_name = "Airtel Fiber",          -- state.wan.isp (the dashboard said "Airtel Fiber" before schema v2)
    data_tier = "flash",                -- /tmp/app is the vendor's persistent area, not RAM
    per_device_domains = true,          -- owner's install keeps per-device site lists (public default: off)
    router_id = "airtel",               -- cloud sync label; the existing Turso rows get it in the layout 2 upgrade
    storage_mode = "flash",             -- the vendor's persistent area: no USB guard, no RAM mode
    -- bridge mode (another router dials the line): the fibre's VLAN device (nas0_<vlan>) is a port
    -- of br0. VoIP stays routed on its own VLAN (nas0_660), never in the bridge.
    wan_bridge = { "^nas0_%d+$" },
  },
  -- the probes this install has always used. system/net/crash are pinned too, so the stock-OpenWrt
  -- probes (system_ubus, net_ubus, crash_ramoops) never take over if the vendor firmware answers
  -- them; dns_setup is off because cf-dns.sh, not UCI, owns the dnsmasq config (the query log is
  -- <run>/dns.log). leases (hosts_leases) and ports (hosts_fdb) stay automatic.
  probes = { system = "system_proc", net = "net_proc", wifi = "wifi_iw", fw = "fw_iptables", hosts = "hosts_neigh",
             flows = "flows_procfs", dns = "dns_dnsmasq", dns_setup = "none", crash = "crash_pstore", adblock = "adblock_hosts" },
  board = { model = "AOT5222ZY", soc = "Realtek RTL9607F", fw = "OpenWrt 22.03", vendor = "Airtel" },
  -- registry metadata (plan 16.11; docs/hardware.md is generated from it by dev/gen-hardware.lua).
  -- The doctor reports confidence "exact" for a tested profile.
  vendor_name = "Airtel", soc = "Realtek RTL9607F",
  firmware = { vendor = "vendor firmware, OpenWrt 22.03 base" },   -- no firmware.openwrt: vendor firmware, no packages
  install = { "tarball" },
  -- install.sh finds this router and its folder by itself: the update command needs no options
  -- (update.lua command())
  installer_finds = true,
  tested = { { firmware = "AOT5222ZY_V1.0.9", lookout = "phase 2", date = "2026-12", by = "owner", status = "works" } },
  features = { wifi = "ok", wired = "list-only", flow_bytes = "estimated", crash = "ok+vendor", usb = "none" },
  status = "daily use",
  notes = "Locked vendor firmware: standalone install into /tmp/app, tcpsvd web server, no package manager. "
       .. "The Wi-Fi driver's hardware fast path leaves conntrack byte counts stale, so per-app data is estimated from connection counts. "
       .. "The worked example of a vendor profile (vendor/airtel/).",
  quirks = {
    flow_bytes = false,                 -- the hardware fast path leaves conntrack byte counters stale
    -- never `iw ... survey dump` (or any scan): rtk_wifi6 is crash-prone. wifi_iw never surveys;
    -- this keeps wifi_hostapd (which the firmware's ubus would otherwise rank first) from it too
    wifi_survey = false,
    hostname_ignore = { "^Unknown_", "^wlan0$", "^wlan1$" },
    -- kernel lines kept in the black box: the Wi-Fi driver's (RTW...), panics and oopses,
    -- minus the driver's chatty site-survey and MIB lines
    klog_keep = { "RTW", "anic", "Oops" },
    klog_drop = { "OM carried", "sitesurvey", "setmib" },
  },
  -- the Channels page reads the Realtek driver's proc files (never iw: see quirks.wifi_survey)
  wifi_env = "lookout.vendor.airtel.wifienv",
  -- no channel buttons: a restore here (36 -> 40 at 160 MHz, 2026-12-08 22:33) was followed by a
  -- watchdog reboot 3.5 min later, the first reset in 3 days. vendor/airtel/wifienv.apply stays
  -- (tested) for when that is understood.
  wifi_change = false,
  vendor = { "lookout.vendor.airtel.sshguard", "lookout.vendor.airtel.rebootlog", "lookout.vendor.airtel.klog", "lookout.vendor.airtel.dns" },
  -- `lookout doctor --report` never records these (the vendor config tool prints passwords)
  report_skip = { "^ccctest" },
}

-- Claims the firmware when the vendor's own files are there. The tarball bundle also pins
-- `option profile 'airtel-aot5222zy'` in lookout.conf, so this is only the fallback.
function P.match(sys)
  local b = (sys.readf("/tmp/sysinfo/board_name") or ""):lower()
  if b:find("aot5222zy", 1, true) then return true end
  return sys.exists("/tmp/app/rebootHistory") or sys.exists("/var/fyi/sys/dnsmasq.conf")
end

return P
