"""Builds the static demo in demo/public: the dashboard (router/www) plus one snapshot of what
dev/mock.py answers (enriched with Lookout-Mxv 30-day per-device flow history), taken when this
runs. demo.js answers the page's API calls from that snapshot in the browser, so the demo needs
no server.

  python3 demo/snapshot.py

Every GET the pages make is asked of the mock once (op=state several times, so live numbers move)
and saved in public/demo-data.json; demo.js is stamped with the snapshot's time, which becomes the
page's clock, so an old snapshot still reads as "now"."""
import hashlib, io, json, os, random, re, shutil, sys, time

os.environ['TZ'] = 'Asia/Kolkata'   # the fixture is a home in India: its days and evenings line up
time.tzset()
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, os.path.join(ROOT, 'dev'))
import mock
mock.configure(['--showcase', '--ap-chain'])   # every feature on: AP chains, roaming, VPN, VLANs, updates
mock.time.sleep = lambda s: None     # the mock waits to look like a router


class Headers(dict):
    def get(self, k, d=None): return super().get(k.lower(), d)


class Handler(mock.H):
    """mock.H without a socket: the request comes from memory, the answer goes to a buffer."""
    def __init__(self, path):
        self.command, self.path, self.headers = 'GET', path, Headers({'content-length': '0'})
        self.rfile, self.wfile = io.BytesIO(), io.BytesIO()
        self.request_version, self.requestline = 'HTTP/1.1', f'GET {path} HTTP/1.1'
        self.client_address, self.close_connection = ('0.0.0.0', 0), True
    def auth(self): return True


def ask(path):
    h = Handler(path); h.route('GET')
    head, _, body = h.wfile.getvalue().partition(b'\r\n\r\n')
    return [int(head.split(b' ')[1]), json.loads(body or b'{}')]


