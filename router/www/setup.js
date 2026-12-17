/* lookout: first-run setup wizard (plan section 16). Loaded by setup.html only; no framework,
   no network requests outside this router.

   Steps: 0 claim (setup code), 1 router, 2 interfaces, 3 storage, 4 features, 5 privacy and
   security, 6 review and apply, 7 first data. The draft lives in memory and is mirrored to
   sessionStorage (without the password); nothing is sent to the router before Review.
   Deep links: setup.html#step=storage (the dashboard's health banner uses these),
   setup.html#setup=<code> (the installer's link; the code is read, then removed from the URL).

   API (all under api/setup/, JSON). Plan 16.9 left these details open; the choices made here:
   - GET  status          { state, wizard_version, version, auth: { token, luci }, session }
                          `session` (added): true when this browser already holds a valid setup
                          cookie, or the dashboard cookie once setup is complete, so a reload or
                          "Run setup again" skips the code.
   - POST claim { token } 200 { ok } + HttpOnly cookie | 403 { error: 'bad_token', left } (tries
                          before the pause) | 429 { error: 'rate_limited', retry_s }.
                          The code is 128 bits as 26 Crockford base32 characters, printed in
                          groups of 5 (7kq2m-9xd4w-fpr3t-zh8cn-v6jep2); case, dashes and spaces
                          are ignored, and O/I/L read as 0/1/1. Checked here for length first.
   - Every POST carries Content-Type: application/json and X-Lookout: 1 (section 10). uhttpd does not
     pass X-Lookout to CGI, so the server accepts either; the JSON content type is what it relies on.
   - GET  detect[?refresh=1]  the doctor report. Added per check: `label` (row title, worded by
                          doctor_text.lua like `summary`) and optional `detail`; added at the top:
                          `total` (number of checks, for progress while `running`) and, once
                          done, `caps` = { dns | per_device_domains | adblock: { ok, why, fix (a command),
                          fix_text } } (the only switches; the rest of the dashboard is always on) so availability is
                          decided by the router, not guessed here. router gains `firmware`
                          ('openwrt' | 'vendor'), `pkg` ('apk' | 'opkg' | null), `readonly_root`,
                          `config_path`, `luci_app`.
   - Package installs (plan 17.2). A check whose fix is a package carries
                          `install: { pkg, download_kb, installed_kb, ram_kb?, restarts: [], allowed,
                          why?, why_text? }` (sizes from the package manager's dry run; why is
                          no_pkg_manager | offline | no_space | not_allowed). `fix.cmd` stays as the
                          do-it-yourself command. caps[feature].install repeats it for a feature the
                          package would make available. router gains `overlay_free_kb` and `online`.
                          The draft gains `installs: [pkg]`: Install (on step 1, or on step 4 for packet
                          capture) adds the package, Undo removes it. The router only installs
                          packages from its own fixed list (for now tcpdump-mini, iw, ca-bundle, ethtool,
                          block-mount) through the root command spool; no user text reaches a shell.
                          plan lists each as { id: 'install:<pkg>', kind: 'install', pkg, text,
                          impact, consent: 'install:<pkg>' } and refuses packages that are not
                          offered, not allowed, or do not fit. firstdata gains `installs: [{ pkg,
                          ok, failed, value }]`. After apply the client reads detect again, so an
                          installed package shows as working.
   - Downloads. The geo.db check carries `download: { id: 'geo', mb }` when the map's location
                          table can be downloaded here; Download on step 4 adds it to the draft's
                          `downloads: ['geo']`, and plan lists { id: 'download_geo', consent: 'download_geo' }.
   - GET  interfaces      (added) { wan: [ { name, device, phys, proto, kind, addr, up, primary,
                          private?, note?, rx_bps, tx_bps } ], lan: [ { name, device, subnet,
                          hosts, zone, dhcp, role, note? } ], wifi: [ { name, ssid, band, channel,
                          segment, clients } ] }: the inventory the proposal was built from.
   - GET  netdevs         as 16.9, plus `note` per device. Polled every second on step 2.
   - GET  storage         as 16.9, plus `label`, `sub` and `offered` per candidate.
   - POST estimate draft  as 16.9, plus `candidates: [ { path, mb_day, rewrite_days,
                          presets: { short|standard|long|year: { space_mb, ok, why } } } ]` so every
                          option can show its own figure from one call.
   - POST plan draft      as 16.9; errors carry `step` for the Edit link; a consent action may
                          carry `when` (choices for dns_restart).
   - POST apply { draft, consents, schedule: { dns_restart: 'now' | '04:00' } } -> { job };
          GET apply?job=  { done, ok, steps: [ { id, text, status, detail } ] } with status
                          pending | running | ok | failed | skipped | scheduled;
          POST apply { job, retry: true } runs the failed steps again.
          Choosing an install, a download or the ad blocker counts as consent for it; only the
          dnsmasq restart is asked separately, with Now / Tonight at 4 AM / Not now.
          When status.state is 'complete' (a Fix link or "Run setup again"), draft.server.password
          may be left out; the router then keeps the current password.
   - GET  firstdata       as 16.9; `ok: null` means "does not apply here" (no Wi-Fi, AP mode).
*/
(() => {
'use strict';
const { $, esc, plural, SI, toast, copyText, setTheme } = window.LOOKOUT_KIT;   // kit.js
const { follow, say } = window.LOOKOUT_CALL;   // call.js
const root = document.documentElement;
const mb = b => b >= 2 ** 30 ? `${(b / 2 ** 30).toFixed(1)} GB` : `${Math.round(b / 2 ** 20)} MB`;
const rate = v => !v ? '0' : v < 1e6 ? `${Math.max(1, Math.round(v / 1e3))} kb/s` : `${(v / 1e6).toFixed(v < 1e8 ? 1 : 0)} Mb/s`;
const bandN = b => b === '2.4' ? '2.4 GHz' : b === '6' ? '6 GHz' : '5 GHz';

/* status glyphs: kit.js, the same marks as the dashboard; the word always goes with them */
const ST = { ok: ['ok', 'Working'], degraded: ['slow', 'Limited'], unavailable: ['off', 'Not available'], failed: ['drop', 'Failed'] };
const gl = st => `<span class="gl">${SI[ST[st][0]]}<span class="sr">${ST[st][1]}: </span></span>`;
const SPIN = '<svg class="spin" viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="8" r="6"/></svg>';
const INFO = '<svg class="ic" viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 11v6M12 7.5v.01"/></svg>';
const COPY = '<svg viewBox="0 0 24 24" aria-hidden="true"><rect x="8" y="8" width="12" height="12" rx="2"/><path d="M16 8V5.5A1.5 1.5 0 0 0 14.5 4h-9A1.5 1.5 0 0 0 4 5.5v9A1.5 1.5 0 0 0 5.5 16H8"/></svg>';
const TICK = '<svg viewBox="0 0 12 12" aria-hidden="true"><path d="M2.5 6.3 5 8.6l4.5-5"/></svg>';
const cmd = c => `<span class="cmd"><code>${esc(c)}</code><button type="button" data-copy="${esc(c)}" aria-label="Copy command">${COPY}</button></span>`;
const msg = (kind, icon, html) => `<div class="msgx ${kind}">${icon}<div>${html}</div></div>`;

const STEPS = [
  { id: 'router', t: 'Your router', sub: 'lookout checked what it can read on this router. Nothing has been recorded yet, and nothing on the router has changed.' },
  { id: 'interfaces', t: 'Interfaces', sub: 'Which connection leads to the internet and which networks are yours. Everything is filled in from the router’s own settings.' },
  { id: 'storage', t: 'Storage', sub: 'Where lookout keeps history, and for how long. Settings and the password stay on the router either way.' },
  { id: 'features', t: 'Features', sub: 'Each switch shows what it costs this router. You can change all of these later in Settings.' },
  { id: 'privacy', t: 'Privacy and security', sub: 'Who can open the dashboard, and what lookout keeps.' },
  { id: 'review', t: 'Review', sub: 'Nothing on the router has changed yet. Apply saves these settings.' },
  { id: 'firstdata', t: 'First data', sub: 'lookout is running. These fill in as data arrives.' }];
const IDX = Object.fromEntries(STEPS.map((s, i) => [s.id, i]));

/* wizard state */
const W = { status: null, report: null, ifaces: null, nd: null, storage: null, est: null, plan: null, err: {}, draft: null,
  step: 'router', seen: 0, applied: false, job: null, code: null, run: null, first: null, dnsWhen: 'now', pw: '', pwShow: false, pwGen: false,
  ui: { open: {}, add: null, all: false, rename: null, addErr: '', labels: {} } };
const SKEY = 'lookout_setup';
const save = () => { try { const d = W.draft && JSON.parse(JSON.stringify(W.draft)); if (d && d.server) delete d.server.password;
  sessionStorage.setItem(SKEY, JSON.stringify({ v: 1, draft: d, step: W.step, seen: W.seen, dnsWhen: W.dnsWhen, applied: W.applied, job: W.job, code: W.code })); } catch (e) {} };
const restore = () => { try { const s = JSON.parse(sessionStorage.getItem(SKEY) || 'null'); if (s && s.v === 1) return s; } catch (e) {} return null; };
/* which setup code this tab last signed in with, as a 32-bit FNV-1a tag (too short to recover the code). A saved
   run started under another code (`lookout setup --reset` prints a new one) is not this setup's, so start() drops it.
   Its own key, written only by claim(), so a save() racing the reload after a claim cannot carry the old run over. */
const CKEY = 'lookout_setup_code';
const codeTag = t => { let h = 0x811c9dc5; for (const c of t) h = Math.imul(h ^ c.charCodeAt(0), 0x01000193); return (h >>> 0).toString(36); };
const claimedTag = () => { try { return sessionStorage.getItem(CKEY); } catch (e) { return null; } };

/* ---------- API: api/setup/<name> through call.js ---------- */
const call = (name, body, query) => window.LOOKOUT_CALL.call('setup', name, body, query);
const failMsg = (f, what, act) => msg('err', SI.drop, `<p><b>${esc(what)}</b></p><p>${esc(say(f))}</p><div class="act"><button class="btn2 ghost sm" data-act="${act}">Try again</button></div>`);
// the setup session ended (the router restarted, or the cookie expired): ask for the code again
window.LOOKOUT_CALL.onAuth(() => { if ($('claim').hidden) { $('wz').hidden = true; $('claim').hidden = false; claimErr('<p>The setup session ended. Enter the setup code again.</p>'); $('code').focus(); } });

/* ---------- small helpers ---------- */
const live = t => { $('live').textContent = t; };
const check = id => (W.report && W.report.checks || []).find(c => c.id === id);
const R = () => (W.report && W.report.router) || {};
const isAP = () => W.report && W.report.topology === 'ap';
const ready = () => W.report && !W.report.running && W.draft;
const cand = () => W.storage && W.storage.candidates.find(c => c.path === W.draft.storage.data_dir);
const lanSegs = () => W.draft.interfaces.filter(i => i.role === 'lan' || i.role === 'guest');
/* after the networks change: the dashboard listens only on networks in the draft; with none left, on the first main network
   (the proposal names `lan` even when the router has no such network, as in a container or an unknown layout) */
const fixListen = () => { const s = W.draft.server, ok = new Set(lanSegs().map(i => i.name)); s.listen = s.listen.filter(n => ok.has(n));
  if (!s.listen.length) { const l = lanSegs().find(i => i.role === 'lan'); if (l) s.listen.push(l.name); } };
const usb = c => c && (c.kind === 'usb' || c.kind === 'usb_fat');
const where = c => c ? ({ usb: 'the USB stick', usb_fat: 'the USB stick', flash: 'router flash', ram: 'memory', vendor: 'the vendor storage area' }[c.kind] || c.label) : '';
const PRESET = { short: [7, '7 days'], standard: [31, '31 days'], long: [90, '90 days'], year: [365, '12 months'] };
const historyLabel = st => st.preset === 'current' ? `${Number(st.days)} days` : PRESET[st.preset][1];

/* ---------- theme, redact (kit.js; same storage key and behaviour as the dashboard) ---------- */
$('theme').addEventListener('click', () => setTheme(root.dataset.theme === 'dark' ? 'light' : 'dark'));
// redact: blur addresses, MACs, domains and the router's own names (SSIDs) so the wizard can be screenshotted for a bug report
const redaction = window.LOOKOUT_KIT.redaction();
const redactNames = () => redaction.names(((W.ifaces && W.ifaces.wifi) || []).map(w => w.ssid).filter(Boolean));
$('redact').addEventListener('click', () => redaction.set(!root.classList.contains('redact')));

/* ---------- step 0: claim ---------- */
const B32 = /^[0-9A-HJKMNP-TV-Z]{26}$/;
const norm = s => String(s).toUpperCase().replace(/[\s-]/g, '').replace(/O/g, '0').replace(/[IL]/g, '1');
let pauseT = null;
function claimErr(html) { $('codeErr').innerHTML = html ? msg('err', SI.drop, html) : ''; $('code').setAttribute('aria-invalid', html ? 'true' : 'false'); }
function pause(s) {
  clearInterval(pauseT); const until = Date.now() + s * 1000;
  const tick = () => {
    const left = Math.ceil((until - Date.now()) / 1000);
    if (left <= 0) { clearInterval(pauseT); $('code').disabled = false; $('claimB').disabled = false; claimErr(''); $('code').focus(); return; }
    $('code').disabled = true; $('claimB').disabled = true;
    claimErr(`<p><b>Too many wrong codes.</b></p><p>The router has paused code checks for a minute to stop guessing. Try again in ${left} s.</p>`);
  };
  tick(); pauseT = setInterval(tick, 1000);
}
async function claim(raw, auto) {
  const t = norm(raw);
  if (!t) { claimErr('<p>Enter the setup code.</p>'); return $('code').focus(); }
  if (!B32.test(t)) { claimErr(`<p><b>That does not look like a setup code.</b></p><p>A setup code is 26 letters and digits; this one has ${t.length}${/[^0-9A-Z]/.test(t) ? ' and characters that are not in a code' : ''}. Check it against the installer’s output.</p>`); return $('code').focus(); }
  const b = $('claimB'); b.disabled = true; b.textContent = 'Checking…';
  try {
    await call('claim', { token: t });
    try { sessionStorage.setItem(CKEY, codeTag(t)); } catch (e) {}
    clearHashKey('setup'); claimErr(''); $('claim').hidden = true;
    if (W.started) return location.reload();   // signed in again mid-wizard: start over from the saved draft
    return start();
  } catch (e) {
    if (e.status === 429) return pause(e.body.retry_s || 60);
    if (e.status === 403) claimErr(`<p><b>That code is not right.</b></p><p>${auto ? 'The code in the link was not accepted; it may be from an earlier install. ' : ''}Check it against the installer’s output, or run <code>lookout setup --show-token</code> on the router.${e.body.left != null ? ` ${plural(e.body.left, 'try', 'tries')} left before a one-minute pause.` : ''}</p>`);
    else claimErr(`<p>${esc(say(e))}</p>`);
    $('code').focus(); $('code').select();
  } finally { if (!$('code').disabled) { b.disabled = false; } b.textContent = 'Continue'; }
}
$('claimF').addEventListener('submit', e => { e.preventDefault(); claim($('code').value); });
$('code').addEventListener('input', () => { if ($('code').getAttribute('aria-invalid') === 'true') claimErr(''); });

/* ---------- hash: #setup=<code>, #step=<id> ---------- */
const hashP = () => new URLSearchParams(location.hash.slice(1));
function clearHashKey(k) { const p = hashP(); if (!p.has(k)) return; p.delete(k); history.replaceState(null, '', location.pathname + location.search + (p.toString() ? '#' + p : '')); }
function setHashStep(id) { const p = hashP(); p.delete('setup'); p.set('step', id); history.replaceState({ lookoutSetup: true }, '', '#' + p); }
addEventListener('hashchange', () => { const s = hashP().get('step'); if (s && s !== W.step && IDX[s] != null && !$('wz').hidden) go(s); });

/* ---------- boot ---------- */
async function boot() {
  $('down').hidden = true;
  try { W.status = await call('status'); }
  catch (e) { $('down').hidden = false; return; }
  const code = hashP().get('setup');
  if (W.status.session) { clearHashKey('setup'); return start(); }
  if (W.status.state === 'complete') {   // finished, and this browser is not signed in to the dashboard
    location.replace('./'); return;
  }
  $('claim').hidden = false; $('brand').textContent = 'Setup';
  if (code) { $('code').value = code; clearHashKey('setup'); return claim(code, true); }
  $('code').focus();
}
$('downR').addEventListener('click', boot);

async function start() {
  $('wz').hidden = false; W.started = true;
  let want = hashP().get('step');
  let s = restore();
  W.code = claimedTag();
  // saved under an older setup code, or a finished run while the router is back in setup mode (reset, then this
  // tab reloaded after another tab signed in): start this setup clean, at its first step
  if (s && ((s.code || null) !== W.code || (s.applied && W.status.state === 'new'))) {
    s = null; want = null;
    try { sessionStorage.removeItem(SKEY); } catch (e) {}
  }
  if (W.status.state === 'complete' && IDX[want] != null && want !== 'firstdata' && (!history.state?.lookoutSetup || s?.applied)) {
    s = null;
    try { sessionStorage.removeItem(SKEY); } catch (e) {}
  }
  if (s && s.draft) { W.draft = keyAuth(s.draft); W.seen = s.seen || 0; W.dnsWhen = s.dnsWhen || 'now'; W.applied = !!s.applied; W.job = s.job || null; }
  if (W.status.state === 'complete' && !W.applied && W.status.session && !s) W.seen = 5;   // "Run setup again" or a Fix link: every step is open
  W.step = W.applied ? 'firstdata' : IDX[want] != null && IDX[want] <= Math.max(W.seen, want === 'firstdata' ? -1 : 5) ? want : (s && s.step) || 'router';
  if (W.step === 'firstdata' && !W.applied) W.step = 'review';
  W.seen = Math.max(W.seen, IDX[W.step]);
  if (!s && rerun() && W.step === 'storage') requestedRetention = hashP().get('retention');
  clearHashKey('retention');
  setHashStep(W.step); render(true);
  if (W.step === 'interfaces') startNd();
  loadIfaces(); loadStorage();
  detect(false);
  if (W.applied) pollFirst();
  else if (W.job && W.step === 'review') { W.run = { done: false, steps: [] }; pollApply(); }   // a reload while applying: pick the job up again
}

/* detection: the report streams in check by check (about 5 s on a router) */
let detT, detN = 0;
async function detect(refresh, reload = refresh) {
  clearTimeout(detT); W.err.detect = null;
  const n = ++detN;
  try {
    const r = await call('detect', null, refresh ? { refresh: 1 } : undefined);
    if (n !== detN) return;
    const was = W.report && !W.report.running;
    W.report = r;
    if (!r.running) {
      if (!W.draft) W.draft = keyAuth(JSON.parse(JSON.stringify(r.proposal)));
      if (!rerun()) fixListen();
      W.draft.tier = W.draft.tier || r.tier;
      const m = R().profile && R().profile.confidence === 'exact' ? R().profile.name : R().model || 'this router';
      $('brand').textContent = `Setting up ${m}`;
      live(`Checks finished: ${summaryText()}`);
      if (!was) { save(); if (W.step === 'review') loadPlan(); if (W.step === 'storage' && !reload) estimate(); }
      render();
      if (reload) { loadIfaces(); loadStorage(); }
      return;
    }
    live(`Checking ${r.checks.length} of ${r.total}`);
    render();
    detT = setTimeout(() => detect(false, true), 250);
  } catch (e) { if (n === detN) { W.err.detect = e; render(); } }
}
async function loadIfaces() { W.err.ifaces = null; try { W.ifaces = await call('interfaces'); redactNames(); } catch (e) { W.err.ifaces = e; } if (W.step === 'interfaces' || W.step === 'privacy') render(); }
async function loadStorage() { W.err.storage = null; try { W.storage = await call('storage'); } catch (e) { W.err.storage = e; } if (W.step === 'storage') { render(); estimate(); } }
// A choice made in Settings is only a draft. Accept it once, on a fresh
// storage visit, after checking the selected drive and its current estimate.
let estN = 0, requestedRetention;
async function estimate() {
  if (!W.draft) return; const n = ++estN;
  try {
    const e = await call('estimate', W.draft);
    if (n !== estN) return;
    W.est = e;
    if (W.step !== 'storage') return;
    if (requestedRetention && W.storage) {
      const key = requestedRetention, c = cand();
      requestedRetention = null;
      if (Object.hasOwn(PRESET, key) && c?.offered && presetEstimate(c, key)?.ok) {
        W.draft.storage.preset = key;
        if (key === 'year') W.draft.storage.mode = c.kind;
        save();
      } else W.err.v.ret = 'That history length is unavailable. Choose another length or drive.';
    }
    patchStorage();
  } catch (e) {}
}

/* ---------- navigation ---------- */
function go(id, focus = true) {
  if (IDX[id] == null) return;
  if (W.applied && id !== 'firstdata') return;
  if (id !== 'storage') requestedRetention = null;
  W.step = id; W.seen = Math.max(W.seen, IDX[id]); setHashStep(id); save();
  if (id !== 'interfaces') stopNd(); else startNd();
  if (id === 'storage') { if (!W.storage) loadStorage(); estimate(); }
  if (id === 'review') loadPlan();
  render(true);
  scrollTo({ top: 0 });
  if (focus) $('sT').focus({ preventScroll: true });
}
function next() {
  const i = IDX[W.step];
  const bad = validate(W.step);
  if (bad) { render(); const f = document.querySelector(bad); if (f) { f.focus(); f.scrollIntoView({ block: 'center' }); } return; }
  if (W.step === 'review') return apply();
  if (i < STEPS.length - 1) go(STEPS[i + 1].id);
}
function back() { const i = IDX[W.step]; if (i > 0) go(STEPS[i - 1].id); }

const valid = id => { const keep = W.err.v; const bad = validate(id); W.err.v = keep; return !bad; };   // the same rules, without showing errors
/* per-step validation: returns a selector to focus, after setting W.err.v */
function validate(id) {
  W.err.v = {};
  if (!ready()) return null;
  if (id === 'interfaces') {
    if (!isAP() && !W.draft.interfaces.some(i => i.role === 'wan')) W.err.v.wan = 'Choose which connection leads to the internet.';
    if (!lanSegs().length) W.err.v.lan = 'Keep at least one local network. lookout needs one to find devices.';
    if (W.err.v.wan) return '[name="wanp"]'; if (W.err.v.lan) return '[data-lan]';
  }
  if (id === 'storage') {
    const c = cand();
    if (!c || c.offered === false) { W.err.v.st = 'Choose where to keep history.'; return '[name="st"]'; }
    if (W.draft.storage.preset === 'year' && !presetEstimate(c, 'year')?.ok) {
      W.err.v.ret = 'Choose an available history length.';
      return '[name="ret"]:enabled';
    }
  }
  if (id === 'privacy') {
    const s = W.draft.server;
    if (s.auth !== 'luci' && W.pw.length < 10 && !(rerun() && !W.pw)) { W.err.v.pw = W.pw ? `The password needs 10 characters or more; this one has ${W.pw.length}.` : 'Choose a password, or press Generate.'; return '#pw'; }
    if (!s.listen.some(n => lanSegs().some(l => l.name === n))) { W.err.v.listen = 'Choose at least one network, or nobody can open the dashboard.'; return '[data-listen]'; }
  }
  return null;
}

// setup already finished: a Fix link or "Run setup again". The password may be left as it is.
const rerun = () => !!(W.status && W.status.state === 'complete');

/* ---------- the change ledger: what Apply will do, built up as the steps are answered ---------- */
function ledger() {
  const d = W.draft, c = cand(), e = W.est, L = [];
  L.push({ s: 'router', t: 'Save settings', c: '' });
  if (c) L.push({ s: 'storage', t: `Keep ${historyLabel(d.storage)} of history on ${where(c)}`, c: e && e.space_mb != null ? `about ${Math.max(1, Math.round(e.space_mb))} MB${c.persistent && !usb(c) ? `, ${e.flash_mb_day} MB a day` : ''}` : '' });
  const of = offers(); inst().forEach(pk => { const o = of[pk]; if (o) L.push({ s: 'router', t: `Install ${pk}`, c: `${kb(o.installed_kb)} on flash` }); });
  if (d.features.dns && avail('dns') && d.dns && d.dns.source === 'dnsmasq' && !d.dns.logging) L.push({ s: 'features', t: 'Turn on DNS query logging', c: 'restarts DNS for a few seconds, you choose when' });
  if (dls().includes('geo') && geoOffer()) L.push({ s: 'features', t: 'Download map data', c: `${geoOffer().mb} MB` });
  if (d.features.adblock && avail('adblock')) L.push({ s: 'features', t: 'Download the block list', c: '1.5 MB, then daily' });
  L.push({ s: 'privacy', t: d.server.auth === 'luci' ? 'Sign in with the router login' : rerun() && !W.pw ? 'Keep the dashboard password' : 'Set the dashboard password', c: `open from ${d.server.listen.length ? d.server.listen.join(', ') : 'no network yet'}` });
  L.push({ s: 'review', t: 'Restart lookout', c: 'about 1 s' });
  return L;
}
function vLedger() {
  if (!ready()) return `<div class="led"><h2>When you apply</h2><p class="note">Waiting for the checks…</p></div>`;
  const L = ledger();
  return `<div class="led"><div class="ledh"><h2>When you apply</h2><span class="note">${plural(L.length, 'change')}</span></div>
  <ol class="ledl">${L.map(x => `<li class="${x.s === W.step ? 'here' : ''}"><span>${esc(x.t)}</span>${x.c ? `<small>${esc(x.c)}</small>` : ''}</li>`).join('')}</ol>
  <p class="note">Nothing on the router changes until you press Apply on the Review step. The network, firewall and Wi-Fi services are never restarted.</p></div>`;
}

/* ---------- render ---------- */
function render(full) {
  if ($('wz').hidden) return;
  $('backDash').hidden = !rerun() || W.step === 'firstdata' || !!(W.run && !W.run.done);
  const i = IDX[W.step], st = STEPS[i];
  // stepper
  $('stepper').innerHTML = STEPS.map((s, k) => {
    const cur = k === i, done = W.applied ? k < 6 : !cur && k <= W.seen && (k < i ? k < 6 : k < IDX.review) && ready() && valid(s.id);
    const can = !W.applied && k <= W.seen && k < 6 && !cur;
    const cls = cur ? 'cur' : done ? 'done' : 'ahead';   // not 'todo': views.css styles .nv .todo
    const cap = !cur && (done || can && ready()) ? stepCap(s.id) : '';   // a visited step that still needs something says what
    return `<li><button type="button" class="${cls}" data-go="${s.id}" ${can ? '' : 'disabled'} ${cur ? 'aria-current="step"' : ''}><span class="n">${done && !cur ? TICK : k + 1}</span><span class="t">${esc(s.t)}</span>${cap ? `<small>${esc(cap)}</small>` : ''}${cur || done ? `<span class="sr">${cur ? ' (current step)' : ' (done)'}</span>` : ''}</button></li>`;
  }).join('');
  $('pN').textContent = `Step ${i + 1} of ${STEPS.length}`; $('pT').textContent = st.t; $('pB').style.width = `${(i + 1) / STEPS.length * 100}%`;
  $('sT').textContent = st.t; $('sSub').textContent = W.step === 'review' && W.run ? 'Applying your settings. Only lookout itself restarts.' : st.sub;
  document.title = `${st.t} · Set up lookout`;
  const active = document.activeElement, aid = active && active.id, keep = active && active.closest && active.closest('#sBody') && aid;
  $('sBody').innerHTML = W.err.detect ? failMsg(W.err.detect, 'Could not read the router’s checks.', 'redetect') : ({ router: vRouter, interfaces: vIfaces, storage: vStorage, features: vFeatures, privacy: vPrivacy, review: vReview, firstdata: vFirst }[st.id])();
  $('abar').innerHTML = actionBar();
  const wide = W.step === 'review' || W.step === 'firstdata';
  document.querySelector('.wmain').classList.toggle('wide', wide);
  $('ctx').hidden = wide; if (!wide) $('ctx').innerHTML = vLedger();
  if (keep && !full) { const n = $(aid); if (n) { n.focus(); if (n.setSelectionRange && n.type !== 'checkbox' && n.type !== 'radio') { try { const l = n.value.length; n.setSelectionRange(l, l); } catch (e) {} } } }
}
function stepCap(id) {
  if (!W.draft) return '';
  const d = W.draft;
  if (id === 'router') { const p = R().profile; return p ? (p.confidence === 'exact' ? 'Supported' : p.confidence === 'family' ? 'Similar routers work' : p.confidence === 'generic' ? 'Generic mode' : 'Not supported') : ''; }
  if (id === 'interfaces') { const w = d.interfaces.find(x => x.primary) || d.interfaces.find(x => x.role === 'wan'); return [w ? w.label || w.name : 'No internet link', lanSegs().map(x => x.name).join(', ')].filter(Boolean).join(' · '); }
  if (id === 'storage') { const c = cand(); return c ? `${c.label}, ${historyLabel(d.storage)}` : ''; }
  if (id === 'features') { const on = Object.entries(d.features).filter(([k, v]) => v && avail(k)).length; return `${on} on`; }
  if (id === 'privacy') return d.server.auth === 'luci' ? 'Router login' : W.pw.length >= 10 || W.applied ? 'Password set' : rerun() && !W.pw ? 'Password unchanged' : 'Password not set';
  return '';
}
const failedSteps = () => W.run.steps.filter(s => s.status === 'failed');
const canSkip = failed => failed.length > 0 && !failed.some(s => s.required);
function actionBar() {
  const i = IDX[W.step];
  if (W.step === 'firstdata') {
    // ready once data flows; after two minutes anyway (a network with no devices yet never fills in)
    const f = W.first, data = f && (f.wan.ok || f.wan.ok === null) && f.devices.ok, okd = data || (f && f.elapsed_s >= 120);
    return `<span class="msg">${data ? '' : okd ? 'Some items are still waiting; the dashboard fills them in as data arrives.' : 'Open dashboard is ready once internet counters and devices show up.'}</span><span class="sp"></span><a class="btn2" href="./" ${okd ? '' : 'aria-disabled="true" tabindex="-1" style="opacity:.4;pointer-events:none"'} id="openD">Open dashboard</a>`;
  }
  if (W.run && !W.run.done) return `<span class="sp"></span><button class="btn2 busy" disabled>${SPIN.replace('class="spin"', 'class="spin" style="display:inline-block;vertical-align:-3px;margin-right:6px"')}Applying…</button>`;
  if (W.run && W.run.done && W.run.ok) return '<span class="sp"></span><span class="msg">Done. Opening the first-data checklist…</span>';
  if (W.run && W.run.done && !W.run.ok) { const failed = failedSteps(), nf = failed.length;
    if (!nf) return '<span class="sp"></span><button class="btn2" data-act="backreview">Back to Review</button>';
    const skip = canSkip(failed) ? `<button class="btn2 ghost" data-act="skipfail">Continue without ${nf > 1 ? 'them' : 'it'}</button>` : '';
    return `${skip}<span class="sp"></span><button class="btn2" data-act="retry">Retry failed step${nf > 1 ? 's' : ''}</button>`; }
  const wait = !ready() ? 'Checking the router…' : W.step === 'review' && !W.plan ? 'Preparing the list of changes…' : '';
  const lbl = W.step === 'review' ? 'Apply' : 'Continue';
  const dis = !!wait || (W.step === 'review' && W.plan && !W.plan.valid);
  const left = i > 0 ? '<button class="btn2 ghost" data-act="back">Back</button>' : rerun() ? '<a class="btn2 ghost" href="./" data-exit>Back to dashboard</a>' : '';
  return `${left}<span class="sp"></span>${wait ? `<span class="msg">${wait}</span>` : ''}<button class="btn2" data-act="next" ${dis ? 'disabled' : ''}>${lbl}</button>`;
}
const loadingCard = (t, n = 4) => `<section class="card2"><div class="th"><h2>${esc(t)}</h2></div><div class="ckl" aria-hidden="true">${'<div class="ckr sk"><i class="c"></i><i style="width:70%"></i><i style="width:90%"></i></div>'.repeat(n)}</div></section>`;
const vErr = k => W.err.v && W.err.v[k] ? `<p class="err-t" role="alert" id="err-${k}">${esc(W.err.v[k])}</p>` : '';

/* ---------- step 1: router ---------- */
const GROUP_ORDER = ['internet', 'lan', 'wifi', 'flows', 'dns', 'adblock', 'actions', 'discovery', 'crash', 'system', 'storage', 'web'];
function summaryText() {
  const c = (W.report && W.report.checks) || [], n = s => c.filter(x => x.status === s).length;
  return [`${n('ok')} working`, n('degraded') && `${n('degraded')} limited`, n('unavailable') && `${n('unavailable')} not available`].filter(Boolean).join(', ');
}
/* the checks in sections a person recognises; each check is its own row */
const SECT = [['Network', ['internet', 'lan', 'discovery']], ['Wi-Fi', ['wifi']], ['Traffic and DNS', ['flows', 'dns']], ['Protection and tools', ['adblock', 'actions']], ['System', ['crash', 'system', 'storage', 'web']]];
function sections(checks) {
  const known = new Set(SECT.flatMap(x => x[1]));
  return SECT.map(([t, gs], i) => [t, checks.filter(c => gs.includes(c.group) || (i === SECT.length - 1 && !known.has(c.group)))
    .sort((a, b) => GROUP_ORDER.indexOf(a.group) - GROUP_ORDER.indexOf(b.group))]).filter(x => x[1].length);
}
function sectSum(cs) {
  const n = s => cs.filter(c => c.status === s).length;
  if (n('ok') === cs.length) return `<span class="ssum">${gl('ok')}All working</span>`;
  return `<span class="ssum">${[n('degraded') && `${gl('degraded')}${n('degraded')} limited`, n('unavailable') && `${gl('unavailable')}${n('unavailable')} not available`, n('failed') && `${gl('failed')}${n('failed')} failed`].filter(Boolean).map(x => `<span>${x}</span>`).join('')}</span>`;
}
function instUI(c) {   // a missing package: offer to install it, keep the command as the second choice
  const o = c.install, f = c.fix || {};
  if (o.why === 'no_pkg_manager') return `<span class="hint">${esc(o.why_text)}</span>`;
  const diy = f.cmd ? `<details class="diy"><summary>Or run it yourself</summary>${cmd(f.cmd)}</details>` : '';
  if (inst().includes(o.pkg)) return `<div class="inst q"><span class="tg q">Will be installed on Apply</span><small>${esc(o.pkg)} · ${esc(pkgCost(o))}</small><button class="btn2 ghost sm" data-uninst="${esc(o.pkg)}" aria-label="Undo: do not install ${esc(o.pkg)}">Undo</button></div>`;
  return `<div class="inst"><button class="btn2 ghost sm" data-inst="${esc(o.pkg)}" ${o.allowed ? '' : 'disabled'} aria-describedby="is-${esc(o.pkg)}">Install</button><small id="is-${esc(o.pkg)}">${esc(o.pkg)} · ${esc(pkgCost(o))}</small>${o.allowed ? '' : `<small class="nope">${esc(o.why_text)}</small>`}</div>${diy}`;
}
function checkRow(c) {
  const r = { key: c.id, st: c.status, lead: c, more: [] };
  const open = !!W.ui.open[r.key], f = c.fix || {}, ro = R().readonly_root;
  const extra = c.detail || (c.affects && c.affects.length && r.st !== 'ok') || (f.text && (f.cmd || f.consent || c.install));
  const inline = c.install ? instUI(c) : f.cmd && !ro ? cmd(f.cmd) : f.consent ? `<span class="hint">You choose when on the Review step.</span>` : f.text && r.st !== 'ok' && !extra ? `<span class="hint">${esc(f.text)}</span>` : '';
  const det = open ? `<div class="dt" id="dt-${esc(r.key)}">${[c].concat(r.more).map(x => `<div>${r.more.length ? `<b>${esc(x.label)}</b>` : ''}<p>${esc(x === c && r.more.length ? x.summary : x === c ? '' : x.summary)}</p>${x.detail ? `<p>${esc(x.detail)}</p>` : ''}${x.affects && x.affects.length && x.status !== 'ok' ? `<p>Affects: ${esc(x.affects.join(', '))}.</p>` : ''}${x.fix && x.fix.text ? `<p>${esc(x.fix.text)}</p>` : ''}${x.src ? `<p class="note">Read from ${esc(x.src)}.</p>` : ''}</div>`).join('').replace(/<p><\/p>/g, '')}</div>` : '';
  return `<div class="ckr st-${r.st}">${gl(r.st)}<b class="lb">${esc(c.label)}</b><span class="sm">${esc(c.summary)}${inline}</span><span class="ac">${extra ? `<button class="btn2 ghost sm" data-det="${esc(r.key)}" aria-expanded="${open}" aria-controls="dt-${esc(r.key)}">${open ? 'Hide' : 'Details'}</button>` : ''}</span>${det}</div>`;
}
function vRouter() {
  const r = W.report;
  if (!r) return loadingCard('Your router', 2) + loadingCard('What lookout can see here', 6);
  const rt = r.router, p = rt.profile || {}, ram = rt.ram_bytes ? `${Math.round(rt.ram_bytes / 2 ** 20)} MB memory` : null;
  const fam = rt.target ? rt.target.split('/').pop().replace(/^./, x => x.toUpperCase()) : 'similar';
  const rel = (rt.release || '').replace(/(\d+\.\d+)\.\d+/, '$1');
  const head = { exact: [SI.ok, 'Supported router detected', `Tested with lookout ${p.lookout || '1.0'} on ${(p.tested || []).join(', ') || rt.release}.`],
    family: [SI.ok, 'Similar routers work', `Looks like a ${p.name || fam} router on ${rel}. Similar routers work; this exact model has not been tested.`],
    generic: [SI.slow, 'Unknown router, using generic mode', 'Everything below was detected on this router directly.'],
    unsupported: [SI.drop, 'This firmware is not supported', 'lookout will try; expect gaps. You can send a report to get it added.'] }[p.confidence || 'generic'];
  const board = rt.board_name && rt.board_name !== 'unknown' ? `board ${rt.board_name}` : 'Board not recognised';
  const facts = [['Model', p.confidence === 'exact' ? p.name : rt.model || board], ['Firmware', rt.release], ['Platform', rt.target],
    ['Memory', [ram && ram.replace(' memory', ''), rt.cpus ? plural(rt.cpus, 'core') : null].filter(Boolean).join(', ')],
    ['Free flash', rt.overlay_free_kb != null ? kb(rt.overlay_free_kb) : rt.readonly_root ? 'Read-only system' : 'Unknown'],
    ['Packages', rt.pkg ? `${rt.pkg}${rt.online === false ? ', offline' : ''}` : 'No package manager']].filter(x => x[1]);
  let notes = '';
  if (r.topology === 'ap') notes += msg('', INFO, '<p><b>This is an access point.</b> Another router connects to the internet and hands out addresses. lookout shows its Wi-Fi, its devices and the traffic passing through it; connections, apps, the map, ad blocking and device blocking belong to the main router, so install lookout there to get them.</p>');
  if (rt.readonly_root) notes += msg('', INFO, `<p><b>Vendor firmware with a read-only system.</b> Settings are saved to <code>${esc(rt.config_path)}</code> instead of <code>/etc/config</code>. Fixes that need a package manager are not possible on this firmware.</p>`);
  if (p.confidence === 'generic' || p.confidence === 'unsupported') notes += msg('', INFO, `<p><b>Help get this router listed.</b> Run this on the router and attach the file to a “Router report” issue. Addresses, names and SSIDs are replaced before anything is written; lookout never sends a report by itself.</p><p style="margin-top:8px">${cmd('lookout doctor --report > report.json')}</p>`);
  const n = s => (r.checks || []).filter(c => c.status === s).length;
  const status = r.running ? `<span class="note run">${SPIN}Checking ${r.checks.length} of ${r.total}…</span>`
    : `<span class="count"><span>${gl('ok')}${n('ok')} working</span>${n('degraded') ? `<span>${gl('degraded')}${n('degraded')} limited</span>` : ''}${n('unavailable') ? `<span>${gl('unavailable')}${n('unavailable')} not available</span>` : ''}</span>`;
  const secs = sections(r.checks || []).map(([t, cs]) => `<section class="card2 sect"><div class="th"><h2>${esc(t)}</h2><div class="r">${r.running ? '' : sectSum(cs)}</div></div><div class="ckl">${cs.map(checkRow).join('')}</div></section>`).join('');
  const sk = r.running ? `<section class="card2 sect" aria-hidden="true"><div class="ckl">${'<div class="ckr sk"><i class="c"></i><i style="width:60%"></i><i style="width:80%"></i></div>'.repeat(Math.min(4, (r.total || 20) - r.checks.length))}</div></section>` : '';
  return `<section class="card2 rcard" aria-labelledby="rT"><div class="rid">${head[0]}<div class="rh"><h2 id="rT">${head[1]}</h2><p class="sub">${esc(head[2])}</p></div><button class="btn2 ghost sm" data-act="redetect" ${r.running ? 'disabled' : ''}>Run checks again</button></div>
  <dl class="facts">${facts.map(([k, v]) => `<div><dt>${k}</dt><dd>${esc(v)}</dd></div>`).join('')}</dl>
  <div class="rstat">${status}${r.running || !r.duration_ms ? '' : `<span class="note">Checked in ${r.duration_ms < 100 ? 'under 0.1' : (r.duration_ms / 1000).toFixed(1)} s. Run setup again from Settings → System to repeat these checks.</span>`}</div>${notes}</section>
  ${secs}${sk}`;
}

/* ---------- step 2: interfaces ---------- */
const ROLE_T = { wan: 'Internet', lan: 'Main network', guest: 'Guest network' };
const ndBy = n => W.nd && W.nd.devs.find(d => d.name === n);
function vIfaces() {
  if (!ready() || (!W.ifaces && !W.err.ifaces)) return loadingCard('Internet', 2) + loadingCard('Local networks', 2);
  if (W.err.ifaces) return failMsg(W.err.ifaces, 'Could not read the router’s interfaces.', 'reifaces');
  const d = W.draft, I = W.ifaces;
  const inD = n => d.interfaces.find(x => x.name === n);
  const manual = d.interfaces.filter(x => x.origin === 'manual');
  // internet
  let wan;
  if (isAP()) wan = msg('', INFO, '<p><b>No internet connection of its own.</b> This is an access point, so lookout counts traffic on the link to your main router instead, or on Wi-Fi when it cannot find that port.</p>');
  else if (!I.wan.length && !manual.some(x => x.role === 'wan')) wan = msg('warn', SI.slow, '<p><b>No internet connection found.</b> In “All ports” below, pick the device that moves when you download something.</p>');
  else {
    const prim = (d.interfaces.find(x => x.role === 'wan' && x.primary) || {}).name;
    wan = `<div class="lst" role="radiogroup" aria-label="Main internet connection">${I.wan.map(w => {
      const di = inD(w.name), n = ndBy(w.device), ed = W.ui.rename === w.name;
      return `<div class="lr${w.up ? '' : ' off'}"><input type="radio" class="rb" name="wanp" value="${esc(w.name)}" id="wan-${esc(w.name)}" ${prim === w.name ? 'checked' : ''} aria-describedby="wd-${esc(w.name)}">
      <label class="nm" for="wan-${esc(w.name)}"><b>${esc(di && di.label || w.name)}${di && di.label ? ` <span class="tg">${esc(w.name)}</span>` : ''}${w.private ? ' <span class="tg warn">behind another router</span>' : ''}</b><small id="wd-${esc(w.name)}">${esc([w.kind, w.addr || w.note || (w.up ? null : 'down'), w.device !== w.name ? w.device : null].filter(Boolean).join(' · '))}</small></label>
      <span class="rt"><span class="rate" data-wr="${esc(w.device)}">${w.up ? `↓ ${rate(n ? n.rx_bps : w.rx_bps)} ↑ ${rate(n ? n.tx_bps : w.tx_bps)}` : 'no traffic'}</span>${di ? `<button class="btn2 ghost sm" data-ren="${esc(w.name)}">${ed ? 'Done' : 'Rename'}</button>` : ''}</span>
      ${ed ? `<div class="ed"><input class="xin sm" id="ren-${esc(w.name)}" data-renin="${esc(w.name)}" maxlength="24" placeholder="For example Fibre" value="${esc(di.label || '')}" aria-label="Label for ${esc(w.name)}"></div>` : ''}</div>`; }).join('')}
      ${manual.filter(x => x.role === 'wan').map(manRow).join('')}</div>
      ${I.wan.length + manual.filter(x => x.role === 'wan').length > 1 ? '<p class="note">With more than one connection, all count as internet; the one you pick is the headline figure.</p>' : ''}
      ${I.wan.some(w => w.private) ? '<p class="note">This router’s internet address is private, so it sits behind another router. Only devices connected here are visible.</p>' : ''}${vErr('wan')}`;
  }
  // local networks
  const noLan = !I.lan.length && !manual.some(x => x.role !== 'wan');
  const lan = noLan ? msg('warn', SI.slow, '<p><b>No local network found.</b> lookout needs the network your devices are on. In “All ports” below, use “Use as” on its row, or add it by name.</p>') + vErr('lan') : `<div class="lst">${I.lan.map(l => { const di = inD(l.name), on = !!di;
    return `<div class="lr${on ? '' : ' off'}"><input type="checkbox" class="cb" data-lan="${esc(l.name)}" id="lan-${esc(l.name)}" ${on ? 'checked' : ''}>
    <label class="nm" for="lan-${esc(l.name)}"><b>${esc(l.name)}</b><small>${esc([l.device, l.subnet, plural(l.hosts, 'device'), l.dhcp ? null : 'no DHCP here', l.note].filter(Boolean).join(' · '))}</small></label>
    <span class="rt"><select class="xsel" id="role-${esc(l.name)}" data-role="${esc(l.name)}" aria-label="Role of ${esc(l.name)}" ${on ? '' : 'disabled'}>${['lan', 'guest'].map(r => `<option value="${r}" ${(di ? di.role : l.role) === r ? 'selected' : ''}>${ROLE_T[r]}</option>`).join('')}</select></span></div>`; }).join('')}
    ${manual.filter(x => x.role !== 'wan').map(manRow).join('')}</div>
    ${(check('lan.segments') || {}).status === 'degraded' ? `<p class="note">${esc(check('lan.segments').summary)}</p>` : ''}${vErr('lan')}`;
  // Wi-Fi
  const wifi = I.wifi.length ? `<div class="lst">${I.wifi.map(w => { const wi = d.wifi.find(x => x.name === w.name), on = wi && !wi.ignore, seg = d.interfaces.find(x => x.name === w.segment);
    return `<div class="lr${on ? '' : ' off'}"><input type="checkbox" class="cb" data-wifi="${esc(w.name)}" id="wf-${esc(w.name)}" ${on ? 'checked' : ''}>
    <label class="nm" for="wf-${esc(w.name)}"><b>${esc(w.ssid)}</b><small>${esc(`${bandN(w.band)} · channel ${w.channel} · ${w.name} → ${w.segment}`)}</small></label>
    <span class="rt"><span class="tg">${esc(seg ? ROLE_T[seg.role] : 'Not counted')}</span><span class="rate">${plural(w.clients, 'device')}</span></span></div>`; }).join('')}</div><p class="note">Each Wi-Fi network follows the role of the network it bridges into.</p>`
    : `<div class="nod"><span class="sub">No Wi-Fi radios found. That is fine on a wired-only router: devices are found through the wired ports instead.</span></div>`;
  return `<section class="card2"><div class="th"><h2>Internet</h2></div>${wan}</section>
  <section class="card2"><div class="th"><h2>Local networks</h2></div>${lan}</section>
  <section class="card2"><div class="th"><h2>Wi-Fi</h2>${I.wifi.length ? `<div class="r"><span class="ssum">${plural(I.wifi.length, 'network')}</span></div>` : ''}</div>${wifi}</section>
  ${vNetdevs()}`;
}
function manRow(m) {
  return `<div class="lr"><span class="gl" aria-hidden="true">${INFO}</span><span class="nm"><b>${esc(m.name)} <span class="tg">added by you</span></b><small>${esc(ROLE_T[m.role] || m.role)} · saved by device name</small></span><span class="rt"><button class="btn2 ghost sm" data-unman="${esc(m.name)}">Remove</button></span></div>`;
}
const HIDE = /^(lo|ifb.*|dummy.*|teql.*|sit\d|ip6tnl\d|gre\d|erspan\d)$/;
function vNetdevs() {
  const d = W.draft, used = new Set(d.interfaces.map(x => x.name)), I = W.ifaces || { wan: [], lan: [] };
  const own = {}; I.wan.forEach(w => { own[w.device] = own[w.phys] = w.name; }); I.lan.forEach(l => { own[l.device] = l.name; });
  const devs = W.nd ? W.nd.devs : null;
  const shown = devs ? devs.filter(x => W.ui.all || !HIDE.test(x.name)) : [], hidden = devs ? devs.length - devs.filter(x => !HIDE.test(x.name)).length : 0;
  const rows = !devs ? '<div class="ckr sk" aria-hidden="true"><i class="c"></i><i style="width:60%"></i><i style="width:80%"></i></div>'.repeat(3)
    : shown.map(x => {
      const role = used.has(x.name) ? d.interfaces.find(i => i.name === x.name).role : null;
      const tag = role ? `<span class="tg ok">${esc(ROLE_T[role] || role)}</span>` : own[x.name] ? `<span class="tg">network ${esc(own[x.name])}</span>` : x.guess === 'wan' ? '<span class="tg warn">looks like WAN</span>'
        : x.master ? `<span class="tg">in ${esc(x.master)}</span>` : x.kind === 'loopback' ? '<span class="tg">loopback</span>'
        : `<select class="xsel" data-useas="${esc(x.name)}" aria-label="Use ${esc(x.name)} as"><option value="">Use as…</option><option value="wan">Internet</option><option value="lan">Main network</option><option value="guest">Guest network</option></select>`;
      return `<div class="ndr" data-nd="${esc(x.name)}"><span class="dn">${esc(x.name)}</span><span class="ds${x.up ? '' : ' down'}">${x.up ? `up${x.speed_mbps ? ` · ${x.speed_mbps} Mb/s` : ''}` : 'down'}${x.note ? ` · ${esc(x.note)}` : ''}</span>
      <span class="rr"><span class="rv">↓ ${rate(x.rx_bps)}<br>↑ ${rate(x.tx_bps)}</span><span class="bar"><b style="width:${actW(x)}%"></b></span></span><span class="na">${tag}</span></div>`; }).join('');
  return `<section class="card2" id="ndCard"><div class="th"><h2>All ports</h2></div>
  <p class="sub ndlead">Every network device on the router. To find a port, start a download or plug in a cable and watch which row moves. Devices already in a network are labelled; use “Use as” on the others.</p>
  <div class="ndt" role="table" aria-label="Network devices"><div class="ndr hd" role="row"><span>Device</span><span>State</span><span>Traffic</span><span style="text-align:right">Role</span></div>${rows}</div>
  ${hidden ? `<button class="lnk" data-act="showall">${W.ui.all ? 'Hide' : 'Show'} ${plural(hidden, 'system device')} (loopback, traffic shaping)</button>` : ''}
  <form class="addf" id="addF" novalidate><label class="flab" for="addN">Add one by name</label><input class="xin sm" id="addN" placeholder="eth2 or wan.20" autocomplete="off" spellcheck="false" aria-label="Device name" aria-describedby="addE">
  <select class="xsel" id="addR" aria-label="Role"><option value="lan">Main network</option><option value="guest">Guest network</option><option value="wan">Internet</option></select><button class="btn2 ghost" type="submit">Add</button></form>
  <p class="err-t" id="addE" role="alert">${esc(W.ui.addErr)}</p></section>`;
}
const actW = x => Math.min(100, Math.max(0, (Math.log10((x.rx_bps || 0) + (x.tx_bps || 0) + 1) - 3) / 5 * 100)).toFixed(0);
let ndT = null;
async function pollNd() {
  try { W.nd = await call('netdevs'); } catch (e) { }
  if (W.step !== 'interfaces') return;
  // patch the live figures in place so focus and open menus survive
  const card = $('ndCard');
  if (card && card.querySelector('.ndr.sk, .ckr.sk')) render();
  else (W.nd ? W.nd.devs : []).forEach(x => {
    const r = document.querySelector(`.ndr[data-nd="${CSS.escape(x.name)}"]`);
    if (r) { r.querySelector('.rv').innerHTML = `↓ ${rate(x.rx_bps)}<br>↑ ${rate(x.tx_bps)}`; r.querySelector('.bar b').style.width = actW(x) + '%'; }
    const w = document.querySelector(`[data-wr="${CSS.escape(x.name)}"]`); if (w && x.up) w.textContent = `↓ ${rate(x.rx_bps)} ↑ ${rate(x.tx_bps)}`;
  });
  ndT = setTimeout(pollNd, 1000);
}
function startNd() { if (!ndT) pollNd(); }
function stopNd() { clearTimeout(ndT); ndT = null; }

/* ---------- step 3: storage ---------- */
// Existing files use some of the drive's space. Match plan() when reopening
// the saved year on that same writable drive.
function presetEstimate(c, key) {
  const p = W.est?.candidates.find(x => x.path === c.path)?.presets[key];
  const saved = W.report?.proposal?.storage;
  if (key === 'year' && p && !p.ok && rerun() && saved?.preset === key && saved.data_dir === c.path &&
      usb(c) && c.persistent && c.offered && c.writable !== false) return { ...p, ok: true, saved: true };
  return p;
}
function vStorage() {
  if (!ready() || (!W.storage && !W.err.storage)) return loadingCard('Where should history be kept?', 3);
  if (W.err.storage) return failMsg(W.err.storage, 'Could not read the storage on this router.', 'restorage');
  const d = W.draft, cs = W.storage.candidates, offered = cs.filter(c => c.offered !== false), c = cand();
  const onlyRam = offered.every(x => !x.persistent);
  const ec = p => W.est && W.est.candidates && W.est.candidates.find(x => x.path === p);
  const opt = x => {
    const e = ec(x.path), on = x.path === d.storage.data_dir, dis = x.offered === false;
    const lines = [];
    if (x.persistent && !dis) lines.push(usb(x) ? 'Survives reboots. No wear on the router’s own flash.' : x.kind === 'flash' || x.kind === 'vendor'
      ? `Survives reboots. ${e ? `Writes about ${e.mb_day} MB a day to internal flash${e.rewrite_days ? `; the whole area is rewritten roughly every ${e.rewrite_days >= 730 ? `${Math.round(e.rewrite_days / 365)} years` : `${e.rewrite_days} days`}` : ''}.` : 'Writes history to internal flash.'}` : 'Survives reboots.');
    const warns = x.warnings.map(w => `<span class="w itx">${SI.slow}<span>${esc(w)}</span></span>`);
    if (!x.boot_mounted && x.persistent && !x.warnings.length) warns.push(`<span class="w itx">${SI.slow}<span>Mounted now, but will not be mounted after a reboot.</span></span>`);
    const kindT = [x.fstype, x.sub, `${mb(x.free_bytes)} free`].filter(Boolean).join(' · ');
    return `<label class="opt${on ? ' on' : ''}${dis ? ' dis' : ''}"><input type="radio" class="rb" name="st" value="${esc(x.path)}" ${on ? 'checked' : ''} ${dis ? 'disabled' : ''}>
      <span class="ot"><b>${esc(x.label)}</b><code>${esc(x.path)}</code><span class="note">${esc(kindT)}</span></span>${x.recommended && !dis && (x.persistent || offered.length > 1) ? '<span class="note">Recommended</span>' : dis ? '<span class="tg">Not offered</span>' : '<span></span>'}
      <span class="od">${lines.map(l => `<span>${esc(l)}</span>`).join('')}${warns.join('')}</span></label>`;
  };
  const presetKeys = Object.keys(PRESET).filter(k => k !== 'year' || usb(c) || d.storage.preset === k);
  if (d.storage.days != null && (!Object.values(PRESET).some(([days]) => days === d.storage.days)
      || (d.storage.days === 365 && d.storage.insights_days !== 365))) presetKeys.unshift('current');
  const presets = presetKeys.map(k => {
    const p = c && presetEstimate(c, k), on = d.storage.preset === k, dis = p ? !p.ok : k === 'year';
    return `<label class="opt${on ? ' on' : ''}${dis ? ' dis' : ''}"><input type="radio" class="rb" name="ret" value="${k}" ${on ? 'checked' : ''} ${dis ? 'disabled' : ''}><span class="ot"><b>${historyLabel({ ...d.storage, preset: k })}</b></span>
      <span class="od"><span data-ps="${k}">${k === 'current' || p?.saved ? 'Current setting' : p ? (dis ? esc(p.why) : `about ${Math.max(1, Math.round(p.space_mb))} MB`) : '…'}</span></span></label>`; }).join('');
  const removable = usb(c);
  return `${onlyRam ? msg('warn', SI.slow, '<p><b>Only memory is available on this router.</b> History is wiped on every reboot or power cut, and 7 days is the most it keeps. To keep history, plug in a USB stick formatted as ext4 and run the checks again.</p><div class="act"><button class="btn2 ghost sm" data-act="redetect-storage">Run checks again</button></div>') : ''}
  <section class="card2"><div class="th"><h2>Where should history be kept?</h2></div><div class="opts" role="radiogroup" aria-label="History location">${cs.map(opt).join('')}</div>${vErr('st')}</section>
  <section class="card2"><div class="th"><h2>How much history?</h2></div><div class="opts ${presetKeys.length >= 4 ? 'four' : 'three'}" role="radiogroup" aria-label="History length">${presets}</div>${vErr('ret')}
  <p class="est" id="estL" role="status">${estLine()}</p>
  ${removable ? msg('', INFO, '<p>If you remove the drive, lookout saves new history in memory until you reconnect the same drive.</p>') : ''}
  ${c && !c.persistent && !onlyRam ? msg('warn', SI.slow, '<p>With memory only, history starts again after every restart.</p>') : ''}</section>`;
}
function estLine() {
  const e = W.est, c = cand(); if (!e || !c) return '';
  const st = W.draft.storage;
  if (st.preset === 'current') return st.insights_days == null ? '' : `<span>Insights keep ${Number(st.insights_days)} days.</span>`;
  const p = PRESET[st.preset];
  const estimate = presetEstimate(c, st.preset);
  if (!estimate || !estimate.ok) return '';
  if (st.preset === 'year') {
    const space = estimate.saved ? `Keeping your current history. ${mb(c.free_bytes)} free.` : `A year uses about <b>${Math.round(estimate.space_mb)} MB</b> of the ${mb(c.free_bytes)} available.`;
    return `<span>${space}</span><span>View up to a year in ${isAP() ? 'Insights' : 'Insights and the Data map'} without cloud sync.</span>`;
  }
  const insights = st.days === p[0] && st.insights_days != null ? Number(st.insights_days) : st.preset === 'standard' ? 35 : p[0];
  return `<span><b>${p[1]}</b> ${c.persistent ? 'on' : 'in'} ${esc(where(c))} takes about <b>${Math.max(1, Math.round(estimate.space_mb))} MB</b> of ${mb(c.free_bytes)} free.</span>${c.persistent && !usb(c) ? `<span>About ${e.flash_mb_day} MB written a day.</span>` : ''}<span>Insights keep ${insights} days.</span>`;
}
function patchStorage() {   // figures arrive after the first draw: redraw, keeping the focused radio
  const a = document.activeElement, k = a && a.name && a.type === 'radio' ? `input[name="${a.name}"][value="${CSS.escape(a.value)}"]` : null;
  render(); if (k) document.querySelector(k)?.focus();
}

/* ---------- step 4: features ---------- */
const caps = k => (W.report && W.report.caps && W.report.caps[k]) || { ok: true };
/* package installs (plan 17.2): the router offers them, the user agrees, Apply runs them */
const kb = n => n >= 1024 ? `${(n / 1024).toFixed(1)} MB` : `${n} KB`;
const pkgCost = o => o && o.download_kb != null ? `${kb(o.download_kb)} download, ${kb(o.installed_kb)} on flash` : '';
const inst = () => (W.draft && W.draft.installs) || [];
const offers = () => { const o = {}; ((W.report && W.report.checks) || []).forEach(c => { if (c.install) o[c.install.pkg] = c.install; }); return o; };
const installable = k => { const i = caps(k).install; return !caps(k).ok && !!(i && i.allowed); };
const avail = k => caps(k).ok || (installable(k) && inst().includes(caps(k).install.pkg));
function setInstall(pkg, on) { const d = W.draft; d.installs = on ? [...new Set(inst().concat(pkg))] : inst().filter(x => x !== pkg); save(); }
/* sign-in is the dashboard password: the router has no sign-in with its admin login (a draft saved
   by an older page may still ask for one) */
const keyAuth = d => { if (d && d.server && d.server.auth !== 'key') d.server.auth = 'key'; return d; };
/* downloads the router offers (the map's location table) */
const dls = () => (W.draft && W.draft.downloads) || [];
const geoOffer = () => (check('geo.db') || {}).download || null;
function setDownload(id, on) { const d = W.draft; d.downloads = on ? [...new Set(dls().concat(id))] : dls().filter(x => x !== id); save(); }
function dlUI(o) {
  if (dls().includes(o.id)) return `<div class="inst q"><span class="tg q">Will be downloaded on Apply</span><small>${o.mb} MB</small><button class="btn2 ghost sm" data-undl="${esc(o.id)}" aria-label="Undo: do not download the map data">Undo</button></div>`;
  return `<div class="inst"><button class="btn2 ghost sm" data-dl="${esc(o.id)}">Download</button><small>${o.mb} MB</small></div>`;
}
function FEAT() {
  const logOff = W.report && W.draft && W.draft.dns && W.draft.dns.source === 'dnsmasq' && !W.draft.dns.logging;
  return [
    { k: 'dns', t: 'DNS activity', p: `Which apps are in use, as totals per device.${logOff ? ' Needs query logging, which you can turn on at the Review step.' : ''}`, ram: 'low', cpu: 'low', fl: 'none (kept in memory)' },
    { k: 'per_device_domains', t: 'Per-device site lists', p: 'Stores the sites each device looked up. Anyone with the dashboard password can read them.', ram: 'medium', cpu: 'low', fl: 'larger daily files', needs: 'dns' },
    { k: 'adblock', t: 'Ad blocker', p: 'Blocks ads and trackers for every device, using a list of about 80,000 domains.', ram: 'medium, about 6 MB', cpu: 'brief on reload', fl: 'about 1.5 MB per daily refresh' }];
}
const fpick = ks => ks.map(k => FEAT().find(f => f.k === k)).filter(Boolean);
const fcount = ks => { const on = ks.filter(k => W.draft.features[k] && avail(k)).length; return `<span class="ssum">${on} of ${ks.length} on</span>`; };
function vFeatures() {
  if (!ready()) return loadingCard('Features', 6);
  const d = W.draft, light = d.tier === 'light', ramMB = Math.round((R().ram_bytes || 0) / 2 ** 20);
  const row = f => {
    const cp = caps(f.k), can = installable(f.k), ins = cp.install, needOff = f.needs && (!d.features[f.needs] || !avail(f.needs)), na = !cp.ok && !can, on = !!d.features[f.k] && avail(f.k) && !needOff;
    const warnRam = on && light && /medium/.test(f.ram);
    const fix = ins ? esc(ins.why_text || '') : cp.fix && !R().readonly_root ? cmd(cp.fix) : cp.fix_text ? esc(cp.fix_text) : '';
    const instT = can ? `<div class="why inst-w" id="fw-${f.k}">${INFO}<span>${on ? `Installs <b>${esc(ins.pkg)}</b> on Apply: ${esc(pkgCost(ins))}. Nothing restarts.` : `Needs ${esc(ins.pkg)}, which is not installed. Turning this on installs it on Apply: ${esc(pkgCost(ins))}.`}</span></div>` : '';
    return `<div class="ft${na ? ' na' : ''}"><div class="fh"><b id="ft-${f.k}">${esc(f.t)}</b><p>${esc(f.p)}</p>
      <span class="cost"><span>Memory <em>${esc(f.ram)}</em></span><span>CPU <em>${esc(f.cpu)}</em></span><span>Writes <em>${esc(f.fl)}</em></span></span></div>
      <label class="sw"><input type="checkbox" data-feat="${f.k}" ${on ? 'checked' : ''} ${na || needOff ? 'disabled' : ''} aria-labelledby="ft-${f.k}" aria-describedby="${na || needOff || warnRam || can ? `fw-${f.k}` : ''}"><i></i></label>
      ${instT}${na ? `<div class="why" id="fw-${f.k}">${SI.off}<span>Not available here. ${esc(cp.why || 'This router cannot provide it.')}${fix ? `<br>${fix}` : ''}</span></div>` : needOff ? `<div class="why" id="fw-${f.k}">${SI.off}<span>Needs DNS activity.</span></div>` : ''}
      ${warnRam ? `<div class="why" id="fw-${f.k}">${SI.slow}<span>This router has ${ramMB} MB of memory. With this on, lookout may be restarted when memory runs short.</span></div>` : ''}</div>`;
  };
  // parts of the dashboard that need something first: a download or a package, offered as that
  const geo = geoOffer(), cap = check('capture.tool'), capOffer = cap && cap.install && cap.status !== 'ok' ? cap : null;
  const offer = (t, p, ui) => `<div class="ft"><div class="fh"><b>${esc(t)}</b><p>${esc(p)}</p>${ui}</div></div>`;
  return `${light ? msg('', INFO, `<p><b>Light mode.</b> This router has ${ramMB} MB of memory and a slow processor, so history starts at 7 days.</p>`) : ''}
  <section class="card2"><div class="th"><h2>What you see</h2><div class="r">${fcount(['dns', 'per_device_domains'])}</div></div><div>
    <div class="ft"><div class="fh"><b>Traffic, devices and Wi-Fi health</b><p>The dashboard itself, with insights, device blocking and crash records.</p><span class="cost"><span>Memory <em>low</em></span><span>CPU <em>low</em></span><span>Writes <em>history saves</em></span></span></div><span class="fx">Always on</span></div>
    ${fpick(['dns', 'per_device_domains']).map(row).join('')}
    ${geo ? offer('Data map', `Shows which countries and companies your traffic goes to. Needs a ${geo.mb} MB location table, saved with the history.`, dlUI(geo)) : ''}</div></section>
  <section class="card2"><div class="th"><h2>Protection</h2><div class="r">${fcount(['adblock'])}</div></div><div>${fpick(['adblock']).map(row).join('')}</div></section>
  ${capOffer ? `<section class="card2"><div class="th"><h2>Troubleshooting</h2></div><div>${offer('Packet capture', 'Lets a signed-in user record 30 s of one device’s traffic.', instUI(capOffer))}</div></section>` : ''}
  <section class="card2"><div class="th"><h2>Later</h2></div><div>
    <div class="ft"><div class="fh"><b>Cloud sync</b><p>Off. Nothing leaves this router. Add a destination later in Settings → Recording & history → Cloud sync.</p></div></div>
    <div class="ft"><div class="fh"><b>Remote access</b><p>Reach the dashboard from outside your home. Set up later in Settings → Access & security → Remote access.</p></div></div></div></section>`;
}

/* ---------- step 5: privacy and security ---------- */
function retentionStmt() {
  const d = W.draft, c = cand();
  return `lookout will keep ${historyLabel(d.storage)} of history ${c ? (c.persistent ? `on ${where(c)}` : 'in memory, wiped on every restart') : ''}. Nothing leaves this router. Per-device site lists are ${d.features.per_device_domains && caps('per_device_domains').ok ? 'on' : 'off'}.`;
}
function vPrivacy() {
  if (!ready()) return loadingCard('Sign-in', 2);
  const d = W.draft, s = d.server;
  const segs = (W.ifaces ? W.ifaces.lan : []).filter(l => d.interfaces.some(i => i.name === l.name && (i.role === 'lan' || i.role === 'guest')))
    .concat(d.interfaces.filter(i => i.origin === 'manual' && i.role !== 'wan').map(i => ({ name: i.name, device: i.name })));
  const roleOf = n => (d.interfaces.find(i => i.name === n) || {}).role;
  const guestOn = s.listen.some(n => roleOf(n) === 'guest');
  return `<section class="card2"><div class="th"><h2>Sign-in</h2></div><div class="opts" role="radiogroup" aria-label="How to sign in">
    <label class="opt${s.auth !== 'luci' ? ' on' : ''}"><input type="radio" class="rb" name="auth" value="key" ${s.auth !== 'luci' ? 'checked' : ''}><span class="ot"><b>Dashboard password</b></span><span></span>
      <span class="od"><span>${rerun() ? 'A password is already set. Type a new one only to change it.' : '10 characters or more. You type it once per browser.'}</span></span></label>
    ${s.auth !== 'luci' ? `<div class="fld" style="padding:0 var(--s4) var(--s2)"><input type="text" autocomplete="username" value="lookout" hidden aria-hidden="true" tabindex="-1">
      <div class="pwr"><input class="xin" id="pw" type="${W.pwShow && !document.documentElement.classList.contains('redact') ? 'text' : 'password'}" autocomplete="new-password" spellcheck="false" autocapitalize="off" value="${esc(W.pw)}" aria-label="Dashboard password" aria-invalid="${W.err.v && W.err.v.pw ? 'true' : 'false'}" aria-describedby="err-pw pwN" placeholder="${rerun() ? 'Leave blank to keep the current password' : 'At least 10 characters'}">
      <button type="button" class="btn2 ghost" data-act="pwshow" aria-pressed="${W.pwShow}">${W.pwShow ? 'Hide' : 'Show'}</button><button type="button" class="btn2 ghost" data-act="pwgen">Generate</button></div>
      ${vErr('pw')}<p class="note" id="pwN">${W.pwGen ? 'Write it down or save it in a password manager. It is not shown again after setup. ' : ''}If you forget it, run <code>lookout setup --reset</code> on the router.</p></div>` : ''}
</div></section>
  <section class="card2"><div class="th"><h2>Reachable from</h2></div><div class="lst">${segs.map(l => { const on = s.listen.includes(l.name), g = roleOf(l.name) === 'guest';
    return `<div class="lr"><input type="checkbox" class="cb" data-listen="${esc(l.name)}" id="ls-${esc(l.name)}" ${on ? 'checked' : ''}><label class="nm" for="ls-${esc(l.name)}"><b>${esc(ROLE_T[roleOf(l.name)] || l.name)}</b><small>${esc([l.name, l.subnet].filter(Boolean).join(' · '))}</small></label><span></span></div>`; }).join('')}</div>
    ${guestOn ? msg('warn', SI.slow, '<p>Anyone on the guest network could reach the sign-in page. The password still protects the dashboard.</p>') : ''}${vErr('listen')}
    <p class="note">The internet side is never offered here. To open the dashboard from outside, set up remote access later in Settings.</p></section>
  <section class="card2"><div class="th"><h2>What lookout keeps</h2></div><p class="stmt" id="stmt">${esc(retentionStmt())}</p>
    ${msg('', INFO, '<p><b>One password sees everything.</b> Everyone who has this password can see every device’s activity.</p>')}
    ${msg('', INFO, '<p>People who use this network should be told that it is monitored. <a class="lnk" href="https://github.com/TheRohit/lookout#privacy" target="_blank" rel="noopener noreferrer">What to tell them</a></p>')}</section>`;
}
function genPw() {
  const A = 'abcdefghjkmnpqrstuvwxyz23456789', b = new Uint8Array(16); crypto.getRandomValues(b);
  return [...b].map(x => A[x % A.length]).join('').replace(/(.{4})(?=.)/g, '$1-');
}

/* ---------- step 6: review and apply ---------- */
let planN = 0;
async function loadPlan() {
  W.plan = null; W.err.plan = null; const n = ++planN;
  if (!W.draft) return;
  const draft = { ...W.draft, server: { ...W.draft.server, password: W.pw || undefined } };
  try { const p = await call('plan', draft); if (n === planN) W.plan = p; } catch (e) { W.err.plan = e; }
  if (W.step === 'review') render();
}
function vReview() {
  if (W.run) return vApply();
  if (!ready()) return loadingCard('Review', 4);
  const d = W.draft, rt = R(), p = rt.profile || {};
  const wan = d.interfaces.filter(i => i.role === 'wan'), I = W.ifaces || { wan: [], wifi: [] };
  const wanT = isAP() ? 'None: this is an access point' : wan.length ? wan.map(w => { const x = I.wan.find(y => y.name === w.name); return `${w.label || w.name}${x ? (x.kind ? ` (${x.kind})` : '') : ' (added by you)'}${wan.length > 1 && w.primary ? ', main' : ''}`; }).join(', ') : 'Not chosen';
  const wifiN = d.wifi.filter(w => !w.ignore).length;
  const c = cand();
  const fOn = FEAT().filter(f => d.features[f.k] && avail(f.k)), fOff = FEAT().filter(f => !fOn.some(x => x.k === f.k) && (caps(f.k).ok || installable(f.k)));
  const na = FEAT().filter(f => !caps(f.k).ok && !installable(f.k));
  const routerT = `${p.confidence === 'exact' ? p.name : rt.model || 'Unknown router'} · ${{ exact: 'supported, tested', family: 'similar routers work', generic: 'generic mode', unsupported: 'not supported' }[p.confidence] || ''}`;
  const rows = [['Router', routerT, null], ['Internet', wanT, 'interfaces'], ['Networks', `${lanSegs().map(x => x.name).join(', ')}${I.wifi.length ? ` · ${plural(wifiN, 'Wi-Fi network')}` : ''}`, 'interfaces'],
    ['Storage', c ? `${c.label}, ${historyLabel(d.storage)}` : '', 'storage'], ['Features', `${fOn.length} on, ${fOff.length} off${fOn.length ? `: ${fOn.map(f => f.t.split(' ').map(w => /^[A-Z]{2,}/.test(w) ? w : w.toLowerCase()).join(' ')).join(', ')}` : ''}`, 'features'],
    ['Sign-in', `${d.server.auth === 'luci' ? 'Router admin login' : 'Dashboard password'} · ${d.server.listen.map(n => ROLE_T[(d.interfaces.find(i => i.name === n) || {}).role] || n).join(', ').toLowerCase()}`, 'privacy']];
  let plan;
  if (W.err.plan) plan = failMsg(W.err.plan, 'Could not prepare the list of changes.', 'replan');
  else if (!W.plan) plan = loadingCard('lookout will now', 3);
  else {
    const P = W.plan, now = P.actions.filter(a => a.id !== 'dns_restart'), dns = P.actions.find(a => a.id === 'dns_restart');
    plan = `${P.errors.length ? msg('err', SI.drop, `<p><b>Fix these before applying.</b></p>${P.errors.map(e => `<p>${esc(e.why)} ${e.step ? `<button class="lnk" data-go="${esc(e.step)}">Edit</button>` : ''}</p>`).join('')}`) : ''}
    <section class="card2"><div class="th"><h2>lookout will now</h2></div><ul class="bl">${now.map(a => `<li><span class="bdot" aria-hidden="true"></span><span>${esc(a.text)}${/^none$/i.test(a.impact) ? '' : `<small>${esc(a.impact.replace(/^./, x => x.toUpperCase()))}.</small>`}</span></li>`).join('')}</ul>
    <p class="note">Network, firewall and Wi-Fi services are never restarted.</p>
    <details class="cfg"><summary>Show the settings file</summary><pre>${esc(P.config_preview)}</pre></details></section>
    ${dns ? `<section class="card2"><div class="th"><h2>Needs your OK</h2></div><div class="ask"><p style="margin:0"><b>Turn on DNS query logging.</b> DNS stops for a few seconds while it restarts, so a page that is loading at that moment may fail once. Without it, DNS activity and “using now” stay empty.</p>
      <div class="opts" role="radiogroup" aria-label="When to turn on query logging">${[['now', 'Now'], ['04:00', 'Tonight at 4 AM'], ['never', 'Not now']].map(([v, t]) => `<label class="opt${W.dnsWhen === v ? ' on' : ''}"><input type="radio" class="rb" name="dnsw" value="${v}" ${W.dnsWhen === v ? 'checked' : ''}><span class="ot"><b>${t}</b></span></label>`).join('')}</div>
      ${W.dnsWhen === 'never' ? '<p class="note">The DNS card will say “Query logging is off” and offer the same choice later.</p>' : ''}</div></section>` : ''}`;
  }
  return `<div class="rvg"><div class="rvc"><section class="card2"><div class="th"><h2>Your settings</h2></div><div class="kv rv">${rows.map(([k, v, s]) => `<div><span class="k">${k}</span><span class="v">${esc(v)}</span>${s ? `<button class="btn2 ghost sm" data-go="${s}" aria-label="Edit ${k.toLowerCase()}">Edit</button>` : '<span class="nb"></span>'}</div>`).join('')}</div></section>
  ${na.length ? `<section class="card2"><div class="th"><h2>Not available here</h2></div><ul class="bl">${na.map(f => `<li>${SI.off}<span>${esc(f.t)}<small>${esc(caps(f.k).why || '')}</small></span></li>`).join('')}</ul></section>` : ''}</div>
  <div class="rvc">${plan}</div></div>`;
}
const RUNI = { ok: () => SI.ok, failed: () => SI.drop, running: () => SPIN, pending: () => '<span class="pend"></span>', skipped: () => SI.off, scheduled: () => SI.off };
function vApply() {
  const r = W.run;
  const failed = failedSteps(), nf = failed.length, them = nf > 1 ? 'them' : 'it';
  const fail = r.done && !r.ok && nf;
  const err = r.done && !r.ok && !nf;
  return `${fail ? msg('err', SI.drop, `<p><b>${nf > 1 ? `${nf} steps failed.` : 'One step failed.'}</b> The steps that worked stay done. Retry ${them}${canSkip(failed) ? `, or continue without ${them} and do ${them} later from Settings` : ''}.</p>`)
    : err ? msg('err', SI.drop, `<p><b>Apply could not run.</b> ${esc(r.error === 'invalid' ? 'Some settings are no longer valid.' : r.error || 'The job did not finish.')} Go back to Review to check your settings and apply again.</p>`) : ''}
  <section class="card2"><div class="th"><h2>${r.done ? (r.ok ? 'Applied' : 'Applied, with a problem') : 'Applying'}</h2></div><ul class="bl" aria-live="polite">${r.steps.map(s => `<li>${(RUNI[s.status] || RUNI.pending)()}<span>${esc(s.text)}${s.detail ? `<small${s.status === 'failed' ? ' class="err-t"' : ''}>${esc(s.detail)}</small>` : s.status === 'running' ? '<small>Working…</small>' : ''}</span></li>`).join('')}</ul></section>`;
}
async function apply() {
  if (!W.plan || !W.plan.valid) return;
  const consents = W.plan.actions.filter(a => a.consent && (a.id !== 'dns_restart' || W.dnsWhen !== 'never')).map(a => a.consent);
  const body = { draft: { ...W.draft, server: { ...W.draft.server, password: W.pw || undefined } }, consents, schedule: W.dnsWhen !== 'never' ? { dns_restart: W.dnsWhen } : {} };
  W.run = { done: false, steps: W.plan.actions.map(a => ({ text: a.text, status: 'pending' })) }; render();
  try { const j = await call('apply', body); W.job = j.job; save(); pollApply(); }
  catch (f) { W.run = null; render(); if (f.kind !== 'auth') toast(f.kind === 'network' ? 'The router did not answer. Nothing was changed.' : `Apply failed: ${f.body.errors ? f.body.errors[0].why : say(f)}`, 'bad'); }
}
// follow the apply job (call.js asks apply?job= until it is done, through lookout's restart)
async function pollApply(retry) {
  const lost = () => { W.run = null; W.job = null; save(); render(); toast('lookout restarted while applying. Press Apply again.', 'bad'); };
  try {
    if (retry) { W.run = await call('apply', { job: W.job, retry: true }); render(); }
    const r = await follow({ endpoint: 'setup', id: W.job }, j => { W.run = j; render(); });
    if (r.error && r.error !== 'invalid') return lost();   // the collector restarted and lost the job: back to Review to apply again
    if (r.ok) { W.applied = true; save(); detect(false); setTimeout(() => { go('firstdata'); pollFirst(); }, 700); }
  } catch (f) {
    if (f.kind === 'auth') return;
    if (f.kind === 'refused' && !retry) return lost();   // the router no longer knows the job
    W.run = { ...W.run, done: true, ok: false, error: say(f) }; render(); toast(say(f), 'bad');
  }
}

/* ---------- step 7: first data ---------- */
let firstN = 0;
async function pollFirst() {
  try { W.first = await call('firstdata'); } catch (e) { }
  if (W.step === 'firstdata') render();
  const f = W.first, all = f && ['wan', 'devices', 'wifi', 'dns', 'storage', 'history'].every(k => f[k].ok !== false || /query logging/.test(f[k].value || ''));
  if (!all && ++firstN < 120) setTimeout(pollFirst, 1500);
}
function vFirst() {
  const f = W.first, c = cand();
  const item = (t, x) => {
    if (!x) return `<div>${SPIN}<span><b>${esc(t)}</b></span></div>`;
    const wait = x.ok === false && !x.failed && !/query logging/.test(x.value || '');
    const ic = x.ok ? SI.ok : x.ok === null ? SI.off : x.failed || /query logging/.test(x.value || '') ? SI.slow : SPIN;
    return `<div>${ic}<span><b>${esc(t)}</b><small>${esc(x.value || '')}${wait ? '…' : ''}</small>${x.hint ? `<small>${esc(x.hint)} <a class="lnk" href="./">Open dashboard</a></small>` : ''}</span></div>`;
  };
  const PKG_T = { 'tcpdump-mini': 'Packet capture', 'block-mount': 'USB mounting', 'ca-bundle': 'Certificates', iw: 'Wi-Fi tools', ethtool: 'Speed counters' };
  const items = f ? [['Settings', { ok: true, value: 'Saved' }], ['Internet', f.wan], ['Devices', f.devices], ['Wi-Fi', f.wifi], ['DNS', f.dns], ['Storage', f.storage], ['History', f.history]]
    .concat((f.installs || []).map(x => [PKG_T[x.pkg] || x.pkg, x])) : [];
  const later = W.dnsWhen === '04:00' ? msg('', INFO, '<p>DNS query logging turns on tonight at 4 AM. DNS activity starts filling in after that.</p>') : W.dnsWhen === 'never' && W.draft && W.draft.features.dns ? msg('', INFO, '<p>DNS query logging is still off. Turn it on from the DNS card on the dashboard when it suits you.</p>') : '';
  return `<section class="card2"><div class="th"><h2>Checklist</h2>${f ? `<span class="note">${f.elapsed_s < 3 ? 'just started' : `${f.elapsed_s} s since apply`}</span>` : ''}</div>
  ${f ? `<div class="fdg" aria-live="polite">${items.map(([t, x]) => item(t, x)).join('')}</div>` : loadingCard('Checklist', 3)}</section>${later}
  ${c ? `<p class="note">History is kept on ${esc(where(c))} at <code>${esc(c.path)}</code>. Change anything later under Settings.</p>` : ''}`;
}

/* ---------- events ---------- */
document.addEventListener('click', e => {
  const t = e.target; if (!t.closest) return;
  if (t.closest('[data-exit]')) { try { sessionStorage.removeItem(SKEY); } catch (err) {} return; }
  const cp = t.closest('[data-copy]'); if (cp) return copyText(cp.dataset.copy);
  const g = t.closest('[data-go]'); if (g && !g.disabled) return go(g.dataset.go);
  const dt = t.closest('[data-det]'); if (dt) { const k = dt.dataset.det; W.ui.open[k] = !W.ui.open[k]; render(); return document.querySelector(`[data-det="${CSS.escape(k)}"]`)?.focus(); }
  const rn = t.closest('[data-ren]'); if (rn) { const k = rn.dataset.ren; W.ui.rename = W.ui.rename === k ? null : k; render(); return (W.ui.rename ? $(`ren-${k}`) : document.querySelector(`[data-ren="${CSS.escape(k)}"]`))?.focus(); }
  const dl = t.closest('[data-dl],[data-undl]');
  if (dl) { const id = dl.dataset.dl || dl.dataset.undl, on = !!dl.dataset.dl; setDownload(id, on); render(); live(on ? 'The map data will be downloaded when you apply.' : 'The map data will not be downloaded.');
    return document.querySelector(`[data-${on ? 'undl' : 'dl'}="${CSS.escape(id)}"]`)?.focus(); }
  const ins = t.closest('[data-inst],[data-uninst]');
  if (ins && !ins.disabled) { const pkg = ins.dataset.inst || ins.dataset.uninst, on = !!ins.dataset.inst; setInstall(pkg, on); render(); live(on ? `${pkg} will be installed when you apply.` : `${pkg} will not be installed.`);
    return document.querySelector(`[data-${on ? 'uninst' : 'inst'}="${CSS.escape(pkg)}"]`)?.focus(); }
  const um = t.closest('[data-unman]'); if (um) { W.draft.interfaces = W.draft.interfaces.filter(i => i.name !== um.dataset.unman); fixListen(); save(); return render(); }
  const a = t.closest('[data-act]'); if (!a) return;
  const k = a.dataset.act;
  if (k === 'next') return next();
  if (k === 'back') return back();
  if (k === 'redetect' || k === 'redetect-storage') { W.ui.open = {}; detect(true); if (k === 'redetect-storage') go('router'); return; }
  if (k === 'reifaces') return loadIfaces();
  if (k === 'restorage') return loadStorage();
  if (k === 'replan') return loadPlan();
  if (k === 'showall') { W.ui.all = !W.ui.all; return render(); }
  if (k === 'pwshow') { W.pwShow = !W.pwShow; render(); return document.querySelector('[data-act="pwshow"]')?.focus(); }
  if (k === 'pwgen') { W.pw = genPw(); W.pwShow = true; W.pwGen = true; W.err.v = {}; render(); return $('pw')?.select(); }
  if (k === 'backreview') { W.run = null; W.job = null; save(); loadPlan(); return render(true); }
  if (k === 'retry') { W.run = { ...W.run, done: false, steps: W.run.steps.map(s => s.status === 'failed' ? { ...s, status: 'running', detail: null } : s) }; render(); return pollApply(true); }
  if (k === 'skipfail') {   // the failed optional steps are left out and lookout restarts; settings, storage and the password cannot be
    W.run = { ...W.run, done: false }; render();
    return call('apply', { job: W.job, skip: true }).then(j => { W.run = j; render(); return pollApply(); }, e => { W.run = { ...W.run, done: true }; render();
      const t = e.code === 'required' ? 'That step is needed: settings, storage and the password cannot be left out. Retry it.' : say(e); if (t) toast(t, 'bad'); });
  }
});
document.addEventListener('change', e => {
  const t = e.target, d = W.draft; if (!d) return;
  if (t.name === 'st' || t.name === 'ret') requestedRetention = null;
  if (t.name === 'wanp') { const I = W.ifaces.wan;
    d.interfaces = d.interfaces.filter(i => !(i.role === 'wan' && i.origin !== 'manual'));
    I.forEach(w => { if (w.up || w.name === t.value) d.interfaces.unshift({ name: w.name, kind: 'logical', role: 'wan', primary: w.name === t.value, label: W.ui.labels[w.name] || null, origin: 'detected' }); });
    W.err.v = {};
  } else if (t.dataset.lan) { const n = t.dataset.lan, l = W.ifaces.lan.find(x => x.name === n);
    if (t.checked) d.interfaces.push({ name: n, kind: 'logical', role: l.role, origin: 'detected' }); else d.interfaces = d.interfaces.filter(i => i.name !== n); fixListen();
    W.err.v = {};
  } else if (t.dataset.role) { const i = d.interfaces.find(x => x.name === t.dataset.role); if (i) i.role = t.value; if (t.value === 'guest') d.server.listen = d.server.listen.filter(x => x !== i.name); else if (!d.server.listen.length) d.server.listen.push(i.name); }
  else if (t.dataset.wifi) { const w = d.wifi.find(x => x.name === t.dataset.wifi) || (d.wifi.push({ name: t.dataset.wifi, ignore: false }), d.wifi[d.wifi.length - 1]); w.ignore = !t.checked; }
  else if (t.dataset.useas) { if (!t.value) return; addManual(t.dataset.useas, t.value); }
  else if (t.name === 'st') {
    d.storage.data_dir = t.value; const c = cand(); d.storage.mode = c.kind;
    if (!c.persistent) d.storage.preset = 'short';
    else if (d.storage.preset === 'year' && (!usb(c) || !presetEstimate(c, 'year')?.ok)) d.storage.preset = d.tier === 'light' || !presetEstimate(c, 'standard')?.ok ? 'short' : 'standard';
    else if (d.storage.preset === 'short' && d.tier !== 'light') d.storage.preset = 'standard';
    W.err.v = {}; save(); render(); document.querySelector(`input[name="st"][value="${CSS.escape(t.value)}"]`)?.focus(); return estimate(); }
  else if (t.name === 'ret') { W.err.v = {}; d.storage.preset = t.value; if (t.value === 'year') d.storage.mode = cand().kind; save(); render(); document.querySelector(`input[name="ret"][value="${t.value}"]`)?.focus(); return estimate(); }
  else if (t.dataset.feat) { const k = t.dataset.feat; if (installable(k)) setInstall(caps(k).install.pkg, t.checked); else d.features[k] = t.checked; if (t.dataset.feat === 'dns' && !t.checked) d.features.per_device_domains = false; save(); render(); return document.querySelector(`[data-feat="${t.dataset.feat}"]`)?.focus(); }
  else if (t.name === 'auth') { d.server.auth = t.value; W.err.v = {}; save(); render(); return document.querySelector(`input[name="auth"][value="${t.value}"]`)?.focus(); }
  else if (t.dataset.listen) { const n = t.dataset.listen; d.server.listen = t.checked ? [...new Set(d.server.listen.concat(n))] : d.server.listen.filter(x => x !== n); W.err.v = {}; }
  else if (t.name === 'dnsw') { W.dnsWhen = t.value; save(); render(); return document.querySelector(`input[name="dnsw"][value="${CSS.escape(t.value)}"]`)?.focus(); }
  else return;
  save(); const id = t.id || null, sel = id ? null : t.dataset.useas ? null : t.name ? `input[name="${t.name}"][value="${CSS.escape(t.value)}"]` : null; render();
  (id ? $(id) : sel ? document.querySelector(sel) : null)?.focus();
});
document.addEventListener('input', e => {
  const t = e.target;
  if (t.id === 'pw') { W.pw = t.value; W.pwGen = false; if (W.err.v && W.err.v.pw) { W.err.v.pw = null; t.setAttribute('aria-invalid', 'false'); const er = $('err-pw'); if (er) er.remove(); } }
  if (t.dataset.renin) { const i = W.draft.interfaces.find(x => x.name === t.dataset.renin); if (i) { i.label = t.value.trim().slice(0, 24) || null; W.ui.labels[i.name] = i.label; save(); } }
  if (t.id === 'addN' && W.ui.addErr) { W.ui.addErr = ''; $('addE').textContent = ''; }
});
document.addEventListener('keydown', e => { if (e.key === 'Enter' && e.target.dataset && e.target.dataset.renin) { e.preventDefault(); W.ui.rename = null; render(); } });
document.addEventListener('submit', e => {
  if (e.target.id !== 'addF') return; e.preventDefault();
  const n = $('addN').value.trim(), r = $('addR').value;
  if (!n) { W.ui.addErr = 'Type the name of a network device, like eth2.'; }
  else if (!/^[A-Za-z0-9._@-]{1,15}$/.test(n)) W.ui.addErr = 'Device names are up to 15 letters, digits, dots, dashes or underscores.';
  else if (W.draft.interfaces.some(i => i.name === n)) W.ui.addErr = `${n} is already in the list.`;
  else if (W.nd && !W.nd.devs.some(d => d.name === n)) W.ui.addErr = `There is no device called ${n} on this router right now.`;
  else { addManual(n, r); $('addN') && ($('addN').value = ''); return; }
  render(); $('addN').value = n; $('addN').focus();
});
function addManual(name, role) {
  const d = W.draft; d.interfaces.push({ name, kind: 'device', role, primary: role === 'wan' && !d.interfaces.some(i => i.role === 'wan'), origin: 'manual' }); fixListen();
  W.ui.addErr = ''; save(); render(); toast(`${name} added as ${(ROLE_T[role] || role).toLowerCase()}`);
}

setTheme(root.dataset.theme, false); redaction.set(root.classList.contains('redact'));
boot();
})();
