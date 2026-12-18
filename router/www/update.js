/* lookout updates: the header's "Update available", its release notes, Settings › Updates and the
   "lookout was updated" line on the banner. The router checks the download site every 6 hours
   (lib/lookout/update.lua); this page reads api/x?op=update and never asks the internet itself.
   LOOKOUT_MODEL.update() turns the answer and this browser's choices (lookout_ui: updSkip, the
   version skipped in the header; updSeen, the version last seen here) into what is shown.
   Release notes are remote text: every string is escaped; `code` and **bold** are the only markup kept.
   "Update now" (op=update_install) makes the router install that version itself
   (lib/lookout/update_install.lua). lookout restarts during it, so the page polls op=update every
   2 s through a lost connection (WATCH_LOST at most), follows the job's steps, and reloads once the
   router answers with the new version. */
(() => {
const L = window.LK; if (!L) return;
const { $, esc, ago, toast, copyText, ui, saveUI, si } = window.LOOKOUT_KIT, { call, say } = window.LOOKOUT_CALL, M = window.LOOKOUT_MODEL;
// state: 'loading' until the first answer, 'ok', or 'fail' (an older router without op=update: no card)
const U = { raw: null, at: 0, busy: null, again: false, checking: false, auto: null, mode: 'new', state: 'loading',
  confirm: false, watch: false, watching: false, lost: null, gaveUp: false, reloading: false };
// ms: a poll while an update runs (each gives up after WATCH_ASK); after WATCH_LOST without an
// answer the page says so and keeps asking every WATCH_SLOW
const WATCH_EVERY = 2000, WATCH_ASK = 10000, WATCH_LOST = 300000, WATCH_SLOW = 15000;
const vm = () => M.update(U.raw, ui());
const SI = k => window.LOOKOUT_KIT.SI[k];
const inline = s => esc(s).replace(/`([^`]+)`|\*\*([^*]+)\*\*/g, (_, c, b) => c !== undefined ? `<code>${c}</code>` : `<strong>${b}</strong>`);
const X = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6l12 12M18 6 6 18"/></svg>';

// one request at a time; a forced load while one runs asks again when it ends (the promise settles then)
function load(force) {
  if (U.busy) { if (force) U.again = true; return U.busy; }
  if (!force && Date.now() - U.at < 60000) return Promise.resolve();
  U.busy = (async () => {
    do {
      U.again = false;
      try { U.raw = await call('x', 'update'); U.state = 'ok'; }
      catch (f) { if (U.state === 'loading' && f.kind === 'refused') U.state = 'fail'; }   // (a network error: keep what is shown)
      U.at = Date.now();
    } while (U.again);
    U.busy = null;
    const v = vm(); if (v.seen) saveUI({ updSeen: v.seen });
    if (v.install.job && !v.install.job.done) watch();   // an update runs (started here before a reload, or elsewhere)
    paint();
  })();
  return U.busy;
}

/* ---------- the header button: only when a newer version is out and not skipped here ---------- */
function header(v) {
  const b = $('upd'); if (!b) return;
  b.hidden = !v.badge;
  if (v.badge) { b.setAttribute('aria-label', `Update available: lookout ${v.latest}`); b.dataset.tip = `lookout ${v.latest} is available`; }
}

/* ---------- the dialog: what changed (an update that is out, or the one just installed) ---------- */
function notesHtml(list, more, link, missing) {
  if (missing || !list.length) return `<p class="muted">The release notes couldn't be loaded. <a href="${esc(link)}" target="_blank" rel="noopener">Read them online ↗</a></p>`;
  return list.map(r => `<section class="updr"><h3>${esc(r.version)}${r.title ? `<span class="muted"> · ${inline(r.title)}</span>` : ''}</h3>`
    + (r.intro ? `<p>${inline(r.intro)}</p>` : '')
    + r.sections.map(s => (s.h ? `<h4>${inline(s.h)}</h4>` : '') + (s.p ? `<p>${inline(s.p)}</p>` : '') + (s.items.length ? `<ul>${s.items.map(i => `<li>${inline(i)}</li>`).join('')}</ul>` : '')).join('')
    + (r.more ? `<p class="small muted">And ${r.more === 1 ? 'one more change' : r.more + ' more changes'}.</p>` : '') + '</section>').join('')
    + `<p class="small"><a href="${esc(link)}" target="_blank" rel="noopener">${more ? `${more === 1 ? 'One earlier release' : more + ' earlier releases'} in the full release notes ↗` : 'Full release notes ↗'}</a></p>`;
}
/* ---------- "Update now": its progress and how it ended ---------- */
const STEPI = { ok: 'ok', failed: 'drop' };
const stepsHtml = j => `<ol class="rsteps">${j.steps.map(s => `<li class="s-${s.status}">${s.status === 'running' ? '<i class="spin" aria-hidden="true"></i>' : STEPI[s.status] ? si(STEPI[s.status], 16) : '<i class="dot" aria-hidden="true"></i>'}<div><b>${esc(s.text)}</b>${s.detail ? `<small>${esc(s.detail)}</small>` : ''}</div></li>`).join('')}</ol>`;
const cap = s => s ? s[0].toUpperCase() + s.slice(1) : '';
// which state the dialog shows: run (an update is running or the page waits for lookout), fail
// (the last one for this version did not finish), or null (the release notes)
function phase(v) {
  const j = v.install.job;
  if (U.reloading) return 'done';
  if (U.watch || (j && !j.done)) return 'run';
  // (the job's version may be newer than the last check's: the router asks again before it installs)
  if (j && j.done && !j.ok && v.newer && M.vcmp(j.to, v.latest) >= 0) return 'fail';
  return null;
}
function drawRun(v) {
  const j = v.install.job, ph = phase(v), run = $('updRun');
  if (ph === 'done') {
    $('updT').textContent = `lookout ${v.current} is installed`;
    $('updSub').textContent = 'Reloading the page…';
    run.innerHTML = ''; run.hidden = true; return;
  }
  if (ph === 'run') {
    const to = j ? j.to : v.latest;
    $('updT').textContent = `Updating lookout to ${to}`;
    $('updSub').textContent = 'You can close this; the update continues on the router.';
    const away = U.lost ? `<p class="note" role="status">${U.gaveUp ? `lookout hasn't answered for ${Math.round(WATCH_LOST / 60000)} minutes. This page keeps trying. If it doesn't come back, restart the ${esc(L.box())}, or update it over SSH with the command below.` : 'lookout is restarting. This page reconnects by itself.'}</p>` : '';
    run.innerHTML = (j ? stepsHtml(j) : `<ol class="rsteps"><li class="s-running"><i class="spin" aria-hidden="true"></i><div><b>Starting the update</b></div></li></ol>`) + away;
    run.hidden = false; return;
  }
  if (ph === 'fail') {
    $('updT').textContent = `The update to ${j.to} didn't finish`;
    const nothing = j.error === 'download' || /nothing was changed/.test(j.reason || '');
    $('updSub').textContent = j.rolledBack && v.current === j.from ? `lookout ${j.from} was put back and is running.`
      : `${nothing ? 'Nothing was changed. ' : ''}lookout ${v.current} is running.`;
    const said = j.reason ? `<p class="note">${esc(cap(j.reason))}</p>` : '';
    const log = j.tail.length ? `<details class="rtech"><summary>What the installer printed</summary><div class="mono">${j.tail.map(x => `<div>${esc(x)}</div>`).join('')}</div></details>` : '';
    run.innerHTML = said + `<details class="rtech"><summary>Steps</summary>${stepsHtml(j)}</details>` + log;
    run.hidden = false; return;
  }
  run.innerHTML = ''; run.hidden = true;
}
// the parts of the dialog that change with the update's state
function drawDlg() {
  const d = $('updDlg'); if (!d || !d.open || U.mode !== 'new') return;
  const v = vm(), ph = phase(v), can = v.install.can && !ph;
  if (!ph) {
    $('updT').textContent = `lookout ${v.latest} is available`;
    $('updSub').textContent = `This ${L.box()} runs ${v.current}.${v.checked ? ` Checked ${ago(v.checked)}.` : ''}`;
  }
  drawRun(v);
  $('updNotes').hidden = !!ph;   // the notes belong to the offer; progress and outcome replace them
  // the SSH command: the only way when the router can't update itself (or the update failed),
  // folded away under "Update over SSH instead" when it can
  const how = $('updHow'), solo = !can && ph !== 'run' && ph !== 'done' || U.gaveUp;
  how.hidden = (ph === 'run' && !U.gaveUp) || ph === 'done';
  how.classList.toggle('solo', solo);
  if (solo) how.open = true;
  $('updSkip').hidden = !!ph || !v.badge;
  const go = $('updGo'), again = ph === 'fail' && v.install.can;
  go.hidden = !(can || again);
  $('updCopy').className = solo && go.hidden ? 'btn pri' : 'btn';   // one filled button
  go.textContent = U.confirm ? `Update to ${v.latest}` : again ? 'Try again' : 'Update now';
  $('updAsk').hidden = !U.confirm;
  $('updAsk').textContent = `lookout restarts during the update, so this page loses its connection for about a minute and then reloads. Remote access drops for that minute too. Settings and history are kept.`;
}
function openDlg(mode) {
  const v = vm(), d = $('updDlg'); if (!d) return;
  U.mode = mode; U.confirm = false;
  if (mode === 'was') {
    const w = v.updated || { from: '', notes: [] };
    $('updT').textContent = `What changed in lookout ${v.current}`;
    $('updSub').textContent = w.from ? `Updated from ${w.from}.` : '';
    $('updNotes').innerHTML = notesHtml(w.notes, 0, `https://github.com/TheRohit/lookout/releases/tag/v${v.current}`, !w.notes.length);
    $('updHow').hidden = $('updSkip').hidden = $('updGo').hidden = $('updAsk').hidden = $('updRun').hidden = true;
    $('updNotes').hidden = false;
    seen();
  } else {
    $('updNotes').innerHTML = notesHtml(v.notes, v.more, v.link, v.missing);
    $('updCmd').textContent = v.command;
    $('updHow').open = false;
  }
  $('updNotes').scrollTop = 0;
  if (!d.open) d.showModal();
  drawDlg();
}
const seen = () => { const v = vm(); if (v.current !== 'dev') saveUI({ updSeen: v.current }); };

