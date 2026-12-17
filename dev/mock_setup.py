"""First-run setup API for dev/mock.py (plan section 16.9). Four scenarios:

  jio     JioRouter AX6000 on OpenWrt 25.12: PPPoE WAN, br-lan + guest, three access points,
          a USB stick, dnsmasq query logging off, hardware offload on, tcpdump missing
  ap      a router in access-point mode (no WAN, another router does DHCP and DNS)
  bare    an unknown wired-only board on OpenWrt 24.10, 120 MB RAM (light tier), RAM-only storage
  airtel  vendor firmware with a read-only root: no package manager, no LuCI, vendor storage area

Every response shape here is what www/setup.js expects; the choices the plan left open are listed
at the top of setup.js. The setup code for every scenario is SETUP_CODE below. MOCK_APPLY=fail
makes the map download fail during apply, to show the partial-failure screen. MOCK_INSTALL=fail makes
the first package install fail. MOCK_PKG=offline or MOCK_PKG=full turns the Install button off (no
internet, or too little free flash). MOCK_USB=unmounted: the stick has no mount entry (offers block-mount)."""
import json, math, os, random, re, time, secrets

SETUP_CODE = '7KQ2M9XD4WFPR3TZH8CNV6JEP2'      # 128 bits as 26 Crockford base32 characters
PRETTY_CODE = '7kq2m-9xd4w-fpr3t-zh8cn-v6jep2'
LIMIT_N, LIMIT_WINDOW, LIMIT_PAUSE = 5, 60, 60
MB, GB = 1 << 20, 1 << 30

# Packages lookout may install, after the user agrees (plan 17.2: consented, sizes from the package
# manager's own dry run, run through the root command spool from this fixed list; no user text
# reaches a shell). Sizes in KB as `apk add --simulate` / `opkg info` would report them.
INSTALL_ALLOW = ('tcpdump-mini', 'iw', 'ca-bundle', 'block-mount')
PKG = {'tcpdump-mini': {'download_kb': 180, 'installed_kb': 420, 'restarts': [], 'version': '4.99.5-r1'},
       'iw':           {'download_kb': 46,  'installed_kb': 120, 'restarts': [], 'version': '6.9-r1'},
       'ca-bundle':    {'download_kb': 132, 'installed_kb': 236, 'restarts': [], 'version': '20240203-r1'},
       'block-mount':  {'download_kb': 28,  'installed_kb': 76,  'restarts': [], 'version': '2024.07.14-r1'}}

def ck(id, group, status, label, summary, why=None, fix=None, affects=None, src=None, detail=None):
    c = {'id': id, 'group': group, 'status': status, 'label': label, 'summary': summary, 'affects': affects or []}
    if why: c['why'] = why
    if fix: c['fix'] = fix
    if src: c['src'] = src
    if detail: c['detail'] = detail
    return c

# ---------------------------------------------------------------- scenarios
def jio():
    router = {'board_name': 'jiorouter,ax6000-jidu6101', 'model': 'JioRouter AX6000 JIDU6101', 'release': 'OpenWrt 25.12.6',
              'target': 'mediatek/filogic', 'kernel': '6.12.48', 'ram_bytes': 520093696, 'cpus': 4,
              'firmware': 'openwrt', 'pkg': 'apk', 'readonly_root': False, 'config_path': '/etc/config/lookout', 'overlay_free_kb': 59392,
              'profile': {'id': 'jiorouter-ax6000-jidu6101', 'name': 'JioRouter AX6000 (JIDU6101)', 'confidence': 'exact',
                          'matched_by': 'board_name', 'tested': ['OpenWrt 25.12.6'], 'lookout': '1.0'}}
    checks = [
        ck('wan.detect', 'internet', 'ok', 'Internet', 'PPPoE on wan, public address.', src='netifd'),
        ck('wan.counters', 'internet', 'ok', 'Internet counters', 'Counters move on pppoe-wan; the physical port is eth1.', src='sysfs'),
        ck('lan.segments', 'lan', 'ok', 'Local networks', 'br-lan and guest.', src='netifd'),
        ck('hosts.neigh', 'lan', 'ok', 'Devices', '14 devices in the neighbour table.', src='ip neigh'),
        ck('hosts.leases', 'lan', 'ok', 'Device names', 'This router hands out addresses, so names come from its leases.', src='dnsmasq leases'),
        ck('hosts.ports', 'lan', 'ok', 'Wired ports', 'Per-port counters on lan1 to lan3.', src='bridge fdb'),
        ck('wifi.radios', 'wifi', 'ok', 'Wi-Fi', '2 radios, 3 networks.', src='network.wireless'),
        ck('wifi.stations', 'wifi', 'ok', 'Wi-Fi devices', 'Reading 9 devices on 2 radios.', src='hostapd+iw', affects=['Devices', 'Radios']),
        ck('flows.table', 'flows', 'ok', 'Connections', '812 open connections.', src='conntrack'),
        ck('flows.offload', 'flows', 'degraded', 'Hardware offload', 'Hardware offload is on. Per-app data will be estimated until lookout has measured how much the counters see.',
           why='hw_offload', affects=['Per-app data', 'Live connections'],
           fix={'text': 'Nothing to do. Offload keeps the router fast. Turning it off (Network, Firewall, Routing/NAT Offloading) makes per-app data exact but costs CPU.', 'doc': 'offload'},
           detail='fw4 flow_offloading_hw is 1 and the Wi-Fi driver uses WED, so most bytes skip the counters lookout reads. Connection counts are still exact.'),
        ck('dns.source', 'dns', 'degraded', 'DNS', 'dnsmasq is running but query logging is off.', why='logging_off', src='dnsmasq',
           fix={'text': 'Turn on query logging. This restarts DNS (a few seconds without DNS). You choose when, on the Review step.', 'consent': 'dns_restart', 'doc': 'dns'},
           affects=['Using now', 'DNS', 'Insights']),
        ck('dns.clients', 'dns', 'ok', 'DNS clients', 'Each device asks this router directly.'),
        ck('adblock.engine', 'adblock', 'ok', 'Ad blocker', 'Can block with a dnsmasq hosts file.'),
        ck('fw.block', 'actions', 'ok', 'Device blocking', 'nftables (fw4) found. lookout adds its own table only when you block a device.'),
        ck('capture.tool', 'actions', 'unavailable', 'Packet capture', 'Packet capture needs tcpdump, which is not installed.', why='tcpdump_missing',
           fix={'text': 'lookout can install tcpdump-mini for you when you apply, or you can run the command yourself.', 'cmd': 'apk add tcpdump-mini', 'pkg': 'tcpdump-mini'}, affects=['Device page: Capture']),
        ck('mdns.socket', 'discovery', 'ok', 'Device discovery', 'Can ask devices for their names on br-lan.'),
        ck('geo.db', 'map', 'unavailable', 'Map data', 'No location table yet, so the map is empty.', why='geo_db_missing', affects=['Data map']),
        ck('crash.pstore', 'crash', 'ok', 'Crash records', 'Crash records survive a restart (ramoops).'),
        ck('sys.ram', 'system', 'ok', 'Memory', '496 MB of memory and 4 cores: full mode.'),
        ck('sys.clock', 'system', 'ok', 'Clock', 'Clock set by NTP.'),
        ck('sys.runtime', 'system', 'ok', 'Downloads', 'uclient-fetch and CA certificates are present.'),
        ck('storage.candidates', 'storage', 'ok', 'Storage', 'USB stick at /mnt/sda1, 28.4 GB free.'),
        ck('server.port', 'web', 'ok', 'Web server', 'Listening on port 8080 on the main network.'),
    ]
    ifaces = {
        'wan': [{'name': 'wan', 'device': 'pppoe-wan', 'phys': 'eth1', 'proto': 'pppoe', 'kind': 'PPPoE', 'addr': '203.0.113.7', 'up': True, 'carrier': True, 'primary': True},
                {'name': 'wwan', 'device': 'wwan0', 'phys': 'wwan0', 'proto': 'qmi', 'kind': 'LTE modem', 'addr': None, 'up': False, 'carrier': False, 'primary': False, 'note': 'no carrier'}],
        'lan': [{'name': 'lan', 'device': 'br-lan', 'subnet': '192.168.1.0/24', 'hosts': 14, 'zone': 'lan', 'dhcp': True, 'role': 'lan'},
                {'name': 'guest', 'device': 'br-guest', 'subnet': '192.168.5.0/24', 'hosts': 1, 'zone': 'guest', 'dhcp': True, 'role': 'guest'}],
        'wifi': [{'name': 'phy1-ap0', 'ssid': 'Home', 'band': '5', 'channel': 36, 'segment': 'lan', 'clients': 6},
                 {'name': 'phy0-ap0', 'ssid': 'Home', 'band': '2.4', 'channel': 11, 'segment': 'lan', 'clients': 2},
                 {'name': 'phy1-ap1', 'ssid': 'Home-guest', 'band': '5', 'channel': 36, 'segment': 'guest', 'clients': 1}]}
    devs = [nd('eth1', 'ethernet', 1000, None, 'wan', note='under pppoe-wan'), nd('pppoe-wan', 'ppp', None, None, 'wan', addrs=['203.0.113.7/32']),
            nd('lan1', 'ethernet', 1000, 'br-lan'), nd('lan2', 'ethernet', 1000, 'br-lan', load=.4), nd('lan3', 'ethernet', None, 'br-lan', up=False),
            nd('br-lan', 'bridge', None, None, addrs=['192.168.1.1/24']), nd('br-guest', 'bridge', None, None, addrs=['192.168.5.1/24'], load=.05),
            nd('phy0-ap0', 'wifi', None, 'br-lan', load=.1), nd('phy1-ap0', 'wifi', None, 'br-lan', load=.6), nd('phy1-ap1', 'wifi', None, 'br-guest', load=.05),
            nd('wwan0', 'modem', None, None, up=False), nd('eth0', 'ethernet', 2500, None, load=0, note='switch uplink'),
            nd('lo', 'loopback', None, None), nd('ifb4eth1', 'ifb', None, None, load=.5)]
    storage = [
        sc('/mnt/sda1/lookout', 'usb', 'ext4', '/dev/sda1', 'b3d1e0aa-51f2-4c55-9a43-1b2f0a7c9e11', 29.8 * GB, 28.4 * GB, label='USB stick', recommended=True),
        sc('/srv/lookout', 'flash', 'ubifs', 'ubi0_5', None, 140 * MB, 121 * MB, label='Router flash', sub='NAND'),
        sc('/tmp/lookout', 'ram', 'tmpfs', 'tmpfs', None, 248 * MB, 231 * MB, label='Memory only', persistent=False,
           warnings=['History is wiped on every reboot or power cut.'])]
    return dict(router=router, topology='router', tier='full', checks=checks, ifaces=ifaces, devs=devs, storage=storage,
                status={'luci': False}, dns={'source': 'dnsmasq', 'logging': False}, devices=14, wifi_devices=9, radios=2)

