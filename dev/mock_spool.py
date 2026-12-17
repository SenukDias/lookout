"""The dashboard writes' argument check and the command spool's 202 answer for dev/mock.py: the
same refusals as router/lib/lookout/spool.lua (validate) and api.lua's act(), held to them by the
contract examples (tests/contract/api.json, dev/contract_test.py).

  validate(action, args) -> (clean, None) | (None, why)
  submit(answer) -> id      --queue: the write is answered 202 { queued: id }; op=result&id= gives
  result(id) -> (status, body) | None     the answer, as the collector would have written it"""
import re, time, itertools, ipaddress

CTL = re.compile(r'[\x00-\x1f\x7f]')

def mac(v):
    v = v.lower() if isinstance(v, str) else None
    return (v, None) if v and re.fullmatch(r'[0-9a-f]{2}(:[0-9a-f]{2}){5}', v) else (None, 'mac')
def ip4(v):
    m = re.fullmatch(r'(\d+)\.(\d+)\.(\d+)\.(\d+)', v) if isinstance(v, str) else None
    if not m or any(int(o) > 255 or (len(o) > 1 and o[0] == '0') for o in m.groups()): return None, 'ip'
    return v, None
def name(v):
    if v is None: v = ''
    if isinstance(v, bool) or not isinstance(v, (str, int, float)): return None, 'name'
    return re.sub(r'[\x00-\x1f\x7f<>"]', '', str(v))[:40], None
def room(v):
    n = re.sub(r'[\x00-\x1f\x7f<>"]', '', str(v if v is not None else '')).strip()[:32]
    return (n, None) if n else (None, 'room')
def device_icon(v):
    if v == '' or (isinstance(v, str) and 80 <= len(v) <= 13312 and len(v) % 4 == 0 and
                   re.fullmatch(r'iVBORw0KGgoAAAANSUhEUgAAADAAAAAw[A-Za-z0-9_-]+={0,2}', v)):
        return v, None
    return None, 'device_icon'
def domain(v):
    d = v.lower().strip() if isinstance(v, str) else ''
    return (d, None) if len(d) <= 253 and re.fullmatch(r'[a-z0-9][a-z0-9.\-_]*', d) else (None, 'domain')
def boolean(v): return (v, None) if isinstance(v, bool) else (None, 'bool')
def peer_url(v): return (v, None) if isinstance(v, str) and len(v) <= 96 and re.fullmatch(r'http://[0-9.]+:[0-9]+/[A-Za-z0-9._~/-]*', v) else (None, 'url')
def peer_id(v): return (v.lower(), None) if isinstance(v, str) and re.fullmatch(r'[0-9A-Fa-f]{16,32}', v) else (None, 'id')
def band(v):
    v = '' if v is None else str(v)
    return (v, None) if v in ('2.4', '5', '6') else (None, 'band')
def device_type(v):
    choices = ('auto', 'pc', 'laptop', 'phone', 'tablet', 'tv', 'light', 'camera', 'speaker', 'plug',
               'climate', 'console', 'printer', 'server', 'gw', 'iot', 'wearable', 'vacuum', 'appliance',
               'media', 'hub', 'sensor', 'lock', 'network', 'storage', 'board', 'vehicle', 'energy', 'audio', 'reader')
    return (v, None) if v in choices else (None, 'device_type')

def dns_provider(v):
    return (v, None) if isinstance(v, str) and v in ('google', 'cloudflare', 'isp') else (None, 'provider')
def num(v):
    try: v = float(v)
    except (TypeError, ValueError): return None, 'number'
    return (v, None) if -1e9 < v < 1e9 else (None, 'number')
