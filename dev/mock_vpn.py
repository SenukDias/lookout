"""The VPN page and per-device VPN routing for dev/mock.py (router/lib/lookout/vpn.lua, vpn/handlers.lua,
vpn/setup.lua, vpn/api.lua). Stateful: connections, which devices use them, the WireGuard install and the
jobs, whose steps move on a second or so at a time (GET /api/remote/job?id=, the remote-access job path).
Start state with mock.py --vpn[=mode] (a bare --vpn implies --device generic):

  up        one connection (Home VPN, nl.example.net) up, three devices on it: the TV, the Mac with its
            own "use normal connection", and the desktop, offline (the default of a bare --vpn)
  down      that connection down 12 minutes: the TV and the desktop have no internet, the Mac is on the
            normal connection; health item vpn_down
  stalled   up but the server stopped answering 4 minutes ago (last contact 7 minutes ago); vpn_down
  2         two connections (Home VPN, and Office, which sends lookups through the VPN), devices on both
  setup     no connection yet, a setup job mid-way: the check done, Install WireGuard running for 30 s,
            then the network restart and the rest; it ends connected with Home VPN
  firewall  Home VPN needs a firewall change (needs_firewall)
  missing   WireGuard gone after a firmware upgrade: Home VPN "missing"; health item vpn_missing
  other     as up, and another tool also chooses connections for devices (vpn.other, from the router's check)
  rules     as up, but the router's firewall refused the VPN part (vpn.lua V.failed) 3 minutes ago: the
            devices on it report blocked or direct by their choice; health item vpn_rules
  noflush   as up, but the router has no way to delete a device's open connections (caps.vpn.flush false:
            no /proc/net/nf_conntrack flush, no conntrack tool), so the add-devices step says they may stay
            on the normal connection for a few minutes
  multiwan  a multi-WAN balancer is enabled and no connection exists: caps.vpn { ok: false, why:
            marks_in_use } (the page's "another tool" sentence); the check says ok false, other and
            multiwan true, and a setup job fails at its check with marks_in_use
  outside   as up, and two tunnels set up outside lookout: Office (a tunnel, tun0, up, the iPad on it)
            and Lab (WireGuard wg0, down 20 minutes, the PS5 on it with no internet)
  exit      as up, and Lisbon, a Tailscale exit node (lisbon-pi), up with the PS5 on it; Tailscale has
            three exit nodes (berlin offline)
  tunnels   no connection yet, WireGuard not installed (the empty state); the router found four tunnels
            (tun0 and wg0 usable, tap0 needs a gateway, tun1 is a server) and Tailscale has three exit nodes:
            the Add dialog's other two ways
  exitnone  no connection, no tunnel found, no Tailscale of lookout's: both of those ways' empty states
  exitoff   as exit, but Tailscale is off on the router: Lisbon is down (why ts_off), the card points to remote access
  exitother as tunnels, but another tool chooses connections for devices: the exit-node way says why it
            offers none (ts.why other_routing), and an adopt of an exit node fails at its check
Every mode where the VPN works has caps.vpn.flush "proc" (the OpenWrt kernel's conntrack flush file).
Without --vpn: --device generic has no connection (the empty state, WireGuard not installed); the Airtel
profile is caps.vpn { ok: false, why: needs_nftables } and every VPN write is 400 vpn_unsupported; --ap
is why ap_mode and the access point sentence; --empty has no connection whatever --vpn says.

A setup job (POST op=vpn_apply) ends by the server it was given (conf.endpoint_host):
  quiet.example.net           saved, but no handshake: the contact step "warn", result contact false,
                              the connection "connecting" (the soft end)
  fail-<code>.example.net     fails with that job error on its step and leaves nothing behind; <code>
                              with - for _: no-space clock no-lan-zone offline no-pkg zone-conflict
                              (the check), install, no-proto (the network restart), iface, firewall
  anything else               connected
The consents the plan asks for must be given, or the job fails at the check (consent). No key is kept:
a private key only becomes has_key.

POST op=vpn_adopt { name, dev | exit, down?, dns?, dns4?, consents } uses a tunnel from op=vpn's tunnels or an
exit node from its ts.nodes (vpn/setup.lua adopt): a tunnel in no firewall zone asks for fw_zone, an exit node
for fw_forward (Tailscale's zone is remote access's); berlin, offline, ends with the contact step "warn".
Restart of a tunnel set up outside lookout is 400 outside; its Remove has no uninstall step."""
import time, hashlib, base64

AP_MODE = 'this is an access point: the main router does that'
MODES = ['up', 'down', 'stalled', '2', 'setup', 'firewall', 'missing', 'other', 'noflush', 'multiwan', 'rules', 'outside', 'exit', 'tunnels', 'exitnone',
         'exitoff', 'exitother']
MAX, MAX_DEVS = 4, 64

TV, MAC, DESKTOP, IPAD, PS5 = '38:9b:73:a5:4d:ca', '62:be:31:20:1e:69', 'f8:ab:05:17:44:94', 'd6:49:3c:9d:5c:34', 'b4:0a:d8:5e:19:62'
HOME = {'id': 'c1', 'name': 'Home VPN', 'kind': 'wireguard', 'owned': True, 'server': 'nl.example.net', 'ip4': '10.2.0.2',
        'down': 'block', 'dns': False, 'dns4': ['10.2.0.1'], 'has_key': True}
# devices[].fwd (portfwd.lua, sent while a connection exists): the TV (on Home VPN) has the owner's Plex forward,
# the PS5 (not on it in most modes: the picker's note) ports a game opened by itself
FWD = {TV: [{'proto': 'tcp', 'port': 32400, 'name': 'Plex'}],
       PS5: [{'proto': 'both', 'port': 3074, 'name': 'Call of Duty', 'upnp': True}, {'proto': 'udp', 'port': 3478, 'last': 3479, 'name': 'PS5', 'upnp': True}]}
# set up outside lookout (vpn/tunnels.lua find, vpn/setup.lua adopt): what the router's check found, and Tailscale's
# exit nodes (its status --json Peer map, ExitNodeOption)
TUNNELS = [{'dev': 'tun0', 'iface': 'vpn', 'kind': 'tunnel', 'zone': 'vpn', 'up': True, 'ok': True, '_fw': 'forward'},
           {'dev': 'wg0', 'iface': 'wg0', 'kind': 'wireguard', 'up': True, 'ok': True, '_fw': 'zone'},
           {'dev': 'tap0', 'kind': 'tunnel', 'up': True, 'ok': False, 'why': 'not_p2p'},
           {'dev': 'tun1', 'kind': 'tunnel', 'up': True, 'ok': False, 'why': 'server'}]
