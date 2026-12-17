/* The static demo (demo/snapshot.py puts this first in every page's <head>): answers the page's
   API calls from demo-data.json, one snapshot of dev/mock.py, so the demo needs no server.
   - The page's clock starts at the snapshot's time and runs on from there, so the snapshot always
     reads as "now" (the last 24 hours end now, events are minutes old).
   - op=state cycles through a few snapshots, so live numbers move.
   - Writes answer { ok: true } and change nothing; each reload starts over. */
(() => {
const SNAP = __SNAPSHOT_MS__;
const RealDate = Date, realFetch = window.fetch.bind(window);
const off = SNAP - RealDate.now();
class DemoDate extends RealDate {
  constructor(...a) { if (a.length) super(...a); else super(RealDate.now() + off); }
  static now() { return RealDate.now() + off; }
}
window.Date = DemoDate;

let data = null, n = 0;
const load = () => data || (data = realFetch('demo-data.json', { credentials: 'same-origin' }).then(r => r.json()));
const reply = (status, body) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });

window.fetch = async (input, init) => {
  const u = new URL(typeof input === 'string' ? input : input.url, location.href);
  if (u.origin !== location.origin || !/^\/(api|lt)\//.test(u.pathname)) return realFetch(input, init);
  const d = await load(), op = u.searchParams.get('op');
  if ((init && init.method || 'GET').toUpperCase() === 'POST') return reply(200, { ok: true });
  if (u.pathname === '/api/x' && (op || 'state') === 'state') return reply(200, d.s[n++ % d.s.length]);
  // the exact address, else the same path and op with other parameters (another day, another from=)
  const hit = d.a[u.pathname + u.search] || Object.entries(d.a).find(([k]) => {
    const v = new URL(k, location.origin); return v.pathname === u.pathname && v.searchParams.get('op') === op;
  })?.[1];
  return hit ? reply(hit[0], hit[1]) : reply(404, { error: 'not in the demo' });
};

// The demo only: a link to the repository in the header, before "Update available". Outlined, so the
// header's one blue control stays the update; on phones it is a round icon like the others.
addEventListener('DOMContentLoaded', () => {
  const bar = document.querySelector('header .tright');
  if (!bar) return;   // setup.html has no header bar
  const st = document.createElement('style');
  st.textContent = `.ghbtn{display:inline-flex;align-items:center;gap:6px;height:32px;padding:0 12px 0 10px;border-radius:var(--r-ctl,8px);
    box-shadow:inset 0 0 0 1px var(--line);color:var(--t1);text-decoration:none;font-size:13px;font-weight:500;flex:none}
  .ghbtn:hover{background:var(--hover)} .ghbtn:focus-visible{outline:2px solid var(--blue);outline-offset:2px}
  .ghbtn svg{width:16px;height:16px;fill:currentColor;flex:none}
  @media (max-width:600px){.ghbtn{width:38px;height:38px;padding:0;justify-content:center;border-radius:50%}.ghbtn span{display:none}.ghbtn svg{width:18px;height:18px}}`;
  document.head.appendChild(st);
  const a = document.createElement('a');
  a.className = 'ghbtn'; a.href = 'https://github.com/TheRohit/lookout'; a.target = '_blank'; a.rel = 'noopener';
  a.setAttribute('aria-label', 'lookout on GitHub');
  const p = window.LOOKOUT_APPS && LOOKOUT_APPS.GitHub && LOOKOUT_APPS.GitHub.p;
  a.innerHTML = (p ? `<svg viewBox="0 0 24 24" aria-hidden="true"><path d="${p}"/></svg>` : '') + '<span aria-hidden="true">GitHub</span>';
  bar.insertBefore(a, bar.firstChild);
});
})();
