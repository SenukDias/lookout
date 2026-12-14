/* Device identity is derived from the view model, never from a remote lookup. */
(() => {
const rules = window.LOOKOUT_DEVICE_RULES;
const types = {
  appliance: 'Appliance', audio: 'Audio receiver or soundbar', camera: 'Camera', climate: 'Climate control',
  pc: 'Desktop', reader: 'E-reader', energy: 'Energy monitor', console: 'Game console', laptop: 'Laptop',
  light: 'Light', lock: 'Lock or garage door', media: 'Media player', storage: 'Network storage',
  network: 'Network equipment', phone: 'Phone', plug: 'Plug or switch', printer: 'Printer', vacuum: 'Robot vacuum',
  gw: 'Router', sensor: 'Sensor', server: 'Server', board: 'Single-board computer', hub: 'Smart hub',
  iot: 'Smart-home device', speaker: 'Speaker', tablet: 'Tablet', tv: 'TV', vehicle: 'Vehicle or charger', wearable: 'Wearable'
};
const valid = id => Object.prototype.hasOwnProperty.call(types, id);
const makers = new Map();
// A local registry can fill in maker labels, never replace curated type hints.
for (const row of [...(rules.extra || []), ...(rules.makers || [])]) {
  for (const prefix of row[2].split(' ')) makers.set(prefix, row);
}
const prettyHost = h => h && h.replace(/^(MacBook)(Pro|Air)/i, '$1 $2').replace(/^(iPhone|iPad|iMac)(?=[A-Z0-9])/, '$1 ').replace(/[-_]+/g, ' ').trim();
const normalize = text => text.toLowerCase().replace(/[^a-z0-9]+/g, ' ').trim();
const brandKey = name => normalize(name).replace(/ /g, '');
const brands = new Map(rules.brands.map(name => [brandKey(name), name]));
const platforms = new Set(rules.platforms.map(brandKey));
const aliases = new Map([['philipslighting', 'philipshue'], ['yeelink', 'yeelight']]);

function product(text) {
  if (!text) return null;
  const words = normalize(text);
  for (const [pattern, key, maker] of rules.products) {
    if (pattern.test(words)) return { key, maker };
  }
  for (const token of words.split(' ')) {
    if (brands.has(token)) return { key: token, maker: brands.get(token) };
    if (platforms.has(token)) return { key: token };
  }
  return null;
}

function brandFor(maker, model, d) {
  const item = product(model) || product(d.host) || product(d.mdns?.name) || product(d.name);
  if (!maker) return item;
  const key = brandKey(maker);
  // Keep product-specific marks (e.g. a console) when the maker agrees.
  const known = product(maker);
  if (item?.maker && (brandKey(item.maker) === key || item.maker === known?.maker)) return item;
  return { key: aliases.get(key) || known?.key || key, maker };
}

function classify(d, remembered) {
  const md = d.mdns || {}, mac = typeof d.mac === 'string' ? d.mac.toLowerCase() : '';
  const prefix = mac.slice(0, 8).replace(/:/g, '');
  const [vendor, hint] = makers.get(prefix) || [];
  const model = md.model || '';
  const match = model && rules.models.find(([pattern]) => pattern.test(model));
  const reported = (md.maker || '').trim() || match?.[2] || vendor || '';
  const mark = brandFor(reported, model, d);
  const maker = reported || mark?.maker || '';
  const label = d.name || md.name || prettyHost(d.host) || `${maker || 'Device'} ${mac.slice(-8)}`;
  const result = (ic, confidence, reason) => ({
    ic, kind: types[ic] || 'Unknown device', label, maker, model, family: match?.[3] || '', confidence, reason,
    brand: valid(d.device_type) ? null : mark?.key || null
  });
  if (valid(d.device_type)) return result(d.device_type, 'Confirmed', 'Confirmed by you');

  // Rank evidence, not probabilities. A source can vote only once for each type.
  const votes = new Map();
  function vote(ic, source, rank) {
    if (!valid(ic)) return;
    if (!votes.has(ic)) votes.set(ic, { ic, rank, sources: new Set() });
    const v = votes.get(ic);
    v.rank = Math.max(v.rank, rank);
    v.sources.add(source);
  }
  function words(text, source, rank) {
    if (!text) return;
    const value = normalize(text);
    for (const [ic, re] of rules.names) {
      if (!re.test(value)) continue;
      // A room name like "TV" alongside "light" is usually a location.
      const generic = ic === 'iot' || (ic === 'tv' && !/bravia|android ?tv|smart ?tv|roku tv/.test(value));
      vote(ic, source, generic ? 1 : rank);
    }
  }
  const services = md.services || [];
  if (services.includes('homekit')) {
    vote(rules.categories[md.category], 'accessory category', 7);
    vote('iot', 'smart-home service', 1);
  }
  if (match) vote(match[1], 'model', 7);
  else words(model, 'model', 6);
  for (const service of services) vote(rules.services[service], 'advertised service', 5);
  if (hint && reported.toLowerCase().includes(vendor.toLowerCase())) vote(hint, 'manufacturer', hint === 'iot' ? 1 : 4);
  words(d.host, 'hostname', 3);
  words(md.name, 'advertised name', 3);
  words(d.name, 'custom name', 2);
  // Shared services and apps can corroborate a type, but never establish one.
  if (votes.has('speaker') && services.includes('raop')) vote('speaker', 'audio service', 1);
  if (votes.has('console') && (d.apps || []).some(a => a[0] === 'PlayStation')) vote('console', 'app activity', 1);
  const score = v => v.rank * 10 + v.sources.size;
  const [best, next] = [...votes.values()].sort((a, b) => score(b) - score(a));
  if (next && score(best) === score(next)) return result('unknown', 'Unknown', 'Conflicting device details');
  // A live station can inherit a MAC. Only fill an otherwise unknown offline row.
  if (!best && d.offline && !d.private && valid(remembered))
    return result(remembered, 'Likely', 'Previously identified in this tab');
  if (!best) return result('unknown', 'Unknown', 'Not enough device details');
  const sources = [...best.sources].slice(0, best.rank >= 5 ? 1 : 2).join(' and ');
  return best.rank >= 5 ? result(best.ic, 'Identified', `Identified by ${sources}`)
    : result(best.ic, 'Likely', `Likely match from ${sources}`);
}

// Keep only reliable automatic types, not names, models or traffic. Refresh at most hourly.
function memory(storage) {
  const key = 'lookout_device_types', hour = 3600000;
  const validMac = mac => typeof mac === 'string' && /^[0-9a-f]{2}(?::[0-9a-f]{2}){5}$/i.test(mac);
  let entries = new Map();
  try {
    const saved = JSON.parse(storage.getItem(key));
    if (saved?.version === rules.version) entries = new Map(saved.entries);
  } catch (_) { /* Storage may be disabled. */ }
  function save() {
    while (entries.size > 256) entries.delete(entries.keys().next().value);
    try {
      if (entries.size) storage.setItem(key, JSON.stringify({ version: rules.version, entries: [...entries] }));
      else storage.removeItem(key);
    } catch (_) { /* In-memory only. */ }
  }
  function apply(devices, now = Date.now()) {
    let dirty = false;
    for (const [mac, v] of entries) {
      if (!validMac(mac) || !valid(v?.ic) || !(v.time <= now && now - v.time < 24 * hour)) { entries.delete(mac); dirty = true; }
    }
    for (const d of devices) {
      if (!validMac(d.mac)) { d._c = classify(d); continue; }
      const old = entries.get(d.mac);
      d._c = classify(d, old?.ic);
      if (!d.private && !d.offline && d._c.confidence === 'Identified') {
        if (old?.ic !== d._c.ic || now - old.time >= hour) {
          entries.set(d.mac, { ic: d._c.ic, time: now }); dirty = true;
        }
      } else if (old && (d.private || d.device_type || old.ic !== d._c.ic)) {
        entries.delete(d.mac); dirty = true;
      }
    }
    if (dirty) save();
  }
  return { apply, forget(mac) { if (entries.delete(mac)) save(); }, clear() { entries.clear(); save(); } };
}
window.LOOKOUT_IDENTITY = { types, classify, memory };
})();