def enrich_day(dt, day_doc, dev_meta, now_ts, is_recent):
    """Add MvX per-device rx/tx/hr/ab2/dom2/dst2/flw so 30-day device history and Live Activity work."""
    r = random.Random('mvx-' + dt)
    devs = day_doc.get('dev') or {}
    y, m, dd = map(int, dt.split('-'))
    day_start = int(time.mktime((y, m, dd, 0, 0, 0, 0, 0, -1)))
    day_end = min(int(now_ts), day_start + 86390)
    tot_rx, tot_tx = 0, 0
    for mac, x in devs.items():
        if not isinstance(x, dict):
            continue
        b = int(x.get('b') or 0)
        if b <= 0:
            continue
        tx = max(int(b * (0.06 + r.random() * 0.08)), 1024)
        rx = max(b - tx, 1024)
        x['rx'] = rx
        x['tx'] = tx
        tot_rx += rx
        tot_tx += tx

        # 24-hour distribution
        hr = {}
        weights = [0.2 if h < 7 else (1.5 if 19 <= h <= 23 else 0.9) for h in range(24)]
        max_h = time.localtime(now_ts).tm_hour if dt == time.strftime('%Y-%m-%d', time.localtime(now_ts)) else 23
        wsum = sum(weights[:max_h + 1]) or 1.0
        for h in range(max_h + 1):
            frac = (weights[h] / wsum) * (0.8 + r.random() * 0.4)
            hr[str(h)] = [int(rx * frac), int(tx * frac)]
        x['hr'] = hr

        # Per-app breakdown (ab2: [rx, tx, flows, last_ts])
        apps = x.get('app') if isinstance(x.get('app'), dict) else {}
        ab2 = {}
        app_sum = sum(apps.values()) or 1
        for ap, cnt in apps.items():
            share = cnt / app_sum
            arx = int(rx * share)
            atx = int(tx * share)
            ts = r.randint(max(day_start, day_end - 21600), day_end)
            ab2[ap] = [arx, atx, max(1, int(cnt)), ts]
        if not ab2:
            ab2['Other'] = [rx, tx, max(1, int(x.get('q') or 1)), day_end]
        x['ab2'] = ab2

        # Per-domain and destination breakdown (dom2 / dst2)
        doms = x.get('dom') if isinstance(x.get('dom'), dict) and x.get('dom') else {}
        if not doms:
            ip4 = (dev_meta.get(mac) or {}).get('ip4')
            src_doms = mock.DOMS.get(ip4, []) if ip4 else []
            if src_doms:
                doms = {dm: max(1, cnt * r.randint(2, 8)) for dm, cnt in src_doms}
            else:
                doms = {'connectivitycheck.gstatic.com': 12, 'api.github.com': 6}
            x['dom'] = doms
        dom2, dst2, flw = {}, {}, []
        dom_items = sorted(doms.items(), key=lambda kv: -kv[1])[:10]
        dom_sum = sum(v for _, v in dom_items) or 1
        for idx, (dm, cnt) in enumerate(dom_items):
            share = cnt / dom_sum
            drx = int(rx * share)
            dtx = int(tx * share)
            ts = r.randint(max(day_start, day_end - 3600 if is_recent else day_end - 28800), day_end)
            dom2[dm] = [drx, dtx, max(1, int(cnt)), ts]
            ip = f'104.{16 + (idx * 7) % 100}.{20 + (sum(ord(c) for c in dm) % 200)}.{10 + idx}'
            dst2[f'{dm}|{ip}'] = [drx, dtx, max(1, int(cnt)), ts]
            if is_recent and len(flw) < 12:
                ap = mock.appof(dm) or next(iter(apps), 'Web')
                flw.append([ts, ap, dm, ip, 'tcp' if idx % 4 else 'udp', 443, max(4096, drx // 4), max(512, dtx // 4)])
        x['dom2'] = dom2
        x['dst2'] = dst2
        if flw:
            x['flw'] = sorted(flw, key=lambda row: -row[0])

    if tot_rx > 0:
        day_doc['rx'] = max(int(day_doc.get('rx') or 0), tot_rx)
    if tot_tx > 0:
        day_doc['tx'] = max(int(day_doc.get('tx') or 0), tot_tx)


now = time.time()
days = [time.strftime('%Y-%m-%d', time.localtime(now - 86400 * i)) for i in range(40)]
days_30 = sorted(days[:31])
paths = ['/api/x?op=ins', '/api/x?op=ins&map=1', '/api/x?op=wifi', '/api/x?op=channels', '/api/x?op=sync',
         '/api/x?op=vpn', '/api/x?op=perf', '/api/x?op=update',
         '/api/x?op=history_hello', '/api/x?op=remote', '/api/x?op=doctor',
         '/lt/hello', f'/lt/days?from={days[-1]}',
         '/api/remote/status',
         '/api/setup/status', '/api/setup/detect', '/api/setup/interfaces', '/api/setup/netdevs',
         '/api/setup/storage', '/api/setup/firstdata'] + [f'/api/x?op=day&date={d}' for d in days]
real_time = time.time
for i in range(60, 0, -1):   # Live connections fill up one poll at a time: play the last few minutes first
    time.time = lambda t=now - i * 4: t; ask('/api/x?op=state')
time.time = real_time
answers = {p: ask(p) for p in paths}
states = [ask('/api/x?op=state')[1] for _ in range(4)]

# Enrich states with full 30-day list, active feed, LAN ping, Blocked domains, and per-device using/flows for Live Activity
dev_meta = {d['mac']: d for d in (states[0].get('devices') or [])}
for idx, st in enumerate(states):
    st['days'] = days_30
    st.setdefault('wan', {}).setdefault('latency_ms', {})['lan'] = 0.7
    st.setdefault('router', {})['temp_c'] = round(48.2 + idx * 0.3, 1)
    st.setdefault('adblock', {}).setdefault('deny', ['doubleclick.net', 'telemetry.example.com'])
    feed = list(st.get('feed') or [])
    for d in (st.get('devices') or []):
        ip4 = d.get('ip4')
        doms = mock.DOMS.get(ip4, [])
        if doms:
            apps_seen = []
            sites_seen = []
            flows = list(d.get('flows') or [])
            for dm, cnt in doms[:5]:
                ap = mock.appof(dm)
                if ap and ap not in [x[0] for x in apps_seen]:
                    apps_seen.append([ap, max(1, cnt // 10)])
                elif not ap and dm not in [x[0] for x in sites_seen]:
                    sites_seen.append([dm, max(1, cnt // 10)])
                if len(flows) < 4:
                    flows.append([dm, 'tcp', 443, (cnt * 12000) + idx * 1500, ap or None])
                if len(feed) < 40:
                    feed.append([int(now) - len(feed) * 5, ip4, dm, 'tcp', 443, cnt * 8500])
            u = d.setdefault('using', {'apps': [], 'sites': [], 'ips': 2, 'p2p': None, 'cast': None, 'castto': None, 'media': []})
            if not u.get('apps'):
                u['apps'] = apps_seen
            if not u.get('sites'):
                u['sites'] = sites_seen
            d['flows'] = flows
    st['feed'] = sorted(feed, key=lambda f: -f[0])[:60]
    evs = [list(e) for e in (st.get('events') or []) if isinstance(e, (list, tuple)) and len(e) >= 4]
    existing_who = {(str(e[1]).lower(), str(e[2])) for e in evs if len(e) >= 3}
    for d_i, d in enumerate(st.get('devices') or []):
        mac = str(d.get('mac') or '').lower()
        if not mac:
            continue
        k = d.get('conn') or {}
        if isinstance(k, dict):
            band = k.get('band') or ('wired' if k.get('type') == 'wired' else 'wifi')
            if band in ('5', '2.4'):
                band = f'{band} GHz'
            ch = k.get('channel')
            conn_s = int(k.get('connected_s') or (1800 + d_i * 640))
        else:
            band = '5 GHz' if d_i % 2 == 0 else '2.4 GHz'
            ch = None
            conn_s = 1800 + d_i * 640
        join_ts = int(now - conn_s)
        if (mac, 'join') not in existing_who:
            lbl = f'Joined on {band}' + (f' (ch {ch})' if ch else '')
            evs.append([join_ts, mac, 'join', lbl])
            existing_who.add((mac, 'join'))
        ip4 = d.get('ip4')
        if ip4 and d_i < 4 and (mac, 'ip') not in existing_who:
            evs.append([join_ts + 2, mac, 'ip', f'Assigned IP {ip4}'])
            existing_who.add((mac, 'ip'))
        if band == '5 GHz' and d_i in (0, 2) and (mac, 'roam') not in existing_who:
            evs.append([int(now - 900 - d_i * 420), mac, 'roam', 'Switched 2.4 GHz -> 5 GHz (ch 36)'])
            existing_who.add((mac, 'roam'))
    st['events'] = sorted(evs, key=lambda e: int(e[0]))[-200:]

# Enrich perf mock with 1.0.5.1 per-core, split, IRQ, slab, conntrack, storage, and rss_bytes fields
perf_ans = answers.get('/api/x?op=perf')
if perf_ans and perf_ans[0] == 200 and isinstance(perf_ans[1], dict):
    pf = perf_ans[1]
    pf.setdefault('cpu_cores', [14.2, 8.6])
    pf.setdefault('cpu_split', {'user': 5.4, 'sys': 3.1, 'irq': 2.8, 'idle': 88.7})
    pf.setdefault('intr_s', 1840)
    pf.setdefault('temp_c', 48.5)
    pf.setdefault('conntrack', {'count': 929, 'max': 40960})
    pf.setdefault('storage', {'overlay': {'total': 8519680, 'free': 4613734}, 'data': {'total': 29742661632, 'free': 27700000000}, 'data_path': '/srv/lookout'})
    pm = pf.setdefault('mem', {})
    pm.setdefault('buffers', 14680064)
    pm.setdefault('cached', 46137344)
    pm.setdefault('slab', 28835840)
    pm.setdefault('sreclaim', 12582912)
    pm.setdefault('sunreclaim', 16252928)
    pm.setdefault('swap_total', 536870912)
    pm.setdefault('swap_free', 531000000)
    for g in (pf.get('groups') or []):
        for p in (g.get('top') or []):
            if 'rss_bytes' not in p and 'mem_bytes' in p:
                p['rss_bytes'] = p['mem_bytes']

for idx, dt in enumerate(days):
    resp = answers.get(f'/api/x?op=day&date={dt}')
    if resp and resp[0] == 200 and isinstance(resp[1], dict):
        enrich_day(dt, resp[1], dev_meta, now, is_recent=(idx < 3))

data = {'t': int(now * 1000), 'a': answers, 's': states}

out = os.path.join(HERE, 'public')
shutil.rmtree(out, ignore_errors=True)
shutil.copytree(os.path.join(ROOT, 'router', 'www'), out)
with open(os.path.join(out, 'demo-data.json'), 'w') as f: json.dump(data, f, separators=(',', ':'))
js = open(os.path.join(HERE, 'demo.js')).read().replace('__SNAPSHOT_MS__', str(data['t']))
with open(os.path.join(out, 'demo.js'), 'w') as f: f.write(js)

# Stamp ?v=<md5> and lookout-version onto html pages like packaging/stage.sh
ver_path = os.path.join(ROOT, 'packaging', 'VERSION')
ver = open(ver_path).read().strip() if os.path.isfile(ver_path) else ''
hashes = {}
for fn in os.listdir(out):
    if fn.endswith(('.js', '.css')) and fn != 'demo.js':
        hashes[fn] = hashlib.md5(open(os.path.join(out, fn), 'rb').read()).hexdigest()[:8]

tag = '<script src="demo.js"></script>\n<link rel="preload" href="demo-data.json" as="fetch" crossorigin>\n'
for page in ('index.html', 'setup.html'):
    p = os.path.join(out, page); s = open(p).read()
    s, n = re.subn(r'(<title>[^<]*</title>\n)', lambda m: m.group(1) + tag, s, count=1)
    if n != 1: raise SystemExit(f'snapshot.py: no <title> line in {page}')
    if ver:
        s = s.replace('<meta name="lookout-version" content="">', f'<meta name="lookout-version" content="{ver}">')
    for fn, h8 in hashes.items():
        s = s.replace(f'src="{fn}"', f'src="{fn}?v={h8}"').replace(f'href="{fn}"', f'href="{fn}?v={h8}"')
    open(p, 'w').write(s)

# GitHub Pages SPA fallback + bypass Jekyll processing
shutil.copyfile(os.path.join(out, 'index.html'), os.path.join(out, '404.html'))
open(os.path.join(out, '.nojekyll'), 'w').close()

print(f'demo/public: {len(data["a"])} answers, {len(data["s"])} states, '
      f'{os.path.getsize(os.path.join(out, "demo-data.json")) // 1024} KiB of data')
