"""Settings → Cloud sync for dev/mock.py: answers the ops lib/lookout/sync/admin.lua serves
(sync, sync_client, sync_test, sync_preview, sync_estimate, sync_apply, sync_remove, history, history_hello)
with the same shapes, from an in-memory list of destinations. Levels as in sync/levels.lua:
totals keeps router figures, router events (addresses masked) and network-wide day totals;
devices adds devices, traffic and device events; full adds dns and flows.

  reset(device, rich)   airtel: the owner's Turso moved from turso.env (level full);
                        rich (--sync): also a failing webhook and a Prometheus endpoint
"""
import json, re, time, random

COLS = {'router': 'ts,wan_rx,wan_tx,cpu,mem,conns,clients', 'events': 'ts,mac,kind,text', 'days': 'day,v,j,ts',
        'devices': 'mac,name,host,ip,first_seen,last_seen', 'traffic': 'ts,mac,down,up,sig',
        'dns': 'ts,mac,ip,domain,app', 'flows': 'ts,mac,ip,dst,proto,port,bytes'}
NEED = {'router': 'totals', 'events': 'totals', 'days': 'totals', 'devices': 'devices', 'traffic': 'devices', 'dns': 'full', 'flows': 'full'}
RANK = {'totals': 1, 'devices': 2, 'full': 3}
LABEL = {'totals': 'Totals only', 'devices': 'Per device', 'full': 'Per device and sites'}
NOTE = {'events': {'totals': 'Router events only'}, 'days': {'totals': 'Whole-home figures only', 'devices': 'Without server locations'}}
ORDER = ['router', 'events', 'days', 'devices', 'traffic', 'dns', 'flows']
PER_ROW = {'router': 1440, 'events': 30, 'devices': 0, 'traffic': 1440, 'dns': 2500, 'flows': 900}
BYTES = {'router': 70, 'events': 90, 'days': 2500, 'devices': 90, 'traffic': 60, 'dns': 85, 'flows': 95}
S = {'sinks': [], 'fx': None}


def reset(device, rich, fx):
    t = int(time.time()); S['fx'] = fx
    S['sinks'] = []
    S['can_install'] = device != 'airtel'
    S['clients'] = {'mode': 'auto', 'active': 'curl', 'curl': True, 'openssl': rich}
    if device == 'airtel':
        S['sinks'].append({'id': 'turso', 'label': 'Turso', 'type': 'libsql', 'enabled': True, 'url': 'libsql://lookout-home.turso.io', 'level': 'full', 'interval': 3600,
                           'has_token': True, 'legacy': False, 'src': 'file', 'migrated_from': 'turso.env',
                           'status': {'id': 'turso', 'type': 'libsql', 'queued_rows': 412, 'queued_batches': 1, 'dropped': 0, 'last_ok': t - 140, 'fails': 0}})
    if rich:
        S['sinks'].append({'id': 'home_hook', 'label': 'Home webhook', 'type': 'webhook', 'enabled': True, 'url': 'https://hooks.example.net/lookout', 'level': 'totals', 'interval': 900,
                           'header_name': 'Authorization', 'has_token': True, 'legacy': False, 'src': 'file',
                           'status': {'id': 'home_hook', 'type': 'webhook', 'queued_rows': 1880, 'queued_batches': 3, 'dropped': 0, 'last_ok': t - 7400,
                                      'err': '%d HTTP 503' % (t - 200), 'fails': 3, 'next_retry': t + 420}})
        S['sinks'].append({'id': 'prometheus', 'label': 'Prometheus metrics', 'type': 'metrics', 'enabled': True, 'level': 'totals', 'interval': 3600, 'has_token': True, 'legacy': False, 'src': 'file', 'status': None})