/* ---------- Settings › Updates ---------- */
function settings(v) {
  const c = $('sUpd'), kv = $('sUpdKv'); if (!c || !kv) return;
  c.hidden = U.state === 'fail';
  const box = L.box(), on = U.auto ?? v.auto, retry = on ? ' It tries again in an hour.' : '';
  const ph = phase(v), j = v.install.job;
  const st = U.state === 'loading' ? ['', 'Checking…', '']
    : v.status === 'dev' ? ['off', 'A development copy', 'It has no version number to compare.']
    : ph === 'run' ? ['', `Updating to ${j ? j.to : v.latest}…`, '']
    : ph === 'done' ? ['ok', `Updated to ${v.current}`, '']
    : ph === 'fail' ? ['slow', `The update to ${j.to} didn't finish`, j.reason ? cap(j.reason) : '']
    : U.checking ? ['off', 'Checking…', '']
    : v.newer ? ['', `${v.latest} available`, v.checked ? `Checked ${ago(v.checked)}.` : '']
    : v.status === 'error' ? ['slow', "Couldn't check", `The ${box} couldn't reach lookout.rohitm.dev${v.tried ? ` ${ago(v.tried)}` : ''}.${retry}${v.latest ? ` The last check found ${v.latest}.` : ''}`]
    : v.status === 'never' ? ['off', 'Not checked yet', on ? `The ${box} checks every 6 hours.` : 'Automatic checks are off.']
    : ['ok', 'Up to date', v.checked ? `Checked ${ago(v.checked)}.` : ''];
  // aria-disabled, not disabled: a disabled button drops the keyboard focus
  const btn = U.state === 'loading' || v.status === 'dev' ? ''
    : ph === 'run' ? '<button class="btn2 ghost" data-upd="open">Show progress</button>'
    : ph === 'fail' ? '<button class="btn2 ghost" data-upd="open">Details</button>'
    : (v.newer ? '<button class="btn2 ghost" data-upd="open">See what changed</button>' : '')
      + (v.install.can && !ph ? '<button class="btn2 ghost" data-upd="go">Update now</button>' : '')
      + `<button class="btn2 ghost" data-upd="check"${U.checking ? ' aria-disabled="true"' : ''}>Check now</button>`;
  const tip = `Every 6 hours the ${box} asks lookout.rohitm.dev for the newest version number. Nothing about your network is sent.`;
  const html = `<div${st[2] ? ` tabindex="0" data-k="updv" data-tip="${esc(st[2])}"` : ''}><span class="k">lookout ${esc(v.current === 'dev' ? '' : v.current)}</span><span class="v">${st[0] ? SI(st[0]) : ''}<span>${esc(st[1])}</span>${btn}</span></div>`
    + (U.state === 'loading' || v.status === 'dev' ? '' : `<div tabindex="0" data-k="updauto" data-tip="${esc(tip)}"><span class="k">Check automatically</span><span class="v"><span class="swst${on ? '' : ' dimv'}">${on ? 'On' : 'Off'}</span><label class="sw"><input type="checkbox" id="updAuto" role="switch" aria-label="Check for updates automatically"${on ? ' checked' : ''}><i aria-hidden="true"></i></label></span></div>`);
  if (kv.__h === html) return;
  // re-rendering replaces the nodes: give the focus back to the same control or row
  const f = document.activeElement, sel = f && kv.contains(f) ? (f.id ? '#' + f.id : f.dataset.upd ? `[data-upd="${f.dataset.upd}"]` : f.dataset.k ? `[data-k="${f.dataset.k}"]` : null) : null;
  kv.innerHTML = kv.__h = html;
  if (sel) { const n = kv.querySelector(sel); if (n) n.focus({ preventScroll: true }); }
}