def ap():
    router = {'board_name': 'xiaomi,mi-router-ax3000t', 'model': 'Xiaomi Mi Router AX3000T', 'release': 'OpenWrt 24.10.4',
              'target': 'mediatek/filogic', 'kernel': '6.6.93', 'ram_bytes': 254803968, 'cpus': 2,
              'firmware': 'openwrt', 'pkg': 'opkg', 'readonly_root': False, 'config_path': '/etc/config/lookout', 'overlay_free_kb': 75776,
              'profile': {'id': None, 'name': 'MediaTek Filogic', 'confidence': 'family', 'matched_by': 'target', 'tested': [], 'lookout': None}}
    ap_why = 'Runs on the router that connects to the internet. Install lookout there to get it.'
    checks = [
        ck('wan.detect', 'internet', 'unavailable', 'Internet', 'No internet connection on this router. It looks like an access point: another router hands out addresses and connects to the internet.',
           why='ap_mode', affects=['Internet speed', 'History of internet use'],
           detail='The default route goes out through br-lan to 192.168.1.1, there is no wan zone with an address, and DHCP is off on lan.'),
        ck('lan.segments', 'lan', 'ok', 'Local networks', 'br-lan.'),
        ck('hosts.neigh', 'lan', 'ok', 'Devices', '11 devices in the neighbour table.'),
        ck('hosts.leases', 'lan', 'degraded', 'Device names', 'This router is not the DHCP server, so device names come from mDNS only.', why='no_dhcp', affects=['Device names']),
        ck('wifi.radios', 'wifi', 'ok', 'Wi-Fi', '2 radios, 2 networks.'),
        ck('wifi.stations', 'wifi', 'ok', 'Wi-Fi devices', 'Reading 7 devices on 2 radios.'),
        ck('flows.table', 'flows', 'unavailable', 'Connections', 'Traffic is bridged here, not routed, so there is no connection table to read. ' + ap_why, why='ap_mode', affects=['Live connections', 'Using now']),
        ck('dns.source', 'dns', 'unavailable', 'DNS', 'Devices ask the main router for names, not this one. ' + ap_why, why='ap_mode', affects=['DNS', 'Apps', 'Insights']),
        ck('adblock.engine', 'adblock', 'unavailable', 'Ad blocker', ap_why, why='ap_mode'),
        ck('fw.block', 'actions', 'unavailable', 'Device blocking', ap_why, why='ap_mode'),
        ck('capture.tool', 'actions', 'ok', 'Packet capture', 'tcpdump is installed.'),
        ck('mdns.socket', 'discovery', 'ok', 'Device discovery', 'Can ask devices for their names on br-lan.'),
        ck('crash.pstore', 'crash', 'ok', 'Crash records', 'Crash records survive a restart (ramoops).'),
        ck('sys.ram', 'system', 'ok', 'Memory', '243 MB of memory and 2 cores: full mode.'),
        ck('sys.clock', 'system', 'ok', 'Clock', 'Clock set by NTP.'),
        ck('sys.runtime', 'system', 'ok', 'Downloads', 'uclient-fetch and CA certificates are present.'),
        ck('storage.candidates', 'storage', 'ok', 'Storage', 'Router flash, 74 MB free. No USB port.'),
        ck('server.port', 'web', 'ok', 'Web server', 'Listening on port 8080.'),
    ]
    ifaces = {'wan': [],
              'lan': [{'name': 'lan', 'device': 'br-lan', 'subnet': '192.168.1.0/24', 'hosts': 11, 'zone': 'lan', 'dhcp': False, 'role': 'lan', 'note': 'address from 192.168.1.1'}],
              'wifi': [{'name': 'phy1-ap0', 'ssid': 'Upstairs', 'band': '5', 'channel': 44, 'segment': 'lan', 'clients': 5},
                       {'name': 'phy0-ap0', 'ssid': 'Upstairs', 'band': '2.4', 'channel': 6, 'segment': 'lan', 'clients': 2}]}
    devs = [nd('lan1', 'ethernet', 1000, 'br-lan', 'wan', load=.7, note='carries most traffic'), nd('lan2', 'ethernet', 1000, 'br-lan', load=.1), nd('lan3', 'ethernet', None, 'br-lan', up=False),
            nd('wan', 'ethernet', None, None, up=False, note='not used'), nd('br-lan', 'bridge', None, None, addrs=['192.168.1.20/24']),
            nd('phy0-ap0', 'wifi', None, 'br-lan', load=.1), nd('phy1-ap0', 'wifi', None, 'br-lan', load=.5), nd('lo', 'loopback', None, None)]
    storage = [sc('/srv/lookout', 'flash', 'ubifs', 'ubi0_4', None, 90 * MB, 74 * MB, label='Router flash', sub='NAND', recommended=True),
               sc('/tmp/lookout', 'ram', 'tmpfs', 'tmpfs', None, 120 * MB, 104 * MB, label='Memory only', persistent=False, warnings=['History is wiped on every reboot or power cut.'])]
    return dict(router=router, topology='ap', tier='full', checks=checks, ifaces=ifaces, devs=devs, storage=storage,
                status={'luci': False}, dns={'source': None, 'logging': False}, devices=11, wifi_devices=7, radios=2)

