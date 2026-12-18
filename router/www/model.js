/* lookout model: the only code in the UI that reads the raw state document (api/x?op=state) and
   the one loader of the insights rollups (api/x?op=ins, shared by Insights and the map, with the
   older days from the cloud copy). Everything else (app.js, insights.js, map.js, wifi.js) reads
   what this builds, so a schema change is a change to this one file. The schema is docs/schema/state.v2.schema.json (plan
   section 5); LOOKOUT_MODEL.load(raw) returns the view model described below.

   Choices made where the plan leaves room (keep in step with the backend):
   - A schema 1 document (`v: 1`, what the router served before phase 3, and op=state&v=1) is
     upgraded to schema 2 first, so the static files can be deployed ahead of the collector.
     It has no `caps` and no `wan.isp`; the ISP is then shown as "your internet provider".
   - caps: a feature present in `caps` is available only when `ok === true`. A feature missing
     from `caps` altogether is inferred from the data (radios present, adblock object present,
     ...), so a backend that does not report every key yet does not hide working features.
   - Per-device site lists: on when any device carries `dns.domains` (the plan: absent when the
     switch is off). A `features.per_device_domains` boolean, if a backend adds one, wins.
     The Settings switch posts op=features {per_device_domains}; phase 7 replaces that call.
   - `sync`: plan 5.3 keeps the v1 shape ({on, queued, last_ok, err}), 5.2 and 17.7 show
     { sinks: [ {id, type, on, level, queued, last_ok, err, dropped} ] }. Both are read.
   - `link.type` other than wifi/wired is treated as "unknown". Wi-Fi fields are read only for
     wifi links. Bands are the strings "2.4", "5", "6"; numbers (v1) are converted.
   - Rates: `down_bps`/`up_bps` null (or `rate_src` null) means "no rate here" and is shown as
     a dash, never as 0.
   - The gateway address is the IPv4 address of the first `lan` segment that has one (else of the
     first segment with an address: an access point lists networks it only bridges).
   - Empty collections may arrive as {} from Lua; every collection is read through arr().

   View model (the names the views use):
     D.schema D.ts D.interval_s D.you {ip, mac}|null D.profile
     D.has(f) -> bool, D.why(f) -> sentence ('' when ok), D.cap(f) -> the raw caps entry or {}
     D.router {model soc firmware kernel hostname uptime_s cpu_pct load1 temp_c mem_total_bytes
               mem_avail_bytes conntrack{count,max} cpu_hist mem_hist storage[] self{} lan_ip}
     D.wan {ifname phys_ifname proto up since ip4 ip6 prefix6 peer isp down_bps up_bps
            today_rx_bytes today_tx_bytes spark_down_mbps[] latency_ms{cloudflare google isp}}
     D.isp (string or null) D.segments[] D.radios[] {id phy band channel freq_mhz width_mhz
            txpower_dbm noise_dbm standard wifi_tx_bps bss[] ssid}: this box's own radios
     D.apRadios[] the radios of the access points that share their devices: as D.radios, plus node (the access
            point's id) and busy_pct (the share of time its channel is busy)
     D.devices[] (online) and D.offline[]: {mac ip ip6 host name segment first_seen last_seen
            blocked offline me link('wifi'|'wired'|'unknown') band ssid channel radio sig noise
            tx_bps rx_bps retry inactive_ms connected_s standard port speed_mbps down_bps up_bps
            rate_src spark act sig_hist apps domains(null = site lists off) blocked_today flows
            using mdns{name model maker category services} device_type node age_s held roams[]}: node is the id of the access point a
            Wi-Fi device is on, or a wired one is behind (one that runs lookout lists its ports' devices; null: this box); age_s how old that access point's reading is; held: the last
            link of a device on an access point that stopped answering ("link unknown"); roams
            [[ts, from, to, band, dBm, dBm before]] its moves between access points in the last 24 h (from/to: 'self'
            or an id); roams_today: its moves today (the router's count); roam_sig { step, t, nodes[{ id, v[] }] } | null
            its signal on each (5-min buckets, decoded from the document's run-length lists, 0: none, t: the newest
            bucket's start). Any device with moves has them, Wi-Fi now or not, online or not. Offline only: left_at
            (when it left Wi-Fi, from an access point's live feed) and left_why ('left' | 'out_of_range') | null
     D.roaming { since, moves, nodes[{ id, moves_in, moves_out }], top[{ mac, moves, between[], similar }] } | null:
            today's moves while an access point shares its devices
     roamRuns(moves, gap, max) -> [{ ts, end, from, to, n, nodes[], band, sig, sig0, cut? }]  moves less than gap
            seconds apart (default 60) as one run, cut max seconds (600) after it began, the way the router logs them
     D.byMac D.retry_hist D.dns {source logging today{queries cached forwarded failed blocked} apps}
     D.adblock (null when there is none) {on managed count updated busy msg allow top blocked_today engine (hosts|adguard) lists link
               adguard (null, or the offer to switch: {can why download installed free})}
     D.feed D.history {h1 d1 w1 m1: {d u w c}, totals{<range>: {rx_bytes tx_bytes wifi_bytes span_s}}}
     D.days D.events[] {ts who kind text} (who: a MAC or 'router'; oldest first)
     D.sync {on queued last_ok err sinks[]} D.setup D.health[] D.sites
     D.ap (an access point) D.uplink {ifname counted ip4 gateway_ip4 gateway_mac latency_ms} | null; devices[].upstream
     D.ssh_guard (vendor extra; null on stock OpenWrt) {ok iface port listening checked firmware}
     D.lookouts[] {id name model mode url addr last_seen main quiet same_id twins[] confirmed confirmed_addr} | null (finding
            them is off): the other lookouts on this network (docs/schema.md "Other lookouts"), the
            main router first, the ones not answering last, the rest by name. twins: the other
            listed addresses that give the same id. confirmed: the owner confirmed this id at this
            address (only those go in the header menu)
     D.lookouts_more  how many more answered than the list holds (0: none)
     D.lookouts_unlisted[]  the latest of those (at most 8), entries as in D.lookouts (no twins, never main)
     D.lookouts_missing[]   confirmed boxes not in the list (at most 32): {id name mode url addr last_seen confirmed: true, missing: true};
            name is "Unnamed lookout" and mode null when the router kept none
     D.nodes[] {id kind('router'|'ap') name model mac ip self source via state why last_ok latency_ms ap_id last_poll uptime_s load1
            mem_total_bytes mem_avail_bytes firmware stations radios ports flash_total_kb flash_avail_kb target rootfs_type
            os_version live parent}: state 'ok'|'down'|'unknown', and for an access point that shares its devices (apShares: via 'ubus' or
            'lookout') also 'stale'|'auth'|'unsupported'|'https_only'|'moved'|'invalid'|'setup', and 'old' / 'newer' (via
            lookout: its lookout needs an update / this router's does). via: 'ping'|'ubus'|'lookout' (null for this box).
            A named access point that is also a confirmed other lookout is one node with that lookout's id and source and
            the access point's ap_id: its devices name the ap_id (d.node), so D.nodeById holds it under both.
            ports (via lookout): its wired ports [{name up speed_mbps uplink n macs[]}]; parent {node port} | null: plugged
            into that access point's port (node: its ap_id); flash_* (KB) .. os_version: its last
            known specs from the device list sign-in (apCanHost);
     D.feeding {paired router last} | null   this access point shares its devices with its main router (op=feed_pair);
            live (via ubus): its join/leave feed, 'on' | 'off' | 'needs_permission' (set up before the feed) | null;
            D.nodeById (by id, and by ap_id too)
            the boxes of this network (docs/schema.md "Access points and other boxes"), this one first; [] when
            the router sends none. D.aps: the access points among the others (kind ap), the ones the owner named
            (ap_id) and the confirmed lookouts working as one
     apCheck(name, addr) -> '' | 'name' | 'addr'   the Access points page's Add, before it is sent
     apState(n) -> { k: 'ok'|'slow'|'drop'|'off', t }  Answering / Not answering / Not checked yet, or what its shared device list says
     apFeed(n) -> { k, t, live } | null               one sentence about an access point's shared device list (null: it shares none);
                                                      live: one more about its join/leave feed when it needs the owner, else null
     apShares(n) -> bool                             it shares its devices (via 'ubus' or 'lookout')
     nodeKey(n) -> id                                the id its devices and radios name (ap_id when it has one)
     apCanHost(n) -> { ok: true|false|null, why, code?, warn? } whether lookout can be installed on it, from its last known specs
                                                     (the router's aps.can_host, word for word); null: not known, the command
                                                     checks; code 'memory': low free memory, a warning only (warn: that sentence)
     feederLine(main, port) -> { t, href? }          the one line lookout shows on an access point paired as a feeder
     feedingLine(feeding) -> string | null           the one line on a paired access point's own dashboard
     apPick(devs, taken, pre) -> { list, value }     Add access point: the devices offered, and the one preselected
     apFix(nodes) -> 'aps' | 'sPeers'                where the banner's Fix for ap_down opens (the Access points page)
     The Access points page (aps.js): apNeed(n, o) -> { st, k, row, full, fix, act, watch } | null   what a box needs, in
       one sentence and one action; apOrder(rows) the list's order; apBad(row); apSpan(band, ch, width) -> [lo, hi];
       apClash(boxes) -> { pairs, flag } the radios that share the air; apChanFix(pair, boxes) its sentence;
       apChanFixes(pairs, boxes, band) one sentence per group of boxes that clash on a band;
       apLooks(device) -> sentence | null  a device whose name says it is a router or an access point
     peerHome(host) -> bool  host is a home network's IPv4 address (the page's own, for its links)
     peerText(s) -> bool     s may be shown as a lookout's name (the sign-in box: this box's own hello)
     peerKeep(now, was), peerAction(p, confirmed), peerToast(p, o)   Settings › Other lookouts (below)

   Insights: LOOKOUT_MODEL.ins (needs call.js)
     ins.load({ map, maxAge }) -> Promise; then ins.data (the op=ins reply, or null), ins.err ('' |
       'none' before the first rollup | a sentence), ins.at. map: true asks with map=1 (the router
       measures server locations only while the map is open) and always fetches; otherwise a reply
       younger than maxAge ms is reused, whichever page fetched it.
     ins.hello() -> Promise<summary | false>   is there long history (USB, the router's database
       destination first, else the hosted Worker at /lt/)?
     ins.days(n) -> Promise<{ days, out }>    older summaries for the last n days
     ins.merge(local, cloud)                  router days win (fresher); outages joined
     ins.range(view, n)                       only days and outages in the selected period */
