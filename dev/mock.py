"""Local stand-in for the router API so the UI can be tested on the Mac.
Serves ../router/www and answers /api/x like api.lua: op=state is a schema 2 document
(docs/schema/state.v2.schema.json) built from a real snapshot (fixture.json, Airtel, anonymised)
plus synthetic history, DNS stats, events and flows.

  python3 dev/mock.py [port] [switches]
    --device airtel|generic   airtel (default): the fixture as the Airtel profile reports it
                              generic: a stock OpenWrt router (ports and rates for wired hosts,
                              a guest SSID, a different ISP, no vendor extras, tcpdump missing)
    --no-wifi        Wi-Fi probe unavailable: no radios, hosts seen only in ARP (link unknown)
    --wired-only     no radios at all (an x86 box): every device is wired
    --no-dns         DNS query logging off: no apps, no lookups, no "using now"
    --no-flows       no conntrack: no live connections, no per-device connections
    --no-flow-bytes  conntrack bytes unusable (hardware offload); airtel already reports this. Devices that are
                     neither on this router's Wi-Fi nor on an access point that shares its devices get no speed
    --no-adblock     ad blocker not installed
    --no-block       device blocking unavailable   --no-capture  packet capture unavailable
    --no-geo         geo database missing (Map)
    --adguard        read-only ad blocker; detects an existing AdGuard Home. Accepts paired credentials
                     or both blank; "wrong" password fails. HTTPS names: single label, .lan, .local,
                     .home.arpa; offline.lan goes offline after connecting, untrusted.lan fails TLS.
    --adguard-mine   the ad blocker is an AdGuard Home lookout installed (writable)
    --adguard-extra  ... that still has the list lookout added before 0.9.10 (with --adguard-mine)
    --adguard-interrupted an unfinished installation eligible for retry
    --adguard-lowmem the offer to switch, with too little free memory
    --no-adguard     no offer to switch to AdGuard Home (vendor firmware, no room)
    --remote[=state] Settings → Remote access (dev/mock_remote.py): bare --remote is both set up outside
                     lookout; states: fresh running ts-login ts-approval ts-serve ts-serve-failed ts-stopped
                     ts-routes cf-public cf-anyway cf-unreachable cf-connect missing lowmem offline static vendor
    --sites          per-device site lists on (off by default, the public default)
    --health         a regression in health[] (the dashboard banner)
    --dns-silent     resolver traffic continues, but the query log has gone quiet
    --sync           Settings → Cloud sync with three destinations (a failing webhook, Prometheus);
                     default: airtel has the Turso moved from turso.env, generic none (dev/mock_sync.py)
    --state=FILE     op=state serves FILE, a real collector's document (plan 12.1), for example
                     tests/golden/airtel-v2/oneshot/stdout.json or `dev/oneshot.sh tests/fixtures/generic/jio-pppoe`;
                     the other calls stay synthetic
    --vlans          a router that is the gateway for several networks (implies --device generic): the main LAN,
                     an IoT and a guest VLAN and a camera network, with devices on each behind access points and a
                     switch (one IPv6-only), and a work network with nothing on it; Devices gets its Network filter
    --ap             an access point: another router has the internet link (no connections, DNS, ad blocker,
                     blocking or map here; the uplink port is counted). Works with either --device
    --bridge         a modem in bridge mode (implies --ap): the internet line passes through to another
                     router; counted at the line port, no pings beyond the LAN
    --nodes=N        N lookouts on this network, this one included (the header switcher, Settings →
                     Other lookouts); 4 and more (5 with --ap) add one that stopped answering, 5 and more one with a
                     long name. Default 1: none found. With --ap the first one is the main router
    --names=dup|long with --nodes: every lookout, this one too, named OpenWrt (dup); or names of 9, 20 and
                     63 characters, this one's the longest (long)
    --same-id[=N]    with --nodes: one more address (192.168.1.66) answers with the first (or Nth) lookout's id (a copy, or a device
                     repeating it)
    --confirmed=mix|all|none  with --nodes: which ones the owner confirmed (the header menu lists only those);
                     default mix: the main router and every other one. Settings › Add to menu and Remove from menu
                     change it (op=peer_confirm). More than 17 nodes: 16 listed (confirmed ones first), the rest
                     counted (lookouts_more) and the latest 8 of them listed (lookouts_unlisted)
    --missing=N      with --nodes: N more boxes the owner confirmed that are not found any more (lookouts_missing:
                     muted rows in Settings with Remove)
    --aps=N          N access points the owner named (Settings › Access points, the Overview card, Topology);
                     with 2 and more the last one is not answering (an event and a health item). Add, Rename
                     and Remove change them (op=ap_add, ap_rename, ap_remove); at most 8
    --ubus           with --aps: the access points share which devices are on them (lib/lookout/apfeed.lua):
                     the first two connected (devices, radios with channel busy), the third's sign-in gone
                     (auth), the fourth answering over HTTPS only, the fifth and on not set up yet (Show which
                     devices are on it: op=ap_setup, ap_check, ap_unlink work), and the last of 2 and more,
                     not answering, keeps its devices as "link unknown". --aps=6 --ubus shows every case
    --ap-http        the access points that share their devices do it over plain HTTP (set up before the private
                     link): nodes[].transport 'http', and the pages ask to connect them again. Default: 'ssh'
                     (aplink.lua), op=ap_setup gives the SSH setup command
    --ap-chain       --feeder with a third access point that runs lookout and is plugged into the second one's lan3
                     (nodes[].parent); a wired device both list is the third's. At least --aps=3
    --feeder         with --aps (implies --ubus): the second access point runs lookout and shares its devices
                     that way (nodes[].source 'feed', via 'lookout': its wired ports, joins and leaves), and
                     with 5 and more the fifth runs a lookout too old to share them (state old). op=ap_pair
                     gives the pairing command; with --ap, op=feed_pair and feed_unpair pair this access point
                     (the state document's feeding)
    --ap-states[=L]  the Access points page in every state: one access point per word of L, in order (sets --aps):
                     ubus (reads its device list, room for lookout), small (reads it, no room: 144 KB free),
                     feed (lookout on it, wired ports), watch (only checked that it is on), down, setup (the
                     command not run yet), auth, stale, https_only, moved, old, invalid, unsupported, waiting
                     (no answer yet), wrong_key (another key answered at its address), http (reads its device
                     list over plain HTTP). Default: ubus,small,feed,watch,down,setup,auth,stale
    --ap-slow        with --aps: a Check (op=ap_check) is not answered until the second one, so the Add dialog's
                     waiting line and its "hasn't run the command yet" can be seen. With --aps, a device called
                     Archer_A7 looks like an access point (the suggestion line), and an address typed in Add that no
                     device has never answers
                     Add's pre-check (op=ap_probe): a box on the list or a device on the network runs OpenWrt; typed
                     addresses 192.168.1.96 (OpenWrt without the device list over the web), .97 (HTTPS only) and
                     .98 (not OpenWrt) answer like those; any other address has no web page
    --roams          with --aps and --ubus: devices that moved between this router and the access points today
                     (lib/lookout/roaming.lua): a phone that moved a few times, a tablet that keeps switching
                     between two access points with about the same signal, a laptop that moved once; their
                     moves (devices[].roams), signal per access point (roam_sig), Logs lines and the Wi-Fi
                     page's counts (roaming). Without it, one move an hour ago
    --live           with --aps and --ubus: the live join/leave feed (lib/lookout/aplive.lua, nodes[].live): the
                     first access point follows joins and leaves as they happen, the second was set up before the
                     feed and needs the setup command run again (needs_permission), the rest are off; a drop-out
                     line on the first, and an offline device that left Wi-Fi there (left_at, left_why)
    --ap-sibling     a TP-Link box on a cable with no name and no traffic of its own (60:32:b1:70:93:89 at .250, the
                     Add suggestion by its maker; op=ap_probe says OpenWrt) and its second MAC with an address of its
                     own (…:8a at .249). Once the box is added (Pick it), the second MAC goes into it (nodes[].macs,
                     nodes.lua sibling). With --aps the first access point's second MAC (…:00:20) is folded the same way
    --ap-quiet       with --aps and --ubus: two idle devices on the first access point with no neighbour entry here,
                     one named and addressed from its DHCP lease (apfeed.lease_fill), one with neither
    --ap-nearby      with --aps and --ubus: Channels hears the connected access points' own networks (your access
                     points, not neighbours)
    --no-hostapd     this router's Wi-Fi is a vendor driver's: no retries or connected-since for its own devices
                     (caps.wifi_retries not_reported); the access points' devices keep theirs
    --you-on-ap      with --aps and --ubus: the device you are using is on the first access point, so the Wi-Fi
                     page's measurement comes from that access point's reading (op=wifi sta.node, apfeed.heard)
    --no-discovery   finding other lookouts is switched off (option discovery '0'): no list in the document
    --update[=mode]  Settings › Updates and the header's "Update available" (dev/mock_update.py): bare --update
                     is available (the third-newest release in CHANGELOG.md installed); modes: ok (default, up
                     to date), available, error, updated, never (--empty), off, dev, failed, rolledback, stuck
    --vpn[=mode]     the VPN page and per-device VPN routing (dev/mock_vpn.py); implies --device generic. Bare --vpn
                     is up: Home VPN (nl.example.net) up with the TV, the Mac (its own "use normal connection") and
                     the offline desktop on it. Modes: up down (12 min, health vpn_down) stalled 2 (Home VPN and
                     Office) setup (a job mid-way: install running 30 s, then the network restart ...) firewall
                     (needs_firewall) missing (WireGuard gone, health vpn_missing) other (vpn.other) rules (the firewall
                     refused the VPN part: health vpn_rules) noflush (as
                     up, caps.vpn.flush false: open connections may stay on the old path) multiwan (a multi-WAN
                     balancer, no connection: caps.vpn why marks_in_use) outside (as up, plus a tunnel and a WireGuard
                     interface set up outside lookout, the second down) exit (as up, plus a Tailscale exit node) tunnels
                     (no connection; tunnels found and Tailscale exit nodes for the Add dialog) exitnone (no connection,
                     no tunnel, no Tailscale) exitoff (as exit, Tailscale off: the exit node down, why ts_off) exitother
                     (as tunnels, another tool routes devices: no exit node offered). caps.vpn.flush is "proc" otherwise.
                     Without it: generic has no connection (the empty state, WireGuard not installed), airtel is
                     caps.vpn why needs_nftables and every VPN write 400 vpn_unsupported, --ap why ap_mode. A setup ends by
                     its server: quiet.example.net (saved, no handshake), fail-<code>.example.net (that error)
                     While a connection exists, devices[].fwd: the TV's Plex forward (32400), the PS5's ports a
                     game opened by itself (3074, 3478-3479), so the device page and Add devices warn
    --showcase       every feature at once, all of it healthy: the public demo and the product video. A JioRouter on
                     OpenWrt with IoT, guest and camera networks, three access points that share their devices (one runs
                     lookout), joins and leaves as they happen, roaming, a WireGuard VPN and a Tailscale exit node, other
                     lookouts, cloud sync, remote access and lookout 1.0.1 available (1.0.0 installed); no access point
                     down, no crash today
  --empty          a brand-new install: no devices, history, events or insights yet (Channels: no neighbours)
    --perf=tight|pending|gap|restart  Performance: memory nearly full (the ad blocker grew), no reading yet (the first answer), lookout stopped for 10 hours, or restarted twice in the last hour
    --radar=N        Channels: radar hits on 5 GHz this week (default 1; 0: back at the set 160 MHz)
    --radar-min=N    Channels: the last radar hit N minutes ago (default 60; under 30: Restore must wait)
    --read-only-channels  Channels: a router that cannot change channels (no buttons)
    --unread-busy    Channels: no busy reading for the 5 GHz channels in use or any 2.4 GHz channel (after a reboot)
    --queue          a package install whose collector is slow: every write answers 202 { queued }
                     and the page asks op=result&id= for the outcome (dev/mock_spool.py)
    --setup jio|ap|bare|airtel   first run: the dashboard is the setup wizard (www/setup.html) until
                     it is applied; setup code 7kq2m-9xd4w-fpr3t-zh8cn-v6jep2 (dev/mock_setup.py).
                     Without it, /api/setup/* still answers (state complete) for "Run setup again".
  MOCK_INS=fresh|none|year (365 days on USB), MOCK_WIFI=none, MOCK_LT=none work as before.
Writes refuse bad arguments as spool.validate does (dev/mock_spool.py). The answers are held to the
router's by the contract examples (tests/contract/, dev/contract_test.py).
Sign-in works like api.lua: POST op=login {key} or {handoff} sets an HttpOnly cookie, op=logout
clears it, and every POST needs the X-Lookout: 1 header
or a JSON content type. The LuCI hand-off code is
00000000000000000000000000000000 (once per mock start): open /#luci=<that>.
`dev/check-schema.py` imports this file and validates state() in every switch combination."""
import json, random, re, time, math, os, sys, hashlib
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mock_setup, mock_sync, mock_remote, mock_spool, mock_channels, mock_update, mock_vpn, mock_perf
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
HERE = os.path.dirname(os.path.abspath(__file__))
WWW = os.path.join(HERE, '..', 'router', 'www')
KEY = 'devkey'
FX = json.load(open(os.path.join(HERE, 'fixture.json')))
SWITCHES = ['ap-slow', 'ubus', 'no-wifi', 'wired-only', 'no-dns', 'no-flows', 'no-flow-bytes', 'no-adblock', 'adguard', 'adguard-mine', 'adguard-extra', 'adguard-lowmem', 'adguard-interrupted', 'no-adguard', 'no-block', 'no-capture', 'no-geo', 'remote', 'sites', 'health', 'sync', 'empty', 'queue', 'ap', 'read-only-channels', 'unread-busy', 'no-discovery', 'same-id', 'vlans', 'roams', 'feeder', 'live', 'ap-sibling', 'ap-quiet', 'ap-nearby', 'no-hostapd', 'you-on-ap', 'bridge', 'ap-chain', 'ap-http', 'update', 'vpn']
SWITCHES.append('dns-silent')
OPT = {'device': 'airtel'}
def configure(argv):
    """Set the switches (a list like ['--device', 'generic', '--no-dns']); returns the port, if one was given."""
    global CONF, APS
    OPT.clear(); OPT['device'] = 'airtel'; port = None; CONF = None; APS = None; dev_given = False
    if '--showcase' in argv: OPT['showcase'] = True
    it = iter([x for a in argv for x in (SHOWCASE if a == '--showcase' else [a])])
    for a in it:
        if a == '--setup': OPT['setup'] = next(it, 'jio')
        elif a.startswith('--setup='): OPT['setup'] = a.split('=', 1)[1]
        elif a.startswith('--remote='): OPT['remote'] = a.split('=', 1)[1]
        elif a.startswith('--update='): OPT['update'] = a.split('=', 1)[1]
        elif a.startswith('--vpn='): OPT['vpn'] = a.split('=', 1)[1]
        elif a.startswith('--state='): OPT['state'] = a.split('=', 1)[1]
        elif a.startswith('--perf='): OPT['perf'] = a.split('=', 1)[1]
        elif a.startswith('--radar='): OPT['radar'] = int(a.split('=', 1)[1])
        elif a.startswith('--radar-min='): OPT['radar_min'] = int(a.split('=', 1)[1])
        elif a.startswith('--nodes='): OPT['nodes'] = int(a.split('=', 1)[1])
        elif a.startswith('--names='): OPT['names'] = a.split('=', 1)[1]
        elif a.startswith('--confirmed='): OPT['confirmed'] = a.split('=', 1)[1]
        elif a.startswith('--same-id='): OPT['same-id'] = int(a.split('=', 1)[1])
        elif a.startswith('--missing='): OPT['missing'] = int(a.split('=', 1)[1])
        elif a.startswith('--aps='): OPT['aps'] = int(a.split('=', 1)[1])
        elif a == '--ap-states' or a.startswith('--ap-states='):
            OPT['ap_states'] = (a.split('=', 1)[1] if '=' in a else 'ubus,small,feed,watch,down,setup,auth,stale').split(',')
            bad = [x for x in OPT['ap_states'] if x not in AP_ROLES]
            if bad or len(OPT['ap_states']) > 8: raise SystemExit('mock.py: --ap-states takes up to 8 of ' + ','.join(AP_ROLES))
            OPT['aps'] = len(OPT['ap_states']); OPT['ubus'] = True
        elif a == '--device': OPT['device'] = next(it, 'airtel'); dev_given = True
        elif a.startswith('--device='): OPT['device'] = a.split('=', 1)[1]; dev_given = True
        elif a.startswith('--') and a[2:] in SWITCHES: OPT[a[2:]] = True
        elif a.isdigit(): port = int(a)
        else: raise SystemExit(f'mock.py: unknown argument {a}\n' + __doc__)
    if OPT.get('ap-chain'): OPT['feeder'] = True; OPT['aps'] = max(3, int(OPT.get('aps') or 0))
    if OPT.get('feeder'): OPT['ubus'] = True
    FEEDING['paired'] = bool(OPT.get('feeder') and OPT.get('ap')); FEEDING['last'] = None
    if OPT.get('vlans') and not dev_given: OPT['device'] = 'generic'   # the vendor firmware has one LAN
    if OPT.get('vpn') and not dev_given: OPT['device'] = 'generic'     # the vendor firmware has no nftables
    if OPT.get('bridge'): OPT['ap'] = True
    if OPT['device'] not in ('airtel', 'generic'): raise SystemExit('mock.py: --device is airtel or generic')
    if OPT.get('setup', 'jio') not in mock_setup.SCEN: raise SystemExit('mock.py: --setup is ' + '|'.join(mock_setup.SCEN))
    FEATURES['per_device_domains'] = bool(OPT.get('sites'))
    mock_sync.reset(OPT['device'], bool(OPT.get('sync')), FX)
    if OPT.get('update') is True: OPT['update'] = 'available'
    mock_update.reset(OPT.get('update') or ('never' if OPT.get('empty') else 'ok'))
    if OPT.get('remote') is True: OPT['remote'] = 'outside'
    REMOTE[0] = mock_remote.Remote(OPT.get('remote') or 'fresh', vendor=OPT['device'] == 'airtel')   # the Airtel firmware can't add packages
    if OPT.get('vpn') is True: OPT['vpn'] = 'up'
    VPN[0] = mock_vpn.Vpn(OPT.get('vpn'), 'ap_mode' if OPT.get('ap') else 'needs_nftables' if OPT['device'] == 'airtel' else None, bool(OPT.get('empty')))
    SETUP[0] = mock_setup.Setup(OPT.get('setup') or ('airtel' if OPT['device'] == 'airtel' else 'jio'), bool(OPT.get('setup')))
    return port
SHOWCASE = ['--device', 'generic', '--vlans', '--aps=3', '--ubus', '--feeder', '--live', '--roams', '--vpn=exit',
            '--nodes=3', '--sync', '--update=available@1.0.1', '--remote=running']
