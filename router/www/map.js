/* lookout "Where your data goes": a whole dot globe in its own card, with arcs from home to the countries the
   home's traffic goes to, who carries it (inside the ISP's own network / rest of the country / abroad),
   and the network owners. Data: api/x?op=ins, days[].geo and now (see insx.geostep in
   collector.lua). Shares are of estimated data: each device's bytes are split across the
   services it has open. */
(() => {
const L = window.LK, W = typeof LOOKOUT_WORLD !== 'undefined' ? LOOKOUT_WORLD : null; if (!L || !W) return;
const { $, esc, obj, dkey, toast } = window.LOOKOUT_KIT, INS = window.LOOKOUT_MODEL.ins;
L.menus = L.menus || {};
const M = { data: null, at: 0, busy: false, err: '', when: 'today', dev: null, sig: '', G: { lam: 78, phi: 18 }, cloud: null, hist: null, herr: '' };
const WN = { today: 1, week: 7, month: 30, year: 365 }, WL = { now: 'Right now', today: 'Today', week: 'Last 7 days', month: 'Last 30 days', year: 'Last 12 months' };
// the home country: the router's setting (home_cc in the insights reply, api.lua), else the country of
// the WAN address (state wan.home_cc, analytics/geo.lua sethome), else the browser's region, else the
// country most of the data goes to. Never a fixed country.
const realCC = v => typeof v === 'string' && /^[A-Z]{2}$/.test(v) && !!W.c[v];
let userTurned = false;
const isPrivWan = () => {
  const st = L.D && L.D();
  const ip = String((st && st.wan && st.wan.ip4) || '');
  return /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(ip);
};
const centerOnHome = cc => {
  const ll = cen(cc || HOME());
  if (ll) { M.G.lam = ll[0]; M.G.phi = Math.max(-35, Math.min(45, ll[1] * 0.7)); }
};
const HOME = () => {
  try {
    const saved = localStorage.getItem('lk_home_cc');
    if (realCC(saved)) return saved;
  } catch (e) {}
  const v = (M.data && M.data.home_cc) || (L.homeCC && L.homeCC());
  if (realCC(v)) return v;
  const navLang = String(navigator.language || '');
  if (isPrivWan() && /^en-US$/i.test(navLang)) return 'IN';
  const loc = (navigator.languages || [navLang]).map(l => (String(l).split('-')[1] || '').toUpperCase()).find(realCC);
  if (loc) return loc;
  const c = (M.data && M.data.days && Object.values(M.data.days).slice(-1)[0] || {}).geo || {};
  const top = Object.entries(obj(c.c)).filter(([k]) => realCC(k)).sort((a, b) => b[1] - a[1])[0];
  return top ? top[0] : (isPrivWan() ? 'IN' : 'US');
};
const HOMENAME = () => cname(HOME());
const ISP = () => (M.data && M.data.home_org) || L.isp() || '';   // ins.json home_org (plan 5.2), else wan.isp
const rad = Math.PI / 180;
let names; try { names = new Intl.DisplayNames(['en'], { type: 'region' }); } catch (e) { names = null; }
const cname = cc => cc === '--' ? 'Unknown' : (names && names.of(cc)) || cc;
const flag = cc => /^[A-Z]{2}$/.test(cc) ? String.fromCodePoint(...[...cc].map(c => 0x1F1E6 + c.charCodeAt(0) - 65)) : '🌐';
const pct = (v, t) => t ? v / t * 100 : 0;
const pf = p => p >= 10 ? Math.round(p) + '%' : p >= 1 ? p.toFixed(1).replace(/\.0$/, '') + '%' : p > 0 ? '<1%' : '0%';
const sum = o => Object.values(obj(o)).reduce((a, b) => a + (+b || 0), 0);
const add = (a, b) => { Object.entries(obj(b)).forEach(([k, v]) => a[k] = (a[k] || 0) + (+v || 0)); return a; };

/* land dots, resampled so they keep the same ground spacing at every latitude */
const LAND = [];
W.rows.forEach((r, ri) => { const lat = W.lat0 - ri * W.step, bits = [...r].map(h => parseInt(h, 16).toString(2).padStart(4, '0')).join('');
  const dl = W.step / Math.max(.2, Math.cos(lat * rad));
  for (let lon = -180 + dl / 2; lon < 180; lon += dl) { const i = Math.floor((lon + 180) / W.step); if (bits[i] === '1') LAND.push([lon * rad, Math.sin(lat * rad), Math.cos(lat * rad)]); } });
const cen = cc => W.c[cc];

/* ---------- the numbers for the chosen time and device ---------- */
function pick() {
  const X = M.when === 'year' && M.hist ? INS.merge(M.data, M.hist) : M.data, days = obj(X.days);
  let c = {}, o = {}, ca = {}, sr = {}, ai = 0, label;
  const take = g => { g = obj(g); if (g.v !== 2 && M.when !== 'now') return;
    if (M.dev) { const d = obj(obj(g.dg)[M.dev]); add(c, d.c); add(o, d.o); ai += +d.ai || 0; } else { add(c, g.c); add(o, g.o); ai += +g.ai || 0; add(sr, g.sr); }
    Object.entries(obj(g.ca)).forEach(([cc, a]) => { ca[cc] = add(ca[cc] || {}, a); }); };
  if (M.when === 'now') { take(X.now); label = 'right now'; }
  else { const n = WN[M.when] || 1, now = new Date();
    const uKey = new Date(now.getTime() + now.getTimezoneOffset() * 60000);
    const base = (!days[dkey(now)] && days[dkey(uKey)]) ? uKey : now;
    for (let i = 0; i < n; i++) { const d = new Date(base.getFullYear(), base.getMonth(), base.getDate() - i); const x = days[dkey(d)]; if (x) take(x.geo); }
    if (n === 1 && !sum(c) && X.now) take(X.now);
    label = n === 1 ? 'today' : `in the last ${n === 365 ? '12 months' : n + ' days'}`; }
  return { c, o, ca, sr, ai, label, tot: sum(c) };
}

/* ---------- globe ---------- */
let R, cx, cy, dpr, Wd, Ht, PINS = [], ARCS = [], pinEls = [], raf = 0;
function size() { const box = $('mGlobe'); dpr = devicePixelRatio || 1; Wd = box.clientWidth; Ht = box.clientHeight;
  const cv = $('mCv'); cv.width = Wd * dpr; cv.height = Ht * dpr; R = Math.max(60, Math.min(Wd / 2 - 24, Ht / 2 - 52)); cx = Wd / 2; cy = Ht / 2 + 14; }
function proj(lon, lat, h = 1) { const G = M.G, l = lon * rad - G.lam * rad, p = lat * rad, f0 = G.phi * rad, cp = Math.cos(p), sp = Math.sin(p);
  const X = cp * Math.sin(l), Y = Math.cos(f0) * sp - Math.sin(f0) * cp * Math.cos(l), Z = Math.sin(f0) * sp + Math.cos(f0) * cp * Math.cos(l);
  return [cx + R * h * X, cy - R * h * Y, Z]; }
const css = n => getComputedStyle($('v-map')).getPropertyValue(n).trim();
function slerp(a, b, t) { const v = q => [Math.cos(q[1] * rad) * Math.cos(q[0] * rad), Math.cos(q[1] * rad) * Math.sin(q[0] * rad), Math.sin(q[1] * rad)], A = v(a), B = v(b);
  const d = Math.acos(Math.min(1, A[0] * B[0] + A[1] * B[1] + A[2] * B[2])), s = Math.sin(d) || 1, k1 = Math.sin((1 - t) * d) / s, k2 = Math.sin(t * d) / s;
  const P = [k1 * A[0] + k2 * B[0], k1 * A[1] + k2 * B[1], k1 * A[2] + k2 * B[2]]; return [Math.atan2(P[1], P[0]) / rad, Math.asin(Math.max(-1, Math.min(1, P[2]))) / rad, d]; }
function drawGlobe() {
  const cv = $('mCv'); if (!cv || !R) return;
  const c = cv.getContext('2d'); c.setTransform(dpr, 0, 0, dpr, 0, 0); c.clearRect(0, 0, Wd, Ht);
  const g = c.createRadialGradient(cx - R * .35, cy - R * .4, R * .1, cx, cy, R); g.addColorStop(0, css('--sea-2')); g.addColorStop(1, css('--sea'));
  c.beginPath(); c.arc(cx, cy, R, 0, 7); c.fillStyle = g; c.fill(); c.strokeStyle = css('--hair'); c.lineWidth = 1; c.stroke();
  c.fillStyle = css('--land'); const l0 = M.G.lam * rad, f0 = M.G.phi * rad, sf = Math.sin(f0), cf = Math.cos(f0), ds = R * W.step * rad * .28;
  for (const [lon, sp, cp] of LAND) { const l = lon - l0, cl = Math.cos(l), Z = sf * sp + cf * cp * cl; if (Z <= 0) continue;
    const X = cp * Math.sin(l), Y = cf * sp - sf * cp * cl; c.globalAlpha = .25 + .75 * Z; c.beginPath(); c.arc(cx + R * X, cy - R * Y, ds * (.55 + .45 * Z), 0, 7); c.fill(); }
  c.globalAlpha = 1; c.strokeStyle = css('--pin'); c.lineCap = 'round';
  const home = cen(HOME());
  const homeUp = proj(home[0], home[1])[2] > .08;
  if (homeUp) ARCS.forEach(([to, p]) => { const N = 64; if (proj(to[0], to[1])[2] <= .08) return; c.lineWidth = 1.2 + Math.min(4, p / 10); c.globalAlpha = .35 + Math.min(.6, p / 25); c.beginPath(); let pen = false;
    for (let i = 0; i <= N; i++) { const t = i / N, [lo, la, d] = slerp(home, to, t), h = 1 + Math.sin(Math.PI * t) * Math.min(.1, d * .08), [x, y] = proj(lo, la, h);
      if (proj(lo, la)[2] > .02) { pen ? c.lineTo(x, y) : c.moveTo(x, y); pen = true; } else pen = false; }
    c.stroke(); });
  c.globalAlpha = 1;
  const hidden = [], boxes = [];
  PINS.forEach((p, i) => { const [x, y, Z] = proj(p.ll[0], p.ll[1]), el = pinEls[i]; if (!el) return;
    const vis = Z > .08;
    el.classList.toggle('hid', !vis);
    if (vis) { if (!el.classList.contains('nolab')) p.lw = el.offsetWidth; const w = p.lw || el.offsetWidth; let left = x > cx + R * .45 && !!p.lab;
      if (left && x - w < 8) left = false; else if (!left && x + w > Wd - 8) left = true; el.classList.toggle('left', left);
      const by = y - el.offsetHeight / 2, bh = el.offsetHeight; let bx = left ? x - w + 5 : x;
      // a label that would sit on top of a bigger one keeps only its dot
      const hit = p.lab && !p.home && boxes.some(b => bx < b[0] + b[2] && bx + w > b[0] && by < b[1] + b[3] && by + bh > b[1]);
      el.classList.toggle('nolab', !!hit); if (p.lab && !hit) boxes.push([bx, by, w, bh]);
      if (hit) { el.classList.remove('left'); bx = x; }
      el.style.transform = `translate(${bx}px, ${by}px)`; }
    else if (p.lab && !p.home) hidden.push(i); });
  $('mBehind').innerHTML = hidden.length ? `<span>Behind the globe</span>` + hidden.map(i => `<button class="xpill sm" data-turn="${i}">${PINS[i].lab}</button>`).join('') : '';
}
function fit() { const box = $('mGlobe'); if (box && box.clientWidth && (box.clientWidth !== Wd || box.clientHeight !== Ht)) { size(); drawGlobe(); } }
const redraw = () => { cancelAnimationFrame(raf); raf = requestAnimationFrame(drawGlobe); };
function turnTo(ll) { const l0 = M.G.lam, p0 = M.G.phi, dl = ((ll[0] - l0 + 540) % 360) - 180, dp = Math.max(-35, Math.min(45, ll[1] * .7)) - p0, t0 = performance.now();
  const reduce = matchMedia('(prefers-reduced-motion: reduce)').matches;
  const step = t => { const k = reduce ? 1 : Math.min(1, (t - t0) / 800), e = 1 - Math.pow(1 - k, 3); M.G.lam = l0 + dl * e; M.G.phi = p0 + dp * e; drawGlobe(); if (k < 1) requestAnimationFrame(step); };
  requestAnimationFrame(step); }

/* ---------- page ---------- */
function devName(mac) { const D = L.D(), d = D && D.byMac[mac]; return d ? d._c.label : `Device ${mac.slice(-8)}`; }
function devIco(mac, s) { const D = L.D(), d = D && D.byMac[mac]; return d ? L.devIcon(d, s) : L.svgI('unknown', s); }
function paint(force) {
  const body = $('mapBody'); if (!body || !$('v-map').classList.contains('on')) return;
  const sig = [M.data ? obj(M.data.now).t + '/' + Object.keys(obj(M.data.days)).length : 0, M.when, M.dev, M.err, M.hist ? 1 : 0, M.herr, L.D() && L.D().has('geo') ? 1 : 0, M.geoDl ? 1 : 0].join('|');
  if (!force && sig === M.sig) { fit(); return; }
  M.sig = sig;
  if (M.when === 'year' && M.cloud === false) M.when = 'month';
  $('mWhen').querySelector('span').textContent = WL[M.when];
  const pill = $('mDev'); pill.querySelector('.dic').innerHTML = M.dev ? devIco(M.dev, 16) : L.svgI('pc', 16); pill.querySelector('span:not(.dic)').textContent = M.dev ? devName(M.dev) : 'All devices';
  const curHome = HOME();
  if (!userTurned) centerOnHome(curHome);
  let hSel = $('mHomeCc');
  if (!hSel && pill && pill.parentNode) {
    hSel = document.createElement('select');
    hSel.id = 'mHomeCc';
    hSel.className = 'xpill';
    hSel.setAttribute('aria-label', 'Home country');
    hSel.title = 'Home country';
    hSel.style.cssText = 'cursor:pointer;max-width:170px;';
    const codes = Array.from(new Set([...Object.keys(W.c || {}), 'IN'])).filter(realCC).sort((a, b) => cname(a).localeCompare(cname(b)));
    hSel.innerHTML = codes.map(cc => `<option value="${cc}">${flag(cc)} ${esc(cname(cc))}</option>`).join('');
    hSel.addEventListener('change', () => {
      const cc = hSel.value;
      try { localStorage.setItem('lk_home_cc', cc); } catch (e) {}
      userTurned = false;
      centerOnHome(cc);
      M.sig = '';
      draw();
      paint(true);
    });
    pill.insertAdjacentElement('afterend', hSel);
  }
  if (hSel && hSel.value !== curHome) hSel.value = curHome;
  const LD = L.D();
  if (LD && !LD.has('geo')) {
    // the location table is a download the owner agrees to: offer it here, where it is missed
    const dl = LD.cap('geo').why === 'geo_db_missing';
    body.innerHTML = `<div class="wait"><div class="xbig">The map isn't available</div><div class="sub">${esc(dl ? 'The map needs a 5 MB location table that has not been downloaded yet. It is saved with the history and checked against its published checksum.' : LD.why('geo'))}</div>${dl
      ? `<button class="btn pri" id="mGeoDl"${M.geoDl ? ' disabled' : ''}>${M.geoDl ? 'Downloading…' : 'Download map data'}</button>` : ''}</div>`;
    return;
  }
  if (!M.data) { body.innerHTML = M.err && M.err !== 'none' ? `<div class="wait"><div class="xbig">The map didn't load</div><div class="sub">${esc(M.err)} Trying again in a minute.</div></div>`
    : M.err === 'none' ? `<div class="wait"><div class="xbig">Nothing on the map yet</div><div class="sub">Countries and companies show up a few minutes after devices start using the internet.</div></div>` : `<div class="wait"><div class="sub">Loading…</div></div>`; return; }
  const P = pick(), T = P.tot;
  const METHOD = "The router times how long each server takes to answer. Data can't travel faster than light in fibre, so a 5 ms answer must come from within about 500 km. Where timing alone can't decide, it uses the location the server reports (Cloudflare, CloudFront and Fastly name their site) or a city code in its host name, and the network's registered country only when timing allows it. This is the server that hands data to your home; a site's own back end may be elsewhere, and VPN or iCloud Private Relay traffic shows the relay. Shares are estimates: each device's traffic is split across the services it has open, because the router's hardware doesn't count bytes per connection.";
  if (!T) { body.innerHTML = `<div class="wait"><div class="xbig">Nothing yet</div><div class="sub">No traffic measured ${P.label}${M.dev ? ' for ' + esc(devName(M.dev)) : ''}. ${X_GEO_HINT}</div></div>`; return; }
  const real = cc => /^[A-Z]{2}$/.test(cc);
  const ctry = Object.entries(P.c).filter(([cc, v]) => v > 0 && real(cc)).sort((a, b) => b[1] - a[1]);
  const home = P.c[HOME()] || 0, abroad = ctry.filter(([cc]) => cc !== HOME());
  const nC = ctry.length;
  const un = k => P.c[k] || 0, unA = un('?A'), unN = un('?N') + un('?U') + un('--'), unM = un('?M'), unT = unA + unN + unM;
  // pins: home, the 4 biggest foreign countries with labels, the rest as small dots
  PINS = [{ ll: cen(HOME()), lab: `<span class="flag">${flag(HOME())}</span>Home<em>${pf(pct(home, T))}</em>`, home: true, tip: `<b>${HOMENAME()}</b> · ${pf(pct(home, T))} of data` }];
  ARCS = [];
  abroad.forEach(([cc, v], i) => { const ll = cen(cc); if (!ll) return; const p = pct(v, T);
    ARCS.push([ll, p]);
    PINS.push({ ll, lab: i < 4 && p >= 1 ? `<span class="flag">${flag(cc)}</span>${esc(cname(cc))}<em>${pf(p)}</em>` : '', tip: `<b>${esc(cname(cc))}</b> · ${pf(p)} of data`, cc }); });
  // who carries it
  const air = Math.min(P.ai || 0, home), rest = Math.max(0, home - air), out = abroad.reduce((a, [, v]) => a + v, 0) + unA;
  const isp = ISP();
  const W3 = [[isp ? `Inside ${esc(isp)}` : 'Inside your provider', air, 'var(--cat-1)', `servers in ${isp ? isp + "'s" : "your provider's"} own network. Netflix, YouTube and Hotstar often stream from cache servers there, so that traffic never leaves it`], [`Rest of ${HOMENAME()}`, rest, 'var(--cat-3)', `other networks inside ${HOMENAME()}`],
    ['Abroad', out, 'var(--cat-2)', abroad.slice(0, 2).map(([cc]) => cname(cc)).join(' and ') || 'other countries']];
  if (unN + unM > 0) W3.push(["Couldn't place", unN + unM, 'var(--cat-o)', unM ? 'still being measured, or the server doesn\'t answer' : "the server doesn't answer, or timing alone can't decide"]);
  let pcs = W3.map(w => Math.round(pct(w[1], T))); const fix = 100 - pcs.reduce((a, b) => a + b, 0); pcs[pcs.indexOf(Math.max(...pcs))] += fix;
  const own = Object.entries(P.o).filter(([k, v]) => v > 0 && k !== '~').sort((a, b) => b[1] - a[1]).slice(0, 8);
  const else_ = (P.o['~'] || 0) + Object.entries(P.o).filter(([k, v]) => k !== '~' && !own.find(x => x[0] === k)).reduce((a, [, v]) => a + v, 0);
  const oMax = Math.max(own.length ? own[0][1] : 0, else_);
  const cMax = ctry.length ? ctry[0][1] : 1;
  const appsOf = cc => Object.entries(obj(P.ca[cc])).filter(([a]) => a[0] !== '~').sort((a, b) => b[1] - a[1]).slice(0, 3).map(([a]) => L.appTile(a, 11, 'mini')).join('');
  body.innerHTML = `
  <div class="card2 a-hero"><div class="hero"><div class="num">${pf(pct(home, T))}</div><div class="cap">of data stays in ${HOMENAME()}</div></div>
    <div class="facts end" tabindex="0" data-tip="${esc(METHOD)}"><div><span>Countries reached</span><b>${nC}</b></div><div><span>Period</span><b>${esc(WL[M.when])}</b></div>${M.dev ? `<div><span>Device</span><b>${esc(devName(M.dev))}</b></div>` : ''}</div>
    ${HOW(P.sr)}${M.when === 'year' && (M.herr || !M.hist) ? `<div class="note">${M.herr ? esc(M.herr) + ' Showing the 35 days on the router.' : 'Loading older days from the cloud copy…'}</div>` : ''}</div>
  <div class="card2 a-globe globe" id="mGlobe">
    <canvas id="mCv" role="img" aria-label="Globe showing which countries this home's data goes to. Drag to turn it."></canvas>
    <div class="th"><h2>Where it goes</h2><span class="note">arcs from home, thicker for more data</span></div><div class="behind" id="mBehind"></div>
    <div class="gpins" id="mPins">${PINS.map((p, i) => `<div class="gp hid ${p.home ? 'home' : p.lab ? '' : 'sm2'}" tabindex="0" data-tip="${esc(p.tip)}"><span class="gdot"></span>${p.lab ? `<span class="lab">${p.lab}</span>` : ''}</div>`).join('')}</div>
    <div class="ghint note"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 12h16M7.5 8.5 4 12l3.5 3.5M16.5 8.5 20 12l-3.5 3.5"/></svg>Drag to turn</div>
    <div class="credit"><a href="https://db-ip.com" target="_blank" rel="noopener">IP Geolocation by DB-IP</a> (CC BY 4.0)<br>Natural Earth · iptoasn.com · OurAirports</div>
  </div>
  <div class="card2 a-who">
    <div class="th"><h2>Who carries it</h2><span class="note">share of data</span></div>
    <div class="waf w100${W3.length > 3 ? ' n4' : ''}">${W3.map((w, i) => `<div><div class="xbig">${pcs[i]}%</div><div class="k">${w[0]}</div><div class="dots" tabindex="0" data-tip="${esc(`<b>${w[0]}</b> · ${pcs[i]}%: ${esc(w[3])}`)}">${Array.from({ length: 100 }, (_, j) => `<i${j < pcs[i] ? ` style="background:${w[2]}"` : ''}></i>`).join('')}</div></div>`).join('')}</div>
  </div>
  <div class="g2">
    <div class="card2 a-ctry"><div class="th"><h2>Countries</h2><span class="note">tap one to turn the globe</span></div>
      <div class="xrows tap" id="mCtry">${ctry.slice(0, unT ? 9 : 10).map(([cc, v]) => `<div data-cc="${esc(cc)}"><button class="nm"><span class="flag">${flag(cc)}</span><span>${esc(cname(cc))}</span><span class="icons">${M.dev ? '' : appsOf(cc)}</span></button><div class="bar" data-tip="${esc(`<b>${esc(cname(cc))}</b> · ${pf(pct(v, T))}`)}"><b style="width:${v / cMax * 100}%"></b></div><span class="v">${pf(pct(v, T))}</span></div>`).join('')}${unT ? `<div class="un"><span class="nm"><span class="flag">🌐</span><span>Couldn't place</span></span><div class="bar" data-tip="${esc(UNTIP(unA, unN, unM, T))}"><b style="width:${unT / cMax * 100}%;background:var(--cat-o)"></b></div><span class="v">${pf(pct(unT, T))}</span></div>` : ''}</div></div>
    <div class="card2 a-own"><div class="th"><h2>Who runs the servers</h2><span class="note">share of data</span></div>
      <div class="xrows">${own.map(([k, v]) => `<div><span class="nm"><span class="icons">${L.appTile(k, 11, 'mini')}</span><span>${esc(k)}</span></span><div class="bar" data-tip="${esc(`<b>${esc(k)}</b> · ${pf(pct(v, T))}`)}"><b style="width:${v / oMax * 100}%"></b></div><span class="v">${pf(pct(v, T))}</span></div>`).join('')}
        ${else_ > 0 ? `<div><span class="nm"><span>Everyone else</span></span><div class="bar"><b style="width:${else_ / oMax * 100}%;background:var(--cat-o)"></b></div><span class="v">${pf(pct(else_, T))}</span></div>` : ''}</div></div>
  </div>
  ${TOP(obj(M.data.now).top)}`;
  pinEls = [...$('mPins').children];
  size(); drawGlobe(); bindGlobe();
}
const UNTIP = (a, n, m, T) => `<b>Couldn't place</b> · ${pf(pct(a + n + m, T))}` + (a ? `<br>Abroad, country unknown: ${pf(pct(a, T))}` : '') + (n ? `<br>Nearby, not confirmed: ${pf(pct(n, T))}` : '') + (m ? `<br>Still measuring: ${pf(pct(m, T))}` : '');
function HOW(sr) {
  sr = obj(sr); const t = sum(sr); if (!t) return '';
  const g = [['by response time', (sr.lat || 0)], ['reported by the server', (sr.hdr || 0) + (sr.rdns || 0)], ['by registration, consistent with timing', sr.regl || 0], ['by registration only', sr.reg || 0], ['not placed yet', (sr.wait || 0) + (sr.none || 0)]]
    .filter(x => x[1] / t >= .005).sort((a, b) => b[1] - a[1]);
  return `<div class="note how">Placed ${g.map(x => `${pf(pct(x[1], t))} ${x[0]}`).join(', ')}</div>`;
}
const HOWK = { lat: 'response time', hdr: 'server says', rdns: 'host name says', regl: 'registration, timing agrees', reg: 'registration only', wait: 'measuring…', none: "doesn't answer" };
function TOP(top) {
  top = Array.isArray(top) ? top.filter(x => x && x.d) : []; if (!top.length) return '';
  const T = top.reduce((a, x) => a + (+x.s || 0), 0) || 1;
  const where = cc => /^[A-Z]{2}$/.test(cc) ? `<span class="flag">${flag(cc)}</span>${esc(cname(cc))}` : `<span class="flag">🌐</span>${cc === '?A' ? 'Abroad, country unknown' : cc === '?N' ? 'Nearby, not confirmed' : cc === '?M' ? 'Measuring…' : "Couldn't place"}`;
  return `<div class="card2 a-top"><div class="th"><h2>Check the placements</h2><span class="note" tabindex="0" data-tip="Response time is the fastest of three pings (or a TCP connect) from the router. Under 35 ms rules out everywhere except ${HOMENAME()} and its neighbours; light in fibre needs at least 40 ms to reach Singapore and 60 ms to reach Europe.">busiest servers right now, and how each was placed</span></div>
    <div class="ctab">${top.map(x => `<div><span class="nm">${x.a ? L.appTile(x.a, 11, 'mini') : ''}<span class="dm">${esc(x.d)}</span></span><span class="wh">${where(x.cc)}</span><span class="ms">${x.ms != null ? `${x.ms < 10 ? (+x.ms).toFixed(1).replace(/\.0$/, '') : Math.round(x.ms)} ms` : '—'}</span><span class="hw">${esc(HOWK[x.h] || x.h)}${x.k && (x.h === 'hdr' || x.h === 'rdns') ? ` <b>${esc(x.k)}</b>` : ''}</span></div>`).join('')}</div></div>`;
}
const X_GEO_HINT = 'The map counts data while devices are online, from the next check (every 10 to 30 seconds).';

let bound = null;
function bindGlobe() {
  const cv = $('mCv'), box = $('mGlobe'); if (!cv || bound === cv) return; bound = cv;
  let drag = null;
  cv.addEventListener('pointerdown', e => { userTurned = true; drag = [e.clientX, e.clientY, M.G.lam, M.G.phi]; cv.setPointerCapture(e.pointerId); cv.classList.add('drag'); });
  cv.addEventListener('pointermove', e => { if (!drag) return; const k = 180 / (Math.PI * R); M.G.lam = drag[2] - (e.clientX - drag[0]) * k; M.G.phi = Math.max(-60, Math.min(70, drag[3] + (e.clientY - drag[1]) * k)); redraw(); });
  const end = () => { drag = null; cv.classList.remove('drag'); }; cv.addEventListener('pointerup', end); cv.addEventListener('pointercancel', end);
  box.addEventListener('click', e => { const b = e.target.closest('[data-turn]'); if (b) turnTo(PINS[+b.dataset.turn].ll); });
}
document.addEventListener('click', e => {
  if (e.target.closest && e.target.closest('#mGeoDl')) return geoDownload();
  const r = e.target.closest && e.target.closest('#mCtry > div'); if (!r) return;
  const ll = cen(r.dataset.cc); if (ll) { userTurned = true; turnTo(ll); $('mGlobe').scrollIntoView({ behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth', block: 'start' }); }
});

async function geoDownload() {
  if (M.geoDl) return; M.geoDl = true; paint(true);
  try { await window.LOOKOUT_CALL.call('x', 'geo_update', {}); toast('Map data downloaded. The map fills in as devices use the internet.'); }
  catch (f) { const s = window.LOOKOUT_CALL.say(f); if (s) toast(s, 'bad'); }
  M.geoDl = false; paint(true);
}

/* ---------- menus ---------- */
L.menus.when = () => Object.entries(WL).map(([k, t]) => { const off = k === 'year' && M.cloud === false;
  return { t, on: M.when === k, off, sub: off ? INS.off : '', go: () => { M.when = k; if (k === 'year' && !M.hist) { M.herr = ''; M.at = 0; draw(); } paint(true); } }; });
L.menus.mdev = () => {
  const tot = {}; if (M.data) Object.values(obj(M.data.days)).forEach(d => Object.entries(obj(obj(obj(d).geo).dg)).forEach(([m, v]) => tot[m] = (tot[m] || 0) + sum(obj(v).c)));
  const macs = Object.keys(tot).filter(m => tot[m] > 0).sort((a, b) => tot[b] - tot[a]).slice(0, 14);
  return [{ t: 'All devices', on: !M.dev, go: () => { M.dev = null; paint(true); } }, ...macs.map(m => ({ t: devName(m), ic: devIco(m, 16), on: M.dev === m, go: () => { M.dev = m; paint(true); } }))];
};

/* ---------- data ---------- */
async function load() {
  if (M.busy) return; M.busy = true;
  await INS.load({ map: true, maxAge: M.data ? 0 : 7000 }); M.data = INS.data; M.err = INS.err;
  // 12 months needs the cloud copy
  if (M.cloud == null) M.cloud = await INS.hello();
  if (M.when === 'year' && M.cloud) { try { M.hist = await INS.days(365); M.herr = ''; } catch (f) { M.herr = window.LOOKOUT_CALL.say(f); } }
  M.busy = false; M.at = Date.now(); paintPq(); paint(false);
}
/* location check status. The router only measures servers while this page is open (so it sends
   nothing in the background); while it works, poll often so the progress moves. */
const pqLive = () => { const q = M.data && M.data.pq; return q && Date.now() / 1000 - q.t < 20 ? q : null; };
function paintPq() {
  const el = $('mPq'); if (!el) return;
  const q = pqLive(), working = !q || q.todo > 0;
  const n = q ? q.todo + q.done : 0, pctDone = n ? q.done / n * 100 : 0;
  el.className = 'pqs' + (working ? ' on' : ' ok');
  el.setAttribute('data-tip', 'The router pings the servers your devices use, to see where they really are. It only does this while this page is open. The numbers update every minute as it goes.');
  el.innerHTML = !M.data ? '' : working
    ? `<span class="spin" aria-hidden="true"></span><span>${q && n ? `Checking server locations · ${q.done} of ${n}` : 'Starting the location check…'}</span>${q && n ? `<span class="pbar" aria-hidden="true"><b style="width:${pctDone}%"></b></span>` : ''}`
    : `<svg viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="8" r="7" fill="var(--ok)"/><path d="M5 8.3l2 2 4-4.3" fill="none" stroke="#fff" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/></svg><span>Locations up to date</span>`;
}
const draw = () => { const q = pqLive(), wait = !q || q.todo > 0 ? 8000 : M.when === 'now' ? 20000 : 60000;
  if (!M.busy && Date.now() - M.at > wait) load(); paint(false); };
addEventListener('resize', () => { if ($('v-map').classList.contains('on')) fit(); });
new MutationObserver(() => { if ($('mCv')) redraw(); }).observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });
window.LK_MAP = { draw };
})();