# peers.lua text_ok (model.js peerText): a name a person can read and tell apart
HIDDEN = [0x00, 0x1f, 0x7f, 0x9f, 0xad, 0xad, 0x061c, 0x061c, 0x180e, 0x180e, 0x200b, 0x200f, 0x2028, 0x202e, 0x2060, 0x206f, 0xfeff, 0xfeff]
BLANK = [0xa0, 0xa0, 0x115f, 0x1160, 0x2000, 0x200a, 0x202f, 0x202f, 0x205f, 0x205f, 0x2800, 0x2800, 0x3000, 0x3000, 0x3164, 0x3164, 0xffa0, 0xffa0, 0xe0000, 0xe007f]
MARK = [0x0300, 0x036f, 0x0483, 0x0489, 0x0591, 0x05bd, 0x0610, 0x061a, 0x064b, 0x065f, 0x0e31, 0x0e31, 0x0e34, 0x0e3a, 0x0e47, 0x0e4e, 0x1ab0, 0x1aff, 0x1dc0, 0x1dff, 0x20d0, 0x20ff, 0xfe20, 0xfe2f]
SYMBOL = [0x80, 0xbf, 0xd7, 0xd7, 0xf7, 0xf7, 0x2000, 0x2bff, 0x2e00, 0x2e7f, 0x3000, 0x303f, 0xe000, 0xf8ff, 0xfe00, 0xfe1f, 0xfe30, 0xfe6f, 0xfff0, 0xffff, 0x1f000, 0x1faff]
within = lambda cp, r: any(r[i] <= cp <= r[i + 1] for i in range(0, len(r), 2))
def text_ok(s, most):
    if not isinstance(s, str) or not s or len(s.encode('utf-8', 'surrogatepass')) > most or s[0] == ' ' or s[-1] == ' ' or re.search(r'[<>"`\\]', s): return False
    run, seen = 0, False
    for ch in s:
        cp = ord(ch)
        if 0xd800 <= cp <= 0xdfff or within(cp, HIDDEN) or within(cp, BLANK): return False
        mark = within(cp, MARK); run = run + 1 if mark else 0
        if run > 2: return False
        seen = seen or 48 <= cp <= 57 or 65 <= cp <= 90 or 97 <= cp <= 122 or (cp >= 0xc0 and not mark and not within(cp, SYMBOL))
    return seen
def ap_name(v):   # actions.lua K.ap_name: nodes.check_name (spaces off the ends, text_ok, 48 bytes), no quote
    v = v.strip(' ') if isinstance(v, str) else None
    return (v, None) if v and text_ok(v, 48) and "'" not in v else (None, 'name')
def ap_id(v): return (v.lower(), None) if isinstance(v, str) and re.fullmatch(r'[0-9A-Fa-f]{8}', v) else (None, 'id')
FEATURES = {'per_device_domains': bool, 'performance': bool, 'update_check': bool}
def features(v):
    if not isinstance(v, dict): return None, 'features'
    for k, x in v.items():
        if k not in FEATURES: return None, 'unknown feature ' + re.sub(r'[^\w]', '', str(k))[:40]
        if not isinstance(x, FEATURES[k]): return None, f'{k} must be a boolean'
    return (dict(v), None) if v else (None, 'no feature given')
def sinkid(v): return (v, None) if isinstance(v, str) and re.fullmatch(r'[A-Za-z0-9_]{1,24}', v) else (None, 'id')
LEVELS = {'totals': 'totals', 'devices': 'devices', 'full': 'full', 'aggregate': 'totals', 'total': 'totals', 'device': 'devices'}   # sync/levels.lua
def sink(v):
    if not isinstance(v, dict): return None, 'sink'
    o = {}
    if v.get('id') is not None:
        if not sinkid(v['id'])[0]: return None, 'id'
        o['id'] = v['id']
    if v.get('type') is not None:
        if v['type'] not in ('libsql', 'webhook', 'metrics'): return None, 'type'
        o['type'] = v['type']
    for k, mx in (('label', 40), ('url', 300), ('header', 300)):
        x = v.get(k)
        if x is not None:
            if not isinstance(x, str) or len(x) > mx or CTL.search(x) or '\\' in x: return None, k
            o[k] = x
    if o.get('url') and (re.search(r'[\s\'"`$]', o['url']) or not re.match(r'^[A-Za-z][\w+]*://[\w.\-]+', o['url'])): return None, 'url'
    if v.get('level') is not None:
        if not isinstance(v['level'], str) or v['level'].lower() not in LEVELS: return None, 'level'
        o['level'] = LEVELS[v['level'].lower()]
    if v.get('interval') is not None:
        try: n = float(v['interval'])
        except (TypeError, ValueError): return None, 'interval'
        if not 0 <= n <= 1e7: return None, 'interval'
        o['interval'] = int(n)
    if v.get('enabled') is not None:
        if v['enabled'] in (True, False): o['enabled'] = v['enabled']
        elif v['enabled'] in ('1', '0'): o['enabled'] = v['enabled'] == '1'
        else: return None, 'enabled'
    return o, None
