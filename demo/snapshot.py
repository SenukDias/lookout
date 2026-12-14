"""Builds the static demo in demo/public: the dashboard (router/www) plus one snapshot of what
dev/mock.py answers, taken when this runs. demo.js answers the page's API calls from that snapshot
in the browser, so the demo needs no server.

  python3 demo/snapshot.py

Every GET the pages make is asked of the mock once (op=state several times, so live numbers move)
and saved in public/demo-data.json; demo.js is stamped with the snapshot's time, which becomes the
page's clock, so an old snapshot still reads as "now"."""
import io, json, os, re, shutil, sys, time

os.environ['TZ'] = 'Asia/Kolkata'   # the fixture is a home in India: its days and evenings line up
time.tzset()
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, os.path.join(ROOT, 'dev'))
import mock
mock.configure(['--showcase'])   # every feature on: access points, roaming, VPN, VLANs, updates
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


now = time.time()
days = [time.strftime('%Y-%m-%d', time.localtime(now - 86400 * i)) for i in range(40)]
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
data = {'t': int(now * 1000), 'a': {p: ask(p) for p in paths}, 's': [ask('/api/x?op=state')[1] for _ in range(4)]}

out = os.path.join(HERE, 'public')
shutil.rmtree(out, ignore_errors=True)
shutil.copytree(os.path.join(ROOT, 'router', 'www'), out)
with open(os.path.join(out, 'demo-data.json'), 'w') as f: json.dump(data, f, separators=(',', ':'))
js = open(os.path.join(HERE, 'demo.js')).read().replace('__SNAPSHOT_MS__', str(data['t']))
with open(os.path.join(out, 'demo.js'), 'w') as f: f.write(js)
tag = '<script src="demo.js"></script>\n<link rel="preload" href="demo-data.json" as="fetch" crossorigin>\n'
for page in ('index.html', 'setup.html'):
    p = os.path.join(out, page); s = open(p).read()
    s, n = re.subn(r'(<title>[^<]*</title>\n)', lambda m: m.group(1) + tag, s, count=1)
    if n != 1: raise SystemExit(f'snapshot.py: no <title> line in {page}')
    open(p, 'w').write(s)
print(f'demo/public: {len(data["a"])} answers, {len(data["s"])} states, '
      f'{os.path.getsize(os.path.join(out, "demo-data.json")) // 1024} KiB of data')
