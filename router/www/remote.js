/* lookout Settings → Remote access (plan 17): set up Tailscale or a Cloudflare Tunnel from the
   dashboard. Every change goes through /api/remote/* (lib/lookout/remote/api.lua), which hands it
   to root through the command spool; long work runs as a job whose steps this page follows.
   Copy rule: sentences name things as people know them (Tailscale, Cloudflare Tunnel); service,
   package and file names appear only inside "Technical details", in mono. */
(() => {
const L = window.LK; if (!L) return;
const { $, esc, arr, obj, si, ago, toast } = window.LOOKOUT_KIT, { call, follow, say } = window.LOOKOUT_CALL;
const GUIDE = 'https://github.com/TheRohit/lookout/blob/main/docs/remote-access.md';
const NAME = { tailscale: 'Tailscale', cloudflare: 'Cloudflare Tunnel' };
const R = { st: null, at: 0, err: '', busy: false, job: {}, last: {}, open: {}, chk: {}, plan: {}, opt: { tailscale: { dashboard: true, ssh: false, routes: false, expose: 'serve' }, cloudflare: { hostname: '' } },
  consent: { tailscale: {}, cloudflare: {} }, logs: {}, msg: {}, sig: '', seen: {} };
const DIS = (() => { try { return JSON.parse(localStorage.getItem('lookout_rdis') || '[]'); } catch (e) { return []; } })();   // dismissed job outcomes
const mb = b => b >= 1048576 ? `${Math.round(b / 1048576)} MB` : `${Math.max(1, Math.round((b || 0) / 1024))} KB`;
/* ---------- API: /api/remote/<name> (call.js; what an error code means is call.js's table) ---------- */
const open = () => !!$('v-remote') && $('v-remote').classList.contains('on');
// follow a job until it is done (call.js asks job?id=); only while this page is showing
const following = {}, gone = new Set();   // gone: jobs the router no longer knows, never followed again
function followJob(k, id, verb) {
  if (following[id] || gone.has(id)) return; following[id] = true;
  R.job[k] = { id, kind: k, verb, steps: [] };
  follow({ endpoint: 'remote', id }, j => { if (!j.queued && R.job[k] && R.job[k].id === id) { R.job[k] = j; paint(); } }, { live: open })
    .then(j => { R.last[k] = j; if ((j.verb || verb) === 'check') { R.chk[k] = j.result; refreshPlan(k); } },
      f => { if (f.kind === 'refused') gone.add(id); const t = say(f); if (t) R.msg[k] = t; })
    .finally(() => { delete following[id]; if (R.job[k] && R.job[k].id === id) delete R.job[k]; R.at = 0; load(true); paint(true); });
}
async function load(force) {
  if (R.busy || (!force && Date.now() - R.at < 3000)) return;
  R.busy = true;
  try { R.st = await call('remote', 'status'); R.err = ''; }
  catch (f) { if (f.kind !== 'auth') R.err = say(f); }
  R.busy = false; R.at = Date.now();
  for (const k of ['tailscale', 'cloudflare']) {
    const s = obj(R.st && R.st[k]);
    if (s.job && (!R.job[k] || R.job[k].id !== s.job)) followJob(k, s.job);
    // how the last action ended survives a reload, until dismissed
    if (s.last && !s.last.ok && !R.job[k] && (!R.last[k] || R.last[k].id !== s.last.id) && !DIS.includes(s.last.id) && R.seen[k] !== s.last.id) { R.last[k] = s.last; R.seen[k] = s.last.id; }
  }
  paint(); summary();
}
// the status, while the page is open: every 1.5 s while a job runs, else every 4 s
let timer = null;
function tick() {
  clearTimeout(timer);
  if (!open() || document.hidden) { timer = null; return; }
  const live = Object.keys(R.job).length > 0;
  load(live).finally(() => { paint(); if (open() && !document.hidden) timer = setTimeout(tick, live ? 1500 : 4000); });
}
document.addEventListener('visibilitychange', () => { if (!document.hidden && open()) tick(); else clearTimeout(timer); });
async function start(k, name, body) {
  R.msg[k] = '';
  try {
    const r = await call('remote', name, { kind: k, ...body });
    if (r.job) { delete R.last[k]; followJob(k, r.job); }
    R.open[k] = null; R.at = 0; tick(); return r;
  } catch (f) { const t = say(f); if (t) { R.msg[k] = t; paint(true); } }
}
async function check(k, refresh) {
  R.chk[k] = null; R.msg[k] = ''; paint(true);
  try {
    const r = await call('remote', 'check', null, { kind: k, refresh: refresh ? 1 : null });
    if (r.job) followJob(k, r.job, 'check'); else { R.chk[k] = r; refreshPlan(k); }
  } catch (f) { const t = say(f); if (t) R.msg[k] = t; }
  paint(true);
}
let planT = null;
function refreshPlan(k) {
  clearTimeout(planT);
  planT = setTimeout(async () => {
    try { R.plan[k] = await call('remote', 'plan', { kind: k, options: R.opt.tailscale, hostname: R.opt.cloudflare.hostname }); }
    catch (f) { const t = say(f); if (t) R.msg[k] = t; }
    paint(true);
  }, 120);
}
async function logs(k) {
  R.logs[k] = { lines: null };
  try { R.logs[k] = await call('remote', 'logs', null, { kind: k }); } catch (f) { R.logs[k] = { err: say(f) }; }
  paint(true);
}

/* ---------- pieces ---------- */
const pill = (k, t) => `<span class="rpill">${si(k, 14)}<span>${esc(t)}</span></span>`;
const btn = (t, act, k, cls = '', extra = '') => `<button class="btn2 ${cls}" data-ract="${act}" data-rk="${k}"${extra}>${t}</button>`;
const row = (k, v) => `<div><span class="k">${k}</span><span class="v">${v}</span></div>`;
const tech = (lines, label = 'Technical details') => { const l = lines.filter(Boolean); return l.length ? `<details class="rtech"><summary>${label}</summary><div class="mono">${l.map(x => `<div>${esc(x)}</div>`).join('')}</div></details>` : ''; };
const note = (lv, title, body, actions = '') => `<div class="inset xr${actions ? ' act' : ''} rnote lv-${lv}" role="${lv === 'err' ? 'alert' : 'status'}">${si(lv === 'err' ? 'drop' : lv === 'warn' ? 'slow' : lv === 'ok' ? 'ok' : 'off', 18)}<div><b>${title}</b>${body ? `<small>${body}</small>` : ''}</div>${actions ? `<span class="rbb">${actions}</span>` : ''}</div>`;
const STEPI = { ok: 'ok', failed: 'drop' };
function steps(j) {
  return `<ol class="rsteps">${arr(j.steps).map(s => `<li class="s-${esc(s.status || 'pending')}">${s.status === 'running' ? '<i class="spin" aria-hidden="true"></i>' : STEPI[s.status] ? si(STEPI[s.status], 16) : '<i class="dot" aria-hidden="true"></i>'}
    <div><b>${esc(s.text)}${s.status === 'skipped' && !s.detail ? ' <span class="dim">· skipped</span>' : ''}</b>${s.detail ? `<small>${esc(s.detail)}</small>` : ''}</div></li>`).join('')}</ol>`
    + tech(arr(j.steps).filter(s => s.tech).map(s => `${s.text}: ${s.tech}`));
}

// the person's part of a running job: sign in, approve, turn on HTTPS
function jobAsk(k, j) {
  if (k !== 'tailscale') return '';
  if (j.auth_url) return `<div class="rask"><a class="btn2" href="${esc(j.auth_url)}" target="_blank" rel="noopener">Sign in to Tailscale</a>
    <p class="note">Setup continues here once you've signed in.</p>
    <details class="rkey"${R.keyOpen ? ' open' : ''}><summary>Use an auth key instead</summary>
      <form class="rform" data-rform="authkey"><label class="rlab" for="rKey">Auth key</label><div class="rline"><input class="xin" id="rKey" type="password" autocomplete="off" autocapitalize="off" spellcheck="false" placeholder="tskey-auth-…" aria-describedby="rKeyH"><button class="btn2" type="submit">Use key</button></div>
      <small class="note" id="rKeyH">Create one under Settings → Keys in the Tailscale admin console. lookout uses it once and doesn't keep it.</small></form></details></div>`;
  if (j.needs === 'approval') return note('warn', 'Approve this ' + L.box() + ' in the Tailscale admin console', 'Your tailnet asks an admin to approve new devices. Setup continues once it is approved.', `<a class="btn2 ghost" href="https://login.tailscale.com/admin/machines" target="_blank" rel="noopener">Open admin console</a>`);
  if (j.needs === 'serve_enable' && j.needs_url) return note('warn', 'Turn on HTTPS for your tailnet', 'Sharing the dashboard needs HTTPS certificates. Setup continues once they are on.', `<a class="btn2 ghost" href="${esc(j.needs_url)}" target="_blank" rel="noopener">Turn on HTTPS</a>`);
  return '';
}

/* ---------- setup forms ---------- */
const TS_OPT = [
  ['dashboard', 'Open this dashboard from your tailnet', 'Only devices signed in to your tailnet can reach it.'],
  ['ssh', 'Allow SSH to this router from your tailnet', 'Uses the SSH server the router already has.'],
  ['routes', 'Make your home network reachable from your tailnet', 'Lets your devices reach printers, cameras and other devices at home. You approve it in the Tailscale admin console.'],
];
function setupForm(k) {
  const chk = R.chk[k], p = R.plan[k], need = arr(p && p.consents), C = R.consent[k];
  const live = R.job[k] && !R.job[k].done;
  let h = '';
  if (k === 'tailscale') {
    h += `<fieldset class="ropts"><legend class="sr">Choose what Tailscale does</legend>${TS_OPT.map(([id, t, d]) => `<label class="ropt"><span><b>${L.boxed(t)}</b><small>${L.boxed(d)}</small></span><span class="sw"><input type="checkbox" role="switch" data-ropt="${id}"${R.opt.tailscale[id] ? ' checked' : ''}><i aria-hidden="true"></i></span></label>`).join('')}</fieldset>`;
    if (R.opt.tailscale.expose === 'bind') h += note('off', "The dashboard will use the " + L.box() + "'s Tailscale address", 'Sharing over HTTPS didn\'t work on this ' + L.box() + ', so the dashboard listens on its Tailscale address instead, behind a firewall zone.');
  } else {
    h += `<form class="rform" data-rform="cf" novalidate>
      <label class="rlab" for="rHost">Public hostname</label><input class="xin" id="rHost" type="text" inputmode="url" autocomplete="off" autocapitalize="off" spellcheck="false" placeholder="home.example.com" value="${esc(R.opt.cloudflare.hostname)}" aria-describedby="rHostH">
      <small class="note" id="rHostH">The address you added to this tunnel under Public hostnames, pointing to http://localhost:${esc(obj(R.st).port || 8080)}.</small>
      <label class="rlab" for="rTok">Tunnel token</label><input class="xin mono" id="rTok" type="password" autocomplete="off" autocapitalize="off" spellcheck="false" placeholder="eyJ…" aria-describedby="rTokH">
      <small class="note" id="rTokH">From the tunnel's install command in the Cloudflare dashboard. It's saved on the ${L.box()}, readable only by its administrator, and never shown again.${obj(obj(R.st).cloudflare).token_set ? ' Leave it empty to keep the saved token.' : ''}</small>
      <a class="rlink" href="${GUIDE}#cloudflare-tunnel" target="_blank" rel="noopener">How to create a tunnel and an Access application</a></form>`;
  }
  if (live && R.job[k].verb === 'check') h += `<div class="rwait"><i class="spin" aria-hidden="true"></i><span>Checking this ${L.box()}…</span></div>`;
  else if (!chk) h += '';
  else if (!chk.ok && !(chk.installed && !chk.why)) h += note('err', `${NAME[k]} can't be set up on this ${L.box()}`, esc(chk.why_text || ''), btn('Check again', 'recheck', k, 'ghost'));
  else if (p) {
    h += `<div class="rplan"><h3>What lookout will do</h3><ul>${arr(p.actions).map(a => `<li>${a.consent ? `<label class="ck"><input type="checkbox" data-rcon="${esc(a.consent)}"${C[a.consent] ? ' checked' : ''}><span class="sr">I agree: </span></label>` : '<i class="dot" aria-hidden="true"></i>'}
      <div><b>${esc(a.text)}</b><small>${esc(a.impact || '')}</small></div></li>`).join('')}</ul>
      ${need.length ? `<p class="note">Tick each change marked with a box to agree to it.</p>` : ''}${tech(arr(p.actions).map(a => a.tech && `${a.text}: ${a.tech}`))}</div>`;
    if (chk.ram_warn) h += note('warn', 'This ' + L.box() + ' has little memory', `${NAME[k]} needs about ${Math.round((chk.ram_kb || 0) / 1024)} MB while it runs. Other features may slow down.`);
  }
  const ready = chk && p && (chk.ok || chk.installed) && need.every(c => C[c]);
  const go = chk && chk.installed ? 'Connect' : 'Install and connect';
  h += `<div class="rbar">${btn(go, 'apply', k, '', ready ? '' : ' disabled')}${btn('Cancel', 'cancel', k, 'ghost')}</div>`;
  return h;
}

function removeForm(k) {
  const what = k === 'tailscale' ? 'lookout signs this ' + L.box() + ' out of Tailscale, turns it off, and removes the firewall zone and settings it added.'
    : 'lookout stops the tunnel and deletes the saved token and its settings. The tunnel itself stays in your Cloudflare account.';
  return `<div class="rconfirm"><b>Remove ${NAME[k]} from this ${L.box()}?</b><p class="note">${what}</p>
    <label class="rck"><input type="checkbox" id="rUn-${k}"><span>Also uninstall ${NAME[k]} to free its storage</span></label>
    <div class="rbar">${btn(`Remove ${NAME[k]}`, 'remove', k, 'danger')}${btn('Cancel', 'cancel', k, 'ghost')}</div></div>`;
}

/* ---------- cards ---------- */
const TSL = { absent: ['off', 'Not set up'], outside: ['off', 'Set up outside lookout'], missing: ['slow', 'Removed'], stopped: ['off', 'Off'], needs_login: ['slow', 'Needs sign-in'],
  needs_approval: ['slow', 'Waiting for approval'], starting: ['slow', 'Starting'], running: ['ok', 'Connected'], error: ['drop', 'Not running'], working: ['slow', 'Working…'] };
function cfLabel(c) {
  if (c.state === 'running') return c.verify === 'exposed' ? ['drop', 'Public'] : c.verified ? ['ok', 'Protected'] : ['slow', 'Not verified'];
  return { absent: ['off', 'Not set up'], outside: ['off', 'Set up outside lookout'], missing: ['slow', 'Removed'], paused_public: ['drop', 'Stopped, was public'], stopped: ['off', 'Off'],
    error: ['drop', 'Not running'], connecting: ['slow', 'Connecting'], working: ['slow', 'Working…'] }[c.state] || ['off', c.state || 'Unknown'];
}
// the services' marks (Simple Icons, CC0), always shipped with this page; drawn like the app tiles elsewhere
const MARK = {
  tailscale: { bg: '#242424', p: 'M24 12a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm-9 9a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm0-9a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm6-6a3 3 0 1 1 0-6 3 3 0 0 1 0 6zm0-.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zM3 24a3 3 0 1 1 0-6 3 3 0 0 1 0 6zm0-.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zm18 .5a3 3 0 1 1 0-6 3 3 0 0 1 0 6zm0-.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zM6 12a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm9-9a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm-3 2.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zM6 3a3 3 0 1 1-6 0 3 3 0 0 1 6 0zM3 5.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5z' },
  cloudflare: { bg: '#F38020', p: 'M16.5088 16.8447c.1475-.5068.0908-.9707-.1553-1.3154-.2246-.3164-.6045-.499-1.0615-.5205l-8.6592-.1123a.1559.1559 0 0 1-.1333-.0713c-.0283-.042-.0351-.0986-.021-.1553.0278-.084.1123-.1484.2036-.1562l8.7359-.1123c1.0351-.0489 2.1601-.8868 2.5537-1.9136l.499-1.3013c.0215-.0561.0293-.1128.0147-.168-.5625-2.5463-2.835-4.4453-5.5499-4.4453-2.5039 0-4.6284 1.6177-5.3876 3.8614-.4927-.3658-1.1187-.5625-1.794-.499-1.2026.119-2.1665 1.083-2.2861 2.2856-.0283.31-.0069.6128.0635.894C1.5683 13.171 0 14.7754 0 16.752c0 .1748.0142.3515.0352.5273.0141.083.0844.1475.1689.1475h15.9814c.0909 0 .1758-.0645.2032-.1553l.12-.4268zm2.7568-5.5634c-.0771 0-.1611 0-.2383.0112-.0566 0-.1054.0415-.127.0976l-.3378 1.1744c-.1475.5068-.0918.9707.1543 1.3164.2256.3164.6055.498 1.0625.5195l1.8437.1133c.0557 0 .1055.0263.1329.0703.0283.043.0351.1074.0214.1562-.0283.084-.1132.1485-.204.1553l-1.921.1123c-1.041.0488-2.1582.8867-2.5527 1.914l-.1406.3585c-.0283.0713.0215.1416.0986.1416h6.5977c.0771 0 .1474-.0489.169-.126.1122-.4082.1757-.837.1757-1.2803 0-2.6025-2.125-4.727-4.7344-4.727' },
};
const mark = (k, s, cls) => `<span class="atile bd ${cls}" style="background:${MARK[k].bg}" aria-hidden="true"><svg class="brand" viewBox="0 0 24 24" width="${s}" height="${s}" style="fill:#fff"><path d="${MARK[k].p}"/></svg></span>`;
const LEAD = {
  tailscale: 'Reach this dashboard and router from your own devices, anywhere. Nothing is opened to the internet.',
  cloudflare: 'Publish this dashboard at your own web address, behind a Cloudflare Access sign-in.',
};

function card(k) {
  const st = obj(R.st), s = obj(st[k]), vendor = st.firmware === 'vendor';
  const j = R.job[k], last = R.last[k], open = R.open[k];
  // owned but absent right after an install failed: it never got installed, so nothing was removed
  const neverIn = s.state === 'missing' && last && !last.ok && last.verb === 'apply' && last.error === 'install';
  const [lk, lt] = neverIn ? ['off', 'Not installed'] : k === 'tailscale' ? (TSL[s.state] || ['off', s.state || '']) : cfLabel(s);
  let b = `<p class="sub rlead">${L.boxed(LEAD[k])}</p>`;
  const msg = R.msg[k] ? note('err', esc(R.msg[k]), '') : '';
  const rss = s.rss_bytes ? mb(s.rss_bytes) : '';
  // a job in progress (setup, connect, check …)
  if (j && j.verb !== 'check') {
    b += jobAsk(k, j) + steps(j);
    return wrap(k, ['slow', 'Working…'], b + msg);
  }
  if (open === 'setup') return wrap(k, [lk, lt], b + msg + setupForm(k));
  if (open === 'remove') return wrap(k, [lk, lt], b + msg + removeForm(k));
  // the outcome of the last job, when it failed (or needs a choice)
  if (last && !last.ok) {
    const fb = k === 'tailscale' && last.needs === 'bind_fallback';
    b += note(fb ? 'warn' : 'err', fb ? "The dashboard couldn't be shared over HTTPS" : `${last.verb === 'apply' ? 'Setup' : 'That'} didn't finish`,
      fb ? "Tailscale is connected. You can open the dashboard at the " + L.box() + "'s Tailscale address instead; that needs a firewall zone." : esc((arr(last.steps).find(x => x.status === 'failed') || {}).detail || ''),
      (fb ? btn('Use the Tailscale address', 'bind', k) : '') + btn('Dismiss', 'dismiss', k, 'ghost'));
    b += `<details class="rtech"><summary>Steps</summary>${steps(last)}</details>`;
  } else if (last && last.ok && last.verb !== 'check' && Date.now() / 1000 - (last.t1 || 0) < 60) {
    b += note('ok', last.verb === 'remove' ? `${NAME[k]} was removed` : last.verb === 'disconnect' ? `${NAME[k]} is off` : last.verb === 'verify' ? 'Checked' : 'Done', '');
  }
  const S = s.state;
  if (vendor && (S === 'absent' || !s.installed)) {
    b += note('off', "This firmware can't add packages", 'lookout can only show remote access that was set up on the ' + L.box() + ' another way.');
    return wrap(k, [lk, lt], b + msg);
  }
  if (S === 'absent') { b += `<div class="rbar">${btn(`Set up ${NAME[k]}`, 'setup', k)}</div>`; return wrap(k, [lk, lt], b + msg); }
  if (S === 'outside') {
    b += note('off', 'Set up outside lookout', `lookout found ${NAME[k]} on this ${L.box()} but didn't set it up, so it only shows its status here. Change it where it was set up.`);
    b += `<div class="kv">${k === 'tailscale'
      ? row('State', s.running ? esc((TSL[{ Running: 'running', NeedsLogin: 'needs_login', NeedsMachineAuth: 'needs_approval', Stopped: 'stopped' }[s.backend]] || ['', s.running ? 'Running' : 'Not running'])[1]) : 'Not running') + (s.dns_name ? row('Name', `<span class="sen">${esc(s.dns_name)}</span>`) : '') + (s.ip4 ? row('Address', `<span class="sen">${esc(s.ip4)}</span>`) : '')
      : row('State', s.running ? (s.connections != null ? `Running, ${s.connections} connection${s.connections === 1 ? '' : 's'} to Cloudflare` : 'Running') : 'Not running')}${rss ? row('Memory', rss) : ''}</div>`;
    if (k === 'cloudflare' && !vendor) b += `<details class="rtech rchk"><summary>Check whether Cloudflare Access protects it</summary><form class="rform" data-rform="cfcheck"><label class="rlab" for="rHost2">Public hostname</label><div class="rline"><input class="xin" id="rHost2" type="text" inputmode="url" autocomplete="off" autocapitalize="off" spellcheck="false" placeholder="home.example.com"><button class="btn2" type="submit">Check</button></div></form>${last && last.verb === 'verify' && last.result ? `<p class="note">${esc((arr(last.steps).find(x => x.id === 'verify') || {}).detail || '')}</p>` : ''}</details>`;
    b += tech([k === 'tailscale' ? 'service: tailscaled' : 'service: cloudflared', s.version && `version ${s.version}`]);
    return wrap(k, [lk, lt], b + msg);
  }
  if (neverIn) {
    b += `<div class="rbar">${btn('Try again', 'setup', k)}${btn('Remove settings', 'askremove', k, 'ghost')}</div>`;
    return wrap(k, [lk, lt], b + msg);
  }
  if (S === 'missing') {
    b += note('warn', `${NAME[k]} is no longer installed`, 'Firmware upgrades remove added packages. Your settings are still here, so reinstalling takes a minute.', btn('Reinstall', 'setup', k));
    b += `<div class="rbar">${btn('Remove settings', 'askremove', k, 'ghost')}</div>`;
    return wrap(k, [lk, lt], b + msg);
  }
  // lookout's own install
  if (k === 'cloudflare' && S === 'paused_public')
    b += note('err', 'lookout stopped the tunnel', `Anyone on the internet could reach your dashboard's sign-in page at <span class="sen">${esc(s.hostname || '')}</span>. Add a Cloudflare Access application for it, then check again.`,
      btn('Check again', 'verify', k) + btn('Run anyway', 'anyway', k, 'ghost'));
  else if (k === 'cloudflare' && s.verify === 'exposed' && s.allow_public)
    b += note('err', 'Your dashboard is public', `Anyone on the internet can reach its sign-in page. The tunnel runs because you chose Run anyway. Add a Cloudflare Access application, then check again.`, btn('Check again', 'verify', k, 'ghost'));
  else if (k === 'cloudflare' && S === 'running' && !s.verified)
    b += note('warn', s.verify === 'unreachable' ? `Couldn't reach ${esc(s.hostname || 'the hostname')} from the internet` : 'Cloudflare Access isn\'t confirmed yet',
      s.verify === 'unreachable' ? 'Check its public hostname route in the Cloudflare dashboard, then check again.' : 'Check again after you add the Access application.', btn('Check again', 'verify', k, 'ghost'));
  if (k === 'tailscale' && S === 'needs_login') b += note('warn', 'Tailscale needs you to sign in again', '', btn('Sign in', 'connect', k));
  if (S === 'error') b += note('err', `${NAME[k]} isn't running`, 'It may have stopped after an error. Turn it on again, or open the log below.', btn('Turn on', 'connect', k));
  if (S === 'stopped') b += note('off', `${NAME[k]} is off`, k === 'tailscale' ? "Your tailnet can't reach this " + L.box() + " until you turn it on." : 'The dashboard is not reachable at your address until you turn it on.', btn('Turn on', 'connect', k));
  if (k === 'tailscale') {
    const rt = arr(s.routes);
    b += `<div class="kv">${s.url ? row('Dashboard', `<a class="sen" href="${esc(s.url)}" target="_blank" rel="noopener">${esc(s.url.replace(/^https?:\/\//, '').replace(/\/$/, ''))}</a>`) : ''}
      ${s.ip4 ? row('Tailscale address', `<span class="sen">${esc(s.ip4)}</span>`) : ''}
      ${row('SSH from your tailnet', s.ssh ? 'On' : 'Off')}
      ${row('Home network', !rt.length ? 'Not shared' : rt.every(x => x.approved) ? `Shared (<span class="sen">${esc(rt.map(x => x.cidr).join(', '))}</span>)` : `${si('slow', 14)}<span>Waiting for approval</span>`)}
      ${rss ? row('Memory', rss) : ''}</div>`;
    if (rt.length && !rt.every(x => x.approved)) b += `<p class="note">Approve the route under Machines in the <a class="rlink" href="https://login.tailscale.com/admin/machines" target="_blank" rel="noopener">Tailscale admin console</a> so your devices can reach your home network.</p>`;
  } else {
    const ver = s.verified ? `Protected${s.verified_at ? `, checked ${ago(s.verified_at)}` : ''}` : s.verify === 'exposed' ? 'Not protected' : s.verify === 'unreachable' ? 'Not reachable yet' : 'Not checked yet';
    b += `<div class="kv">${s.hostname ? row('Address', S === 'running' ? `<a class="sen" href="https://${esc(s.hostname)}/" target="_blank" rel="noopener">${esc(s.hostname)}</a>` : `<span class="sen">${esc(s.hostname)}</span>`) : ''}
      ${row('Cloudflare Access', s.verified ? `${si('ok', 14)}<span>${esc(ver)}</span>` : `<span class="dimv">${esc(ver)}</span>`)}
      ${S === 'running' || S === 'connecting' ? row('Connections to Cloudflare', String(s.connections || 0)) : ''}
      ${rss ? row('Memory', rss) : ''}</div>`;
  }
  b += `<div class="rbar">${S === 'running' || S === 'connecting' || S === 'needs_approval' || S === 'needs_login' ? btn('Turn off', 'disconnect', k, 'ghost') : ''}
    ${k === 'cloudflare' && S === 'running' && s.verified ? btn('Check again', 'verify', k, 'ghost') : ''}
    ${k === 'tailscale' ? btn('Change options', 'setup', k, 'ghost') : btn('Change hostname or token', 'setup', k, 'ghost')}
    ${btn('Remove…', 'askremove', k, 'ghost danger')}</div>`;
  const lg = R.logs[k];
  b += `<details class="rtech rlog" data-rlog="${k}"${lg ? ' open' : ''}><summary>Log</summary>${!lg ? '' : lg.err ? `<p class="note">${esc(lg.err)}</p>` : !lg.lines ? '<p class="note">Loading…</p>' : lg.pending ? '<p class="note">The ' + L.box() + ' is collecting the log. Open this again in a moment.</p>' : !lg.lines.length ? '<p class="note">Nothing logged yet.</p>' : `<pre class="mono">${esc(lg.lines.join('\n'))}</pre><p class="note">Sign-in links, keys, tokens and email addresses are hidden.</p>`}</details>`;
  b += k === 'tailscale'
    ? tech(['service: tailscaled (/etc/init.d/tailscale)', s.version && `version ${s.version}`, s.fw_zone && 'firewall zone: lookout_ts (tailscale0)', s.expose === 'bind' ? 'dashboard: listens on the Tailscale address' : 'dashboard: tailscale serve → 127.0.0.1', 'DNS: --accept-dns=false'])
    : tech([`service: lookout-tunnel (cloudflared${s.version ? ' ' + s.version : ''})`, s.source && `installed from: ${s.source === 'static' ? "Cloudflare's official build (checksum verified)" : 'the package feed'}`, `memory limit: ${s.mem_limit_mb || 32} MB (GOMEMLIMIT)`, 'token: /etc/lookout/cloudflared.token (mode 600)']);
  return wrap(k, [lk, lt], b + msg);
}
// the state pill only when there is a state to report: a service that is not set up says so with its Set up button
const wrap = (k, l, body) => `<section class="card2 rcard" id="rc-${k}" aria-labelledby="rh-${k}"><div class="th">${mark(k, 18, 'rico')}<h2 id="rh-${k}">${NAME[k]}</h2>${l[1] === 'Not set up' ? '' : `<div class="r">${pill(l[0], l[1])}</div>`}</div>${body}</section>`;

/* ---------- page ---------- */
function paint(force) {
  const body = $('remoteBody'); if (!body || !$('v-remote').classList.contains('on')) return;
  const sig = JSON.stringify([R.st, R.job, R.last, R.open, R.chk, R.plan, R.opt, R.consent, R.logs, R.msg, R.err]);
  if (!force && sig === R.sig) return; R.sig = sig;
  if (!R.st) { body.innerHTML = R.err ? `<div class="wait"><div class="xbig">Remote access didn't load</div><div class="sub">${esc(R.err)}</div></div>` : '<div class="wait"><div class="sub">Loading…</div></div>'; return; }
  // keep focus and typed text across a repaint
  const a = document.activeElement, fid = a && body.contains(a) && a.id, keepv = {};
  const s0 = fid ? a.selectionStart : null, s1 = fid ? a.selectionEnd : null;
  ['rHost', 'rHost2', 'rKey', 'rTok'].forEach(i => { if ($(i)) keepv[i] = $(i).value; });
  const fsel = !fid && a && body.contains(a) && a.dataset && (a.dataset.ract ? `[data-ract="${a.dataset.ract}"][data-rk="${a.dataset.rk}"]` : a.dataset.ropt ? `[data-ropt="${a.dataset.ropt}"]` : a.dataset.rcon ? `[data-rcon="${a.dataset.rcon}"]` : null);
  body.innerHTML = `<div class="rcols">${card('tailscale')}${card('cloudflare')}</div>
    <p class="note rfoot">Both keep your dashboard password in front. lookout never opens a port on your internet connection. <a class="rlink" href="${GUIDE}" target="_blank" rel="noopener">Read the remote access guide</a></p>`;
  Object.keys(keepv).forEach(i => { if ($(i)) $(i).value = keepv[i]; });
  if (fid && $(fid)) { $(fid).focus({ preventScroll: true }); try { if (s0 != null) $(fid).setSelectionRange(s0, s1 != null ? s1 : s0); } catch (e) {} }
  else if (fsel) body.querySelector(fsel)?.focus();
}
// app.js calls this on every refresh while the page is open; the page keeps its own pace
function draw() { paint(); if (!timer) { timer = -1; load(true).then(tick); } }

/* ---------- Settings card: a summary and the way in ---------- */
function summary() {
  const el = $('sRemote'); if (!el) return;
  if (!R.st) { if (R.err) el.innerHTML = row('Remote access', `<span class="dimv">${esc(R.err)}</span>`); return; }
  const t = obj(R.st.tailscale), c = obj(R.st.cloudflare);
  const tl = TSL[t.state] || ['off', ''], cl = cfLabel(c);
  el.innerHTML = row(`${mark('tailscale', 11, 'mini')}Tailscale`, `${si(tl[0], 14)}<span>${esc(tl[1])}</span>`) + row(`${mark('cloudflare', 11, 'mini')}Cloudflare Tunnel`, `${si(cl[0], 14)}<span>${esc(cl[1])}</span>`);
}
function loadSummary() { if (Date.now() - R.at > 30000) load(true); else summary(); }

/* ---------- events ---------- */
document.addEventListener('click', async e => {
  const t = e.target; if (!t.closest) return;
  const b = t.closest('#remoteBody [data-ract]'); if (!b || b.disabled) return;
  const k = b.dataset.rk, a = b.dataset.ract;
  if (a === 'setup') {
    R.open[k] = 'setup'; R.consent[k] = {}; delete R.last[k];
    const s = obj(R.st[k]);
    if (k === 'tailscale' && s.managed) Object.assign(R.opt.tailscale, { ssh: !!s.ssh, routes: arr(s.routes).length > 0, expose: s.expose || 'serve' });
    if (k === 'cloudflare' && s.hostname) R.opt.cloudflare.hostname = s.hostname;
    return check(k);
  }
  if (a === 'recheck') return check(k, true);
  if (a === 'cancel') { R.open[k] = null; R.msg[k] = ''; return paint(true); }
  if (a === 'dismiss') { if (R.last[k]) { DIS.push(R.last[k].id); try { localStorage.setItem('lookout_rdis', JSON.stringify(DIS.slice(-20))); } catch (err) {} } delete R.last[k]; return paint(true); }
  if (a === 'askremove') { R.open[k] = 'remove'; paint(true); return document.querySelector(`#rc-${k} [data-ract="remove"]`)?.focus(); }
  if (a === 'remove') return start(k, 'remove', { uninstall: !!($(`rUn-${k}`) && $(`rUn-${k}`).checked) });
  if (a === 'bind') { R.opt.tailscale.expose = 'bind'; R.opt.tailscale.dashboard = true; delete R.last[k]; R.open[k] = 'setup'; R.consent[k] = {}; return check(k); }
  if (a === 'apply') {
    const consents = Object.keys(R.consent[k]).filter(c => R.consent[k][c]);
    if (k === 'tailscale') return start(k, 'apply', { options: R.opt.tailscale, consents });
    const host = ($('rHost') ? $('rHost').value : R.opt.cloudflare.hostname).trim().toLowerCase(), tok = $('rTok') ? $('rTok').value.trim() : '';
    R.opt.cloudflare.hostname = host;
    const r = await start(k, 'apply', { hostname: host, consents, ...(tok ? { token: tok } : {}) });
    if (r && $('rTok')) $('rTok').value = '';   // the token leaves the page once it is sent
    return;
  }
  if (a === 'anyway') {
    const h = obj(R.st.cloudflare).hostname || 'your hostname';
    const ok = await (L.ask ? L.ask({ title: 'Run the tunnel without Cloudflare Access?', body: `Anyone on the internet will be able to reach your dashboard's sign-in page at ${h}. Only your dashboard password will protect it.`, ok: 'Run without Access', danger: true }) : Promise.resolve(confirm('Run the tunnel without Cloudflare Access?')));
    if (ok) start(k, 'run_anyway', {});
    return;
  }
  if (['verify', 'connect', 'disconnect'].includes(a)) return start(k, a, {});
});
document.addEventListener('change', e => {
  const t = e.target; if (!t.closest || !t.closest('#remoteBody')) return;
  if (t.dataset.ropt) { R.opt.tailscale[t.dataset.ropt] = t.checked; R.consent.tailscale = {}; refreshPlan('tailscale'); return; }
  if (t.dataset.rcon) { const k = t.closest('.rcard').id.slice(3); R.consent[k][t.dataset.rcon] = t.checked; return paint(true); }
});
document.addEventListener('input', e => {
  if (e.target.id === 'rHost') { R.opt.cloudflare.hostname = e.target.value.trim().toLowerCase(); clearTimeout(R.ht); R.ht = setTimeout(() => refreshPlan('cloudflare'), 400); }
});
document.addEventListener('toggle', e => {
  const d = e.target; if (!d.dataset || !d.dataset.rlog) return;
  if (d.open && !R.logs[d.dataset.rlog]) logs(d.dataset.rlog);
  if (!d.open) { delete R.logs[d.dataset.rlog]; }
  if (d.classList.contains('rkey')) R.keyOpen = d.open;
}, true);
document.addEventListener('submit', async e => {
  const f = e.target; if (!f.dataset || !f.dataset.rform) return;
  e.preventDefault();
  if (f.dataset.rform === 'authkey') {
    const key = $('rKey').value.trim(), j = R.job.tailscale;
    if (!/^tskey-[\w-]+$/.test(key)) { R.msg.tailscale = say(new window.LOOKOUT_CALL.Failure('refused', 'authkey')); return paint(true); }
    try { await call('remote', 'authkey', { kind: 'tailscale', job: j && j.id, authkey: key }); $('rKey').value = ''; toast('Signing in with your auth key'); }
    catch (f) { const t = say(f); if (t) { R.msg.tailscale = t; paint(true); } }
  }
  if (f.dataset.rform === 'cfcheck') { const h = $('rHost2').value.trim().toLowerCase(); if (h) start('cloudflare', 'verify', { hostname: h }); }
  if (f.dataset.rform === 'cf') $('rTok') && $('rTok').focus();
});

window.LK_REMOTE = { draw, summary: loadSummary, data: () => R.st };
})();