def bare():
    router = {'board_name': 'unknown', 'model': None, 'release': 'OpenWrt 24.10.4', 'target': 'ramips/mt7621', 'kernel': '6.6.93',
              'ram_bytes': 125829120, 'cpus': 2, 'firmware': 'openwrt', 'pkg': 'opkg', 'readonly_root': False, 'config_path': '/etc/config/lookout', 'overlay_free_kb': 2150,
              'profile': {'id': 'generic', 'name': 'Generic OpenWrt', 'confidence': 'generic', 'matched_by': None, 'tested': [], 'lookout': None}}
    checks = [
        ck('wan.detect', 'internet', 'ok', 'Internet', 'DHCP on wan, address 192.168.0.23.', detail='This address is private, so this router is behind another one. Only devices connected here are visible.'),
        ck('wan.counters', 'internet', 'ok', 'Internet counters', 'Counters move on wan.'),
        ck('lan.segments', 'lan', 'degraded', 'Local networks', 'Found br-lan only. Add other networks manually if you have them.', why='one_segment',
           fix={'text': 'Use "All ports" on the next step and watch which device moves.'}),
        ck('hosts.neigh', 'lan', 'ok', 'Devices', '6 devices in the neighbour table.'),
        ck('hosts.leases', 'lan', 'ok', 'Device names', 'This router hands out addresses, so names come from its leases.'),
        ck('hosts.ports', 'lan', 'ok', 'Wired ports', 'Per-port counters on lan1 to lan4.'),
        ck('wifi.radios', 'wifi', 'unavailable', 'Wi-Fi', 'No Wi-Fi radios. That is fine on a wired-only router.', why='no_radios', affects=['Radios', 'Wi-Fi health']),
        ck('flows.table', 'flows', 'ok', 'Connections', '96 open connections.'),
        ck('dns.source', 'dns', 'degraded', 'DNS', 'dnsmasq is running but query logging is off.', why='logging_off',
           fix={'text': 'Turn on query logging. This restarts DNS (a few seconds without DNS). You choose when, on the Review step.', 'consent': 'dns_restart'}, affects=['Using now', 'DNS', 'Insights']),
        ck('adblock.engine', 'adblock', 'ok', 'Ad blocker', 'Can block with a dnsmasq hosts file.'),
        ck('fw.block', 'actions', 'ok', 'Device blocking', 'nftables (fw4) found.'),
        ck('capture.tool', 'actions', 'unavailable', 'Packet capture', 'Packet capture needs tcpdump, which is not installed.', why='tcpdump_missing',
           fix={'text': 'lookout can install tcpdump-mini for you when you apply, or you can run the command yourself.', 'cmd': 'opkg update && opkg install tcpdump-mini', 'pkg': 'tcpdump-mini'}),
        ck('mdns.socket', 'discovery', 'ok', 'Device discovery', 'Can ask devices for their names on br-lan.'),
        ck('crash.pstore', 'crash', 'unavailable', 'Crash records', 'This router keeps no crash record across restarts.', why='no_pstore', affects=['Crash black box']),
        ck('sys.ram', 'system', 'degraded', 'Memory', '120 MB of memory and a slow CPU: light mode recommended.', why='light_tier',
           detail='Light mode keeps 7 days of history.'),
        ck('sys.clock', 'system', 'ok', 'Clock', 'Clock set by NTP.'),
        ck('sys.runtime', 'system', 'ok', 'Downloads', 'uclient-fetch and CA certificates are present.'),
        ck('storage.candidates', 'storage', 'degraded', 'Storage', 'Only memory is available. History is wiped on reboot.', why='ram_only',
           fix={'text': 'Plug in a USB stick formatted as ext4 and run the checks again, if this router has a USB port.'}),
        ck('server.port', 'web', 'ok', 'Web server', 'Listening on port 8080.'),
    ]
    ifaces = {'wan': [{'name': 'wan', 'device': 'wan', 'phys': 'wan', 'proto': 'dhcp', 'kind': 'Ethernet, DHCP', 'addr': '192.168.0.23', 'up': True, 'carrier': True, 'primary': True, 'private': True}],
              'lan': [{'name': 'lan', 'device': 'br-lan', 'subnet': '192.168.2.0/24', 'hosts': 6, 'zone': 'lan', 'dhcp': True, 'role': 'lan'}],
              'wifi': []}
    devs = [nd('wan', 'ethernet', 1000, None, 'wan', addrs=['192.168.0.23/24']), nd('lan1', 'ethernet', 1000, 'br-lan', load=.3), nd('lan2', 'ethernet', 100, 'br-lan', load=.05),
            nd('lan3', 'ethernet', None, 'br-lan', up=False), nd('lan4', 'ethernet', 1000, None, load=.25, addrs=['10.20.0.1/24'], note='not in any network'),
            nd('br-lan', 'bridge', None, None, addrs=['192.168.2.1/24']), nd('lo', 'loopback', None, None), nd('dummy0', 'dummy', None, None, load=0)]
    storage = [sc('/tmp/lookout', 'ram', 'tmpfs', 'tmpfs', None, 58 * MB, 49 * MB, label='Memory only', persistent=False, recommended=True,
                  warnings=['History is wiped on every reboot or power cut.']),
               sc('/overlay', 'flash', 'jffs2', 'mtdblock6', None, 6 * MB, 2.1 * MB, label='Router flash', sub='NOR', writable=False, offered=False,
                  warnings=['Small flash with limited rewrites, and only 2.1 MB free. Not offered for history.'])]
    return dict(router=router, topology='router', tier='light', checks=checks, ifaces=ifaces, devs=devs, storage=storage,
                status={'luci': False}, dns={'source': 'dnsmasq', 'logging': False}, devices=6, wifi_devices=0, radios=0)

