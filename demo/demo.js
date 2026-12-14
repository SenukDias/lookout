/* The static demo (demo/snapshot.py puts this first in every page's <head>): answers the page's
   API calls from demo-data.json, one snapshot of dev/mock.py, so the demo needs no server.
   - The page's clock starts at the snapshot's time and runs on from there, so the snapshot always
     reads as "now" (the last 24 hours end now, events are minutes old).
   - op=state cycles through a few snapshots, so live numbers move.
   - Supports subpath hosting (e.g. GitHub Pages /Lookout-Mxv/) and interactive MvX demo actions
     (reset_all / erase_history in session state). */
(() => {
const SNAP = __SNAPSHOT_MS__;
const RealDate = Date, realFetch = window.fetch.bind(window);
const off = SNAP - RealDate.now();
class DemoDate extends RealDate {
  constructor(...a) { if (a.length) super(...a); else super(RealDate.now() + off); }
  static now() { return RealDate.now() + off; }
}
window.Date = DemoDate;

const SCRIPT_URL = document.currentScript ? document.currentScript.src : location.href;
const DATA_URL = new URL('demo-data.json', SCRIPT_URL).href;
const ERASED_KEY = 'lk_demo_erased';

let data = null, n = 0;

function applyEraseAll(src) {
  const d = JSON.parse(JSON.stringify(src));
  for (const s of (d.s || [])) {
    s.days = [];
    s.offline = [];
    s.events = [];
    s.feed = [];
    if (s.wan) { s.wan.today_rx_bytes = 0; s.wan.today_tx_bytes = 0; }
    if (s.history) {
      for (const k of Object.keys(s.history)) {
        if (k === 'totals') s.history.totals = {};
        else s.history[k] = { d: [], u: [], w: [], c: [] };
      }
    }
    for (const dev of (s.devices || [])) {
      dev.dns = { queries: 0, apps: [] };
      dev.app_bytes = [];
    }
  }
  for (const k of Object.keys(d.a || {})) {
    if (k.startsWith('/api/x?op=day&')) {
      d.a[k] = [404, { error: 'no data for that day' }];
    } else if (k.startsWith('/api/x?op=ins')) {
      const ins = d.a[k][1] || {};
      d.a[k] = [200, { v: 1, days: {}, out: [], home_org: ins.home_org }];
    }
  }
  return d;
}

function eraseDeviceInMem(d, mac) {
  if (!d || !mac) return;
  const low = String(mac).toLowerCase();
  for (const s of (d.s || [])) {
    s.offline = (s.offline || []).filter(o => String(o.mac || '').toLowerCase() !== low);
    s.events = (s.events || []).filter(e => String(e[1] || '').toLowerCase() !== low);
    for (const dev of (s.devices || [])) {
      if (String(dev.mac || '').toLowerCase() === low) {
        dev.dns = { queries: 0, apps: [] };
        dev.app_bytes = [];
      }
    }
  }
  for (const [k, resp] of Object.entries(d.a || {})) {
    if (!resp || !resp[1]) continue;
    if (k.startsWith('/api/x?op=day&') && resp[1].dev) {
      delete resp[1].dev[low];
    } else if (k.startsWith('/api/x?op=ins')) {
      for (const day of Object.values(resp[1].days || {})) {
        if (day.dev) delete day.dev[low];
        if (day.geo && day.geo.dg) delete day.geo.dg[low];
      }
      if (resp[1].now && resp[1].now.dg) delete resp[1].now.dg[low];
    }
  }
}

const load = () => data || (data = realFetch(DATA_URL, { credentials: 'same-origin' })
  .then(r => r.json())
  .then(raw => {
    try { return sessionStorage.getItem(ERASED_KEY) === '1' ? applyEraseAll(raw) : raw; }
    catch (e) { return raw; }
  }));

const reply = (status, body) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

window.fetch = async (input, init) => {
  const u = new URL(typeof input === 'string' ? input : input.url, location.href);
  const m = u.pathname.match(/(\/(?:api|lt)\/.*)$/);
  if (u.origin !== location.origin || !m) return realFetch(input, init);
  const relPath = m[1];
  const d = await load(), op = u.searchParams.get('op');
  const method = (init && init.method || 'GET').toUpperCase();
  if (method === 'POST') {
    if (relPath === '/api/x' && op === 'reset_all') {
      try { sessionStorage.setItem(ERASED_KEY, '1'); } catch (e) {}
      data = Promise.resolve(applyEraseAll(d));
    } else if (relPath === '/api/x' && op === 'erase_history') {
      try {
        const body = init && typeof init.body === 'string' ? JSON.parse(init.body) : {};
        eraseDeviceInMem(d, body.mac);
      } catch (e) {}
    } else if (relPath === '/api/x' && (op === 'adblock_allow' || op === 'adblock_deny')) {
      try {
        const body = init && typeof init.body === 'string' ? JSON.parse(init.body) : {};
        const key = op === 'adblock_allow' ? 'allow' : 'deny', on = op === 'adblock_allow' ? !!body.allow : !!body.block;
        for (const s of (d.s || [])) {
          s.adblock = s.adblock || {};
          s.adblock[key] = (s.adblock[key] || []).filter(x => x !== body.domain).concat(on ? [body.domain] : []);
        }
      } catch (e) {}
    }
    return reply(200, { ok: true });
  }
  if (relPath === '/api/x' && op === 'hello') return reply(200, { version: '1.0.5.1', port: 8080, name: 'Lookout Demo', model: 'JioRouter AX6000', mode: 'router', lookout: 1, path: '/' });
  if (relPath === '/api/x' && (op || 'state') === 'state') return reply(200, d.s[n++ % d.s.length]);
  // the exact address, else the same path and op with other parameters (another day, another from=)
  const hit = d.a[relPath + u.search] || Object.entries(d.a).find(([k]) => {
    const v = new URL(k, location.origin); return v.pathname === relPath && v.searchParams.get('op') === op;
  })?.[1];
  return hit ? reply(hit[0], hit[1]) : reply(404, { error: 'not in the demo' });
};

// The demo only: a link to the repository in the header (plus Restore demo after Erase Data).
addEventListener('DOMContentLoaded', () => {
  const bar = document.querySelector('header .tright');
  if (!bar) return;   // setup.html has no header bar
  const st = document.createElement('style');
  st.textContent = `.ghbtn{display:inline-flex;align-items:center;gap:6px;height:32px;padding:0 12px 0 10px;border-radius:var(--r-ctl,8px);
    box-shadow:inset 0 0 0 1px var(--line);color:var(--t1);text-decoration:none;font-size:13px;font-weight:500;flex:none;background:transparent;cursor:pointer;border:0}
  .ghbtn:hover{background:var(--hover)} .ghbtn:focus-visible{outline:2px solid var(--blue);outline-offset:2px}
  .ghbtn svg{width:16px;height:16px;fill:currentColor;flex:none}
  @media (max-width:600px){.ghbtn{width:38px;height:38px;padding:0;justify-content:center;border-radius:50%}.ghbtn span{display:none}.ghbtn svg{width:18px;height:18px}}`;
  document.head.appendChild(st);
  try {
    if (sessionStorage.getItem(ERASED_KEY) === '1') {
      const rb = document.createElement('button');
      rb.type = 'button';
      rb.className = 'ghbtn';
      rb.textContent = 'Restore demo';
      rb.title = 'Restore full 30-day demo data';
      rb.addEventListener('click', () => {
        try { sessionStorage.removeItem(ERASED_KEY); } catch (e) {}
        location.reload();
      });
      bar.insertBefore(rb, bar.firstChild);
    }
  } catch (e) {}
  const a = document.createElement('a');
  a.className = 'ghbtn'; a.href = 'https://github.com/rvcool5/Lookout-Mxv'; a.target = '_blank'; a.rel = 'noopener';
  a.setAttribute('aria-label', 'Lookout-Mxv on GitHub');
  const p = window.LOOKOUT_APPS && LOOKOUT_APPS.GitHub && LOOKOUT_APPS.GitHub.p;
  a.innerHTML = (p ? `<svg viewBox="0 0 24 24" aria-hidden="true"><path d="${p}"/></svg>` : '') + '<span aria-hidden="true">GitHub</span>';
  bar.insertBefore(a, bar.firstChild);
});
})();
