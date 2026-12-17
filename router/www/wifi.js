/* lookout Wi-Fi coverage: walk to a room with your phone, tap the room, and the router takes
   ten one-second readings of how strongly it hears the phone (api op=wifi). The median is
   saved per room and band in data/wifi.json. Readings are the router's side of the link, so
   rooms compare fairly only when measured with the same phone. */
(() => {
const L = window.LK; if (!L) return;
// where this box answers on the home network (its own address, not the main router's)
const addr = () => { const d = L.D(), ip = d && d.router && d.router.lan_ip; return `${ip || location.hostname}:${ip ? 8080 : location.port || 80}`; };
const { $, esc, arr, obj, si, pcols, toast } = window.LOOKOUT_KIT, { call, say } = window.LOOKOUT_CALL;
const W = { data: null, at: 0, busy: false, saving: false, revision: 0, err: '', cur: null, meas: null, adding: false, sig: '' };
const N = 10;                         // readings per measurement, one a second
const GOOD = -67;                     // a common "good for video calls" line for Wi-Fi signal
const pos = d => Math.max(0, Math.min(1, (d + 90) / 60));
const ZN = [[-90, -75, 'Poor'], [-75, -67, 'Weak'], [-67, -55, 'Good'], [-55, -30, 'Excellent']];
const st = d => d >= -55 ? ['ok', 'Excellent'] : d >= -67 ? ['ok', 'Good'] : d >= -75 ? ['slow', 'Weak'] : ['drop', 'Poor'];
const med = a => { const s = a.slice().sort((x, y) => x - y), m = s.length >> 1; return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2; };
const dbm = d => `−${Math.abs(Math.round(d))}`;
// a request that failed: say why, unless it was a sign-in (the sign-in box is already showing)
const apNm = id => { const D = L.D(), n = D && D.nodeById && D.nodeById[id]; return n ? n.name : 'an access point'; };
const failed = (f, what) => { const t = say(f); if (t) toast(`${what} ${t}`, 'bad'); };
const rooms = () => arr(obj(W.data).rooms).filter(r => r && r.n);
const devName = mac => { const D = L.D(), d = D && D.byMac && D.byMac[mac]; return d ? d._c.label : 'this device'; };
const ssidOf = band => { const D = L.D(), r = D && arr(D.radios).find(x => String(x.band) === String(band)); return r ? r.ssid : ''; };

/* ---------- data ---------- */
async function poll() {
  if (W.busy || W.saving || W.adding || W.meas) return;
  const revision = W.revision;
  W.busy = true;
  try {
    const data = await call('x', 'wifi');
    if (revision !== W.revision) return;
    W.data = data; W.err = '';
  } catch (f) { if (revision !== W.revision || f.kind === 'auth') return; W.err = say(f); }
  finally { W.busy = false; }
  W.at = Date.now(); paint(false);
}
async function changeRooms(op, args) {
  // A read started before this edit must not replace its result. Writes return rooms, not the live link.
  W.revision++; W.saving = true;
  try {
    const data = await call('x', op, args);
    W.data = { ...W.data, rooms: data.rooms }; W.err = ''; W.at = Date.now();
  } finally { W.saving = false; }
}
async function measure() {
  const room = W.cur; if (!room || W.meas) return;
  W.revision++;
  W.meas = { room, s: [], tx: [], n: 0, t0: Date.now() }; paint(true);
  for (let i = 0; i < N && W.meas; i++) {
    const t = Date.now();
    try { const r = await call('x', 'wifi'); W.data = r; const s = r.sta;
      if (s && s.sig) {
        if (W.meas.band != null && (String(s.band) !== String(W.meas.band) || r.mac !== W.meas.dev || (s.node || null) !== W.meas.node)) {
          W.meas = null;
          toast('Phone switched Wi-Fi band or access point during measurement. Try again.', 'bad');
          return paint(true);
        }
        W.meas.s.push(s.sig); if (s.link) W.meas.tx.push(s.link);
        if (W.meas.band == null) { W.meas.band = s.band; W.meas.dev = r.mac; W.meas.node = s.node || null; W.meas.p0 = [s.txp, s.txr]; }
        W.meas.p1 = [s.txp, s.txr];
      } }
    catch (f) { if (f.kind === 'auth') { W.meas = null; return paint(true); } }
    W.meas.n = i + 1; paint(true);
    await new Promise(r => setTimeout(r, Math.max(0, 1000 - (Date.now() - t))));
  }
  const m = W.meas; W.meas = null;
  if (!m || m.s.length < 5) { toast(m ? `Couldn't measure: ${(L.D() && L.D().apRadios.length) ? `neither the ${L.box()} nor an access point` : `the ${L.box()} didn't`} hear${(L.D() && L.D().apRadios.length) ? 'd' : ''} this device. Open lookout over home Wi-Fi at ${addr()}.` : 'Measurement stopped', 'bad'); return paint(true); }
  const dp = m.p1 && m.p0 && m.p1[0] - m.p0[0], dr = m.p1 && m.p0 && m.p1[1] - m.p0[1];
  const rt = dp > 20 ? Math.round(Math.max(0, Math.min(100, dr / dp * 100)) * 10) / 10 : null;   // too few packets sent = no retry figure
  try { await changeRooms('wifi_save', { room, band: m.band, sig: med(m.s), link: m.tx.length ? med(m.tx) : null, rt, dev: m.dev, ...(m.node ? { node: m.node } : {}) });
    toast(`Saved ${room}: ${dbm(med(m.s))} dBm on ${m.band} GHz`); }
  catch (f) { failed(f, "Couldn't save the reading."); }
  paint(true);
}
async function addRoom(n) {
  n = n.trim().slice(0, 32); W.adding = false;
  if (!n) return paint(true);
  if (rooms().some(r => r.n === n)) { W.cur = n; return paint(true); }
  const inp = $('wRoomIn'); if (inp) inp.disabled = true;
  try { await changeRooms('wifi_save', { room: n, only: true, band: '5', sig: -50 }); W.cur = n; }
  catch (f) { failed(f, "Couldn't add the room."); }
  paint(true);
}
async function delRoom(n) {
  try { await changeRooms('wifi_del', { room: n }); if (W.cur === n) W.cur = null; toast(`Removed ${n}`); }
  catch (f) { failed(f, "Couldn't remove the room."); }
  paint(true);
}

/* ---------- advice ---------- */
const bestFast = r => r.c && (!r.a || r.c.sig >= r.a.sig) ? { r: r.c, nm: '6 GHz' } : r.a ? { r: r.a, nm: '5 GHz' } : null;
function advice(R) {
  const good = R.filter(r => { const f = bestFast(r); return f && f.r.sig >= GOOD && !(f.r.rt != null && f.r.rt >= 15); }), out = [];
  const s24 = ssidOf('2.4');
  if (good.length) out.push(['ok', good.map(r => r.n).join(', '), good.some(r => r.c && r.c.sig >= GOOD) ? 'Full speed on 5 or 6 GHz. Nothing to do.' : 'Full speed on 5 GHz. Nothing to do.']);
  R.forEach(r => {
    const b = r.b, bf = bestFast(r), hi = bf && bf.r, hiNm = bf && bf.nm;
    if (hi && hi.sig >= GOOD && hi.rt != null && hi.rt >= 15) out.push(['slow', r.n, `Signal is good but ${Math.round(hi.rt)}% of packets had to be resent. That points to interference (a microwave, a neighbour on the same channel), not distance.`]);
    else if (hi && hi.sig < GOOD && b && b.sig >= GOOD) out.push(['slow', r.n, `${hiNm} is weak here (${dbm(hi.sig)} dBm). The 2.4 GHz network${s24 ? ` "${s24}"` : ''} is steadier at ${dbm(b.sig)} dBm: use it for devices that stay in this room.`]);
    else if (hi && hi.sig < GOOD && hi.sig >= -75 && !b) out.push(['slow', r.n, `${hiNm} is weak here (${dbm(hi.sig)} dBm). 2.4 GHz reaches further: join${s24 ? ` "${s24}"` : ' the 2.4 GHz network'} and measure again to compare.`]);
    else if ((hi && hi.sig < -75 || !hi && b && b.sig < GOOD) && !(b && b.sig >= GOOD)) out.push(['drop', r.n, `${hi && b ? 'Measured bands are' : 'The signal is'} weak. Expect slow speeds and drops. Moving the ${L.box()} closer, or a mesh point between it and ${r.n.toLowerCase()}, would fix it.`]);
    else if (!hi && b && b.sig >= GOOD) out.push(['ok', r.n, `Good on 2.4 GHz (${dbm(b.sig)} dBm). Measure on 5 GHz too to see if the faster band reaches.`]);
  });
  return out;
}

/* ---------- page ---------- */
function paint(force) {
  if (W.saving || (W.adding && $('wRoomIn'))) return;
  const body = $('wifiBody'); if (!body || !$('v-wifi').classList.contains('on')) return;
  const LD = L.D();
  if (LD && LD.has && !LD.has('wifi')) { W.sig = 'off';
    // (no Wi-Fi of its own, but access points that share theirs: room coverage is measured on this box's Wi-Fi only)
    body.innerHTML = (LD.apRadios || []).length ? `<div class="wait"><div class="xbig">This ${L.box()} has no Wi-Fi of its own</div><div class="sub">Room coverage is measured on its own Wi-Fi. Your access points’ devices and their signal are on the <a href="#" data-apgo="">Access points</a> page.</div></div>`
      : `<div class="wait"><div class="xbig">No Wi-Fi on this ${L.box()}</div><div class="sub">${esc(LD.why('wifi'))}</div></div>`; return; }
  const sta = obj(W.data).sta, R0 = rooms();
  const has6 = (LD && arr(LD.radios).some(r => String(r.band) === '6')) || (sta && String(sta.band) === '6') || R0.some(r => obj(r.r)['6'] && obj(r.r)['6'].sig);
  const sig = JSON.stringify([!!W.data, W.cur, W.meas && W.meas.n, W.adding, W.err, R0, has6, sta && sta.sig, sta && sta.band, sta && sta.link, sta && sta.node]);
  if (!force && sig === W.sig) return; W.sig = sig;
  if (W.cur && !R0.some(r => r.n === W.cur)) W.cur = null;
  if (!W.cur && R0.length && !W.meas) W.cur = R0[0].n;
  if (!W.data) { $('wChips').innerHTML = ''; body.innerHTML = W.err ? `<div class="wait"><div class="xbig">Coverage didn't load</div><div class="sub">${esc(W.err)}</div></div>` : `<div class="wait"><div class="sub">Loading…</div></div>`; return; }
  // room chips
  const chips = R0.map(r => `<button class="chip ${r.n === W.cur ? 'on' : ''}" data-room="${esc(r.n)}" aria-pressed="${r.n === W.cur}">${esc(r.n)}</button>`).join('')
    + (W.adding ? `<input class="chipin" id="wRoomIn" maxlength="32" placeholder="Room name" aria-label="New room name" enterkeyhint="done">` : `<button class="chip add" id="wAdd">+ Add room</button>`);
  $('wChips').innerHTML = chips;
  if (W.adding) { const i = $('wRoomIn'); i.focus(); i.onkeydown = e => { if (!W.adding || e.isComposing) return; if (e.key === 'Enter') addRoom(i.value); if (e.key === 'Escape') { W.adding = false; paint(true); } }; i.onblur = () => setTimeout(() => W.adding && $('wRoomIn') === i && addRoom(i.value), 0); }
  // live reading
  const live = sta && sta.sig, [k, lb] = live ? st(sta.sig) : ['off', ''];
  const cap = live ? `${W.cur ? `<b>${esc(W.cur)}</b><span class="dt">·</span>` : ''}${si(k, 14).replace('<svg', '<svg style="display:inline-block;vertical-align:-2px;margin-right:4px"')}<b>${lb}</b><span class="dt">·</span>${esc(devName(W.data.mac))} on ${esc(sta.band)} GHz${sta.link ? `, ${Math.round(sta.link)} Mbps link` : ''}${sta.node ? `<span class="dt">·</span>measured by ${esc(apNm(sta.node))}, which updates every 10 seconds` : ''}`
    : W.data.mac ? `This device isn't on the ${L.box()}'s Wi-Fi (wired, or joined to ${L.D() && L.D().ap ? 'the main router or another access point' : 'another access point'}). Measure from a phone on home Wi-Fi.`
    : `The ${L.box()} can't tell which device this is. Open lookout on your phone over home Wi-Fi at <b>${esc(addr())}</b>, not through the remote link.`;
  const m = W.meas, prog = m ? m.n / N : 0;
  const R = R0.map(r => ({
    n: r.n,
    c: obj(r.r)['6'] && obj(r.r)['6'].sig ? r.r['6'] : null,
    a: obj(r.r)['5'] && obj(r.r)['5'].sig ? r.r['5'] : null,
    b: obj(r.r)['2.4'] && obj(r.r)['2.4'].sig ? r.r['2.4'] : null,
  }));
  const done = R.filter(r => r.c || r.a || r.b);
  const goodFast = R.filter(r => (r.c && r.c.sig >= GOOD) || (r.a && r.a.sig >= GOOD)).length;
  const nFast = R.filter(r => r.c || r.a).length;
  const devs = new Set(done.flatMap(r => [r.c && r.c.dev, r.a && r.a.dev, r.b && r.b.dev]).filter(Boolean));
  const TD = advice(R);
  const s24 = ssidOf('2.4'), joinTip = `Each band is measured on whichever one the phone is joined to. To measure 2.4 GHz, join ${s24 ? `"${esc(s24)}"` : 'the 2.4 GHz network'} and measure again.`;
  const howTip = `How strongly the ${L.box()} hears this device. A saved reading is the median of ${N} one-second readings. It moves by about ±5 dB with how you hold the phone, so compare rooms measured with the same phone.`;
  const bar = (x, c) => `<div class="bar"><b style="width:${x ? pos(x.sig) * 100 : 0}%;background:${c}"></b><i style="left:${pos(GOOD) * 100}%"></i></div>`;
  const cell = (x, band) => {
    const col = band === '6' ? 'var(--cat-3)' : band === '5' ? 'var(--cat-1)' : 'var(--cat-2)';
    const tip = band === '2.4' ? joinTip : `Join the ${band} GHz network and measure this room to fill it in.`;
    return x ? `<div class="bd"><div class="l1">${si(st(x.sig)[0], 12)}<b>${dbm(x.sig)} dBm</b><span>${st(x.sig)[1]}</span></div>${bar(x, col)}<small>${[x.link ? `${esc(x.link)} Mbps` : '', x.rt != null ? `${esc(x.rt)}% resent` : ''].filter(Boolean).join(' · ') || '&nbsp;'}</small></div>`
      : `<div class="bd na" tabindex="0" data-tip="${esc(tip)}"><div class="l1"><span>Not measured</span></div>${bar(null, '')}<small>&nbsp;</small></div>`;
  };
  body.innerHTML = `
  <div class="card2 a-live">
    <div class="th"><h2>Signal now</h2><span class="note" tabindex="0" data-tip="${esc(howTip)}">as the ${L.box()} hears this device</span></div>
    <div class="hero"><div class="num ${live ? '' : 'na'}">${live ? `${dbm(sta.sig)}<small>dBm</small>` : '—'}</div><div class="cap">${cap}</div></div>
    <div class="gauge"><div class="gbar">${ZN.slice(1).map(([a]) => `<i style="left:${pos(a) * 100}%"></i>`).join('')}</div><div class="mk" ${live ? '' : 'hidden'} style="left:${live ? pos(sta.sig) * 100 : 0}%"></div>
      <div class="ticks">${[-90, -75, -67, -55, -30].map((d, i) => `<i class="${i === 0 ? 't0' : i === 4 ? 't9' : ''}" style="left:${pos(d) * 100}%">${dbm(d)}</i>`).join('')}${ZN.map(([a, b, l]) => `<span class="${live && sta.sig >= a && sta.sig < b ? 'on' : ''}" style="left:${pos(a) * 100}%;width:${(pos(b) - pos(a)) * 100}%">${l}</span>`).join('')}</div></div>
    <div class="meas end">
      <button class="btn2" id="wMeas" ${!W.cur || !live || m ? 'disabled' : ''} data-tip="Stand where you usually use the phone and hold still for ${N} seconds.">${m ? `Measuring ${esc(m.room)}…` : W.cur ? `Measure ${esc(W.cur)}` : 'Add a room to measure'}</button>
      <div class="prog" role="progressbar" aria-label="Measurement progress" aria-valuenow="${m ? m.n : 0}" aria-valuemax="${N}"><b style="width:${prog * 100}%"></b></div>
      <span class="note">${m ? `${m.n} of ${N} s · hold still` : `Takes ${N} s`}</span>
    </div>
  </div>
  <div class="card2 a-rooms${R0.length ? '' : ' wide'}">
    <div class="th"><h2>Rooms</h2>${done.length ? `<div class="r legend">${has6 ? `<span class="lg"><i style="background:var(--cat-3)"></i>6 GHz</span>` : ''}<span class="lg"><i style="background:var(--cat-1)"></i>5 GHz, faster</span><span class="lg"><i style="background:var(--cat-2)"></i>2.4 GHz, reaches further</span><span class="lg"><i class="dsh"></i>Good above ${dbm(GOOD)} dBm</span></div>` : ''}</div>
    ${done.length ? `<div class="xstat"><div class="xbig">${nFast ? `${goodFast} of ${nFast}` : done.length}</div><div class="sub">${nFast ? `${nFast === 1 ? 'room gets' : 'rooms get'} a good ${has6 ? '5 or 6 GHz' : '5 GHz'} signal` : `${done.length === 1 ? 'room measured' : 'rooms measured'} on 2.4 GHz only`}</div></div>
    <div class="pcols rooms end" id="wRooms"></div>`
    : `<div class="wait"><div class="xbig">${R0.length ? 'Nothing measured yet' : 'No rooms yet'}</div><div class="sub">Add the rooms you use, then walk to each one with your phone and tap Measure. Start next to the ${L.box()} so you have a baseline. Advice shows up after the first room is measured.</div></div>`}
  </div>
  ${R0.length ? `<div class="card2 a-read">
    <div class="th"><h2>Saved readings</h2>${devs.size > 1 ? `<span class="note warn" tabindex="0" data-tip="These readings come from ${devs.size} different devices. Rooms compare fairly only when measured with the same phone.">${si('slow', 12)}measured with ${devs.size} devices</span>` : `<span class="note" tabindex="0" data-tip="${esc(howTip)}">median of ${N} readings each</span>`}</div>
    <div class="rl2${has6 ? ' b3' : ''}"><div class="rh"><span>Room</span>${has6 ? `<span><i style="background:var(--cat-3)"></i>6 GHz</span>` : ''}<span><i style="background:var(--cat-1)"></i>5 GHz</span><span><i style="background:var(--cat-2)"></i>2.4 GHz</span><span></span></div>
    ${R.map(r => `<div class="rr${r.n === W.cur ? ' cur' : ''}"><span class="rn">${esc(r.n)}</span>${has6 ? cell(r.c, '6') : ''}${cell(r.a, '5')}${cell(r.b, '2.4')}<button class="icbtn" data-wdel="${esc(r.n)}" aria-label="Remove ${esc(r.n)}" data-tip="Remove ${esc(r.n)}"><svg viewBox="0 0 24 24" aria-hidden="true" style="fill:none;stroke:currentColor;stroke-width:1.6;stroke-linecap:round;stroke-linejoin:round"><path d="M5 7h14M10 7V5h4v2M7 7l1 12h8l1-12"/></svg></button></div>`).join('')}</div>
  </div>` : ''}
  ${TD.length ? `<div class="card2 a-todo">
    <div class="th"><h2>What to do</h2></div>
    <div class="todo">${TD.map(t => `<div class="inset xr">${si(t[0], 18)}<div><b>${esc(t[1])}</b><small>${esc(t[2])}</small></div></div>`).join('')}</div>
  </div>` : ''}`;
  if (done.length) pcols($('wRooms'), R.map(r => {
    const best = Math.max(r.c ? r.c.sig : -99, r.a ? r.a.sig : -99, r.b ? r.b.sig : -99);
    const fastOk = (r.c && r.c.sig >= GOOD) || (r.a && r.a.sig >= GOOD);
    const k2 = fastOk ? 'ok' : best >= GOOD ? 'slow' : (r.c || r.a || r.b) ? st(best)[0] : 'off';
    const pair = has6
      ? [{ v: r.c ? pos(r.c.sig) : null, c: 'var(--cat-3)' }, { v: r.a ? pos(r.a.sig) : null, c: 'var(--cat-1)' }, { v: r.b ? pos(r.b.sig) : null, c: 'var(--cat-2)' }]
      : [{ v: r.a ? pos(r.a.sig) : null, c: 'var(--cat-1)' }, { v: r.b ? pos(r.b.sig) : null, c: 'var(--cat-2)' }];
    const line = (lbl, x) => `${lbl} ${x ? `${dbm(x.sig)} dBm, ${st(x.sig)[1]}${x.link ? `, ${esc(x.link)} Mbps` : ''}${x.rt != null ? `, ${esc(x.rt)}% resent` : ''}` : 'not measured'}`;
    return { pair, ico: si(k2, 14), lb: esc(r.n), cur: r.n === W.cur,
      tip: `<b>${esc(r.n)}</b>${has6 ? `<br>${line('6 GHz', r.c)}` : ''}<br>${line('5 GHz', r.a)}<br>${line('2.4 GHz', r.b)}` };
  }), { thr: pos(GOOD), thrLb: dbm(GOOD) });
}

document.addEventListener('click', e => {
  const t = e.target; if (!t.closest || !t.closest('#v-wifi')) return;
  if (W.saving || W.meas || W.adding) return;
  const c = t.closest('[data-room]'); if (c) { W.cur = c.dataset.room; return paint(true); }
  if (t.closest('#wAdd')) { W.adding = true; return paint(true); }
  if (t.closest('#wMeas')) return measure();
  const d = t.closest('[data-wdel]'); if (d) return delRoom(d.dataset.wdel);
});
const draw = () => { if (Date.now() - W.at > 2500) poll(); paint(false); };
// keep the live number moving every 2 s while the page is open (only when on the home LAN; remote visitors have no local signal)
setInterval(() => { if ($('v-wifi') && $('v-wifi').classList.contains('on') && !document.hidden && (!W.data || W.data.mac)) poll(); }, 2000);
// data and load: the Radios page (app.js) shows the saved rooms too
window.LK_WIFI = { draw, data: () => W.data, load: poll };
})();