def state_sync():
    """state.json's sync object, in the shape model.js reads (sinks[])."""
    return {'sinks': [{'id': s['id'], 'type': s['type'], 'on': s['enabled'], 'level': s['level'], 'queued': (s['status'] or {}).get('queued_rows', 0),
                       'last_ok': (s['status'] or {}).get('last_ok'), 'err': (s['status'] or {}).get('err'), 'dropped': (s['status'] or {}).get('dropped', 0)}
                      for s in S['sinks'] if s['type'] != 'metrics']}


def ok_for(level, tbl): return RANK[level] >= RANK[NEED[tbl]]


def scrub(t):
    t = re.sub(r'([0-9a-f]{2}:){5}[0-9a-f]{2}', '<mac>', t)
    return re.sub(r'\d+\.\d+\.\d+\.\d+', '<ip>', t)


def samples():
    fx = S['fx'] or {}; t = int(time.time()); devs = (fx.get('devices') or [])[:3]
    rnd = random.Random(7)
    out = {'router': [[t - 60, 1284000000, 92000000, 23.4, 41.2, 512, len(fx.get('devices') or [])], [t - 0, 1291000000, 92400000, 19.8, 41.3, 498, len(fx.get('devices') or [])]],
           'events': [[t - 900, 'router', 'wan', 'Internet back after 42 s (gateway 100.64.0.1)']] + [[t - 400, d['mac'], 'join', 'Connected to Home at -61 dBm on channel 44.'] for d in devs[:1]],
           'devices': [[d['mac'], d.get('name') or d.get('hostname') or 'Device', d.get('hostname') or '', d.get('ip4') or '', t - 86400 * 30, t] for d in devs],
           'traffic': [[t - 60, d['mac'], rnd.randint(10_000, 9_000_000), rnd.randint(1000, 400_000), -60 - rnd.randint(0, 15)] for d in devs],
           'dns': [[t - 30, devs[0]['mac'] if devs else '', devs[0].get('ip4') if devs else '', 'i.ytimg.com', 'YouTube'], [t - 28, devs[0]['mac'] if devs else '', devs[0].get('ip4') if devs else '', 'api.example.com', 'NULL']],
           'flows': [[t - 30, devs[0]['mac'] if devs else '', devs[0].get('ip4') if devs else '', '142.250.183.14', 'tcp', 443, 1_840_220]]}
    return out


def day_rec(level):
    d = {'p': [40, 41, 38], 'pn': [10, 10, 9], 'pl': [0, 0, 0], 'i': [3, 4, 2], 'ia': [1, 1, 1], 'rx': 38_400_000_000, 'tx': 2_100_000_000, 'out': [[int(time.time()) - 50000, 'drop', 'line', 42]]}
    if level == 'totals': d['apps'] = {'YouTube': 14400, 'Netflix': 5200, 'WhatsApp': 900}
    if level in ('devices', 'full'): d['dev'] = {'<per-device>': {'h': [5, 5], 's': {'YouTube': 3600}}}
    if level == 'full': d['geo'] = {'v': 2, 'c': {'US': 61, 'IN': 30, 'SG': 9}}
    return d