/* ---------- the banner line after an update (app.js drawBanner asks for it) ---------- */
function banner() {
  const v = vm(); if (!v.updated) return '';
  return `<div class="inset xr act hb lv-info" role="status">${SI('ok')}<div><span class="sr">Note: </span>lookout was updated to ${esc(v.current)}.</div>
    <span class="hbb"><button class="btn2 ghost" data-upd="was">What changed</button><button class="icbtn" data-upd="seen" aria-label="Dismiss">${X}</button></span></div>`;
}

function paint() { const v = vm(); header(v); settings(v); drawDlg(); if (L.drawBanner && L.D && L.D()) L.drawBanner(); }

// follow a running update until it ends: through the restart, then reload on the new version.
// A request that hangs counts as no answer after WATCH_ASK (the router may be half up).
const ask = () => Promise.race([call('x', 'update'), new Promise((_, no) => setTimeout(() => no({ kind: 'network' }), WATCH_ASK))]);
async function watch() {
  U.watch = true; if (U.watching) return;
  U.watching = true; U.lost = null; U.gaveUp = false; U.started = U.started || Date.now(); paint();
  let seen = null;
  for (;;) {
    await new Promise(r => setTimeout(r, U.gaveUp ? WATCH_SLOW : WATCH_EVERY));
    try { U.raw = await ask(); U.at = Date.now(); U.state = 'ok'; U.lost = null; U.gaveUp = false; }
    catch (f) { if (f.kind === 'auth') break; U.lost = U.lost || Date.now(); }
    const v = vm(), j = v.install.job;
    if (!U.lost) {
      if (j) seen = j.id;
      if (j && j.done && j.ok && v.current === j.to) { U.reloading = true; paint(); setTimeout(() => location.reload(), 1500); break; }
      if (j && j.done && !j.ok) break;
      // never started (the router refused it), or gone (a reboot empties the run folder)
      if ((!j || j.id !== seen) && (seen || Date.now() - U.started > 60000)) break;
    } else if (Date.now() - U.lost > WATCH_LOST) U.gaveUp = true;
    paint();
  }
  U.watching = false; U.watch = false; U.gaveUp = false; U.lost = null; U.started = null;
  paint();
}
async function go() {
  const v = vm(); if (!v.install.can) return;
  if (!U.confirm) { U.confirm = true; if (!$('updDlg').open) openDlg('new'); U.confirm = true; drawDlg(); $('updGo').focus(); return; }
  U.confirm = false; U.watch = true; U.started = Date.now(); paint();
  try { await call('x', 'update_install', {}); }
  catch (f) {
    U.watch = false; paint();
    const t = say(f, { update_running: 'An update is already running.', update_no_update: `This ${L.box()} already runs the newest version.`,
      update_kind: "This install can't update itself. Run the command over SSH instead.", update_setup: 'Finish setup first.',
      update_spawn: "The update couldn't start. Run the command over SSH instead." });
    if (t) toast(t, 'bad');
    return;
  }
  watch();
}

