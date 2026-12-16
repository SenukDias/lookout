/* lookout Settings → Cloud sync (plan 17.7). Lists the upload destinations ("sinks"), edits one at a
   time, and shows exactly what it would send: per table, the columns that go and the tables the
   privacy level keeps on the router, with sample rows from this router, plus a volume estimate.
   The router does the work (api ops sync, sync_test, sync_preview, sync_estimate, sync_apply,
   sync_remove, sync_client; lib/lookout/sync/admin.lua). Secrets are typed here and sent once; the router never
   sends them back. A destination is shown by its label ("Turso", "Home webhook"); its id is the
   config section name and appears under Technical details. Levels, in docs/cloud-sync.md:
     totals   router figures, whole-home day totals, router events with addresses masked
     devices  + device names, addresses and traffic, device events
     full     + every site each device looked up, connections and server locations */
(() => {
const L = window.LK; if (!L) return;
const { $, esc, arr, obj, si, ago, toast } = window.LOOKOUT_KIT, { call, say } = window.LOOKOUT_CALL;
const Y = { v: null, at: 0, err: '', sel: null, d: null, tok: '', prev: null, est: null, pk: '', test: null, busy: '', msg: null, made: null, rm: false, consent: false, enableConsent: false, install: '', clientError: '', sig: '' };

// [type, kind shown in lists, default label, what it is]
const TYPES = [['libsql', 'Database', 'Database', 'Save a copy of your history in a database.'],
  ['webhook', 'Webhook', 'Webhook', 'Sends signed JSON to an HTTPS address you run.'],
  ['metrics', 'Prometheus', 'Prometheus metrics', 'Your Prometheus server reads the router\'s figures. Whole-home totals only.']];
const TY = t => TYPES.find(x => x[0] === t) || TYPES[0];
const LEVELS = [['totals', 'Totals only', 'Router load, internet speed, outages and daily totals. No device names, addresses or sites.'],
  ['devices', 'Per device', 'Adds device names, addresses, traffic and events. No sites.'],
  ['full', 'Per device and sites', 'Also includes site lookups, connections and server locations for each device.']];
const LVL = k => (LEVELS.find(x => x[0] === k) || [k, k])[1];
const EVERY = [[300, 'Every 5 minutes'], [900, 'Every 15 minutes'], [3600, 'Every hour'], [21600, 'Every 6 hours']];
const tname = t => t === 'router' ? L.Box() : TNAME[t] || t;
const TNAME = { router: 'Router', events: 'Events', days: 'Daily totals', devices: 'Devices', traffic: 'Traffic per device', dns: 'Sites looked up', flows: 'Connections' };
const mins = s => { const m = Math.max(1, Math.round(s / 60)); return m < 90 ? `${m} min` : `${Math.round(m / 60)} h`; };
const host = u => { try { return new URL(String(u).replace(/^(?:libsql|turso):/i, 'https:')).hostname; } catch (e) { return ''; } };
const mbd = x => x == null ? '' : x < 0.1 ? '&lt;0.1 MB/day' : `${x < 10 ? x.toFixed(1) : Math.round(x)} MB/day`;
const sinks = () => arr(obj(Y.v).sinks);
const cur = () => sinks().find(s => s.id === Y.sel) || null;
// scheme, host and port: a saved token or secret is only ever sent to the address it was saved for
const org = u => { const m = /^(\w+):\/\/([\w.-]+)(?::(\d+))?/.exec(u || ''); if (!m) return '';
  const sch = ['libsql', 'turso'].includes(m[1].toLowerCase()) ? 'https' : m[1].toLowerCase(); return `${sch}://${m[2].toLowerCase()}:${m[3] || (sch === 'https' ? 443 : 80)}`; };
const moved = () => { const s = cur(); return !!s && s.type !== 'metrics' && Y.d.type !== 'metrics' && org(Y.d.url) !== org(s.url); };
// the router asked for the secret again (secret_again): put the cursor in the box
const askTok = f => { if (f.code === 'secret_again') setTimeout(() => { if ($('yTok')) $('yTok').focus(); }); };
const name = s => (s && s.label) || TY(s && s.type)[2];
// why a request failed ('' after a sign-in prompt)
const errTxt = f => say(f, { url: 'Check the destination URL.', token: 'Check the token or shared secret for spaces or invalid characters.', op: 'This ' + L.box() + ' runs an older lookout without cloud sync. Update lookout first.' });
// an id for a new destination: from its label, unique, letters, digits and _ (a UCI section name)
const slug = lb => { let b = String(lb || '').toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_+|_+$/g, '').slice(0, 20) || 'sink', id = b, n = 2;
  while (sinks().some(s => s.id === id)) id = `${b}_${n++}`; return id; };
// why a destination is failing, from its last error ("<unix time> HTTP 503", "<unix time> <network error>")
function why(s) {
  const e = String(obj(s.status).err || '').replace(/^\d+\s*/, '').trim(), h = host(s.url) || 'the destination', c = +((/\b([1-5]\d\d)\b/.exec(e) || [])[1] || 0);
  if (/HTTPS client unavailable|No HTTPS client|is unavailable/.test(e)) return 'Check the HTTPS client under Advanced.';
  if (e === 'tls_verify') return `Couldn't verify the certificate for ${h}. Check the host name, ${L.box()} clock and CA certificates.`;
  if (/no token file/.test(e)) return 'The saved token is missing. Enter it again and save.';
  if (/refused \d+ times/.test(e)) return `${h} refused a batch 3 times (HTTP ${c}), so lookout dropped it.`;
  if (c === 401 || c === 403) return `${h} refused the ${s.type === 'webhook' ? 'shared secret' : 'token'} (HTTP ${c}).`;
  if (c === 404) return `${h} has nothing at that address (HTTP 404).`;
  if (c === 408 || c === 429) return `${h} asked lookout to slow down (HTTP ${c}).`;
  if (c >= 500) return `${h} had a server error (HTTP ${c}).`;
  if (c >= 400) return `${h} refused a batch (HTTP ${c}).`;
  return `Couldn't reach ${h}.`;
}
const retry = st => st.next_retry ? `Retrying in ${mins(st.next_retry - Date.now() / 1000)}.` : 'Retrying soon.';

/* ---------- data ---------- */
// Status reads can overlap a write. Only the newest read may update the page.
let loading, clientsAt = 0;
async function load(afterWrite = false) {
  if (loading && !afterWrite) return;
  const mode = Date.now() - clientsAt < 300000 ? Y.v?.clients?.mode : undefined;
  const request = loading = call('x', 'sync', undefined, { known_client: mode });
  try {
    const view = await request;
    if (loading !== request) return;
    // A removal in another tab must not redirect an in-flight edit to a different destination.
    if (Y.busy && !afterWrite && cur() && !arr(view.sinks).some(s => s.id === Y.sel)) return;
    if (view.clients) clientsAt = Date.now();
    Y.v = { ...Y.v, ...view }; Y.err = '';
    if (cur() && Y.d) Y.d.enabled = cur().enabled;
    if (Y.sel == null || (Y.sel !== '' && !cur())) pick(sinks().length ? sinks()[0].id : '');
  } catch (f) {
    if (loading === request && f.kind !== 'auth') Y.err = errTxt(f);
  } finally {
    if (loading === request) { loading = null; Y.at = Date.now(); paint(false); }
  }
}
function pick(id) {
  Y.sel = id; Y.tok = ''; Y.test = null; Y.msg = null; Y.made = null; Y.rm = false; Y.consent = false; Y.enableConsent = false;
  const s = cur();
  Y.d = s ? { id: s.id, label: name(s), type: s.type, url: s.url || '', level: s.level || 'totals', interval: s.interval || 3600, header: '', enabled: s.enabled !== false }
    : { id: '', label: '', type: 'libsql', url: '', level: 'totals', interval: 3600, header: '', enabled: true };
  more();
}
// preview and estimate follow the draft's type and level
let mt = 0;
function more() {
  const k = Y.d.type + '|' + Y.d.level + '|' + Y.d.id; if (k === Y.pk) return; Y.pk = k; Y.prev = null;
  clearTimeout(mt); mt = setTimeout(async () => {
    const sink = { id: Y.d.id || undefined, type: Y.d.type, level: Y.d.level };
    try { const [p, e] = await Promise.all([call('x', 'sync_preview', { sink }), call('x', 'sync_estimate', { sink })]); if (Y.pk === k) { Y.prev = p; Y.est = e; } }
    catch (f) { if (Y.pk === k && f.kind !== 'auth') { Y.prev = { error: errTxt(f) }; Y.est = null; } }
    paint(true);
  }, 120);
}
const draft = () => { const d = Object.assign({}, Y.d); d.label = (d.label || '').trim() || TY(d.type)[2]; if (!d.id) d.id = slug(d.label);
  if (!d.header) delete d.header; if (d.type === 'metrics') { delete d.url; d.level = 'totals'; } return d; };
async function test() {
  Y.busy = 'test'; Y.test = null; Y.msg = null; paint(true);
  try { Y.test = await call('x', 'sync_test', { sink: draft(), token: Y.tok || undefined }); }
  catch (f) { if (f.kind !== 'auth') { Y.test = { ok: false, detail: errTxt(f) }; askTok(f); } }
  Y.busy = ''; paint(true);
}
async function save(enabled) {
  if (Y.busy) return;
  const switching = typeof enabled === 'boolean', off = enabled === false;
  const d = off ? { id: Y.sel, enabled: false } : draft();
  if (!off && (enabled || Y.enableConsent)) d.enabled = true;
  Y.busy = switching ? (off ? 'disable' : 'enable') : 'save';
  Y.msg = null; Y.test = null; Y.rm = false; paint(true);
  try {
    const r = await call('x', 'sync_apply', { sink: d, token: off ? undefined : Y.tok || undefined,
      consents: !off && Y.consent === true ? ['sync_migrate'] : [] }, undefined, { long: true });
    if (r.need_consent) {
      Y.enableConsent = !Y.d.enabled && d.enabled;
      Y.consent = 'ask'; Y.msg = ['slow', r.detail];
    } else {
      if (!off) {
        Y.d = { ...d, header: '' }; Y.tok = ''; Y.made = r.token || null;
      }
      Y.d.enabled = d.enabled;
      if (cur()) cur().enabled = d.enabled;
      Y.consent = false; Y.enableConsent = false;
      if (!switching || r.token) Y.msg = ['ok', r.token ? 'Saved. Copy the token below now. It is shown only once.' : d.enabled ? 'Saved. Sending starts within a minute.' : 'Saved. It is off, so nothing is sent.'];
      toast(switching ? `${off ? 'Disabled' : 'Enabled'} ${name(cur())}` : `Saved ${d.label}`);
      Y.sel = d.id; await load(true);
    }
  } catch (f) {
    if (f.kind !== 'auth') { Y.msg = ['bad', errTxt(f)]; askTok(f); }
  }
  Y.busy = ''; paint(true);
  if (switching || Y.consent) $(Y.consent ? 'yCns' : 'yOn')?.focus({ preventScroll: !Y.consent });
}
async function remove() {
  if (!Y.rm) { Y.rm = true; return paint(true); }
  const n = name(cur()); Y.busy = 'rm'; paint(true);
  try { await call('x', 'sync_remove', { id: Y.sel, forget_queue: true }); toast(`Removed ${n}`); Y.sel = null; Y.v = null; await load(true); }
  catch (f) { if (f.kind !== 'auth') toast(`Couldn't remove ${n}. ${errTxt(f)}`, 'bad'); }
  Y.busy = ''; paint(true);
}

/* ---------- page ---------- */
function status(s) {
  const st = obj(s.status);
  if (s.type === 'metrics') return s.enabled ? ['ok', 'Ready to read'] : ['off', 'Off'];
  if (!s.enabled) return ['off', 'Off'];
  if (st.err && st.fails) return ['drop', retry(st).replace(/\.$/, '')];
  if (st.held) return ['slow', `${host(s.url) || 'It'} is taking batches slowly. Rows wait on the ${L.box()}.`];
  if (st.last_ok) return ['ok', `Last sent ${ago(st.last_ok)}`];
  return ['ok', 'Waiting for the first upload'];
}
const CLIENTS = { auto: 'Automatic', curl: 'curl', openssl: 'OpenSSL' };
async function setClient(client, install = false) {
  if (Y.busy) return;
  const c = Y.v.clients;
  Y.clientError = '';
  if (client !== 'auto' && !c[client] && !install) {
    Y.install = client; paint(true); $('yInstall')?.focus({ preventScroll: true }); return;
  }
  if (!install) Y.install = '';
  if (!install && c.mode === client) return paint(true);
  Y.busy = install ? 'install' : 'client'; Y.test = null; paint(true);
  try {
    const r = await call('x', 'sync_client', { client, install: install || undefined }, undefined, { long: install });
    loading = null; // Ignore any status reply that predates this change.
    clientsAt = Date.now(); Y.v.clients = r.clients; Y.install = '';
    toast(install ? `Installed and switched to ${CLIENTS[client]}` : 'HTTPS client saved');
  } catch (f) { if (f.kind !== 'auth') Y.clientError = errTxt(f); }
  Y.busy = ''; paint(true);
  $(Y.install ? 'yInstall' : 'yClient-' + client)?.focus({ preventScroll: true });
}
function advanced(V) {
  const c = V.clients;
  if (!c) return '';
  const missing = ['curl', 'openssl'].filter(k => !c[k]);
  const offer = V.can_install && Y.install && !c[Y.install] ? Y.install : '';
  const installing = Y.busy === 'install';
  const active = c.active ? `Using ${CLIENTS[c.active]}` : 'Unavailable';
  const note = offer ? `Install ${offer === 'openssl' ? 'openssl-util' : 'curl'} and use ${CLIENTS[offer]} for all HTTPS databases and webhooks on this ${L.box()}.`
    : missing.length && V.can_install ? `Select ${missing.map(k => CLIENTS[k]).join(' or ')} to install it on this ${L.box()}.`
    : missing.length ? `${missing.map(k => CLIENTS[k]).join(' and ')} unavailable. This firmware doesn’t support package installation.`
    : 'Automatic prefers curl and uses OpenSSL if curl is unavailable.';
  return `<section class="card2 a-client" aria-labelledby="yAdvanced">
    <div class="th"><h2 id="yAdvanced">Advanced</h2></div>
    <div class="client-head"><b id="yClientLabel">HTTPS client</b><span role="status">${installing ? 'Installing…' : Y.busy === 'client' ? 'Saving…' : active}</span></div>
    <div class="seg2 clients" role="group" aria-labelledby="yClientLabel" aria-describedby="yHelp">
      ${Object.entries(CLIENTS).map(([k, t]) => `<button id="yClient-${k}" data-client="${k}" aria-pressed="${(offer || c.mode) === k}"${Y.busy || (k !== 'auto' && !c[k] && !V.can_install) ? ' disabled' : ''}>${t}</button>`).join('')}
    </div>
    <p class="note" id="yHelp">${note}${offer ? '' : ' Changes apply immediately to all databases and webhooks.'}</p>
    ${Y.clientError ? `<p class="red2" role="alert">${esc(Y.clientError)}</p>` : ''}
    ${offer ? `<button class="btn2 ghost" id="yInstall"${Y.busy ? ' disabled' : ''}>${installing ? 'Installing' : 'Install and use'} ${CLIENTS[offer]}${installing ? '…' : ''}</button>` : ''}
  </section>`;
}
function listCard() {
  const S = sinks(), V = obj(Y.v), on = S.filter(s => s.enabled).length;
  const rows = S.map(s => { const [k, t] = status(s), st = obj(s.status), q = st.queued_rows || 0, h = host(s.url);
    return `<button class="sk${s.id === Y.sel ? ' on' : ''}" data-sk="${esc(s.id)}" aria-pressed="${s.id === Y.sel}">
      ${sinkTile(s.type, h || (s.id === 'turso' ? 'turso.io' : ''))}
      <span class="sn"><b>${esc(name(s))}</b><small>${esc(h || TY(s.type)[1])} · ${esc(LVL(s.level))}</small></span>
      <span class="ss" title="${esc(k === 'drop' ? why(s) : LVL(s.level))}">${si(k, 12)}<span>${esc(t)}${q ? ` · ${q.toLocaleString()} queued` : ''}${st.dropped ? ` · ${st.dropped.toLocaleString()} dropped` : ''}</span></span></button>`; }).join('');
  const hs = V.history_source, src = S.find(s => s.type === 'libsql' && s.enabled);
  const im = L.D() && L.D().ap ? 'Insights' : 'Insights and the map';
  const hist = hs === 'off' ? 'Reading history from the cloud is off.'
    : hs === 'worker' ? 'Older history is available through the hosted dashboard.'
    : src ? `${im} can read older history from ${esc(name(src))}.`
    : `To keep up to a year on USB, open <a class="blue" href="setup.html#step=storage">Storage and history</a>.`;
  return `<aside class="y-side"><section class="card2 a-list">
    <div class="th"><h2>Destinations</h2><span class="note">${S.length ? `${on} of ${S.length} on` : 'None yet'}</span></div>
    ${S.length ? `<div class="sks">${rows}</div>
    <button class="btn2 ghost add" data-sk="" aria-pressed="${Y.sel === ''}"><svg width="14" height="14" viewBox="0 0 16 16" aria-hidden="true"><path d="M8 2v12M2 8h12" stroke="currentColor" stroke-width="1.6"/></svg>Add destination</button>`
    : `<div class="nod"><b>Nothing leaves this ${L.box()}</b><span class="sub">Add a destination to back up history or share data with your own tools.</span></div>`}
    </section>
    ${advanced(V)}
    <div class="facts"><p>${hist}</p><p>Each destination can queue up to ${V.queue_mb || 4} MB. When full, the oldest rows are dropped first.</p></div></aside>`;
}
// real marks where the destination is a known product (Simple Icons 16.39.0, CC0); a plain line icon otherwise
const SMARK = {
  turso: { bg: '#4FF8D2', fg: '#0B1F1A', p: 'm23.31.803-.563-.42-1.11 1.189-.891-1.286-.512.235.704 1.798-.326.35L18.082 0l-.574.284 2.25 4.836-2.108.741h-.05l-1.143-1.359-1.144 1.36H8.687l-1.144-1.36-1.146 1.363H6.36l-2.12-.745L6.491.284 5.919 0l-2.53 2.668-.327-.349.705-1.798-.512-.236-.89 1.287L1.253.382.69.804 2.42 3.69l-.89.939.311 2.375 2.061.787L3.9 8.817H1.947v.444l.755 1.078 1.197.433v6.971l3.057 4.55L7.657 24l1.101-1.606L9.9 24l.999-1.606L12 24l1.102-1.606L14.1 24l1.141-1.606L16.343 24l.701-1.706 3.058-4.55v-6.972l1.196-.433.756-1.078v-.444h-1.952l.003-1.03 2.054-.784.311-2.375-.89-.939zm-8.93 18.718H8.033l.793-1.615.794 1.615.793-1.083.793 1.083.794-1.083.793 1.083.794-1.083.793 1.083.793-1.615.794 1.615zm3.886-7.39-3.3 1.084-.143 3.061-2.827.627-2.826-.627-.142-3.06-3.3-1.085v-1.635l4.266 1.21-.052 4.126h4.109l-.052-4.127 4.266-1.209z' },
  prometheus: { bg: '#E6522C', fg: '#fff', p: 'M12 0C5.373 0 0 5.372 0 12c0 6.627 5.373 12 12 12s12-5.373 12-12c0-6.628-5.373-12-12-12zm0 22.46c-1.885 0-3.414-1.26-3.414-2.814h6.828c0 1.553-1.528 2.813-3.414 2.813zm5.64-3.745H6.36v-2.046h11.28v2.046zm-.04-3.098H6.391c-.037-.043-.075-.086-.111-.13-1.155-1.401-1.427-2.133-1.69-2.879-.005-.025 1.4.287 2.395.511 0 0 .513.119 1.262.255-.72-.843-1.147-1.915-1.147-3.01 0-2.406 1.845-4.508 1.18-6.207.648.053 1.34 1.367 1.387 3.422.689-.951.977-2.69.977-3.755 0-1.103.727-2.385 1.454-2.429-.648 1.069.168 1.984.894 4.256.272.854.237 2.29.447 3.201.07-1.892.395-4.652 1.595-5.605-.529 1.2.079 2.702.494 3.424.671 1.164 1.078 2.047 1.078 3.716a4.642 4.642 0 01-1.11 2.996c.792-.149 1.34-.283 1.34-.283l2.573-.502s-.374 1.538-1.81 3.019z' },
};
const markOf = (t, h) => t === 'metrics' ? SMARK.prometheus : t === 'libsql' && /(^|\.)turso\.(io|tech)$/i.test(h || '') ? SMARK.turso : null;
const sinkTile = (t, h) => { const m = markOf(t, h);
  return m ? `<span class="sq bm" style="background:${m.bg}" aria-hidden="true"><svg viewBox="0 0 24 24" width="18" height="18" style="fill:${m.fg}"><path d="${m.p}"/></svg></span>` : `<span class="sq">${typeIcon(t)}</span>`; };
function typeIcon(t) {
  const p = t === 'webhook' ? '<path d="M9 7a3 3 0 1 1 3 3l-3 5M15 17h-6a3 3 0 1 1-1.5-2.6M15 17a3 3 0 1 0 2.6-1.5L14 10"/>'
    : t === 'metrics' ? '<path d="M4 19V9M9.3 19V5M14.6 19v-7M20 19V7"/>'
    : '<ellipse cx="12" cy="6" rx="7" ry="2.6"/><path d="M5 6v12c0 1.4 3.1 2.6 7 2.6s7-1.2 7-2.6V6M5 12c0 1.4 3.1 2.6 7 2.6s7-1.2 7-2.6"/>';
  return `<svg viewBox="0 0 24 24" width="16" height="16" aria-hidden="true" style="fill:none;stroke:currentColor;stroke-width:1.6;stroke-linecap:round;stroke-linejoin:round">${p}</svg>`;
}
function editCard() {
  const d = Y.d, s = cur(), isNew = !s, V = obj(Y.v), pd = !!V.per_device_domains, keepFull = s && s.level === 'full';
  const E = obj(obj(Y.est).levels), met = d.type === 'metrics', st = obj(s && s.status);
  const tok = met ? '' : `<label class="fl"><span>${d.type === 'webhook' ? 'Shared secret' : 'Token'}</span>
      <input class="xin" id="yTok" type="password" autocomplete="off" spellcheck="false" value="${esc(Y.tok)}" placeholder="${s && s.has_token ? (moved() ? 'Type it again for the new address.' : 'Saved. Type a new one to replace it.') : d.type === 'webhook' ? 'Signs every batch (HMAC-SHA256)' : 'The database\'s auth token'}"></label>`;
  // an access point sees no sites and no connections: the level that adds them is not offered
  const lv = LEVELS.filter(([k]) => !(L.D() && L.D().ap && k === 'full' && d.level !== 'full')).map(([k, t, x]) => { const off = met && k !== 'totals' || k === 'full' && !pd && !keepFull, on = (met ? 'totals' : d.level) === k;
    return `<label class="lvl${on ? ' on' : ''}${off ? ' off' : ''}"><input type="radio" name="yLv" id="yLv-${k}" value="${k}"${on ? ' checked' : ''}${off ? ' disabled' : ''}>
      <span class="lt"><b>${t}</b>${E[k] && !met ? `<span class="mb">${mbd(E[k].mb_day)}</span>` : ''}</span><small>${esc(L.boxed(x))}${k === 'full' && !pd && !keepFull ? ' Turn on per-device site lists in Settings to choose this.' : ''}</small></label>`; }).join('');
  const T = Y.test, M = Y.msg, est = obj(Y.est);
  const checked = Y.busy === 'enable' || (Y.busy !== 'disable' && d.enabled);
  const state = Y.busy === 'enable' ? 'Enabling…' : Y.busy === 'disable' ? 'Disabling…' : d.enabled ? 'Enabled' : 'Disabled';
  return `<div class="card2 a-edit">
    <div class="th"><h2>${isNew ? 'New destination' : esc(name(s))}</h2>${!isNew ? `<div class="r"><span id="yState" role="status">${state}</span><label class="sw"><input type="checkbox" id="yOn" role="switch"${Y.busy ? ' disabled' : ''} aria-label="Send to ${esc(name(s))}"${checked ? ' checked' : ''}><i aria-hidden="true"></i></label></div>` : ''}</div>
    ${M && M[0] === 'bad' ? `<p class="red2" role="alert">${esc(M[1])}</p>` : ''}
    ${isNew ? `<div class="seg2 ytype" role="group" aria-label="Kind of destination">${TYPES.map(([k, t]) => `<button data-ty="${k}" aria-pressed="${d.type === k}">${t}</button>`).join('')}</div>` : ''}
    <p class="sub">${esc(L.boxed(TY(d.type)[3]))}</p>
    ${s && st.err && st.fails ? `<div class="inset xr" role="status">${si('drop', 16)}<div><b>${esc(why(s))}</b><small class="q">${esc(retry(st))} ${st.fails === 1 ? 'This was the first failed try' : `${st.fails} tries have failed`}${st.last_ok ? `. Last success ${ago(st.last_ok)}` : ''}. lookout waits longer after each failure, up to an hour, and keeps the rows meanwhile.</small></div></div>` : ''}
    <div class="fls">
      <label class="fl"><span>Name</span><input class="xin" id="yLb" maxlength="40" autocomplete="off" value="${esc(d.label)}" placeholder="${esc(TY(d.type)[2])}"></label>
      ${met ? '' : `<label class="fl"><span>Upload schedule</span><select class="xin" id="yEv">${EVERY.map(([v, t]) => `<option value="${v}"${+d.interval === v ? ' selected' : ''}>${t}</option>`).join('')}</select></label>`}
      ${met ? '' : `<label class="fl"><span>${d.type === 'webhook' ? 'Webhook URL' : 'Database URL'}</span><input class="xin" id="yUrl" type="url" inputmode="url" autocomplete="off" spellcheck="false" value="${esc(d.url)}" placeholder="${d.type === 'webhook' ? 'https://example.com/lookout' : 'turso://your-db.turso.io'}"></label>`}
      ${tok}
      ${d.type === 'webhook' ? `<label class="fl"><span>Extra header <i>optional</i></span><input class="xin" id="yHdr" autocomplete="off" spellcheck="false" value="${esc(d.header)}" placeholder="${s && s.header_name && !moved() ? esc(s.header_name) + ': (saved)' : 'Authorization: Bearer abc123'}"></label>` : ''}

    </div>
    ${met ? '' : `<fieldset class="lvls"><legend>Data sharing${Y.est ? `<span class="note">${est.basis === 'measured' ? `Measured over the last ${est.hours} hours` : `Estimated for ${est.devices || 'your'} devices`}</span>` : ''}</legend>${lv}</fieldset>`}
    ${T ? `<div class="inset xr" role="status">${si(T.ok ? 'ok' : 'drop', 16)}<div><b>${met ? 'Scrape config' : T.ok ? 'Connected' : 'Couldn\'t connect'}</b><small class="q">${esc(T.detail || '')}</small>${T.scrape ? `<pre class="code">${esc(T.scrape)}</pre>` : ''}</div></div>` : ''}
    ${Y.made ? `<div class="inset xr" role="status">${si('ok', 16)}<div><b>Prometheus token</b><small class="q">Prometheus sends it as a bearer token. Copy it now: it is shown only once.</small><pre class="code">${esc(Y.made)}</pre></div></div>` : ''}
    ${M && M[0] !== 'bad' ? `<p class="note" role="alert">${esc(M[1])}</p>` : ''}
    ${Y.consent ? `<label class="cns"><input type="checkbox" id="yCns"${Y.consent === true ? ' checked' : ''}> I exported the database. Upgrade its tables.</label>` : ''}
    ${s ? `<details class="adv" id="yTech"><summary>Technical details</summary><div class="kv"><div><span class="k">Config id</span><span class="v"><code>${esc(s.id)}</code></span></div>${s.migrated_from ? `<div><span class="k">Moved from</span><span class="v"><code>${esc(s.migrated_from)}</code></span></div>` : ''}<div><span class="k">Stored in</span><span class="v"><code>${V.where === 'uci' ? '/etc/config/lookout' : 'lookout.conf'}</code></span></div></div></details>` : ''}
    <div class="acts end">
      <button class="btn2" id="ySave"${Y.busy ? ' disabled' : ''}>${Y.busy === 'save' ? 'Saving…' : Y.enableConsent ? 'Upgrade and enable' : isNew ? 'Add destination' : 'Save changes'}</button>
      <button class="btn2 ghost" id="yTest"${Y.busy ? ' disabled' : ''}>${Y.busy === 'test' ? 'Testing…' : met ? 'Show scrape config' : 'Test connection'}</button>
      ${!isNew ? `<button class="btn2 ghost dng" id="yRm"${Y.busy ? ' disabled' : ''}>${Y.rm ? `Remove ${esc(name(s))} and its waiting rows` : 'Remove'}</button>` : ''}
    </div></div>`;
}
function previewCard() {
  const P = Y.prev, met = Y.d && Y.d.type === 'metrics';
  if (met) return `<div class="card2 a-prev"><div class="th"><h2>What Prometheus can read</h2></div>
    <p class="sub">${L.Box()} processor, memory and load; connections; whether the internet is up, its speed and delay; devices online by connection type; each Wi-Fi radio's channel, power and devices; lookout's own memory and storage use; and how far behind each destination is. No figure names a device, an address, a Wi-Fi network or a site.</p></div>`;
  const head = `<div class="th"><h2>Data preview</h2><span class="note">Sample rows from this ${L.box()} · ${esc(LVL(Y.d.level))}</span></div>`;
  if (!P) return `<div class="card2 a-prev">${head}<div class="wait"><span class="sub">Loading…</span></div></div>`;
  if (P.error) return `<div class="card2 a-prev">${head}<p class="red2">${esc(P.error)}</p></div>`;
  const T = obj(P.tables), order = arr(P.order).filter(t => T[t]);
  const sent = order.filter(t => !/^not sent/i.test(obj(T[t]).note || '')), apd = L.D() && L.D().ap, gone = order.filter(t => !sent.includes(t) && !(apd && (t === 'dns' || t === 'flows')));   // an access point has neither to send
  const tbl = t => { const x = obj(T[t]), cols = arr(x.cols), rows = arr(x.rows).slice(0, 3);
    return `<details class="ptb" id="yTable-${esc(t)}"><summary><b>${esc(tname(t))}</b><span class="note">${esc(L.boxed(x.note || '') || `${cols.length} columns`)}</span></summary>
      ${rows.length ? '' : `<div class="cols">${cols.map(c => `<code>${esc(c)}</code>`).join('')}</div>`}
      ${rows.length ? `<div class="tw"><table><thead><tr>${cols.map(c => `<th>${esc(c)}</th>`).join('')}</tr></thead><tbody>${rows.map(r => `<tr>${arr(r).map(v => `<td>${esc(String(v).length > 60 ? String(v).slice(0, 57) + '…' : v)}</td>`).join('')}</tr>`).join('')}</tbody></table></div>`
        : `<small class="note">${P.collector ? 'No rows like this in the last minute.' : 'Sample rows appear after lookout has run for a minute.'}</small>`}</details>`; };
  return `<div class="card2 a-prev">${head}
    <div class="pts">${sent.map(tbl).join('')}</div>
    ${gone.length ? `<div class="gone"><span class="note">Stays on this ${L.box()}</span><span>${gone.map(t => esc(tname(t))).join(', ')}</span></div>` : ''}
    ${P.body_sample ? `<details class="ptb raw" id="yRaw"><summary><b>${Y.d.type === 'webhook' ? 'Request body' : 'Database batch'}</b><span class="note">As sent, shortened</span></summary><pre class="code">${esc(P.body_sample)}</pre></details>` : ''}
  </div>`;
}
function paint(force) {
  const body = $('syncBody'); if (!body || !$('v-sync').classList.contains('on')) return;
  if (!force && body.contains(document.activeElement) && document.activeElement.tagName === 'SELECT') return;
  if (!Y.v) { body.innerHTML = Y.err ? `<div class="wait"><div class="xbig">Cloud sync didn't load</div><div class="sub">${esc(Y.err)}</div></div>` : `<div class="wait"><div class="sub">Loading…</div></div>`; return; }
  const sig = JSON.stringify([Y.at, Y.sel, Y.d, Y.prev && Y.pk, Y.est && Y.pk, Y.test, Y.busy, Y.msg, Y.made, Y.rm, Y.consent]);
  if (!force && sig === Y.sig) return; Y.sig = sig;
  const ae = document.activeElement, fid = ae && ae.id && body.contains(ae) ? ae.id : null, sel = fid && ae.selectionStart;
  const open = [...body.querySelectorAll('details[open]')].map(el => el.id);
  body.innerHTML = listCard() + `<div class="y-main">${editCard()}${previewCard()}</div>`;
  if (['save', 'enable', 'disable', 'rm', 'test'].includes(Y.busy)) {
    for (const el of body.querySelectorAll('[data-sk], .a-edit input, .a-edit select, [data-ty]')) el.disabled = true;
  }
  if (Y.consent === 'ask') $('ySave').disabled = true;
  for (const id of open) if (id && $(id)) $(id).open = true;
  if (fid && $(fid)) { $(fid).focus({ preventScroll: true }); try { if (sel != null) $(fid).setSelectionRange(sel, sel); } catch (e) {} }
}

document.addEventListener('click', e => {
  const t = e.target; if (!t.closest || !t.closest('#v-sync')) return;
  if (t.closest('#yInstall')) return setClient(Y.install, true);
  const client = t.closest('[data-client]'); if (client) return setClient(client.dataset.client);
  const k = t.closest('[data-sk]'); if (k) { pick(k.dataset.sk); return paint(true); }
  const ty = t.closest('[data-ty]'); if (ty) { Y.consent = false; Y.enableConsent = false; Y.msg = null; Y.d.type = ty.dataset.ty; if (Y.d.type === 'metrics') Y.d.level = 'totals'; Y.test = null; more(); return paint(true); }
  if (t.closest('#yTest')) return test();
  if (t.closest('#ySave')) return save();
  if (t.closest('#yRm')) return remove();
});
document.addEventListener('input', e => {
  const t = e.target; if (!t.closest || !t.closest('#v-sync')) return;
  if (t.id === 'yTok') Y.tok = t.value;
  if (t.id === 'yUrl') {
    Y.d.url = t.value.trim();
    if (Y.consent) { Y.consent = false; Y.enableConsent = false; Y.msg = null; paint(true); }
  }
  if (t.id === 'yLb') Y.d.label = t.value;
  if (t.id === 'yHdr') Y.d.header = t.value;
});
document.addEventListener('change', e => {
  const t = e.target; if (!t.closest || !t.closest('#v-sync')) return;
  if (t.name === 'yLv') { Y.d.level = t.value; more(); paint(true); }
  if (t.id === 'yEv') Y.d.interval = +t.value;
  if (t.id === 'yOn') return save(t.checked);
  if (t.id === 'yCns') { Y.consent = t.checked ? true : 'ask'; $('ySave').disabled = !t.checked; }
});
const draw = () => { if (!Y.v || Date.now() - Y.at > 15000) load(); paint(false); };
window.LK_SYNC = { draw, load };
})();