NODES = [{'ip': '100.90.1.2', 'name': 'lisbon-pi', 'online': True}, {'ip': '100.90.1.7', 'name': 'office-mac', 'online': True},
         {'ip': '100.90.1.3', 'name': 'berlin', 'online': False}]
OFFICE = {'id': 'c2', 'name': 'Office', 'kind': 'wireguard', 'owned': True, 'server': 'vpn.office.example.net', 'ip4': '10.8.0.14',
          'down': 'direct', 'dns': True, 'dns4': ['10.8.0.1'], 'has_key': True}
# wireguard-tools and what it pulls in, as a dry run on 25.12 reports them (platform.lua dry_run)
INSTALL = {'pkg': 'wireguard-tools', 'manager': 'apk', 'download_bytes': 71680, 'installed_bytes': 204800,
           'packages': [{'name': 'kmod-udptunnel4', 'version': '6.12.31-r1'}, {'name': 'kmod-udptunnel6', 'version': '6.12.31-r1'},
                        {'name': 'kmod-crypto-lib-chacha20poly1305', 'version': '6.12.31-r1'}, {'name': 'kmod-crypto-lib-curve25519', 'version': '6.12.31-r1'},
                        {'name': 'kmod-wireguard', 'version': '6.12.31-r1'}, {'name': 'wireguard-tools', 'version': '1.0.20250521-r1'}]}

# vpn/setup.lua steps(): id, text, seconds it takes in the mock
TEXT = {'check': 'Check this router', 'install': 'Install WireGuard', 'network': 'Restart the network', 'conn': 'Add the connection',
        'firewall': 'Change the firewall', 'contact': 'Wait for the VPN server', 'devices': 'Move its devices to the normal connection',
        'uninstall': 'Uninstall WireGuard'}
SECS = {'install': 3, 'network': 3, 'contact': 2, 'uninstall': 2}
def steps(verb, args):
    st = lambda i, t=None: {'id': i, 'text': t or TEXT[i], 'status': 'pending'}
    if verb == 'apply': return [st('check'), st('install'), st('network'), st('conn', 'Save the connection' if args.get('id') else None), st('firewall'), st('contact')]
    if verb == 'reinstall': return [st('check'), st('install'), st('network'), st('conn', 'Start the connections'), st('contact')]
    if verb == 'firewall': return [st('check'), st('firewall', 'Change the firewall')]
    if verb == 'restart':
        if args.get('exit'): return [st('conn', 'Choose the exit node again'), st('contact', 'Wait for the exit node')]
        return [st('conn', 'Restart the connection'), st('contact')]
    if verb == 'disable': return [st('conn', 'Turn off the connection')]
    if verb == 'enable':
        if args.get('exit'): return [st('conn', 'Turn on the exit node'), st('contact', 'Wait for the exit node')]
        if args.get('outside'): return [st('conn', 'Turn on the connection')]
        return [st('conn', 'Turn on the connection'), st('contact')]
    if verb == 'adopt':
        if args.get('exit'): return [st('check'), st('firewall', 'Change the firewall'), st('conn', 'Use the exit node'), st('contact', 'Wait for the exit node')]
        return [st('check'), st('firewall', 'Change the firewall'), st('conn', 'Start using the tunnel')]
    if verb == 'remove' and args.get('outside'):
        return [st('devices'), st('firewall', 'Undo the firewall change'), st('conn', 'Stop using the exit node' if args.get('exit') else 'Stop using the tunnel')]
    if verb == 'remove': return [st('devices'), st('firewall', 'Undo the firewall change'), st('conn', 'Remove the connection'), st('uninstall')]
    return []
NO_CONTACT = "The VPN server hasn't answered yet. Check the configuration with your provider."
# vpn/setup.lua why_text: why a check refused
def why_text(why):
    return {'vendor_firmware': "This router's firmware can't add packages, so lookout can't set up a VPN connection here.",
            'needs_nftables': "This router's firmware can't send single devices through a VPN. lookout can do that on routers that run OpenWrt 24.10 or newer.",
            'marks_in_use': "Another tool on this router already chooses the connection each device uses, and lookout can't work alongside it. The VPN page stays off while that tool is on.",
            'clock': "The router's clock is wrong, so downloads and the VPN itself would fail. Check System → Time, then check again.",
            'no_space': "There isn't enough free storage for WireGuard (about 200 KB). Free up space, then check again.",
            'offline': "Couldn't reach the package server. Check the router's internet connection, then check again.",
            'no_pkg': "Your firmware's package list doesn't include WireGuard, so lookout can't install it here.",
            'no_lan_zone': 'lookout can\'t find your home network in the firewall (it looks for a zone named "lan"), so it can\'t tell which devices may use a VPN.'}.get(why, f"Couldn't check this router ({why}). Try again.")
# a failed job (fail-<code>.example.net): the step it fails on and the sentence on that step
FAIL = {'install': ('install', "Couldn't install WireGuard. Check the router's internet connection and try again."),
        'no_proto': ('network', "The router's network didn't pick up WireGuard after the restart. Restart the router, then try again."),
        'iface': ('conn', "The router couldn't start this connection. Check the configuration from your provider and try again."),
        'firewall': ('firewall', "The firewall didn't accept the change, so lookout put it back as it was."),
        'zone_conflict': ('check', 'Your firewall already has its own settings for this connection (zone "vpn"), so lookout leaves it as it is. Take the connection out of that zone, then try again.'),
        'exit_set': ('conn', "Tailscale didn't accept this exit node. Check that this router may use exit nodes in your Tailscale network, then try again.")}
for _w in ('no_space', 'clock', 'no_lan_zone', 'offline', 'no_pkg', 'marks_in_use'): FAIL[_w] = ('check', why_text(_w))

def kb(b): return f'{-(-b // 1024)} KB'
def pubkey(seed): return base64.b64encode(hashlib.sha256(seed.encode()).digest()).decode()


