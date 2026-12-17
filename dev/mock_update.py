"""Updates for dev/mock.py: op=update and op=update_check, as router/api.lua answers them from
lib/lookout/update.lua (view(), check()). The notes come from the repository's CHANGELOG.md, parsed
the way update.parse() does it.

  mode   'ok' (default): up to date, checked 3 h ago        'available': the third-newest release
         installed, the newest out (two releases of notes)  'error': the download site did not answer
         'updated': just updated (what changed: the notes of the release now installed)
         'never': not checked yet (--empty)                  'off': automatic checks off, never checked
         'dev': a development copy
         'failed': available, and the last "Update now" stopped at the install (its reason and log)
         'rolledback': available, the last one did not start and the old version was put back
         'stuck': an update runs and lookout never comes back (the page gives up after 5 minutes)
         'available@X.Y.Z': X.Y.Z is the newest release and the one before it is installed (the public
         demo pins the release it shows this way)
  POST update_install (available): a job that downloads (3 s), installs (3 s), restarts (op=update
  answers 503 for 6 s, the way the router is away), then runs the newest release ('updated').
  LOOKOUT_MOCK_INSTALL=fail makes it stop at the install instead."""
import os, re, time
HERE = os.path.dirname(os.path.abspath(__file__))
LINK = 'https://github.com/TheRohit/lookout/releases'
COMMAND = 'wget -qO- https://lookout.rohitm.dev/install.sh | sh'
RELEASES, ITEMS, CHARS = 6, 12, 400
MODES = ('ok', 'available', 'error', 'updated', 'never', 'off', 'dev', 'failed', 'rolledback', 'stuck')
S = {'mode': 'ok', 'checked': 0, 'tried': 0, 'auto': True}

def clean(s):
    s = re.sub(r'\[([^\]]*)\]\([^)]*\)', r'\1', s)
    s = re.sub(r'\s+', ' ', s).strip()
    return s if len(s) <= CHARS else s[:CHARS - 3].rstrip() + '…'

def parse(text, current=None, latest=None):
    """update.parse(): the releases newer than current, up to latest, newest first; and how many more"""
    def key(v): return tuple(int(x) for x in v.split('.'))
    out, more, r, sec, buf, kind = [], 0, None, None, None, None
    def flush():
        nonlocal buf
        if buf is None: return
        s = clean(' '.join(buf)); buf = None
        if not s or r is None or sec is None or sec.get('skip'): return
        if kind == 'li':
            r['n'] += 1
            if r['n'] > ITEMS: r['more'] = r.get('more', 0) + 1; return
            sec['items'].append(s)
        elif 'h' not in sec and not sec['items'] and 'intro' not in r: r['intro'] = s
        elif 'h' in sec and not sec['items'] and 'p' not in sec: sec['p'] = s
    def close():
        nonlocal r, sec, more
        flush()
        if r is None: return
        r['sections'] = [{k: v for k, v in x.items() if k != 'skip'} for x in r['sections'] if not x.get('skip') and (x['items'] or 'p' in x)]
        del r['n']
        if len(out) < RELEASES: out.append(r)
        else: more += 1
        r = sec = None
    for line in text.split('\n'):
        line = line.rstrip('\r')
        m = re.match(r'^## v?(\d+\.\d+\.\d+):?\s*(.*?)\s*$', line)
        if m:
            close()
            v = m.group(1)
            if (not current or key(v) > key(current)) and (not latest or key(v) <= key(latest)):
                sec = {'items': []}
                r = {'version': v, 'sections': [sec], 'n': 0}
                if m.group(2): r['title'] = clean(m.group(2))
        elif re.match(r'^##?\s', line): close()
        elif r is not None:
            h = re.match(r'^###\s+(.*?)\s*$', line); li = re.match(r'^\s?[-*]\s+(.*)$', line)
            if h:
                flush(); sec = {'h': clean(h.group(1)), 'items': [], 'skip': h.group(1).lower() == 'development'}; r['sections'].append(sec)
            elif li: flush(); buf, kind = [li.group(1)], 'li'
            elif not line.strip(): flush()
            elif buf is not None and ((kind == 'li' and line.startswith('  ')) or kind == 'p'): buf.append(line)
            else: flush(); buf, kind = [line], 'p'
    close()
    return out, more

def versions():
    v = re.findall(r'^## (\d+\.\d+\.\d+)', open(os.path.join(HERE, '..', 'CHANGELOG.md'), encoding='utf-8').read(), re.M)
    return v[v.index(S['pin']):] if S.get('pin') in v else v

def reset(mode):
    mode, _, pin = mode.partition('@')
    S['pin'] = None
    if pin and (mode != 'available' or pin not in versions()): raise SystemExit('mock.py: --update=available@X.Y.Z takes a release in CHANGELOG.md')
    if mode not in MODES: raise SystemExit('mock.py: --update is ' + '|'.join(MODES))
    now = int(time.time())
    S.clear(); S.update({'mode': mode, 'auto': mode != 'off', 'tried': 0, 'checked': 0, 'job': None, 'pin': pin or None})
    if mode in ('failed', 'rolledback', 'stuck'):
        S['mode'] = 'available'
        S['job'] = {'t0': now - (600 if mode != 'stuck' else 0), 'outcome': 'stuck' if mode == 'stuck' else mode}
    if S['mode'] in ('ok', 'available', 'updated'): S['tried'] = S['checked'] = now - 3 * 3600
    if mode == 'error': S['tried'] = now - 2 * 3600; S['checked'] = 0