def preview(sink):
    level = sink.get('level') or 'totals'
    if sink.get('type') == 'metrics': level = 'totals'
    sm = samples(); tables = {}
    for t in ORDER:
        cols = COLS[t].split(','); okt = ok_for(level, t)
        if t == 'days':
            rows = [[time.strftime('%Y-%m-%d', time.localtime(time.time() - 86400)), '1', json.dumps(day_rec(level), separators=(',', ':')), str(int(time.time()))]] if okt else []
        else:
            rows = sm.get(t, []) if okt else []
            if okt and t == 'events' and level == 'totals': rows = [[r[0], r[1], r[2], scrub(r[3])] for r in rows if r[1] == 'router']
        tables[t] = {'cols': cols, 'removed_cols': [] if okt else sorted(cols), 'rows': [[('NULL' if v is None else str(v)) for v in r] for r in rows], 'n': len(rows),
                     'note': 'Not sent at this level' if not okt else NOTE.get(t, {}).get(level)}
    body = ''
    if sink.get('type') == 'webhook':
        body = json.dumps({'router_id': 'home', 'schema': 1, 'seq': 1796488866000, 'sent_at': int(time.time()), 'level': level,
                           'tables': {t: {'cols': tables[t]['cols'], 'rows': tables[t]['rows'][:2]} for t in ORDER if tables[t]['rows']}}, separators=(',', ':'))
    elif sink.get('type') == 'libsql':
        sql = [f"INSERT INTO {t}({','.join(tables[t]['cols'])},router) VALUES " + ','.join('(' + ','.join(("'" + v + "'") if not re.fullmatch(r'-?[\d.]+', v) else v for v in r) + ",'home')" for r in tables[t]['rows'][:2])
               for t in ORDER if tables[t]['rows'] and t != 'days']
        body = json.dumps({'requests': [{'type': 'execute', 'stmt': {'sql': s}} for s in sql] + [{'type': 'close'}]}, indent=1)
    return {'level': level, 'order': ORDER, 'tables': tables, 'body_sample': body[:6000], 'collector': True}


def estimate(sink, ndev, sites):
    out = {}
    for lv in ('totals', 'devices', 'full'):
        rows = b = 0
        for t in ORDER:
            if not ok_for(lv, t): continue
            n = 1 if t == 'days' else PER_ROW[t] * (ndev if t in ('traffic', 'dns', 'flows') else 1) // (1 if t != 'dns' else 4) + (ndev if t == 'devices' else 0)
            if t == 'events' and lv == 'totals': n = 6
            rows += n; b += n * BYTES[t]
        out[lv] = {'rows_day': rows, 'mb_day': round(b / 1e6, 2)}
    lv = sink.get('level') or 'totals'
    return {'rows_day': out[lv]['rows_day'], 'mb_day': out[lv]['mb_day'], 'basis': 'measured', 'hours': 26.5, 'levels': out}


def find(i): return next((s for s in S['sinks'] if s['id'] == i), None)


def origin(u):
    m = re.match(r'^(\w+)://([\w.-]+)(?::(\d+))?', u or '')
    if not m: return None
    sch = 'https' if m.group(1).lower() in ('libsql', 'turso') else m.group(1).lower()
    return (sch, m.group(2).lower(), int(m.group(3) or (443 if sch == 'https' else 80)))


def again(cur, sink, token):
    """sync/admin.lua: a saved secret is used only at the address it was saved for"""
    if not cur or token or cur.get('type') == 'metrics' or origin(sink.get('url')) == origin(cur.get('url')): return None
    return 400, {'ok': False, 'error': 'secret_again', 'detail': 'The address changed. Enter the shared secret again.' if sink.get('type') == 'webhook' else 'The address changed. Enter the database token again.'}