class Vpn:
    def __init__(self, mode=None, unsupported=None, empty=False):
        """mode: one of MODES or None (no connection); unsupported: None, 'needs_nftables' or 'ap_mode'."""
        if mode is not None and mode not in MODES: raise SystemExit('mock.py: --vpn is one of ' + ' '.join(MODES))
        self.why = unsupported
        # a multi-WAN balancer (lookoutd multiwan(), vpn/setup.lua M.other): with no connection, caps say marks_in_use
        self.multiwan = mode == 'multiwan' and not unsupported
        self.mode = None if empty or unsupported or self.multiwan else mode
        # what the router's check found besides lookout's own: tunnels, and Tailscale (vpn/tunnels.lua find, ts)
        self.tunnels = [dict(t) for t in TUNNELS] if self.mode in ('tunnels', 'exitother') else [dict(TUNNELS[2])] if self.mode == 'outside' else []
        self.ts = {'state': 'ready', 'nodes': [dict(n) for n in NODES]} if self.mode in ('tunnels', 'exit', 'exitother') else {'state': 'off'} if self.mode == 'exitoff' else {'state': 'none'}
        # (vpn/setup.lua check: no exit node while another tool chooses connections for devices)
        if self.mode == 'exitother': self.ts['why'] = 'other_routing'
        self.flush = False if self.mode == 'noflush' else 'proc'   # caps.vpn.flush (fw_nft.lua flush_mode)
        self.conns, self.devs, self.jobs, self.seq, self.other, self.keygen, self.failed = [], {}, {}, 0, False, None, None
        self.installed = self.mode not in (None, 'setup', 'missing', 'tunnels', 'exitnone', 'exitother')
        self.zone = self.mode not in (None, 'setup', 'firewall', 'tunnels', 'exitnone', 'exitother')   # lookout's firewall zone (lookout_vpn) exists
        self.t0 = now = time.time()
        self.checked = now if self.mode or self.multiwan else None   # when the router was last checked (check-vpn.json); none on a fresh install
        m = self.mode
        if m == 'exitother': self.other = True
        if m in (None, 'tunnels', 'exitnone', 'exitother'): return
        if m == 'setup':
            j = self.job('apply', {'name': 'Home VPN', 'conf': {'endpoint_host': 'nl.example.net', 'endpoint_port': 51820, 'addresses': ['10.2.0.2/32'],
                         'dns4': ['10.2.0.1'], 'allowed_all': True}, 'down': 'block', 'consents': ['install', 'net_restart', 'fw_zone']})
            j['steps'][0]['status'] = 'ok'; j['steps'][1]['status'] = 'running'; j['_secs'] = {'install': 30}
            return
        home = dict(HOME, state='up', since=now - 3 * 3600, _rx=1_180_000_000, _tx=305_000_000)
        self.conns.append(home)
        self.devs = {TV: {'via': 'c1', 'down': None, 'dns': None}, MAC: {'via': 'c1', 'down': 'direct', 'dns': None},
                     DESKTOP: {'via': 'c1', 'down': None, 'dns': None}}
        if m == 'down': home.update(state='down', since=now - 720)
        if m == 'stalled': home.update(state='stalled', since=now - 240, _hs=now - 420)
        if m == 'firewall': home.update(state='needs_firewall', since=now - 1800)
        if m == 'missing': home.update(state='missing', since=now - 86400)
        if m == 'other': self.other = True
        if m == 'rules': self.failed = now - 180
        if m == 'outside':
            self.conns.append({'id': 'c2', 'name': 'Office', 'kind': 'tunnel', 'owned': False, 'dev': 'tun0', 'down': 'block', 'dns': False, 'dns4': [],
                               'state': 'up', 'since': now - 5 * 3600, '_rx': 96_000_000, '_tx': 12_000_000})
            self.conns.append({'id': 'c3', 'name': 'Lab', 'kind': 'wireguard', 'owned': False, 'dev': 'wg0', 'down': 'block', 'dns': False, 'dns4': [],
                               'state': 'down', 'since': now - 1200})
            self.devs[IPAD] = {'via': 'c2', 'down': None, 'dns': None}
            self.devs[PS5] = {'via': 'c3', 'down': None, 'dns': None}
        if m in ('exit', 'exitoff'):
            self.conns.append({'id': 'c2', 'name': 'Lisbon', 'kind': 'exit', 'owned': False, 'dev': 'tailscale0', 'server': 'lisbon-pi', 'exit': '100.90.1.2',
                               'down': 'direct', 'dns': False, 'dns4': [], 'state': 'up', 'since': now - 2 * 3600})
            self.devs[PS5] = {'via': 'c2', 'down': None, 'dns': None}
            self.ts['used'] = True
            # (vpn.lua state_of: an exit node is down while Tailscale isn't running, why ts_off)
            if m == 'exitoff': self.conns[-1].update(state='down', since=now - 900, why='ts_off')
        if m == '2':
            self.conns.append(dict(OFFICE, state='up', since=now - 26 * 3600, _rx=420_000_000, _tx=96_000_000))
            self.devs[IPAD] = {'via': 'c2', 'down': None, 'dns': None}
            self.devs[PS5] = {'via': 'c2', 'down': 'block', 'dns': False}

    # ---------------------------------------------------------------- the state document
    def conn(self, id): return next((c for c in self.conns if c['id'] == id), None)
    def view(self, c, now):
        e = {k: v for k, v in c.items() if not k.startswith('_') and k != 'exit'}
        e['enabled'] = c.get('enabled', True) and c['state'] != 'off'
        e['dns4'] = list(c['dns4']); e['since'] = int(c['since'])
        e['devices'] = sum(1 for d in self.devs.values() if d['via'] == c['id'])
        st, age = c['state'], now - c['since']
        if c.get('owned'): e['dev'] = 'lkvpn' + c['id'][1]
        if st in ('down', 'off', 'missing'): e.pop('ip4', None)
        if c['kind'] == 'wireguard' and st in ('up', 'stalled', 'needs_firewall', 'connecting'):
            e['endpoint'] = '203.0.113.%d:51820' % (24 + int(c['id'][1]))
            if st == 'up': e.update(down_bps=1_440_000, up_bps=176_000)
            if st == 'connecting': e['rx_bytes'], e['tx_bytes'] = 0, int(age / 5) * 148   # a handshake try every 5 s, no answer
            else:
                frozen = st == 'stalled'
                e['handshake'] = int(c['_hs'] if frozen else now - ((age + 40) % 120))   # every 2 min; 40 s ago at start
                e['rx_bytes'] = int(c.get('_rx', 0) + (0 if frozen else (now - self.t0) * 180_000))
                e['tx_bytes'] = int(c.get('_tx', 0) + (now - self.t0) * 22_000)
        if c['kind'] == 'tunnel' and st == 'up':   # a tun device's own counters (sysfs statistics)
            e['rx_bytes'] = int(c.get('_rx', 0) + (now - self.t0) * 40_000); e['tx_bytes'] = int(c.get('_tx', 0) + (now - self.t0) * 6_000)
        return e
    def choice(self, d, c):
        down = d['down'] or c['down']
        dns = c['dns'] if d['dns'] is None else d['dns']
        return down, bool(dns and c['dns4'])
    def device(self, mac):
        """devices[].vpn (vpn.lua V:device): its own choices (absent: the connection's) and what is true now."""
        d = self.devs.get(mac); c = d and self.conn(d['via'])
        if not c: return None
        down, _ = self.choice(d, c)
        v = {'via': d['via'], 'state': 'direct' if c['state'] == 'off' else 'on' if c['state'] == 'up' and not self.failed else 'blocked' if down == 'block' else 'direct'}
        if d['down']: v['down'] = d['down']
        if d['dns'] is not None: v['dns'] = d['dns']
        return v

    def apply(self, s):
        """caps.vpn, vpn, the devices' vpn fields and the health items on mock.state()'s document s."""
        self.advance()
        if self.why == 'ap_mode': return   # mock.ap_mode set caps.vpn (AP_OFF)
        if self.why: s['caps']['vpn'] = {'ok': False, 'why': self.why}; return
        if self.multiwan and not self.conns: s['caps']['vpn'] = {'ok': False, 'why': 'marks_in_use'}; return
        s['caps']['vpn'] = {'ok': True, 'flush': self.flush}
        now = time.time()
        doc = {'max': MAX, 'conns': [self.view(c, now) for c in self.conns]}
        if self.other: doc['other'] = True
        s['vpn'] = doc
        for d in s['devices'] + s['offline']:
            v = self.device(d['mac'])
            if v: d['vpn'] = v
            else: d.pop('vpn', None)
            if self.conns and d['mac'] in FWD: d['fwd'] = FWD[d['mac']]
            else: d.pop('fwd', None)
        held = {d['mac'] for d in s['devices'] if not d.get('blocked')}   # connected now, not blocked by the owner
        s['health'] = s.get('health', []) + self.health(held)

    def health(self, held=None):
        """vpn/handlers.lua health_items: vpn_down (down or not answering while devices on it have no internet), vpn_missing.
        held: the MACs connected now and not blocked by the owner (None: every device). vpn_down counts what the
        connection card counts: those devices on the connection whose effective choice is "block"; none, no item."""
        out, down, n, dsince = [], [], 0, None
        for c in self.conns:
            if c['state'] not in ('down', 'stalled'): continue
            k = sum(1 for m, d in self.devs.items() if d['via'] == c['id'] and (d['down'] or c['down']) == 'block' and (held is None or m in held))
            if k: down.append(c['name']); n += k; dsince = min(dsince or c['since'], c['since'])
        names = lambda l: l[0] if len(l) == 1 else ', '.join(l[:-1]) + ' and ' + l[-1]
        if down:
            many = len(down) > 1
            out.append({'id': 'vpn_down', 'level': 'error', 'since': int(dsince), 'action': 'view:vpn',
                        'text': f"{names(down)} {'aren' if many else 'isn'}'t working, so {'1 device has' if n == 1 else f'{n} devices have'} no internet until {'they' if many else 'it'}'re back." if many else
                                f"{names(down)} isn't working, so {'1 device has' if n == 1 else f'{n} devices have'} no internet until it's back.",
                        'fix': 'Start the tunnel again where it was set up, or let these devices use the normal connection on the VPN page.' if any(not c['owned'] and c['kind'] != 'exit' and c['name'] in down for c in self.conns)
                               else 'Turn Tailscale on in remote access, or let these devices use the normal connection on the VPN page.' if any(c.get('why') == 'ts_off' and c['name'] in down for c in self.conns)
                               else 'Restart the connection on the VPN page, or let these devices use the normal connection there.'})
        if self.failed:   # the firewall refused the VPN part: devices on a connection that is up aren't using it
            k = sum(1 for m, d in self.devs.items() if (self.conn(d['via']) or {}).get('state') == 'up' and (held is None or m in held))
            if k: out.append({'id': 'vpn_rules', 'level': 'error', 'since': int(self.failed), 'action': 'view:vpn',
                              'text': f"The router's firewall didn't accept the VPN settings, so {'1 device isn' if k == 1 else f'{k} devices aren'}'t going through the VPN.",
                              'fix': 'lookout tries again every few seconds. If this message stays, restart the router.'})
        gone = [c for c in self.conns if c['state'] == 'missing']
        if gone:
            out.append({'id': 'vpn_missing', 'level': 'warn', 'since': int(min(c['since'] for c in gone)), 'action': 'view:vpn',
                        'text': f"WireGuard is no longer installed, so {names([c['name'] for c in gone])} {'are' if len(gone) > 1 else 'is'} off. Firmware upgrades remove added packages.",
                        'fix': 'Reinstall WireGuard on the VPN page.'})
        return out

    # ---------------------------------------------------------------- the readers (vpn/api.lua)
    def unavailable(self):
        if self.why == 'ap_mode': return {'ok': False, 'why': 'ap_mode'}
        if self.why: return {'ok': False, 'why': self.why, 'why_text': why_text(self.why)}
    def check(self):
        """vpn/setup.lua check(), as GET op=vpn summarises it."""
        c = {'ok': True, 'installed': self.installed, 'proto': self.installed, 'zone': self.zone, 'zones': ['lan', 'guest'],
             'other': self.other or self.multiwan, 'multiwan': self.multiwan, 'slots_free': MAX - len(self.conns),
             'adopt_ok': not self.multiwan, 'checked_at': int(self.checked or time.time())}
        if self.multiwan: c.update(adopt_why='marks_in_use', adopt_text=why_text('marks_in_use'))
        if self.multiwan: c.update(ok=False, why='marks_in_use', why_text=why_text('marks_in_use'))   # refused before the dry run
        elif not self.installed: c['install'] = dict(INSTALL)
        return c

    def plan(self, body):
        """POST op=vpn_plan { id?, verb? (apply | firewall | reinstall), conf_has_dns? } -> { actions, consents, check }"""
        no = self.unavailable()
        if no: return {'actions': [], 'consents': [], 'check': no}
        body = body if isinstance(body, dict) else {}
        if body.get('verb') == 'adopt': return self.plan_adopt(body)
        verb = body.get('verb') if body.get('verb') in ('firewall', 'reinstall') else 'apply'
        id = body.get('id') if isinstance(body.get('id'), str) and len(body['id']) == 2 and body['id'][0] == 'c' and body['id'][1] in '1234' else None
        chk = self.check() if self.checked else None; acts, need = [], []
        if not chk:   # no check yet (vpn/setup.lua plan with chk nil): no install or restart rows, a zone as if none
            chk = {'installed': True, 'proto': True}
        def add(i, text, impact, consent=None, tech=None):
            acts.append({'id': i, 'text': text, 'impact': impact, 'consent': consent, 'tech': tech})
            if consent: need.append(consent)
        if verb in ('apply', 'reinstall') and not chk['installed']:
            add('install', 'Install WireGuard', f"Downloads {kb(INSTALL['download_bytes'])} and uses about {kb(INSTALL['installed_bytes'])} of storage. A firmware upgrade removes it; your settings are kept.",
                'install', 'apk add wireguard-tools (' + ', '.join(f"{p['name']} {p['version']}" for p in INSTALL['packages']) + ')')
        if verb in ('apply', 'reinstall') and not chk['proto']:
            add('net_restart', "Restart the router's network once", 'Every device, this page included, loses its connection for about 10 seconds.', 'net_restart', '/etc/init.d/network restart')
        c = self.conn(id) if id else None
        if verb == 'apply':
            if id: add('conn', "Save the connection's new settings", 'Devices on it lose the VPN for a few seconds while it reconnects.', None,
                       f'network.lkvpn{id[1]}, network.lkvpn{id[1]}_peer; ubus call network reload')
            else: add('conn', 'Add the connection', 'Nothing uses it until you pick devices; the router and every other device keep the normal connection.'
                      + (' The VPN\'s DNS server is used only by devices you choose, and only when you turn that on.' if body.get('conf_has_dns') is True else ''),
                      None, 'network.lkvpn<N> (WireGuard), persistent keepalive 25, no routes in the main table; ubus call network reload')
        if verb == 'reinstall': add('conn', 'Start your VPN connections again', 'Their settings were kept; nothing else changes.', None, 'ubus call network reload')
        if (verb == 'apply' and (not id or not self.zone or (c and c['state'] == 'needs_firewall'))) or verb == 'firewall':
            zones = 'lan, guest' if self.checked else 'lan'
            tech = f'zone lookout_vpn (input REJECT, forward REJECT, masq, mtu_fix); forwarding {zones} -> lookout_vpn; firewall reload'
            extra = ' Devices on your other home networks (guest) can use it too.' if self.checked else ''
            if self.zone and self.checked: add('fw_zone', 'Let devices use this connection through the firewall', f"lookout's firewall change for VPN connections is already there. This adds this connection to it.{extra} The firewall reloads; open connections carry on.", 'fw_zone', tech)
            else: add('fw_zone', 'Let devices use the VPN through the firewall', f"The devices you pick can go out through it, and nothing gets in from the VPN side.{extra} The firewall reloads; open connections carry on.", 'fw_zone', tech)
        full = self.check() if self.checked else None
        return {'actions': acts, 'consents': need, 'check': {'ok': full['ok'], 'why': full.get('why'), 'why_text': full.get('why_text')} if full else None}

    def adopt_fw(self, a):
        """the firewall change a tunnel or Tailscale needs (vpn/setup.lua outside_need): 'zone', 'forward' or None"""
        if a.get('exit'): return 'forward', 'lookout_ts'
        t = next((x for x in self.tunnels if x['dev'] == a.get('dev')), None)
        return (t or {}).get('_fw'), (t or {}).get('zone')
    def plan_adopt(self, body):
        """POST op=vpn_plan { verb: adopt, dev | exit } (vpn/setup.lua plan, verb adopt)"""
        acts, need = [], []
        def add(i, text, impact, consent=None, tech=None):
            acts.append({'id': i, 'text': text, 'impact': impact, 'consent': consent, 'tech': tech})
            if consent: need.append(consent)
        ex = body.get('exit') if isinstance(body.get('exit'), str) else None
        dev = body.get('dev') if not ex and isinstance(body.get('dev'), str) else None
        if ex:
            nm = next((n['name'] for n in self.ts.get('nodes') or [] if n['ip'] == ex), ex)
            add('exit', f'Send the devices you pick through {nm}', 'Tailscale uses it as this router\'s exit node for those devices only. The router and every other device keep the normal connection.',
                None, f'ip rule prefs 5261-5268 (and -6 5261-5263) before Tailscale\'s 5270 (table 52), also network.lookout_vpn_exit* rule sections (ubus call network reload); then tailscale set --exit-node={ex} --exit-node-allow-lan-access=true')
            what = 'Tailscale'
        else:
            add('conn', 'Send the devices you pick through this tunnel', "lookout doesn't change the tunnel itself. Nothing uses it until you pick devices; the router and every other device keep the normal connection.",
                None, f'ip rule fwmark <N>/0x0f000000 lookup 78<N>; ip route default dev {dev} table 78<N>')
            what = 'the tunnel'
        fw, zone = self.adopt_fw({'exit': ex, 'dev': dev})
        if fw == 'zone':
            add('fw_zone', f'Let devices use {what} through the firewall', 'The devices you pick can go out through it, and nothing gets in from its side. The firewall reloads; open connections carry on.',
                'fw_zone', f'zone lookout_vpn (input REJECT, forward REJECT, masq, mtu_fix): device {dev}; forwarding lan, guest -> lookout_vpn; firewall reload')
        elif fw == 'forward':
            add('fw_forward', f'Let devices use {what} through the firewall', 'Your firewall already has settings for it, which stay as they are. lookout only lets your home networks (lan, guest) reach it. The firewall reloads; open connections carry on.',
                'fw_forward', f'forwarding lan, guest -> {zone} (lookout_vpn_c<N>_<k>); firewall reload')
        full = self.check() if self.checked else None
        return {'actions': acts, 'consents': need, 'check': {'ok': full['adopt_ok'], 'why': full.get('adopt_why'), 'why_text': full.get('adopt_text')} if full else None}

    def status(self):
        """GET op=vpn -> { check, job (running id or null), last (the last finished job, not a check) }"""
        self.advance()
        no = self.unavailable()
        if no: return {'check': no}
        done = [j for j in self.jobs.values() if j['done'] and j['verb'] != 'check']
        run = self.running() or self.running(True)
        if not run and (not self.checked or time.time() - self.checked >= 600): run = self.job('check', {})['id']   # none fresh: one starts
        out = {'check': self.check() if self.checked else None, 'job': run, 'last': self.job_view(done[-1]) if done else None}
        if self.checked:   # (vpn/api.lua: from the check, without its firewall details)
            out['tunnels'] = [{k: v for k, v in t.items() if not k.startswith('_')} for t in self.tunnels]
            out['ts'] = dict(self.ts)
        return out

    # ---------------------------------------------------------------- jobs
    def running(self, checks=False):
        """the running change (its lock: one at a time); checks: or the router's check, which has its own lock"""
        l = [j['id'] for j in self.jobs.values() if not j['done'] and (checks or j['verb'] != 'check')]
        return l[0] if l else None
    def needs(self, a, id):
        """the consents an apply needs (vpn/setup.lua plan(...).consents)"""
        return [c for c, on in (('install', not self.installed), ('net_restart', not self.installed),
                                ('fw_zone', not id or not self.zone)) if on]
    def job(self, verb, args):
        self.seq += 1; jid = f'{int(time.time())}-{self.seq}-vpn'
        j = {'id': jid, 'kind': 'vpn_check' if verb == 'check' else 'vpn', 'verb': verb, 'done': False, 'steps': steps(verb, args), 't0': int(time.time()),
             '_t': time.time(), '_args': args, '_secs': {}}
        if verb == 'apply':
            host = (args.get('conf') or {}).get('endpoint_host') or ''
            code = host.split('.')[0][5:].replace('-', '_') if host.startswith('fail-') else None
            if code in FAIL: j['_fail'] = code
            if any(c not in (args.get('consents') or []) for c in self.needs(args, args.get('id'))): j['_fail'] = 'consent'
            if self.multiwan: j['_fail'] = 'marks_in_use'   # the check refuses before any consent is looked at
            j['_quiet'] = host == 'quiet.example.net'
        if verb == 'reinstall' and any(c not in (args.get('consents') or []) for c in ('install', 'net_restart') if not self.installed): j['_fail'] = 'consent'
        if verb == 'adopt':
            fw, _ = self.adopt_fw(args)
            if fw and ('fw_zone' if fw == 'zone' else 'fw_forward') not in (args.get('consents') or []): j['_fail'] = 'consent'; j['_need'] = 'fw_zone' if fw == 'zone' else 'fw_forward'
            if not fw: j['steps'][1].update(status='skipped', detail='Not needed')
            j['_quiet'] = bool(args.get('exit')) and not next((n['online'] for n in self.ts.get('nodes') or [] if n['ip'] == args['exit']), False)
        self.jobs[jid] = j
        return j
    def job_view(self, j): return {k: v for k, v in j.items() if not k.startswith('_')}
    def finish(self, j, ok, err=None, result=None):
        j.update(done=True, ok=ok, error=err, t1=int(time.time()))
        if result is not None: j['result'] = result
        for s in j['steps']:
            if s['status'] in ('pending', 'running'): s['status'] = 'skipped'
    def advance(self):
        """Move every live job on by however much time has passed."""
        for j in list(self.jobs.values()):
            if j['done']: continue
            if j['verb'] == 'check':
                if time.time() - j['_t'] > 1.5: self.checked = time.time(); self.finish(j, True, None, dict(self.check(), kind='vpn'))
                continue
            while not j['done']:
                cur = next((s for s in j['steps'] if s['status'] in ('pending', 'running')), None)
                if not cur: break
                if cur['status'] == 'pending':
                    if self.skip(j, cur): continue
                    cur['status'] = 'running'
                    if cur['id'] == 'network': cur['detail'] = "The router's network restarts; this page reconnects by itself."
                    continue
                if time.time() - j['_t'] < j['_secs'].get(cur['id'], SECS.get(cur['id'], 1)): break
                j['_t'] += j['_secs'].get(cur['id'], SECS.get(cur['id'], 1))
                self.step_done(j, cur)
    def skip(self, j, s):
        """steps a job passes over (vpn/setup.lua): skipped, with why"""
        a, i = j['_args'], s['id']
        why = None
        if i == 'install' and self.installed: why = 'Already installed'
        elif i == 'network' and self.installed and not j.get('_installed'): why = 'Not needed'
        elif i == 'firewall' and j['verb'] == 'apply' and a.get('id') and self.zone: why = 'Already in place'
        elif i == 'firewall' and j['verb'] == 'remove' and not self.zone: why = 'Nothing to change'
        elif i == 'uninstall':
            why = 'WireGuard stays installed' if not a.get('uninstall') else 'Your other VPN connections still use WireGuard' if len(self.conns) > 0 else None
        if why is None: return False
        s.update(status='skipped', detail=why)
        if s is j['steps'][-1]: self.complete(j)
        return True
    def step_done(self, j, s):
        a, fail, i = j['_args'], j.get('_fail'), s['id']
        s.pop('detail', None)
        if fail == 'consent' and i == 'check':
            s.update(status='failed', detail='Confirm each change marked as needing your OK, then start again.',
                     tech='missing consent: ' + (j['_need'] if j.get('_need') else next(c for c in (self.needs(a, a.get('id')) if j['verb'] == 'apply' else ['install', 'net_restart']) if c not in (a.get('consents') or []))))
            return self.finish(j, False, 'consent')
        if fail and fail != 'consent' and FAIL[fail][0] == i:
            s.update(status='failed', detail=FAIL[fail][1])
            if j['verb'] == 'apply' and j.get('_new'):   # rolled back: the connection it saved goes again
                self.conns = [c for c in self.conns if c['id'] != j['_new']]
            return self.finish(j, False, fail)
        s['status'] = 'ok'
        v, c = j['verb'], self.conn(a.get('id')) if a.get('id') else None
        now = time.time()
        if i == 'install': self.installed = True; j['_installed'] = True
        if i == 'conn' and v == 'apply': self.save(j)
        if i == 'conn' and v == 'adopt': self.adopt(j)
        if i == 'conn' and v == 'disable' and c: c.update(enabled=False, state='off', since=now)
        if i == 'conn' and v == 'enable' and c:
            c['enabled'] = True
            if not c['owned'] and c['kind'] != 'exit': c.update(state='up', since=now)
        if i == 'conn' and v == 'remove' and c:
            self.conns.remove(c); s['tech'] = f"network.lkvpn{c['id'][1]} removed" if c['owned'] else ('tailscale set --exit-node=' if c['kind'] == 'exit' else 'the tunnel stays')
            if c['kind'] == 'exit': self.ts.pop('used', None)
            elif not c['owned']: self.tunnels.insert(0, {'dev': c['dev'], 'kind': c['kind'], 'up': True, 'ok': True, '_fw': 'zone'})
        if i == 'devices' and c:
            n = sum(1 for d in self.devs.values() if d['via'] == c['id'])
            self.devs = {m: d for m, d in self.devs.items() if d['via'] != c['id']}
            s['detail'] = 'No device used it' if n == 0 else '1 device uses the normal connection again' if n == 1 else f'{n} devices use the normal connection again'
        if i == 'firewall':
            if v == 'remove': self.zone = any(x['id'] != a.get('id') for x in self.conns)   # (before the connection goes)
            else:
                self.zone = True
                for x in self.conns:
                    if x['state'] == 'needs_firewall' and (v != 'firewall' or x['id'] == a.get('id')): x.update(state='up', since=now)
        if i == 'uninstall': self.installed = False
        if i == 'contact':
            cid = j.get('_new') or a.get('id') or next((x['id'] for x in self.conns), None)
            x = self.conn(cid)
            if j.get('_quiet'):
                s.update(status='warn', detail="The exit node hasn't answered yet. Check that it is online in your Tailscale network." if v in ('adopt', 'restart') and (x or {}).get('kind') == 'exit' else NO_CONTACT)
                if x: x.update(state='connecting', since=now)
            else:
                s['detail'] = 'Connected'
                if x:
                    if v == 'reinstall':
                        for y in self.conns:
                            if y['state'] == 'missing': y.update(state='up', since=now)
                    x.update(state='up', since=now)
            if s is j['steps'][-1]:
                return self.finish(j, True, None, {'id': cid, 'contact': not j.get('_quiet')} if cid else None)
        if s is j['steps'][-1]: self.complete(j)
    def save(self, j):
        """the conn step of an apply: the network sections and lookout's record (connecting until the contact step)"""
        a, now = j['_args'], time.time()
        conf = a.get('conf') or {}
        c = self.conn(a.get('id')) if a.get('id') else None
        if not c:
            slot = next(i for i in range(1, MAX + 1) if not self.conn(f'c{i}'))
            c = {'id': f'c{slot}', 'kind': 'wireguard', 'owned': True, 'has_key': True, 'down': 'block', 'dns': False}
            self.conns.append(c); self.conns.sort(key=lambda x: x['id']); j['_new'] = c['id']
        addr = (conf.get('addresses') or ['10.2.0.2/32'])[0]
        c.update(name=a.get('name') or c.get('name') or f"VPN {c['id'][1]}", server=conf.get('endpoint_host') or c.get('server'), dns4=list(conf.get('dns4') or []))
        if '.' in addr: c['ip4'] = addr.split('/')[0]
        else: c.pop('ip4', None)
        if a.get('down'): c['down'] = a['down']
        if a.get('dns') is not None: c['dns'] = a['dns']
        c['dns'] = bool(c['dns'] and c['dns4'])
        c.update(state='connecting', since=now, _rx=0, _tx=0)
    def adopt(self, j):
        """the conn step of an adopt: lookout's record of a tunnel or an exit node set up outside it"""
        a, now = j['_args'], time.time()
        slot = next(i for i in range(1, MAX + 1) if not self.conn(f'c{i}'))
        c = {'id': f'c{slot}', 'name': a['name'], 'owned': False, 'down': a.get('down') or 'block', 'dns4': list(a.get('dns4') or []), 'since': now, 'state': 'up'}
        c['dns'] = bool(a.get('dns') and c['dns4'])
        if a.get('exit'):
            n = next((x for x in self.ts.get('nodes') or [] if x['ip'] == a['exit']), {})
            c.update(kind='exit', dev='tailscale0', server=n.get('name') or a['exit'], exit=a['exit'], state='up' if n.get('online') else 'stalled')
            self.ts['used'] = True
        else:
            t = next(x for x in self.tunnels if x['dev'] == a['dev'])
            c.update(kind=t['kind'], dev=t['dev'], state='up' if t['up'] else 'down', _rx=0, _tx=0)
            self.tunnels = [x for x in self.tunnels if x['dev'] != a['dev']]
        self.conns.append(c); self.conns.sort(key=lambda x: x['id']); j['_new'] = c['id']
    def complete(self, j):
        a = j['_args']
        cid = a.get('id') or j.get('_new')
        self.finish(j, True, None, {'id': cid} if cid else None)

    # ---------------------------------------------------------------- writes (arguments checked by mock_spool)
    def write(self, op, a):
        """(status, body) of op=vpn_device, vpn_conn, vpn_apply, vpn_adopt, vpn_job or vpn_keygen (vpn/handlers.lua)."""
        self.advance()
        if self.why == 'ap_mode': return 400, {'error': AP_MODE}
        if self.why: return 400, {'error': 'vpn_unsupported'}
        if op == 'vpn_device':   # mac: one device; macs: several in one request (one write, one rebuild)
            if (a.get('mac') is None) == (a.get('macs') is None): return 400, {'error': 'mac'}
            ms = a.get('macs') or [a['mac']]
            def one(m):
                d = self.devs.get(m)
                if not d: return None
                v = {'via': d['via']}
                if d['down']: v['down'] = d['down']
                if d['dns'] is not None: v['dns'] = d['dns']
                return v
            if a.get('via'):
                c = self.conn(a['via'])
                if not c: return 400, {'error': 'vpn_gone'}
                moving = any(not (self.devs.get(m) and self.devs[m]['via'] == a['via']) for m in ms)
                if moving and c['state'] in ('needs_firewall', 'missing'): return 400, {'error': 'vpn_not_ready'}
                if sum(1 for x in self.devs if x not in ms) + len(ms) > MAX_DEVS: return 400, {'error': 'vpn_full'}
                for m in ms:
                    d = dict(self.devs.get(m) or {'down': None, 'dns': None}); d['via'] = a['via']   # a move keeps its own choices
                    if a.get('down'): d['down'] = None if a['down'] == 'inherit' else a['down']
                    if a.get('dns'): d['dns'] = None if a['dns'] == 'inherit' else a['dns'] == 'vpn'
                    self.devs[m] = d
                if a.get('mac'): return 200, {'ok': True, 'vpn': one(a['mac'])}
                return 200, {'ok': True, 'devices': {m: one(m) for m in ms}}
            for m in ms: self.devs.pop(m, None)
            return 200, {'ok': True}
        if op == 'vpn_conn':
            c = self.conn(a['id'])
            if not c: return 400, {'error': 'vpn_gone'}
            if a.get('dns') and not (a['dns4'] if a.get('dns4') is not None else c['dns4']): return 400, {'error': 'dns4'}
            if a.get('name'): c['name'] = a['name']
            if a.get('down'): c['down'] = a['down']
            if a.get('dns4') is not None: c['dns4'] = list(a['dns4'])
            if a.get('dns') is not None: c['dns'] = a['dns']
            c['dns'] = bool(c['dns'] and c['dns4'])
            return 200, {'ok': True}
        if op == 'vpn_keygen':
            if a.get('forget'): self.keygen = None; return 200, {'ok': True}   # the dialog closed without it
            if not self.installed: return 400, {'error': 'vpn_no_wg'}
            self.keygen = pubkey(f'mock-{time.time()}')
            return 200, {'public_key': self.keygen}
        if op == 'vpn_apply':
            if a.get('id'):
                c = self.conn(a['id'])
                if not c or not c['owned']: return 400, {'error': 'vpn_gone'}
            else:
                if len(self.conns) >= MAX: return 400, {'error': 'vpn_full'}
                if not a['conf'].get('private_key') and not a.get('newkey'): return 400, {'error': 'vpn_key'}
            if a.get('newkey') and not self.keygen: return 400, {'error': 'vpn_key'}
            if a.get('dns') and not a['conf'].get('dns4'): return 400, {'error': 'dns4'}
            if self.running(): return 409, {'error': 'busy'}
            if a.get('newkey'): self.keygen = None   # the generated key is used once
            keep = dict(a, conf={k: v for k, v in a['conf'].items() if k not in ('private_key', 'preshared_key')})   # the job keeps no key
            return 202, {'job': self.job('apply', keep)['id']}
        if op == 'vpn_adopt':   # a tunnel already on the router, or a Tailscale exit node (vpn/handlers.lua H.vpn_adopt)
            if (a.get('dev') is None) == (a.get('exit') is None): return 400, {'error': 'dev'}
            if len(self.conns) >= MAX: return 400, {'error': 'vpn_full'}
            if a.get('dev') and any(c.get('dev') == a['dev'] for c in self.conns): return 400, {'error': 'dev'}
            if a.get('exit') and any(c['kind'] == 'exit' for c in self.conns): return 400, {'error': 'exit_one'}
            if a.get('dns') and not a.get('dns4'): return 400, {'error': 'dns4'}
            if self.running(): return 409, {'error': 'busy'}
            j = self.job('adopt', dict(a))
            # what the job's check finds (vpn/setup.lua adopt): the tunnel or the node gone, Tailscale not ready
            t = next((x for x in self.tunnels if x['dev'] == a.get('dev')), None)
            w = ('ts_' + self.ts['state']) if a.get('exit') and self.ts['state'] != 'ready' else \
                self.ts['why'] if a.get('exit') and self.ts.get('why') else \
                'exit_gone' if a.get('exit') and not any(n['ip'] == a['exit'] for n in self.ts.get('nodes') or []) else \
                'tunnel_gone' if a.get('dev') and not t else (t.get('why') if t and not t['ok'] else None)
            if w:
                FAIL.setdefault(w, ('check', {'ts_none': 'Tailscale isn\'t set up on this router. Set up remote access with Tailscale first.',
                                              'exit_gone': 'This exit node isn\'t offered in your Tailscale network any more. Pick another one.', 'tunnel_gone': 'This tunnel isn\'t on the router any more.',
                                              'other_routing': 'Another tool on this router chooses the connection some devices use. An exit node here would override its choices for every device, so lookout doesn\'t offer one.',
                                              'not_p2p': 'lookout can\'t send devices through this kind of tunnel.', 'server': 'This tunnel is a server, not a way out.'}.get(w, w)))
                j['_fail'] = w
            return 202, {'job': j['id']}
        if op == 'vpn_job':
            verb = a['verb']
            c = None
            if verb in ('remove', 'firewall', 'restart', 'enable', 'disable'):
                if not a.get('id'): return 400, {'error': 'id'}
                c = self.conn(a['id'])
                if not c: return 400, {'error': 'vpn_gone'}
                if verb == 'restart' and not c['owned'] and c['kind'] != 'exit': return 400, {'error': 'outside'}
            if verb == 'reinstall' and a.get('id') and not self.conn(a['id']): return 400, {'error': 'vpn_gone'}
            if self.running(): return 409, {'error': 'busy'}
            return 202, {'job': self.job(verb, {'id': a.get('id'), 'uninstall': bool(a.get('uninstall')), 'consents': a.get('consents') or [],
                                                'outside': bool(c and not c['owned']), 'exit': bool(c and c['kind'] == 'exit')})['id']}
        return 400, {'error': 'op'}

    def job_answer(self, jid):
        """GET /api/remote/job?id= for a VPN job: (status, body), or None when the id is not one of ours."""
        self.advance()
        j = self.jobs.get(jid or '')
        return (200, self.job_view(j)) if j else None
