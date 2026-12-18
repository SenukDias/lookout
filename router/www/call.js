/* lookout call module: every request the pages make to the router. A plain script, loaded before the
   page's own scripts; no build step. window.LOOKOUT_CALL:
     call(endpoint, op[, body[, query[, { long }]]]) -> Promise<reply>; rejects with a Failure
                                            long: a queued job may take minutes (a package install)
     follow({ endpoint, id }[, onStep[, { live }]]) -> Promise<final job>, onStep(job) on every poll
     login(body)                            sign in to the dashboard (op=login sets an HttpOnly cookie)
     onAuth(fn)                             what to show on 401 (the page's sign-in); called once per 401
     say(failure[, sentences]) -> string    the one table of what a failure means, in a sentence
   endpoint: 'x' (api/x?op=<op>, the dashboard), 'remote' (api/remote/<op>), 'setup' (api/setup/<op>),
   'lt' (/lt/<op>, the hosted history Worker). body: POST it as JSON (every POST carries
   X-Lookout: 1, which a form on another site cannot send). query: extra URL parameters.
   A Failure is an Error with kind 'auth' (signed out; the sign-in is already showing), 'network' (no
   answer), 'refused' (the router answered with an error: code, status, detail, body) or 'timeout'.

   The server's three ways of saying "still running" stay behind this module:
   - api/x: a package install hands a change to lookout's collector; when it has no answer within a
     few seconds it replies 202 { queued }. call() asks op=result&id= until there is one.
   - api/remote: long work replies { job }; follow() asks job?id= until the job is done.
   - api/setup: apply replies { job }; follow() asks apply?job= until it is done.
   follow() keeps going through a dropped connection (lookout restarts at the end of setup) and
   stops with a Failure on 401, on a refusal (the job is gone), or after too many failed tries. A job
   the router does not know yet (404 before it was ever seen) is still starting, for GONE_GRACE. */