def token(v): return (v, None) if isinstance(v, str) and 1 <= len(v) <= 4096 and not re.search(r'[\x00-\x1f\x7f\s]', v) else (None, 'token')
def date(v): return (v, None) if isinstance(v, str) and re.fullmatch(r'\d{4}-\d\d-\d\d', v) else (None, 'date')
def consents(v):
    if not isinstance(v, list) or len(v) > 16 or any(not isinstance(c, str) or len(c) > 40 or not re.fullmatch(r'[\w:\-]+', c) for c in v): return None, 'consents'
    return list(v), None

def ap_via(v): return (v, None) if v in ('ubus', 'lookout') else (None, 'via')
def ap_port(v): return (v, None) if isinstance(v, int) and not isinstance(v, bool) and 1 <= v <= 65535 else (None, 'port')
def feed_code(v):
    v = re.sub(r'\s', '', v).lower() if isinstance(v, str) else None
    return (v, None) if v and re.fullmatch(r'[0-9a-f]{64}', v) else (None, 'code')

# vpn/handlers.lua KINDS (plan 5.2): the VPN page and the device page
def vpn_id(v): return (v, None) if isinstance(v, str) and re.fullmatch(r'c[1-4]', v) else (None, 'id')
def vpn_down(v): return (v, None) if v in ('block', 'direct', 'inherit') else (None, 'down')   # a device's own; inherit: the connection's
def vpn_cdown(v): return (v, None) if v in ('block', 'direct') else (None, 'down')            # a connection's
def vpn_tri(v): return (v, None) if v in ('vpn', 'router', 'inherit') else (None, 'dns')
def vpn_name(v):   # nodes.check_name, no quote, 32 bytes
    v = v.strip(' ') if isinstance(v, str) else None
    return (v, None) if v and text_ok(v, 48) and "'" not in v and len(v.encode()) <= 32 else (None, 'name')
def vpn_dns4(v):
    if not isinstance(v, list) or len(v) > 2 or any(ip4(a)[0] is None for a in v): return None, 'dns4'
    return list(v), None
def vpn_verb(v): return (v, None) if v in ('check', 'remove', 'firewall', 'reinstall', 'restart', 'enable', 'disable') else (None, 'verb')
def vpn_consents(v):
    if not isinstance(v, list) or len(v) > 8 or any(c not in ('install', 'net_restart', 'fw_zone', 'fw_forward') for c in v): return None, 'consents'
    return list(v), None
def vpn_dev(v):   # a tunnel's device (vpn.lua devname): 15 bytes, a letter or digit first, not lo
    return (v, None) if isinstance(v, str) and len(v) <= 15 and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]*', v) and v != 'lo' else (None, 'dev')
def vpn_exit(v):  # a Tailscale exit node's address (100.64.0.0/10)
    a, _ = ip4(v)
    return (a, None) if a and a.split('.')[0] == '100' and 64 <= int(a.split('.')[1]) <= 127 else (None, 'exit')
def vpn_macs(v):   # several devices at once (the VPN page's Add devices): 1 to 64 MACs
    if not isinstance(v, list) or not 1 <= len(v) <= 64: return None, 'macs'
    out = []
    for m in v:
        c, _ = mac(m)
        if c is None: return None, 'mac'
        if c not in out: out.append(c)
    return out, None
WGKEY = re.compile(r'[A-Za-z0-9+/]{43}=')
def _key(v): return isinstance(v, str) and bool(WGKEY.fullmatch(v))
def _int(v, lo, hi):   # vpn/conf.lua int: a number, or up to 6 digits as text
    if isinstance(v, str) and re.fullmatch(r'\d{1,6}', v): v = int(v)
    return isinstance(v, (int, float)) and not isinstance(v, bool) and v == int(v) and lo <= v <= hi
def _ip6(v):   # a full literal: eight groups, or fewer around one "::"
    if not isinstance(v, str) or not 2 <= len(v) <= 39 or not re.fullmatch(r'[0-9A-Fa-f:]+', v) or ':' not in v: return False
    def groups(t):
        if t == '': return 0
        g = t.split(':')
        return len(g) if all(1 <= len(x) <= 4 for x in g) else None
    if '::' in v:
        if v.count('::') > 1 or ':::' in v: return False
        h, t = v.split('::')
        h, t = groups(h), groups(t)
        return h is not None and t is not None and h + t <= 7
    return groups(v) == 8