def route(op, body, features, ndev):
    """(status, json) for a sync op, or None when op isn't one of them."""
    if op == 'sync_client':
        mode = body['client']
        if body.get('install'):
            if mode == 'auto' or not S['can_install']: return 400, {'ok': False, 'detail': 'Cannot install this client.'}
            time.sleep(.5)
            S['clients'][mode] = True
        if mode != 'auto' and not S['clients'][mode]: return 400, {'ok': False, 'detail': 'That HTTPS client is unavailable.'}
        S['clients'].update(mode=mode, active='curl' if mode == 'auto' else mode)
        return 200, {'ok': True, 'clients': S['clients']}
    if op == 'sync':
        capabilities = {} if body.get('known_client') == S['clients']['mode'] else {'can_install': S['can_install'], 'clients': S['clients']}
        return 200, {**capabilities, 'sinks': S['sinks'], 'where': 'file', 'per_device_domains': bool(features.get('per_device_domains')) or any(s['level'] == 'full' for s in S['sinks']),
                     'history_source': 'auto', 'queue_mb': 4, 'router_id': 'home', 'collector': True, 'levels': LABEL}
    if op == 'history_hello':
        return (200, {'n': 210, 'first': '2026-05-11', 'last': time.strftime('%Y-%m-%d', time.localtime(time.time() - 86400))}) if any(s['type'] == 'libsql' and s['enabled'] for s in S['sinks']) else (404, {'error': 'no libSQL destination'})
    if op == 'history': return None   # mock.py answers from its /lt/ data
    d = (body or {}).get('sink') or {}
    cur = find(d.get('id') or '') or {}
    sink = dict(cur); sink.update({k: v for k, v in d.items() if v is not None})
    if op == 'sync_preview': return 200, preview(sink)
    if op == 'sync_estimate': return 200, estimate(sink, ndev, features.get('per_device_domains'))
    if op == 'sync_test':
        time.sleep(.5)
        if sink.get('type') == 'metrics':
            return 200, {'ok': True, 'detail': 'Prometheus reads /api/x?op=metrics with the bearer token. Add this to prometheus.yml:',
                         'scrape': "scrape_configs:\n  - job_name: lookout\n    metrics_path: /api/x\n    params: { op: [metrics] }\n    authorization: { credentials_file: /etc/prometheus/lookout.token }\n    static_configs:\n      - targets: ['192.168.1.1:8080']"}
        u = sink.get('url') or ''
        if not re.match(r'^https://[\w.-]+', u, re.I):
            if sink.get('type') != 'libsql': return 200, {'ok': False, 'detail': 'Start the webhook URL with https://.'}
            if not re.match(r'^(libsql|turso)://[\w.-]+', u, re.I): return 200, {'ok': False, 'detail': 'Start the database URL with turso://, libsql:// or https://.'}
        retry = again(cur, sink, body.get('token'))
        if retry: return retry
        if 'fail' in u: return 200, {'ok': False, 'detail': 'The receiver answered HTTP 401. Check that it uses the same shared secret.'}
        return 200, ({'ok': True, 'detail': 'Connected. The tables are up to date.', 'layout': 'current'} if sink.get('type') == 'libsql' else {'ok': True, 'detail': 'The receiver accepted a signed test batch (HTTP 200).'})
    if op == 'sync_apply':
        retry = again(cur, sink, body.get('token'))
        if retry: return retry
        if not re.fullmatch(r'[A-Za-z0-9_]{1,24}', sink.get('id') or ''): return 400, {'ok': False, 'detail': 'Use only letters, digits and _ in the id, 24 at most.'}
        if sink.get('type') != 'metrics' and not body.get('token') and not cur.get('has_token'):
            return 400, {'ok': False, 'detail': 'Enter the shared secret. The receiver uses it to check each batch.' if sink.get('type') == 'webhook' else 'Enter the database token.'}
        made = None
        if sink.get('type') == 'metrics': sink['level'] = 'totals'; sink.pop('url', None)
        if sink.get('type') == 'metrics' and not cur: made = ''.join(random.choice('0123456789abcdef') for _ in range(32))
        sink['has_token'] = True; sink.setdefault('status', {'id': sink['id'], 'type': sink['type'], 'queued_rows': 0, 'queued_batches': 0, 'dropped': 0} if sink['type'] != 'metrics' else None)
        sink.setdefault('legacy', False); sink.setdefault('src', 'file'); sink.setdefault('interval', 3600); sink.setdefault('enabled', True)
        if cur: S['sinks'][S['sinks'].index(cur)] = sink
        else: S['sinks'].append(sink)
        return 200, {'ok': True, 'detail': 'Saved. Sending starts within a minute.' if sink.get('enabled') else 'Saved. It is off, so nothing is sent.', 'token': made}
    if op == 'sync_remove':
        c = find((body or {}).get('id') or '')
        if not c: return 400, {'ok': False, 'detail': 'That destination no longer exists. Reload the page.'}
        S['sinks'].remove(c); return 200, {'ok': True}
    return None