SETUP = [None]
REMOTE = [None]
VPN = [None]   # dev/mock_vpn.py: connections, the devices on them, setup jobs
FEATURES = {'per_device_domains': False, 'performance': True}
HANDOFF = ['0' * 32]   # the one LuCI hand-off code this mock accepts (once)
HOMEORG = lambda: 'Airtel' if OPT['device'] == 'airtel' else 'Example Fibre'   # who the WAN address belongs to (map: "inside <ISP>")
rnd = random.Random(7)
T0 = time.time()
names, blocked, caps = {}, {}, {}
device_icons = {}
device_types = {}
private_devices, erased_devices = set(), set()
DOMS = {
 '192.168.1.11': [('cache8-del1.steamcontent.com', 420), ('api.steampowered.com', 80), ('gateway.discord.gg', 40), ('www.msftconnecttest.com', 6)],
 '192.168.1.5': [('api.anthropic.com', 210), ('github.com', 90), ('www.google.com', 60), ('gateway.icloud.com', 33)],
 '192.168.1.8': [('www.youtube.com', 140), ('rr4---sn-ci5gup.googlevideo.com', 120), ('www.netflix.com', 30)],
 '192.168.1.12': [('accounts.google.com', 40), ('signaler-pa.clients6.google.com', 30), ('config.extension.grammarly.com', 12)],
 '192.168.1.15': [('ssl.gstatic.com', 30), ('api-pm.stayfreeapps.com', 14), ('i.instagram.com', 60), ('mmg.whatsapp.net', 22)],
 '192.168.1.13': [('i.instagram.com', 120), ('graph.whatsapp.net', 44), ('gateway.icloud.com', 20)],
 '192.168.1.14': [('www.youtube.com', 40), ('connectivitycheck.gstatic.com', 10)],
 '192.168.1.6': [('gateway.icloud.com', 20), ('open.spotify.com', 18)],
 '192.168.1.2': [('a1.tuyain.com', 6)],
 '192.168.20.12': [('a1.tuyain.com', 6)], '192.168.20.33': [('a1.tuyain.com', 9)],
 '192.168.20.31': [('avs-alexa-4-na.amazon.com', 40), ('device-metrics-us.amazon.com', 12)],
 '192.168.20.32': [('api-eu.roborock.com', 8)],
 '192.168.30.101': [('i.instagram.com', 70), ('www.youtube.com', 30)], '192.168.30.102': [('mmg.whatsapp.net', 30), ('gateway.icloud.com', 12)],
 '192.168.40.10': [('p2p.hik-connect.com', 18)],
}
APP = {'steam':'Steam','discord':'Discord','msftconnecttest':'Microsoft','anthropic':'Claude','github':'GitHub','google':'Google','gstatic':'Google','icloud':'iCloud',
       'youtube':'YouTube','googlevideo':'YouTube','netflix':'Netflix','grammarly':'Grammarly','instagram':'Instagram','whatsapp':'WhatsApp','spotify':'Spotify','tuya':'Tuya','amazon':'Amazon'}
def appof(d):
    for k, v in APP.items():
        if k in d: return v
def series(n, step, peak):
    out = {'d': [], 'u': [], 'w': [], 'c': []}
    for i in range(n):
        h = ((time.time() - (n - i) * step) / 3600 + 5.5) % 24
        b = 1.5 + rnd.random() * 3
        if (19 <= h < 23.5 or 6 <= h < 10): b += (20 + rnd.random() * peak) if rnd.random() < .35 else 5 + rnd.random() * 25
        out['d'].append(round(b, 1)); out['u'].append(round(b * .08 + rnd.random() * 3, 1)); out['w'].append(round(b * 1.1, 1)); out['c'].append(int(700 + b * 4 + rnd.random() * 200))
    return out
HIST = {'h1': series(60, 60, 170), 'd1': series(144, 600, 170), 'w1': series(168, 3600, 120), 'm1': series(120, 21600, 90)}
SEC = {'h1': 60, 'd1': 600, 'w1': 3600, 'm1': 21600}
TOT = {k: {'rx_bytes': int(sum(h['d']) * 1e6 / 8 * SEC[k]), 'tx_bytes': int(sum(h['u']) * 1e6 / 8 * SEC[k]), 'wifi_bytes': int(sum(h['w']) * 1e6 / 8 * SEC[k]),
           'span_s': len(h['d']) * SEC[k] if k != 'm1' else 11 * 86400} for k, h in list(HIST.items())}
# what devices announce over mDNS (see mdns_parse in collector.lua)
MDNS = {'192.168.1.8': {'name': 'Living room TV', 'model': '55C6K', 'maker': 'TCL', 'services': ['airplay']},
        '192.168.1.5': {'name': 'Studio MacBook Air', 'model': 'Mac16,12', 'maker': None, 'services': ['airplay', 'companion', 'raop']},
        '192.168.1.12': {'name': 'Bedroom speaker', 'model': 'Google Nest Mini', 'maker': None, 'services': ['cast']},
        '192.168.1.10': {'name': 'Kitchen iPad', 'model': 'iPad13,18', 'maker': None, 'services': ['companion']}}
EVENTS = []
for d in FX['devices']:
    k = d['link']
    EVENTS.append([int(T0 - rnd.randint(600, 8000)), d['mac'], 'join', f"Connected to {k['ssid']} at {k['signal_dbm']} dBm on channel {k['channel']}." if k['type'] == 'wifi' else 'Connected by cable.'])
EVENTS.append([int(T0 - 1500), 'f8:ab:05:93:25:3c', 'warn', 'Heavy download: 196 Mbps.'])
EVENTS.append([int(T0 - 900), '3e:72:1f:cb:19:71', 'warn', 'Weak signal: -76 dBm. Link rate 144 Mbps.'])
EVENTS.append([int(T0 - 5400), 'router', 'crash', 'Router crashed and restarted. Kernel crash in the Wi-Fi driver (rtk_wifi6), function rtw_core_upd_txreq_ts.'])
EVENTS.append([int(T0 - 86400 * 3), 'router', 'ssh', 'SSH was switched off (setting was "Disable"). lookout switched it back on for the LAN.'])
EVENTS.append([int(T0 - 86400 * 2), 'router', 'reboot', 'Router restarted after a power cut or a press of the power button.'])
EVENTS.sort()
FEED = []