FAIL_REASON = 'not enough flash: /overlay has 412 KB free and lookout needs about 2950 KB (with 1024 KB kept free); nothing was changed'
TAIL = ['$ sh install.sh --version {to}', 'lookout {to} for this router, OpenWrt 25.12.6', '  downloaded lookout-{to}-r1.apk, checked against SHA256SUMS', 'lookout: ' + FAIL_REASON]

def job(cur, to):
    """update_install.lua job(): the running or last job, from the timeline in S['job']"""
    j = S.get('job')
    if not j: return None
    t, out = time.time() - j['t0'], j['outcome']
    st = lambda i, text, s, d=None: {k: v for k, v in {'id': i, 'text': text, 'status': s, 'detail': d}.items() if v is not None}
    o = {'id': 'u1', 'from': j.get('from', cur), 'to': to, 't0': int(j['t0']), 'done': False}
    if out == 'stuck': t = min(t, 7)
    dl = 'running' if t < 3 else 'ok'
    ins = 'pending' if t < 3 else 'running' if t < 6 else 'failed' if out == 'failed' else 'ok'
    sta = 'pending' if t < 6 or out == 'failed' else 'running' if t < 12 else 'failed' if out == 'rolledback' else 'ok'
    o['steps'] = [st('download', f'Download lookout {to}', dl), st('install', f'Install {to}', ins), st('start', f'Start lookout {to}', sta,
                  f"lookout {to} didn't start." if sta == 'failed' else None)]
    if out == 'failed' and t >= 6:
        o.update(done=True, ok=False, error='install', reason=FAIL_REASON, t1=int(j['t0'] + 6), tail=[x.format(to=to) for x in TAIL])
    elif out == 'rolledback' and t >= 12:
        o['steps'].append(st('rollback', f"Put lookout {o['from']} back", 'ok'))
        o.update(done=True, ok=False, error='start', rolled_back=True, t1=int(j['t0'] + 30), tail=['$ sh install.sh --version ' + to, 'lookout ' + to + ' is running'])
    elif out == 'ok' and t >= 12:
        o.update(done=True, ok=True, t1=int(j['t0'] + 12))
    return o

def down():
    """the router is away while lookout restarts (6 to 12 s into an update; for good when stuck)"""
    j = S.get('job')
    if not j or j['outcome'] not in ('ok', 'stuck', 'rolledback'): return False
    t = time.time() - j['t0']
    return 6 <= t < 12 or (j['outcome'] == 'stuck' and t >= 6)

def install():
    """POST update_install"""
    v = view()
    if not v.get('install', {}).get('can'): return 409, {'error': 'update_no_update' if not v.get('newer') else 'update_running'}
    S['job'] = {'t0': time.time(), 'from': v['current'], 'outcome': 'fail' if os.environ.get('LOOKOUT_MOCK_INSTALL') == 'fail' else 'ok'}
    if S['job']['outcome'] == 'fail': S['job']['outcome'] = 'failed'
    return 200, {'ok': True, 'id': 'u1'}

def view():
    v = versions(); text = open(os.path.join(HERE, '..', 'CHANGELOG.md'), encoding='utf-8').read()
    j = S.get('job')
    if j and j['outcome'] == 'ok' and time.time() - j['t0'] >= 12 and S['mode'] == 'available':
        S['mode'] = 'updated'   # the new version answers
    mode = S['mode']
    cur = (v[1] if S.get('pin') else v[2]) if mode == 'available' else v[0]
    o = {'v': 1, 'current': 'dev' if mode == 'dev' else cur, 'auto': S['auto'], 'newer': False, 'notes': [], 'more': 0, 'command': COMMAND, 'link': LINK}
    if mode == 'dev': o['status'] = 'dev'; return o
    jv = job(v[1] if S.get('pin') else v[2], v[0])
    running = jv is not None and not jv['done']
    o['install'] = {'can': mode == 'available' and not running, 'job': jv}
    if not o['install']['can']: o['install']['why'] = 'running' if running else 'no_update'
    if mode == 'updated' and jv: o['current'] = jv['to']
    o['status'] = 'error' if mode == 'error' else 'never' if mode in ('never', 'off') else 'ok'
    if S['tried']: o['tried'] = S['tried']
    if S['checked']: o['checked'] = S['checked']
    if mode == 'error': o['error'] = 'unreachable'
    if o['status'] == 'ok':
        o['latest'] = v[0]
        if mode == 'available':
            o['newer'] = True; o['link'] = f'{LINK}/tag/v{v[0]}'
            o['notes'], o['more'] = parse(text, cur, v[0])
        if mode == 'updated':
            o['was'] = {'from': v[1], 'notes': parse(text, v[1], v[0])[0]}
    return o

def check():
    """POST update_check: the CLI asks the download site (a second here)"""
    time.sleep(1)
    now = int(time.time())
    S['tried'] = now
    if S['mode'] in ('never', 'off'): S['mode'] = 'ok'
    if S['mode'] != 'error': S['checked'] = now
    return 200, view()