(() => {
const G = typeof window !== 'undefined' ? window : globalThis;
const qs = q => new URLSearchParams(Object.entries(q || {}).filter(([, v]) => v != null)).toString();
const EP = {
  x: (op, q) => `api/x?${qs({ op, ...q })}`,
  remote: (op, q) => `api/remote/${op}${q ? '?' + qs(q) : ''}`,
  setup: (op, q) => `api/setup/${op}${q ? '?' + qs(q) : ''}`,
  lt: (op, q) => `/lt/${op}${q ? '?' + qs(q) : ''}`
};
// how a job is followed: its URL and how often to ask (ms)
const JOB = {
  remote: { url: id => EP.remote('job', { id }), every: () => C.REMOTE_EVERY },
  setup: { url: id => EP.setup('apply', { job: id }), every: () => C.SETUP_EVERY }
};
// timings (ms) and limits; tests shorten them
// GONE_GRACE: a job not found yet (404) is still starting for this long (ms) after follow() began,
// until it has been seen once (the collector may be busy with other requests before it starts it)
const C = { QUEUED_EVERY: 1500, QUEUED_TRIES: 40, REMOTE_EVERY: 1500, SETUP_EVERY: 500, RETRY_EVERY: 1500, RETRIES: 120, GONE_GRACE: 60000 };

class Failure extends Error {
  constructor(kind, code, status, body) {
    super(code || kind); this.kind = kind; this.code = code || kind; this.status = status || 0; this.body = body || {};
    this.detail = typeof this.body.detail === 'string' ? this.body.detail : '';
  }
}
let authFn = null, sessionFn = null;
const wait = ms => new Promise(r => setTimeout(r, ms));
const cleanRev = v => typeof v === 'string' ? v.replace(/^\s*W\//, '').replace(/^\s*"|"\s*$/g, '').trim() : '';

// one request: the reply's JSON, or a Failure. signIn: false for the sign-in itself.
async function once(url, body, opt = {}) {
  const init = { cache: 'no-store', credentials: 'same-origin', redirect: 'manual', ...(opt.init || {}) };
  if (body) Object.assign(init, { method: 'POST', headers: { ...(init.headers || {}), 'Content-Type': 'application/json', 'X-Lookout': '1' }, body: JSON.stringify(body) });
  let r;
  try { r = opt.prefetched ? await opt.prefetched : await G.fetch(url, init); } catch (e) { throw new Failure('network'); }
  const hdr = k => r.headers && typeof r.headers.get === 'function' ? r.headers.get(k) : null;
  const ct = (hdr('content-type') || '').toLowerCase();
  if (r.type === 'opaqueredirect' || (r.status >= 300 && r.status < 400) || (r.ok && ct.startsWith('text/html'))) {
    if (opt.signIn !== false && sessionFn) sessionFn();
    throw new Failure('session', 'session', r.status || 0);
  }
  const rev = cleanRev(hdr('etag'));
  if (rev && opt.onRev) opt.onRev(rev);
  if (opt.onMeta) opt.onMeta({ stale: hdr('x-lookout-stale') === '1', rev: rev || null, ev: hdr('x-lookout-ev') || null, push: hdr('x-lookout-push') === '1' });
  if (r.status === 204) return { status: 204, j: null };
  const j = await r.json().catch(() => ({}));
  // Aborting while the body is streaming must not turn a failed read into empty data.
  if (init.signal?.aborted) throw new Failure('network');
  if (r.status === 401 && opt.signIn !== false) { if (authFn) authFn(); throw new Failure('auth', 'auth', 401, j); }
  if (!r.ok) throw new Failure(r.status === 401 ? 'auth' : 'refused', (j && typeof j.error === 'string' && j.error) || String(r.status), r.status, j);
  return { status: r.status, j: j && typeof j === 'object' ? j : {} };
}

async function call(endpoint, op, body, query, o = {}) {
  const url = EP[endpoint]; if (!url) throw new Failure('refused', 'endpoint');
  const q = o.rev ? { ...(query || {}), rev: o.rev } : query;
  const opt = endpoint === 'lt' ? { signIn: false, init: { headers: { accept: 'application/json' }, redirect: 'error' } }
    : { onRev: o.onRev, onMeta: o.onMeta, prefetched: o.prefetched };
  if (o.signal) opt.init = { ...opt.init, signal: o.signal };
  let r = await once(url(op, q), body, opt);
  if (r.status === 204) return null;
  for (let n = 0; endpoint === 'x' && r.status === 202 && typeof r.j.queued === 'string'; n++) {
    if (n >= C.QUEUED_TRIES * (o.long ? 6 : 1)) throw new Failure('timeout', 'queued');
    await wait(C.QUEUED_EVERY);
    r = await once(EP.x('result', { id: r.j.queued }));
  }
  return r.j;
}

async function follow(job, onStep, o = {}) {
  const how = JOB[job && job.endpoint]; if (!how || !job.id) throw new Failure('refused', 'job');
  const t0 = Date.now(); let seen = false;
  for (let fails = 0; ;) {
    if (o.live && !o.live()) { await wait(how.every()); continue; }   // the page is not showing: ask again once it is
    let j;
    try { j = (await once(how.url(job.id))).j; fails = 0; }
    catch (f) {
      if (f.kind === 'refused' && f.status === 404 && !seen && Date.now() - t0 < C.GONE_GRACE) { await wait(how.every()); continue; }
      if (f.kind !== 'network') throw f;
      if (++fails > C.RETRIES) throw new Failure('timeout', 'job');
      await wait(C.RETRY_EVERY); continue;
    }
    seen = true;
    if (onStep) onStep(j);
    if (j.done) return j;
    await wait(how.every());
  }
}

const login = body => once(EP.x('login'), body, { signIn: false }).then(r => r.j);

/* what a failure means. Codes are the router's error strings; a refusal with prose in `detail`
   (Cloud sync explains its own refusals) says that. Pages may pass sentences of their own for codes
   that mean something special where they are. */
const SAY = {
  erase_days_incomplete: "Some daily files could not be read or updated. Device history may remain in them. Check history storage and try again.",
  erase_incomplete: "Some device history may remain. Check history storage and try again.",
  storage_read: "Could not read saved data. Check the storage drive and folder permissions.",
  device_icon: "Choose a different PNG, JPEG or WebP image.",
  icons_full: "Icon storage is full. Remove another device’s custom icon and try again.",
  storage_write: "Could not save changes. Check free space and folder permissions.",
  network: "The router isn't answering. Check that this device is on its network and try again.",
  timeout: "lookout didn't get to it. Check that lookout is running on the router (lookout status).",
  op: 'This router runs an older lookout that cannot do this. Update lookout first.',
  'collector not running': 'lookout is stopped on the router. Start it with lookout start.',
  'collector not reachable': 'lookout is stopped on the router. Start it with lookout start.',
  'too large': 'That is too long for the router to accept.',
  geo_failed: "The map data didn't download. Check that the router is online and try again.",
  adguard_install_failed: "AdGuard Home didn't install from the package feed. Check that the router is online and try again. Nothing else was changed.",
  adguard_no_answer: "AdGuard Home didn't start answering, so the router went back to the built-in list. Nothing else was changed.",
  adguard_api: "AdGuard Home couldn't be set up, so the router went back to the built-in list.",
  adguard_configured: "AdGuard Home was set up on this router before, outside lookout, so lookout left it alone.",
  adguard_flash: "There isn't enough free storage for AdGuard Home.",
  adguard_memory: "The router doesn't have enough free memory for AdGuard Home right now. Nothing was changed.",
  adguard_dns_no_answer: "The router's own DNS didn't come back, so AdGuard Home stays on. Try again in a minute.",
  adguard_not_managed: 'This AdGuard Home was set up outside lookout. Change it in its own page.',
  adguard_auth: "AdGuard Home refused lookout's sign-in.",
  adguard_refused: "AdGuard Home isn't answering.",
  adguard_random: "The router couldn't make a password for AdGuard Home, so nothing was changed.",
  adguard_installed: 'AdGuard Home is already on.',
  adguard_ram: 'AdGuard Home needs a router with at least 256 MB of memory.',
  adguard_firewall: "The router's firewall lets connections in from the internet, so AdGuard Home isn't offered.",
  adguard_dns_port: "Another DNS server already answers on this router, so AdGuard Home isn't offered.",
  adguard_port_3000: "Something on the router already uses port 3000, which AdGuard Home's page needs.",
  adguard_running: 'An AdGuard Home set up outside lookout already runs on this router.',
  dns_adguard_readonly: 'This AdGuard Home was set up outside lookout. Change its DNS servers on its own page.',
  dns_unsupported: "This router can't change its DNS provider from the dashboard.",
  dns_write: "The router couldn't save the DNS setting.",
  dns_refused: "AdGuard Home isn't answering.",
  dns_auth: "AdGuard Home refused lookout's sign-in.",
  geo_unpublished: 'The map data for this version has no published checksum yet, so it was not downloaded. Try again later.',
  // Settings → Cloud sync
  secret_again: 'The address changed. Enter the token or shared secret again; the saved one is only sent to the old address.',
  // Settings → Remote access
  outside: 'This was set up on the router outside lookout, so lookout leaves it as it is.',
  not_set_up: 'Set this up first.',
  busy: 'Something is already running for this. Wait for it to finish.',
  vendor_firmware: "This router's firmware can't add packages.",
  token: 'Paste the tunnel token from the Cloudflare dashboard. It starts with "eyJ".',
  hostname: 'Enter the public hostname you added to this tunnel, such as home.example.com.',
  authkey: 'Paste a Tailscale auth key. It starts with "tskey-".',
  job: 'That has already finished, or lookout restarted. Start again.',
  spool: "The router didn't take the request. Try again.",
  // the VPN page and the device page's VPN control
  vpn_gone: 'That VPN connection is no longer on this router.',
  vpn_not_ready: "That connection can't carry devices yet. Open the VPN page to finish setting it up.",
  vpn_full: "That's as many as this router takes: 4 VPN connections, and 64 devices on them.",
  vpn_unsupported: "This router can't send single devices through a VPN.",
  vpn_key: 'This connection needs a private key. Paste the whole file from your provider, or make a new key.',
  vpn_no_wg: "A key can only be made once WireGuard is installed. Add the connection from your provider's file instead.",
  marks_in_use: "Another tool on this router already decides which connection each device uses, in a way lookout can't share. Device routing stays with that tool.",
  // the hosted history (Insights and the map, older than 35 days)
  cloud_signin: 'Sign in again to see older days.',
  cloud_down: 'The cloud copy is not answering.',
  session: 'Your remote access session has expired. Reload the page to sign in again.'
};
function say(f, own) {
  if (!f) return '';
  if (!(f instanceof Failure)) return `That didn't work (${f.message || f}). Try again.`;
  if (f.kind === 'auth') return '';
  const k = f.kind === 'refused' ? f.code : f.kind;
  // our own sentences say "this router"; on an access point they say what it is (LK.boxed, app.js)
  const bx = t => t && G.LK && G.LK.boxed ? G.LK.boxed(t) : t;
  return (own && own[k]) || bx(SAY[k]) || f.detail || `That didn't work (${f.code}). Try again.`;
}

G.LOOKOUT_CALL = { call, follow, login, say, Failure, onAuth: fn => { authFn = fn; }, onSession: fn => { sessionFn = fn; }, config: C };
})();
