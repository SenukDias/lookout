/* lookout VPN page: send single devices through a VPN connection. The page (#vpnPage) lists each connection as a card:
   its health in one line, what its devices do when it stops, whether their DNS lookups go through it, and the devices
   on it. One dialog (#vpnDlg) adds or edits a connection (a provider's file pasted, chosen or read from a QR code
   picture, or the details by hand with a key made on the router), picks devices for one, removes one, and walks the
   firewall change or the reinstall a card asks for. It also adds a tunnel already on the router or a Tailscale exit
   node (op=vpn_adopt, op=vpn's tunnels and ts): lookout then only sends devices through it, never changes it, and
   Remove reads as "Stop using". The page parses the configuration itself (model.js vpnParse) and
   sends only its fields: no line of the file reaches the router. Long work runs as a job on the router
   (op=vpn_apply, op=vpn_job), followed through call.js follow() as remote access does; op=vpn says which job runs and
   how the last one ended. The words of each state are model.js vpnState and vpnDev; the QR decoder (jsQR, vendored) is
   loaded only when a picture is chosen or pasted. */
(() => {
const L = window.LK; if (!L || !L.vpn) return;
const K = L.vpn, PM = window.LOOKOUT_MODEL, { $, esc, plural, toast, copyText } = window.LOOKOUT_KIT, { call, follow, say, Failure } = window.LOOKOUT_CALL;
const D = () => L.D();
// the page's own state: op=vpn's answer, the job followed, the ⋯ menu's connection, what was drawn
const V = { expanded: new Set(), st: null, at: 0, busy: false, job: null, last: null, menu: null, drawn: '', msg: '', seen: {} };
const DIS = (() => { try { return JSON.parse(localStorage.getItem('lookout_vdis') || '[]'); } catch (e) { return []; } })();   // dismissed job outcomes

/* ---------- words and small parts ---------- */
const OWN = {   // what a refusal means here (call.js has the rest)
  name: 'Use letters or digits, up to 32 characters, without quotes.', conf: "The router didn't accept these details. Check them against your provider's file.",
  dns4: "This connection's configuration has no DNS server address, so lookups can't go through it.",
  vpn_full: 'This router already has 4 VPN connections. Remove one first.', busy: 'A VPN change is already running on the router. Wait for it to finish.',
  dev: 'This tunnel is already in use here, or it isn’t on this router any more.', exit: 'Choose an exit node from the list.',
  exit_one: 'Tailscale uses one exit node at a time, and another connection here already uses one. Stop using that one first.',
  outside: 'lookout doesn’t restart a tunnel that was set up outside it. Start it again where it was set up.',
  devs_full: 'This router sends up to 64 devices through VPN connections. Take some off first.' };
const JOB_ERR = {   // a job's error code, when its failed step has no sentence of its own
  consent: 'Tick each change that asks for your OK, then start again.', offline: "Couldn't reach the package server. Check the router's internet connection, then try again.",
  no_pkg: "Your firmware's package list doesn't include WireGuard.", no_space: "There isn't enough free storage for WireGuard. Free up space, then try again.",
  install: "Couldn't install WireGuard. Check the router's internet connection and try again.", no_proto: "The router's network didn't pick up WireGuard after the restart. Restart the router, then try again.",
  iface: "The router couldn't start this connection. Check its configuration and try again.", firewall: "The firewall didn't accept the change, so lookout put it back as it was.",
  zone_conflict: 'Your firewall already has its own settings for this connection, so lookout leaves it as it is.', no_lan_zone: 'lookout can’t find your home network in the firewall, so it can’t tell which devices may use a VPN.',
  clock: "The router's clock isn't set yet. Try again in a minute.", tunnel_gone: 'This tunnel isn’t on the router any more. Check that it is still set up, then try again.',
  not_p2p: 'This kind of tunnel needs a gateway address, so lookout can’t send devices through it.', server: 'This tunnel lets other devices in. It isn’t a way out to the internet.',
  ts_none: 'Tailscale isn’t set up on this router. Set up remote access with Tailscale first.', ts_outside: 'Tailscale was set up on this router outside lookout, so lookout leaves it as it is.',
  ts_off: 'Tailscale isn’t running or isn’t signed in. Check remote access, then try again.', exit_in_use: 'Tailscale already sends this whole router through an exit node. Turn that off first, then try again.',
  exit_gone: 'This exit node isn’t in your Tailscale network any more. Choose another one.', exit_set: 'Tailscale didn’t accept this exit node. Check that this router may use exit nodes in your Tailscale network, then try again.',
  other_routing: 'Another tool on this router chooses the connection some devices use. An exit node here would override its choices for every device, so lookout doesn’t offer one.' };
const VERB = { apply: 'Setting up', adopt: 'Setting up', firewall: 'Setting up', reinstall: 'Reinstalling', restart: 'Restarting', enable: 'Turning on', disable: 'Turning off', remove: 'Removing' };
const DOWN_T = 'No internet keeps devices offline until the VPN returns. Normal connection lets them bypass it.';
const DNS_T = 'Off keeps router DNS (app names, ad blocking, local names; internet provider can see them). On: your VPN provider handles them instead.';
// the form by hand: an error names the field, not a line of a file (model.js VPN_ERR has the file's words)
const HAND_ERR = { no_key: 'This connection needs a private key. Paste the one from your provider.', bad_key: 'The private key isn’t the right length. Paste the whole key again.',
  address: 'Type the connection’s address, like 10.2.0.2/32.', peer_key: 'Paste the server’s whole public key.', psk: 'The preshared key isn’t the right length. Paste the whole key again.',
  endpoint: 'Type the server’s address and port, like vpn.example.net:51820.',
  v6only: 'This connection has only an IPv6 address. Devices go through a VPN over IPv4, so add an IPv4 address, like 10.2.0.2/32.' };
const DNS_NONE = 'This connection’s configuration has no DNS server, so lookups go through this router and your internet provider can see them.';
const DNS_NONE_OUT = 'No DNS server was given when it was added, so lookups go through this router and your internet provider can see them.';
// the WireGuard and Tailscale marks (Simple Icons 16.39.0, CC0), as the remote access cards draw theirs; a tunnel with
// no brand gets the shield
const WG = 'M23.98 11.645S24.533 0 11.735 0C.418 0 .064 11.17.064 11.17S-1.6 24 11.997 24C25.04 24 23.98 11.645 23.98 11.645zM8.155 7.576c2.4-1.47 5.469-.571 6.618 1.638.218.419.246 1.063.108 1.503-.477 1.516-1.601 2.366-3.145 2.728.455-.39.817-.832.933-1.442a2.112 2.112 0 0 0-.364-1.677 2.14 2.14 0 0 0-2.465-.75c-.95.36-1.47 1.228-1.377 2.294.087.99.839 1.632 2.245 1.876-.21.111-.372.193-.53.281a5.113 5.113 0 0 0-1.644 1.43c-.143.192-.24.208-.458.075-2.827-1.729-3.009-6.067.078-7.956zM6.04 18.258c-.455.116-.895.286-1.359.438.227-1.532 2.021-2.943 3.539-2.782a3.91 3.91 0 0 0-.74 2.072c-.504.093-.98.155-1.44.272zM15.703 3.3c.448.017.898.01 1.347.02a2.324 2.324 0 0 1 .334.047 3.249 3.249 0 0 1-.34.434c-.16.15-.341.296-.573.069-.055-.055-.187-.042-.283-.044-.447-.005-.894-.02-1.34-.003a8.323 8.323 0 0 0-1.154.118c-.072.013-.178.25-.146.338.078.207.191.435.359.567.619.49 1.277.928 1.9 1.413.604.472 1.167.99 1.51 1.7.446.928.46 1.9.267 2.877-.322 1.63-1.147 2.98-2.483 3.962-.538.395-1.205.62-1.821.903-.543.25-1.1.465-1.644.712-.98.446-1.53 1.51-1.369 2.615.149 1.015 1.04 1.862 2.059 2.037 1.223.21 2.486-.586 2.785-1.83.336-1.397-.423-2.646-1.845-3.024l-.256-.066c.38-.17.708-.291 1.012-.458q.793-.437 1.558-.925c.15-.096.231-.096.36.014.977.846 1.56 1.898 1.724 3.187.27 2.135-.74 4.096-2.646 5.101-2.948 1.555-6.557-.215-7.208-3.484-.558-2.8 1.418-5.34 3.797-5.83 1.023-.211 1.958-.637 2.685-1.425.47-.508.697-.944.775-1.141a3.165 3.165 0 0 0 .217-1.158 2.71 2.71 0 0 0-.237-.992c-.248-.566-1.2-1.466-1.435-1.656l-2.24-1.754c-.079-.065-.168-.06-.36-.047-.23.016-.815.048-1.067-.018.204-.155.76-.38 1-.56-.726-.49-1.554-.314-2.315-.46.176-.328 1.046-.831 1.541-.888a7.323 7.323 0 0 0-.135-.822c-.03-.111-.154-.22-.263-.283-.262-.154-.541-.281-.843-.434a1.755 1.755 0 0 1 .906-.28 3.385 3.385 0 0 1 .908.088c.54.123.97.042 1.399-.324-.338-.136-.676-.26-1.003-.407a9.843 9.843 0 0 1-.942-.493c.85.118 1.671.437 2.54.32l.022-.118-2.018-.47c1.203-.11 2.323-.128 3.384.388.299.146.61.266.897.432.14.08.233.24.348.365.09.098.164.23.276.29.424.225.89.234 1.366.223l.01-.16c.479.15 1.017.702 1.017 1.105-.776 0-1.55-.003-2.325.004-.083 0-.165.061-.247.094.078.046.155.128.235.131z M14.703 2.153a.118.118 0 0 0-.016.19.179.179 0 0 0 .246.065c.075-.038.148-.078.238-.125-.072-.062-.13-.114-.19-.163-.106-.087-.193-.032-.278.033z';
const TSM = 'M24 12a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm-9 9a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm0-9a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm6-6a3 3 0 1 1 0-6 3 3 0 0 1 0 6zm0-.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zM3 24a3 3 0 1 1 0-6 3 3 0 0 1 0 6zm0-.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zm18 .5a3 3 0 1 1 0-6 3 3 0 0 1 0 6zm0-.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zM6 12a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm9-9a3 3 0 1 1-6 0 3 3 0 0 1 6 0zm-3 2.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5zM6 3a3 3 0 1 1-6 0 3 3 0 0 1 6 0zM3 5.5a2.5 2.5 0 1 0 0-5 2.5 2.5 0 0 0 0 5z';
const mark = c => c.kind === 'wireguard' ? `<span class="vmk wg" aria-hidden="true"><svg viewBox="0 0 24 24" width="18" height="18"><path d="${WG}"/></svg></span>`
  : c.kind === 'exit' ? `<span class="vmk ts" aria-hidden="true"><svg viewBox="0 0 24 24" width="16" height="16"><path d="${TSM}"/></svg></span>`
  : `<span class="vmk" aria-hidden="true"><svg class="li" viewBox="0 0 24 24" width="18" height="18">${K.SHIELD}</svg></span>`;
const gl = K.gl, itx = (k, t, cls = '') => `<span class="itx${cls ? ' ' + cls : ''}">${gl(k)}<span>${t}</span></span>`;
const spinx = t => `<span class="itx"><span class="gl"><span class="spin" aria-hidden="true"></span></span><span>${t}</span></span>`;
const DOTS = '<svg viewBox="0 0 16 16" aria-hidden="true"><circle cx="3" cy="8" r="1.4"/><circle cx="8" cy="8" r="1.4"/><circle cx="13" cy="8" r="1.4"/></svg>';
const nowS = () => D().ts || Math.floor(Date.now() / 1000);
const conns = () => D().vpn ? D().vpn.conns : [];
const connOf = id => conns().find(c => c.id === id) || null;
const allDevs = () => D().devices.concat(D().offline);
const devsOn = id => allDevs().filter(d => d.vpn && d.vpn.via === id).sort((a, b) => a.offline - b.offline || a._c.label.localeCompare(b._c.label));
const names = l => l.length > 3 ? `${l.slice(0, 2).join(', ')} and ${l.length - 2} more` : l.length > 1 ? `${l.slice(0, -1).join(', ')} and ${l[l.length - 1]}` : l[0] || '';
// the connection a job works on (its id once it has one; a new connection's name before)
const jobConn = j => j && (j._cid || j.conn || (j.result && j.result.id) || (j.args && j.args.id)) || null;
const jobName = j => j && (j.name || (j.args && j.args.name) || (j.result && j.result.name)) || '';
// a refusal code's sentence (call.js), for a code that came inside an answer rather than as a refusal
const sayCode = c => c ? say(new Failure('refused', c), { ...JOB_ERR, ...OWN }) : '';
const failText = j => { const s = (j.steps || []).find(x => x.status === 'failed'); return (s && s.detail) || (j.error ? sayCode(j.error) : '') || 'It stopped part way. Try again.'; };

/* ---------- op=vpn: which job runs, how the last one ended ---------- */
const open = () => K.view() === 'vpn';
// a job the page shows (the router's own check of itself runs quietly: its verb is check, or not known yet)
const shown = () => V.job && VERB[V.job.verb] ? V.job : null;
// the connection the shown job works on: its id, or (a new one, saved part way through) its name
const isNew = j => j.verb === 'apply' || j.verb === 'adopt';
const onConn = c => { const j = shown(); return !!j && (jobConn(j) ? jobConn(j) === c.id : isNew(j) && !!j.name && j.name === c.name); };
// set up outside lookout: a tunnel lookout only uses (an exit node is chosen again in Tailscale, so it restarts)
const outside = c => !!c && c.owned === false;
const KIND = c => c.kind === 'exit' ? 'Tailscale exit node' : c.kind === 'wireguard' ? 'WireGuard' : 'Tunnel';
// Remove, for one set up outside lookout: lookout only stops using it ('' for lookout's own)
const stopT = c => !outside(c) ? '' : c.kind === 'exit' ? 'Stop using exit node' : 'Stop using tunnel';
const following = {}, gone = new Set();
function followJob(id, o = {}) {
  if (following[id] || gone.has(id)) return; following[id] = true;
  V.job = { id, steps: [], verb: o.verb || '', name: o.name || '', _cid: o.id || null, _out: !!o.out, _exit: !!o.exit };
  follow({ endpoint: 'remote', id }, j => { if (!j.queued && V.job && V.job.id === id) { V.job = { ...j, name: j.name || V.job.name, _cid: V.job._cid, _out: V.job._out, _exit: V.job._exit }; paint(); if (F && F.job === id) fRender(); } }, { live: () => open() || (F && F.job === id) })
    .then(j => { if (j.verb === 'check') { if (j.result && typeof j.result === 'object') V.st = { ...(V.st || {}), check: j.result }; return; } V.last = { ...j, name: jobName(j) || o.name || '', _cid: o.id || null, _out: !!o.out }; V.seen[j.id] = !!(F && F.job === id); ended(V.last); },
      f => { if (f.kind === 'refused') gone.add(id); const t = say(f); if (t) V.msg = t; if (F && F.job === id) { F.fail = t || 'The router stopped answering about this change.'; fRender(); } })
    .finally(() => { delete following[id]; if (V.job && V.job.id === id) V.job = null; V.at = 0; K.refresh(); paint(true); });
}
async function load(force) {
  if (V.busy || (!force && Date.now() - V.at < 5000)) return;
  V.busy = true;
  try { V.st = await call('x', 'vpn'); } catch (f) { V.st = V.st || {}; }
  V.busy = false; V.at = Date.now();
  const s = V.st || {};
  if (typeof s.job === 'string' && s.job && (!V.job || V.job.id !== s.job)) followJob(s.job);
  if (s.last && s.last.id && !s.last.ok && !V.job && (!V.last || V.last.id !== s.last.id) && !DIS.includes(s.last.id)) V.last = s.last;
  paint();
  // the Add dialog's lists of tunnels and exit nodes follow the router's check (drawn again only when they changed)
  const sig = JSON.stringify([s.tunnels, s.ts, s.check && s.check.adopt_ok]);
  if (F && F.mode === 'add' && F.step < 2 && sig !== F.sig) { F.sig = sig; fRender(); }
}
let timer = null;
function tick() {
  clearTimeout(timer);
  if (!open()) { timer = null; return; }
  load().finally(() => { timer = setTimeout(tick, shown() ? 1500 : 5000); });
}

/* ---------- the page ---------- */
function unavailable(d) {
  return `<div class="card2 emp vemp"><div class="th"><h2>VPN isn’t available here</h2></div><p class="lead">${esc(d.why('vpn'))}</p></div>`;
}
function empty() {
  return `<div class="card2 emp vemp"><div class="th"><h2>Send some devices through a VPN</h2></div>
    <p class="lead">Add a connection from your VPN provider or your own server, or use a tunnel or Tailscale exit node you already have. Then pick the devices that use it. Everything else keeps using the normal connection.</p>
    <div><button class="btn2" type="button" data-vact="add">Add connection</button></div></div>`;
}
function steps(j) {
  return `<ol class="vsteps">${(j.steps || []).map(s => `<li class="s-${esc(s.status || 'pending')}">${s.status === 'running' ? '<span class="spin" aria-hidden="true"></span>' : s.status === 'ok' ? gl('ok') : s.status === 'warn' ? gl('slow') : s.status === 'failed' ? gl('drop') : '<i class="dot" aria-hidden="true"></i>'}
    <div><b>${esc(s.text || '')}</b>${s.detail ? `<small>${esc(s.detail)}</small>` : ''}</div></li>`).join('')}</ol>`;
}
// the line under the header: another tool also routes devices; the last change that didn't finish; a refusal
function notices(v) {
  let h = '';
  const last = V.last;
  if (last && !last.ok && last.done !== false && !DIS.includes(last.id) && !V.seen[last.id]) {
    const nm = last.name || (connOf(jobConn(last)) || {}).name || 'the connection';
    const t = last.verb === 'restart' ? `${nm} didn’t restart` : last.verb === 'disable' ? `${nm} wasn’t turned off` : last.verb === 'enable' ? `${nm} didn’t turn on` : last.verb === 'remove' ? (last._out ? `${nm} is still in use` : `${nm} wasn’t removed`) : isNew(last) ? `${nm} wasn’t set up` : 'That change didn’t finish';
    h += `<div class="vnote err" role="alert">${itx('drop', `<b>${esc(t)}</b> <span>${esc(failText(last))}${isNew(last) ? ' Nothing was left behind.' : ''}</span>`)}<button class="btn2 ghost" type="button" data-vact="dismiss">Dismiss</button></div>`;
  }
  if (V.msg) h += `<div class="vnote err" role="alert">${itx('drop', esc(V.msg))}<button class="btn2 ghost" type="button" data-vact="msgok">Dismiss</button></div>`;
  if (v.other || (V.st && V.st.check && V.st.check.other === true)) h += `<p class="vnote info">${itx('off', 'Another tool on this router also chooses the connection some devices use. Make sure it and lookout don’t cover the same device.')}</p>`;
  return h;
}
function devRow(d, c) {
  const st = d.blocked ? ['Blocked', 'bad'] : d.offline ? ['Offline', 't3'] : d.vpn.state === 'blocked' ? ['No internet', 'bad'] : d.vpn.state === 'direct' ? ['Normal connection', ''] : null;
  return `<li><span class="ic">${L.devIcon(d, 16)}</span><span class="vdn"><a class="nl" href="#" data-dev="${esc(d.mac)}">${esc(d._c.label)}</a>${st ? `<span class="vst ${st[1]}">${st[0]}</span>` : ''}</span>
    <button class="btn2 ghost" type="button" data-vact="rmdev" data-mac="${esc(d.mac)}" aria-label="${esc(`Take ${d._c.label} off ${c.name}`)}">Remove</button></li>`;
}
// said: the two settings' explanations are written once per page, on the first card that has the setting (the same
// paragraphs on every card would be noise); "this connection has no DNS server" is about one card, so it stays on it
function connectionDetails(c) {
  const expanded = V.expanded.has(c.id);
  const speed = n => n == null ? null : K.mbps(n) + ' Mbps';
  const total = n => n == null ? null : K.bytes(n);
  const rows = [['Interface', c.dev], ['VPN address', c.ip4], ['Endpoint', c.endpoint],
    ['Last handshake', c.handshake > 0 ? PM.agoW(nowS() - c.handshake) : null],
    ['Download', speed(c.down_bps)], ['Upload', speed(c.up_bps)],
    ['Received', total(c.rx_bytes)], ['Sent', total(c.tx_bytes)]];
  const fields = rows.filter(([, value]) => value);
  if (!fields.length || c.kind === 'exit') return '';
  return `<div class="vdetails">
    <button type="button" class="linkbtn" data-id="${c.id}" data-vact="details" aria-controls="vstats-${c.id}" aria-expanded="${expanded}">
      Connection details<svg class="li" width="14" height="14" viewBox="0 0 24 24" aria-hidden="true"><path d="m6 9 6 6 6-6"/></svg>
    </button>
    <dl id="vstats-${c.id}"${expanded ? '' : ' hidden'}>${fields.map(([label, value]) => `<div><dt>${label}</dt><dd${['VPN address', 'Endpoint'].includes(label) ? ' class="sen"' : ''}>${esc(value)}</dd></div>`).join('')}</dl>
  </div>`;
}
function card(c, said = {}) {
  const ds = devsOn(c.id), st = PM.vpnState(c, nowS(), ds.filter(d => !d.offline && !d.blocked).map(d => d.vpn.state)), j = onConn(c) ? V.job : null;
  const badge = j ? `<span class="vbadge busy"><span class="spin" aria-hidden="true"></span>${j.verb === 'remove' && outside(c) ? 'Stopping use' : VERB[j.verb] || 'Working'}</span>` : st.badge ? `<span class="vbadge ${st.badge.k}">${esc(st.badge.t)}</span>` : '';
  const on = c.enabled !== false && c.state !== 'off';
  const sw = `<label class="sw" title="${esc(on ? `Turn off ${c.name}` : `Turn on ${c.name}`)}"><input type="checkbox" role="switch" data-vact="toggle" data-id="${c.id}" aria-label="${esc(`Enable ${c.name}`)}"${on ? ' checked' : ''}${j ? ' disabled' : ''}><i aria-hidden="true"></i></label>`;
  const head = `<div class="th">${mark(c)}<h2 id="vh-${c.id}">${esc(c.name)}</h2>${badge}<div class="r">${sw}<button class="icbtn more" type="button" data-menu="vpn" data-id="${c.id}" aria-label="More actions for ${esc(c.name)}" aria-haspopup="menu" aria-expanded="false">${DOTS}</button></div></div>`;
  if (j && j.verb !== 'restart' && j.verb !== 'enable' && j.verb !== 'disable') return `<section class="card2 vcard" id="vc-${c.id}" aria-labelledby="vh-${c.id}">${head}${steps(j)}</section>`;
  const A = { restart: [c.kind === 'exit' ? 'Use exit node again' : 'Restart connection', 'restart'], edit: ['Edit', 'edit'], remove: [stopT(c) || 'Remove', 'remove'], firewall: ['Review firewall change', 'firewall'], reinstall: ['Reinstall WireGuard', 'reinstall'], remote: ['Open remote access', 'remote'] };
  const acts = j ? '' : st.acts.filter(a => a !== 'edit' || c.owned).map(a => `<button class="btn2 ghost${a === 'remove' ? ' dng' : ''}" type="button" data-vact="${A[a][1]}" data-id="${c.id}">${A[a][0]}</button>`).join('');
  const dnsOk = c.dns4.length > 0;
  // the line under the health: what it is and where it goes; set up outside lookout, it says so
  const src = c.kind === 'exit' ? `${KIND(c)}${c.server ? ` · <span class="nw sen">${esc(c.server)}</span>` : ''}`
    : outside(c) ? `${KIND(c)}${c.dev ? ` <span class="nw">${esc(c.dev)}</span>` : ''} · set up outside lookout`
    : c.server ? `${KIND(c)} · <span class="nw sen">${esc(c.server)}</span>` : '';
  const seg = (v, t) => `<button type="button" data-vact="down" data-id="${c.id}" data-v="${v}" aria-pressed="${c.down === v}">${t}</button>`;
  const more = Math.max(0, c.devices - ds.length);
  const out = `<section class="card2 vcard${on ? '' : ' voff'}" id="vc-${c.id}" aria-labelledby="vh-${c.id}">${head}
    <div class="vgrid">
      <div class="vmain">
        <div class="vhl"><p class="vline">${itx(st.k, V.expanded.has(c.id) && st.k === 'ok' ? 'Connected.' : esc(st.line))}</p>${src ? `<p class="vsrv">${src}</p>` : ''}${acts ? `<div class="vacts">${acts}</div>` : ''}</div>
        ${connectionDetails(c)}
        <div class="vset">
          <div class="vrow vrow2"><div class="vk"><b id="vd-${c.id}">If this VPN stops</b>${said.down ? '' : `<small>${DOWN_T}</small>`}</div>
            <div class="vv"><span class="seg2" role="group" aria-labelledby="vd-${c.id}">${seg('block', 'No internet')}${seg('direct', 'Normal connection')}</span></div></div>
          <div class="vrow"><div class="vk"><b id="vn-${c.id}">DNS lookups through the VPN</b>${dnsOk ? (said.dns ? '' : `<small>${DNS_T}</small>`) : `<small>${outside(c) ? DNS_NONE_OUT : DNS_NONE}</small>`}</div>
            <div class="vv"><label class="sw"><input type="checkbox" role="switch" data-vact="dns" data-id="${c.id}" aria-labelledby="vn-${c.id}"${c.dns && dnsOk ? ' checked' : ''}${dnsOk ? '' : ' disabled'}><i aria-hidden="true"></i></label></div></div>
        </div>
      </div>
      <div class="vdevs">
        <div class="vdh"><h3>Devices</h3><span class="note">${c.devices || ds.length}</span><button class="btn2 ghost" type="button" data-vact="pick" data-id="${c.id}">Add devices</button></div>
        ${ds.length ? `<ul class="vdl">${ds.map(d => devRow(d, c)).join('')}</ul>${more ? `<p class="note">${plural(more, 'more device')} not seen lately.</p>` : ''}` : `<p class="vnone">${more ? `${plural(more, 'device')} not seen lately.` : 'No device uses this connection yet.'}</p>`}
      </div>
    </div></section>`;
  said.down = true; if (dnsOk) said.dns = true;
  return out;
}
// a new connection being set up has no card yet: its steps stand in for it
function newCard(j) {
  const k = j.verb === 'adopt' ? (j._exit ? 'exit' : 'tunnel') : 'wireguard';
  return `<section class="card2 vcard" aria-label="${esc(jobName(j) || 'New connection')}"><div class="th">${mark({ kind: k })}<h2>${esc(jobName(j) || 'New connection')}</h2><span class="vbadge busy"><span class="spin" aria-hidden="true"></span>Setting up</span></div>${steps(j)}</section>`;
}
function pageHTML() {
  const d = D();
  if (!d.has('vpn') || !d.vpn) return unavailable(d);
  const v = d.vpn, cs = v.conns, j = shown(), jNew = j && isNew(j) && !cs.some(onConn) ? newCard(j) : '';
  if (!cs.length && !jNew) return notices(v) + empty();
  const full = cs.length >= v.max;
  return `<div class="vhd"><h1>VPN</h1><span class="note">${cs.length} of ${v.max} connections</span><div class="r"><button class="btn2" type="button" data-vact="add"${full ? ` aria-disabled="true" data-tip="${esc(OWN.vpn_full)}"` : ''}>Add connection</button></div></div>
    ${notices(v)}${(said => cs.map(c => card(c, said)).join(''))({})}${jNew}`;
}
/* The page is drawn on every refresh (2 s). The new HTML is laid over the old (as the Access points page does), so the ⋯
   button keeps its open menu, hover and focus survive, and a switch flipped by hand follows the router's answer. */
const KEEP = el => el.hasAttribute('data-menu') ? ['aria-expanded', 'title'] : ['title'];
function morph(a, b) {
  const an = a.childNodes, bn = [...b.childNodes];
  if (an.length !== bn.length) { a.replaceChildren(...bn); return; }
  bn.forEach((y, i) => {
    const x = an[i];
    if (x.nodeType !== y.nodeType || x.nodeName !== y.nodeName) return x.replaceWith(y);
    if (x.nodeType === 3 || x.nodeType === 8) { if (x.data !== y.data) x.data = y.data; return; }
    if (x.nodeType !== 1) return;
    if (x.nodeName === 'INPUT' && x.checked !== y.checked) x.checked = y.checked;
    if (x.isEqualNode(y)) return;
    const keep = KEEP(x);
    for (const at of [...x.attributes]) if (!y.hasAttribute(at.name) && !keep.includes(at.name)) x.removeAttribute(at.name);
    for (const at of [...y.attributes]) if (x.getAttribute(at.name) !== at.value && !(keep.includes(at.name) && at.name === 'aria-expanded')) x.setAttribute(at.name, at.value);
    morph(x, y);
  });
}
function paint(force) {
  const el = $('vpnPage'); if (!el || !open() || !D()) return;
  const h = pageHTML(); if (!force && h === V.drawn) return;
  const t = document.createElement('template'); t.innerHTML = h;
  if (V.drawn) morph(el, t.content); else el.replaceChildren(t.content);
  V.drawn = h; K.clampTitles(el, '.vdl .nl');
  document.title = 'VPN · lookout';
}
// app.js calls this on every refresh while the page is open; op=vpn keeps its own pace
function draw() { if (!open()) return; paint(); if (!timer) { timer = -1; load(true).then(tick); } }

/* ---------- the ⋯ menu of a card (insights.js draws it under its button) ---------- */
document.addEventListener('click', e => { const b = e.target.closest && e.target.closest('#vpnPage [data-menu="vpn"]'); if (b) V.menu = b.dataset.id; }, true);
L.menus = L.menus || {};
L.menus.vpn = () => { const c = connOf(V.menu); if (!c) return [];
  const on = c.enabled !== false && c.state !== 'off';
  return [...(c.owned ? [{ t: 'Edit', sub: 'Change the server or keys', go: () => openFlow({ mode: 'edit', id: c.id }) }] : []),
    { t: 'Rename', go: () => rename(c.id) },
    { t: on ? 'Turn off' : 'Turn on', go: () => toggle(c.id, !on) },
    ...(!on ? [] : c.kind === 'exit' ? (c.why === 'ts_off' ? [{ t: 'Open remote access', sub: 'Tailscale is off on this router', go: () => K.go('remote') }] : [{ t: 'Use exit node again', sub: 'Chooses it again in Tailscale', go: () => restart(c.id) }]) : outside(c) ? [] : [{ t: 'Restart connection', go: () => restart(c.id) }]),
    { t: stopT(c) || 'Remove', cls: 'dng', go: () => openFlow({ mode: 'remove', id: c.id }) }]; };

/* ---------- actions on the page ---------- */
const busyNow = () => { if (!shown()) return false; toast(OWN.busy, 'bad'); return true; };
async function setConn(c, body, done) {
  try { await call('x', 'vpn_conn', { id: c.id, ...body }); Object.assign(c, body); toast(done); }
  catch (f) { K.failed(f, "Couldn't change it.", OWN); }
  K.refresh(); paint(true);
}
async function rename(id) {
  const c = connOf(id); if (!c) return;
  let n = await L.ask({ title: `Rename ${c.name}`, body: 'The name shows here and on each device that uses it.', input: true, max: 32, label: 'Connection name', value: c.name, ok: 'Rename' });
  if (n == null) return; n = n.trim();
  if (!n || n === c.name) return;
  if (PM.vpnName(n)) return toast(OWN.name, 'bad');
  setConn(c, { name: n }, `Renamed to ${n}`);
}
async function startJob(body, o = {}) {
  if (busyNow()) return null;
  try { const r = await call('x', 'vpn_job', body); if (r && r.job) { followJob(r.job, o); paint(true); } return r; }
  catch (f) { K.failed(f, "Couldn't start it.", OWN); return null; }
}
async function restart(id) {
  const c = connOf(id); if (!c) return;
  const r = await startJob({ verb: 'restart', id }, { verb: 'restart', name: c.name, id });
  if (r) toast(c.kind === 'exit' ? `Choosing ${c.server || c.name} again` : `Restarting ${c.name}`);
}
async function toggle(id, on) {
  const c = connOf(id); if (!c) return null;
  const verb = on ? 'enable' : 'disable';
  const r = await startJob({ verb, id }, { verb, name: c.name, id });
  if (r) toast(on ? `Turning on ${c.name}` : `Turning off ${c.name}`);
  return r;
}
async function rmDev(mac) {
  const d = D().byMac[mac]; if (!d || !d.vpn) return;
  try { await call('x', 'vpn_device', { mac }); d.vpn = null; toast(`${d._c.label} uses the normal connection again`); }
  catch (f) { K.failed(f, "Couldn't change it.", OWN); }
  K.refresh(); paint(true);
}
// a job that ended: what it says, once (the dialog says it itself while it is open on that job)
function ended(j) {
  const nm = jobName(j) || (connOf(jobConn(j)) || {}).name || 'The connection';
  if (F && F.job === j.id) { F.end = j; fRender(); return; }
  if (!j.ok) return;
  if (j.verb === 'restart') toast(`${nm} restarted`);
  else if (j.verb === 'disable') toast(`${nm} turned off`);
  else if (j.verb === 'enable') toast(`${nm} turned on`);
  else if (j.verb === 'remove') toast(j._out ? `${nm} is no longer used` : `${nm} removed`);
  else if (isNew(j)) toast(`${nm} is set up`);
  else toast('Done');
}

document.addEventListener('click', e => {
  const t = e.target; if (!t.closest) return;
  const b = t.closest('#vpnPage [data-vact]'); if (!b || b.disabled || b.type === 'checkbox') return;
  const a = b.dataset.vact, id = b.dataset.id, c = id ? connOf(id) : null;
  if (a === 'details' && c) {
    if (V.expanded.has(id)) V.expanded.delete(id); else V.expanded.add(id);
    return paint(true);
  }
  if (a === 'add') {
    if (b.getAttribute('aria-disabled') === 'true') return toast(OWN.vpn_full, 'bad');
    if (busyNow()) return;
    return openFlow({ mode: 'add' });
  }
  if (a === 'dismiss') { if (V.last) { DIS.push(V.last.id); try { localStorage.setItem('lookout_vdis', JSON.stringify(DIS.slice(-20))); } catch (err) {} } V.last = null; return paint(true); }
  if (a === 'msgok') { V.msg = ''; return paint(true); }
  if (a === 'rmdev') return rmDev(b.dataset.mac);
  if (!c) return;
  if (a === 'down') { if (b.dataset.v !== c.down) setConn(c, { down: b.dataset.v }, b.dataset.v === 'direct' ? `If ${c.name} stops, its devices use the normal connection` : `If ${c.name} stops, its devices have no internet`); return; }
  if (a === 'pick') return openFlow({ mode: 'pick', id });
  if (a === 'restart') return restart(id);
  if (a === 'remote') return K.go('remote');
  if (a === 'edit') { if (!busyNow()) openFlow({ mode: 'edit', id }); return; }
  if (a === 'remove') return openFlow({ mode: 'remove', id });
  if (a === 'firewall' || a === 'reinstall') { if (!busyNow()) openFlow({ mode: 'fix', verb: a, id }); }
});
document.addEventListener('change', async e => {
  const t = e.target; if (!t.matches || !t.matches('#vpnPage input[data-vact]')) return;
  const c = connOf(t.dataset.id); if (!c) return;
  if (t.dataset.vact === 'dns') setConn(c, { dns: t.checked }, t.checked ? `DNS lookups from ${c.name}’s devices go through the VPN` : `DNS lookups from ${c.name}’s devices go through this router`);
  else if (t.dataset.vact === 'toggle') { const r = await toggle(c.id, t.checked); if (!r) paint(true); }
});

/* ---------- the dialog: add, edit, pick devices, remove, a firewall change or a reinstall ----------
   F: { mode: add | edit | pick | remove | fix, verb (fix: firewall | reinstall), step: 1 | 2 | 3, id, text (the pasted
   configuration), file (its file name), manual, m {pk addr dns ep pub psk} (the form by hand), newkey, pub (the new key's
   public half), name, named (typed by hand), down, dns, parsed, err (the line under the box), qr (reading a picture),
   plan, consent {}, job (its id), end (the finished job), fail, pick (Set of MACs), q,
   way (add: '' at step 0, then wg | tunnel | exit), sel (tunnel: its device; exit: the node's address), dns4t (the DNS
   server typed for a tunnel or an exit node), sig (the lists last drawn) }
   Keys stay in F only while the dialog is open: closing it drops F, the box's text and the form. */
const dlg = $('vpnDlg');
let F = null;
const stp = (s, of = 3) => `<span class="stp">Step ${s} of ${of}</span>`;
const nextName = () => { const used = new Set(conns().map(c => c.name)); for (let i = 1; i < 9; i++) if (!used.has(`VPN ${i}`)) return `VPN ${i}`; return 'VPN'; };
// a file's name as the connection's name: "nl-ams-wg-001.conf" -> "nl ams wg 001"
const fileName = n => { const t = String(n || '').replace(/\.[a-z0-9]{1,5}$/i, '').replace(/[_]+/g, ' ').replace(/'/g, '').trim().slice(0, 32).trim(); return t && !PM.vpnName(t) ? t : ''; };
function openFlow(o) {
  if (!dlg.showModal) return toast('This browser cannot open the form. Update it to add a connection.', 'bad');
  const c = o.id ? connOf(o.id) : null;
  if (o.mode !== 'add' && !c) return;
  F = { mode: o.mode, verb: o.verb || null, step: o.mode === 'fix' ? 2 : o.mode === 'add' ? 0 : 1, way: '', sel: '', dns4t: '', sig: '', id: c ? c.id : null, text: '', file: '', manual: false, m: {}, newkey: false, pub: '',
    name: c ? c.name : nextName(), named: !!c, down: 'block', dns: false, parsed: null, err: '', qr: '', plan: null, consent: {}, job: null, end: null, fail: '', pick: new Set(), q: '' };
  fRender(); dlg.showModal(); focusHead();
  if (F.step === 2) plan();
  if (o.mode === 'add') load(true);   // (the tunnels and exit nodes found by the router's last check)
}
const focusHead = () => { const h = $('vpnT'); if (h) h.focus({ preventScroll: true }); };
// a key the router made and nothing used is deleted there (kept while a job that may use it still runs)
const forgetKey = () => call('x', 'vpn_keygen', { forget: true }).catch(() => {});
function fClose() {
  const f = F; F = null; if (dlg.open) dlg.close();
  clearTimeout(replan); replan = null;
  $('vpnBody').innerHTML = '';   // (the pasted configuration and the typed keys go with it)
  if (f && f.newkey && !(f.job && !f.end)) forgetKey();
  if (f && f.job && !f.end) paint(true);
}
dlg.addEventListener('cancel', e => { e.preventDefault(); fClose(); });
dlg.addEventListener('mousedown', e => { if (e.target === dlg && F && !(F.step === 1 && (F.text || F.manual)) && F.step !== 2) fClose(); });
dlg.addEventListener('close', () => { if (F) fClose(); });

// what the box or the form holds, read: the fields, the lines left out, the first error
function parse() {
  const keyOptional = F.mode === 'edit' || F.newkey;
  if (F.manual) {
    const m = F.m, l = ['[Interface]', m.pk ? `PrivateKey = ${m.pk}` : '', `Address = ${m.addr || ''}`, m.dns ? `DNS = ${m.dns}` : '', '[Peer]', `PublicKey = ${m.pub || ''}`,
      m.psk ? `PresharedKey = ${m.psk}` : '', `Endpoint = ${m.ep || ''}`, 'AllowedIPs = 0.0.0.0/0'];
    F.parsed = PM.vpnParse(l.filter(Boolean).join('\n'), { keyOptional });
  } else F.parsed = F.text.trim() ? PM.vpnParse(F.text, { keyOptional }) : null;
  return F.parsed;
}
const hasDns = () => !!(F.parsed && !F.parsed.errors.length && F.parsed.fields.dns4.length);
// the line under the box: what was read, or the first error, or the picture being read
function resLine() {
  if (F.qr === 'reading') return `<p class="res" id="vpnRes" role="status">${spinx('Reading the picture…')}</p>`;
  if (F.err) return `<p class="res bad" id="vpnRes" role="alert">${itx('drop', esc(F.err))}</p>`;
  const p = F.parsed;
  if (!p) return `<p class="res" id="vpnRes" role="status"></p>`;
  if (p.errors.length) return F.manual && !F.tried ? '<p class="res" id="vpnRes" role="status"></p>' : `<p class="res bad" id="vpnRes" role="alert">${itx('drop', esc((F.manual && HAND_ERR[p.errors[0]]) || PM.VPN_ERR[p.errors[0]] || "This configuration can't be used. Ask your provider for a standard WireGuard configuration."))}</p>`;
  const sk = PM.vpnSkipped(p.skipped);
  return `<p class="res" id="vpnRes" role="status">${itx('ok', esc(PM.vpnSummary(p.fields)))}</p>${sk ? `<p class="k2" id="vpnSkip">${esc(sk)}</p>` : ''}`;
}
const field = (id, label, v, o = {}) => `<label class="fl"><span>${label}${o.opt ? ' <i class="opt">optional</i>' : ''}</span><input class="field${o.mono ? ' mono' : ''}" id="${id}" type="${o.pw ? 'password' : 'text'}" autocomplete="off" autocapitalize="off" spellcheck="false"${o.ph ? ` placeholder="${esc(o.ph)}"` : ''} value="${esc(v || '')}"${o.inv ? ' aria-invalid="true"' : ''}></label>`;
// a new key is made by WireGuard's tools on the router: not offered while the last check (op=vpn) says WireGuard isn't
// installed, or once the router answered vpn_no_wg
const noWg = () => !!(F && F.nowg) || !!(V.st && V.st.check && V.st.check.installed === false);
const MFIELD = { no_key: 'pk', bad_key: 'pk', address: 'addr', peer_key: 'pub', psk: 'psk', endpoint: 'ep' };
function manualForm() {
  const m = F.m, bad = F.tried && F.parsed && F.parsed.errors.length ? MFIELD[F.parsed.errors[0]] : '';
  const key = F.newkey
    ? `<div class="fl"><span>This router’s public key</span><p class="k2">Give it to your VPN provider, or add it to your server. Its private half stays on this router.</p>
        <div class="apcmd"><pre id="vpnPub" tabindex="0" aria-label="Public key">${esc(F.pub)}</pre><button class="btn" type="button" data-f="copypub">Copy</button></div>
        <button class="linkb" type="button" data-f="ownkey">Use a private key from your provider instead</button></div>`
    : `<div class="fl"><label for="vmPk"><span>Private key</span></label>${noWg()
      ? `<input class="field mono" id="vmPk" type="password" autocomplete="off" spellcheck="false" placeholder="${F.mode === 'edit' ? 'Leave empty to keep the current key' : 'From your provider'}" value="${esc(m.pk || '')}" aria-describedby="vmPkN"${bad === 'pk' ? ' aria-invalid="true"' : ''}><p class="k2" id="vmPkN">This router can make a new key once WireGuard is installed. Until then, use the private key from your provider.</p>`
      : `<div class="vline2"><input class="field mono" id="vmPk" type="password" autocomplete="off" spellcheck="false" placeholder="${F.mode === 'edit' ? 'Leave empty to keep the current key' : 'From your provider'}" value="${esc(m.pk || '')}"${bad === 'pk' ? ' aria-invalid="true"' : ''}><button class="btn" type="button" data-f="newkey"${F.keying ? ' aria-disabled="true"' : ''}>${F.keying ? 'Making a key…' : 'Make a new key'}</button></div>`}</div>`;
  return `<div class="vman">${key}
    ${field('vmAddr', 'Connection address', m.addr, { ph: 'Like 10.2.0.2/32', inv: bad === 'addr' })}
    ${field('vmDns', 'DNS server', m.dns, { ph: 'Like 10.2.0.1', opt: true })}
    ${field('vmEp', 'Server address', m.ep, { ph: 'Like vpn.example.net:51820', inv: bad === 'ep' })}
    ${field('vmPub', 'Server public key', m.pub, { mono: true, inv: bad === 'pub' })}
    ${field('vmPsk', 'Preshared key', m.psk, { mono: true, pw: true, opt: true, inv: bad === 'psk' })}</div>`;
}
function step1() {
  const edit = F.mode === 'edit', c = connOf(F.id), ok = F.parsed && !F.parsed.errors.length, dns = hasDns();
  const paste = `<div class="fl"><label for="vpnConf"><span>WireGuard configuration from your VPN provider</span></label>
      <textarea class="field vconf" id="vpnConf" rows="8" autocomplete="off" autocapitalize="off" spellcheck="false" placeholder="[Interface]&#10;PrivateKey = …&#10;Address = …&#10;&#10;[Peer]&#10;PublicKey = …&#10;Endpoint = …" aria-describedby="vpnRes"></textarea>
      <div class="vpick"><button class="btn" type="button" data-f="file">Choose file</button><button class="btn" type="button" data-f="qr">Scan QR code</button></div></div>`;
  const seg = (v, t) => `<button type="button" data-f="down" data-v="${v}" aria-pressed="${F.down === v}">${t}</button>`;
  return `<div class="dth"><h2 id="vpnT" tabindex="-1">${edit ? `Edit ${esc(c.name)}` : 'Add a VPN connection'}</h2>${stp(1)}</div>
    ${edit ? `<p>Paste the new configuration from your provider, or enter the details by hand. The router keeps its private key unless you give a new one.</p>` : ''}
    ${F.manual ? manualForm() : paste}
    ${resLine()}
    <button class="linkb" type="button" data-f="manual">${F.manual ? 'Paste a configuration instead' : 'Enter the details by hand'}</button>
    <label class="fl"><span>Name</span><input class="field" id="vpnName" maxlength="32" autocomplete="off" spellcheck="false" value="${esc(F.name)}"></label>
    ${edit ? '' : `<div class="fl"><span id="vpnDL">If this VPN stops</span><span class="seg2" role="group" aria-labelledby="vpnDL">${seg('block', 'No internet')}${seg('direct', 'Normal connection')}</span></div>
    ${dns ? `<div class="vrow vdlg"><div class="vk"><b id="vpnNL">DNS lookups through the VPN</b><small>${DNS_T}</small></div><div class="vv"><label class="sw"><input type="checkbox" role="switch" id="vpnDns" aria-labelledby="vpnNL"${F.dns ? ' checked' : ''}><i aria-hidden="true"></i></label></div></div>` : ''}`}
    <div class="dlgb">${edit ? '' : '<button class="btn" type="button" data-f="ways">Back</button>'}<span class="grow"></span><button class="btn" type="button" data-f="close">Cancel</button><button class="btn pri" type="button" data-f="next"${ok || F.manual ? '' : ' aria-disabled="true"'}>Next</button></div>`;
}
/* ---------- Add: three ways. A WireGuard configuration (step1), or something already there that lookout only uses:
   a tunnel on this router, or a Tailscale exit node (adoptStep). op=vpn's tunnels and ts come from the router's check. */
const CHEV = '<svg class="li" viewBox="0 0 24 24" width="16" height="16" aria-hidden="true"><path d="m9 6 6 6-6 6"/></svg>';
const SH = `<span class="vmk" aria-hidden="true"><svg class="li" viewBox="0 0 24 24" width="18" height="18">${K.SHIELD}</svg></span>`;
const IP4 = /^(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$/;
const TWHY = { not_p2p: 'This kind of tunnel needs a gateway address, so lookout can’t send devices through it.', server: 'It lets other devices in. It isn’t a way out to the internet.' };
function chooseStep() {
  const st = V.st || {}, tl = st.tunnels, ts = st.ts, nOk = Array.isArray(tl) ? tl.filter(t => t.ok).length : -1;
  const tSub = nOk < 0 ? 'WireGuard or another tunnel set up on this router' : nOk ? `${plural(nOk, 'tunnel')} found on this router` : 'None found on this router yet';
  const xSub = !ts ? 'Another device in your Tailscale network carries their traffic' : ts.state === 'ready' ? (ts.nodes && ts.nodes.length ? `${plural(ts.nodes.length, 'exit node')} in your Tailscale network` : 'No exit node in your Tailscale network yet')
    : ts.state === 'none' ? 'Needs remote access with Tailscale first' : ts.state === 'off' ? 'Tailscale isn’t running on this router' : ts.state === 'outside' ? 'Tailscale here was set up outside lookout' : 'Uses this router’s Tailscale';
  const row = (w, m, t, sub) => `<button class="vway" type="button" data-f="way" data-v="${w}">${m}<span class="vpt"><b>${t}</b><small>${esc(sub)}</small></span>${CHEV}</button>`;
  return `<div class="dth"><h2 id="vpnT" tabindex="-1">Add a VPN connection</h2></div>
    <p>Choose what the devices you pick go through. Everything else keeps using the normal connection.</p>
    <div class="vways">${row('wg', mark({ kind: 'wireguard' }), 'A WireGuard configuration', 'From your VPN provider or your own server')}
      ${row('tunnel', SH, 'A tunnel already on this router', tSub)}${row('exit', mark({ kind: 'exit' }), 'A Tailscale exit node', xSub)}</div>
    <div class="dlgb"><span class="grow"></span><button class="btn" type="button" data-f="close">Cancel</button></div>`;
}
// what stops lookout from using anything here (no nftables, vendor firmware ...): the router's own sentence
const adoptBlock = () => { const c = V.st && V.st.check; return c && c.adopt_ok === false ? (c.adopt_text || sayCode(c.adopt_why) || 'This router can’t send devices through it.') : ''; };
function tunnelList() {
  const tl = (V.st || {}).tunnels;
  if (!Array.isArray(tl)) return `<p class="res" role="status">${spinx('Looking for tunnels on this router…')}</p>`;
  if (!tl.length) return `<div class="vempty"><b>No tunnel found on this router</b><p class="k2">lookout looks for WireGuard and other tunnels set up on this router outside lookout. Set one up, then check again.</p><div><button class="btn" type="button" data-f="recheck">Check again</button></div></div>`;
  return `<div class="vpicks" role="radiogroup" aria-label="Tunnels">${tl.map(t => {
    const off = !t.ok, sub = off ? (TWHY[t.why] || 'lookout can’t send devices through it.') : [t.kind === 'wireguard' ? 'WireGuard' : 'Tunnel', t.up ? 'Running' : 'Not running now'].join(' · ');
    return `<label class="vpo${off ? ' off' : ''}"><input type="radio" name="vsel" value="${esc(t.dev)}"${F.sel === t.dev ? ' checked' : ''}${off ? ' disabled' : ''}>${t.kind === 'wireguard' ? mark({ kind: 'wireguard' }) : SH}<span class="vpt"><b>${esc(t.dev)}</b><small${off ? ' class="vwhy"' : ''}>${esc(sub)}</small></span></label>`; }).join('')}</div>`;
}
function exitList() {
  const ts = (V.st || {}).ts;
  const goRemote = t => `<div class="vempty"><b>${t[0]}</b><p class="k2">${t[1]}</p>${t[2] ? '<div><button class="btn" type="button" data-f="toremote">Open remote access</button></div>' : ''}</div>`;
  if (!ts) return `<p class="res" role="status">${spinx('Asking Tailscale for exit nodes…')}</p>`;
  if (ts.state === 'none') return goRemote(['Set up remote access first', 'An exit node is another device in your Tailscale network. Set up remote access with Tailscale on this router first, then come back here.', true]);
  if (ts.state === 'outside') return goRemote(['Tailscale here was set up outside lookout', 'lookout leaves that Tailscale as it is, so it can’t choose an exit node for some devices only.', false]);
  if (ts.state === 'off') return goRemote(['Tailscale isn’t running', 'Sign in to Tailscale in remote access, then come back here.', true]);
  if (ts.used) return goRemote(['An exit node is already in use', OWN.exit_one, false]);
  if (ts.why === 'exit_in_use') { const cur = ts.current || {}, cn = (ts.nodes || []).find(n => n.ip === cur.ip);
    return goRemote(['Tailscale already uses an exit node', `The whole router goes out through ${esc((cn && cn.name) || cur.ip || 'an exit node')} now. Turn that off in Tailscale first, then choose one here for some devices only.`, false]); }
  if (ts.why === 'other_routing') return goRemote(['Another tool chooses connections here', 'Another tool on this router chooses the connection some devices use. An exit node here would override its choices for every device, so lookout doesn’t offer one while that tool is set up.', false]);
  const nl = ts.nodes || [];
  if (!nl.length) return `<div class="vempty"><b>No exit node in your Tailscale network</b><p class="k2">Let one of your devices run as an exit node in Tailscale, then check again.</p><div><button class="btn" type="button" data-f="recheck">Check again</button></div></div>`;
  return `<div class="vpicks" role="radiogroup" aria-label="Exit nodes">${nl.map(n => `<label class="vpo"><input type="radio" name="vsel" value="${esc(n.ip)}"${F.sel === n.ip ? ' checked' : ''}>${mark({ kind: 'exit' })}<span class="vpt"><b>${esc(n.name)}</b><small>${esc([n.ip, n.online ? '' : 'Offline'].filter(Boolean).join(' · '))}</small></span></label>`).join('')}</div>`;
}
function adoptStep() {
  const ex = F.way === 'exit', block = adoptBlock();
  const seg = (v, t) => `<button type="button" data-f="down" data-v="${v}" aria-pressed="${F.down === v}">${t}</button>`;
  const list = block ? `<p class="res bad" role="alert">${itx('drop', esc(block))}</p>` : ex ? exitList() : tunnelList();
  const can = !block && !!F.sel;
  return `<div class="dth"><h2 id="vpnT" tabindex="-1">${ex ? 'Use a Tailscale exit node' : 'Use a tunnel on this router'}</h2>${stp(1)}</div>
    <p>${ex ? 'The devices you pick go through this exit node. The router and every other device keep the normal connection.' : 'lookout sends the devices you pick through the tunnel and doesn’t change the tunnel itself.'}</p>
    ${list}
    ${F.err ? `<p class="res bad" role="alert">${itx('drop', esc(F.err))}</p>` : ''}
    ${can ? `<label class="fl"><span>Name</span><input class="field" id="vpnName" maxlength="32" autocomplete="off" spellcheck="false" value="${esc(F.name)}"></label>
    <div class="fl"><span id="vpnDL">If this VPN stops</span><span class="seg2" role="group" aria-labelledby="vpnDL">${seg('block', 'No internet')}${seg('direct', 'Normal connection')}</span></div>
    <label class="fl"><span>DNS server <i class="opt">optional</i></span><input class="field" id="vpnDns4" autocomplete="off" spellcheck="false" placeholder="Like 10.8.0.1" value="${esc(F.dns4t)}" aria-describedby="vpnDnsN"></label>
    <p class="k2" id="vpnDnsN">Give one to send these devices’ DNS lookups through ${ex ? 'the exit node' : 'the tunnel'}. Without one, lookups go through this router, so app names and ad blocking keep working.</p>` : ''}
    <div class="dlgb"><button class="btn" type="button" data-f="ways">Back</button><span class="grow"></span><button class="btn" type="button" data-f="close">Cancel</button><button class="btn pri" type="button" data-f="next"${can ? '' : ' aria-disabled="true"'}>Next</button></div>`;
}
// the plan can be agreed to: the router's check is in (without it the plan can't name an install or a network restart)
// and found nothing in the way, and every change marked for an OK has one
const planReady = p => !!(p && p.check && p.check.ok !== false && (p.consents || []).every(k => F.consent[k]));
const adopting = () => !!F && F.mode === 'add' && (F.way === 'tunnel' || F.way === 'exit');
function step2() {
  const p = F.plan, fix = F.mode === 'fix', c = connOf(F.id), chk = p && p.check;
  const ready = planReady(p);
  const go = fix ? (F.verb === 'reinstall' ? 'Reinstall WireGuard' : 'Change the firewall') : F.mode === 'edit' ? 'Save' : adopting() ? 'Start using it' : 'Add connection';
  let body;
  if (F.fail) body = `<p class="res bad" role="alert">${itx('drop', esc(F.fail))}</p>`;
  else if (!p || !chk) body = `<p class="res" role="status">${spinx('Checking this router…')}</p>`;
  else if (chk && chk.ok === false) body = `<p class="res bad" role="alert">${itx('drop', esc(chk.why_text || sayCode(chk.why) || "This router can't take a VPN connection right now."))}</p>`;
  else {
    const acts = p.actions || [], tech = acts.filter(a => a.tech).map(a => `<div>${esc(a.tech)}</div>`).join('');
    body = `<ul class="vplan">${acts.map(a => a.consent
      ? `<li><label class="vci"><input type="checkbox" data-con="${esc(a.consent)}"${F.consent[a.consent] ? ' checked' : ''}><span><b>${esc(a.text)}</b>${a.impact ? `<small>${esc(a.impact)}</small>` : ''}</span></label></li>`
      : `<li><span class="vci"><i class="dot" aria-hidden="true"></i><span><b>${esc(a.text)}</b>${a.impact ? `<small>${esc(a.impact)}</small>` : ''}</span></span></li>`).join('')}</ul>
      ${(p.consents || []).length ? '<p class="k2">Tick each box to agree to that change.</p>' : ''}
      ${tech ? `<details class="vtech"><summary>Technical details</summary><div class="mono">${tech}</div></details>` : ''}`;
  }
  const title = fix ? (F.verb === 'reinstall' ? `Reinstall WireGuard for ${esc(c ? c.name : '')}` : 'What changes on this router') : 'What changes on this router';
  return `<div class="dth"><h2 id="vpnT" tabindex="-1">${title}</h2>${fix ? stp(1, 2) : stp(2)}</div>${body}
    <div class="dlgb">${fix ? '' : '<button class="btn" type="button" data-f="back">Back</button>'}<span class="grow"></span><button class="btn" type="button" data-f="close">Cancel</button>${chk && chk.ok === false ? '<button class="btn" type="button" data-f="replan">Check again</button>' : ''}
      <button class="btn pri" type="button" data-f="apply"${ready ? '' : ' aria-disabled="true"'}>${go}</button></div>`;
}
// step 3: the job's steps, then how it ended
function step3() {
  const j = F.end || (V.job && V.job.id === F.job ? V.job : null) || { steps: [] }, fix = F.mode === 'fix', rm = F.mode === 'remove';
  const c = connOf(F.id || jobConn(F.end)), nm = F.name || (c && c.name) || 'The connection';
  const out = rm && outside(c), ex = F.way === 'exit' || (c && c.kind === 'exit');
  let title = rm ? (out ? `Taking devices off ${esc(nm)}` : `Removing ${esc(nm)}`) : fix ? (F.verb === 'reinstall' ? 'Reinstalling WireGuard' : 'Changing the firewall') : F.mode === 'edit' ? `Saving ${esc(nm)}` : `Setting up ${esc(nm)}`;
  let end = '', btns = '<button class="btn" type="button" data-f="close">Close</button>';
  if (F.fail) end = `<p class="res bad" role="alert">${itx('drop', esc(F.fail))}</p>`;
  else if (F.end && !F.end.ok) {
    // the failed step already says why under it: the line below says what is left
    const said = (F.end.steps || []).some(x => x.status === 'failed' && x.detail);
    title = rm ? (out ? `${esc(nm)} is still in use` : `${esc(nm)} wasn’t removed`) : fix ? 'That didn’t finish' : F.mode === 'edit' ? `${esc(nm)} wasn’t changed` : `${esc(nm)} wasn’t set up`;
    // (a remove that stops at the firewall leaves the connection whole; its devices were already moved off it)
    const moved = rm && (F.end.steps || []).some(x => x.id === 'devices' && x.status === 'ok');
    const left = rm ? (moved ? 'It stays on this router, and its devices use the normal connection.' : '') : fix ? '' : F.mode === 'edit' ? 'It keeps its earlier settings.' : 'Nothing was left behind.';
    end = said ? (left ? `<p class="res" role="status">${left}</p>` : '') : `<p class="res bad" role="alert">${itx('drop', esc(failText(F.end) + (left ? ' ' + left : '')))}</p>`;
    btns = `<button class="btn" type="button" data-f="close">Close</button>${rm ? '' : '<button class="btn pri" type="button" data-f="again">Try again</button>'}`;
  } else if (F.end && rm) { title = out || F.out ? `${esc(nm)} is no longer used` : `${esc(nm)} removed`;
    end = `<p class="res" role="status">${itx('ok', out || F.out ? (F.outExit ? 'Its devices use the normal connection again. Tailscale stays set up for remote access.' : 'Its devices use the normal connection again. The tunnel itself stays on this router.') : 'Its devices use the normal connection again.')}</p>`; }
  else if (F.end && fix) { title = `${esc(nm)} is ready`; end = `<p class="res" role="status">${itx('ok', 'Its devices can go through it again.')}</p>`; }
  else if (F.end) {
    const id = jobConn(F.end) || F.id, cc = connOf(id), r = F.end.result || {}, up = r.contact === true || (r.contact !== false && cc && cc.state === 'up');
    F.id = id || F.id;
    if (adopting() && F.way === 'tunnel') { title = `${esc(nm)} is ready`; end = `<p class="res" role="status">${itx('ok', 'Pick the devices that use it.')}</p>`;
      btns = `<button class="btn" type="button" data-f="close">Close</button><button class="btn pri" type="button" data-f="pickafter"${id ? '' : ' aria-disabled="true"'}>Add devices</button>`; }
    else if (up) { title = `${esc(nm)} is connected`; end = `<p class="res" role="status">${itx('ok', F.mode === 'edit' ? 'Its devices go through it again.' : 'Pick the devices that use it.')}</p>`;
      btns = `<button class="btn" type="button" data-f="close">Close</button>${F.mode === 'edit' ? '' : `<button class="btn pri" type="button" data-f="pickafter"${id ? '' : ' aria-disabled="true"'}>Add devices</button>`}`; }
    else if (ex) { title = `${esc(nm)} is saved`; end = `<p class="res" role="status">${itx('slow', 'You can add devices now. They go through it once the exit node answers.')}</p>`;
      btns = `<button class="btn" type="button" data-f="close">Close</button><button class="btn pri" type="button" data-f="pickafter"${id ? '' : ' aria-disabled="true"'}>Add devices</button>`; }
    else { title = `${esc(nm)} is saved`; end = `<p class="res" role="status">${itx('slow', 'It connects once the VPN server answers. Edit it if the configuration needs a change.')}</p>`;
      btns = `<button class="btn" type="button" data-f="editafter"${id ? '' : ' aria-disabled="true"'}>Edit</button><button class="btn" type="button" data-f="close">Close</button>`; }
  } else end = `<p class="k2">The router carries on if you close this.${j.steps.some(s => /network/i.test(s.text || '') && s.status === 'running') ? ' The router’s network restarts once. This page comes back by itself.' : ''}</p>`;
  return `<div class="dth"><h2 id="vpnT" tabindex="-1">${title}</h2>${F.end || F.fail ? '' : fix ? stp(2, 2) : rm ? '' : stp(3)}</div>${steps(j)}${end}<div class="dlgb"><span class="grow"></span>${btns}</div>`;
}
function removeStep() {
  const c = connOf(F.id), ds = devsOn(F.id).map(d => d._c.label), last = conns().length === 1;
  const back = ds.length ? `${esc(names(ds))} ${ds.length === 1 ? 'goes' : 'go'} back to the normal connection. ` : '';
  if (outside(c)) return `<h2 id="vpnT" tabindex="-1">Stop using ${esc(c.name)}?</h2>
    <p>${back}${c.kind === 'exit' ? 'lookout turns the exit node off in Tailscale and removes the firewall change it made for it. Tailscale and remote access stay as they are.' : 'lookout stops sending devices through it and removes the firewall change it made for it. The tunnel itself stays on this router.'}</p>
    <div class="dlgb"><span class="grow"></span><button class="btn" type="button" data-f="close">Cancel</button><button class="btn dngf" type="button" data-f="rmgo">${stopT(c)}</button></div>`;
  return `<h2 id="vpnT" tabindex="-1">Remove ${esc(c.name)}?</h2>
    <p>${back}lookout removes the connection and the firewall change it made for it from this router.</p>
    ${last ? '<label class="vck"><input type="checkbox" id="vpnUn"><span>Also uninstall WireGuard to free its storage</span></label>' : ''}
    <div class="dlgb"><span class="grow"></span><button class="btn" type="button" data-f="close">Cancel</button><button class="btn dngf" type="button" data-f="rmgo">Remove connection</button></div>`;
}
// Add devices: every device not on this connection yet; one on another connection moves
function pickList() {
  const q = F.q.trim().toLowerCase(), cs = conns();
  return allDevs().filter(d => !(d.vpn && d.vpn.via === F.id)).sort((a, b) => a.offline - b.offline || a._c.label.localeCompare(b._c.label))
    .filter(d => !q || [d._c.label, d.ip, d.mac].join(' ').toLowerCase().includes(q));
}
function pickStep() {
  const c = connOf(F.id), all = allDevs().filter(d => !(d.vpn && d.vpn.via === F.id)), l = pickList(), cs = conns();
  const rows = l.slice(0, 80).map(d => { const o = d.vpn && cs.find(x => x.id === d.vpn.via);
    return `<label class="vpo"><input type="checkbox" value="${esc(d.mac)}"${F.pick.has(d.mac) ? ' checked' : ''}><span class="sq">${L.devIcon(d, 16)}</span><span class="vpt"><b>${esc(d._c.label)}</b><small>${esc([d.ip || (d.offline ? '' : 'No address yet'), d.offline ? 'offline' : '', o ? `moves from ${o.name}` : '', d.blocked ? 'blocked' : ''].filter(Boolean).join(' · '))}</small>${(f => f ? `<small class="vfw">${esc(f)}</small>` : '')(PM.vpnFwdNote(d, true))}</span></label>`; }).join('');
  const sel = allDevs().filter(d => F.pick.has(d.mac)), priv = sel.filter(d => K.isRandom(d.mac)).map(d => d._c.label);
  const n = sel.length, notes = n ? [c.down === 'direct' ? `If ${c.name} stops, ${n === 1 ? 'it uses' : 'they use'} the normal connection until it is back.` : `If ${c.name} stops, ${n === 1 ? 'it has' : 'they have'} no internet until it is back.`,
    priv.length ? `${names(priv)} ${priv.length === 1 ? 'uses a private Wi-Fi address' : 'use private Wi-Fi addresses'}. A device that changes its address leaves the VPN.` : '',
    !PM.vpnCuts(D().cap('vpn').flush) ? 'What they have open now may stay on the normal connection for a few minutes.' : ''].filter(Boolean) : [];
  return `<div class="dth"><h2 id="vpnT" tabindex="-1">Add devices to ${esc(c.name)}</h2></div>
    ${all.length > 12 ? `<label class="fl"><span class="sr">Find a device</span><input class="field" id="vpnQ" type="search" placeholder="Find a device" autocomplete="off" value="${esc(F.q)}"></label>` : ''}
    <div class="vpicks" role="group" aria-label="Devices">${rows || `<p class="k2 vpe">${F.q ? `No device matches “${esc(F.q)}”.` : `Every device already uses ${esc(c.name)}.`}</p>`}</div>
    ${notes.length ? `<p class="k2" id="vpnPN">${esc(notes.join(' '))}</p>` : ''}
    <div class="dlgb"><span class="grow"></span><button class="btn" type="button" data-f="close">Cancel</button><button class="btn pri" type="button" data-f="pickgo"${n ? '' : ' aria-disabled="true"'}>${n ? `Add ${plural(n, 'device')}` : 'Add devices'}</button></div>`;
}
function fRender() {
  if (!F) return;
  const b = $('vpnBody'), a = document.activeElement, fid = a && b.contains(a) && a.id, sx = b.querySelector('.vpicks')?.scrollTop || 0;
  b.innerHTML = F.mode === 'pick' ? pickStep() : F.mode === 'remove' && F.step === 1 ? removeStep() : F.step === 3 ? step3() : F.step === 2 ? step2()
    : F.mode === 'add' && F.step === 0 ? chooseStep() : adopting() ? adoptStep() : step1();
  if ($('vpnConf')) $('vpnConf').value = F.text;
  if (b.querySelector('.vpicks')) b.querySelector('.vpicks').scrollTop = sx;
  if (fid && $(fid)) { $(fid).focus({ preventScroll: true }); }
}
const go = (step, o = {}) => { Object.assign(F, { step, fail: '' }, o); fRender(); focusHead(); };
// the box changed: read it again and say so in place (the box keeps its caret)
function reread() {
  parse(); const r = $('vpnRes'), sk = $('vpnSkip');
  if (sk) sk.remove();
  if (r) r.outerHTML = resLine();
  const nx = $('vpnBody').querySelector('[data-f="next"]'); if (nx) nx.toggleAttribute('aria-disabled', !F.manual && !(F.parsed && !F.parsed.errors.length));
  // the DNS switch shows once the file names a DNS server
  if (F.mode === 'add' && !!$('vpnDns') !== hasDns()) fRender();
}
// the plan, once the router has checked itself: with no check yet (a fresh install, or the last one is old), op=vpn
// starts one and the plan is asked for again every few seconds until it names the check
let replan = null;
async function plan() {
  clearTimeout(replan); replan = null;
  F.fail = '';
  const fresh = !F.plan;
  try {
    const body = adopting() ? { verb: 'adopt', ...(F.way === 'exit' ? { exit: F.sel } : { dev: F.sel }) }
      : { ...(F.id ? { id: F.id } : {}), ...(F.mode === 'fix' ? { verb: F.verb } : { conf_has_dns: !!(F.parsed && F.parsed.fields.dns4.length) }) };
    const p = await call('x', 'vpn_plan', body); if (!F) return;
    F.plan = p || { actions: [], consents: [] };
    if (!F.plan.check) {
      if (fresh) load(true);
      const f0 = F; replan = setTimeout(() => { if (F === f0 && F.step === 2 && !F.end) plan(); }, 2500);
    }
  } catch (f) { if (!F) return; F.fail = say(f, OWN) || "The router didn't answer."; }
  if (F && F.step === 2) fRender();
}
async function apply() {
  const consents = Object.keys(F.consent).filter(k => F.consent[k]);
  let r;
  try {
    if (F.mode === 'fix') r = await call('x', 'vpn_job', { verb: F.verb, id: F.id, consents });
    else if (adopting()) {
      const d4 = F.dns4t.trim();
      r = await call('x', 'vpn_adopt', { name: F.name, ...(F.way === 'exit' ? { exit: F.sel } : { dev: F.sel }), down: F.down, consents, ...(d4 ? { dns: true, dns4: [d4] } : {}) });
    } else {
      const body = { name: F.name, conf: F.parsed.fields, consents, ...(F.id ? { id: F.id } : {}), ...(F.newkey ? { newkey: true } : {}), ...(F.mode === 'add' ? { down: F.down, dns: hasDns() && F.dns } : {}) };
      r = await call('x', 'vpn_apply', body);
    }
  } catch (f) { if (F) { F.fail = say(f, OWN) || "That didn't work."; fRender(); } return; }
  if (!F || !r || !r.job) return;
  F.text = ''; F.m.pk = ''; F.m.psk = '';   // (the keys are on the router now; Try again sends the fields kept below)
  F.job = r.job; go(3);
  followJob(r.job, { verb: F.mode === 'fix' ? F.verb : adopting() ? 'adopt' : 'apply', name: F.name, id: F.id, exit: F.way === 'exit' });
}

/* ---------- a picture of a QR code: jsQR, loaded on first use ---------- */
let qrP = null;
const loadQR = () => qrP || (qrP = new Promise((res, rej) => {
  if (window.jsQR) return res(window.jsQR);
  const s = document.createElement('script'); s.src = 'jsqr-1.4.0.min.js'; s.async = true;
  s.onload = () => window.jsQR ? res(window.jsQR) : rej(new Error('qr'));
  s.onerror = () => { qrP = null; s.remove(); rej(new Error('qr')); };
  document.head.appendChild(s);
}));
const bitmap = blob => window.createImageBitmap ? createImageBitmap(blob) : new Promise((res, rej) => { const u = URL.createObjectURL(blob), i = new Image();
  i.onload = () => { URL.revokeObjectURL(u); res(i); }; i.onerror = () => { URL.revokeObjectURL(u); rej(new Error('img')); }; i.src = u; });
async function qrFrom(blob) {
  if (!F) return;
  F.qr = 'reading'; F.err = ''; fRender();
  let text = null, img;
  try {
    const qr = await loadQR(); img = await bitmap(blob);
    // a phone photo is large: try it at two sizes (a smaller one often reads better than the full picture)
    for (const max of [1600, 900]) {
      const s = Math.min(1, max / Math.max(img.width, img.height)), w = Math.max(1, Math.round(img.width * s)), h = Math.max(1, Math.round(img.height * s));
      const cv = document.createElement('canvas'); cv.width = w; cv.height = h; const cx = cv.getContext('2d'); cx.drawImage(img, 0, 0, w, h);
      const code = qr(cx.getImageData(0, 0, w, h).data, w, h, { inversionAttempts: 'attemptBoth' });
      if (code && code.data) { text = code.data; break; }
      if (s === 1) break;
    }
  } catch (e) { if (F) { F.qr = ''; F.err = e && e.message === 'qr' ? "The QR code reader didn't load. Try again." : "This picture couldn't be opened. Try a photo or a screenshot."; fRender(); } return; }
  if (!F) return;
  F.qr = '';
  if (!text) F.err = 'No QR code found in this picture. Try a sharper, closer photo.';
  else if (PM.vpnParse(text).errors.includes('not_wg')) F.err = 'This QR code isn’t a WireGuard configuration.';
  else { F.text = text; F.manual = false; F.err = ''; }
  parse(); fRender();
}
function chooser(id, accept, capture) {
  let i = $(id);
  if (!i) { i = document.createElement('input'); i.type = 'file'; i.id = id; i.accept = accept; i.hidden = true; if (capture) i.setAttribute('capture', capture); dlg.appendChild(i);
    i.addEventListener('change', () => { const f = i.files && i.files[0]; i.value = ''; if (f && F) (id === 'vpnQrIn' ? qrFrom(f) : readConf(f)); }); }
  i.click();
}
function readConf(f) {
  if (f.size > 4096) { F.err = 'This file is bigger than a WireGuard configuration (4 KB at most). Choose the .conf file from your provider.'; return fRender(); }
  const r = new FileReader();
  r.onload = () => { if (!F) return; F.text = String(r.result || ''); F.file = f.name; F.err = ''; F.manual = false;
    if (!F.named && fileName(f.name)) F.name = fileName(f.name);
    parse(); fRender(); };
  r.onerror = () => { if (F) { F.err = "This file couldn't be read."; fRender(); } };
  r.readAsText(f);
}

/* ---------- the dialog's events ---------- */
dlg.addEventListener('click', async e => {
  const b = e.target.closest('[data-f]'); if (!b || !F) return;
  if (b.getAttribute('aria-disabled') === 'true') return;
  const f = b.dataset.f;
  if (f === 'close') return fClose();
  if (f === 'file') return chooser('vpnFileIn', '.conf,.txt,text/plain');
  if (f === 'qr') return chooser('vpnQrIn', 'image/*', 'environment');
  if (f === 'manual') { F.manual = !F.manual; F.err = ''; F.tried = false; parse(); fRender(); return ($('vpnConf') || $('vmPk') || $('vmAddr'))?.focus(); }
  if (f === 'down') { F.down = b.dataset.v; fRender(); return; }
  if (f === 'way') { F.way = b.dataset.v; F.err = ''; F.sel = ''; go(1); return; }
  if (f === 'ways') { F.way = ''; F.err = ''; go(0); return; }
  if (f === 'toremote') { fClose(); return K.go('remote'); }
  // a new check of the router (its own job, quiet on the page); the lists are drawn again once op=vpn has it
  if (f === 'recheck') { b.setAttribute('aria-disabled', 'true'); b.textContent = 'Checking…'; F.sig = '';
    try { const r = await call('x', 'vpn_job', { verb: 'check' }); if (r && r.job) followJob(r.job, { verb: 'check' }); } catch (x) { if (F) { F.err = say(x, OWN) || "The router didn't answer."; fRender(); } }
    return; }
  if (f === 'copypub') return copyText(F.pub, 'Public key copied', $('vpnPub'));
  if (f === 'ownkey') { F.newkey = false; F.pub = ''; forgetKey(); parse(); fRender(); return $('vmPk')?.focus(); }
  if (f === 'newkey') {
    F.keying = true; fRender();
    try { const r = await call('x', 'vpn_keygen', {}); if (!F) return; if (r && r.public_key) { F.newkey = true; F.pub = r.public_key; F.m.pk = ''; F.err = ''; } }
    catch (x) { if (F) { if (x instanceof Failure && x.code === 'vpn_no_wg') F.nowg = true; else F.err = say(x, OWN) || "The router couldn't make a key."; } }
    if (!F) return; F.keying = false; parse(); fRender(); if (F.nowg) $('vmPk')?.focus(); return;
  }
  if (f === 'next' && adopting()) {
    const nm = ($('vpnName') ? $('vpnName').value : F.name).trim(), d4 = F.dns4t.trim();
    if (PM.vpnName(nm)) { F.err = nm ? OWN.name : 'Give it a name.'; fRender(); return $('vpnName') && $('vpnName').focus(); }
    if (d4 && !IP4.test(d4)) { F.err = 'Type the DNS server as an IPv4 address, like 10.8.0.1, or leave it empty.'; fRender(); return $('vpnDns4') && $('vpnDns4').focus(); }
    if (conns().length >= (D().vpn || {}).max) { F.err = OWN.vpn_full; return fRender(); }
    F.name = nm; F.err = ''; F.consent = {}; F.plan = null; go(2); return plan();
  }
  if (f === 'next') {
    F.tried = true; parse();
    const nm = ($('vpnName') ? $('vpnName').value : F.name).trim();
    if (!F.parsed || F.parsed.errors.length) { F.err = F.parsed ? '' : 'Paste the configuration, choose its file or scan its QR code.'; fRender(); return; }
    if (PM.vpnName(nm)) { F.err = nm ? OWN.name : 'Give it a name.'; fRender(); return $('vpnName').focus(); }
    if (F.mode === 'add' && conns().length >= (D().vpn || {}).max) { F.err = OWN.vpn_full; return fRender(); }
    F.name = nm; F.err = ''; F.consent = {}; F.plan = null; go(2); return plan();
  }
  if (f === 'back') return go(1);
  if (f === 'replan') { F.plan = null; fRender(); return plan(); }
  if (f === 'apply') return apply();
  if (f === 'again') { F.end = null; F.job = null; F.consent = {}; F.plan = null; go(2); return plan(); }
  if (f === 'pickafter') { const id = F.id; fClose(); return openFlow({ mode: 'pick', id }); }
  if (f === 'editafter') { const id = F.id; fClose(); return openFlow({ mode: 'edit', id }); }
  if (f === 'rmgo') {
    const un = !!($('vpnUn') && $('vpnUn').checked), c = connOf(F.id);
    if (shown()) return toast(OWN.busy, 'bad');
    try { const r = await call('x', 'vpn_job', { verb: 'remove', id: F.id, ...(un ? { uninstall: true } : {}) }); if (!F || !r || !r.job) return;
      F.name = c ? c.name : ''; F.out = outside(c); F.outExit = !!c && c.kind === 'exit'; F.job = r.job; go(3); followJob(r.job, { verb: 'remove', name: F.name, id: F.id, out: F.out }); }
    catch (x) { K.failed(x, "Couldn't remove it.", OWN); fClose(); }
    return;
  }
  if (f === 'pickgo') {
    const c = connOf(F.id), macs = [...F.pick]; if (!c || !macs.length) return;
    b.setAttribute('aria-disabled', 'true'); b.textContent = 'Adding…';
    // one request for all of them: one change on the router, applied at once
    const n = macs.length;
    try {
      const r = await call('x', 'vpn_device', { macs, via: c.id }), got = (r && r.devices) || {};
      for (const mac of macs) { const d = D().byMac[mac]; if (d) d.vpn = { down: null, dns: null, ...(got[mac] || { via: c.id }), state: c.state === 'up' ? 'on' : c.down === 'direct' ? 'direct' : 'blocked' }; }
      toast(`${plural(n, 'device')} ${n === 1 ? 'goes' : 'go'} through ${c.name} now`);
    } catch (x) { K.failed(x, n === 1 ? "Couldn't add it." : "Couldn't add them.", { ...OWN, vpn_full: OWN.devs_full }); }
    fClose(); K.refresh(); paint(true);
  }
});
dlg.addEventListener('input', e => {
  if (!F) return; const t = e.target;
  if (t.id === 'vpnConf') { F.text = t.value; F.err = ''; reread(); return; }
  if (t.id === 'vpnName') { F.name = t.value; F.named = true; return; }
  if (t.id === 'vpnDns4') { F.dns4t = t.value; return; }
  if (t.id === 'vpnQ') { F.q = t.value; fRender(); return; }
  const mk = { vmPk: 'pk', vmAddr: 'addr', vmDns: 'dns', vmEp: 'ep', vmPub: 'pub', vmPsk: 'psk' }[t.id];
  if (mk) { F.m[mk] = t.value.trim(); t.removeAttribute('aria-invalid'); parse(); if (F.tried) { const r = $('vpnRes'); if (r) r.outerHTML = resLine(); } }
});
dlg.addEventListener('change', e => {
  if (!F) return; const t = e.target;
  if (t.id === 'vpnDns') { F.dns = t.checked; return; }
  if (t.name === 'vsel') {
    F.sel = t.value; F.err = '';
    // the tunnel's device or the node's name as the connection's name, until one is typed
    if (!F.named) { const n = F.way === 'exit' ? (((V.st || {}).ts || {}).nodes || []).find(x => x.ip === t.value) : null; const nm = String(n ? n.name : t.value).replace(/'/g, '').slice(0, 32); if (!PM.vpnName(nm)) F.name = nm; }
    fRender(); return;
  }
  if (t.dataset.con) { F.consent[t.dataset.con] = t.checked;
    const a = $('vpnBody').querySelector('[data-f="apply"]'); if (a) a.toggleAttribute('aria-disabled', !planReady(F.plan)); return; }
  if (t.closest('.vpicks') && t.type === 'checkbox') { if (t.checked) F.pick.add(t.value); else F.pick.delete(t.value); fRender(); }
});
// an image pasted into the box is read as a QR code
dlg.addEventListener('paste', e => {
  if (!F || e.target.id !== 'vpnConf') return;
  const it = [...((e.clipboardData && e.clipboardData.items) || [])].find(x => x.kind === 'file' && /^image\//.test(x.type));
  if (!it) return; e.preventDefault(); const f = it.getAsFile(); if (f) qrFrom(f);
});

// Back (popstate): the dialog belongs to the page being left
const close = () => { if (F) fClose(); };
window.LK_VPN = { draw, close, add: () => openFlow({ mode: 'add' }) };
})();
