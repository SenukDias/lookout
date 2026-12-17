#!/usr/bin/env python3
"""Validate state documents against docs/schema/state.v2.schema.json (plan sections 5 and 13).

  python3 dev/check-schema.py              the real lookoutd output in tests/golden/airtel-v2/ and airtel-real/,
                                           dev/fixture.json, and dev/mock.py's op=state for both
                                           devices and every capability switch
  python3 dev/check-schema.py --also a.json ...   the same plus these files (dev/test.sh passes
                                           lookoutd --oneshot output for the generic fixtures)
  python3 dev/check-schema.py a.json ...   only these files

Uses the `jsonschema` package when it is installed (Draft 2020-12); otherwise a small built-in
validator that covers the keywords the schema uses (type, const, enum, properties, required,
additionalProperties, propertyNames, items, prefixItems, min/maxItems, minimum, maximum,
exclusiveMinimum, pattern, $ref, allOf, anyOf). Before checking, an empty object is turned into
an empty array wherever the schema expects an array: Lua cannot tell the two apart (plan 5.1).
Run by dev/test.sh. Exit status 1 on any error."""
import json, os, re, sys, importlib.util, itertools
HERE = os.path.dirname(os.path.abspath(__file__))
SCHEMA_PATH = os.path.join(HERE, '..', 'docs', 'schema', 'state.v2.schema.json')
GOLDEN = [os.path.join(HERE, '..', 'tests', 'golden', g, p) for g in ('airtel-v2', 'airtel-real') for p in ('oneshot/stdout.json', 'loop/run/state.json')]
SCHEMA = json.load(open(SCHEMA_PATH))
CHANNELS_PATH = os.path.join(HERE, '..', 'docs', 'schema', 'channels.v1.schema.json')
STATE_SCHEMA, CHANNELS_SCHEMA = SCHEMA, json.load(open(CHANNELS_PATH))
PERF_PATH = os.path.join(HERE, '..', 'docs', 'schema', 'perf.v1.schema.json')
PERF_SCHEMA = json.load(open(PERF_PATH))

def resolve(s):
    while isinstance(s, dict) and '$ref' in s:
        ref = s['$ref']; assert ref.startswith('#/'), ref
        node = SCHEMA
        for part in ref[2:].split('/'): node = node[part]
        s = node
    return s

def types_of(s):
    s = resolve(s); t = s.get('type')
    out = set([t] if isinstance(t, str) else t or [])
    for k in ('allOf', 'anyOf'):
        for sub in s.get(k, []): out |= types_of(sub)
    return out

def normalise(s, v):
    """{} -> [] where an array (and not an object) is expected, [] -> {} the other way round, recursively."""
    s = resolve(s)
    t = types_of(s)
    if v == {} and 'array' in t and 'object' not in t: return []
    if v == [] and 'object' in t and 'array' not in t: return {}
    if isinstance(v, dict):
        props, extra = s.get('properties', {}), s.get('additionalProperties')
        for sub in s.get('allOf', []): props = {**resolve(sub).get('properties', {}), **props}
        return {k: normalise(props[k], x) if k in props else normalise(extra, x) if isinstance(extra, dict) else x for k, x in v.items()}
    if isinstance(v, list):
        pre, it = s.get('prefixItems', []), s.get('items')
        return [normalise(pre[i], x) if i < len(pre) else normalise(it, x) if isinstance(it, dict) else x for i, x in enumerate(v)]
    return v

TYPES = {'object': dict, 'array': list, 'string': str, 'boolean': bool, 'null': type(None)}
def is_type(v, t):
    if t == 'integer': return isinstance(v, int) and not isinstance(v, bool) or isinstance(v, float) and v.is_integer()
    if t == 'number': return isinstance(v, (int, float)) and not isinstance(v, bool)
    return isinstance(v, TYPES[t])

