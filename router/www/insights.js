/* lookout Insights page: renders api/x?op=ins, the hourly rollups the collector keeps for
   35 days (ping per hour, outages, online minutes and screen time per device, daily data).
   app.js calls LK_INS.draw() on every refresh while the page is open; the data itself is
   fetched at most once a minute and the page is only redrawn when something changed. */
(() => {
const L = window.LK; if (!L) return;
const { $, esc, arr, obj, plural, dkey, SI, si, pcols, copyText } = window.LOOKOUT_KIT, INS = window.LOOKOUT_MODEL.ins;
const I = { data: null, at: 0, busy: false, err: '', range: 30, dev: null, sig: '', cloud: null, hist: null, herr: '' };
const RANGES = [7, 30, 90, 365];
try { const s = JSON.parse(localStorage.getItem('lookout_ins') || '{}'); if (RANGES.includes(s.range)) I.range = s.range; } catch (e) {}
const SLOW = 20;          // an evening peak above this many ms makes a "slow evening"
const PK = [20, 21, 22];  // 8 to 11 pm
const ISP = () => (I.data && I.data.home_org) || L.isp() || '';   // wan.isp (schema v2); never a hard-coded name
const ispTo = () => ISP() || 'your provider';
// an access point (docs/schema.md "Access point"): its outages are either the internet or the main router, and it sees no app names
const AP = () => { const D = L.D(); return !!(D && D.ap); }, BR = () => { const D = L.D(); return !!(D && D.bridge); };
const BOX = () => BR() ? 'modem' : AP() ? 'access point' : 'router', Box = () => BOX()[0].toUpperCase() + BOX().slice(1);
const WD = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const MO = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/* ---------- formatting ---------- */
const hr = h => h === 0 ? '12 am' : h < 12 ? h + ' am' : h === 12 ? '12 pm' : (h - 12) + ' pm';
const hrs = h => h === 0 ? '12a' : h < 12 ? h + 'a' : h === 12 ? '12p' : (h - 12) + 'p';
const dur = s => { const m = Math.round(s / 60); return m >= 60 ? `${Math.floor(m / 60)} h${m % 60 ? ' ' + (m % 60) + ' min' : ''}` : m + ' min'; };
const hm = s => { const m = Math.round(s / 60); return m >= 60 ? `${Math.floor(m / 60)} h${m % 60 >= 6 ? ' ' + (m % 60) + ' m' : ''}` : m + ' min'; };
const gb = b => b >= 1e12 ? (b / 1e12).toFixed(2) + ' TB' : b >= 1e9 ? (b / 1e9).toFixed(1) + ' GB' : b >= 1e6 ? Math.round(b / 1e6) + ' MB' : Math.round(b / 1e3) + ' KB';
const dshort = d => `${d.getDate()} ${MO[d.getMonth()]}`;
const dlong = d => `${WD[(d.getDay() + 6) % 7]}, ${dshort(d)}`;
const clock = d => { const h = d.getHours(), m = String(d.getMinutes()).padStart(2, '0'); return `${h % 12 || 12}:${m} ${h < 12 ? 'am' : 'pm'}`; };
const sum = a => a.reduce((x, y) => x + (y || 0), 0);
const rlong = n => n === 90 ? '3 months' : n === 365 ? '12 months' : n + ' days';

/* older than 35 days: the cloud copy (LOOKOUT_MODEL.ins.hello / days / merge) */
const rng = () => I.range > 35 && I.cloud === false ? 30 : I.range;

const SC = { ok: 'var(--ok)', slow: 'var(--slow)', drop: 'var(--drop)', off: 'var(--off)' };

/* app categories, in the validated colour order (never cycled) */
const CAT = [['video', 'Video', 1], ['game', 'Gaming', 2], ['social', 'Social', 3], ['music', 'Music', 4], ['work', 'Work', 5], ['other', 'Other', 'o']];
const CATOF = {};
[['video', 'YouTube|Netflix|Prime Video|JioHotstar|Apple TV|Disney+|SonyLIV|ZEE5|Twitch|Crunchyroll|Vimeo'],
 ['game', 'PlayStation|Steam|Epic Games|Riot Games|Xbox|BGMI|Free Fire|Call of Duty|Battle.net|EA|Roblox|Minecraft|Ubisoft|Nintendo|Supercell|GeForce NOW'],
 ['social', 'Instagram|WhatsApp|Facebook|X|Snapchat|Telegram|Reddit|TikTok|Pinterest|LinkedIn|Threads|Quora|Signal|Messenger|Discord'],
 ['music', 'Spotify|Apple Music|JioSaavn|SoundCloud'],
 ['work', 'GitHub|Claude|ChatGPT|Gemini|Perplexity|Grammarly|Zoom|T3 Code|Slack|Teams|Outlook|Google Meet|Gmail|Notion|Figma|Linear|Atlassian|Cursor|VS Code|npm|Docker|Vercel']]
  .forEach(([c, l]) => l.split('|').forEach(a => CATOF[a] = c));
const catOf = a => CATOF[a] || 'other';
const cc = c => `var(--cat-${CAT.find(x => x[0] === c)[2]})`, cl = c => CAT.find(x => x[0] === c)[1];

/* ---------- the numbers ---------- */
const OUTK = {
  drop: (o, d) => `${o[3] === 'uplink' ? 'Lost the main router for' : 'Internet dropped'} ${dur(d)} at ${clock(new Date(o[0] * 1000))}`,
  power: (o, d) => `Power cut, ${dur(d)} at ${clock(new Date(o[0] * 1000))}`,
  restart: (o, d) => `Restarted remotely by ${ispTo()}, ${dur(d)}`,
  reboot: (o, d) => `${Box()} restarted, ${dur(d)} offline`,
  crash: (o, d) => `${Box()} crashed, ${dur(d)} offline`,
};
function model() {
  const N = rng(), X = N > 35 && I.hist ? INS.merge(I.data, I.hist) : I.data, days = obj(X.days), now = new Date(), nowS = Date.now() / 1000;
  const D = Array.from({ length: N }, (_, i) => { const d = new Date(now.getFullYear(), now.getMonth(), now.getDate() - (N - 1 - i)); return { d, k: dkey(d), x: days[dkey(d)] }; });
  // when data starts: the first hour that has a ping answer or a timeout
  let first = null;
  Object.keys(days).sort().some(k => { const x = days[k], p = arr(x.pn), l = arr(x.pl);
    for (let h = 0; h < 24; h++) if ((p[h] || 0) + (l[h] || 0) > 0) { const [y, m, dd] = k.split('-').map(Number); first = new Date(y, m - 1, dd, h).getTime() / 1000; return true; }
    return false; });
  const rs = D[0].d.getTime() / 1000, start = first == null ? nowS : Math.max(rs, first);
  const outs = arr(X.out).filter(o => Array.isArray(o) && o.length >= 3).map(o => o.slice());
  if (Array.isArray(X.down) && X.down[1] && X.down[2] !== 'boot') outs.push([X.down[0], nowS, X.down[1], X.down[2], true]);
  const inR = outs.map(o => [Math.max(o[0], rs), Math.min(o[1], nowS), o]).filter(o => o[1] > o[0]);
  const powerS = sum(inR.filter(o => o[2][2] === 'power').map(o => o[1] - Math.max(o[0], start)).map(x => Math.max(0, x)));
  const downS = sum(inR.filter(o => o[2][2] !== 'power').map(o => o[1] - Math.max(o[0], start)).map(x => Math.max(0, x)));
  const span = nowS - start - powerS;
  // per hour over the range
  const P = new Array(24).fill(0), PN = new Array(24).fill(0), PL = new Array(24).fill(0);
  D.forEach(({ x }) => { if (!x) return; const p = arr(x.p), pn = arr(x.pn), pl = arr(x.pl);
    for (let h = 0; h < 24; h++) { P[h] += p[h] || 0; PN[h] += pn[h] || 0; PL[h] += pl[h] || 0; } });
  const A = P.map((p, h) => PN[h] ? p / PN[h] : null);
  const wavg = hs => { let s = 0, n = 0, l = 0; hs.forEach(h => { s += P[h]; n += PN[h]; l += PL[h]; }); return n ? { ms: s / n, loss: l / (n + l) } : null; };
  const rest = [...Array(24).keys()].filter(h => !PK.includes(h));
  const E = wavg(PK), R = wavg(rest);
  // per day
  D.forEach(day => { const x = day.x, ds = day.d.getTime() / 1000;
    day.outs = inR.filter(o => o[2][0] >= ds && o[2][0] < ds + 86400).map(o => o[2]);
    const p = arr(x && x.p), pn = arr(x && x.pn), pl = arr(x && x.pl);
    day.has = !!x && (sum(pn) + sum(pl) > 0);
    let pk = null, any = null;
    for (let h = 0; h < 24; h++) if (pn[h]) { const a = p[h] / pn[h]; if (h >= 18 && (pk == null || a > pk)) pk = a; if (any == null || a > any) any = a; }
    day.peak = pk != null ? pk : any; day.peakLb = pk != null ? 'Evening peak' : 'Peak';
    const ks = day.outs.map(o => o[2]);
    day.st = ks.includes('power') ? 'off' : ks.some(k => k !== 'power') ? 'drop' : !day.has ? null : day.peak != null && day.peak > SLOW ? 'slow' : 'ok';
  });
  return { D, N, nowS, start, first, outs: inR.map(o => o[2]), inR, powerS, downS, span, A, PN, PL, E, R };
}

/* ---------- drawing ---------- */
const nod = t => `<div class="nod note">${t}</div>`;
function devName(mac) { const D = L.D(), d = D && D.byMac[mac]; return d ? d._c.label : `Device ${mac.slice(-8)}`; }
function devIco(mac, s) { const D = L.D(), d = D && D.byMac[mac]; return d ? L.devIcon(d, s) : L.svgI('unknown', s); }

function paint(force) {
  const body = $('insBody'); if (!body || !$('v-ins').classList.contains('on')) return;
  const sig = [I.at, I.range, I.dev, I.err, I.cloud ? 1 : 0, I.hist ? 1 : 0, I.herr].join('|');
  if (!force && sig === I.sig) return;
  I.sig = sig;
  $('insRange').querySelector('span').textContent = `Last ${rlong(rng())}`;
  if (!I.data) {
    body.innerHTML = I.err && I.err !== 'none' ? `<div class="wait"><div class="xbig">Insights didn't load</div><div class="sub">${esc(I.err)} Trying again in a minute.</div></div>`
      : I.err === 'none' ? `<div class="wait"><div class="xbig">Nothing yet</div><div class="sub">Insights start filling in within a few minutes: ping every 30 seconds, outages, and when each device is online. Check back this evening for the first full picture.</div></div>`
      : `<div class="wait"><div class="sub">Loading…</div></div>`;
    return;
  }
  const M = model(), { D, N, E, R } = M;
  const dev = I.dev, devLb = dev ? devName(dev) : null;
  const pill = $('insDev'); pill.querySelector('.dic').innerHTML = dev ? devIco(dev, 16) : L.svgI('pc', 16); pill.querySelector('span:not(.dic)').textContent = dev ? devLb : 'All devices';
  const withData = D.filter(d => d.has).length, since = M.first ? dshort(new Date(M.first * 1000)) : null;
  const lbl = (d, i) => N <= 7 ? (i === N - 1 ? 'Today' : WD[(d.getDay() + 6) % 7]) : i === N - 1 ? 'Today' : i % 7 === 0 && i < N - 3 ? dshort(d) : '';
  let h = '';

  /* hero: uptime and the report card */
  const up = M.span > 600 ? Math.max(0, 100 * (1 - M.downS / M.span)) : null;
  const clean = D.filter(d => d.st === 'ok').length, scored = D.filter(d => d.st).length;
  const bad = E && R && E.ms >= R.ms * 1.5 && E.ms - R.ms >= 3;
  const evS = !E || !R || withData < 2 ? `Recording since ${since || 'today'}; the picture fills in over the next days`
    : bad ? `Evenings are the weak spot: ping ${E.ms >= R.ms * 2 ? 'more than doubles' : `rises ${Math.round((E.ms / R.ms - 1) * 100)}%`} from 8 to 11 pm`
    : 'Ping holds steady through the evening';
  const tally = [['ok', 'Clean'], ['slow', 'Slow evening'], ['drop', AP() ? 'Connection dropped' : 'Internet dropped'], ['off', 'Power cut']].map(([k, l]) => [k, l, D.filter(d => d.st === k).length]);
  const daysNote = N > 35 ? (I.herr ? esc(I.herr) + ` Showing the 35 days on the ${BOX()}.` : !I.hist ? 'Loading older days from the cloud copy…' : `each bar is coloured by its worst day${M.first && M.first > D[0].d.getTime() / 1000 + 86400 ? ` · recording started ${since}` : ''}`) : 'worst evening ping each day';
  // a bridge with no way out sends no pings: no uptime, day verdicts or evenings to show, and the hero says why
  const noPing = BR() && !withData;
  if (noPing) h += `<div class="card2 a-hero nop"><div class="th"><h2>Internet quality</h2></div><div class="xstat"><div class="xbig">Not measured here</div>
    <div class="sub">In bridge mode this modem has no way out to the internet of its own, so it sends no pings. Uptime, evening ping and drops are timed on the router behind it.</div></div></div>`;
  else h += `<div class="card2 a-hero"><div class="hero">
    <div class="num">${up == null ? '—' : (up >= 99.995 ? '100' : up >= 99.9 ? up.toFixed(2) : up.toFixed(1)) + '%'}<small>online</small></div>
    <div class="cap">${scored ? `<b>${clean} of ${plural(scored, 'day')} clean</b><span class="dt">·</span>` : ''}${esc(evS)}</div></div>
    <div class="tally end">${tally.map(([k, l, n]) => `<div class="${n ? '' : 'z'}">${SI[k]}<span>${l}</span><b>${plural(n, 'day')}</b></div>`).join('')}</div></div>
    <div class="card2 a-days"><div class="th"><h2>${N > 35 ? (N === 90 ? 'Week by week' : 'Month by month') : 'Day by day'}</h2><span class="note">${daysNote}</span><div class="r legend"><span class="lg"><i class="dsh"></i>Slow above ${SLOW} ms</span></div></div>
    <div class="pcols days end${N <= 7 || N > 35 ? ' n7' : ''}" id="insDays"></div></div>`;

  /* evenings + outages */
  const top = Math.max(10, ...M.A.filter(a => a != null)) * 1.15;
  const ph = E ? PK.reduce((b, x) => M.A[x] != null && (b == null || M.A[x] > M.A[b]) ? x : b, null) : null;
  h += `<div class="g2">`;
  if (!noPing) {
  h += `<div class="card2 a-eve"><div class="th"><h2>Evenings</h2><span class="note">ping to 1.1.1.1</span></div>`;
  if (ph != null && R) h += `<div class="xstat"><div class="xbig">${Math.round(M.A[ph])} ms</div><div class="sub">average ping at ${hr(ph)}, against ${Math.round(R.ms)} ms the rest of the day</div></div>
      <div class="legend"><span class="lg"><i style="background:var(--pin)"></i>8 to 11 pm</span><span class="lg"><i style="background:var(--pin-soft)"></i>Other hours</span><span class="lg"><i class="dsh"></i>Usual ${Math.round(R.ms)} ms</span></div>
      <div class="pcols hrs end" id="insHrs"></div>`;
  else h += nod('No evening pings yet. The first numbers show up after 8 pm.');
  h += `</div>`;
  }
  const lost = o => o[2] === 'drop' && o[3] === 'uplink';   // the main router went quiet: not the provider's fault
  const grp = [...(noPing ? [] : [['drop', AP() ? 'Internet drops' : 'Line drops', o => o[2] === 'drop' && !lost(o)]]), ...(AP() && !noPing ? [['drop', 'Main router not answering', lost]] : []), ['off', 'Power cuts', o => o[2] === 'power'], ['slow', 'Restarts', o => /^(restart|reboot|crash)$/.test(o[2])]];
  const odur = o => Math.min(o[1], M.nowS) - o[0];
  const total = sum(M.inR.map(o => o[1] - o[0]));
  const drops = M.outs.filter(o => o[2] === 'drop' && !lost(o));
  h += `<div class="card2 a-out"><div class="th"><h2>Outages</h2><span class="note">longer than 45 s</span></div>
    <div class="xstat"><div class="xbig">${M.outs.length ? dur(total) : 'None'}</div><div class="sub">${M.outs.length ? `offline in ${rlong(N)}, across ${plural(M.outs.length, 'outage')}` : `in the last ${rlong(N)}${since && withData < N ? `, measured since ${since}` : ''}`}</div></div>
    <div class="insets">${grp.map(([k, l, f]) => { const os = M.outs.filter(f);
      return `<div class="inset">${si(k, 18)}<div><b>${l}</b><small class="q">${os.length ? `${os.length} · ${dur(sum(os.map(odur)))}` : 'None'}</small><small>${os.length ? os.slice(-2).map(o => dshort(new Date(o[0] * 1000))).join(', ') : '&nbsp;'}</small></div></div>`; }).join('')}</div>`;
  if (bad || drops.length) h += `<button class="btn2 end" id="insCmp" aria-expanded="false" aria-controls="insDraft">Write complaint to ${esc(ispTo())}</button>
    <div class="draft" id="insDraft"><p id="insDraftT">${esc(complaint(M, bad, drops))}</p><button class="btn2 ghost" id="insCopy">Copy</button></div>`;
  h += `</div></div>`;

  /* heatmap: the average week */
  const ds = D.filter(d => d.x && (d.has || Object.keys(obj(d.x.dev)).length));
  const cell = WD.map(() => new Array(24).fill(0)), nW = new Array(7).fill(0);
  ds.forEach(d => { const w = (d.d.getDay() + 6) % 7, dv = obj(d.x.dev); nW[w]++;
    for (let x = 0; x < 24; x++) cell[w][x] += dev ? (arr(obj(dv[dev]).h)[x] || 0) : sum(Object.values(dv).map(v => arr(obj(v).h)[x] || 0)) / 60; });   // devices online, as device-hours, so part-hours count
  cell.forEach((r, w) => r.forEach((v, x) => r[x] = nW[w] ? v / nW[w] : null));
  const mx = Math.max(dev ? 60 : 1, ...cell.flat().filter(v => v != null));
  let hmBig = '', hmSub = '';
  if (!ds.length) { hmBig = '—'; hmSub = 'Nothing recorded yet. A device counts as online in a minute when it moves more than 60 KB.'; }
  else if (!dev) {
    const byH = [...Array(24).keys()].map(x => { const v = cell.map(r => r[x]).filter(v => v != null); return v.length ? sum(v) / v.length : 0; });
    const bh = byH.indexOf(Math.max(...byH)), n = Math.round(byH[bh]);
    hmBig = byH[bh] > 0 ? hr(bh) : '—'; hmSub = byH[bh] > 0 ? `is the busiest hour ${AP() && !BR() ? 'on this access point' : 'at home'}, with ${plural(Math.max(1, n), 'device')} online on a typical day` : 'No device has been busy yet.';
  } else {
    const mins = sum(ds.map(d => sum(arr(obj(obj(d.x.dev)[dev]).h))));
    const wk = ds.length >= 7;
    hmBig = hm(mins * 60 * (wk ? 7 / ds.length : 1));
    hmSub = `online ${wk ? 'in an average week' : ds.length === 1 ? 'today' : `in the last ${ds.length} days`}. ${when(ds, dev)}`;
  }
  const lvl = v => v == null || v <= mx * .02 ? '' : v < mx * .3 ? 's1' : v < mx * .55 ? 's2' : v < mx * .8 ? 's3' : 's4';
  h += `<div class="card2 a-heat"><div class="th"><h2>${dev ? `When ${esc(devLb)} is online` : 'When devices are online'}</h2><span class="note">average week</span></div>
    <div class="xsplit"><div class="lead"><div class="xstat"><div class="xbig">${esc(hmBig)}</div><div class="sub">${esc(hmSub)}</div></div>
      <div class="scale note">Idle<span class="dots"><i></i><i class="s1"></i><i class="s2"></i><i class="s3"></i><i class="s4"></i></span>Busy</div></div>
    <div class="xhm">${cell.map((r, w) => `<span>${WD[w]}</span><div class="dots">` + r.map((v, x) => `<i class="${lvl(v)}" data-tip="${esc(`<b>${WD[w]} ${hr(x)}</b> · ${v == null ? 'no data yet' : v <= mx * .02 ? 'idle' : dev ? Math.round(v) + ' min online on average' : (v < 1.5 ? v.toFixed(1) : Math.round(v)) + ' devices online on average'}`)}"></i>`).join('') + '</div>').join('')}
      <span></span><div class="hmx">${[...Array(24).keys()].map(x => `<span${x % 6 ? ' class="h3"' : ''}>${x % 3 === 0 ? hrs(x) : ''}</span>`).join('')}</div></div></div></div>`;

  /* active time + time in apps. "~bulk" = downloads and backups (not counted), "~other" = in use, app unknown */
  const wk = ds.length >= 7, k = wk ? 7 / ds.length : 1, per = wk ? 'estimated, per week' : `estimated, ${ds.length <= 1 ? 'today' : `last ${ds.length} days`}`;
  const st = {}, bulk = {};   // mac -> { c: {cat: s}, a: {app: s} }; mac -> s
  ds.forEach(d => Object.entries(obj(d.x.dev)).forEach(([mac, v]) => Object.entries(obj(obj(v).s)).forEach(([a, s]) => {
    if (a === '~bulk') { bulk[mac] = (bulk[mac] || 0) + s * k; return; }
    const r = st[mac] = st[mac] || { c: {}, a: {} }, c = catOf(a); r.c[c] = (r.c[c] || 0) + s * k; if (a[0] !== '~') r.a[a] = (r.a[a] || 0) + s * k; })));
  const bk = dev ? bulk[dev] || 0 : sum(Object.values(bulk));
  const bkNote = bk >= 60 ? `<div class="note">Not counted: ${hm(bk)} of downloads and backups${dev ? '' : ' (game updates, photo sync)'}.</div>` : '';
  const tot = r => sum(Object.values(r.c));
  const tile = mac => `<span class="atile md dv">${devIco(mac, 16)}</span>`;
  let stH = '', taH = '', apps = {};
  if (!dev) {
    const rows = Object.entries(st).map(([m, r]) => [m, r, tot(r)]).filter(r => r[2] >= 60).sort((a, b) => b[2] - a[2]);
    if (rows.length) {
      const m0 = rows[0][2], present = CAT.filter(([c]) => rows.some(r => r[1].c[c]));
      stH = `<div class="xstat"><div class="xbig">${hm(sum(rows.map(r => r[2])))}</div><div class="sub">across ${plural(rows.length, 'device')}</div></div>
        <div class="xlist">${present.length > 1 || !AP() ? `<div class="legend">${present.map(([c, l]) => `<span class="lg"><i style="background:${cc(c)}"></i>${l}</span>`).join('')}</div>` : ''}
        ${rows.slice(0, 6).map(([m, r, t]) => `<div class="xrow">${tile(m)}<span class="nm">${esc(devName(m))}</span><div class="trk"><div class="seg8" style="width:${t / m0 * 100}%">${CAT.filter(([c]) => r.c[c]).map(([c, l]) => `<b style="flex:${r.c[c]};background:${cc(c)}" tabindex="0" data-tip="${esc(`<b>${esc(devName(m))}</b> · ${l} ${hm(r.c[c])}`)}"></b>`).join('')}</div></div><span class="v">${hm(t)}</span></div>`).join('')}</div>`;
    }
    Object.values(st).forEach(r => Object.entries(r.a).forEach(([a, s]) => apps[a] = (apps[a] || 0) + s));
  } else if (st[dev] && tot(st[dev]) >= 60) {
    const r = st[dev], t = tot(r), topc = Object.entries(r.c).sort((a, b) => b[1] - a[1]).slice(0, 3);
    stH = `<div class="xstat"><div class="xbig">${hm(t)}</div><div class="sub">on ${esc(devLb)}</div></div>
      <div class="waf">${topc.map(([c, s]) => { const n = Math.round(s / t * 50);
        return `<div><div class="xbig">${hm(s)}</div><div class="k">${cl(c)}</div><div class="dots" tabindex="0" data-tip="${esc(`<b>${cl(c)}</b> · ${Math.round(s / t * 100)}% of active time`)}">${Array.from({ length: 50 }, (_, j) => `<i${j < n ? ` style="background:${cc(c)}"` : ''}></i>`).join('')}</div></div>`; }).join('')}</div>`;
    apps = r.a;
  }
  if (!stH) stH = nod(dev ? `No active time on ${esc(devLb)} yet. It counts while the device is in use, for a minute or more.` : 'No active time yet. It counts while a device is in use, for a minute or more.');
  stH += bkNote;
  const estTip = 'Estimated from network traffic, not from the device. Streaming is measured well; chat and reading are undercounted, and anything on mobile data is not seen.';
  const ta = Object.entries(apps).filter(a => a[1] >= 60).sort((a, b) => b[1] - a[1]).slice(0, 7);
  if (ta.length) { const a0 = ta[0][1];
    taH = `<div class="xstat"><div class="xbig">${hm(a0)}</div><div class="sub">on ${esc(ta[0][0])}, the most used app${dev ? ' on ' + esc(devLb) : ''}</div></div>
      <div class="xlist">${ta.map(([a, s]) => `<div class="xrow">${L.appTile(a, 15, 'md')}<span class="nm">${esc(a)}</span><div class="trk" tabindex="0" data-tip="${esc(`<b>${esc(a)}</b> · ${cl(catOf(a))}, ${hm(s)}`)}"><b style="width:${s / a0 * 100}%;background:${cc(catOf(a))}"></b></div><span class="v">${hm(s)}</span></div>`).join('')}</div>`; }
  else taH = nod('Apps show up here once a device has used one for a few minutes.');
  h += `<div class="g2"><div class="card2 a-act${AP() ? ' solo' : ''}"><div class="th"><h2>Active time</h2><span class="note" tabindex="0" data-tip="${estTip}">${per}</span></div><div class="xbody">${stH}</div></div>
    ${AP() ? '' : `<div class="card2 a-apps"><div class="th"><h2>Time in apps</h2><span class="note" tabindex="0" data-tip="${estTip}">${per}</span></div><div class="xbody">${taH}</div></div>`}</div>`;

  /* data used per day */
  const stObj = (typeof L !== 'undefined') ? (L.D ? L.D() : (L.state ? L.state() : null)) : null;
  if (typeof L !== 'undefined' && L.ensureDays && stObj && Array.isArray(stObj.days)) L.ensureDays(stObj.days);
  const liveWan = (stObj && stObj.wan) ? stObj.wan : {};
  const daycObj = (typeof window !== 'undefined' && window.DAYC) || (typeof L !== 'undefined' && L.DAYC && L.DAYC()) || (typeof DAYC !== 'undefined' ? DAYC : null) || {};
  const sumDevDay = j => {
    let dr = 0, dt = 0;
    if (!j || j._err || !j.dev || Array.isArray(j.dev)) return { dr, dt };
    Object.values(j.dev).forEach(dv => {
      if (!dv || typeof dv !== 'object') return;
      dr += +dv.rx || 0;
      dt += +dv.tx || 0;
    });
    return { dr, dt };
  };
  let daycRxAll = 0, daycTxAll = 0;
  Object.values(daycObj).forEach(j => {
    const { dr, dt } = sumDevDay(j);
    daycRxAll += dr;
    daycTxAll += dt;
  });

  const dayRates = D.map((d, idx) => {
    let r = d.x ? (+d.x.rx || 0) : 0, t = d.x ? (+d.x.tx || 0) : 0;
    let devR = 0, devT = 0;
    if (d.x) {
      Object.values(obj(d.x.dev)).forEach(v => {
        if (!v || typeof v !== 'object') return;
        devR += +v.rx || 0;
        devT += +v.tx || 0;
      });
    }
    const dc = sumDevDay(daycObj[d.k]);
    devR = Math.max(devR, dc.dr);
    devT = Math.max(devT, dc.dt);
    if (devR + devT > r + t) { r = Math.max(r, devR); t = Math.max(t, devT); }
    if (idx === D.length - 1) {
      r = Math.max(r, +liveWan.today_rx_bytes || 0, dc.dr);
      t = Math.max(t, +liveWan.today_tx_bytes || 0, dc.dt);
    }
    return { r, t };
  });
  const rx = dayRates.map(x => x.r), tx = dayRates.map(x => x.t);
  const used = D.filter((d, i) => rx[i] + tx[i] > 0).length;
  const histTot = (stObj && stObj.history && stObj.history.totals) ? stObj.history.totals : {};
  const tH = histTot.h1 || {}, tD = histTot.d1 || {}, tW = histTot.w1 || {}, tM = histTot.m1 || {};
  let all;
  if (N >= 30) {
    const maxRx = Math.max(+tM.rx_bytes || 0, +tW.rx_bytes || 0, +tD.rx_bytes || 0, +tH.rx_bytes || 0, daycRxAll);
    const maxTx = Math.max(+tM.tx_bytes || 0, +tW.tx_bytes || 0, +tD.tx_bytes || 0, +tH.tx_bytes || 0, daycTxAll);
    all = Math.max(sum(rx) + sum(tx), maxRx + maxTx);
  } else {
    const rangeTot = N <= 7
      ? Math.max((+tW.rx_bytes || 0) + (+tW.tx_bytes || 0), (+tD.rx_bytes || 0) + (+tD.tx_bytes || 0), (+tH.rx_bytes || 0) + (+tH.tx_bytes || 0))
      : 0;
    all = Math.max(sum(rx) + sum(tx), rangeTot);
  }
  h += `<div class="card2 a-data"><div class="th"><h2>Data used</h2><span class="note" tabindex="0" data-tip="${BR() ? 'Counted where the internet line enters this modem: all of the home’s traffic. The modem' : AP() ? 'Counted on the link to the main router, or on Wi-Fi when that port is not known. The access point' : "Counted at the router's internet port. The router"} keeps daily totals for 35 days; older days come from the cloud copy.">${N > 35 ? (N === 90 ? 'per week' : 'per month') : 'per day'}, ${AP() && !BR() ? 'through this access point' : 'whole home'}</span><div class="r legend"><span class="lg"><i style="background:var(--cat-1)"></i>Download</span><span class="lg"><i style="background:var(--cat-2)"></i>Upload</span></div></div>
    <div class="xsplit"><div class="lead"><div class="xstat"><div class="xbig">${all ? gb(all) : '—'}</div><div class="sub">${all ? `in the last ${rlong(N)}${used > 1 ? `, ${gb(all / used)} a day on average` : ''}` : 'Nothing counted yet.'}</div></div></div>
    <div class="pcols mon${N <= 7 || N > 35 ? ' n7' : ''}" id="insMon"></div></div></div>`;

  body.innerHTML = h;

  /* charts need real widths, so they go in after the markup */
  const dTop = Math.max(40, ...D.map(d => d.peak || 0)) * 1.15;
  if (!$('insDays')) { /* a bridge with no pings: no day chart */ }
  else if (N > 35) {   // a bar per week (3 months) or per calendar month (12 months)
    const B = groups(D, N), WORST = ['drop', 'slow', 'ok', 'off'];
    pcols($('insDays'), B.map((g, i) => { const c = { ok: 0, slow: 0, drop: 0, off: 0 }; g.ds.forEach(d => d.st && c[d.st]++);
      const k = WORST.find(x => c[x]), pk = Math.max(0, ...g.ds.map(d => d.st !== 'off' && d.peak || 0)), has = g.ds.some(d => d.has);
      const parts = [[c.ok, 'clean'], [c.slow, 'slow evening'], [c.drop, 'with drops'], [c.off, 'power cut']].filter(x => x[0]).map(([n, w]) => w === 'clean' || w === 'with drops' ? `${n} ${w}` : plural(n, w));
      return { v: has ? pk / dTop : null, c: k ? SC[k] : 'var(--off)', ico: k ? SI[k] : SI.ok.replace('class="si"', 'class="si no"'), nd: !k, lb: g.lb, cur: i === B.length - 1,
        tip: `<b>${g.title}</b><br>${has ? parts.join(', ') + (pk ? `<br>Worst evening ${Math.round(pk)} ms` : '') : 'No data'}` }; }), { thr: SLOW / dTop, thrLb: SLOW + ' ms' });
  } else
  pcols($('insDays'), D.map((d, i) => { const k = d.st;
    const ev = d.outs.length ? d.outs.slice(0, 2).map(o => OUTK[o[2]] ? OUTK[o[2]](o, odur(o)) : 'Outage').join('<br>') + (d.outs.length > 2 ? `<br>and ${d.outs.length - 2} more` : '') : k === 'slow' ? 'Slow evening' : k === 'ok' ? 'Clean day' : 'No data yet';
    return { v: k === 'off' || !d.has ? null : (d.peak || 0) / dTop, c: k ? SC[k] : 'var(--off)', gone: k === 'off', ico: k === 'ok' ? SI.ok.replace('class="si"', 'class="si okd"') : k ? SI[k] : SI.ok.replace('class="si"', 'class="si no"'),
      nd: !k, lb: lbl(d.d, i), cur: i === N - 1, tip: `<b>${dlong(d.d)}</b><br>${ev}${d.peak != null && k !== 'off' ? `<br>${d.peakLb} ${Math.round(d.peak)} ms` : ''}` }; }), { thr: SLOW / dTop, thrLb: SLOW + ' ms' });
  if ($('insHrs')) pcols($('insHrs'), M.A.map((a, x) => { const pk = PK.includes(x), loss = M.PN[x] + M.PL[x] ? M.PL[x] / (M.PN[x] + M.PL[x]) : 0;
    return { v: a == null ? null : a / top, c: pk ? 'var(--pin)' : 'var(--pin-soft)', lb: x % 6 === 0 ? hrs(x) : '',
      tip: `<b>${hr(x)}</b> · ${a == null ? 'no data yet' : `${Math.round(a)} ms average${loss >= .001 ? `, ${(loss * 100).toFixed(1)}% loss` : ''}`}` }; }), { thr: R ? R.ms / top : null, thrLb: R ? Math.round(R.ms) + ' ms' : '' });
  if (N > 35) {
    const B = groups(D, N), idx = new Map(D.map((d, i) => [d.k, i]));
    const bs = B.map(g => { let r = 0, t = 0, any = false; g.ds.forEach(d => { const i = idx.get(d.k); r += rx[i]; t += tx[i]; any = any || !!d.x; }); return { r, t, any }; });
    const bTop = Math.max(1, ...bs.map(b => Math.max(b.r, b.t))) * 1.05;
    pcols($('insMon'), B.map((g, i) => ({ pair: [{ v: bs[i].any ? bs[i].r / bTop : null, c: 'var(--cat-1)' }, { v: bs[i].any ? bs[i].t / bTop : null, c: 'var(--cat-2)' }], nd: !bs[i].any, lb: g.lb, cur: i === B.length - 1,
      tip: `<b>${g.title}</b> · ${bs[i].any ? `${gb(bs[i].r)} down, ${gb(bs[i].t)} up` : 'no data'}` })));
    return;
  }
  const mTop = Math.max(1, ...rx, ...tx) * 1.05;
  pcols($('insMon'), D.map((d, i) => ({ pair: [{ v: d.x ? rx[i] / mTop : null, c: 'var(--cat-1)' }, { v: d.x ? tx[i] / mTop : null, c: 'var(--cat-2)' }], nd: !d.x, lb: lbl(d.d, i), cur: i === N - 1,
    tip: `<b>${dlong(d.d)}</b> · ${d.x ? `${gb(rx[i])} down, ${gb(tx[i])} up` : 'no data yet'}` })));
}

/* long ranges: 7-day groups ending today (3 months) or calendar months (12 months) */
function groups(D, N) {
  const G = [];
  if (N === 90) for (let e = D.length; e > 0; e -= 7) { const ds = D.slice(Math.max(0, e - 7), e), a = ds[0].d, b = ds[ds.length - 1].d;
    G.unshift({ ds, lb: dshort(a), title: `${dshort(a)} to ${dshort(b)}` }); }
  else D.forEach(d => { const k = d.d.getFullYear() * 12 + d.d.getMonth(); let g = G[G.length - 1];
    if (!g || g.k !== k) G.push(g = { k, ds: [], lb: MO[d.d.getMonth()], title: `${MO[d.d.getMonth()]} ${d.d.getFullYear()}` }); g.ds.push(d); });
  if (N === 90) G.forEach((g, i) => { if (i % 2 && i !== G.length - 1) g.lb = ''; });   // every other label, so they fit
  return G;
}

/* "Mostly 10 pm to 2 am, more on weekends" from a device's online minutes */
function when(ds, dev) {
  const prof = new Array(24).fill(0); let we = 0, wen = 0, wd = 0, wdn = 0;
  ds.forEach(d => { const hh = arr(obj(obj(d.x.dev)[dev]).h), w = (d.d.getDay() + 6) % 7, t = sum(hh);
    hh.forEach((v, x) => prof[x] += v || 0); if (w >= 5) { we += t; wen++; } else { wd += t; wdn++; } });
  const m = Math.max(...prof); if (!m) return 'Not seen online yet.';
  const on = prof.map(v => v >= m * .4);
  if (on.filter(Boolean).length >= 16) return 'All day.';
  let best = [0, 0];   // longest run of busy hours, wrapping past midnight
  for (let s = 0; s < 24; s++) { if (!on[s] || on[(s + 23) % 24]) continue; let n = 0; while (n < 24 && on[(s + n) % 24]) n++; if (n > best[1]) best = [s, n]; }
  if (!best[1]) best = [prof.indexOf(m), 1];
  const span = best[1] === 1 ? `around ${hr(best[0])}` : `${hr(best[0])} to ${hr((best[0] + best[1]) % 24)}`;
  const a = wen && wdn ? we / wen : 0, b = wen && wdn ? wd / wdn : 0;
  return a > b * 1.5 ? `Mostly ${span}, more on weekends.` : b > a * 1.5 ? `Weekdays, mostly ${span}.` : `Mostly ${span}.`;
}

function complaint(M, bad, drops) {
  const D = L.D(), model = D && D.router && D.router.model, isp = ISP();
  const t = [`Hello, my ${isp ? isp + ' ' : 'internet '}connection${model && !AP() ? ` (router ${model})` : ''} ${bad ? 'slows down every evening' : 'keeps dropping'}.`];
  if (bad) t.push(`Over the last ${rlong(M.N)} the average ping between 8 and 11 pm was ${Math.round(M.E.ms)} ms with ${M.E.loss >= .0005 ? (M.E.loss * 100).toFixed(1) + '%' : 'no'} packet loss, against ${Math.round(M.R.ms)} ms and ${M.R.loss >= .0005 ? (M.R.loss * 100).toFixed(1) + '% loss' : 'no loss'} the rest of the day.`);
  if (drops.length) t.push(`The line ${bad ? 'also ' : ''}dropped ${drops.length === 1 ? 'once' : drops.length === 2 ? 'twice' : drops.length + ' times'} (${drops.slice(-5).map(o => { const d = new Date(o[0] * 1000); return `${dshort(d)}, ${clock(d)}, ${dur(Math.min(o[1], M.nowS) - o[0])}`; }).join('; ')}).`);
  t.push(bad ? "Please check congestion on my area's link." : 'Please check my line.');
  return t.join(' ');
}

/* ---------- data ---------- */
async function load() {
  if (I.busy) return; I.busy = true;
  await INS.load({ maxAge: 60000 }); I.data = INS.data; I.err = INS.err;
  if (I.cloud == null) I.cloud = await INS.hello();
  if (I.range > 35 && I.cloud) { try { I.hist = await INS.days(I.range); I.hn = I.range; I.herr = ''; } catch (f) { I.herr = window.LOOKOUT_CALL.say(f); } }
  I.busy = false; I.at = Date.now(); paint(false);
}
const draw = () => { if (!I.busy && Date.now() - I.at > 60000) load(); paint(false); };

/* ---------- tooltip, menus ---------- */
const tip = $('xtip');
const showTip = e => { const t = e.target.closest && e.target.closest('.view.nv [data-tip]'); if (!t || !t.dataset.tip) return;
  if (t.closest('#v-settings .kv')) return;   // Settings prints these under the row label instead
  tip.innerHTML = t.dataset.tip; tip.classList.add('on');
  const r = t.getBoundingClientRect(), w = tip.offsetWidth, vw = document.documentElement.clientWidth || innerWidth; tip.style.left = Math.max(8, Math.min(vw - w - 8, r.left + r.width / 2 - w / 2)) + 'px'; tip.style.top = Math.max(8, r.top - tip.offsetHeight - 8) + 'px'; };
const hideTip = () => tip.classList.remove('on');
document.addEventListener('pointerover', showTip); document.addEventListener('focusin', showTip);
document.addEventListener('pointerout', e => { if (e.target.closest && e.target.closest('.view.nv [data-tip]')) hideTip(); });
document.addEventListener('focusout', hideTip);
$('main').addEventListener('scroll', () => { hideTip(); closeMenu(); }, { passive: true });

const menu = $('xmenu'); let menuFor = null;
const CK = '<svg class="ck" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m5 12.5 4.5 4.5L19 7.5"/></svg>';
function closeMenu(back) { if (!menu.classList.contains('on')) return; menu.classList.remove('on'); if (menuFor) { menuFor.setAttribute('aria-expanded', 'false'); if (back) menuFor.focus(); } menuFor = null; }
function menuItems(kind) {
  if (L.menus && L.menus[kind]) return L.menus[kind]();
  if (kind === 'range') return RANGES.map(n => ({ t: `Last ${rlong(n)}`, on: rng() === n, off: n > 35 && I.cloud === false, sub: n > 35 && I.cloud === false ? INS.off : '',
    go: () => { I.range = n; try { localStorage.setItem('lookout_ins', JSON.stringify({ range: n })); } catch (e) {}
      if (n > 35 && (!I.hist || I.hn < n)) { I.herr = ''; I.at = 0; draw(); } paint(true); } }));
  if (kind === 'dev') {
    const tot = {}; if (I.data) Object.values(obj(I.data.days)).forEach(d => Object.entries(obj(d.dev)).forEach(([m, v]) => tot[m] = (tot[m] || 0) + sum(arr(obj(v).h)) + sum(Object.values(obj(obj(v).s))) / 60));
    const macs = Object.keys(tot).filter(m => tot[m] > 0).sort((a, b) => tot[b] - tot[a]).slice(0, 14);
    return [{ t: 'All devices', on: !I.dev, go: () => { I.dev = null; paint(true); } }, ...macs.map(m => ({ t: devName(m), ic: devIco(m, 16), on: I.dev === m, go: () => { I.dev = m; paint(true); } }))];
  }
  return [{ t: 'Download raw data', go: () => { if (!I.data) return; const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob([JSON.stringify(I.data)], { type: 'application/json' }));
    a.download = `lookout-insights-${dkey(new Date())}.json`; a.click(); setTimeout(() => URL.revokeObjectURL(a.href), 1000); } }];
}
document.addEventListener('click', e => {
  const t = e.target; if (!t.closest) return;
  const b = t.closest('.view.nv [data-menu], #cMore, .top [data-menu]');   // .top: the lookout switcher in the header (app.js drawBrand)
  if (!b) {
    // a row that is a link (the lookout switcher) opens it the browser's own way, in this tab or,
    // with a modifier key, in another; the row of the page already open only closes the menu
    const a = t.closest('#xmenu a[href]'); if (a) { if (a.hasAttribute('aria-current')) { e.preventDefault(); closeMenu(true); } else closeMenu(); return; }
    const it = t.closest('#xmenu button'); if (it && !it.disabled) { const f = menu._items[+it.dataset.i]; closeMenu(true); f && f.go(); return; }
    if (!t.closest('#xmenu')) closeMenu();
    if (t.closest('#insCmp')) { const on = $('insDraft').classList.toggle('on'), c = $('insCmp'); c.setAttribute('aria-expanded', on); c.closest('.g2').classList.toggle('open', on); c.textContent = on ? 'Hide complaint' : `Write complaint to ${ispTo()}`; }
    if (t.closest('#insCopy')) copyText($('insDraftT').textContent, 'Complaint copied');
    return;
  }
  if (menuFor === b) return closeMenu();
  closeMenu(); menuFor = b; b.setAttribute('aria-expanded', 'true');
  const items = menu._items = menuItems(b.dataset.menu), sel = items.some(x => 'on' in x);
  if (b.dataset.menu === 'nodes') menu.setAttribute('aria-label', 'Switch dashboard'); else menu.removeAttribute('aria-label');
  // an item with href is a link (the lookout switcher): a menuitem that opens another page, its
  // title on up to two lines (the whole of it in the tooltip when it is cut), what it is and its
  // address (kept on one line), and a line for each state ({ t, k, g }: k is the class, g its glyph, markup app.js made)
  menu.innerHTML = items.map((x, i) => x.href
    ? `<a role="menuitem" href="${esc(x.href)}" class="${x.on ? 'on' : ''}${x.quiet ? ' quiet' : ''}" data-i="${i}"${x.on ? ' aria-current="page"' : ''}>${x.ic ? `<span class="mic">${x.ic}</span>` : ''}<span><span class="mt">${esc(x.t)}</span>`
      + (x.sub || x.addr ? `<small>${esc(x.sub || '')}${x.addr ? `${x.sub ? ' · ' : ''}<span class="nw">${esc(x.addr)}</span>` : ''}</small>` : '')
      + (x.notes || []).map(n => n.g ? `<small class="mst itx ${esc(n.k || '')}">${n.g}<span>${esc(n.t)}</span></small>` : `<small class="mst">${esc(n.t)}</small>`).join('') + `</span>${sel ? CK : ''}</a>`
    : `<button role="${sel ? 'menuitemradio' : 'menuitem'}" ${sel ? `aria-checked="${!!x.on}"` : ''} class="${x.on ? 'on' : ''}${x.cls ? ' ' + x.cls : ''}" data-i="${i}"${x.off ? ' disabled aria-disabled="true"' : ''}>${x.ic ? `<span class="mic">${x.ic}</span>` : ''}<span>${esc(x.t)}${x.sub ? `<small>${esc(x.sub)}</small>` : ''}</span>${sel ? CK : ''}</button>`).join('');
  menu.dataset.kind = b.dataset.menu; menu.style.maxHeight = ''; menu.scrollTop = 0; menu.classList.add('on');   // data-kind: a menu may be styled by what it lists (design.css: nodes)
  // a title cut to its two lines gets the whole of it as a tooltip; one shown whole gets none (read twice otherwise)
  menu.querySelectorAll('a[role="menuitem"] .mt').forEach(m => { if (m.scrollHeight > m.clientHeight + 1) m.parentElement.parentElement.title = m.textContent; });
  // a list longer than the menu ends half way through a row, so it is plain there is more below
  if (menu.scrollHeight > menu.clientHeight + 1) {
    const rows = [...menu.children], h = menu.clientHeight;
    let k = 0; while (k + 1 < rows.length && rows[k + 1].offsetTop + rows[k + 1].offsetHeight <= h) k++;
    const cut = rows[k + 1] && rows[k + 1].offsetTop + rows[k + 1].offsetHeight / 2 <= h ? rows[k + 1] : rows[k];
    menu.style.maxHeight = Math.round(cut.offsetTop + cut.offsetHeight / 2) + 'px';
  }
  // under the button: from its left edge, or (a button in the right half of the screen) to its right edge
  const r = b.getBoundingClientRect(), w = menu.offsetWidth, vw = document.documentElement.clientWidth || innerWidth;
  const x = r.left + r.width / 2 > vw / 2 && r.right - w >= 8 ? r.right - w : r.left;
  menu.style.top = (r.bottom + scrollY + 6) + 'px'; menu.style.left = Math.max(8, Math.min(x + scrollX, vw - w - 8)) + 'px';
  if (e.detail === 0) (menu.querySelector('.on:not([disabled])') || menu.querySelector('button:not([disabled]), a[href]')).focus();   // opened from the keyboard
});
document.addEventListener('keydown', e => {
  // ArrowDown on the closed switcher opens it, as Enter does (the focus goes into the menu)
  if (!menu.classList.contains('on') && e.key === 'ArrowDown' && e.target.matches && e.target.matches('.top [data-menu="nodes"]')) { e.preventDefault(); return e.target.click(); }
  if (!menu.classList.contains('on')) return;
  if (e.key === 'Escape') { e.preventDefault(); return closeMenu(true); }
  const bs = [...menu.querySelectorAll('button:not([disabled]), a[href]')], i = bs.indexOf(document.activeElement);
  const to = e.key === 'ArrowDown' ? (i + 1) % bs.length : e.key === 'ArrowUp' ? (i - 1 + bs.length) % bs.length : e.key === 'Home' ? 0 : e.key === 'End' ? bs.length - 1 : -1;
  if (to >= 0 && bs.length) { e.preventDefault(); bs[to].focus(); bs[to].scrollIntoView({ block: 'nearest' }); }
  // Space opens a row that is a link as Enter does (a link alone would scroll the page)
  if (e.key === ' ' && i >= 0 && bs[i].matches('a[href]')) { e.preventDefault(); bs[i].click(); }
  // Tab leaves the menu from its button, so the focus moves on from there (not from the page's start)
  if (e.key === 'Tab') closeMenu(true);
});

// the reference lines are placed in pixels, so redraw when the column changes width
if (window.ResizeObserver) { let w = 0; new ResizeObserver(es => { const n = Math.round(es[0].contentRect.width); if (n !== w) { w = n; if (I.data) paint(true); } }).observe($('v-ins').querySelector('.col')); }

window.LK_INS = { draw };
})();