def _cidr(v):
    m = re.fullmatch(r'([^/]+)/(\d{1,3})', v) if isinstance(v, str) else None
    return bool(m) and ((ip4(m[1])[0] is not None and int(m[2]) <= 32) or (_ip6(m[1]) and int(m[2]) <= 128))
def _host(v):
    if not isinstance(v, str): return False
    b = re.fullmatch(r'\[([0-9A-Fa-f:]+)\]', v)
    if b: return _ip6(b[1])
    return ip4(v)[0] is not None or _ip6(v) or (len(v) <= 253 and bool(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9.-]*', v)) and '..' not in v)
def _list(v, most):   # one string is a list of one
    if isinstance(v, str): v = [v]
    return v if isinstance(v, list) and len(v) <= most else None
# vpn_conf (vpn/conf.lua check): a WireGuard configuration as fields the page read from the file (never
# the file itself): exactly these keys, each checked; anything else (PostUp, PostDown, Table ...) is dropped
def vpn_conf(v):
    if not isinstance(v, dict): return None, 'conf'
    o = {}
    for k in ('private_key', 'preshared_key'):
        if v.get(k) is not None:
            if not _key(v[k]): return None, 'conf'
            o[k] = v[k]
    if not _key(v.get('public_key')): return None, 'conf'
    o['public_key'] = v['public_key']
    a = _list(v.get('addresses'), 2)
    if not a or not all(_cidr(x) for x in a): return None, 'conf'
    if not any(ip4(x.split('/')[0])[0] is not None for x in a): return None, 'conf'   # devices go through it over IPv4 only
    o['addresses'] = [x.lower() for x in a]
    d = [] if v.get('dns4') is None else _list(v['dns4'], 2)
    if d is None or not all(ip4(x)[0] for x in d): return None, 'conf'
    o['dns4'] = list(d)
    for k, lo, hi in (('mtu', 1280, 1500), ('keepalive', 0, 600)):
        if v.get(k) is not None:
            if not _int(v[k], lo, hi): return None, 'conf'
            o[k] = int(v[k])
    if not _host(v.get('endpoint_host')): return None, 'conf'
    o['endpoint_host'] = v['endpoint_host'].strip('[]').lower()
    if not _int(v.get('endpoint_port'), 1, 65535): return None, 'conf'
    o['endpoint_port'] = int(v['endpoint_port'])
    if v.get('allowed_all') is not True: return None, 'conf'
    o['allowed_all'] = True
    return o, None

# spool.lua ACTIONS, the dashboard's part ("?": optional)
ACTIONS = {
    'block': {'mac': mac}, 'unblock': {'mac': mac}, 'rename': {'mac': mac, 'icon?': device_icon, 'name?': name, 'device_type?': device_type}, 'capture': {'mac': mac, 'ip?': ip4},
    'device_privacy': {'mac': mac, 'enabled': boolean}, 'erase_history': {'mac': mac}, 'reset_all': {},
    'adblock_deny': {'domain': domain, 'block?': boolean},
    'adblock': {'on': boolean}, 'adblock_update': {}, 'adblock_allow': {'domain': domain, 'allow?': boolean},
    'geo_update': {}, 'update_check': {}, 'update_install': {}, 'adguard_install': {}, 'adguard_remove': {}, 'adguard_login': {}, 'adguard_drop_list': {}, 'dns_provider': {'provider': dns_provider},
    'wifi_save': {'room': room, 'band?': band, 'sig?': num, 'link?': num, 'rt?': num, 'dev?': mac, 'only?': boolean, 'node?': ap_id},
    'wifi_del': {'room': room}, 'features': {'set': features},
    'sync_client': {'install?': boolean, 'client': lambda v: (v, None) if v in ('auto', 'curl', 'openssl') else (None, 'client')},
    'sync_apply': {'sink': sink, 'token?': token, 'consents?': consents}, 'sync_remove': {'id': sinkid, 'forget_queue?': boolean},
    'sync_test': {'sink': sink, 'token?': token}, 'sync_history': {'from?': date},
    'chan_set': {'band': band, 'ch?': num, 'width?': num, 'restore?': boolean},
    'peer_confirm': {'id': peer_id, 'addr': ip4, 'on': boolean, 'url?': peer_url, 'replace?': ip4},
    'ap_add': {'name': ap_name, 'mac?': mac, 'addr?': ip4}, 'ap_rename': {'id': ap_id, 'name': ap_name}, 'ap_addr': {'id': ap_id, 'addr': ip4}, 'ap_remove': {'id': ap_id},
    'ap_setup': {'id': ap_id, 'renew?': boolean}, 'ap_check': {'id': ap_id, 'via?': ap_via, 'port?': ap_port}, 'ap_probe': {'addr': ip4}, 'ap_unlink': {'id': ap_id},
    'ap_pair': {'id': ap_id, 'renew?': boolean}, 'feed_pair': {'code': feed_code}, 'feed_unpair': {},
    'vpn_device': {'mac?': mac, 'macs?': vpn_macs, 'via?': vpn_id, 'down?': vpn_down, 'dns?': vpn_tri},
    'vpn_conn': {'id': vpn_id, 'name?': vpn_name, 'down?': vpn_cdown, 'dns?': boolean, 'dns4?': vpn_dns4},
    'vpn_apply': {'id?': vpn_id, 'name': vpn_name, 'conf': vpn_conf, 'newkey?': boolean, 'down?': vpn_cdown, 'dns?': boolean, 'consents?': vpn_consents},
    'vpn_adopt': {'name': vpn_name, 'dev?': vpn_dev, 'exit?': vpn_exit, 'down?': vpn_cdown, 'dns?': boolean, 'dns4?': vpn_dns4, 'consents?': vpn_consents},
    'vpn_job': {'verb': vpn_verb, 'id?': vpn_id, 'uninstall?': boolean, 'consents?': vpn_consents},
    'vpn_keygen': {'forget?': boolean},
}

def adguard_url(url):
    """Synthetic LAN DNS only. Never resolve a name or contact the submitted address."""
    m = isinstance(url, str) and re.fullmatch(r'(https?)://([a-zA-Z0-9.-]{1,253})(?::([0-9]{1,5}))?/?', url)
    if not m: return False
    scheme, host, port = m.groups()
    host = host.lower()
    if port and not 1 <= int(port) <= 65535: return False
    if scheme == 'http': return bool(port) and host in ('127.0.0.1', 'localhost')
    if re.fullmatch(r'[0-9.]+', host):
        try: ip = ipaddress.IPv4Address(host)
        except ValueError: return False
        return any(ip in ipaddress.IPv4Network(net) for net in ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '127.0.0.0/8'))
    return (('.' not in host or host.endswith(('.lan', '.local', '.home.arpa'))) and
            all(re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', label) for label in host.split('.')))

def adguard_connection(args):
    invalid = None, 'adguard_invalid'
    if not isinstance(args, dict): return invalid
    action = args.get('action')
    if action in ('status', 'disconnect') and len(args) == 1: return {'action': action}, None
    if action != 'connect' or not adguard_url(args.get('url')): return invalid
    user, password = args.get('user'), args.get('password')
    for value, limit in ((user, 128), (password, 512)):
        if not isinstance(value, str) or CTL.search(value): return invalid
        try:
            if len(value.encode()) > limit: return invalid
        except UnicodeEncodeError: return invalid
    if ':' in user or bool(user) != bool(password) or len(args) != 4: return invalid
    if not user and not args['url'].startswith('http://'): return invalid
    return {'action': action, 'url': args['url'].rstrip('/'), 'wrong': password == 'wrong'}, None

def validate(action, args):
    if action == 'adguard_connection': return adguard_connection(args)
    spec = ACTIONS.get(action)
    if spec is None: return None, 'action'
    if not isinstance(args, dict): return None, 'args'
    out = {}
    for k, fn in spec.items():
        opt = k.endswith('?'); k = k.rstrip('?')
        if args.get(k) is None and opt: continue
        c, why = fn(args.get(k))
        if c is None: return None, why or k
        out[k] = c
    return out, None

RESULTS = {}
_seq = itertools.count(1)
def submit(answer):
    """Queue a write: answer is the (status, body) the collector will have written."""
    i = f'{int(time.time())}-{next(_seq)}-mock'
    RESULTS[i] = answer
    return i
def result(i): return RESULTS.get(i)
