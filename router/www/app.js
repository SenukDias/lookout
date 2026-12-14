/* lookout UI: renders /api/x?op=state, refreshes every 2 s. The state document is read only by
   model.js (LOOKOUT_MODEL.load); everything here works on the view model it returns. */
(() => {
const { $, esc, plural, dkey, ago, toast, copyText, downloadCSV, saveUI: saveKit, setTheme: kitTheme } = window.LOOKOUT_KIT;   // kit.js
const { call, say } = window.LOOKOUT_CALL;   // call.js
const ICON = {
  pc:'<rect x="3" y="4" width="18" height="12" rx="1.5"/><path d="M8 20h8M12 16v4"/>',
  laptop:'<rect x="4" y="5" width="16" height="10" rx="1.5"/><path d="M2 19h20"/>',
  phone:'<rect x="7" y="2.5" width="10" height="19" rx="2.5"/><path d="M11 18.5h2"/>',
  tablet:'<rect x="4.5" y="2.5" width="15" height="19" rx="2"/><path d="M11 18.5h2"/>',
  tv:'<rect x="2.5" y="4" width="19" height="13" rx="1.5"/><path d="M8 21h8"/>',
  iot:'<rect x="7" y="7" width="10" height="10" rx="2"/><path d="M10 3v4M14 3v4M10 17v4M14 17v4M3 10h4M3 14h4M17 10h4M17 14h4"/>',
  unknown:'<circle cx="12" cy="12" r="9"/><path d="M9.5 9.5a2.5 2.5 0 1 1 3.5 2.3c-.6.3-1 .9-1 1.6v.6M12 17h.01"/>',
  radio:'<circle cx="12" cy="12" r="8.5"/><circle cx="12" cy="12" r="3"/>',
  ap:'<rect x="4" y="14" width="16" height="6" rx="2"/><path d="M8 17h.01M8.5 10.5a5 5 0 0 1 7 0M6 8a8.5 8.5 0 0 1 12 0"/>',
  gw:'<rect x="2.5" y="8" width="19" height="8" rx="1.5"/><path d="M6 12h.01M9 12h.01"/>',
  globe:'<circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3c3 3 3 15 0 18M12 3c-3 3-3 15 0 18"/>',
  p2p:'<circle cx="6" cy="6" r="2.5"/><circle cx="18" cy="6" r="2.5"/><circle cx="12" cy="18" r="2.5"/><path d="M8.5 6h7M7.3 8.2l3.4 7.6M16.7 8.2l-3.4 7.6"/>',
  link:'<path d="M10 14a4 4 0 0 0 5.7 0l3-3a4 4 0 0 0-5.7-5.7l-1 1M14 10a4 4 0 0 0-5.7 0l-3 3a4 4 0 0 0 5.7 5.7l1-1"/>',
  eth:'<rect x="3.5" y="5" width="17" height="14" rx="1.5"/><path d="M8 19v-4h8v4M8.5 9.5h.01M12 9.5h.01M15.5 9.5h.01"/>'
};
const INLINE_APPS = {
  DigiCert: { bg: '#00629B', p: 'M12 2 4 5.5v6c0 5 3.4 9.5 8 10.5 4.6-1 8-5.5 8-10.5v-6L12 2zm-1.2 12.8-3.3-3.3 1.4-1.4 1.9 1.9 4.3-4.3 1.4 1.4-5.7 5.7z' },
  Google: { bg: '#4285F4', p: 'M21.8 12.2c0-.7-.1-1.4-.2-2H12v3.8h5.5c-.2 1.2-1 2.3-2 3v2.5h3.2c1.9-1.7 3.1-4.3 3.1-7.3zM12 22c2.7 0 5-.9 6.7-2.4l-3.2-2.5c-.9.6-2.1 1-3.5 1-2.7 0-5-1.8-5.8-4.3H2.9v2.6C4.6 19.7 8 22 12 22zM6.2 13.8c-.2-.6-.3-1.2-.3-1.8s.1-1.2.3-1.8V7.6H2.9C2.3 8.9 2 10.4 2 12s.3 3.1.9 4.4l3.3-2.6zM12 5.9c1.5 0 2.8.5 3.9 1.5l2.9-2.9C17 2.9 14.7 2 12 2 8 2 4.6 4.3 2.9 7.6l3.3 2.6C7 7.7 9.3 5.9 12 5.9z' },
  Apple: { bg: '#111', p: 'M15.4 6.5c-.8 0-2-.9-3.3-.9-1.7 0-3.3 1-4.2 2.5-1.8 3-.5 7.5 1.3 10 .8 1.2 1.8 2.5 3.2 2.5 1.3-.1 1.8-.8 3.3-.8s2 .8 3.3.8c1.4 0 2.2-1.2 3.1-2.4.9-1.4 1.3-2.8 1.4-2.8-.1 0-2.6-1-2.7-4 0-2.5 2-3.7 2.1-3.8-1.2-1.7-3-1.9-3.6-2-1.7-.1-3 .9-3.9.9zm2.8-2.6c.7-.8 1.2-2 1-3.1-1 0-2.2.7-2.9 1.5-.6.7-1.2 1.9-1 3 1.1.1 2.2-.6 2.9-1.4z' },
  Cloudflare: { bg: '#F38020', p: 'M18.2 17.5H6.5a3.5 3.5 0 0 1-.4-7 5.5 5.5 0 0 1 10.6-1.3 4 4 0 0 1 1.5 7.7v.6z' },
  Amazon: { bg: '#FF9900', fg: '#111', p: 'M4 15.5c4.7 3.2 11.1 3.4 15.8.2.5-.3.1-1-.5-.7-4.2 2.4-10.1 2.3-14.6-.4-.6-.4-1.2.4-.7.9zm16.6 1.5c.3-.3 1.4-1.2 1.8-.7.3.5-.1 2.1-.6 2.8-.3.5-.8.2-.6-.3.3-.6.6-1.4.4-1.6-.2-.2-1 .1-1.3.2-.4.1-.5-.2.3-.4zM14.7 13c-.3 0-.6-.2-.7-.5-.4.5-1.1.8-1.9.8-1.4 0-2.3-.9-2.3-2.2 0-1.6 1.4-2.4 3.4-2.4h.7v-.4c0-.9-.6-1.3-1.5-1.3-.7 0-1.3.3-1.5.9l-1.5-.3C9.8 6.4 11 5.6 12.6 5.6c2 0 3.1 1 3.1 2.8v2.9c0 .4.2.7.5.9l-.9.8h-.6zm-.8-3.2h-.6c-1.1 0-1.8.4-1.8 1.2 0 .6.4 1 1.1 1 .8 0 1.3-.5 1.3-1.4v-.8z' },
  GitHub: { bg: '#181717', p: 'M12 2a10 10 0 0 0-3.2 19.5c.5.1.7-.2.7-.5v-1.7c-2.8.6-3.4-1.3-3.4-1.3-.5-1.2-1.1-1.5-1.1-1.5-.9-.6.1-.6.1-.6 1 .1 1.5 1 1.5 1 .9 1.5 2.4 1.1 3 .8.1-.6.4-1.1.6-1.3-2.2-.3-4.6-1.1-4.6-5 0-1.1.4-2 1-2.7-.1-.3-.5-1.3.1-2.7 0 0 .8-.3 2.8 1a9.6 9.6 0 0 1 5 0c1.9-1.3 2.8-1 2.8-1 .5 1.4.2 2.4.1 2.7.7.7 1 1.6 1 2.7 0 3.9-2.4 4.7-4.6 5 .4.3.7.9.7 1.9V21c0 .3.2.6.7.5A10 10 0 0 0 12 2z' },
  Microsoft: { bg: '#2F2F2F', p: 'M2 2h9.5v9.5H2V2zm10.5 0H22v9.5h-9.5V2zM2 12.5h9.5V22H2v-9.5zm10.5 0H22V22h-9.5v-9.5z' },
  'Prime Video': { bg: '#00A8E1', p: 'M6 5h12a2 2 0 0 1 2 2v6a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2zm4.5 2.5v5l4-2.5-4-2.5zM5 17.2c4.4 2.3 9.6 2.3 14 0l.8 1.2c-5 2.6-10.6 2.6-15.6 0l.8-1.2z' },
  Firebase: { bg: '#DD2C00', p: 'M5.8 17.4 8.5 3.6c.2-.8 1.3-.9 1.6-.1l2.4 4.5 2.7-2.6c.6-.6 1.6-.2 1.7.6l1.4 11.4-6.3 3.5c-.4.2-.8.2-1.2 0l-5-3.5z' },
  Vewd: { bg: '#1D4ED8', p: 'M4 6h3.5L12 16.2 16.5 6H20l-6.4 13h-3.2L4 6z' },
  Nuvio: { bg: '#6D28D9', p: 'M5 18V6h3l6.5 7.6V6H19v12h-3L9.5 10.4V18H5z' }
};
const symInit = () => {
  if (document.getElementById('lkSym')) return;
  const defs = Object.keys(ICON).map(k => `<symbol id="lk-i-${k}" viewBox="0 0 24 24">${ICON[k]}</symbol>`).join('')
    + Object.keys(INLINE_APPS).map(k => `<symbol id="lk-d-${k.replace(/[^a-z0-9_-]/gi, '_')}" viewBox="0 0 24 24"><path d="${INLINE_APPS[k].p}"/></symbol>`).join('');
  document.body.insertAdjacentHTML('afterbegin', `<svg id="lkSym" width="0" height="0" style="position:absolute;overflow:hidden" aria-hidden="true"><defs>${defs}</defs></svg>`);
};
const _icoC = new Map(), _icPut = (k, v) => { if (_icoC.size >= 512) _icoC.clear(); _icoC.set(k, v); return v; };
const svgI = (k, s = 20) => { const id = ICON[k] ? k : 'unknown', ck = `i:${id}:${s}`;
  return _icoC.get(ck) || _icPut(ck, `<svg class="li" viewBox="0 0 24 24" width="${s}" height="${s}"><use href="#lk-i-${id}"/></svg>`); };
const APPS = window.LOOKOUT_APPS || {}, BRAND = window.LOOKOUT_BRAND || {};   // icons.js (always shipped); an app missing from it gets coloured initials
const DOM_RULES = [
  [/(?:^|\.)(?:amazonvideo|primevideo|aiv-cdn|aiv-delivery|pv-cdn)\.(?:com|net)$/, 'Prime Video'],
  [/(?:^|\.)(?:amazonaws|awsstatic|aws\.amazon|media-amazon|a2z|amazon)\.(?:com|co\.[a-z]{2}|[a-z]{2})$/, 'Amazon'],
  [/(?:^|\.)(?:crashlytics|firebaseio|firebaseapp|firebaseremoteconfig)\.(?:com|io)$/, 'Firebase'],
  [/(?:^|\.)(?:app-ads-services|app-measurement|googleapis|gstatic|googleusercontent|googlesyndication|googletagmanager|googleadservices|google-analytics|gvt[12]|1e100|google)\.(?:com|net|org|co\.[a-z]{2}|[a-z]{2})$/, 'Google'],
  [/(?:^|\.)(?:googlevideo|youtube|ytimg|youtu)\.(?:com|be)$/, 'YouTube'],
  [/(?:^|\.)(?:icloud|icloud-content)\.com$/, 'iCloud'],
  [/(?:^|\.)(?:ls\.apple|apple|mzstatic|aaplimg|push\.apple|cdn-apple)\.(?:com|net)$/, 'Apple'],
  [/(?:^|\.)(?:cloudflare|cloudflare-dns|cloudflareinsights|workers)\.(?:com|net|dev)$/, 'Cloudflare'],
  [/(?:^|\.)digicert\.com$/, 'DigiCert'],
  [/(?:^|\.)vewd\.(?:com|io|tv)$/, 'Vewd'],
  [/(?:^|\.)nuvio\.(?:tv|com|io)$/, 'Nuvio'],
  [/(?:^|\.)(?:github|githubusercontent|githubassets|github)\.(?:com|io)$/, 'GitHub'],
  [/(?:^|\.)(?:microsoft|msn|live|office|windowsupdate|msftconnecttest|azureedge|trafficmanager)\.(?:com|net)$/, 'Microsoft'],
  [/(?:^|\.)(?:akamaiedge|akamai|akamaized)\.net$/, 'Akamai'],
  [/(?:^|\.)(?:fastly|fastlylb)\.net$/, 'Fastly'],
  [/(?:^|\.)(?:fbcdn|facebook|fbsbx)\.(?:com|net)$/, 'Facebook'],
  [/(?:^|\.)(?:cdninstagram|instagram)\.com$/, 'Instagram'],
  [/(?:^|\.)whatsapp\.(?:net|com)$/, 'WhatsApp'],
  [/(?:^|\.)(?:netflix|nflxvideo)\.(?:com|net)$/, 'Netflix'],
  [/(?:^|\.)(?:spotify|scdn)\.(?:com|co)$/, 'Spotify'],
  [/(?:^|\.)(?:discord|discordapp|discord)\.(?:com|gg)$/, 'Discord'],
  [/(?:^|\.)(?:reddit|redd|redditmedia)\.(?:com|it)$/, 'Reddit'],
  [/(?:^|\.)(?:openai|chatgpt|oaiusercontent)\.com$/, 'ChatGPT'],
  [/(?:^|\.)(?:anthropic\.com|claude\.ai)$/, 'Claude'],
  [/(?:^|\.)(?:steamstatic|steampowered|steamserver)\.(?:com|net)$/, 'Steam'],
  [/(?:^|\.)(?:tiktok|tiktokcdn|tiktokv)\.com$/, 'TikTok'],
  [/(?:^|\.)zoom\.us$/, 'Zoom'],
  [/(?:^|\.)(?:byteoversea|bytedance)\.com$/, 'ByteDance'],
  [/(?:^|\.)playstation\.(?:net|com)$/, 'PlayStation'],
  [/(?:^|\.)xboxlive\.com$/, 'Xbox'],
  [/(?:^|\.)twitch\.tv$/, 'Twitch'],
  [/(?:^|\.)dropbox\.com$/, 'Dropbox'],
  [/(?:^|\.)slack\.com$/, 'Slack'],
];
const FAV_IGNORE_RE = /(?:^|\.)(?:icons\.duckduckgo\.com|s2\.googleusercontent\.com)$/i;
const FAV_KEY = 'lookout_fav_v1', FAV_TTL = 7 * 86400;
const FAV_CACHE = (() => { try { const raw = localStorage.getItem(FAV_KEY); return raw ? JSON.parse(raw) : {}; } catch (e) { return {}; } })();
const favSave = () => {
  try {
    const ks = Object.keys(FAV_CACHE);
    if (ks.length > 256) ks.sort((a, b) => (FAV_CACHE[a].t || 0) - (FAV_CACHE[b].t || 0)).slice(0, ks.length - 200).forEach(k => delete FAV_CACHE[k]);
    localStorage.setItem(FAV_KEY, JSON.stringify(FAV_CACHE));
  } catch (e) {}
};
const favRoot = h => {
  if (!h || typeof h !== 'string') return '';
  const s = h.trim().toLowerCase().replace(/:\d+$/, '').replace(/\.$/, '');
  if (!s || !s.includes('.') || /^\d+\.\d+\.\d+\.\d+$/.test(s) || s.includes(':') || /\.(lan|local|home|arpa|internal|localhost)$/i.test(s) || FAV_IGNORE_RE.test(s)) return '';
  const p = s.split('.');
  if (p.length <= 2) return s;
  const t2 = p.slice(-2).join('.');
  return /^(?:co|org|net|gov|ac)\.[a-z]{2}$|^com\.au$/.test(t2) && p.length >= 3 ? p.slice(-3).join('.') : t2;
};
const appForDomain = h => {
  if (!h || typeof h !== 'string') return null;
  const s = h.trim().toLowerCase().replace(/:\d+$/, '').replace(/\.$/, '');
  if (!s || !s.includes('.') || /^\d+\.\d+\.\d+\.\d+$/.test(s) || s.includes(':')) return null;
  for (let i = 0; i < DOM_RULES.length; i++) if (DOM_RULES[i][0].test(s)) return DOM_RULES[i][1];
  return null;
};
const resolveApp = n => {
  if (APPS[n]) return { k: n, a: APPS[n] };
  if (INLINE_APPS[n]) return { k: n, a: INLINE_APPS[n], sym: true };
  const mapped = appForDomain(n);
  if (mapped && APPS[mapped]) return { k: mapped, a: APPS[mapped] };
  if (mapped && INLINE_APPS[mapped]) return { k: mapped, a: INLINE_APPS[mapped], sym: true };
  return null;
};
const initials = n => { const w = String(n).trim().split(/[\s._-]+/).filter(Boolean); return w.length > 1 ? (w[0][0] + w[1][0]).toUpperCase() : String(n).trim().slice(0, 2).toUpperCase(); };
const initBg = n => { let h = 0; for (const c of String(n)) h = (h * 31 + c.charCodeAt(0)) >>> 0; return `hsl(${h % 360} 46% 46%)`; };
const brandSvg = (b, s) => { const x = BRAND[b]; if (!x) return '';
  const ck = `b:${b}:${s}`; const hit = _icoC.get(ck); if (hit) return hit;
  return _icPut(ck, x.img ? `<img src="${x.img}" width="${s}" height="${s}" alt="" class="bimg" loading="lazy" decoding="async">`
    : `<svg class="brand" viewBox="0 0 24 24" width="${s}" height="${s}" style="fill:${x.c}"><path d="${x.p}"/></svg>`); };
const appLogo = (n, s, onTile) => { const ck = `a:${n}:${s}:${onTile ? 1 : 0}`;
  const hit = _icoC.get(ck); if (hit) return hit;
  const r = resolveApp(n);
  if (!r) return _icPut(ck, `<span class="ltr${onTile ? ' c' : ''}" style="font-size:${Math.round(s * .6)}px">${esc(initials(n))}</span>`);
  const a = r.a;
  if (a.g && window.LOOKOUT_GOOGLE_G) return _icPut(ck, window.LOOKOUT_GOOGLE_G.replace(/SZ/g, s));
  if (a.img) return _icPut(ck, `<img src="${a.img}" width="${s}" height="${s}" alt="" class="bimg" loading="lazy" decoding="async">`);
  if (r.sym) return _icPut(ck, `<svg class="brand" viewBox="0 0 24 24" width="${s}" height="${s}" style="fill:${a.fg || '#fff'}"><use href="#lk-d-${r.k.replace(/[^a-z0-9_-]/gi, '_')}"/></svg>`);
  return _icPut(ck, `<svg class="brand" viewBox="0 0 24 24" width="${s}" height="${s}" style="fill:${a.fg || '#fff'}"><path d="${a.p}"/></svg>`); };
const appTile = (n, s, cls = '') => { const ck = `t:${n}:${s}:${cls}`;
  const hit = _icoC.get(ck); if (hit) return hit;
  const r = resolveApp(n), a = r && r.a;
  const bg = !a ? initBg(n) : a.img ? 'var(--card)' : (a.bg || 'var(--soft)');
  return _icPut(ck, `<span class="atile ${cls} ${a && (a.border || a.img) ? 'bd' : ''}" style="background:${bg}">${appLogo(n, s, true)}</span>`); };
const domTile = (h, s, cls = 'mini') => {
  if (resolveApp(h)) return appTile(h, s, cls);
  const root = favRoot(h);
  if (!root) return `<span class="atile ${cls} soft">${svgI('globe', s)}</span>`;
  const ent = FAV_CACHE[root], now = Math.floor(Date.now() / 1000);
  if (ent && ent.s === 0 && (now - (ent.t || 0)) < FAV_TTL) {
    return `<span class="atile ${cls}" style="background:${initBg(root)}"><span class="ltr c" style="font-size:${Math.round(s * .58)}px">${esc(initials(root))}</span></span>`;
  }
  return `<span class="atile ${cls} bd" style="background:var(--card)"><img class="bimg" data-fav="${esc(root)}" src="https://icons.duckduckgo.com/ip3/${encodeURIComponent(root)}.ico" width="${s}" height="${s}" alt="" loading="lazy" decoding="async"></span>`;
};
document.addEventListener('error', e => {
  const img = e.target;
  if (!img || img.tagName !== 'IMG' || !img.dataset || !img.dataset.fav) return;
  const dom = img.dataset.fav, w = +img.getAttribute('width') || 14;
  FAV_CACHE[dom] = { s: 0, t: Math.floor(Date.now() / 1000) }; favSave();
  const box = img.parentElement;
  if (box && box.classList.contains('atile')) {
    box.classList.remove('bd'); box.style.background = initBg(dom);
    box.innerHTML = `<span class="ltr c" style="font-size:${Math.round(w * .58)}px">${esc(initials(dom))}</span>`;
  }
}, true);
document.addEventListener('load', e => {
  const img = e.target;
  if (!img || img.tagName !== 'IMG' || !img.dataset || !img.dataset.fav) return;
  const dom = img.dataset.fav;
  if (img.naturalWidth <= 1) {
    FAV_CACHE[dom] = { s: 0, t: Math.floor(Date.now() / 1000) }; favSave();
    const w = +img.getAttribute('width') || 14, box = img.parentElement;
    if (box && box.classList.contains('atile')) {
      box.classList.remove('bd'); box.style.background = initBg(dom);
      box.innerHTML = `<span class="ltr c" style="font-size:${Math.round(w * .58)}px">${esc(initials(dom))}</span>`;
    }
    return;
  }
  if (!FAV_CACHE[dom] || FAV_CACHE[dom].s !== 1) { FAV_CACHE[dom] = { s: 1, t: Math.floor(Date.now() / 1000) }; favSave(); }
}, true);

/* ---------- formatting ---------- */
const mbps = bps => { const v = bps / 1e6; return v >= 100 ? v.toFixed(0) : v >= 10 ? v.toFixed(1) : v >= 1 ? v.toFixed(1) : v >= .01 ? v.toFixed(2) : v > 0 ? '<0.01' : '0'; };
const bytes = b => b >= 1e12 ? (b / 1e12).toFixed(2) + ' TB' : b >= 1e9 ? (b / 1e9).toFixed(1) + ' GB' : b >= 1e6 ? (b / 1e6).toFixed(1) + ' MB' : b >= 1e3 ? Math.round(b / 1e3) + ' KB' : b + ' B';
const dur = s => { s = Math.max(0, Math.floor(s)); const d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60);
  return d ? `${d}d ${h}h ${m}m` : h ? `${h}h ${String(m).padStart(2, '0')}m` : `${m}m ${String(s % 60).padStart(2, '0')}s`; };
const clock = ts => new Date(ts * 1000).toTimeString().slice(0, 8);
const isRandom = mac => /^.[26ae]/i.test(mac);
const kb = k => { const v = k / 1000; return v >= 1000 ? (v / 1000).toFixed(1) + ' GB' : v >= 100 ? Math.round(v) + ' MB' : v >= 1 ? v.toFixed(1) + ' MB' : Math.round(k) + ' KB'; };
const num = v => typeof v === 'number' && isFinite(v);
const mbpsOr = v => v == null ? '—' : mbps(v);   // a device with no rate source shows a dash, never 0
const mb = b => kb(b / 1024);                      // bytes, shown the way the kB figures always were
const BANDS = ['5', '2.4', '6'];
const widths = (b, r) => {
  const def = b === '2.4' ? [20, 40] : b === '6' ? [20, 40, 80, 160, 320] : [20, 40, 80, 160];
  const list = r && Array.isArray(r.widths_mhz) && r.widths_mhz.length ? [...r.widths_mhz] : def;
  const cur = r && +r.width_mhz;
  if (cur && !list.includes(cur)) { list.push(cur); list.sort((a, c) => a - c); }
  return list;
};
const CONN = { '5': '5 GHz', '2.4': '2.4 GHz', '6': '6 GHz', wired: 'Wired', up: 'On the main router', unknown: 'Other' };
const connOf = d => away(d) ? 'up' : d.link === 'wifi' ? d.band || 'unknown' : d.link;
const connName = k => k === 'up' ? AWAY() : CONN[k];
const linkTxt = d => away(d) ? AWAY() : d.link === 'wifi' ? `${d.node ? apName(d) + ', ' : ''}${d.held ? 'link unknown' : `${d.band} GHz${d.sig ? `, ${d.sig} dBm` : ''}`}` : d.link === 'wired' ? `Wired${d.node ? `, on ${apName(d)}` : ''}${d.port ? `, port ${d.port}` : ''}` : 'Connection type not known';
const wifiDevs = () => D.devices.filter(d => d.link === 'wifi');
/* Access points that share their devices (nodes[] source ubus): a Wi-Fi device on one carries its id (d.node; null: on
   this box). Their radios are D.apRadios. ownWifi: the devices on this box's own radios. */
const apOf = d => d && d.node ? D.nodeById[d.node] || null : null;
const apName = d => (apOf(d) || {}).name || 'Access point';
const ownWifi = () => wifiDevs().filter(d => !d.node);
// every Wi-Fi device in the home with a reading: this box's and the access points' (a held one's link is not known now)
const homeWifi = () => wifiDevs().filter(d => !d.held);
// where a device's signal is measured, for a tip: "on Upstairs" (nothing for this box's own when no access point shares)
const onWhere = d => d.node ? `on ${apName(d)}` : liveAps().length ? `on the ${BOX()}` : '';
const feedAps = () => D.aps.filter(PM.apShares);
// the ones with something to show: devices or radios (an access point that never answered has neither)
const liveAps = () => feedAps().filter(n => D.devices.some(d => d.node === PM.nodeKey(n)) || D.apRadios.some(r => r.node === PM.nodeKey(n)));
/* An access point (D.ap): another router has the internet link. What only that router can show
   (connections, DNS, the ad blocker, blocking, the map) is left out here, not explained on every
   card; Settings says it once. Devices behind the uplink port (d.upstream) are connected to the
   main router, so they are not counted as this box's. */
const apOff = f => D.ap && D.cap(f).why === 'ap_mode';
// Wi-Fi anywhere in the home: this box's own, or an access point's that shares its radios
const wifiAny = () => D.has('wifi') || D.apRadios.length > 0;
const BOX = () => D.bridge ? 'modem' : D.ap ? 'access point' : 'router', Box = () => D.bridge ? 'Modem' : D.ap ? 'Access point' : 'Router';
// When the port to the main router is not known (vendor firmware), only Wi-Fi devices are surely this box's:
// the rest are on one of its cable ports or on the main router, and it cannot tell which.
// The same goes for a box with one wired interface for everything (uplink.shared): behind it is "a cable or the main router".
const portKnown = () => !!(D.uplink && D.uplink.ifname), portSure = () => portKnown() && !D.uplink.shared;
const away = d => !d.offline && (d.upstream || (D.ap && !portKnown() && d.link !== 'wifi'));
const AWAY = () => portSure() ? 'On the main router' : 'Cable or main router';
const onMain = d => d.upstream && portSure();
const localDevs = () => D.devices.filter(d => !away(d));
/* Every network a router serves (a guest bridge, IoT and camera VLANs): devices carry the segment
   they are on, and lan.segments[].listed marks the networks whose devices the router lists (only a
   router on stock firmware reads more than its main LAN: none is marked on the vendor firmware or
   an access point). The Devices filter lists those networks, and shows only when devices online
   here are on two of them or more. */
const lanNets = () => D.ap ? [] : D.segments.filter(s => s.id && s.listed);
const everyNet = () => lanNets().length > 0;
const netKey = d => d.segment || '';
const netsOn = () => {
  const ids = new Set(lanNets().map(s => s.id));
  return new Set(D.devices.filter(d => !away(d) && ids.has(d.segment)).map(d => d.segment)).size > 1;
};
// a device on none of the listed networks passes the network filter only while it filters nothing
const netPass = d => lanNets().some(s => s.id === d.segment) ? S.nets[d.segment] !== false : !Object.values(S.nets).includes(false);
/* One name per network, everywhere (filter, row tag, device page): the first network is "Main",
   the only guest or IoT network "Guest" / "IoT", any other as the owner named it in the settings. */
const netLabel = id => {
  const s = D.segments.find(x => x.id === id);
  if (!s) return id || '';
  if (s === D.segments[0]) return 'Main';
  const one = r => D.segments.filter(x => x.role === r).length === 1;
  return s.role === 'guest' && one('guest') ? 'Guest' : s.role === 'iot' && one('iot') ? 'IoT' : s.id;
};
const segOf = d => D.segments.find(s => s.id === d.segment) || null;
const wanName = () => !D.ap || D.bridge ? 'Internet' : D.uplink && D.uplink.counted === 'wifi' ? 'Wi-Fi' : 'Main router';
/* the ISP: wan.isp (config, else the owner of the WAN address); its logo when icons.js has one, else initials */
const ispName = () => D.isp || 'Your internet provider';
const ispShort = () => D.isp || 'Provider';
const ispKey = () => { const n = D.isp; if (!n) return null; const w = n.split(/\s+/)[0]; return APPS[n] ? n : APPS[w] ? w : null; };
const ispTile = s => D.isp ? appTile(ispKey() || ispShort(), s, 'mini') : svgI('globe', s + 4);   // no name known: a plain globe, not initials of a placeholder
const ispGlyph = (s, inSvg) => { const k = ispKey(), a = k && APPS[k];
  if (!D.isp) return svgI('globe', s);
  if (k && BRAND[k.toLowerCase()]) { const h = brandSvg(k.toLowerCase(), s); return inSvg ? h.replace('<img', '<image').replace(/class="bimg"|alt=""/g, '').replace('src=', 'href=') : h; }
  if (a && !a.img && !a.g) return `<svg width="${s}" height="${s}" viewBox="0 0 24 24"><rect width="24" height="24" rx="6" fill="${a.bg || 'var(--soft)'}"/><path d="${a.p}" transform="translate(4 4) scale(.667)" fill="${a.fg || '#fff'}"/></svg>`;
  return `<svg width="${s}" height="${s}" viewBox="0 0 24 24"><rect width="24" height="24" rx="6" fill="${initBg(ispShort())}"/><text x="12" y="16" text-anchor="middle" font-size="11" font-weight="700" fill="#fff">${esc(initials(ispShort()))}</text></svg>`; };

/* ---------- device identity ---------- */
const OUI = { '38:9b:73': 'tcl', 'd8:d6:68': 'tuya', '60:32:b1': 'tplink', '3c:f7:5d': 'airtel' };
const MAKER = { tcl: 'TCL', tuya: 'Tuya', tplink: 'TP-Link' };   // a device with no name is called by its maker
// hostnames read better with spaces: MacBookPro -> MacBook Pro, Family-room-TV -> Family room TV
const prettyHost = h => h ? h.replace(/^(MacBook)(Pro|Air)/i, '$1 $2').replace(/^(iPhone|iPad|iMac)(?=[A-Z0-9])/, '$1 ').replace(/[-_]+/g, ' ').trim() : h;
// what a device says about itself over mDNS (name, model, services) beats any guess
const SVC = { airplay: 'AirPlay', raop: 'AirPlay audio', cast: 'Google Cast', homekit: 'HomeKit', spotify: 'Spotify Connect', printer: 'printing', firetv: 'Fire TV', androidtv: 'Android TV remote' };
function mdKind(md) {
  if (!md) return null;
  const m = md.model || '', s = new Set(md.services || []), mf = (md.maker || '').trim();
  if (/^AppleTV/i.test(m)) return { ic: 'tv', brand: 'apple', kind: 'Apple TV' };
  if (/^AudioAccessory/i.test(m)) return { ic: 'iot', brand: 'apple', kind: 'HomePod' };
  if (/^MacBookAir/i.test(m)) return { ic: 'laptop', brand: 'apple', kind: 'MacBook Air' };
  if (/^MacBookPro/i.test(m)) return { ic: 'laptop', brand: 'apple', kind: 'MacBook Pro' };
  if (/^(iMac|Macmini|MacPro|MacStudio)/i.test(m)) return { ic: 'pc', brand: 'apple', kind: 'Mac' };
  if (/^(MacBook|Mac\d)/i.test(m)) return { ic: 'laptop', brand: 'apple', kind: 'Mac' };
  if (/^iPhone/i.test(m)) return { ic: 'phone', brand: 'apple', kind: 'iPhone' };
  if (/^iPad/i.test(m)) return { ic: 'tablet', brand: 'apple', kind: 'iPad' };
  if (s.has('cast')) return /mini|audio|home|speaker|hub/i.test(m) && !/tv/i.test(m) ? { ic: 'iot', brand: null, kind: m || 'Google speaker' } : { ic: 'tv', brand: null, kind: m || 'Chromecast' };
  if (s.has('firetv')) return { ic: 'tv', brand: null, kind: 'Fire TV' };
  if (s.has('companion')) return { ic: null, brand: 'apple', kind: 'Apple device' };
  if (s.has('airplay') && mf) { const b = mf.toLowerCase(); return { ic: 'tv', brand: BRAND[b] ? b : null, kind: `${mf} TV` }; }
  if (s.has('airplay')) return { ic: 'tv', brand: null, kind: 'AirPlay TV' };
  if (s.has('androidtv')) return { ic: 'tv', brand: 'android', kind: 'Android TV' };
  if (s.has('printer')) return { ic: 'iot', brand: null, kind: 'Printer' };
  if (s.has('homekit')) return { ic: 'iot', brand: null, kind: 'HomeKit device' };
  return null;
}
function classify(d) {
  const h = (d.name || d.host || '').toLowerCase();
  const apps = new Set((d.apps || []).map(a => a[0]));
  const doms = (d.domains || []).map(x => x[0]).join(' ');
  let ic = 'unknown', brand = OUI[(d.mac || '').slice(0, 8)] || null, kind = 'Unknown device', guess = false, byDom = false;
  if (/iphone/.test(h)) { ic = 'phone'; brand = 'apple'; kind = 'iPhone'; }
  else if (/ipad/.test(h)) { ic = 'tablet'; brand = 'apple'; kind = 'iPad'; }
  else if (/mac|imac/.test(h)) { ic = 'laptop'; brand = 'apple'; kind = 'Mac'; }
  else if (/^desktop-|^laptop-|windows/.test(h)) { ic = /^laptop-/.test(h) ? 'laptop' : 'pc'; brand = 'windows'; kind = 'Windows PC'; }
  else if (/oneplus/.test(h)) { ic = 'phone'; brand = 'oneplus'; kind = 'OnePlus phone'; }
  else if (/android|galaxy|redmi|pixel|vivo|oppo|realme|poco/.test(h)) { ic = 'phone'; brand = 'android'; kind = 'Android phone'; }
  else if (/tv|bravia|roku|firetv|chromecast/.test(h)) { ic = 'tv'; kind = 'TV'; brand = brand || null; }
  else if (/espressif|esp_|esp-/.test(h)) { ic = 'iot'; brand = 'espressif'; kind = 'Smart-home device'; }
  else if (/zhimi|xiaomi|mi-|yeelink|lumi/.test(h)) { ic = 'iot'; brand = 'xiaomi'; kind = 'Xiaomi device'; }
  else if (/^ps[345]|playstation/.test(h) || apps.has('PlayStation') || /playstation\.(net|com)/.test(doms)) { ic = 'tv'; brand = 'playstation'; kind = /ps5/.test(h + ' ' + doms) ? 'PlayStation 5' : /ps4/.test(h + ' ' + doms) ? 'PlayStation 4' : 'PlayStation'; byDom = !h; }
  else if (/(^|[^a-z])nas([^a-z]|$)|diskstation|synology|qnap/.test(h)) { ic = 'pc'; kind = 'Network storage'; }
  else if (brand === 'tuya') { ic = 'iot'; kind = 'Tuya smart device'; }
  else if (brand === 'tcl') { ic = 'tv'; kind = 'TCL TV'; }
  else if (brand === 'tplink') { ic = 'gw'; kind = 'TP-Link router'; }
  else {
    guess = true;
    if ((apps.has('iCloud') || apps.has('Apple')) && !/gstatic|android/.test(doms)) { brand = 'apple'; ic = 'phone'; kind = 'Likely an Apple device'; }
    else if (/connectivitycheck|android\.|play\.googleapis|stayfree/.test(doms)) { brand = 'android'; ic = 'phone'; kind = 'Likely an Android phone'; }
    else if (apps.has('Microsoft') || /msftconnecttest|windowsupdate/.test(doms)) { brand = 'windows'; ic = 'laptop'; kind = 'Likely a Windows PC'; }
    else if (apps.has('Grammarly') || /signaler-pa|clients6\.google|chrome/.test(doms)) { brand = 'chrome'; ic = 'laptop'; kind = 'Likely a laptop with Chrome'; }
    else if (apps.has('Tuya')) { brand = 'tuya'; ic = 'iot'; kind = 'Likely a Tuya smart device'; }
    else if (apps.has('Xiaomi')) { brand = 'xiaomi'; ic = 'iot'; kind = 'Likely a Xiaomi device'; }
    else guess = false;
  }
  const mk = mdKind(d.mdns);
  if (mk) { if (mk.ic) ic = mk.ic; if (mk.brand) brand = mk.brand; kind = mk.kind; guess = false; }
  const label = d.name || prettyHost(d.host) || (d.mdns && d.mdns.name) || (byDom ? kind : null) || (guess ? kind.replace('Likely ', '').replace(/^an? /, '').replace(/^./, c => c.toUpperCase()) : null) || `${MAKER[OUI[(d.mac || '').slice(0, 8)]] || 'Device'} ${d.mac.slice(-8)}`;
  return { ic, brand, kind, label, guess };
}
const devIcon = (d, s = 20) => d._c.brand && BRAND[d._c.brand] ? brandSvg(d._c.brand, s) : svgI(d._c.ic, s);

/* ---------- state ---------- */
const VIEWS = ['dash', 'ins', 'map', 'wifi', 'channels', 'topo', 'radios', 'aps', 'clients', 'vpn', 'flows', 'perf', 'logs', 'settings', 'sync', 'remote'];
const S = { view: 'dash', ap: null, range: 'd1', series: 'wan', hi: null, show: { d: true, u: true, c: true }, sel: null, md: false, fopen: false, tab: 'logs', q: '', deviceSort: 'traffic', bands: {}, rband: 'all', types: {}, status: { on: true, off: false }, caps: {}, nets: {}, aps: {} };   // bands, nets, aps: connection, network and access point filters, key -> false when hidden
const root = document.documentElement;
let D = null, failCount = 0, busy = false;
/* Before the first answer the page shows what it showed last time. An access point is remembered
   (per browser), so its dashboard does not open as a router's and then rearrange itself. */
const AP_KEY = 'lookout_ap', AP_PAGES = ['flows', 'map', 'aps', 'vpn'];   // (aps: the access points are named on the main router; vpn: devices are routed there)
const apNote = on => { document.documentElement.toggleAttribute('data-ap', !!on); try { on ? localStorage.setItem(AP_KEY, D && D.bridge ? 'bridge' : '1') : localStorage.removeItem(AP_KEY); } catch (e) { /* private window */ } };
function apFirstPaint() {
  let was = null; try { was = localStorage.getItem(AP_KEY); } catch (e) { /* private window */ }
  if (was !== '1' && was !== 'bridge') return;
  const box = was === 'bridge' ? 'modem' : 'access point';
  document.documentElement.setAttribute('data-ap', '');
  placeRadios(true); $('cardA').hidden = true; $('rH2').textContent = `${box[0].toUpperCase() + box.slice(1)} health`; $('wFar').textContent = `Far from the ${box}`;
  document.querySelectorAll('.rail button[data-view]').forEach(b => { if (AP_PAGES.includes(b.dataset.view)) b.hidden = true; });
}
{ const v = window.LOOKOUT_KIT.ui();
  if (['h1', 'd1', 'w1', 'm1'].includes(v.range)) S.range = v.range;
  if (['traffic', 'name', 'seen'].includes(v.deviceSort)) S.deviceSort = v.deviceSort;
  $('cSort').value = S.deviceSort;
  if (v.redact) root.classList.add('redact');
}   // the page comes from the address (routes below)
if (!root.dataset.theme) root.dataset.theme = 'light';
const saveUI = () => saveKit({ range: S.range, deviceSort: S.deviceSort });

/* ---------- in-page dialog (replaces prompt/confirm) ---------- */
const dlg = $('dlg');
let pend = null;
const fin = v => { const r = pend; pend = null; if (dlg.open) dlg.close(); if (r) r(v); };
function ask(o) {
  if (!dlg.showModal) return Promise.resolve(o.input ? prompt(o.title + '\n' + o.body, o.value || '') : (confirm([o.title, o.body, ...(o.list || []).map(r => r.join(': '))].join('\n')) || null));
  fin(null);
  return new Promise(res => {
    $('dlgT').textContent = o.title; $('dlgB').textContent = o.body;
    const dl = $('dlgL'); dl.hidden = !o.list; dlg.setAttribute('aria-describedby', o.list ? 'dlgB dlgL' : 'dlgB'); dl.innerHTML = (o.list || []).map(([k, v]) => `<dt>${esc(k)}</dt><dd>${esc(v)}</dd>`).join('');
    const inp = $('dlgI'), ok = $('dlgOk'); inp.hidden = !o.input; inp.maxLength = o.max || 40; inp.value = o.value || ''; inp.placeholder = o.hint || ''; inp.setAttribute('aria-label', o.label || o.title);
    ok.textContent = o.ok || 'OK'; ok.className = 'btn ' + (o.danger ? 'dngf' : 'pri');
    pend = res; dlg.showModal();
    if (o.input) { inp.focus(); inp.select(); } else (o.danger ? $('dlgX') : ok).focus();
  });
}
$('dlgF').addEventListener('submit', e => { e.preventDefault(); fin($('dlgI').hidden ? true : $('dlgI').value); });
$('dlgX').addEventListener('click', () => fin(null));
dlg.addEventListener('cancel', e => { e.preventDefault(); fin(null); });
dlg.addEventListener('close', () => fin(null));
dlg.addEventListener('mousedown', e => { if (e.target === dlg) fin(null); });

/* ---------- sign-in ---------- */
// POST op=login sets an HttpOnly cookie, so page scripts never hold the key. Any request answered
// 401 brings this box up (call.js onAuth); requests and their failures are call.js's.
function showKey(err) {
  fin(null);
  const was = $('keybox').hidden; $('keybox').hidden = false; $('app').inert = true; $('keyerr').textContent = err || '';
  if (was || err) setTimeout(() => { $('keyin').focus(); $('keyin').select(); }, 50);
  if (was) keyWho();
}
// which box this is, before signing in: with several lookouts on one network, their sign-in boxes
// look alike. Its hello (op=hello, no sign-in) answers only on the home network, by its address.
let HELLO_META = null, helloTried = false;
function loadHelloMeta() {
  if (helloTried) return;
  helloTried = true;
  fetch('api/x?op=hello', { credentials: 'omit', cache: 'no-store' }).then(r => r.ok ? r.json() : null).then(h => {
    if (!h) return;
    HELLO_META = h;
    const M = window.LOOKOUT_MODEL, w = $('keyWho');
    if (w && M && M.peerHome(location.hostname) && M.peerText(h.name) && (h.mode === 'ap' || h.mode === 'router')) {
      w.textContent = `${h.name} · ${h.mode === 'ap' ? 'Access point' : 'Router'} · ${location.hostname}`; w.hidden = false;
    }
    if (D && S.view === 'settings') drawSettings();
  }).catch(() => {});
}
function keyWho() { loadHelloMeta(); }
window.LOOKOUT_CALL.onAuth(() => { lastStateRev = null; lastEvRev = null; lastRawEvents = null; clearTimeout(pollTimer); showKey(''); });
let sessionExpired = false, feederStopped = false;
window.LOOKOUT_CALL.onSession(() => {
  sessionExpired = true; clearTimeout(pollTimer);
  const l = $('live');
  l.dataset.s = 'session'; l.className = 'pill bad'; l.style.cursor = 'pointer';
  l.innerHTML = '<span class="d"></span>Session expired · Reload';
  l.onclick = () => location.reload();
});
const signedIn = () => { $('keyin').value = ''; $('keyerr').textContent = ''; $('keybox').hidden = true; $('app').inert = false; lastStateRev = null; sessionExpired = false; poll(true); };
$('keyform').addEventListener('submit', async e => {
  e.preventDefault(); const k = $('keyin').value.trim();
  if (!k) { $('keyerr').textContent = 'Enter the access key.'; return $('keyin').focus(); }
  $('keyerr').textContent = 'Checking…';
  try { await window.LOOKOUT_CALL.login({ key: k }); }
  catch (f) { $('keyerr').textContent = f.kind === 'auth' ? 'That key was not accepted. Check it and try again.' : `Could not sign in. ${say(f)}`; return $('keyin').select(); }
  signedIn();
});
// LuCI's Status → lookout opens the page with a one-time code in the fragment (luci-app-lookout)
const luciCode = (location.hash.match(/^#luci=([0-9a-f]{32})$/) || [])[1];
if (luciCode) {
  history.replaceState(null, '', location.pathname + location.search);
  window.LOOKOUT_CALL.login({ handoff: luciCode }).then(signedIn,
    () => showKey('The sign-in link from LuCI has expired. Open lookout from LuCI again, or enter the key.'));
}

const SEL_HOLD = 15000; let selAt = 0;   // when the text selection last changed
const LIVE_VIEWS = new Set(['dash', 'clients', 'flows', 'topo', 'radios', 'aps', 'perf']);
let lastStateSig = null, lastStateRendered = false, lastStateRev = null, lastEvRev = null, lastRawEvents = null, lastPollAt = 0, pollTimer = null, emaRtt = 0;
const stateSig = r => r && r.ts ? `${r.ts}|${r.router && r.router.uptime_s || 0}|${r.devices && r.devices.length || 0}|${r.events && r.events.length || 0}|${r.you && r.you.mac || ''}` : '';
const setLive = (bad, txt) => { const l = $('live'); if (l.dataset.s === txt) return; l.dataset.s = txt; l.className = 'pill' + (bad ? ' bad' : ''); l.style.cursor = ''; l.onclick = null; l.innerHTML = '<span class="d"></span>' + txt; };
function pollDelay(quick) {
  if (quick) return 1200;
  if (failCount > 0) return Math.min(15000, 2000 * Math.pow(2, Math.min(failCount - 1, 3)));
  const save = !!(navigator.connection && navigator.connection.saveData);
  const slow = save || emaRtt >= 450, remote = slow || emaRtt >= 150;
  if (!LIVE_VIEWS.has(S.view)) return remote ? 8000 : 2000;
  return slow ? 6000 : remote ? 4000 : 2000;
}
function schedulePoll(quick) {
  clearTimeout(pollTimer);
  if (document.hidden || !$('keybox').hidden || sessionExpired || feederStopped) return;
  pollTimer = setTimeout(() => { if (!document.hidden && $('keybox').hidden && !sessionExpired && !feederStopped) poll(); }, pollDelay(quick));
}
async function poll(force) {
  if (busy || sessionExpired || feederStopped) return; busy = true;
  clearTimeout(pollTimer);
  const first = !D, t0 = Date.now();
  const prefetched = first && !force && window.__lkState ? window.__lkState : null;
  if (prefetched) window.__lkState = null;
  let staleFast = false, gotEv = null;
  try {
    const q = first ? { fast: 1 } : (!force && lastRawEvents && lastEvRev ? { ev: lastEvRev } : null);
    const raw = await call('x', 'state', null, q, {
      rev: force ? null : lastStateRev,
      prefetched,
      onRev: r => { lastStateRev = r; },
      onMeta: m => { if (m && m.stale) staleFast = true; if (m && m.ev) gotEv = m.ev; }
    });
    const rtt = Date.now() - t0;
    if (!prefetched) emaRtt = emaRtt ? emaRtt * 0.7 + rtt * 0.3 : rtt;
    lastPollAt = Date.now();
    failCount = 0;
    if (raw !== null) {
      if (Array.isArray(raw.events)) lastRawEvents = raw.events;
      else if (lastRawEvents) raw.events = lastRawEvents;
      if (gotEv) lastEvRev = gotEv;
      const sig = stateSig(raw);
      // skip model rebuild + DOM repaint when the collector snapshot has not changed since last render
      if (force || !D || !lastStateRendered || !sig || sig !== lastStateSig) {
        D = window.LOOKOUT_MODEL.load(raw);
        // If an intermediate cache served an older HTML after an upgrade, force one cache-busting reload.
        const pageVer = (document.querySelector('meta[name="lookout-version"]') || {}).content || '';
        if (pageVer && D.version && pageVer !== D.version) {
          let reloaded = null;
          try { reloaded = sessionStorage.getItem('lookout_reloaded_ver'); } catch (e) {}
          if (reloaded !== D.version) {
            try { sessionStorage.setItem('lookout_reloaded_ver', D.version); } catch (e) {}
            const u = new URL(location.href); u.searchParams.set('_v', D.version);
            busy = false; location.replace(u.toString()); return;
          }
        }
        apNote(D.ap); prep();
        // don't wipe text the user is selecting to copy; a selection left behind (15 s untouched, or the tab
        // just came back) no longer holds the page still, or it would never update again
        const s = getSelection();
        const held = !!(s && !s.isCollapsed && $('main').contains(s.anchorNode) && Date.now() - selAt < SEL_HOLD);
        if (!held) render();
        lastStateSig = sig; lastStateRendered = !held;
      }
      if (first && D && D.ts && Date.now() / 1000 - D.ts > 5) staleFast = true;
    }
    setLive(false, 'Live');
    loadBg(staleFast);
  } catch (f) {
    if (f.status === 403 && f.code === 'setup') { busy = false; location.replace('setup.html' + location.hash); return; }
    if (f.status === 403 && f.code === 'feeder') { feederStopped = true; busy = false; feederPage(f.body && f.body.main, f.body && f.body.port); return; }
    if (f.kind !== 'auth' && f.kind !== 'session' && ++failCount > 1) setLive(true, f.code === 'collector not running' ? 'lookout stopped' : 'Reconnecting');
  }
  busy = false;
  schedulePoll(staleFast);
}
document.addEventListener('visibilitychange', () => { selAt = 0; if (!document.hidden && $('keybox').hidden && !sessionExpired && !feederStopped) poll(); else clearTimeout(pollTimer); });
addEventListener('online', () => { failCount = 0; if (!document.hidden && $('keybox').hidden && !sessionExpired && !feederStopped) poll(); });
document.addEventListener('selectionchange', () => { selAt = Date.now(); });

const byTraffic = (a, b) => ((b._s ?? b._t) - (a._s ?? a._t)) || a._c.label.localeCompare(b._c.label) || a.mac.localeCompare(b.mac);
// the device list is ordered by traffic, but holds its order while someone is using it so rows don't jump
// the list re-sorts by speed every poll, except while you're pointing at it or just touched/scrolled it
let ord = [], usedAt = 0, overList = false, touchHold = false, tapStart = null, lastTapPick = 0;
const EMA = {};
$('clist').addEventListener('pointerenter', e => { if (e.pointerType === 'mouse') overList = true; });
$('clist').addEventListener('pointerleave', () => { overList = false; if (D && S.view === 'clients' && !touchHold) drawList(); });
['wheel', 'touchmove', 'keydown'].forEach(ev => $('clist').addEventListener(ev, () => { usedAt = Date.now(); if (ev === 'touchmove') tapStart = null; }, { passive: true }));
$('clist').addEventListener('pointerdown', e => {
  usedAt = Date.now();
  if (e.pointerType === 'mouse' && e.button !== 0) return;
  const row = e.target.closest && e.target.closest('li[data-device-mac], li[data-dev]');
  if (!row) { tapStart = null; return; }
  touchHold = true;
  tapStart = { mac: row.dataset.deviceMac || row.dataset.dev, x: e.clientX, y: e.clientY, t: Date.now() };
}, { passive: true });
$('clist').addEventListener('pointerup', e => {
  touchHold = false;
  if (!tapStart) return;
  const s = tapStart; tapStart = null;
  if (Math.abs(e.clientX - s.x) <= 14 && Math.abs(e.clientY - s.y) <= 14 && (Date.now() - s.t) < 800 && s.mac) {
    lastTapPick = Date.now();
    pick(s.mac);
  }
});
$('clist').addEventListener('pointercancel', () => { touchHold = false; tapStart = null; });
$('clist').addEventListener('click', e => {
  const row = e.target.closest && e.target.closest('li[data-device-mac], li[data-dev]');
  if (!row) return;
  e.stopPropagation();
  if (Date.now() - lastTapPick < 500) { e.preventDefault(); return; }
  const mac = row.dataset.deviceMac || row.dataset.dev;
  if (mac) pick(mac);
});
function prep() {   // UI-only derived fields on top of the view model: classification and smoothed speed
  D.devices.forEach(d => { d._c = classify(d); d._t = (d.down_bps || 0) + (d.up_bps || 0); d._s = EMA[d.mac] = EMA[d.mac] == null ? d._t : EMA[d.mac] * .6 + d._t * .4; });
  D.offline.forEach(d => { d._c = classify(d); d._t = 0; });
  redactNames();
  if (!S.sel || !D.byMac[S.sel]) S.sel = [...D.devices].sort(byTraffic)[0]?.mac || null;
}

const setOn = (sel, f) => document.querySelectorAll(sel).forEach(b => { const on = f(b); b.classList.toggle('on', on); b.setAttribute('aria-pressed', on); });

/* ---------- router health ---------- */
// one row per resource: k label, v text, p percent used (null = unknown), tip for Settings
const STIER = { flash: ['Flash storage', 'History and settings, kept across reboots.'], usb: ['USB storage', 'History and settings on the USB stick, kept across reboots.'], ram: ['RAM disk', 'Temporary storage held in memory. It is wiped when the router reboots.'] };
function healthRows(r) {
  const used = num(r.mem_total_bytes) && num(r.mem_avail_bytes) && r.mem_total_bytes > 0 ? r.mem_total_bytes - r.mem_avail_bytes : null, ct = r.conntrack;
  const part = (a, b) => num(a) && num(b) && b > 0 ? Math.min(100, Math.max(0, a / b * 100)) : null;
  return {
    cpu: { k: 'Processor', sk: 'Processor', v: num(r.cpu_pct) ? Math.round(r.cpu_pct) + '%' : '—', p: r.cpu_pct, tip: 'Load average. Above the number of cores means work is queueing.' },
    mem: { k: 'Memory', sk: 'Memory used', v: used != null ? `${mb(used)} of ${mb(r.mem_total_bytes)}` : '—', p: part(used, r.mem_total_bytes) },
    store: r.storage.filter(s => num(s.total_bytes)).map(s => { const [k, t0] = STIER[s.tier] || ['Storage', ''], tip = D.ap ? t0.replace('the router', 'the ' + BOX()) : t0, u = num(s.free_bytes) != null ? s.total_bytes - s.free_bytes : null;
      return { k, sk: k, tip: tip + (s.path ? ` ${s.path}` : ''), v: u == null ? '—' : s.tier === 'ram' ? `${mb(u)} of ${mb(s.total_bytes)}` : `${mb(s.free_bytes)} free of ${mb(s.total_bytes)}`, p: part(u, s.total_bytes) }; }),
    conn: { k: 'Connections', sk: 'Connections tracked', v: num(ct.count) && ct.max > 0 ? `${ct.count.toLocaleString()} of ${ct.max.toLocaleString()}` : '—', p: part(ct.count, ct.max),
      tip: D.has('flows') ? '' : esc(D.why('flows')) }
  };
}
const syncTxt = s => !s || !s.on ? (D.cap('sync').why === 'not_configured' ? 'Not set up' : 'Off') : s.err ? 'Uploads failing, retrying' : s.last_ok ? `On, last sent ${ago(s.last_ok)}` : 'On, nothing sent yet';
const ndTxt = r => { const n = r.self, ram = (n.collector_rss_bytes || 0) + (n.httpd_rss_bytes || 0) + (n.run_bytes || 0); const t = (r.storage.find(s => s.role === 'data') || {}).tier;
  return ram || n.data_bytes ? `${mb(ram)} RAM, ${mb(n.data_bytes || 0)} of ${t === 'usb' ? 'the USB stick' : t === 'ram' ? 'memory' : 'flash'}` : '—'; };

/* ---------- ad blocker ---------- */
const adPend = { on: null, at: 0 };  // show the toggle as flipped until the router confirms
function adState() {   // null: no ad blocker on this router
  const a = D.adblock; if (!a || !D.has('adblock')) return null;
  if (adPend.on != null && (a.on === adPend.on || Date.now() - adPend.at > 20000)) adPend.on = null;
  return adPend.on == null ? a : { ...a, on: adPend.on, busy: adPend.on && !a.count };
}
const AD_RO = 'Managed by AdGuard Home. Change it there; lookout only shows it.';
/* AdGuard Home in place of the built-in list: installed from the firmware's package feed by the router
   (adguard_install), taken back out (adguard_remove). AG.busy: which of the two is running */
const AG = { busy: null, until: null };
const MBs = b => `${Math.max(1, Math.round((b || 0) / 1048576))} MB`;
const AG_WHY = {
  flash: g => `Needs about ${MBs((g.installed || 0) + 8388608)} of free storage; this router has ${MBs(g.free)}.`,
  ram: () => 'Needs a router with at least 256 MB of memory.',
  firewall: () => "The router's firewall lets connections in from the internet, so it isn't offered.",
  dns_port: () => "Another DNS server already answers on this router, so it isn't offered.",
  port_3000: () => "Something on the router already uses port 3000, which AdGuard Home's page needs.",
  memory: g => `It needs about ${MBs(g.memNeed)} of free memory to install; this router has ${MBs(g.memFree)} free now.`
};
function agRows(a) {   // the Settings rows about AdGuard Home ('' when there is nothing to say)
  // after a switch the router restarts lookout: stay busy until it reports the other engine
  if (AG.busy && AG.until && ((AG.busy === 'install') === (a.engine === 'adguard') || Date.now() > AG.until)) AG.busy = AG.until = null;
  const g = a.adguard;
  if (a.engine === 'adguard' && a.managed) {
    const busy = AG.busy === 'remove';
    if (AG.busy === 'drop' && AG.until && (!a.extra_list || Date.now() > AG.until)) AG.busy = AG.until = null;
    const drop = AG.busy === 'drop';
    return (a.extra_list ? sRow('Extra list', `<button class="btn2 ghost" id="agDrop"${drop ? ' disabled' : ''}>${drop ? 'Removing' : 'Remove it'}</button>`, 'StevenBlack Unified, which earlier versions of lookout added. It repeats most of AdGuard Home\'s own list and uses about 50 MB of memory.', 'agextra') : '')
      + sRow('AdGuard Home', `<a href="${esc(a.link || '#')}" target="_blank" rel="noopener">Open ↗</a><button class="btn2 ghost" id="agPass">Copy password</button>`, 'Sign in to its page as lookout. Rules per device, its query log and more lists are set there.', 'agui')
      + `<div tabindex="0" data-k="agback" data-tip="Removes AdGuard Home and frees its storage. The built-in list and your allowed domains come back."><span class="k">Built-in list instead</span><span class="v"><button class="btn2 ghost" id="agRemove"${busy ? ' disabled' : ''}>${busy ? 'Switching back' : 'Switch back'}</button></span></div>`;
  }
  if (a.engine === 'adguard' || !g) return '';
  if (!g.can) return sRow('AdGuard Home', '<span class="dimv">Not available</span>', esc((AG_WHY[g.why] || (() => "This router can't run it."))(g)), 'agno');
  const busy = AG.busy === 'install';
  return `<div tabindex="0" data-k="agoffer" data-tip="Blocks about 200,000 domains with its own list, and adds rules per device and its own query log. Uses about ${MBs(g.mem)} of memory and ${MBs(g.installed)} of storage."><span class="k">AdGuard Home</span><span class="v"><button class="btn2 ghost" id="agInstall"${busy || AG.busy ? ' disabled' : ''}>${busy ? 'Installing' : 'Switch to AdGuard Home'}</button></span></div>`;
}
async function agInstall() {
  const g = (D.adblock || {}).adguard; if (!g || !g.can || AG.busy) return;
  const free = (b, what) => b ? `${MBs(what)}; ${MBs(b)} is free now.` : `${MBs(what)}.`;
  const yes = await ask({ title: 'Switch to AdGuard Home?', ok: 'Install AdGuard Home',
    body: 'It takes over from the built-in list: about 200,000 domains blocked with its own list, rules per device and its own query log. The built-in list turns off.',
    list: [['Memory', `About ${free(g.memFree, g.mem)}`], ['Storage', free(g.free, g.installed)],
      ['Downloads', `${MBs(g.download)} now from the OpenWrt package feed, then its list (about 5 MB) every day.`],
      ['Name lookups', "Every device's lookups go through it. They pause for a few seconds while it starts."],
      ['Switching back', 'Here, at any time. It removes AdGuard Home and frees its memory and storage; the built-in list and your allowed domains come back.']] });
  if (!yes) return;
  AG.busy = 'install'; drawAdSettings(); toast('Installing AdGuard Home. This can take a minute or two.');
  try { await call('x', 'adguard_install', {}, undefined, { long: true }); toast('AdGuard Home is on. Copy password signs you in to its page.'); AG.until = Date.now() + 60000; }
  catch (f) { failed(f, "Couldn't switch to AdGuard Home."); AG.busy = null; }
  drawAdSettings();
}
async function agRemove() {
  if (AG.busy) return;
  const yes = await ask({ title: 'Switch back to the built-in list?', ok: 'Switch back', danger: true,
    body: 'AdGuard Home is removed with its settings and lists, and the built-in list blocks again. Name lookups pause for a few seconds.' });
  if (!yes) return;
  AG.busy = 'remove'; drawAdSettings();
  try { await call('x', 'adguard_remove', {}, undefined, { long: true }); toast('Back on the built-in list'); AG.until = Date.now() + 60000; }
  catch (f) { failed(f, "Couldn't switch back."); AG.busy = null; }
  drawAdSettings();
}
async function agDrop() {
  if (AG.busy) return;
  AG.busy = 'drop'; drawAdSettings();
  // stays Removing until the router reports the list gone (its next read, a few seconds)
  try { await call('x', 'adguard_drop_list', {}); toast("Removed. AdGuard Home's memory goes down over the next few minutes."); AG.until = Date.now() + 30000; }
  catch (f) { failed(f, "Couldn't remove the list."); AG.busy = null; }
  drawAdSettings();
}
// the password is shown, selected, before it is copied: Copy is then a fresh click, which browsers
// over plain http need, and it can still be copied by hand if the browser refuses
async function agPass() {
  let r; try { r = await call('x', 'adguard_login', {}); } catch (f) { failed(f); return; }
  const yes = await ask({ title: 'Sign-in for AdGuard Home', body: 'User name: lookout. Password:', input: true, value: r.pass, max: 64, label: 'Password', ok: 'Copy password' });
  if (yes) await copyText(r.pass, 'Password copied. The user name is lookout.');
}
// a card for a feature this router can't provide: the card keeps its title and says why (caps.<f>.why)
function offCard(el, title, why, gone) {
  el = typeof el === 'string' ? $(el) : el; el.hidden = !!gone; if (gone) return true;
  const off = !!why; el.classList.toggle('off', off);
  let n = el.querySelector(':scope > .capnote'); if (!off) { if (n) n.remove(); return off; }
  if (!n) { n = document.createElement('div'); n.className = 'capnote'; el.prepend(n); }
  put(n, `<div class="th"><h2>${esc(title)}</h2></div><div class="wait"><div class="xbig">Not available</div><div class="sub">${esc(why)}</div></div>`);
  return off;
}
const adDomains = a => `${(a.count || 0).toLocaleString()} domains${a.updated ? `, list updated ${ago(a.updated)}` : ''}`;
const sRow = (k, v, tip, id) => `<div${tip ? ` tabindex="0" data-k="${id}" data-tip="${tip}"` : ''}><span class="k">${k}</span><span class="v">${v}</span></div>`;   // data-k lets keep() give focus back
const sSt = (k, t) => `${SI(k)}<span>${t}</span>`;
const adUpd = { at: 0, focus: false };   // Update now: show it as running for a few seconds even if the router finishes between two refreshes
function drawAdSettings() {
  const a = adState(), q = D.dns.today;
  offCard($('adOn2').closest('.card2'), 'Ad blocker', a ? '' : D.why('adblock'), apOff('adblock')); offCard($('allowForm').closest('.card2'), 'Allowed domains (Privacy Allowlist)', a ? '' : D.why('adblock'), apOff('adblock')); offCard($('denyForm').closest('.card2'), 'Blocked domains', a ? '' : D.why('adblock'), apOff('adblock'));
  if (!a) return;
  const loading = a.on && a.busy && !a.count, busy = a.busy || Date.now() - adUpd.at < 4000, ro = !a.managed; $('adOn2').checked = a.on; $('adOn2').disabled = ro;
  $('allowForm').hidden = ro; $('denyForm').hidden = ro;
  if (!a.on) put('sAdTop', `<div class="xstat"><div class="xbig xstate">Off</div><div class="sub">Blocks ads, trackers and malware sites for every device on your network.</div></div>`);
  else if (loading) put('sAdTop', `<div class="xstat"><div class="xbig xstate">Starting</div><div class="sub">Downloading the block list. This takes a few seconds.</div></div>`);
  else { const pct = q.queries ? a.blocked_today / q.queries * 100 : 0;
    put('sAdTop', `<div class="duo"><div class="xstat"${a.blocked_today && q.queries ? ` tabindex="0" data-k="today" data-tip="${pct < 10 ? pct.toFixed(1) : Math.round(pct)}% of today's ${q.queries.toLocaleString()} lookups"` : ''}><div class="k">Blocked today</div><div class="xbig">${(a.blocked_today || 0).toLocaleString()}</div></div>
      <div class="xstat"><div class="k">Domains on the list</div><div class="xbig">${(a.count || 0).toLocaleString()}</div></div></div>`); }
  const ae = document.activeElement, upd = ae && ae.id === 'adUpdate' || adUpd.focus && !busy && S.view === 'settings' && (!ae || ae === document.body);   // a disabled button drops focus; hand it back
  if (!busy) adUpd.focus = false;
  if (put('sAdKv', (a.on && !loading ? sRow('Status', sSt('ok', 'On')) : '')
    + (ro ? sRow('Managed by', '<span>AdGuard Home</span>', AD_RO, 'ro')
      : (a.engine === 'adguard' ? ((ls => sRow(ls.length > 1 ? 'Block lists' : 'Block list', `<span>${esc(ls.join(', ') || 'None turned on')}</span>`, `AdGuard Home refreshes ${ls.length > 1 ? 'them' : 'it'} every day.`, 'list'))(a.extra_list ? a.lists.filter(n => n !== 'StevenBlack Unified') : a.lists))
        : sRow('Block list', `<a href="https://github.com/StevenBlack/hosts" target="_blank" rel="noopener">StevenBlack Unified ↗</a>`, 'Ads and malware. Refreshed daily around 4 AM.', 'list'))
      + `<div><span class="k">List updated</span><span class="v"><span${a.updated && !busy ? '' : ' class="dimv"'}>${busy ? 'Updating' : a.updated ? esc(ago(a.updated)) : 'Not yet'}</span><button class="btn2 ghost" id="adUpdate"${busy ? ' disabled' : ''}>${busy ? 'Updating' : 'Update now'}</button></span></div>`
      + (a.engine !== 'adguard' ? sRow('Router memory', '<span>About 17 MB while on</span>') : a.rss ? sRow('Router memory', `<span>About ${MBs(a.rss)} while on</span>`) : ''))
    + agRows(a)) && upd && $('adUpdate')) $('adUpdate').focus({ preventScroll: true });
  put('sAdMsg', a.msg ? esc(a.msg) : '');
  const l = a.allow || [];
  put('alNote', ro ? 'set in AdGuard Home' : l.length ? `${plural(l.length, 'domain')}, never blocked` : 'never blocked');
  put('allowList', l.map(d => `<li><span class="dm" data-tip="${esc(esc(d))}">${esc(d)}</span>${ro ? '' : `<button class="btn2 ghost" data-unallow="${esc(d)}" aria-label="Remove ${esc(d)} from allowlist">Remove</button>`}</li>`).join(''));
  $('allowList').hidden = !l.length; $('allowNone').hidden = !!l.length; put('allowNone', ro ? esc(AD_RO) : 'None yet.');
  const bl = a.deny || [];
  put('dnNote', ro ? 'set in AdGuard Home' : bl.length ? `${plural(bl.length, 'domain')}, always blocked` : 'dnsmasq hosts');
  put('denyList', bl.map(d => `<li><span class="dm" data-tip="${esc(esc(d))}">${esc(d)}</span>${ro ? '' : `<button class="btn2 ghost" data-undomblock="${esc(d)}" aria-label="Unblock ${esc(d)}">Unblock</button>`}</li>`).join(''));
  $('denyList').hidden = !bl.length; $('denyNone').hidden = !!bl.length; put('denyNone', ro ? esc(AD_RO) : 'None yet.');
}
async function toggleAd(on) {
  adPend.on = on; adPend.at = Date.now(); drawAd(); drawAdSettings();
  try { await call('x', 'adblock', { on }); toast(on ? 'Ad blocker turned on' : 'Ad blocker turned off'); }
  catch (f) { adPend.on = null; failed(f, "Couldn't change the ad blocker."); }
  drawAd(); drawAdSettings();
}
const DOMAIN = /^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$/;
async function allowDomain(d, allow) {
  const a = D.adblock || {};
  try {
    await call('x', 'adblock_allow', { domain: d, allow });
    a.allow = (a.allow || []).filter(x => x !== d).concat(allow ? [d] : []);
    if (allow) a.top = (a.top || []).filter(x => x[0] !== d);
    toast(allow ? `${d} added to Privacy Allowlist` : `${d} removed from Privacy Allowlist`);
  } catch (f) { failed(f); }
  drawAd(); drawAdSettings();
}
async function denyDomain(d, block) {
  const a = D.adblock || {};
  try {
    await call('x', 'adblock_deny', { domain: d, block });
    a.deny = (a.deny || []).filter(x => x !== d).concat(block ? [d] : []);
    toast(block ? `${d} blocked across network` : `${d} unblocked`);
  } catch (f) { failed(f); }
  drawAd(); drawAdSettings();
}

/* ---------- Home ---------- */
/* write only when something changed, so a 2 s refresh touches a handful of nodes */
/* download / upload arrows drawn like the icon set, not font glyphs */
const ADN = '<svg class="arr" viewBox="0 0 24 24" aria-label="down"><path d="M12 4v15M5.5 13l6.5 6.5 6.5-6.5"/></svg>', AUP = '<svg class="arr" viewBox="0 0 24 24" aria-label="up"><path d="M12 20V5M5.5 11 12 4.5l6.5 6.5"/></svg>';
const put = (el, h) => { el = typeof el === 'string' ? $(el) : el; if (el.__h !== h) { el.innerHTML = h; el.__h = h; return true; } return false; };
const nowS = () => Date.now() / 1000;
const SI = k => window.LOOKOUT_KIT.SI[k];   // status glyphs (kit.js)
// a request that failed: say why, unless it was a sign-in (the sign-in box is already showing)
const failed = (f, what = "That didn't work.", own) => { const t = say(f, own); if (t) toast(`${what} ${t}`, 'bad'); };
const SW = { ok: 'OK', slow: 'Needs a look', drop: 'Problem', off: 'Off' };
const gl = k => `<span class="gl">${SI(k)}<span class="sr">${SW[k]}: </span></span>`;
const clk = ts => { const d = new Date(ts * 1000), h = d.getHours(); return `${h % 12 || 12}:${String(d.getMinutes()).padStart(2, '0')} ${h < 12 ? 'am' : 'pm'}`; };
const hourLb = ts => { const h = new Date(ts * 1000).getHours(); return `${h % 12 || 12} ${h < 12 ? 'am' : 'pm'}`; };
const dayLb = ts => new Date(ts * 1000).toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short' });
const durH = s => { s = Math.max(0, Math.floor(s)); const d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60); return d ? `${d} d ${h} h` : h ? `${h} h ${m} min` : `${m} min`; };
const SPK = h => `<svg viewBox="0 0 100 ${h}" preserveAspectRatio="none" aria-hidden="true"><polygon/><polyline/></svg><i></i>`;
function sparkInto(box, a, lo) {
  a = (a || []).filter(num); box.style.visibility = a.length > 1 ? '' : 'hidden'; if (a.length < 2) return;
  const m = Math.max(...a, .001), mn = lo == null ? 0 : Math.min(...a, lo), W = 100, H = +box.querySelector('svg').getAttribute('viewBox').split(' ')[3];
  const y = v => H - 2 - (v - mn) / (m - mn || 1) * (H - 6), p = a.map((v, i) => `${(i / (a.length - 1) * W).toFixed(2)},${y(v).toFixed(1)}`).join(' ');
  box.querySelector('polyline').setAttribute('points', p); box.querySelector('polygon').setAttribute('points', `0,${H} ${p} ${W},${H}`);
  box.querySelector('i').style.top = (y(a.at(-1)) / H * 100) + '%';
}
const crashList = () => D.events.filter(e => e.who === 'router' && e.kind === 'crash' && nowS() - e.ts < 86400).sort((a, b) => b[0] - a[0]);
/* the cause is read out of the crash event's own text ("Kernel crash in the Wi-Fi driver (<module>), function ..."); no match, no claim */
// (escaped text: a number keeps its unit on the same line, "-69 dBm" never wraps before "dBm")
const unitNb = h => h.replace(/(\d) (dBm|GHz|MHz|Mbps|ms|s|min)\b/g, '$1&nbsp;$2');
const crashWhy = e => { const m = /crash in (?:the )?(.+?)(?:,| function\b|\.\s|\.$|$)/i.exec(e && e.text || ''); return m && m[1] ? m[1].trim() : ''; };

/* 1. router card: the answer first, then what the line is doing, then identity */
function drawHero() {
  const ap = D.ap, u = D.uplink || {};
  // an access point's third ping goes to the main router, which answers with the internet down: it does not count towards the verdict
  const w = D.wan, r = D.router, L = w.latency_ms, ls = (ap ? [L.cloudflare, L.google] : [L.cloudflare, L.google, L.isp]).filter(num).sort((a, b) => a - b), med = ls.length ? ls[Math.floor(ls.length / 2)] : null;
  const st = med == null ? 'drop' : med > 60 ? 'slow' : 'ok', sp = w.spark_down_mbps;
  put('gName', esc(r.model || 'Router')); put('gSub', `${D.bridge ? 'Bridge mode · ' : ap ? 'Access point · ' : ''}up ${esc(durH(r.uptime_s || 0))}`);
  if (D.bridge) {
    // no route out of a bridge, so no ping: what passes through its line port says whether the line works
    // a quiet moment is not a fault: idle only when nothing passed in the whole recent window, and then grey
    const flow = (w.down_bps || 0) + (w.up_bps || 0) > 0 || (w.spark_down_mbps || []).some(v => v > 0), fb = flow ? 'ok' : 'off';
    put('hNum', `${mbps(w.down_bps || 0)}<small>Mbps down</small>`);
    $('hNum').dataset.tip = 'Download speed of the whole home, measured where the internet line enters this modem.';
    put('hCap', `<span>${gl(fb)}<b>${flow ? 'Internet traffic is passing through' : 'No internet traffic right now'}</b></span>`);
  } else {
  put('hNum', med == null ? '—<small>no ping reply</small>' : `${Math.round(med)}<small>ms ping</small>`);
  $('hNum').dataset.tip = ap ? 'The slower of the two internet ping times below, measured from this access point every few seconds.' : 'The middle of the three ping times below, measured from the router every few seconds.';
  put('hCap', `<span>${gl(st)}<b>${st === 'drop' ? (ap && !num(L.isp) ? 'Main router is not answering' : 'Internet looks down') : st === 'slow' ? 'Internet is up, but slow to answer' : 'Internet is working'}</b></span>`
    );   // crashes are told once, in Router health just below
  }
  const lt = v => num(v) ? Math.round(v) + ' ms' : '—';
  $('hPings').hidden = !!D.bridge;
  const pings = [
    ['cloudflare', 'Cloudflare', '1.1.1.1', L.cloudflare, appTile('Cloudflare', 11, 'mini')],
    ['google', 'Google', '8.8.8.8', L.google, appTile('Google', 11, 'mini')],
    ap ? ['isp', 'Main router', esc(u.gateway_ip4 || 'the router that connects to the internet'), L.isp, svgI('gw', 15)]
       : ['isp', esc(ispShort()), `the first hop in ${D.isp ? esc(D.isp) + "'s" : 'your provider’s'} network`, L.isp, ispTile(11)]
  ];
  const actDns = !ap && !D.bridge ? dnsProvider() : null;
  const actIdx = actDns ? pings.findIndex(p => p[0] === actDns) : -1;
  if (actIdx > 0) pings.unshift(pings.splice(actIdx, 1)[0]);
  put('hPings', D.bridge ? '' : pings.map(([id, n, to, v, tile]) =>
    `<span tabindex="0" data-tip="${n}, ${to}: ${num(v) ? v.toFixed(1) + ' ms' : 'no reply'}${id === actDns ? ' (active DNS)' : ''}" aria-label="${n} ${lt(v)}">${tile}${lt(v)}</span>`).join(''));
  put('hDn', mbps(w.down_bps || 0)); put('hUp', mbps(w.up_bps || 0));
  sparkInto($('hSpark'), sp);
  $('hSpark').dataset.tip = sp.length > 1 ? `Download over the last ${sp.length} samples, peak ${Math.max(...sp).toFixed(1)} Mbps` : '';
  const c = r.conntrack.count, today = `<span class="v tnum">${bytes((w.today_rx_bytes || 0) + (w.today_tx_bytes || 0))}</span>`, since = `Since midnight: ↓ ${bytes(w.today_rx_bytes || 0)} ↑ ${bytes(w.today_tx_bytes || 0)}`;
  // an access point: what passed through it (its uplink port, or its Wi-Fi when the port is not known), and where the main router is
  put('hKv', D.bridge ? `<div tabindex="0" data-tip="${since}. Counted where the internet line enters this modem${u.ifname ? ' (' + esc(u.ifname) + ')' : ''}: every device's internet traffic."><span class="k">Internet today</span>${today}</div>
    <div><span class="k">Online here</span><span class="v tnum">${plural(localDevs().length, 'device')}</span></div>
    <div><span class="k">Router</span><span class="v sen tnum">${esc(u.gateway_ip4 || 'connected by cable')}</span></div>
    <div><span class="k">This modem</span><span class="v sen tnum">${esc(u.ip4 || r.lan_ip || '—')}</span></div>`
    : ap ? `<div tabindex="0" data-tip="${since}. ${u.counted === 'wifi' ? 'Counted on the Wi-Fi radios, so devices on a cable are left out.' : `Counted on ${u.ifname ? 'port ' + esc(u.ifname) + ', ' : ''}the link to the main router.`}"><span class="k">${u.counted === 'wifi' ? 'Over Wi-Fi today' : 'Through this access point today'}</span>${today}</div>
    <div><span class="k">Online here</span><span class="v tnum">${plural(localDevs().length, 'device')}</span></div>
    <div><span class="k">Main router</span><span class="v sen tnum">${esc(u.gateway_ip4 || '—')}</span></div>
    <div><span class="k">This access point</span><span class="v sen tnum">${esc(u.ip4 || r.lan_ip || '—')}</span></div>`
    : `<div tabindex="0" data-tip="${since}"><span class="k">Data used today</span>${today}</div>
    <div><span class="k">Online</span><span class="v tnum">${plural(D.devices.length, 'device')}${num(c) ? `, ${c >= 1e4 ? (c / 1e3).toFixed(1) + 'k' : c.toLocaleString()} connections` : ''}</span></div>
    <div><span class="k">${ispTile(11)}${esc(ispName())}</span><span class="v"><a href="https://speed.cloudflare.com/" target="_blank" rel="noopener">Speed test ↗</a></span></div>
    <div><span class="k">WAN IP</span><span class="v sen tnum">${esc(w.ip4 || '—')}</span></div>
    <div><span class="k">Gateway IP</span><span class="v sen tnum">${esc(r.lan_ip || '—')}</span></div>`);
  put('hFoot', [r.firmware, r.soc].filter(Boolean).map(esc).join(' · '));
}

/* 2. traffic chart (canvas) */
const HR = { h1: [60, 60, 'Last hour'], d1: [144, 600, 'Last 24 hours'], w1: [168, 3600, 'Last 7 days'], m1: [120, 21600, 'Last 30 days'] };
const G = {};   // geometry of the last draw, for hover
const dashV = $('v-dash'), cv = $('cCv'), xtip = $('xtip');
const cssv = n => getComputedStyle(dashV).getPropertyValue(n).trim() || getComputedStyle(root).getPropertyValue(n).trim();
const rgba = (hex, a) => { const m = hex.replace('#', ''), n = parseInt(m.length === 3 ? m.replace(/./g, '$&$&') : m, 16); return `rgba(${n >> 16 & 255},${n >> 8 & 255},${n & 255},${a})`; };
function hser() {
  const N = HR[S.range][0], h = D.history[S.range], cut = a => a.slice(-N), s = S.series;
  if (s === 'flows') return [{ k: 'd', a: cut(h.c), col: '--cat-1', name: 'Open connections', unit: '', fill: true }];
  if (s === 'wifi') return [{ k: 'd', a: cut(h.w), col: '--cat-3', name: 'Wi-Fi to devices', unit: 'Mbps', fill: true }];
  return [{ k: 'd', a: cut(h.d), col: '--cat-1', name: 'Download', unit: 'Mbps', fill: true }, { k: 'u', a: cut(h.u), col: '--cat-2', name: 'Upload', unit: 'Mbps' }];
}
function drawChartHead() {
  if ((S.series === 'flows' && !D.has('flows')) || (S.series === 'wifi' && !wifiAny())) S.series = 'wan';
  const wifiOnly = D.ap && D.uplink && D.uplink.counted === 'wifi';   // then the first series already is the Wi-Fi
  if (S.series === 'wifi' && wifiOnly) S.series = 'wan';
  document.querySelectorAll('#cTab .chip').forEach(b => { b.hidden = (b.dataset.s === 'flows' && !D.has('flows')) || (b.dataset.s === 'wifi' && (!wifiAny() || wifiOnly)); if (b.dataset.s === 'wan') b.textContent = wanName(); });
  $('cTab').hidden = [...$('cTab').children].filter(b => !b.hidden).length < 2;   // one choice is no choice
  $('cH2').textContent = wifiOnly ? 'Wi-Fi traffic' : 'Traffic';
  const [N, step, name] = HR[S.range], rawTt = D.history.totals[S.range], tt = (() => {
    if (!rawTt || S.range !== 'm1') return rawTt;
    const tW = D.history.totals.w1 || {}, tD = D.history.totals.d1 || {}, tH = D.history.totals.h1 || {};
    let dayRx = 0, dayTx = 0, dayWifi = 0;
    if (typeof DAYC === 'object' && DAYC) {
      for (const j of Object.values(DAYC)) {
        if (!j || j._err || !j.dev || Array.isArray(j.dev)) continue;
        for (const dv of Object.values(j.dev)) {
          if (!dv || typeof dv !== 'object') continue;
          dayRx += +(dv.rx || 0);
          dayTx += +(dv.tx || 0);
        }
      }
    }
    return {
      ...rawTt,
      rx_bytes: Math.max(rawTt.rx_bytes || 0, tW.rx_bytes || 0, tD.rx_bytes || 0, tH.rx_bytes || 0, dayRx),
      tx_bytes: Math.max(rawTt.tx_bytes || 0, tW.tx_bytes || 0, tD.tx_bytes || 0, tH.tx_bytes || 0, dayTx),
      wifi_bytes: Math.max(rawTt.wifi_bytes || 0, tW.wifi_bytes || 0, tD.wifi_bytes || 0, tH.wifi_bytes || 0, dayWifi),
      span_s: Math.max(rawTt.span_s || 0, tW.span_s || 0, tD.span_s || 0)
    };
  })(), ser = hser(), a = ser[0].a, r = D.router, w = D.wan, ct = r.conntrack;
  $('cRange').children[1].textContent = name;
  setOn('#cTab .chip', b => b.dataset.s === S.series);
  // a young install has less than the full range: say how much the total really covers
  const low = !tt || tt.span_s >= N * step * .95 ? name.toLowerCase() : tt.span_s < 7200 ? `last ${Math.max(1, Math.round(tt.span_s / 60))} min` : tt.span_s < 172800 ? `last ${Math.round(tt.span_s / 3600)} h` : `last ${(tt.span_s / 86400).toFixed(1)} days`;
  const dt = '<span class="dt"> · </span>', when = t => S.range === 'h1' || S.range === 'd1' ? clk(t) : dayLb(t);
  let pk = ''; if (a.length) { const m = Math.max(...a), t = nowS() - (a.length - 1 - a.indexOf(m)) * step; pk = `${dt}peak ${m.toLocaleString()}${S.series === 'flows' ? '' : ' Mbps'} at ${when(t)}`; }
  if (S.series === 'flows') { put('cBig', num(ct.count) ? ct.count.toLocaleString() : '—'); put('cSub', `connections open now${ct.max > 0 ? ` of ${ct.max.toLocaleString()} allowed` : ''}${pk}`); }
  else if (S.series === 'wifi') { put('cBig', tt && num(tt.wifi_bytes) ? bytes(tt.wifi_bytes) : '—'); put('cSub', `sent to Wi-Fi devices in the ${low}${pk}`); }
  else if (tt) { put('cBig', bytes(tt.rx_bytes + tt.tx_bytes)); put('cSub', `in the ${low}${dt}${ADN}${bytes(tt.rx_bytes)} ${AUP}${bytes(tt.tx_bytes)}${pk}`); }
  else { put('cBig', bytes((w.today_rx_bytes || 0) + (w.today_tx_bytes || 0))); put('cSub', `today${pk}`); }
  const lg = ser.map(s => [s.k, s.name, s.col, '']); if (S.series !== 'flows' && D.has('flows')) lg.push(['c', 'Connections', '--cat-o', 'bar']);
  put('cLeg', lg.map(([k, n, c, cls]) => `<button class="lgt" data-k="${k}" aria-pressed="${S.show[k]}" style="--c:var(${c})"><i class="${cls}"></i>${n}</button>`).join(''));
}
function drawChart() {
  const box = $('cPlot'), W = box.clientWidth, H = box.clientHeight; if (!W || !D) return;
  const dpr = Math.min(3, window.devicePixelRatio || 1); if (cv.width !== Math.round(W * dpr) || cv.height !== Math.round(H * dpr)) { cv.width = Math.round(W * dpr); cv.height = Math.round(H * dpr); }
  const c = cv.getContext('2d'); c.setTransform(dpr, 0, 0, dpr, 0, 0); c.clearRect(0, 0, W, H);
  const [N, step, name] = HR[S.range], h = D.history[S.range], conn = S.series === 'flows', all = hser(), ser = all.filter(s => S.show[s.k]), cc = h.c.slice(-N), now = nowS();
  const strip = !conn && S.show.c && cc.length > 1 && D.has('flows'), L = 0, R = 40, T = 28, B = 22, SH = strip ? 44 : 0, y0 = H - B - SH - (strip ? 14 : 0), x1 = W - R;
  const t3 = cssv('--t3'), t1 = cssv('--t1'), hair = cssv('--hair'), tile = cssv('--tile'), font = cssv('--font') || 'Inter, sans-serif';
  const max = Math.max(10, ...ser.flatMap(s => s.a)) * 1.12, pow = 10 ** Math.floor(Math.log10(max / 4));
  const stp = [1, 2, 5, 10].map(m => m * pow).find(s => max / s <= 4), top = Math.ceil(max / stp) * stp;
  const x = i => L + 4 + (i / (N - 1)) * (x1 - L - 8), y = v => T + (y0 - T) * (1 - v / top);
  Object.assign(G, { N, step, x, y, x1, y0, ser, strip, cc, lo: N - Math.max(1, ...all.map(s => s.a.length), strip ? cc.length : 0) });
  c.font = `11px ${font}`; c.textBaseline = 'middle';
  // one axis: hairline grid, labels in the right gutter
  for (let v = 0; v <= top + stp / 2; v += stp) { const yy = Math.round(y(v)) + .5; c.strokeStyle = hair; c.lineWidth = 1; c.beginPath(); c.moveTo(L, yy); c.lineTo(x1, yy); c.stroke();
    c.fillStyle = t3; c.textAlign = 'left'; c.fillText(v >= 1e4 ? v / 1e3 + 'k' : String(+v.toFixed(1)), x1 + 8, yy); }
  c.textAlign = 'right'; c.fillStyle = t3; c.fillText(conn ? 'Open' : 'Mbps', W, 8);
  const xl = S.range === 'h1' ? ['60 min ago', '45', '30', '15', 'Now'] : S.range === 'd1' ? [0, 1, 2, 3].map(i => hourLb(now - (4 - i) * 21600)).concat('Now')
    : S.range === 'w1' ? ['7 days ago', '5 d', '3.5 d', '2 d', 'Now'] : ['30 days ago', '22 d', '15 d', '7 d', 'Now'];
  xl.forEach((t, i) => { c.textAlign = i === 0 ? 'left' : i === 4 ? 'right' : 'center'; c.fillStyle = i === 4 ? t1 : t3; c.fillText(t, i === 0 ? L : i === 4 ? x1 : x(i / 4 * (N - 1)), H - 8); });
  // connections: its own small panel under the chart, sharing the time axis (no second y-axis on the main plot)
  if (strip) { const cm = Math.max(...cc, 1), sy = H - B, bw = Math.max(1.5, Math.min(4, (x1 - L) / N * .5)), o = N - cc.length;
    c.fillStyle = cssv('--cat-o'); cc.forEach((v, i) => { if (!v) return; const hh = Math.max(2, (SH - 16) * v / cm); c.beginPath(); if (c.roundRect) c.roundRect(x(i + o) - bw / 2, sy - hh, bw, hh, bw / 2); else c.rect(x(i + o) - bw / 2, sy - hh, bw, hh); c.fill(); });
    c.fillStyle = t3; c.textAlign = 'left'; c.fillText('Open connections', L, sy - SH + 6); c.fillText(cm >= 1e3 ? (cm / 1e3).toFixed(1) + 'k' : cm, x1 + 8, sy - (SH - 16)); }
  // crash markers: a dashed line down the plot, glyph on top (the glyph is a real button over the canvas)
  const marks = D.events.filter(e => e.who === 'router' && e.kind === 'crash' && now - e.ts < (N - 1) * step).map(e => [e, Math.round(x((N - 1) * (1 - (now - e.ts) / ((N - 1) * step)))) + .5]);
  marks.forEach(([, xx]) => { c.strokeStyle = rgba(cssv('--drop'), .7); c.setLineDash([3, 3]); c.beginPath(); c.moveTo(xx, 22); c.lineTo(xx, y0); c.stroke(); c.setLineDash([]); });
  const mk = marks.map(([e]) => e.ts).join(), mtip = e => { const why = crashWhy(e); return `<b>${Box()} crashed</b> at ${clk(e.ts)}, ${esc(ago(e.ts))}.${why ? ` ${esc(why.replace(/^./, s => s.toUpperCase()))}.` : ''} Details in Logs.`; };
  if (box.__m !== mk) { box.__m = mk; box.querySelectorAll('.mark').forEach(n => n.remove());
    box.insertAdjacentHTML('beforeend', marks.map(([e]) => `<button class="mark" data-go="logs" data-lf="crash" data-at="${e.ts}" aria-label="${Box()} crashed at ${clk(e.ts)}">${SI('drop')}</button>`).join('')); }
  box.querySelectorAll('.mark').forEach((b, i) => { b.style.left = marks[i][1] + 'px'; b.dataset.tip = mtip(marks[i][0]); });
  // the series: thin lines, a soft fill under the main one
  ser.forEach(s => { const a = s.a, o = N - a.length, col = cssv(s.col); if (a.length < 2) return;
    c.beginPath(); a.forEach((v, i) => i ? c.lineTo(x(i + o), y(v)) : c.moveTo(x(i + o), y(v)));
    if (s.fill) { const p = new Path2D(); a.forEach((v, i) => i ? p.lineTo(x(i + o), y(v)) : p.moveTo(x(i + o), y(v))); p.lineTo(x(N - 1), y0); p.lineTo(x(o), y0); p.closePath();
      const g = c.createLinearGradient(0, T, 0, y0); g.addColorStop(0, rgba(col, .26)); g.addColorStop(1, rgba(col, .02)); c.fillStyle = g; c.fill(p); }
    c.strokeStyle = col; c.lineWidth = 1.5; c.lineJoin = 'round'; c.lineCap = 'round'; c.stroke(); });
  if (all[0].a.length < 2) { c.font = `13px ${font}`; c.textAlign = 'center'; c.fillStyle = t3;
    c.fillText(`No history yet. First point in ${S.range === 'h1' ? 'a minute' : S.range === 'd1' ? '10 minutes' : S.range === 'w1' ? 'an hour' : '6 hours'}.`, (L + x1) / 2, (T + y0) / 2, x1 - L - 16); c.font = `11px ${font}`; }
  // direct label on the peak of the main series
  const m = ser.find(s => s.k === 'd');
  if (m && m.a.length > 1 && S.hi == null) { const mx = Math.max(...m.a), px = x(m.a.indexOf(mx) + N - m.a.length), py = y(mx), tx = conn ? mx.toLocaleString() : mx + ' Mbps';
    c.fillStyle = cssv(m.col); c.strokeStyle = tile; c.lineWidth = 2; c.beginPath(); c.arc(px, py, 3.5, 0, 7); c.fill(); c.stroke();
    c.font = `500 11px ${font}`; const tw = c.measureText(tx).width, lx = Math.min(x1 - tw / 2 - 2, Math.max(L + tw / 2 + 2, px)); c.textAlign = 'center'; c.lineWidth = 4; c.strokeStyle = tile; c.strokeText(tx, lx, py - 12); c.fillStyle = t1; c.fillText(tx, lx, py - 12); }
  // hover / keyboard cursor
  if (S.hi != null) { const xx = Math.round(x(S.hi)) + .5; c.strokeStyle = cssv('--hair-2'); c.lineWidth = 1; c.beginPath(); c.moveTo(xx, T - 6); c.lineTo(xx, strip ? H - B : y0); c.stroke();
    ser.forEach(s => { const v = s.a[S.hi - (N - s.a.length)]; if (v == null) return; c.fillStyle = cssv(s.col); c.strokeStyle = tile; c.lineWidth = 2; c.beginPath(); c.arc(x(S.hi), y(v), 4, 0, 7); c.fill(); c.stroke(); }); }
  const tt = D.history.totals[S.range], low = name.toLowerCase();
  cv.setAttribute('aria-label', (conn ? `Open connections, ${low}.` : `${S.series === 'wifi' ? 'Wi-Fi' : wanName()} traffic, ${low}${tt ? `: ${bytes(tt.rx_bytes)} down, ${bytes(tt.tx_bytes)} up` : ''}.`) + ' Use the left and right arrow keys to read values.');
}
function chartTip() {
  if (S.hi == null) return xtip.classList.remove('on');
  const { N, step, x, y, ser, cc } = G, t = nowS() - (N - 1 - S.hi) * step, r = cv.getBoundingClientRect(), at = a => a[S.hi - (N - a.length)];
  const when = S.range === 'm1' || S.range === 'w1' ? dayLb(t) + ', ' + hourLb(t) : clk(t);
  xtip.innerHTML = `<b>${when}</b>` + ser.filter(s => at(s.a) != null).map(s => `<br>${s.name} ${at(s.a).toLocaleString()}${s.unit ? ' ' + s.unit : ''}`).join('') + (G.strip && at(cc) != null ? `<br>${at(cc).toLocaleString()} connections` : '');
  xtip.classList.add('on'); const w = xtip.offsetWidth, vw = root.clientWidth, top = Math.min(...ser.map(s => y(at(s.a) ?? 0)), G.y0);
  xtip.style.left = Math.max(8, Math.min(vw - w - 8, r.left + x(S.hi) - w / 2)) + 'px'; xtip.style.top = Math.max(8, r.top + top - xtip.offsetHeight - 12) + 'px';
}
const hover = i => { if (i === S.hi || !G.N) return; S.hi = i; drawChart(); chartTip(); };
const hclamp = i => Math.max(G.lo, Math.min(G.N - 1, i));
cv.addEventListener('pointermove', e => { if (!G.N) return; const r = cv.getBoundingClientRect(), f = (e.clientX - r.left - 4) / (G.x1 - 8); hover(f < -.01 || f > 1.02 ? null : hclamp(Math.round(f * (G.N - 1)))); });
cv.addEventListener('pointerleave', () => hover(null));
cv.addEventListener('blur', () => hover(null));
cv.addEventListener('keydown', e => { const d = { ArrowLeft: -1, ArrowRight: 1, Home: -1e9, End: 1e9 }[e.key]; if (e.key === 'Escape') return hover(null); if (!d || !G.N) return; e.preventDefault(); hover(hclamp((S.hi ?? G.N - 1) + (S.hi == null && d === -1 ? 0 : d))); });

/* 3. radios, top devices, top apps */
const tilesN = (el, max = 10) => Math.max(3, Math.min(max, Math.floor((el.clientWidth + 4) / 74)));
/* An access point has no ad blocker card and no "Top apps", which leaves its left column short:
   the radios go there (#cardRd) and the devices take the whole row. Also called before the first
   answer when this was an access point last time, so nothing jumps when the answer arrives. */
function placeRadios(alone) {
  const tops = $('cardTop').querySelector('.tops'), rg = $('tRad').closest('.tg');
  if (alone !== (rg.parentNode === $('cardRd'))) alone ? $('cardRd').append(rg) : tops.prepend(rg);
  $('cardRd').hidden = !alone; $('tApp').closest('.tg').hidden = alone; tops.classList.toggle('one', alone);
}
/* the same rule as usingNow(): measured per-flow speeds when flow_bytes is ok, else media-CDN + freshness guess. */
const likelyLead = d => PM.usingLead(d, { flowBytes: D.has('flow_bytes'), now: nowS() });
const IDLE_BPS = 8e4;   // 10 KB/s
function drawWho() {
  const devs = localDevs();
  // An access point has no ad blocker card, which leaves the left column short: the radios go
  // there and the devices take the whole row. Done before the tiles are counted (their width changes).
  const alone = apOff('adblock') && apOff('dns');
  placeRadios(alone);
  const wired = devs.filter(d => d.link === 'wired').length;
  put('tRn', D.radios.length ? plural(D.radios.length, 'radio') : '');
  put('tRad', D.radios.map(x => { const b = x.band, n = devs.filter(d => d.band === b && !d.node).length, opts = widths(b, x);
    return `<button data-go="radios" aria-label="${b} GHz, ${esc(x.ssid)}, channel ${esc(x.channel)}, ${esc(x.width_mhz)} MHz wide, ${plural(n, 'device')}"><span class="sq">${svgI('radio', 18)}</span>
      <span class="l1"><b>${b} GHz</b><span>${plural(n, 'device')}</span></span>
      <span class="l2"><span><span class="sen">${esc(x.ssid)}</span> · channel ${esc(x.channel)}</span></span>
      <span class="l2" style="justify-content:flex-start"><span class="wsel" role="img" aria-label="Channel width ${esc(x.width_mhz)} MHz" data-tip="Channel width in use: ${esc(x.width_mhz)} MHz">${opts.map(v => `<span class="${v === x.width_mhz ? 'on' : ''}">${v}</span>`).join('')}<span style="padding-left:2px">MHz</span></span></span></button>`; }).join('')
    + (wired ? `<button data-go="clients" aria-label="Wired, ${plural(wired, 'device')}"><span class="sq">${svgI('eth', 18)}</span><span class="l1"><b>Wired</b><span>${plural(wired, 'device')}</span></span><span class="l2"><span>connected by cable</span></span></button>` : '')
    || `<span class="note">${D.has('wifi') ? 'No radios reported.' : esc(D.why('wifi'))}</span>`);
  // alone in the row: one line of as many as fit when that is 8 or more, else two lines (a phone)
  const nd = tilesN($('tDev'), alone ? 24 : 10), top = [...devs].sort((a, b) => (b.down_bps || 0) - (a.down_bps || 0) || b._t - a._t || a.mac.localeCompare(b.mac)).slice(0, alone && nd >= 8 ? nd : nd * 2);
  // not all of them fit: say so, and lead to the rest
  $('tDall').hidden = top.length >= devs.length; $('tDall').textContent = `All ${devs.length}`; $('tDall').setAttribute('aria-label', `All ${devs.length} devices`);
  $('tDev').style.setProperty('--n', nd);
  put('tDn', devs.length ? 'download speed now' : '');
  put('tDev', top.map(d => { const nr = d.down_bps == null, idle = !nr && d.down_bps < IDLE_BPS, lk = likelyLead(d), lb = esc(d._c.label);
    const lkTip = !lk ? ''
      : lk.kind === 'app' ? `<br>${lk.verb} ${esc(lk.name)}${lk.measured ? ` (${mbps(lk.bps)} Mbps)` : ', probably'}`
      : lk.kind === 'site' ? `<br>Pulling ${mbps(lk.bps)} Mbps from ${esc(lk.name)}${lk.measured ? '' : ', probably'}`
      : `<br>${lk.measured ? 'Peer-to-peer traffic' : 'Probably peer-to-peer traffic'}`;
    return `<button class="tile${idle || nr ? ' idle' : ''}" data-dev="${esc(d.mac)}" data-tip="${esc(`<b>${lb}</b>${d.me ? ' (this device)' : ''}<br>${nr ? 'No speed reading for this device' : `↓ ${mbps(d.down_bps)} ↑ ${mbpsOr(d.up_bps)} Mbps`}${lkTip}<br>${esc(linkTxt(d))}`)}"><span class="sq dv">${devIcon(d, 22)}${d.me ? '<i class="you">You</i>' : ''}${lk && lk.kind === 'app' ? appTile(lk.name, 12, 'badge') : ''}</span><span class="v">${nr ? '—' : idle ? 'idle' : mbps(d.down_bps) + ' Mbps'}</span><span class="nm">${lb}</span></button>`; }).join('') || '<span class="note" style="grid-column:1 / -1">No devices online.</span>');
  // apps: how many devices have a live connection to each; the decayed lookup count only breaks ties
  const q = D.dns, look = Object.fromEntries(q.apps), agg = {};
  devs.forEach(d => ((d.using && d.using.apps) || []).forEach(([n, c]) => { if (c > 0) (agg[n] = agg[n] || []).push(d._c.label); }));
  const na = tilesN($('tApp')), apps = Object.entries(agg).sort((a, b) => b[1].length - a[1].length || (look[b[0]] || 0) - (look[a[0]] || 0) || a[0].localeCompare(b[0])).slice(0, na * 2);
  $('tApp').style.setProperty('--n', na);
  put('tAn', apps.length ? 'devices connected to each' : '');
  put('tApp', apps.map(([n, ds]) => `<button class="tile" data-app="${esc(n)}" data-tip="${esc(`<b>${esc(n)}:</b> ${ds.map(esc).join(', ')}`)}">${appTile(n, 24, 'sq')}<span class="v">${plural(ds.length, 'device')}</span><span class="nm">${esc(n)}</span></button>`).join('')
    || `<span class="note" style="grid-column:1 / -1">${!D.has('dns') ? esc(D.why('dns')) : !D.has('flows') ? esc(D.why('flows')) : q.logging ? 'No device has a named app open right now.' : 'App names come from DNS logging, which is switched off.'}</span>`);
}

/* 4. Wi-Fi: retries per device, four health checks, every device along the signal axis */
function drawWifi() {
  if (offCard('cardW', 'Wi-Fi', wifiAny() ? '' : D.why('wifi'))) return;
  const devs = homeWifi(), far1 = devs.some(d => d.node) ? 'Weak signal' : `Far from the ${BOX()}`, q = D.dns.today, n = devs.length, pct = (a, b) => b ? a / b * 100 : 100, asked = q.forwarded + q.cached;
  const { fast, total } = PM.fastLinks(devs);
  const { good, total: sigTotal } = PM.goodSignals(devs);
  const ipok = devs.filter(d => d.ip || d.node).length;
  const dnsok = D.has('dns') && asked ? pct(asked - q.failed, asked) : 100;
  const chk = [['Good signal', sigTotal ? pct(good, sigTotal) : null, `${good} of ${sigTotal}`, 'Stronger than −70 dBm'], ['Fast link', total ? pct(fast, total) : null, `${fast} of ${total}`, 'At least 24 Mbps on 2.4 GHz, 100 Mbps on 5 and 6 GHz']].concat(D.ap ? [] : [['Has IP', pct(ipok, n), `${ipok} of ${n}`, 'Got an address from the router'], ['DNS answered', dnsok, !D.has('dns') ? '—' : (dnsok >= 99.95 ? '100' : dnsok.toFixed(1)) + '%', D.has('dns') ? `${q.failed} of ${asked.toLocaleString()} lookups went unanswered` : esc(D.why('dns')).replace(/\.$/, '')]]);
  const scored = chk.filter(c => c[1] != null);
  const all = scored.length ? Math.round(scored.reduce((s, c) => s + c[1], 0) / scored.length) : 100, g = v => v >= 90 ? 'ok' : v >= 50 ? 'slow' : 'drop';   // amber for partial, red only when under half
  const none = n === 0 || !scored.length;   // nothing on Wi-Fi: no score, no ticks (0 of 0 is not "every device is fine")
  const sum = PM.wifiSummary(devs, BOX());
  put('wBig', none ? '—<span class="sr"> No Wi-Fi health score</span>' : `${all}%<span class="sr"> Wi-Fi health</span>`);
  put('wSub', sum.kind === 'none' || sum.kind === 'off' ? `<span>${esc(sum.text)}</span>` : `<span class="itx">${gl(sum.kind)}<span>${esc(sum.text)}</span></span>`);   // .itx: wrapped lines start under the text, not under the icon
  $('wBig').dataset.tip = 'Wi-Fi health: the average of the available checks below.'; $('wBig').tabIndex = 0;
  $('wChk').classList.toggle('two', chk.length === 2); $('wFar').textContent = far1;
  put('wChk', chk
    .map(([k, v, t, tip]) => v == null || (none && k !== 'DNS answered') ? `<div tabindex="0" data-tip="${k}: ${tip}."><div class="k"><span>${k}</span></div><div class="bar"></div><div class="v dim">—</div></div>`
      : `<div tabindex="0" data-tip="${k}: ${Math.round(v)}%. ${tip}."><div class="k"><span>${k}</span></div><div class="bar"><b style="width:${v}%;background:var(--${g(v)})"></b></div><div class="v">${SI(g(v))}<span class="sr">${SW[g(v)]}: </span>${t}</div></div>`).join(''));
  // signal: one marker per device on a dBm axis; markers that would collide stack upwards
  const tr = $('wSwarm'), TW = tr.clientWidth; if (!TW) return;
  const dia = innerWidth <= 760 ? 24 : 28, PAD = dia / 2 + 2, GAP = dia + 4, f = s => Math.min(1, Math.max(0, (s + 90) / 60)), px = s => PAD + f(s) * (TW - 2 * PAD), end = [];
  const pts = devs.filter(d => d.sig).sort((a, b) => a.sig - b.sig || a.mac.localeCompare(b.mac)).map(d => { const x = px(d.sig); let l = 0; while (end[l] != null && x - end[l] < GAP) l++; end[l] = x; return { d, x, l }; });
  const lanes = Math.max(1, end.length), hgt = lanes * GAP + 40;
  const ph = `${TW}|` + pts.map(({ d, x, l }) => { const far = d.sig <= -70, lb = esc(d._c.label);
    return `<button class="pt${d.band === '2.4' ? ' b24' : ''}${far ? ' weak' : ''}${d.me ? ' me' : ''}" style="left:${x.toFixed(1)}px;bottom:${8 + l * GAP}px" data-dev="${esc(d.mac)}" data-tip="${esc(`<b>${lb}</b>${d.me ? ' (you)' : ''}<br>${d.sig} dBm, ${d.band} GHz${onWhere(d) ? ' ' + esc(onWhere(d)) : ''}${far ? `<br>${far1}` : ''}`)}" aria-label="${lb}, ${d.sig} dBm, ${d.band} GHz${onWhere(d) ? ' ' + esc(onWhere(d)) : ''}${far ? `, ${far1.toLowerCase()}` : ''}">${devIcon(d, 14)}</button>`; }).join('');
  if (tr.__h !== ph) { tr.__h = ph; tr.querySelectorAll('.pt').forEach(x => x.remove()); tr.insertAdjacentHTML('beforeend', ph.slice(ph.indexOf('|') + 1));
    tr.style.minHeight = hgt + 'px'; tr.querySelector('.far').style.width = px(-70) + 'px';
    $('wTicks').innerHTML = [-90, -80, -70, -60, -50, -40, -30].map(s => `<span class="${s === -70 ? 'cur' : ''}" style="left:${px(s)}px">${s === -90 ? 'Weaker' : s === -30 ? 'Stronger' : String(s).replace('-', '−')}</span>`).join(''); }
}
function drawRetry() {
  // one row per band on a shared scale; one dot per device, so one device still reads as a position on the scale
  if (!wifiAny()) return;
  const devs = homeWifi().filter(d => d.node ? d.retry != null : D.has('wifi_retries')), bands = BANDS.filter(b => D.radios.concat(D.apRadios).some(x => x.band === b));
  if (!D.has('wifi_retries') && !devs.length) { put('wRet', ''); return put('wRetN', esc(D.why('wifi_retries'))); }
  const TH = [0, 5, 10, 15, 20, 25, 35], LB = ['0%', '5%', '10%', '15%', '20%', '25%', '35%+'];
  put('wRet', '<span></span>' + LB.map(l => `<span class="h">${l}</span>`).join('') + bands.map(b => { const ds = devs.filter(d => d.band === b);
    return `<span class="bn">${b} GHz</span>` + TH.map((t, i) => { const a = ds.filter(d => (d.retry || 0) >= t && (i === 6 || (d.retry || 0) < TH[i + 1])), cls = i >= 5 ? ' d' : i >= 2 ? ' s' : '', show = a.slice(0, a.length > 8 ? 7 : 8);
      return `<span class="c${a.length ? ' on' : ''}${cls}" role="img" aria-label="${b} GHz, ${LB[i]} retries: ${plural(a.length, 'device')}">${show.map(d => `<i tabindex="0" data-tip="${esc(`<b>${esc(d._c.label)}</b><br>${(d.retry || 0).toFixed(1)}% of packets resent, ${b} GHz${onWhere(d) ? ' ' + esc(onWhere(d)) : ''}`)}"></i>`).join('')}${a.length > show.length ? `<span style="font-size:8px">+${a.length - show.length}</span>` : ''}</span>`; }).join(''); }).join(''));
  const bad = devs.filter(d => (d.retry || 0) >= 10).sort((a, b) => b.retry - a.retry), low = devs.filter(d => (d.retry || 0) < 5).length;
  put('wRetN', !devs.length ? 'Nothing is connected over Wi-Fi.' : bad.length ? `${esc(bad[0]._c.label)} resends ${Math.round(bad[0].retry)}% of its packets on ${bad[0].band} GHz${bad[0].node ? ` (${esc(apName(bad[0]))})` : ''}${bad.length > 1 ? `, and ${plural(bad.length - 1, 'other')} 10% or more` : ''}. ${low} of ${devs.length} stay under 5%.` : `${low} of ${devs.length} devices resend under 5% of packets.`);
}

/* 5. router health, ad blocker */
const ssh = () => D.ssh_guard;   // vendor extra (caps.vendor has 'ssh_guard'), absent on stock OpenWrt
function drawHealth() {
  const r = D.router, rows = healthRows(r), crashes = crashList(), why = crashWhy(crashes[0]), used = num(r.mem_total_bytes) && num(r.mem_avail_bytes) ? r.mem_total_bytes - r.mem_avail_bytes : null, mp = rows.mem.p, g = ssh();
  put('rWarn', (crashes.length ? `<div class="inset xr act">${SI('drop')}<div><b><span class="sr">Problem: </span>${crashes.length} ${crashes.length === 1 ? 'crash' : 'crashes'} in the last 24 h</b><small>Last at ${clk(crashes[0].ts)}. ${why ? `Cause: ${esc(why)}.` : 'The cause was not recorded.'}</small></div><button class="btn2 ghost" data-go="logs" data-lf="crash">Logs</button></div>` : '')
    + (g && g.ok === false ? `<div class="inset xr">${SI('drop')}<div><b><span class="sr">Problem: </span>SSH is down</b><small>${esc(sshTxt(g))}</small></div></div>` : ''));
  $('rWarn').hidden = !$('rWarn').__h;
  put('rDuo', `<div class="xstat"><div class="k"><span>Processor</span></div><div class="bn2"><span class="xbig">${num(r.cpu_pct) ? Math.round(r.cpu_pct) + '%' : '—'}</span>${num(r.load1) ? `<span class="note" tabindex="0" data-tip="Load average. Above the number of cores means work is queueing.">load ${r.load1.toFixed(2)}</span>` : ''}</div><div class="spk sm q t" id="rCpu" tabindex="0" data-tip="Processor, last ${r.cpu_hist.length} samples">${SPK(28)}</div></div>
    <div class="xstat"><div class="k"><span>Memory</span></div><div class="bn2"><span class="xbig">${mp == null ? '—' : Math.round(mp) + '%'}</span>${used == null ? '' : `<span class="note">${mb(used).replace(/ MB$/, / MB$/.test(mb(r.mem_total_bytes)) ? '' : ' MB')} of ${mb(r.mem_total_bytes)}</span>`}</div><div class="spk sm q t" id="rMem" tabindex="0" data-tip="Memory, last ${r.mem_hist.length} samples">${SPK(28)}</div></div>`);
  $('rH2').textContent = `${Box()} health`;
  sparkInto($('rCpu'), r.cpu_hist); sparkInto($('rMem'), r.mem_hist, 50);
  put('rBars', [...(apOff('flows') ? [] : [rows.conn]), ...rows.store].map(({ k, v, p }) => `<div><span>${k}</span><span class="v">${esc(v)}</span><span class="bar" role="img" aria-label="${k} ${p == null ? 'unknown' : Math.round(p) + '% used'}"><b style="width:${p == null ? 0 : Math.max(1, p)}%${p == null ? ';min-width:0' : ''}" class="${p >= 90 ? 'r' : p >= 75 ? 'y' : ''}"></b></span></div>`).join(''));
}
function drawAd() {
  const a = adState(), q = D.dns.today;
  if (offCard('cardA', 'Ad blocker', a ? '' : D.why('adblock'), apOff('adblock'))) return;
  $('adOn').checked = a.on; $('adOn').disabled = !a.managed;
  let list = '', sub;
  $('adBig').classList.toggle('xstate', !a.on || !!(a.busy && !a.count));
  if (!a.on) { put('adBig', 'Off'); sub = 'Blocks ads, trackers and malware sites for every device on your network.'; }
  else if (a.busy && !a.count) { put('adBig', 'On'); sub = 'Downloading the block list. This takes a few seconds.'; }
  else { const pct = q.queries ? a.blocked_today / q.queries * 100 : 0;
    put('adBig', (a.blocked_today || 0).toLocaleString()); sub = `ads and trackers blocked today${a.blocked_today && q.queries ? `, ${pct < 10 ? pct.toFixed(1) : Math.round(pct)}% of all lookups` : ''}`;
    list = a.top.slice(0, 3).map(([d, c]) => `<div><span class="dm" data-tip="${esc(esc(d))}">${esc(d)}</span><span class="v">${c.toLocaleString()}</span>${a.managed ? `<button class="btn2 ghost" data-allow="${esc(d)}" aria-label="Allow ${esc(d)}">Allow</button>` : ''}</div>`).join('') || '<div><span class="note">Nothing blocked yet today.</span></div>'; }
  put('adSub', sub + (a.managed ? '' : `<br>${esc(AD_RO)}`) + (a.msg ? `<span class="itx">${gl('drop')}<span>${esc(a.msg)}</span></span>` : '')); put('adList', list); $('adList').hidden = !list;
  const tip = a.on && a.count ? `Block list: ${adDomains(a)}${a.busy ? ', updating' : ''}.` : ''; $('adBig').dataset.tip = tip; if (tip) $('adBig').tabIndex = 0; else $('adBig').removeAttribute('tabindex');
  put('adDuo', `<div class="xstat"><div class="k">Lookups today</div><div class="xbig">${D.has('dns') ? q.queries.toLocaleString() : '—'}</div></div><div class="xstat"><div class="k">Answered from cache</div><div class="xbig">${D.has('dns') && q.cached + q.forwarded ? Math.round(q.cached / (q.cached + q.forwarded) * 100) + '%' : '—'}</div></div>`);
}
/* 6. access points (nodes[]): only once the owner named one, or confirmed another lookout working as one */
// "1.8 ms" under Answering; when it is not: when it last answered
const apLat = n => n.latency_ms == null ? '' : `${n.latency_ms < 10 ? n.latency_ms.toFixed(1) : Math.round(n.latency_ms)} ms`;
const apWhen = n => n.state === 'down' ? (n.last_ok ? `Last answered ${ago(n.last_ok)}` : 'Has not answered yet') : n.state === 'ok' ? (PM.apShares(n) && n.stations != null ? plural(n.stations, 'device') : apLat(n)) : '';
const apAddr = n => n.ip || (n.why === 'no_address' ? 'Address not found' : 'Looking for its address');
function drawAps() {
  const l = D.aps, down = l.filter(n => n.state === 'down').length;
  $('cardAp').hidden = !l.length; if (!l.length) return;
  put('apNote', down ? `${down} of ${l.length} not answering` : plural(l.length, 'access point'));
  put('apList', l.map(n => { const st = PM.apState(n), w = apWhen(n);
    return `<li${n.state === 'down' ? ' class="down"' : ''} data-apgo="${esc(n.id)}" tabindex="0" role="link" aria-label="${esc(n.name)}: ${esc(st.t)}. Open its page."><span class="sq">${svgI('ap', 16)}</span><span class="apn"><b>${esc(n.name)}</b><small class="nw">${esc(apAddr(n))}</small></span>`
      + `<span class="aps"><span class="itx">${gl(st.k)}<span>${st.t}</span></span>${w ? `<small>${esc(w)}</small>` : ''}</span></li>`; }).join(''));
}
function drawDash() { drawHero(); drawChartHead(); drawChart(); drawWho(); drawWifi(); drawRetry(); drawHealth(); drawAd(); drawAps(); }

/* ---------- clients ---------- */
function visible() {
  const nf = netsOn();
  const af = apsOn();
  const devices = [...D.devices, ...D.offline].filter(d => (d.offline ? S.status.off : S.status.on && S.bands[connOf(d)] !== false)
    && S.types[d._c.kind] !== false && (!nf || netPass(d)) && (!af || apPass(d)));
  return PM.filterDevices(devices, S.q, S.deviceSort, (a, b) => (pos(a) - pos(b)) || byTraffic(a, b));
}
function deviceDownload() {
  const v = D && visible();
  if (!v?.length) return;
  downloadCSV(`lookout-devices-${dkey(new Date())}.csv`,
    ['name', 'ipv4', 'mac', 'status', 'connection', 'wifi_band_ghz', 'download_bps', 'upload_bps', 'last_seen_unix'],
    v.map(PM.deviceCSVRow));
}
const pos = d => { const i = ord.indexOf(d.mac); return i < 0 ? 1e9 : i; };
// the access point filter: shown once an access point shares its devices; 'self' is this box's own Wi-Fi. Only Wi-Fi
// devices belong to one: a wired or unknown link has no key, is not counted, and the filter leaves it alone
const apKey = d => d.node || (d.link === 'wifi' ? 'self' : null);
const apsOn = () => liveAps().length > 0;
const apPass = d => { const k = apKey(d); return !k || S.aps[k] !== false; };
const apL = d => apsOn() && d.node && !d.offline ? `<span class="netl">${esc(apName(d))}</span>` : '';
function drawFilters() {
  const devs = D.devices;
  $('fOn').textContent = devs.length; $('fOff').textContent = D.offline.length;
  // connection: the Wi-Fi bands this router has, then wired and unknown when any device is
  const cn = {}; devs.forEach(d => { const k = connOf(d); cn[k] = (cn[k] || 0) + 1; });
  const ck = ['5', '2.4', '6', 'wired', 'up', 'unknown'].filter(k => cn[k] || D.radios.some(x => x.band === k) || (k === 'wired' && D.has('wired_hosts') && D.cap('wired_hosts').ok && !(D.ap && !portKnown())));   // port unknown: nothing can be told to be on a cable here
  const ch = ck.map(k => `<label><input type="checkbox" data-band="${k}" ${S.bands[k] !== false ? 'checked' : ''}>${connName(k)} <span>${cn[k] || 0}</span></label>`).join('');
  if (drawFilters.c !== ch) $('fConn').innerHTML = drawFilters.c = ch;
  // network: every network the router serves, with how many devices are on each (offline ones too when shown)
  const nf = netsOn(), nc = {}; [...devs, ...(S.status.off ? D.offline : [])].forEach(d => { const k = netKey(d); nc[k] = (nc[k] || 0) + 1; });
  // (each with its subnet under the name: shown on phones too, not only on hover)
  const nh = (nf ? lanNets() : []).map(s => `<label class="netf"><input type="checkbox" data-net="${esc(s.id)}"><i>${esc(netLabel(s.id))}${s.cidr4 ? `<small>${esc(s.cidr4)}</small>` : ''}</i> <span>${nc[s.id] || 0}</span></label>`).join('');
  if (drawFilters.n !== nh) $('fNet').innerHTML = drawFilters.n = nh;   // (ticks set below: a toggle keeps its focus)
  $('fNet').parentNode.hidden = !nf;
  // access point: this box, then each one that shares its devices, with how many are on each
  const af = apsOn(), ac = {}; [...devs, ...(S.status.off ? D.offline : [])].forEach(d => { const k = apKey(d); if (k) ac[k] = (ac[k] || 0) + 1; });
  const ah = (af ? [...(D.radios.length ? [{ id: 'self', name: 'This ' + BOX() }] : []), ...liveAps()] : []).map(n => `<label><input type="checkbox" data-apf="${esc(PM.nodeKey(n))}">${esc(n.name)} <span>${ac[PM.nodeKey(n)] || 0}</span></label>`).join('');
  if (drawFilters.a !== ah) $('fAp').innerHTML = drawFilters.a = ah;
  $('fAp').parentNode.hidden = !af;
  document.querySelectorAll('#fpane input[data-apf]').forEach(i => i.checked = S.aps[i.dataset.apf] !== false);
  const kinds = {}; [...devs, ...(S.status.off ? D.offline : [])].forEach(d => kinds[d._c.kind] = (kinds[d._c.kind] || 0) + 1);
  const html = Object.entries(kinds).sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0])).map(([k, n]) => `<label><input type="checkbox" data-type="${esc(k)}" ${S.types[k] !== false ? 'checked' : ''}>${esc(k)} <span>${n}</span></label>`).join('');
  if (drawFilters.h !== html) $('fType').innerHTML = drawFilters.h = html;
  $('fType').parentNode.hidden = !html;   // no devices yet: no empty Device type heading
  document.querySelectorAll('#fpane input[data-status]').forEach(i => i.checked = S.status[i.dataset.status]);
  document.querySelectorAll('#fpane input[data-band]').forEach(i => i.checked = S.bands[i.dataset.band] !== false);
  document.querySelectorAll('#fpane input[data-net]').forEach(i => i.checked = S.nets[i.dataset.net] !== false);
  const n = (!S.status.on) + S.status.off + Object.values(S.bands).filter(v => v === false).length + Object.values(S.types).filter(v => v === false).length + (nf ? lanNets().filter(s => S.nets[s.id] === false).length : 0)
    + (af ? ['self', ...liveAps().map(PM.nodeKey)].filter(k => S.aps[k] === false).length : 0);
  const badge = $('fBadge'); if (badge) { badge.hidden = !n; badge.textContent = n; }
  $('fToggle').setAttribute('aria-expanded', S.fopen); $('fReset').hidden = !n;
  $('v-clients').classList.toggle('fopen', S.fopen); $('v-clients').classList.toggle('showd', S.md);
}
function drawList() {
  if (touchHold) return;
  const held = overList || Date.now() - usedAt < 4000 || $('clist').contains(document.activeElement);
  if (!held || !ord.length) ord = [...D.devices].sort(byTraffic).map(d => d.mac);
  const v = visible();
  const net = v.length ? '' : netEmpty();
  const today = getAllKnownDays()[0] || dkey(new Date());
  if (S.view === 'clients' && !S.md) ensureDevDays([today]);
  const dayRecs = DAYC[today] && !DAYC[today]._err && DAYC[today].dev && !Array.isArray(DAYC[today].dev) ? DAYC[today].dev : {};
  const devDataBytes = d => {
    const x = dayRecs[d.mac];
    const db = x ? Math.max(+(x.b || 0), (+(x.rx || 0)) + (+(x.tx || 0))) : 0;
    if (db > 0) return db;
    return !d.offline && Array.isArray(d.flows) ? d.flows.reduce((s, f) => s + (+f[3] || 0), 0) : 0;
  };
  const fmtConn = d => {
    if (d.offline) return d.last_seen ? `Offline · ${ago(d.last_seen)}` : 'Offline';
    if (away(d)) return onMain(d) ? 'Main router' : 'Remote';
    if (d.link === 'wifi') return `${esc(d.band)} GHz${d.sig ? ` · <span class="${d.sig <= -70 ? 'yellow' : ''}">${d.sig} dBm</span>` : ''}`;
    if (d.link === 'wired') return `Wired${d.port ? ` · Port ${esc(d.port)}` : ''}${d.speed_mbps ? ` (${d.speed_mbps}M)` : ''}`;
    return 'Local LAN';
  };
  const fmtPing = d => !d.offline && num(d.latency_ms) ? (d.latency_ms < 1 ? d.latency_ms.toFixed(1) : d.latency_ms < 10 ? d.latency_ms.toFixed(1) : Math.round(d.latency_ms)) + ' ms' : '—';
  $('clist').innerHTML = v.map(d => {
    const spd = d.offline || d.down_bps == null ? '—' : `↓ ${mbps(d.down_bps)} / ↑ ${mbpsOr(d.up_bps)} Mbps`;
    const db = devDataBytes(d), dataTxt = db > 0 ? bytes(db) : (d.offline ? '—' : '0 B');
    const stCls = d.offline ? 'off' : d.blocked || vpnBlk(d) ? 'blk' : '';
    const actSpd = !d.offline && (d._t || 0) >= 10e3;
    return `<li data-dev="${esc(d.mac)}" data-device-mac="${esc(d.mac)}" tabindex="0" class="${d.mac === S.sel ? 'sel' : ''} ${d.offline ? 'offl' : ''} ${d.me ? 'me' : ''}" role="option" aria-selected="${d.mac === S.sel}">
      <div class="cdev"><span class="st ${stCls}"></span><span class="ic">${devIcon(d, 18)}</span><span class="cmain"><span class="cname"><b>${esc(d._c.label)}</b>${d.me ? '<span class="you">You</span>' : ''}${d.blocked ? '<span class="tag red">Blocked</span>' : ''}${netL(d)}${apL(d)}${vpnL(d)}</span><span class="cmeta">${esc([d.ip || '', d.mac].filter(Boolean).join(' · '))}</span></span></div>
      <span class="cconn">${fmtConn(d)}</span>
      <span class="cping">${fmtPing(d)}</span>
      <span class="cspeed${actSpd ? ' act' : ''}">${spd}</span>
      <span class="cdata">${dataTxt}</span>
      <svg class="chev" viewBox="0 0 24 24" aria-hidden="true"><path d="m9 6 6 6-6 6"/></svg></li>`;
  }).join('') || net;
  const any = D.devices.length + D.offline.length, empty = $('cEmpty');
  $('clist').hidden = !v.length && !net;
  empty.hidden = !!v.length || !!net;
  const msg = any ? '<b role="status">No matching devices</b><span>Try a different search or clear the filters.</span><button class="btn" id="cClear">Clear filters</button>'
    : '<b role="status">No devices yet</b><span>Devices appear here when they connect to your network.</span>';
  if (!empty.hidden && empty.innerHTML !== msg) empty.innerHTML = msg;
  $('cMore').disabled = !v.length;
  $('v-clients').classList.toggle('nodev', !(D.devices.length + D.offline.length));
  $('clistCount').textContent = `${v.length} shown`;
}
/* ---------- using now (open connections + live speeds when flow_bytes is ok + lookups in the last 10 min) ---------- */
function usingNow(d) {
  if (d.offline || apOff('flows')) return '';
  if (!D.has('flows')) return `<div class="card unow"><div class="hhead"><b>Using now</b></div><p class="dim small upad unote">${esc(D.why('flows'))}</p></div>`;
  const fb = D.has('flow_bytes'), u = d.using || {}, all = u.apps || [], looked = all.filter(a => !(a[1] > 0)).slice(0, 6);
  const rateOf = new Map();
  if (fb && Array.isArray(u.rates)) for (const r of u.rates) if (Array.isArray(r) && r.length >= 4) rateOf.set(`${r[1]}:${r[0]}`, { dn: r[2], up: r[3], tot: r[2] + r[3] });
  const conn = n => n ? plural(n, 'connection') : '';
  let likely = '';
  const castName = k => k === 'AirPlay' ? 'AirPlay' : 'a cast stream', other = m => esc((D.byMac[m] || {})._c?.label || 'another device');
  if (u.cast) likely = `<span class="atile md soft">${svgI('tv', 16)}</span><span>Receiving ${castName(u.cast.kind)} from ${other(u.cast.from)}, probably. ${mbpsOr(d.down_bps)} Mbps is coming from that device over Wi-Fi.</span>`;
  else if (u.castto) likely = `<span class="atile md soft">${svgI('tv', 16)}</span><span>Sending ${castName(u.castto.kind)} to ${other(u.castto.to)}, probably. ${mbpsOr(d.up_bps)} Mbps is going to it over Wi-Fi.</span>`;
  else {
    const lead = likelyLead(d);
    if (lead) {
      if (lead.kind === 'app') likely = `${appTile(lead.name, 14, 'md')}<span>${lead.measured ? `${lead.verb} ${esc(lead.name)} · ${mbps(lead.bps)} Mbps.` : `${lead.verb} ${esc(lead.name)}, probably. The device is pulling ${mbps(d.down_bps)} Mbps.`}</span>`;
      else if (lead.kind === 'site') likely = `${domTile(lead.name, 14, 'md')}<span>${lead.measured ? `Pulling ${mbps(lead.bps)} Mbps from ${esc(lead.name)}.` : `Pulling ${mbps(d.down_bps)} Mbps from ${esc(lead.name)}, probably.`}</span>`;
      else if (lead.kind === 'p2p') likely = `<span class="atile md soft">${svgI('p2p', 16)}</span><span>${lead.measured ? `Peer-to-peer traffic (like torrents) at ${mbps(lead.bps)} Mbps.` : `Probably peer-to-peer traffic (like torrents) at ${mbps(d.down_bps)} Mbps.`}</span>`;
    }
  }
  const chip = (ic, name, sub, on, tip) => `<div class="uchip${on ? ' on' : ''}" title="${esc(tip || name)}">${ic}<div><b>${esc(name)}</b><span>${on ? '<i class="ud" aria-hidden="true"></i>' : ''}${esc(sub)}</span></div></div>`;
  const subFor = (r, c) => r && r.dn >= 10e3 ? `${mbps(r.dn)} Mbps · ${c} open` : r && r.up >= 10e3 ? `↑ ${mbps(r.up)} Mbps · ${c} open` : `${c} open now`;
  const tipFor = (name, r, c) => r && r.tot >= 10e3 ? `${name}: ↓ ${mbps(r.dn)} ↑ ${mbps(r.up)} Mbps, ${conn(c)} open` : `${name}: ${conn(c)} open right now`;
  const byRate = (a, b) => (b.r ? b.r.tot : 0) - (a.r ? a.r.tot : 0) || b.c - a.c;
  const appItems = all.filter(a => a[1] > 0).map(([n, c]) => ({ k: 'app', n, c, r: rateOf.get('app:' + n) })).sort(byRate).slice(0, 9);
  const siteItems = (u.sites || []).filter(s => !PM.USING_PLUMBING.test(s[0])).map(([s, c]) => ({ k: 'site', n: s, c, r: rateOf.get('site:' + s) })).sort(byRate).slice(0, 4);
  const items = rateOf.size
    ? [...appItems, ...siteItems].sort((a, b) => (b.r ? b.r.tot : 0) - (a.r ? a.r.tot : 0) || (a.k === b.k ? b.c - a.c : a.k === 'app' ? -1 : 1))
    : [...appItems, ...siteItems];
  const chips = [
    ...items.map(({ k, n, c, r }) => chip(k === 'app' ? appTile(n, 14, 'md') : domTile(n, 14, 'md'), n, subFor(r, c), true, tipFor(n, r, c))),
    u.p2p ? chip(`<span class="atile md soft">${svgI('p2p', 16)}</span>`, 'Peer-to-peer', `${plural(u.p2p[1], 'peer')}, port ${u.p2p[0]}`, true, 'Many connections to plain IP addresses from one port. Usually torrents or game peer traffic.') : '',
    u.ips && !u.p2p ? chip(`<span class="atile md soft">${svgI('link', 16)}</span>`, 'Other connections', `${u.ips} unnamed`, false, 'Connections to IP addresses the router has no DNS name for yet.') : ''
  ].filter(Boolean).join('');
  return `<div class="card unow">
      <div class="lk-sec-hd" style="padding:14px 16px 8px;margin-bottom:8px;"><span class="lk-sec-ico"><svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2"><polyline points="22 12 18 12 15 21 9 3 6 12 2 12"/></svg></span><b>Using Now</b><span class="grow"></span><span class="dim small">${d.down_bps == null ? 'no speed reading' : `${ADN}${mbps(d.down_bps)} Mbps ${AUP}${mbpsOr(d.up_bps)} Mbps`}</span></div>
      ${likely ? `<div class="ulikely">${likely}</div>` : ''}
      ${chips ? `<div class="ugrid">${chips}</div>` : `<p class="dim small upad">${D.has('dns') ? 'Nothing active right now.' : esc(D.why('dns'))}</p>`}
      ${looked.length ? `<p class="dim small upad ulook">Looked up, no connection: ${looked.map(([n, , ts, bg]) => `<span class="inl" title="${esc(n)}: ${bg ? 'background check-in' : 'looked up'} ${ago(ts)}">${appLogo(n, 13)}${esc(n)}${bg ? ' (background)' : ''}</span>`).join(', ')}</p>` : ''}
      ${fb ? '' : `<p class="dim small upad unote" tabindex="0" data-tip="${esc(D.why('flow_bytes'))}">Open connections only; per-app speed isn't measured.</p>`}
    </div>`;
}
function mdLine(md) {
  if (!md) return '';
  const ss = md.services, svc = ss.filter(k => !(k === 'raop' && ss.includes('airplay'))).map(k => SVC[k]).filter(Boolean), model = [md.maker, md.model].filter(Boolean).join(' ');
  const parts = [svc.length ? `Offers ${svc.length > 1 ? svc.slice(0, -1).join(', ') + ' and ' + svc.at(-1) : svc[0]}.` : '', model ? `Model ${model}.` : ''].filter(Boolean);
  return parts.length ? `<p class="dim small mdl" title="What the device announces about itself on the network (mDNS)">${esc(parts.join(' '))}</p>` : '';
}
// Which of the box's networks a device is on (guest, a VLAN's name), said only when it is not
// the main one (the first segment), and not for a device that is not connected here.
const netOf = d => D.segments.length > 1 && d.segment && d.segment !== D.segments[0].id && !d.offline && !away(d) ? ` · ${esc(netLabel(d.segment))} network` : '';
// ... and in the Devices list, while the network filter shows
const netL = d => netsOn() && netOf(d) ? `<span class="netl">${esc(netLabel(d.segment))}</span>` : '';
/* ---------- VPN on a device (the page itself is vpn.js): the list's VPN label, the title tag, the path's hop and the
   control above the device's actions. model.js vpnDev has the words; op=vpn_device the change. ---------- */
const vpnOk = () => !D.ap && D.has('vpn') && !!D.vpn;
const vpnDv = d => vpnOk() ? PM.vpnDev(d, D.vpn.conns) : null;
const vpnL = d => { const dv = vpnDv(d); return dv && dv.state !== 'off' ? '<span class="netl vpnl">VPN</span>' : ''; };   // (3 letters: never cut; the name gives way)
const vpnBlk = d => (vpnDv(d) || {}).state === 'blocked';
const VPN_SHIELD = '<path d="M12 3 5 5.8v5.4c0 4.4 2.9 8.2 7 9.8 4.1-1.6 7-5.4 7-9.8V5.8L12 3Z"/>';
// what "Same as <connection>" means, under each choice's label (the option itself stays short enough for a phone)
const VPN_DOWN = { block: 'no internet until it is back', direct: 'the normal connection until it is back' };
const VPN_NOT = { needs_firewall: 'needs a firewall change first', missing: 'needs WireGuard reinstalled first' };
// a connection that can't take a device yet says why (the VPN page has the fix)
const vpnWhyNot = c => VPN_NOT[c.state] ? `${c.name} ${VPN_NOT[c.state]}. Open the VPN page to finish it.` : '';
function vpnCtl(d) {
  if (!vpnOk() || away(d)) return `<div class="vpnc" role="group" aria-labelledby="vpnH"><div class="lk-vpn-hdr"><div><b id="vpnH">VPN</b><div id="vpnS" class="dim small">${esc(away(d) ? 'Remote device' : 'Unavailable')}</div></div></div></div>`;
  const cs = D.vpn.conns, dv = vpnDv(d), c = dv && dv.conn;
  if (!cs.length) return `<div class="vpnc" role="group" aria-labelledby="vpnH"><div class="lk-vpn-hdr"><div><b id="vpnH">VPN</b><div id="vpnS" class="dim small">No tunnel configured</div></div></div><p class="vpnq">To route through a VPN, <button class="linkbtn blue" data-go="vpn">add a VPN tunnel</button>.</p></div>`;
  const one = cs.length === 1, c1 = cs[0], dis = one && !c && VPN_NOT[c1.state];
  const sub = c ? c.name : dis ? vpnWhyNot(c1) : 'VPN Connection';
  const ctl = one
    ? `<label class="sw" style="flex-shrink:0;margin:0;"><input type="checkbox" role="switch" data-vpn="via" value="${esc(c1.id)}" aria-labelledby="vpnH" aria-describedby="vpnS"${c ? ' checked' : ''}${dis ? ' disabled' : ''}><i aria-hidden="true"></i></label>`
    : `<select class="vsel lk-vpn-topsel" data-vpn="via" aria-labelledby="vpnH" aria-describedby="vpnS"><option value="">Off</option>${cs.map(x => `<option value="${esc(x.id)}"${c && c.id === x.id ? ' selected' : ''}${VPN_NOT[x.state] && !(c && c.id === x.id) ? ' disabled' : ''}>${esc(x.name)}${VPN_NOT[x.state] && !(c && c.id === x.id) ? ` (${VPN_NOT[x.state].replace(' first', '')})` : ''}</option>`).join('')}</select>`;
  let h = `<div class="lk-vpn-hdr"><div><b id="vpnH">VPN</b><div id="vpnS" class="dim small">${esc(sub)}</div></div>${ctl}</div>`;
  if (c) {
    const v = d.vpn, opt = (val, t, on) => `<option value="${val}"${on ? ' selected' : ''}>${esc(t)}</option>`;
    h += `<div class="lk-vpn-2col">
      <div class="lk-vpn-opt"><label for="dvVpnDown">If VPN stops</label><select class="vsel" id="dvVpnDown" data-vpn="down">${opt('inherit', `Same as ${c.name}`, !v.down)}${opt('block', 'No internet', v.down === 'block')}${opt('direct', 'Normal internet', v.down === 'direct')}</select></div>
      <div class="lk-vpn-opt"><label for="dvVpnDns">DNS lookups</label><select class="vsel" id="dvVpnDns" data-vpn="dns">${opt('inherit', `Same as ${c.name}`, v.dns == null)}${c.dns4.length ? opt('vpn', 'Via VPN', v.dns === true) : ''}${opt('router', 'Via router', v.dns === false)}</select></div>
    </div>`;
  }
  return `<div class="vpnc" role="group" aria-labelledby="vpnH">${h}</div>`;
}
// turning it on asks first (what happens if the VPN stops, a private Wi-Fi address, what is open now); off needs no OK
async function vpnSet(d, via) {
  const label = d._c.label, mac = d.mac;
  if (!via) {
    await call('x', 'vpn_device', { mac }); (D.byMac[mac] || d).vpn = null;
    return toast(`${label} uses the normal connection again`);
  }
  const c = D.vpn.conns.find(x => x.id === via); if (!c) return;
  const down = (d.vpn && d.vpn.via === via && d.vpn.down) || c.down;
  const body = [c.state === 'off' ? `${c.name} is turned off right now. Once you turn it back on, everything this device does online goes through ${c.name}.`
    : `Everything it does online goes through ${c.name}. ${down === 'direct' ? `If ${c.name} stops, it uses the normal connection until it is back.` : `If ${c.name} stops, it has no internet until it is back or you turn this off.`}`,
    isRandom(mac) ? 'It uses a private Wi-Fi address. If it changes that address, it leaves the VPN.' : '',
    PM.vpnFwdNote(d),
    !PM.vpnCuts(D.cap('vpn').flush) ? 'What it has open now may stay on the normal connection for a few minutes.' : ''].filter(Boolean).join(' ');
  if (!await ask({ title: `Send ${label} through ${c.name}?`, body, ok: 'Send through VPN' })) return false;
  const r = await call('x', 'vpn_device', { mac, via });
  (D.byMac[mac] || d).vpn = r && r.vpn ? r.vpn : { via, down: null, dns: null, state: c.state === 'up' ? 'on' : c.down === 'direct' ? 'direct' : 'blocked' };
  toast(`${label} goes through ${c.name} now`);
}
document.addEventListener('change', async e => {
  const t = e.target; if (!t.matches || !t.matches('#detail [data-vpn]')) return;
  const d = D && D.byMac[S.sel]; if (!d) return;
  const k = t.dataset.vpn, was = d.vpn;
  try {
    if (k === 'via') { if (await vpnSet(d, t.type === 'checkbox' ? (t.checked ? t.value : '') : t.value) === false) { t.blur(); return drawDetail(true); } }
    else {
      const body = { mac: d.mac, via: was.via, down: was.down || 'inherit', dns: was.dns == null ? 'inherit' : was.dns ? 'vpn' : 'router', [k]: t.value };
      const r = await call('x', 'vpn_device', body); (D.byMac[d.mac] || d).vpn = r && r.vpn ? r.vpn : { ...was, [k]: t.value === 'inherit' ? null : k === 'dns' ? t.value === 'vpn' : t.value };
      toast('Saved');
    }
  } catch (f) { failed(f, "Couldn't change it.", { vpn_not_ready: vpnWhyNot((D.vpn.conns.find(x => x.id === (k === 'via' ? t.value : was && was.via)) || {})) || undefined }); }
  t.blur(); prep(); drawList(); drawDetail(true);
  document.querySelector(`#detail [data-vpn="${k}"]`)?.focus({ preventScroll: true });
});
// the network filter leaves nothing (the other filters alone would show something): say which networks are empty, offer the rest
function netEmpty() {
  if (S.q || !netsOn() || !Object.values(S.nets).includes(false)) return '';
  const keep = S.nets; S.nets = {}; const any = visible().length; S.nets = keep;
  if (!any) return '';
  const names = lanNets().filter(s => S.nets[s.id] !== false).map(s => netLabel(s.id));
  const what = names.length === 1 ? `the ${names[0]} network` : names.length ? `the ${names.slice(0, -1).join(', ')} or ${names.at(-1)} networks` : 'any network';
  return `<li class="empty-li netsnone"><div class="dnone"><b>Nothing on ${esc(what)} right now</b><p>Devices show up here within a minute of connecting to it.</p><button class="linkbtn blue" data-netall>Show every network</button></div></li>`;
}
/* Roaming: a device's moves between this box's radios ('self') and the access points that share their devices.
   Each node keeps one colour on every device: this box, then the access points in Settings order (never the blue of
   the activity line); a node no longer listed (an access point removed) takes a colour no listed one has, else grey. */
const ROAM_PAL = [2, 4, 5, 9, 6, 8, 10, 7, 3, 1];   // (the first ones the most apart)
const roamIds = () => ['self', ...D.nodes.filter(n => !n.self && PM.apShares(n)).map(PM.nodeKey)];
const roamCols = ids => {
  const l = roamIds(), out = {}, free = ROAM_PAL.slice(l.length);
  for (const id of ids) { const i = l.indexOf(id); out[id] = i >= 0 && i < ROAM_PAL.length ? `var(--cat-${ROAM_PAL[i]})` : free.length ? `var(--cat-${free.shift()})` : 'var(--cat-o)'; }
  return out;
};
const nodeNm = (id, cap) => id === 'self' ? (cap ? 'This ' : 'this ') + BOX() : (D.nodeById[id] || {}).name || (cap ? 'Access point' : 'an access point');
const andList = l => l.length <= 2 ? l.join(' and ') : `${l.slice(0, -1).join(', ')} and ${l.at(-1)}`;
const roamSince = () => D.roaming ? D.roaming.since : new Date().setHours(0, 0, 0, 0) / 1000;
// its moves today: the router's count (the Wi-Fi page adds up the same one)
const roamToday = d => d.roams_today != null ? d.roams_today : d.roams.filter(r => r[0] >= roamSince()).length;
/* the 24-hour chart's signal: one line; for a device that moved between access points, one line a node over the time
   its 5-minute readings cover, the older readings as the one line. Scaled to the readings (-110 to -20 dBm at most) with
   a few labelled dBm lines. A gap is a time with no reading there; a lone reading is a dot */
function sigLines(d, W, H) {
  const g = d.roam_sig, hist = d.link === 'wifi' ? d.sig_hist : [], n = hist.length, at = i => D.ts - (n - 1 - i) * 900;
  const g0 = g ? g.t - (g.nodes[0].v.length - 1) * g.step : Infinity;
  const series = [], old = hist.map((v, i) => at(i) < g0 ? v : 0);
  if (old.some(Boolean)) series.push({ pts: old.map((v, i) => [W - (n - 1 - i) * (W / 95), v]), cls: 'ln-g' });
  const cols = g ? roamCols(g.nodes.map(s => s.id)) : {};
  if (g) for (const s of g.nodes) series.push({ id: s.id, col: cols[s.id], pts: s.v.map((v, j) => [W - (D.ts - (g.t - (s.v.length - 1 - j) * g.step + g.step / 2)) / (95 * 900) * W, v]) });
  for (const s of series) s.pts = s.pts.map(([x, v]) => [x, x >= 0 ? v : 0]);
  const all = series.flatMap(s => s.pts.map(p => p[1])).filter(Boolean);
  if (!all.length) return null;
  const lo = Math.max(-110, Math.min(-70, Math.floor(Math.min(...all) / 10) * 10)), hi = Math.min(-20, Math.max(lo + 30, Math.ceil(Math.max(...all) / 10) * 10));
  const y = v => H - 6 - (Math.max(lo, Math.min(hi, v)) - lo) / (hi - lo) * (H - 16);
  const lone = (p, i) => !p[i - 1]?.[1] && !p[i + 1]?.[1];
  const path = p => p.map(([x, v], i) => !v || lone(p, i) ? '' : `${p[i - 1]?.[1] ? 'L' : 'M'}${x.toFixed(1)} ${y(v).toFixed(1)}`).join(' ');
  const dots = p => p.map(([x, v], i) => v && lone(p, i) ? `M${x.toFixed(1)} ${y(v).toFixed(1)}h0.1` : '').join('');
  const st = hi - lo > 40 ? 20 : 10, grid = [];
  for (let v = Math.ceil(lo / st) * st; v <= hi; v += st) grid.push(v);
  return {
    svg: grid.map(v => `<path d="M0 ${y(v).toFixed(1)}H${W}" class="gl"/>`).join('') + series.map(s => `<path d="${path(s.pts)}" class="${s.cls || 'ln-r'}"${s.col ? ` style="stroke:${s.col}"` : ''}/>`
      + (dots(s.pts) ? `<path d="${dots(s.pts)}" class="${s.cls || 'ln-r'} dot"${s.col ? ` style="stroke:${s.col}"` : ''}/>` : '')).join(''),
    // (each label just under its line; none on the chart's floor, which the time axis sits under)
    ylab: grid.map((v, i) => y(v) > H - 18 ? '' : `<span class="sgy" style="top:${(y(v) / H * 100).toFixed(1)}%">${dbm(v)}${i === grid.length - 1 ? ' dBm' : ''}</span>`).join(''),
    legend: (series[0]?.cls ? '<span class="chipx"><i class="sw-g"></i>' + (g ? 'Earlier' : 'Signal') + '</span>' : '') + (g ? g.nodes.map(s => `<span class="chipx"><i style="background:${cols[s.id]}"></i>${esc(nodeNm(s.id, true))}</span>`).join('') : ''),
    nodes: !!g
  };
}
/* Roaming card: the one place a device's moves are listed (Connectivity logs leave those lines out while it shows) */
function roamCard(d) {
  const since = roamSince(), n = roamToday(d), today = d.roams.filter(r => r[0] >= since), runs = PM.roamRuns(d.roams).reverse();
  const been = [...new Set(today.flatMap(r => [r[1], r[2]]))].map(id => nodeNm(id));
  const sum = !n ? `No moves today. It last moved ${ago(d.roams.at(-1)[0])}.`
    : n === 1 && today.length === 1 ? `Moved once today, from ${nodeNm(today[0][1])} to ${nodeNm(today[0][2])}.`
    : `Moved ${n} times today${been.length ? ` between ${andList(been)}` : ''}.`;
  const top = D.roaming && D.roaming.top.find(e => e.mac === d.mac && e.similar && e.between.length === 2);
  const nw = t => `<span class="nw">${esc(t)}</span>`;
  const sig = (a, b) => a != null && b != null ? `${dbm(a)} → ${dbm(b)} dBm` : b != null ? `${dbm(b)} dBm` : '';
  const row = r => {
    const took = r.end - r.ts < 90 ? `${Math.round(r.end - r.ts)} s` : `${Math.round((r.end - r.ts) / 60)} min`;
    const what = r.n === 1 || (r.to !== r.from && !r.cut) ? `${esc(nodeNm(r.from, true))} → ${esc(nodeNm(r.to, true))}` : `Switched between ${esc(andList(r.nodes.map(id => nodeNm(id))))} ${r.n} times`;
    const sub = r.n === 1 ? [r.band && `${r.band} GHz`, sig(r.sig0, r.sig)] : r.cut ? [`in ${took}, still switching`] : r.to === r.from ? [`in ${took}, then stayed on ${nodeNm(r.to)}`]
      : [`after switching ${r.n} times in ${took}`, r.band && `${r.band} GHz`, sig(null, r.sig)];
    const s = sub.filter(Boolean);
    return `<li><time datetime="${new Date(r.end * 1000).toISOString()}">${r.end < since ? 'Yesterday ' : ''}${clk(r.end)}</time><div><b>${what}</b>${s.length ? `<span>${s.map(nw).join(' · ')}</span>` : ''}</div></li>`;
  };
  const all = S.roamAll === d.mac, MAXR = 6;
  return `<div class="card rmcard" id="roamCard">
      <div class="hhead"><b>Roaming</b></div>
      <p class="rmsum">${esc(sum)}</p>
      ${top ? `<p class="dim small rmhint">It hears ${esc(andList(top.between.map(id => nodeNm(id))))} about equally well, so it may keep switching between them.</p>` : ''}
      <ol class="rmt" aria-label="Moves in the last 24 hours, newest first">${runs.slice(0, all ? runs.length : MAXR).map(row).join('')}</ol>${runs.length > MAXR ? `<button class="linkbtn blue rmall" data-roamall="${esc(d.mac)}">${all ? 'Show fewer' : `Show all ${runs.length}`}</button>` : ''}
    </div>`;
}
/* ----- Enhanced Device Analytics ----- */
const devHistInflight = new Set();
const devRtBuf = new Map();

function pushRtSample(d) {
  if (!d || !d.mac) return;
  const arr = devRtBuf.get(d.mac) || [];
  const now = Math.floor(Date.now() / 1000);
  const rx = +(d.down_bps ?? d.dl_bps ?? d.rx_bps ?? 0);
  const tx = +(d.up_bps ?? d.ul_bps ?? 0);
  if (!arr.length || now - arr[arr.length - 1].ts >= 4) {
    arr.push({ ts: now, rx: Math.max(0, rx), tx: Math.max(0, tx) });
    if (arr.length > 120) arr.shift();
    devRtBuf.set(d.mac, arr);
  }
}

function getAllKnownDays() {
  const today = dkey(new Date());
  return [...new Set([...(D.days || []), today])].sort().reverse();
}

function ensureDevDays(dates) {
  const today = getAllKnownDays()[0] || dkey(new Date());
  const need = dates.filter(dt => {
    if (!dt || devHistInflight.has(dt)) return false;
    const j = DAYC[dt];
    return !j || ((j._err || dt === today) && Date.now() - j._at > 15e3);
  });
  need.forEach(dt => {
    devHistInflight.add(dt);
    call('x', 'day', null, { date: dt })
      .then(r => { r._at = Date.now(); DAYC[dt] = r; if (S.view === 'clients' && !S.md && typeof drawList === 'function') drawList(); if (S.md && typeof drawDetail === 'function') drawDetail(true); if (window.LK_INS && typeof window.LK_INS.draw === 'function') window.LK_INS.draw(); })
      .catch(f => {
        DAYC[dt] = {
          _at: Date.now(),
          _err: f.code === 'no data for that day' ? 'No data saved for this day.' : 'Could not load day data.'
        };
      })
      .finally(() => {
        devHistInflight.delete(dt);
        if ($('detail') && S.sel) {
          const ae = document.activeElement;
          if (ae && ae.id === 'devRangeSel') ae.blur();
          drawDetail(true);
        }
      });
  });
}

function resolveDevDates(range) {
  const days = getAllKnownDays();
  const today = days[0] || dkey(new Date());
  const yestStr = dkey(new Date(Date.now() - 864e5));
  const yest = days.includes(yestStr) ? yestStr : (days[1] || yestStr);
  if (range === 'today' || range === '1h' || range === 'live') return [today];
  if (range === 'yesterday') return [yest];
  if (range === '7d') {
    const cut = dkey(new Date(Date.now() - 6 * 864e5));
    const list = days.filter(dt => dt >= cut && dt <= today);
    return list.length ? list : days.slice(0, 7);
  }
  if (range === '30d' || range === 'all') {
    const cut = dkey(new Date(Date.now() - 29 * 864e5));
    const list = days.filter(dt => dt >= cut && dt <= today);
    return list.length ? list : days;
  }
  return [range];
}

function fmtAgoShort(ts) {
  if (!ts) return '—';
  const s = Math.max(1, Math.floor(Date.now() / 1000 - ts));
  if (s < 60) return s + 's ago';
  if (s < 3600) return Math.floor(s / 60) + 'm ago';
  if (s < 86400) return Math.floor(s / 3600) + 'h ago';
  return Math.floor(s / 86400) + 'd ago';
}

function fmtClock(ts) {
  if (!ts) return '—';
  const dt = new Date(ts * 1000);
  const p = n => String(n).padStart(2, '0');
  return `${p(dt.getHours())}:${p(dt.getMinutes())}:${p(dt.getSeconds())}`;
}

function renderDualChart(title, pts, iconSvg) {
  const list = Array.isArray(pts) && pts.length ? pts : [{ rx: 0, tx: 0, lbl: 'Start' }, { rx: 0, tx: 0, lbl: 'Now' }];
  const W = 1000, H = 110;
  const rawMax = Math.max(1000, ...list.map(p => Math.max(p.rx || 0, p.tx || 0)));
  const maxBps = rawMax * 1.15;
  const fmtRate = bps => bps >= 1e6 ? (bps / 1e6).toFixed(bps >= 10e6 ? 0 : 1) + ' Mbps' : bps >= 1e3 ? Math.round(bps / 1e3) + ' Kbps' : '0 bps';
  const xAt = i => list.length > 1 ? (i / (list.length - 1)) * W : W / 2;
  const yAt = v => H - 6 - (Math.min(maxBps, Math.max(0, v || 0)) / maxBps) * (H - 14);

  const rxCoords = list.map((p, i) => [xAt(i), yAt(p.rx)]);
  const txCoords = list.map((p, i) => [xAt(i), yAt(p.tx)]);
  const toPath = coords => coords.map(([x, y], i) => `${i ? 'L' : 'M'}${x.toFixed(1)} ${y.toFixed(1)}`).join(' ');
  const rxLine = toPath(rxCoords);
  const txLine = toPath(txCoords);
  const rxArea = rxCoords.length > 1 ? `${rxLine} L${rxCoords[rxCoords.length - 1][0].toFixed(1)} ${H - 6} L${rxCoords[0][0].toFixed(1)} ${H - 6} Z` : '';

  const firstLbl = list[0]?.lbl || '';
  const midLbl = list[Math.floor(list.length / 2)]?.lbl || '';
  const lastLbl = list[list.length - 1]?.lbl || '';

  return `<div class="card pad" style="display:flex;flex-direction:column;justify-content:space-between;">` +
    `<div class="lk-sec-hd"><span class="lk-sec-ico">${iconSvg || '<svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2"><polyline points="22 12 18 12 15 21 9 3 6 12 2 12"/></svg>'}</span><b>${esc(title)}</b><span class="grow"></span>` +
      `<span class="small" style="display:inline-flex;align-items:center;gap:10px;">` +
        `<span style="display:inline-flex;align-items:center;gap:4px;"><i style="width:8px;height:8px;border-radius:50%;background:#16a34a;display:inline-block;"></i>Download</span>` +
        `<span style="display:inline-flex;align-items:center;gap:4px;"><i style="width:8px;height:8px;border-radius:50%;background:#2563eb;display:inline-block;"></i>Upload</span>` +
      `</span></div>` +
    `<div style="position:relative;height:120px;margin:4px 0;overflow:hidden;">` +
      `<div style="position:absolute;inset:0;display:flex;flex-direction:column;justify-content:space-between;pointer-events:none;font-size:11px;opacity:.68;">` +
        `<div style="border-bottom:1px solid rgba(128,128,128,.16);padding-bottom:2px;">${fmtRate(maxBps)}</div>` +
        `<div style="border-bottom:1px solid rgba(128,128,128,.16);padding-bottom:2px;">${fmtRate(maxBps / 2)}</div>` +
        `<div style="border-bottom:1px solid rgba(128,128,128,.16);padding-bottom:2px;">0 bps</div>` +
      `</div>` +
      `<svg viewBox="0 0 ${W} ${H}" preserveAspectRatio="none" style="position:absolute;inset:0;width:100%;height:100%;display:block;overflow:hidden;" role="img" aria-label="${esc(title)}">` +
        `${rxArea ? `<path d="${rxArea}" fill="rgba(22,163,74,.12)"/>` : ''}` +
        `${rxLine ? `<path d="${rxLine}" fill="none" stroke="#16a34a" stroke-width="2.2" vector-effect="non-scaling-stroke" stroke-linejoin="round"/>` : ''}` +
        `${txLine ? `<path d="${txLine}" fill="none" stroke="#2563eb" stroke-width="2" vector-effect="non-scaling-stroke" stroke-linejoin="round"/>` : ''}` +
      `</svg>` +
    `</div>` +
    `<div class="dim small" style="display:flex;justify-content:space-between;margin-top:4px;"><span>${esc(firstLbl)}</span><span>${esc(midLbl)}</span><span>${esc(lastLbl)}</span></div>` +
  `</div>`;
}

function buildDevAnalytics(d, range) {
  pushRtSample(d);
  const allDays = getAllKnownDays();
  const dates = resolveDevDates(range);
  ensureDevDays([...new Set([...dates, ...allDays])]);
  const today = allDays[0] || dkey(new Date());
  const loading = dates.some(dt => devHistInflight.has(dt) && !DAYC[dt]);
  const apps = new Map(), doms = new Map(), dsts = new Map();
  const flows = [], hrRx = Array(24).fill(0), hrTx = Array(24).fill(0);
  let totRx = 0, totTx = 0, totB = 0, allTimeBytes = 0, matchedDays = 0;

  for (const dt of allDays) {
    const j = DAYC[dt];
    const x = j && !j._err && j.dev && !Array.isArray(j.dev) ? j.dev[d.mac] : null;
    if (!x) continue;
    allTimeBytes += Math.max(+(x.b || 0), (+(x.rx || 0)) + (+(x.tx || 0)));
  }

  for (const dt of dates) {
    const j = DAYC[dt];
    const x = j && !j._err && j.dev && !Array.isArray(j.dev) ? j.dev[d.mac] : null;
    if (!x) continue;
    matchedDays++;
    const dayB = +(x.b || 0);
    const dayRx = +(x.rx || 0);
    const dayTx = +(x.tx || 0);
    totB += Math.max(dayB, dayRx + dayTx);
    totRx += dayRx;
    totTx += dayTx;

    if (x.hr && !Array.isArray(x.hr) && (dates.length === 1 || dt === today)) {
      for (const [hk, hv] of Object.entries(x.hr)) {
        const idx = +hk;
        if (idx >= 0 && idx < 24 && Array.isArray(hv)) {
          hrRx[idx] += +hv[0] || 0;
          hrTx[idx] += +hv[1] || 0;
        }
      }
    }

    const dayTs = (() => {
      const [yy, mm, dd] = String(dt).split('-').map(Number);
      return (yy && mm && dd) ? Math.min(Math.floor(new Date(yy, mm - 1, dd, 23, 59, 0).getTime() / 1000), (D && D.ts) ? D.ts : Math.floor(Date.now() / 1000)) : 0;
    })();
    const multiDay = dates.length > 1;
    if (x.ab2 && !Array.isArray(x.ab2)) {
      for (const [k, v] of Object.entries(x.ab2)) {
        if (!Array.isArray(v)) continue;
        const mk = multiDay ? `${k}::${dt}` : k;
        const c = apps.get(mk) || { name: k, rx: 0, tx: 0, fl: 0, ts: dayTs };
        c.rx += +v[0] || 0; c.tx += +v[1] || 0;
        c.fl += +v[2] || 0; const vTs = +v[3] > 946684800 ? +v[3] : 0; c.ts = (vTs && dkey(new Date(vTs * 1000)) === dt) ? Math.max(c.ts, vTs) : (c.ts || dayTs);
        apps.set(mk, c);
      }
    }
    const legacyApps = (x.app && !Array.isArray(x.app)) ? x.app
      : (x.ab && !Array.isArray(x.ab)) ? x.ab : null;
    if (legacyApps) {
      for (const [k, v] of Object.entries(legacyApps)) {
        if (k === '(other)') continue;
        const mk = multiDay ? `${k}::${dt}` : k;
        const c = apps.get(mk) || { name: k, rx: 0, tx: 0, fl: 0, ts: dayTs };
        if (c.fl === 0) c.fl += +v || 0;
        apps.set(mk, c);
      }
    }

    if (x.dom2 && !Array.isArray(x.dom2)) {
      for (const [k, v] of Object.entries(x.dom2)) {
        if (!Array.isArray(v) || FAV_IGNORE_RE.test(k)) continue;
        const mk = multiDay ? `${k}::${dt}` : k;
        const c = doms.get(mk) || { dom: k, rx: 0, tx: 0, fl: 0, ts: dayTs };
        c.rx += +v[0] || 0; c.tx += +v[1] || 0;
        c.fl += +v[2] || 0; const vTs = +v[3] > 946684800 ? +v[3] : 0; c.ts = (vTs && dkey(new Date(vTs * 1000)) === dt) ? Math.max(c.ts, vTs) : (c.ts || dayTs);
        doms.set(mk, c);
      }
    }
    if (x.dom && !Array.isArray(x.dom)) {
      for (const [k, v] of Object.entries(x.dom)) {
        if (k === '(other)' || FAV_IGNORE_RE.test(k)) continue;
        const mk = multiDay ? `${k}::${dt}` : k;
        const c = doms.get(mk) || { dom: k, rx: 0, tx: 0, fl: 0, ts: dayTs };
        if (c.fl === 0) c.fl += +v || 0;
        doms.set(mk, c);
      }
    }

    if (x.dst2 && !Array.isArray(x.dst2)) {
      for (const [k, v] of Object.entries(x.dst2)) {
        if (!Array.isArray(v)) continue;
        const [host, ip] = k.split('|');
        if (FAV_IGNORE_RE.test(host || k)) continue;
        const mk = multiDay ? `${k}::${dt}` : k;
        const c = dsts.get(mk) || {
          host: host || k, ip: ip || '', rx: 0, tx: 0, fl: 0, ts: dayTs
        };
        c.rx += +v[0] || 0; c.tx += +v[1] || 0;
        c.fl += +v[2] || 0; const vTs = +v[3] > 946684800 ? +v[3] : 0; c.ts = (vTs && dkey(new Date(vTs * 1000)) === dt) ? Math.max(c.ts, vTs) : (c.ts || dayTs);
        dsts.set(mk, c);
      }
    }
    if (Array.isArray(x.flw)) {
      for (const f of x.flw) {
        if (Array.isArray(f) && !FAV_IGNORE_RE.test(f[2] || '')) {
          flows.push({
            ts: (+f[0] > 946684800 && dkey(new Date((+f[0]) * 1000)) === dt) ? +f[0] : dayTs, app: f[1] || '', host: f[2] || '',
            ip: f[3] || '', pr: f[4] || '', pt: f[5] || '',
            rx: +f[6] || 0, tx: +f[7] || 0
          });
        }
      }
    }
  }

  if (dates.includes(today)) {
    for (const [n, cnt] of (d.apps || [])) {
      const mk = dates.length > 1 ? `${n}::${today}` : n; const c = apps.get(mk) || { name: n, rx: 0, tx: 0, fl: 0, ts: D.ts || 0 };
      if (c.fl === 0) c.fl = +cnt || 0;
      c.ts = Math.max(c.ts, D.ts || 0);
      apps.set(mk, c);
    }
    for (const [dm, cnt] of (d.domains || [])) {
      if (FAV_IGNORE_RE.test(dm || '')) continue;
      const mk = dates.length > 1 ? `${dm}::${today}` : dm; const c = doms.get(mk) || { dom: dm, rx: 0, tx: 0, fl: 0, ts: D.ts || 0 };
      if (c.fl === 0) c.fl = +cnt || 0;
      c.ts = Math.max(c.ts, D.ts || 0);
      doms.set(mk, c);
    }
    for (const f of (d.flows || [])) {
      if (FAV_IGNORE_RE.test(f[0] || '')) continue;
      const ck = dates.length > 1 ? `${f[0]}|::${today}` : `${f[0]}|`;
      const c = dsts.get(ck) || {
        host: f[0], ip: '', rx: 0, tx: 0, fl: 1, ts: D.ts || 0
      };
      if ((+f[3] || 0) > c.rx + c.tx) c.rx = +f[3] || 0;
      c.ts = Math.max(c.ts, D.ts || 0);
      dsts.set(ck, c);
    }
  }

  const totalBytes = Math.max(totB, totRx + totTx);
  const byTot = (a, b) => ((b.rx + b.tx) - (a.rx + a.tx)) || (b.fl - a.fl);
  return {
    range, dates, loading, matchedDays,
    totalBytes, allTimeBytes: Math.max(allTimeBytes, totalBytes),
    totRx, totTx, hrRx, hrTx,
    appList: [...apps.values()].sort(byTot),
    domList: [...doms.values()].sort(byTot),
    dstList: [...dsts.values()].sort(byTot),
    flows: flows.sort((a, b) => b.ts - a.ts)
  };
}

function renderDevTopBar(d, range, tab) {
  const days = getAllKnownDays();
  const rOpts = [
    ['live', 'Live'], ['1h', 'Last 1 hour'], ['all', 'All (30 days)'],
    ['today', 'Today'],
    ['yesterday', 'Yesterday'],
    ['7d', 'Last 7 days'],
    ...days.map(dt => [dt, `${dayName(dt)} (${dt})`])
  ].map(([k, l]) => `<option value="${esc(k)}"${range === k ? ' selected' : ''}>${esc(l)}</option>`).join('');

  const tabs = [
    ['overview', 'Overview'],
    ['live_activity', 'Live Activity'],
    ['apps', 'Applications'],
    ['doms', 'Domains'],
    ['dests', 'Destinations'],
    ['flows', 'Flows'],
    ['logs', 'Connectivity Logs']
  ];
  const btns = tabs.map(([k, l]) => {
    const on = tab === k ? 'background:var(--blue,#2563eb);color:#fff;border-color:transparent;' : '';
    return `<button type="button" class="btn" data-devtab="${k}" style="padding:5px 11px;font-size:12px;${on}">${l}</button>`;
  }).join('');

  return `<div class="card pad lk-dev-tabs" style="display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:10px;">` +
    `<div style="display:flex;flex-wrap:wrap;gap:5px;">${btns}</div>` +
    `<select id="devRangeSel" style="${tab === 'overview' ? 'display:none;' : ''}padding:5px 8px;border-radius:8px;font-size:12px;border:1px solid var(--line,rgba(128,128,128,.25));background:var(--card,transparent);color:inherit;">${rOpts}</select>` +
  `</div>`;
}

function renderDevOverview(d, a, liveHtml, actHtml, pathHtml, statsHtml) {
  const rxB = +(d.down_bps ?? d.dl_bps ?? d.rx_bps ?? 0);
  const txB = +(d.up_bps ?? d.ul_bps ?? 0);
  const rtRaw = (devRtBuf.get(d.mac) || []).map(p => ({
    rx: p.rx, tx: p.tx, lbl: fmtClock(p.ts).slice(0, 5)
  }));
  const rtPts = rtRaw.length >= 2 ? rtRaw
    : [{ rx: 0, tx: 0, lbl: 'Live' }, { rx: rxB, tx: txB, lbl: 'Now' }];
  const hrPts = a.hrRx.map((v, i) => ({
    rx: (v * 8) / 3600,
    tx: ((a.hrTx[i] || 0) * 8) / 3600,
    lbl: String(i).padStart(2, '0') + ':00'
  }));
  const hasHr = hrPts.some(p => p.rx > 0 || p.tx > 0);

  const apps = (a.appList && a.appList.length)
    ? a.appList.slice(0, 5).map(x => ({
        name: x.name,
        val: (x.rx || 0) + (x.tx || 0),
        lbl: ((x.rx || 0) + (x.tx || 0)) > 0 ? bytes((x.rx || 0) + (x.tx || 0)) : `${x.fl} hits`
      }))
    : (d.apps || []).slice(0, 5).map(([name, c]) => ({ name, val: c, lbl: `${c} hits` }));
  const maxApp = Math.max(1, ...apps.map(x => x.val));
  const topAppsCard = `<div class="card pad" style="display:flex;flex-direction:column;justify-content:space-between;">` +
    `<div><div class="lk-sec-hd"><span class="lk-sec-ico"><svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2"><rect x="3" y="3" width="7" height="7" rx="1"/><rect x="14" y="3" width="7" height="7" rx="1"/><rect x="3" y="14" width="7" height="7" rx="1"/><rect x="14" y="14" width="7" height="7" rx="1"/></svg></span><b>Top Applications</b><span class="grow"></span><span class="dim small">Total Data Used: <b>${bytes(a.allTimeBytes)}</b></span></div>` +
    (apps.length ? apps.map(x => {
      const pct = Math.max(6, Math.round((x.val / maxApp) * 100));
      return `<div style="display:grid;grid-template-columns:minmax(105px,38%) 1fr auto;align-items:center;gap:10px;min-height:36px;margin:4px 0;">` +
        `<span class="inl" style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap;" title="${esc(x.name)}">${appTile(x.name, 12, 'mini')}<b>${esc(x.name)}</b></span>` +
        `<div style="height:8px;border-radius:99px;background:rgba(128,128,128,.2);overflow:hidden;"><div style="width:${pct}%;height:100%;background:#22c55e;border-radius:99px;"></div></div>` +
        `<span class="dim small nowrap" style="min-width:64px;text-align:right;">${esc(x.lbl)}</span></div>`;
    }).join('') : '<p class="dim small">No application traffic recorded yet.</p>') +
    `</div></div>`;

  const rtCard = renderDualChart('Realtime Traffic', rtPts, '<svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2"><polyline points="22 12 18 12 15 21 9 3 6 12 2 12"/></svg>');
  const hrCard = hasHr
    ? renderDualChart('Traffic History', hrPts, '<svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2"><path d="M18 20V10M12 20V4M6 20v-6"/></svg>')
    : '<div class="card pad" style="display:flex;flex-direction:column;justify-content:space-between;"><div class="lk-sec-hd"><span class="lk-sec-ico"><svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2"><path d="M18 20V10M12 20V4M6 20v-6"/></svg></span><b>Traffic History</b></div><p class="dim small" style="margin:auto 0">Hourly breakdown fills in as traffic is recorded.</p></div>';
  const graphs2x2 = `<div class="lk-ov-2x2">${rtCard}${hrCard}${actHtml || ''}${statsHtml || ''}</div>`;
  const appsRow = `<div class="lk-ov-row">${liveHtml || '<div class="card pad"><div class="lk-sec-hd"><span class="lk-sec-ico"><svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2"><polyline points="22 12 18 12 15 21 9 3 6 12 2 12"/></svg></span><b>Using Now</b></div><p class="dim small">No active connections.</p></div>'}${topAppsCard}</div>`;

  return graphs2x2 + appsRow;
}

function renderDevView(d, a, tab, liveHtml, actHtml, pathHtml, statsHtml) {
  if (tab === 'overview') return renderDevOverview(d, a, liveHtml, actHtml, pathHtml, statsHtml);

  S.devSort = S.devSort || {};
  S.devPaused = S.devPaused || {};
  S.devSnap = S.devSnap || {};
  const isPaused = !!S.devPaused[tab];
  const sortState = S.devSort[tab] || { col: 'ts', dir: 'desc' };
  const snapKey = `${d.mac}::${tab}::${a.range}::${sortState.col}::${sortState.dir}`;
  const canReset = isPaused || sortState.col !== 'ts' || sortState.dir !== 'desc';
  const pauseBtnHtml = `<button type="button" class="btn" data-pausetab="${tab}" style="padding:4px 10px;font-size:12px;margin-right:6px;${isPaused ? 'background:rgba(234,179,8,.16);border-color:rgba(234,179,8,.5);color:#b45309;font-weight:600;' : ''}">${isPaused ? '▶ Resume Live' : '❚❚ Pause Live'}</button>` +
    `<button type="button" class="btn" data-resetsort="${tab}" ${canReset ? '' : 'disabled'} style="padding:4px 10px;font-size:12px;margin-right:6px;${canReset ? 'border-color:rgba(37,99,235,.45);color:var(--blue,#2563eb);font-weight:600;' : 'opacity:.5;'}">↺ Reset Sort</button>`;

  // Resolve timestamp accurately for the selected range instead of always defaulting to today
  const rangeLastDate = Array.isArray(a.dates) && a.dates.length ? a.dates[a.dates.length - 1] : null;
  const rangeFallbackTs = (() => {
    if (rangeLastDate && /^\d{4}-\d{2}-\d{2}$/.test(rangeLastDate)) {
      const [yy, mm, dd] = rangeLastDate.split('-').map(Number);
      const dt = new Date(yy, mm - 1, dd, 23, 59, 0);
      if (!Number.isNaN(dt.getTime())) return Math.floor(dt.getTime() / 1000);
    }
    return d.last_seen || D.ts || Math.floor(Date.now() / 1000);
  })();

  const nowSec = (D && D.ts) ? D.ts : Math.floor(Date.now() / 1000);
  const in1h = rawTs => {
    if (a.range !== '1h') return true;
    const ts = !rawTs ? 0 : (rawTs > 1e12 ? Math.floor(rawTs / 1000) : rawTs);
    return ts > 0 && ts >= (nowSec - 3600) && ts <= nowSec;
  };
  const maxNowTs = (D && D.ts) ? D.ts : Math.floor(Date.now() / 1000);
  const clampPast = ts => (ts > maxNowTs ? maxNowTs : ts);
  const resolveTs = rawTs => {
    if (!rawTs) return clampPast(rangeFallbackTs);
    const sec = rawTs > 1e12 ? Math.floor(rawTs / 1000) : rawTs;
    // If user selected a specific past day/range (not 'all' or 'today') and rawTs is today's scrape timestamp, anchor to the selected date
    if (rangeLastDate && a.range !== 'all' && a.range !== 'today' && a.range !== '1h' && a.range !== 'live') {
      const itemDay = dkey(new Date(sec * 1000));
      if (!a.dates.includes(itemDay)) return clampPast(rangeFallbackTs);
    }
    return clampPast(sec);
  };

  const fmtD = rawTs => {
    const dt = new Date(resolveTs(rawTs) * 1000);
    return Number.isNaN(dt.getTime()) ? '—' : dt.toLocaleDateString(undefined, { month: 'short', day: '2-digit', year: 'numeric' });
  };
  const fmtT = rawTs => {
    const dt = new Date(resolveTs(rawTs) * 1000);
    return Number.isNaN(dt.getTime()) ? '—' : dt.toLocaleTimeString(undefined, { hour: '2-digit', minute: '2-digit', second: '2-digit' });
  };

  const sortList = (list, getters) => {
    const getter = getters[sortState.col];
    if (!getter) return list;
    const mul = sortState.dir === 'asc' ? 1 : -1;
    return list.slice().sort((x, y) => {
      const va = getter(x), vb = getter(y);
      if (typeof va === 'string' || typeof vb === 'string') {
        return String(va || '').localeCompare(String(vb || ''), undefined, { numeric: true, sensitivity: 'base' }) * mul;
      }
      return ((Number(va) || 0) - (Number(vb) || 0)) * mul;
    });
  };

  const thSort = (colKey, label, alignRight) => {
    const active = sortState.col === colKey;
    const arrow = active ? (sortState.dir === 'asc' ? ' ▲' : ' ▼') : ' ⇅';
    return `<th class="${alignRight ? 'r ' : ''}nowrap" data-sorttab="${tab}" data-sortcol="${colKey}" style="cursor:pointer;user-select:none;" title="Sort ascending / descending">${label}<span class="dim" style="font-size:10px;">${arrow}</span></th>`;
  };

  const rLabel = a.range === 'live' ? 'Live' : a.range === '1h' ? 'Last 1 hour' : a.range === 'all' ? 'All 30d' : a.range === '7d' ? '7 days' : a.range === 'today' ? 'Today' : a.range === 'yesterday' ? 'Yesterday' : a.range;
  const emptyMsg = a.loading ? 'Loading data for selected date…' : 'No records saved for this date range.';
  const u = d.using || {}, liveFlows = (Array.isArray(d.flows) ? d.flows : []).filter(f => !FAV_IGNORE_RE.test(f[0] || ''));

  const liveAppCounts = new Map();
  if (Array.isArray(u.apps)) u.apps.forEach(([n, c]) => { if (c > 0) liveAppCounts.set(n, c); });
  const liveDestCounts = new Map();
  liveFlows.forEach(f => {
    const h = f[0];
    if (h) liveDestCounts.set(h, (liveDestCounts.get(h) || 0) + 1);
  });

  const renderTopLiveRow = (topTitle, topTotal, topItems, liveTitle, liveRight, livePills) => {
    const topSlice = topItems.slice(0, 5);
    const liveSlice = livePills.slice(0, 6);
    const maxV = Math.max(1, ...topSlice.map(x => x.val));
    const topBars = topSlice.length ? topSlice.map(x => {
      const pct = Math.max(6, Math.round((x.val / maxV) * 100));
      return `<div style="display:grid;grid-template-columns:minmax(130px,44%) 1fr auto;align-items:center;gap:10px;min-height:42px;margin:4px 0;">` +
        `<span class="inl" style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap;" title="${esc(x.name)}">${x.icon || ''}<b>${esc(x.name)}</b></span>` +
        `<div style="height:8px;border-radius:99px;background:rgba(128,128,128,.2);overflow:hidden;"><div style="width:${pct}%;height:100%;background:#22c55e;border-radius:99px;"></div></div>` +
        `<span class="dim small nowrap" style="min-width:64px;text-align:right;">${esc(x.lbl)}</span></div>`;
    }).join('') : '<p class="dim small">No recorded usage in this range.</p>';

    const pillsHtml = liveSlice.length ? `<div style="display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:10px;">` + liveSlice.map(p =>
      `<div class="uchip on" style="padding:8px 10px;min-height:66px;min-width:0;display:flex;align-items:center;gap:8px;border:1px solid var(--line,rgba(128,128,128,.16));border-radius:10px;" title="${esc(p.name)} — ${esc(p.sub)}">` +
        `<span style="flex-shrink:0;">${p.icon || ''}</span>` +
        `<div style="min-width:0;flex:1;"><b style="display:block;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;">${esc(p.name)}</b>` +
        `<span style="display:block;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;"><i class="ud" aria-hidden="true"></i>${esc(p.sub)}</span></div>` +
      `</div>`
    ).join('') + `</div>` : '<p class="dim small">Nothing active right now.</p>';

    return `<div class="lk-ov-row">` +
        `<div class="card pad" style="display:flex;flex-direction:column;justify-content:space-between;"><div><div class="lk-sec-hd"><span class="lk-sec-ico"><svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2"><path d="M18 20V10M12 20V4M6 20v-6"/></svg></span><b>${esc(topTitle)}</b><span class="grow"></span><span class="dim small">${esc(topTotal)}</span></div>${topBars}</div></div>` +
        `<div class="card pad" style="display:flex;flex-direction:column;justify-content:space-between;"><div><div class="lk-sec-hd"><span class="lk-sec-ico"><svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2"><polyline points="22 12 18 12 15 21 9 3 6 12 2 12"/></svg></span><b>${esc(liveTitle)}</b><span class="grow"></span><span class="dim small">${liveRight}</span></div>${pillsHtml}</div></div>` +
      `</div>`;
  };

  const rateHdr = d.down_bps == null ? '—' : `↓ ${mbps(d.down_bps)}M ↑ ${mbpsOr(d.up_bps)}M`;
  const filterScript = `oninput="const q=this.value.toLowerCase();this.closest('.card').querySelectorAll('tbody tr').forEach(r=>r.style.display=r.textContent.toLowerCase().includes(q)?'':'none')"`;

  if (tab === 'apps') {
    const totAll = a.appList.reduce((s, x) => s + (x.rx || 0) + (x.tx || 0), 0);
    const maxRow = Math.max(1, ...a.appList.map(x => ((x.rx || 0) + (x.tx || 0)) || x.fl || 1));
    const topItems = a.appList.slice(0, 5).map(x => {
      const tot = (x.rx || 0) + (x.tx || 0);
      return { name: x.name, icon: appTile(x.name, 12, 'mini'), val: tot || x.fl, lbl: tot > 0 ? bytes(tot) : `${x.fl} hits` };
    });
    const livePills = Array.from(liveAppCounts.entries()).map(([n, c]) => ({
      name: n, icon: appTile(n, 14, 'md'), sub: `${c} open now`
    }));
    const sortedApps = sortList(a.appList.filter(x => a.range === 'live' ? ((liveAppCounts.get(x.name) || 0) > 0) : in1h(x.ts)), {
      name: x => x.name,
      open: x => liveAppCounts.get(x.name) || 0,
      flows: x => x.fl || 0,
      rx: x => x.rx || 0,
      tx: x => x.tx || 0,
      tot: x => (x.rx || 0) + (x.tx || 0),
      ts: x => resolveTs(x.ts)
    });
    const viewApps = (isPaused && S.devSnap[tab]?.key === snapKey) ? S.devSnap[tab].list : sortedApps;
    if (!isPaused) S.devSnap[tab] = { key: snapKey, list: sortedApps };
    const rows = viewApps.map((x, idx) => {
      const tot = (x.rx || 0) + (x.tx || 0);
      const open = liveAppCounts.get(x.name);
      const pct = Math.max(5, Math.round(((tot || x.fl || 0) / maxRow) * 100));
      return `<tr><td class="dim nowrap">${idx + 1}</td>` +
        `<td><span class="inl">${appTile(x.name, 12, 'mini')}<b>${esc(x.name)}</b></span></td>` +
        `<td class="nowrap">${open ? `<span style="color:#16a34a;font-weight:600;">● ${open} open now</span>` : '<span class="dim">—</span>'}</td>` +
        `<td class="r nowrap">${x.fl.toLocaleString()}</td>` +
        `<td class="r nowrap">${x.rx > 0 ? bytes(x.rx) : '<span class="dim">—</span>'}</td>` +
        `<td class="r nowrap">${x.tx > 0 ? bytes(x.tx) : '<span class="dim">—</span>'}</td>` +
        `<td class="r nowrap"><b>${tot > 0 ? bytes(tot) : x.fl.toLocaleString() + ' hits'}</b></td>` +
        `<td style="min-width:90px;"><div style="height:7px;border-radius:99px;background:rgba(128,128,128,.2);overflow:hidden;"><div style="width:${pct}%;height:100%;background:#22c55e;border-radius:99px;"></div></div></td>` +
        `<td class="r dim nowrap">${fmtD(x.ts)}</td>` +
        `<td class="r dim nowrap">${fmtT(x.ts)}</td></tr>`;
    }).join('');

    return renderTopLiveRow(`Top Applications (${rLabel})`, bytes(totAll), topItems, 'Live Applications (Now)', rateHdr, livePills) +
      `<div class="card"><div class="hhead pad" style="border-bottom:1px solid var(--line,rgba(128,128,128,.15));"><b>Applications (${esc(rLabel)})</b><span class="grow"></span>${pauseBtnHtml}<input type="search" placeholder="Search apps…" ${filterScript} style="padding:4px 8px;border-radius:6px;border:1px solid var(--line,rgba(128,128,128,.25));background:transparent;color:inherit;font-size:12px;"><span class="dim small" style="margin-left:8px;">Total: ${bytes(totAll)}</span></div>` +
      `<div class="tblwrap"><table><thead><tr><th class="nowrap">SR NO.</th>${thSort('name', 'APPLICATION')}${thSort('open', 'ACTIVE / OPEN')}${thSort('flows', 'FLOWS', true)}${thSort('rx', 'DOWNLOAD', true)}${thSort('tx', 'UPLOAD', true)}${thSort('tot', 'TOTAL', true)}<th>SHARE</th>${thSort('ts', 'DATE', true)}${thSort('ts', 'TIME', true)}</tr></thead><tbody>${rows || `<tr><td colspan="10" class="dim">${emptyMsg}</td></tr>`}</tbody></table></div></div>`;
  }

  if (tab === 'doms') {
    const toRootDom = h => {
      const clean = String(h || '').toLowerCase().replace(/\.$/, '');
      if (!clean || /^\d+\.\d+\.\d+\.\d+$/.test(clean) || clean.includes(':')) return clean;
      const parts = clean.split('.');
      if (parts.length <= 2) return clean;
      const sld2 = new Set(['co.in', 'org.in', 'net.in', 'gov.in', 'ac.in', 'co.uk', 'org.uk', 'com.au', 'co.jp']);
      const tail2 = parts.slice(-2).join('.');
      return sld2.has(tail2) && parts.length >= 3 ? parts.slice(-3).join('.') : tail2;
    };
    const dnsLookupMap = new Map();
    if (Array.isArray(d.domains)) {
      d.domains.forEach(([host, cnt]) => {
        const root = toRootDom(host);
        if (root) dnsLookupMap.set(root, (dnsLookupMap.get(root) || 0) + (Number(cnt) || 0));
      });
    }
    const grouped = new Map();
    a.domList.forEach(x => {
      const root = toRootDom(x.dom);
      if (!root) return;
      const gKey = a.dates.length > 1 ? `${root}::${dkey(new Date(resolveTs(x.ts) * 1000))}` : root;
      const cur = grouped.get(gKey) || { dom: root, rx: 0, tx: 0, fl: 0, lookups: 0, subs: new Set(), ts: 0 };
      cur.rx += x.rx || 0;
      cur.tx += x.tx || 0;
      cur.fl += x.fl || 0;
      cur.subs.add(x.dom);
      if ((x.ts || 0) > cur.ts) cur.ts = x.ts;
      grouped.set(gKey, cur);
    });
    dnsLookupMap.forEach((cnt, root) => {
      const cur = grouped.get(root) || { dom: root, rx: 0, tx: 0, fl: 0, lookups: 0, subs: new Set([root]), ts: 0 };
      cur.lookups = cnt;
      grouped.set(root, cur);
    });
    const baseList = Array.from(grouped.values()).sort((x, y) => ((y.rx + y.tx) - (x.rx + x.tx)) || ((y.lookups + y.fl) - (x.lookups + x.fl)));
    const totAll = baseList.reduce((s, x) => s + x.rx + x.tx, 0);
    const topItems = baseList.slice(0, 5).map(x => {
      const tot = x.rx + x.tx;
      const hits = x.lookups || x.fl;
      return { name: x.dom, icon: domTile(x.dom, 12, 'mini'), val: tot || hits, lbl: tot > 0 ? bytes(tot) : `${hits} lookups` };
    });
    const liveSites = Array.isArray(u.sites) ? u.sites.filter(s => !PM.USING_PLUMBING.test(s[0])) : [];
    const livePills = liveSites.slice(0, 8).map(([s, c]) => ({
      name: toRootDom(s) || s, icon: domTile(toRootDom(s) || s, 14, 'md'), sub: `${c} open now`
    }));
    const rootList = sortList(baseList.filter(x => a.range === 'live' ? new Set(liveSites.map(([s]) => (typeof toRootDom === 'function' ? toRootDom(s) : s) || s)).has(x.dom) : in1h(x.ts)), {
      dom: x => x.dom,
      rx: x => x.rx,
      tx: x => x.tx,
      hits: x => x.lookups || x.fl,
      ts: x => resolveTs(x.ts)
    });
    const viewDoms = (isPaused && S.devSnap[tab]?.key === snapKey) ? S.devSnap[tab].list : rootList;
    if (!isPaused) S.devSnap[tab] = { key: snapKey, list: rootList };
    const rows = viewDoms.map((x, idx) => {
      const subCount = x.subs.size;
      const hits = x.lookups > 0 ? `${x.lookups.toLocaleString()} DNS` : `${x.fl.toLocaleString()} flows`;
      return `<tr><td class="dim nowrap">${idx + 1}</td><td class="brk"><span class="inl">${domTile(x.dom, 12, 'mini')}<b>${esc(x.dom)}</b></span>${subCount > 1 ? `<div class="dim small">${subCount} hosts</div>` : ''}</td>` +
        `<td class="r nowrap">${x.rx > 0 ? bytes(x.rx) : '<span class="dim">—</span>'}</td>` +
        `<td class="r nowrap">${x.tx > 0 ? bytes(x.tx) : '<span class="dim">—</span>'}</td>` +
        `<td class="r nowrap">${hits}</td>` +
        `<td class="r dim nowrap">${fmtD(x.ts)}</td>` +
        `<td class="r dim nowrap">${fmtT(x.ts)}</td></tr>`;
    }).join('');
    return renderTopLiveRow(`Top Root Domains (${rLabel})`, totAll > 0 ? bytes(totAll) : `${rootList.length} domains`, topItems, 'Live Domains (Now)', rateHdr, livePills) +
      `<div class="card"><div class="hhead pad" style="border-bottom:1px solid var(--line,rgba(128,128,128,.15));"><b>Root Domains & DNS Lookups (${esc(rLabel)})</b><span class="grow"></span>${pauseBtnHtml}<input type="search" placeholder="Search root domains…" ${filterScript} style="padding:4px 8px;border-radius:6px;border:1px solid var(--line,rgba(128,128,128,.25));background:transparent;color:inherit;font-size:12px;"></div>` +
      `<div class="tblwrap"><table><thead><tr><th class="nowrap">SR NO.</th>${thSort('dom', 'ROOT DOMAIN')}${thSort('rx', 'DOWNLOAD', true)}${thSort('tx', 'UPLOAD', true)}${thSort('hits', 'LOOKUPS / FLOWS', true)}${thSort('ts', 'DATE', true)}${thSort('ts', 'TIME', true)}</tr></thead><tbody>${rows || `<tr><td colspan="7" class="dim">${emptyMsg}</td></tr>`}</tbody></table></div></div>`;
  }

  if (tab === 'dests') {
    const totAll = a.dstList.reduce((s, x) => s + (x.rx || 0) + (x.tx || 0), 0);
    const maxRow = Math.max(1, ...a.dstList.map(x => ((x.rx || 0) + (x.tx || 0)) || x.fl || 1));
    const topItems = a.dstList.slice(0, 5).map(x => {
      const tot = (x.rx || 0) + (x.tx || 0);
      return { name: x.host, icon: domTile(x.host, 12, 'mini'), val: tot || x.fl, lbl: tot > 0 ? bytes(tot) : `${x.fl} flows` };
    });
    const livePills = Array.from(liveDestCounts.entries()).map(([h, c]) => ({
      name: h, icon: domTile(h, 14, 'md'), sub: `${c} open now`
    }));
    const sortedDests = sortList(a.dstList.filter(x => a.range === 'live' ? ((liveDestCounts.get(x.host) || liveDestCounts.get(x.ip) || 0) > 0) : in1h(x.ts)), {
      host: x => x.host,
      open: x => liveDestCounts.get(x.host) || liveDestCounts.get(x.ip) || 0,
      flows: x => x.fl || 0,
      rx: x => x.rx || 0,
      tx: x => x.tx || 0,
      tot: x => (x.rx || 0) + (x.tx || 0),
      ts: x => resolveTs(x.ts)
    });
    const viewDests = (isPaused && S.devSnap[tab]?.key === snapKey) ? S.devSnap[tab].list : sortedDests;
    if (!isPaused) S.devSnap[tab] = { key: snapKey, list: sortedDests };
    const rows = viewDests.map((x, idx) => {
      const tot = (x.rx || 0) + (x.tx || 0);
      const open = liveDestCounts.get(x.host) || liveDestCounts.get(x.ip);
      const pct = Math.max(5, Math.round(((tot || x.fl || 0) / maxRow) * 100));
      return `<tr><td class="dim nowrap">${idx + 1}</td>` +
        `<td class="brk"><span class="inl">${domTile(x.host, 12, 'mini')}<b>${esc(x.host)}</b></span>${x.ip && x.ip !== x.host ? `<div class="dim small">${esc(x.ip)}</div>` : ''}</td>` +
        `<td class="nowrap">${open ? `<span style="color:#16a34a;font-weight:600;">● ${open} open now</span>` : '<span class="dim">—</span>'}</td>` +
        `<td class="r nowrap">${x.fl.toLocaleString()}</td>` +
        `<td class="r nowrap">${x.rx > 0 ? bytes(x.rx) : '<span class="dim">—</span>'}</td>` +
        `<td class="r nowrap">${x.tx > 0 ? bytes(x.tx) : '<span class="dim">—</span>'}</td>` +
        `<td class="r nowrap"><b>${tot > 0 ? bytes(tot) : x.fl.toLocaleString() + ' flows'}</b></td>` +
        `<td style="min-width:90px;"><div style="height:7px;border-radius:99px;background:rgba(128,128,128,.2);overflow:hidden;"><div style="width:${pct}%;height:100%;background:#22c55e;border-radius:99px;"></div></div></td>` +
        `<td class="r dim nowrap">${fmtD(x.ts)}</td>` +
        `<td class="r dim nowrap">${fmtT(x.ts)}</td></tr>`;
    }).join('');

    return renderTopLiveRow(`Top Destinations (${rLabel})`, bytes(totAll), topItems, 'Live Destinations (Now)', rateHdr, livePills) +
      `<div class="card"><div class="hhead pad" style="border-bottom:1px solid var(--line,rgba(128,128,128,.15));"><b>Destinations (${esc(rLabel)})</b><span class="grow"></span>${pauseBtnHtml}<input type="search" placeholder="Search destinations…" ${filterScript} style="padding:4px 8px;border-radius:6px;border:1px solid var(--line,rgba(128,128,128,.25));background:transparent;color:inherit;font-size:12px;"><span class="dim small" style="margin-left:8px;">Total: ${bytes(totAll)}</span></div>` +
      `<div class="tblwrap"><table><thead><tr><th class="nowrap">SR NO.</th>${thSort('host', 'DESTINATION')}${thSort('open', 'ACTIVE / OPEN')}${thSort('flows', 'FLOWS', true)}${thSort('rx', 'DOWNLOAD', true)}${thSort('tx', 'UPLOAD', true)}${thSort('tot', 'TOTAL', true)}<th>SHARE</th>${thSort('ts', 'DATE', true)}${thSort('ts', 'TIME', true)}</tr></thead><tbody>${rows || `<tr><td colspan="10" class="dim">${emptyMsg}</td></tr>`}</tbody></table></div></div>`;
  }

  if (tab === 'live_activity') {
    const todayKey = getAllKnownDays()[0] || dkey(new Date());
    const todayDev = (DAYC[todayKey] && !DAYC[todayKey]._err && DAYC[todayKey].dev && !Array.isArray(DAYC[todayKey].dev))
      ? DAYC[todayKey].dev[d.mac] : null;
    const liveEntries = liveFlows.map(f => ({
      live: true,
      ts: maxNowTs,
      host: f[0] || 'Connection',
      ip: '',
      app: f[4] || '',
      pr: f[1] || '',
      pt: f[2] || '',
      rx: +f[3] || 0,
      tx: 0
    }));
    const seenKeys = new Set();
    const histEntries = [];
    const pushHist = (rawTs, appN, hostN, ipN, prN, ptN, rxN, txN) => {
      const ts = clampPast(rawTs > 1e12 ? Math.floor(rawTs / 1000) : (+rawTs || 0));
      if (!ts || ts <= 946684800) return;
      if (a.range === '1h' && !in1h(ts)) return;
      const hostStr = hostN || ipN || '';
      if (!hostStr) return;
      const dk = `${ts}::${hostStr}::${appN || ''}::${prN || ''}`;
      if (seenKeys.has(dk)) return;
      seenKeys.add(dk);
      histEntries.push({
        live: false,
        ts,
        host: hostStr,
        ip: ipN && ipN !== hostStr ? ipN : '',
        app: appN || '',
        pr: prN || '',
        pt: ptN || '',
        rx: +rxN || 0,
        tx: +txN || 0
      });
    };
    (a.flows || []).forEach(f => pushHist(f.ts, f.app, f.host, f.ip, f.pr, f.pt, f.rx, f.tx));
    if (todayDev && Array.isArray(todayDev.flw)) {
      todayDev.flw.forEach(f => {
        if (Array.isArray(f)) pushHist(f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7]);
      });
    }
    if (todayDev && todayDev.dst2 && !Array.isArray(todayDev.dst2)) {
      Object.entries(todayDev.dst2).forEach(([k, v]) => {
        if (!Array.isArray(v) || !(+v[3] > 946684800)) return;
        const [hName, ipAddr] = k.split('|');
        pushHist(+v[3], '', hName || ipAddr || k, ipAddr || '', '', '', +v[0] || 0, +v[1] || 0);
      });
    }
    const combined = a.range === 'live' ? liveEntries : [...liveEntries, ...histEntries];
    const dirMul = sortState.dir === 'asc' ? 1 : -1;
    const sortedAct = combined.slice().sort((x, y) => {
      if (sortState.col === 'ts') {
        if (x.live !== y.live) return sortState.dir === 'asc' ? (x.live ? 1 : -1) : (x.live ? -1 : 1);
        return ((x.ts || 0) - (y.ts || 0)) * dirMul;
      }
      const acc = {
        host: r => r.host,
        app: r => r.app || '',
        pr: r => `${r.pr || ''}${r.pt || ''}`,
        rx: r => r.rx || 0,
        tx: r => r.tx || 0
      }[sortState.col];
      const va = acc ? acc(x) : x.ts, vb = acc ? acc(y) : y.ts;
      if (typeof va === 'number' && typeof vb === 'number') return (va - vb) * dirMul;
      return String(va || '').localeCompare(String(vb || '')) * dirMul;
    });
    const viewAct = (isPaused && S.devSnap[tab]?.key === snapKey) ? S.devSnap[tab].list : sortedAct;
    if (!isPaused) S.devSnap[tab] = { key: snapKey, list: sortedAct };
    const rows = viewAct.map((r, idx) => {
      const proto = r.pr ? `${esc(r.pr).toUpperCase()}${r.pt ? ':' + esc(r.pt) : ''}` : '<span class="dim">—</span>';
      const timeCell = r.live
        ? `<span style="color:#16a34a;font-weight:600;">● Active now</span><div class="dim small">${fmtT(r.ts)}</div>`
        : `<span>${fmtT(r.ts)}</span><div class="dim small">${fmtD(r.ts)}</div>`;
      return `<tr><td class="dim nowrap">${idx + 1}</td>` +
        `<td class="brk"><span class="inl">${domTile(r.host, 12, 'mini')}<b>${esc(r.host)}</b></span>${r.ip ? `<div class="dim small">${esc(r.ip)}</div>` : ''}</td>` +
        `<td>${r.app ? `<span class="inl">${appTile(r.app, 12, 'mini')}${esc(r.app)}</span>` : resolveApp(r.host) ? `<span class="inl">${domTile(r.host, 12, 'mini')}${esc(resolveApp(r.host).k)}</span>` : '<span class="dim">—</span>'}</td>` +
        `<td class="nowrap">${proto}</td>` +
        `<td class="r nowrap">${r.rx > 0 ? bytes(r.rx) : '<span class="dim">—</span>'}</td>` +
        `<td class="r nowrap">${r.tx > 0 ? bytes(r.tx) : '<span class="dim">—</span>'}</td>` +
        `<td class="r nowrap">${timeCell}</td></tr>`;
    }).join('');
    return `<div class="card"><div class="hhead pad" style="border-bottom:1px solid var(--line,rgba(128,128,128,.15));"><b>Live Activity (${esc(rLabel)})</b><span class="dim small" style="margin-left:8px;">${liveEntries.length} active now</span><span class="grow"></span>${pauseBtnHtml}<input type="search" placeholder="Search website, host, app…" ${filterScript} style="padding:4px 8px;border-radius:6px;border:1px solid var(--line,rgba(128,128,128,.25));background:transparent;color:inherit;font-size:12px;"></div>` +
      `<div class="tblwrap"><table><thead><tr><th class="nowrap">SR NO.</th>${thSort('host', 'WEBSITE / HOST')}${thSort('app', 'APPLICATION')}${thSort('pr', 'PROTOCOL')}${thSort('rx', 'DOWNLOAD', true)}${thSort('tx', 'UPLOAD', true)}${thSort('ts', 'TIME / STATUS', true)}</tr></thead><tbody>${rows || `<tr><td colspan="7" class="dim">${emptyMsg}</td></tr>`}</tbody></table></div></div>`;
  }

    if (tab === 'flows') {
    const totAll = a.flows.reduce((s, f) => s + (f.rx || 0) + (f.tx || 0), 0);
    const sortedTopFlows = a.flows.slice().sort((x, y) => ((y.rx || 0) + (y.tx || 0)) - ((x.rx || 0) + (x.tx || 0)));
    const topItems = sortedTopFlows.slice(0, 5).map(f => {
      const tot = (f.rx || 0) + (f.tx || 0);
      const label = f.app ? `${f.host || f.ip} · ${f.app}` : (f.host || f.ip || 'Flow');
      return { name: label, icon: f.app ? appTile(f.app, 12, 'mini') : domTile(f.host, 12, 'mini'), val: tot || 1, lbl: bytes(tot) };
    });
    const livePills = liveFlows.slice(0, 8).map(f => ({
      name: f[0] || 'Connection',
      icon: f[4] ? appTile(f[4], 14, 'md') : domTile(f[0], 14, 'md'),
      sub: `${String(f[1] || '').toUpperCase()}${f[2] ? ':' + f[2] : ''}${f[4] ? ' · ' + f[4] : ''}`
    }));
    const liveSeedFlows = (a.range === 'live') ? (d.flows || []).map(f => ({ ts: D.ts || nowSec, app: f[4] || '', host: f[0] || '', ip: '', pr: f[1] || '', pt: f[2] || '', rx: +f[3] || 0, tx: 0 })) : [];
      const baseFlows = (a.range === 'live' && liveSeedFlows.length) ? liveSeedFlows : a.flows.filter(f => in1h(f.ts));
      const tableFlows = sortList(baseFlows, {
      ts: f => resolveTs(f.ts),
      app: f => f.app || '',
      host: f => f.host || f.ip || '',
      pr: f => `${f.pr || ''}${f.pt || ''}`,
      rx: f => f.rx || 0,
      tx: f => f.tx || 0
    });
    const viewFlows = (isPaused && S.devSnap[tab]?.key === snapKey) ? S.devSnap[tab].list : tableFlows;
    if (!isPaused) S.devSnap[tab] = { key: snapKey, list: tableFlows };
    const rows = viewFlows.map((f, idx) =>
      `<tr><td class="dim nowrap">${idx + 1}</td><td>${f.app ? `<span class="inl">${appTile(f.app, 10, 'mini')}${esc(f.app)}</span>` : resolveApp(f.host) ? `<span class="inl">${domTile(f.host, 10, 'mini')}${esc(resolveApp(f.host).k)}</span>` : '<span class="dim">—</span>'}</td>` +
      `<td class="brk"><span class="inl">${domTile(f.host, 10, 'mini')}<b>${esc(f.host || f.ip)}</b></span>${f.ip && f.ip !== f.host ? `<div class="dim small">${esc(f.ip)}</div>` : ''}</td>` +
      `<td>${esc(f.pr).toUpperCase()}${f.pt ? ':' + esc(f.pt) : ''}</td>` +
      `<td class="r nowrap">${bytes(f.rx)}</td>` +
      `<td class="r nowrap">${bytes(f.tx)}</td>` +
      `<td class="r dim nowrap">${fmtD(f.ts)}</td>` +
      `<td class="r dim nowrap">${fmtT(f.ts)}</td></tr>`
    ).join('');

    return renderTopLiveRow(`Top Flows (${rLabel})`, bytes(totAll), topItems, 'Live Flows (Now)', `${liveFlows.length} open conns`, livePills) +
      `<div class="card"><div class="hhead pad" style="border-bottom:1px solid var(--line,rgba(128,128,128,.15));"><b>Flows (${esc(rLabel)})</b><span class="grow"></span>${pauseBtnHtml}<input type="search" placeholder="Search flows…" ${filterScript} style="padding:4px 8px;border-radius:6px;border:1px solid var(--line,rgba(128,128,128,.25));background:transparent;color:inherit;font-size:12px;"><span class="dim small" style="margin-left:8px;">Total: ${bytes(totAll)}</span></div>` +
      `<div class="tblwrap"><table><thead><tr><th class="nowrap">SR NO.</th>${thSort('app', 'CLASSIFICATION')}${thSort('host', 'DESTINATION')}${thSort('pr', 'TRANSPORT')}${thSort('rx', 'DOWNLOAD', true)}${thSort('tx', 'UPLOAD', true)}${thSort('ts', 'DATE', true)}${thSort('ts', 'TIME', true)}</tr></thead><tbody>${rows || `<tr><td colspan="8" class="dim">${emptyMsg}</td></tr>`}</tbody></table></div></div>`;
  }

  const dSet = new Set(a.dates), macLow = String(d.mac || '').toLowerCase(), todayKey = dkey(new Date());
  const rawEvs = D.events.filter(e => String(e.who || '').toLowerCase() === macLow && (a.range === 'all' || dSet.has(dkey(new Date(e.ts * 1000)))) && in1h(e.ts));
  if (Array.isArray(d.roams)) {
    for (const r of d.roams) {
      const rTs = Array.isArray(r) ? +r[0] : +(r.ts || r.t || 0);
      if (!rTs || !in1h(rTs)) continue;
      if (a.range !== 'all' && !dSet.has(dkey(new Date(rTs * 1000)))) continue;
      if (rawEvs.some(e => e.kind === 'roam' && Math.abs(e.ts - rTs) < 45)) continue;
      const fromNm = Array.isArray(r) ? nodeNm(r[1], true) : nodeNm(r.from, true);
      const toNm = Array.isArray(r) ? nodeNm(r[2], true) : nodeNm(r.to, true);
      rawEvs.push({ ts: rTs, who: d.mac, kind: 'roam', text: `Roamed from ${fromNm} to ${toNm}.` });
    }
  }
  if (!rawEvs.length && !d.offline && !d.private && (a.range === 'all' || a.range === 'live' || dSet.has(todayKey))) {
    const seedTs = d.connected_s ? Math.max(1, Math.floor((D.ts || nowSec) - d.connected_s)) : (d.first_seen || nowSec);
    const seedTxt = d.link === 'wifi'
      ? `Connected to ${d.ssid || 'Wi-Fi'} (${d.band || '?'} GHz${d.channel ? ', ch. ' + d.channel : ''}${d.sig ? ', ' + d.sig + ' dBm' : ''}).`
      : d.link === 'wired'
        ? `Connected via Wired LAN${d.port ? ' (' + d.port + ')' : ''}${d.ip ? ' · ' + d.ip : ''}.`
        : `Active on local network${d.ip ? ' · ' + d.ip : ''}.`;
    rawEvs.push({ ts: seedTs, who: d.mac, kind: 'join', text: seedTxt });
  }
  rawEvs.sort((x, y) => y.ts - x.ts);
  const evs = sortList(rawEvs, {
    text: e => e.text || '',
    ts: e => resolveTs(e.ts)
  });
  const viewEvs = (isPaused && S.devSnap[tab]?.key === snapKey) ? S.devSnap[tab].list : evs;
  if (!isPaused) S.devSnap[tab] = { key: snapKey, list: evs };
  const evRows = viewEvs.map((e, idx) =>
    `<tr><td class="dim nowrap">${idx + 1}</td><td>${unitNb(esc(e.text))}</td>` +
    `<td class="r dim nowrap">${fmtD(e.ts)}</td>` +
    `<td class="r dim nowrap">${fmtT(e.ts)}</td></tr>`
  ).join('');
  return `<div class="card"><div class="hhead pad" style="border-bottom:1px solid var(--line,rgba(128,128,128,.15));"><b>Connectivity Logs (${esc(rLabel)})</b><span class="grow"></span>${pauseBtnHtml}<input type="search" placeholder="Search events…" ${filterScript} style="padding:4px 8px;border-radius:6px;border:1px solid var(--line,rgba(128,128,128,.25));background:transparent;color:inherit;font-size:12px;"></div>` +
    `<div class="tblwrap"><table><thead><tr><th class="nowrap">SR NO.</th>${thSort('text', 'CONNECTIVITY EVENT')}${thSort('ts', 'DATE', true)}${thSort('ts', 'TIME', true)}</tr></thead><tbody>${evRows || '<tr><td colspan="4" class="dim">No join/leave events recorded for this range.</td></tr>'}</tbody></table></div></div>`;
}

document.addEventListener('click', e => {
  const b = e.target.closest('[data-devtab]');
  if (b) { S.devTab = b.dataset.devtab; drawDetail(true); return; }
  const pb = e.target.closest('[data-pausetab]');
  if (pb) {
    S.devPaused = S.devPaused || {};
    S.devSnap = S.devSnap || {};
    const t = pb.dataset.pausetab;
    S.devPaused[t] = !S.devPaused[t];
    if (!S.devPaused[t]) delete S.devSnap[t];
    drawDetail(true);
    return;
  }
  const rb = e.target.closest('[data-resetsort]');
  if (rb) {
    S.devSort = S.devSort || {};
    S.devPaused = S.devPaused || {};
    S.devSnap = S.devSnap || {};
    const t = rb.dataset.resetsort;
    S.devSort[t] = { col: 'ts', dir: 'desc' };
    S.devPaused[t] = false;
    delete S.devSnap[t];
    drawDetail(true);
    return;
  }
  const th = e.target.closest('[data-sorttab][data-sortcol]');
  if (th) {
    S.devSort = S.devSort || {};
    const t = th.dataset.sorttab, c = th.dataset.sortcol;
    const cur = S.devSort[t];
    S.devSort[t] = { col: c, dir: cur && cur.col === c && cur.dir === 'desc' ? 'asc' : 'desc' };
    drawDetail(true);
  }
});
document.addEventListener('change', e => {
  if (e.target && e.target.id === 'devRangeSel' && e.target.value) {
    S.devRange = e.target.value;
    e.target.blur();
    drawDetail(true);
  }
});

function drawDetail(force) {
  const d = D.byMac[S.sel], box = $('detail');
  if (d && S.devSelMac !== d.mac) {
    S.devSelMac = d.mac;
    S.devRange = 'all';
    S.devTab = S.devTab || 'overview';
  }
  const devAna = d ? buildDevAnalytics(d, S.devRange || 'all') : null;
  // (a select being used is not swapped under the pointer by the 2 s refresh; its change redraws with force)
  if (!force && box.contains(document.activeElement) && ['SELECT', 'INPUT'].includes(document.activeElement.tagName)) return;
  const scrollEl = box.closest('main, #main, .main, .page') || document.scrollingElement || document.documentElement;
  const prevElTop = scrollEl ? scrollEl.scrollTop : 0;
  const prevWinY = window.scrollY || document.documentElement.scrollTop || 0;
  const prevWinX = window.scrollX || document.documentElement.scrollLeft || 0;
  const prevTblTop = box.querySelector('.tblwrap')?.scrollTop || 0;
  if (box.offsetHeight > 0) {
    box.style.minHeight = box.offsetHeight + 'px';
    box.style.overflowAnchor = 'none';
  }
  if (!d) { box.innerHTML = D.devices.length + D.offline.length ? '<div class="card pad dim">Pick a device from the list.</div>'
    : '<div class="card pad dnone"><b>No devices seen yet</b><p>Phones, laptops and TVs show up here within a minute of joining Wi-Fi or plugging in, with their speed' + (apOff('dns') ? ' and signal' : ', signal and apps') + '.</p></div>'; return; }
  const wifi = d.link === 'wifi', wired = d.link === 'wired', apn = wifi ? apOf(d) : null;
  const r = (d.node ? D.apRadios.find(x => x.id === d.radio) : D.radios.find(x => x.band === d.band)) || {};
  const act = d.act;
  const W = 1000, H = 110, sl = sigLines(d, W, H);
  const line = (a, f, cls) => a.length > 1 ? `<path d="${a.map((v, i) => `${i ? 'L' : 'M'}${(W - (a.length - 1 - i) * (W / 95)).toFixed(1)} ${(H - 6 - f(v) * (H - 16)).toFixed(1)}`).join(' ')}" class="${cls}"/>` : '';
  const am = Math.max(1, ...act);
  const health = act.length > 1 || sl ? `<svg viewBox="0 0 ${W} ${H}" preserveAspectRatio="none" role="img" aria-label="${sl ? (sl.nodes ? 'Signal on each access point' : 'Signal') + (act.length > 1 ? ' and activity' : '') : 'Activity'}, last 24 hours">${(sl ? sl.svg : '') + line(act, v => v / am, 'ln-d')}</svg>${sl ? sl.ylab : ''}`
    : `<p>${d.rate_src || wifi ? 'The 24-hour chart fills in every 15 minutes.' : onMain(d) ? `No activity reading for this device: its traffic does not pass through this ${BOX()}.` : `No activity reading for this device: the ${BOX()} does not measure its traffic.`}</p>`;
  // (a device's moves are listed in its Roaming card, not twice)
  const evs = D.events.filter(e => String(e.who || '').toLowerCase() === String(d.mac || '').toLowerCase() && !(d.roams.length && e.kind === 'roam' && e.ts >= D.ts - 86400)).slice(-30).reverse();
  const warnI = '<svg class="warn" viewBox="0 0 24 24" aria-label="Warning"><path d="M12 3 2 21h20L12 3zM12 10v4M12 17.5h.01"/></svg>';
  const fb = D.has('flow_bytes'), noSites = !D.has('dns') ? esc(D.why('dns')) : d.domains == null ? 'Per-device site lists are off, so only app totals are kept. <button class="linkbtn blue" data-go="settings">Change in Settings</button>' : '';
  const tabs = [['logs', 'Connectivity logs'], ...(apOff('flows') ? [] : [['flows', 'Connections']]), ...(apOff('dns') ? [] : [['doms', 'Talks to']])];
  if (!tabs.some(t => t[0] === S.tab)) S.tab = 'logs';
  const liveFlowList = (Array.isArray(d.flows) ? d.flows : []).filter(f => !FAV_IGNORE_RE.test(f[0] || ''));
  const tbl = S.tab === 'logs'
    ? `<table><thead><tr><th>Description</th><th class="r">When</th></tr></thead><tbody>${evs.map(e => `<tr><td>${e.kind === 'warn' ? warnI : ''}${unitNb(esc(e.text))}</td><td class="r dim nowrap">${ago(e.ts)}</td></tr>`).join('') || '<tr><td colspan="2" class="dim">Nothing logged for this device yet.</td></tr>'}</tbody></table>`
    : S.tab === 'flows'
    ? `<table><thead><tr><th>Destination</th><th>App</th><th>Protocol</th><th class="r">Port</th><th class="r"${fb ? '' : ` tabindex="0" data-tip="${esc(D.why('flow_bytes'))}"`}>Data</th></tr></thead><tbody>${D.has('flows') ? liveFlowList.map(f => `<tr><td class="brk">${esc(f[0])}</td><td>${f[4] ? `<span class="inl">${appTile(f[4], 10, 'mini')}${esc(f[4])}</span>` : '<span class="dim">—</span>'}</td><td>${esc(f[1]).toUpperCase()}</td><td class="r">${esc(f[2])}</td><td class="r nowrap">${fb && num(f[3]) ? bytes(f[3]) : '<span class="dim">—</span>'}</td></tr>`).join('') || '<tr><td colspan="5" class="dim">No open internet connections right now.</td></tr>' : `<tr><td colspan="5" class="dim">${esc(D.why('flows'))}</td></tr>`}</tbody></table>`
    : `<table><thead><tr><th>Domain</th><th class="r">Lookups (recent)</th></tr></thead><tbody>${noSites ? `<tr><td colspan="2" class="dim">${noSites}</td></tr>` : d.domains.filter(x => !FAV_IGNORE_RE.test(x[0] || '')).map(x => `<tr><td class="brk">${esc(x[0])}</td><td class="r">${esc(x[1])}</td></tr>`).join('') || `<tr><td colspan="2" class="dim">${D.dns.logging ? 'No lookups recently.' : 'Turns on with DNS logging.'}</td></tr>`}</tbody></table>`;
  const cap = S.caps[d.mac], left = cap ? Math.ceil((cap - Date.now()) / 1000) : 0, canCap = D.has('capture'), canBlock = D.has('block');
  const hop = (ic, t, ...sub) => `<div class="hop"><div class="hi">${ic}</div><div class="hx"><b>${t}</b>${sub.filter(Boolean).map(x => `<span>${x}</span>`).join('')}</div></div>`;
  const sx = box.querySelector('.tblwrap')?.scrollLeft || 0;
  const rate = v => d.offline || v == null ? '—' : mbps(v) + ' Mbps';
  const up = away(d), U = D.uplink || {}, bare = up && d.down_bps == null;   // bare: nothing about it is measured here
  const when = d.offline ? (d.last_seen ? 'Last seen ' + ago(d.last_seen) : 'Offline') : d.connected_s ? 'Connected ' + dur(d.connected_s) : d.first_seen ? 'First seen ' + ago(d.first_seen) : '';
  const stats = up ? `<span>Connected to<b>${onMain(d) ? 'Main router' : 'Not known'}</b></span>${bare && d.first_seen ? `<span>First seen<b>${ago(d.first_seen)}</b></span>` : ''}`
    : wifi ? `<span>Signal<b class="${d.sig <= -70 ? 'yellow' : ''}">${d.sig ? d.sig + ' dBm' : '—'}</b></span><span>Link<b>${d.held ? 'Unknown' : d.tx_bps ? Math.round(d.tx_bps / 1e6) + ' Mbps' : '—'}</b></span>`
    : wired ? `<span>Port<b>${esc(d.port || '—')}</b></span><span>Link<b>${d.speed_mbps ? d.speed_mbps + ' Mbps' : '—'}</b></span>`
    : `<span>Connection<b>${d.offline ? '—' : 'Not known'}</b></span><span>Link<b>—</b></span>`;
  const via = d.offline ? hop(svgI('radio'), 'Network', 'Not connected')
    : up ? ''
    : wifi && d.node ? hop(svgI('ap'), esc(apName(d)), d.held ? `Link unknown${apn && apn.last_ok ? `: it last answered ${ago(apn.last_ok)}` : ''}` : `${d.band} GHz, ch. ${esc(d.channel || r.channel || '—')}${r.width_mhz ? `, ${esc(r.width_mhz)} MHz` : ''}`)
    : wifi ? hop(svgI('radio'), `${d.band} GHz radio`, `Ch. ${esc(d.channel || r.channel || '—')}, ${esc(d.width_mhz || r.width_mhz || '—')} MHz`)
    : wired && d.node ? hop(svgI('ap'), esc(apName(d)), d.port ? `Cable, port ${esc(d.port)}` : 'Cable')
    : wired ? hop(svgI('eth'), 'Wired', d.port ? `Port ${esc(d.port)}` : 'Connected by cable')
    : hop(svgI('unknown'), 'Local network', D.has('wifi') ? 'Wi-Fi or cable, not known' : esc(D.why('wifi')));
  const wire1Rate = wifi && d.tx_bps && !d.held ? Math.round(d.tx_bps / 1e6) + ' Mbps' : wired && d.speed_mbps ? d.speed_mbps + ' Mbps' : '';
  const fmtLat = v => num(v) ? (v < 10 ? v.toFixed(1) : Math.round(v)) + ' ms' : '';
  const wire1 = [wire1Rate, fmtLat(d.latency_ms)].filter(Boolean).join(' · ');
  const lanLat = D.wan && D.wan.latency_ms && num(D.wan.latency_ms.lan) ? fmtLat(D.wan.latency_ms.lan) : '';
  const topBar = d ? renderDevTopBar(d, S.devRange || 'all', S.devTab || 'overview') : '';
  const liveHtml = d && !d.private ? usingNow(d) : '';
  const actHtml = d && !(d.private || (bare && act.length < 2)) ? `<div class="card pad lk-24h-card" style="display:flex;flex-direction:column;justify-content:space-between;">
      <div><div class="lk-sec-hd"><span class="lk-sec-ico"><svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2"><polyline points="22 12 18 12 15 21 9 3 6 12 2 12"/></svg></span><b>Last 24 Hours</b>${sl ? sl.legend : ''}<span class="chipx"><i class="sw-d"></i>Activity</span><span class="grow"></span><span class="dim small">${when}</span></div>
      <div class="health" style="margin:6px 0 0;overflow:hidden;">${health}</div>${act.length > 1 || sl ? '<div class="hax" style="margin:4px 0 0;" aria-hidden="true"><span>24 h ago</span><span>12 h ago</span><span>Now</span></div>' : ''}</div>
      <div class="appsrow" style="padding:10px 0 0;"${apOff('dns') ? ' hidden' : ''}>${d.apps.slice(0, 8).map(([n, c]) => `<span title="${esc(n)}: ${esc(c)} lookups">${appTile(n, 10, 'mini')}${esc(n)} <em>${esc(c)}</em></span>`).join('') || `<span class="dim">${!D.has('dns') ? esc(D.why('dns')) : D.dns.logging ? 'No app traffic recently.' : 'App breakdown turns on with DNS logging.'}</span>`}</div>
    </div>` : '<div class="card pad" style="display:flex;flex-direction:column;justify-content:space-between;"><div class="lk-sec-hd"><span class="lk-sec-ico"><svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2"><polyline points="22 12 18 12 15 21 9 3 6 12 2 12"/></svg></span><b>Last 24 Hours</b></div><p class="dim small" style="margin:auto 0">24-hour activity history is hidden or unavailable for this device.</p></div>';
  const isOv = (S.devTab || 'overview') === 'overview', isMob = window.innerWidth <= 768;
  const isActiveFlow = !d.offline && ((d.down_bps || 0) + (d.up_bps || 0)) > 10000;
  const heroNode = nd =>
    `<div class="lk-hn${nd.active ? ' on' : ''}" title="${esc(nd.title)}${nd.sub1 ? ' · ' + esc(nd.sub1) : ''}">` +
      `<div class="lk-hn-ic">${nd.ic}</div>` +
      `<div class="lk-hn-t">${esc(nd.title)}</div>` +
      `${nd.sub1 ? `<div class="lk-hn-s">${esc(nd.sub1)}</div>` : ''}` +
    `</div>`;
  const heroWire = (w, rev) =>
    `<div class="lk-hw${w.active && isActiveFlow ? ' flow' : ''}${rev ? ' rev' : ''}">` +
      `<span class="lk-hw-ln"></span>` +
      `${w.active && isActiveFlow ? '<i class="lk-hw-dot" aria-hidden="true"></i>' : ''}` +
      `${w.label ? `<em class="lk-hw-ms">${esc(w.label)}</em>` : ''}` +
    `</div>`;

  const vpnHop = !d.offline && vpnDv(d) && vpnDv(d).hop ? vpnDv(d).hop : null;
  const ispNodeData = D.ap && !D.bridge
    ? { ic: svgI('gw'), title: 'Main Router', sub1: U.gateway_ip4 || '', sub2: '', active: !d.offline }
    : { ic: ispGlyph(18), title: ispName(), sub1: D.wan.ip4 || '', sub2: '', active: !d.offline };
  const routerNodeData = {
    ic: svgI(D.ap ? 'radio' : 'gw'),
    title: D.router.model || Box(),
    sub1: D.ap ? (U.ip4 || D.router.lan_ip || '') : ((segOf(d) || {}).ip4 || D.router.lan_ip || ''),
    sub2: '',
    active: !d.offline
  };
  const devNodeData = {
    ic: devIcon(d, 18),
    title: d._c.label,
    sub1: d.ip || d.ip6.find(a => !/^fe80:/i.test(a)) || '—',
    sub2: esc(d.mac),
    active: !d.offline
  };
  const viaNodeData = d.offline
    ? { ic: svgI('radio'), title: 'Network', sub1: 'Not connected', sub2: '', active: false }
    : up ? null
    : wifi && d.node ? { ic: svgI('ap'), title: apName(d), sub1: d.held ? 'Link unknown' : `${d.band} GHz · Ch. ${d.channel || r.channel || '—'}`, sub2: '', active: true }
    : wifi ? { ic: svgI('radio'), title: `${d.band} GHz Radio`, sub1: `Ch. ${d.channel || r.channel || '—'}, ${d.width_mhz || r.width_mhz || '—'} MHz`, sub2: '', active: true }
    : wired && d.node ? { ic: svgI('ap'), title: apName(d), sub1: d.port ? `Cable · Port ${d.port}` : 'Cable', sub2: '', active: true }
    : wired ? { ic: svgI('eth'), title: 'Wired', sub1: d.port ? `Port ${d.port}` : 'Connected by LAN cable', sub2: '', active: true }
    : { ic: svgI('unknown'), title: 'Local Network', sub1: 'Wi-Fi or cable', sub2: '', active: true };

  // Build full ordered hop chain (supports 2..N chained nodes including VPN and AP parent chains)
  const ispLat = num(D.wan.latency_ms.isp) && !D.bridge ? Math.round(D.wan.latency_ms.isp) + ' ms' : '';
  const chainNodes = [];
  const chainWires = [];
  const pushHop = (nodeData, wireLabel, wireActive) => {
    if (chainNodes.length) chainWires.push({ label: wireLabel || '', active: wireActive });
    chainNodes.push(nodeData);
  };

  if (vpnHop) {
    pushHop({ ic: `<svg class="li" viewBox="0 0 24 24" width="18" height="18">${VPN_SHIELD}</svg>`, title: vpnHop.name, sub1: vpnHop.server || 'VPN tunnel', sub2: '', active: true });
    pushHop(ispNodeData, 'VPN', true);
  } else {
    pushHop(ispNodeData);
  }

  if (up) {
    pushHop(routerNodeData, num(U.latency_ms) ? Math.round(U.latency_ms) + ' ms' : '', !d.offline);
    pushHop(devNodeData, '', !d.offline);
  } else {
    pushHop(routerNodeData, D.ap && !D.bridge ? (num(U.latency_ms) ? Math.round(U.latency_ms) + ' ms' : '') : ispLat, !d.offline);

    // Walk any upstream AP parent chain (Router -> AP1 -> AP2 -> ... -> leaf AP), for both Wi-Fi and wired devices
    const leafApNode = d.node ? apOf(d) : null;
    const apChain = [];
    if (!d.offline && leafApNode) {
      const seen = new Set();
      let cur = leafApNode;
      while (cur && !seen.has(PM.nodeKey(cur))) {
        seen.add(PM.nodeKey(cur));
        apChain.unshift(cur);
        const pid = cur.parent && cur.parent.node;
        cur = pid ? D.nodes.find(x => !x.self && PM.nodeKey(x) === pid) : null;
      }
    }
    const apWireLabel = ap => ap && ap.parent && ap.parent.port ? 'Port ' + ap.parent.port : (ap && num(ap.latency_ms) ? Math.round(ap.latency_ms) + ' ms' : '');
    if (apChain.length > 1) {
      for (let i = 0; i < apChain.length - 1; i++) {
        const apMid = apChain[i];
        pushHop({
          ic: svgI('ap'),
          title: apMid.name,
          sub1: apMid.ip || (apMid.state === 'ok' ? 'Access Point' : PM.apState(apMid).t),
          sub2: '',
          active: apMid.state !== 'down'
        }, apWireLabel(apMid), apMid.state !== 'down');
      }
      const leafAp = apChain[apChain.length - 1];
      if (viaNodeData) pushHop(viaNodeData, apWireLabel(leafAp) || lanLat, !d.offline);
    } else if (viaNodeData) {
      pushHop(viaNodeData, apWireLabel(leafApNode) || lanLat, !d.offline);
    }
    pushHop(devNodeData, wire1, !d.offline);
  }

  // Desktop: sleek horizontal chain. Mobile (Overview only): aligned 2-column snake grid with continuous dashed lines
  let heroTopoHtml = '';
  if (isMob && isOv) {
    const mRows = [], totalRows = Math.ceil(chainNodes.length / 2);
    for (let rIdx = 0; rIdx < totalRows; rIdx++) {
      const i0 = rIdx * 2, i1 = i0 + 1, hasSecond = i1 < chainNodes.length, rev = (rIdx % 2) === 1;
      const n0 = chainNodes[i0], n1 = hasSecond ? chainNodes[i1] : null;
      const w = hasSecond ? (chainWires[i0] || { label: '', active: !d.offline }) : null;
      if (!rev) {
        mRows.push(heroNode(n0) + (hasSecond ? heroWire(w, false) + heroNode(n1) : '<div></div><div></div>'));
      } else {
        mRows.push((hasSecond ? heroNode(n1) + heroWire(w, true) : '<div></div><div></div>') + heroNode(n0));
      }
      if (rIdx < totalRows - 1) {
        const bw = chainWires[i1] || { label: '', active: !d.offline };
        const vFlow = bw.active && isActiveFlow;
        const vCell = `<div class="lk-mw-v${vFlow ? ' flow' : ''}"><span class="lk-mw-vln"></span>${vFlow ? '<i class="lk-mw-vdot" aria-hidden="true"></i>' : ''}${bw.label ? `<em class="lk-hw-ms">${esc(bw.label)}</em>` : ''}</div>`;
        mRows.push(`<div class="lk-mw-brow">${rev ? vCell + '<div></div><div></div>' : '<div></div><div></div>' + vCell}</div>`);
      }
    }
    heroTopoHtml = `<div class="lk-mtopo">${mRows.join('')}</div>`;
  } else {
    heroTopoHtml = `<div class="lk-htopo${chainNodes.length > 5 ? ' wrap' : ''}">${chainNodes.map((nd, idx) => (idx ? heroWire(chainWires[idx - 1] || { label: '', active: !d.offline }, false) : '') + heroNode(nd)).join('')}</div>`;
  }

  // Redesigned Device Statistics Card: Visual Graph on Top + 4-Column Exact Figures Summary Bar Below
  const rtArr = (devRtBuf.get(d.mac) || []).slice(-20);
  const gPts = rtArr.length >= 2 ? rtArr : [{ rx: d.down_bps || 0, tx: d.up_bps || 0 }, { rx: d.down_bps || 0, tx: d.up_bps || 0 }];
  const gMax = Math.max(1000, ...gPts.map(x => Math.max(x.rx || 0, x.tx || 0))) * 1.15;
  const gw = 320, gh = 88, gy = v => gh - 6 - (Math.min(gMax, Math.max(0, v || 0)) / gMax) * (gh - 14);
  const gx = i => gPts.length > 1 ? 4 + (i / (gPts.length - 1)) * (gw - 8) : gw / 2;
  const rxP = gPts.map((p, i) => [gx(i), gy(p.rx)]), txP = gPts.map((p, i) => [gx(i), gy(p.tx)]);
  const toSvgL = pts => pts.map(([x, y], i) => `${i ? 'L' : 'M'}${x.toFixed(1)} ${y.toFixed(1)}`).join(' ');
  const rxL = toSvgL(rxP), txL = toSvgL(txP);
  const rxA = rxP.length > 1 ? `${rxL} L${rxP[rxP.length - 1][0].toFixed(1)} ${gh - 6} L${rxP[0][0].toFixed(1)} ${gh - 6} Z` : '';
  const pulseBars = gPts.map((p, i) => {
    const bw = Math.max(2, Math.floor((gw - 16) / Math.max(8, gPts.length) * 0.45));
    const bh = Math.max(2, (gh - 6) - gy(p.rx));
    return `<rect x="${(gx(i) - bw / 2).toFixed(1)}" y="${(gh - 6 - bh).toFixed(1)}" width="${bw}" height="${bh.toFixed(1)}" rx="1" fill="rgba(22,163,74,.22)"/>`;
  }).join('');

  const linkCapMbps = wifi && d.tx_bps && !d.held ? Math.max(1, d.tx_bps / 1e6) : wired && d.speed_mbps ? Math.max(1, d.speed_mbps) : null;
  const linkUtilPct = (!d.offline && linkCapMbps && num(d.down_bps)) ? Math.min(100, Math.round(((d.down_bps + (d.up_bps || 0)) / 1e6) / linkCapMbps * 100)) : 0;
  const sigPct = wifi && num(d.sig) ? Math.max(4, Math.min(100, Math.round(((d.sig + 95) / 60) * 100))) : null;
  const sigTone = wifi && num(d.sig) ? (d.sig >= -60 ? '#16a34a' : d.sig >= -72 ? '#f59e0b' : '#ef4444') : '#2563eb';
  const sigWord = wifi && num(d.sig) ? (d.sig >= -58 ? 'Excellent' : d.sig >= -68 ? 'Good' : d.sig >= -76 ? 'Fair' : 'Weak') : '';

  const statItems = [
    ...(bare ? [] : [{ l: 'Download', v: rate(d.down_bps) }, { l: 'Upload', v: rate(d.up_bps) }]),
    ...(up
      ? [{ l: 'Connected To', v: onMain(d) ? 'Main Router' : 'Not Known' }, ...(bare && d.first_seen ? [{ l: 'First Seen', v: ago(d.first_seen) }] : [])]
      : wifi
        ? [{ l: 'Signal', v: d.sig ? `${d.sig} dBm` : '—', cls: d.sig <= -70 ? 'yellow' : '' }, { l: 'Link', v: d.held ? 'Unknown' : d.tx_bps ? `${Math.round(d.tx_bps / 1e6)} Mbps` : '—' }]
        : wired
          ? [{ l: 'Port', v: esc(d.port || '—') }, { l: 'Link', v: d.speed_mbps ? `${d.speed_mbps} Mbps` : '—' }]
          : [{ l: 'Connection', v: d.offline ? '—' : 'Not Known' }, { l: 'Link', v: '—' }])
  ];
  const statBarHtml = `<div class="lk-stat-bar">${statItems.map(x => `<div class="lk-sb-item"><span class="dim small">${x.l}</span><b${x.cls ? ` class="${x.cls}"` : ''}>${x.v}</b></div>`).join('')}</div>`;

  const statsCardHtml = `<div class="card pad lk-stats-card" style="display:flex;flex-direction:column;justify-content:space-between;gap:10px;">` +
    `<div><div class="lk-sec-hd"><span class="lk-sec-ico"><svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2"><path d="M18 20V10M12 20V4M6 20v-6"/></svg></span><b>Device Statistics</b><span class="grow"></span><span class="dim small">${d.offline ? 'Offline' : when}</span></div>` +
    `<div class="lk-stat-graph">` +
      `<div class="lk-sg-wrap"><svg viewBox="0 0 ${gw} ${gh}" preserveAspectRatio="none" role="img" aria-label="Throughput pulse">` +
        `<line x1="0" y1="${gh - 6}" x2="${gw}" y2="${gh - 6}" stroke="rgba(128,128,128,.18)" stroke-width="1"/>` +
        `<line x1="0" y1="${Math.round(gh / 2)}" x2="${gw}" y2="${Math.round(gh / 2)}" stroke="rgba(128,128,128,.12)" stroke-dasharray="3 3" stroke-width="1"/>` +
        `${pulseBars}${rxA ? `<path d="${rxA}" fill="rgba(22,163,74,.14)"/>` : ''}${rxL ? `<path d="${rxL}" fill="none" stroke="#16a34a" stroke-width="2" vector-effect="non-scaling-stroke" stroke-linejoin="round"/>` : ''}${txL ? `<path d="${txL}" fill="none" stroke="#2563eb" stroke-width="1.8" vector-effect="non-scaling-stroke" stroke-linejoin="round"/>` : ''}` +
      `</svg></div>` +
      `${sigPct != null ? `<div class="lk-viz-bar"><div class="lk-viz-hd"><span class="dim small">Signal Quality (${sigWord})</span><b class="small">${d.sig} dBm</b></div><div class="lk-viz-tr"><i style="width:${sigPct}%;background:${sigTone}"></i></div></div>`
        : `<div class="lk-viz-bar"><div class="lk-viz-hd"><span class="dim small">Link Utilization</span><b class="small">${linkCapMbps ? linkUtilPct + '% of ' + Math.round(linkCapMbps) + 'M' : '—'}</b></div><div class="lk-viz-tr"><i style="width:${Math.max(linkUtilPct, !d.offline && linkCapMbps ? 4 : 0)}%;background:#2563eb"></i></div></div>`}` +
    `</div></div>` +
    `${statBarHtml}` +
  `</div>`;

  const tabView = devAna ? renderDevView(d, devAna, S.devTab || 'overview', liveHtml, actHtml, '', statsCardHtml) : '';
  const heroSub = [esc(d._c.kind) + (d._c.guess ? ' (guessed from its traffic)' : ''), d.ip ? esc(d.ip) : '', netOf(d).replace(/^ · /, ''), (d.node && !d.offline) ? 'on ' + esc(apName(d)) : ''].filter(Boolean).join(' · ');
  const heroStatusPill = `<span class="lk-live-pill${d.offline ? ' off' : ''}">● ${d.offline ? 'Offline' : 'Live'}</span>`;
  const heroSpeeds = d.offline || bare ? '' : `<span class="lk-hero-rates"><span>↓ <b>${rate(d.down_bps)}</b></span><span>↑ <b>${rate(d.up_bps)}</b></span></span>`;

  const heroLeftBlock = `<div class="lk-hero-left${isMob ? ' card pad' : ''}">
    <div class="lk-hero-top">
      <span class="bigico" style="border-radius:12px;">${devIcon(d, 28)}</span>
      <div class="lk-hero-titles">
        <h1>${esc(d._c.label)}</h1>
        <p class="lk-hero-sub">${heroSub}</p>
      </div>
    </div>
    <div class="lk-hero-meta">
      ${heroStatusPill}
      ${heroSpeeds}
      ${d.me ? '<span class="tag blu">This device</span>' : ''}${d.blocked ? '<span class="tag red">Blocked</span>' : ''}${(!d.offline && vpnDv(d)) ? `<span class="tag${vpnDv(d).tag.cls ? ' ' + vpnDv(d).tag.cls : ''}">${esc(vpnDv(d).tag.t)}</span>` : ''}
    </div>
    ${up ? `<p class="dim small mdl">${onMain(d) ? 'On the main router, not on this access point.' : 'On a cable here or on the main router. This access point can only tell for Wi-Fi.'}</p>` : ''}${mdLine(d.mdns)}
  </div>`;

  const heroTopoBlock = `<div class="lk-hero-topo${isMob ? ' card pad' : ''}">${heroTopoHtml}</div>`;

  const devCtlBlock = isOv ? `<div class="card pad devprivacy">
    <div class="lk-sec-hd"><span class="lk-sec-ico"><svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 0 1-4 0v-.09A1.65 1.65 0 0 0 9 19.4a1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 0 1 0-4h.09A1.65 1.65 0 0 0 4.6 9a1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33H9a1.65 1.65 0 0 0 1-1.51V3a2 2 0 0 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82V9c.26.6.85 1 1.51 1H21a2 2 0 0 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z"/></svg></span><b>Device Controls</b><span class="grow"></span>${d.me ? '' : `<button class="linkbtn blue small" data-act="apmark"${d.blocked ? ` aria-disabled="true" data-tip="${esc(AP_BLOCKED)}"` : ''}>Mark As Access Point</button>`}</div>
    <div class="lk-ctl-grid">
      <div class="lk-ctl-box">
        ${vpnCtl(d)}
      </div>
      <div class="lk-ctl-box">
        <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;">
          <div><b id="devPrivacyTitle">Privacy</b><div id="devPrivacyHelp" class="dim small">Privacy Mode</div></div>
          <label class="sw" style="flex-shrink:0;margin:0;"><input type="checkbox" role="switch" id="devPrivacy" aria-labelledby="devPrivacyTitle" aria-describedby="devPrivacyHelp"${d.private ? ' checked' : ''}${privacyPending.has(d.mac) ? ' disabled' : ''}><i aria-hidden="true"></i></label>
        </div>
        <button class="btn dng" data-act="erase_history"${privacyPending.has(d.mac) ? ' disabled' : ''}>Erase History</button>
      </div>
      <div class="lk-ctl-box">
        <div><b>Device Management</b><div class="dim small">${cap && left <= 0 ? 'Packet Capture Ready' : 'Capture, Label & Internet Access'}</div></div>
        <div class="lk-dm-grid">
          ${d.offline || up ? '<button class="btn" aria-disabled="true">Capture (30s)</button>' : `<button class="btn" data-act="capture" ${left > 0 || !canCap ? 'aria-disabled="true"' : ''}${canCap ? '' : ` data-tip="${esc(D.why('capture'))}"`}>${left > 0 ? `Capturing… ${left}s` : 'Capture (30s)'}</button>`}
          <button class="btn" data-act="rename">Rename Device</button>
          ${cap && left <= 0 ? `<a class="btn" data-dl href="api/x?op=pcap&mac=${encodeURIComponent(d.mac)}" download="${d.mac.replace(/:/g, '')}.pcap">Download</a>` : '<button class="btn" aria-disabled="true" title="Run Capture (30s) first">Download</button>'}
          ${canBlock || d.blocked ? `<button class="btn ${d.blocked ? '' : 'dng'}" data-act="${d.blocked ? 'unblock' : 'block'}">${d.blocked ? 'Unblock Internet' : 'Block Internet'}</button>`
            : apOff('block') ? ''
            : `<button class="btn" aria-disabled="true" data-tip="${esc(D.why('block'))}">Block Internet</button>`}
        </div>
      </div>
    </div>
  </div>` : '';

  box.innerHTML = `
    <style>
      .lk-dev-hero{display:grid;grid-template-columns:minmax(250px,.95fr) minmax(0,1.45fr);gap:16px 20px;align-items:center;padding:18px 20px;}
      .lk-hero-left{display:flex;flex-direction:column;gap:8px;min-width:0;}
      .lk-hero-top{display:flex;align-items:center;gap:12px;min-width:0;}
      .lk-hero-titles{min-width:0;flex:1;}
      .lk-hero-titles h1{margin:0;font-size:20px;line-height:1.2;font-weight:700;letter-spacing:-.02em;color:var(--t1);overflow-wrap:anywhere;}
      .lk-hero-sub{margin:3px 0 0;font-size:12.5px;color:var(--t3);overflow-wrap:anywhere;}
      .lk-hero-meta{display:flex;flex-wrap:wrap;align-items:center;gap:8px 12px;margin-top:2px;}
      .lk-live-pill{display:inline-flex;align-items:center;gap:5px;padding:4px 10px;border-radius:999px;font-weight:600;font-size:12px;background:rgba(22,163,74,.14);color:#16a34a;flex-shrink:0;}
      .lk-live-pill.off{background:rgba(128,128,128,.14);color:var(--t3);}
      .lk-hero-rates{display:inline-flex;align-items:center;gap:10px;font-size:12.5px;color:var(--t2);font-variant-numeric:tabular-nums;}
      .lk-hero-rates b{color:var(--t1);font-weight:600;}
      .lk-hero-topo{min-width:0;}
      .lk-htopo{display:flex;align-items:flex-start;gap:2px;width:100%;}
      .lk-htopo.wrap{flex-wrap:wrap;row-gap:12px;justify-content:center;}
      .lk-hn{flex:0 1 auto;min-width:64px;max-width:116px;padding:2px 3px;display:flex;flex-direction:column;align-items:center;text-align:center;gap:4px;background:transparent;border:0;overflow:hidden;}
      .lk-hn-ic{width:36px;height:36px;border-radius:10px;display:inline-flex;align-items:center;justify-content:center;background:var(--card,#fff);border:1px solid var(--line-2,rgba(128,128,128,.22));color:var(--t1);flex-shrink:0;box-shadow:0 1px 2px rgba(0,0,0,.04);}
      .lk-hn.on .lk-hn-ic{border-color:rgba(37,99,235,.45);box-shadow:0 0 0 3px rgba(37,99,235,.08);}
      .lk-hn-ic svg,.lk-hn-ic img{width:17px;height:17px;display:block;}
      .lk-hn-t{font-size:11px;font-weight:600;line-height:1.2;color:var(--t1);max-width:100%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;}
      .lk-hn-s{font-size:10px;line-height:1.2;color:var(--t3);max-width:100%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;}
      .lk-hw{position:relative;flex:1 1 26px;min-width:26px;height:20px;margin-top:8px;display:flex;align-items:center;justify-content:center;overflow:visible;}
      .lk-hw-ln{position:absolute;left:0;right:0;top:50%;transform:translateY(-50%);height:0;border-top:2px dashed rgba(128,128,128,.45);}
      .lk-hw.flow .lk-hw-ln{border-top-color:rgba(37,99,235,.55);}
      @keyframes lkDotH{0%{left:4%;opacity:0;}15%{opacity:1;}85%{opacity:1;}100%{left:96%;opacity:0;}}
      @keyframes lkDotHRev{0%{left:96%;opacity:0;}15%{opacity:1;}85%{opacity:1;}100%{left:4%;opacity:0;}}
      .lk-hw-dot{position:absolute;top:50%;transform:translate(-50%,-50%);width:6px;height:6px;border-radius:50%;background:#2563eb;box-shadow:0 0 6px rgba(37,99,235,.7);z-index:1;animation:lkDotH 1.5s linear infinite;pointer-events:none;}
      .lk-hw.rev .lk-hw-dot{animation-name:lkDotHRev;}
      .lk-hw-ms{position:relative;z-index:2;font-style:normal;font-size:9.5px;font-weight:600;line-height:1.15;color:var(--t1);background:var(--card,#fff);border:1px solid var(--line,rgba(128,128,128,.25));padding:2px 6px;border-radius:999px;white-space:nowrap;font-variant-numeric:tabular-nums;box-shadow:0 1px 2px rgba(0,0,0,.05);}
      .lk-mtopo{display:grid;grid-template-columns:minmax(0,1fr) clamp(78px,24vw,104px) minmax(0,1fr);align-items:start;row-gap:6px;width:100%;}
      .lk-mtopo > .lk-hn{flex:none;width:100%;max-width:none;min-width:0;padding:2px 2px;}
      .lk-mtopo > .lk-hw{margin-top:8px;min-width:0;width:100%;}
      .lk-mw-brow{grid-column:1 / -1;display:grid;grid-template-columns:inherit;align-items:center;}
      .lk-mw-v{position:relative;height:36px;display:flex;align-items:center;justify-content:center;}
      .lk-mw-vln{position:absolute;top:0;bottom:0;left:50%;transform:translateX(-50%);width:0;border-left:2px dashed rgba(128,128,128,.45);}
      .lk-mw-v.flow .lk-mw-vln{border-left-color:rgba(37,99,235,.55);}
      @keyframes lkDotV{0%{top:6%;opacity:0;}15%{opacity:1;}85%{opacity:1;}100%{top:94%;opacity:0;}}
      .lk-mw-vdot{position:absolute;left:50%;transform:translate(-50%,-50%);width:6px;height:6px;border-radius:50%;background:#2563eb;box-shadow:0 0 6px rgba(37,99,235,.7);z-index:1;animation:lkDotV 1.3s linear infinite;pointer-events:none;}
      .lk-ov-2x2{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:12px;margin-bottom:12px;align-items:stretch;}
      .lk-ov-row{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:12px;margin-bottom:12px;align-items:stretch;}
      @media(max-width:900px){.lk-ov-2x2,.lk-ov-row{grid-template-columns:1fr;}}
      .lk-ov-2x2>.card,.lk-ov-row>.card{margin:0!important;}
      .lk-sec-hd{display:flex;align-items:center;gap:8px;padding-bottom:8px;margin-bottom:10px;border-bottom:1px solid var(--line,rgba(128,128,128,.15));font-size:14px;}
      .lk-sec-ico{display:inline-flex;align-items:center;justify-content:center;width:24px;height:24px;border-radius:7px;background:rgba(37,99,235,.12);color:var(--blue,#2563eb);flex-shrink:0;}
      .lk-ctl-grid{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:10px;margin-top:4px;align-items:stretch;}
      @media(max-width:960px){.lk-ctl-grid{grid-template-columns:1fr;}}
      .lk-ctl-box{border:1px solid var(--line,rgba(128,128,128,.22));border-radius:10px;padding:12px;display:flex;flex-direction:column;justify-content:flex-start;gap:10px;background:rgba(128,128,128,.03);min-width:0;}
      .lk-ctl-box > .btn{margin-top:auto;}
      .lk-ctl-box .btn{width:100%;justify-content:center;text-align:center;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;padding:6px 8px;font-size:12px;}
      .lk-dm-grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:8px;margin-top:auto;}
      #detail .tblwrap{max-height:460px;overflow-y:auto;overflow-x:auto;}
      #detail .tblwrap thead th{position:sticky;top:0;z-index:2;background:var(--card,#fff);box-shadow:0 1px 0 var(--line,rgba(128,128,128,.18));}
      .lk-stat-graph{display:grid;gap:10px;}
      .lk-sg-wrap{height:92px;width:100%;overflow:hidden;}
      .lk-sg-wrap svg{display:block;width:100%;height:100%;}
      .lk-viz-bar{display:grid;gap:4px;}
      .lk-viz-hd{display:flex;justify-content:space-between;align-items:center;}
      .lk-viz-tr{height:6px;border-radius:99px;background:rgba(128,128,128,.18);overflow:hidden;}
      .lk-viz-tr i{display:block;height:100%;border-radius:99px;transition:width .25s;}
      .lk-stat-bar{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:8px;padding-top:10px;border-top:1px solid var(--line,rgba(128,128,128,.14));}
      .lk-sb-item{display:flex;flex-direction:column;gap:2px;min-width:0;}
      .lk-sb-item b{font-size:13.5px;font-weight:700;line-height:1.25;font-variant-numeric:tabular-nums;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;}
      .card.unow .upad,.card.unow .ulook,.card.unow .unote{padding-left:16px!important;padding-right:16px!important;}
      .card.unow .upad:last-child,.card.unow .ulook:last-child,.card.unow .unote:last-child{padding-bottom:14px!important;}
      @media(max-width:480px){
        .lk-stat-bar{grid-template-columns:repeat(2,minmax(0,1fr));}
      }
    </style>
    <button class="btn dback" data-back><svg viewBox="0 0 24 24" aria-hidden="true"><path d="m15 18-6-6 6-6"/></svg>Back to Client Devices</button>
    ${isMob ? `${heroLeftBlock}${topBar}${isOv ? heroTopoBlock : ''}` : `<div class="card lk-dev-hero">${heroLeftBlock}${heroTopoBlock}</div>${topBar}`}
    ${tabView}
    ${devCtlBlock}
    ${d.roams.length ? roamCard(d) : ''}`;
  const twAfter = box.querySelector('.tblwrap');
  if (twAfter) {
    if (sx) twAfter.scrollLeft = sx;
    if (prevTblTop) twAfter.scrollTop = prevTblTop;
  }
  if (!force) {
    window.scrollTo(prevWinX, prevWinY);
    if (scrollEl && prevElTop) scrollEl.scrollTop = prevElTop;
    requestAnimationFrame(() => {
      window.scrollTo(prevWinX, prevWinY);
      if (scrollEl && prevElTop) scrollEl.scrollTop = prevElTop;
      box.style.minHeight = '';
    });
  } else {
    box.style.minHeight = '';
  }
}

/* ---------- topology: fixed-size nodes on a tree, laid out to fit the width ---------- */
/* text that fits a width in the page font, ending in "…" when it doesn't (SVG text can't ellipsis itself) */
const fitTxt = (t, max, f) => { t = String(t); if (fitTxt.w(t, f) <= max) return t; while (t.length > 1 && fitTxt.w(t + '…', f) > max) t = t.slice(0, -1); return t.trimEnd() + '…'; };
fitTxt.w = (t, f) => { const c = fitTxt.c || (fitTxt.c = document.createElement('canvas').getContext('2d')); c.font = `${f} ${getComputedStyle(document.body).fontFamily}`; return c.measureText(t).width; };
function drawTopo() {
  const box = $('topoBox'), cw = Math.floor(box.clientWidth - (innerWidth <= 600 ? 24 : 40)); if (cw < 120 || !D) return;
  const NH = 44, G = 42, RG = 26, BUS = 46, R = 7, RW = 196, ACTIVE_BPS = 10e3;
  let NW = 158, links = '', badges = '', out = '';
  const now = performance.now() / 1000; // negative delays keep the moving dots in phase across redraws
  const fmtMs = v => num(v) ? (v < 1 ? v.toFixed(1) : v < 10 ? v.toFixed(1) : Math.round(v)) + ' ms' : '';
  const latPill = (x, y, txt) => {
    if (!txt) return;
    const w = Math.max(36, Math.round(fitTxt.w(txt, '600 9.5px ui-monospace,SFMono-Regular,Menlo,Consolas,monospace') + 12));
    badges += `<g class="tlat"><rect x="${Math.round(x - w / 2)}" y="${Math.round(y - 8)}" width="${w}" height="16" rx="8"/><text x="${Math.round(x)}" y="${Math.round(y)}">${esc(txt)}</text></g>`;
  };
  const isLiveItem = d => (d._t || 0) >= ACTIVE_BPS && (d._ap ? d._ap.state !== 'down' : !(d.offline || d.held));
  const byName = (a, b) => a._c.label.localeCompare(b._c.label) || a.mac.localeCompare(b.mac);
  // one group per radio band, then devices on a cable, then devices whose link is not known
  const groups = [['5', 'f5'], ['2.4', 'f24'], ['6', 'f5'], ['wired', 'fw'], ['unknown', 'fw']].map(([b, cls]) => { const r = D.radios.find(x => x.band === b);
    return { b, label: b === 'wired' ? 'Wired' : b === 'unknown' ? 'Other devices' : b + ' GHz radio', cls, r, glyph: r || BANDS.includes(b) ? ICON.radio : b === 'wired' ? ICON.eth : ICON.unknown,
      list: D.devices.filter(d => connOf(d) === b && !d.node).sort(byName) }; }).filter(g => g.r || g.list.length);
  // the access points the owner named (and the confirmed lookouts working as one), in one group: drawn like devices, a click
  // opens Settings › Access points. One that shares its devices has them under it (the map is then an indented tree).
  const live = liveAps(), apDevs = n => D.devices.filter(d => d.node === PM.nodeKey(n)).sort(byName);
  const apl = D.aps.map(n => { const on = live.includes(n), ds = on ? apDevs(n) : [];
    return { _c: { label: n.name }, _ap: n, _t: ds.reduce((s, d) => s + d._t, 0), mac: '', _devs: ds,
      _sub: on && n.state === 'ok' ? plural(ds.length, 'device') : n.state === 'ok' ? [n.ip, apLat(n)].filter(Boolean).join(', ') : PM.apState(n).t }; });
  if (apl.length) groups.unshift({ b: 'aps', label: 'Access points', cls: live.length ? 'f5' : '', glyph: ICON.ap, list: apl, aps: true });
  // an access point: the main router sits above it, and the devices that are on the main router hang off that, not off this box
  // (or, with the port to the main router unknown, the ones that are on a cable or over there). A long list folds
  // into one node that opens Devices: the main router usually has more devices than this box, and this is this box's map.
  const ap = D.ap, U = D.uplink || {}, upl = ap ? D.devices.filter(away).sort(byName) : [];
  const up = upl.length ? { b: 'up', label: AWAY(), cls: '', glyph: ICON.gw, n: upl.length, list: upl } : null, all = up ? [...groups, up] : groups;
  const upAct = up ? `data-upf tabindex="0" role="button" aria-label="${esc(`${up.label}, ${plural(up.n, 'device')}. Open in Devices`)}"` : '';
  const gsvg = inner => `<svg width="20" height="20" viewBox="0 0 24 24" class="li">${inner}</svg>`;
  const glyphFor = d => { const br = d._c.brand && BRAND[d._c.brand];
    return br ? (br.img ? `<image href="${br.img}" width="20" height="20"/>` : `<svg width="20" height="20" viewBox="0 0 24 24"><path d="${br.p}" style="fill:${br.c}"/></svg>`) : gsvg(ICON[d._c.ic] || ICON.unknown); };
  // node: x,y = top-left corner; long names end in an ellipsis instead of being cut mid-letter by the clip
  const node = (x, y, w, label, sub, glyph, mac, tail = '', act = '') => `<g class="node" ${mac ? `data-dev="${esc(mac)}" tabindex="0" role="button" aria-label="${esc(label + tail + ', ' + sub)}"` : act} transform="translate(${x} ${y})"><title>${esc(label + tail)}</title>
    <rect x=".5" y=".5" width="${w - 1}" height="${NH - 1}" rx="9"/><g transform="translate(11 12)">${glyph}</g>
    <svg x="40" width="${w - 48}" height="${NH}"><text y="19" class="nt">${esc(fitTxt(label, w - 48 - (tail ? fitTxt.w(tail, '500 12px') + 4 : 0), '500 12px') + tail)}</text><text y="33" class="ns">${esc(fitTxt(sub, w - 48, '400 11px'))}</text></svg></g>`;
  // rounded polyline through points
  const rp = pts => { let d = `M${pts[0][0]} ${pts[0][1]}`;
    for (let i = 1; i < pts.length - 1; i++) { const [x0, y0] = pts[i - 1], [x1, y1] = pts[i], [x2, y2] = pts[i + 1], a = Math.hypot(x1 - x0, y1 - y0), b = Math.hypot(x2 - x1, y2 - y1), q = Math.min(R, a / 2, b / 2);
      if (q > 0) d += ` L${x1 - (x1 - x0) / a * q} ${y1 - (y1 - y0) / a * q} Q${x1} ${y1} ${x1 + (x2 - x1) / b * q} ${y1 + (y2 - y1) / b * q}`; }
    const l = pts[pts.length - 1]; return d + ` L${l[0]} ${l[1]}`; };
  const flowSpeed = bps => bps > 50e6 ? .45 : bps > 5e6 ? .9 : bps > 2e5 ? 1.6 : 2.4;
  const link = (p, bps, cls, active) => {
    const live = active !== false && (bps || 0) >= ACTIVE_BPS;
    const sp = live ? flowSpeed(bps || 0) : 0;
    links += `<path class="link" d="${p}"/>${sp && cls ? `<path class="flow ${cls}" d="${p}" style="animation-duration:${sp}s;animation-delay:-${(now % sp).toFixed(3)}s"/>` : ''}`;
  };
  // a radio's devices: bus under the radio, continuous flow along trunk -> bus -> column drop -> device card
  const block = (g, bx, top, cols, dropX) => {
    const unit = NW + G, n = g.list.length, busY = top + 16, tx = c => bx + G / 2 + c * unit, used = Math.min(cols, n);
    if (!n) return top + RG;
    const gLive = g.list.some(isLiveItem), gSp = flowSpeed(g.bps || 0);
    link(`M${dropX} ${top} V${busY}`, g.bps, g.cls, gLive);
    if (used > 1 || dropX !== tx(0)) {
      const bx0 = Math.min(tx(0), dropX), bx1 = Math.max(dropX, tx(used - 1));
      links += `<path class="link" d="M${bx0} ${busY} H${bx1}"/>`;
      const axCols = [];
      for (let c = 0; c < used; c++) {
        for (let i = c; i < n; i += cols) { if (isLiveItem(g.list[i])) { axCols.push(c); break; } }
      }
      if (gLive && g.cls && axCols.length) {
        const minAx = tx(axCols[0]), maxAx = tx(axCols[axCols.length - 1]);
        if (minAx < dropX) links += `<path class="flow ${g.cls}" d="M${dropX} ${busY} H${minAx}" style="animation-duration:${gSp}s;animation-delay:-${(now % gSp).toFixed(3)}s"/>`;
        if (maxAx > dropX) links += `<path class="flow ${g.cls}" d="M${dropX} ${busY} H${maxAx}" style="animation-duration:${gSp}s;animation-delay:-${(now % gSp).toFixed(3)}s"/>`;
      }
    }
    g.list.forEach((d, i) => { const row = Math.floor(i / cols), c = i % cols, y = top + BUS + row * (NH + RG), yc = y + NH / 2;
      const dLive = isLiveItem(d);
      const colLastY = row ? yc - NH - RG : busY;
      link(rp([[tx(c), colLastY], [tx(c), yc], [tx(c) + G / 2, yc]]), d._t, d.down_bps > 50e6 ? 'fhot' : g.cls, dLive);
      const dLat = d._ap ? (num(d._ap.latency_ms) ? fmtMs(d._ap.latency_ms) : '') : fmtMs(d.latency_ms);
      if (dLat) latPill(tx(c), row ? y - RG / 2 : (busY + y) / 2, dLat);
      if (d._ap) { out += node(tx(c) + G / 2, y, NW, d._c.label, d._sub, gsvg(ICON.ap), null, '', `data-apgo="${esc(d._ap.id)}" tabindex="0" role="button" aria-label="${esc(`${d._c.label}, access point, ${d._sub}. Open its page`)}"`)
        .replace('class="node"', `class="node${d._ap.state === 'down' ? ' apdown' : ''}"`); return; }
      const at = away(d) ? (d.ip ? d.ip + ', ' : '') : d.held ? 'link unknown, ' : d.sig ? d.sig + ' dBm, ' : d.port ? d.port + ', ' : '';
      out += node(tx(c) + G / 2, y, NW, d._c.label, d.down_bps == null ? at.replace(/, $/, '') || 'no speed reading' : `${at}↓ ${mbps(d.down_bps)} Mbps`, glyphFor(d), d.mac, d.me ? ' (you)' : ''); });
    return top + BUS + Math.ceil(n / cols) * (NH + RG);
  };
  all.forEach(g => g.bps = g.list.reduce((s, d) => s + d._t, 0));
  // bridge mode: the line enters here from the provider; the router is one of the devices below
  const head = ap && !D.bridge ? ['Main router', [U.gateway_ip4, num(U.latency_ms) ? Math.round(U.latency_ms) + ' ms' : ''].filter(Boolean).join(', '), gsvg(ICON.gw)] : [ispName(), D.wan.ip4 || '', ispGlyph(20, true)];
  const self = [D.router.model || Box(), `${(ap && U.ip4) || D.router.lan_ip || ''}, ${localDevs().length} online`, gsvg(ap ? ICON.radio : ICON.gw)];
  const wanBps = (D.wan.down_bps || 0) + (D.wan.up_bps || 0);
  const rsub = g => g.r ? `Ch. ${g.r.channel}, ${g.r.width_mhz} MHz, ${g.list.length} online` : g === up ? plural(g.n, 'device')
    : g.aps ? `${g.list.filter(d => !['down', 'unknown'].includes(d._ap.state)).length} of ${g.list.length} answering` : `${g.list.length} online`;
  const GAP = 26, unit = NW + G, maxCols = Math.floor((cw - G / 2 - GAP * (all.length - 1)) / unit);
  let hgt;
  // an access point's devices under it: drawn under its node in the group, one level further in
  // A box plugged into another one (nodes[].parent) hangs off that one, a step further in, after its devices (three levels).
  const apTree = (g, top, gw) => {
    const keep = NW, key = a => PM.nodeKey(a._ap), has = new Set(g.list.map(key));
    const par = a => { const p = a._ap.parent; return p && p.node !== key(a) && has.has(p.node) ? p.node : null; };
    let yy = top + NH + RG;
    const done = new Set();
    const level = (pk, lvl, from) => {
      const x = 2 * G + (Math.min(lvl, 3) - 1) * G, tx = x - G / 2, w = Math.min(gw, cw - x), cols2 = Math.max(1, Math.floor((cw - x) / unit));
      const kids = g.list.filter(a => !done.has(a) && (pk ? par(a) === pk : !par(a)));
      kids.forEach(a => done.add(a));
      let prev = from;
      kids.forEach((a, i) => { const yc = yy + NH / 2, n = a._ap;
        link(rp([[tx, i ? prev - R : prev], [tx, yc], [x, yc]]), a._t, 'f5'); prev = yc;
        NW = cols2 === 1 ? Math.max(120, Math.min(300, cw - x - G)) : keep;
        out += node(x, yy, w, a._c.label, a._sub, gsvg(ICON.ap), null, '', `data-apgo="${esc(a._ap.id)}" tabindex="0" role="button" aria-label="${esc(`${a._c.label}, access point, ${a._sub}${a._ap.parent && pk ? `, plugged into ${(g.list.find(b => key(b) === pk) || {})._c.label}` : ''}. Open its page`)}"`)
          .replace('class="node"', `class="node${n.state === 'down' ? ' apdown' : ''}"`);
        const below = yy + NH;
        yy = a._devs.length ? block({ list: a._devs, bps: a._t, cls: 'f5' }, x, below, cols2, x + G / 2) : below + RG;
        // (a fourth level and deeper is drawn at the third, on the same trunk)
        if (g.list.some(b => par(b) === key(a) && !done.has(b))) level(key(a), lvl + 1, lvl >= 3 ? yc : below); });
    };
    level(null, 1, top + NH);
    // (parents that never reach a root: a ring the model let through; drawn at the first level)
    if (done.size < g.list.length) { const rest = g.list.filter(a => !done.has(a)); rest.forEach(a => { a._ap = { ...a._ap, parent: null }; }); level(null, 1, yy - RG); }
    NW = keep;
    return yy;
  };
  if (groups.length && maxCols >= all.length && cw >= 600 && !live.length) {
    // wide: radios side by side, spare columns go to the group with the most rows
    if (up && up.n > 6) up.list = [];
    all.forEach(g => g.cols = 1);
    for (let left = maxCols - all.length; left > 0; left--) {
      const g = all.filter(g => g.cols < g.list.length).sort((a, b) => Math.ceil(b.list.length / b.cols) - Math.ceil(a.list.length / a.cols))[0];
      if (!g) break; g.cols++;
    }
    const span = gs => gs.reduce((s, g) => s + g.cols * unit, 0) + GAP * (gs.length - 1), total = span(all);
    const TW = Math.min(280, Math.max(204, Math.ceil(Math.max(fitTxt.w(head[0], '500 12px'), fitTxt.w(self[0], '500 12px')) + 60)));
    let bx = Math.max(0, Math.round((cw - total - G / 2) / 2));
    // this box sits over its own groups, so the main router's devices clear it on the right
    const cx = up ? Math.round(bx + G + (span(groups) - G) / 2) : Math.round(cw / 2);
    out += node(cx - TW / 2, 1, TW, ...head) + node(cx - TW / 2, NH + 36, TW, ...self);
    link(`M${cx} ${NH + 1} V${NH + 36}`, wanBps, 'f5', wanBps >= ACTIVE_BPS);
    const wanLatTxt = fmtMs(ap && !D.bridge ? U.latency_ms : (D.wan.latency_ms && D.wan.latency_ms.isp));
    if (wanLatTxt) latPill(cx, NH + 18.5, wanLatTxt);
    const lanLatTxt = fmtMs(D.wan.latency_ms && D.wan.latency_ms.lan);
    const gy = 2 * NH + 36, ry = gy + 56; hgt = ry + NH;
    all.forEach(g => { const rcx = Math.round(bx + G + (g.cols * unit - G) / 2), my = (gy + ry) / 2, gLive = g.list.some(isLiveItem);
      if (g === up) link(rp([[cx + TW / 2, 1 + NH / 2], [rcx, 1 + NH / 2], [rcx, ry]]), 0, '', false);
      else {
        link(`M${cx} ${gy} C${cx} ${my + 8}, ${rcx} ${my - 8}, ${rcx} ${ry}`, g.bps, g.cls, gLive);
        if (lanLatTxt) latPill((cx + rcx) / 2, my, lanLatTxt);
      }
      out += node(rcx - RW / 2, ry, RW, g.label, rsub(g), gsvg(g.glyph), null, '', g.act || (g === up && !g.list.length ? upAct : ''));
      hgt = Math.max(hgt, block(g, bx, ry + NH, g.cols, rcx)); bx += g.cols * unit + GAP; });
  } else {
    // narrow: an indented tree, one level per step
    let cols = Math.max(1, Math.floor((cw - G) / unit));
    if (cols === 1) NW = Math.max(120, Math.min(300, cw - 2 * G));
    const gw = Math.min(cw - G, Math.max(NW, RW));
    let at = NH + RG + 14;   // top of this box's node; the main router's devices come first, under the main router
    if (up) { const t = NH + 1 + RG, yc = t + NH / 2; link(rp([[G / 2, NH + 1], [G / 2, yc], [G, yc]]), 0, '', false);   // always folded here: one row, then this box
      out += node(G, t, gw, up.label, rsub(up), gsvg(up.glyph), null, '', upAct); at = t + NH + RG + 10; }
    out += node(0, 1, NW, ...head) + node(0, at, NW, ...self);
    link(`M${up ? G / 2 : G} ${NH + 1} V${at}`, wanBps, 'f5', wanBps >= ACTIVE_BPS);
    const wanLatTxt = fmtMs(ap && !D.bridge ? U.latency_ms : (D.wan.latency_ms && D.wan.latency_ms.isp));
    if (wanLatTxt) latPill(up ? G / 2 : G, (NH + 1 + at) / 2, wanLatTxt);
    const lanLatTxt = fmtMs(D.wan.latency_ms && D.wan.latency_ms.lan);
    let y = at + NH, prev = y; hgt = y + RG;
    groups.forEach((g, i) => { const top = (i ? hgt : y + RG), yc = top + NH / 2, gLive = g.list.some(isLiveItem);
      link(rp([[G / 2, i ? prev - R : y], [G / 2, yc], [G, yc]]), g.bps, g.cls, gLive);
      if (lanLatTxt) latPill(G / 2, i ? (prev + top) / 2 : (y + top) / 2, lanLatTxt);
      prev = yc;
      out += node(G, top, gw, g.label, rsub(g), gsvg(g.glyph), null, '', g.act || '');
      hgt = Math.max(top + NH + RG, g.aps && live.length ? apTree(g, top, gw) : block(g, G, top + NH, cols, G + G / 2)); });
  }
  hgt = Math.ceil(hgt - RG + 2);
  const svg = $('topo'); svg.setAttribute('viewBox', `0 0 ${cw + 2} ${hgt}`); svg.setAttribute('width', cw + 2); svg.setAttribute('height', hgt);
  $('topoL').innerHTML = links;
  $('topoN').innerHTML = out;
  if ($('topoB')) $('topoB').innerHTML = badges;
  const me = D.devices.find(d => d.me); if (me) $('topoN').querySelector(`g[data-dev="${me.mac}"]`)?.classList.add('me');
  $('legW').hidden = !groups.some(g => g.cls === 'fw');
}

/* ---------- radios, flows, logs, settings ---------- */
/* Radios: a card per band, the coverage entry beside them, every Wi-Fi device underneath */
const dbm = d => `−${Math.abs(Math.round(d))}`, sigPos = d => Math.max(0, Math.min(1, (d + 90) / 60)), SIG_GOOD = -67;
const sigSt = d => d >= -55 ? ['ok', 'Excellent'] : d >= -67 ? ['ok', 'Good'] : d >= -75 ? ['slow', 'Weak'] : ['drop', 'Poor'];   // the same zones wifi.js uses
const rid = b => b === '5' ? 5 : b === '6' ? 6 : 2;
// channel map: which channels of the band a radio sits on, worked out from its channel and width
const CH5 = [[36, 40, 44, 48, 52, 56, 60, 64], [100, 104, 108, 112, 116, 120, 124, 128, 132, 136, 140, 144], [149, 153, 157, 161, 165]];
const CH24 = Array.from({ length: 13 }, (_, i) => i + 1);
const CH6 = [[1, 93], [97, 113], [117, 185], [189, 233]].map(([a, b]) => Array.from({ length: (b - a) / 4 + 1 }, (_, i) => a + 4 * i));
const chMhz = (b, c) => b === '5' ? 5000 + 5 * c : b === '6' ? 5950 + 5 * c : 2407 + 5 * c;
function chOn(r) {
  const ch = +r.channel, w = +r.width_mhz || 20;
  if (r.band === '6') { const g = CH6.find(x => x.includes(ch)); if (!g) return [ch]; const n = Math.min(g.length, w / 20), i = Math.floor(g.indexOf(ch) / n) * n; return g.slice(i, i + n); }
  if (r.band !== '5') { const lo = w >= 40 && ch > 7 ? ch - 6 : ch - 2, hi = w >= 40 && ch <= 7 ? ch + 6 : ch + 2; return CH24.filter(c => c >= lo && c <= hi); }
  const g = CH5.find(x => x.includes(ch)); if (!g) return [ch];
  const n = w / 20, i = Math.floor(g.indexOf(ch) / n) * n; return g.slice(i, i + n);
}
function chMap(r) {
  const five = r.band === '5', ch = +r.channel, on = chOn(r), groups = five ? CH5 : r.band === '6' ? CH6 : [CH24], mhz = c => chMhz(r.band, c);
  const cells = groups.map(g => `<div class="g" style="--n:${g.length}">${g.map(c => { const o = on.includes(c);
    return `<i class="c${o ? ' on' : ''}${o && c === on[0] ? ' f' : ''}${o && c === on[on.length - 1] ? ' l' : ''}${c === ch ? ' pri' : ''}" tabindex="0" data-tip="${esc(`<b>Channel ${c}</b> · ${mhz(c)} MHz<br>${c === ch ? 'Primary channel of this radio' : o ? `In use: part of the ${esc(r.width_mhz)} MHz channel` : 'Not used by this radio'}${five && c >= 52 && c <= 144 ? '<br>Shared with weather radar (DFS)' : ''}`)}"></i>`; }).join('')}</div>`).join('');
  const labs = groups.map(g => `<div class="g" style="--n:${g.length}">${g.map(c => `<span class="${c === ch ? 'pri' : ''}">${c === ch || (five ? [36, 52, 100, 116, 132, 149, 165].includes(c) && Math.abs(c - ch) > 4 : r.band === '6' ? c === g[0] && Math.abs(c - ch) > 8 : true) ? c : ''}</span>`).join('')}</div>`).join('');
  return `<div class="spec" role="img" aria-label="Channels ${on[0]} to ${on[on.length - 1]} in use, primary channel ${esc(r.channel)}">${cells}</div><div class="specl" aria-hidden="true">${labs}</div>`;
}
function drawRadioBands() {
  const TH = [0, 5, 10, 15, 20, 25, 35], LB = ['0%', '5%', '10%', '15%', '20%', '25%', '35%+'], devs = ownWifi(), none = !D.radios.length;
  $('rCov').hidden = none; $('rDevs').closest('.card2').hidden = none && !D.apRadios.length;
  if (none && D.apRadios.length) return put('rBands', `<div class="card2" style="grid-column:1 / -1"><div class="th"><h2>Wi-Fi radios</h2></div><p class="note" style="margin:0">This ${BOX()} has no Wi-Fi of its own; showing your access points.</p></div>`);
  if (none) return put('rBands', `<div class="card2" style="grid-column:1 / 3"><div class="th"><h2>Wi-Fi radios</h2></div><div class="wait"><div class="xbig">${D.has('wifi') ? 'No radios reported' : 'Not available'}</div><div class="sub">${D.has('wifi') ? `The ${BOX()} did not list any Wi-Fi radios.` : esc(D.why('wifi'))}</div></div></div>`);
  put('rBands', D.radios.map(r => { const b = r.band, ds = devs.filter(d => d.band === b), ws = ds.filter(d => d.sig), avg = ws.length ? Math.round(ws.reduce((s, d) => s + d.sig, 0) / ws.length) : null;
    const dn = ds.reduce((s, d) => s + (d.down_bps || 0), 0), up = ds.reduce((s, d) => s + (d.up_bps || 0), 0), on = chOn(r), opts = widths(b, r), mhz = r.freq_mhz || chMhz(b, r.channel);
    const far = ws.filter(d => d.sig <= -70).length, bad = ds.filter(d => (d.retry || 0) >= 10).sort((x, y) => y.retry - x.retry);
    const ret = LB.map(l => `<span class="h">${l}</span>`).join('') + TH.map((t, i) => { const a = ds.filter(d => (d.retry || 0) >= t && (i === 6 || (d.retry || 0) < TH[i + 1])), cls = i >= 5 ? ' d' : i >= 2 ? ' s' : '', show = a.slice(0, a.length > 8 ? 7 : 8);
      return `<span class="c${a.length ? ' on' : ''}${cls}" role="img" aria-label="${LB[i]} retries: ${plural(a.length, 'device')}">${show.map(d => `<i tabindex="0" data-tip="${esc(`<b>${esc(d._c.label)}</b><br>${(d.retry || 0).toFixed(1)}% of packets resent`)}"></i>`).join('')}${a.length > show.length ? `<span style="font-size:8px">+${a.length - show.length}</span>` : ''}</span>`; }).join('');
    return `<div class="card2 bandc${b === '5' ? '' : ' b24'}" role="group" aria-label="${b} GHz radio">
      <div class="th"><span class="bsq" aria-hidden="true">${svgI('radio', 16)}</span><h2>${b} GHz</h2><span class="note sen"${r.bss.length > 1 ? ` tabindex="0" data-tip="${esc(r.bss.map(x => esc(x.ssid || 'hidden')).join(', '))}"` : ''}>${esc(r.ssid)}${r.bss.length > 1 ? ` +${r.bss.length - 1}` : ''}</span>
        <div class="r"><span class="wsel" role="img" aria-label="Channel width ${esc(r.width_mhz)} MHz" tabindex="0" data-tip="Channel width in use: ${esc(r.width_mhz)} MHz. Wider is faster up close; narrower reaches further and dodges neighbours.">${opts.map(v => `<span class="${v === +r.width_mhz ? 'on' : ''}">${v}</span>`).join('')}<span style="padding-left:2px">MHz</span></span></div></div>
      <div class="st6">
        <div tabindex="0" data-tip="Primary channel ${esc(r.channel)}, centred on ${mhz} MHz"><span class="k">Channel</span><span class="v">${esc(r.channel)}</span></div>
        <div><span class="k">Width</span><span class="v">${esc(r.width_mhz)}<small>MHz</small></span></div>
        <div tabindex="0" data-tip="Transmit power the radio is set to${r.txpower_dbm != null ? `: ${esc(r.txpower_dbm)} dBm, about ${Math.round(Math.pow(10, r.txpower_dbm / 10))} mW` : ''}"><span class="k">Power</span><span class="v">${r.txpower_dbm != null ? `${esc(r.txpower_dbm)}<small>dBm</small>` : '—'}</span></div>
        <div><span class="k">Devices</span><span class="v">${ds.length}</span></div>
        <div tabindex="0" data-tip="${avg == null ? 'No device is connected on this band' : `Average of ${plural(ws.length, 'device')}: ${sigSt(avg)[1]}${far ? `. ${far} ${far > 1 ? 'are' : 'is'} far from the ${BOX()} (−70 dBm or weaker)` : ''}`}"><span class="k">Avg signal</span><span class="v">${avg == null ? '—' : `${dbm(avg)}<small>dBm</small>${SI(sigSt(avg)[0])}<span class="sr">${sigSt(avg)[1]}</span>`}</span></div>
        <div tabindex="0" data-tip="↓ ${mbps(dn)} Mbps to devices, ↑ ${mbps(up)} Mbps from them"><span class="k">Traffic now</span><span class="v">${mbps(dn + up)}<small>Mbps</small></span></div>
      </div>
      <div class="sec"><div class="k"><span>Channel map</span><span class="legend"><span class="lg"><i class="sq2" style="background:color-mix(in srgb, var(--bc) 32%, var(--tile))"></i>In use, ${on[0]}–${on[on.length - 1]}</span><span class="lg"><i class="sq2" style="background:var(--bc)"></i>Primary</span></span></div>
        ${chMap(r)}<button class="linkbtn blue chlink" data-go="channels" data-band="${b}">See the channels nearby</button></div>
      <div class="sec grow"><div class="k"><span>Signal by device</span><span class="legend">${far ? `<span class="lg"><i class="weak"></i>${far} far from the ${BOX()}</span>` : ws.length ? `<span class="lg">${SI('ok')}all in range</span>` : ''}</span></div>
        <div class="swarm" id="rSw${rid(b)}"><div class="far"><span>Far, below −70</span></div><div class="ax"></div></div>
        <div class="sticks" id="rSt${rid(b)}" aria-hidden="true"></div></div>
      <div class="sec"><div class="k"><span>Retries by device</span><span class="note" tabindex="0" data-tip="Share of packets the radio had to send again. One dot per device. High retries with a good signal point to interference, not distance.">${!D.has('wifi_retries') ? 'not measured here' : !ds.length ? 'Nothing connected.' : bad.length ? `${esc(bad[0]._c.label)} resends ${Math.round(bad[0].retry)}%` : 'all under 10%'}</span></div>
        <div class="rgrid">${ret}</div></div>
    </div>`; }).join(''));
  drawRadioSwarms();
}
function drawRadioSwarms() {
  // one marker per device on a dBm axis; markers that would collide stack upwards. Both cards get the taller card's height.
  const plans = D.radios.map(r => { const b = r.band, tr = $('rSw' + rid(b)), TW = tr && tr.clientWidth; if (!TW) return null;
    const dia = innerWidth <= 760 ? 24 : 28, PAD = dia / 2 + 2, GAP = dia + 4, px = s => PAD + sigPos(s) * (TW - 2 * PAD), end = [];
    const pts = ownWifi().filter(d => d.band === b && d.sig).sort((x, y) => x.sig - y.sig || x.mac.localeCompare(y.mac)).map(d => { const x = px(d.sig); let l = 0; while (end[l] != null && x - end[l] < GAP) l++; end[l] = x; return { d, x, l }; });
    return { b, tr, TW, GAP, px, pts, lanes: Math.max(1, end.length) }; }).filter(Boolean);
  const stack = innerWidth > 760, lanesAll = Math.max(1, ...plans.map(p => p.lanes));
  plans.forEach(({ b, tr, TW, GAP, px, pts, lanes }) => {
    const ph = `${TW}|${lanesAll}|` + pts.map(({ d, x, l }) => { const far = d.sig <= -70, lb = esc(d._c.label);
      return `<button class="pt${far ? ' weak' : ''}${d.me ? ' me' : ''}" style="left:${x.toFixed(1)}px;bottom:${8 + l * GAP}px" data-dev="${esc(d.mac)}" data-tip="${esc(`<b>${lb}</b>${d.me ? ' (you)' : ''}<br>${d.sig} dBm, ${sigSt(d.sig)[1].toLowerCase()}${far ? `<br>Far from the ${BOX()}` : ''}`)}" aria-label="${lb}, ${d.sig} dBm${far ? `, far from the ${BOX()}` : ''}">${devIcon(d, 14)}</button>`; }).join('');
    if (tr.__h === ph && tr.querySelector('.far')) return;
    const act = document.activeElement, fm = act && act.parentNode === tr ? act.dataset.dev : null;
    tr.__h = ph; tr.querySelectorAll('.pt').forEach(x => x.remove()); tr.insertAdjacentHTML('beforeend', ph.slice(ph.lastIndexOf('|') + 1));
    if (fm) [...tr.querySelectorAll('.pt')].find(x => x.dataset.dev === fm)?.focus({ preventScroll: true });
    tr.style.minHeight = ((stack ? lanesAll : lanes) * GAP + 28) + 'px'; tr.querySelector('.far').style.width = px(-70) + 'px';
    $('rSt' + rid(b)).innerHTML = [-90, -80, -70, -60, -50, -40, -30].map(s => `<span class="${s === -70 ? 'cur' : ''}" style="left:${px(s)}px">${s === -90 ? 'Weaker' : s === -30 ? 'Stronger' : String(s).replace('-', '−')}</span>`).join(''); });
}
// coverage entry: the saved room readings, the same numbers and rule as the coverage page (wifi.js keeps them)
let covAt = 0;
function drawRadioCov() {
  const el = $('rCov'), WF = window.LK_WIFI, wd = WF && WF.data(), ins = window.LOOKOUT_KIT;
  if (WF && Date.now() - covAt > 30000) { covAt = Date.now(); WF.load().then(() => { if (D && S.view === 'radios') keep(drawRadioCov); }); }
  const rd = (r, k) => r.r && r.r[k] && r.r[k].sig ? r.r[k] : null;
  const R = (wd && Array.isArray(wd.rooms) ? wd.rooms : []).filter(r => r && r.n).map(r => ({ n: r.n, a: rd(r, '5'), b: rd(r, '2.4') }));
  const done = R.filter(r => r.a || r.b), n5 = R.filter(r => r.a).length, good5 = R.filter(r => r.a && r.a.sig >= SIG_GOOD).length, todo = R.length - done.length;
  const best = r => Math.max(r.a ? r.a.sig : -99, r.b ? r.b.sig : -99), worst = done.filter(r => !(r.a && r.a.sig >= SIG_GOOD)).sort((x, y) => best(x) - best(y))[0];
  const key = JSON.stringify([!!wd, R, el.clientWidth, el.clientHeight]);
  if (el.__k === key) return; el.__k = key;
  el.innerHTML = `<div class="th"><h2>Coverage by room</h2>${done.length ? `<span class="note" tabindex="0" data-tip="Blue is 5 GHz (faster), orange is 2.4 GHz (reaches further). The dashed line is ${dbm(SIG_GOOD)} dBm: above it is good for video calls.">${plural(done.length, 'room')} measured${todo ? `, ${todo} to go` : ''}</span>` : ''}</div>
    ${done.length && ins ? `<div class="xstat"><div class="xbig">${good5} of ${n5}</div><div class="sub">${n5 === 1 ? 'room gets' : 'rooms get'} a good 5 GHz signal</div></div>
      <div class="pcols rooms fill" id="rRooms"></div>
      ${worst ? `<div class="inset xr">${ins.si(worst.a && worst.a.sig < -75 && !(worst.b && worst.b.sig >= SIG_GOOD) ? 'drop' : 'slow', 18)}<div><b>${esc(worst.n)}</b><small>${worst.a ? `5 GHz is weak here, ${dbm(worst.a.sig)} dBm` : `Only measured on 2.4 GHz, ${dbm(worst.b.sig)} dBm`}${worst.b && worst.b.sig >= SIG_GOOD ? `. 2.4 GHz is steadier at ${dbm(worst.b.sig)} dBm.` : '.'}</small></div></div>` : ''}`
    : `<div class="wait" style="flex:1; align-content:center">${wd ? `<div class="xbig">${R.length ? 'Nothing measured yet' : 'No rooms yet'}</div>` : ''}<div class="sub">Walk to each room with your phone and the ${BOX()} records how strongly it hears it. You get a bar per room and advice for the weak ones.</div></div>`}
    <button class="btn2 end" data-go="wifi">Measure coverage by room</button>`;
  if (done.length) ins.pcols($('rRooms'), R.map(r => { const k2 = r.a && r.a.sig >= SIG_GOOD ? 'ok' : best(r) >= SIG_GOOD ? 'slow' : (r.a || r.b) ? sigSt(best(r))[0] : 'off';
    return { pair: [{ v: r.a ? sigPos(r.a.sig) : null, c: 'var(--cat-1)' }, { v: r.b ? sigPos(r.b.sig) : null, c: 'var(--cat-2)' }], ico: ins.si(k2, 14), lb: esc(r.n),
      tip: `<b>${esc(r.n)}</b><br>5 GHz ${r.a ? `${dbm(r.a.sig)} dBm, ${sigSt(r.a.sig)[1]}${r.a.link ? `, ${esc(r.a.link)} Mbps` : ''}${r.a.rt != null ? `, ${esc(r.a.rt)}% resent` : ''}` : 'not measured'}<br>2.4 GHz ${r.b ? `${dbm(r.b.sig)} dBm, ${sigSt(r.b.sig)[1]}` : 'not measured'}` }; }), { thr: sigPos(SIG_GOOD), thrLb: dbm(SIG_GOOD) });
}
/* the access points that share their devices: each one's radios (channel, width, how busy the channel is, how many
   devices); one whose list failed says why in one line. The devices themselves are in the table below, by access point. */
function drawRadioAps() {
  const l = liveAps().concat(feedAps().filter(n => !liveAps().includes(n) && n.state !== 'unknown')), el = $('rAps');
  el.hidden = !l.length; if (!l.length) return put(el, '');
  put(el, `<div class="th"><h2>Access points</h2><span class="note">${plural(D.devices.filter(d => d.node).length, 'device')} on ${plural(liveAps().length, 'access point')}</span><div class="r"><button class="btn2 ghost" data-apgo="" aria-label="Open Access points">Open</button></div></div>`
    + `<div class="apgrid">${l.map(n => { const rs = D.apRadios.filter(r => r.node === PM.nodeKey(n)).sort((a, b) => BANDS.indexOf(a.band) - BANDS.indexOf(b.band)), ds = D.devices.filter(d => d.node === PM.nodeKey(n)), f = PM.apFeed(n) || PM.apState(n);
      const held = ds.filter(d => d.held).length;
      return `<div class="apb" role="group" aria-label="${esc(n.name)}"><div class="aph"><span class="sq">${svgI('ap', 16)}</span><span class="apn"><b><a class="apl" href="#" data-apgo="${esc(n.id)}">${esc(n.name)}</a></b><small class="itx">${gl(f.k)}<span>${esc(f.t)}</span></small></span></div>`
        + (() => { const known = new Set(rs.map(x => x.id)); return rs.map(r => { const oneBand = rs.filter(x => x.band === r.band).length === 1;
          const on = ds.filter(d => d.radio === r.id || (oneBand && (!d.radio || !known.has(d.radio)) && d.link === 'wifi' && d.band === r.band)).length, bp = r.busy_pct, bk = bp != null && bp >= 70 ? 'slow' : 'viz';   // (as on the Access points page: amber only when devices wait to talk)
          return `<div class="apr"><div class="k"><span><b>${r.band} GHz</b> · channel ${esc(r.channel)}${r.width_mhz ? ` · ${esc(r.width_mhz)} MHz` : ''}</span><span class="note">${plural(on, 'device')}</span></div>`
            + (bp == null ? '' : `<div class="busy" tabindex="0" data-tip="${esc(`Channel busy ${bp}% of the time: this access point's own traffic, its neighbours' and interference. Above 70% devices wait to talk.`)}"><span class="bar" role="img" aria-label="Channel busy ${bp}%"><b style="width:${Math.max(1, bp)}%;background:var(--${bk})"></b></span><span class="bk">Channel busy ${bp}%</span></div>`)
            + '</div>'; }).join(''); })()
        + (held ? `<p class="note">${plural(held, 'device')} offline since it stopped answering</p>` : '') + '</div>'; }).join('')}</div>`);
}
// a group heading's counts on the Wi-Fi page: weak devices and today's moves, the same numbers as the access point's own page
const grpNote = id => { const ds = wifiDevs().filter(d => (d.node || 'self') === id), w = ds.filter(d => d.sig && d.sig < SIG_GOOD).length, r = D.roaming && D.roaming.nodes.find(n => n.id === id);
  const p = [plural(ds.length, 'device'), w ? `${w} weak` : '', r && (r.moves_in || r.moves_out) ? `${r.moves_in} in, ${r.moves_out} out today` : ''].filter(Boolean);
  return `<span class="gn">${p.join(' · ')}</span>`; };
function drawRadioDevs() {
  const UP = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 20V5M5.5 11 12 4.5l6.5 6.5"/></svg>', DN = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 4v15M5.5 13l6.5 6.5 6.5-6.5"/></svg>';
  const all = wifiDevs(), bands = D.radios.map(x => x.band);
  if (S.rband !== 'all' && !bands.includes(S.rband)) S.rband = 'all';
  put('rChips', [['all', 'All', all.length], ...bands.map(b => [b, b + ' GHz', all.filter(d => d.band === b).length])].map(([k, l, n]) => `<button class="chip${S.rband === k ? ' on' : ''}" data-rb="${k}" aria-pressed="${S.rband === k}">${l} <span style="opacity:.6; font-weight:400">${n}</span></button>`).join(''));
  // with access points that share their devices: this box's first, then each one's, under its name
  const where = d => d.node ? 1 + Math.max(0, D.aps.findIndex(n => PM.nodeKey(n) === d.node)) : 0, grouped = all.some(d => d.node);
  const list = all.filter(d => S.rband === 'all' || d.band === S.rband).sort((a, b) => where(a) - where(b) || (a.band === b.band ? 0 : a.band === '5' ? -1 : 1) || b._t - a._t || (b.sig || -99) - (a.sig || -99) || a.mac.localeCompare(b.mac));
  const rate = v => v == null ? '<span class="idle">—</span>' : v < 8e4 ? `<span class="idle">${v > 0 ? '<0.1' : '0'}</span>` : mbps(v);
  put('rDevs', `<div class="hd"><span>Device</span><span>Band</span><span>Signal</span><span>Link speed</span><span>Retries</span><span class="rt">Traffic now, Mbps</span></div>` + (list.map((d, i) => { const [k, w] = d.sig ? sigSt(d.sig) : ['off', d.held ? 'Offline' : 'No reading'], rt = d.retry || 0, rk = rt >= 25 ? 'drop' : rt >= 10 ? 'slow' : 'ok', lb = esc(d._c.label);
    const tag = `<span class="btag${d.band === '5' ? '' : ' b24'}"><i></i>${d.band} GHz</span>`;
    const head = grouped && (!i || where(list[i - 1]) !== where(d)) ? `<div class="grp"><a class="apl" href="#" data-apgo="${esc(d.node || (D.ap ? '' : 'self'))}">${d.node ? esc(apName(d)) : 'This ' + BOX()}</a>${grpNote(d.node || 'self')}</div>` : '';
    return `${head}<button class="dr" data-dev="${esc(d.mac)}" aria-label="${lb}, ${d.band} GHz, ${d.sig ? d.sig + ' dBm, ' : ''}${w}. Open in Devices.">
      <span class="nm"><span class="ic">${devIcon(d, 16)}</span><span class="nmt"><b>${lb}</b>${d.me ? '<i class="you">You</i>' : ''}${tag}</span></span>
      ${tag}
      <span class="sg"><span class="bar"><b style="width:${d.sig ? sigPos(d.sig) * 100 : 0}%;background:var(--${k === 'ok' ? 'viz' : k});${d.sig ? '' : 'min-width:0'}"></b></span><span class="n">${d.sig ? `${dbm(d.sig)} <span class="u">dBm</span>` : '—'}</span><span class="w">${d.sig && k !== 'ok' ? SI(k).replace('class="si"', 'class="si" style="width:12px;height:12px"') : ''}${k === 'ok' ? '' : w}</span></span>
      <span class="lk" data-tip="The rate the ${BOX()} is sending to this device at">${d.tx_bps ? `${Math.round(d.tx_bps / 1e6)} <span class="u">Mbps</span>` : '—'}</span>
      <span class="rtc"><span class="bar"><b style="width:${Math.min(100, rt / 35 * 100)}%;background:var(--${rk});${rt ? '' : 'min-width:0'}"></b></span><span class="n${rt ? '' : ' idle'}">${rt ? rt.toFixed(1) + '%' : '0%'}</span></span>
      <span class="rt"><span class="dn">${DN}${rate(d.down_bps)}</span><span class="up">${UP}${rate(d.up_bps)}</span></span>
      <span class="ex">${d.tx_bps ? `${Math.round(d.tx_bps / 1e6)} Mbps link · ` : ''}${rt ? rt.toFixed(1) + '% resent' : 'no retries'}</span></button>`; }).join('') || `<span class="note" style="padding:var(--s3) 0">Nothing is connected on ${S.rband === 'all' ? 'Wi-Fi' : S.rband + ' GHz'}.</span>`));
}
/* today's moves between this box and the access points that share their devices: in and out of each, and the devices
   that move most (the ones that hear two access points about as well may keep switching between them) */
function drawRadioRoam() {
  const R = D.roaming, el = $('rRoam');
  el.hidden = !R; if (!R) return put(el, '');
  const nodes = R.nodes.filter(n => n.id === 'self' || D.nodeById[n.id]);
  const who = e => { const d = D.byMac[e.mac]; return d ? `<span class="ic">${devIcon(d, 16)}</span><b>${esc(d._c.label)}</b>` : `<span class="ic">${svgI('unknown', 16)}</span><b class="mono sen">${esc(e.mac)}</b>`; };
  const body = !R.moves ? `<p class="note rmnone">No device moved between access points today. Moves show up here when a phone or laptop switches to another access point.</p>`
    : `<div class="rmgrid"><div class="rmcol"><h3>By access point</h3>${nodes.map(n => `<div class="rmrow"><b>${esc(nodeNm(n.id, true))}</b><span class="note">${n.moves_in} in · ${n.moves_out} out</span></div>`).join('')}</div>
      <div class="rmcol"><h3>Most moves</h3>${R.top.map(e => `<button class="rmdev" data-dev="${esc(e.mac)}" aria-label="${esc((D.byMac[e.mac] || {})._c?.label || e.mac)}: ${plural(e.moves, 'move')} today. Open in Devices."><span class="rmn">${who(e)}<span class="note">${plural(e.moves, 'move')}</span></span><small>Between ${esc(andList(e.between.map(id => nodeNm(id))))}${e.similar ? '. It hears both about equally well, so it may keep switching.' : ''}</small></button>`).join('')
        || '<p class="note">No device moved more than twice.</p>'}</div></div>`;
  put(el, `<div class="th"><h2>Moves between access points</h2><span class="note">${R.moves ? plural(R.moves, 'move') + ' today' : 'Today'}</span></div>${body}`);
}
function drawRadios() { drawRadioBands(); drawRadioCov(); drawRadioAps(); drawRadioRoam(); drawRadioDevs(); }
let seenFlows = null;
function drawFlows() {
  if (!D) return;
  const supported = D.has('flows'), table = $('log').closest('table');
  $('flowFilters').hidden = !supported;
  if (!supported) { put('log', `<tr><td colspan="6" class="dim">${esc(D.why('flows'))}</td></tr>`); return; }
  const feed = D.feed.slice().reverse().filter(r => !FAV_IGNORE_RE.test(r[2] || '')), ip2 = new Map(D.devices.map(d => [d.ip || d.mac, d])), fb = D.has('flow_bytes');
  const select = $('flowProto'), protocol = select.value, query = $('flowQ').value;
  if (document.activeElement !== select) {
    const protocols = [...new Set([...feed.map(r => String(r[3] ?? '').toLowerCase()), protocol].filter(Boolean))].sort();
    if (put(select, '<option value="">All protocols</option>' + protocols.map(p => `<option value="${esc(p)}">${esc(p.toUpperCase())}</option>`).join(''))) select.value = protocol;
  }
  const f = PM.filterFlows(feed, query, protocol, source => ip2.get(source)?._c.label);
  $('flowData').dataset.tip = fb ? '' : D.why('flow_bytes'); if (fb) $('flowData').removeAttribute('tabindex'); else $('flowData').tabIndex = 0;
  put('log', f.map(r => { const d = ip2.get(r[1]), k = r.join('|'), ic = r[6] ? appTile(r[6], 14, 'mini') : domTile(r[2], 14, 'mini');
    return `<tr class="${seenFlows && !seenFlows.has(k) ? 'new' : ''}"><td class="dim nowrap">${clock(r[0])}</td><td class="nowrap">${d ? `<button class="linkbtn" data-dev="${esc(d.mac)}"><span class="inl">${devIcon(d, 14)}${esc(d._c.label)}</span></button>` : esc(r[1])}</td><td class="brk"><span class="inl">${ic}<span>${esc(r[2])}</span></span></td><td><span class="tag">${esc(r[3]).toUpperCase()}</span></td><td class="r muted">${esc(r[4])}</td><td class="r nowrap">${fb && num(r[5]) ? bytes(r[5]) : '<span class="dim">—</span>'}</td></tr>`; }).join('')
    || (query.trim() || protocol
      ? '<tr><td colspan="6"><div class="flowempty"><b role="status">No matching connections</b><span>Try a different search or protocol.</span><button type="button" class="btn" id="flowClear">Clear filters</button></div></td></tr>'
      : '<tr><td colspan="6" class="dim">New connections show up here as devices open them.</td></tr>'));
  table.classList.toggle('nodata', !(fb && feed.some(r => num(r[5]))));
  seenFlows = new Set(feed.map(r => r.join('|')));
}
/* ---------- Logs: Events (newest 200, MACs in the text shown as device names) as a filtered list ---------- */
const LG = { f: 'all', q: '', pane: 'day', key: '' };
const isCrash = e => e.who === 'router' && e.kind === 'crash';
const FILTERS = [['all', 'All', () => true], ['crash', 'Crashes', e => e.kind === 'crash'], ['warn', 'Warnings', e => e.kind === 'warn'],
  ['router', () => Box(), e => e.who === 'router' && e.kind !== 'crash'], ['conn', 'Joins and leaves', e => e.kind === 'join' || e.kind === 'leave' || e.kind === 'ip' || e.kind === 'roam']];
const KIND = { crash: ['drop', 'Crash', 'red'], warn: ['slow', 'Warning', 'yel'], reboot: ['off', 'Restart', ''], ssh: ['slow', 'SSH', 'red'], fw: ['slow', 'Firmware', 'red'], wan: ['drop', '', ''] };
const KSR = { join: 'Joined', leave: 'Left', ip: 'Address', wan: 'Outage', ap: 'Access point', lookout: 'Other lookout', roam: 'Moved' };
// a MAC in an event's text or as its who: the device's name, else the access point's (it left the device list)
const macName = m => D.byMac[m]?._c?.label || D.nodeByMac?.[m]?.name || null;
const names = t => String(t).replace(/\b([0-9a-f]{2}:){5}[0-9a-f]{2}\b/gi, m => macName(m.toLowerCase()) || m);
const whoName = e => e.who === 'router' ? (D.router.model || Box()) : macName(e.who) || e.who;
/* a crash entry reads "<what happened>. Kernel crash in <where>[, function <fn>]. [Just before: <what the Wi-Fi was doing>.]" (collector.lua);
   each part gets its own line, and anything that does not parse is shown as written */
function crashParts(text) {
  const m = /^(.*?\.)\s+(.*)$/.exec(text), head = m ? m[1] : text; let rest = m ? m[2] : '';
  const c = /(?:Kernel )?crash in (?:the )?(.+?)(?:, function ([\w.]+))?\.(?:\s|$)/i.exec(rest), jb = /Just before: (.+?)\.?$/i.exec(rest);
  if (jb) rest = rest.replace(jb[0], ''); if (c) rest = rest.replace(c[0], '');
  return { head, where: c && c[1], fn: c && c[2], before: jb && jb[1], rest: rest.trim() };
}
const evList = () => D.events.slice().reverse().slice(0, 200);
const evShown = () => { const f = FILTERS.find(x => x[0] === LG.f)[2], s = LG.q.trim().toLowerCase();
  return evList().filter(e => f(e) && (!s || (whoName(e) + ' ' + names(e.text) + ' ' + ((KIND[e.kind] || [])[1] || '')).toLowerCase().includes(s))); };
function setPane(p) { LG.pane = p; $('lg2').dataset.pane = p; document.querySelectorAll('#v-logs .ptabs button').forEach(b => { const on = b.dataset.pane === p; b.classList.toggle('on', on); b.setAttribute('aria-selected', on); }); }
function drawEvents() {
  const lf = window.LK && window.LK.logsFilter;   // set by Home's crash links: open on that filter, once
  if (lf) { window.LK.logsFilter = null; if (FILTERS.some(f => f[0] === lf)) { LG.f = lf; LG.q = $('eQ').value = ''; setPane('ev'); } }
  const all = evList(), ev = evShown(), c24 = crashList().length;   // the Crashes chip counts the last 24 h, the same number Home shows
  put('eChips', FILTERS.map(([k, l, f]) => { if (typeof l === 'function') l = l(); const n = k === 'crash' ? c24 : all.filter(f).length, has = n || (k === 'crash' && all.some(f));
    return `<button class="chip${LG.f === k ? ' on' : ''}${has ? '' : ' z'}" data-f="${k}" aria-pressed="${LG.f === k}"${k === 'crash' ? ' data-tip="The number is crashes in the last 24 h. The list shows every crash still in the log."' : ''}>${k === 'crash' && n ? SI('drop') : ''}${l}<span class="n">${n}</span></button>`; }).join(''));
  put('eNote', ev.length === all.length ? 'newest first' : `${ev.length} of ${all.length}`);
  put('tabN', c24 ? `<span class="n">${SI('drop')}${c24}</span>` : '');
  let h = '', day = '';
  ev.forEach(e => { const dt = new Date(e.ts * 1000), k = dkey(dt), K = KIND[e.kind] || [], d = D.byMac[e.who];
    if (k !== day) { day = k; h += `<div class="evd" role="heading" aria-level="3"><b>${esc(dayName(k))}</b><span>${plural(ev.filter(x => dkey(new Date(x.ts * 1000)) === k).length, 'event')}</span></div>`; }
    const g = K[0] ? SI(K[0]) : `<span class="kd ${esc(e.kind)}"><i></i></span>`, sr = `<span class="sr">${esc(K[1] || KSR[e.kind] || 'Event')}: </span>`;
    const who = e.who === 'router' ? `${svgI('gw', 14)}<span>${esc(D.router.model || Box())}</span>` : d ? `${devIcon(d, 14)}<button class="sen" data-dev="${esc(e.who)}">${esc(d._c.label)}</button>` : `<span class="mono sen" style="font-weight:400">${esc(e.who)}</span>`;
    const tag = K[1] ? `<span class="tagx ${K[2]}" aria-hidden="true">${K[1]}</span>` : '';
    let body;
    if (e.kind === 'crash') { const p = crashParts(names(e.text));
      body = `<div class="msg">${sr}${tag}${esc(p.head)}${p.rest ? ' ' + esc(p.rest) : ''}</div><dl class="why"><dt>Cause</dt><dd>${p.where ? esc(p.where[0].toUpperCase() + p.where.slice(1)) : '<span class="dim">Not recorded</span>'}</dd>${p.fn ? `<dt>Function</dt><dd class="mono">${esc(p.fn)}</dd>` : ''}${p.before ? `<dt>Just before</dt><dd class="sen">${esc(p.before)}</dd>` : ''}</dl>
        <button class="btn2 ghost" data-copy="${e.ts}">Copy details</button>`;
    } else body = `<div class="msg">${sr}${tag}${unitNb(esc(names(e.text)))}</div>`;
    h += `<div class="ev${e.kind === 'crash' ? ' crash' : ''}">${g}<time datetime="${dt.toISOString()}" tabindex="0" data-tip="${esc(dt.toLocaleString())}, ${ago(e.ts)}">${clk(e.ts)}</time><div class="bd"><div class="who">${who}</div>${body}</div></div>`; });
  const fl = (l => typeof l === 'function' ? l() : l)(FILTERS.find(x => x[0] === LG.f)[1]).toLowerCase();
  const none = !all.length ? 'Events appear as devices join, leave, or have trouble.' : LG.q.trim() ? `Nothing matches "${LG.q.trim()}"${LG.f === 'all' ? '' : ' in ' + fl}.` : `No ${fl} in the last ${plural(all.length, 'event')}.`;
  put('eList', h || `<div class="nod"><span class="note">${esc(none)}</span></div>`);
  const key = LG.f + '|' + LG.q; if (key !== LG.key) { LG.key = key; $('eList').scrollTop = 0; }   // a new filter starts at the top; a refresh keeps your place
}
const evText = e => `${new Date(e.ts * 1000).toLocaleString()}  ${whoName(e)}  ${names(e.text)}`;
function evDownload() {
  downloadCSV(`lookout-events-${dkey(new Date())}.csv`, ['time', 'device', 'mac', 'kind', 'text'],
    evShown().map(e => [new Date(e.ts * 1000).toISOString(), whoName(e), e.who, e.kind, names(e.text)]));
}
/* ---------- Logs: daily usage (the day files on the router) ---------- */
const DAYC = {};
window.DAYC = DAYC;
let dayPick = null, dayBusy = false;
let usageMac = null;
const dayReady = () => !usageMac && dayPick && DAYC[dayPick] && !DAYC[dayPick]._err;
function dayDownload() {
  if (!dayReady()) return;
  downloadCSV(`lookout-usage-${dayPick}.csv`, ['date', 'download_bytes', 'upload_bytes', 'dns_lookups'],
    [PM.dayTotals(dayPick, DAYC[dayPick], !apOff('dns'))]);
}
const dayName = d => { const t = new Date(), y = new Date(t - 864e5);
  return d === dkey(t) ? 'Today' : d === dkey(y) ? 'Yesterday' : new Date(d + 'T00:00').toLocaleDateString(undefined, { weekday: 'short', day: 'numeric', month: 'short' }); };
const ARW = { dn: '<svg viewBox="0 0 24 24" aria-hidden="true" style="stroke:var(--cat-1)"><path d="M12 4v15M5.5 13l6.5 6.5 6.5-6.5"/></svg>', up: '<svg viewBox="0 0 24 24" aria-hidden="true" style="stroke:var(--cat-2)"><path d="M12 20V5M5.5 11 12 4.5l6.5 6.5"/></svg>' };
const setDay = d => { dayPick = d; record(false); $('dTbl').scrollTop = 0; drawDays(); };
async function drawDays() {
  const days = D.days.slice().reverse();
  if (!dayPick || !days.includes(dayPick)) dayPick = days[0] || null;
  const i = days.indexOf(dayPick); $('dPrev').disabled = i < 0 || i >= days.length - 1; $('dNext').disabled = i <= 0;
  $('dMore').hidden = !!usageMac;
  $('dMore').disabled = !dayReady();
  put('dPickT', esc(dayPick ? dayName(dayPick) : 'No days yet'));
  $('dFilter').hidden = !usageMac;
  put('dDevice', usageMac ? esc(macName(usageMac) || usageMac) : '');
  const show = (note, tip, sum, rows) => { const n = $('dNote'); put(n, esc(note)); if (tip) { n.dataset.tip = tip; n.tabIndex = 0; } else { delete n.dataset.tip; n.removeAttribute('tabindex'); } put('dSum', sum); $('dSum').hidden = !sum; put('dTbl', rows); };
  const empty = t => `<div class="full"><div class="nod"><span class="note">${esc(t)}</span></div></div>`;
  if (!dayPick) return show('', '', '', empty('No history yet. The first day shows up after lookout has run for a while.'));
  let j = DAYC[dayPick];
  if (!j || ((j._err || dayPick === days[0]) && Date.now() - j._at > 6e4)) {
    if (!j) show('', '', '', empty('Loading daily usage…'));
    if (dayBusy) return; dayBusy = true; const want = dayPick;
    try { const r = await call('x', 'day', null, { date: want }); r._at = Date.now(); DAYC[want] = r; }
    catch (f) {
      if (f.kind !== 'auth' && (!DAYC[want] || DAYC[want]._err)) {
        const missing = want === days[0] ? `Nothing saved for today yet. The ${BOX()} writes it every 30 minutes.` : 'No usage was saved for this day.';
        DAYC[want] = { _at: Date.now(), _err: f.code === 'no data for that day' ? missing : f.code === 'storage_read' ? say(f) : 'Could not load this day. Try again in a moment.' };
      }
    }
    dayBusy = false; if (S.view !== 'logs') return; if (want !== dayPick) return drawDays(); j = DAYC[want]; if (!j) return;
  }
  if (j._err) return show('', '', '', empty(j._err));
  $('dMore').disabled = !dayReady();
  const devs = Object.entries(j.dev || {}).filter(([, x]) => x && (x.b > 0 || x.q > 0)).sort((a, b) => (b[1].b || 0) - (a[1].b || 0));
  const shown = usageMac ? devs.filter(([mac]) => mac === usageMac) : devs;
  const top = (o, n) => Object.entries(o && !Array.isArray(o) ? o : {}).filter(([k]) => k !== '(other)').sort((a, b) => b[1] - a[1]).slice(0, n);
  const sum = `<div class="xstat"><div class="k">${ARW.dn}Downloaded</div><div class="xbig">${bytes(j.rx || 0)}</div></div>
    <div class="xstat"><div class="k">${ARW.up}Uploaded</div><div class="xbig">${bytes(j.tx || 0)}</div></div>
    ${apOff('dns') ? '' : `<div class="xstat"><div class="k">DNS lookups</div><div class="xbig">${(j.dns || 0).toLocaleString()}</div></div>`}`;
  const max = Math.max(1, ...devs.map(([, x]) => x.b || 0)), all = devs.reduce((s, [, x]) => s + (x.b || 0), 0) || 1;
  let rows = `<div class="hd" role="row"><span role="columnheader">Device</span><span class="dv" role="columnheader">Data</span><span role="columnheader" tabindex="0" data-tip="The apps each device looked up most, by DNS lookups.">Apps</span><span role="columnheader" tabindex="0" data-tip="${D.sites ? 'The sites each device looked up most.' : 'Per-device site lists are off, so sites are not kept per device.'}">Top sites</span></div>`
    + (shown.map(([mac, x]) => { const d = D.byMac[mac], b = x.b || 0, pc = Math.round(b / all * 100);
      const label = esc(macName(mac) || mac), icon = d ? devIcon(d, 16) : svgI('unknown', 16);
      const who = `<span class="dvt" aria-hidden="true">${icon}</span>` + (usageMac ? `<span class="nm sen">${label}</span>`
        : `<button class="nm sen" ${d ? 'data-dev' : 'data-usage'}="${esc(mac)}">${label}</button>`);
      const apps = top(x.app, 4).map(([n, c]) => `<span tabindex="0" data-tip="<b>${esc(esc(n))}</b>: ${c.toLocaleString()} lookups">${appTile(n, 12, 'mini')}<span class="an">${esc(n)}</span></span>`).join('');
      const st = top(x.dom, 4), sites = st.map(([k]) => esc(k)).join(', ');
      return `<div role="row">${who}<span class="bar" role="img" aria-label="${pc}% of the day's device data" data-tip="${pc}% of the data devices used that day"><b style="width:${(b / max * 100).toFixed(1)}%"></b></span><span class="v">${bytes(b)}</span>
        <div class="dapps">${apps || '<span class="dim dash">—</span>'}</div>${sites ? `<span class="dsites sen" tabindex="0" data-tip="${st.map(([k, c]) => `${esc(esc(k))}: ${c.toLocaleString()} lookups`).join('<br>')}">${sites}</span>` : '<span class="dsites dim dash">—</span>'}</div>`; }).join('')
      || empty(usageMac ? 'No traffic recorded for this device on this day.' : 'No device traffic recorded for this day.'));
  const noSites = shown.length && !shown.some(([, x]) => top(x.dom, 1).length);   // site lists off (or none that day): no column of dashes
  $('dTbl').classList.toggle('nosites', !!noSites); $('dTbl').classList.toggle('noapps', apOff('dns'));   // an access point sees no lookups: device and data only
  if (noSites && !sitesOn() && !apOff('dns')) rows += '<div class="full"><div class="nod"><span class="note">Top sites show here when per-device site lists are on in <button class="linkbtn blue" data-go="settings">Settings</button>.</span></div></div>';
  show(usageMac ? '' : plural(devs.length, 'device'), usageMac ? '' : dayPick === days[0] ? `Today updates every 30 minutes. The ${BOX()} keeps the last 30 days.` : `The ${BOX()} keeps the last 30 days.`, usageMac ? '' : sum, rows);
}
const sshTxt = g => !g ? 'Not checked yet' : g.ok === false
  ? (g.iface && g.iface !== 'LAN' ? `Switched off (${g.iface}). lookout is switching it back on.` : 'Not answering on port 22. lookout restarts it after 2 minutes.')
  : `On for the LAN, port ${g.port || 22}${g.listening ? ', answering' : ''}. Checked ${ago(g.checked)}.`;
function drawTheme() { const dark = root.dataset.theme === 'dark'; document.querySelectorAll('#thSeg button').forEach(b => b.setAttribute('aria-pressed', (b.dataset.th === 'dark') === dark)); }
const sitesPend = { on: null, at: 0 };   // the switch shows the new state until the router reports it
const sitesOn = () => { if (sitesPend.on != null && (D.sites === sitesPend.on || Date.now() - sitesPend.at > 20000)) sitesPend.on = null; return sitesPend.on ?? D.sites; };
const dnsPend = { val: null, at: 0, busy: false };
const dnsProvider = () => { const cur = D && D.dns && D.dns.upstream && D.dns.upstream.provider; if (dnsPend.val && !dnsPend.busy && (cur === dnsPend.val || Date.now() - dnsPend.at > 20000)) dnsPend.val = null; return dnsPend.val || cur || null; };
const dnsName = p => p === 'google' ? 'Google' : p === 'cloudflare' ? 'Cloudflare' : p === 'isp' ? `${ispShort()} (automatic)` : 'Custom';
async function setDnsProvider(provider) {
  if (!['google', 'cloudflare', 'isp'].includes(provider)) return;
  const focused = document.activeElement && document.activeElement.id === 'dnsProv';
  dnsPend.val = provider; dnsPend.at = Date.now(); dnsPend.busy = true;
  if ($('sKv')) $('sKv').__h = '';
  drawSettings(true); drawHero();
  try {
    await call('x', 'dns_provider', { provider });
    toast(`DNS provider set to ${dnsName(provider)}`);
  } catch (f) { dnsPend.val = null; failed(f, "Couldn't change the DNS provider."); }
  dnsPend.busy = false;
  if ($('sKv')) $('sKv').__h = '';
  drawSettings(true); drawHero();
  if (focused && $('dnsProv')) $('dnsProv').focus({ preventScroll: true });
}
async function setSites(on) {
  sitesPend.on = on; sitesPend.at = Date.now(); drawSettings();
  try { await call('x', 'features', { per_device_domains: on }); toast(on ? 'Per-device site lists turned on' : 'Per-device site lists turned off. App totals are still kept.'); }
  catch (f) { sitesPend.on = null; const t = say(f, { op: "This router can't change that from the dashboard yet. Set features.per_device_domains in /etc/config/lookout." }); if (t) toast(f.code === 'op' ? t : `Couldn't change it. ${t}`, 'bad'); }
  drawSettings();
}
/* The other lookouts on this network (D.lookouts; model.js checked every field, and lists the
   main router first and the ones not answering last). Each links to its own dashboard, which
   has its own sign-in: nothing of theirs is shown here. Every entry shows its address: two
   boxes may share a name, and a device may repeat another's identity (same_id; twins names the
   other address). Nothing proves who answered, so a box goes in the header menu only once the
   owner added it here (Add to menu: its id at that address, kept on the router as confirmed,
   op=peer_confirm). Yours come first (in the menu, then gone), the others below their own line. An
   entry whose id is confirmed at another address offers "Use this address" (its aria-label and
   the row's yellow line name the old address; the router moves a confirmation only then). When
   more answered than the list holds, the latest of those turned away (D.lookouts_unlisted) are
   listed under it, so a real one can be added to it. Links only on a page opened by a home
   network address (S10): from anywhere else they would not open, and would hand the network's
   layout to the page that asked; the line above the rows then names this box's address.
   Boxes the owner confirmed that are no longer found (D.lookouts_missing) follow, muted, with
   Remove, so one that is gone for good can be taken off.
   While Settings is open the rows keep the order and the group they were first drawn in (a
   newcomer goes below, one that left stays, one added to the menu stays under "Not in the
   menu"): a row must not move under a click or a tap, and a touch screen has no hover to tell
   when one is coming. They take their order again when Settings is left (render) or on Show
   all. Each button carries the id, address and link of its row as drawn, and the router
   refuses a box it no longer lists with that port and path ("gone"). */
const peerRole = p => p.main ? 'Main router' : p.mode === 'ap' ? 'Access point' : p.mode === 'router' ? 'Router' : '';
const ownName = () => D.router.hostname || D.router.model || Box();   // the one name of this box: the header, the menu, Settings › Router
const peerLinks = () => window.LOOKOUT_MODEL.peerHome(location.hostname);
const peerSub = (role, model, name) => [role, model !== name && model].filter(Boolean).join(' · ');
const peerIc = mode => svgI(mode === 'ap' ? 'ap' : 'gw', 16);   // the access point icon of Settings › Access points
// role · model · address, the address kept whole on one line (a phone breaks the line before it, not inside it)
const subHtml = (txt, addr) => esc(txt) + (addr ? `${txt ? ' · ' : ''}<span class="nw">${esc(addr)}</span>` : '');
// the state lines, each with its glyph as Access points has them (k: the glyph; none on the plain "Also answering at")
const peerNotes = p => {
  const tw = p.same_id && p.twins.length && (p.twins.length > 1 ? `${p.twins[0]} and ${p.twins.length - 1} more` : p.twins[0]);
  return [p.missing ? { t: `Gone from your network${p.last_seen ? ` · Last seen ${ago(p.last_seen)}` : ''}`, k: 'off' }
    : p.quiet && { t: `Not answering${p.last_seen ? ` · Last answered ${ago(p.last_seen)}` : ''}`, k: 'drop' },
    tw && (peerConf(p) ? { t: `Also answering at ${tw}`, k: '' }
      : { t: `${tw} ${p.twins.length > 1 ? 'answer' : 'answers'} as this same box. Check which address is yours before you sign in.`, k: 'slow' })].filter(Boolean);
};
const peerNote = n => `<small class="pst${n.k ? ` itx ${n.k}` : ''}">${n.k ? gl(n.k) : ''}<span>${esc(n.t)}</span></small>`;
// Add and Remove show at once; the router's list catches up within a refresh or two
const peerPend = new Map();
const PM = window.LOOKOUT_MODEL, peerKey = p => p.id + '@' + p.addr;
const peerConf = p => { const x = peerPend.get(peerKey(p)); if (x && (x.on === p.confirmed || Date.now() - x.at > 20000)) { peerPend.delete(peerKey(p)); return p.confirmed; } return x ? x.on : p.confirmed; };
const peerAll = () => (D.lookouts || []).concat(D.lookouts_unlisted || []);
// the router takes a confirmation with the link the row showed (its port and path), never what it lists by then
async function confirmPeer(id, addr, on, url, replace) {
  const p = peerAll().concat(D.lookouts_missing || [], peerDrawn.list, peerDrawn.un, peerDrawn.away, peerDrawn.miss).find(x => x.id === id && x.addr === addr); if (!p) return;
  const away = !(D.lookouts || []).some(x => x.id === id && x.addr === addr);
  peerPend.set(peerKey(p), { on, at: Date.now() }); drawPeers(); drawBrand();
  try {
    await call('x', 'peer_confirm', Object.assign({ id, addr, on }, on && { url }, replace && { replace }));
    toast(PM.peerToast(p, { on, replace, away }));
  } catch (f) {
    peerPend.delete(peerKey(p));
    failed(f, on ? "Couldn't add it to the menu." : "Couldn't remove it.", { gone: `${p.name} at ${addr} is no longer on the list.`, moved: 'Its identity is confirmed at another address now. Check the list again.' });
  }
  drawPeers(); drawBrand();
  const b = document.querySelector(`#sPeers [data-pconf="${on ? 0 : 1}"][data-pid="${id}"][data-paddr="${addr}"]`); if (b) b.focus();   // the focus stays on the row: its other button now
}
let peersAll = false;   // Settings: every lookout, not the first PEER_ROWS
const PEER_ROWS = 6;
// the rows as drawn since Settings was opened (in the menu, not in it, turned away, missing) and the group each was
// first drawn in: new rows keep that order (render clears it when Settings is left)
const peerDrawn = { list: [], un: [], away: [], miss: [], grp: new Map() };
const peerReset = () => { peerDrawn.list = []; peerDrawn.un = []; peerDrawn.away = []; peerDrawn.miss = []; peerDrawn.grp.clear(); };
const peerKeep = PM.peerKeep;
const peerRow = (p, links) => {
  const who = `${esc(p.name)} at ${esc(p.addr)}`, a = PM.peerAction(p, peerConf(p));
  const act = `<button class="btn2 ghost" data-pconf="${a.on ? 1 : 0}" data-pid="${esc(p.id)}" data-paddr="${esc(p.addr)}" data-purl="${esc(p.url)}"${a.replace ? ` data-preplace="${esc(a.replace)}"` : ''} aria-label="${esc(a.aria)}">${esc(a.label)}</button>`;
  return `<li${p.quiet ? ' class="quiet"' : ''}><span class="who"><span class="sq">${peerIc(p.mode)}</span><span><span class="dm">${esc(p.name)}</span><small>${subHtml(peerSub(peerRole(p), p.model, p.name), p.addr)}</small>`
    + peerNotes(p).map(peerNote).join('') + '</span></span><span class="pact">' + act
    + (!links ? '' : p.missing ? '<span class="btn2 ghost pgap" aria-hidden="true">Open ↗</span>' : `<a class="btn2 ghost" href="${esc(p.url)}" target="_blank" rel="noopener" aria-label="Open ${who} in a new tab">Open ↗</a>`) + '</span></li>';
};
function drawPeers() {
  const l = D.lookouts || [], links = peerLinks();
  // in the list now (a box confirmed from below, or one found again, leaves the rows below)
  const listed = new Set(l.map(peerKey)), missing = (D.lookouts_missing || []).filter(p => !listed.has(peerKey(p)));
  const show = l.length > 0 || missing.length > 0;
  $('sPeers').hidden = !show; document.querySelectorAll('#sIdx a[href="#sPeers"]').forEach(a => a.hidden = !show);
  if (!show) return peerReset();
  put('pNote', [l.length && `${l.length} on your network`, missing.length && `${missing.length} gone`].filter(Boolean).join(' · '));
  // one line above the rows: what to do while some are not in the menu, else where the menu is
  const away = D.lookouts_unlisted || [], unsure = peerAll().some(p => !peerConf(p)), mine = l.some(peerConf);
  const at = `when you open this dashboard at ${D.router.lan_ip ? esc(D.router.lan_ip) : 'its address on your home network'}`;
  put('pIntro', unsure ? "Found on your network. lookout can't check who they are, so compare each address with the box's own before you sign in. "
      + (links ? 'Add the ones that are yours to the menu under the name at the top.' : `Add the ones that are yours to the menu; you can switch to them ${at}.`)
    : !mine ? '' : links ? 'The boxes you added are in the menu under the name at the top.' : `The boxes you added are in the menu under the name at the top ${at}.`);
  $('pIntro').hidden = !unsure && !mine;
  // in the menu first, then the others under their own line; a row keeps the group it was first drawn in
  const grp = p => { const k = peerKey(p); if (!peerDrawn.grp.has(k)) peerDrawn.grp.set(k, !peerConf(p)); return peerDrawn.grp.get(k); };
  const ord = l.filter(p => !grp(p)).concat(l.filter(grp)), shown = peersAll ? ord : ord.slice(0, PEER_ROWS);
  const rows = peerKeep(shown.filter(p => !grp(p)), peerDrawn.list), un = peerKeep(shown.filter(grp), peerDrawn.un);
  peerDrawn.list = rows; peerDrawn.un = un;
  put('pList', rows.map(p => peerRow(p, links)).join('')); $('pList').hidden = !rows.length;
  put('pUn', un.map(p => peerRow(p, links)).join('')); $('pUn').hidden = !un.length;
  clampTitles($('pList'), '.dm'); clampTitles($('pUn'), '.dm');
  put('pMore', l.length > PEER_ROWS ? `<button class="btn2 ghost" id="pAll" aria-expanded="${peersAll}">${peersAll ? 'Show fewer' : `Show all ${l.length}`}</button>` : '');
  $('pMore').hidden = l.length <= PEER_ROWS;
  const n = D.lookouts_more, more = !n ? '' : `The list holds ${l.length}. ` + (n === 1 ? 'One more was found' : `${n} more were found`)
    + (!away.length ? '. A box you add to the menu keeps its place.' : away.length < n ? `; the latest ${away.length} are below. Add yours to the menu to give them a place.`
      : n === 1 ? '; it is below. If it is yours, add it to the menu to give it a place.' : '; they are below. Add yours to the menu to give them a place.');
  put('pFull', more); $('pFull').hidden = !more;
  const arows = !n ? [] : peerKeep(away, peerDrawn.away).filter(p => !listed.has(peerKey(p)));
  peerDrawn.away = arows;
  put('pAway', arows.map(p => peerRow(p, links)).join('')); $('pAway').hidden = !arows.length;
  clampTitles($('pAway'), '.dm');
  // a missing box keeps its place too, but leaves at once when it is removed (or found again)
  const mnow = new Set(missing.map(peerKey)), mrows = peerKeep(missing, peerDrawn.miss).filter(p => mnow.has(peerKey(p)) && peerConf(p));
  peerDrawn.miss = mrows;
  put('pMiss', mrows.map(p => peerRow(p, links)).join('')); $('pMiss').hidden = !mrows.length;
  clampTitles($('pMiss'), '.dm');
  // yours (in the menu, then gone) above the line "Not in the menu"; with none of yours, the line above the rows says it
  $('pUnH').hidden = !un.length || (!rows.length && !mrows.length);
}
const AP_BLOCKED = 'Unblock it first. An access point leaves the device list, and its Unblock button with it.';
/* Access points live on their own page (aps.js). Settings keeps one row that opens it; on an access point, its
   pairing with the main router (op=feed_pair). Every link that went to Settings › Access points opens the page:
   data-apgo="<node id>" opens that access point's page ('' the list); data-apsec="sPeers" is Settings › Other lookouts. */
function drawApSettings() {
  const l = D.aps.filter(n => n.ap_id), down = l.filter(n => n.state === 'down').length;
  put('aNote', D.ap ? '' : !l.length ? '' : down ? `${down} of ${l.length} not answering` : plural(l.length, 'access point'));
  $('sAps').querySelector('h2').textContent = D.ap ? 'Main router' : 'Access points';
  put('aRows', D.ap ? apPairRow() : sRow('Manage access points', '<button class="btn2 ghost" data-apgo="" id="apOpen">Open</button>', 'Add, rename and connect them, and see the devices on each, on the Access points page.', 'aps'));
}
/* an access point's own lookout: share its devices with the main router. The main router's Access points page gives the code. */
function apPairRow() {
  const f = D.feeding;
  if (f && f.paired) return sRow('Pair with a router', '<button class="btn2 ghost" id="feedOff">Stop sharing</button>', esc(PM.feedingLine(f)), 'feed');
  return sRow('Pair with a router', '<form class="feedf" id="feedF" novalidate><input class="field" id="feedCode" autocomplete="off" spellcheck="false" aria-label="Pairing code" placeholder="Pairing code"><button class="btn2 ghost" type="submit">Pair</button></form>',
    'Paste the code from the main router’s Access points page, so its devices, wired ports and exact join and leave times show there.', 'feed');
}
document.addEventListener('submit', async e => {
  if (e.target.id !== 'feedF') return; e.preventDefault();
  const c = $('feedCode').value.replace(/[\s-]/g, '').toLowerCase();
  if (!/^[0-9a-f]{64}$/.test(c)) { toast('That is not a pairing code. Copy it again from the main router.', 'bad'); return $('feedCode').focus(); }
  try { await call('x', 'feed_pair', { code: c }); toast('Paired. Its devices show on the main router within a minute.'); poll(); }
  catch (f) { failed(f, "Couldn't pair it."); }
});
document.addEventListener('click', async e => {
  if (!e.target.closest) return;
  if (e.target.closest('#feedOff')) { try { await call('x', 'feed_unpair', {}); toast('It no longer shares its devices with the main router.'); poll(); } catch (f) { failed(f, "Couldn't stop it."); } return; }
  const g = e.target.closest('[data-apgo]'); if (g) { e.preventDefault(); return go('aps', g.dataset.apgo || null); }
  const sec = e.target.closest('[data-apsec]');
  if (sec) { if (sec.dataset.apsec !== 'sPeers') return go('aps');
    go('settings'); if ($('sPeers').hidden) return go('aps');   // (Settings draws Other lookouts as it opens)
    const c = $('sPeers'); c.scrollIntoView({ block: 'start' }); (c.querySelector('h2') || c).setAttribute('tabindex', '-1'); (c.querySelector('h2') || c).focus({ preventScroll: true }); }
});
document.addEventListener('keydown', e => { if ((e.key === 'Enter' || e.key === ' ') && e.target.matches && e.target.matches('g[data-apsec], g[data-apgo], li[data-apgo]')) { e.preventDefault(); e.target.dispatchEvent(new MouseEvent('click', { bubbles: true })); } });
// a name cut to its lines gets its whole self as a tooltip; one shown whole gets none (a screen reader would read it twice)
function clampTitles(root, sel) { root.querySelectorAll(sel).forEach(el => { if (el.scrollHeight > el.clientHeight + 1 || el.scrollWidth > el.clientWidth + 1) el.title = el.textContent; else el.removeAttribute('title'); }); }
document.addEventListener('click', e => {
  if (!e.target.closest) return;
  if (e.target.closest('#pAll')) { peersAll = !peersAll; peerDrawn.list = []; peerDrawn.un = []; peerDrawn.grp.clear(); drawPeers(); const b = $('pAll'); if (b) b.focus(); return; }
  const c = e.target.closest('#sPeers [data-pconf]'); if (c) confirmPeer(c.dataset.pid, c.dataset.paddr, c.dataset.pconf === '1', c.dataset.purl, c.dataset.preplace);
});
/* Header: the name of this box, always the same one. With other lookouts the owner confirmed
   (and a page they can be opened from) it is also the way to switch to one (the menu itself is
   insights.js's). The button is kept across refreshes so an open menu and the focus stay put.
   On a phone the wordmark gives up its room to it (design.css .top.hasw). */
const CHEV = '<svg class="chev" viewBox="0 0 24 24" aria-hidden="true"><path d="m6 9 6 6 6-6"/></svg>';
const peersMine = () => (D.lookouts || []).filter(peerConf);
function drawBrand() {
  const b = $('brandTitle'), sw = peersMine().length > 0 && peerLinks();
  const t = sw ? ownName() : '';
  b.classList.toggle('nodesw', sw); b.parentElement.classList.toggle('hasw', sw);
  if (!sw) { if (b.firstElementChild || b.textContent !== t) b.textContent = t; return; }
  let btn = b.firstElementChild;
  if (!btn) { b.innerHTML = `<button class="bsw" data-menu="nodes" aria-haspopup="menu" aria-expanded="false" title="Switch dashboard"><span></span>${CHEV}</button>`; btn = b.firstElementChild; }
  if (btn.firstElementChild.textContent !== t) btn.firstElementChild.textContent = t;
  btn.setAttribute('aria-label', `${t}. Switch dashboard`);
}
// each state line as Settings draws it: its glyph (g, markup made here) and its text
const nodeMenu = () => [{ t: ownName(), sub: peerSub(Box(), D.router.model, ownName()), addr: D.router.lan_ip, ic: peerIc(D.ap ? 'ap' : 'router'), on: true, href: location.pathname + location.search },
  ...peersMine().map(p => ({ t: p.name, sub: peerSub(peerRole(p), p.model, p.name), addr: p.addr, notes: peerNotes(p).map(n => ({ ...n, g: n.k ? gl(n.k) : '' })), quiet: p.quiet,
    ic: peerIc(p.mode), on: false, href: p.url }))];
function drawSettings(force) {
  drawAdSettings(); drawTheme(); if (window.LK_REMOTE) window.LK_REMOTE.summary(); if (window.LK_UPD) window.LK_UPD.settings();
  const r = D.router, g = ssh(), down = g && g.ok === false, s = D.sync, bad = s && s.on && s.err, log = D.has('dns'), son = sitesOn();
  const sh = !g ? ['off', 'Not checked yet', ''] : down ? ['drop', g.iface && g.iface !== 'LAN' ? 'Switched off' : 'Not answering', '']
    : ['ok', `On for the LAN, port ${g.port || 22}${g.listening ? ', answering' : ''}`, `Checked ${ago(g.checked)}.`];
  const up = !D.ap && !D.bridge ? D.dns.upstream : null, dp = dnsProvider();
  const dnsRow = !up ? '' : up.editable
    ? sRow('DNS provider', `<select class="ssel" id="dnsProv" aria-label="DNS provider"${dnsPend.busy ? ' disabled' : ''}>`
      + (dp === 'custom' ? '<option value="custom" selected disabled>Custom</option>' : '')
      + `<option value="google"${dp === 'google' ? ' selected' : ''}>Google (8.8.8.8)</option>`
      + `<option value="cloudflare"${dp === 'cloudflare' ? ' selected' : ''}>Cloudflare (1.1.1.1)</option>`
      + `<option value="isp"${dp === 'isp' ? ' selected' : ''}>${esc(ispShort())} (automatic)</option></select>`,
      'Server that looks up site names for your network.', 'dnsprov')
    : sRow('DNS provider', `<span>${esc(dnsName(dp))}</span>`, 'Set outside lookout. Change it in AdGuard Home or on the router.', 'dnsprov');
  if (!HELLO_META && !helloTried) loadHelloMeta();
  const mxvVer = (HELLO_META && HELLO_META.version) || D.version || (document.querySelector('meta[name="lookout-version"]') || {}).content || '';
  const skv = $('sKv');
  if (force || !(skv.contains(document.activeElement) && document.activeElement.tagName === 'SELECT')) put(skv, (r.hostname ? sRow('Name', `<span>${esc(r.hostname)}</span>`) : '') + sRow('Model', `<span>${esc(r.model || '—')}</span>`) + sRow('Chip', `<span>${esc(r.soc || '—')}</span>`) + sRow('Firmware', `<span>${esc(r.firmware || '—')}</span>`) + (mxvVer ? sRow('Version', `<span>Lookout Mxv ${esc(mxvVer)}</span>`) : '')
    + sRow('Uptime', `<span>${durH(r.uptime_s || 0)}</span>`)
    + dnsRow
    + (D.bridge ? sRow('Works as', '<span>Bridge mode</span>', `The internet line passes through this modem to the router behind it${D.uplink && D.uplink.gateway_ip4 ? ' at ' + esc(D.uplink.gateway_ip4) : ''}, which connects and hands out addresses. Connections, apps, the map, the ad blocker and device blocking live there. Install lookout on it to get them.`, 'mode')
      : D.ap ? sRow('Works as', '<span>Access point</span>', `The main router${D.uplink && D.uplink.gateway_ip4 ? ' at ' + esc(D.uplink.gateway_ip4) : ''} connects to the internet, so connections, apps, the map, the ad blocker and device blocking live there. Install lookout on it to get them.`, 'mode') : '')
    + (g ? sRow('SSH', sSt(sh[0], esc(sh[1])), esc(sh[2]), 'ssh') : ''));
  put('sWarn', down ? `<div class="inset xr" role="status">${SI('drop')}<div><b><span class="sr">Problem: </span>SSH is down</b><small class="q">${esc(sshTxt(g))}</small></div></div>` : '');
  $('sWarn').hidden = !down;
  const hr = healthRows(r);
  put('sBars', [hr.cpu, hr.mem, ...hr.store, ...(apOff('flows') ? [] : [hr.conn])].map(({ sk: k, v, p, tip }, i) => { const val = esc(v) + (i || v === '—' ? '' : ' busy' + (num(r.load1) ? ', load ' + r.load1.toFixed(2) : ''));
    return `<div${tip ? ` tabindex="0" data-k="r${i}" data-tip="${tip}"` : ''}><span class="k">${k}</span><span class="v">${val}</span><span class="bar" role="img" aria-label="${k} ${p == null ? 'unknown' : Math.round(p) + '%'}"><b style="width:${p == null ? 0 : Math.max(1, p)}%" class="${p >= 90 ? 'r' : p >= 75 ? 'y' : ''}"></b></span></div>`; }).join(''));
  const sitesTip = 'Keeps the list of sites each device looked up (Devices → Talks to, Logs → Top sites). Anyone with the dashboard key can read them. Off keeps only app totals.';
  put('sData', (apOff('dns') ? '' : sRow('DNS logging', sSt(log ? 'ok' : 'off', log ? 'On' : 'Off'), log ? 'The router notes which apps and sites devices look up. App stats come from this.' : esc(D.why('dns')), 'dns')
    + `<div><span class="k" tabindex="0" data-k="sites" data-tip="${sitesTip}">Per-device site lists</span><span class="v"><span class="${log ? 'swst' : ''}${son && log ? '' : ' dimv'}">${!log ? 'Needs DNS logging' : son ? 'On' : 'Off'}</span><label class="sw"><input type="checkbox" id="sitesOn" role="switch" aria-label="Per-device site lists"${son ? ' checked' : ''}${log ? '' : ' disabled'}><i aria-hidden="true"></i></label></span></div>`)
    + sRow('Cloud sync', sSt(!s.on ? 'off' : bad ? 'slow' : 'ok', syncTxt(s)) + '<button class="btn2 ghost" data-go="sync" aria-label="Manage cloud sync">Manage</button>', !s.on ? `Nothing leaves the ${BOX()} until you add a destination.` : bad ? 'A destination is failing. lookout retries on its own. Open Manage to see why.' : (n => `Sending to ${n === 1 ? 'one destination' : n + ' destinations'}.`)((s.sinks || []).filter(x => x.on || x.enabled).length || 1), 'sync')
    + sRow('Dashboard footprint', `<span>${ndTxt(r)}</span>`, `Memory and storage lookout itself uses on the ${BOX()}.` + (num(r.self.written_today_bytes) ? ` Written to storage today: ${mb(r.self.written_today_bytes)}.` : ''), 'nd')
    + sRow('Data last updated', `<span>${clk(D.ts)}</span>`, `Refreshes automatically from the ${BOX()}, slowing down on remote links.`, 'ts'));
  drawApSettings(); drawPeers();
  const l = D.devices.concat(D.offline).filter(d => d.blocked);
  put('bNote', l.length ? plural(l.length, 'device') : '');
  put('bList', l.map(d => `<li><span class="who"><span class="sq">${devIcon(d, 16)}</span><span><span class="dm">${esc(d._c.label)}</span><small class="sen">${esc(d.mac)}</small></span></span><button class="btn2 ghost" data-dev="${esc(d.mac)}" aria-label="Open ${esc(d._c.label)} in Devices">Open</button></li>`).join(''));
  $('bList').hidden = !l.length; $('bNone').hidden = !!l.length;
  $('sBlk').hidden = apOff('block'); $('sRouterH').textContent = Box();
  [...$('sIdx').children].forEach(a => { const c = $(a.hash.slice(1)); a.hidden = !!c && c.hidden; if (a.hash === '#sRouter') a.textContent = $('sRouterH').textContent; });
  sIdx();
}

/* ---------- redact (hide IPs, MACs, names, domains for screenshots; kit.js does the hiding) ---------- */
const redaction = window.LOOKOUT_KIT.redaction();
// the names to hide besides addresses: device names and hostnames, and the Wi-Fi names (SSIDs)
function redactNames() {
  const n = new Set();
  D.devices.concat(D.offline).forEach(d => { if (d.name || d.host || /^Device /.test(d._c.label)) n.add(d._c.label); if (d.name) n.add(d.name); if (d.host) n.add(d.host); if (d.mdns && d.mdns.name) n.add(d.mdns.name); });
  D.radios.forEach(r => (r.bss || []).concat(r).forEach(x => x.ssid && n.add(String(x.ssid))));
  (D.lookouts || []).forEach(p => p.name !== 'OpenWrt' && n.add(p.name)); if (D.router.hostname && D.router.hostname !== 'OpenWrt') n.add(D.router.hostname);   // the other lookouts' host names, and this one's (the header shows it)
  const GENERIC = /^(i?phone|ipad|ipod|mac|imac|mac ?mini|macbook( pro| air)?|apple tv|android( phone| tv)?|tv|smart tv|laptop|desktop|pc|tablet|watch|printer|camera|speaker)$/i;
  redaction.names([...n].filter(x => x && !GENERIC.test(x.trim())));
}
const setRedact = on => redaction.set(on);

/* ---------- render + wiring ---------- */
// re-rendering replaces nodes, so remember which control had focus and give it back
function fkey(el) {
  if (!el || el === document.body || el.id) return null;
  const host = el.parentElement && el.parentElement.closest('[id]'); if (!host) return null;
  const a = [...el.attributes].filter(x => /^data-/.test(x.name) && x.name !== 'data-tip').map(x => `[${x.name}="${x.value.replace(/["\\]/g, '\\$&')}"]`).join('');
  return a ? `#${host.id} ${el.tagName.toLowerCase()}${a}` : null;
}
const keep = fn => { const k = fkey(document.activeElement); fn(); if (k && (!document.activeElement || document.activeElement === document.body)) document.querySelector(k)?.focus({ preventScroll: true }); };
const lazyDone = new Set(), lazyPend = {}, lazyErr = new Set();
let bgUpdate = false, bgIcons = false;
function loadScript(src, async = false) {
  if (lazyDone.has(src)) return Promise.resolve();
  if (lazyPend[src]) return lazyPend[src];
  return (lazyPend[src] = new Promise((ok, bad) => {
    const s = document.createElement('script');
    s.src = src; s.async = async;
    s.onload = () => { lazyDone.add(src); delete lazyPend[src]; ok(); };
    s.onerror = () => { s.remove(); delete lazyPend[src]; bad(new Error('load ' + src)); };
    document.body.appendChild(s);
  }));
}
function loadStyle(href) {
  if (lazyDone.has(href)) return Promise.resolve();
  if (lazyPend[href]) return lazyPend[href];
  return (lazyPend[href] = new Promise(ok => {
    const l = document.createElement('link');
    l.rel = 'stylesheet'; l.href = href;
    l.onload = l.onerror = () => { lazyDone.add(href); delete lazyPend[href]; ok(); };
    document.head.appendChild(l);
  }));
}
function loadBg(waitIcons) {
  const t = $('lkLazy'); if (!t || !t.content) return;
  if (!bgUpdate) {
    bgUpdate = true;
    const up = t.content.querySelector('script[data-bg="update"]');
    if (up) loadScript(up.getAttribute('src'), true).then(() => { if (D) drawBanner(); }).catch(() => {});
  }
  if (!bgIcons && !waitIcons) {
    bgIcons = true;
    const ic = t.content.querySelector('script[data-bg="icons"]');
    if (ic) loadScript(ic.getAttribute('src'), true).then(() => {
      if (window.LOOKOUT_APPS) Object.assign(APPS, window.LOOKOUT_APPS);
      if (window.LOOKOUT_BRAND) Object.assign(BRAND, window.LOOKOUT_BRAND);
      _icoC.clear();
      if (D) render();
    }).catch(() => {});
  }
}
function needScripts(view) {
  const t = $('lkLazy'); if (!t || !t.content) return null;
  const tasks = [];
  t.content.querySelectorAll('link[href]').forEach(l => {
    const vs = (l.dataset.for || '').split(/\s+/);
    const href = l.getAttribute('href');
    if (vs.includes(view) && href && !lazyDone.has(href)) tasks.push(loadStyle(href));
  });
  t.content.querySelectorAll('script[src][data-for]').forEach(s => {
    const vs = (s.dataset.for || '').split(/\s+/);
    const src = s.getAttribute('src');
    if (vs.includes(view) && src && !lazyDone.has(src)) tasks.push(loadScript(src));
  });
  if (view === 'map' && window.LOOKOUT_MODEL && window.LOOKOUT_MODEL.ins) window.LOOKOUT_MODEL.ins.load({ map: 1, maxAge: 60000 });
  return tasks.length ? Promise.all(tasks) : null;
}
function render() {
  setOn('.rail button[data-view]', b => b.dataset.view === ({ wifi: 'radios', channels: 'radios', sync: 'settings', remote: 'settings' }[S.view] || S.view));
  { const inMore = ['map', 'topo', 'aps', 'vpn', 'flows', 'perf', 'logs', 'settings', 'sync', 'remote'].includes(S.view), on = inMore && document.querySelector('.rail button.on[data-view] span');
    $('navMore').classList.toggle('on', inMore); $('navMore').querySelector('span').textContent = on ? on.textContent : 'More'; }   // New design, phone: More names the page you're on
  document.querySelectorAll('.rail button[data-view]').forEach(b => { b.removeAttribute('aria-pressed'); if (b.classList.contains('on')) b.setAttribute('aria-current', 'page'); else b.removeAttribute('aria-current'); });
  document.querySelectorAll('.view').forEach(v => v.classList.toggle('on', v.id === 'v-' + S.view));
  if (!D) return;
  drawBrand();
  // a section this router can't fill stays reachable (it says why) but its button is greyed
  const NEED = { radios: 'wifi', wifi: 'wifi', channels: 'wifi', flows: 'flows', map: 'geo', vpn: 'vpn' };   // (vpn: greyed where caps.vpn is not ok; not in an access point's menu)
  // (a router with no Wi-Fi of its own whose access points share theirs keeps its Wi-Fi pages: they say so)
  const can = f => f === 'wifi' ? wifiAny() : D.has(f);
  // …except on an access point: the pages only the main router can fill are not in its menu at all
  if ((NEED[S.view] && apOff(NEED[S.view])) || (['aps', 'vpn'].includes(S.view) && D.ap)) { S.view = 'dash'; S.ap = null; return render(); }
  document.querySelectorAll('.rail button[data-view]').forEach(b => { const f = NEED[b.dataset.view], off = !!f && !can(f); b.classList.toggle('off', off); b.hidden = (!!f && apOff(f)) || (['aps', 'vpn'].includes(b.dataset.view) && D.ap);
    b.dataset.tip = b.getAttribute('aria-label') + (off ? ' (not available here)' : ''); });
  drawBanner();
  if (S.view !== 'settings') peerReset();   // Settings left: Other lookouts takes its order again
  const viewAt = S.view, wait = needScripts(viewAt);
  if (wait) wait.then(() => { lazyErr.delete(viewAt); if (D) render(); }).catch(() => {
    if (!lazyErr.has(viewAt)) { lazyErr.add(viewAt); toast('Could not load this page. Trying again.', 'bad'); }
  });
  const VT = { dash: 'Dashboard', ins: 'Insights', map: 'Map', wifi: 'Wi-Fi', channels: 'Wi-Fi', topo: 'Topology', radios: 'Wi-Fi', clients: 'Client Devices', vpn: 'Virtual Private Network', flows: 'Live Connections', perf: 'Performance', logs: 'Usage', settings: 'Settings', sync: 'Cloud Sync', remote: 'Remote Access' };
  if (VT[S.view] !== undefined) document.title = `${VT[S.view]} · Lookout Mxv`;
  keep({ dash: drawDash, clients: () => { drawFilters(); drawList(); drawDetail(); }, topo: drawTopo, radios: drawRadios, flows: drawFlows, logs: () => { drawEvents(); drawDays(); }, settings: drawSettings, aps: () => window.LK_APS && window.LK_APS.draw(), vpn: () => window.LK_VPN && window.LK_VPN.draw(), ins: () => window.LK_INS && window.LK_INS.draw(), map: () => window.LK_MAP && window.LK_MAP.draw(), wifi: () => window.LK_WIFI && window.LK_WIFI.draw(), channels: () => window.LK_CHAN && window.LK_CHAN.draw(), perf: () => window.LK_PERF && window.LK_PERF.draw(), sync: () => window.LK_SYNC && window.LK_SYNC.draw(), remote: () => window.LK_REMOTE && window.LK_REMOTE.draw() }[S.view]);
}
/* ---------- health banner: state.health[] (regressions since setup, plan 16.8). Dismissed items stay hidden until they clear and come back. ---------- */
const HB = (() => { try { return JSON.parse(localStorage.getItem('lookout_health') || '{}'); } catch (e) { return {}; } })();
// Fix opens the setup step that owns the problem (setup.html#step=...); h.action 'setup:<step>' from the router wins over this table
const HSTEP = { storage_missing: 'storage', storage_perms: 'storage', storage_full: 'storage', iface_missing: 'interfaces', iface_new: 'interfaces', dns_silent: 'features', offload_hides: 'router', firmware_changed: 'router', low_memory: 'features', clock_unset: 'router' };
const hstep = h => typeof h.action === 'string' && /^setup:[a-z]+$/.test(h.action) ? h.action.slice(6) : HSTEP[h.id];
const hview = h => typeof h.action === 'string' && /^view:[a-z]+$/.test(h.action) && VIEWS.includes(h.action.slice(5)) ? h.action.slice(5) : '';   // 'view:remote': Fix opens that page
/* Home, once in this browser: other lookouts answer here and none was ever added to the menu (or this line dismissed).
   A count only: what a box says about itself shows in Settings, under the line about checking addresses. Review opens
   Settings › Other lookouts; Review or Dismiss ends it, as does a box in the menu or gone (it was added once). */
let peerHinted = (() => { try { return localStorage.getItem('lookout_peerhint') === '1'; } catch (e) { return false; } })();
const peerHintDone = () => { peerHinted = true; try { localStorage.setItem('lookout_peerhint', '1'); } catch (e) {} };
function peerHint() {
  const l = D.lookouts || [], n = l.filter(p => !p.confirmed).length;
  if (!peerHinted && (l.some(p => p.confirmed) || (D.lookouts_missing || []).length)) peerHintDone();
  if (peerHinted || !n || S.view !== 'dash') return '';
  return `<div class="inset xr act hb lv-info phint" role="status">${SI('off')}<div><span class="sr">Note: </span>${n === 1 ? 'Another box on your network answers as lookout.' : `${n} other boxes on your network answer as lookout.`} Add the ones that are yours to the menu to switch between their dashboards.</div>
    <span class="hbb"><button class="btn2 ghost" data-apsec="sPeers" data-phint aria-label="Review other lookouts">Review</button><button class="icbtn" data-phint aria-label="Dismiss"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6l12 12M18 6 6 18"/></svg></button></span></div>`;
}
document.addEventListener('click', e => { if (e.target.closest && e.target.closest('[data-phint]')) { peerHintDone(); drawBanner(); } });
/* ap_down and ap_feed: Fix opens the Access points page, on the one access point when only one is in trouble */
const AP_BANNER = ['ap_down', 'ap_feed'], AP_FEED_BAD = ['auth', 'unsupported', 'https_only', 'old', 'wrong_key', 'no_ssh'];
const apFixId = id => { const l = D.aps.filter(n => n.ap_id && (id === 'ap_down' ? n.state === 'down' : PM.apShares(n) && AP_FEED_BAD.includes(n.state))); return l.length === 1 ? l[0].id : ''; };
// the "lookout was updated" line (update.js) goes once it is read or dismissed (update.js acts first)
document.addEventListener('click', e => { if (D && e.target.closest && e.target.closest('[data-upd="seen"],[data-upd="was"]')) setTimeout(drawBanner); });
function drawBanner() {
  const live = D.health, ids = new Set(live.map(h => h.id));
  Object.keys(HB).forEach(k => { if (!ids.has(k)) delete HB[k]; });
  // (the Access points page says the same in its own header and rows: no banner there for them)
  const show = live.filter(h => HB[h.id] !== (h.since || 0) && !(S.view === 'aps' && AP_BANNER.includes(h.id))), el = $('hBanner'), ph = (window.LK_UPD ? window.LK_UPD.banner() : '') + peerHint();
  el.hidden = !show.length && !ph;
  put(el, ph + show.map(h => `<div class="inset xr act hb lv-${h.level === 'error' ? 'err' : h.level === 'info' ? 'info' : 'warn'}" role="status">${SI(h.level === 'error' ? 'drop' : h.level === 'info' ? 'ok' : 'slow')}<div><b><span class="sr">${h.level === 'error' ? 'Problem' : 'Note'}: </span>${esc(h.text)}</b></div>
    <span class="hbb">${AP_BANNER.includes(h.id) ? (h.id === 'ap_down' && PM.apFix(D.nodes) === 'sPeers' ? `<button class="btn2 ghost" data-apsec="sPeers" data-tip="${esc(h.fix || '')}">Fix</button>` : `<button class="btn2 ghost" data-apgo="${esc(apFixId(h.id))}" data-tip="${esc(h.fix || '')}">Fix</button>`) : hview(h) ? `<button class="btn2 ghost" data-go="${hview(h)}" data-tip="${esc(h.fix || '')}">Fix</button>` : hstep(h) ? `<a class="btn2 ghost" href="setup.html#step=${hstep(h)}" data-tip="${esc(h.fix || 'Open the setup step for this')}">Fix</a>` : h.fix ? `<button class="btn2 ghost" data-go="settings" data-tip="${esc(h.fix)}">Fix</button>` : ''}<button class="icbtn" data-hdis="${esc(h.id)}" aria-label="Dismiss"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6l12 12M18 6 6 18"/></svg></button></span></div>`).join(''));
}
/* ---------- routes: Home is the bare address (/), every other page has its own (/devices, /settings, ...), so the browser's back and
   forward, the mouse back button and back gestures move between pages. The open device rides in
   history.state, not the address, so a MAC address never shows in the address bar. Each entry remembers
   where the page was scrolled (#main scrolls, not the window) and which page it came from (from: view,
   '+' when a device was open), so the in-page back buttons step back through history instead of piling
   up new entries. The web server answers a page address with index.html (uhttpd -E, packaging/values.conf;
   router/httpd.lua; dev/mock.py), and index.html sends /devices/ and deeper addresses back to /devices. ---------- */
const SLUG = { dash: '', ins: 'insights', map: 'map', wifi: 'wifi', channels: 'channels', topo: 'topology', radios: 'radios', aps: 'access-points', clients: 'devices', vpn: 'vpn', flows: 'live', perf: 'performance', logs: 'logs', settings: 'settings', sync: 'sync', remote: 'remote' };
const BYSLUG = { ...Object.fromEntries(Object.entries(SLUG).map(([v, s]) => [s, v])), home: 'dash', 'index.html': 'dash' };   // /home and /index.html are Home too
// the page is the address's last part; what comes before it is where the dashboard lives (/ on a router)
const BASE = location.pathname.replace(/[^/]*$/, '');
const routeView = () => location.pathname.startsWith(BASE) ? BYSLUG[location.pathname.slice(BASE.length)] : undefined;
const routeURL = view => BASE + SLUG[view] + location.search;
const here = () => S.view + ((S.view === 'clients' && S.md) || (S.view === 'aps' && S.ap) ? '+' : '');
// (an access point's page rides in history.state like a device's: ap, its node id)
const entry = (from, top) => ({ lk: 1, view: S.view, sel: S.view === 'clients' ? S.sel : null, md: S.view === 'clients' && S.md, ap: S.view === 'aps' ? S.ap : null, usage: S.view === 'logs' ? usageMac : null, day: S.view === 'logs' ? dayPick : null, from, top });
// leaving a page: write its scroll position into its entry, then add the new page's entry
function record(push, from) {
  const url = routeURL(S.view) + (push ? '' : location.hash), st = history.state && history.state.lk ? history.state : null;
  if (push) history.pushState(entry(from, 0), '', url);
  else history.replaceState(entry(st ? st.from : null, $('main').scrollTop), '', url);
}
const remember = () => { if (history.state && history.state.lk) history.replaceState({ ...history.state, day: S.view === 'logs' ? dayPick : null, top: $('main').scrollTop }, ''); };
let listTop = 0;
const go = (view, mac) => {
  const ap = view === 'aps' ? mac || null : null; if (view === 'aps') mac = undefined;   // go('aps', id): an access point's page
  const usage = view === 'logs' ? mac || null : null; if (view === 'logs') mac = undefined;
  const from = here(), push = view !== S.view || !!mac !== S.md || (!!mac && mac !== S.sel) || ap !== (S.view === 'aps' ? S.ap : null) || usage !== usageMac;
  if (push) remember();
  usageMac = usage; if (usageMac) setPane('day');
  S.view = view; S.ap = ap; S.fopen = false; S.md = !!mac; if (mac) S.sel = mac; render(); $('main').scrollTop = 0; $('detail').scrollTop = 0; window.scrollTo(0, 0);
  record(push, from);
  if (view === 'clients' && mac) document.querySelector('#clist li.sel')?.scrollIntoView({ block: 'nearest' });
  if (LIVE_VIEWS.has(view) && Date.now() - lastPollAt >= 2000 && !busy && !sessionExpired && !feederStopped && $('keybox').hidden) poll();
  else schedulePoll();
};
// in-page back buttons: step back when the page before this one is where they lead, else go there
const back = (view, md = false) => { const st = history.state; if (st && st.lk && st.from === view + (md ? '+' : '')) history.back(); else go(view); };
// a device: on a phone it covers the list, so it gets its own entry (back returns to the list); side by side
// with the list, picking another device only updates the current entry
const pick = mac => {
  if (!mac) return;
  const cover = !S.md; if (cover) remember();
  S.sel = mac; S.md = true; S.fopen = false; listTop = $('main').scrollTop;
  drawFilters(); drawDetail(true); $('detail').scrollTop = 0; $('main').scrollTop = 0; window.scrollTo(0, 0);
  record(cover, 'clients');
};
addEventListener('popstate', e => {
  const st = e.state && e.state.lk ? e.state : null, view = st ? st.view : routeView();
  if (!view || !VIEWS.includes(view)) return record(false);   // an address no page owns: show it as the page on screen
  if (dlg.open) fin(null); setMore(false);
  window.LK_APS && window.LK_APS.close();   // the Access points dialogs belong to the page being left
  window.LK_VPN && window.LK_VPN.close();   // and so do the VPN page's
  const closing = S.view === 'clients' && S.md && !(st && st.md);
  usageMac = view === 'logs' && st ? st.usage || null : null; if (usageMac) setPane('day');
  if (view === 'logs') dayPick = st?.day || null;
  S.view = view; S.ap = view === 'aps' && st && st.ap || null; S.fopen = false; S.md = !!(st && st.md); if (S.md && st.sel) S.sel = st.sel; render();   // back to the list keeps the last device marked
  if (!st) record(false);   // a fragment typed after the address: give the entry the page's state
  $('main').scrollTop = st ? st.top || 0 : 0; $('detail').scrollTop = 0;
  if (closing) (document.querySelector('#clist li.sel') || $('q')).focus({ preventScroll: true });
});
if ('scrollRestoration' in history) history.scrollRestoration = 'manual';

const privacyPending = new Set();
async function devicePrivacy(d, enabled) {
  const mac = d.mac, erase = enabled === undefined;
  if (privacyPending.has(mac)) return;
  if (erase && !await ask({ title: `Erase history for ${d._c.label}?`, body: 'This permanently removes the saved history for this device from this router and from uploads still waiting to send. Copies already sent are not deleted.', ok: 'Erase history', danger: true })) {
    return document.querySelector('#detail [data-act="erase_history"]')?.focus();
  }
  privacyPending.add(mac); drawDetail(true);
  try {
    await (erase ? call('x', 'erase_history', { mac }) : call('x', 'device_privacy', { mac, enabled }));
    if (erase) for (const day of Object.values(DAYC)) if (day.dev) delete day.dev[mac];
    await poll(true);
    toast(erase ? 'Device history erased' : enabled ? 'Privacy mode on' : 'Privacy mode off');
  } catch (f) { failed(f); }
  finally {
    privacyPending.delete(mac);
    if (S.sel === mac && S.view === 'clients') {
      drawDetail(true);
      document.querySelector(erase ? '#detail [data-act="erase_history"]' : '#devPrivacy')?.focus();
    }
  }
}

async function act(kind) {
  const d = D.byMac[S.sel]; if (!d) return;
  const mac = d.mac, back = k => document.querySelector(`#detail [data-act="${k}"]`)?.focus();
  if (kind === 'erase_history') return devicePrivacy(d);
  if (kind === 'apmark') { if (d.me) return; if (d.blocked) return toast(AP_BLOCKED, 'bad');
    const w = needScripts('aps'); if (w) await w;
    return window.LK_APS && window.LK_APS.add({ mac, name: d.name || d._c.label, back: () => back(kind) }); }
  try {
    if (kind === 'rename') {
      let n = await ask({ title: `Rename ${d._c.label}`, body: `${mac}${d.ip ? ' · ' + d.ip : ''}. Leave empty to go back to the automatic name.`, input: true, label: 'Device name', hint: d.host || d._c.label, value: d.name || '', ok: 'Save' });
      if (n === null) return back(kind);
      n = n.replace(/[\x00-\x1f<>"]/g, '').trim().slice(0, 40);
      await call('x', 'rename', { mac, name: n }); (D.byMac[mac] || d).name = n || null; toast(n ? `Renamed to ${n}` : 'Name reset');
    } else if ((kind === 'block' && !D.has('block')) || (kind === 'capture' && !D.has('capture'))) {
      return toast(D.why(kind), 'bad');
    } else if (kind === 'block' || kind === 'unblock') {
      if (kind === 'block' && !await ask({ title: `Block internet for ${d._c.label}?`, body: d.node ? `It stays on ${apName(d)}${d.link === 'wifi' ? '’s Wi-Fi' : ''}, and nothing new it opens reaches the internet until you unblock it. What it has open now may carry on for a while.` : 'It gets kicked off Wi-Fi and can reconnect, but nothing reaches the internet until you unblock it.', ok: 'Block', danger: true })) return back(kind);
      await call('x', kind, { mac }); (D.byMac[mac] || d).blocked = kind === 'block'; toast(`${d._c.label} ${kind}ed`);
    } else if (kind === 'capture') {
      // no IPv4 address: a router that reads every network captures by MAC; an access point and
      // the vendor firmware need the address
      if (!d.ip && !everyNet()) return toast('This device has no IP address yet.', 'bad');
      if (S.caps[mac] > Date.now()) return;
      await call('x', 'capture', d.ip ? { mac, ip: d.ip } : { mac });
      const until = S.caps[mac] = Date.now() + 31000; toast('Capturing 30 seconds of traffic');
      const t = setInterval(() => {
        const done = Date.now() > until, here = S.view === 'clients' && S.sel === mac && !dlg.open;
        if (here) keep(drawDetail);
        if (done) { clearInterval(t); toast(`Capture of ${D.byMac[mac]?._c.label || mac} is ready to download`); }
      }, 1000);
    }
    prep(); render(); back(kind === 'block' ? 'unblock' : kind === 'unblock' ? 'block' : kind);
  } catch (f) { failed(f); }
}

document.addEventListener('click', e => {
  const t = e.target; if (!t.closest) return;
  if (t.closest('#navMore')) return setMore(!$('navMore').closest('.rail').classList.contains('open'));
  const v = t.closest('.rail button[data-view]'); if (v) { setMore(false); return go(v.dataset.view); }
  const g = t.closest('[data-go]'); if (g) { if (g.dataset.lf) window.LK.logsFilter = g.dataset.lf; if (g.dataset.band) window.LK.chanBand = g.dataset.band; return g.classList.contains('bk') ? back(g.dataset.go) : go(g.dataset.go); }   // data-lf: which filter Logs should open with; data-band: the Channels page's band
  const lp = t.closest('#v-logs .ptabs button'); if (lp) return setPane(lp.dataset.pane);
  const du = t.closest('[data-usage]'); if (du) { go('logs', du.dataset.usage); return $('dPick').focus(); }
  if (t.closest('#dClear')) { usageMac = null; record(false); drawDays(); return $('dPick').focus(); }
  const lc = t.closest('#eChips .chip'); if (lc) { LG.f = lc.dataset.f; drawEvents(); return $('eChips').querySelector('.on')?.focus(); }
  const ls = t.closest('#dPrev,#dNext'); if (ls) { const days = D.days.slice().reverse(), n = days[days.indexOf(dayPick) + (ls.id === 'dPrev' ? 1 : -1)]; if (n) setDay(n); return; }
  const hd = t.closest('[data-hdis]'); if (hd) { const h = D.health.find(x => x.id === hd.dataset.hdis); if (h) { HB[h.id] = h.since || 0; try { localStorage.setItem('lookout_health', JSON.stringify(HB)); } catch (e) {} } return drawBanner(); }
  const cp = t.closest('#eList [data-copy]'); if (cp) { const ev = D.events.find(x => String(x.ts) === cp.dataset.copy && x.kind === 'crash'); return ev && copyText(evText(ev), 'Crash details copied'); }
  const rb = t.closest('#rChips .chip'); if (rb) { S.rband = rb.dataset.rb; drawRadioDevs(); return $('rChips').querySelector('.on')?.focus(); }
  const c = t.closest('#cTab .chip'); if (c) { S.series = c.dataset.s; S.hi = null; drawChartHead(); return drawChart(); }
  const lg = t.closest('#cLeg .lgt'); if (lg) { const k = lg.dataset.k; S.show[k] = !S.show[k]; drawChartHead(); drawChart(); return $('cLeg').querySelector(`[data-k="${k}"]`)?.focus(); }
  const tb = t.closest('[data-tab]'); if (tb) { S.tab = tb.dataset.tab; drawDetail(); return document.querySelector(`#detail [data-tab="${S.tab}"]`)?.focus(); }
  const a = t.closest('[data-act]'); if (a) return act(a.dataset.act);
  if (S.fopen && !t.closest('.fwrap')) { S.fopen = false; drawFilters(); }
  if (t.closest('[data-back]')) { const st = history.state; if (st && st.lk && st.md && st.from === 'clients') return history.back();
    S.md = false; drawFilters(); drawList(); $('main').scrollTop = listTop; record(false); return (document.querySelector(`#clist li[data-dev="${S.sel}"]`) || $('q')).focus({ preventScroll: true }); }
  if (t.closest('#fToggle')) { S.fopen = !S.fopen; drawFilters(); return S.fopen ? $('fDone').focus() : null; }
  if (t.closest('#fDone')) { S.fopen = false; drawFilters(); return $('fToggle').focus(); }
  if (t.closest('#fReset, #cClear')) {
    const clear = t.closest('#cClear');
    if (clear) S.q = $('q').value = '';
    S.status = { on: true, off: false }; S.bands = {}; S.types = {}; S.nets = {}; S.aps = {};
    drawFilters.h = drawFilters.c = drawFilters.n = drawFilters.a = ''; drawFilters(); drawList();
    if (clear) $('q').focus();
    return;
  }
  if (t.closest('[data-netall]')) { S.nets = {}; drawFilters.n = ''; drawFilters(); drawList(); return $('q').focus(); }
  const al = t.closest('[data-allow]'); if (al) return allowDomain(al.dataset.allow, true);
  const un = t.closest('[data-unallow]'); if (un) return allowDomain(un.dataset.unallow, false);
  const dn = t.closest('[data-deny]'); if (dn) return denyDomain(dn.dataset.deny, true);
  const udn = t.closest('[data-undomblock]'); if (udn) return denyDomain(udn.dataset.undomblock, false);
  const th = t.closest('#thSeg button'); if (th) return setTheme(th.dataset.th);
  if (t.closest('#agInstall')) return agInstall();
  if (t.closest('#agRemove')) return agRemove();
  if (t.closest('#agDrop')) return agDrop();
  if (t.closest('#agPass')) return agPass();
  if (t.closest('#adUpdate')) { adUpd.at = Date.now(); adUpd.focus = document.activeElement === t.closest('#adUpdate'); drawAdSettings();
    return call('x', 'adblock_update', {}).then(() => toast('Updating the block list'), f => { adUpd.at = 0; drawAdSettings(); failed(f); }); }
  const ap = t.closest('[data-app]'); if (ap) { S.q = $('q').value = ap.dataset.app; go('clients'); const f = visible()[0]; if (f) { S.sel = f.mac; drawList(); drawDetail(); } return toast(`Showing devices that use ${ap.dataset.app}`); }
  if (t.closest('[data-upf]')) { S.status = { on: true, off: false }; S.bands = { 5: false, 2.4: false, 6: false, wired: false, unknown: false }; S.types = {}; S.nets = {}; S.aps = {}; drawFilters.h = drawFilters.c = drawFilters.n = drawFilters.a = ''; return go('clients'); }
  const ra = t.closest('[data-roamall]'); if (ra) { S.roamAll = S.roamAll === ra.dataset.roamall ? null : ra.dataset.roamall; drawDetail(); return; }
  const d = t.closest('[data-dev]'); if (d) { if (S.view === 'clients') pick(d.dataset.dev); else go('clients', d.dataset.dev); }
});
/* New design, phone: the More sheet. A tap outside closes it and does nothing else; Escape closes it too */
function setMore(open) { const r = $('navMore').closest('.rail'), was = r.classList.contains('open'); r.classList.toggle('open', open); $('navMore').setAttribute('aria-expanded', open);
  if (open && !was) r.querySelector('button[data-view="map"]').focus(); }
document.addEventListener('click', e => { const r = $('navMore').closest('.rail'); if (r.classList.contains('open') && !r.contains(e.target)) { e.stopPropagation(); e.preventDefault(); setMore(false); } }, true);
document.addEventListener('keydown', e => { if (e.key === 'Escape' && $('navMore').closest('.rail').classList.contains('open')) { setMore(false); $('navMore').focus(); } });
document.addEventListener('keydown', e => {
  const t = e.target; if (t.matches && t.matches('g[data-upf]') && (e.key === 'Enter' || e.key === ' ')) { e.preventDefault(); return t.dispatchEvent(new MouseEvent('click', { bubbles: true })); }
  if (!t.matches || !t.matches('li[data-dev], g[data-dev]')) return;
  if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); t.dispatchEvent(new MouseEvent('click', { bubbles: true })); document.querySelector(`#clist li[data-dev="${t.dataset.dev}"]`)?.focus(); }
  else if (t.tagName === 'LI' && (e.key === 'ArrowDown' || e.key === 'ArrowUp')) { e.preventDefault(); (e.key === 'ArrowDown' ? t.nextElementSibling : t.previousElementSibling)?.focus(); }
});
document.addEventListener('change', e => {
  const t = e.target;
  if (t.id === 'adOn' || t.id === 'adOn2') return toggleAd(t.checked);
  if (t.id === 'sitesOn') return setSites(t.checked);
  if (t.id === 'dnsProv') return setDnsProvider(t.value);
  if (t.id === 'devPrivacy' && D.byMac[S.sel]) return devicePrivacy(D.byMac[S.sel], t.checked);
  if (t.dataset.band) S.bands[t.dataset.band] = t.checked;
  else if (t.dataset.type) S.types[t.dataset.type] = t.checked;
  else if (t.dataset.net != null) S.nets[t.dataset.net] = t.checked;
  else if (t.dataset.apf) S.aps[t.dataset.apf] = t.checked;
  else if (t.dataset.status) S.status[t.dataset.status] = t.checked;
  else return;
  drawFilters(); drawList();
});
$('q').addEventListener('input', e => { S.q = e.target.value.trim(); if (D) drawList(); });
$('cSort').addEventListener('change', e => { S.deviceSort = e.target.value; saveUI(); if (D) drawList(); });
$('flowQ').addEventListener('input', drawFlows);
$('flowProto').addEventListener('change', drawFlows);
$('log').addEventListener('click', e => { if (e.target.id === 'flowClear') { $('flowQ').value = $('flowProto').value = ''; drawFlows(); $('flowQ').focus(); } });
$('eQ').addEventListener('input', e => { LG.q = e.target.value; drawEvents(); });
$('eQ').addEventListener('keydown', e => { if (e.key === 'Escape' && LG.q) { e.target.value = LG.q = ''; drawEvents(); } });
['dTbl', 'eList'].forEach(id => $(id).addEventListener('scroll', () => $('main').dispatchEvent(new Event('scroll')), { passive: true }));   // the lists scroll inside their cards: close the tooltip and menu as the page scroll does
$('redact').addEventListener('click', () => setRedact(!root.classList.contains('redact')));
const setTheme = t => { kitTheme(t); drawTheme(); if (S.view === 'dash' && D) drawChart(); };   // the topbar button and the Settings control both come here
$('theme').addEventListener('click', () => setTheme(root.dataset.theme === 'dark' ? 'light' : 'dark'));
// Settings section index (New design): jump to a section without touching the URL hash, and mark the one in view
function sIdx() { if (S.view !== 'settings') return;
  // a section counts as reached once its top is within its scroll margin (where a jump puts it, title above the card) and 16px
  const m = $('main'), top = m.getBoundingClientRect().top + 16, ls = [...$('sIdx').children];
  let on = ls[0]; for (const a of ls) { const c = $(a.hash.slice(1)); if (c && !c.hidden && c.getBoundingClientRect().top <= top + (parseFloat(getComputedStyle(c).scrollMarginTop) || 0)) on = a; }
  // the last short sections can't reach the top: at the bottom, the one just jumped to (its title has the focus), else the last
  if (m.scrollTop + m.clientHeight >= m.scrollHeight - 2) { const f = document.activeElement, h = f && f.matches('#v-settings h2[tabindex="-1"]') ? f : null;
    on = (h && ls.find(a => h.closest(a.hash))) || ls[ls.length - 1]; }
  ls.forEach(a => a.classList.toggle('on', a === on)); }
$('sIdx').addEventListener('click', e => { const a = e.target.closest('a'); if (!a) return; e.preventDefault();
  const c = $(a.hash.slice(1)); c.scrollIntoView({ block: 'start', behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth' });
  (c.querySelector('h2') || c).setAttribute('tabindex', '-1'); (c.querySelector('h2') || c).focus({ preventScroll: true }); sIdx(); });   // (at the bottom already: no scroll follows)
$('main').addEventListener('scroll', sIdx, { passive: true });
$('allowForm').addEventListener('submit', e => {
  e.preventDefault(); const d = $('allowIn').value.trim().toLowerCase().replace(/^https?:\/\//, '').replace(/[/:].*$/, '');
  if (!DOMAIN.test(d) || d.length > 253) { $('allowErr').textContent = 'Enter a domain like example.com.'; $('allowIn').setAttribute('aria-invalid', 'true'); return $('allowIn').focus(); }
  $('allowErr').textContent = ''; $('allowIn').removeAttribute('aria-invalid'); $('allowIn').value = ''; allowDomain(d, true);
});
$('allowIn').addEventListener('input', () => { $('allowErr').textContent = ''; $('allowIn').removeAttribute('aria-invalid'); });
$('denyForm').addEventListener('submit', e => {
  e.preventDefault(); const d = $('denyIn').value.trim().toLowerCase().replace(/^https?:\/\//, '').replace(/[/:].*$/, '');
  if (!DOMAIN.test(d) || d.length > 253) { $('denyErr').textContent = 'Enter a domain like tracker.example.com.'; $('denyIn').setAttribute('aria-invalid', 'true'); return $('denyIn').focus(); }
  $('denyErr').textContent = ''; $('denyIn').removeAttribute('aria-invalid'); $('denyIn').value = ''; denyDomain(d, true);
});
$('denyIn').addEventListener('input', () => { $('denyErr').textContent = ''; $('denyIn').removeAttribute('aria-invalid'); });
$('signout').addEventListener('click', async () => {
  try { await call('x', 'logout', {}); } catch (f) { if (f.kind === 'network') return toast('The router is not answering, so you are still signed in', 'bad'); }
  document.cookie = 'nd_key=; path=/; max-age=0; SameSite=Strict'; /* rename-shim: old script-set cookie, one release */
  lastStateRev = null; lastEvRev = null; lastRawEvents = null; clearTimeout(pollTimer);
  $('keyin').value = ''; showKey('Signed out. Enter the key to sign back in.');
});
if ($('resetAllBtn')) $('resetAllBtn').addEventListener('click', async () => {
  const ok = window.confirm('Erase all saved dates, traffic history, websites, per-device data, and offline device names? Currently active devices will stay listed and fresh tracking will restart immediately. This cannot be undone.');
  if (!ok) return;
  const btn = $('resetAllBtn');
  btn.disabled = true;
  const prev = btn.textContent;
  btn.textContent = 'Erasing…';
  try {
    await call('x', 'reset_all', {});
    toast('History and device data erased. Reloading…');
    setTimeout(() => location.reload(), 600);
  } catch (f) {
    btn.disabled = false;
    btn.textContent = prev;
    failed(f, 'Could not erase history and device data.');
  }
});
// charts and the map are drawn in real pixels, so redraw them when their box changes width
const watch = (el, fn) => { let w = 0; const f = () => { const n = el.clientWidth; if (n && n !== w) { w = n; if (D) fn(); } };
  if (window.ResizeObserver) new ResizeObserver(f).observe(el); else addEventListener('resize', f); };
watch($('topoBox'), drawTopo);
try { matchMedia('(max-width:768px)').addEventListener('change', () => { if (D && S.view === 'clients' && S.sel) drawDetail(true); }); } catch (e) {}
// Home: the chart fills the height the left column leaves it, so any size change redraws it; tile counts follow the width
if (window.ResizeObserver) new ResizeObserver(() => { if (D && S.view === 'dash') { drawChart(); drawWifi(); drawWho(); } }).observe($('cPlot'));
if (window.ResizeObserver) new ResizeObserver(() => { if (D && S.view === 'radios') { drawRadioSwarms(); drawRadioCov(); } }).observe($('rCov').parentNode);
if (document.fonts && document.fonts.ready) document.fonts.ready.then(() => { if (D && S.view === 'dash') { drawChart(); drawWifi(); } if (D && S.view === 'radios') { drawRadioSwarms(); drawRadioCov(); } });
// what the newer pages (insights.js) use from here
// menus: other pages add theirs (see insights.js). logsFilter: set by a Home crash link, read and cleared by Logs.
/* Our own sentences kept in tables (level and option descriptions, error texts) say "this
   router"; on an access point they say what it is. For that copy only: never for a rendered
   page, which also holds names people typed, Wi-Fi names nearby and rows of data. Sentences
   built where they are shown use BOX() / LK.box() instead. */
const boxed = t => !(D && D.ap) ? t : String(t)
  .replace(/\b(this|the|your|This|The|Your) router\b/g, '$1 ' + BOX())
  .replace(/\bRouter (?=load\b|events\b)/g, Box() + ' ').replace(/\bdashboard and router\b/g, 'dashboard and ' + BOX());
// the Access points page (aps.js): its place in the history (go('aps', id), back), and the shared helpers it draws with
// leave a box's page for the list (it was removed): back when the list is the page before it, else the list in its place
const apLeave = () => new Promise(res => { const st = history.state;
  if (S.view === 'aps' && st && st.lk && st.from === 'aps') { addEventListener('popstate', () => setTimeout(res), { once: true }); history.back(); }
  else { S.ap = null; record(false); render(); res(); } });
const apKit = { go, back, leave: apLeave, toList: () => { S.ap = null; record(false); }, cur: () => S.view === 'aps' ? S.ap : null, view: () => S.view, refresh: () => poll(), gl, clk, durH, dayName, dbm, sigSt, sigPos, mbps, mbpsOr, nodeNm, andList, failed,
  brandSvg, BRAND, SIG_GOOD, clampTitles, nowS, Box: () => Box(), BOX: () => BOX(), AP_BLOCKED, ownName: () => ownName() };
// the VPN page (vpn.js): its place in the history and the helpers it draws with
const vpnKit = { go, refresh: () => poll(), failed, gl, bytes, ago, mbps, mbpsOr, isRandom, clampTitles, nowS, view: () => S.view, SHIELD: VPN_SHIELD };
window.LK = { ask, appTile, svgI, devIcon, drawBanner, D: () => D, DAYC: () => DAYC, ensureDays: ensureDevDays, ap: apKit, vpn: vpnKit, box: () => D ? BOX() : 'router', Box: () => D ? Box() : 'Router', boxed, isp: () => D && D.isp, homeCC: () => D && D.wan && D.wan.home_cc, logsFilter: null, chanBand: null,
  menus: { nodes: nodeMenu, day: () => D.days.slice().reverse().map(d => ({ t: dayName(d), on: d === dayPick, go: () => setDay(d) })),
    daymore: () => [{ t: 'Download usage totals (CSV)', go: dayDownload }],
    clientsmore: () => [{ t: 'Download shown devices (CSV)', go: deviceDownload }],
    evmore: () => [{ t: LG.f === 'all' && !LG.q.trim() ? 'Download events (CSV)' : `Download these ${evShown().length} (CSV)`, go: evDownload },
      { t: 'Copy as text', go: () => copyText(evShown().map(evText).join('\n'), `${plural(evShown().length, 'event')} copied`) }],
    hrange: () => Object.keys(HR).map(k => ({ t: HR[k][2], on: S.range === k, go: () => { S.range = k; S.hi = null; saveUI(); drawChartHead(); drawChart(); } })) } };
// lookout on an access point paired with its main router (the feeder role) has no dashboard: one line says where
// its devices show (its main router's address and dashboard port, when the access point knows them: PM.feederLine)
function feederPage(main, port) {
  const l = PM.feederLine(main, port);
  document.title = 'Lookout Mxv';
  document.body.innerHTML = `<main class="feeder"><p>${esc(l.t)}${l.href ? ` <a href="${esc(l.href)}">${esc(l.a)}</a>.` : ''}</p></main>`;
  return 'feeder';
}
// the address picks the page (an address no page owns shows Home and becomes /); on a reload history.state
// still holds the open device. A fragment (#setup=<code> for the wizard) stays for the code below.
{ const v = routeView() || 'dash', st = history.state && history.state.lk && history.state.view === v ? history.state : null;
  S.view = v; if (st) { if (st.sel) S.sel = st.sel; S.md = !!st.md; if (v === 'aps') S.ap = st.ap || null; if (v === 'logs') { usageMac = st.usage || null; dayPick = st.day || null; } } record(false); }
symInit(); kitTheme(root.dataset.theme, false); setRedact(root.classList.contains('redact')); apFirstPaint(); render(); loadHelloMeta();
// first run (plan 16.2): op=state answers 403 { error: "setup" } until setup is complete and
// 403 { error: "feeder" } in feeder mode, so boot goes straight to poll() without an extra RTT.
try { const u = new URL(location.href); if (u.searchParams.has('_v')) { u.searchParams.delete('_v'); history.replaceState(history.state, '', u.pathname + u.search + u.hash); } } catch (e) {}
if (!luciCode) poll();
})();