# insights rollups (see "insights" in collector.lua). MOCK_INS=fresh pretends lookout was
# installed two hours ago; MOCK_INS=none answers 404 like a brand-new install.
def ins(nd=None, skip=0):
    mode = os.environ.get('MOCK_INS', '')
    r = random.Random(11 + skip); now = time.time(); lt = time.localtime(now)
    nd = nd or (1 if mode == 'fresh' else 33)
    PROF = {'f8:ab:05:93:25:3c': (lambda w, h: (h >= 14 or h <= 2) and r.random() > .2, {'Steam': 4, 'Riot Games': 3, 'YouTube': 1.5, 'Discord': 1, '~bulk': 2}),
            '62:be:31:20:1e:69': (lambda w, h: w < 5 and 10 <= h <= 19 and r.random() > .15 or 21 <= h <= 23 and r.random() > .6, {'GitHub': 3, 'Claude': 3, 'T3 Code': 2, 'Spotify': 1.5, 'Slack': 1.2, 'YouTube': 1}),
            '38:9b:73:a5:4d:ca': (lambda w, h: 19 <= h <= 23 and r.random() > .25 or w >= 5 and 9 <= h <= 12 and r.random() > .5, {'YouTube': 3, 'Netflix': 1.2, 'JioHotstar': 1}),
            '7e:29:99:fd:af:e5': (lambda w, h: (h >= 8 or h <= 1) and r.random() > .45, {'Instagram': 2, 'YouTube': 1, 'WhatsApp': 1, 'Spotify': .8, 'X': .5, '~other': 1}),
            'd6:49:3c:9d:5c:34': (lambda w, h: 21 <= h <= 23 and r.random() > .5, {'YouTube': 1, 'Netflix': .4}),
            'd8:d6:68:99:7f:5c': (lambda w, h: r.random() > .97, {})}
    days, out = {}, []
    for j in range(nd - 1, skip - 1, -1):
        t0 = time.mktime((lt.tm_year, lt.tm_mon, lt.tm_mday - j, 0, 0, 0, 0, 0, -1)); dl = time.localtime(t0); w = (dl.tm_wday)
        last = lt.tm_hour if j == 0 else 23
        firsth = max(0, lt.tm_hour - 2) if mode == 'fresh' else 0
        p, pn, pl, ii, ia = [0] * 24, [0] * 24, [0] * 24, [0] * 24, [0] * 24
        dev = {}
        for h in range(firsth, last + 1):
            ev = 20 <= h <= 22
            n = 120 if h < last or j else max(1, int(lt.tm_min * 2))
            base = 8 + r.random() * 2 + (4 + r.random() * 6 + (14 if j % 5 == 1 else 0) if ev else (3 if h in (19, 23) else 0))
            p[h] = round(base * n, 1); pn[h] = n; pl[h] = int(n * (.006 if ev else 0) * r.random() * 2)
            ii[h] = round((2 + r.random()) * n, 1); ia[h] = n
            for mac, (f, apps) in PROF.items():
                if f(w, h):
                    v = dev.setdefault(mac, {'h': [0] * 24, 's': {}}); v['h'][h] = r.randint(15, 60)
                    for a, wt in apps.items():
                        if r.random() < .5: v['s'][a] = v['s'].get(a, 0) + int(wt * r.randint(200, 900))
        frac = (last + 1) / 24
        geo = geomock(r, dev)
        days[time.strftime('%Y-%m-%d', dl)] = {'p': p, 'pn': pn, 'pl': pl, 'i': ii, 'ia': ia, 'dev': dev, 'geo': geo,
                                              'rx': int((25e9 + r.random() * 30e9) * frac), 'tx': int((2e9 + r.random() * 3e9) * frac)}
    if mode != 'fresh' and not skip:
        for ago, h, m, mins, kind, how in [(25, 8, 25, 31, 'power', 'boot'), (16, 21, 12, 6, 'drop', 'line'), (11, 3, 12, 2, 'restart', 'boot'), (6, 23, 47, 3, 'drop', 'noinet'), (3, 10, 33, 41, 'power', 'boot')]:
            s0 = time.mktime((lt.tm_year, lt.tm_mon, lt.tm_mday - ago, h, m, 0, 0, 0, -1)); out.append([int(s0), int(s0 + mins * 60), kind, how])
    if OPT.get('ap'):   # an access point: no app names (only "in use"), no provider, and a drop is the internet or the main router
        for d in days.values():
            for v in d['dev'].values(): v['s'] = {'~other': sum(v['s'].values())} if v['s'] else {}
            d.pop('geo', None)
        out = [[a, b, k, 'uplink' if how == 'line' else how] for a, b, k, how in out]
    if OPT.get('bridge'):   # a bridge with no way out pings nothing (lookoutd.lua): no ping hours, only power cuts and restarts
        for d in days.values():
            for k in ('p', 'pn', 'pl', 'i', 'ia'): d[k] = [0] * 24
        out = [o for o in out if o[2] != 'drop']
    if skip: return {'days': days, 'out': out}
    nowdev = {m: {'s': {a: v // 40 for a, v in x['s'].items()}} for m, x in list(days[time.strftime('%Y-%m-%d', lt)]['dev'].items())[:4]}
    now_ = geomock(r, nowdev); now_['t'] = int(now)
    now_['top'] = [{'d': 'rr4---sn-ci5gup-qxas.googlevideo.com', 'a': 'YouTube', 's': 900, 'cc': 'IN', 'h': 'rdns', 'ms': 5, 'k': 'DEL', 'o': 'Google'},
                   {'d': 'valve904.steamcontent.com', 'a': 'Steam', 's': 700, 'cc': 'SG', 'h': 'regl', 'ms': 62, 'o': 'Valve'},
                   {'d': 'x.com', 'a': 'X', 's': 300, 'cc': 'IN', 'h': 'hdr', 'ms': 3.8, 'k': 'DEL', 'o': 'Cloudflare'},
                   {'d': 'chatgpt.com', 'a': 'ChatGPT', 's': 250, 'cc': 'IN', 'h': 'hdr', 'ms': 52, 'k': 'HYD', 'o': 'Cloudflare'},
                   {'d': 'api.anthropic.com', 'a': 'Claude', 's': 200, 'cc': 'IN', 'h': 'lat', 'ms': 2.4},
                   {'d': 'auth.grammarly.com', 'a': 'Grammarly', 's': 120, 'cc': 'US', 'h': 'rdns', 'ms': 270, 'k': 'us-east-1', 'o': 'Amazon'},
                   {'d': 'gateway.icloud.com', 'a': 'iCloud', 's': 90, 'cc': '?N', 'h': 'lat', 'ms': 48, 'o': 'Apple'},
                   {'d': 'api.github.com', 'a': 'GitHub', 's': 60, 'cc': 'IN', 'h': 'regl', 'ms': 36, 'o': 'Microsoft'}]
    if OPT.get('ap'): return {'v': 1, 'days': days, 'out': out}
    return {'v': 1, 'days': days, 'out': out, 'now': now_, 'home_org': HOMEORG()}
# where each app's data goes in the mock: [(country, owner, share)]; '~' = owner not in the curated list
GEOAPP = {'YouTube': [('IN', 'Airtel', .55), ('IN', 'Google', .4), ('SG', 'Google', .05)], 'Netflix': [('IN', 'Airtel', .8), ('IN', 'Netflix', .2)],
          'JioHotstar': [('IN', 'Akamai', .7), ('IN', 'Airtel', .3)], 'Steam': [('IN', 'Valve', .3), ('SG', 'Valve', .5), ('US', 'Akamai', .2)],
          'Riot Games': [('SG', 'Riot Games', .7), ('IN', 'Amazon', .3)], 'Discord': [('IN', 'Cloudflare', .5), ('US', 'Google', .5)],
          'GitHub': [('US', 'GitHub', .4), ('US', 'Fastly', .3), ('US', 'Cloudflare', .3)], 'Claude': [('US', 'Google', .7), ('US', 'Cloudflare', .3)], 'T3 Code': [('US', 'Amazon', .6), ('DE', 'Hetzner', .4)],
          'Spotify': [('NL', 'Google', .5), ('IN', 'Fastly', .5)], 'Slack': [('IN', 'Amazon', .5), ('US', 'Amazon', .5)], 'Instagram': [('IN', 'Meta', .6), ('SG', 'Meta', .4)],
          'WhatsApp': [('IN', 'Meta', .5), ('SG', 'Meta', .5)], 'X': [('US', 'X', .5), ('IN', 'Fastly', .3), ('IN', 'Apple', .2)], '~other': [('IN', 'Jio', .3), ('IE', 'Microsoft', .3), ('JP', 'Oracle', .1), ('?N', '~', .1), ('?M', 'Cloudflare', .1), ('?A', '~', .1)],
          '~bulk': [('US', 'Microsoft', .6), ('IN', 'Akamai', .4)]}
def geomock(r, dev):
    g = {'v': 2, 'c': {}, 'o': {}, 'ca': {}, 'dg': {}, 'sr': {}, 'ai': 0}
    for mac, x in dev.items():
        dg = g['dg'].setdefault(mac, {'c': {}, 'o': {}})
        for a, v in x['s'].items():
            for cc, o, sh in GEOAPP.get(a, [('IN', '~', 1)]):
                b = int(v * 2e5 * sh * (.7 + r.random() * .6))
                if o == 'Airtel': o = HOMEORG()
                for d in (g, dg): d['c'][cc] = d['c'].get(cc, 0) + b; d['o'][o] = d['o'].get(o, 0) + b
                src = 'hdr' if o in ('Cloudflare', 'Fastly') else 'rdns' if o in ('Google', 'Meta') and cc != 'IN' else 'wait' if cc[0] == '?' else 'regl' if cc != 'IN' else 'lat'
                g['sr'][src] = g['sr'].get(src, 0) + b
                if o == HOMEORG() and cc == 'IN': g['ai'] += b; dg['ai'] = dg.get('ai', 0) + b
                ca = g['ca'].setdefault(cc, {}); ca[a] = ca.get(a, 0) + b
    return g
# Wi-Fi coverage: the phone "walks" between rooms; MOCK_WIFI=none pretends the page is opened remotely
WIFI = {'rooms': [{'n': 'Living room', 'r': {'5': {'sig': -41, 'link': 1201, 'rt': 2.1, 'dev': '7e:29:99:fd:af:e5', 't': 0}, '2.4': {'sig': -35, 'dev': '7e:29:99:fd:af:e5', 't': 0}}},
                  {'n': 'Bedroom', 'r': {'5': {'sig': -63, 'link': 720, 'rt': 4.0, 'dev': '7e:29:99:fd:af:e5', 't': 0}}},
                  {'n': "Roommate's room", 'r': {'5': {'sig': -74, 'link': 156, 'rt': 14.2, 'dev': '7e:29:99:fd:af:e5', 't': 0}, '2.4': {'sig': -64, 'dev': '7e:29:99:fd:af:e5', 't': 0}}},
                  {'n': 'Balcony', 'r': {}}]}
WTX = [1000, 40]
PQ = {}
LT = {}
def wifi(op, body):
    if op == 'wifi_save':
        n = str(body.get('room', ''))[:32]; r = next((x for x in WIFI['rooms'] if x['n'] == n), None)
        if not r: r = {'n': n, 'r': {}}; WIFI['rooms'].append(r)
        if not body.get('only'): r['r'][str(body.get('band'))] = {'sig': round(body['sig']), 'link': body.get('link'), 'rt': body.get('rt'), 'dev': body.get('dev'), 't': int(time.time()), **({'node': body['node']} if body.get('node') else {})}
        return WIFI
    if op == 'wifi_del':
        WIFI['rooms'] = [x for x in WIFI['rooms'] if x['n'] != body.get('room')]; return WIFI
    if os.environ.get('MOCK_WIFI') == 'none': return {'rooms': WIFI['rooms']}
    WTX[0] += random.randint(40, 120); WTX[1] += random.randint(0, 9)
    sta = {'sig': random.randint(-73, -68), 'band': '5', 'ssid': 'wifi-6-5G', 'link': random.choice([292, 324, 360]), 'txp': WTX[0], 'txr': WTX[1], 'idle': 20}
    x = next((x for x in (APS or []) if x.get('seed') == 0 and x.get('ubus') == 'ok'), None) if OPT.get('you-on-ap') else None
    if x:   # api.lua wifi: not on this router's radios, so the access point's last reading of it (apfeed.heard)
        q = int(time.time() - x['polled']) % 10; sta.update(sig=-61, band='5', ssid='Home', link=576, node=x['id'], age=q)
    return {'rooms': WIFI['rooms'], 'ip': '192.168.1.15', 'mac': '7e:29:99:fd:af:e5', 'sta': sta}
GENERIC_WIRED = {'00:11:32:a7:41:0e': ('lan2', 1000, 4e6), 'b4:0a:d8:5e:19:62': ('lan3', 1000, 2.2e7)}
def device_profile(s):
    """--device generic: the same homes, as a stock OpenWrt router reports them."""
    if OPT['device'] != 'generic': return
    c = s['caps']; c['profile'] = 'generic'; c['vendor'] = []
    c['wifi'] = {'ok': True, 'src': 'hostapd+iw'}; c['wired_hosts'] = {'ok': True, 'src': 'neigh+fdb'}
    c['host_rates'] = {'ok': True, 'src': 'station,port', 'wired': 'port'}
    c['flow_bytes'] = {'ok': True, 'coverage_pct': 97, 'measured': int(time.time() - 120), 'offload': {'software': True, 'hardware': False, 'wed': False}}
    c['block'] = {'ok': True, 'src': 'nft'}; c['capture'] = {'ok': False, 'why': 'tcpdump_missing'}; c['sync'] = {'ok': False, 'why': 'not_configured'}
    s['router'].update({'model': 'JioRouter AX6000 (JIDU6101)', 'soc': 'MediaTek MT7986A', 'firmware': 'OpenWrt 25.12.6', 'kernel': '6.12.31', 'hostname': 'OpenWrt', 'temp_c': 48.5})
    s['router']['storage'] = [{'role': 'data', 'path': '/srv/lookout', 'tier': 'flash', 'mode': 'flash', 'total_bytes': 146800640, 'free_bytes': 120000000},
                              {'role': 'run', 'path': '/tmp/lookout', 'tier': 'ram', 'total_bytes': 260046848, 'free_bytes': 255000000}]
    s['wan'].update({'ifname': 'pppoe-wan', 'phys_ifname': 'wan', 'isp': 'Example Fibre', 'ip6': '2001:db8::7', 'prefix6': '2001:db8:1200::/56', 'home_cc': 'IN'})
    s['router'].setdefault('self', {})['write_budget_bytes'] = 25 * 1048576
    s['lan']['segments'] = [{'id': 'lan', 'ifname': 'br-lan', 'role': 'lan', 'ip4': '192.168.1.1', 'cidr4': '192.168.1.0/24', 'prefixes6': ['2001:db8:1200::/64'], 'listed': True},
                            {'id': 'guest', 'ifname': 'br-guest', 'role': 'guest', 'ip4': '192.168.5.1', 'cidr4': '192.168.5.0/24', 'prefixes6': [], 'listed': True}]
    for i, r in enumerate(s['radios']):
        r['phy'] = f'phy{i}'; r['noise_dbm'] = -92
        for j, b in enumerate(r['bss']): b['ifname'] = f'phy{i}-ap{j}'; b['ssid'] = 'Home'
    s['radios'][0]['bss'].append({'ifname': 'phy0-ap1', 'ssid': 'Home-guest', 'bssid': None, 'segment': 'guest', 'hidden': False, 'stations': 0})
    for d in s['devices']:
        k = d['link']
        if k['type'] == 'wifi': k['ssid'] = 'Home'; k['ifname'] = 'phy%s-ap0' % k['radio'][-1]
        elif d['mac'] in GENERIC_WIRED: k['port'], k['speed_mbps'], _ = GENERIC_WIRED[d['mac']]; d['rate_src'] = 'port'
    s['vendor'] = {}
# --vlans: the networks a router serves besides its main LAN (VLANs on br-lan), and the devices on
# them: most sit behind access points and a switch on lan1, so the router sees them on that port
# with others (no rate of their own: the connection counters give one). One has only IPv6 addresses.
VLANS = [{'id': 'iot', 'ifname': 'br-lan.20', 'role': 'iot', 'ip4': '192.168.20.1', 'cidr4': '192.168.20.0/24', 'prefixes6': ['2001:db8:1220::/64']},
         {'id': 'guest', 'ifname': 'br-lan.30', 'role': 'guest', 'ip4': '192.168.30.1', 'cidr4': '192.168.30.0/24', 'prefixes6': []},
         {'id': 'cameras', 'ifname': 'br-lan.40', 'role': 'other', 'ip4': '192.168.40.1', 'cidr4': '192.168.40.0/24', 'prefixes6': []},
         {'id': 'work', 'ifname': 'br-lan.50', 'role': 'other', 'ip4': '192.168.50.1', 'cidr4': '192.168.50.0/24', 'prefixes6': []}]   # nothing on it now
for _g in VLANS: _g['listed'] = True   # a router on stock firmware lists the devices on each
# mac, segment, IPv4 (None: IPv6 only), host, port
VLAN_DEVS = [('44:65:0d:2a:71:c3', 'iot', '192.168.20.31', 'Echo-Dot', 'lan1'), ('50:ec:50:3b:8e:14', 'iot', '192.168.20.32', 'roborock-vacuum-s7', 'lan1'),
             ('d4:a6:51:02:c9:7e', 'iot', '192.168.20.33', 'tuya-plug-desk', 'lan1'), ('00:55:da:61:4f:20', 'iot', None, None, 'lan1'),
             ('a8:34:6a:5e:90:12', 'guest', '192.168.30.101', 'Galaxy-S24', 'lan1'), ('8a:1f:4e:c2:07:9b', 'guest', '192.168.30.102', 'iPhone', 'lan1'),
             ('24:0f:9b:10:aa:01', 'cameras', '192.168.40.10', 'NVR', 'lan3'), ('bc:32:5f:44:0a:21', 'cameras', '192.168.40.21', 'cam-garage', 'lan1'),
             ('bc:32:5f:44:0a:22', 'cameras', '192.168.40.22', 'cam-door', 'lan1')]
VLAN_V6 = {'00:55:da:61:4f:20': ['2001:db8:1220::5a1c', 'fe80::255:daff:fe61:4f20']}
def vlans(s):
    """--vlans: VLAN networks and their devices (after device_profile, before the rates are made up)."""
    if not OPT.get('vlans') or OPT['device'] != 'generic' or OPT.get('ap'): return
    s['lan']['segments'] = [g for g in s['lan']['segments'] if g['id'] == 'lan'] + [dict(g) for g in VLANS]
    if not OPT.get('no-capture'): s['caps']['capture'] = {'ok': True, 'src': 'tcpdump'}   # tcpdump installed: capture on every network
    for r in s['radios']:
        for b in r['bss']:
            if b['ssid'] == 'Home-guest': b['segment'] = 'guest'
    two = next((r for r in s['radios'] if r['band'] == '2.4'), None)
    if two: two['bss'].append({'ifname': 'phy1-ap1', 'ssid': 'Home-IoT', 'bssid': None, 'segment': 'iot', 'hidden': False, 'stations': 1})
    for d in s['devices']:   # the smart plug is on the IoT Wi-Fi name
        if d['mac'] == 'd8:d6:68:99:7f:5c':
            d['ip4'], d['segment'] = '192.168.20.12', 'iot'; d['link'].update(ssid='Home-IoT', ifname='phy1-ap1')
    for mac, seg, ip, host, port in VLAN_DEVS:
        s['devices'].append({'mac': mac, 'ip4': ip, 'ip6': VLAN_V6.get(mac, []), 'host': host, 'name': None, 'segment': seg, 'first_seen': int(T0 - 86400 * 4),
                             'blocked': False, 'link': {'type': 'wired', 'port': port}, 'down_bps': None, 'up_bps': None, 'rate_src': 'flows',
                             'dns': {'apps': [], 'blocked_today': None}, 'flows': [], 'mdns': None})
def vlans_offline(s):
    if not OPT.get('vlans') or OPT['device'] != 'generic' or OPT.get('ap'): return
    for o in s['offline']: o['segment'] = 'guest' if o['mac'] == '60:32:b1:18:25:30' else 'lan'
    for o in s['offline']:
        if o['segment'] == 'guest': o['ip4'] = '192.168.30.103'
AP_OFF = ('flows', 'flow_bytes', 'dns', 'dns_blocked', 'adblock', 'block', 'geo', 'vpn')
def ap_mode(s):
    """--ap: the document an access point writes (docs/schema.md "Access point"). Called last in state()."""
    if not OPT.get('ap'): return
    generic = OPT['device'] == 'generic'
    s['setup'] = dict(s.get('setup') or {}, topology='ap')
    for k in AP_OFF: s['caps'][k] = {'ok': False, 'why': 'ap_mode'}
    w = s['wan']
    for k in ('ifname', 'l3_ifname', 'phys_ifname', 'proto', 'up', 'since', 'ip4', 'ip6', 'prefix6', 'peer', 'kind', 'gateway', 'isp', 'home_cc'): w.pop(k, None)
    w['latency_ms'] = dict(w.get('latency_ms') or {}, isp=0.6)
    # stock OpenWrt finds the uplink port in the bridge's table; the vendor firmware has none to read
    s['uplink'] = {'ifname': 'lan4' if generic else None, 'counted': 'port' if generic else 'wifi', 'bridge': 'br-lan' if generic else 'br0',
                   'ip4': '192.168.1.2', 'gateway_ip4': '192.168.1.1', 'gateway_mac': '02:00:5e:20:00:fe', 'latency_ms': 0.6}
    if OPT.get('bridge'):
        # a modem passing the line through: counted where the line enters, no pings out, the
        # router behind it not named (it has no address on this LAN unless the owner gives one)
        s['uplink'] = {'ifname': 'wan' if generic else 'nas0_100', 'counted': 'port', 'kind': 'bridge', 'bridge': 'br-lan' if generic else 'br0',
                       'ip4': '192.168.1.1'}
        w['latency_ms'] = {'cloudflare': None, 'google': None, 'isp': None}
        if not generic: w['isp'] = 'Airtel Fiber'   # the profile still names the provider (normalize.lua wan.isp)
    for g in s['lan']['segments']:
        if g['id'] == 'lan': g['ip4'] = '192.168.1.2'
        g.pop('listed', None)   # an access point lists only what it sees itself
    s['lan']['segments'] = [g for g in s['lan']['segments'] if g['id'] == 'lan']
    s['router']['conntrack'] = None
    keep = []
    for d in s['devices']:
        k = d['link']
        d['dns'] = {'apps': [], 'blocked_today': 0}; d['flows'] = []; d.pop('app_bytes', None)
        d['using'] = {'apps': [], 'sites': [], 'ips': None, 'p2p': None, 'cast': None, 'castto': None}
        d['blocked'] = False
        if k['type'] == 'wifi': keep.append(d); continue
        # not on this box's Wi-Fi: behind the uplink port (connected to the main router) where the
        # port is known, otherwise just "somewhere on the network"
        if generic and k.get('port') in ('lan1', 'lan2'): keep.append(d); continue
        d['link'] = {'type': 'wired', 'port': 'lan4', 'via': 'uplink'} if generic else {'type': 'unknown'}
        d['rate_src'] = None; d['down_bps'] = d['up_bps'] = None; d.pop('spark_down_mbps', None); d.pop('act', None)
        keep.append(d)
    s['devices'] = keep
    # one Wi-Fi device whose address the access point has not found yet (its ping sweep asks for it)
    nip = [d for d in keep if d['link']['type'] == 'wifi' and not d.get('me')]
    if nip: nip[-1]['ip4'] = None
    tot = sum(d.get('down_bps') or 0 for d in s['devices'])
    w['down_bps'] = int(tot * 1.02) or w['down_bps']; w['up_bps'] = int(w['down_bps'] * .05)
    w['spark_down_mbps'] = [round(w['down_bps'] / 1e6 * (0.9 + rnd.random() * .2), 1) for _ in range(60)]
    s['dns'] = {'source': None, 'logging': False, 'today': {'queries': None, 'cached': None, 'forwarded': None, 'failed': None, 'blocked': None}, 'apps': []}
    s['feed'] = []; s.pop('adblock', None); s.pop('app_bytes', None)
    s['events'] = [e for e in s.get('events', []) if e[2] not in ('ssh', 'dns')]
# the other lookouts of --nodes: (name, model, port, path, seconds since it last answered)
NODES = [('attic', 'GL.iNet GL-MT6000', 8080, '/', 40), ('garden-office', 'TP-Link Archer C7 v5', 8080, '/', 95),
         ('basement', 'Xiaomi AX3000T', 8080, '/', 3 * 3600 + 400),
         ('living-room-wall-mounted-access-point-second-floor-east-wing-01', None, 8081, '/lookout/', 12)]
LONG = ['cellar-ap', 'garden-office-annex1', 'living-room-wall-mounted-access-point-second-floor-east-wing-01']   # 9, 20 and 63 characters
CONF = None   # id -> address the owner confirmed (op=peer_confirm)
MISS = {}     # id -> the row of a confirmed box no longer found (--missing=N)
GONE = [('garage', 'router', 8080, '/', 3 * 86400), ('old-attic-ap', 'ap', 8080, '/', 9 * 86400), ('shed', 'ap', 8081, '/lookout/', 20 * 86400)]
addr = lambda p: p['url'].split('/')[2].split(':')[0]
def found(t, s=None):
    """Every other lookout that answered (--nodes=N, --names=, --same-id): more than the list holds when N > 17."""
    want = max(0, int(OPT.get('nodes') or 1) - 1); ap = OPT.get('ap'); out = []; names = OPT.get('names')
    if s and want and names == 'dup': s['router']['hostname'] = 'OpenWrt'
    if s and want and names == 'long': s['router']['hostname'] = 'upstairs-hallway-ceiling-mounted-access-point-north-wing-main-0'
    if ap and want:   # an access point asks its main router first
        out.append({'id': '5d0c1f7a9b3e4f60', 'name': 'OpenWrt', 'model': 'Linksys E8450', 'mode': 'router',
                    'url': 'http://192.168.1.1:8080/', 'last_seen': t - 20, 'found': 'gateway'})
    for i in range(want - len(out)):
        name, model, port, path, gone = NODES[i] if i < len(NODES) else ('ap-%d' % (i + 1), 'OpenWrt One', 8080, '/', 30 + i)
        if names == 'dup': name = 'OpenWrt'
        if names == 'long': name = LONG[i % len(LONG)]
        p = {'id': '%016x' % (0xa11ce0000000 + i), 'name': name, 'mode': 'ap', 'url': 'http://192.168.1.%d:%d%s' % (i + 3, port, path), 'last_seen': t - gone, 'found': 'lan'}
        if model: p['model'] = model
        out.append(p)
    same = OPT.get('same-id')
    if out and same:   # another address answering with the first (or Nth) one's id
        k = min(len(out), same if same is not True else 1) - 1
        out.append(dict(out[k], url='http://192.168.1.66:8080/', found='lan', last_seen=t - 15))
    return out
def seed_conf(out):
    """The owner's confirmations (<data>/peers.json on a router), seeded once from --confirmed and --missing."""
    global CONF
    if CONF is not None: return
    CONF = {}; how = OPT.get('confirmed', 'mix'); MISS.clear(); t = int(time.time())
    for i, p in enumerate(out):
        if p['url'] != 'http://192.168.1.66:8080/' and (how == 'all' or (how == 'mix' and i % 2 == 0)): CONF[p['id']] = addr(p)
    for i in range(int(OPT.get('missing') or 0)):
        name, mode, port, path, ago = GONE[i] if i < len(GONE) else ('box-%d' % (i + 1), 'ap', 8080, '/', 86400 + i)
        p = {'id': '%016x' % (0xdead0000000 + i), 'name': name, 'mode': mode, 'url': 'http://192.168.1.%d:%d%s' % (200 + i, port, path), 'last_seen': t - ago}
        MISS[p['id']] = p; CONF[p['id']] = addr(p)
def confirm(a):
    """op=peer_confirm (actions.lua H.peer_confirm): only an entry listed or turned away now ('gone'); one address an id,
    moved only when replace names the old one ('moved'); removing needs the address it is confirmed at."""
    global CONF
    o = a['addr'].split('.')
    if not (o[0] == '10' or (o[0] == '172' and 16 <= int(o[1]) < 32) or (o[0] == '192' and o[1] == '168')): return 400, {'error': 'addr'}
    now = found(int(time.time())); seed_conf(now)
    if a['on']:
        if not a.get('url'): return 400, {'error': 'url'}
        if not any(p['id'] == a['id'] and addr(p) == a['addr'] and p['url'] == a['url'] for p in now): return 400, {'error': 'gone'}
        old = CONF.get(a['id'])
        if old and old != a['addr'] and a.get('replace') != old: return 400, {'error': 'moved'}
        if a['id'] not in CONF and len(CONF) >= 32: return 400, {'error': 'full'}
        CONF[a['id']] = a['addr']
    elif CONF.get(a['id']) == a['addr']: CONF.pop(a['id']); MISS.pop(a['id'], None)
    # on a router the collector makes the change at the end of its cycle (queued); the mock makes it now
    return 200, {'ok': True, 'id': a['id'], 'addr': a['addr'], 'confirmed': a['on'], 'queued': True}
def lookouts(s):
    """--nodes=N, --names=, --same-id, --no-discovery: the other lookouts found on the LAN (docs/schema.md "Other lookouts").
    Called last in state(). Kept and sorted like lib/lookout/peers.lua: at most 16, the main router and the confirmed ones
    first to a place; listed with the main router first, the ones not answering last."""
    global CONF
    if OPT.get('no-discovery'): return
    t = s['ts']; out = found(t, s)
    seed_conf(out)
    conf = lambda p: CONF.get(p['id']) == addr(p)
    order = sorted(range(len(out)), key=lambda i: (out[i]['found'] != 'gateway', not conf(out[i]), i))
    kept = [out[i] for i in sorted(order[:16])]; away = [out[i] for i in order[16:]]
    q = lambda p: t - p['last_seen'] > 600
    for p in kept + away:
        if p in kept and sum(1 for x in kept if x['id'] == p['id']) > 1: p['same_id'] = True
        if conf(p): p['confirmed'] = True
        elif CONF.get(p['id']): p['confirmed_addr'] = CONF[p['id']]
    s['lookouts'] = sorted(kept, key=lambda p: (p['found'] != 'gateway', q(p), p['name'], p['url']))
    if away:
        s['lookouts_more'] = len(away)
        s['lookouts_unlisted'] = [{k: v for k, v in p.items() if k not in ('found', 'same_id', 'confirmed')}
                                  for p in sorted(away, key=lambda p: (-p['last_seen'], p['url']))[:8]]
    miss = [dict(p) for i, p in MISS.items() if CONF.get(i) == addr(p)]
    if miss: s['lookouts_missing'] = sorted(miss, key=lambda p: (p['name'], p['url']))
# --aps=N: the access points the owner named (<base>/lookout.conf `config ap`; lib/lookout/nodes.lua):
# (name, MAC, address, latency in ms). The last of 2 and more stopped answering 25 minutes ago.
AP_SEED = [('Upstairs', '02:5a:11:3c:00:21', '192.168.1.230', 1.8), ('Garage', '02:5a:11:3c:00:22', '192.168.1.231', 3.4),
           ('Garden office', '02:5a:11:3c:00:23', '192.168.1.232', 6.1), ('Loft', '02:5a:11:3c:00:24', '192.168.1.233', 2.6),
           ('Hallway', '02:5a:11:3c:00:25', '192.168.1.234', 1.6), ('Shed', '02:5a:11:3c:00:26', '192.168.1.235', 4.2)]
UBUS_ROLE = ['ok', 'ok', 'auth', 'https_only']
# --ap-states: (poll state, via lookout, specs, ping only, never answers yet)
AP_ROLES = {'ubus': ('ok', False, 'big'), 'small': ('ok', False, 'small'), 'feed': ('ok', True, 'nand'), 'watch': (None, False, None),
            'down': ('down', False, None), 'setup': ('setup', False, None), 'auth': ('auth', False, None), 'stale': ('stale', False, 'big'),
            'https_only': ('https_only', False, None), 'moved': ('moved', False, None), 'old': ('old', True, None), 'invalid': ('invalid', False, None),
            'unsupported': ('unsupported', False, None), 'waiting': (None, False, None), 'wrong_key': ('wrong_key', False, None),
            'http': ('ok', False, 'big')}
# free and total writable storage in KB (what lookout needs: about 2 MB): a box with 32 MB of flash, an 8 MB one like the
# Archer C6 v2 (144 KB free of 384 KB), one with NAND
AP_FLASH = {'big': (12288, 14848), 'small': (144, 384), 'nand': (221184, 245760)}
AP_SMALL_MODEL = 'TP-Link Archer C6 v2'
LOOKALIKE = {'mac': '9a:31:c2:5e:60:01', 'host': 'Archer_A7', 'ip4': '192.168.1.240'}   # --aps: a TP-Link box not on the list yet   # --ubus: what each one's poll says, by its place (the last of 2 and more: down)
APS = None   # [{id, name, mac, address, ip4, added, down}] in the order added
def seed_aps():
    global APS
    if APS is not None: return
    APS = []; n = min(8, int(OPT.get('aps') or 0))
    for i in range(n):
        name, m, ip, ms = AP_SEED[i] if i < len(AP_SEED) else ('Access point %d' % (i + 1), '02:5a:11:3c:00:%02x' % (0x21 + i), '192.168.1.%d' % (230 + i), 2.0 + i)
        down = n >= 2 and i == n - 1 and not OPT.get('showcase')
        role = ('down' if down else 'ok' if OPT.get('showcase') else UBUS_ROLE[i] if i < len(UBUS_ROLE) else None) if OPT.get('ubus') and not OPT.get('ap') else None
        via = None; flash = 'big' if i == 0 else None
        if OPT.get('feeder') and not OPT.get('ap') and not down and i in (1, 4):   # --feeder: lookout runs on these two
            via = 'lookout'; role = 'ok' if i == 1 else 'old'; flash = 'nand' if i == 1 else None
        if OPT.get('ap-chain') and not OPT.get('ap') and i == 2:   # --ap-chain: the third runs lookout too, plugged into the second
            via = 'lookout'; role = 'ok'; flash = 'nand'; down = False
        wait = False
        if OPT.get('ap_states'):
            k = OPT['ap_states'][i]; role, lk, flash = AP_ROLES[k]; via = 'lookout' if lk else None
            down = k == 'down'; wait = k == 'waiting'
        http = OPT.get('ap-http') or (OPT.get('ap_states') and OPT['ap_states'][i] == 'http')
        APS.append({'id': '%08x' % (0x5ea1ab00 + i), 'name': name, 'mac': m, 'address': None, 'ip4': ip, 'ms': ms,
                    'added': T0 - 86400, 'down': down, 'ubus': role, 'setup': role is not None, 'seed': i, 'polled': T0 - 4, 'via': via,
                    'flash': flash, 'wait': wait, 'transport': 'http' if http else 'ssh'})
def ap_private(ip):
    o = [int(x) for x in ip.split('.')]
    return o[0] == 10 or (o[0] == 172 and 16 <= o[1] < 32) or (o[0] == 192 and o[1] == 168)
AP_PROBE = {'192.168.1.96': 'luci', '192.168.1.97': 'https', '192.168.1.98': 'other'}   # Add's pre-check, by typed address
def ap_write(op, a):
    """op=ap_add, ap_rename, ap_remove (actions.lua H.ap_add and on): the same refusals, kept in memory."""
    seed_aps()
    if op == 'ap_probe':   # actions.lua H.ap_probe: what the box at that address runs (a second or two on a router)
        ip = a['addr']
        if OPT.get('ap'): return 400, {'error': 'ap_mode'}
        if not ap_private(ip) or ip in ('192.168.1.0', '192.168.1.255'): return 400, {'error': 'addr'}
        if ip == '192.168.1.1': return 400, {'error': 'self'}
        time.sleep(0.6)
        if OPT.get('ap-sibling') and ip == SIBLING[1][1]: return 200, {'ok': True, 'runs': 'none'}   # a box's WAN port: its firewall answers nothing
        known = [d.get('ip4') for d in FX['devices']] + [LOOKALIKE['ip4']] + [x['ip4'] for x in APS if not x.get('dead')] + ([SIBLING[0][1]] if OPT.get('ap-sibling') else [])
        return 200, {'ok': True, 'runs': AP_PROBE.get(ip) or ('openwrt' if ip in known else 'none')}
    if op == 'ap_add':
        if not a.get('mac') and not a.get('addr'): return 400, {'error': 'need'}
        m = a.get('mac')
        if m and (m == '00:00:00:00:00:00' or int(m[:2], 16) % 2): return 400, {'error': 'mac'}
        ip = a.get('addr')
        bad = ip and (not ap_private(ip) or ip in ('192.168.1.0', '192.168.1.255') or ip == ('192.168.1.2' if OPT.get('ap') else '192.168.1.1'))
        if bad and m: ip = None   # the page sends a device's address with its MAC: a bad one is left out
        elif bad: return 400, {'error': 'self' if ip == ('192.168.1.2' if OPT.get('ap') else '192.168.1.1') else 'addr'}
        known = FX['devices'] + [{'mac': o['mac'], 'ip4': o['ip4']} for o in OFFLINE] + [LOOKALIKE] + ([{'mac': m, 'ip4': i} for m, i in SIBLING] if OPT.get('ap-sibling') else [])
        # by address: the MAC the neighbour table holds there is latched (nodes.arp_mac)
        m = m or next((d['mac'] for d in known if ip and d.get('ip4') == ip), None)
        if m and blocked.get(m): return 400, {'error': 'blocked'}
        for x in APS:
            if (m and x['mac'] == m) or (ip and (x['address'] or x['ip4']) == ip and not (m and x['mac'])): return 400, {'error': 'exists'}
        if len(APS) >= 8: return 400, {'error': 'full'}
        dev = next((d for d in known if m and d['mac'] == m), None)
        i = '%08x' % random.getrandbits(32)
        small = (m == LOOKALIKE['mac']) or 'archer' in a['name'].lower()
        APS.append({'id': i, 'name': a['name'], 'mac': m, 'address': ip, 'ip4': (dev or {}).get('ip4') or ip,
                    'ms': 2.4, 'added': time.time(), 'down': False, 'dead': not dev and not m and ip not in AP_PROBE, 'flash': 'small' if small else 'big',
                    'model': AP_SMALL_MODEL if small else None})
        return 200, {'ok': True, 'id': i, 'name': a['name']}
    if op == 'ap_addr':   # (the address is checked before the access point is looked up, as nodes.lan_ok does)
        ip = a['addr']
        if not ap_private(ip) or ip in ('192.168.1.0', '192.168.1.255'): return 400, {'error': 'addr'}
    x = next((x for x in APS if x['id'] == a['id']), None)
    if op in ('ap_setup', 'ap_check', 'ap_unlink', 'ap_pair') and OPT.get('ap'): return 400, {'error': 'ap_mode'}
    if op == 'ap_check' and not (x and (x.get('setup') or x.get('ubus'))): return 400, {'error': 'setup'}   # no password file yet
    if not x: return 400, {'error': 'gone'}
    if op == 'ap_rename': x['name'] = a['name']; return 200, {'ok': True, 'id': x['id'], 'name': x['name']}
    if op == 'ap_addr':   # actions.lua H.ap_addr
        ip = a['addr']
        if ip == ('192.168.1.2' if OPT.get('ap') else '192.168.1.1'): return 400, {'error': 'self'}
        if any(o is not x and (o['address'] or o['ip4']) == ip for o in APS): return 400, {'error': 'exists'}
        x['address'] = x['ip4'] = ip
        if x.get('ubus') == 'moved': x['ubus'] = 'ok'; x['checked'] = int(time.time()) + 1
        return 200, {'ok': True, 'id': x['id'], 'addr': ip}
    if op == 'ap_setup':   # command-job.lua: over SSH (aplink.lua) a key and a one-time secret; --ap-http: the hash (about a second)
        if not x['mac']: return 400, {'error': 'mac'}
        if not OPT.get('ap-http'):
            time.sleep(0.3); x['setup'] = True; x['next_transport'] = 'ssh'
            r = {'ok': True, 'id': x['id'], 'command': AP_SSH_SETUP.replace('SECRET', hashlib.md5(('%s-%d' % (x['id'], x.get('renew', 0))).encode()).hexdigest()), 'transport': 'ssh'}
            if a.get('renew') is True: x['renew'] = x.get('renew', 0) + 1; r['renewed'] = True
            return 200, r
        time.sleep(0.8); x['setup'] = True
        return 200, {'ok': True, 'id': x['id'], 'user': 'lookout', 'command': setup_command(x['id']), 'transport': 'http'}
    if op == 'ap_pair':   # actions.lua H.ap_pair: the token is kept (renew: a new one), the command carries its hash
        if not x['mac']: return 400, {'error': 'mac'}
        if x.get('specs') and x['specs'][1] < 2048: return 400, {'error': 'cannot_host'}   # its last known specs (aps.can_host)
        if a.get('renew') is True: x['renew'] = x.get('renew', 0) + 1
        x['setup'] = True; code = hashlib.sha256(('mock-token-%s-%d' % (x['id'], x.get('renew', 0))).encode()).hexdigest()
        r = {'ok': True, 'id': x['id'], 'code': code, 'command': FEED_SETUP.replace('CODE', code)}
        if a.get('renew') is True: r['renewed'] = True
        return 200, r
    if op == 'ap_check':   # the next poll answers in about two seconds; via switches the way it shares (one node, no device twice)
        via = a.get('via') or x.get('via') or 'ubus'
        if OPT.get('ap-slow') and not x.get('slowed'):   # --ap-slow: the first check is not answered (the command not run yet)
            x['slowed'] = True; x['setup'] = True; x['wait'] = False
            if not x.get('ubus'): x['ubus'] = 'setup'
            return 200, {'ok': True, 'id': x['id'], 'asked': int(time.time())}
        if (via == 'lookout') != (x.get('via') == 'lookout'): x['ubus'] = None
        x['via'] = 'lookout' if via == 'lookout' else None
        x['wait'] = False
        x['ubus'] = 'ok' if x.get('ubus') in (None, 'down', 'old', 'setup', 'stale', 'wrong_key') else x['ubus']; x['polled'] = time.time() + 1.5; x['checked'] = int(time.time()) + 1; x['down'] = False
        if x.get('next_transport'): x['transport'] = x.pop('next_transport')
        return 200, {'ok': True, 'id': x['id'], 'asked': int(time.time())}
    removal = FEED_REMOVAL if x.get('via') == 'lookout' else AP_SSH_REMOVAL if x.get('transport') == 'ssh' else AP_REMOVAL
    if op == 'ap_unlink':
        x['ubus'] = None; x['setup'] = False; x['via'] = None
        return 200, {'ok': True, 'id': x['id'], 'removal': removal}
    signin = bool(x.get('ubus') or x.get('setup'))
    APS.remove(x); out = {'ok': True, 'id': x['id'], 'removed': True}
    if signin: out['removal'] = removal
    return 200, out
# aps.lua setup_command and removal_command as the router prints them, with a made-up hash
AP_SETUP = 'sh -e <<\'EOF\'\n[ -f /etc/config/rpcd ] && [ -x /sbin/rpcd ] || { echo \'lookout: this is not an OpenWrt access point with rpcd; nothing was changed\' >&2; exit 1; }\nmkdir -p /usr/share/rpcd/acl.d\ncat > /usr/share/rpcd/acl.d/lookout-read.json <<\'ACL\'\n{ "lookout-read": {\n  "description": "Station lists for the main router\\u0027s dashboard",\n  "read": { "ubus": {\n    "hostapd.*": [ "get_clients", "get_status", ":subscribe" ],\n    "iwinfo": [ "devices", "info", "assoclist" ],\n    "system": [ "board", "info" ]\n} } } }\nACL\nuci -q delete rpcd.lookout || :\nuci set rpcd.lookout=login\nuci set rpcd.lookout.username=\'lookout\'\nuci set rpcd.lookout.password=\'HASH\'\nuci add_list rpcd.lookout.read=\'lookout-read\'\nuci commit rpcd\n[ ! -s /etc/sysupgrade.conf ] || [ -z "$(tail -c 1 /etc/sysupgrade.conf)" ] || echo >> /etc/sysupgrade.conf\ngrep -qxF \'/usr/share/rpcd/acl.d/lookout-read.json\' /etc/sysupgrade.conf 2>/dev/null || echo \'/usr/share/rpcd/acl.d/lookout-read.json\' >> /etc/sysupgrade.conf\n/etc/init.d/rpcd reload\necho \'lookout: access point ready\'\nEOF'
AP_REMOVAL = "sh -e <<'EOF'\nuci -q delete rpcd.lookout || :\nuci commit rpcd\nrm -f /usr/share/rpcd/acl.d/lookout-read.json\nsed -i '\\#^/usr/share/rpcd/acl\\.d/lookout-read\\.json$#d' /etc/sysupgrade.conf 2>/dev/null || :\n/etc/init.d/rpcd reload\necho 'lookout: sign-in removed'\nEOF"
# feedc.lua setup_command and removal_command (lookout installed on the access point, paired with this router)
FEED_SETUP = 'sh -e <<\'EOF\'\nsay() { echo "lookout: $*" >&2; }\n[ -f /etc/openwrt_release ] || { echo \'lookout: this is not an OpenWrt access point; nothing was changed\' >&2; exit 1; }\nwhere() { L=; for p in /usr/bin/lookout /opt/lookout/lookout; do if [ -x $p ]; then L=$p; break; fi; done; }\ncan() { [ -n "$L" ] && "$L" help 2>/dev/null | grep -q \'feeder <code>\'; }\nwhere\nif ! can; then\nF=$(df -kP /overlay 2>/dev/null | awk \'NR==2 {print $4}\')\n[ -n "$F" ] || F=$(df -kP / 2>/dev/null | awk \'NR==2 {print $4}\')\nif [ -n "$F" ] && ! [ "$F" -ge 2048 ] 2>/dev/null; then\nsay "this access point does not have room for lookout (it needs about 2 MB of free storage and has $F" \\\n"KB). Nothing was changed. In lookout, pick the other way instead: read its device list."\nexit 1\nfi\nT=$(mktemp -d /tmp/lookout-pair.XXXXXX)\nif ! { wget -q -T 30 -O "$T/install.sh" https://lookout.rohitm.dev/install.sh </dev/null &&\nhead -n 2 "$T/install.sh" | grep -q \'^# lookout: install or upgrade\' &&\ntail -n 1 "$T/install.sh" | grep -qx \'main "$@"\'; }; then\nrm -rf "$T"\nsay "could not download the installer. This access point needs to reach the internet over HTTPS. Nothing" \\\n"was changed."\nexit 1\nfi\nr=0; sh "$T/install.sh" --no-luci --version 0.9.6 </dev/null || r=$?\nrm -rf "$T"; [ $r = 0 ] || exit 1\nwhere\ncan || { say "the lookout installed here cannot pair yet. It needs release 0.9.6 or newer."; exit 1; }\nfi\n"$L" feeder CODE </dev/null\nEOF'   # feedc.setup_command for 0.9.6
FEED_REMOVAL = 'sh -e <<\'EOF\'\nwhere() { L=; for p in /usr/bin/lookout /opt/lookout/lookout; do if [ -x $p ]; then L=$p; break; fi; done; }\nwhere\n[ -n "$L" ] && "$L" feeder </dev/null 2>/dev/null | grep -qx \'paired: yes\' || { echo \'lookout: this box is not paired with a main router; nothing was changed\' >&2; exit 1; }\n"$L" feeder off </dev/null\nEOF'
# aplink.lua setup_command (this router's key and a one-time secret; SECRET is filled in per box) and removal_command
AP_SSH_SETUP = 'sh -e <<\'EOF\'\n[ -f /etc/openwrt_release ] && [ -x /bin/ubus ] && command -v dropbearkey >/dev/null || { echo \'lookout: this is not an OpenWrt access point with dropbear; nothing was changed\' >&2; exit 1; }\nS=SECRET\nif ! grep -q \'^lookoutap:\' /etc/passwd; then\n  u=900; while grep -q "^[^:]*:[^:]*:$u:" /etc/passwd /etc/group; do u=$((u+1)); done\n  echo "lookoutap:x:$u:$u:lookout:/etc/lookout-ap:/bin/ash" >> /etc/passwd\n  grep -q \'^lookoutap:\' /etc/group || echo "lookoutap:x:$u:" >> /etc/group\nfi\ngrep -q \'^lookoutap:\' /etc/shadow || echo \'lookoutap:*:0:0:99999:7:::\' >> /etc/shadow\numask 022; mkdir -p /etc/lookout-ap/.ssh; chown root:root /etc/lookout-ap /etc/lookout-ap/.ssh; chmod 755 /etc/lookout-ap /etc/lookout-ap/.ssh\no=\'command="/etc/lookout-ap/report",no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding\'\necho "$o ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA09Uweugj+lDNuJ0addxaFC8BsZJhOkcYjfRU331YoS lookout" > /etc/lookout-ap/.ssh/authorized_keys\ncat > /etc/lookout-ap/report <<\'REPORT\'\n#!/bin/sh\n# lookout: what this access point tells the main router. Read-only; run by SSH for one key only\n# (/etc/lookout-ap/.ssh/authorized_keys). Remove with the command from the router\'s dashboard.\nd=/etc/lookout-ap; n=/sys/class/net\nu() { ubus -S -t 5 call "$@" 2>/dev/null; }\nok() { case $1 in \'\'|*[!A-Za-z0-9._-]*) return 1;; esac; }\ns() { k=$1; shift; o=$(u "$@") && [ -n "$o" ] && echo "S $k $o"; }\necho "H 1 $(tr \'\\n\' \' \' < $d/proof 2>/dev/null)"\ncase "$SSH_ORIGINAL_COMMAND" in\npoll)\n  s \'sysinfo -\' system info; s \'board -\' system board; s \'netdev -\' network.device status\n  for p in $n/*/phy80211; do\n    i=${p%/phy80211}; i=${i##*/}; ok "$i" || continue\n    s "status $i" hostapd.$i get_status || continue\n    s "clients $i" hostapd.$i get_clients\n    s "info $i" iwinfo info "{\\"device\\":\\"$i\\"}"\n    s "assoc $i" iwinfo assoclist "{\\"device\\":\\"$i\\"}"\n  done\n  for b in $n/*/bridge; do\n    b=${b%/bridge}; b=${b##*/}; ok "$b" || continue\n    echo "B $b $(hexdump -ve \'1/1 "%02x"\' $n/$b/brforward 2>/dev/null)"\n    for p in $n/$b/brif/*; do\n      m=${p##*/}; ok "$m" && echo "P $b $(cat $p/port_no 2>/dev/null) $m"\n    done\n  done\n  echo END ;;\nevents)\n  trap \'\' PIPE\n  g() { for p in $n/*/phy80211; do i=${p%/phy80211}; i=${i##*/}; ok "$i" && ubus -v list hostapd.$i 2>/dev/null; done; }\n  w=$(g)\n  for p in $n/*/phy80211; do\n    i=${p%/phy80211}; i=${i##*/}; ok "$i" || continue\n    u hostapd.$i get_status >/dev/null || continue\n    echo "I $i"\n    while :; do ubus -S subscribe hostapd.$i 2>/dev/null; sleep 5; done |\n      awk -v i="$i" \'$0 !~ /^[{] *"probe"/ { print "E " i " " $0; fflush() }\' &\n  done\n  while echo "T $(cut -d\' \' -f1 /proc/uptime)"; do sleep 30; [ "$(g)" = "$w" ] || break; done\n  kill 0 ;;\nfeed|feed\\ *)\n  set -f; set -- $SSH_ORIGINAL_COMMAND\n  s=${2:-0}; b=${3:-}; case $s in *[!0-9]*) s=0;; esac; case $b in *[!0-9a-f]*) b=;; esac\n  L=; for p in /usr/bin/lookout /opt/lookout/lookout; do [ -x $p ] && { L=$p; break; }; done\n  o=; [ -n "$L" ] && o=$("$L" _feed "$s" $b 2>/dev/null </dev/null) || :\n  case $o in \'{\'*) echo "F $o";; *) echo \'X old\';; esac\n  echo END ;;\n*) echo \'X unknown request\'; exit 2 ;;\nesac\nREPORT\nchmod 755 /etc/lookout-ap/report\n: > /etc/lookout-ap/proof\nfor k in /etc/dropbear/dropbear_*_host_key; do\n  b=$(dropbearkey -y -f "$k" 2>/dev/null | sed -n \'s/^[a-z][-a-z0-9]* \\(AAAA[^ ]*\\).*/\\1/p\')\n  [ -z "$b" ] || printf \'%s %s\' "$S" "$b" | sha256sum | cut -c1-64 >> /etc/lookout-ap/proof\ndone\n[ -s /etc/lookout-ap/proof ] || { echo \'lookout: this box has no SSH host key yet; nothing was changed\' >&2; exit 1; }\nmkdir -p /usr/share/acl.d\ncat > /usr/share/acl.d/lookout-ap.json <<\'ACL\'\n{ "user": "lookoutap",\n  "access": {\n    "system": { "methods": [ "board", "info" ] },\n    "iwinfo": { "methods": [ "devices", "info", "assoclist" ] },\n    "hostapd.*": { "methods": [ "get_clients", "get_status" ] },\n    "network.device": { "methods": [ "status" ] }\n  },\n  "subscribe": [ "hostapd.*" ] }\nACL\nkillall -HUP ubusd\n[ ! -s /etc/sysupgrade.conf ] || [ -z "$(tail -c 1 /etc/sysupgrade.conf)" ] || echo >> /etc/sysupgrade.conf\nfor f in /etc/lookout-ap/ /usr/share/acl.d/lookout-ap.json; do grep -qxF "$f" /etc/sysupgrade.conf 2>/dev/null || echo "$f" >> /etc/sysupgrade.conf; done\nif uci -q get rpcd.lookout >/dev/null; then uci delete rpcd.lookout; uci commit rpcd; /etc/init.d/rpcd reload; fi\nrm -f /usr/share/rpcd/acl.d/lookout-read.json\nsed -i \'\\#^/usr/share/rpcd/acl\\.d/lookout-read\\.json$#d\' /etc/sysupgrade.conf 2>/dev/null || :\necho \'lookout: access point ready\'\nEOF'
AP_SSH_REMOVAL = "sh -e <<'EOF'\nrm -rf /etc/lookout-ap; rm -f /usr/share/acl.d/lookout-ap.json\nsed -i '/^lookoutap:/d' /etc/passwd /etc/group /etc/shadow\nkillall -HUP ubusd 2>/dev/null || :\nsed -i '\\#^/etc/lookout-ap/$#d; \\#^/usr/share/acl\\.d/lookout-ap\\.json$#d' /etc/sysupgrade.conf 2>/dev/null || :\nif uci -q get rpcd.lookout >/dev/null; then uci delete rpcd.lookout; uci commit rpcd; /etc/init.d/rpcd reload; fi\nrm -f /usr/share/rpcd/acl.d/lookout-read.json\nsed -i '\\#^/usr/share/rpcd/acl\\.d/lookout-read\\.json$#d' /etc/sysupgrade.conf 2>/dev/null || :\necho 'lookout: access removed'\nEOF"
FEEDING = {'paired': False, 'last': None}   # --ap: this access point paired with its main router (op=feed_pair)
def setup_command(i):
    r = random.Random(i + repr(time.time())); b64 = './0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz'
    return AP_SETUP.replace('HASH', '$5$rounds=5000$' + ''.join(r.choice(b64) for _ in range(16)) + '$' + ''.join(r.choice(b64) for _ in range(43)))
# --ubus: the stations each connected access point lists, by its place: (MAC, host, band, signal, link Mbps, retries %).
# The fixture's own move off this router's radios; the new ones join the list.
AP_STA = {
    0: [('d6:23:7b:2e:d9:1e', None, '5', -58, 866, 1.2), ('d6:54:af:4d:fa:d7', None, '5', -64, 576, 3.8), ('3e:72:1f:cb:19:71', None, '2.4', -61, 144, 0.4),
        ('9a:31:c2:5e:10:01', 'Pixel-8', '5', -52, 1201, 0.0), ('9a:31:c2:5e:10:02', 'Galaxy-Tab-S9', '5', -69, 432, 6.1),
        ('9a:31:c2:5e:10:03', 'Kindle', '2.4', -66, 72, 2.0), ('9a:31:c2:5e:10:04', 'Sonos-Bedroom', '5', -60, 433, 0.8),
        ('9a:31:c2:5e:10:05', 'HP-Envy-Printer', '2.4', -71, 65, 11.4), ('9a:31:c2:5e:10:06', 'Nest-Hub', '2.4', -57, 72, 0.0)],
    1: [('d6:49:3c:9d:5c:34', None, '2.4', -63, 144, 1.6), ('9a:31:c2:5e:20:01', 'ring-doorbell', '2.4', -74, 39, 14.2),
        ('9a:31:c2:5e:20:02', 'tesla-wall-connector', '2.4', -68, 72, 3.0)],
    4: [('9a:31:c2:5e:40:01', 'Roku-Ultra', '5', -55, 866, 0.6), ('9a:31:c2:5e:40:02', 'Pixel-Watch', '2.4', -62, 72, 1.0)],
}
AP_QUIET = [('9a:31:c2:5e:10:07', 'Kobo-Reader', '2.4', -63, 72, 0.5), ('9a:31:c2:5e:10:08', None, '5', -59, 433, 0.3)]   # --ap-quiet: idle, no neighbour entry
AP_HELD = [('9a:31:c2:5e:50:01', 'Echo-Show', '2.4'), ('9a:31:c2:5e:50:02', 'LG-Fridge', '2.4')]   # on the one that stopped answering
AP_RADIOS = {0: [('phy0', '2.4', 6, 20, 41), ('phy1', '5', 44, 80, 23)], 1: [('phy0', '2.4', 1, 20, 58)],
             4: [('phy0', '2.4', 11, 20, 12), ('phy1', '5', 149, 80, 6)]}   # (phy, band, channel, width, busy %)
# nodes[] specs by seed (aps.parse_system): writable storage total and free (KB), target, root filesystem. The first has
# a 128 MB NAND chip; the second, read over its admin page, has too little room for lookout (aps.can_host: op=ap_pair
# answers cannot_host); one that runs lookout has room (AP_SPECS[0]). --ap-states and Add pick theirs by AP_FLASH.
AP_SPECS = [(113664, 104448, 'mediatek/filogic', 'ubifs'), (1536, 412, 'ramips/mt7621', 'squashfs'), (98304, 90112, 'mediatek/mt7622', 'ubifs'),
            (384, 144, 'ath79/generic', 'squashfs'), (30720, 27648, 'mediatek/filogic', 'squashfs'), (3584, 1200, 'ath79/generic', 'squashfs')]
AP_MODEL = ['Xiaomi AX3000T', 'GL.iNet GL-MT3000', 'Linksys E8450', 'Netgear WAX202', 'Cudy WR3000', 'TP-Link EAP225']
def ap_live(x, t):
    """its poll has landed (a check asked for one about two seconds ago)"""
    return x.get('ubus') in ('ok', 'down', 'stale') and x['polled'] <= t
def ap_bssid(x, phy, i=0):
    """a connected access point's radio BSSID: its MAC with the last byte moved (each one its own)"""
    return x['mac'][:-2] + '%02x' % ((int(x['mac'][-2:], 16) + 0x40 + 8 * int(phy[-1]) + i) & 0xff)
def own_nets():
    """--ap-nearby: the connected access points' networks as this router's scan hears them (mock_channels nets)"""
    out = {'5': [], '2.4': []}
    if not OPT.get('ap-nearby'): return out
    for j, x in enumerate(APS or []):
        if x.get('ubus') not in ('ok', 'stale'): continue
        k = x.get('seed') if x.get('seed') in (0, 1) else 4
        for phy, band, ch, w, busy in AP_RADIOS.get(k, AP_RADIOS[4]):
            out[band].append({'bssid': ap_bssid(x, phy), 'ssid': 'Home', 'ch': ch, 'width_mhz': w, 'signal_dbm': -48 - 9 * j, 'gen': 6})
    return out
def ubus_devices(s):
    """--ubus: the connected access points' stations become their Wi-Fi devices (link.node, apfeed.lua merge) and
    their radios join radios[] with node and busy_pct (apfeed.radios); a held device keeps its last link. Their rates
    come from the access point's own byte counters (rate_src ap); a held one's from this router's connection
    counters (flows) while those are usable, else none."""
    seed_aps()
    if not any(x.get('ubus') for x in APS): return
    t = time.time(); by = {d['mac']: d for d in s['devices']}
    tmpl = next(d for d in FX['devices'] if d['link']['type'] == 'wifi')
    for x in APS:
        if not ap_live(x, t): continue
        k = x.get('seed') if x.get('seed') in (0, 1) else 4
        rad = AP_RADIOS.get(k, AP_RADIOS[4]); stas = AP_STA.get(k, AP_STA[4])
        sd = x.get('seed')
        if k == 4 and sd not in (None, 4):   # (each further access point its own devices)
            stas = [(m[:-5] + '7%x' % sd + m[-3:], h and '%s-%d' % (h, sd), b, sg, r, rt) for m, h, b, sg, r, rt in stas]
        if x['ubus'] in ('ok', 'stale'):
            for phy, band, ch, w, busy in rad:
                n = 0 if OPT.get('empty') else sum(1 for st in stas if st[2] == band)
                s['radios'].append({'id': x['id'] + ':' + phy, 'node': x['id'], 'phy': phy, 'band': band, 'channel': ch,
                                    'freq_mhz': (2407 if band == '2.4' else 5000) + 5 * ch, 'width_mhz': w, 'txpower_dbm': 20, 'noise_dbm': -95,
                                    'standard': 'ax', 'busy_pct': busy, 'wifi_tx_bps': None,
                                    'bss': [{'ifname': phy + '-ap0', 'ssid': 'Home', 'bssid': ap_bssid(x, phy), 'segment': 'lan', 'hidden': False, 'stations': n}]
                                           + ([{'ifname': phy + '-ap1', 'ssid': 'Home-guest', 'bssid': ap_bssid(x, phy, 1), 'segment': 'guest', 'hidden': False, 'stations': 0}] if k == 0 else [])})
        if OPT.get('empty'): continue
        if OPT.get('ap-quiet') and k == 0 and x['ubus'] == 'ok': stas = stas + AP_QUIET
        rows = stas if x['ubus'] in ('ok', 'stale') else [(m, h, b, None, None, None) for m, h, b in AP_HELD]
        for j, (m, host, band, sig, rate, retry) in enumerate(rows):
            d = by.get(m)
            if not d:
                d = json.loads(json.dumps(tmpl))
                d.update(mac=m, ip4='192.168.1.%d' % (100 + 10 * x.get('seed', 7) + j), ip6=[], host=host, name=None, first_seen=int(T0 - 86400 * 3), flows=[], mdns=None)
                s['devices'].append(d); by[m] = d
            phy, ch = next(((r[0], r[2]) for r in rad if r[1] == band), (rad[0][0], rad[0][2]))
            link = {'type': 'wifi', 'node': x['id'], 'radio': x['id'] + ':' + phy, 'ifname': phy + '-ap0', 'ssid': 'Home', 'band': band, 'channel': ch}
            if x['ubus'] in ('ok', 'stale'):
                link.update(signal_dbm=sig, noise_dbm=-95, tx_rate_bps=rate * 1000000, rx_rate_bps=int(rate * 0.8) * 1000000, retry_pct=retry,
                            inactive_ms=200 + j * 310, connected_s=3600 + j * 911, standard='ax' if band == '5' else 'n', age_s=int(t - x['polled']) % 10)
            else: link.update(held=True, age_s=int(t - (T0 - 1500)))
            d['link'] = link; d.pop('sig_hist', None)
            if m == AP_QUIET[1][0]: d.update(ip4=None, ip6=[])   # --ap-quiet: no neighbour entry and no lease: no address here
            d['rate_src'] = 'ap' if x['ubus'] == 'ok' else 'flows' if s['caps']['flow_bytes'].get('ok') else None
    for r in s['radios']:   # this router's own stations, less the ones the access points now hold
        if r.get('node'): continue
        for b in r['bss']:
            b['stations'] = sum(1 for d in s['devices'] if d['link'].get('type') == 'wifi' and not d['link'].get('node') and d['link'].get('ifname') == b['ifname'])
def ubus_node(x, n, t):
    """nodes[] for an access point that shares its devices (nodes.lua merge with apfeed.node)"""
    role = x.get('ubus')
    if not role: return
    lk = x.get('via') == 'lookout'
    n['source'] = 'feed' if lk else 'ubus'; n['via'] = 'lookout' if lk else 'ubus'
    n['transport'] = x.get('transport') or 'ssh'   # aplink.lua: private and the box's key checked, or plain HTTP
    if OPT.get('live') and not lk: n['live'] = 'off'   # (aplive.node: no stream; the first two below)
    if role in ('ok', 'down') and x['polled'] > t: return   # a check on its way: the ping's word until the poll lands
    n['last_poll'] = int(t - 30) if role == 'down' else int(x['polled'] if role == 'ok' else t - 8)
    if role == 'stale': n['last_poll'] = int(t - 720)
    if role == 'down':
        n['stations'] = 0 if OPT.get('empty') else len(AP_HELD); return
    n['state'] = role; n.pop('why', None)
    if x.get('checked'): n['checked'] = x['checked']   # the start of the round a Check asked for
    if role == 'stale':
        n['stations'] = len(AP_STA.get(4, []))
    if role != 'ok': n.pop('latency_ms', None); return
    k = x.get('seed') if x.get('seed') in (0, 1) else 4; sd = x.get('seed', 6); rad = AP_RADIOS.get(k, AP_RADIOS[4])
    n['last_poll'] = int(t - (t - x['polled']) % 10)
    n.update(model=AP_MODEL[sd % 6], firmware='OpenWrt 24.10.4 r28959-29397011cc', uptime_s=int(86400 * 6 + 3600 * (sd + 1) + t - T0),
             load1=round(0.12 + 0.07 * sd, 2), mem_total_bytes=244 * 1048576, mem_avail_bytes=(150 - 12 * sd) * 1048576,
             stations=0 if OPT.get('empty') else len(AP_STA.get(k, AP_STA[4])), radios=len(rad))
    if OPT.get('live') and not lk: n['live'] = {0: 'on', 1: 'needs_permission'}.get(x.get('seed'), 'off')   # aplive.node
    if x.get('flash'): fa, ft = AP_FLASH[x['flash']]; sp = (ft, fa) + AP_SPECS[3 if x['flash'] == 'small' else 0][2:]
    else: sp = AP_SPECS[0] if lk else AP_SPECS[sd % 6]
    x['specs'] = sp
    n.update(flash_total_kb=sp[0], flash_avail_kb=sp[1], target=sp[2], rootfs_type=sp[3], os_version='24.10.4')
    if x.get('model'): n['model'] = x['model']
    if x.get('flash') == 'small': n['model'] = AP_SMALL_MODEL
    if lk or (n['transport'] == 'ssh' and x.get('seed') == 0 and OPT.get('ubus')): n['ports'] = feed_ports(x)   # (over SSH a stock box tells its bridge's ports too)
def feed_ports(x):
    """nodes[].ports of an access point that runs lookout (feeder.lua ports_of): its wired bridge ports, the one
    to the main router first (no devices listed), then two with devices behind them and one unplugged"""
    wired = [d['mac'] for d in FX['devices'] if (d.get('link') or {}).get('type') == 'wired'][:3]
    if OPT.get('empty'): wired = []
    if OPT.get('ap-chain') and x.get('seed') in (1, 2):
        # the second has one device on lan2 and hears the third on lan3 with what is behind it; the third has those on its lan2
        third, a, b = APS[2]['mac'], wired[:1], wired[1:3]
        if x['seed'] == 1:
            return [{'name': 'lan1', 'up': True, 'speed_mbps': 1000, 'uplink': True, 'n': 0, 'macs': []},
                    {'name': 'lan2', 'up': bool(a), **({'speed_mbps': 1000} if a else {}), 'n': len(a), 'macs': a},
                    {'name': 'lan3', 'up': True, 'speed_mbps': 1000, 'n': 1 + len(b), 'macs': sorted([third] + b)},
                    {'name': 'lan4', 'up': False, 'n': 0, 'macs': []}]
        return [{'name': 'lan1', 'up': True, 'speed_mbps': 1000, 'uplink': True, 'n': 0, 'macs': []},
                {'name': 'lan2', 'up': bool(b), **({'speed_mbps': 100} if b else {}), 'n': len(b), 'macs': b}]
    return [{'name': 'lan1', 'up': True, 'speed_mbps': 1000, 'uplink': True, 'n': 0, 'macs': []},
            {'name': 'lan2', 'up': bool(wired[:2]), **({'speed_mbps': 1000} if wired[:2] else {}), 'n': len(wired[:2]), 'macs': wired[:2]},
            {'name': 'lan3', 'up': bool(wired[2:]), **({'speed_mbps': 100} if wired[2:] else {}), 'n': len(wired[2:]), 'macs': wired[2:]},
            {'name': 'lan4', 'up': False, 'n': 0, 'macs': []}]
def nodes(s):
    """nodes[] (lib/lookout/nodes.lua list and attach): this box first, the confirmed lookouts, then the access
    points the owner named; their devices leave devices[] and offline[]. None while there are neither."""
    seed_aps(); t = s['ts']
    if APS and not OPT.get('empty') and not OPT.get('ap') and not any(d['mac'] == LOOKALIKE['mac'] for d in s['devices']):
        tmpl = next(d for d in FX['devices'] if (d.get('link') or {}).get('type') == 'wired')   # --aps: a box that looks like one
        d = json.loads(json.dumps(tmpl)); d.update(mac=LOOKALIKE['mac'], ip4=LOOKALIKE['ip4'], ip6=[], host=LOOKALIKE['host'], name=None, flows=[], mdns=None)
        s['devices'].append(d)
    if OPT.get('ap-sibling') and not OPT.get('empty') and not OPT.get('ap'):   # the owner's case: a nameless box and its second MAC
        tmpl = next(d for d in FX['devices'] if (d.get('link') or {}).get('type') == 'wired')
        for m, ip in SIBLING + ([('02:5a:11:3c:00:20', '192.168.1.248')] if APS else []):
            if any(d['mac'] == m for d in s['devices']): continue
            d = json.loads(json.dumps(tmpl)); d.update(mac=m, ip4=ip, ip6=[], host=None, name=names.get(m), flows=[], mdns=None, dns={'apps': [], 'blocked_today': 0},
                                                       using={'apps': [], 'sites': [], 'ips': 0, 'p2p': None, 'cast': None, 'castto': None}, down_bps=None, up_bps=None, rate_src=None)
            d.pop('spark_down_mbps', None); d.pop('act', None); d['link'] = {'type': 'unknown'}
            s['devices'].append(d)
    conf = [p for p in s.get('lookouts', []) if p.get('confirmed')]
    if not APS and not conf: return
    r = s['router']; ap = OPT.get('ap')
    out = [{'id': 'self', 'kind': 'ap' if ap else 'router', 'name': r.get('hostname') or r.get('model') or ('Access point' if ap else 'Router'),
            'model': r.get('model'), 'ip4': '192.168.1.2' if ap else '192.168.1.1', 'self': True, 'source': 'self', 'state': 'ok', 'last_ok': t,
            'ssh': True}]   # (this router can open private links: dropbear's client)
    out[0] = {k: v for k, v in out[0].items() if v is not None}
    def apstate(x):
        if x['down']: return {'state': 'down', 'why': 'no_answer', 'last_ok': int(T0 - 1500)}
        if t - x['added'] < 4 or x.get('wait'): return {'state': 'unknown'}   # the first ping round is still out
        if x.get('dead'): return {'state': 'down', 'why': 'no_answer'}
        return {'state': 'ok', 'last_ok': t - rnd.randint(1, 9), 'latency_ms': round(x['ms'] * (0.8 + rnd.random() * .4), 1)}
    used = set()
    for k, p in enumerate(conf[:16]):   # nodes.LK_MAX: room kept for the 8 named
        ip = addr(p)
        n = {'id': p['id'], 'kind': 'ap' if p.get('mode') == 'ap' else 'router', 'name': p['name'], 'model': p.get('model'),
             'mac': '02:10:00:00:00:%02x' % (k + 1), 'ip4': ip, 'source': 'lookout', 'via': 'ping', 'state': 'ok' if t - p['last_seen'] <= 600 else 'down', 'last_ok': p['last_seen']}
        if n['state'] == 'down': n['why'] = 'no_answer'
        for x in APS:
            if x['id'] not in used and (x['ip4'] == ip or (x['mac'] and x['mac'] == n['mac'])):
                used.add(x['id']); n.update(name=x['name'], ap_id=x['id'], kind='ap', **apstate(x))   # named: an access point
        out.append({k: v for k, v in n.items() if v is not None})
    for x in APS:
        if x['id'] in used or len(out) > 24: continue
        n = {'id': x['id'], 'ap_id': x['id'], 'kind': 'ap', 'name': x['name'], 'mac': x['mac'], 'ip4': x['ip4'], 'source': 'manual', 'via': 'ping'}
        n.update(apstate(x)); ubus_node(x, n, t)
        out.append({k: v for k, v in n.items() if v is not None})
    s['nodes'] = out
    s['caps']['aps'] = {'ok': False, 'why': 'ap_mode'} if ap else {'ok': True}   # normalize.lua, with nodes[]
    macs = {n['mac'] for n in out[1:] if n.get('mac')}   # by MAC only: an address can belong to another device by now
    for key in ('devices', 'offline'): s[key] = [d for d in s[key] if d['mac'] not in macs]
    for key in ('devices', 'offline'):   # nodes.lua sibling: a box's other MACs, on evidence, go into it
        keep = []
        for d in s[key]:
            n = next((n for n in out[1:] if n.get('mac') and sibling(d, n)), None)
            if n: n.setdefault('macs', []).append(d['mac']); continue
            keep.append(d)
        s[key] = keep
    for n in out[1:]:
        if n.get('macs'): n['macs'] = sorted(set(n['macs']))[:16]
    by = {d['mac']: d for d in s['devices']}
    if OPT.get('ap-chain') and not OPT.get('ap'):   # nodes.chain: the third is plugged into the second's lan3
        for n in out[1:]:
            if n.get('ap_id') == APS[2]['id'] and n.get('state') == 'ok': n['parent'] = {'node': APS[1]['id'], 'port': 'lan3'}
    for n in out[1:]:   # nodes.lua attach: a device on a feeder's wired port is wired behind it (the deepest one: the last here)
        for p in n.get('ports') or []:
            for m in ([] if p.get('uplink') else p['macs']):
                d = by.get(m)
                if not d or d['link'].get('type') == 'wifi': continue
                d['link'] = {'type': 'wired', 'node': n.get('ap_id') or n['id'], 'port': p['name'], **({'speed_mbps': p['speed_mbps']} if p.get('speed_mbps') else {})}
                if d.get('rate_src') == 'port': d.update(rate_src=None, down_bps=None, up_bps=None); d.pop('spark_down_mbps', None); d.pop('act', None)
    down = [x for x in APS if x['down']]
    if down:   # lookoutd.lua: events "stopped answering", the health banner (nodes.health)
        s['events'] = sorted(s['events'] + [[int(T0 - 1500), 'router', 'ap', 'Access point %s stopped answering.' % x['name']] for x in down])
        s['health'].append({'id': 'ap_down', 'level': 'warn', 'since': int(T0 - 1500),
                            'text': (down[0]['name'] + ' is not answering.') if len(down) == 1 else
                                    (', '.join(sorted(x['name'] for x in down)[:-1]) + ' and ' + sorted(x['name'] for x in down)[-1] + ' are not answering.') if len(down) <= 3 else
                                    '%d access points are not answering.' % len(down),
                            'fix': 'Check that it has power and is still connected to the network.' if len(down) == 1 else 'Check that they have power and are still connected to the network.', 'action': None})
    if len(APS) >= 2 and not OPT.get('empty'):
        x = APS[0]; s['events'] = sorted(s['events'] + [[int(T0 - 7200), 'router', 'ap', 'Access point %s is back after 3 min.' % x['name']]])
    def names_(l): return l[0] if len(l) == 1 else ', '.join(l[:-1]) + ' and ' + l[-1] if len(l) <= 3 else '%d access points' % len(l)
    l = sorted(x['name'] for x in APS if x.get('ubus') in ('auth', 'unsupported', 'https_only', 'old'))   # apfeed.health: one item
    if l: s['health'].append({'id': 'ap_feed', 'level': 'warn', 'since': int(T0 - 900),
                              'text': '%s stopped sharing which devices %s' % (names_(l), 'are on it.' if len(l) == 1 else 'are on them.'),
                              'fix': 'The Access points page says what each one needs: often the setup command run again after a firmware upgrade.', 'action': None})
SIBLING = [('60:32:b1:70:93:89', '192.168.1.250'), ('60:32:b1:70:93:8a', '192.168.1.249')]   # --ap-sibling
def sibling(d, n):
    """nodes.lua M.sibling, without the evidence of an answer: next to the box's MAC (first five bytes the same but for
    the locally administered bit), not on Wi-Fi, no name of any kind; with no address within 4, with one within 2"""
    a, b = d['mac'].split(':'), n['mac'].split(':')
    if d['mac'] == n['mac'] or a[1:5] != b[1:5] or (int(a[0], 16) | 2) != (int(b[0], 16) | 2): return False
    gap = abs(int(a[5], 16) - int(b[5], 16))
    if gap > 4 or (d.get('link') or {}).get('type') == 'wifi' or d.get('name') or d.get('host') or (d.get('mdns') or {}).get('name'): return False
    return not d.get('ip4') or d.get('ip4') == n.get('ip4') or gap <= 2
def roam_plan():
    """--roams (or the one move without it): [(mac, [(ago_s, from, to, band, sig_to, sig_from)])], the nodes by place
    (0 this router, 1 the first connected access point, 2 the second, -1 one removed since). Times are seconds before T0,
    all after midnight."""
    if not OPT.get('roams'):
        return [('d6:54:af:4d:fa:d7', [(3600, 0, 1, '5', -64, -77)])]
    # a phone: through the house a few times today, on the first access point now
    phone = [(6 * 3600, 0, 1, '5', -61, -78), (5 * 3600 + 900, 1, 0, '5', -58, -79), (3 * 3600, 0, 2, '2.4', -66, -80),
             (3 * 3600 - 1500, 2, 1, '5', -60, -76), (40 * 60, 1, 0, '5', -57, -77), (12 * 60, 0, 1, '5', -64, -77)]
    # a tablet between the two access points with about the same signal: runs of switches, the first one so long the
    # router logs it while it is still going (RUN_MAX_S); more moves today than the 50 kept, 9 runs in those
    tab, t = [], 6 * 3600
    for run in range(8):
        for k in range(36 if run == 0 else 4 if run % 2 == 0 else 3):
            a, b = (1, 2) if (len(tab) % 2 == 0) else (2, 1)
            tab.append((t, a, b, '5', -69 - (k % 2), -70 + (k % 3))); t -= 30 if run == 0 else 25
        t -= 2400
    # a laptop that came off an access point removed since, then moved once
    laptop = [(3 * 3600, -1, 0, '5', -70, -75), (2 * 3600, 0, 2, '5', -59, -74)]
    # offline now: it moved once before it left (one signal reading after)
    gone = [(2 * 3600, 1, 0, '5', -66, -71)]
    # an e-reader that moved off the access point that stopped answering (place -2) onto the first one, a minute after
    kindle = [(1440, -2, 1, '2.4', -66, -81)]
    return [('d6:54:af:4d:fa:d7', phone), ('9a:31:c2:5e:10:02', tab), ('62:be:31:20:1e:69', laptop), ('f8:ab:05:17:44:94', gone), ('9a:31:c2:5e:10:03', kindle)]
# lib/lookout/roaming.lua's Logs lines, word for word (text, span, detail, list_names); tests/fixtures/roam-lines.json
# holds cases both are checked against (roaming_test.lua and dev/check-schema.py)
def roam_span(s):
    s = max(0, int(s + 0.5))
    return '%d s' % s if s < 90 else '%d min' % int(s / 60 + 0.5)
def roam_detail(band, sig):
    l = ([band + ' GHz'] if band else []) + (['%d dBm' % sig] if sig is not None else [])
    return (' · ' + ', '.join(l)) if l else ''
def roam_names(ids, nm):
    l = [nm(i) for i in ids]
    return ' and '.join(l) if len(l) <= 2 else ', '.join(l[:-1]) + ' and ' + l[-1]
def roam_text(p, cut, nm):
    """p = {from, to, n, ts, last, band, sig, nodes}; nm(id) -> name"""
    if p['n'] == 1: return 'Moved from %s to %s%s.' % (nm(p['from']), nm(p['to']), roam_detail(p.get('band'), p.get('sig')))
    took = roam_span(p['last'] - p['ts'])
    if cut: return 'Switched between %s %d times in %s and is still switching.' % (roam_names(p['nodes'], nm), p['n'], took)
    if p['to'] == p['from']: return 'Switched between %s %d times in %s, then stayed on %s.' % (roam_names(p['nodes'], nm), p['n'], took, nm(p['to']))
    return 'Moved from %s to %s after switching %d times in %s%s.' % (nm(p['from']), nm(p['to']), p['n'], took, roam_detail(p.get('band'), p.get('sig')))
def roam_rle(v):
    """roaming.lua's run-length lists: a reading, or k > 0 for k buckets with none"""
    out = []
    for x in v:
        if x: out.append(x)
        elif out and out[-1] > 0: out[-1] += 1
        else: out.append(1)
    return out
def roaming(s):
    """devices[].roams, roams_today and roam_sig, the roam lines in events, and roaming (lib/lookout/roaming.lua,
    apfeed.roaming) while an access point shares its devices"""
    shared = [x for x in APS if x.get('ubus')]            # (apfeed.roaming: every access point set up to share its devices)
    if not shared: return
    live = [x for x in shared if x.get('ubus') == 'ok' and ap_live(x, time.time())]
    ids = ['self'] + [x['id'] for x in live[:2]]          # the plan's places: this router and the first two answering
    GONE = '0badc0de'                                     # (place -1: an access point removed since)
    DOWN = next((x['id'] for x in shared if x.get('down')), None)   # (place -2: the one that stopped answering)
    names = {'self': 'this router', **{x['id']: x['name'] for x in shared}}
    mid = time.mktime(time.localtime(T0)[:3] + (0, 0, 0, 0, 0, -1)); room = T0 - mid - 300
    by = {d['mac']: d for d in s['devices'] + s['offline']}
    out = {'since': int(mid), 'moves': 0, 'nodes': {i: [0, 0] for i in ['self'] + [x['id'] for x in shared]}, 'top': []}
    evs = []
    for mac, plan in ([] if OPT.get('empty') or not live else roam_plan()):
        d = by.get(mac)
        if not d or (d.get('link') or {}).get('type', 'wifi') != 'wifi': continue
        plan = [p for p in plan if (p[1] < len(ids) and p[2] < len(ids)) and (DOWN or -2 not in (p[1], p[2]))]
        if not plan: continue
        k = min(1.0, room / max(p[0] for p in plan))   # (all of them today, whatever the hour)
        at = lambda a: GONE if a == -1 else DOWN if a == -2 else ids[a]
        moves = [[int(T0 - ago * k), at(a), at(b), band, st, sb] for ago, a, b, band, st, sb in plan]
        d['roams'] = moves[-50:]                       # (roaming.lua keeps 50 a device; its count today is every move)
        today = [mv for mv in moves if mv[0] >= mid]
        d['roams_today'] = len(today)
        if 'link' not in d:                            # offline: its one reading after the move
            mv = moves[-1]; d['roam_sig'] = {'step': 300, 't': mv[0] // 300 * 300, 'len': 1, 'nodes': [{'id': mv[2], 'v': [mv[4]]}]}
        # where it is now: the last move's node (the device's link says the same)
        last = moves[-1][2]
        if 'link' not in d: pass
        elif last != 'self':
            d['link']['node'] = last; d['link']['radio'] = last + ':phy1'
        else: d['link'].pop('node', None)
        if 'link' in d: d['link']['band'] = moves[-1][3]; d['link']['signal_dbm'] = moves[-1][4]
        # signal per node, 5-min buckets over the last 8 h: the node it was on, plus the one it left around a move
        n, step = 96, 300; tnow = int(T0 // step * step) - step; r = random.Random(mac)
        sig = {i: [0] * n for i in ids + [GONE] + ([DOWN] if DOWN else [])}
        for j in range(n):
            bt = tnow - (n - 1 - j) * step
            if bt < moves[0][0] - 7200: continue
            on = moves[0][1]
            for mv in moves:
                if mv[0] <= bt: on = mv[2]
            base = {'self': -74, ids[1]: -62}.get(on, -66) if len(ids) > 1 else -66
            sig[on][j] = base + r.randint(-3, 3)
            for mv in moves:
                if 0 <= bt + step - mv[0] <= step: sig[mv[1]][j] = sig[mv[1]][j] or (mv[5] or base) + r.randint(-2, 2)
        keep = sorted((i for i in sig if any(sig[i])), key=lambda i: (i != 'self', i))
        head = min(next(j for j in range(n) if sig[i][j]) for i in keep)   # (no bucket at the head with no reading)
        if 'link' in d: d['roam_sig'] = {'step': step, 't': tnow, 'len': n - head, 'nodes': [{'id': i, 'v': roam_rle(sig[i][head:])} for i in keep]}
        for mv in today:
            out['moves'] += 1
            for i, w in ((mv[1], 1), (mv[2], 0)):
                if i in out['nodes']: out['nodes'][i][w] += 1   # (a removed access point's counts are gone)
        if len(today) >= 3:
            cnt = {}
            for mv in today: cnt[mv[1]] = cnt.get(mv[1], 0) + 1; cnt[mv[2]] = cnt.get(mv[2], 0) + 1
            pair = sorted(cnt, key=lambda i: (-cnt[i], i))[:2]
            known = [mv for mv in today if mv[4] is not None and mv[5] is not None]
            close = [mv for mv in known if abs(mv[4] - mv[5]) <= 6]
            e = {'mac': mac, 'moves': len(today), 'between': pair}
            if len(known) >= 3 and len(close) * 2 >= len(known): e['similar'] = True
            out['top'].append(e)
        # the Logs lines, as roaming.lua groups them: a move within a minute of the last is part of its run, a run still
        # going 10 min after it began is logged then; each run's line is roam_text()
        p = None
        def flush(p, cut):
            evs.append([min(int(T0), p['last'] + (0 if cut else 60)), mac, 'roam', roam_text(p, cut, lambda i: names.get(i, 'an access point'))])
        for mv in moves:
            if p and mv[0] - p['last'] > 60: flush(p, False); p = None
            elif p and mv[0] - p['ts'] >= 600: flush(p, True); p = None
            if p:
                p.update(to=mv[2], n=p['n'] + 1, last=mv[0], band=mv[3], sig=mv[4])
                if mv[2] not in p['nodes']: p['nodes'].append(mv[2])
            else: p = {'from': mv[1], 'to': mv[2], 'n': 1, 'ts': mv[0], 'last': mv[0], 'band': mv[3], 'sig': mv[4], 'nodes': [mv[1], mv[2]]}
        flush(p, False)
    out['top'] = sorted(out['top'], key=lambda e: (-e['moves'], e['mac']))[:5]
    out['nodes'] = [{'id': i, 'moves_in': v[0], 'moves_out': v[1]} for i, v in out['nodes'].items()]
    s['roaming'] = out
    s['events'] = sorted(s['events'] + evs)
def caps_switches(s):
    c = s['caps']
    if OPT.get('no-wifi') or OPT.get('wired-only'):
        c['wifi'] = {'ok': False, 'why': 'no_radios' if OPT.get('wired-only') else 'wifi_none'}; c['wifi_retries'] = {'ok': False, 'why': 'no_radios'}
        s['radios'] = []; s['wifi_health'] = {'retry_hist': {}}
        for d in s['devices']:
            if OPT.get('wired-only'): d['link'] = {'type': 'wired', 'port': 'lan%d' % (int(d['ip4'].split('.')[-1]) % 4 + 1), 'speed_mbps': 1000}; d['rate_src'] = 'port'
            else: d['link'] = {'type': 'unknown'}; d['rate_src'] = 'flows'
    if OPT.get('no-dns'):
        c['dns'] = {'ok': False, 'src': 'dnsmasq', 'why': 'logging_off'}; c['dns_blocked'] = {'ok': False, 'why': 'logging_off'}
    if OPT.get('no-flows'): c['flows'] = {'ok': False, 'why': 'conntrack_missing'}; c['flow_bytes'] = {'ok': False, 'why': 'conntrack_missing'}
    if OPT.get('no-flow-bytes'): c['flow_bytes'] = {'ok': False, 'why': 'hw_offload', 'coverage_pct': 12, 'offload': {'software': True, 'hardware': True, 'wed': True}}
    if OPT.get('no-adblock'): c['adblock'] = {'ok': False, 'why': 'not_installed'}
    if OPT.get('adguard'): c['adblock'] = {'ok': True, 'src': 'adguard', 'managed': False}
    if OPT.get('no-block'): c['block'] = {'ok': False, 'why': 'firewall_unsupported'}
    if OPT.get('no-capture'): c['capture'] = {'ok': False, 'why': 'tcpdump_missing'}
    if OPT.get('no-geo'): c['geo'] = {'ok': False, 'why': 'geo_db_missing'}
    if OPT.get('no-hostapd'):   # a vendor driver: no retry counters, no connected-since; no BSSID or busy reading
        c['wifi_retries'] = {'ok': False, 'why': 'not_reported'}; s['wifi_health'] = {'retry_hist': {}}
        for d in s['devices']:
            if d['link'].get('type') == 'wifi': d['link'].update(retry_pct=None, connected_s=None)
    if OPT.get('empty'): s['devices'] = []
def state():
    t = time.time()
    s = json.loads(json.dumps(FX))
    device_profile(s); vlans(s); caps_switches(s); ubus_devices(s)
    c, empty, logging, flows_ok = s['caps'], OPT.get('empty'), not OPT.get('no-dns'), not OPT.get('no-flows')
    s['ts'] = int(t)
    r = s['router']
    r['uptime_s'] = int(FX['router']['uptime_s'] + t - T0)
    r['cpu_pct'] = round(8 + rnd.random() * 8, 1)
    r['cpu_hist'] = [round(7 + rnd.random() * 10, 1) for _ in range(60)]
    r['mem_hist'] = [round(54 + rnd.random() * 2, 1) for _ in range(60)]
    tot = 0
    apps = {}
    for d in s['devices']:
        k, ip = d['link'], d['ip4']
        # (no usable connection counters, hardware offload: a device that is neither on this router's own
        # Wi-Fi nor on an access point that shares its counters has no rate, as in normalize.lua)
        if d['rate_src'] == 'flows' and not c['flow_bytes'].get('ok'): d['rate_src'] = None; d.pop('spark_down_mbps', None); d.pop('act', None)
        base = {'192.168.1.11': 190e6, '192.168.1.5': 3e6, '192.168.1.8': 6e6, '192.168.1.13': 1.5e6}.get(ip, 2e4 + rnd.random() * 3e5)
        if d['mac'] in GENERIC_WIRED: base = GENERIC_WIRED[d['mac']][2]
        if d['rate_src']:
            d['down_bps'] = int(base * (0.85 + rnd.random() * .3)); d['up_bps'] = int(d['down_bps'] * .05)
            d['spark_down_mbps'] = [round(base * (0.8 + rnd.random() * .4) / 1e6, 2) for _ in range(30)]
            d['act'] = [round(max(0, (base / 1e6) * (0.2 + rnd.random()) * (1 if rnd.random() < .7 else .1)), 2) for _ in range(96)]
        else: d['down_bps'] = d['up_bps'] = None; base = 0
        tot += base
        if k['type'] == 'wifi' and k.get('signal_dbm') is not None:
            d['sig_hist'] = [k['signal_dbm'] + rnd.randint(-4, 4) for _ in range(96)]
            if not k.get('node') and not OPT.get('no-hostapd'): k['connected_s'] = int(t - T0 + rnd.randint(300, 7000))
        d['name'] = names.get(d['mac']); d['blocked'] = blocked.get(d['mac'], False)
        doms = DOMS.get(ip, []) if logging else []
        a = {}
        for dom, v in doms:
            ap = appof(dom)
            if ap: a[ap] = a.get(ap, 0) + v; apps[ap] = apps.get(ap, 0) + v
        d['dns'] = {'apps': sorted([[n, v] for n, v in a.items()], key=lambda x: -x[1]), 'blocked_today': rnd.randint(0, 40) if AB['on'] else 0}
        if FEATURES['per_device_domains']: d['dns']['domains'] = [[n, v] for n, v in doms]
        ua = [[n, rnd.randint(1, 6) if i < 2 else 0, int(t - (0 if i < 2 else rnd.randint(30, 500))), 0] for i, (n, _) in enumerate(d['dns']['apps'])]
        usites = [['warp.dev', 3], ['akadns.net', 1]] if ip == '192.168.1.5' and flows_ok else []
        umedia = sorted({appof(dom) for dom, _ in doms if any(dom.endswith(s) for s in ('googlevideo.com', 'nflxvideo.net', 'steamcontent.com', 'tb-cdn.pw'))} - {None})
        d['using'] = {'apps': ua if flows_ok else [], 'sites': usites, 'ips': rnd.randint(0, 20) if flows_ok else None,
                      'p2p': [6881, 84] if ip == '192.168.1.11' and flows_ok else None, 'cast': None, 'castto': None}
        if flows_ok:
            d['using']['media'] = umedia
            if c['flow_bytes']['ok'] and d['down_bps'] and ua:
                open_apps = [x[0] for x in ua if x[1] > 0]
                if open_apps:
                    lead_dn = int(d['down_bps'] * 0.85)
                    rates = [[open_apps[0], 'app', lead_dn, int((d['up_bps'] or 0) * 0.5)]]
                    if len(open_apps) > 1 and d['down_bps'] * 0.1 >= 8000:
                        rates.append([open_apps[1], 'app', int(d['down_bps'] * 0.1), int((d['up_bps'] or 0) * 0.2)])
                    if usites and d['down_bps'] * 0.05 >= 8000:
                        rates.append([usites[0][0], 'site', int(d['down_bps'] * 0.05), 4000])
                    d['using']['rates'] = rates
        if d.get('link'): d['link']['latency_ms'] = 1 + len(d.get('flows', [])) % 9
        if not flows_ok: d['flows'] = []
        elif not c['flow_bytes']['ok']: d['flows'] = [f[:3] + [None] + f[4:] for f in d['flows']]
        if ip in MDNS and c['mdns']['ok']: d['mdns'] = MDNS[ip]
    # the Mac is mirroring to the TV over AirPlay
    by = {d['ip4']: d for d in s['devices']}
    if '192.168.1.8' in by and '192.168.1.5' in by and flows_ok:
        tv, mac = by['192.168.1.8'], by['192.168.1.5']
        if tv['down_bps'] is not None: mac['up_bps'] = int(tv['down_bps'] * 1.05)
        tv['using']['cast'] = {'from': mac['mac'], 'kind': 'AirPlay'}; mac['using']['castto'] = {'to': tv['mac'], 'kind': 'AirPlay'}
    s['offline'] = [] if empty else [dict(o, last_seen=int(t - o['ago']), name=names.get(o['mac']), blocked=blocked.get(o['mac'], False)) for o in OFFLINE]
    for o in s['offline']: o.pop('ago')
    vlans_offline(s)
    w = s['wan']
    tot = tot or 2.4e6
    w['down_bps'] = int(tot * 1.02); w['up_bps'] = int(tot * .05)
    w['today_rx_bytes'] = int(48e9 + (t - T0) * 2e7); w['today_tx_bytes'] = int(3.1e9)
    w['spark_down_mbps'] = [round(tot / 1e6 * (0.9 + rnd.random() * .2), 1) for _ in range(60)]
    r['conntrack'] = {'count': 929, 'max': 40960} if flows_ok else None
    if empty:
        s['history'] = {k: {'d': [], 'u': [], 'w': [], 'c': []} for k in SEC}; s['history']['totals'] = {}
    else:
        s['history'] = dict(HIST); s['history']['totals'] = TOT
    s['dns'] = {'source': 'dnsmasq', 'logging': logging,
                'upstream': {'provider': DNS_UP['provider'], 'editable': OPT.get('adguard') is None},
                'today': {'queries': 18402 + int(t - T0), 'cached': 9100, 'forwarded': 6200, 'failed': 12, 'blocked': 1873 if AB['on'] else 0} if logging else
                         {'queries': None, 'cached': None, 'forwarded': None, 'failed': None, 'blocked': None},
                'apps': sorted([[k, v] for k, v in apps.items()], key=lambda x: -x[1])}
    if flows_ok and not empty and rnd.random() < .7 and any(DOMS.get(x['ip4']) for x in s['devices']):
        d = rnd.choice([x for x in s['devices'] if DOMS.get(x['ip4'])])
        dom = rnd.choice(DOMS[d['ip4']])[0]
        FEED.append([int(t), d['ip4'], dom, 'tcp' if rnd.random() < .8 else 'udp', 443, rnd.randint(500, 9_000_000)]); del FEED[:-80]
    s['feed'] = [] if not flows_ok else [f[:5] + [f[5] if c['flow_bytes']['ok'] else None] for f in FEED]
    for store in s['router'].get('storage', []):
        if store['role'] == 'data':
            store['history_days'] = 31
            if os.environ.get('MOCK_INS') == 'year':
                store.update(mode='usb', tier='usb', path='/mnt/sda1/lookout', history_days=365,
                             total_bytes=32000000000, free_bytes=28400000000)
    s['days'] = [] if empty else [time.strftime('%Y-%m-%d', time.localtime(time.time() - i * 86400)) for i in range(364 if os.environ.get('MOCK_INS') == 'year' else 6, -1, -1)]
    s['events'] = [] if empty else [e for e in EVENTS if (OPT['device'] == 'airtel' or e[2] not in ('ssh',)) and not (OPT.get('showcase') and e[2] == 'crash')]
    if c['adblock']['ok']: s['adblock'] = adstate()
    else: s.pop('adblock', None)
    # per-app bytes (phase 8): only while the connection counters are measured usable
    if OPT['device'] == 'generic' and c['flow_bytes']['ok'] and not empty:
        s['app_bytes'] = [['YouTube', 2_400_000_000], ['Netflix', 1_100_000_000], ['Instagram', 380_000_000], ['WhatsApp', 52_000_000]]
        for d in s['devices']:
            if d.get('dns') and d['dns'].get('apps'): d['app_bytes'] = [[n, v * 9_000_000] for n, v in d['dns']['apps'][:3]]
    else: s.pop('app_bytes', None)
    s['sync'] = mock_sync.state_sync() if c['sync']['ok'] else {'sinks': []}
    s['wifi_health'] = {'retry_hist': {'5': [0, 0, 0, 1, 1, 2, 6], '2.4': [0, 0, 0, 0, 0, 0, 1]} if s['radios'] else {}}
    s['health'] = [{'id': 'offload_hides', 'level': 'warn', 'since': int(T0 - 600), 'text': 'Hardware offload is hiding traffic from the counters. Per-app data is estimated.',
                    'fix': 'Settings → Health', 'action': None}] if OPT.get('health') else []
    if OPT.get('dns-silent') and logging and not empty and not OPT.get('ap'):
        s['health'].append({'id': 'dns_silent', 'level': 'warn', 'since': int(T0 - 120),
                            'text': 'Devices are still looking up sites, but app and site activity stopped updating.', 'action': 'setup:features'})
    if REMOTE[0]: s['health'] += REMOTE[0].health()
    s['features'] = dict(FEATURES)   # the Settings switches as in effect (op=features changes them)
    ap_mode(s)
    VPN[0].apply(s)   # caps.vpn, vpn, devices[].vpn, health vpn_down / vpn_missing (dev/mock_vpn.py)
    lookouts(s)
    nodes(s)
    roaming(s)
    if OPT.get('ap') and FEEDING['paired']:   # lookoutd feed.doc: paired, and the main router that read it last (api.lua op=feed)
        s['feeding'] = {'paired': True, 'router': '192.168.1.1', 'last': int(s['ts']) - 3}
    live_feed(s)
    hidden = private_devices | erased_devices
    if hidden:
        ips = {d.get('ip4') for d in s['devices'] if d['mac'] in hidden} - {None}
        s['events'] = [e for e in s['events'] if e[1] not in hidden]
        s['feed'] = [f for f in s['feed'] if f[1] not in ips]
        s['offline'] = [d for d in s['offline'] if d['mac'] not in erased_devices]
        for d in s['devices'] + s['offline']:
            if d['mac'] not in hidden: continue
            if d['mac'] in private_devices: d['private'] = True
            for k in ('first_seen', 'last_seen', 'left_at', 'left_why', 'act', 'sig_hist', 'spark_down_mbps', 'dns', 'flows', 'using', 'app_bytes', 'roams', 'roams_today', 'roam_sig'):
                d.pop(k, None)
    for d in s['devices'] + s['offline']:
        if d.get('private'): d.pop('device_type', None)
        elif d['mac'] in device_types: d['device_type'] = device_types[d['mac']]
    return s
def live_feed(s):
    """--live: what the live join/leave feed adds besides nodes[].live (aplive.lua): a short drop-out on the first
    access point (one Logs line), and an offline device that left Wi-Fi there, with when and why (left_at, left_why;
    its leave line says why)"""
    seed_aps()
    if not OPT.get('live') or not OPT.get('ubus') or not APS or OPT.get('empty'): return
    x = APS[0]
    if x.get('ubus') != 'ok': return
    t = s['ts']; m = AP_STA[0][3][0]
    s['events'] = sorted(s['events'] + [[int(t - 2400), m, 'leave', 'Dropped off Wi-Fi on %s for 9 s, then came back.' % x['name']]])
    o = next((o for o in s['offline'] if o['mac'] == 'f8:ab:05:17:44:94'), None)
    if o:
        o['left_at'], o['left_why'] = o['last_seen'] - 20, 'left'   # (listed DROP_S after the leave)
        s['events'] = sorted(s['events'] + [[o['left_at'] + 20, o['mac'], 'leave', 'Disconnected from Wi-Fi. The device ended the connection.']])
OFFLINE = [{'mac': 'f8:ab:05:17:44:94', 'ip4': '192.168.1.7', 'ago': 5400}, {'mac': '60:32:b1:18:25:30', 'ip4': '192.168.1.3', 'ago': 20000}]
AB = {'on': False, 'deny': [], 'since': 0, 'allow': ['spclient.wg.spotify.com']}
DNS_UP = {'provider': 'cloudflare'}
ABTOP = [['googleads.g.doubleclick.net', 412], ['app-measurement.com', 298], ['graph.facebook.com', 0], ['ads.mopub.com', 141], ['analytics.tiktok.com', 96], ['securepubads.g.doubleclick.net', 77], ['data.mistat.xiaomi.com', 61]]
def adstate():
    managed = OPT.get('adguard') is None
    mine = bool(OPT.get('adguard-mine'))
    on = AB['on'] or not managed or mine; busy = on and time.time() - AB['since'] < 4 and not mine
    top = [x for x in ABTOP if x[1] and x[0] not in AB['allow']]
    s = {'on': on, 'managed': managed, 'busy': busy, 'count': 0 if busy or not on else ((290542 if OPT.get('adguard-extra') else 202849) if mine else 80608) - len(AB['allow']), 'updated': int(time.time() - 3 * 3600),
         'blocked_today': 1873 if on and not busy else 0, 'top': top if on and not busy else [], 'deny': AB['deny'], 'allow': AB['allow'] if managed else [], 'msg': None,
         'link': 'http://192.168.1.1:3000' if mine or not managed else None}
    if mine or not managed: s['engine'] = 'adguard'
    if mine:
        s['lists'] = ['AdGuard DNS filter'] + (['StevenBlack Unified'] if OPT.get('adguard-extra') else [])
        s['extra_list'] = bool(OPT.get('adguard-extra')); s['rss_bytes'] = (131 if OPT.get('adguard-extra') else 82) * 1048576
    if not mine and managed and not OPT.get('no-adguard') and not OPT.get('adguard-url'):
        low = bool(OPT.get('adguard-lowmem'))
        s['adguard'] = {'can': not low, 'why': 'memory' if low else None, 'download_bytes': 11706936, 'installed_bytes': 33761293, 'free_bytes': 106325606,
                        'mem_bytes': 80 * 1048576, 'mem_free_bytes': (71 if low else 178) * 1048576, 'mem_need_bytes': 120 * 1048576}
    return s
def adguard_connection(a):
    action = a['action']
    if OPT.get('ap') or OPT.get('adguard-mine'):
        if action != 'status': return 400, {'error': 'adguard_unsupported'}
        return 200, {'ok': True, 'state': 'unsupported' if OPT.get('ap') else 'managed'}
    if action == 'connect':
        failed = {k: v for k, v in OPT.get('adguard-failed', {}).items() if v['until'] > time.time()}
        count = failed.get(a['url'], {}).get('count', 0)
        if count >= 3 or (not count and len(failed) >= 8): return 400, {'error': 'adguard_wait'}
        if a['wrong']:
            failed[a['url']] = dict(count=count + 1, until=time.time() + 900)
            OPT['adguard-failed'] = failed
            return 400, {'error': 'adguard_wait' if count >= 2 else 'adguard_auth'}
        if urlparse(a['url']).hostname == 'untrusted.lan': return 400, {'error': 'adguard_tls'}
        OPT.pop('adguard-failed', None)
        OPT['adguard-url'] = a['url']
    elif action == 'disconnect':
        OPT.pop('adguard-failed', None)
        OPT.pop('adguard-url', None)
    url = OPT.get('adguard-url')
    if url:
        if action == 'status' and urlparse(url).hostname == 'expired.lan':
            return 200, {'ok': True, 'state': 'unavailable', 'url': url, 'reason': 'adguard_auth'}
        if action == 'status' and urlparse(url).hostname == 'offline.lan':
            return 200, {'ok': True, 'state': 'unavailable', 'url': url, 'reason': 'adguard_unreachable'}
        return 200, {'ok': True, 'state': 'connected', 'url': url, 'version': 'v0.107.60',
                     'protection': True, 'filtering': True, 'rules': adstate()['count'] if OPT.get('adguard') else 202849, 'lists': 1}
    if OPT.get('adguard-interrupted'): return 200, {'ok': True, 'state': 'interrupted', 'retry': True}
    if OPT.get('adguard'): return 200, {'ok': True, 'state': 'detected', 'url': 'http://127.0.0.1:3000'}
    return 200, {'ok': True, 'state': 'absent'}

WRITES = ('adguard_connection', 'rename', 'block', 'unblock', 'device_privacy', 'erase_history', 'capture', 'adblock', 'adblock_update', 'adblock_allow', 'adblock_deny', 'reset_all', 'wifi_save', 'wifi_del',
          'features', 'sync_client', 'sync_apply', 'sync_remove', 'sync_test', 'chan_set', 'peer_confirm', 'ap_add', 'ap_rename', 'ap_addr', 'ap_remove',
          'ap_setup', 'ap_check', 'ap_probe', 'ap_unlink', 'ap_pair', 'feed_pair', 'feed_unpair',
          'geo_update', 'adguard_install', 'adguard_remove', 'adguard_login', 'update_check', 'update_install', 'adguard_drop_list', 'dns_provider',
          'vpn_device', 'vpn_conn', 'vpn_apply', 'vpn_job', 'vpn_keygen', 'vpn_adopt')
def write(op, a):
    """(status, body) of a write whose arguments passed mock_spool.validate (actions.lua's answers)."""
    if op in ('wifi_save', 'wifi_del'): return 200, wifi(op, a)
    if op == 'chan_set': return mock_channels.change(a, OPT)   # dev/mock_channels.py
    if op == 'peer_confirm': return confirm(a)
    if op.startswith('vpn_'): return VPN[0].write(op, a)   # dev/mock_vpn.py
    if op.startswith('ap_'): return ap_write(op, a)
    if op in ('feed_pair', 'feed_unpair'):   # actions.lua H.feed_pair: only on an access point
        if op == 'feed_pair' and not OPT.get('ap'): return 400, {'error': 'router_mode'}
        FEEDING['paired'] = op == 'feed_pair'; FEEDING['last'] = None
        return 200, {'ok': True, 'paired': FEEDING['paired']}
    if op.startswith('sync_'): return mock_sync.route(op, a, FEATURES, len(FX['devices']))
    if op == 'features':   # Settings switches
        if 'update_check' in a['set']: mock_update.S['auto'] = a['set'].pop('update_check')
        FEATURES.update(a['set']); return 200, {'ok': True, 'features': FEATURES | {'update_check': mock_update.S['auto']}}
    if op == 'geo_update': OPT['no-geo'] = None; return 200, {'ok': True}
    if op == 'update_check': return mock_update.check()   # dev/mock_update.py
    if op == 'update_install': return mock_update.install()
    if op == 'adguard_connection': return adguard_connection(a)
    if op == 'adguard_install':
        if OPT.get('adguard-url') or OPT.get('adguard'): return 400, {'error': 'adguard_configured'}
        if OPT.get('no-adguard'): return 400, {'error': 'adguard_flash'}
        OPT.pop('adguard-interrupted', None)
        time.sleep(2); OPT['adguard-mine'] = True; AB['on'] = True; return 200, {'ok': True, 'user': 'lookout', 'link': 'http://192.168.1.1:3000'}
    if op == 'adguard_remove':
        if not OPT.get('adguard-mine'): return 400, {'error': 'adguard_not_managed'}
        time.sleep(1); OPT['adguard-mine'] = None; AB['since'] = time.time(); return 200, {'ok': True}
    if op == 'adguard_drop_list':
        if not OPT.get('adguard-mine'): return 400, {'error': 'adguard_not_managed'}
        OPT['adguard-extra'] = None; return 200, {'ok': True}
    if op == 'adguard_login':
        if not OPT.get('adguard-mine'): return 400, {'error': 'adguard_not_managed'}
        return 200, {'ok': True, 'user': 'lookout', 'pass': 'mock-password-not-real', 'link': 'http://192.168.1.1:3000'}
    if op == 'dns_provider':
        if OPT.get('ap'): return 400, {'error': 'this is an access point: the main router does that'}
        if OPT.get('adguard'): return 400, {'error': 'dns_adguard_readonly'}
        DNS_UP['provider'] = a['provider']
        return 200, {'ok': True, 'provider': DNS_UP['provider']}
    if op.startswith('adblock') and OPT.get('adguard'): return 400, {'error': 'the ad blocker is managed by AdGuard Home'}
    if op == 'adblock': AB['on'] = a['on']; AB['since'] = time.time(); return 200, {'ok': True, 'on': AB['on']}
    if op == 'adblock_update': return 200, {'ok': True}
    if op == 'reset_all':
        erased_devices.update(x['mac'] for x in FX['devices'] + FX.get('offline', []))
        return 200, {'ok': True}
    if op == 'adblock_deny':
        d = a['domain']
        AB['deny'] = [x for x in AB['deny'] if x != d] + ([d] if a.get('block', True) else [])
        return 200, {'ok': True}
    if op == 'adblock_allow':
        d = a['domain']; AB['allow'] = [x for x in AB['allow'] if x != d] + ([d] if a.get('allow', True) else []); return 200, {'ok': True}
    m = a['mac']
    if op == 'device_privacy':
        if a['enabled']: private_devices.add(m)
        else: private_devices.discard(m)
        return 200, {'ok': True, 'private': a['enabled']}
    if op == 'erase_history':
        erased_devices.add(m)
        return 200, {'ok': True}
    if op == 'rename':
        if 'icon' in a:
            if a['icon']:
                if sum(len(v) for k, v in device_icons.items() if k != m) + len(a['icon']) > 256 * 1024:
                    return 400, {'error': 'icons_full'}
                device_icons[m] = a['icon']
            else: device_icons.pop(m, None)
        names[m] = a.get('name') or None
        if a.get('device_type') == 'auto': device_types.pop(m, None)
        elif a.get('device_type'): device_types[m] = a['device_type']
        return 200, {'ok': True, 'name': a.get('name', '')}
    if op in ('block', 'unblock') and OPT.get('no-block'): return 400, {'error': 'blocking is not available on this router'}
    if op == 'capture' and OPT.get('no-capture'): return 400, {'error': 'tcpdump is not installed'}
    # without an address only a router that reads every network captures (by MAC); the vendor firmware and an access point refuse
    if op == 'capture' and not a.get('ip') and (OPT['device'] != 'generic' or OPT.get('ap')): return 400, {'error': 'ip'}
    if op == 'block': blocked[m] = True; return 200, {'ok': True, 'blocked': True}
    if op == 'unblock': blocked.pop(m, None); return 200, {'ok': True, 'blocked': False}
    caps[m] = time.time(); return 200, {'ok': True, 'ready_in': 31}
class H(SimpleHTTPRequestHandler):
    def __init__(self, *a, **k): super().__init__(*a, directory=WWW, **k)
    def log_message(self, *a): pass
    def end_headers(self):   # restarting with other switches (--no-icons) must not be hidden by the browser cache
        self.send_header('Cache-Control', 'no-store'); super().end_headers()
    def j(self, code, obj, extra=None):
        b = json.dumps(obj).encode(); self.send_response(code); self.send_header('Content-Type', 'application/json'); self.send_header('Content-Length', str(len(b)))
        for k, v in (extra or {}).items(): self.send_header(k, v)
        self.end_headers(); self.wfile.write(b)
    def auth(self):
        ck = self.headers.get('Cookie', '')
        return f'lookout_key={KEY}' in ck or f'nd_key={KEY}' in ck  # nd_key: rename-shim, one release
    def route(self, method):
        u = urlparse(self.path)
        if u.path.startswith('/lt/'):   # stands in for the history Worker (worker/src/index.ts)
            if os.environ.get('MOCK_LT') == 'none': return self.j(404, {'error': 'not found'})
            H = LT.get('h') or LT.setdefault('h', ins(200, 30))
            ks = sorted(H['days'])
            if u.path == '/lt/hello': return self.j(200, {'n': len(ks), 'first': ks[0], 'last': ks[-1]})
            if u.path == '/lt/days':
                f = parse_qs(u.query).get('from', [''])[0]; time.sleep(.6)
                return self.j(200, {'days': {k: v for k, v in H['days'].items() if k >= f}, 'out': [[int(time.time()) - 86400 * 120, int(time.time()) - 86400 * 120 + 1500, 'drop', 'line']]})
            return self.j(404, {})
        if not u.path.startswith('/api/'):
            if method != 'GET': return self.j(405, {})
            # a page address (/devices, /settings) is the dashboard, like uhttpd's -E /index.html on the router
            if '.' not in u.path and not os.path.isfile(os.path.join(WWW, u.path.lstrip('/'))): self.path = '/index.html' + (('?' + u.query) if u.query else '')
            return super().do_GET()
        if u.path.startswith('/api/setup/'):   # first-run wizard (plan 16.9), dev/mock_setup.py
            def body():
                n = int(self.headers.get('Content-Length', 0) or 0); return json.loads(self.rfile.read(n) or b'{}')
            return mock_setup.route(self, SETUP[0], method, u.path, parse_qs(u.query), body, self.auth())
        if SETUP[0].state != 'complete': return self.j(403, {'error': 'setup'})   # until setup is applied only /api/setup/* answers
        if u.path.startswith('/api/remote/'):   # Settings → Remote access (lib/lookout/remote/api.lua), dev/mock_remote.py
            name = u.path[len('/api/remote/'):]
            if name != 'probe':
                if method == 'POST' and self.headers.get('X-Lookout') != '1' and not (self.headers.get('Content-Type') or '').lower().startswith('application/json'): return self.j(403, {'error': 'header'})
                if not self.auth(): return self.j(401, {'error': 'key'})
            def rbody():
                n = int(self.headers.get('Content-Length', 0) or 0); return json.loads(self.rfile.read(n) or b'{}')
            if name == 'job' and method == 'GET':   # a VPN setup job runs through the same job path (remote/jobs.lua)
                r = VPN[0].job_answer(parse_qs(u.query).get('id', [''])[0])
                if r: return self.j(*r)
            return mock_remote.route(self, REMOTE[0], method, name, parse_qs(u.query), rbody)
        q = parse_qs(u.query); op = q.get('op', ['state'])[0]
        if method == 'POST' and self.headers.get('X-Lookout') != '1' and not (self.headers.get('Content-Type') or '').lower().startswith('application/json'): return self.j(403, {'error': 'header'})
        if op == 'metrics':   # the Prometheus scrape (sync/metrics.lua): its own bearer token, never the cookie
            if not any(x['type'] == 'metrics' and x.get('enabled') for x in mock_sync.S['sinks']): return self.j(404, {'error': 'metrics are off (Settings → Cloud sync)'})
            return self.j(401, {'error': 'token'})
        if op == 'feed':   # what lookout on an access point answers its main router (api.lua feed): only to a caller on its LAN
            if method != 'GET': return self.j(405, {'error': 'GET'})
            return self.j(404, {'error': 'not found'})
        if op == 'hello':   # what one lookout answers another (lib/lookout/peers.lua): only to a caller on its LAN, which the Mac's loopback is not
            if method != 'GET': return self.j(405, {'error': 'GET'})
            return self.j(404, {'error': 'not found'})
        if op in ('login', 'logout'):   # like api.lua: the key never lives in a script-readable cookie
            if method != 'POST': return self.j(405, {'error': 'POST'})
            n = int(self.headers.get('Content-Length', 0) or 0); body = json.loads(self.rfile.read(n) or b'{}')
            if op == 'logout': return self.j(200, {'ok': True}, {'Set-Cookie': 'lookout_key=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict'})
            ok = body.get('key') == KEY or (body.get('handoff') == HANDOFF[0] and HANDOFF[0] != '')
            if body.get('handoff') == HANDOFF[0]: HANDOFF[0] = ''
            if not ok: time.sleep(1); return self.j(401, {'error': 'key'})
            return self.j(200, {'ok': True}, {'Set-Cookie': f'lookout_key={KEY}; Path=/; Max-Age=31536000; HttpOnly; SameSite=Strict'})
        if not self.auth(): return self.j(401, {'error': 'key'})
        if op == 'result':   # a queued write's outcome (--queue)
            i = q.get('id', [''])[0]
            if not re.fullmatch(r'[A-Za-z0-9-]{1,64}', i): return self.j(400, {'error': 'id'})
            r = mock_spool.result(i)
            return self.j(*r) if r else self.j(202, {'queued': i})
        if op == 'device_icons':
            if method != 'GET': return self.j(405, {'error': 'GET'})
            return self.j(200, {'icons': device_icons})
        if op == 'state':   # api.lua adds the device that asks
            doc = json.load(open(OPT['state'])) if OPT.get('state') else state()
            return self.j(200, doc | {'you': {'ip': '192.168.1.9', 'mac': '7e:29:99:fd:af:e5'}})
        if op == 'wifi': return self.j(200, wifi(op, {}))
        if op == 'update':   # lib/lookout/update.lua view() of the last check (dev/mock_update.py)
            if method != 'GET': return self.j(405, {'error': 'GET'})
            if mock_update.down(): return self.j(503, {})   # lookout is restarting
            return self.j(200, mock_update.view())
        if op == 'vpn':   # the VPN page's reader (vpn/api.lua): the check, the running job, the last one
            if method != 'GET': return self.j(405, {'error': 'GET'})
            return self.j(200, VPN[0].status())
        if op == 'channels': return self.j(200, mock_channels.channels(dict(OPT, own_nets=own_nets())))   # dev/mock_channels.py
        if op == 'perf': return self.j(200, mock_perf.perf(OPT) if FEATURES['performance'] else {'v': 1, 'disabled': True})   # dev/mock_perf.py
        if op == 'history':   # the router reading old days back from a libSQL destination (sync/admin.lua)
            f = q.get('from', [''])[0]
            if not re.fullmatch(r'\d{4}-\d\d-\d\d', f): return self.j(400, {'error': 'from=YYYY-MM-DD'})
            if not any(x['type'] == 'libsql' and x['enabled'] for x in mock_sync.S['sinks']): answer = (404, {'error': 'no libSQL destination'})
            else:
                H = LT.get('h') or LT.setdefault('h', ins(200, 30)); time.sleep(.4)
                answer = (200, {'days': {k: v for k, v in H['days'].items() if k >= f}, 'out': []})
            return self.j(202, {'queued': mock_spool.submit(answer)}) if OPT.get('queue') else self.j(*answer)
        if op in ('sync', 'history_hello'): return self.j(*mock_sync.route(op, {'known_client': q.get('known_client', [''])[0]}, FEATURES, len(FX['devices'])))
        if op == 'remote':   # lib/lookout/remote_status.lua: read only
            if not OPT.get('remote'): return self.j(200, {'managed': False, 'tailscale': {'installed': False, 'running': False}, 'cloudflare': {'installed': False, 'running': False}})
            return self.j(200, {'managed': False,
                'tailscale': {'installed': True, 'running': True, 'rss_kb': 24576, 'state': 'Running', 'version': '1.80.3', 'name': 'home-router.tail1234.ts.net', 'ip4': '100.101.102.103'},
                'cloudflare': {'installed': True, 'running': True, 'rss_kb': 30112, 'connections': 4, 'version': '2025.1.0'}})
        if op in ('ins', 'ins_archive'):
            archive = op == 'ins_archive'
            start = q.get('from', [''])[0]
            if archive and not re.fullmatch(r'\d{4}-\d\d-\d\d', start): return self.j(400, {'error': 'from=YYYY-MM-DD'})
            year = os.environ.get('MOCK_INS') == 'year'
            if archive and not year: return self.j(503, {'error': 'storage_read'})
            if os.environ.get('MOCK_INS') == 'none' or OPT.get('empty'): return self.j(404, {'error': 'no insights yet'})
            if archive:
                if 'usb' not in LT: LT['usb'] = ins(365, 33)['days']
                days = LT['usb']
                keys = sorted(k for k in days if k >= start)
                o = {'days': {k: days[k] for k in keys[:31]}, 'out': []}
                if len(keys) > 31: o['next'] = keys[31]
            else:
                o = ins()
                if year: o.update(local_days=365, archive=True)
            for m in erased_devices:
                for d in o['days'].values():
                    d.get('dev', {}).pop(m, None)
                    d.get('geo', {}).get('dg', {}).pop(m, None)
                o.get('now', {}).get('dg', {}).pop(m, None)
            if q.get('map', [''])[0] == '1':   # pretend a location check: 30 servers, one every 2 s, from the first map request
                PQ.setdefault('t0', time.time()); k = min(30, int((time.time() - PQ['t0']) / 2))
                o['pq'] = {'todo': 30 - k, 'done': k, 't': int(time.time()), 't0': int(PQ['t0'])}
            return self.j(200, o)
        if op == 'doctor':   # the collector's doctor report (plan 16.3), here the setup scenario's checks
            if OPT.get('empty'): return self.j(404, {'error': 'no doctor report yet'})
            return self.j(200, {'v': 1, 'checks': SETUP[0].checks(), 'router': SETUP[0].sc['router']})
        if op == 'day':
            d = q.get('date', [''])[0]
            if not re.fullmatch(r'\d{4}-\d\d-\d\d', d): return self.j(400, {'error': 'date'})
            if d == '2026-11-29': return self.j(404, {'error': 'no data for that day'})
            r = random.Random(d); dev = {}
            for x in FX['devices']:
                doms = DOMS.get(x['ip4'], [])
                app = {}
                for k, v in doms:
                    ap = appof(k)
                    if ap: app[ap] = app.get(ap, 0) + v * r.randint(5, 40)
                dev[x['mac']] = {'b': int(r.random() * 9e9), 'q': r.randint(50, 9000), 'dom': {k: v * r.randint(5, 40) for k, v in doms} if FEATURES['per_device_domains'] else {}, 'app': app}
                rec = dev[x['mac']]
                if app: rec['ab'] = {name: queries * 12000 for name, queries in app.items()}
                if FEATURES['per_device_domains'] and doms:
                    ts = min(int(time.time()) - 60, int(time.mktime(time.strptime(d, '%Y-%m-%d'))) + 43200)
                    rec['flw'] = [[ts - i * 90, appof(k) or '', k, '203.0.113.' + str(i + 1), 'tcp', 443, v * 5000, v * 400] for i, (k, v) in enumerate(doms[:10])]
            if d != '2026-12-03':
                dev['f8:ab:05:17:44:94'] = {'b': 12_000_000, 'q': 40, 'dom': [], 'app': []}
            if d == '2026-12-04':
                dev['02:00:5e:10:00:99'] = {'b': 9_000_000, 'q': 0, 'dom': [], 'app': []}
            if OPT.get('ap'):   # an access point measures its Wi-Fi devices only, and sees no lookups
                radio = {x['mac'] for x in FX['devices'] if (x.get('link') or {}).get('type') == 'wifi'}
                dev = {m: {'b': v['b'], 'q': 0, 'dom': {}, 'app': {}} for m, v in dev.items() if m in radio}
            for m in erased_devices: dev.pop(m, None)
            return self.j(200, {'day': d, 'dev': dev, 'rx': int(r.random() * 6e10), 'tx': int(r.random() * 5e9), 'dns': r.randint(9000, 40000)})
        if op == 'pcap':
            m = mock_spool.mac(q.get('mac', [''])[0])[0]
            if not m: return self.j(400, {'error': 'mac'})
            if m not in caps: return self.j(404, {'error': 'no capture'})
            b = bytes.fromhex('d4c3b2a1020004000000000000000000ffff000001000000')
            self.send_response(200); self.send_header('Content-Type', 'application/vnd.tcpdump.pcap'); self.send_header('Content-Disposition', f'attachment; filename="{m.replace(":","")}.pcap"'); self.end_headers(); self.wfile.write(b); return
        if method != 'POST': return self.j(405, {'error': 'POST required'})
        n = int(self.headers.get('Content-Length', 0) or 0); body = json.loads(self.rfile.read(n) or b'{}')
        if op == 'vpn_plan': return self.j(200, VPN[0].plan(body))   # a reader (vpn/api.lua): what adding or fixing a connection changes
        if op in WRITES:   # like api.lua's act(): checked, then run (or queued with --queue)
            clean, why = mock_spool.validate(op, {'set': body} if op == 'features' else body)
            if clean is None: return self.j(400, {'error': why})
            answer = write(op, clean)
            return self.j(202, {'queued': mock_spool.submit(answer)}) if OPT.get('queue') or op in ('device_privacy', 'erase_history') else self.j(*answer)
        r = mock_sync.route(op, body, FEATURES, len(FX['devices'])) if op in ('sync_preview', 'sync_estimate') else None
        return self.j(*r) if r else self.j(400, {'error': 'op'})
    def do_GET(self): self.route('GET')
    def do_POST(self): self.route('POST')
if __name__ == '__main__':
    port = configure(sys.argv[1:]) or 8765
    on = ' '.join(f'--{k}' for k in OPT if k != 'device')
    print(f'http://127.0.0.1:{port}/  (key: {KEY})  device={OPT["device"]} {on}', flush=True)
    if OPT.get('setup'): print(f'setup: http://127.0.0.1:{port}/#setup={mock_setup.PRETTY_CODE}', flush=True)
    ThreadingHTTPServer(('127.0.0.1', port), H).serve_forever()