def airtel():
    router = {'board_name': 'rtl9607f', 'model': 'Airtel Xstream AOT5222ZY', 'release': 'Vendor firmware AOT5222ZY_R_1.3', 'target': 'realtek/rtl9607',
              'kernel': '5.10.0', 'ram_bytes': 500170752, 'cpus': 4, 'firmware': 'vendor', 'pkg': None, 'readonly_root': True, 'overlay_free_kb': None,
              'config_path': '/tmp/app/lookout/lookout.conf',
              'profile': {'id': 'airtel_aot5222zy', 'name': 'Airtel Xstream AOT5222ZY', 'confidence': 'exact', 'matched_by': 'profile',
                          'tested': ['AOT5222ZY_R_1.3'], 'lookout': '1.0'}}
    na = 'Not possible on this firmware: it has no package manager.'
    checks = [
        ck('wan.detect', 'internet', 'ok', 'Internet', 'PPPoE on ppp111, public address.'),
        ck('wan.counters', 'internet', 'ok', 'Internet counters', 'Counters move on ppp111.'),
        ck('lan.segments', 'lan', 'ok', 'Local networks', 'br0.'),
        ck('hosts.neigh', 'lan', 'ok', 'Devices', '12 devices in the neighbour table.'),
        ck('hosts.leases', 'lan', 'ok', 'Device names', 'Names come from the vendor lease file.'),
        ck('hosts.ports', 'lan', 'degraded', 'Wired ports', 'The vendor switch has no per-port counters. Wired devices are listed without a speed.', why='no_port_counters'),
        ck('wifi.radios', 'wifi', 'ok', 'Wi-Fi', '2 radios, 2 networks.'),
        ck('wifi.stations', 'wifi', 'ok', 'Wi-Fi devices', 'Reading 8 devices on 2 radios.'),
        ck('flows.table', 'flows', 'ok', 'Connections', '929 open connections.'),
        ck('flows.offload', 'flows', 'degraded', 'Hardware offload', 'The vendor NAT accelerator hides bytes from the counters. Per-app data is estimated.', why='hw_offload',
           fix={'text': 'Nothing to do. It cannot be turned off on this firmware.'}),
        ck('dns.source', 'dns', 'ok', 'DNS', 'dnsmasq query logging is already on.'),
        ck('adblock.engine', 'adblock', 'ok', 'Ad blocker', 'Can block with a dnsmasq hosts file.'),
        ck('fw.block', 'actions', 'ok', 'Device blocking', 'iptables found.'),
        ck('capture.tool', 'actions', 'unavailable', 'Packet capture', 'Packet capture needs tcpdump, which is not installed.', why='tcpdump_missing', fix={'text': na, 'pkg': 'tcpdump-mini'}),
        ck('mdns.socket', 'discovery', 'degraded', 'Device discovery', 'The vendor mDNS service already answers; lookout will only listen.', why='listen_only'),
        ck('crash.pstore', 'crash', 'ok', 'Crash records', 'The vendor keeps the last kernel crash in flash.'),
        ck('sys.ram', 'system', 'ok', 'Memory', '477 MB of memory and 4 cores: full mode.'),
        ck('sys.clock', 'system', 'ok', 'Clock', 'Clock set by the vendor time service.'),
        ck('sys.runtime', 'system', 'degraded', 'Downloads', 'No CA certificates, so map data cannot be downloaded. The block list comes from the vendor mirror.', why='no_ca', fix={'text': na, 'pkg': 'ca-bundle'},
           affects=['Data map']),
        ck('storage.candidates', 'storage', 'ok', 'Storage', 'The vendor storage area at /tmp/app, 31 MB free.'),
        ck('server.port', 'web', 'ok', 'Web server', 'Listening on port 8080.'),
    ]
    ifaces = {'wan': [{'name': 'ppp111', 'device': 'ppp111', 'phys': 'nas0_1', 'proto': 'pppoe', 'kind': 'PPPoE', 'addr': '198.51.100.24', 'up': True, 'carrier': True, 'primary': True}],
              'lan': [{'name': 'br0', 'device': 'br0', 'subnet': '192.168.1.0/24', 'hosts': 12, 'zone': None, 'dhcp': True, 'role': 'lan'}],
              'wifi': [{'name': 'wlan0', 'ssid': 'Home', 'band': '5', 'channel': 149, 'segment': 'br0', 'clients': 5},
                       {'name': 'wlan1', 'ssid': 'Home', 'band': '2.4', 'channel': 1, 'segment': 'br0', 'clients': 3}]}
    devs = [nd('nas0_1', 'ethernet', None, None, 'wan', note='under ppp111'), nd('ppp111', 'ppp', None, None, 'wan', addrs=['198.51.100.24/32']),
            nd('br0', 'bridge', None, None, addrs=['192.168.1.1/24']), nd('eth0.2', 'ethernet', None, 'br0', load=.3), nd('wlan0', 'wifi', None, 'br0', load=.6),
            nd('wlan1', 'wifi', None, 'br0', load=.1), nd('lo', 'loopback', None, None)]
    storage = [sc('/tmp/app/lookout', 'vendor', 'jffs2', 'mtdblock7', None, 64 * MB, 31 * MB, label='Vendor storage area', recommended=True,
                  warnings=['Declared by the router profile. Survives reboots; a firmware update may wipe it.']),
               sc('/var/lookout', 'ram', 'ramfs', 'ramfs', None, 230 * MB, 214 * MB, label='Memory only', persistent=False, warnings=['History is wiped on every reboot or power cut.'])]
    return dict(router=router, topology='router', tier='full', checks=checks, ifaces=ifaces, devs=devs, storage=storage,
                status={'luci': False}, dns={'source': 'dnsmasq', 'logging': True}, devices=12, wifi_devices=8, radios=2)

def nd(name, kind, speed, master, guess=None, up=True, load=None, addrs=None, note=None):
    return {'name': name, 'kind': kind, 'up': up, 'carrier': up, 'speed_mbps': speed if up else None, 'master': master, 'addrs': addrs or [],
            'guess': guess, 'note': note, '_load': (1.0 if guess == 'wan' else .02) if load is None else load}

def sc(path, kind, fstype, device, uuid, total, free, label, sub=None, persistent=True, recommended=False, writable=True, offered=True, warnings=None, boot_mounted=True):
    return {'path': path, 'kind': kind, 'fstype': fstype, 'device': device, 'uuid': uuid, 'total_bytes': int(total), 'free_bytes': int(free),
            'persistent': persistent, 'boot_mounted': boot_mounted, 'writable': writable, 'offered': offered, 'recommended': recommended,
            'label': label, 'sub': sub, 'warnings': warnings or []}

SCEN = {'jio': jio, 'ap': ap, 'bare': bare, 'airtel': airtel}