(() => {
const arr = x => Array.isArray(x) ? x : [];
const obj = x => x && typeof x === 'object' && !Array.isArray(x) ? x : {};
const num = v => typeof v === 'number' && isFinite(v) ? v : null;
const str = v => typeof v === 'string' && v !== '' ? v : null;
const nums = a => arr(a).filter(v => typeof v === 'number' && isFinite(v));
const band = b => { const s = b == null ? '' : String(b); return s === '5' || s === '6' || s === '2.4' ? s : null; };
function fastLinks(devices) {
  let total = 0, fast = 0;
  for (const d of devices) {
    const b = band(d.band);
    if (!b || !(d.tx_bps > 0)) continue;
    total++;
    if (d.tx_bps >= (b === '2.4' ? 24e6 : 100e6)) fast++;
  }
  return { fast, total };
}
function goodSignals(devices) {
  let total = 0, good = 0;
  for (const d of devices) {
    if (!d.sig) continue;
    total++;
    if (d.sig > -70) good++;
  }
  return { good, total };
}
function wifiSummary(devices, box) {
  const n = devices.length;
  if (!n) return { kind: 'none', text: 'Scored once a device is on Wi-Fi.' };
  const { good, total } = goodSignals(devices);
  if (!total) return { kind: 'off', text: 'No signal readings yet.' };
  const weak = total - good;
  if (weak) return { kind: 'slow', text: `${weak} ${weak > 1 ? 'devices have' : 'device has'} a weak signal (−70 dBm or weaker)${devices.some(d => d.node) ? '' : `, far from the ${box}`}.` };
  const miss = n - total;
  if (miss) return { kind: 'ok', text: `Every device with a reading has a good signal. ${miss} ${miss > 1 ? 'have' : 'has'} no reading yet.` };
  return { kind: 'ok', text: 'Every device has a good signal.' };
}
const mac = m => typeof m === 'string' ? m.toLowerCase() : '';
/* The other lookouts on this network. Each one described itself to the router, which checked
   every field; they are checked again here, because the page puts them in links and text:
   a name is plain text a person can read and tell from another's (peerText: the rules and
   tables of text_ok in lib/lookout/peers.lua, the same on both sides), and a link is
   http://<private IPv4>:<port>/<path>, each number in its one spelling, written out again from
   the parts. An entry that fails is left out. Entries with one id are all kept (one may be a
   device repeating another's id): same_id, and twins names the other addresses. confirmed_addr:
   the address this id is confirmed at, when that is another one (a private IPv4 in its one
   spelling, else null). */
// pairs of code points (first, last): HIDDEN cannot be seen or reorders the line; BLANK is drawn
// as a space or as nothing; MARK combines with the one before (at most 2 in a row); SYMBOL is
// punctuation or a symbol, not a letter or digit (a name needs one of those)
const HIDDEN = [0x00, 0x1f, 0x7f, 0x9f, 0xad, 0xad, 0x061c, 0x061c, 0x180e, 0x180e, 0x200b, 0x200f, 0x2028, 0x202e, 0x2060, 0x206f, 0xfeff, 0xfeff];
const BLANK = [0xa0, 0xa0, 0x115f, 0x1160, 0x2000, 0x200a, 0x202f, 0x202f, 0x205f, 0x205f, 0x2800, 0x2800, 0x3000, 0x3000, 0x3164, 0x3164, 0xffa0, 0xffa0, 0xe0000, 0xe007f];
const MARK = [0x0300, 0x036f, 0x0483, 0x0489, 0x0591, 0x05bd, 0x0610, 0x061a, 0x064b, 0x065f, 0x0e31, 0x0e31, 0x0e34, 0x0e3a, 0x0e47, 0x0e4e, 0x1ab0, 0x1aff, 0x1dc0, 0x1dff, 0x20d0, 0x20ff, 0xfe20, 0xfe2f];
const SYMBOL = [0x80, 0xbf, 0xd7, 0xd7, 0xf7, 0xf7, 0x2000, 0x2bff, 0x2e00, 0x2e7f, 0x3000, 0x303f, 0xe000, 0xf8ff, 0xfe00, 0xfe1f, 0xfe30, 0xfe6f, 0xfff0, 0xffff, 0x1f000, 0x1faff];
const within = (cp, r) => { for (let i = 0; i < r.length; i += 2) if (cp >= r[i] && cp <= r[i + 1]) return true; return false; };
function peerText(s) {
  if (typeof s !== 'string' || !s || s[0] === ' ' || s[s.length - 1] === ' ' || /[<>"`\\]/.test(s)) return false;
  let bytes = 0, run = 0, seen = false;
  for (const ch of s) {
    const cp = ch.codePointAt(0);
    bytes += cp < 0x80 ? 1 : cp < 0x800 ? 2 : cp < 0x10000 ? 3 : 4;
    if ((cp >= 0xd800 && cp <= 0xdfff) || within(cp, HIDDEN) || within(cp, BLANK)) return false;   // a lone surrogate is broken text
    const mark = within(cp, MARK);
    run = mark ? run + 1 : 0;
    if (run > 2) return false;
    if (!seen) seen = (cp >= 48 && cp <= 57) || (cp >= 65 && cp <= 90) || (cp >= 97 && cp <= 122) || (cp >= 0xc0 && !mark && !within(cp, SYMBOL));
  }
  return seen && bytes <= 64;   // 64 bytes of UTF-8, as the router counts
}
const OCT = '(0|[1-9]\\d{0,2})';
const IPV4 = [OCT, OCT, OCT, OCT].join('\\.');
const PEER_IP = new RegExp(`^${IPV4}$`);
const PEER_URL = new RegExp(`^http://${IPV4}:([1-9]\\d{0,4})(/[A-Za-z0-9._~/-]{0,63})$`);
const PEER_QUIET = 600, PEER_MAX = 16;
const homeIP = (a, b) => a === 10 || (a === 172 && b >= 16 && b < 32) || (a === 192 && b === 168);
function peerHome(host) {
  const m = typeof host === 'string' && PEER_IP.exec(host);
  if (!m) return false;
  const o = m.slice(1, 5).map(Number);
  return o.every(x => x <= 255) && homeIP(o[0], o[1]);
}
function lookouts(list, ts, max = PEER_MAX, main = true) {
  const out = [], addrs = new Set();
  for (const p of arr(list)) {
    if (out.length >= max) break;
    if (!p || typeof p !== 'object') continue;
    const id = str(p.id), name = str(p.name), m = PEER_URL.exec(str(p.url) || '');
    if (!id || !/^[0-9a-f]{16,32}$/.test(id) || !peerText(name) || !m) continue;
    const [a, b, c, d] = m.slice(1, 5).map(Number), port = +m[5], path = m[6];
    if (a > 255 || b > 255 || c > 255 || d > 255 || port > 65535 || path.includes('//') || path.includes('..')) continue;
    if (!homeIP(a, b)) continue;   // a home network address
    if (p.mode !== 'router' && p.mode !== 'ap') continue;
    const addr = `${a}.${b}.${c}.${d}`;
    if (addrs.has(addr)) continue;   // one entry an address
    addrs.add(addr);
    const last = num(p.last_seen), was = typeof p.confirmed_addr === 'string' && peerHome(p.confirmed_addr) && p.confirmed_addr !== addr ? p.confirmed_addr : null;
    out.push({ id, name, model: peerText(p.model) ? p.model : null, mode: p.mode, url: `http://${addr}:${port}${path}`, addr, last_seen: last,
      main: main && p.found === 'gateway', quiet: last == null || (num(ts) || 0) - last > PEER_QUIET, same_id: false, twins: [], confirmed: p.confirmed === true,
      confirmed_addr: p.confirmed === true ? null : was });
  }
  if (main) for (const p of out) { p.twins = out.filter(q => q !== p && q.id === p.id).map(q => q.addr); p.same_id = p.twins.length > 0; }
  const cmp = new Intl.Collator(undefined, { numeric: true, sensitivity: 'base' }).compare;
  return main ? out.sort((x, y) => (y.main - x.main) || (x.quiet - y.quiet) || cmp(x.name, y.name) || cmp(x.addr, y.addr)) : out;
}

// confirmed boxes no longer found: checked as the list is; the router may have kept no name or mode for one
function missingOf(list, ts) {
  const mode = new Map(), l = arr(list).map(p => {
    if (!p || typeof p !== 'object') return p;
    mode.set(str(p.id), p.mode === 'router' || p.mode === 'ap' ? p.mode : null);
    return Object.assign({}, p, { name: peerText(p.name) ? p.name : 'Unnamed lookout', mode: 'ap', confirmed: true });
  });
  return lookouts(l, ts, 32, false).map(p => Object.assign(p, { mode: mode.get(p.id), quiet: true, missing: true }));
}

/* The boxes of this network (nodes[]): this one first, then the other lookouts the owner confirmed and the access
   points the owner named. An entry is kept only when its id, kind, source and state are known words, its name is
   readable text (peerText) and its address is an IPv4 address in its one spelling; at most 25. */
const NODE_ID = /^(self|[0-9a-f]{8}|[0-9a-f]{16,32})$/, MAC = /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/, AP_ID = /^[0-9a-f]{8}$/;
const NODE_STATES = ['ok', 'down', 'stale', 'auth', 'unsupported', 'https_only', 'moved', 'invalid', 'setup', 'old', 'newer', 'wrong_key', 'no_ssh'];
// (via says how its devices are read; source alone misses one that is also a confirmed other lookout)
const apShares = n => !!n && (n.via === 'ubus' || n.via === 'lookout' || n.source === 'ubus' || n.source === 'feed');
const viaLk = n => !!n && (n.via === 'lookout' || n.source === 'feed');
const nodeKey = n => (n && (n.ap_id || n.id)) || null;
// a wired port of an access point that runs lookout (nodes[].ports): checked, or null
const portOf = p => p && typeof p === 'object' && str(p.name) && peerText(p.name) && p.name.length <= 15 ? { name: p.name, up: p.up === true,
  speed_mbps: Number.isInteger(p.speed_mbps) && p.speed_mbps > 0 ? p.speed_mbps : null, uplink: p.uplink === true, n: cnt(p.n) ?? 0,
  macs: arr(p.macs).filter(m => typeof m === 'string' && MAC.test(m)).slice(0, 64) } : null;
const cnt = v => Number.isInteger(v) && v >= 0 ? v : null;
function nodesOf(list) {
  const out = [], ids = new Set();
  for (const x of arr(list)) {
    if (out.length >= 25) break;
    if (!x || typeof x !== 'object') continue;
    const id = str(x.id), name = str(x.name), ip = str(x.ip4), m = str(x.mac) && mac(x.mac);
    if (!id || !NODE_ID.test(id) || ids.has(id) || !['router', 'ap'].includes(x.kind) || !peerText(name)) continue;
    if (!['self', 'lookout', 'ubus', 'manual', 'feed'].includes(x.source) || (ip && !peerHome(ip))) continue;
    ids.add(id);
    out.push({ id, kind: x.kind, name, model: str(x.model) && peerText(x.model) ? x.model : null, mac: m && MAC.test(m) ? m : null, ip, self: x.self === true,
      // (the states past ok and down are a shared device list's: via ubus or lookout; old and newer only from lookout's)
      source: x.source, via: ['ping', 'ubus', 'lookout'].includes(x.via) ? x.via : null,
      state: NODE_STATES.includes(x.state) && (apShares(x) || ['ok', 'down'].includes(x.state)) && (!['old', 'newer'].includes(x.state) || viaLk(x)) ? x.state : 'unknown',
      why: ['no_answer', 'no_address'].includes(x.why) || (apShares(x) && ['helper', 'not_asked'].includes(x.why)) ? x.why : null,
      last_ok: num(x.last_ok), latency_ms: num(x.latency_ms) != null && x.latency_ms >= 0 ? x.latency_ms : null,
      ap_id: AP_ID.test(str(x.ap_id) || '') ? x.ap_id : null,
      last_poll: num(x.last_poll), uptime_s: num(x.uptime_s), load1: num(x.load1), mem_total_bytes: num(x.mem_total_bytes), mem_avail_bytes: num(x.mem_avail_bytes),
      firmware: str(x.firmware) && peerText(x.firmware) ? x.firmware : null, stations: cnt(x.stations), radios: cnt(x.radios), checked: num(x.checked),
      ports: apShares(x) ? arr(x.ports).slice(0, 16).map(portOf).filter(Boolean) : [],
      // how its list travels: ssh (private, its key checked) or http (readable on the network); this router: ssh says it can
      transport: apShares(x) && ['ssh', 'http'].includes(x.transport) ? x.transport : null, ssh: x.self === true && x.ssh === true,
      // plugged into another access point: that one's ap_id and port (nodes.chain)
      parent: obj(x.parent).node && AP_ID.test(str(x.parent.node) || '') && str(x.parent.port) && peerText(x.parent.port) && x.parent.port.length <= 15
        ? { node: x.parent.node, port: x.parent.port } : null,
      // its other MACs this router saw (a port, a radio): folded into it, not listed as devices
      macs: arr(x.macs).filter(m => typeof m === 'string' && MAC.test(mac(m))).map(mac).slice(0, 16),
      flash_total_kb: cnt(x.flash_total_kb), flash_avail_kb: cnt(x.flash_avail_kb),
      target: str(x.target) && /^[\w-]+\/[\w-]+$/.test(x.target) && x.target.length <= 64 ? x.target : null,
      rootfs_type: str(x.rootfs_type) && /^\w{1,16}$/.test(x.rootfs_type) ? x.rootfs_type : null,
      os_version: str(x.os_version) && /^[\w.-]{1,32}$/.test(x.os_version) ? x.os_version : null,
      // (the join/leave feed follows hostapd: an access point read over its device list sign-in only)
      live: apShares(x) && !viaLk(x) && ['on', 'off', 'needs_permission'].includes(x.live) ? x.live : null });
  }
  // a parent must be another access point on the list, and following parents must end (no ring)
  const byKey = {}; out.forEach(n => { if (n.ap_id) byKey[n.ap_id] = n; });
  out.forEach(n => { if (n.parent && (!byKey[n.parent.node] || byKey[n.parent.node] === n)) n.parent = null; });
  out.forEach(n => { const seen = new Set([n]); let p = n.parent && byKey[n.parent.node];
    while (p) { if (seen.has(p)) { n.parent = null; break; } seen.add(p); p = p.parent && byKey[p.parent.node]; } });
  // (whether this router can make a box's link private: its own entry says)
  const me = out.find(n => n.self), can = !!(me && me.ssh);
  out.forEach(n => { n.can_ssh = can; });
  return out;
}
// the Access points page's Add: the router's own checks, so a wrong name or address is caught as it is typed
// (actions.lua K.ap_name: peers.text_ok in 48 bytes, no quote; nodes.lua lan_ok: a home network address)
function apCheck(name, addr) {
  const n = String(name ?? '').trim();
  let bytes = 0; for (const ch of n) { const cp = ch.codePointAt(0); bytes += cp < 0x80 ? 1 : cp < 0x800 ? 2 : cp < 0x10000 ? 3 : 4; }
  if (!peerText(n) || n.includes("'") || bytes > 48) return 'name';
  if (addr != null && !peerHome(String(addr).trim())) return 'addr';
  return '';
}
// Add access point: the devices to offer (not this one you are using, not one already on the list, not a blocked one:
// it would leave the device list and its Unblock with it), online first, by name; the one to preselect: pre.mac only
// when it is offered, else none
function apPick(devs, taken, pre = {}) {
  const t = new Set(arr(taken)), list = arr(devs).filter(d => d && d.mac && !d.me && !d.blocked && !t.has(d.mac))
    .sort((a, b) => (!!a.offline - !!b.offline) || String(a._c?.label || '').localeCompare(String(b._c?.label || '')));
  return { list, value: pre.mac && list.some(d => d.mac === pre.mac) ? pre.mac : '' };
}
// the banner's Fix for ap_down: Settings › Other lookouts when only router-mode lookouts are down
// (they are not on the Access points list), else the Access points page
const apFix = nodes => { const d = arr(nodes).filter(n => n && !n.self && n.state === 'down');
  return d.length && d.every(n => n.kind === 'router' && !n.ap_id) ? 'sPeers' : 'aps'; };
const AP_ST = { ok: ['ok', 'Answering'], down: ['drop', 'Not answering'], stale: ['slow', 'Device list out of date'], auth: ['slow', 'Sign-in refused'],
  unsupported: ['slow', "Can't share its devices"], https_only: ['slow', 'Answers over HTTPS only'], moved: ['slow', 'Another device at its address'],
  invalid: ['slow', 'Answer not readable'], setup: ['off', 'Setup command not run yet'], old: ['slow', 'Update lookout on it'],
  newer: ['slow', 'Update lookout on this router'], wrong_key: ['slow', 'Answered with another key'], no_ssh: ['slow', 'Can’t connect privately'] };
const apState = n => { const s = AP_ST[n.state]; return s ? { k: s[0], t: s[1] } : { k: 'off', t: 'Not checked yet' }; };
/* The Access points page: what an access point's shared device list says, in one
   sentence (also the result of Check). n.ts: the time of the state it came with. null: it shares none. lookout installed
   on it (via lookout) has its own words for setup, auth, unsupported and the two version states; a sentence that ends a
   way names the other one. */
const LIVE_ASK = 'Connect again to see joins and leaves as they happen.';
// (a box set up before the private link: what it sends can be read by others on the network. Asked only when this router
// can make the link private: n.can_ssh, from this router's own entry)
const PRIVATE_ASK = 'Other devices on your network can read what it sends. Connect again to make the link private.';
function apFeed(n) {
  if (!apShares(n)) return null;
  if (n.state === 'ok' && n.transport === 'http' && n.can_ssh) { const f = apFeed0(n); return { ...f, t: `${f.t}. ${PRIVATE_ASK}`, live: PRIVATE_ASK, private: true }; }
  // (an access point set up before the live feed: its sign-in lacks the permission; polling works, so this is no error)
  if (n.state === 'ok' && n.live === 'needs_permission' && !viaLk(n)) { const f = apFeed0(n); return { ...f, t: `${f.t}. ${LIVE_ASK}`, live: LIVE_ASK }; }
  return { ...apFeed0(n), live: null };
}
function apFeed0(n) {
  const lk = viaLk(n);
  const many = (v, w) => v === 1 ? `1 ${w}` : `${v} ${w}s`, m = n.last_ok && n.ts ? Math.max(1, Math.round((n.ts - n.last_ok) / 60)) : null;
  switch (n.state) {
    case 'ok': return { k: 'ok', t: ['Connected', n.stations != null ? many(n.stations, 'device') : '', n.radios ? many(n.radios, 'radio') : ''].filter(Boolean).join(' · ') };
    case 'setup': return { k: 'off', t: 'lookout can’t read its devices yet. Run the setup command on it, then check again.' };
    case 'auth': return lk ? { k: 'slow', t: 'It turned down the pairing code, so it was set up again or paired with another router. Connect again: run the new command on it.' }
      : { k: 'slow', t: 'It refused lookout’s sign-in, which often happens after a firmware upgrade. Run the setup command on it again.' };
    case 'old': return { k: 'slow', t: 'Its lookout is too old to share its devices. Run the command on it again: it updates lookout there. Or read its device list instead.' };
    case 'newer': return { k: 'slow', t: 'Its lookout is newer than this router’s. Update lookout on this router, then check again.' };
    case 'unsupported': return { k: 'slow', t: lk ? 'lookout isn’t running on it. Run the command on it, then check again. If it can’t be installed there, read its device list instead.' : 'It doesn’t offer its list of devices: its web admin page is off, or it doesn’t run OpenWrt.' };
    case 'https_only': return { k: 'slow', t: 'It answers over HTTPS only, which lookout cannot read yet.' };
    case 'moved': return { k: 'slow', t: 'Another device answers at its address now. Check that the address is right, then check again.' };
    case 'wrong_key': return { k: 'slow', t: 'It answered with a different key than the one it proved when it was set up, so lookout stopped reading it. If you reset or replaced it, connect again. If not, another device may be answering in its place.' };
    case 'no_ssh': return { k: 'slow', t: 'This router can’t open a private link to it any more. Connect again to read it over the web sign-in instead.' };
    case 'invalid': return { k: 'slow', t: lk ? 'It answered with something lookout can’t read. Run the command on it again to update lookout there.' : 'It answered with something lookout can’t read. It needs OpenWrt 21.02 or newer.' };
    case 'stale': return n.why === 'helper' ? { k: 'slow', t: 'lookout couldn’t ask it this time. Its last list is kept.' } : n.why === 'not_asked' ? { k: 'slow', t: 'Not asked for a while: it has no address, or lookout asks only while this page is open. Its last list is kept.' } : { k: 'slow', t: m ? `Its device list is ${m} min old. lookout keeps asking.` : 'Its device list is out of date. lookout keeps asking.' };
    case 'down': return { k: 'drop', t: 'Not answering. Its devices show as offline until it is back.' };
    default: return { k: 'off', t: 'Waiting for its first answer.' };
  }
}
/* Whether lookout can be installed on an access point: the router's aps.can_host, the same numbers and words. From the
   specs its device list sign-in read last (flash_avail_kb: its free writable storage, KB). */
const HOST_FLASH_KB = 2048, HOST_MEM = 16 * 1048576;
const sizeKb = kb => kb < 1024 ? `${Math.floor(kb)} KB` : kb / 1024 < 10 ? `${(kb / 1024).toFixed(1).replace(/\.0$/, '')} MB` : `${Math.round(kb / 1024)} MB`;
function apCanHost(n) {
  const fav = n ? n.flash_avail_kb : null, mem = n ? n.mem_avail_bytes : null, osv = n ? n.os_version : null;
  const unknown = { ok: null, why: 'Its free storage is not known yet. The command checks it before it installs anything.' };
  if (fav == null && mem == null && osv == null) return unknown;
  if (fav != null && fav < HOST_FLASH_KB) return { ok: false, code: 'storage', why: `Not enough room for lookout: it needs about 2 MB of free storage and this one has ${sizeKb(fav)}.` };
  const low = mem != null && mem < HOST_MEM ? ` Its free memory was low when last read (${sizeKb(Math.floor(mem / 1024))}; lookout needs about 16 MB), so it may run slowly there.` : '';
  const v = /^(\d+)\.(\d+)/.exec(osv || '');
  if (v && (+v[1] < 24 || (+v[1] === 24 && +v[2] < 10))) return { ok: false, code: 'os', why: `lookout installs itself on OpenWrt 24.10 or newer; this one runs ${osv}.` };
  // (warn: the memory sentence alone, for a page that words the rest itself)
  if (fav == null) return { ok: null, ...(low ? { code: 'memory', warn: low.trim() } : {}), why: unknown.why + low };
  return { ok: true, ...(low ? { code: 'memory', warn: low.trim() } : {}), why: `Has room for lookout (${sizeKb(fav)} free).${low}` };
}
/* lookout in the feeder role on an access point (no dashboard there): the one line, with a link to the main router's
   dashboard when the access point knows where it is (its own route; the port the main router named). */
const feederLine = (main, port) => { const a = typeof main === 'string' && peerHome(main) ? main : null, p = Number.isInteger(port) && port > 0 && port < 65536 ? port : 8080;
  return a ? { t: "This access point shares its devices with your main router. They show on its dashboard at", href: `http://${a}${p === 80 ? '' : ':' + p}/`, a: `${a}${p === 80 ? '' : ':' + p}` }
    : { t: "This access point shares its devices with your main router. They show on your main router's lookout dashboard." }; };
/* an access point with its own dashboard that also shares its devices (D.feeding): one line */
const feedingLine = f => !f || !f.paired ? null : f.router ? `This access point's devices also show on your main router (${f.router}).` : "This access point's devices also show on your main router once it reads them.";

/* ---------- the Access points page (aps.js) ---------- */
/* What a box needs, as one sentence and one action: row (the list's few words), full (its page's strip), fix (the
   Connection card's line), act [label, kind] (kind: check, again, install, update, addr, switch). null: nothing, a
   healthy box that shares its devices. watch: true for one lookout only pings (a choice, not a problem: a quiet
   strip, not counted as needing attention). o: { clk(ts) -> '12:48', dur(s) -> '1 h 20 min', went -> sentence of
   where its devices went ('' when none), name } */
function apNeed(n, o = {}) {
  if (!n || n.self) return null;
  const lk = viaLk(n), f = apFeed(n), nm = o.name || n.name, since = n.last_ok && o.clk ? o.clk(n.last_ok) : '';
  const ago = n.last_ok && n.ts ? Math.max(0, n.ts - n.last_ok) : null;
  const R = (st, k, row, full, fix, act) => ({ st, k, row, full, fix, act, watch: false });
  switch (n.state) {
    case 'ok': return apShares(n) ? null : { st: 'watch', k: 'off', watch: true, row: 'Only checks that it is on', act: ['Show its devices', 'switch'],
      full: `lookout only checks that ${nm} is on.`,
      fix: 'lookout checks every minute that it answers.' };
    case 'down': return R('down', 'drop', since ? `Not answering since ${since}` : 'Not answering',
      (since ? `Not answering since ${since}${ago != null && o.dur ? ` (${o.dur(ago)})` : ''}.` : n.why === 'no_address' ? 'lookout can’t find its address on your network.' : 'Not answering.') + (o.went ? ' ' + o.went : ''),
      'If it has power, check its link to this router.', ['Check now', 'check']);
    case 'setup': return R('setup', 'off', 'Not connected yet', lk ? 'lookout isn’t running on it yet. Run the command on it, and this moves on by itself.'
      : 'lookout can’t read its devices yet. Run the setup command on it, and this moves on by itself.', 'Until then lookout only checks that it is on.', ['Finish connecting', 'again']);
    case 'auth': return R('auth', 'slow', lk ? 'Pairing refused' : 'Sign-in refused', f.t,
      lk ? 'Each pairing is between one access point and one router. The command pairs them again.' : 'A firmware upgrade removes lookout’s sign-in. The command puts it back.', ['Connect again', 'again']);
    case 'stale': { const old = n.last_poll && n.ts ? Math.max(60, n.ts - n.last_poll) : null;   // (its list's age: the last read, not the last ping)
      return R('stale', 'slow', n.why === 'helper' || n.why === 'not_asked' ? 'Last device list kept' : old != null ? `Device list ${Math.round(old / 60)} min old` : 'Device list out of date',
      n.why ? f.t : old != null ? `It answers, but its device list is ${Math.round(old / 60)} min old. lookout keeps asking.` : f.t,
      'Usually it is busy. If this lasts, restart it.', ['Check now', 'check']); }
    case 'https_only': return R('https_only', 'slow', 'Its admin page is HTTPS only', 'It answers over HTTPS only, which lookout cannot read yet. With lookout installed on it, that doesn’t matter.',
      'lookout installed on it reports its devices to this router directly. It needs about 2 MB of free storage there.', ['Install lookout instead', 'install']);
    case 'moved': return R('moved', 'slow', 'Another device at its address', `Another device answers at ${n.ip || 'its address'} now. Check that the address is right.`,
      'Access points that get their address from this router can move. Give it a fixed address to stop this.', ['Change address', 'addr']);
    case 'wrong_key': return R('wrong_key', 'slow', 'Answered with another key', f.t,
      'Each box proves who it is with a key of its own. A reset or a new box has a new key; the command checks it again.', ['Connect again', 'again']);
    case 'no_ssh': return R('no_ssh', 'slow', 'Can’t connect privately', f.t, 'The private link needs this router’s SSH client.', ['Connect again', 'again']);
    case 'old': return R('old', 'slow', 'lookout on it is too old', 'lookout on it is too old to pair with this router. Update lookout on it.', 'The update command keeps its settings.', ['Update it', 'update']);
    case 'newer': return R('newer', 'slow', 'lookout on it is newer', f.t, 'An access point’s lookout pairs with a router running the same release or a newer one.', null);
    case 'unsupported': return lk ? R('unsupported', 'slow', 'lookout not running on it', f.t, 'The command starts lookout on it again.', ['Connect again', 'again'])
      : R('unsupported', 'slow', 'Doesn’t share its devices', f.t, 'Its web admin page lets lookout read the device list. A box that doesn’t run OpenWrt can still be watched.', ['Change connection', 'switch']);
    case 'invalid': return R('invalid', 'slow', 'Answer not readable', f.t, lk ? 'The update command keeps its settings.' : 'Boxes on older firmware can still be watched.', lk ? ['Update it', 'update'] : ['Change connection', 'switch']);
    default: return R('waiting', 'off', 'Waiting for its first answer', `Waiting for ${nm}’s first answer.`, 'lookout asks every few seconds while this page is open.', ['Check now', 'check']);
  }
}
// the list's order: this router, then the ones that need something (not answering first, in the order the states are
// listed above), then the rest by name. rows: [{ id, self, name, need }] (need: apNeed's, or null)
const NEED_ORDER = ['down', 'setup', 'wrong_key', 'auth', 'stale', 'https_only', 'moved', 'no_ssh', 'old', 'newer', 'unsupported', 'invalid', 'waiting'];
const apBad = r => !!(r.need && !r.need.watch);
const apOrder = rows => { const l = arr(rows), by = (a, b) => String(a.name).localeCompare(String(b.name));
  return [...l.filter(r => r.self), ...l.filter(r => !r.self && apBad(r)).sort((a, b) => NEED_ORDER.indexOf(a.need.st) - NEED_ORDER.indexOf(b.need.st) || by(a, b)),
    ...l.filter(r => !r.self && !apBad(r)).sort(by)]; };
/* Channels: who shares the air. A radio's span in channel numbers: 20 MHz is its own channel; wider ones take the
   block their primary channel sits in (5 GHz: 36-64 and 100-144 in blocks from 36, 149-177 from 149; 6 GHz from 1). On
   2.4 GHz a 20 MHz channel reaches 2 channels either side (so 1, 6 and 11 stay apart), a 40 MHz one 6. */
function apSpan(band, ch, w) {
  ch = Number(ch); w = Number(w) || 20;
  if (!Number.isInteger(ch) || ch <= 0) return null;
  if (band === '2.4') { const r = w >= 40 ? 6 : 2; return [ch - r, ch + r]; }
  const n = Math.max(1, Math.round(w / 20)), base = band === '6' ? 1 : ch >= 149 ? 149 : 36, s = base + Math.floor((ch - base) / (4 * n)) * 4 * n;
  return n === 1 ? [ch, ch] : [s, s + 4 * (n - 1)];
}
/* boxes: [{ id, name, radios: [{ band, channel, width_mhz }] }], live ones only (a box not answering is not on the air).
   -> { pairs: [{ band, a, b, ra, rb, same }], flag: { id: { band: true } } }. On 5 and 6 GHz two radios clash when their
   spans overlap. On 2.4 GHz two on different channels that overlap always clash; two on the same channel only while one
   of 1, 6 and 11 is still free (with more boxes than that, sharing a channel can't be helped). */
function apClash(boxes) {
  const live = arr(boxes).filter(b => b && b.id && arr(b.radios).length), pairs = [], flag = {};
  const used24 = new Set(); live.forEach(b => arr(b.radios).forEach(r => { if (r.band === '2.4') used24.add(Number(r.channel)); }));
  const free24 = [1, 6, 11].some(c => ![...used24].some(u => Math.abs(u - c) < 5));
  for (let i = 0; i < live.length; i++) for (let j = i + 1; j < live.length; j++) for (const ra of arr(live[i].radios)) for (const rb of arr(live[j].radios)) {
    if (ra.band !== rb.band) continue;
    const sa = apSpan(ra.band, ra.channel, ra.width_mhz), sb = apSpan(rb.band, rb.channel, rb.width_mhz);
    if (!sa || !sb || sa[0] > sb[1] || sb[0] > sa[1]) continue;
    const same = Number(ra.channel) === Number(rb.channel);
    if (same && ra.mesh && rb.mesh) continue;
    if (ra.band === '2.4' && same && !free24) continue;
    if (ra.band === '2.4' && !same && Math.abs(ra.channel - rb.channel) >= 5 && (ra.width_mhz || 20) < 40 && (rb.width_mhz || 20) < 40) continue;
    pairs.push({ band: ra.band, a: live[i], b: live[j], ra, rb, same });
    for (const x of [live[i], live[j]]) (flag[x.id] = flag[x.id] || {})[ra.band] = true;
  }
  return { pairs, flag };
}
// the sentence under a band's channel line: what clashes, and a channel no live box uses (5 GHz: a free block as wide as
// the narrower one; 2.4 GHz: 1, 6 or 11)
const BLK5 = [36, 52, 100, 116, 132, 149];
function apChanFix(p, boxes) {
  const A = p.a.name, B = p.b.name;
  if (p.ra.mesh && p.rb.mesh) return `${A} and ${B} use overlapping channels. Keep mesh peers on the same channel.`;
  if (p.ra.mesh || p.rb.mesh) {
    const [mName, iName, ir] = p.ra.mesh ? [A, B, p.rb] : [B, A, p.ra];
    if (p.band === '2.4') {
      const f24 = [1, 6, 11].find(c => !arr(boxes).some(b => arr(b.radios).some(r => r.band === '2.4' && Math.abs(r.channel - c) < 5)));
      return `${A} and ${B} ${p.same ? `share channel ${p.ra.channel}` : 'use overlapping channels'}. ${mName} uses 802.11s mesh${f24 ? `; move ${iName} to channel ${f24}` : '; use 1, 6 or 11 for independent radios'}.`;
    }
    const spans = arr(boxes).flatMap(b => arr(b.radios).filter(r => r.band === p.band).map(r => apSpan(r.band, r.channel, r.width_mhz)).filter(Boolean));
    const free = p.band === '5' ? BLK5.find(c => { const s = apSpan('5', c, ir.width_mhz); return !spans.some(x => x[0] <= s[1] && s[0] <= x[1]); }) : null;
    return `${A} and ${B} ${p.same ? `share channel ${p.ra.channel}` : 'use overlapping channels'}. ${mName} uses 802.11s mesh${free ? `; move ${iName} to channel ${free}` : ''}.`;
  }
  if (p.band === '2.4') return p.same ? `${A} and ${B} both use channel ${p.ra.channel}, so they take turns on the air. Move one of them to ${[1, 6, 11].find(c => !arr(boxes).some(b => arr(b.radios).some(r => r.band === '2.4' && Math.abs(r.channel - c) < 5)))}.`
    : `${A} on ${p.ra.channel} and ${B} on ${p.rb.channel} overlap. Use only 1, 6 and 11 on 2.4 GHz.`;
  const [wide, wr, nar, nr] = (p.ra.width_mhz || 20) >= (p.rb.width_mhz || 20) ? [A, p.ra, B, p.rb] : [B, p.rb, A, p.ra];
  const spans = arr(boxes).flatMap(b => arr(b.radios).filter(r => r.band === p.band).map(r => apSpan(r.band, r.channel, r.width_mhz)).filter(Boolean));
  const free = p.band === '5' ? BLK5.find(c => { const s = apSpan('5', c, nr.width_mhz); return !spans.some(x => x[0] <= s[1] && s[0] <= x[1]); }) : null;
  const move = free ? `, or move ${nar} to channel ${free}` : '';
  if ((wr.width_mhz || 20) > (nr.width_mhz || 20) && !p.same) return `${wide}’s ${wr.width_mhz} MHz from channel ${wr.channel} covers ${nar} on ${nr.channel}, so the two take turns on the air. Narrow ${wide} to ${nr.width_mhz || 20} MHz${move}.`;
  return `${A} and ${B} ${p.same ? `both use channel ${p.ra.channel}` : 'use overlapping channels'}, so they take turns on the air.${free ? ` Move one of them to channel ${free}.` : ''}`;
}
/* one sentence per group of boxes that clash on a band (boxes linked by a clash, so three on one channel are one
   group): two boxes get apChanFix's sentence; three or more are named together with how to spread them. -> [sentence] */
function apChanFixes(pairs, boxes, band) {
  const ps = arr(pairs).filter(p => p.band === band), grp = [];
  for (const p of ps) {
    const hit = grp.filter(g => g.ids.has(p.a.id) || g.ids.has(p.b.id)), g = hit[0] || { ids: new Set(), ps: [] };
    hit.slice(1).forEach(h => { h.ids.forEach(i => g.ids.add(i)); g.ps.push(...h.ps); grp.splice(grp.indexOf(h), 1); });
    if (!hit.length) grp.push(g);
    g.ids.add(p.a.id); g.ids.add(p.b.id); g.ps.push(p);
  }
  const and = l => l.length < 3 ? l.join(' and ') : `${l.slice(0, -1).join(', ')} and ${l[l.length - 1]}`;
  // (a channel one sentence suggests is taken for the next one: two groups are never sent to the same channel)
  boxes = arr(boxes).slice();
  const took = (t, w) => { const m = t.match(/channels? ([\d, and]+) (?:is|are) free\.$|channel (\d+)\.$/); if (!m) return t;
    (m[1] || m[2]).split(/\D+/).filter(Boolean).slice(0, 1).forEach(c => boxes.push({ id: '', name: '', radios: [{ band, channel: Number(c), width_mhz: w }] })); return t; };
  return grp.map(g => {
    if (g.ids.size === 2) return took(apChanFix(g.ps[0], boxes), Math.min(g.ps[0].ra.width_mhz || 20, g.ps[0].rb.width_mhz || 20));
    if (g.ps.some(p => p.ra.mesh || p.rb.mesh)) {
      const names = and(arr(boxes).filter(b => g.ids.has(b.id)).map(b => b.name));
      return `${names} share airtime. Keep mesh peers on the same channel. Only move independent radios.`;
    }
    const on = arr(boxes).filter(b => g.ids.has(b.id)).map(b => [b.name, arr(b.radios).find(r => r.band === band)]).filter(x => x[1]);
    const chs = [...new Set(on.map(x => Number(x[1].channel)))], names = and(on.map(x => x[0]));
    if (band === '2.4') return chs.length === 1 ? `${names} all use channel ${chs[0]}, so they take turns on the air. Spread them over 1, 6 and 11.`
      : `${and(on.map(([nm, r]) => `${nm} on ${r.channel}`))} overlap. Use only 1, 6 and 11 on 2.4 GHz, one box on each where you can.`;
    const spans = arr(boxes).flatMap(b => arr(b.radios).filter(r => r.band === band).map(r => apSpan(r.band, r.channel, r.width_mhz)).filter(Boolean));
    const nw = Math.min(...on.map(x => x[1].width_mhz || 20)), free = band === '5' ? BLK5.filter(c => { const sp = apSpan('5', c, nw); return !spans.some(x => x[0] <= sp[1] && sp[0] <= x[1]); }) : [];
    return took(`${names} ${chs.length === 1 ? `all use channel ${chs[0]}` : 'use overlapping channels'}, so they take turns on the air.${free.length ? ` Give each its own: channel${free.length > 1 ? 's' : ''} ${and(free.map(String))} ${free.length > 1 ? 'are' : 'is'} free.` : ' Give each its own channel, or narrow the widest.'}`, nw);
  });
}
/* Add access point: devices on the network that look like an access point or a router by their name (host or the
   owner's name), with the maker the name says. -> sentence | null */
const AP_LOOK = [[/^(archer|deco|tl-|eap\d|re\d{3})/i, 'TP-Link'], [/^(rt-|rt_|zenwifi|asus)/i, 'ASUS'], [/^(rbr|rbs|orbi|netgear|wax\d|r\d{4}$)/i, 'Netgear'],
  [/^(uap|u6-|unifi|ubnt)/i, 'Ubiquiti'], [/^(gl-|glinet|gl\.inet)/i, 'GL.iNet'], [/^(openwrt|lede)/i, 'OpenWrt'], [/^(linksys|velop|e8450|ea\d{4})/i, 'Linksys'],
  [/^(cudy|wr\d{4}|ap\d{4})/i, 'Cudy'], [/^(mikrotik|hap|cap)/i, 'MikroTik'], [/^(xiaomi|redmi-?router|mi-?router|ax3000t)/i, 'Xiaomi'], [/^(dlink|d-link|dir-)/i, 'D-Link'],
  [/^(fritz)/i, 'AVM'], [/^(tenda)/i, 'Tenda'], [/^(zyxel)/i, 'Zyxel']];
// Add's Name hint: a room no access point on the list is called yet
const AP_HINTS = ['Upstairs', 'Downstairs', 'Living room', 'Office', 'Bedroom', 'Kitchen', 'Garage', 'Garden'];
const apHint = names => { const t = new Set(arr(names).map(x => String(x).trim().toLowerCase())); return AP_HINTS.find(h => !t.has(h.toLowerCase())) || 'Room name'; };
// makers of routers and access points by the first half of a MAC, for a box that gives no name at all
const AP_OUI = { '60:32:b1': 'TP-Link', '50:c7:bf': 'TP-Link', '14:cc:20': 'TP-Link', 'c0:4a:00': 'TP-Link', 'f4:f2:6d': 'TP-Link', '98:da:c4': 'TP-Link', 'ec:08:6b': 'TP-Link' };
/* apOui(d): the maker, when its MAC is all that can say it may be an access point: no name of any kind, not on
   Wi-Fi (an access point is on a cable; a smart plug from the same maker is on Wi-Fi), no app of its own in use.
   apLooks(d, runs): why it looks like an access point, or null. runs: what the Add pre-check found at its address
   (op=ap_probe), for one only its maker suggests: 'openwrt' or 'luci' says so; a page that is not OpenWrt's, or
   none, rules it out. */
function apOui(d) {
  if (!d || d.host || d.name || (d.mdns && d.mdns.name) || d.link === 'wifi' || d.node) return null;
  if (arr(d.apps).length || (d.using && arr(d.using.apps).some(a => Array.isArray(a) && a[1] > 0))) return null;
  return AP_OUI[mac(d.mac).slice(0, 8)] || null;
}
function apLooks(d, runs) {
  if (!d || d.me || d.blocked || d.offline) return null;
  for (const n of [d.host, d.name, d.mdns && d.mdns.name].filter(x => typeof x === 'string' && x)) {
    const m = AP_LOOK.find(([re]) => re.test(n));
    if (m) return m[1] === 'OpenWrt' ? 'Its name says it runs OpenWrt' : `Its name says it is ${/^[AEIOU]/.test(m[1]) ? 'an' : 'a'} ${m[1]} router or access point`;
  }
  const mk = apOui(d);
  if (!mk || ['other', 'none', 'https'].includes(runs)) return null;
  return runs === 'openwrt' || runs === 'luci' ? `It runs OpenWrt, on a ${mk} box` : `A ${mk} box on a cable that uses nothing on the internet itself`;
}
/* the access points on the list as networks this router hears: each BSSID one reports, and its MACs (a radio's
   BSSID is usually its MAC give or take a few). yourAp(map, bssid) -> the access point's name, or null: the
   same BSSID, or one that differs from one of those only in its first or last byte (the same box). */
function yourAps(D) {
  const m = new Map(), add = (x, name) => { x = mac(x); if (!MAC.test(x)) return; m.set(x, name); const k = '~' + x.split(':').slice(1, 5).join(':'); if (!m.has(k)) m.set(k, name); };
  arr(D && D.apRadios).forEach(r => { const n = D.nodeById && D.nodeById[r.node]; if (n) arr(r.bss).forEach(b => add(b && b.bssid, n.name)); });
  arr(D && D.aps).forEach(n => { add(n.mac, n.name); arr(n.macs).forEach(x => add(x, n.name)); });
  return m;
}
const yourAp = (m, b) => { const x = mac(b); return !MAC.test(x) ? null : m.get(x) || m.get('~' + x.split(':').slice(1, 5).join(':')) || null; };

/* Settings › Other lookouts, the parts that are plain functions (app.js draws them; dev/test-ui.mjs tests them).
   peerKeep(now, was): the rows to draw while the pointer or focus is on the card: the ones drawn before in the same
   order (each with its new data; one that left stays until then), newcomers below. A row never moves under a click.
   peerAction(p, confirmed): the row's button: Add to menu or Remove from menu (Remove for a box no longer found: it is
   not in the menu), or, when its id is confirmed at another address, "Use this address" (the old address is in its
   aria-label and the row's yellow line; the request names it: replace).
   peerToast(p, o): what the page says once the router took it. o = { on, replace, away (it was turned away from a full
   list) }. Where the menu is, the line above the rows says; the toast does not say it again. */
const peerKey = p => p.id + '@' + p.addr;
function peerKeep(now, was) {
  const by = new Map(now.map(p => [peerKey(p), p])), had = new Set(was.map(peerKey));
  return was.map(p => by.get(peerKey(p)) || p).concat(now.filter(p => !had.has(peerKey(p))));
}
function peerAction(p, confirmed) {
  if (p.missing) return { on: false, label: 'Remove', aria: `Remove ${p.name} at ${p.addr} from this list` };
  if (confirmed) return { on: false, label: 'Remove from menu', aria: `Remove ${p.name} at ${p.addr} from the menu` };
  if (p.confirmed_addr) return { on: true, replace: p.confirmed_addr, label: 'Use this address', aria: `Use ${p.addr} for ${p.name} instead of ${p.confirmed_addr}` };
  return { on: true, label: 'Add to menu', aria: `Add ${p.name} at ${p.addr} to the menu` };
}
function peerToast(p, o) {
  if (!o.on) return p.missing ? `${p.name} removed` : `${p.name} removed from the menu`;
  return `${p.name}${o.replace ? ` at ${p.addr}` : ''} added to the menu.${o.away ? ' It joins the list the next time it answers, within two minutes.' : ''}`;
}

/* ---------- schema 1 -> schema 2 ---------- */
function upgrade(v) {
  const r = obj(v.router), w = obj(v.wan), lat = obj(w.lat), h = obj(v.hist), q = obj(v.dns), kB = k => num(k) == null ? null : k * 1024;
  const radios = arr(v.radios).map((x, i) => ({ id: 'radio' + i, band: band(x.band), channel: x.channel, width_mhz: x.width, txpower_dbm: x.txpower,
    bss: [{ ifname: x.ifname, ssid: x.ssid }] }));
  const rid = b => (radios.find(x => x.band === b) || {}).id || null, mbit = v => num(v) == null ? null : v * 1e6;
  const fs = (x, role, tier) => x && num(x.total) ? { role, path: '', tier, total_bytes: kB(x.total), free_bytes: kB(x.free) } : null, nd = r.nd;
  const ab = v.adblock && typeof v.adblock === 'object' ? { ...v.adblock, managed: true, blocked_today: v.adblock.today } : undefined;
  return {
    schema: 2, ts: v.ts, you: v.you ? { ip: v.you, mac: null } : null, caps: { profile: 'schema-1' },
    router: { model: r.model, soc: r.soc, firmware: r.fw, uptime_s: r.uptime, cpu_pct: r.cpu, load1: r.load == null ? null : parseFloat(r.load),
      mem_total_bytes: kB(r.mem_total), mem_avail_bytes: kB(r.mem_avail), conntrack: { count: r.conntrack, max: r.conntrack_max },
      cpu_hist: r.cpu_hist, mem_hist: r.mem_hist, storage: [fs(r.flash, 'data', 'flash'), fs(r.ramdisk, 'run', 'ram')].filter(Boolean),
      self: nd ? { collector_rss_bytes: kB(nd.collector_kb), httpd_rss_bytes: kB(nd.httpd_kb), data_bytes: kB(nd.data_kb), run_bytes: kB(nd.tmp_kb) } : null },
    wan: { ifname: w.ifname, ip4: w.ip, peer: w.peer, isp: null, down_bps: w.down, up_bps: w.up, today_rx_bytes: w.today_rx, today_tx_bytes: w.today_tx,
      spark_down_mbps: w.spark, latency_ms: { cloudflare: lat.cf, google: lat.g, isp: lat.isp } },
    lan: { segments: r.lan_ip ? [{ id: 'lan', role: 'lan', ip4: r.lan_ip }] : [] },
    radios,
    devices: arr(v.devices).map(d => ({ mac: d.mac, ip4: d.ip, host: d.host, name: d.name, first_seen: d.first, blocked: d.blocked,
      link: { type: 'wifi', radio: rid(band(d.band)), ssid: d.ssid, band: band(d.band), channel: d.channel, signal_dbm: d.sig || null,
        tx_rate_bps: mbit(d.link_tx), rx_rate_bps: mbit(d.link_rx), retry_pct: d.retry, inactive_ms: d.inactive, connected_s: d.conn },
      down_bps: d.down, up_bps: d.up, rate_src: 'station', spark_down_mbps: d.spark, act: d.act, sig_hist: d.sigh,
      dns: { apps: d.apps, domains: d.doms, blocked_today: d.blk }, flows: d.flows, using: d.using,
      mdns: d.md ? { name: d.md.n, model: d.md.m, maker: d.md.mf, services: d.md.s } : null })),
    offline: arr(v.offline).map(o => ({ mac: o.mac, ip4: o.ip, last_seen: o.last, name: o.name, blocked: o.blocked })),
    wifi_health: { retry_hist: v.retry },
    dns: { logging: q.logging, today: { queries: q.today, cached: q.cached, forwarded: q.fwd, failed: q.fail }, apps: q.apps },
    adblock: ab,
    history: { h1: h.h1, d1: h.d1, w1: h.w1, m1: h.m1, totals: Object.fromEntries(Object.entries(obj(h.tot)).map(([k, t]) => [k, { rx_bytes: t.rx, tx_bytes: t.tx, wifi_bytes: t.w, span_s: t.span }])) },
    feed: v.feed, days: v.days, events: v.events, sync: v.sync,
    vendor: r.ssh ? { ssh_guard: { ...r.ssh, firmware: r.ssh.sw } } : {}
  };
}

/* ---------- VPN (the VPN page, vpn.js, and the device page's control) ----------
   vpnParse(text[, { keyOptional }]) -> { fields, skipped, errors }   a WireGuard configuration (a provider's file, a QR
     code's text, or the form's lines) read in the browser: only these fields go to the router (api op=vpn_apply conf).
     skipped: the names of the lines left out, in order (PostUp ... run commands; Table, ListenPort ... are not needed);
     a key wg-quick doesn't know (an obfuscated variant's Jc, H1 ...) is the error variant, not skipped;
     errors: codes (VPN_ERR), the most important first. keyOptional: an edit keeps the router's key, a new key is made there
   vpnSummary(fields) -> "Server nl.example.net, port 51820 · address 10.2.0.2"   vpnSkipped(skipped) -> sentence | ''
   vpnName(s) -> '' | 'name'          a connection's name (the router's vpn_name: 32 bytes, no ')
   vpnState(conn, now[, devs]) -> { k, badge: { t, k } | null, line, acts[] }   one card's health: devs, the states of
     its devices (devices[].vpn.state) for the "N devices have no internet" sentence. A tunnel set up outside lookout
     (owned false, kind wireguard | tunnel) is never restarted from here; an exit node (kind exit) is chosen again
   vpnDev(d, conns) -> { conn, name, state, row, tag: { t, cls }, hop, line } | null   a device's VPN words
   vpnOrder(conns)                    the cards' order: by slot, so a card never jumps when its state changes
   vpnCuts(flush) -> bool             caps.vpn.flush: the router ends a device's open connections when it moves ("proc",
     "conntrack"); absent, what it has open may stay on the old path for a few minutes, and the confirm says so
   vpnFwdNote(d[, short]) -> '' | sentence   a device's port forwards (devices[].fwd) stop working while it uses the VPN:
     the sentence for the device page and its confirm, short: the line under a row of the VPN page's picker */
const B64KEY = /^[A-Za-z0-9+/]{43}=$/;
const V4 = /^(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$/;
const v4num = s => s.split('.').reduce((a, o) => a * 256 + +o, 0);
// a full IPv6 literal: eight groups of 1-4 hex digits, or fewer around one "::" (no zone, no embedded IPv4)
const v6groups = t => { if (t === '') return 0; const g = t.split(':'); return g.every(x => /^[0-9a-f]{1,4}$/i.test(x)) ? g.length : -1; };
const isV6 = s => { if (typeof s !== 'string' || !/^[0-9a-f:]+$/i.test(s) || !s.includes(':') || s.length > 39) return false;
  const i = s.indexOf('::'); if (i < 0) return v6groups(s) === 8;
  if (s.indexOf('::', i + 1) >= 0 || s.includes(':::')) return false;
  const h = v6groups(s.slice(0, i)), t = v6groups(s.slice(i + 2)); return h >= 0 && t >= 0 && h + t <= 7; };
const HOST = /^[A-Za-z0-9][A-Za-z0-9.-]*$/;
const WG_CMD = ['PreUp', 'PostUp', 'PreDown', 'PostDown'];
const WG_KEYS = { privatekey: 'PrivateKey', address: 'Address', dns: 'DNS', mtu: 'MTU', listenport: 'ListenPort', table: 'Table', fwmark: 'FwMark', saveconfig: 'SaveConfig',
  preup: 'PreUp', postup: 'PostUp', predown: 'PreDown', postdown: 'PostDown', publickey: 'PublicKey', presharedkey: 'PresharedKey', endpoint: 'Endpoint',
  allowedips: 'AllowedIPs', persistentkeepalive: 'PersistentKeepalive' };
// what each error code says (the add dialog shows the first)
const VPN_ERR = {
  not_wg: "This isn't a WireGuard configuration. A WireGuard configuration starts with [Interface].",
  variant: "This file is for a different kind of WireGuard app, which this router can't use. Ask your provider for a standard WireGuard configuration.",
  peers: 'This file has more than one server. Keep one [Peer] section.',
  no_peer: 'This configuration has no server. It needs a [Peer] section.',
  no_key: "The private key is missing. Paste the whole file from your provider.",
  bad_key: "The private key isn't the right length. Paste the whole file from your provider again.",
  address: "The connection's address is missing or isn't an address. It's the Address line, like 10.2.0.2/32.",
  peer_key: "The server's public key is missing or isn't the right length. Paste the whole file from your provider again.",
  psk: "The preshared key isn't the right length. Paste the whole file from your provider again.",
  endpoint: "The server's address is missing. It's the Endpoint line, like vpn.example.net:51820.",
  v6only: "This connection has only an IPv6 address. Devices go through a VPN over IPv4, so it needs an IPv4 address too, like Address = 10.2.0.2/32.",
  partial: "This connection only carries part of the internet, so a device couldn't browse through it. Change its AllowedIPs line to 0.0.0.0/0, then try again."
};
// a CIDR in AllowedIPs, as an IPv4 range [from, to), or null (IPv6, or not an address)
function v4range(c) {
  const m = /^([\d.]+)(?:\/(\d{1,2}))?$/.exec(c); if (!m || !V4.test(m[1])) return null;
  const p = m[2] == null ? 32 : +m[2]; if (p > 32) return null;
  const size = 2 ** (32 - p), lo = Math.floor(v4num(m[1]) / size) * size;
  return [lo, lo + size];
}
// the ranges that are never the public internet: "this network", home networks, the carrier's shared
// range, loopback, link-local, protocol assignments, benchmarking, multicast and reserved
const V4LOCAL = ['0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8', '169.254.0.0/16', '172.16.0.0/12', '192.0.0.0/24', '192.168.0.0/16',
  '198.18.0.0/15', '224.0.0.0/3'].map(v4range);
// the IPv4 internet is carried when the ranges cover all of it (0.0.0.0/0, or 0.0.0.0/1 with 128.0.0.0/1 ...), or all of it
// but some of the ranges above (a file that keeps home networks out: they stay local here anyway)
function v4all(list) {
  const r = list.map(v4range).filter(Boolean).sort((a, b) => a[0] - b[0]); let end = 0;
  const gaps = (lo, hi) => { while (lo < hi) { const n = V4LOCAL.find(([a, b]) => a <= lo && b > lo); if (!n) return false; lo = n[1]; } return true; };
  for (const [lo, hi] of r) { if (lo > end && !gaps(end, lo)) return false; end = Math.max(end, hi); }
  return end >= 2 ** 32 || gaps(end, 2 ** 32);
}
const cidr = a => { const m = /^([^/]+)(?:\/(\d{1,3}))?$/.exec(a); if (!m) return null;
  if (V4.test(m[1])) return m[2] == null ? `${m[1]}/32` : +m[2] <= 32 ? `${m[1]}/${+m[2]}` : null;
  if (isV6(m[1])) return m[2] == null ? `${m[1].toLowerCase()}/128` : +m[2] <= 128 ? `${m[1].toLowerCase()}/${+m[2]}` : null;
  return null; };
function endpoint(v) {
  const m = /^\[([0-9a-f:]+)\]:(\d{1,5})$/i.exec(v) || /^([^:\s]+):(\d{1,5})$/.exec(v);
  if (!m) return null;
  const host = m[1], port = +m[2];
  if (port < 1 || port > 65535) return null;
  if (!(V4.test(host) || isV6(host) || (HOST.test(host) && host.length <= 253))) return null;
  return { host: isV6(host) ? host.toLowerCase() : host, port };
}
function vpnParse(text, o = {}) {
  const lines = String(text ?? '').replace(/^﻿/, '').split(/\r\n|\r|\n/);
  const I = {}, P = [], skipped = [], errors = [];
  let sec = null, first = true, cur = null;
  for (const raw of lines) {
    const ln = raw.replace(/#.*$/, '').trim();   // (wg-quick strips # comments the same way; a key has no #)
    if (!ln || ln[0] === ';') continue;
    const h = /^\[\s*([A-Za-z]+)\s*\]$/.exec(ln);
    if (h) { sec = h[1].toLowerCase(); if (first && sec !== 'interface') return { fields: {}, skipped: [], errors: ['not_wg'] };
      first = false; if (sec === 'peer') P.push(cur = {}); continue; }
    if (first) return { fields: {}, skipped: [], errors: ['not_wg'] };
    const eq = ln.indexOf('='); if (eq < 1) continue;
    const k = ln.slice(0, eq).trim().toLowerCase(), v = ln.slice(eq + 1).trim(), name = WG_KEYS[k] || ln.slice(0, eq).trim();
    const into = sec === 'interface' ? I : sec === 'peer' ? cur : null;
    const known = sec === 'interface' ? ['privatekey', 'address', 'dns', 'mtu'] : sec === 'peer' ? ['publickey', 'presharedkey', 'endpoint', 'allowedips', 'persistentkeepalive'] : [];
    // a key wg-quick doesn't know (Jc, H1 ... of an obfuscated variant), or a section it doesn't have, changes how the
    // connection talks: the router's WireGuard couldn't, so the file is refused rather than read without it
    if (!into || !WG_KEYS[k]) { errors.push('variant'); continue; }
    if (!known.includes(k)) { skipped.push(name); continue; }
    if (k === 'address' || k === 'dns' || k === 'allowedips') into[k] = (into[k] || []).concat(v.split(',').map(x => x.trim()).filter(Boolean));
    else into[k] = v;
  }
  if (first) return { fields: {}, skipped: [], errors: ['not_wg'] };
  const p = P[0] || {}, f = {};
  if (P.length > 1) errors.push('peers');
  if (!P.length) errors.push('no_peer');
  if (I.privatekey) { if (B64KEY.test(I.privatekey)) f.private_key = I.privatekey; else errors.push('bad_key'); }
  else if (!o.keyOptional) errors.push('no_key');
  const all = (I.address || []).map(cidr), ad = all.filter(Boolean), a4 = ad.find(x => V4.test(x.split('/')[0])), a6 = ad.find(x => !V4.test(x.split('/')[0]));
  f.addresses = [a4, a6].filter(Boolean);
  if (!f.addresses.length || all.length > ad.length) errors.push('address'); else if (!a4) errors.push('v6only');   // (routed devices use IPv4 only)
  f.dns4 = (I.dns || []).filter(x => V4.test(x)).slice(0, 2);
  const mtu = I.mtu != null && /^\d+$/.test(I.mtu) ? +I.mtu : null;
  if (mtu != null && mtu >= 1280 && mtu <= 1500) f.mtu = mtu; else if (I.mtu != null) skipped.push('MTU');
  if (P.length) {
    if (p.publickey && B64KEY.test(p.publickey)) f.public_key = p.publickey; else errors.push('peer_key');
    if (p.presharedkey) { if (B64KEY.test(p.presharedkey)) f.preshared_key = p.presharedkey; else errors.push('psk'); }
    const ep = p.endpoint ? endpoint(p.endpoint) : null;
    if (ep) { f.endpoint_host = ep.host; f.endpoint_port = ep.port; } else errors.push('endpoint');
    if (v4all(p.allowedips || [])) f.allowed_all = true; else errors.push('partial');
    const ka = p.persistentkeepalive != null && /^\d+$/.test(p.persistentkeepalive) ? +p.persistentkeepalive : null;
    if (ka != null && ka <= 600) f.keepalive = ka; else if (p.persistentkeepalive != null && p.persistentkeepalive !== 'off') skipped.push('PersistentKeepalive');
  }
  const order = Object.keys(VPN_ERR);
  return { fields: f, skipped, errors: [...new Set(errors)].sort((a, b) => order.indexOf(a) - order.indexOf(b)) };
}
const vpnSummary = f => { f = obj(f); const ad = arr(f.addresses), a = ad.find(x => V4.test(String(x).split('/')[0])) || ad[0];
  return [f.endpoint_host ? `Server ${f.endpoint_host}${f.endpoint_port ? `, port ${f.endpoint_port}` : ''}` : '', a ? `address ${String(a).replace(/\/(32|128)$/, '')}` : ''].filter(Boolean).join(' · '); };
function vpnSkipped(skipped) {
  const l = arr(skipped), cmd = l.filter(x => WG_CMD.includes(x)), other = [...new Set(l.filter(x => !WG_CMD.includes(x)))], u = [...new Set(cmd)];
  const out = [];
  if (cmd.length) out.push(`lookout leaves out ${cmd.length === 1 ? '1 line that runs commands' : `${cmd.length} lines that run commands`} (${u.join(', ')}).`);
  if (other.length) out.push(`${cmd.length ? 'It also leaves out' : 'lookout leaves out'} ${other.join(', ')}, which it doesn’t need.`);
  return out.join(' ');
}
const vpnName = s => { const t = typeof s === 'string' ? s.trim() : ''; return t && peerText(t) && !t.includes("'") && unescape(encodeURIComponent(t)).length <= 32 ? '' : 'name'; };
// how long ago, in words: "40 seconds ago", "12 minutes ago", "3 hours ago", "2 days ago"
const agoW = s => { s = Math.max(0, Math.floor(s)); const w = (n, u) => `${n} ${u}${n === 1 ? '' : 's'} ago`;
  return s < 2 ? 'just now' : s < 60 ? w(s, 'second') : s < 3600 ? w(Math.floor(s / 60), 'minute') : s < 86400 ? w(Math.floor(s / 3600), 'hour') : w(Math.floor(s / 86400), 'day'); };
const vbytes = b => b >= 1e12 ? `${(b / 1e12).toFixed(1)} TB` : b >= 1e9 ? `${(b / 1e9).toFixed(1)} GB` : b >= 1e6 ? `${b >= 1e7 ? Math.round(b / 1e6) : (b / 1e6).toFixed(1)} MB` : b >= 1e3 ? `${Math.round(b / 1e3)} KB` : `${Math.round(b)} B`;
const nDev = (n, one, many) => `${n} ${n === 1 ? 'device' : 'devices'} ${n === 1 ? one : many}`;
function vpnState(c, now, devs) {
  c = obj(c); now = num(now) || Math.floor(Date.now() / 1000);
  const since = num(c.since), hs = num(c.handshake);
  let nb, nd;
  if (Array.isArray(devs)) { nb = devs.filter(x => x === 'blocked').length; nd = devs.filter(x => x === 'direct').length; }
  else { const n = num(c.devices) || 0; nb = c.down === 'direct' ? 0 : n; nd = c.down === 'direct' ? n : 0; }
  const who = [nb ? nDev(nb, 'has no internet until it is back.', 'have no internet until it is back.') : '', nd ? nDev(nd, 'is using the normal connection.', 'are using the normal connection.') : ''].filter(Boolean).join(' ');
  const S = c.state, exit = c.kind === 'exit', outside = c.owned === false && !exit;
  if (S === 'off' || c.enabled === false) {
    const n = Array.isArray(devs) ? devs.length : (num(c.devices) || 0);
    const w = n ? nDev(n, 'is using the normal connection.', 'are using the normal connection.') : '';
    return { k: 'off', badge: { t: 'Off', k: 'off' }, line: ['Turned off.', w].filter(Boolean).join(' '), acts: [] };
  }
  if (exit && S === 'stalled') return { k: 'slow', badge: { t: 'Offline', k: 'slow' }, line: [`${c.server || 'The exit node'} is offline in your Tailscale network.`, who].filter(Boolean).join(' '), acts: [] };
  // an exit node that is down: Tailscale is off (remote access turns it on), or it uses another exit node or none
  if (exit && S === 'down' && c.why === 'ts_off') return { k: 'drop', badge: { t: 'Tailscale is off', k: 'drop' }, line: ['Tailscale isn’t running on this router.', who, 'Turn it on in remote access.'].filter(Boolean).join(' '), acts: ['remote'] };
  if (exit && S === 'down') return { k: 'drop', badge: { t: 'Off', k: 'drop' }, line: [c.why === 'other_exit' ? 'Tailscale uses another exit node now.' : 'Tailscale isn’t using this exit node now.', who].filter(Boolean).join(' '), acts: ['restart'] };
  if (outside && S === 'down') return { k: 'drop', badge: { t: 'Down', k: 'drop' }, line: [since ? `Stopped ${agoW(now - since)}.` : 'Stopped.', who, 'Start it again where it was set up.'].filter(Boolean).join(' '), acts: [] };
  if (S === 'up') {
    const rate = n => (n / 1e6).toLocaleString(undefined, { maximumFractionDigits: 2 }) + ' Mbps';
    const tr = num(c.down_bps) != null && num(c.up_bps) != null ? `${rate(c.down_bps)} down, ${rate(c.up_bps)} up`
      : num(c.rx_bytes) != null && num(c.tx_bytes) != null ? `${vbytes(c.rx_bytes)} down, ${vbytes(c.tx_bytes)} up` : '';
    return { k: 'ok', badge: null, line: `Connected.${hs ? ` Last contact ${agoW(now - hs)}` : ''}${tr ? `${hs ? ' · ' : ' '}${tr}` : ''}`, acts: [] };
  }
  if (S === 'connecting') return { k: 'slow', badge: { t: 'Not connecting', k: 'slow' }, line: exit ? "The exit node hasn't answered yet. Check that it is online in your Tailscale network."
    : outside ? "The VPN server hasn't answered yet. Check the tunnel where it was set up." : "The VPN server hasn't answered yet. Check the configuration with your provider.", acts: c.owned === false ? ['remove'] : ['edit', 'remove'] };
  if (S === 'stalled') { const t = hs || since; return { k: 'slow', badge: { t: 'Not answering', k: 'slow' }, line: [`The VPN server stopped answering${t ? ` ${agoW(now - t)}` : ''}.`, who].filter(Boolean).join(' '), acts: ['restart'] }; }
  if (S === 'needs_firewall') return { k: 'slow', badge: { t: 'Needs a firewall change', k: 'slow' }, line: "The firewall doesn't let devices use this connection yet.", acts: ['firewall'] };
  if (S === 'missing') return { k: 'drop', badge: { t: 'Not installed', k: 'drop' }, line: 'WireGuard is no longer installed, so this connection is off. Firmware upgrades remove added packages.', acts: ['reinstall'] };
  // down, and anything this page doesn't know yet
  return { k: 'drop', badge: { t: 'Down', k: 'drop' }, line: [since ? `Stopped ${agoW(now - since)}.` : 'Stopped.', who].filter(Boolean).join(' '), acts: ['restart'] };
}
function vpnDev(d, conns) {
  const v = d && d.vpn; if (!v) return null;
  const conn = arr(conns).find(c => c.id === v.via); if (!conn) return null;
  const name = conn.name || 'VPN', st = v.state;
  if (conn.state === 'off' || conn.enabled === false) return { conn, name, state: 'off', row: 'Off', tag: { t: `${name} is off`, cls: '' }, hop: null,
    line: `${name} is turned off, so this device uses the normal connection until you turn it back on.` };
  if (st === 'on') return { conn, name, state: st, row: null, tag: { t: `Through ${name}`, cls: '' }, hop: { name, server: conn.server || '' },
    line: `Everything it does online goes through ${name}.` };
  if (st === 'blocked') return { conn, name, state: st, row: 'No internet', tag: { t: 'VPN down · no internet', cls: 'red' }, hop: null,
    line: `${name} isn't working, so this device has no internet until it is back or you turn this off.` };
  return { conn, name, state: 'direct', row: null, tag: { t: 'VPN down · normal connection', cls: '' }, hop: null,
    line: `${name} isn't working, so this device uses the normal connection until it is back.` };
}
const vpnOrder = conns => arr(conns).slice().sort((a, b) => String(a.id).localeCompare(String(b.id)));
const vpnCuts = f => f === 'proc' || f === 'conntrack';
const VPN_STATES = ['up', 'connecting', 'down', 'stalled', 'missing', 'needs_firewall', 'off'];
// state.vpn (present when caps.vpn.ok), read once here
function vpnOf(x) {
  if (!x || typeof x !== 'object' || Array.isArray(x)) return null;
  const ip4s = l => arr(l).filter(a => typeof a === 'string' && V4.test(a)).slice(0, 2);
  const conns = arr(x.conns).map(obj).filter(c => /^c[1-4]$/.test(str(c.id) || '')).slice(0, 4).map(c => ({
    id: c.id, name: str(c.name) || c.id, kind: ['tunnel', 'exit'].includes(c.kind) ? c.kind : 'wireguard', owned: c.owned !== false,
    enabled: c.enabled !== false && c.state !== 'off', dev: str(c.dev), ip4: str(c.ip4), endpoint: str(c.endpoint),
    why: ['ts_off', 'other_exit', 'not_set'].includes(c.why) ? c.why : '',
    state: VPN_STATES.includes(c.state) ? c.state : 'down', since: num(c.since), handshake: num(c.handshake), down_bps: num(c.down_bps), up_bps: num(c.up_bps), rx_bytes: num(c.rx_bytes), tx_bytes: num(c.tx_bytes),
    server: str(c.server), down: c.down === 'direct' ? 'direct' : 'block', dns: c.dns === true, dns4: ip4s(c.dns4), devices: Number.isInteger(c.devices) && c.devices >= 0 ? c.devices : 0 }));
  return { max: Number.isInteger(x.max) && x.max > 0 ? x.max : 4, other: x.other === true, conns: vpnOrder(conns) };
}
// devices[].vpn (only on assigned devices)
// devices[].fwd: the router's port forwards that reach it (sent only while a VPN connection exists)
const fwdPort = p => Number.isInteger(p) && p >= 1 && p <= 65535;
const devFwd = l => arr(l).map(obj).filter(f => ['tcp', 'udp', 'both'].includes(f.proto) && (f.port == null || fwdPort(f.port))).slice(0, 8).map(f => {
  const port = fwdPort(f.port) ? f.port : null;   // (none: every port)
  return { proto: f.proto, port, last: port != null && Number.isInteger(f.last) && f.last > port && f.last <= 65535 ? f.last : null,
    name: typeof f.name === 'string' && f.name.trim() ? f.name.trim().slice(0, 40) : null, upnp: f.upnp === true };
});
// A device on the VPN can't be reached by a port forward: its answers to a connection from the internet may only leave
// through the VPN. Up to 3 ports, then "and N more"; ports an app opened by itself are said so when there are only those.
function vpnFwdNote(d, short) {
  const l = arr(d && d.fwd); if (!l.length) return '';
  if (l.some(f => f.port == null)) return short ? 'Forwarding all ports stops working on the VPN' : 'Forwarding all ports to this device stops working while it uses the VPN.';
  // (a range never breaks at its dash: word joiners around it)
  const ports = [...new Set(l.map(f => f.last ? `${f.port}\u2060–\u2060${f.last}` : String(f.port)))], n = ports.length, one = n === 1;
  const list = n === 1 ? ports[0] : n <= 3 ? `${ports.slice(0, -1).join(', ')} and ${ports[n - 1]}` : `${ports.slice(0, 3).join(', ')} and ${n - 3} more`;
  const stop = one ? 'stops working' : 'stop working';
  if (l.every(f => f.upnp)) return short ? `${one ? 'Port' : 'Ports'} ${list} ${stop} on the VPN`
    : `${one ? 'Port' : 'Ports'} ${list}, which ${one ? 'an app on this device opened by itself' : 'apps on this device opened by themselves'}, ${stop} while the device uses the VPN.`;
  return short ? `${one ? 'Port forward' : 'Port forwards'} ${list} ${stop} on the VPN` : `${one ? 'Port forward' : 'Port forwards'} ${list} ${stop} while this device uses the VPN.`;
}
const devVpn = v => { v = v && typeof v === 'object' && !Array.isArray(v) ? v : null; if (!v || !/^c[1-4]$/.test(str(v.via) || '')) return null;
  return { via: v.via, down: v.down === 'block' || v.down === 'direct' ? v.down : null, dns: typeof v.dns === 'boolean' ? v.dns : null,
    state: ['on', 'blocked', 'direct'].includes(v.state) ? v.state : 'on' }; };

/* ---------- capabilities ---------- */
// caps.<feature>.why -> what the UI says. Unknown reasons fall back to a plain sentence.
const NO_CT_WHY = "The router doesn't expose its connection table, so live connections can't be shown.";
const WHY = {
  tcpdump_missing: 'Packet capture needs tcpdump, which is not installed on the router.',
  geo_db_missing: 'The map needs location data, which has not been downloaded yet.',
  not_configured: 'Not set up.',
  disabled: 'Switched off in settings.',
  hw_fastpath: "The router's hardware fast path hides per-connection byte counts, so data per connection is not measured.",
  hw_offload: 'Hardware offload hides most traffic from the connection counters, so data per connection is not measured.',
  sw_offload: 'Per-app speeds are still being checked on this router.',
  not_measured: 'Per-app speeds are still being checked on this router.',
  partial_coverage: 'Offload hides some traffic from the router, so per-app speed is not measured.',
  low_coverage: 'Offload hides most traffic from the router, so per-app speed is not measured.',
  acct_off: 'Per-connection byte counts are turned off on this router, so per-app speed is not measured.',
  no_flows: 'Live connections are not available on this router, so per-app speed is not measured.',
  logging_off: 'DNS query logging is off on the router, so there are no app or site names.',
  no_radios: 'This router has no Wi-Fi radios.',
  wifi_none: "lookout can't read this router's Wi-Fi radios. Devices are listed from the network instead.",
  conntrack_missing: NO_CT_WHY,
  conntrack_unreadable: NO_CT_WHY,
  not_installed: 'Not installed on this router.',
  firewall_unsupported: "lookout can't manage this router's firewall, so devices can't be blocked from here.",
  no_dns: 'No DNS source was found on the router.',
  ap_mode: 'This runs on your main router, the one that connects to the internet.',
  // caps.vpn (the VPN page and the device page's control)
  needs_nftables: "This router's firmware can't send single devices through a VPN. lookout can do that on routers that run OpenWrt 24.10 or newer.",
  marks_in_use: "Another tool on this router already chooses the connection each device uses, and lookout can't work alongside it. The VPN page stays off while that tool is on."
};
function caps(raw, D) {
  const c = obj(raw.caps), has = (f, k) => k ? D.devices.some(d => d[f] === k) : false;
  // used only when a feature is missing from caps altogether
  const INFER = {
    wifi: () => D.radios.length > 0, wifi_retries: () => D.devices.some(d => d.retry != null),
    wired_hosts: () => has('link', 'wired'), host_rates: () => D.devices.some(d => d.rate_src),
    flows: () => Array.isArray(raw.feed), flow_bytes: () => true, dns: () => raw.dns != null && raw.dns.logging !== false,
    dns_blocked: () => !!(raw.adblock && raw.adblock.on), adblock: () => !!raw.adblock && typeof raw.adblock === 'object',
    block: () => true, capture: () => true, crash: () => true, mdns: () => true, geo: () => true,
    sync: () => D.sync.on, ipv6: () => true
  };
  D.cap = f => obj(c[f]);
  D.has = f => { const x = c[f]; return x && typeof x === 'object' ? x.ok === true : INFER[f] ? !!INFER[f]() : false; };
  // the sentences name the box "router"; on an access point they name it that
  D.why = f => { if (D.has(f)) return ''; const w = str(obj(c[f]).why), t = (w && WHY[w]) || 'Not available on this router.'; return D.ap ? t.replace(/\b([Tt]he|[Tt]his) router\b/g, '$1 ' + (D.bridge ? 'modem' : 'access point')) : t; };
  D.profile = str(c.profile);
  D.vendorCaps = arr(c.vendor);
}

/* ---------- roaming ---------- */
// devices[].roam_sig: run-length coded lists (a reading in dBm, or k > 0: k buckets with none), each decoded to one value a
// bucket (0: none) and as long as the series (len; aligned on the newest bucket); a reading outside -120..0 is none
function roamSig(x) {
  x = obj(x);
  const step = num(x.step), t = num(x.t);
  if (!step || step <= 0 || t == null) return null;
  const dec = l => { const o = []; for (const e of l) { if (o.length > 288) break; const k = num(e); if (k != null && k < 0 && k >= -120) o.push(k); else o.push(...Array(Number.isInteger(k) && k > 0 ? Math.min(k, 289) : 1).fill(0)); } return o.slice(-288); };
  const nodes = arr(x.nodes).map(obj).filter(n => NODE_ID.test(str(n.id) || '') && Array.isArray(n.v)).slice(0, 10).map(n => ({ id: n.id, v: dec(n.v) }));
  const len = Number.isInteger(x.len) && x.len > 0 ? Math.min(x.len, 288) : Math.max(0, ...nodes.map(n => n.v.length));
  const out = nodes.map(n => ({ id: n.id, v: n.v.length >= len ? n.v.slice(n.v.length - len) : [...Array(len - n.v.length).fill(0), ...n.v] })).filter(n => n.v.some(Boolean));
  return out.length && len > 0 ? { step, t, nodes: out } : null;
}
function roamingOf(x) {
  if (!x || typeof x !== 'object' || Array.isArray(x)) return null;
  const since = num(x.since);
  if (since == null) return null;
  const cnt = v => Number.isInteger(v) && v >= 0 ? v : 0;
  return { since, moves: cnt(x.moves),
    nodes: arr(x.nodes).map(obj).filter(n => NODE_ID.test(str(n.id) || '')).map(n => ({ id: n.id, moves_in: cnt(n.moves_in), moves_out: cnt(n.moves_out) })),
    top: arr(x.top).map(obj).filter(e => MAC.test(mac(e.mac)) && cnt(e.moves) > 0).slice(0, 5)
      .map(e => ({ mac: mac(e.mac), moves: e.moves, between: arr(e.between).filter(i => NODE_ID.test(str(i) || '')).slice(0, 2), similar: e.similar === true })) };
}
// moves less than gap seconds apart are one run (the router logs a run as one line), and a run still going max seconds
// after it began is cut there (cut: true, the next move starts another): where it began and ended, how many moves, the
// nodes it went through, the last move's band and signal, the first move's signal before
const roamRuns = (moves, gap = 60, max = 600) => {
  const out = [];
  for (const r of arr(moves)) {
    const p = out[out.length - 1];
    if (p && r[0] - p.end <= gap && r[0] - p.ts < max) { p.end = r[0]; p.to = r[2]; p.n++; p.band = r[3]; p.sig = r[4]; if (!p.nodes.includes(r[2])) p.nodes.push(r[2]); }
    else { if (p && r[0] - p.end <= gap) p.cut = true; out.push({ ts: r[0], end: r[0], from: r[1], to: r[2], n: 1, nodes: [r[1], r[2]], band: r[3], sig: r[4], sig0: r[5] }); }
  }
  return out;
};

/* ---------- the view model ---------- */
function device(x, online, you) {
  const k = obj(x.link), type = k.type === 'wifi' || k.type === 'wired' ? k.type : 'unknown', wifi = type === 'wifi', dns = obj(x.dns), md = x.mdns && typeof x.mdns === 'object' ? x.mdns : null;
  const d = {
    mac: mac(x.mac), ip: str(x.ip4), ip6: arr(x.ip6), host: str(x.host), name: str(x.name), device_type: x.private === true ? null : str(x.device_type), segment: str(x.segment),
    first_seen: num(x.first_seen), last_seen: num(x.last_seen), blocked: !!x.blocked, offline: !online, private: x.private === true,
    link: online ? type : 'unknown', band: wifi ? band(k.band) : null, ssid: wifi ? str(k.ssid) : null, channel: wifi ? num(k.channel) : null, width_mhz: wifi ? num(k.width_mhz) : null, radio: wifi ? str(k.radio) : null,
    node: online && type !== 'unknown' && AP_ID.test(str(k.node) || '') ? k.node : null, age_s: wifi ? num(k.age_s) : null, held: wifi && k.held === true,
    roams: arr(x.roams).filter(r => Array.isArray(r) && num(r[0]) != null && NODE_ID.test(str(r[1]) || '') && NODE_ID.test(str(r[2]) || '') && r[1] !== r[2])
      .map(r => [r[0], r[1], r[2], band(r[3]), num(r[4]), num(r[5])]).slice(-50),
    roam_sig: roamSig(x.roam_sig), roams_today: Number.isInteger(x.roams_today) && x.roams_today >= 0 ? x.roams_today : null,
    left_at: online ? null : num(x.left_at), left_why: !online && num(x.left_at) != null && ['left', 'out_of_range'].includes(x.left_why) ? x.left_why : null,
    sig: wifi ? num(k.signal_dbm) : null, noise: wifi ? num(k.noise_dbm) : null, tx_bps: num(k.tx_rate_bps), rx_bps: num(k.rx_rate_bps),
    retry: wifi ? num(k.retry_pct) : null, inactive_ms: num(k.inactive_ms), connected_s: num(k.connected_s), standard: str(k.standard),
    port: type === 'wired' ? str(k.port) : null, speed_mbps: type === 'wired' ? num(k.speed_mbps) : null,
    latency_ms: num(k.latency_ms) ?? num(x.latency_ms),
    // access point: behind the port that leads to the main router, so not connected to this box
    upstream: online && k.via === 'uplink',
    down_bps: num(x.down_bps), up_bps: num(x.up_bps), rate_src: str(x.rate_src),
    spark: nums(x.spark_down_mbps), act: nums(x.act), sig_hist: arr(x.sig_hist),
    apps: arr(dns.apps), domains: 'domains' in dns ? arr(dns.domains) : null, blocked_today: num(dns.blocked_today),
    flows: arr(x.flows), using: x.using && typeof x.using === 'object' ? x.using : null,
    mdns: md ? { name: str(md.name), model: str(md.model), maker: str(md.maker), category: num(md.category), services: arr(md.services) } : null,
    vpn: devVpn(x.vpn), fwd: devFwd(x.fwd)
  };
  if (online && d.rate_src == null && x.rate_src === undefined && (d.down_bps != null || d.up_bps != null)) d.rate_src = 'unknown';
  if (d.rate_src == null) d.down_bps = d.up_bps = null;   // no source: no rate, whatever the numbers say
  d.me = !!you && (you.mac ? you.mac === d.mac : !!you.ip && you.ip === d.ip);
  return d;
}
function syncOf(s) {
  s = obj(s);
  if ('sinks' in s) { const sinks = arr(s.sinks).map(obj), on = sinks.filter(x => x.on || x.enabled), last = Math.max(0, ...on.map(x => num(x.last_ok) || 0));
    return { on: on.length > 0, sinks, queued: on.reduce((a, x) => a + (num(x.queued) || 0), 0), last_ok: last || null, err: (on.find(x => x.err) || {}).err || null }; }
  return { on: !!s.on, sinks: [], queued: num(s.queued), last_ok: num(s.last_ok), err: s.err || null };
}
function sshGuard(g) {
  if (!g || typeof g !== 'object' || Array.isArray(g)) return null;
  return { ok: g.ok == null ? null : !!g.ok, iface: str(g.iface), port: num(g.port), listening: !!g.listening, checked: num(g.checked), firmware: str(g.firmware) };
}
// the collector's own events say "Router restarted." whatever the box is doing: on an access
// point they are about the access point
function evText(t, who, ap, bridge) { return ap && who === 'router' ? t.replace(/^Router (?=crashed|restarted|firmware)/, bridge ? 'Modem ' : 'Access point ') : t; }
function series(x) { x = obj(x); return { d: nums(x.d), u: nums(x.u), w: nums(x.w), c: nums(x.c) }; }
function filterDevices(devices, query, sort, byTraffic) {
  const q = query.trim().toLowerCase();
  const label = d => d._c?.label || d.name || d.host || d.mac;
  const name = (a, b) => label(a).localeCompare(label(b)) || a.mac.localeCompare(b.mac);
  const order = sort === 'name' ? name : sort === 'seen'
    ? (a, b) => a.offline ? ((b.last_seen ?? 0) - (a.last_seen ?? 0)) || name(a, b) : byTraffic(a, b)
    : byTraffic;
  return devices.filter(d => !q ||
    [label(d), d.ip, ...d.ip6, d.mac, d._c?.kind, d._c?.maker, d._c?.model, d._c?.family, d.host, d.port, ...d.apps.map(x => x[0]), ...(d.domains || []).map(x => x[0])]
      .some(v => String(v ?? '').toLowerCase().includes(q)))
    .sort((a, b) => (a.offline - b.offline) || order(a, b));
}

function deviceCSVRow(d) {
  return [d._c.label, d.ip, d.mac, d.offline ? 'offline' : 'online', d.link,
    d.band, d.down_bps, d.up_bps, d.last_seen];
}

function filterFlows(feed, query, protocol, sourceName) {
  const q = query.trim().toLowerCase();
  return feed.filter(([, source, dest, proto, port]) => (!protocol || String(proto ?? '').toLowerCase() === protocol) &&
    (!q || [sourceName(source), source, dest, proto, port].some(v => String(v ?? '').toLowerCase().includes(q))));
}
function dayTotals(date, day, hasDns) {
  return [date, num(day.rx) ?? 0, num(day.tx) ?? 0, hasDns ? num(day.dns) ?? 0 : null];
}
function load(raw) {
  raw = obj(raw);
  if (raw.schema !== 2 && raw.v === 1) raw = upgrade(raw);
  const r = obj(raw.router), w = obj(raw.wan), lat = obj(w.latency_ms), you = raw.you && typeof raw.you === 'object' ? { ip: str(raw.you.ip), mac: str(raw.you.mac) && mac(raw.you.mac) } : null;
  const segments = arr(obj(raw.lan).segments).map(obj), lanSeg = segments.find(s => s.role === 'lan' && s.ip4) || segments.find(s => s.ip4) || segments[0] || {}, ct = obj(r.conntrack), h = obj(raw.history);
  const q = obj(raw.dns), qt = obj(q.today), ab = raw.adblock && typeof raw.adblock === 'object' ? raw.adblock : null;
  const D = {
    schema: 2, version: str(raw.version), ts: num(raw.ts) || Math.floor(Date.now() / 1000), interval_s: num(raw.interval_s), you,
    router: { model: str(r.model), soc: str(r.soc), firmware: str(r.firmware), kernel: str(r.kernel), hostname: str(r.hostname), uptime_s: num(r.uptime_s),
      cpu_pct: num(r.cpu_pct), load1: num(r.load1), temp_c: num(r.temp_c), mem_total_bytes: num(r.mem_total_bytes), mem_avail_bytes: num(r.mem_avail_bytes),
      conntrack: { count: num(ct.count), max: num(ct.max) }, cpu_hist: nums(r.cpu_hist), mem_hist: nums(r.mem_hist),
      storage: arr(r.storage).map(obj).map(s => ({ role: str(s.role), path: str(s.path), tier: str(s.tier), mode: str(s.mode), history_days: num(s.history_days), fallback: !!s.fallback, total_bytes: num(s.total_bytes), free_bytes: num(s.free_bytes) })),
      self: obj(r.self), lan_ip: str(lanSeg.ip4) },
    wan: { ifname: str(w.ifname), phys_ifname: str(w.phys_ifname), proto: str(w.proto), up: w.up == null ? null : !!w.up, since: num(w.since), ip4: str(w.ip4), ip6: str(w.ip6),
      prefix6: str(w.prefix6), peer: str(w.peer), isp: str(w.isp), home_cc: str(w.home_cc), down_bps: num(w.down_bps), up_bps: num(w.up_bps), today_rx_bytes: num(w.today_rx_bytes),
      today_tx_bytes: num(w.today_tx_bytes), spark_down_mbps: nums(w.spark_down_mbps), latency_ms: { cloudflare: num(lat.cloudflare), google: num(lat.google), isp: num(lat.isp) } },
    segments,
    radios: arr(raw.radios).map(obj).map(x => { const bss = arr(x.bss).map(obj);
      const ws = Array.isArray(x.widths_mhz) ? x.widths_mhz.map(Number).filter(n => n > 0) : null;
      return { id: str(x.id), phy: str(x.phy), band: band(x.band), channel: num(x.channel), freq_mhz: num(x.freq_mhz), width_mhz: num(x.width_mhz), widths_mhz: ws && ws.length ? ws : null, txpower_dbm: num(x.txpower_dbm),
        noise_dbm: num(x.noise_dbm), standard: str(x.standard), mesh: x.mesh === true, wifi_tx_bps: num(x.wifi_tx_bps), bss, ssid: str((bss.find(b => b.ssid && !b.hidden) || bss[0] || {}).ssid),
        // (an access point's: its id; one with an id that is not one is left out, not taken for this box's)
        node: x.node == null ? null : AP_ID.test(str(x.node) || '') ? x.node : false, busy_pct: num(x.busy_pct) != null && x.busy_pct >= 0 && x.busy_pct <= 100 ? x.busy_pct : null }; })
      .filter(x => x.band && x.node !== false),
    retry_hist: obj(obj(raw.wifi_health).retry_hist),
    dns: { source: str(q.source), logging: q.logging == null ? null : !!q.logging, apps: arr(q.apps),
      upstream: (u => u && ['google', 'cloudflare', 'isp', 'custom'].includes(u.provider) ? { provider: u.provider, editable: u.editable === true } : null)(q.upstream && typeof q.upstream === 'object' && !Array.isArray(q.upstream) ? q.upstream : null),
      today: { queries: num(qt.queries) || 0, cached: num(qt.cached) || 0, forwarded: num(qt.forwarded) || 0, failed: num(qt.failed) || 0, blocked: num(qt.blocked) } },
    adblock: ab && { on: !!ab.on, managed: ab.managed !== false, count: num(ab.count) || 0, updated: num(ab.updated), busy: !!ab.busy, msg: str(ab.msg),
      allow: arr(ab.allow), deny: arr(ab.deny), top: arr(ab.top), blocked_today: num(ab.blocked_today) || 0,
      engine: str(ab.engine) || 'hosts', lists: arr(ab.lists).filter(x => typeof x === 'string'), link: str(ab.link), extra_list: ab.extra_list === true, rss: num(ab.rss_bytes),
      adguard: ab.adguard && typeof ab.adguard === 'object' ? { can: !!ab.adguard.can, why: str(ab.adguard.why), download: num(ab.adguard.download_bytes), installed: num(ab.adguard.installed_bytes), free: num(ab.adguard.free_bytes), mem: num(ab.adguard.mem_bytes), memFree: num(ab.adguard.mem_free_bytes), memNeed: num(ab.adguard.mem_need_bytes) || 125829120 } : null },
    feed: arr(raw.feed), days: arr(raw.days),
    events: arr(raw.events).filter(e => Array.isArray(e) && num(e[0]) != null && str(e[1]) && str(e[2])).map(e => { const who = e[1] === 'router' ? 'router' : str(e[1]).toLowerCase(); return { ts: e[0], who, kind: e[2], text: evText(String(e[3] ?? ''), who, obj(raw.setup).topology === 'ap', obj(raw.uplink).kind === 'bridge') }; }),
    history: { h1: series(h.h1), d1: series(h.d1), w1: series(h.w1), m1: series(h.m1),
      totals: Object.fromEntries(Object.entries(obj(h.totals)).map(([k, t]) => [k, { rx_bytes: num(obj(t).rx_bytes) || 0, tx_bytes: num(obj(t).tx_bytes) || 0, wifi_bytes: num(obj(t).wifi_bytes), span_s: num(obj(t).span_s) || 0 }])) },
    // access point (setup.topology 'ap'): another router has the internet link. wan then holds what
    // passed through this box, and uplink says where to (docs/schema.md "Access point")
    ap: obj(raw.setup).topology === 'ap',
    // bridge: a modem passing the line through to another router (uplink.kind 'bridge'); counted at its line port
    bridge: obj(raw.setup).topology === 'ap' && obj(raw.uplink).kind === 'bridge',
    uplink: (u => u && { ifname: str(u.ifname), kind: str(u.kind), shared: u.shared === true, counted: str(u.counted), ip4: str(u.ip4), gateway_ip4: str(u.gateway_ip4), gateway_mac: str(u.gateway_mac) && mac(u.gateway_mac),
      latency_ms: num(u.latency_ms) })(raw.uplink && typeof raw.uplink === 'object' && !Array.isArray(raw.uplink) ? raw.uplink : null),
    // absent: finding them is switched off; {} (an empty Lua table) or []: none found
    lookouts: raw.lookouts && typeof raw.lookouts === 'object' ? lookouts(raw.lookouts, raw.ts) : null,
    lookouts_more: raw.lookouts && Number.isInteger(raw.lookouts_more) && raw.lookouts_more > 0 ? Math.min(raw.lookouts_more, 64) : 0,
    lookouts_unlisted: raw.lookouts && raw.lookouts_unlisted && typeof raw.lookouts_unlisted === 'object' ? lookouts(raw.lookouts_unlisted, raw.ts, 8, false) : [],
    lookouts_missing: raw.lookouts && raw.lookouts_missing && typeof raw.lookouts_missing === 'object' ? missingOf(raw.lookouts_missing, raw.ts) : [],
    nodes: nodesOf(raw.nodes), roaming: roamingOf(raw.roaming),
    feeding: raw.feeding && raw.feeding.paired === true ? { paired: true, router: str(raw.feeding.router) && peerHome(raw.feeding.router) ? raw.feeding.router : null, last: num(raw.feeding.last) } : null,
    sync: syncOf(raw.sync), setup: obj(raw.setup), health: arr(raw.health).map(obj).filter(x => str(x.id) && str(x.text)), ssh_guard: sshGuard(obj(raw.vendor).ssh_guard)
  };
  D.isp = D.wan.isp;
  // this box's radios; the access points' (radios[].node) apart, by access point
  D.apRadios = D.radios.filter(x => x.node); D.radios = D.radios.filter(x => !x.node);
  D.nodes.forEach(n => n.ts = D.ts);
  // every other box with an access point's role: kind ap, or one the owner named (an ap_id) whatever it says it is
  D.aps = D.nodes.filter(n => !n.self && (n.kind === 'ap' || n.ap_id));
  D.nodeByMac = {}; D.nodes.forEach(n => { if (!n.self && n.mac) D.nodeByMac[n.mac] = n; });
  D.nodeById = {}; D.nodes.forEach(n => { D.nodeById[n.id] = n; if (n.ap_id && !D.nodeById[n.ap_id]) D.nodeById[n.ap_id] = n; });
  D.devices = arr(raw.devices).map(obj).filter(x => str(x.mac)).map(x => device(x, true, you));
  D.offline = arr(raw.offline).map(obj).filter(x => str(x.mac)).map(x => device({ ...x, link: null }, false, you));
  D.byMac = {}; D.devices.concat(D.offline).forEach(d => D.byMac[d.mac] = d);
  D.performance = obj(raw.features).performance !== false;
  const feat = obj(raw.features).per_device_domains;
  D.sites = typeof feat === 'boolean' ? feat : D.devices.some(d => d.domains != null);
  caps(raw, D);
  D.vpn = D.has('vpn') ? vpnOf(raw.vpn) || { max: 4, other: false, conns: [] } : null;
  return D;
}

/* ---------- insights (op=ins) and older days on USB or in the cloud ---------- */
const CALL = () => (typeof window !== 'undefined' ? window : globalThis).LOOKOUT_CALL;
const ins = { data: null, err: '', at: 0, rev: null, revMap: false };
let insBusy = null, insEpoch = 0;
ins.load = (o = {}) => {
  if (insBusy) return insBusy;
  const wantMap = !!o.map, epoch = insEpoch;
  if (ins.data && (!wantMap || ins.revMap) && Date.now() - ins.at < (o.maxAge || 0)) return Promise.resolve(ins);
  const C = CALL();
  const rev = ins.data && ins.revMap === wantMap ? ins.rev : null;
  return insBusy = C.call('x', 'ins', null, wantMap ? { map: 1 } : null, { rev, onRev: r => { if (epoch !== insEpoch) return; ins.rev = r; ins.revMap = wantMap; } })
    .then(j => { if (epoch !== insEpoch) return; if (j !== null) ins.data = obj(j); ins.err = ''; },
      f => { if (epoch === insEpoch && f.kind !== 'auth') ins.err = f.code === 'no insights yet' ? 'none' : C.say(f); })
    .then(() => { if (epoch === insEpoch) { ins.at = Date.now(); insBusy = null; } return ins; });
};
// Local ranges work without either remote endpoint. Shorter retention can
// still use the router's database or the hosted history service for a year.
const localDays = () => obj(ins.data).local_days || 0;
ins.available = (n, source) => n <= 35 || n <= localDays() || !!(source && !source.local);
const HC = { hello: null, hat: 0, days: null, from: '', dat: 0, src: '' };
const isHello = j => j && typeof j.n === 'number';
const cloud = (q, query) => { const C = CALL();
  return (HC.src === 'router' ? C.call('x', q, null, query) : C.call('lt', q, null, query))
    .catch(f => { throw f.kind === 'auth' ? f : new C.Failure('refused', HC.src !== 'router' && f.status === 403 ? 'cloud_signin' : 'cloud_down'); }); };
ins.hello = () => {
  if (localDays() >= 365) return Promise.resolve({ local: true });
  if (HC.hello && Date.now() - HC.hat < 600e3) return HC.hello; HC.hat = Date.now();
  const C = CALL();
  const lk = typeof window !== 'undefined' ? window.LK : null;
  const d = lk && lk.D ? lk.D() : null;
  const skipRouter = !!(d && d.sync && !d.sync.on);
  const tryLt = () => C.call('lt', 'hello').then(j => { if (!isHello(j)) return false; HC.src = 'lt'; return j; }).catch(() => false);
  if (skipRouter) return HC.hello = tryLt();
  return HC.hello = C.call('x', 'history_hello').then(j => { if (!isHello(j)) throw 0; HC.src = 'router'; return j; })
    .catch(tryLt);
};
async function older(from, archive, remote) {
  const local = { days: {}, out: [] };
  if (archive) {
    let cursor = from;
    const epoch = insEpoch;
    do {
      const page = await CALL().call('x', 'ins_archive', null, { from: cursor });
      if (epoch !== insEpoch) return local;
      Object.assign(local.days, obj(page.days));
      local.out.push(...arr(page.out));
      cursor = page.next;
    } while (cursor);
  }
  if (!remote) return local;
  const h = await cloud(HC.src === 'router' ? 'history' : 'days', { from });
  return archive ? ins.merge(local, h) : h;
}
const dateKey = d => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
const rangeStart = (n, t) => new Date(t.getFullYear(), t.getMonth(), t.getDate() - (n - 1));
ins.days = n => {
  const from = dateKey(rangeStart(n, new Date()));
  const archive = !!obj(ins.data).archive, remote = n > localDays();
  const source = [archive, remote, localDays()].join('/');
  if (HC.days && HC.source === source && HC.from <= from && Date.now() - HC.dat < 600e3) return HC.days;
  HC.from = from; HC.dat = Date.now(); HC.source = source;
  const pending = older(from, archive, remote).catch(e => { if (HC.days === pending) HC.days = null; throw e; });
  return HC.days = pending;
};
ins.clear = () => {
  insEpoch++; insBusy = null;
  ins.data = ins.rev = HC.days = HC.hello = null;
  ins.at = 0; ins.err = '';
};
// Both views can change range or be cleared while a page is in flight.
ins.refresh = async (view, opts, range) => {
  if (view.busy) return false;
  view.busy = true;
  const epoch = insEpoch;
  await ins.load(opts);
  if (epoch !== insEpoch) return false;
  view.data = ins.data; view.err = ins.err;
  const source = await ins.hello();
  if (epoch !== insEpoch) return false;
  view.source = source;
  let n;
  do {
    n = range();
    if (n <= 35 || !ins.available(n, source)) break;
    try {
      const h = await ins.days(n);
      if (epoch !== insEpoch) return false;
      view.hist = h; view.hn = n; view.herr = '';
    } catch (f) {
      if (epoch !== insEpoch) return false;
      view.hist = null; view.herr = CALL().say(f);
    }
  } while (range() !== n);
  view.busy = false; view.at = Date.now();
  return true;
};
ins.clearView = view => {
  view.busy = false; view.at = 0; view.sig = view.herr = '';
  view.data = view.source = view.hist = view.dev = null;
};
ins.merge = (X, h) => {
  if (!X || !h) return X;
  const days = Object.assign({}, obj(h.days), obj(X.days)), seen = new Set(arr(X.out).map(o => o[0] + '|' + o[2]));
  const out = arr(h.out).filter(o => Array.isArray(o) && !seen.has(o[0] + '|' + o[2])).concat(arr(X.out)).sort((a, b) => a[0] - b[0]);
  return Object.assign({}, X, { days, out });
};
// A cached year can serve shorter ranges. Keep device menus and downloads
// within the same calendar dates as the chart, without changing the cache.
ins.range = (view, n, today = new Date()) => {
  const data = ins.merge(view.data, n > 35 && view.hist);
  if (!data || !n) return data;
  const start = rangeStart(n, today), from = dateKey(start), to = dateKey(today);
  const days = Object.fromEntries(Object.entries(obj(data.days)).filter(([day]) => day >= from && day <= to));
  const out = arr(data.out).filter(o => o[1] > start.getTime() / 1000 && o[0] <= today.getTime() / 1000);
  return { ...data, days, out };
};
ins.status = (view, n) => {
  if (!(n > 35)) return '';
  if (view.herr) return view.herr + ' Showing recent days only.';
  return !view.hist || view.hn < n ? 'Loading older days…' : '';
};

/* ---------- updates: api/x?op=update (lib/lookout/update.lua view()) and this browser's choices ----------
   update(raw, ui) -> { status: ok|error|never|dev, current, latest, newer, auto, notes, more, command, link,
     checked, tried, missing (notes that could not be loaded), badge (show the header's "Update available":
     newer and not skipped here), updated ({ from, notes } once after this install moved past the version
     this browser last saw; null otherwise), seen (what this browser should remember now: the installed
     version, or null to leave it), install: { can (show "Update now"), why, job (the running or last
     "Update now": { done, ok, from, to, steps, error, reason, rolledBack, tail } or null) } }
   ui: { updSkip, updSeen } from lookout_ui. Release notes are remote text: only strings pass, capped here
   again (the router caps them too), and the page escapes every one. */
const VER = /^\d+\.\d+\.\d+$/;
const vcmp = (a, b) => { const x = a.split('.').map(Number), y = b.split('.').map(Number); for (let i = 0; i < 3; i++) if (x[i] !== y[i]) return x[i] < y[i] ? -1 : 1; return 0; };
const txt = (s, n = 400) => typeof s === 'string' && s.trim() ? s.trim().slice(0, n) : null;
const rel = r => { r = obj(r); if (!VER.test(r.version || '')) return null;
  const sections = arr(r.sections).slice(0, 12).map(s => { s = obj(s); return { h: txt(s.h, 80), p: txt(s.p), items: arr(s.items).map(i => txt(i)).filter(Boolean).slice(0, 12) }; })
    .filter(s => s.items.length || s.p);
  return { version: r.version, title: txt(r.title, 120), intro: txt(r.intro), sections, more: num(r.more) && r.more > 0 ? Math.floor(r.more) : 0 }; };
const rels = l => arr(l).map(rel).filter(Boolean).slice(0, 6);
const STEP = ['pending', 'running', 'ok', 'failed', 'skipped'];
function ujob(j) {
  j = obj(j); if (!VER.test(j.to || '') || !VER.test(j.from || '')) return null;
  return { id: txt(j.id, 64), done: !!j.done, ok: j.ok === true, from: j.from, to: j.to, error: txt(j.error, 40), reason: txt(j.reason, 300),
    rolledBack: j.rolled_back === true, t1: num(j.t1) ? j.t1 : null,
    steps: arr(j.steps).slice(0, 8).map(s => { s = obj(s); return { id: txt(s.id, 20), text: txt(s.text, 80) || '', status: STEP.includes(s.status) ? s.status : 'pending', detail: txt(s.detail, 200), tech: txt(s.tech, 300) }; }),
    tail: arr(j.tail).map(x => txt(x, 200)).filter(Boolean).slice(-15) };
}
function update(raw, ui) {
  const d = obj(raw), u = obj(ui), current = VER.test(d.current || '') ? d.current : 'dev';
  const status = current === 'dev' ? 'dev' : ['ok', 'error', 'never'].includes(d.status) ? d.status : 'never';
  const latest = VER.test(d.latest || '') ? d.latest : null, newer = !!(d.newer && latest && current !== 'dev' && vcmp(latest, current) > 0);
  const notes = newer ? rels(d.notes).filter(r => vcmp(r.version, current) > 0) : [];
  const link = typeof d.link === 'string' && /^https:\/\/github\.com\/TheRohit\/lookout\/releases(\/tag\/v\d+\.\d+\.\d+)?$/.test(d.link) ? d.link : 'https://github.com/TheRohit/lookout/releases';
  const seenOk = VER.test(u.updSeen || ''), moved = current !== 'dev' && seenOk && vcmp(current, u.updSeen) > 0;
  const was = obj(d.was);
  return { status, current, latest, newer, auto: d.auto !== false, notes, more: newer && num(d.more) && d.more > 0 ? Math.floor(d.more) : 0,
    command: typeof d.command === 'string' && d.command.length < 200 ? d.command : 'wget -qO- https://lookout.rohitm.dev/install.sh | sh', link,
    checked: num(d.checked) ? d.checked : null, tried: num(d.tried) ? d.tried : null, missing: newer && !notes.length,
    badge: newer && u.updSkip !== latest,
    updated: moved ? { from: u.updSeen, notes: rels(was.notes).filter(r => vcmp(r.version, current) <= 0 && vcmp(r.version, u.updSeen) > 0) } : null,
    seen: current !== 'dev' && (!seenOk || vcmp(current, u.updSeen) < 0) ? current : null,
    install: { can: !!(obj(d.install).can && newer), why: txt(obj(d.install).why, 20), job: ujob(obj(d.install).job) } };
}

/* ---------- using now: pick what is driving a device's live traffic ---------- */
const USING_HEAVY = [
  ['Speedtest', 'Running a speed test on'], ['Netflix', 'Streaming'], ['YouTube', 'Watching'], ['Prime Video', 'Streaming'], ['JioHotstar', 'Streaming'],
  ['Disney+', 'Streaming'], ['SonyLIV', 'Streaming'], ['ZEE5', 'Streaming'], ['Apple TV', 'Streaming'], ['Twitch', 'Watching'], ['Crunchyroll', 'Streaming'], ['Vimeo', 'Watching'],
  ['TorBox', 'Streaming via'], ['Real-Debrid', 'Streaming via'], ['AllDebrid', 'Streaming via'], ['Premiumize', 'Streaming via'],
  ['Steam', 'Downloading from'], ['Epic Games', 'Downloading from'], ['Xbox', 'Downloading from'], ['PlayStation', 'Gaming on'], ['Battle.net', 'Downloading from'],
  ['EA', 'Downloading from'], ['Ubisoft', 'Downloading from'], ['GeForce NOW', 'Cloud gaming on'], ['App Store', 'Downloading from'],
  ['Riot Games', 'Playing'], ['BGMI', 'Playing'], ['Call of Duty', 'Playing'], ['Roblox', 'Playing'], ['Minecraft', 'Playing'], ['Free Fire', 'Playing'], ['Supercell', 'Playing'],
  ['Spotify', 'Listening on'], ['Apple Music', 'Listening on'], ['JioSaavn', 'Listening on'], ['SoundCloud', 'Listening on'],
  ['Zoom', 'On a call in'], ['Google Meet', 'On a call in'], ['Teams', 'On a call in'], ['Discord', 'On'], ['Instagram', 'Scrolling'], ['TikTok', 'Scrolling'],
  ['iCloud', 'Syncing with'], ['OneDrive', 'Syncing with'], ['Google Drive', 'Syncing with'], ['Dropbox', 'Syncing with']
];
const HEAVY_VERB = Object.fromEntries(USING_HEAVY);
const HEAVY_RANK = Object.fromEntries(USING_HEAVY.map(([n], i) => [n, i]));
const NEEDS_MEDIA = new Set([
  'Netflix', 'YouTube', 'Prime Video', 'Disney+', 'Apple TV', 'Twitch', 'Vimeo',
  'Apple Music', 'Steam', 'TorBox'
]);
const MEDIA_FLOW = {
  Netflix: /(^|\.)nflxvideo\.net$/i,
  YouTube: /^r+\d.*\.googlevideo\.com$/i,
  'Prime Video': /(^|\.)(aiv-cdn|aiv-delivery|pv-cdn)\.net$/i,
  'Disney+': /(^|\.)dssott\.com$/i,
  'Apple TV': /^(?:(?:vod|hls)[-.].*\.tv\.apple\.com|hls\.itunes\.apple\.com)$/i,
  Twitch: /(^|\.)(ttvnw|live-video)\.net$/i,
  Vimeo: /(^|\.)vimeocdn\.com$/i,
  'Apple Music': /(^|\.)(aod|aod-ssl|audio-ssl|mvod)\.itunes\.apple\.com$/i,
  Steam: /(^|\.)(steamcontent\.com|steampipe\.akamaized\.net)$/i,
  TorBox: /(^|\.)tb-cdn\.(pw|io)$/i
};
const USING_PLUMBING = /(^|\.)(akadns|akamaiedge|akamai|akamaized|edgekey|edgesuite|cloudfront|amazonaws|cloudflare|fastly|azureedge|trafficmanager|googleusercontent|1e100|gvt1|gvt2)\.(net|com)$/i;

function usingLead(d, opts = {}) {
  const u = d && d.using;
  if (!u || typeof u !== 'object') return null;
  const down = num(d.down_bps) ? d.down_bps : 0;
  if (down < 1e6) return null;
  const rates = opts.flowBytes && Array.isArray(u.rates) ? u.rates.filter(r => Array.isArray(r) && r.length >= 4 && num(r[2])) : [];
  if (rates.length) {
    const byDn = [...rates].sort((a, b) => b[2] - a[2]);
    const top = byDn[0];
    if (top[2] < 5e5 || top[2] < down * 0.35) return null;
    if (top[1] === 'app') return { kind: 'app', name: top[0], verb: HEAVY_VERB[top[0]] || 'Pulling from', bps: top[2], measured: true };
    if (top[1] === 'site') return USING_PLUMBING.test(top[0]) ? null : { kind: 'site', name: top[0], verb: 'Pulling from', bps: top[2], measured: true };
    if (top[1] === 'ip' && u.p2p) return { kind: 'p2p', name: '', verb: '', bps: top[2], measured: true };
    return null;
  }
  const now = num(opts.now) ? opts.now : Date.now() / 1000;
  let hasMediaInfo = false;
  const mediaSet = new Set();
  if (Array.isArray(u.media)) {
    hasMediaInfo = true;
    for (const m of u.media) if (typeof m === 'string') mediaSet.add(m);
  } else if (Array.isArray(d.flows) && d.flows.length) {
    hasMediaInfo = true;
    for (const f of d.flows) {
      const app = f && f[4], rx = app && MEDIA_FLOW[app];
      if (rx && typeof f[0] === 'string' && rx.test(f[0])) mediaSet.add(app);
    }
  }
  const freshApp = new Set();
  for (const f of arr(u.fresh)) {
    if (Array.isArray(f) && typeof f[0] === 'string' && f[1] === 'app') freshApp.add(f[0]);
  }
  const cands = [];
  for (const a of arr(u.apps)) {
    if (!Array.isArray(a) || !HEAVY_VERB[a[0]]) continue;
    const name = a[0], conns = a[1] || 0, ts = a[2] || 0, bg = !!a[3];
    if (!(conns > 0 || (!bg && now - ts < 300))) continue;
    if (hasMediaInfo && NEEDS_MEDIA.has(name) && !mediaSet.has(name)) continue;
    cands.push({ name, media: mediaSet.has(name) ? 1 : 0, fresh: freshApp.has(name) ? 1 : 0, open: conns > 0 ? 1 : 0, rank: HEAVY_RANK[name] });
  }
  cands.sort((a, b) => b.media - a.media || b.fresh - a.fresh || b.open - a.open || a.rank - b.rank);
  if (cands.length) {
    const w = cands[0];
    return { kind: 'app', name: w.name, verb: HEAVY_VERB[w.name], bps: down, measured: false };
  }
  if (u.p2p) return { kind: 'p2p', name: '', verb: '', bps: down, measured: false };
  return null;
}

// Keep one minute of real, paired readings in the open dashboard only.
function sampleRates(previous, d, ts) {
  if (d.private || d.offline || !Number.isFinite(ts)) return [];
  const points = previous.filter(p => p.ts < ts && p.ts >= ts - 60);
  const valid = n => Number.isFinite(n) && n >= 0 ? n : null;
  const down = valid(d.down_bps), up = valid(d.up_bps);
  points.push({ ts, down, up });
  return points;
}

// The port belongs to the parent. Stop if a partial snapshot loses a node.
function upstreamAps(node, byId) {
  const seen = new Set([node]), hops = [];
  while (node?.parent) {
    const { node: id, port } = node.parent;
    node = byId[id];
    if (!node || node.self || seen.has(node)) break;
    seen.add(node);
    hops.push({ node, port });
  }
  return hops;
}

function filterRecords(records, query, sort) {
  const term = query.trim().toLowerCase();
  const rows = term ? records.filter(r => [r.name, r.app, r.ip, r.proto, r.port, r.text]
    .some(v => v != null && String(v).toLowerCase().includes(term))) : records.slice();
  const name = r => r.name || r.text || '';
  const alpha = (a, b) => name(a).localeCompare(name(b), undefined, { numeric: true, sensitivity: 'base' });
  if (sort === 'name') return rows.sort(alpha);
  if (sort === 'newest' || sort === 'oldest') return rows.sort((a, b) => (a.ts - b.ts) * (sort === 'newest' ? -1 : 1));
  if (['bytes', 'queries', 'connections'].includes(sort)) {
    return rows.sort((a, b) => (b[sort] ?? -1) - (a[sort] ?? -1) || alpha(a, b));
  }
  return rows;
}

// Merge the router event ring with longer-lived moves without inventing a new join.
function deviceLog(d, events, nodeName) {
  const rows = events.filter(e => e.who === d.mac);
  for (const [ts, from, to] of d.roams) {
    if (!rows.some(e => e.kind === 'roam' && Math.abs(ts - e.ts) <= 45 && !e.move))
      rows.push({ ts, kind: 'roam', move: true, text: `Moved from ${nodeName(from)} to ${nodeName(to)}.` });
  }
  return rows.sort((a, b) => b.ts - a.ts);
}

// A day may predate site lists or measured app bytes. Missing counts stay unknown.
function deviceActivity(days, kind) {
  const groups = new Map(), samples = [];
  function add(name, field, n) {
    if (!name || !Number.isFinite(n)) return;
    if (!groups.has(name)) groups.set(name, { name });
    const row = groups.get(name);
    row[field] = (row[field] || 0) + n;
  }
  for (const d of days) {
    if (kind === 'apps' || kind === 'domains') {
      for (const [name, n] of Object.entries((kind === 'apps' ? d.app : d.dom) || {})) add(name, 'queries', n);
      if (kind === 'apps') for (const [name, n] of Object.entries(d.ab || {})) add(name, 'bytes', n);
    } else for (const f of arr(d.flw)) {
      if (!Array.isArray(f) || f.length < 8) continue;
      const [ts, app, host, address, proto, port, rx, tx] = f;
      const ip = d.dst2 && !d.remote_flows ? '' : address;
      if (kind === 'destinations') add(ip || host, 'bytes', rx + tx);
      else samples.push({ ts, name: host || ip, ip, app, proto, port, bytes: rx + tx });
    }
  }
  return kind === 'flows' ? samples.sort((a, b) => b.ts - a.ts)
    : [...groups.values()].sort((a, b) => (b.bytes || 0) - (a.bytes || 0) || (b.queries || 0) - (a.queries || 0));
}

/* ---------- the state document's delta (docs/schema.md "Only what changed") ----------
   The router can send what changed since the document the page holds instead of the whole document.
   stateId(doc)          "<ts>-<router.uptime_s>", '' for a document without both
   applyDelta(doc, d)    the next document, or null when d does not start from doc, is not a delta
                         this page understands, or does not lead where it says (the page then asks
                         for the whole document). doc is left as it was; what did not change is shared.
   d: { delta: 1, from, to, set: { key: value }, del: [key], merge: { key: { member: value } },
        lists: { devices | offline: { order: [mac], set: { mac: device }, merge: { mac: { field: value } },
                                      sub: { mac: { field: { member | place: value } } } } } } */
const stateId = r => r && Number.isInteger(r.ts) && r.router && Number.isInteger(r.router.uptime_s) ? r.ts + '-' + r.router.uptime_s : '';
function applyDelta(doc, d) {
  const plain = v => !!v && typeof v === 'object' && !Array.isArray(v);
  const own = (o, k) => Object.prototype.hasOwnProperty.call(o, k);
  if (!plain(doc) || !plain(d) || d.delta !== 1 || typeof d.from !== 'string' || !d.from || d.from !== stateId(doc)) return null;
  for (const part of ['set', 'merge', 'lists']) if (d[part] !== undefined && (!plain(d[part]) || own(d[part], '__proto__'))) return null;
  const next = { ...doc };
  for (const k of Object.keys(d.set || {})) next[k] = d.set[k];
  for (const k of Object.keys(d.merge || {})) {
    if (!plain(next[k]) || !plain(d.merge[k]) || own(d.merge[k], '__proto__')) return null;
    next[k] = { ...next[k], ...d.merge[k] };
  }
  for (const k of Object.keys(d.lists || {})) {
    const l = d.lists[k], cur = next[k];
    if (!plain(l) || !Array.isArray(cur) || (l.order !== undefined && !Array.isArray(l.order))) return null;
    // set: members whole. merge: a member's fields. sub: the members of a member's object fields,
    // or the elements of its list fields.
    const part = n => l[n] === undefined ? {} : plain(l[n]) && !own(l[n], '__proto__') ? l[n] : null;
    const set = part('set'), merge = part('merge'), sub = part('sub');
    if (!set || !merge || !sub) return null;
    const by = new Map();
    for (const x of cur) { if (!plain(x) || typeof x.mac !== 'string') return null; by.set(x.mac, x); }
    const out = [], seen = new Set();
    for (const m of l.order || cur.map(x => x.mac)) {
      let x = typeof m === 'string' && own(set, m) ? set[m] : by.get(m);
      if (!plain(x)) return null;   // a member the page neither holds nor was sent
      if (own(merge, m)) {
        if (!plain(merge[m]) || own(merge[m], '__proto__')) return null;
        x = { ...x, ...merge[m] };
      }
      if (own(sub, m)) {
        if (!plain(sub[m]) || own(sub[m], '__proto__')) return null;
        x = { ...x };
        for (const f of Object.keys(sub[m])) {
          const p = sub[m][f];
          if (!plain(p) || own(p, '__proto__')) return null;
          if (Array.isArray(x[f])) {
            // a list: elements by their place, which the list must have
            const a = x[f].slice();
            for (const i of Object.keys(p)) { if (!/^(0|[1-9]\d*)$/.test(i) || +i >= a.length) return null; a[+i] = p[i]; }
            x[f] = a;
          } else if (plain(x[f])) x[f] = { ...x[f], ...p };
          else return null;
        }
      }
      seen.add(m);
      out.push(x);
    }
    // a piece for a member that is not in the list: this is not the document the delta was made from
    for (const m of Object.keys(merge)) if (!seen.has(m)) return null;
    for (const m of Object.keys(sub)) if (!seen.has(m)) return null;
    next[k] = out;
  }
  if (d.del !== undefined) { if (!Array.isArray(d.del)) return null; for (const k of d.del) delete next[k]; }
  return stateId(next) === d.to ? next : null;
}

(typeof window !== 'undefined' ? window : globalThis).LOOKOUT_MODEL = { stateId, applyDelta, agoW, sampleRates, upstreamAps, filterRecords, deviceLog, deviceActivity, load, upgrade, WHY, ins, fastLinks, goodSignals, wifiSummary, filterDevices, deviceCSVRow, filterFlows, dayTotals, peerHome, peerText, peerKeep, peerAction, peerToast, apCheck, apState, apFeed, apShares, nodeKey, apCanHost, feederLine, feedingLine, apPick, apFix, apNeed, apOrder, apBad, apSpan, apClash, apChanFix, apChanFixes, apLooks, apOui, apHint, yourAps, yourAp, roamRuns, update, vcmp, vpnParse, vpnSummary, vpnSkipped, vpnName, vpnState, vpnDev, vpnOrder, vpnCuts, vpnFwdNote, VPN_ERR, usingLead, USING_PLUMBING, NEEDS_MEDIA };
})();
