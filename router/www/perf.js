/* lookout Performance: processor and memory now and over the last hour or 24 hours, split by the
   service using them (api op=perf, lib/lookout/analytics/perf.lua). The router rewrites the
   document every 10 s while this page asks for it.
   Groups have fixed ids (net wifi ads lookout dns sys, svc:<name> for any other service): the five
   named ones keep one colour each (slots 1-5 of the chart palette); the rest share the neutral
   "Other services", in the chart, its legend and its tooltip alike. The Services list gives the
   same numbers as the chart. */
(() => {
const L = window.LK; if (!L) return;
const { $, esc, arr, obj, plural, SI } = window.LOOKOUT_KIT, { call, say } = window.LOOKOUT_CALL;
const P = { epoch: 0, data: null, at: 0, rev: null, busy: false, err: '', range: 'h', sort: 'cpu', open: null, hi: null };
const put = (id, h) => { const el = $(id); if (el && el.__h !== h) { el.innerHTML = h; el.__h = h; } };
const num = v => typeof v === 'number' && isFinite(v);
// memory the way Home counts it (kB / 1000), so the two pages agree
const kb = k => { const v = k / 1000; return v >= 1000 ? (v / 1000).toFixed(1) + ' GB' : v >= 100 ? Math.round(v) + ' MB' : v >= 1 ? v.toFixed(1) + ' MB' : Math.round(k) + ' KB'; };
const mb = b => kb(b / 1024);
const mbn = b => mb(b).replace(/ (MB|GB|KB)$/, '');
const unit = b => mb(b).split(' ')[1];
const pct = v => num(v) ? (v < 10 && v > 0 ? v.toFixed(1) : String(Math.round(v))) + '%' : '—';
const clock = (t, short) => { const d = new Date(t * 1000), h = d.getHours(), m = d.getMinutes();
  return `${h % 12 || 12}${short && !m ? '' : ':' + String(m).padStart(2, '0')} ${h < 12 ? 'am' : 'pm'}`; };
const CHEV = '<svg class="chev" viewBox="0 0 24 24" aria-hidden="true"><path d="m9 6 6 6-6 6"/></svg>';

/* ---------- groups: names, colours ---------- */
const NAMES = {
  net: ['Network traffic', 'Moving packets between the internet and your devices'],
  wifi: ['Wi-Fi', 'The radios, devices joining and moving between access points'],
  ads: ['Ad blocker', 'Checks every name your devices look up against its lists'],
  lookout: ['lookout', 'Counts traffic and keeps the history you see here'],
  dns: ['Addresses and names', 'Gives devices their addresses and answers name lookups'],
  sys: ['Router system', 'Network setup, logs, the router\'s settings page and short tasks'],
  // services the router may run that have no group of their own (svc:<procd name>)
  'svc:nlbwmon': ['Data counter', 'Counts data per device for the router\'s settings page'],
  'svc:miniupnpd': ['Port opening', 'Opens ports when a game or app on your network asks'],
  'svc:sqm': ['Traffic shaping', 'Keeps the connection responsive while it is busy'],
  'svc:qos': ['Traffic shaping', 'Keeps the connection responsive while it is busy'],
  'svc:ddns': ['Dynamic address', 'Keeps a name pointing at your internet address'],
  'svc:openvpn': ['VPN', 'Encrypted connections to or from another network'],
  'svc:tailscale': ['VPN', 'Encrypted connections to or from another network'],
  'svc:zerotier': ['VPN', 'Encrypted connections to or from another network'],
  'svc:samba4': ['File sharing', 'Shares a USB drive with the devices on your network'],
  'svc:ksmbd': ['File sharing', 'Shares a USB drive with the devices on your network'],
  'svc:mwan3': ['Several internet lines', 'Balances traffic and switches lines when one fails'],
  'svc:collectd': ['Statistics', 'Records graphs for the router\'s settings page'],
  'svc:ttyd': ['Web terminal', 'A command line in the browser'],
  'svc:mosquitto': ['Smart home messages', 'Passes messages between smart home devices'] };
const SLOT = { net: 1, wifi: 2, ads: 3, lookout: 4, dns: 5 };
const ORDER = ['net', 'wifi', 'ads', 'lookout', 'dns'];
const name = id => NAMES[id] ? NAMES[id][0] : id.replace(/^svc:/, '');
const what = id => NAMES[id] ? NAMES[id][1] : 'A service the router runs';
// a service keeps its colour only where the chart draws it in that colour; one folded into Other services is grey everywhere
const col = id => `var(--pc${P.shown && P.shown.has(id) ? SLOT[id] : 0})`;
const sw = id => `<i class="psw" style="background:${col(id)}" aria-hidden="true"></i>`;

/* ---------- data ---------- */
async function poll() {
  if (P.busy) return; P.busy = true;
  const epoch = P.epoch;
  try {
    const j = await call('x', 'perf', null, null, { rev: P.data ? P.rev : null, onRev: r => { if (epoch === P.epoch) P.rev = r; } });
    if (epoch !== P.epoch) return;
    if (j !== null) P.data = j.disabled ? null : j;
    P.err = '';
  }
  catch (f) { if (epoch !== P.epoch) return; if (f.kind !== 'auth') P.err = say(f); }
  P.busy = false; P.at = P.data || P.err ? Date.now() : 0; paint();
}
const doc = () => obj(P.data);
// the history's shares come in tenths of a percent (123 is 12.3%)
const tenths = a => arr(a).map(v => (+v || 0) / 10);
// the history covers the range up to the router's last reading: readings older than that (kept from
// before lookout stopped for a while) drop out, so the axis always spans one hour or one day
const SPAN = { h: 3600, d: 86400 };
const hist = () => { const h = obj(obj(doc().hist)[P.range]), g = {}, sec = +h.sec || (P.range === 'h' ? 60 : 300), t = arr(h.t);
  const end = Math.max(+doc().t || 0, t.length ? +t[t.length - 1] + sec : 0), t0 = end - SPAN[P.range];
  const keep = a => arr(a).filter((v, i) => +t[i] + sec > t0);
  for (const [id, a] of Object.entries(obj(h.g))) g[id] = tenths(keep(a));
  return { sec, t0, t1: end, t: keep(t), cpu: tenths(keep(h.cpu)), mem: keep(h.mem), g }; };
// a group's value in one bucket (0 when it had none)
const gv = (h, id, i) => +(arr(h.g[id])[i]) || 0;
// the named services drawn in their own colour: a service that stayed under 0.5% the whole range joins Other services
const shown = h => ORDER.filter(id => arr(h.g[id]).some(v => +v >= 0.5));
const others = h => { const s = shown(h); return Object.keys(h.g).filter(id => !s.includes(id)); };
const otherAt = (h, i) => others(h).reduce((a, id) => a + gv(h, id, i), 0);
const RANGE = { h: 'in the last hour', d: 'in the last 24 hours' };

/* ---------- the page ---------- */
const wait = (b, s) => put('pfBody', `<div class="wait"><div class="xbig xstate">${b}</div><div class="sub">${s}</div></div>`);
function paint() {
  const d = doc();
  if (!P.data) return P.err ? wait(`Could not read the ${L.box()}'s performance`, esc(P.err)) : wait('Reading the processor and memory', 'The first numbers arrive in a few seconds.');
  if (d.pending) return wait('Reading the processor and memory', 'The first numbers arrive in a few seconds.');
  const h = hist();
  P.shown = new Set(h.t.length >= 2 ? shown(h) : ORDER);
  const was = $('pfBody').__h;
  put('pfBody', notice(d) + top(d, h) + `<div class="pfrow">${services(d, h)}<div class="pfside">${memory(d)}${peaks(h)}</div></div>`);
  // the charts only when something they show changed (app.js calls draw() every few seconds)
  const key = `${P.at}|${P.range}|${innerWidth}`;
  if ($('pfBody').__h !== was || key !== P.drawn) { P.drawn = key; charts(h); }
}
const card = (cls, inner) => `<div class="card2 ${cls}">${inner}</div>`;

// the one warning this page gives: memory nearly gone, and where to look
function notice(d) {
  const m = obj(d.mem); if (!num(m.total) || !num(m.avail)) return '';
  if (m.avail > Math.max(32 * 1048576, m.total * 0.08)) return '';
  const big = arr(d.groups).filter(g => num(g.mem_bytes)).sort((a, b) => b.mem_bytes - a.mem_bytes)[0];
  return `<div class="inset xr act pfwarn" role="status">${SI.slow}<div><b><span class="sr">Problem: </span>Memory is nearly full: ${mb(m.avail)} left</b><small>The ${L.box()} may stop a program to free memory, which can drop Wi-Fi or the internet for a moment.${big ? ` ${esc(name(big.id))} uses the most, ${mb(big.mem_bytes)}.` : ''}</small></div>
    <button class="btn2 ghost" data-pfs="mem" data-pfgo>See what uses it</button></div>`;
}

function readings(d) {
  const m = obj(d.mem), s = obj(d.cpu_split);
  const cpu = [...arr(d.cpu_cores).map((value, i) => [`Core ${i + 1}`, value]),
    ['Programs', s.user], ['System', s.sys], ['Interrupts', s.irq], ['Idle', s.idle], ['Interrupts per second', d.intr_s, n => n.toLocaleString()]];
  const mem = [['Available', m.avail], ['Free', m.free], ['Buffers', m.buffers], ['Cached', m.cached],
    ['Kernel objects', m.slab], ['Reclaimable', m.sreclaim], ['Non-reclaimable', m.sunreclaim]];
  if (m.swap_total > 0 && num(m.swap_free)) mem.push(['Swap used', m.swap_total - m.swap_free]);
  const items = [], buttons = [];
  for (const [key, title, rows, format] of [['cpu', 'Processor details', cpu, pct], ['mem', 'Memory details', mem, mb]]) {
    const cells = rows.filter(([, value]) => num(value)).map(([label, value, fmt]) =>
      `<div><dt>${label}</dt><dd>${(fmt || format)(value)}</dd></div>`);
    if (!cells.length) continue;
    if (P.readings === key) items.push(...cells);
    buttons.push(`<button class="btn2 ghost" data-pfd="${key}" aria-expanded="${P.readings === key}" aria-controls="pfReadings">${title}<svg class="li" width="14" height="14" viewBox="0 0 24 24" aria-hidden="true"><path d="m6 9 6 6 6-6"/></svg></button>`);
  }
  return buttons.length ? `<div class="pfdetails">${buttons.join('')}<dl id="pfReadings"${items.length ? '' : ' hidden'}>${items.join('')}</dl></div>` : '';
}

function top(d, h) {
  const m = obj(d.mem), used = num(m.total) && num(m.avail) ? m.total - m.avail : null, ld = arr(d.load), cores = +d.cores || null;
  const peak = h.cpu.length ? Math.max(...h.cpu) : null;
  // the history is by minute (the day by 5 minutes) while the big number is the last few seconds: say which,
  // so a busy moment now above the busiest minute never looks like a contradiction
  const pk = num(peak) ? (P.range === 'h' ? `busiest minute ${Math.round(peak)}%` : `busiest 5 minutes ${Math.round(peak)}%`) : '';
  const load = ld.length ? `<span tabindex="0" data-tip="${esc(`Work waiting for the processor, averaged over 1, 5 and 15 minutes: ${ld.map(x => (+x).toFixed(2)).join(', ')}.${cores ? ` Above ${cores} means work is queueing.` : ''}`)}">load ${(+ld[0]).toFixed(2)}</span>` : '';
  const stats = [
    `<div><span class="k">Processor</span><div class="v"><span class="xbig">${num(d.cpu_pct) ? Math.round(d.cpu_pct) : '—'}</span>${num(d.cpu_pct) ? '<span class="u t">%</span>' : ''}</div><span class="note">${[cores ? plural(cores, 'core') : '', load, pk].filter(Boolean).join(' · ')}</span></div>`,
    `<div><span class="k">Memory used</span><div class="v"><span class="xbig">${used == null ? '—' : mbn(used)}</span>${used == null ? '' : `<span class="u">${unit(used)}</span><span class="n">of ${mb(m.total)}</span>`}</div><span class="note">${num(m.avail) ? `${mb(m.avail)} available` : ''}</span></div>`,
    num(d.temp_c) ? `<div><span class="k">Temperature</span><div class="v"><span class="xbig">${Math.round(d.temp_c)}</span><span class="u t">°C</span></div><span class="note">Highest reading</span></div>` : ''].filter(Boolean);
  const ids = shown(h), oth = others(h).length || arr(d.groups).some(g => !SLOT[g.id]);
  const legend = ids.map(id => `<span>${sw(id)}${esc(name(id))}</span>`).join('') + (oth ? `<span>${sw('sys')}Other services</span>` : '');
  const enough = h.t.length >= 2;
  return card('pftop', `<div class="th"><h2>Processor and memory</h2><div class="r chips" role="group" aria-label="Time range">${[['h', 'Last hour'], ['d', 'Last 24 hours']].map(([k, l]) => `<button class="chip${P.range === k ? ' on' : ''}" data-pfr="${k}" aria-pressed="${P.range === k}">${l}</button>`).join('')}</div></div>
    <div class="pfnow">${stats.join('')}</div>${readings(d)}
    ${enough ? `<div><div class="pfck"><b>Processor by service</b><span class="note">share of the whole processor</span><div class="pflg">${legend}</div></div><div class="pfplot" id="pfCpu"></div></div>
    <div><div class="pfck"><b>Memory used</b><span class="note">dashed line: all ${mb(m.total || 0)}</span></div><div class="pfplot" id="pfMem"></div></div>`
    : `<div class="inset pfnone">${SI.off}<div>The charts fill in as the ${L.box()} keeps readings: the first points within ${P.range === 'h' ? 'two minutes' : 'ten minutes'}.</div></div>`}`);
}

// a list of services (not a table: each row is one button that opens its programs)
function services(d, h) {
  const n = h.t.length, avg = id => n ? arr(h.g[id]).reduce((a, v) => a + (+v || 0), 0) / n : null, total = obj(d.mem).total;
  const rows = arr(d.groups).slice()
    .sort((a, b) => P.sort === 'mem' ? (b.mem_bytes || 0) - (a.mem_bytes || 0) || (b.cpu_pct || 0) - (a.cpu_pct || 0) : (b.cpu_pct || 0) - (a.cpu_pct || 0) || (b.mem_bytes || 0) - (a.mem_bytes || 0));
  // bars against the whole: all of the processor, all of the memory
  const bar = (v, of) => `<span class="pfm" aria-hidden="true"><i style="width:${Math.min(100, Math.max(v > 0 ? 2 : 0, v / of * 100))}%"></i></span>`;
  const avgL = P.range === 'h' ? 'Average, last hour' : 'Average, last 24 hours';
  const row = g => { const on = P.open === g.id, a = avg(g.id), pid = `pfp-${g.id.replace(/[^a-z0-9]/gi, '_')}`;
    const label = `${name(g.id)}: processor ${pct(g.cpu_pct)} now${a == null ? '' : `, ${pct(a)} on average`}, memory ${num(g.mem_bytes) ? mb(g.mem_bytes) : 'counted under Core system'}`;
    return `<li class="pfr${on ? ' open' : ''}"><button class="pfb" data-pfo="${esc(g.id)}" aria-expanded="${on}" aria-controls="${pid}" aria-label="${esc(label)}">
      <span class="c1">${sw(g.id)}<span class="nm"><b>${esc(name(g.id))}</b><small>${esc(what(g.id))}</small></span></span>
      <span class="c2">${bar(g.cpu_pct || 0, 100)}<span class="nv2">${pct(g.cpu_pct)}</span></span>
      <span class="c3"><span class="nv2 dim">${a == null ? '—' : pct(a)}</span></span>
      <span class="c4">${num(g.mem_bytes) ? `${bar(g.mem_bytes, total || g.mem_bytes)}<span class="nv2">${mb(g.mem_bytes)}</span>` : '<span class="nv2 dim">—</span>'}</span>
      ${CHEV}</button>
      <div id="${pid}"${on ? '' : ' hidden'}>${on ? procs(g) : ''}</div></li>`; };
  return card('pfsvc', `<div class="th"><h2>Services</h2><span class="note">what each one uses now</span><div class="r chips" role="group" aria-label="Sort by">${[['cpu', 'Processor'], ['mem', 'Memory']].map(([k, l]) => `<button class="chip${P.sort === k ? ' on' : ''}" data-pfs="${k}" aria-pressed="${P.sort === k}">${l}</button>`).join('')}</div></div>
    <div class="pftab" id="pfSvc"><div class="pfh" aria-hidden="true"><span>Service</span><span>Processor</span><span class="c3">${avgL}</span><span>Memory</span><span></span></div>
    <ul aria-label="Services">${rows.map(row).join('')}</ul></div>`);
}
function procs(g) {
  const desc = `<p class="pfd">${esc(what(g.id))}.</p>`;
  if (g.id === 'net') return `<div class="pfp">${desc}<p>The ${L.box()} does this work itself as packets arrive, outside any program, so it has no memory of its own here: that is counted under Core system. It grows with how much your devices download and upload.</p></div>`;
  const l = arr(g.top);
  return `<div class="pfp">${desc}${l.length ? `<table><thead><tr><th>Program</th><th class="r">Processor</th><th class="r">Memory</th></tr></thead><tbody>
    ${l.map(p => `<tr><td><code>${esc(p.name)}</code></td><td class="r">${pct(p.cpu_pct)}</td><td class="r">${num(p.mem_bytes) ? mb(p.mem_bytes) : '—'}</td></tr>`).join('')}</tbody></table>` : ''}
    ${+g.n > l.length ? `<p>${plural(+g.n, 'program')} in all; the busiest ${l.length} are listed.</p>` : ''}</div>`;
}

// where memory goes: the parts in use, then what is available (cache it hands back, and free), as Memory used counts it
function memory(d) {
  const m = obj(d.mem); if (!num(m.total)) return '';
  const free = Math.max(0, m.free || 0), cache = Math.max(0, m.cache || 0), avail = num(m.avail) ? m.avail : free + cache;
  const used = [['services', 'Services', 'The services listed on this page', 'var(--pm1)'], ['files', 'Files in memory', 'Temporary files, kept until a restart', 'var(--pm2)'],
    ['core', 'Core system', `Memory the ${L.box()} keeps for its own work, such as tracking connections`, 'var(--pm3)']]
    .map(([k, l, s, c]) => ({ k, l, s, c, v: Math.max(0, +m[k] || 0) }));
  const seg = [...used.map(p => `<i style="flex:${p.v};background:${p.c}"></i>`), cache > 0 ? `<i class="hat" style="flex:${cache}"></i>` : '', free > 0 ? `<i class="fr" style="flex:${free}"></i>` : ''];
  return card('pfmem', `<div class="th"><h2>Where memory goes</h2></div>
    <div class="pfsplit" role="img" aria-label="${esc(used.map(p => `${p.l} ${mb(p.v)}`).join(', ') + `, available ${mb(avail)}`)}">${seg.join('')}</div>
    <div class="pfmr">${used.map(p => `<div><i class="psw" style="background:${p.c}" aria-hidden="true"></i><span>${p.l}<small>${p.s}</small></span><em>${mb(p.v)}</em></div>`).join('')}
      <div><i class="psw av" aria-hidden="true"><i class="hat"></i><i class="fr"></i></i><span>Available<small>${mb(free)} free, and ${mb(cache)} of recently read files the ${L.box()} hands back when a program needs it</small></span><em>${mb(avail)}</em></div></div>`);
}

// the three busiest moments in the range, biggest first, each with the service that used the most then
function peaks(h) {
  const n = h.t.length; if (n < 2) return '';
  const sorted = h.cpu.map((v, i) => i).sort((a, b) => h.cpu[b] - h.cpu[a]), med = h.cpu.slice().sort((a, b) => a - b)[Math.floor(n / 2)];
  const pick = [];
  for (const i of sorted) { if (h.cpu[i] < Math.max(10, med * 1.5 + 3)) break; if (pick.every(j => Math.abs(j - i) > 3)) pick.push(i); if (pick.length === 3) break; }
  const topId = i => Object.keys(h.g).reduce((a, id) => gv(h, id, i) > gv(h, a, i) ? id : a, Object.keys(h.g)[0] || 'sys');
  return card('pfpk', `<div class="th"><h2>Busiest moments</h2><span class="note">${RANGE[P.range]}</span></div>
    ${pick.length ? `<ul class="pfpl">${pick.map(i => { const id = topId(i);
      return `<li><button data-pfi="${i}" aria-label="${esc(`${clock(h.t[i])}: ${pct(h.cpu[i])} busy, ${name(id)} used ${pct(gv(h, id, i))}. Show in the chart`)}"><span class="t">${clock(h.t[i])}</span><span class="w">${sw(id)}<span>${esc(name(id))}<small>${pct(gv(h, id, i))} of the processor</small></span></span><em>${pct(h.cpu[i])}</em>${CHEV}</button></li>`; }).join('')}</ul>`
    : `<p class="note pfq">No spikes: the processor stayed near ${pct(med)} ${RANGE[P.range]}.</p>`}`);
}

/* ---------- charts: one time axis, one crosshair across both ---------- */
const PAD = { r: 52, t: 10, b: 22 };
function frame(h, el, ht) {
  const w = el.clientWidth || 600, iw = w - PAD.r, ih = ht - PAD.t - PAD.b, sec = h.sec;
  const { t0, t1 } = h, x = t => (t - t0) / Math.max(1, t1 - t0) * iw;
  return { w, ht, iw, ih, sec, t0, t1, x };
}
// contiguous runs of buckets: a gap (lookout stopped) leaves the chart empty there
function runs(h) { const out = []; let cur = [];
  h.t.forEach((t, i) => { if (cur.length && t - h.t[cur[cur.length - 1]] > h.sec * 1.5) { out.push(cur); cur = []; } cur.push(i); }); if (cur.length) out.push(cur); return out; }
// time labels on whole quarter hours (or whole 3 or 6 hours), never closer than a label's width
function xticks(f) {
  const step = P.range === 'h' ? (f.iw < 420 ? 1800 : 900) : (f.iw < 640 ? 6 : 3) * 3600, off = new Date().getTimezoneOffset() * 60;
  let out = '', last = -1e9;
  for (let t = Math.ceil((f.t0 - off) / step) * step + off; t <= f.t1; t += step) {
    const x = f.x(t); if (x < 30 || x > f.iw - 30 || x - last < 72) continue;
    last = x; out += `<text class="tk" x="${x.toFixed(1)}" y="${f.ht - 5}" text-anchor="middle">${clock(t, true)}</text>`;
  }
  return out;
}
// the stretches with no readings (lookout was not running, or had just restarted): between two runs,
// and before the first reading when the range starts earlier. [from, to] in seconds.
function holes(h) {
  const rs = runs(h), out = [];
  if (h.t.length && h.t[0] - h.t0 > h.sec * 1.5) out.push([h.t0, h.t[0]]);
  for (let k = 1; k < rs.length; k++) out.push([h.t[rs[k - 1][rs[k - 1].length - 1]] + h.sec, h.t[rs[k][0]]]);
  return out;
}
// every stretch is shaded on both charts and named on the processor chart where the words fit;
// pointing at one, however narrow, says when it was
function shade(f, h) {
  return holes(h).map(([p, q]) => `<rect class="hole" x="${f.x(p).toFixed(1)}" y="${PAD.t}" width="${Math.max(1, f.x(q) - f.x(p)).toFixed(1)}" height="${f.ih}"/>`).join('');
}
function gaps(f, h) {
  let out = '';
  for (const [a, b] of holes(h).map(([p, q]) => [f.x(p), f.x(q)]))
    if (b - a >= 76) out += `<text class="gap" x="${((a + b) / 2).toFixed(1)}" y="${(PAD.t + f.ih / 2 + 4).toFixed(1)}" text-anchor="middle">No readings</text>`;
  return out;
}
// a run's outline: flat across each bucket's middle, out to the run's two edges
const outline = (f, h, run, y) => [f.x(h.t[run[0]]), ...run.map(i => f.x(h.t[i] + h.sec / 2)), f.x(h.t[run[run.length - 1]] + h.sec)]
  .map((x, j) => `${x.toFixed(1)},${y(Math.max(0, Math.min(run.length - 1, j - 1))).toFixed(1)}`);
function charts(h) {
  const ce = $('pfCpu'), me = $('pfMem'); if (!ce || !me) return;
  const small = innerWidth < 760, fc = frame(h, ce, small ? 170 : 220), fm = frame(h, me, small ? 96 : 110);
  const peak = Math.max(...h.cpu, 1), ymax = peak <= 20 ? 25 : peak <= 45 ? 50 : 100;
  const yc = v => PAD.t + fc.ih - Math.min(v, ymax) / ymax * fc.ih;
  let s = '';
  for (let v = 0, step = ymax === 25 ? 5 : ymax === 50 ? 10 : 25; v <= ymax; v += step) { s += `<line class="gl" x1="0" x2="${fc.iw}" y1="${yc(v)}" y2="${yc(v)}"/><text class="tk" x="${fc.w - 2}" y="${yc(v) + 4}" text-anchor="end">${v}%</text>`; }
  s += shade(fc, h);
  // stacked bands bottom-up: the named services shown, then everything else
  const series = [...shown(h).map(id => ({ id, at: i => gv(h, id, i) })), { id: 'sys', at: i => otherAt(h, i) }];
  for (const run of runs(h)) {
    const acc = run.map(() => 0);
    for (const se of series) {
      const lo = acc.slice(); run.forEach((i, k) => acc[k] += se.at(i));
      if (acc.every((v, k) => v === lo[k])) continue;
      const hi = acc.slice();
      s += `<path class="band" fill="${col(se.id)}" d="M${outline(fc, h, run, k => yc(hi[k])).join('L')}L${outline(fc, h, run, k => yc(lo[k])).reverse().join('L')}Z"/>`;
    }
  }
  const pi = h.cpu.indexOf(Math.max(...h.cpu)), px = fc.x(h.t[pi] + h.sec / 2), py = yc(h.cpu[pi]);
  s += `<circle class="pk" cx="${px}" cy="${py}" r="3.5"/><text class="pkl" x="${Math.min(fc.iw - 16, Math.max(16, px))}" y="${Math.max(10, py - 8)}" text-anchor="middle">${pct(h.cpu[pi])}</text>`;
  const span = P.range === 'h' ? 'the last hour' : 'the last 24 hours';
  ce.innerHTML = `<svg width="${fc.w}" height="${fc.ht}" role="img" aria-label="Processor use by service over ${span}, peak ${pct(h.cpu[pi])}. The Services list gives the same numbers.">${s}${gaps(fc, h)}${xticks(fc)}<line class="xh" y1="${PAD.t}" y2="${PAD.t + fc.ih}" visibility="hidden"/></svg><div class="pftip" hidden></div>`;
  // memory used, against all of it (kB, as Home counts)
  const total = obj(doc().mem).total / 1024 || Math.max(...h.mem) * 1.2, ym = v => PAD.t + fm.ih - v / total * fm.ih;
  let m = '';
  const mt = total >= 4e5 ? 2e5 : total >= 2e5 ? 1e5 : 5e4, last = Math.floor((total - 1) / mt) * mt;
  for (let v = 0; v < total; v += mt) m += `<line class="gl" x1="0" x2="${fm.iw}" y1="${ym(v)}" y2="${ym(v)}"/><text class="tk" x="${fm.w - 2}" y="${ym(v) + 4}" text-anchor="end">${Math.round(v / 1000)}${v === last && v ? ' MB' : ''}</text>`;
  m += `<line class="cap" x1="0" x2="${fm.iw}" y1="${ym(total)}" y2="${ym(total)}"/>`;
  m += shade(fm, h);
  for (const run of runs(h)) {
    const pts = outline(fm, h, run, k => ym(h.mem[run[k]]));
    m += `<path class="mf" d="M${pts.join('L')}L${fm.x(h.t[run[run.length - 1]] + h.sec)},${ym(0)}L${fm.x(h.t[run[0]])},${ym(0)}Z"/><path class="ml" d="M${pts.join('L')}"/>`;
  }
  me.innerHTML = `<svg width="${fm.w}" height="${fm.ht}" role="img" aria-label="Memory used over ${span}, in MB">${m}${xticks(fm)}<line class="xh" y1="${PAD.t}" y2="${PAD.t + fm.ih}" visibility="hidden"/></svg><div class="pftip" hidden></div>`;
  [[ce, fc], [me, fm]].forEach(([el, f]) => {
    el.onpointermove = e => { const r = el.getBoundingClientRect(), t = f.t0 + (e.clientX - r.left) / f.iw * (f.t1 - f.t0);
      // over a stretch with no readings, say when it was rather than show a reading from either side
      const hole = holes(h).find(([a, b]) => t >= a && t < b);
      if (hole) { P.hi = null; show(h, null); return showHole(el, f, hole, e.clientX - r.left); }
      let i = 0; h.t.forEach((x, j) => { if (Math.abs(x + h.sec / 2 - t) < Math.abs(h.t[i] + h.sec / 2 - t)) i = j; });
      show(h, i, el); };
    el.onpointerleave = () => { P.hi = null; show(h, null); };
  });
  if (P.hi != null && P.hi < h.t.length) show(h, P.hi, ce);
}
// the tooltip over a stretch with no readings: its start and end, no crosshair
function showHole(el, f, [a, b], x) {
  const tip = el.querySelector('.pftip'); if (!tip) return;
  tip.innerHTML = `<div class="h"><span>No readings</span></div><div class="rw"><span>${clock(a)} to ${clock(b)}</span></div>`;
  tip.hidden = false;
  const tw = tip.offsetWidth; tip.style.left = (x + 14 + tw > f.iw ? Math.max(0, x - tw - 14) : x + 14) + 'px';
}
// the crosshair on both charts, the tooltip on the one pointed at; its rows match the legend
function show(h, i, on) {
  P.hi = i;
  for (const [id, f] of [['pfCpu', 0], ['pfMem', 1]]) {
    const el = $(id); if (!el) continue;
    const xh = el.querySelector('.xh'), tip = el.querySelector('.pftip');
    if (i == null) { xh.setAttribute('visibility', 'hidden'); tip.hidden = true; continue; }
    const w = el.clientWidth - PAD.r, x = (h.t[i] + h.sec / 2 - h.t0) / Math.max(1, h.t1 - h.t0) * w;
    xh.setAttribute('x1', x); xh.setAttribute('x2', x); xh.setAttribute('visibility', 'visible');
    if (el !== on) { tip.hidden = true; continue; }
    if (f === 0) {
      const named = shown(h).filter(k => gv(h, k, i) >= 0.05).sort((a, b) => gv(h, b, i) - gv(h, a, i));
      const sub = others(h).filter(k => gv(h, k, i) >= 0.05).sort((a, b) => gv(h, b, i) - gv(h, a, i)).slice(0, 3);
      tip.innerHTML = `<div class="h"><span>${clock(h.t[i])}</span><span>${pct(h.cpu[i])}</span></div>`
        + named.map(k => `<div class="rw">${sw(k)}<span>${esc(name(k))}</span><em>${pct(gv(h, k, i))}</em></div>`).join('')
        + (otherAt(h, i) >= 0.05 ? `<div class="rw">${sw('sys')}<span>Other services</span><em>${pct(otherAt(h, i))}</em></div>` + sub.map(k => `<div class="rw sub"><span>${esc(name(k))}</span><em>${pct(gv(h, k, i))}</em></div>`).join('') : '');
    } else {
      const tot = obj(doc().mem).total;
      tip.innerHTML = `<div class="h"><span>${clock(h.t[i])}</span><span>${kb(h.mem[i])}</span></div>${tot ? `<div class="rw"><span>of ${mb(tot)}</span><em>${Math.round(h.mem[i] * 1024 / tot * 100)}%</em></div>` : ''}`;
    }
    tip.hidden = false;
    const tw = tip.offsetWidth; tip.style.left = (x + 14 + tw > w ? Math.max(0, x - tw - 14) : x + 14) + 'px';
  }
}

/* ---------- wiring ---------- */
// called by app.js on every refresh while the page is open
function draw() { if (Date.now() - P.at > 10000) poll(); paint(); }
document.addEventListener('click', e => {
  const t = e.target; if (!t.closest || !t.closest('#v-perf')) return;
  const details = t.closest('[data-pfd]');
  if (details) {
    const key = details.dataset.pfd;
    P.readings = P.readings === key ? null : key;
    paint();
    document.querySelector(`[data-pfd="${key}"]`)?.focus({ preventScroll: true });
    return;
  }
  const r = t.closest('[data-pfr]'); if (r) { P.range = r.dataset.pfr; P.hi = null; return paint(); }
  const sb = () => matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth';
  const s = t.closest('[data-pfs]'); if (s) { P.sort = s.dataset.pfs; paint(); if (s.hasAttribute('data-pfgo')) $('pfSvc')?.scrollIntoView({ block: 'start', behavior: sb() }); return; }
  const o = t.closest('[data-pfo]'); if (o) { P.open = P.open === o.dataset.pfo ? null : o.dataset.pfo; return paint(); }
  const k = t.closest('[data-pfi]'); if (k) { const el = $('pfCpu'); if (el) { el.scrollIntoView({ block: 'nearest', behavior: sb() }); show(hist(), +k.dataset.pfi, el); } }
});
addEventListener('resize', () => { if (P.data && document.querySelector('#v-perf.on')) { $('pfBody').__h = null; paint(); } });
function clear() {
  if (P.busy || P.data || P.at) {
    P.epoch++;
    P.busy = false; P.data = P.rev = P.open = P.hi = P.readings = null;
    P.at = 0; P.err = '';
    put('pfBody', '');
  }
}
window.LK_PERF = { draw, clear, data: () => P.data };
})();
