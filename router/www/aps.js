/* lookout Access points page: every box that gives out Wi-Fi in the home, this router first. The list (#apPage) says
   what each one needs in one sentence and one action, and which channels clash; each box has its own page (the node id
   rides in history.state, like a device's: app.js go('aps', id)) with its devices weakest first, radios, wired ports,
   today's moves, its activity from Logs and how lookout is connected to it. Adding one, connecting it again, changing
   how it is read, renaming it and changing its address are dialogs here (#addDlg, #renDlg). The sentences are
   model.js's (apNeed, apFeed); the channel clashes are model.js apClash. */
(() => {
const L = window.LK; if (!L || !L.ap) return;
const K = L.ap, PM = window.LOOKOUT_MODEL, { $, esc, plural, toast, copyText, SI } = window.LOOKOUT_KIT, { call, say } = window.LOOKOUT_CALL;
const D = () => L.D();
const A = { weak: false, all: false, fresh: null, drawn: '' };   // the page's own state: the weak filter, Show all (phones), the one just connected

/* ---------- words and small parts ---------- */
const AP_ERR = { name: "Use letters or digits, up to 48 characters, without < > \" ' ` or \\.", exists: 'That one is already on the list.',
  full: 'The list holds 8 access points. Remove one first.', mac: 'That device has no usable hardware address. Type its address instead.',
  need: 'Pick a device or type an address.', busy: 'The router is busy. Try again.', gone: 'It is no longer on the list.',
  blocked: 'That device is blocked. Unblock it first: an access point leaves the device list, and its Unblock button with it.',
  setup: 'Run the setup command on it first.', ap_mode: 'Only the main router can do this.',
  cannot_host: 'There isn’t room for lookout on it. Read its device list instead.' };
const MAX = 8;
const apEg = () => (D().router.lan_ip || '').replace(/\.\d+$/, '.20') || '10.0.0.20';
const apErrAddr = () => `Enter a local network address (10.x, 172.16–31.x or 192.168.x), like ${apEg()}.`;
const apErrSelf = () => 'That is this router’s own address.';
const VIA = { ubus: 'Its device list, read-only', lookout: 'lookout, installed on it', ping: 'Answering checks only' };
const LINK = { ssh: 'Private, its key checked', http: 'Readable on your network' };
const GIVES = { ubus: 'lookout reads its device list over a sign-in that can only read.', lookout: 'lookout on it reports its devices, radios and wired ports to this router.',
  ping: 'lookout checks every minute that it answers.' };
// (via, and source for an older router's document: one also confirmed as another lookout keeps source 'lookout')
const viaOf = n => n.self ? 'self' : n.via === 'lookout' || n.source === 'feed' ? 'lookout' : n.via === 'ubus' || n.source === 'ubus' ? 'ubus' : 'ping';
// a clock time never breaks across lines ("9:00 / pm")
const nwT = t => esc(t).replace(/\b(\d{1,2}:\d{2}(?:\s?[ap]m)?)/gi, '<span class="nw">$1</span>');
const gl = K.gl, itx = (k, t, cls = '') => `<span class="itx${cls ? ' ' + cls : ''}">${gl(k)}<span>${t}</span></span>`;
const spinx = t => `<span class="itx"><span class="gl"><span class="spin" aria-hidden="true"></span></span><span>${t}</span></span>`;
const LI = { back: '<path d="m15 6-6 6 6 6"/>', chev: '<path d="m9 6 6 6-6 6"/>', router: '<rect x="3" y="13" width="18" height="7" rx="2"/><path d="M7 16.5h.01M11 16.5h.01M7 13V8M17 13V8"/>' };
const li = (k, px = 16) => `<svg class="li" viewBox="0 0 24 24" width="${px}" height="${px}" aria-hidden="true">${LI[k]}</svg>`;
const DOTS = '<svg viewBox="0 0 16 16" aria-hidden="true"><circle cx="3" cy="8" r="1.4"/><circle cx="8" cy="8" r="1.4"/><circle cx="13" cy="8" r="1.4"/></svg>';
// the maker's logo where its model names one (icons.js), else the generic box
const MAKER = [[/tp-?link|archer|deco/i, 'tplink'], [/xiaomi|redmi/i, 'xiaomi']];
const brandOf = m => { const x = m && MAKER.find(([re]) => re.test(m)); return x && K.BRAND[x[1]] ? x[1] : null; };
const boxIcon = (n, px = 16) => { const b = brandOf(n.model); return b ? K.brandSvg(b, px) : n.self ? li('router', px) : L.svgI('ap', px); };
const devLabel = mac => { const d = D().byMac[mac]; return d ? d._c.label : mac; };
const nodeName = id => K.nodeNm(id, true);
const firmware = f => f ? String(f).replace(/\s+r\d+-[0-9a-f]+$/i, '') : '';
const portName = p => /^lan(\d+)$/i.test(p) ? `LAN ${p.slice(3)}` : /^wan$/i.test(p) ? 'WAN' : p;
// a box plugged into another access point (n.parent, nodes.chain): that box, when it is on the list
const parentOf = n => n && n.parent ? named().find(x => x.id === n.parent.node) || null : null;
// the boxes plugged into this one's port, and every box below a list of boxes (their ids)
const kidsOn = (n, port) => n.self ? [] : named().filter(x => x.parent && x.parent.node === n.id && x.parent.port === port);
function below(l) { const ids = new Set(l.map(x => x.id)); let more = true;
  while (more) { more = false; named().forEach(x => { if (x.parent && ids.has(x.parent.node) && !ids.has(x.id)) { ids.add(x.id); more = true; } }); }
  return ids; }
// the list's order with each box under the one it is plugged into (three levels at most); the rest keep their place
function nest(rows) {
  const ids = new Set(rows.map(r => r.id)), kid = r => !!(r.n.parent && r.n.parent.node !== r.id && ids.has(r.n.parent.node)), out = [];
  const put = (r, lvl) => { if (out.includes(r)) return; r.lvl = Math.min(lvl, 3); out.push(r); rows.filter(k => kid(k) && k.n.parent.node === r.id).forEach(k => put(k, lvl + 1)); };
  rows.filter(r => !kid(r)).forEach(r => put(r, 1));
  rows.forEach(r => { if (!out.includes(r)) { r.lvl = 1; out.push(r); } });
  return out;
}
const nowS = () => D().ts || Math.floor(Date.now() / 1000);
const dayKey = ts => window.LOOKOUT_KIT.dkey(new Date(ts * 1000));
const midnight = () => { const d = new Date(nowS() * 1000); d.setHours(0, 0, 0, 0); return d.getTime() / 1000; };
// "12:48 pm" today, else the day
const when = ts => dayKey(ts) === dayKey(nowS()) ? K.clk(ts) : `${K.dayName(dayKey(ts))}, ${K.clk(ts)}`;

/* ---------- what each box is: this router first, then the access points the owner named ---------- */
function selfNode() {
  const d = D(), n = d.nodes.find(x => x.self) || { id: 'self', self: true, name: d.router.hostname || 'This router', state: 'ok' };
  return { ...n, id: 'self', self: true, title: 'This router', model: d.router.model, ip: d.router.lan_ip, state: 'ok',
    uptime_s: d.router.uptime_s, mem_total_bytes: d.router.mem_total_bytes, mem_avail_bytes: d.router.mem_avail_bytes, firmware: d.router.firmware };
}
// (one that is also a confirmed other lookout has that lookout's id, while its devices, radios and moves name its ap_id:
// the page goes by the ap_id, PM.nodeKey)
const named = () => D().aps.filter(n => n.ap_id).map(n => n.id === n.ap_id ? n : { ...n, id: n.ap_id });
const nodeOf = id => id === 'self' ? selfNode() : named().find(n => n.id === id) || null;
const radiosOf = n => (n.self ? D().radios : D().apRadios.filter(r => r.node === n.id)).slice().sort((a, b) => ['5', '2.4', '6'].indexOf(a.band) - ['5', '2.4', '6'].indexOf(b.band));
const devsOf = n => D().devices.filter(d => d.link === 'wifi' && (n.self ? !d.node : d.node === n.id));
const weakOf = l => l.filter(d => d.sig && d.sig < K.SIG_GOOD);
const lastRoam = d => d.roams.length ? d.roams[d.roams.length - 1] : null;
// a box that stopped answering: its devices that moved on since (now on another box), and the ones not heard from
function wentOf(n) {
  const t = (n.last_ok || 0) - 120, d = D();
  const moved = d.devices.filter(x => (x.node || 'self') !== n.id && x.link === 'wifi' && (r => r && r[1] === n.id && r[0] >= t)(lastRoam(x)));
  const held = d.devices.filter(x => x.node === n.id && x.held);
  return { moved, held };
}
function wentText(n) {
  const { moved, held } = wentOf(n), names = l => K.andList(l.length > 3 ? [...l.slice(0, 2).map(x => x._c.label), `${l.length - 2} more`] : l.map(x => x._c.label));
  const out = moved.slice(0, 3).map(x => `${x._c.label} moved to ${x.node ? nodeName(x.node) : 'this router'}.`);
  if (moved.length > 3) out.push(`${moved.length - 3} more moved to your other boxes.`);
  if (held.length) out.push(`${names(held)} ${held.length === 1 ? 'is' : 'are'} offline.`);
  return out.join(' ');
}
const needOf = n => n.self ? null : PM.apNeed(n, { clk: K.clk, dur: K.durH, went: n.state === 'down' ? wentText(n) : '', name: n.name });
const live = n => n.self || (PM.apShares(n) && ['ok', 'stale'].includes(n.state));
const noWifi = n => n.self && !D().radios.length;   // a router with no Wi-Fi of its own (its access points have it)

/* ---------- channels: who shares the air ---------- */
function clashes() {
  const bx = [selfNode(), ...named()].filter(live).map(n => ({ id: n.id, name: n.self ? 'This router' : n.name, radios: radiosOf(n) })).filter(b => b.radios.length);
  return { ...PM.apClash(bx), boxes: bx };
}
function chanLines(cl) {
  let html = '';
  for (const band of ['5', '2.4', '6']) {
    const ps = cl.pairs.filter(p => p.band === band); if (!ps.length) continue;
    const on = cl.boxes.map(b => [b, b.radios.find(r => r.band === band)]).filter(x => x[1]).sort((x, y) => x[1].channel - y[1].channel);
    // (each box after a dot that the wrapper clips at the start of every line, like the system line: no dangling "·")
    const map = on.map(([b, r]) => { const f = cl.flag[b.id] && cl.flag[b.id][band], sp = PM.apSpan(band, r.channel, r.width_mhz), wide = band !== '2.4' && r.width_mhz >= 160;
      return `<span class="cm${f ? ' f' : ''}">${f ? gl('slow') : ''}<b>${wide && sp ? `${sp[0]}–${sp[1]}` : r.channel}</b> ${esc(b.name)}${wide ? ` <small>(${r.width_mhz} MHz)</small>` : ''}</span>`; }).join('');
    // one sentence per group of boxes that clash (three on one channel are one group, two pairs on two channels two)
    html += `<div class="chl"><span class="bd">${band} GHz</span><span class="cmw"><span class="cmap">${map}</span></span>${PM.apChanFixes(ps, cl.boxes, band).map(t => `<p>${esc(t)}</p>`).join('')}</div>`;
  }
  return html;
}

/* ---------- boxes lookout found that are not on the list yet ---------- */
function found() {
  const d = D(), on = named(), ips = new Set(on.map(n => n.ip).filter(Boolean)), macs = new Set(on.map(n => n.mac).filter(Boolean));
  const lks = [...(d.lookouts || []), ...d.aps.filter(n => !n.ap_id && n.source === 'lookout').map(n => ({ name: n.name, addr: n.ip, mode: 'ap', mac: n.mac, model: n.model }))]
    .filter(p => p.mode === 'ap' && p.addr && !p.main && !ips.has(p.addr) && !(p.mac && macs.has(p.mac)));
  const seen = new Set(), out = [];
  for (const p of lks) { if (seen.has(p.addr)) continue; seen.add(p.addr);
    const dv = d.devices.find(x => x.ip === p.addr); out.push({ kind: 'lk', key: 'lk:' + p.addr, name: p.name, ip: p.addr, mac: (dv && dv.mac) || p.mac || null, why: 'Already runs lookout as an access point' }); }
  for (const x of d.devices) { if (macs.has(x.mac) || (x.ip && (ips.has(x.ip) || seen.has(x.ip)))) continue;
    if (PM.apOui(x) && x.ip && !WEB.has(x.mac)) runsOf(x);
    const why = PM.apLooks(x, WEB.get(x.mac)); if (!why) continue;
    out.push({ kind: 'dev', key: x.mac, name: x._c.label, ip: x.ip, mac: x.mac, why, dev: x }); }
  // (the ones the name says first: a maker's MAC alone is the weaker hint)
  return out.sort((a, b) => (a.kind === 'dev' && PM.apOui(a.dev) ? 1 : 0) - (b.kind === 'dev' && PM.apOui(b.dev) ? 1 : 0)).slice(0, 4);
}
/* A box only its maker's MAC suggests: what its web page is (the Add pre-check, op=ap_probe), asked once per page load
   and one at a time. OpenWrt's says it is one; a page of something else, or none, rules it out. */
const WEB = new Map();
let runsBusy = false;
async function runsOf(x) {
  if (runsBusy || D().ap) return; runsBusy = true; WEB.set(x.mac, null);
  try { const r = await call('x', 'ap_probe', { addr: x.ip }); WEB.set(x.mac, (r && r.runs) || 'none'); }
  catch (e) { WEB.set(x.mac, 'unknown'); }
  runsBusy = false;
}
// a found box's icon: the maker its name or reason names (icons.js), else the device's own, else the generic box
const foundIcon = (f, px = 16) => {
  if (f.dev?.device_type) return L.devIcon(f.dev, px);
  const b = brandOf(f.why) || brandOf(f.name);
  return b ? K.brandSvg(b, px) : f.kind !== 'lk' && f.dev ? L.devIcon(f.dev, px) : L.svgI('ap', px);
};
const suggLine = (pre = '') => { const f = found()[0]; if (!f) return '';
  return `<p class="sugg">${pre}<b>${esc(f.name)}</b>${f.ip ? ` at <span class="nw">${esc(f.ip)}</span>` : ''} ${f.kind === 'lk' ? 'runs lookout as an access point.' : 'looks like an access point.'} <button class="linkb" type="button" data-apact="addfound" data-key="${esc(f.key)}">Add it</button></p>`; };

/* ---------- the list ---------- */
const actBtn = (n, need, cls = 'btn2 ghost') => need && need.act ? `<button class="${cls}" type="button" data-apact="${need.act[1]}" data-id="${esc(n.id)}">${esc(need.act[0])}</button>` : '';
function rowHTML(n, cl, lvl = 1) {
  const need = needOf(n), bad = need && !need.watch, rs = radiosOf(n), ds = devsOf(n), w = weakOf(ds).length, nm = n.self ? 'This router' : n.name;
  const stl = bad ? `<span class="stl${need.k === 'drop' ? ' bad' : ''}">${itx(need.k, nwT(need.row))}</span>` : '';
  let dv, nrd = false;
  if (noWifi(n)) dv = '<span class="dvn t3">No Wi-Fi of its own</span>';
  else if (n.state === 'down') { const g = wentOf(n), p = [g.moved.length ? `${g.moved.length} moved` : '', g.held.length ? `${g.held.length} offline` : ''].filter(Boolean);
    dv = `<span class="dvn">${p.length ? esc(p.join(' · ')) : '<span class="t3">No devices</span>'}</span>`; }
  else if (need && need.watch) dv = '<span class="dvn t3"><span class="wd">Not read</span><span class="wp">Only checks that it is on</span></span>';
  else if (!live(n)) { dv = '<span class="dvn t3">Not read</span>'; nrd = true; }
  else if (n.state === 'stale') dv = `<span class="dvn"><b class="n">${ds.length}</b><span class="ml"> ${ds.length === 1 ? 'device' : 'devices'}</span> <small>as of ${esc(n.last_poll ? K.clk(n.last_poll) : '—')}</small></span>`;
  else dv = `<span class="dvn"><b class="n">${ds.length}</b><span class="ml"> ${ds.length === 1 ? 'device' : 'devices'}</span>${w ? `<small> · ${w} weak</small>` : ''}</span>`;
  const shown = n.state === 'down' ? [] : rs, busy = shown.find(r => r.busy_pct >= 70), fl = cl.flag[n.id] || {};
  // the column says "5 · 2.4 GHz": a box with one radio keeps both places ("— · 1"), so 1 never reads as 5 GHz; with 6 GHz
  // in the home the band rides after each number
  const six = cl.six, cn = r => r ? `<span class="cn1">${fl[r.band] ? gl('slow') : ''}<span class="n">${esc(r.channel)}</span>${six ? `<small> ${esc(r.band)}</small>` : ''}</span>` : '<span class="cn1 t3">—</span>';
  const slots = six ? shown : ['5', '2.4'].map(b => shown.find(r => r.band === b));
  const chs = shown.length ? `<span class="chv">${slots.map(cn).join('<span class="cs">·</span>')}</span>${busy ? `<small class="bz">${busy.band} GHz busy ${busy.busy_pct}%</small>` : ''}` : '';
  const pbz = busy ? `<span class="pbz">${itx('slow', `${busy.band} GHz channel busy ${busy.busy_pct}% of the time`)}</span>` : '';
  const par = parentOf(n), sub = [n.model || (n.self || par ? '' : n.ip || ''), par ? `plugged into ${par.name}` : ''].filter(Boolean).join(' · ');
  return `<div class="row${bad ? ' att' : ''}${nrd ? ' nrd' : ''}${lvl > 1 ? ` sub sub${lvl}` : ''}" role="listitem" data-row="${esc(n.id)}">
    <span class="nmc"><span class="sq">${boxIcon(n)}</span><span class="apn"><a class="nl" href="#" data-apopen="${esc(n.id)}"${par ? ` aria-label="${esc(`${nm}, plugged into ${par.name}`)}"` : ''}>${esc(nm)}</a>${bad ? '' : `<small class="mdl">${esc(sub)}</small>`}${stl}</span></span>
    <span class="c dv">${dv}</span><span class="c ch">${chs}</span>${pbz}<span class="c ac">${actBtn(n, need)}</span>
    <svg class="li chev" viewBox="0 0 24 24" aria-hidden="true">${LI.chev}</svg></div>`;
}
function listHTML() {
  const l = named();
  if (!l.length) return `<div class="card2 emp">
    <div class="th"><h2>Access points</h2></div>
    <p class="lead">Add the boxes that give out Wi-Fi around your home to see which devices are on each, how strong their signal is, and when one stops answering.</p>
    ${suggLine('One is on your network already: ')}
    <div><button class="btn2" type="button" data-apact="add">Add access point</button></div></div>`;
  const rows = nest(PM.apOrder([selfNode(), ...l].map(n => ({ id: n.id, self: !!n.self, name: n.self ? '' : n.name, need: needOf(n), n }))));
  const probs = rows.filter(PM.apBad), cl = clashes();
  cl.six = radiosOf(selfNode()).concat(D().apRadios).some(r => r.band === '6');
  const first = probs[0], down = first && first.need.st === 'down';
  const hx = !probs.length ? '' : probs.length === 1 || down
    ? `<a class="hx${down ? ' bad' : ''}" href="#" data-apopen="${esc(first.id)}">${itx(first.need.k, `${esc(first.n.name)} ${down ? 'is not answering' : 'needs attention'}${probs.length > 1 ? `<span class="hxm">, and ${probs.length - 1} more need${probs.length === 2 ? 's' : ''} attention</span>` : ''}`)}</a>`
    : `<span class="hx">${itx('slow', `${probs.length} need attention`)}</span>`;
  return `<div class="card2">
    <div class="th"><h2>Access points</h2><span class="note">${plural(l.length, 'access point')} and this router</span>${hx}<div class="r"><button class="btn2" type="button" data-apact="add">Add access point</button></div></div>
    ${suggLine()}${chanLines(cl)}
    <div class="apt" role="list" aria-label="Access points">
      <div class="hd" aria-hidden="true"><span>Access point</span><span>Devices</span><span>${cl.six ? 'Channels' : 'Channels, 5 · 2.4 GHz'}</span><span></span><span></span></div>
      ${rows.map(r => rowHTML(r.n, cl, r.lvl)).join('')}
    </div></div>`;
}

/* ---------- one box's page ---------- */
function sysLine(n) {
  const p = [], up = n.uptime_s;
  if (up != null) { const at = nowS() - up; p.push(at >= midnight() ? `<span>Restarted today at ${esc(K.clk(at))}</span>` : `<span>Up ${esc(up >= 86400 ? plural(Math.floor(up / 86400), 'day') : plural(Math.floor(up / 3600), 'hour'))}</span>`); }
  if (n.mem_total_bytes && n.mem_avail_bytes != null) { const m = Math.round((1 - n.mem_avail_bytes / n.mem_total_bytes) * 100); p.push(m >= 90 ? `<span class="amb">memory almost full (${m}%)</span>` : `<span>memory ${m}%</span>`); }
  if (n.firmware) p.push(`<span>${esc(firmware(n.firmware))}</span>`);
  return p.length ? `<span class="dlw"><span class="dl">${p.join('')}</span></span>` : '';
}
// a box's own lines in Logs, matched whole ("Access point Garage 2 stopped answering." is not Garage's): -> ['stop'] | ['back', after] | null
const reEsc = t => t.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
const ownEv = (n, e) => { if (n.self || e.who !== 'router' || e.kind !== 'ap') return null;
  const m = e.text.match(new RegExp(`^Access point ${reEsc(n.name)} (stopped answering|is back after (.+))\\.$`)); return m ? (m[2] ? ['back', m[2]] : ['stop', null]) : null; };
// lines that say what is unusual about a box that answers: its uplink slower than a gigabit, flapping today
function exLines(n) {
  const out = [], up = (n.ports || []).find(p => p.uplink && p.up && p.speed_mbps && p.speed_mbps < 1000);
  if (up) out.push(['slow', `Its cable to ${parentOf(n) ? parentOf(n).name : 'this router'} runs at ${up.speed_mbps} Mbps, so devices on it can’t go faster than that. A new cable or another port often fixes it.`]);
  if (!n.self) { const t = midnight(), k = D().events.filter(e => e.ts >= t && (ownEv(n, e) || [])[0] === 'stop').length;
    if (k >= 2 && n.state !== 'down') out.push(['slow', `Stopped answering ${k} times today.`]); }
  return out.map(([k, t]) => `<p class="xl">${itx(k, esc(t))}</p>`).join('');
}
function head(n, need) {
  const nm = n.self ? 'This router' : n.name;
  const addr = [n.model, n.ip].filter(Boolean).map(x => `<span>${esc(x)}</span>`).join('');
  // (just watching is a choice, not a fault: its glyph is read as "Note", not "Off")
  const strip = need ? `<div class="state ${need.k}${need.watch ? ' quiet' : ''}" role="status"><span class="stt">${need.watch ? itx(need.k, nwT(need.full)).replace('>Off: <', '>Note: <') : itx(need.k, nwT(need.full))}</span>${actBtn(n, need)}</div>` : '';
  return `<button class="back" type="button" data-apact="back">${li('back')}Access points</button>
  <div class="card2 dh">
    <div class="dht"><span class="sq">${boxIcon(n, 20)}</span>
      <span class="tt"><h1>${esc(nm)}</h1>${addr ? `<span class="dlw"><span class="dl">${addr}</span></span>` : ''}${n.state === 'down' ? '' : sysLine(n)}</span>
      <span class="acts">${n.self ? '<button class="btn2 ghost" type="button" data-go="radios">Wi-Fi page</button>' : `<button class="btn2 ghost dk" type="button" data-apact="rename" data-id="${esc(n.id)}">Rename</button>`}
        ${n.self ? '' : `<button class="icbtn more" type="button" data-menu="ap" data-id="${esc(n.id)}" aria-label="More actions for ${esc(nm)}" aria-haspopup="menu" aria-expanded="false">${DOTS}</button>`}</span></div>
    ${strip}${n.state === 'down' ? '' : exLines(n)}
  </div>`;
}
const RT = v => v == null ? '<span class="idle">—</span>' : v < 8e4 ? `<span class="idle">${v > 0 ? '<0.1' : '0'}</span>` : K.mbps(v);
const UP = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 20V5M5.5 11 12 4.5l6.5 6.5"/></svg>', DN = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 4v15M5.5 13l6.5 6.5 6.5-6.5"/></svg>';
function devRow(d, kept) {
  const [k, w] = d.sig ? K.sigSt(d.sig) : ['off', ''], lb = esc(d._c.label), weak = k !== 'ok' && !kept;
  const since = d.connected_s != null ? when(nowS() - d.connected_s) : '—', link = d.tx_bps ? Math.round(d.tx_bps / 1e6) : null;
  const tag = `<span class="btag">${esc(d.band)} GHz</span>`;
  return `<button class="dr${kept ? ' old' : ''}" type="button" data-dev="${esc(d.mac)}" aria-label="${lb}, ${esc(d.band)} GHz, ${d.sig ? d.sig + ' dBm' : 'no reading'}${weak ? ', ' + w : ''}. Open in Devices.">
    <span class="nm"><span class="ic">${L.devIcon(d, 16)}</span><span class="nmt"><b>${lb}</b>${d.me ? '<i class="you">You</i>' : ''}${tag}</span></span>${tag}
    <span class="sg"><span class="bar"><b style="width:${d.sig ? K.sigPos(d.sig) * 100 : 0}%;background:${kept ? 'var(--hair-2)' : k === 'ok' ? 'var(--viz)' : `var(--${k})`};${d.sig ? '' : 'min-width:0'}"></b></span><span class="n">${d.sig ? `${K.dbm(d.sig)} <span class="u">dBm</span>` : '—'}</span><span class="w">${weak ? `${SI[k].replace('class="si"', 'class="si" style="width:12px;height:12px"')}${w}` : ''}</span></span>
    <span class="lk">${link ? `${link} <span class="u">Mbps</span>` : '—'}</span><span class="since">${esc(since)}</span>
    <span class="rt">${kept ? '' : `<span class="dn">${DN}${RT(d.down_bps)}</span><span class="up">${UP}${RT(d.up_bps)}</span>`}</span>
    <span class="ex">${link ? `${link} Mbps` : ''}<span class="sn">${link ? ' · ' : ''}here since ${esc(since)}</span></span></button>`;
}
function devCard(n) {
  const nm = n.self ? 'this router' : esc(n.name);
  if (n.state === 'down') { const { moved, held } = wentOf(n), l = [...moved.map(d => [d, `Now on ${esc(d.node ? nodeName(d.node) : 'this router')}`, '']), ...held.map(d => [d, 'Offline', 't3'])];
    return `<div class="card2"><div class="th"><h2>Its devices</h2><span class="note">where they went</span></div>
      ${l.length ? `<ul class="wl">${l.map(([d, t, c]) => `<li><span class="ic">${L.devIcon(d, 16)}</span><b>${esc(d._c.label)}</b><span class="${c}">${t}</span></li>`).join('')}</ul>` : '<p class="note emp2">None of its devices was on it when it stopped answering.</p>'}</div>`; }
  const ds = devsOf(n), kept = n.state === 'stale', w = weakOf(ds).length;
  if (noWifi(n)) return `<div class="card2"><div class="th"><h2>Devices</h2></div><div class="emp2"><p>This ${esc(L.box())} has no Wi-Fi of its own. Its Wi-Fi devices are on your access points.</p></div></div>`;
  // (a box that refuses the sign-in, or answers HTTPS only or is another device, is not read at all: its last list goes)
  if (!live(n)) return `<div class="card2"><div class="th"><h2>Devices</h2></div><div class="emp2"><p>${viaOf(n) === 'ping' && n.state === 'ok' ? `lookout doesn’t read ${nm}’s device list.` : n.state === 'auth' ? 'Its devices show here again once lookout can sign in.' : 'Its devices show here once lookout can read them.'}</p></div></div>`;
  if (!ds.length) return `<div class="card2"><div class="th"><h2>Devices on ${nm}</h2><span class="note">0</span></div><div class="emp2"><p>No device is on ${nm} right now.</p></div></div>`;
  if (A.weak && !w) A.weak = false;
  const sorted = ds.slice().sort((a, b) => (a.sig || 0) - (b.sig || 0) || a._c.label.localeCompare(b._c.label)), shown = A.weak ? weakOf(sorted) : sorted;
  return `<div class="card2${A.all ? ' all' : ''}"><div class="th"><h2>Devices on ${nm}</h2><span class="note">${kept ? `${ds.length} as of ${esc(n.last_poll ? K.clk(n.last_poll) : '—')}` : ds.length}</span>${w && !kept ? `<button class="chip${A.weak ? ' on' : ''}" type="button" aria-pressed="${A.weak}" data-apact="weak">${w} weak</button>` : ''}</div>
    <div class="dtab"><div class="hd"><span>Device</span><span>Band</span><span>Signal</span><span>Link speed</span><span>Here since</span><span class="rt">${kept ? '' : 'Traffic now, Mbps'}</span></div>
    ${shown.map(d => devRow(d, kept)).join('')}</div>
    ${shown.length > 6 && !A.all ? `<button class="linkb more6" type="button" data-apact="all">Show all ${shown.length}</button>` : ''}
    ${A.weak ? '<p class="note" style="margin:0">Weak signal: below −67 dBm. Moving the device or the access point a little often helps.</p>' : ''}</div>`;
}
function radioCard(n, cl) {
  const rs = n.state === 'down' ? [] : radiosOf(n), ds = devsOf(n); if (!rs.length) return '';
  const known = new Set(rs.map(x => x.id));
  return `<div class="card2"><div class="th"><h2>Radios</h2></div><div class="rg${rs.length === 1 ? ' one' : ''}">${rs.map(r => {
    const oneBand = rs.filter(x => x.band === r.band).length === 1;
    const on = ds.filter(d => d.radio === r.id || (oneBand && (!d.radio || !known.has(d.radio)) && d.band === r.band)), wk = weakOf(on).length, bp = r.busy_pct;
    const p = cl.pairs.find(x => x.band === r.band && (x.a.id === n.id || x.b.id === n.id)), other = p && (p.a.id === n.id ? [p.b, p.rb] : [p.a, p.ra]);
    const nets = (r.bss || []).filter(b => b && (b.ssid || b.hidden)).map(b => `<span class="sen">${esc(b.ssid || 'Hidden network')}</span>${b.hidden && b.ssid ? ' (hidden)' : ''}`);
    return `<div class="apr"><div class="k"><span><b>${esc(r.band)} GHz</b> · channel ${esc(r.channel)}${r.width_mhz ? ` · ${esc(r.width_mhz)} MHz` : ''}</span><span class="note">${plural(on.length, 'device')}${wk ? ` · ${wk} weak` : ''}</span></div>
      ${nets.length ? `<p class="nets">${nets.join(', ')}${r.txpower_dbm != null ? `<span class="t3"> · ${esc(r.txpower_dbm)} dBm</span>` : ''}</p>` : ''}
      ${bp == null ? '' : `<div class="busy" tabindex="0" data-tip="${esc(`Channel busy ${bp}% of the time: this box's own traffic, its neighbours' and interference. Above 70% devices wait to talk.`)}"><span class="bar" role="img" aria-label="Channel busy ${bp}%"><b style="width:${Math.max(1, bp)}%;background:${bp >= 70 ? 'var(--slow)' : 'var(--viz)'}"></b></span><span class="bk">Channel busy ${bp}%</span></div>`}
      ${other ? `<p class="xl">${itx('slow', `${p.same ? 'Shares' : 'Overlaps'} ${esc(other[0].name)} on ${esc(other[1].channel)}. <button class="linkb" type="button" data-apact="back">See channels</button>`)}</p>` : ''}</div>`; }).join('')}</div></div>`;
}
function portCard(n) {
  const d = D();
  let rows = [];
  if (n.self) {   // this router: its wired devices by the port they are on (when the router knows it)
    const by = {}; d.devices.filter(x => x.link === 'wired' && x.port).forEach(x => (by[x.port] = by[x.port] || []).push(x));
    rows = Object.keys(by).sort().map(p => ({ name: p, sp: by[p].find(x => x.speed_mbps) && by[p].find(x => x.speed_mbps).speed_mbps, on: by[p] }));
  } else rows = (n.ports || []).map(p => { const kids = p.uplink ? [] : kidsOn(n, p.name), sub = below(kids);
    // (behind a box plugged in here: that box's own devices are on its page, not this port's)
    return { name: p.name, sp: p.up ? p.speed_mbps : null, up: p.up, uplink: p.uplink, kids, n: p.n,
      on: p.uplink ? null : p.macs.map(m => d.byMac[m]).filter(x => x && !(x.node && x.node !== n.id && sub.has(x.node))) }; });
  const par = parentOf(n), upName = par ? par.name : 'This router';
  if (!rows.length) return '';
  const spd = v => v ? (v >= 1000 ? `${v / 1000} Gbps` : `${v} Mbps`) : '';
  return `<div class="card2"><div class="th"><h2>Wired ports</h2>${n.self ? '' : '<span class="note">lookout installed on it sees these</span>'}</div>
    <div class="ports"><div class="hd"><span>Port</span><span>Speed</span><span>Plugged in</span><span class="rt">Traffic now, Mbps</span></div>
    ${rows.map(p => { const slow = p.sp && p.sp < 1000, ds = p.on || [], dn = ds.reduce((a, x) => a + (x.down_bps || 0), 0), up = ds.reduce((a, x) => a + (x.up_bps || 0), 0);
      const box = (ic, t) => `<span class="ic">${ic}</span><b>${esc(t)}</b>`, kb = (p.kids || []).map(k => `<span class="ic">${L.svgI('ap', 14)}</span><a class="plk" href="#" data-apopen="${esc(k.id)}">${esc(k.name)}</a>`), more = kb.length - 2 + ds.length;
      const who = p.uplink ? `<span class="pon">${box(par ? L.svgI('ap', 14) : li('router', 14), upName)}<span class="ml${slow ? ' amb' : ' t3'}">· ${spd(p.sp)}</span></span>`
        : kb.length ? `<span class="pon">${kb.slice(0, 2).join('')}${more > 0 ? `<span class="t3">+${more}</span>` : ''}<span class="ml${slow ? ' amb' : ' t3'}">· ${spd(p.sp)}</span></span>`
        : ds.length ? `<span class="pon">${ds.slice(0, 3).map(x => `<span class="ic">${L.devIcon(x, 14)}</span><b>${esc(x._c.label)}</b>`).join('')}${ds.length > 3 ? `<span class="t3">+${ds.length - 3}</span>` : ''}<span class="ml${slow ? ' amb' : ' t3'}">· ${spd(p.sp)}</span></span>`
        : p.up === false || !p.sp ? '<span class="poff">Nothing plugged in</span>' : `<span class="pon"><span class="t3">${plural(p.n || 0, 'device')}</span></span>`;
      return `<div class="pr"><span class="pn">${esc(p.uplink ? `${portName(p.name)} (to ${par ? par.name : 'this router'})` : portName(p.name))}</span><span class="psp${slow ? ' amb' : ''}">${p.sp ? spd(p.sp) : '<span class="poff">—</span>'}</span>${who}<span class="rt">${ds.length && (dn || up) ? `↓ ${K.mbps(dn)} · ↑ ${K.mbps(up)}` : ''}</span></div>`; }).join('')}</div></div>`;
}
function movesCard(n) {
  const R = D().roaming; if (!R) return '';
  const c = R.nodes.find(x => x.id === n.id) || { moves_in: 0, moves_out: 0 }, top = R.top.filter(e => e.between.includes(n.id));
  if (!top.length && !c.moves_in && !c.moves_out) return '';
  const sig = (d, id) => { const s = d && d.roam_sig, l = s && s.nodes.find(x => x.id === id); if (!l) return null;
    for (let i = l.v.length - 1; i >= 0; i--) if (l.v[i]) return [l.v[i], s.t - (l.v.length - 1 - i) * s.step]; return null; };
  const li2 = top.map(e => { const d = D().byMac[e.mac], cnt = d && d.roams_today != null ? d.roams_today : e.moves, bt = K.andList(e.between.map(id => K.nodeNm(id)));
    const hist = e.similar ? e.between.map(id => [id, sig(d, id)]).filter(x => x[1]) : [];
    return `<li><span class="ic">${d ? L.devIcon(d, 16) : L.svgI('unknown', 16)}</span><button class="linkb mmn" type="button" data-dev="${esc(e.mac)}">${esc(devLabel(e.mac))}</button><span class="cnt">${plural(cnt, 'move')}</span>
      <small>${e.similar ? `Switches between ${esc(bt)}, hearing both about equally${hist.length ? ':' : '.'}` : `Between ${esc(bt)}.`}</small>${hist.length ? `<span class="sh">${hist.map(([id, [v, t]]) => `<span><span class="n">${K.dbm(v)}</span> dBm on ${esc(K.nodeNm(id))} at ${esc(K.clk(t))}</span>`).join('')}</span>` : ''}</li>`; }).join('');
  return `<div class="card2"><div class="th"><h2>Moves today</h2><span class="note">${c.moves_in} in, ${c.moves_out} out</span></div>
    ${li2 ? `<ul class="mm">${li2}</ul>` : '<p class="note emptn">No device moved here more than twice today.</p>'}</div>`;
}
// what happened on this box, from Logs, in short lines: its own (stopped answering, answering again, restarted), the
// devices that joined, left or dropped off it (Logs' join and leave lines), and the moves to and from it (devices[].roams)
function actOf(n) {
  const d = D(), out = [], gh = b => b ? ` on ${b} GHz` : '';
  // a Logs line about a device on an access point names it: "Connected to Home on Upstairs at …", "Disconnected from Wi-Fi on Upstairs."
  const here = new RegExp(` on ${String(n.name || '').replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}(?=[ .,]|$)`);
  for (const e of d.events) {
    if (e.who === 'router') {
      const m = ownEv(n, e);
      if (m) out.push([e.ts, m[0] === 'back' ? `Answering again after ${m[1]}` : 'Stopped answering']);
      else if (n.self && ['reboot', 'crash'].includes(e.kind)) out.push([e.ts, e.text.replace(/\.$/, '')]);
      continue;
    }
    const dv = d.byMac[e.who], lb = dv ? dv._c.label : devLabel(e.who);
    if (e.kind === 'join' && dv && dv.link === 'wifi' && (dv.node || 'self') === n.id && !(r => r && r[0] >= e.ts)(lastRoam(dv))) out.push([e.ts, `${lb} joined${gh(dv.band)}`]);
    else if (e.kind === 'join' && !n.self && here.test(e.text)) out.push([e.ts, `${lb} joined`]);
    else if (e.kind === 'leave' && (n.self ? /^Disconnected from Wi-Fi\.( |$)/ : here).test(e.text)) {
      const dr = e.text.match(/^Dropped off Wi-Fi .* for (\d+ s)/);
      out.push([e.ts, dr ? `${lb} dropped off for ${dr[1]}, then came back` : /out of range/.test(e.text) ? `${lb} went out of range` : `${lb} left`]);
    }
  }
  // a device's moves to and from it, a run of quick switches (each within 2 min of the last) as one line
  for (const dv of d.devices.concat(d.offline || [])) {
    const l = (dv.roams || []).filter(r => r[1] === n.id || r[2] === n.id);
    for (let i = 0; i < l.length;) {
      let j = i + 1; while (j < l.length && l[j][0] - l[j - 1][0] <= 120) j++;
      const r = l[j - 1], k = j - i;
      if (k >= 3) { const o = [...new Set(l.slice(i, j).flatMap(x => [x[1], x[2]]).filter(x => x !== n.id))];
        out.push([r[0], `${dv._c.label} switched between here and ${K.andList(o.map(x => K.nodeNm(x)))} ${k} times`]); }
      else for (const x of l.slice(i, j)) out.push(x[2] === n.id ? [x[0], `${dv._c.label} joined${gh(x[3])}, from ${K.nodeNm(x[1])}`] : [x[0], `${dv._c.label} left, to ${K.nodeNm(x[2])}`]);
      i = j;
    }
  }
  return out.sort((a, b) => b[0] - a[0]).slice(0, 8);
}
function actCard(n) {
  const l = actOf(n); let day = '';
  const rows = l.map(([ts, t]) => { const k = dayKey(ts), h = k !== day ? `<li class="day">${esc(K.dayName(k))}</li>` : ''; day = k; return `${h}<li><time>${esc(K.clk(ts))}</time><span>${esc(t)}</span></li>`; }).join('');
  return `<div class="card2"><div class="th"><h2>Activity</h2><div class="r"><button class="linkb" type="button" data-go="logs">All in Logs</button></div></div>
    ${rows ? `<ul class="act">${rows}</ul>` : `<p class="note emptn">${n.self || live(n) ? `Nothing yet. Devices joining and moving ${n.self ? 'here' : 'to and from it'} show here.` : 'Nothing yet. When it stops or starts answering, it shows here.'}</p>`}
</div>`;
}
function connCard(n, need) {
  if (n.self) return '';
  const v = viaOf(n);
  const h = hostOf(n), fd = PM.apFeed(n), lv = v === 'ubus' && n.state === 'ok' ? n.live : null;
  // (joins and leaves: as they happen over its Wi-Fi's own feed, else at each read; a sign-in made before that feed lacks
  // the permission: Connect again adds it)
  return `<div class="card2 cconn"><div class="th"><h2>Connection</h2></div>
    <div class="kv"><div><span class="k">Connected by</span><span class="v">${esc(VIA[v])}</span></div>
      ${n.transport ? `<div><span class="k">Link</span><span class="v">${esc(LINK[n.transport])}</span></div>` : ''}
      ${n.state === 'down' || n.state === 'moved' ? '' : `<div><span class="k">Last answer</span><span class="v">${n.last_ok ? esc(when(n.last_ok)) : 'Not yet'}</span></div>`}
      ${parentOf(n) ? `<div><span class="k">Plugged into</span><span class="v"><a class="plk" href="#" data-apopen="${esc(parentOf(n).id)}">${esc(parentOf(n).name)}</a>, ${esc(portName(n.parent.port))}</span></div>` : ''}
      ${lv ? `<div><span class="k">Joins and leaves</span><span class="v">${lv === 'on' ? 'As they happen' : 'Each time lookout asks it'}</span></div>` : ''}
      ${(n.macs || []).length ? `<div><span class="k">Also seen as</span><span class="v nw" tabindex="0" data-tip="Other hardware addresses of this box (a port, a radio). They are not listed as devices.">${n.macs.map(esc).join(', ')}</span></div>` : ''}</div>
    <p class="hint">${esc(need ? need.fix : GIVES[v])}</p>
    ${fd && fd.live ? `<p class="sugg2">${esc(fd.live)} <button class="linkb" type="button" data-apact="again" data-id="${esc(n.id)}">Connect again</button></p>` : ''}
    ${v === 'ubus' && n.transport !== 'ssh' && n.state === 'ok' && h.ok === true ? `<p class="sugg2">${esc(h.why)} Installed, it also shows the devices on its wired ports. <button class="linkb" type="button" data-apact="install" data-id="${esc(n.id)}">Install lookout</button></p>` : ''}
    <div class="cacts"><button class="btn2 ghost" type="button" data-apact="switch" data-id="${esc(n.id)}">Change connection</button></div></div>`;
}
function detailHTML(n) {
  const need = needOf(n), cl = clashes(), ok = live(n) && n.state === 'ok', broken = need && !need.watch;
  const fresh = A.fresh === n.id && ok ? `<p class="fresh">${itx('ok', `${esc(n.name)} is connected. Moves and activity fill in as devices join and leave.`)}</p>` : '';
  const side = broken ? connCard(n, need) + actCard(n) : need && need.watch ? connCard(n, need) + actCard(n) : movesCard(n) + actCard(n) + connCard(n, need);
  return `${head(n, need)}${fresh}<div class="dgrid${broken ? ' brk' : ''}"><div class="dmain">${devCard(n)}${radioCard(n, cl)}${portCard(n)}</div><div class="dside">${side}</div></div>`;
}

/* ---------- drawing ---------- */
/* The page is drawn every refresh (2 s) and its traffic figures change each time. Swapping the whole page would replace
   the ⋯ button while its menu is open, restart hover and tooltips and re-announce the state strip, so the new HTML is
   laid over the old: only the text and attributes that changed are touched, and an element is replaced only where the
   shape differs. (aria-expanded on a menu button and a title clampTitles set are the page's own: kept.) */
const KEEP = el => el.hasAttribute('data-menu') ? ['aria-expanded', 'title'] : ['title'];
function morph(a, b) {
  const an = a.childNodes, bn = [...b.childNodes];
  if (an.length !== bn.length) { a.replaceChildren(...bn); return; }
  bn.forEach((y, i) => {
    const x = an[i];
    if (x.nodeType !== y.nodeType || x.nodeName !== y.nodeName) return x.replaceWith(y);
    if (x.nodeType === 3 || x.nodeType === 8) { if (x.data !== y.data) x.data = y.data; return; }
    if (x.nodeType !== 1 || x.isEqualNode(y)) return;
    const keep = KEEP(x);
    for (const at of [...x.attributes]) if (!y.hasAttribute(at.name) && !keep.includes(at.name)) x.removeAttribute(at.name);
    for (const at of [...y.attributes]) if (x.getAttribute(at.name) !== at.value && !(keep.includes(at.name) && at.name === 'aria-expanded')) x.setAttribute(at.name, at.value);
    morph(x, y);
  });
}
function patch(el, html) { const t = document.createElement('template'); t.innerHTML = html; morph(el, t.content); }
function draw() {
  if (!D()) return;
  let id = K.cur(), n = id ? nodeOf(id) : null;
  if (id && !n) { K.toList(); id = null; }   // removed meanwhile, or never there: the list, in this entry's place (Back is not trapped)
  if (A.drawnFor !== id) { if (A.drawnFor && A.drawnFor === A.fresh) A.fresh = null; A.weak = false; A.all = false; A.drawnFor = id; }   // (the "is connected" line: on the first visit only)
  const h = n ? detailHTML(n) : listHTML(), el = $('apPage');
  if (A.drawn !== h) { if (A.drawnPage === id) patch(el, h); else el.innerHTML = h; A.drawn = h; A.drawnPage = id; K.clampTitles(el, '.nl'); }
  document.title = n ? `${n.self ? 'This router' : n.name} · Access points · lookout` : 'Access points · lookout';
}
// the ⋯ menu of a box's page (insights.js draws it under its button)
L.menus = L.menus || {};
L.menus.ap = () => { const n = nodeOf(K.cur()); if (!n || n.self) return [];
  const sh = PM.apShares(n), v = viaOf(n);
  return [{ t: 'Rename', cls: 'ph', go: () => rename(n.id) }, { t: 'Check now', go: () => checkNow(n.id) },
    ...(sh ? [{ t: 'Connect again', sub: v === 'lookout' ? 'Makes a new pairing command' : 'Shows the setup command again', go: () => openFlow({ mode: 'again', id: n.id }) }] : []),
    ...(n.ip ? [{ t: 'Open its admin page', sub: n.ip, go: () => window.open(`${n.state === 'https_only' ? 'https' : 'http'}://${n.ip}/`, '_blank', 'noopener') }] : []),
    ...(n.mac ? [{ t: 'Copy hardware address', sub: n.mac, go: () => copyText(n.mac, 'Hardware address copied') }] : []),
    { t: 'Remove', cls: 'dng', go: () => remove(n.id) }]; };

/* ---------- actions ---------- */
async function checkNow(id) {
  const n = nodeOf(id); if (!n) return;
  if (!PM.apShares(n)) { toast(`Asking ${n.name}… lookout asks it every few seconds while this page is open.`); return K.refresh(); }
  try { await call('x', 'ap_check', { id: n.ap_id, via: viaOf(n) }); toast(`Asking ${n.name}…`); K.refresh(); }
  catch (f) { K.failed(f, "Couldn't ask it.", AP_ERR); }
}
async function remove(id) {
  const n = nodeOf(id); if (!n) return;
  const body = n.source === 'lookout' ? 'It stays under Other lookouts, by its own name. Nothing changes on it.' : 'It goes back to the device list. Nothing changes on the access point.';
  if (!await L.ask({ title: `Remove ${n.name}?`, body, ok: 'Remove', danger: true })) return;
  try { const r = await call('x', 'ap_remove', { id: n.ap_id }); toast(`${n.name} removed`);
    await K.leave(); K.refresh();   // (back to the list when it is the page before; else the list takes this entry's place)
    if (r && r.removal) openFlow({ mode: 'removed', name: n.name, cmd: r.removal }); }
  catch (f) { K.failed(f, "Couldn't remove it.", { gone: AP_ERR.gone }); }
}
// Rename and Change address: one field, a bottom sheet on phones
const ren = $('renDlg');
let R = null;
function renOpen(o) {
  R = o; const n = nodeOf(o.id); if (!n) return;
  $('renBody').innerHTML = o.kind === 'addr'
    ? `<h2 id="renT" tabindex="-1">Change ${esc(n.name)}’s address</h2><p>${n.state === 'moved' ? `Another device answers at ${esc(n.ip || 'its address')} now. ` : ''}Type the address ${esc(n.name)} has today; its admin page or this router’s device list shows it.</p>
      <label class="fl"><span>Address</span><input class="field" id="renIn" inputmode="decimal" autocomplete="off" spellcheck="false" value="${esc(n.ip || '')}" aria-describedby="renErr"><span class="ferr" id="renErr" hidden></span></label>
      <div class="dlgb"><span class="grow"></span><button class="btn" type="button" data-renx>Cancel</button><button class="btn pri" type="submit">Save</button></div>`
    : `<h2 id="renT" tabindex="-1">Rename ${esc(n.name)}</h2><p>The name shows on Home, in Topology and in Logs.</p>
      <label class="fl"><span>Name</span><input class="field" id="renIn" maxlength="48" autocomplete="off" spellcheck="false" value="${esc(n.name)}" aria-describedby="renErr"><span class="ferr" id="renErr" hidden></span></label>
      <div class="dlgb"><span class="grow"></span><button class="btn" type="button" data-renx>Cancel</button><button class="btn pri" type="submit">Save</button></div>`;
  ren.showModal(); $('renIn').focus(); $('renIn').select();
}
const rename = id => renOpen({ id, kind: 'name' });
const renErr = t => { const e = $('renErr'); e.textContent = t; e.hidden = !t; $('renIn').toggleAttribute('aria-invalid', !!t); if (t) $('renIn').focus(); };
// back to the button that opened it; on phones Rename lives in the ⋯ menu, so the ⋯ button
function renClose(quiet) { if (ren.open) ren.close(); const o = R; R = null; if (!o || quiet) return;
  const b = document.querySelector(`#apPage [data-apact="${o.kind === 'addr' ? 'addr' : 'rename'}"]`);
  (b && b.offsetParent ? b : document.querySelector('#apPage [data-menu="ap"]'))?.focus(); }
ren.addEventListener('cancel', e => { e.preventDefault(); renClose(); });
ren.addEventListener('mousedown', e => { if (e.target === ren) renClose(); });
ren.addEventListener('click', e => { if (e.target.closest('[data-renx]')) renClose(); });
ren.addEventListener('input', () => renErr(''));
ren.addEventListener('submit', async e => {
  e.preventDefault(); const o = R, n = o && nodeOf(o.id); if (!n) return renClose();
  const v = $('renIn').value.trim();
  if (o.kind === 'addr') {
    if (PM.apCheck(n.name, v)) return renErr(apErrAddr());
    if (v === D().router.lan_ip) return renErr(apErrSelf());
    try { await call('x', 'ap_addr', { id: n.ap_id, addr: v }); toast(`${n.name} is at ${v} now`); renClose(); K.refresh(); }
    catch (f) { const c = f && f.code; renErr(c === 'addr' ? apErrAddr() : c === 'self' ? apErrSelf() : AP_ERR[c] || say(f) || "That didn't work."); }
    return;
  }
  if (v === n.name) return renClose();
  if (PM.apCheck(v, null)) return renErr(v ? AP_ERR.name : 'Give it a name.');
  try { await call('x', 'ap_rename', { id: n.ap_id, name: v }); const o = D().aps.find(x => x.ap_id === n.ap_id); if (o) o.name = v; toast(`Renamed to ${v}`); renClose(); A.drawn = ''; draw(); }
  catch (f) { renErr(AP_ERR[f && f.code] || say(f) || "That didn't work."); }
});

/* ---------- Add access point, Connect again, Change connection: one dialog, by steps ----------
   F: { mode: add | again | switch | removed, step: 1 | 2 | 3 | pair | ok, sub: '' | all | addr, pick, name, id (node id), ap (ap_id), via:
   ubus | lookout | ping, upd (an update), cmd, code, phase: check | make | wait | read | fail, fail, asked, t0, err, runs (what the
   pre-check found: openwrt | luci | https | other | none | sure, the owner's word over "other"), probing, busy, pre, after (the install
   command after the storage check) }
   The dialog ticks by itself every second while it is open (whichever page is behind it): the answers it waits for come
   with the refresh, which runs on every page. */
const dlg = $('addDlg');
let F = null, fTick = 0;
// what the pre-check found, as step 2 opens: its sentence, the ways that can't work (with why) and the one to preselect
const RUNS = {
  openwrt: { k: 'ok', t: (nm, h) => h && h.ok === false ? `${nm} answers and runs OpenWrt.` : `${nm} answers and runs OpenWrt, so all three work.`, off: {} },
  luci: { k: 'slow', t: nm => `${nm} runs OpenWrt, but its admin page doesn’t offer its device list.`, off: { ubus: 'Needs an admin page that offers its device list' }, sel: 'lookout' },
  https: { k: 'slow', t: nm => `${nm}’s admin page opens over HTTPS only, which lookout can’t read yet.`, off: { ubus: 'Needs an admin page lookout can read' }, sel: 'lookout' },
  other: { k: 'slow', t: nm => `${nm} answers, but it doesn’t seem to run OpenWrt, so lookout can only check that it is on.`, off: { ubus: 'Needs OpenWrt 21.02 or newer', lookout: 'Needs OpenWrt 21.02 or newer' }, sel: 'ping' } };
// the install option only where lookout fits: model.js apCanHost reads the free storage its system info reports once
// its device list can be read. Unknown: lookout reads it first (a second command), then installs if there is room.
// (low free memory is a warning, never a refusal: h.why carries it when the room is known, h.warn when it is not)
const OPTS = (h, pre) => [['ubus', 'See its devices', 'lookout reads its device list over a sign-in that can only read. Nothing is installed. Needs OpenWrt and one command pasted on it over SSH.'],
  ['lookout', 'See its devices, wired ports and exact times', `Installs lookout on it, without its dashboard. ${h.ok === true ? `${h.why} Needs one command pasted on it over SSH.` : h.ok === false ? h.why
    : `${pre ? 'Needs OpenWrt and two commands over SSH: one to check its free storage, one to install.' : 'Needs OpenWrt and one command over SSH; it stops without changing anything if there isn’t about 2 MB free.'}${h.warn ? ' ' + h.warn : ''}`}`, h.ok === false],
  ['ping', 'Only know if it is on', 'lookout checks every minute that it answers. Works with any brand.']];
const hostOf = n => n ? PM.apCanHost(n) : { ok: null, why: '' };
const stp = (s, of = 3) => `<span class="stp">Step ${s} of ${of}</span>`;
const opt = (name, v, on, ic, t, s2, dis) => `<label class="opt${dis ? ' dis' : ''}"><input type="radio" name="${name}" value="${esc(v)}"${on ? ' checked' : ''}${dis ? ' disabled' : ''}><span class="ot">${ic ? `<span class="sq">${ic}</span>` : ''}<span><b>${t}</b><small>${s2}</small></span></span></label>`;
const fNode = () => F && F.id ? named().find(n => n.id === F.id) || null : null;
// installing before lookout knows the box's storage: the read-only sign-in first, to read it. Not on a box whose admin
// page can't give its device list (HTTPS only, OpenWrt without it): there the install command checks the room itself.
const preIf = () => { const n = fNode(); return hostOf(n).ok == null && !(n && PM.apShares(n) && n.state === 'ok') && F.was !== 'lookout' && !['luci', 'https'].includes(F.runs); };
const needPre = () => F.via === 'lookout' && preIf();
function openFlow(o) {
  if (o.mode === 'add' && named().length >= MAX) return toast(AP_ERR.full, 'bad');
  if (!dlg.showModal) return toast('This browser cannot open the form. Update it to add an access point.', 'bad');
  const n = o.id ? nodeOf(o.id) : null;
  F = { mode: o.mode, step: o.mode === 'add' ? 1 : o.mode === 'switch' ? 2 : o.mode === 'removed' ? 'removed' : 3, sub: '', pick: o.pick || null, name: o.pick ? o.pick.name.replace(/[<>"'`\\]/g, '').slice(0, 48) : '', named: !!o.pick,
    id: n ? n.id : null, ap: n ? n.ap_id : null, nm: n ? n.name : o.name || '', via: o.via || (n ? (viaOf(n) === 'ping' ? 'ubus' : viaOf(n)) : 'ubus'), upd: !!o.upd, cmd: o.cmd || '', back: o.back || null,
    was: n ? viaOf(n) : null, setup: n && n.state === 'setup', q: '', runs: null, newKey: !!(n && n.state === 'wrong_key') };
  fRender(); dlg.showModal(); focusHead();
  clearInterval(fTick); fTick = setInterval(flowTick, 1000);
  if (F.step === 3) make();
  if (F.mode === 'switch' && n && n.ip) probe(F, n.ip);   // (Change connection: the ways that can't work are greyed too)
}
const focusHead = () => { const h = $('addT'); if (h) h.focus({ preventScroll: true }); };
/* Cancel, Close or Esc. While step 1 is still checking (or the owner went back to it), the box it added goes again. From
   step 2 on it stays (the dialog says so: "is on your list now"); Esc, which is easy to press by accident, says it once
   more. quiet: the page behind is changing (Back), so focus is not handed back. */
function fClose(o = {}) {
  const f = F; F = null; clearInterval(fTick); clearTimeout(fClose.t); if (dlg.open) dlg.close();
  if (!f) return;
  if (f.mode === 'add' && f.step === 1 && f.ap) call('x', 'ap_remove', { id: f.ap }).catch(() => null);
  else if (o.esc && f.mode === 'add' && [2, 3, 'pair'].includes(f.step) && f.nm) toast(`${f.nm} is on your list. Finish connecting it from its row.`);
  if (f.back && !o.quiet) f.back();
  K.refresh();
}
dlg.addEventListener('cancel', e => { e.preventDefault(); fClose({ esc: true }); });
// a click outside closes it only before anything is under way: at step 3 the owner switches between a terminal and this
// window, and the click that brings the window back must not close it
dlg.addEventListener('mousedown', e => { if (e.target === dlg && F && (F.step === 1 || F.step === 'removed')) fClose(); });
function step1() {
  const fd = found(), sel = F.pick ? F.pick.key : F.sub === 'addr' ? 'addr' : '';
  const sug = fd.map(f => opt('dev', f.key, sel === f.key, foundIcon(f), esc(f.name), `${f.ip ? `${esc(f.ip)} · ` : ''}${esc(f.why)}`));
  const pair = F.pick && F.pick.kind === 'lk', chk = F.phase === 'check';
  const body = F.sub === 'all' ? `<label class="fl"><span>Find a device</span><input class="field" id="addQ" type="search" placeholder="Name or address" autocomplete="off" value="${esc(F.q)}"></label>
      <div class="opts scroll" id="addAll" role="radiogroup" aria-label="All devices">${allList()}</div>
      <button class="linkb" type="button" data-f="sugg">Back to suggestions</button>`
    : `${fd.length ? `<div class="grp">These look like access points</div><div class="opts" role="radiogroup" aria-label="Suggested devices">${sug.join('')}</div>` : ''}
      <div class="grp row2"><span>${fd.length ? 'Not listed here' : 'Pick it or type its address'}</span><button class="linkb" type="button" data-f="all">Pick from all devices</button></div>
      <div class="opts" role="radiogroup" aria-label="By address">${F.pick && F.pick.kind === 'dev' && !fd.some(f => f.key === F.pick.key) ? opt('dev', F.pick.key, true, F.pick.dev ? L.devIcon(F.pick.dev, 16) : '', esc(F.pick.name), esc(F.pick.ip || 'No address yet')) : ''}${opt('dev', 'addr', sel === 'addr', '', 'Type its address', 'For a box lookout hasn’t seen yet')}</div>`;
  const e = F.err || {};
  return `<div class="dth"><h2 id="addT" tabindex="-1">Add access point</h2>${stp(1, pair ? 2 : 3)}</div>${body}
    ${F.sub === 'addr' && !F.pick ? `<label class="fl"><span>Address</span><input class="field" id="addAddr" inputmode="decimal" autocomplete="off" spellcheck="false" placeholder="${esc(apEg())}" value="${esc(F.addr || '')}"${e.f === 'addr' ? ' aria-invalid="true" aria-describedby="addErrA"' : ''}>${e.f === 'addr' ? `<span class="ferr" id="addErrA">${esc(e.t)}</span>` : ''}</label>` : ''}
    <label class="fl"><span>Name</span><input class="field" id="addName" maxlength="48" autocomplete="off" spellcheck="false" placeholder="${esc(PM.apHint(named().map(n => n.name)))}" value="${esc(F.name)}"${e.f === 'name' ? ' aria-invalid="true" aria-describedby="addErrN"' : ''}>${e.f === 'name' ? `<span class="ferr" id="addErrN">${esc(e.t)}</span>` : ''}</label>
    ${e.f === 'gen' ? `<p class="res" role="alert">${itx('drop', esc(e.t))}</p>` : ''}
    ${chk ? `<p class="res" role="status">${spinx(F.addrShown ? `Asking ${esc(F.addrShown)} what it runs…` : 'Asking it whether it answers…')}</p>` : ''}
    <div class="dlgb"><span class="grow"></span><button class="btn" type="button" data-f="close">Cancel</button><button class="btn pri" type="button" data-f="next1"${chk ? ' aria-disabled="true"' : ''}>${chk ? 'Checking…' : 'Next'}</button></div>`;
}
function allList() {
  const d = D(), { list } = PM.apPick(d.devices.concat(d.offline), D().aps.map(n => n.mac).filter(Boolean), {}), q = F.q.trim().toLowerCase();
  const l = list.filter(x => !q || [x._c.label, x.ip, x.mac].join(' ').toLowerCase().includes(q)).slice(0, 60);
  return l.map(x => opt('dev', x.mac, F.pick && F.pick.key === x.mac, L.devIcon(x, 16), esc(x._c.label), `${esc(x.ip || 'No address')}${x.offline ? ' · offline' : ''}`)).join('') || `<p class="k2" style="padding:12px 0">${q ? `Nothing matches “${esc(F.q)}”.` : 'No devices to pick.'}</p>`;
}
function step2() {
  const sw = F.mode === 'switch', nm = F.nm, n = fNode(), ru = RUNS[F.runs], h = hostOf(n);
  const pre = ru ? itx(ru.k, `${esc(ru.t(nm, h))}${F.runs === 'other' ? ' <button class="linkb" type="button" data-f="sure">It runs OpenWrt</button>' : ''}`)
    : sw ? '' : n && n.state === 'ok' ? itx('ok', `${esc(nm)} answers.`) : n && n.state === 'down' ? itx('slow', `${esc(nm)} isn’t answering yet. You can still choose; lookout keeps asking.`) : '';
  const off = v => F.was === v ? '' : (ru && ru.off[v]) || '';
  const opts = OPTS(h, preIf());
  const can = v => !off(v) && !(v === 'lookout' && h.ok === false && F.was !== 'lookout');
  if (!can(F.via)) F.via = ['ubus', 'lookout', 'ping'].find(can);
  const sel = F.via;
  return `<div class="dth"><h2 id="addT" tabindex="-1">${sw ? `How lookout connects to ${esc(nm)}` : `What should lookout show about ${esc(nm)}?`}</h2>${sw ? '' : stp(2, needPre() ? 4 : 3)}</div>
    ${pre ? `<p class="res">${pre}</p>` : ''}
    <div class="opts" role="radiogroup" aria-label="What lookout shows">${opts.map(([v, t, s2]) => opt('how', v, sel === v, '', `${t}${sw && F.was === v ? ' <span class="now">· current</span>' : ''}`, esc(off(v) || s2), !can(v))).join('')}</div>
    ${sw ? '' : `<p class="k2">${esc(nm)} is on your list now. Close this and finish later from its row.</p>`}
    <div class="dlgb">${sw ? '' : '<button class="btn" type="button" data-f="back1">Back</button>'}<span class="grow"></span><button class="btn" type="button" data-f="close">${sw ? 'Cancel' : 'Close'}</button><button class="btn pri" type="button" data-f="next2"${sw && F.was === sel ? ' aria-disabled="true"' : ''}>${sel === 'ping' ? (sw ? 'Save' : 'Add') : 'Next'}</button></div>`;
}
// step 3's failures: a real answer from the box, each with its action where there is one. Not having run the command
// yet is not a failure: the line keeps waiting for as long as it takes.
function failOf(n) {
  const nm = esc(F.nm), lk = F.via === 'lookout' && !F.pre;
  switch (n && n.state) {
    case 'auth': return ['slow', lk ? `${nm} turned down the pairing. Run the command on it again.` : `${nm} refused the sign-in. Run the command on it again.`, null];
    case 'down': return ['drop', `Nothing answers at ${esc(n.ip || 'its address')} now. Check that ${nm} is on.`, ['Check now', 'check3']];
    case 'invalid': return lk ? ['slow', `${nm} answered with something lookout can’t read. Update lookout on it.`, ['Update it', 'upd']]
      : ['slow', `${nm} runs firmware that can’t share its device list. It needs OpenWrt 21.02 or newer.`, ['Only know if it is on', 'watch']];
    case 'unsupported': return lk ? null : ['slow', `${nm} doesn’t offer its device list: its web admin page is off, or it doesn’t run OpenWrt.`, ['Only know if it is on', 'watch']];
    case 'https_only': return ['slow', `${nm}’s admin page opens over HTTPS only, which lookout can’t read yet.`, ['Install lookout instead', 'inst']];
    case 'moved': return ['slow', `Another device answers at ${esc(n.ip || 'its address')} now. Check ${nm}’s address.`, ['Change address', 'addr3']];
    case 'wrong_key': return ['slow', `The box at ${esc(n.ip || 'its address')} couldn’t prove it is ${nm}. Check ${nm}’s address, then run the command on it again.`, ['Change address', 'addr3']];
    case 'old': return ['slow', `lookout on ${nm} is too old to pair with this router.`, ['Update it', 'upd']];
    case 'newer': return ['slow', `lookout on ${nm} is newer than this router’s. Update lookout on this router, then check again.`, null];
    default: return null;
  }
}
// "Sign in to Loft over SSH (ssh root@192.168.1.233) and paste this."
const sshTo = nm => { const n = fNode(); return `Sign in to ${nm} over SSH${n && n.ip ? ` (<span class="mono nw">ssh root@${esc(n.ip)}</span>)` : ''} and paste this.`; };
// the status line under the command: making it, waiting (calmly, for as long as it takes), reading, or what went wrong
function cmdRes(nm, reading, making) {
  const f = F.fail;
  return F.phase === 'make' ? spinx(making) : f ? itx(f[0], f[1]) : F.phase === 'read' ? spinx(`${nm} answered. ${reading}`)
    : F.cmd ? spinx(Date.now() - (F.t0 || 0) > 60000 ? `Waiting for ${nm} to run it. This moves on by itself once it has.` : `Waiting for ${nm} to run it…`) : '';
}
function cmdTail(note) {
  const f = F.fail, fa = f && f[2] ? `<button class="btn" type="button" data-f="${f[2][1]}">${esc(f[2][0])}</button>` : '';
  return `<div class="resrow"><p class="res" role="status" aria-live="polite">${note.res}</p>${fa}</div>
    ${note.k2 ? `<p class="k2">${note.k2}</p>` : ''}
    <div class="dlgb">${note.back && F.phase !== 'read' ? '<button class="btn" type="button" data-f="back2">Back</button>' : ''}<span class="grow"></span><button class="btn" type="button" data-f="close">Close</button>${f && f[2] && f[2][1] !== 'check3' ? '' : `<button class="btn" type="button" data-f="check3"${F.phase === 'read' || !F.cmd ? ' disabled' : ''}>Check now</button>`}</div>`;
}
const cmdBox = () => `<div class="apcmd"><pre tabindex="0" aria-label="Command" id="addCmd">${esc(F.cmd || ' ')}</pre><button class="btn pri" type="button" data-f="copy"${F.cmd ? '' : ' disabled'}>Copy</button></div>`;
function step3() {
  const nm = esc(F.nm), lk = F.via === 'lookout', again = F.mode !== 'add';
  if (F.pre) return preStep();
  const title = F.upd ? `Update lookout on ${nm}` : again ? (lk && F.was !== 'lookout' ? `Install lookout on ${nm}` : F.mode === 'switch' ? `Paste this on ${nm}` : F.setup ? `Finish connecting ${nm}` : `Connect ${nm} again`) : `Paste this on ${nm}`;
  const body = F.upd ? `${sshTo(nm)} It updates lookout on it and keeps its settings.`
    : lk ? `${sshTo(nm)} It installs lookout on it without its dashboard and pairs it with this router.${hostOf(fNode()).ok === true ? '' : ' It stops without changing anything if there isn’t about 2 MB of free storage.'}`
    : F.transport === 'ssh' ? `${sshTo(nm)} It adds a user for lookout that can only read its devices, radios, wired ports and system status, over a private link only this router can open: it can’t change settings or see Wi‑Fi passwords.`
    : `${sshTo(nm)} It adds a sign-in for lookout that can only read its devices, radios and system status: it can’t change settings or see Wi‑Fi passwords.`;
  const k2 = F.upd ? '' : renewOf(F) && F.via !== 'lookout' ? `It carries a new one-time code, so ${nm} can prove it is the box you set up.` : renewOf(F) ? 'It carries a new pairing code: the one before stops working once this runs.' : again ? `The command stays the same until you remove ${nm}.` : `${nm} is on your list now, and the command stays the same until you remove it. Close this and finish later from its row.`;
  return `<div class="dth"><h2 id="addT" tabindex="-1">${title}</h2>${again ? '' : F.after ? stp(4, 4) : stp(3)}</div><p>${body}</p>
    ${cmdBox()}${cmdTail({ res: cmdRes(nm, 'Reading its devices…', lk ? 'Making the pairing command…' : 'Making a sign-in for it…'), k2, back: !again })}`;
}
// install chosen before lookout knows the box's storage: the read-only sign-in first (the same command as See its
// devices), then the install command when it has room; when it hasn't, it stays on See its devices and says why
function preStep() {
  const nm = esc(F.nm), add = F.mode === 'add';
  return `<div class="dth"><h2 id="addT" tabindex="-1">First, let lookout read ${nm}</h2>${add ? stp(3, 4) : ''}</div>
    <p>${sshTo(nm)} It adds a sign-in that can only read, so lookout can check its free storage. If lookout fits, the install command comes next.</p>
    ${cmdBox()}${cmdTail({ res: cmdRes(nm, 'Checking its free storage…', 'Making a sign-in for it…'), k2: add ? `${nm} is on your list now. Close this and finish later from its row.` : '', back: add })}`;
}
function pairStep() {
  const nm = esc(F.nm), f = F.fail;
  const res = F.phase === 'make' ? spinx('Making the pairing code…') : f ? itx(f[0], f[1]) : F.phase === 'read' ? spinx(`${nm} answered. Reading its devices…`) : spinx(`Waiting for ${nm}…`);
  return `<div class="dth"><h2 id="addT" tabindex="-1">Paste this code in ${nm}’s Settings</h2>${stp(2, 2)}</div>
    <p>It already runs lookout, so nothing is installed. On ${nm}’s lookout, open Settings and paste the code under “Pair with a router”.</p>
    <div class="apcmd"><pre class="code" tabindex="0" aria-label="Pairing code" id="addCode">${esc(F.code || ' ')}</pre><button class="btn pri" type="button" data-f="copycode"${F.code ? '' : ' disabled'}>Copy</button></div>
    <p class="res" role="status" aria-live="polite">${res}</p>
    <p class="k2">Or run <span class="mono">lookout feeder</span> with the code on it over SSH. The code stays the same until you remove ${nm}.</p>
    <div class="dlgb"><span class="grow"></span><button class="btn" type="button" data-f="close">Close</button></div>`;
}
function okStep() {
  const n = fNode(), nm = esc(F.nm), ds = n ? D().devices.filter(d => d.node === n.id).length : 0, rs = n ? D().apRadios.filter(r => r.node === n.id).length : 0;
  return `<div class="dth"><h2 id="addT" tabindex="-1">${nm} is connected</h2></div>
    <p class="res" role="status">${itx('ok', `${plural(ds, 'device')} on ${plural(rs, 'radio')}`)}</p>
    ${F.small ? `<p class="res">${itx('off', `${esc(F.small)} lookout reads its device list instead.`)}</p>` : ''}
    <p>${F.via === 'lookout' ? 'Its devices, wired ports and exact join and leave times show on its page.' : `Their signal, and when they move between ${nm} and your other boxes, show on its page.`}</p>
    <div class="dlgb"><span class="grow"></span><button class="btn pri" type="button" data-f="done">Done</button></div>`;
}
function removedStep() {
  const lk = /feeder off/.test(F.cmd), nm = esc(F.nm);
  return `<div class="dth"><h2 id="addT" tabindex="-1">${lk ? `Unpair ${nm}` : `Take lookout’s sign-in off ${nm}`}</h2></div>
    <p>${lk ? 'lookout no longer reads its devices. To stop lookout on the access point sharing them, run this on it over SSH.' : 'lookout no longer asks it for its devices. To remove the sign-in from the access point too, run this on it over SSH.'}</p>
    <div class="apcmd"><pre tabindex="0" aria-label="Command" id="addCmd">${esc(F.cmd)}</pre><button class="btn pri" type="button" data-f="copy">Copy</button></div>
    <div class="dlgb"><span class="grow"></span><button class="btn" type="button" data-f="close">Done</button></div>`;
}
function fRender() {
  if (!F) return;
  const h = F.step === 1 ? step1() : F.step === 2 ? step2() : F.step === 3 ? step3() : F.step === 'pair' ? pairStep() : F.step === 'ok' ? okStep() : removedStep();
  const b = $('addBody'); if (b.__h === h) return;
  const fo = document.activeElement, key = fo && b.contains(fo) ? (fo.id ? '#' + fo.id : fo.dataset.f ? `[data-f="${fo.dataset.f}"]` : fo.name ? `input[name="${fo.name}"][value="${fo.value}"]` : null) : null;
  b.innerHTML = h; b.__h = h;
  if (key) { const el = b.querySelector(key); if (el) el.focus({ preventScroll: true }); }
}
const go = (step, o = {}) => { Object.assign(F, { step, fail: null, err: null }, o); fRender(); focusHead(); };
// the pre-check: what the box at that address runs (op=ap_probe, a few seconds at most); step 2 opens knowing it
async function probe(f, ip) {
  f.runs = null; f.probing = true;
  try { const r = await call('x', 'ap_probe', { addr: ip }); if (F === f) f.runs = (r && r.runs) || 'none'; }
  catch (e) { if (F === f) f.runs = 'none'; }
  if (F !== f) return;
  f.probing = false;
  if (f.step === 2) fRender(); else flowTick();
}
// step 1 → 2: add it (as watched only), then ask what it runs while lookout waits for its first answer
async function next1() {
  if (!F || F.busy || F.phase === 'check') return;   // (Enter twice, or a double click: one add)
  const nm = $('addName').value.trim(), addr = F.pick ? null : F.sub === 'addr' ? ($('addAddr') ? $('addAddr').value.trim() : '') : null; F.name = nm; F.addr = addr || '';
  const err = (f, t) => { F.err = { f, t }; F.phase = null; fRender(); (f === 'addr' ? $('addAddr') : f === 'name' ? $('addName') : null)?.focus(); };
  if (!F.pick && F.sub !== 'addr') return err('gen', AP_ERR.need);
  const bad = PM.apCheck(nm, addr);
  if (bad === 'name') return err('name', nm ? AP_ERR.name : 'Give it a name.');
  if (bad === 'addr') return err('addr', addr ? apErrAddr() : 'Type its address.');
  if (addr && addr === D().router.lan_ip) return err('addr', apErrSelf());
  const p = F.pick, ip = p ? p.ip : addr, dup = named().find(n => (p && p.mac && n.mac === p.mac) || (ip && n.ip === ip));
  if (dup && dup.id !== F.id) return err(p ? 'gen' : 'addr', `That one is already on the list: ${dup.name}.`);
  const f = F; f.nm = nm; f.addrShown = ip || ''; f.busy = true; f.err = null; f.phase = 'check'; f.t0 = Date.now(); fRender();
  try {
    if (f.id && f.added !== (p ? p.key : 'addr:' + addr)) { await call('x', 'ap_remove', { id: f.ap }).catch(() => null); f.id = f.ap = null; }   // Back, then another box: the first one goes
    if (!f.id) {
      const r = await call('x', 'ap_add', p && p.mac ? { name: nm, mac: p.mac, ...(p.ip && PM.peerHome(p.ip) ? { addr: p.ip } : {}) } : { name: nm, addr: ip });
      if (F !== f) { call('x', 'ap_remove', { id: r.id }).catch(() => null); return; }   // cancelled meanwhile: it goes again
      f.id = f.ap = r.id; f.added = p ? p.key : 'addr:' + addr;
    } else if (fNode() && fNode().name !== nm) await call('x', 'ap_rename', { id: f.ap, name: nm });
  } catch (x) { f.busy = false; if (F !== f) return; const c = x && x.code; return err(c === 'addr' || c === 'ip' || c === 'self' ? (p ? 'gen' : 'addr') : c === 'name' ? 'name' : 'gen', c === 'addr' || c === 'ip' ? apErrAddr() : c === 'self' ? apErrSelf() : AP_ERR[c] || say(x) || "That didn't work."); }
  f.busy = false; if (F !== f) return;
  K.refresh();
  if (p && p.kind === 'lk') { f.phase = null; f.via = 'lookout'; go('pair', { phase: 'make' }); return make(); }
  f.t0 = Date.now(); f.runs = null;
  if (ip && PM.peerHome(ip)) probe(f, ip); else f.probing = false;
}
// the command for the way chosen (a sign-in's hash takes a few seconds on a slow router), then ask it at once: lookout
// then sees by itself when the owner has run it
// Connect again on one paired already (not one whose command never ran, nor an update): a new pairing code. The
// command itself updates a lookout too old to pair, so an update is the same command.
// A box that answered with another key (wrong_key): a new one-time code, and its old key is forgotten.
const renewOf = f => (f.mode === 'again' && f.via === 'lookout' && f.was === 'lookout' && !f.setup && !f.upd && !f.pre) || (f.mode === 'again' && f.newKey && !f.pre);
async function make() {
  const f = F; f.phase = 'make'; f.cmd = ''; f.code = ''; f.fail = null; fRender();
  try {
    const lk = f.via === 'lookout' && !f.pre, r = await call('x', lk ? 'ap_pair' : 'ap_setup', renewOf(f) ? { id: f.ap, renew: true } : { id: f.ap });
    if (F !== f) return;
    f.cmd = r.command || ''; f.code = r.code || ''; f.transport = r.transport || null;
    const c = await call('x', 'ap_check', { id: f.ap, via: lk ? 'lookout' : 'ubus' });
    f.cvia = lk ? 'lookout' : 'ubus';
    if (F !== f) return;
    f.asked = (c && c.asked) || Math.floor(K.nowS()); f.t0 = Date.now(); f.phase = 'wait'; fRender();
    if (f.step === 3) document.querySelector('#addBody [data-f="copy"]')?.focus();
  } catch (e) { if (F !== f) return; const h = hostOf(fNode());
    f.phase = 'fail'; f.fail = ['drop', `Couldn't make it. ${esc(e && e.code === 'cannot_host' && h.ok === false ? `${h.why} Read its device list instead.` : AP_ERR[e && e.code] || say(e) || 'Try again.')}`, null]; fRender(); }
}
async function check3() {
  const f = F; if (!f || !f.ap) return;
  try { const c = await call('x', 'ap_check', { id: f.ap, via: f.cvia || (f.via === 'lookout' && !f.pre ? 'lookout' : 'ubus') }); if (F !== f) return; f.asked = (c && c.asked) || Math.floor(K.nowS()); f.t0 = Date.now(); f.fail = null; f.phase = 'wait'; fRender(); }
  catch (e) { if (F === f) { f.fail = ['drop', esc(AP_ERR[e && e.code] || say(e) || "That didn't work."), null]; fRender(); } }
}
// every second while the dialog is open, whatever page is behind it: has it answered?
function flowTick() {
  const f = F; if (!f || !dlg.open || !D()) { if (!F) clearInterval(fTick); return; }
  const n = fNode();
  if (f.step === 1 && f.phase === 'check') {
    if (f.busy) return;
    const late = Date.now() - f.t0 > 15000, web = ['openwrt', 'luci', 'https', 'other'].includes(f.runs);
    if (f.probing && !late) return;   // (the pre-check takes a few seconds at most)
    const into2 = () => { f.phase = null; const ru = RUNS[f.runs]; if (ru && ru.sel) f.via = ru.sel; go(2); };
    if (web || (n && n.state === 'ok')) return into2();   // it answers: step 2 knows what it runs
    if ((n && n.state === 'down') || late) {
      if (n && n.state === 'down' && !f.pick) { const ip = f.addrShown; call('x', 'ap_remove', { id: f.ap }).catch(() => null); f.id = f.ap = null; f.added = null; f.phase = null;
        f.err = { f: 'addr', t: `Nothing answers at ${ip}. Check the address, and that the box is on.` }; fRender(); return $('addAddr')?.focus(); }
      return into2();
    }
    return;
  }
  if (!['wait', 'read'].includes(f.phase) || (f.step !== 3 && f.step !== 'pair')) return;
  const answered = n && PM.apShares(n) && (f.cvia !== 'lookout' || viaOf(n) === 'lookout') && n.checked != null && n.checked >= f.asked;
  if (answered && n.state === 'ok') {
    if (f.phase !== 'read') { f.phase = 'read'; f.fail = null; fRender(); clearTimeout(fClose.t);
      fClose.t = setTimeout(() => { if (F !== f) return;
        if (f.pre) { const h = hostOf(fNode()); f.pre = false;
          if (h.ok === true) { go(3, { after: f.mode === 'add' }); return make(); }
          f.via = 'ubus'; f.small = h.ok === false ? h.why : 'lookout couldn’t tell how much free storage it has.'; }
        go('ok', { phase: 'ok' }); }, 1200); }
    return;
  }
  // (a failure the box answered with clears when it answers otherwise; one from Check now or making the command stays)
  const fl = failOf(answered ? n : null);
  if (fl && (!f.fail || f.fail[1] !== fl[1])) { f.fail = fl; f.ticked = true; }
  else if (!fl && f.fail && f.ticked) { f.fail = null; f.ticked = false; }
  fRender();   // (also the waiting line's words after a minute)
}
dlg.addEventListener('change', e => {
  const t = e.target; if (!F) return;
  if (t.name === 'dev') {
    if (t.value === 'addr') { F.pick = null; F.sub = 'addr'; }
    else { const fd = found().find(x => x.key === t.value), dv = D().byMac[t.value];
      F.pick = fd ? { kind: fd.kind, key: fd.key, mac: fd.mac, ip: fd.ip, name: fd.name, dev: fd.dev } : dv ? { kind: 'dev', key: dv.mac, mac: dv.mac, ip: dv.ip, name: dv._c.label, dev: dv } : F.pick;
      if (F.sub === 'addr') F.sub = ''; if (!F.named && F.pick) F.name = F.pick.name.replace(/[<>"'`\\]/g, '').slice(0, 48); }
    F.err = null; fRender();
    const el = $('addBody').querySelector(`input[name="dev"][value="${CSS.escape(t.value)}"]`); el?.focus();
    if (t.value === 'addr') $('addAddr')?.focus();
  }
  if (t.name === 'how') { F.via = t.value; fRender(); $('addBody').querySelector(`input[name="how"][value="${t.value}"]`)?.focus(); }
});
dlg.addEventListener('input', e => {
  if (!F) return;
  if (e.target.id === 'addName') { F.named = true; F.name = e.target.value; if (F.err && F.err.f === 'name') { F.err = null; e.target.removeAttribute('aria-invalid'); e.target.nextElementSibling?.remove(); } }
  if (e.target.id === 'addAddr') { F.addr = e.target.value; if (F.err && F.err.f === 'addr') { F.err = null; e.target.removeAttribute('aria-invalid'); e.target.nextElementSibling?.remove(); } }
  if (e.target.id === 'addQ') { F.q = e.target.value; $('addAll').innerHTML = allList(); }
});
dlg.addEventListener('keydown', e => { if (e.key === 'Enter' && F && F.step === 1 && e.target.matches('input.field')) { e.preventDefault(); next1(); } });
dlg.addEventListener('click', async e => {
  const b = e.target.closest('[data-f]'); if (!b || !F || b.getAttribute('aria-disabled') === 'true' || b.disabled) return;
  const k = b.dataset.f;
  if (k === 'close') return fClose();
  if (k === 'all') { F.sub = 'all'; F.err = null; fRender(); return $('addQ')?.focus(); }
  if (k === 'sugg') { F.sub = F.pick ? '' : F.sub === 'all' ? '' : F.sub; fRender(); return focusHead(); }
  if (k === 'next1') return next1();
  if (k === 'back1') return go(1);
  if (k === 'sure') { F.runs = 'sure'; F.via = 'ubus'; fRender(); return $('addBody').querySelector('input[name="how"]:checked')?.focus(); }   // the owner knows better than the pre-check
  if (k === 'back2') return go(F.via === 'lookout' && F.pick && F.pick.kind === 'lk' ? 1 : 2, { pre: false, after: false });
  if (k === 'next2') {
    if (F.via === 'ping') {
      if (F.mode === 'switch') { try { const r = await call('x', 'ap_unlink', { id: F.ap }); toast(`lookout no longer reads ${F.nm}’s devices`); if (r && r.removal) { F.cmd = r.removal; return go('removed'); } } catch (x) { return K.failed(x); } return fClose(); }
      const nm = F.nm; fClose(); return toast(`${nm} added. lookout checks every minute that it is on.`);
    }
    go(3, { pre: needPre(), upd: false, after: false }); return make();
  }
  // (over plain http there is no clipboard API: kit.js copies from inside this dialog, else selects the text)
  if (k === 'copy') return copyText(F.cmd, 'Command copied', $('addCmd'));
  if (k === 'copycode') return copyText(F.code, 'Pairing code copied', $('addCode'));
  if (k === 'check3') return check3();
  if (k === 'inst') { F.via = 'lookout'; F.upd = false; go(3); return make(); }
  if (k === 'upd') { F.via = 'lookout'; F.upd = true; go(3); return make(); }
  if (k === 'watch') { try { await call('x', 'ap_unlink', { id: F.ap }); } catch (x) { /* it stays as it is */ } const nm = F.nm; fClose(); return toast(`lookout checks every minute that ${nm} is on.`); }
  if (k === 'addr3') { const id = F.id; fClose(); return renOpen({ id, kind: 'addr' }); }
  if (k === 'done') { const id = F.id; A.fresh = id; fClose(); return K.go('aps', id); }
});

/* ---------- the page's clicks ---------- */
document.addEventListener('click', e => {
  const t = e.target; if (!t.closest || !t.closest('#v-aps')) return;
  const o = t.closest('[data-apopen]'); if (o) { e.preventDefault(); return K.go('aps', o.dataset.apopen); }
  const a = t.closest('[data-apact]'); if (!a) return;
  e.preventDefault();
  const k = a.dataset.apact, id = a.dataset.id;
  if (k === 'back') return K.back('aps');
  if (k === 'add') return openFlow({ mode: 'add' });
  if (k === 'addfound') { const f = found().find(x => x.key === a.dataset.key); return openFlow({ mode: 'add', pick: f ? { kind: f.kind, key: f.key, mac: f.mac, ip: f.ip, name: f.name, dev: f.dev } : null }); }
  if (k === 'weak') { A.weak = !A.weak; A.drawn = ''; draw(); return $('apPage').querySelector('[data-apact="weak"]')?.focus(); }
  if (k === 'all') { A.all = true; A.drawn = ''; return draw(); }
  if (k === 'check') return checkNow(id);
  if (k === 'rename') return rename(id);
  if (k === 'addr') return renOpen({ id, kind: 'addr' });
  if (k === 'switch') return openFlow({ mode: 'switch', id });
  if (k === 'again') return openFlow({ mode: 'again', id });
  if (k === 'install') return openFlow({ mode: 'again', id, via: 'lookout' });
  if (k === 'update') return openFlow({ mode: 'again', id, via: 'lookout', upd: true });
});

// a device's page (Mark as access point) opens Add with that device picked
const add = pre => { const dv = pre && pre.mac && D().byMac[pre.mac];
  openFlow({ mode: 'add', back: pre && pre.back, pick: dv ? { kind: 'dev', key: dv.mac, mac: dv.mac, ip: dv.ip, name: pre.name || dv._c.label, dev: dv } : null }); };
// Back (popstate): the dialogs belong to the page being left. (Cancel's rules apply: a box added at step 1 goes again.)
const close = () => { if (F) fClose({ quiet: true }); if (ren.open) renClose(true); };
window.LK_APS = { draw, add, close };
})();