# ---------------------------------------------------------------- the draft check
# setup.clean_draft: which field the router refuses (the first it finds), or None. The contract
# examples (tests/contract/setup.json) hold the two to the same answers.
IFNAME = r'[A-Za-z0-9][\w.@-]*'
ROLES = ('wan', 'lan', 'guest', 'uplink', 'ignore')
MODES = ('usb', 'usb_fat', 'flash', 'flash_nand', 'flash_nor', 'emmc', 'extroot', 'ram', 'vendor', 'other')
FEATS = ('dns', 'per_device_domains', 'adblock')   # setup.FEATURES; other keys are ignored
DOWNLOADS = ('geo',)
def draft_refusal(d):
    s = lambda v, mx, pat: isinstance(v, str) and 0 < len(v) <= mx and re.fullmatch(pat, v)
    if not isinstance(d, dict): return 'draft'
    if d.get('topology', 'router') not in ('router', 'ap', 'unknown'): return 'topology'
    for i, x in enumerate(d.get('interfaces') if isinstance(d.get('interfaces'), list) else []):
        if i >= 16 or not isinstance(x, dict): return 'interfaces'
        if not s(x.get('name'), 32, IFNAME): return 'interfaces.name'
        if x.get('kind', 'logical') not in ('logical', 'device'): return 'interfaces.kind'
        if x.get('role') not in ROLES: return 'interfaces.role'
        if x.get('label') is not None and (not isinstance(x['label'], str) or len(x['label']) > 32 or re.search(r'[\x00-\x1f\x7f\'"<>\\]', x['label'])): return 'interfaces.label'
        if x.get('origin', 'detected') not in ('detected', 'manual'): return 'interfaces.origin'
    for i, x in enumerate(d.get('wifi') if isinstance(d.get('wifi'), list) else []):
        if i >= 16 or not isinstance(x, dict): return 'wifi'
        if not s(x.get('name'), 32, IFNAME): return 'wifi.name'
    st = d.get('storage') if isinstance(d.get('storage'), dict) else {}
    if not s(st.get('data_dir'), 128, r'/[\w.\-/]+') or '..' in st['data_dir'] or '//' in st['data_dir']: return 'storage.data_dir'
    if st.get('mode') is not None and st['mode'] not in MODES: return 'storage.mode'
    if st.get('preset') is not None and st['preset'] not in ('short', 'standard', 'long', 'year'): return 'storage.preset'
    dns = d.get('dns') if isinstance(d.get('dns'), dict) else {}
    if dns.get('source') not in (None, 'dnsmasq', 'adguard', 'none'): return 'dns.source'
    for k, v in (d.get('features') if isinstance(d.get('features'), dict) else {}).items():
        if k in FEATS and not isinstance(v, bool): return 'features.' + k
    for i, p in enumerate(d.get('installs') if isinstance(d.get('installs'), list) else []):
        if i >= len(INSTALL_ALLOW) or p not in INSTALL_ALLOW: return 'installs'
    for i, x in enumerate(d.get('downloads') if isinstance(d.get('downloads'), list) else []):
        if i >= 4 or x not in DOWNLOADS: return 'downloads'
    srv = d.get('server') if isinstance(d.get('server'), dict) else {}
    port = srv.get('port', 8080)
    if isinstance(port, bool) or not isinstance(port, (int, float)) or port != int(port) or not 1 <= port <= 65535: return 'server.port'
    if srv.get('auth') not in (None, 'key'): return 'server.auth'
    for i, l in enumerate(srv.get('listen') if isinstance(srv.get('listen'), list) else []):
        if i >= 8 or not s(l, 45, r'[\w.:\-]+'): return 'server.listen'
    p = srv.get('password')
    if p not in (None, '') and (not isinstance(p, str) or not 10 <= len(p) <= 128 or re.search(r'[^\x21-\x7e]|["\';,\\]', p)): return 'server.password'
    if d.get('tier', 'full') not in ('full', 'standard', 'light'): return 'tier'
    return None
def refusal_errors(field): return [{'field': field, 'step': 'review', 'why': f'This setting has a value the router does not accept ({field}).'}]
VALID_JOB = re.compile(r'[0-9a-f]{8,32}')