def check(s, v, path, errs):
    s = resolve(s)
    if s is True or s == {}: return
    t = s.get('type')
    if t is not None:
        ts = [t] if isinstance(t, str) else t
        if not any(is_type(v, x) for x in ts): errs.append(f'{path}: expected {"/".join(ts)}, got {json.dumps(v)[:60]}'); return
    if 'const' in s and v != s['const']: errs.append(f'{path}: must be {s["const"]!r}')
    if 'enum' in s and v not in s['enum']: errs.append(f'{path}: {v!r} not one of {s["enum"]}')
    for sub in s.get('allOf', []): check(sub, v, path, errs)
    if 'anyOf' in s:
        if not any(not (lambda e: (check(sub, v, path, e), e)[1])([]) for sub in s['anyOf']): errs.append(f'{path}: matches none of anyOf')
    if isinstance(v, (int, float)) and not isinstance(v, bool):
        if 'minimum' in s and v < s['minimum']: errs.append(f'{path}: {v} < {s["minimum"]}')
        if 'maximum' in s and v > s['maximum']: errs.append(f'{path}: {v} > {s["maximum"]}')
        if 'exclusiveMinimum' in s and v <= s['exclusiveMinimum']: errs.append(f'{path}: {v} <= {s["exclusiveMinimum"]}')
    if isinstance(v, str) and 'pattern' in s and not re.search(s['pattern'], v): errs.append(f'{path}: {v!r} does not match {s["pattern"]}')
    if isinstance(v, dict):
        for k in s.get('required', []):
            if k not in v: errs.append(f'{path}: missing {k}')
        props, extra = s.get('properties', {}), s.get('additionalProperties', True)
        for k, x in v.items():
            if 'propertyNames' in s: check(s['propertyNames'], k, f'{path}.{k} (name)', errs)
            if k in props: check(props[k], x, f'{path}.{k}', errs)
            elif extra is False: errs.append(f'{path}: unexpected {k}')
            elif isinstance(extra, dict): check(extra, x, f'{path}.{k}', errs)
    if isinstance(v, list):
        if 'minItems' in s and len(v) < s['minItems']: errs.append(f'{path}: fewer than {s["minItems"]} items')
        if 'maxItems' in s and len(v) > s['maxItems']: errs.append(f'{path}: more than {s["maxItems"]} items')
        pre, it = s.get('prefixItems', []), s.get('items')
        for i, x in enumerate(v):
            sub = pre[i] if i < len(pre) else it if isinstance(it, dict) else None
            if sub is not None: check(sub, x, f'{path}[{i}]', errs)

def validate(doc, schema=None):
    global SCHEMA
    SCHEMA = schema or STATE_SCHEMA   # resolve() and the rest read the global
    try: return _validate(doc)
    finally: SCHEMA = STATE_SCHEMA

def _validate(doc):
    doc = normalise(SCHEMA, doc)
    try:
        import jsonschema
    except ImportError:
        errs = []; check(SCHEMA, doc, '$', errs); return errs
    v = jsonschema.Draft202012Validator(SCHEMA)
    return [f'$.{".".join(str(p) for p in e.absolute_path)}: {e.message}' for e in v.iter_errors(doc)]