async function check() {
  if (U.checking) return;
  U.checking = true; paint();
  try {
    U.raw = await call('x', 'update_check', {}, null, { long: true }); U.at = Date.now(); U.state = 'ok';
    const v = vm();
    if (v.status === 'error') toast(`Couldn't reach lookout.rohitm.dev.${v.auto ? ` The ${L.box()} tries again in an hour.` : ''}`, 'bad');
    else toast(v.newer ? `lookout ${v.latest} is available` : 'lookout is up to date');
  } catch (f) { const t = say(f, { busy: 'A check is already running. Try again in a minute.', update_failed: "Couldn't check for updates." }); if (t) toast(t, 'bad'); }
  U.checking = false; paint();
}
async function setAuto(on) {
  U.auto = on; paint();
  try { await call('x', 'features', { update_check: on }); toast(on ? 'Automatic update checks turned on' : 'Automatic update checks turned off'); }
  catch (f) { U.auto = null; const t = say(f); if (t) toast(`Couldn't change it. ${t}`, 'bad'); }
  await load(true); U.auto = null; paint();
}

document.addEventListener('click', e => {
  const b = e.target.closest && e.target.closest('[data-upd]'); if (!b) return;
  const a = b.dataset.upd;
  if (a === 'open') openDlg('new');
  else if (a === 'was') openDlg('was');
  else if (a === 'seen') seen();
  else if (a === 'check') check();
  else if (a === 'go') go();
});
document.addEventListener('change', e => { if (e.target && e.target.id === 'updAuto') setAuto(e.target.checked); });
$('upd').addEventListener('click', () => openDlg('new'));
$('updX').addEventListener('click', () => $('updDlg').close());
$('updGo').addEventListener('click', go);
$('updDlg').addEventListener('close', () => { U.confirm = false; });
$('updCopy').addEventListener('click', () => copyText($('updCmd').textContent, 'Command copied', $('updCmd')));
$('updSkip').addEventListener('click', () => { const v = vm(); saveUI({ updSkip: v.latest }); header(vm()); $('updDlg').close(); toast(`The header won't show ${v.latest} again. Settings still lists it.`); });
$('updDlg').addEventListener('click', e => { if (e.target === $('updDlg')) $('updDlg').close(); });   // a click on the backdrop
document.addEventListener('visibilitychange', () => { if (!document.hidden && Date.now() - U.at > 3600e3) load(true); });
setInterval(() => { if (!document.hidden && Date.now() - U.at > 3600e3) load(true); }, 600e3);   // a page left open learns of a release within the hour after the router does
load(true);

window.LK_UPD = { banner, settings: () => { load(false); settings(vm()); } };
})();
