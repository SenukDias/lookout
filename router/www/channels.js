/* lookout Wi-Fi channels: the neighbours each radio heard in its last scan, how busy every channel
   it may use is, the width in use against the width set, and the choice that looks best
   (api op=channels, lib/lookout/wifienv.lua). Opened from a Radios band card. When the router can
   (can_change), each choice has a button: POST op=chan_set moves the radio there, or restores the
   set width after radar, once a dialog has said how long the band's devices lose Wi-Fi. */
(() => {
const L = window.LK; if (!L) return;
const { $, esc, arr, obj, si, plural, toast } = window.LOOKOUT_KIT, { call, say } = window.LOOKOUT_CALL;
const C = { data: null, at: 0, rev: null, busy: false, err: '', band: '5', more: false, hi: null, sig: '', sending: false, told: 0 };   // told: the change already announced
const dbm = d => `−${Math.abs(Math.round(d))}`;
const put = (id, h) => { const el = $(id); if (el && el.__h !== h) { el.innerHTML = h; el.__h = h; } };
const ago = t => { const m = Math.max(0, Math.round((Date.now() / 1000 - t) / 60)); return m < 1 ? 'just now' : m < 60 ? `${m} min ago` : m < 1440 ? `${Math.round(m / 60)} h ago` : `${Math.round(m / 1440)} days ago`; };
const clock = t => { const d = new Date(t * 1000), h = d.getHours(); return `${h % 12 || 12}:${String(d.getMinutes()).padStart(2, '0')} ${h < 12 ? 'am' : 'pm'}`; };   // as app.js clk()
const day = t => { const d = new Date(t * 1000), n = new Date(); return d.toDateString() === n.toDateString() ? 'today' : d.toLocaleDateString([], { day: 'numeric', month: 'short' }); };

/* ---------- data ---------- */
async function poll() {
  if (C.busy) return; C.busy = true;
  const prev = C.data;
  try {
    const j = await call('x', 'channels', null, null, { rev: C.data ? C.rev : null, onRev: r => { C.rev = r; } });
    if (j !== null) C.data = j;
    C.err = '';
  }
  catch (f) { if (f.kind !== 'auth') C.err = say(f); }
  // a radio that is restarting for a change is missing from the document: keep drawing what it was
  const ch = change();
  if (ch && settling(ch) && prev && C.data !== prev && !arr(C.data.radios).some(r => r.band === ch.band)) {
    const old = arr(prev.radios).find(r => r.band === ch.band);
    if (old) C.data.radios = [...arr(C.data.radios), Object.assign({}, old, { gone: true })];
  }
  C.busy = false; C.at = Date.now(); paint();
}
const now = () => Date.now() / 1000;
// the change op=chan_set made (the document keeps it 5 min), and whether its radio is still coming back
const change = () => { const c = obj(C.data).change; return c && c.at ? c : null; };
const settling = c => now() < c.at + (+c.eta_s || 30) + 90;
const soon = c => { const left = Math.round(c.at + (+c.eta_s || 30) - now()); return left > 5 ? `in about ${left > 60 ? `${Math.round(left / 30) / 2} min` : `${left} s`}` : 'any moment now'; };
const radios = () => arr(obj(C.data).radios).filter(r => r && (r.band === '5' || r.band === '2.4'));
const radio = b => radios().find(r => r.band === b);

/* ---------- radio maths ---------- */
const mhz = (b, c) => b === '2.4' ? 2407 + 5 * c : 5000 + 5 * c;
const G5 = [[36, 40, 44, 48, 52, 56, 60, 64], [100, 104, 108, 112, 116, 120, 124, 128], [132, 136, 140, 144], [149, 153, 157, 161, 165]];
// the 20 MHz channels a network covers
function chans(b, ch, w, below) {
  if (b === '2.4') return w >= 40 ? (below ? [ch - 4, ch] : [ch, ch + 4]) : [ch];
  const g = G5.find(x => x.includes(ch)); if (!g || w <= 20) return [ch];
  const n = Math.min(g.length, w / 20), i = Math.floor(g.indexOf(ch) / n) * n; return g.slice(i, i + n);
}
// its frequency range in MHz; two networks overlap only when the ranges cross (touching edges do not)
function range(b, ch, w, below) { const c = chans(b, ch, w, below); return [mhz(b, c[0]) - 10, mhz(b, c[c.length - 1]) + 10]; }
const crosses = (a, z) => a[0] < z[1] && z[0] < a[1];
const isDfs = (b, cs) => b === '5' && cs.some(c => c >= 52 && c <= 144);
// the radio is where the change asked for
const landed = (c, R) => !!R && !R.gone && (c.band === '5' ? chans('5', c.ch, c.width).includes(+R.channel) && +R.width_mhz === +c.width : +R.channel === +c.ch);
const mid = m => m.split(':').slice(1, 5).join(':');
/* neighbours: BSSIDs that differ only in their first or last byte, on the same channel and width at the same
   signal, are one router sending two names (a hidden twin, a guest network) */
function routers(R) {
  const out = [];
  arr(R.nets).forEach(n => { const k = `${n.ch}|${n.width_mhz}|${n.signal_dbm}|${mid(n.bssid || '')}`, r = out.find(x => x.k === k);
    if (r) { r.names.push(n.ssid || ''); return; } out.push(Object.assign({ k, names: [n.ssid || ''] }, n)); });
  // (your own access points, by a BSSID they report or their MAC: yours, not neighbours)
  const PM = window.LOOKOUT_MODEL, Y = PM.yourAps(L.D());
  out.forEach(r => { const named = r.names.filter(Boolean); r.name = named[0] || ''; r.extra = r.names.length - (named.length ? 1 : 0); r.yours = PM.yourAp(Y, r.bssid); });
  return out;
}
const nbs = R => routers(R).filter(r => !r.yours), yoursOf = R => routers(R).filter(r => r.yours);
const allowed = R => arr(R.allowed).map(a => +a.ch);
const busyOf = (R, c) => { const v = obj(R.busy)[String(c)]; return v == null ? null : +v; };

/* the choices the router may use: on 5 GHz each 80 and 160 MHz block it is allowed all of, on 2.4 GHz
   channels 1, 6 and 11 (the three that do not overlap) */
function choices(R) {
  const b = R.band, al = allowed(R), N = nbs(R), Y = yoursOf(R), set = +R.width_set_mhz || +R.width_mhz;
  const sup = Array.isArray(R.widths_mhz) && R.widths_mhz.length ? R.widths_mhz.map(Number) : null;
  let C0 = [];
  if (b === '5') {
    const ws = sup ? [160, 80].filter(w => sup.includes(w)) : [160, 80];
    if (!ws.length) ws.push(+R.width_mhz || 40);
    G5.forEach(g => ws.forEach(w => { for (let i = 0; i + w / 20 <= g.length; i += w / 20) C0.push([g[i], w]); }));
  } else C0 = [[1, 20], [6, 20], [11, 20]];
  return C0.filter(([ch, w]) => chans(b, ch, w).every(c => al.includes(c))).map(([ch, w]) => {
    const cs = chans(b, ch, w), rg = range(b, ch, w), hit = N.filter(r => crosses(rg, range(b, r.ch, r.width_mhz, r.below))), aps = Y.filter(r => crosses(rg, range(b, r.ch, r.width_mhz, r.below)));
    const bs = cs.map(c => busyOf(R, c)).filter(v => v != null);
    const mine = chans(b, +R.channel, +R.width_mhz);
    return { ch, w, cs, busy: bs.length ? Math.max(...bs) : null, hit, aps, loud: hit.length ? Math.max(...hit.map(r => r.signal_dbm)) : null,
      dfs: isDfs(b, cs), now: w === +R.width_mhz && cs[0] === mine[0], set: cs.includes(+R.channel) && w === set && set !== +R.width_mhz };
  });
}
const label = (b, c, lc) => b === '5' ? `${c.cs[0]}–${c.cs[c.cs.length - 1]} at ${c.w} MHz` : `${lc ? 'channel' : 'Channel'} ${c.ch}`;
// radar this radio heard in the last week, newest last
const radarOf = R => arr(obj(C.data).radar_week).filter(e => e && e.radio === R.id).sort((x, y) => x.at - y.at);
/* the verdict: the widest choice no busier than the quietest plus 10 points; on 2.4 GHz, move only for a 10 point
   gain. Radar that keeps coming back (3 times in a week) takes the radar choices out. A choice the router has no
   busy reading for stays in the list without a number; with none for the channels in use there is nothing to
   compare against, so no move (unread). */
function verdict(R) {
  const b = R.band, all = choices(R), cs = all.filter(c => c.busy != null), noisy = b === '5' && radarOf(R).length >= 3, ok = cs.filter(c => !(noisy && c.dfs));
  const cur = all.find(c => c.now);
  if (cur && cur.busy == null) return { cs: all, cur, best: cur, stay: true, unread: true };
  if (!ok.length) return { cs: all, cur, best: cur, stay: true };
  const quiet = Math.min(...ok.map(c => c.busy));
  if (b === '5') { const best = ok.filter(c => c.busy <= quiet + 10).sort((x, y) => y.w - x.w || x.busy - y.busy)[0]; return { cs: all, best, cur, stay: best === cur }; }
  const best = ok.slice().sort((x, y) => x.busy - y.busy || x.hit.length - y.hit.length)[0], move = cur && best.busy <= cur.busy - 10;
  return { cs: all, best: move ? best : cur || best, cur, stay: !move };
}
// the devices on this box's own radio of that band (an access point's devices stay on when this one changes channel)
const devCount = b => { const D = L.D(); return D ? arr(D.devices).filter(d => d.link === 'wifi' && !d.node && d.band === b).length : 0; };

/* ---------- spectrum ---------- */
function drawSpec(R) {
  const b = R.band, N = nbs(R).sort((x, y) => x.signal_dbm - y.signal_dbm), YA = yoursOf(R), al = allowed(R), bc = b === '5' ? 'var(--cat-1)' : 'var(--cat-2)';
  const width = +R.width_mhz || 20, set = +R.width_set_mhz || width, ch = +R.channel;
  // axis: the channels this router may use plus any channel a neighbour sits on, a gap between groups; 2.4 GHz runs 1 to 13
  let ax;
  if (b === '2.4') ax = Array.from({ length: 13 }, (_, i) => i + 1);
  else { const s = new Set(al); N.forEach(r => chans(b, r.ch, r.width_mhz, r.below).forEach(c => s.add(c))); chans(b, ch, set).forEach(c => s.add(c));
    ax = []; G5.forEach(g => { const inG = g.filter(c => s.has(c)); if (!inG.length) return; if (ax.length) ax.push(null); ax.push(...inG); }); }
  const n = ax.length, X = c => (ax.indexOf(c) + .5) / n * 100, Y = s => (1 - (Math.max(-95, Math.min(-35, s)) + 95) / 60) * 100, hw = 50 / n;
  // 2.4 GHz networks spread 22 MHz: two channels either side of the centre
  const xs = (cs, spread) => [X(cs[0]) - (spread ? 2 * (100 / n) : hw), X(cs[cs.length - 1]) + (spread ? 2 * (100 / n) : hw)];
  const shape = (x0, x1, sig, cls) => { x0 = Math.max(0, x0); x1 = Math.min(100, x1); const sl = Math.min(1.6, (x1 - x0) * .12), y = Y(sig);
    return `<path class="${cls}" d="M${x0} 100 L${x0 + sl} ${y} L${x1 - sl} ${y} L${x1} 100"/>`; };
  const col = (cs, cls) => { const [x0, x1] = xs(cs, false); return `<rect class="${cls}" x="${x0 + .3}" y="0" width="${x1 - x0 - .6}" height="100"/>`; };
  const mine = chans(b, ch, width).filter(c => ax.includes(c)), want = chans(b, ch, set, b === '2.4' && ch > 7).filter(c => ax.includes(c));
  const cut = ax.filter(c => c != null && !al.includes(c)), dfsAx = b === '5' ? ax.filter(c => c != null && c >= 52 && c <= 144) : [];
  const svg = `<svg viewBox="0 0 100 100" preserveAspectRatio="none" aria-hidden="true">
    ${dfsAx.length ? `<rect class="dfs" x="${X(dfsAx[0]) - hw}" y="0" width="${X(dfsAx[dfsAx.length - 1]) - X(dfsAx[0]) + 2 * hw}" height="100"/>` : ''}
    ${cut.map(c => `<rect class="off" x="${X(c) - hw}" y="0" width="${2 * hw}" height="100"/>`).join('')}
    ${mine.length ? col(mine, 'me') + (([x0, x1]) => `<rect class="mebar" x="${x0 + .3}" y="0" width="${x1 - x0 - .6}" height="1.6"/>`)(xs(mine, false)) : ''}
    ${set > width && want.length ? col(want, 'set') : ''}
    ${[-50, -60, -70, -80, -90].map(v => `<line class="gl" x1="0" x2="100" y1="${Y(v)}" y2="${Y(v)}"/>`).join('')}
    ${N.filter(r => r.signal_dbm != null).map(r => { const cs = chans(b, r.ch, r.width_mhz, r.below).filter(c => ax.includes(c)); if (!cs.length) return '';
      const [x0, x1] = xs(cs, b === '2.4'); return shape(x0, x1, r.signal_dbm, 'nb' + (C.hi === r.k ? ' hi' : '')); }).join('')}
    ${YA.filter(r => r.signal_dbm != null).map(r => { const cs = chans(b, r.ch, r.width_mhz, r.below).filter(c => ax.includes(c)); if (!cs.length) return '';
      const [x0, x1] = xs(cs, b === '2.4'); return shape(x0, x1, r.signal_dbm, 'yap' + (C.hi === r.k ? ' hi' : '')); }).join('')}</svg>`;
  // labels above the plot: yours, and the radar span; a second line when they would collide
  const myX = mine.length ? (X(mine[0]) + X(mine[mine.length - 1])) / 2 : null, rdX = dfsAx.length ? (X(dfsAx[0]) + X(dfsAx[dfsAx.length - 1])) / 2 : null;
  const clash = rdX != null && myX != null && Math.abs(rdX - myX) < 22;
  const tops = `<div class="tops${clash ? ' two' : ''}">${myX != null ? `<span class="my" style="left:${myX}%; top:0">Your Wi-Fi</span>` : ''}${rdX != null ? `<span class="rd" style="left:${rdX}%; top:${clash ? 18 : 0}px">Shared with radar</span>` : ''}</div>`;
  const narrowAx = innerWidth <= 760, keep = b === '5' ? [36, 52, 64, 100, 144, 149, 165] : [1, 6, 11, 13];
  const lab = (c, i) => c == null || (narrowAx && c !== ch && !keep.includes(c)) ? '' : `<span class="${c === ch ? 'cur' : ''}" style="left:${(i + .5) / n * 100}%">${c}</span>`;
  const bz = (c, i) => c == null || busyOf(R, c) == null || (narrowAx && c !== ch && !keep.includes(c)) ? '' : `<span style="left:${(i + .5) / n * 100}%">${busyOf(R, c)}%</span>`;
  const loud = N.length ? N[N.length - 1] : null, hasBusy = ax.some(c => c != null && busyOf(R, c) != null);
  const when = R.scanned_at ? `scanned ${ago(R.scanned_at)}` : '';
  put('chSpec', `<div class="th" style="--bc:${bc}"><h2>${b} GHz channels nearby</h2>
      <span class="note">${N.length ? `${plural(N.length, 'router')} nearby${when ? `, ${when}` : ''}` : when ? when[0].toUpperCase() + when.slice(1) : ''}</span>
      <div class="r"><span class="legend">${set > width ? `<span class="lg"><i class="sw2" style="outline:1.5px dashed var(--bc); outline-offset:-1.5px"></i>Set to ${set} MHz</span>` : ''}
        ${N.length ? `<span class="lg"><i class="sw2" style="background:color-mix(in srgb, var(--t3) 20%, transparent); box-shadow:inset 0 0 0 1px var(--t3)"></i>Neighbours</span>` : ''}
        ${YA.length ? `<span class="lg"><i class="sw2" style="outline:1.5px dashed var(--bc); outline-offset:-1.5px"></i>Your access points</span>` : ''}</span></div></div>
    <div class="spx" style="--bc:${bc}" role="img" aria-label="${esc(`${plural(N.length, 'neighbour router')} on ${b} GHz${loud ? `, loudest ${dbm(loud.signal_dbm)} dBm on channel ${loud.ch}` : ''}. Your Wi-Fi uses channel ${ch} at ${width} MHz.`)}">
      <div class="cap">Signal at your ${L.box()}, dBm. Higher is louder.</div>
      ${tops}
      <div class="yl" style="grid-row:3">${[-40, -50, -60, -70, -80, -90].map(v => `<span style="top:${Y(v)}%">${dbm(v)}</span>`).join('')}</div>
      <div class="pl" style="grid-row:3">${svg}</div>
      <div class="xll">Channel</div><div class="xl">${ax.map(lab).join('')}</div>
      ${hasBusy ? `<div class="bzl">Busy</div><div class="bz">${ax.map(bz).join('')}</div>` : ''}
    </div>
    ${hasBusy ? '<p class="spfoot">Busy is the share of time each channel carried traffic during the last measurement, yours included.</p>' : ''}`);
}

/* ---------- your Wi-Fi and its choices ---------- */
const span = cs => cs.length > 1 ? `${cs[0]}–${cs[cs.length - 1]}` : `channel ${cs[0]}`;
// radar on this radio in the last 30 min keeps its radar channels shut until then (0: open)
const radarUntil = R => { const ev = radarOf(R), l = ev[ev.length - 1]; return l && now() < l.at + 1800 ? l.at + 1800 : 0; };
// what is under way, for the top of the card: the change landing, done (announced once), or not taken
function changeNote(R) {
  const c = change(); if (!c || c.band !== R.band) return '';
  const b = R.band, what = c.restore ? `${c.width || +R.width_set_mhz} MHz` : b === '5' ? `${span(chans(b, c.ch, c.width))} at ${c.width} MHz` : `channel ${c.ch}`;
  if (landed(c, R)) {
    if (C.told !== c.at) { C.told = c.at; if (now() - c.at < 300) toast(c.restore ? `${b} GHz is back at ${what}` : `${b} GHz is on ${what}`); }
    return '';
  }
  if (settling(c)) {
    return `<div class="inset xr chg"><svg class="si" width="18" height="18" viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="8" r="6" fill="none" stroke="var(--hair-2)" stroke-width="2"/><path d="M8 2a6 6 0 0 1 6 6" fill="none" stroke="var(--blue)" stroke-width="2" stroke-linecap="round"/></svg><div role="status"><b>${c.restore ? `Restoring ${what} on ${b} GHz` : `Switching ${b} GHz to ${what}`}</b><small>Devices on ${b} GHz reconnect ${soon(c)}.${+c.eta_s > 60 ? ' The ' + L.box() + ' listens for radar for a minute before it may send.' : ''} This page updates by itself.</small></div></div>`;
  }
  return `<div class="inset xr">${si('slow', 18)}<div><b>Still on ${span(chans(b, +R.channel, +R.width_mhz))}, ${R.width_mhz} MHz</b><small>${c.restore
    ? `The ${L.box()} took the restore at ${clock(c.at)} but kept the radio running as it was. Restarting the ${L.box()} brings ${what} back.`
    : `The ${L.box()} took the change to ${what} at ${clock(c.at)} but the radio did not move.`}</small></div></div>`;
}
function drawMine(R) {
  const b = R.band, V = verdict(R), width = +R.width_mhz, set = +R.width_set_mhz || width, narrow = set > width, ch = +R.channel, nets = arr(R.nets).length;
  const mineCs = chans(b, ch, width), mineLbl = mineCs.length > 1 ? `${mineCs[0]}–${mineCs[mineCs.length - 1]}` : `channel ${mineCs[0]}`;
  const ev = radarOf(R), last = ev[ev.length - 1], wantCs = chans(b, ch, set), rdCs = wantCs.filter(c => c >= 52 && c <= 144);
  const rdChs = rdCs.length ? (rdCs.length > 1 ? `channels ${rdCs[0]}–${rdCs[rdCs.length - 1]}` : `channel ${rdCs[0]}`) : 'the radar channels';
  const times = ev.length === 1 ? 'This is the only time in the last 7 days.' : `Radar was heard ${ev.length} times in the last 7 days.`;
  const cn = changeNote(R), busyNow = !!cn || C.sending || R.gone;
  const can = !!obj(C.data).can_change, until = b === '5' ? radarUntil(R) : 0;
  const rdNote = cn || b !== '5' || !narrow ? '' : last
    ? `<div class="inset xr">${si('slow', 18)}<div><b>Radar was heard on ${rdChs} at ${clock(last.at)} ${day(last.at) === 'today' ? 'today' : `on ${day(last.at)}`}</b><small>So the radio dropped to ${width} MHz on ${mineLbl}. It stays there until the radio restarts. Those channels ${now() < last.at + 1800 ? 'become' : 'became'} usable again at ${clock(last.at + 1800)}. ${times}</small></div></div>`
    : `<div class="inset xr">${si('slow', 18)}<div><b>Running at ${width} MHz, set to ${set}</b><small>Radios narrow like this after hearing radar on ${rdChs}, and stay narrow until they restart. No radar was logged in the last 7 days.</small></div></div>`;
  const coex = b === '2.4' && narrow ? `<p class="stl">Other networks overlap the extra 20 MHz your ${L.box()} would need (channel ${ch > 7 ? ch - 4 : ch + 4}), so the Wi-Fi standard keeps it at 20 MHz. In a block this crowded, 20 MHz is usually faster anyway.</p>` : '';
  const rated = V.cs.filter(c => c.busy != null), bz9 = c => c.busy == null ? 101 : c.busy;   // no reading sorts last
  const best = V.best, cur = V.cur, restart = can ? '' : ' Restarting the 5 GHz radio brings it back; devices on it drop for about a minute.';
  // a choice's button: Restore for the set width the radio lost, Use this for the others; radar channels wait out their 30 min
  const restoreOf = c => b === '5' && c.set && narrow;
  const btn = (c, main) => {
    const rs = restoreOf(c), lb = rs ? `Restore ${c.w} MHz` : 'Use this', cls = `btn2${main ? '' : ' ghost'} sm`;
    if (c.dfs && until) return `<button class="${cls}" aria-disabled="true" data-chwait="1" data-tip="Radar channels are usable again at ${clock(until)}">${lb}</button>`;
    return `<button class="${cls}" ${rs ? 'data-chrestore="1"' : `data-chuse="${c.ch}|${b === '5' ? c.w : ''}"`}${busyNow ? ' disabled' : ''}>${lb}</button>`;
  };
  const act = c => c.now ? '<span class="st">In use now</span>' : can ? btn(c, c === best) : '';
  let vh = '', vp = '', vb = '';
  if (!best) { vh = ''; }
  else if (!nets && b === '5' && narrow) { vh = `Restore ${set} MHz on ${wantCs[0]}–${wantCs[wantCs.length - 1]}`; vp = `Radar narrowed the radio from your ${set} MHz setting. Restoring brings that width back.${restart}`;
    if (can) vb = until ? `<button class="btn2" aria-disabled="true" data-chwait="1" data-tip="Radar channels are usable again at ${clock(until)}">Restore ${set} MHz</button>` : `<button class="btn2" data-chrestore="1"${busyNow ? ' disabled' : ''}>Restore ${set} MHz</button>`; }
  else if (!nets) { vh = `Stay on ${label(b, cur || best, 1)}`; vp = `The ${L.box()} lists no other ${b} GHz networks. It lists only what its own scans heard, and it may not have scanned since the radio started, so this does not show that the channels are clear.`; }
  else if (V.unread) { vh = `No busy reading for ${label(b, cur, 1)} yet`; vp = `The ${L.box()} measures how busy each channel is during its own scans, and it has not measured the ${cur.cs.length > 1 ? 'channels' : 'channel'} in use since it last restarted. Until it does, there is nothing to compare the other choices against.`; }
  else if (b === '5' && best.set && narrow) { vh = `Restore ${best.w} MHz on ${best.cs[0]}–${best.cs[best.cs.length - 1]}`; vp = `It is busy ${best.busy}% of the time at most, so the wider channel is worth it.${restart}`; }
  else if (V.stay && cur) { vh = `Stay on ${label(b, cur, 1)}`; vp = b === '5' ? `It is busy ${cur.busy}% of the time, and no choice is clearly quieter.` : `No channel is clearly better than ${ch}. ${rated.length === V.cs.length ? 'All three are' : 'They are'} busy about ${Math.round(rated.reduce((s, c) => s + c.busy, 0) / rated.length / 5) * 5}% of the time.`; }
  else { vh = b === '5' ? `Move to ${label(b, best)}` : `Channel ${best.ch} is quieter than ${ch}`; vp = b === '5' && ev.length >= 3 ? `Radar pushed this radio off ${set} MHz ${ev.length} times in the last 7 days. ${best.cs[0]}–${best.cs[best.cs.length - 1]} is never shared with radar.` : cur ? `Busy ${best.busy}% of the time against ${cur.busy}% now.` : `Busy ${best.busy}% of the time.`; }
  const why = c => [c.hit.length ? `${plural(c.hit.length, 'router')} overlap, loudest ${dbm(c.loud)} dBm.` : 'No other routers overlap.',
    c.aps.length ? `Your access point${c.aps.length > 1 ? 's' : ''} ${[...new Set(c.aps.map(r => r.yours))].join(' and ')} ${c.aps.length > 1 ? 'use' : 'uses'} ${c.cs.length > 1 ? 'these channels' : 'this channel'} too.` : '',
    c.dfs ? `Shared with radar: a minute of listening before use, and radar can ${c.w > 80 ? 'force it back to 80 MHz' : 'force the radio off these channels'}.` : '',
    b === '5' && !c.dfs ? (V.cs.some(o => o.w > c.w && c.cs.every(x => o.cs.includes(x))) ? 'Never shared with radar.' : `Never shared with radar. ${c.w} MHz is the widest that fits here.`) : ''].filter(Boolean).join(' ');
  const rows = nets && V.cs.length ? `<div class="ch"><div class="hd2"><span>Choice</span><span>Busy</span><span></span></div>
    ${V.cs.slice().sort((x, y) => (y === best) - (x === best) || bz9(x) - bz9(y) || y.w - x.w).map(c => `<div class="row"><span><b>${label(b, c)}</b>${c.set ? ' <span class="st">your setting</span>' : ''}<small>${why(c)}</small></span>
      <span class="bz2">${c.busy == null ? '<span class="pre">Busy </span><span class="na" aria-hidden="true">–</span><span class="sr">no reading</span>' : `<span class="pre">Busy </span>${c.busy}%`}</span><span class="ac">${act(c)}</span></div>`).join('')}</div>` : '';
  const nd = devCount(b);
  put('chMine', `<div class="th"><h2>Your ${b} GHz Wi-Fi</h2>${R.ssid ? `<span class="note sen">${esc(R.ssid)}</span>` : ''}</div>
    <p class="stl"><b>Channel ${ch}, ${width} MHz</b>${narrow ? ` (set to ${set})` : ''}, ${plural(nd, 'device')}</p>
    ${cn}${rdNote}${coex}
    ${vh && !cn ? `<div class="verdict"><h3>${vh}</h3><p>${vp}</p>${vb ? `<div class="vact">${vb}</div>` : ''}</div>` : ''}
    ${rows}`);
}

/* ---------- changing a radio (POST op=chan_set) ---------- */
const REFUSED = { radar: 'The radar channels are not usable yet.', busy: 'The radio is still settling from the last change. Try again in a minute.',
  stale: 'The channel reading is old. Reload the page and try again.', unsupported: 'This router cannot change channels from lookout.',
  channel: 'The router does not allow that channel.', width: 'The router does not allow that width.', band: 'This router has no radio on that band.' };
async function change1(body) {
  const R = radio(C.band); if (!R || C.sending) return;
  const b = R.band, restore = !!body.restore, w = restore ? +R.width_set_mhz : body.width, ch = restore ? (+R.channel_set || +R.channel) : body.ch;
  const cs = chans(b, ch, w || 20), dfs = isDfs(b, cs), nd = devCount(b);
  const me = arr(obj(L.D()).devices).some(d => d.me && d.link === 'wifi' && !d.node && d.band === b);
  const what = b === '5' ? `${span(cs)} at ${w} MHz` : `channel ${ch}`;
  const ok = await L.ask({ title: restore ? `Restore ${w} MHz on ${b} GHz?` : `Switch ${b} GHz to ${what}?`,
    body: `${nd ? plural(nd, 'device') : 'Devices'} on ${b} GHz lose Wi-Fi for about ${dfs ? 'a minute and a half while the ' + L.box() + ' listens for radar' : '30 seconds'}, then reconnect by themselves.${me ? ' This device is one of them, so this page pauses too.' : ''}`,
    ok: restore ? 'Restore' : 'Switch' });
  if (!ok) return;
  C.sending = true; paint();
  try {
    const r = await call('x', 'chan_set', Object.assign({ band: b }, body));
    // show it at once; the next reading confirms it
    C.data = Object.assign({}, C.data, { change: { at: Math.floor(now()), radio: R.id, band: b, ch: r.ch, width: r.width, restore: r.restore, eta_s: r.eta_s } });
    C.at = Date.now() - 25000;
  } catch (f) {
    if (f.kind !== 'auth') toast(REFUSED[f.code] ? (f.code === 'radar' && radarUntil(R) ? `${REFUSED.radar} Try again after ${clock(radarUntil(R))}.` : L.boxed(REFUSED[f.code])) : `Could not change the channel. ${say(f)}`, 'bad');
  }
  C.sending = false; paint();
}

/* ---------- networks ---------- */
function drawNets(R) {
  const b = R.band, mine = range(b, +R.channel, +R.width_mhz), N = nbs(R).sort((x, y) => y.signal_dbm - x.signal_dbm), Y = yoursOf(R).sort((x, y) => y.signal_dbm - x.signal_dbm);
  if (!N.length && !Y.length) return put('chNets', `<div class="th"><h2>Networks nearby</h2></div><p class="empt">None listed.</p>`);
  const ov = N.filter(r => crosses(mine, range(b, r.ch, r.width_mhz, r.below))), rest = N.filter(r => !ov.includes(r));
  const all = [...Y.map(r => ['y', r]), ...ov.map(r => ['o', r]), ...rest.map(r => ['e', r])], show = C.more ? all : all.slice(0, 8 + Y.length);
  const gen = r => r.gen ? `Wi-Fi ${r.gen}` : 'Older';
  const row = r => `<div class="nr" data-k="${esc(r.k)}"><span class="nm${r.yours ? '' : ' sen'}${r.name || r.yours ? '' : ' hid'}">${r.yours ? `${esc(r.yours)}<i class="sen">${esc(r.name || 'Hidden network')}</i>` : `${esc(r.name || 'Hidden network')}${r.extra ? `<i>+${r.extra} hidden name${r.extra > 1 ? 's' : ''}</i>` : ''}`}</span>
      <span class="c">${esc(r.ch)}</span><span class="w">${esc(r.width_mhz)} MHz</span>
      <span class="sg"><span class="bar"><b style="width:${Math.max(4, Math.min(100, (r.signal_dbm + 95) / 60 * 100))}%"></b></span><span class="n">${dbm(r.signal_dbm)} dBm</span></span>
      <span class="g">${gen(r)}</span><span class="m">Channel ${esc(r.ch)}, ${esc(r.width_mhz)} MHz, ${gen(r)}</span></div>`;
  let h = '', g = '';
  show.forEach(([k, r]) => { if (k !== g) { g = k; h += `<div class="grp">${k === 'y' ? `Your access points (${Y.length})` : k === 'o' ? `Overlap your channel (${ov.length})` : `Elsewhere on ${b} GHz (${rest.length})`}</div>`; } h += row(r); });
  put('chNets', `<div class="th"><h2>Networks nearby</h2><span class="note">${N.length ? `${plural(N.length, 'router')} nearby, loudest first` : 'No other routers'}</span></div>
    <div class="ntab"><div class="hd"><span>Name</span><span>Channel</span><span>Width</span><span>Signal at your ${L.box()}</span><span>Generation</span></div>${h}</div>
    ${all.length > 8 + Y.length ? `<button class="btn2 ghost more" id="chMore">${C.more ? 'Show fewer' : `Show all ${all.length}`}</button>` : ''}`);
}

/* ---------- page ---------- */
function message(title, sub) {
  put('chChips', ''); put('chMine', ''); put('chNets', '');
  $('chMine').hidden = $('chNets').hidden = true;
  put('chSpec', `<div class="th"><h2>Wi-Fi channels</h2></div><div class="wait"><div class="xbig">${title}</div><div class="sub">${sub}</div></div>`);
}
function paint() {
  if (!$('v-channels') || !$('v-channels').classList.contains('on')) return;
  const LD = L.D(), d = obj(C.data);
  if (LD && LD.has && !LD.has('wifi')) return (LD.apRadios || []).length   // (no Wi-Fi of its own; its access points share theirs)
    ? message('This ' + L.box() + ' has no Wi-Fi of its own', 'Nearby networks can only be read by this ' + L.box() + '’s own radios, and it has none. The channels your access points use, and any clash between them, are on the <a href="#" data-apgo="">Access points</a> page.')
    : message('No Wi-Fi on this ' + L.box() + '', esc(LD.why('wifi')));
  if (!C.data) return message(C.err ? 'Could not read the channels' : 'Reading the channels…', esc(C.err || 'This takes a few seconds.'));
  if (d.unsupported) return message('Not available on this ' + L.box() + '', 'Its Wi-Fi driver does not report the networks around it.');
  if (d.error && !radios().length) return message('Could not read the channels', esc(d.error));
  if (!radios().length) return message('Reading the channels…', 'This takes a few seconds.');
  // a radio restarting for a change is missing until it is back: hold its band
  const ch = change(), away = ch && settling(ch) && !radio(ch.band) ? ch.band : null;
  const bands = ['5', '2.4'].filter(b => radio(b) || b === away);
  if (!bands.includes(C.band)) C.band = bands[0];
  if (C.band === away) {
    put('chChips', bands.length > 1 ? bands.map(k => `<button class="chip${C.band === k ? ' on' : ''}" data-chband="${k}" aria-pressed="${C.band === k}">${k} GHz</button>`).join('') : '');
    $('chMine').hidden = $('chNets').hidden = true; put('chMine', ''); put('chNets', '');
    return put('chSpec', `<div class="th"><h2>${away} GHz channels nearby</h2></div><div class="wait"><div class="xbig">The ${away} GHz radio is restarting</div><div class="sub">${ch.restore ? 'To restore its set width.' : `To move to ${away === '5' ? `${span(chans(away, ch.ch, ch.width))} at ${ch.width} MHz` : `channel ${ch.ch}`}.`} Back ${soon(ch)}; this page updates by itself.</div></div>`);
  }
  $('chMine').hidden = $('chNets').hidden = false;
  put('chChips', bands.length > 1 ? bands.map(k => `<button class="chip${C.band === k ? ' on' : ''}" data-chband="${k}" aria-pressed="${C.band === k}">${k} GHz</button>`).join('') : '');
  const R = radio(C.band);
  drawSpec(R); drawMine(R); drawNets(R);
}
// called by app.js on every refresh while the page is open: fresh data every 30 s
function draw() {
  const want = window.LK.chanBand; if (want) { window.LK.chanBand = null; C.band = want; C.more = false; }
  const c = change();
  if (Date.now() - C.at > (c && settling(c) ? 8000 : 30000)) poll();
  paint();
}
document.addEventListener('click', e => {
  const t = e.target; if (!t.closest || !t.closest('#v-channels')) return;
  const c = t.closest('[data-chband]'); if (c) { C.band = c.dataset.chband; C.more = false; C.hi = null; return paint(); }
  if (t.closest('#chMore')) { C.more = !C.more; return paint(); }
  const u = t.closest('[data-chuse]:not([disabled]):not([aria-disabled])'); if (u) { const [ch, w] = u.dataset.chuse.split('|'); return change1(w ? { ch: +ch, width: +w } : { ch: +ch }); }
  if (t.closest('[data-chrestore]:not([disabled]):not([aria-disabled])')) return change1({ restore: true });
  const w = t.closest('[data-chwait]'); if (w) return toast(`${w.dataset.tip}.`);
});
// pointing at a neighbour in the table outlines it in the chart
document.addEventListener('pointerover', e => {
  if (!e.target.closest || !e.target.closest('#chNets')) { if (C.hi) { C.hi = null; paint(); } return; }
  const r = e.target.closest('#chNets .nr'), k = r ? r.dataset.k : null; if (k !== C.hi) { C.hi = k; paint(); }
});
addEventListener('resize', () => { if (C.data) paint(); });
window.LK_CHAN = { draw, data: () => C.data };
})();