# ---------------------------------------------------------------- state
class Setup:
    def __init__(self, name, active):
        self.name, self.sc = name, SCEN[name]()
        self.state = 'new' if active else 'complete'
        self.sessions, self.fails, self.paused_until = set(), [], 0
        self.detect_t0 = time.time() - 60
        self.job = None
        self.installed = set()
        self.rnd = random.Random(3)
        if os.environ.get('MOCK_PKG') == 'full' and self.sc['router'].get('overlay_free_kb'): self.sc['router']['overlay_free_kb'] = 310
        if self.name == 'jio' and active and os.environ.get('MOCK_USB') == 'unmounted':   # stick mounted now, no fstab entry
            st = self.sc['storage'][0]; st['boot_mounted'] = False; st['recommended'] = False
            st['warnings'] = ['Mounted now, but will not be mounted after a reboot. Install block-mount on the Your router step, or enable it under System, Mount Points.']
            i = next(k for k, c in enumerate(self.sc['checks']) if c['id'] == 'storage.candidates')
            self.sc['checks'][i] = ck('storage.candidates', 'storage', 'degraded', 'Storage', 'USB stick at /mnt/sda1 is mounted now, but nothing mounts it after a reboot.', why='no_block_mount',
                                      fix={'text': 'block-mount mounts the stick at every start. lookout can install it when you apply.', 'cmd': 'apk add block-mount', 'pkg': 'block-mount'}, affects=['History after a reboot'])

    # status, claim
    def status(self, has_session, has_dash):
        return {'state': self.state, 'wizard_version': 1, 'version': '1.0.0', 'auth': {'token': self.state != 'complete', 'luci': self.sc['status']['luci']},
                'session': bool(has_session or (self.state == 'complete' and has_dash))}
    def claim(self, token):
        now = time.time()
        if now < self.paused_until: return 429, {'ok': False, 'error': 'rate_limited', 'retry_s': int(self.paused_until - now + .99)}
        t = ''.join(ch for ch in str(token).upper() if ch.isalnum()).replace('O', '0').replace('I', '1').replace('L', '1')
        if secrets.compare_digest(t, SETUP_CODE):
            self.fails = []; s = secrets.token_hex(16); self.sessions.add(s); return 200, {'ok': True}, s
        self.fails = [f for f in self.fails if now - f < LIMIT_WINDOW] + [now]
        if len(self.fails) >= LIMIT_N:
            self.paused_until = now + LIMIT_PAUSE; self.fails = []
            return 429, {'ok': False, 'error': 'rate_limited', 'retry_s': LIMIT_PAUSE}
        return 403, {'ok': False, 'error': 'bad_token', 'left': LIMIT_N - len(self.fails)}

    # detect: checks arrive one by one over about 2.5 s after a refresh
    def online(self):   # packages come from the internet: the WAN (or, on an access point, the main router) must be reachable
        return os.environ.get('MOCK_PKG') != 'offline' and (self.sc['topology'] == 'ap' or any(w['up'] for w in self.sc['ifaces']['wan']))

    def install_info(self, pkg):
        r = self.sc['router']; free = r.get('overlay_free_kb')
        o = {'pkg': pkg, 'allowed': False}
        if not r.get('pkg') or r.get('readonly_root'):
            return o | {'why': 'no_pkg_manager', 'why_text': "Can't install packages on this firmware."}
        o |= {k: PKG[pkg][k] for k in ('download_kb', 'installed_kb', 'restarts')} if pkg in PKG else {}
        if pkg not in INSTALL_ALLOW: return o | {'why': 'not_allowed', 'why_text': 'lookout only installs packages from its own short list.'}
        if not self.online(): return o | {'why': 'offline', 'why_text': 'Needs an internet connection to download it, and the router is offline right now.'}
        if free is not None and free < o['installed_kb'] + 256:
            return o | {'why': 'no_space', 'why_text': f"Needs {o['installed_kb']} KB on flash and only {free} KB is free."}
        return o | {'allowed': True}

    def checks(self):
        out = []
        for c in self.sc['checks']:
            pkg = (c.get('fix') or {}).get('pkg')
            if pkg and pkg in self.installed:
                c = ck(c['id'], c['group'], 'ok', c['label'], f'{pkg} is installed.', src='installed by lookout')
            elif pkg:
                c = dict(c, install=self.install_info(pkg))
            if c['id'] == 'geo.db' and c['status'] != 'ok':   # setup.enrich: the map data download offer
                rt = next((x for x in self.sc['checks'] if x['id'] == 'sys.runtime'), None)
                if self.sc['topology'] == 'ap': c = dict(c, fix={'text': 'Runs on the router that connects to the internet. Install lookout there to get it.'})
                elif rt and rt['status'] != 'ok': c = dict(c, fix={'text': 'Needs the CA certificates (ca-bundle) to download it.'})
                else: c = dict(c, download={'id': 'geo', 'mb': 5})
            out.append(c)
        return out

    def detect(self, refresh):
        if refresh: self.detect_t0 = time.time()
        checks = self.checks(); n = min(len(checks), int((time.time() - self.detect_t0) / .12))
        done = n >= len(checks)
        r = {'v': 1, 'ts': int(time.time()), 'running': not done, 'duration_ms': 2100 if done else None, 'total': len(checks),
             'router': self.sc['router'] | {'online': self.online()}, 'topology': self.sc['topology'], 'tier': self.sc['tier'], 'checks': checks[:n]}
        if done: r['proposal'] = self.proposal(); r['caps'] = self.caps()
        return r

    # per feature: can this router provide it, and if not, why (the doctor report reduced, plan 16.9)
    GATE = {'dns': 'dns.source', 'per_device_domains': 'dns.source', 'adblock': 'adblock.engine'}
    def caps(self):
        by = {c['id']: c for c in self.checks()}; ap = self.sc['topology'] == 'ap'; out = {}
        for f, cid in self.GATE.items():
            c = by.get(cid) if cid else None
            ok = not c or c['status'] != 'unavailable'
            why = c['summary'] if c and not ok else None
            fx = (c or {}).get('fix', {})
            out[f] = {'ok': ok, 'why': why, 'fix': fx.get('cmd') if not ok else None, 'fix_text': fx.get('text') if not ok and not fx.get('cmd') else None}
            if not ok and c and c.get('install'): out[f]['install'] = c['install']
        return out

    def proposal(self):
        s = self.sc; ap = s['topology'] == 'ap'; light = s['tier'] == 'light'
        st = next((c for c in s['storage'] if c['recommended']), s['storage'][0])
        ifs = [{'name': w['name'], 'kind': 'logical', 'role': 'wan', 'primary': w['primary'], 'label': None, 'origin': 'detected'} for w in s['ifaces']['wan'] if w['up']]
        ifs += [{'name': l['name'], 'kind': 'logical', 'role': l['role'], 'origin': 'detected'} for l in s['ifaces']['lan']]
        return {'wizard_version': 1, 'topology': s['topology'], 'interfaces': ifs,
                'wifi': [{'name': w['name'], 'ignore': False} for w in s['ifaces']['wifi']],
                'storage': {'mode': st['kind'], 'data_dir': st['path'], 'preset': 'short' if (light or not st['persistent']) else 'standard'},
                'dns': {'source': s['dns']['source'], 'logging': s['dns']['logging']},
                'features': {'dns': self.caps()['dns']['ok'], 'per_device_domains': False, 'adblock': False},
                'sync': {'enabled': False},
                'installs': [], 'downloads': [],
                'server': {'port': 8080, 'listen': [s['ifaces']['lan'][0]['name']], 'auth': 'key'},
                'tier': s['tier']}

    # live device rates; the WAN device carries a download that rises and falls
    def netdevs(self):
        t = time.time(); out = []
        for d in self.sc['devs']:
            wave = .55 + .45 * abs(((t / 7) % 2) - 1)
            base = d['_load'] * wave * 18_400_000 if d['up'] else 0
            rx = int(base * (0.9 + .2 * self.rnd.random())) if base else 0
            tx = int(rx * (.05 if d['guess'] == 'wan' else .9 if d['kind'] == 'wifi' else .5)) if rx else 0
            if d['master'] or d['kind'] == 'bridge': rx, tx = tx, rx     # seen from the LAN side, downloads leave the port
            out.append({k: v for k, v in d.items() if not k.startswith('_')} | {'rx_bps': rx, 'tx_bps': tx, 'rx_bytes': int(rx * 3600), 'tx_bytes': int(tx * 3600)})
        return {'ts': int(t), 'devs': out}

    def interfaces(self):
        nd = {d['name']: d for d in self.netdevs()['devs']}
        o = json.loads(json.dumps(self.sc['ifaces']))
        for w in o['wan']: w['rx_bps'] = nd.get(w['device'], {}).get('rx_bps', 0); w['tx_bps'] = nd.get(w['device'], {}).get('tx_bps', 0)
        return o

    def storage(self): return {'candidates': self.sc['storage']}

    def estimate(self, draft):
        bad = draft_refusal(draft)
        if bad: return 400, {'error': 'invalid', 'errors': refusal_errors(bad)}
        return 200, self.estimate_ok(draft)

    def estimate_ok(self, draft):
        st = draft.get('storage') or {}; f = draft.get('features') or {}; geo = 5 if 'geo' in (draft.get('downloads') or []) else 0
        per_day = 2.6 + (1.4 if draft.get('tier') != 'light' else 0) + (2.2 if f.get('per_device_domains') else 0) + (1.5 if f.get('adblock') else 0)
        size = {'short': 7, 'standard': 31, 'long': 90, 'year': 365}
        space = lambda p: round(1.3 * size[p] * (1.8 if f.get('per_device_domains') else 1) + geo, 1)
        cands = []
        for c in self.sc['storage']:
            free = c['free_bytes'] / MB
            rw = round(c['total_bytes'] / MB / per_day) if c['kind'] in ('flash', 'vendor') else None
            presets = {}
            for p in size:
                ok, why = True, None
                if not c['persistent'] and p != 'short': ok, why = False, 'Memory only keeps 7 days.'
                elif p == 'year' and (c['kind'] not in ('usb', 'usb_fat') or not c['offered'] or not c['writable']): ok, why = False, 'Choose a writable USB drive.'
                elif p == 'year' and space(p) > free * .8: ok, why = False, f'Needs {math.ceil(space(p) / .8)} MB free.'
                elif p == 'standard' and free < 30: ok, why = False, 'Needs 30 MB free.'
                elif p == 'long' and c['kind'] != 'usb' and free < 150: ok, why = False, 'Needs a USB stick or 150 MB free.'
                elif space(p) > free * .8: ok, why = False, f'Needs about {space(p)} MB.'
                presets[p] = {'space_mb': space(p), 'ok': ok, 'why': why}
            cands.append({'path': c['path'], 'mb_day': round(per_day, 1) if c['persistent'] else 0, 'rewrite_days': rw, 'presets': presets})
        cur = next((c for c in cands if c['path'] == st.get('data_dir')), cands[0])
        p = st.get('preset') or 'standard'
        return {'flash_mb_day': cur['mb_day'], 'space_mb': cur['presets'].get(p, {}).get('space_mb'), 'days_fit': None, 'ram_mb': 6 + (6 if f.get('adblock') else 0) + geo,
                'rewrite_days': cur['rewrite_days'], 'notes': [], 'candidates': cands}

    def plan(self, draft):
        bad = draft_refusal(draft)
        if bad: return {'valid': False, 'errors': refusal_errors(bad), 'actions': [], 'config_preview': ''}
        s = self.sc; f = draft.get('features') or {}; errs = []
        srv = draft.get('server') or {}
        if srv.get('auth', 'key') == 'key' and len(srv.get('password') or '') < 10 and not (self.state == 'complete' and not srv.get('password')): errs.append({'field': 'server.password', 'step': 'privacy', 'why': 'The dashboard password needs 10 characters or more.'})
        if s['topology'] != 'ap' and not any(i.get('role') == 'wan' for i in draft.get('interfaces', [])): errs.append({'field': 'interfaces', 'step': 'interfaces', 'why': 'Choose which interface connects to the internet.'})
        if not any(i.get('role') in ('lan', 'guest') for i in draft.get('interfaces', [])): errs.append({'field': 'interfaces', 'step': 'interfaces', 'why': 'Keep at least one local network.'})
        st = draft.get('storage') or {}
        if st.get('preset') == 'year':
            choice = next((c['presets']['year'] for c in self.estimate_ok(draft)['candidates'] if c['path'] == st.get('data_dir')), None)
            if not choice or not choice['ok'] or st.get('mode', 'usb') not in ('usb', 'usb_fat'):
                errs.append({'field': 'storage.preset', 'step': 'storage', 'why': (choice and choice['why']) or 'Choose a writable USB drive for 12 months of history.'})
        offers = {c['install']['pkg']: c['install'] for c in self.checks() if c.get('install')}
        inst = []
        for pkg in dict.fromkeys(draft.get('installs') or []):
            o = offers.get(pkg)
            if pkg not in INSTALL_ALLOW: errs.append({'field': 'installs', 'step': 'router', 'why': f'{pkg} is not on the list of packages lookout installs.'})
            elif not o: continue   # already installed
            elif not o['allowed']: errs.append({'field': 'installs', 'step': 'router', 'why': f"{pkg} cannot be installed: {o['why_text']}"})
            else: inst.append(o)
        free = s['router'].get('overlay_free_kb')
        if inst and free is not None and sum(o['installed_kb'] for o in inst) + 256 > free:
            errs.append({'field': 'installs', 'step': 'router', 'why': f"These packages need {sum(o['installed_kb'] for o in inst)} KB on flash and only {free} KB is free."})
        cfg = s['router']['config_path']
        acts = [{'id': 'write_config', 'text': 'Save settings', 'impact': 'none', 'consent': None},
                {'id': 'data_dir', 'text': f'Create {st.get("data_dir", "the data folder")} and test a write', 'impact': 'none', 'consent': None},
                {'id': 'password', 'text': 'Set the dashboard password and delete the setup code' if srv.get('password') or self.state != 'complete' else 'Keep the current dashboard password', 'impact': 'none', 'consent': None},
                *[{'id': f"install:{o['pkg']}", 'kind': 'install', 'pkg': o['pkg'],
                   'text': f"Install {o['pkg']} ({o['download_kb']} KB download, {o['installed_kb']} KB on flash)",
                   'impact': ('restarts ' + ', '.join(o['restarts'])) if o['restarts'] else 'nothing restarts' + ('; the package lists are refreshed first' if s['router']['pkg'] == 'opkg' else ''),
                   'consent': f"install:{o['pkg']}"} for o in inst]]
        if 'geo' in (draft.get('downloads') or []): acts.append({'id': 'download_geo', 'text': 'Download map data (5 MB)', 'impact': 'uses about 5 MB of data', 'consent': 'download_geo'})
        if f.get('adblock'): acts.append({'id': 'download_adblock', 'text': 'Download the block list (1.5 MB)', 'impact': 'uses about 1.5 MB of data', 'consent': 'download_adblock'})
        if f.get('dns') and s['dns']['source'] == 'dnsmasq' and not s['dns']['logging']:
            acts.append({'id': 'dns_restart', 'text': 'Turn on DNS query logging', 'impact': 'DNS stops for a few seconds', 'consent': 'dns_restart', 'when': ['now', '04:00', 'never']})
        acts.append({'id': 'restart', 'text': 'Restart lookout (nothing else restarts)', 'impact': 'the dashboard pauses for about 1 s', 'consent': None})   # last, as on the router
        preview = '\n'.join([f"config lookout 'main'", "\toption config_version '1'", f"\toption data_dir '{st.get('data_dir', '')}'", f"\toption retention '{st.get('preset', '')}'", '',
                             "config setup 'setup'", "\toption state 'complete'", f"\toption topology '{s['topology']}'", f"\toption tier '{draft.get('tier', s['tier'])}'", ''] +
                            sum(([ 'config interface', f"\toption name '{i['name']}'", f"\toption kind '{i.get('kind', 'logical')}'", f"\toption role '{i['role']}'"] +
                                 ([f"\toption primary '1'"] if i.get('primary') else []) + ([f"\toption label '{i['label']}'"] if i.get('label') else []) +
                                 [f"\toption origin '{i.get('origin', 'detected')}'", ''] for i in draft.get('interfaces', [])), []))
        return {'valid': not errs, 'errors': errs, 'actions': acts, 'config_preview': preview}

    def apply(self, body):
        draft = body.get('draft')
        bad = draft_refusal(draft)
        if bad: return 400, {'error': 'invalid', 'errors': refusal_errors(bad)}
        consents = set(body.get('consents') or []); when = (body.get('schedule') or {}).get('dns_restart')
        p = self.plan(draft)
        if not p['valid']: return 400, {'error': 'invalid', 'errors': p['errors']}
        steps = []
        for a in p['actions']:
            if a['consent'] and a['consent'] not in consents:
                steps.append({'id': a['id'], 'text': a['text'], 'status': 'skipped', 'detail': 'Not now. You can do this later in Settings.'}); continue
            if a['id'] == 'dns_restart' and when == '04:00':
                steps.append({'id': a['id'], 'text': a['text'], 'status': 'scheduled', 'detail': 'Tonight at 4:00.'}); continue
            steps.append({'id': a['id'], 'text': a['text'], 'status': 'pending', 'detail': None})
        self.job = {'id': secrets.token_hex(4), 't0': time.time(), 'steps': steps, 'draft': draft,
                    'dns_now': 'dns_restart' in consents and when in (None, 'now')}
        return 200, {'job': self.job['id']}

    def apply_status(self, job_id, retry=False, skip=False):
        j = self.job
        if not j or j['id'] != job_id: return 404, {'error': 'no such job'}
        if skip:   # as setup.skip: optional failed steps are left out; settings, storage and the password cannot be
            if any(s['status'] == 'failed' and s['id'] in ('write_config', 'data_dir', 'password') for s in j['steps']):
                return 409, {'error': 'required'}
            for s in j['steps']:
                if s['status'] == 'failed': s['status'] = 'skipped'; s['detail'] = 'Left out: ' + (s['detail'] or 'it failed')
        if retry:
            j['t0'] = time.time() - .7 * sum(1 for s in j['steps'] if s['status'] == 'ok')
            for s in j['steps']:
                if s['status'] == 'failed': s['status'] = 'pending'; s['detail'] = None; s['retried'] = True
        el = time.time() - j['t0']; k = 0
        for s in j['steps']:
            if s['status'] in ('skipped', 'scheduled'): continue
            k += 1
            if s['status'] in ('ok', 'failed'): continue
            if el > k * .7:
                if s['id'] == 'download_geo' and os.environ.get('MOCK_APPLY') == 'fail' and not s.get('retried'):
                    s['status'] = 'failed'; s['detail'] = 'The download stopped: could not resolve the release server. Check the internet connection and retry.'
                elif s['id'].startswith('install:') and os.environ.get('MOCK_INSTALL') == 'fail' and not s.get('retried'):
                    pkg = s['id'][8:]; mgr = self.sc['router']['pkg']
                    s['status'] = 'failed'; s['detail'] = f'{mgr} could not download {pkg}: the package server did not answer. Nothing was installed.'
                elif s['id'].startswith('install:'):
                    pkg = s['id'][8:]; self.installed.add(pkg)
                    if pkg == 'block-mount': self.sc['storage'][0]['boot_mounted'] = True; self.sc['storage'][0]['warnings'] = []
                    s['status'] = 'ok'; s['detail'] = f"{pkg} {PKG[pkg]['version']} installed, {PKG[pkg]['installed_kb']} KB."
                else:
                    s['status'] = 'ok'; s['detail'] = DETAIL.get(s['id'])
            elif el > (k - 1) * .7: s['status'] = 'running'
        done = all(s['status'] not in ('pending', 'running') for s in j['steps'])
        if done and not any(s['status'] == 'failed' for s in j['steps']) and self.state != 'complete':
            self.state = 'complete'; j['done_t'] = time.time()
        steps = [dict({k: v for k, v in s.items() if k != 'retried'}, required=s['id'] in ('write_config', 'data_dir', 'password')) for s in j['steps']]
        return 200, {'done': done, 'ok': done and not any(s['status'] == 'failed' for s in j['steps']), 'steps': steps}

    def firstdata(self):
        s = self.sc; j = self.job or {}; t = time.time() - j.get('done_t', time.time() - 999)
        draft = j.get('draft') or self.proposal(); st = draft.get('storage') or {}
        cand = next((c for c in s['storage'] if c['path'] == st.get('data_dir')), s['storage'][0])
        where = {'usb': 'the USB stick', 'flash': 'router flash', 'ram': 'memory', 'vendor': 'the vendor storage area'}[cand['kind']]
        ap = s['topology'] == 'ap'
        item = lambda at, value, hint=None, wait=None: {'ok': True, 'value': value, 'hint': None} if t > at else {'ok': False, 'value': wait, 'hint': hint if t > 60 else None}
        dns_on = s['dns']['logging'] or j.get('dns_now')
        return {'elapsed_s': int(t),
                'wan': {'ok': None, 'value': 'No internet link on an access point', 'hint': None} if ap else item(1.5, '18.4 Mb/s down, 920 kb/s up', 'No traffic on the internet interface yet.', 'Waiting for internet counters'),
                'devices': item(3, f"{s['devices']} devices found", 'No devices seen yet.', 'Looking for devices'),
                'wifi': {'ok': None, 'value': 'No Wi-Fi on this router', 'hint': None} if not s['radios'] else item(4, f"{s['wifi_devices']} Wi-Fi devices on {s['radios']} radios", 'No Wi-Fi devices read yet.', 'Reading Wi-Fi devices'),
                'dns': {'ok': None, 'value': 'DNS runs on the main router', 'hint': None} if ap else item(6, 'First lookup: connectivitycheck.gstatic.com', 'No lookups yet. Is query logging on?', 'Waiting for the first DNS lookup') if dns_on else
                       {'ok': False, 'value': 'Waiting for query logging to be turned on', 'hint': None},
                'storage': item(2, f'Write test passed on {where}', 'The write test has not finished.', 'Testing storage'),
                'history': item(8, f'First history saved to {where}', None, 'Waiting for the first history save'),
                'installs': [{'pkg': st_['id'][8:], 'ok': st_['status'] == 'ok', 'failed': st_['status'] != 'ok',
                              'value': INSTALLED.get(st_['id'][8:], 'Installed') if st_['status'] == 'ok' else 'Not installed. Install it later from Settings → Health.'}
                             for st_ in j.get('steps', []) if st_['id'].startswith('install:')]}