def mock_states():
    spec = importlib.util.spec_from_file_location('lookout_mock', os.path.join(HERE, 'mock.py'))
    mock = importlib.util.module_from_spec(spec); spec.loader.exec_module(mock)
    sw = list(mock.SWITCHES)
    mock.configure([])
    state = mock.state()
    for group in ('devices', 'offline'):
        mac = state[group][0]['mac']
        for choice in ('light', 'auto'):
            args, why = mock.mock_spool.validate('rename', {'mac': mac, 'device_type': choice})
            assert not why and mock.write('rename', args)[0] == 200
            state = mock.state()
            device = next(d for d in state[group] if d['mac'] == mac)
            assert device.get('device_type') == ('light' if choice == 'light' else None)
            yield 'mock.py rename ' + group + ' ' + choice, state
    for dev in ('airtel', 'generic'):
        for combo in [()] + [(s,) for s in sw] + [tuple(sw)]:
            argv = ['--device', dev] + [f'--{s}' for s in combo]
            mock.configure(argv)
            for _ in range(3): yield 'mock.py ' + ' '.join(argv), mock.state()   # a few ticks: the feed is random
        for extra in (['--nodes=3'], ['--ap', '--nodes=3'], ['--nodes=5'], ['--ap', '--nodes=17'], ['--nodes=4', '--names=dup', '--same-id'], ['--ap', '--nodes=4', '--names=long', '--same-id'], ['--nodes=20', '--confirmed=all'], ['--nodes=5', '--confirmed=none', '--same-id'], ['--nodes=30', '--confirmed=mix', '--same-id=2'], ['--nodes=3', '--confirmed=all', '--same-id=2'], ['--nodes=4', '--missing=3'], ['--nodes=1', '--missing=2'], ['--aps=1'], ['--aps=3'], ['--empty', '--aps=2'], ['--ap', '--nodes=3', '--aps=2'], ['--nodes=5', '--confirmed=all', '--aps=8'], ['--aps=6', '--ubus'], ['--empty', '--aps=6', '--ubus'], ['--ap', '--aps=3', '--ubus'], ['--aps=3', '--ubus', '--roams'], ['--empty', '--aps=3', '--ubus', '--roams'], ['--nodes=3', '--confirmed=all', '--aps=8', '--ubus'], ['--aps=6', '--feeder'], ['--empty', '--aps=5', '--feeder', '--roams'], ['--ap', '--feeder'], ['--aps=3', '--ubus', '--live'], ['--aps=6', '--ubus', '--live', '--roams'], ['--empty', '--aps=3', '--ubus', '--live'], ['--aps=6', '--feeder', '--live'], ['--ap-states', '--roams'], ['--ap-states=moved,old,invalid,unsupported,https_only,waiting,small,feed', '--ap-slow'],
                      ['--aps=3', '--ubus', '--ap-sibling', '--ap-quiet', '--ap-nearby', '--no-hostapd', '--you-on-ap'], ['--aps=6', '--feeder', '--ap-quiet', '--no-hostapd'],
                      ['--empty', '--aps=3', '--ubus', '--ap-sibling', '--ap-quiet'], ['--no-wifi', '--aps=3', '--ubus', '--ap-quiet'],
                      ['--aps=3', '--ap-chain'], ['--aps=5', '--ap-chain', '--live', '--roams'], ['--empty', '--aps=3', '--ap-chain'], ['--showcase']):   # other lookouts on the network, access points
            argv = ['--device', dev] + extra
            mock.configure(argv)
            yield 'mock.py ' + ' '.join(argv), mock.state()
        for mode in mock.mock_vpn.MODES:   # the VPN page in every state (dev/mock_vpn.py), and with what turns it off
            for extra in (['--vpn=' + mode], ['--vpn=' + mode, '--ap'], ['--vpn=' + mode, '--empty'], ['--vpn=' + mode, '--vlans', '--aps=3', '--ubus']):
                argv = ['--device', dev] + extra
                mock.configure(argv)
                yield 'mock.py ' + ' '.join(argv), mock.state()

def mock_channels():
    import importlib
    sys.path.insert(0, HERE)
    mc = importlib.import_module('mock_channels')
    own = {'5': [{'bssid': '02:5a:11:3c:00:69', 'ssid': 'Home', 'ch': 44, 'width_mhz': 80, 'signal_dbm': -48, 'gen': 6}], '2.4': []}
    for opt in ({}, {'empty': True}, {'radar': 0}, {'radar': 3}, {'read-only-channels': True}, {'unread-busy': True}, {'own_nets': own}):
        yield 'mock_channels ' + json.dumps(opt), mc.channels(opt)
    # a change under way (op=chan_set): the document reports it and leaves the restarting radio out
    saved = dict(mc.LAST), dict(mc.SET)
    mc.change({'band': '5', 'ch': 149, 'width': 80}, {})
    yield 'mock_channels after chan_set', mc.channels({})
    mc.LAST.clear(); mc.LAST.update(saved[0]); mc.SET.clear(); mc.SET.update(saved[1])

def mock_perf():
    import importlib
    sys.path.insert(0, HERE)
    mp = importlib.import_module('mock_perf')
    yield 'performance off', {'v': 1, 'disabled': True}
    for opt in ({}, {'empty': True}, {'perf': 'tight'}, {'perf': 'pending'}, {'no-adguard': True}):
        yield 'mock_perf ' + json.dumps(opt), mp.perf(opt)

def roam_lines():
    """dev/mock.py writes roaming.lua's Logs lines itself: the cases roaming_test.lua checks the router against"""
    sys.path.insert(0, HERE)
    import mock
    f = json.load(open(os.path.join(HERE, '..', 'tests', 'fixtures', 'roam-lines.json')))
    return [f'mock.roam_text case {i}: want {c["want"]!r}, got {got!r}' for i, c in enumerate(f['cases'], 1)
            for got in [mock.roam_text(c['p'], c['cut'], lambda x: f['names'].get(x, x))] if got != c['want']]

