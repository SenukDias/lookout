"""op=perf for dev/mock.py: the Performance page's document (lib/lookout/analytics/perf.lua, <run>/perf.json).

A two-core router with 477 MB, as the Home mock. The ad blocker updates its lists about 20 minutes ago
and at 2:00 am; lookout writes its summary every 15 minutes; Wi-Fi scanned for a quieter channel at 8:15 am.
  perf(opt) -> dict   opt: the mock's OPT (empty: a fresh install, the numbers of now and no history yet;
                      no-adguard / no-adblock: no ad blocker service; perf: 'tight' memory nearly full,
                      'pending' the first answer before the router has a reading, 'gap' lookout stopped
                      from 2 am until an hour ago, so both histories still hold readings from before the stop,
                      'restart' lookout restarted twice in the last hour: 4 and 3 minutes with no readings)
"""
import random, time, math

TOTAL = 488062976   # as dev/fixture.json: 477 MB the way the dashboard counts (kB / 1000)
# id -> (processor share now %, private memory MB, processes [(pid, name, share of the group's time, MB)])
GROUPS = {
    'net': (3.2, None, []),
    'wifi': (2.3, 7.9, [(1532, 'hostapd', .75, 5.8), (1488, 'wpa_supplicant', .25, 2.1)]),
    'ads': (1.7, 61.4, [(2210, 'AdGuardHome', 1, 61.4)]),
    'lookout': (1.9, 26.9, [(2011, 'lookoutd.lua', .7, 18.2), (2044, 'uhttpd', .2, 2.4), (2050, 'ap-listen.lua', .1, 6.3)]),
    'dns': (0.7, 5.3, [(1720, 'dnsmasq', .8, 4.1), (1641, 'odhcpd', .2, 1.2)]),
    'sys': (1.2, 16.4, [(1102, 'netifd', .35, 3.0), (1290, 'rpcd', .2, 2.6), (1, 'procd', .15, 1.8), (1001, 'logd', .1, 1.4),
                        (988, 'ubusd', .1, 1.1), (1350, 'dropbear', .05, 0.9), (1825, 'uhttpd', .05, 1.9), (420, 'kworker/0:2', 0, None)]),
    'svc:nlbwmon': (0.3, 3.1, [(1999, 'nlbwmon', 1, 3.1)]),
}
BASE = {'net': 1.5, 'wifi': 1.1, 'ads': .7, 'lookout': .8, 'dns': .3, 'sys': .5, 'svc:nlbwmon': .15}


def _hist(sec, n, now, rng, ads, tight, gap=False, restart=False):
    end = int(now // sec) * sec - sec
    t = [end - (n - 1 - i) * sec for i in range(n)]
    if restart and sec == 60:   # minutes 32-35 and 7-9 before now are missing (the ring holds fewer readings)
        t = [x for x in t if not (32 <= (end - x) // 60 <= 35 or 7 <= (end - x) // 60 <= 9)]
    if gap:   # the readings from before the stop stay in the ring, ahead of the 45 minutes since
        back = 45 * 60 // sec
        t = [x - 10 * 3600 if i < n - back else x for i, x in enumerate(t)]
    g = {k: [] for k in BASE if ads or k != 'ads'}
    cpu, mem = [], []
    for ts in t:
        lt = time.localtime(ts)
        hour = lt.tm_hour + lt.tm_min / 60
        busy = max(.15, math.sin((hour - 7) / 24 * math.pi * 2 - .4) * .5 + .55)   # evening streaming, quiet nights
        if sec == 60 and 14 <= (now - ts) / 60 <= 17: busy += 1.4                   # a big download a quarter hour ago
        tot = 0
        for k in g:
            v = BASE[k] * (.7 + rng.random() * .6) * (busy * 2.2 if k == 'net' else 1)
            if k == 'ads' and ((sec == 60 and 20 <= (now - ts) / 60 < 22) or (sec == 300 and lt.tm_hour == 2 and lt.tm_min < 10)):
                v += 38 if sec == 60 else 26                                           # list update
            if k == 'lookout' and lt.tm_min % 15 == 0: v += 9 if sec == 60 else 1.8  # the 15-minute summary
            if k == 'wifi' and sec == 300 and lt.tm_hour == 8 and lt.tm_min == 15: v += 18
            v = round(v * 10); g[k].append(v); tot += v   # tenths of a percent, as the router sends them
        cpu.append(tot)
        m = 234 + math.sin(ts / 7200) * 10 + rng.random() * 6 + (20 if ads and g['ads'][-1] > 10 else 0)
        if tight and now - ts < 3600: m += (3600 - (now - ts)) / 3600 * 190
        mem.append(round(m * 1000))   # kB
    return {'sec': sec, 't': t, 'cpu': cpu, 'mem': mem, 'g': g}


def perf(opt):
    now = int(time.time())
    if opt.get('perf') == 'pending': return {'v': 1, 'pending': True}
    ads = not (opt.get('no-adguard') or opt.get('no-adblock'))
    tight = opt.get('perf') == 'tight'
    rng = random.Random(7)
    groups = []
    for gid, (pct, mb, procs) in GROUPS.items():
        if gid == 'ads' and not ads: continue
        if tight and gid == 'ads': mb = 182.0; procs = [(2210, 'AdGuardHome', 1, 182.0)]
        g = {'id': gid, 'cpu_pct': pct, 'top': [{'pid': pid, 'name': name, 'cpu_pct': round(pct * share, 1)} | ({'mem_bytes': int(m * 1048576)} if m is not None else {})
                                                 for pid, name, share, m in procs]}
        if gid.startswith('svc:'): g['svc'] = gid[4:]
        if mb is not None: g['mem_bytes'] = int(mb * 1048576); g['n'] = len(procs)
        groups.append(g)
    services = sum(g.get('mem_bytes', 0) for g in groups)
    used = 466000000 if tight else 488062976 - 218673152
    avail = TOTAL - used
    cache = min(avail, 58 * 1048576)
    files = 22 * 1048576
    free = avail - cache
    doc = {'v': 1, 't': now, 'every': 10, 'cores': 2, 'cpu_pct': round(sum(g['cpu_pct'] for g in groups), 1), 'load': [5.02, 4.61, 4.37], 'temp_c': 54,
           'mem': {'total': TOTAL, 'avail': avail, 'free': free, 'cache': cache, 'files': files, 'services': services,
                   'core': max(0, TOTAL - free - cache - files - services)},
           'groups': groups}
    busy = doc['cpu_pct']
    doc['cpu_cores'] = [round(busy * 1.1, 1), round(busy * .9, 1)]
    doc['cpu_split'] = {'user': round(busy * .6, 1), 'sys': round(busy * .3, 1), 'irq': round(busy * .1, 1), 'idle': round(100 - busy, 1)}
    doc['intr_s'] = 812
    doc['mem'].update(buffers=3 * 1048576, cached=45 * 1048576, slab=17 * 1048576)
    if opt.get('empty'):
        doc['hist'] = {'h': {'sec': 60, 't': [], 'cpu': [], 'mem': [], 'g': {}}, 'd': {'sec': 300, 't': [], 'cpu': [], 'mem': [], 'g': {}}}
    else:
        gap, restart = opt.get('perf') == 'gap', opt.get('perf') == 'restart'
        doc['hist'] = {'h': _hist(60, 60, now, rng, ads, tight, gap, restart), 'd': _hist(300, 288, now, rng, ads, tight, gap)}
    return doc