INSTALLED = {'tcpdump-mini': 'tcpdump-mini installed. Capture is ready on each device page.', 'block-mount': 'block-mount installed. The USB stick now mounts at every start.',
             'ca-bundle': 'ca-bundle installed. Downloads can be verified.', 'iw': 'iw installed. Wi-Fi details are read directly.'}
DETAIL = {'write_config': 'Saved.', 'data_dir': 'Created; write test passed.', 'password': 'Password set; setup code deleted.', 'restart': 'Collector restarted in 0.8 s.',
          'download_geo': '5.1 MB, checksum verified.', 'download_adblock': '80,608 domains.', 'dns_restart': 'dnsmasq restarted; DNS was down for 0.9 s.'}

# ---------------------------------------------------------------- HTTP glue, called from mock.py's handler
def route(h, setup, method, path, query, body_fn, dash_ok):
    """h: the request handler (has .j(code, obj, headers)); returns True when handled."""
    ck_ = h.headers.get('Cookie', '')
    sess = next((p.split('=', 1)[1] for p in ck_.replace(' ', '').split(';') if p.startswith('lookout_setup=')), None)
    has_sess = sess in setup.sessions
    name = path[len('/api/setup/'):]
    if name == 'status': return h.j(200, setup.status(has_sess, dash_ok))
    # like api.lua (phase 9): X-Lookout: 1 or a JSON content type (uhttpd does not pass X-Lookout to CGI)
    if method == 'POST' and h.headers.get('X-Lookout') != '1' and not (h.headers.get('Content-Type') or '').lower().startswith('application/json'): return h.j(403, {'error': 'header'})
    if name == 'claim':
        if method != 'POST': return h.j(405, {'error': 'POST'})
        r = setup.claim((body_fn() or {}).get('token', ''))
        if r[0] == 200: return h.j(200, r[1], {'Set-Cookie': f'lookout_setup={r[2]}; Path=/; HttpOnly; SameSite=Strict'})
        return h.j(r[0], r[1])
    if not (has_sess or (setup.state == 'complete' and dash_ok)): return h.j(401, {'error': 'setup'})
    q = lambda k: (query.get(k) or [''])[0]
    if name == 'detect': return h.j(200, setup.detect(q('refresh') == '1'))
    if name == 'interfaces': return h.j(200, setup.interfaces())
    if name == 'netdevs': return h.j(200, setup.netdevs())
    if name == 'storage': return h.j(200, setup.storage())
    if name in ('estimate', 'plan') and method != 'POST': return h.j(405, {'error': 'POST'})
    if name == 'estimate': return h.j(*setup.estimate(body_fn() or {}))
    if name == 'plan': return h.j(200, setup.plan(body_fn() or {}))
    if name == 'apply' and method == 'POST':
        b = body_fn() or {}
        if (b.get('retry') or b.get('skip')) and not VALID_JOB.fullmatch(str(b.get('job') or '')): return h.j(400, {'error': 'job'})
        if b.get('retry'): return h.j(*setup.apply_status(b.get('job'), retry=True))
        if b.get('skip'): return h.j(*setup.apply_status(b.get('job'), skip=True))
        return h.j(*setup.apply(b))
    if name == 'apply':
        if not VALID_JOB.fullmatch(q('job')): return h.j(400, {'error': 'job'})
        c, o = setup.apply_status(q('job'))
        # the browser that ran setup is signed in (plan 16.2)
        return h.j(c, o, {'Set-Cookie': 'lookout_key=devkey; Path=/; Max-Age=31536000; HttpOnly; SameSite=Strict'} if o.get('ok') else None)
    if name == 'firstdata': return h.j(200, setup.firstdata())
    return h.j(404, {'error': 'unknown setup call'})