def parity():
    """the access point parity switches show what they say (dev/mock.py mirrors nodes.lua, apfeed.lease_fill, api.lua wifi)"""
    sys.path.insert(0, HERE)
    import mock
    out = []
    def want(what, ok):
        if not ok: out.append('mock parity: ' + what)
    mock.APS = None
    mock.configure(['--aps=3', '--ubus', '--ap-sibling', '--ap-quiet', '--feeder', '--no-hostapd'])
    mock.seed_aps()
    for x in mock.APS: x['polled'] = 0
    s = mock.state(); macs = {d['mac'] for d in s['devices'] + s['offline']}
    up = next(n for n in s['nodes'] if n.get('name') == 'Upstairs')
    want("the first access point's second MAC is folded into it", '02:5a:11:3c:00:20' not in macs and '02:5a:11:3c:00:20' in up.get('macs', []))
    want('a nameless box not on the list stays a device, its second MAC too', {'60:32:b1:70:93:89', '60:32:b1:70:93:8a'} <= macs)
    q = [d for d in s['devices'] if d['mac'] in ('9a:31:c2:5e:10:07', '9a:31:c2:5e:10:08')]
    want('two quiet devices on the first access point, one with no address', len(q) == 2 and sum(1 for d in q if d['ip4'] is None) == 1)
    w = [d for d in s['devices'] if d['link'].get('type') == 'wired' and d['link'].get('node')]
    want("a feeder's wired-port devices are behind it, with no port rate of this router", w and all(d['link'].get('port') and d.get('rate_src') != 'port' for d in w))
    own = [d for d in s['devices'] if d['link'].get('type') == 'wifi' and not d['link'].get('node')]
    want("no hostapd: this router's own devices have no retries; the access points' keep theirs",
         all(d['link'].get('retry_pct') is None for d in own) and any(d['link'].get('retry_pct') is not None for d in s['devices'] if d['link'].get('node')))
    mock.configure(['--aps=2', '--ubus', '--ap-nearby', '--you-on-ap'])
    mock.seed_aps()
    for x in mock.APS: x['polled'] = 0
    mock.state(); nets = mock.own_nets()
    bss = {b['bssid'] for r in mock.state()['radios'] if r.get('node') for b in r['bss']}
    want("Channels hears the access points' own networks by the BSSIDs they report", nets['5'] and all(n['bssid'] in bss for n in nets['5'] + nets['2.4']))
    sta = mock.wifi('wifi', {})['sta']
    want('the Wi-Fi page reads a device on an access point from it', sta.get('node') == mock.APS[0]['id'])
    mock.APS = None
    return out

def main(paths):
    also = paths[:1] == ['--also']
    if also: paths = paths[1:]
    files = [(p, json.load(open(p))) for p in paths]
    rel = lambda p: os.path.relpath(p, os.path.join(HERE, '..'))
    docs = files if paths and not also else \
        [(rel(p), json.load(open(p))) for p in GOLDEN] + files + \
        [('dev/fixture.json', json.load(open(os.path.join(HERE, 'fixture.json'))))] + list(mock_states())
    chans = [] if paths and not also else list(mock_channels())
    perfs = [] if paths and not also else list(mock_perf())
    bad = 0
    for name, doc, schema in [(n, d, None) for n, d in docs] + [(n, d, CHANNELS_SCHEMA) for n, d in chans] + [(n, d, PERF_SCHEMA) for n, d in perfs]:
        errs = validate(doc, schema)
        if errs:
            bad += 1; print(f'check-schema: {name}'); [print('  ' + e) for e in errs[:20]]
    if not paths or also:
        for e in roam_lines() + parity(): bad += 1; print('check-schema: ' + e)
    seen = len({n for n, _ in docs})
    print(f'check-schema: {"ok" if not bad else "FAILED"}, {seen} documents against {os.path.relpath(SCHEMA_PATH)}'
          + (f', {len(chans)} against {os.path.relpath(CHANNELS_PATH)}' if chans else '')
          + (f', {len(perfs)} against {os.path.relpath(PERF_PATH)}' if perfs else ''))
    return 1 if bad else 0

if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
