// The browser modules that hold no page code, tested through their interfaces in Node (no npm
// packages, no browser): router/www/call.js with a stubbed fetch, the redaction in router/www/kit.js
// as pure strings, and router/www/model.js replaying the golden state documents (schema 2, and the
// schema 1 upgrade) plus its one insights loader. Each file runs in a node:vm context, as the plain
// <script> it is in the page.
//   node dev/test-ui.mjs          (dev/test.sh runs it when Node is installed)
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { gunzipSync } from "node:zlib";
import vm from "node:vm";

const ROOT = new URL("..", import.meta.url).pathname;
// LOOKOUT_WWW can point at a staged package or tarball's www directory. A package keeps its larger
// scripts and stylesheets only compressed (app.js.gz, no app.js: packaging/manifest, wwwz).
const www = process.env.LOOKOUT_WWW, wwwPrefix = "router/www/";
const read = p => {
  if (!(www && p.startsWith(wwwPrefix))) return readFileSync(ROOT + p, "utf8");
  const f = www + "/" + p.slice(wwwPrefix.length);
  return existsSync(f) ? readFileSync(f, "utf8") : gunzipSync(readFileSync(f + ".gz")).toString("utf8");
};
const json = p => JSON.parse(read(p));

let n = 0, failed = 0;
function check(what, got, want) {
  n++;
  const g = JSON.stringify(got), w = JSON.stringify(want);
  if (g !== w) { failed++; console.log(`  FAIL  ui: ${what}\n        expected ${w}\n        got      ${g}`); }
}
const ok = (what, v) => check(what, !!v, true);

{
  const app = read("router/www/app.js");
  const ctx = page(["device-rules.js", "identity.js"]);
  const { classify, types, memory } = ctx.LOOKOUT_IDENTITY, rules = ctx.LOOKOUT_DEVICE_RULES;
  const fixtures = json("tests/fixtures/device-types.json");
  const schema = json("docs/schema/state.v2.schema.json").$defs.device_type.enum;
  check("manual picker matches the state schema", Object.keys(types).sort(), schema.sort());
  const icons = vm.runInNewContext(app.slice(app.indexOf("const ICON ="), app.indexOf("const svgI")) + "ICON");
  for (const id of schema) ok(`device shape and example: ${id}`, icons[id] && fixtures.some(([, want]) => want === id));
  for (const [input, want, confidence] of fixtures) {
    const c = classify(input);
    check(`device ${JSON.stringify(input)}`, c.ic, want);
    if (confidence) check(`confidence ${JSON.stringify(input)}`, c.confidence, confidence);
  }
  const withoutMakers = { ...rules }; delete withoutMakers.makers;
  const minimal = page(["identity.js"], { LOOKOUT_DEVICE_RULES: withoutMakers }).LOOKOUT_IDENTITY;
  check("no maker table still detects devices by service", minimal.classify({ mdns: { services: ["printer"] } }).ic, "printer");
  const prefixes = new Set();
  for (const [maker, hint, list] of rules.makers) for (const p of list.split(" ")) {
    ok(`unique universal prefix: ${p}`, /^[a-f0-9][048c][a-f0-9]{4}$/.test(p) && !prefixes.has(p));
    prefixes.add(p);
    const c = classify({ mac: p.match(/../g).join(":") + ":00:00:00" });
    check(`maker: ${p}`, [c.maker, c.ic], [maker, hint || "unknown"]);
  }
  const device = { mac: "44:4F:8E:00:00:01", name: "downlight tv left" };
  for (const prefix of ["44:4F:8E", "6c:29:90", "cc:40:85", "d8:a0:11", "24:0f:9b", "44:a6:42"]) {
    check(prefix + " beats TV in name", classify({ mac: prefix + ":00:00:01", name: "tv" }).ic, /^(24|44:a6)/.test(prefix) ? "camera" : "light");
  }
  check("WiZ downlight", classify(device).ic, "light");
  const blankMaker = classify({ mac: device.mac, mdns: { maker: "   " } });
  check("blank maker preserves the manufacturer's type hint", [blankMaker.maker, blankMaker.ic], ["WiZ", "light"]);
  check("a different reported maker suppresses the prefix hint",
    classify({ mac: device.mac, mdns: { maker: "Other" } }).ic, "unknown");
  check("unnamed device keeps its maker", classify({ mac: "60:32:b1:70:93:89" }).label, "TP-Link 70:93:89");
  check("mDNS printer", classify({ ...device, mdns: { services: ["printer"] } }).ic, "printer");
  check("manual type wins without replacing model", classify({ ...device, device_type: "plug", mdns: { model: "AppleTV14,1" } }).model, "AppleTV14,1");
  check("independent clues", classify(device).reason, "Likely match from manufacturer and custom name");
  const assets = page(["icons.js"]), logos = assets.LOOKOUT_BRAND;
  for (const [maker] of rules.makers) {
    const { brand } = classify({ mdns: { maker } });
    ok(`bundled mark for ${maker}`, logos[brand]);
  }
  for (const [key, logo] of Object.entries(logos)) {
    ok(`offline logo: ${key}`, logo.p && logo.c || logo.img?.startsWith("data:image/png;base64,") || logo.g && assets.LOOKOUT_GOOGLE_G);
  }
  for (const [input, expected] of [
    [{ host: "iPhone" }, "apple"], [{ host: "coffee-machine" }, null],
    [{ host: "PS5-123", mdns: { maker: "Sony" } }, "playstation"],
    [{ host: "Galaxy-Tab-S8" }, "samsung"], [{ host: "OnePlus-Nord" }, "oneplus"],
    [{ mdns: { maker: "Apple, Inc." } }, "apple"], [{ mdns: { model: "Google Nest Mini" } }, "google"],
    [{ mac: "24:0F:9B:00:00:01", name: "Samsung TV" }, "hikvision"],
    [{ apps: [["Apple", 8]] }, null], [device, "wiz"], [{ ...device, device_type: "light" }, null]
  ]) check(`brand: ${JSON.stringify(input)}`, classify(input).brand, expected);
  const renderContext = { window: assets, ICON: icons, deviceIcons: new Map(), esc: String };
  const renderIcon = vm.runInNewContext(app.slice(app.indexOf("const svgI ="), app.indexOf("const appLogo =")) +
    app.slice(app.indexOf("function customIcon("), app.indexOf("\n}", app.indexOf("function customIcon(")) + 2) + "\n" +
    app.slice(app.indexOf("const defaultIcon ="), app.indexOf("const VIEWS =")) + "\ndevIcon", renderContext);
  const draw = (data, topology = false) => renderIcon({ mac: data.mac, _c: classify(data) }, 16, topology);
  ok("PNG brand uses the right element for the view", draw(device).startsWith("<img ") && draw(device, true).startsWith("<image "));
  ok("manual selection replaces a known brand", draw({ ...device, device_type: "plug" }).includes(icons.plug));
  renderContext.deviceIcons.set(device.mac, "demo-_");
  ok("custom icon overrides a brand and manual type in the list and topology",
    draw(device).includes("data:image/png;base64,demo+/") && draw({ ...device, device_type: "plug" }, true).includes('<image class="user-icon'));
  renderContext.deviceIcons.clear();
  ok("unbundled maker falls back to type", draw({ host: "printer", mdns: { maker: "Unlisted" } }).includes(icons.printer));
  ok("unknown maker and type use question mark", draw({ mac: "02:00:00:00:00:01" }).includes(icons.unknown));
  ok("vector logo instead of laptop shape", draw({ host: "MacBookPro" }).includes(logos.apple.p));
  const { deviceHeading, typeNote } = vm.runInNewContext(
    app.slice(app.indexOf("const SVC ="), app.indexOf("const devIcon =")) +
    app.slice(app.indexOf("function typeNote("), app.indexOf("const netOf =")) + "({ deviceHeading, typeNote })",
    { devIcon: () => "", esc: String, netOf: () => "", vpnDv: () => null, away: () => false });
  const light = { ...device, _c: classify(device) };
  const heading = deviceHeading(light);
  ok("type and maker open the editor without putting the reason in the header",
    heading.includes('data-act="rename"') && heading.includes("Light · WiZ") && !heading.includes(light._c.reason));
  const offline = deviceHeading({ offline: true, blocked: true, _c: classify({}) });
  ok("offline header retains status and omits the separator for an unknown maker",
    offline.includes("Offline") && offline.includes("Blocked") && !offline.includes("Unknown device ·"));
  const override = { ...device, device_type: "plug" };
  override._c = classify(override);
  check("saved manual type is confirmed only for that choice", typeNote(override, light._c, "plug"), "Confirmed by you");
  check("returning to Automatic explains the detected type", typeNote(override, light._c, "auto"), light._c.reason);
  ok("a pending manual choice does not claim automatic evidence", !typeNote(light, light._c, "plug").includes(light._c.reason));
  const speaker = { mdns: { model: "HomePod1,1", services: ["airplay", "raop"] } };
  speaker._c = classify(speaker);
  const note = typeNote(speaker, speaker._c, "auto");
  ok("model and services remain in the editor", note.includes("HomePod1,1") && note.includes("Offers AirPlay") && !note.includes("AirPlay audio"));
  let saved;
  const store = { getItem: () => saved, setItem: (_, v) => { saved = v; }, removeItem: () => { saved = null; } };
  const mac = "02:00:00:00:00:01", online = { mac, name: "Office", mdns: { services: ["printer"] } };
  const gone = { mac, offline: true };
  for (const missing of ["", undefined, "invalid", 42]) {
    const detected = { ...online, mac: missing }, other = { mac: missing, offline: true };
    memory(store).apply([detected, other], 0);
    check("no shared type without a valid MAC: " + missing, [detected._c.ic, other._c.ic, !!saved], ["printer", "unknown", false]);
  }
  saved = JSON.stringify({ version: rules.version, entries: [["", { ic: "printer", time: 0 }]] });
  const anonymous = { mac: "", offline: true };
  memory(store).apply([anonymous], 1);
  check("old empty keys are purged before lookup", [anonymous._c.ic, saved], ["unknown", null]);
  memory(store).apply([online], 0);
  ok("remember type, not name or model", saved && !saved.includes("Office"));
  memory(store).apply([gone], 1000);
  check("offline after reload", [gone._c.ic, gone._c.confidence], ["printer", "Likely"]);
  memory(store).apply([gone], 86400000);
  check("offline does not extend expiry", gone._c.ic, "unknown");
  memory(store).apply([online], 0);
  memory(store).apply([{ mac, private: true }], 1);
  check("privacy removes remembered type", saved, null);
  memory(store).apply([{ mac, host: "tv" }], 2);
  check("never remember guesses", saved, null);
  for (const [detail, expected] of [[{}, "unknown"], [{ host: "iPhone" }, "phone"], [{ mdns: { model: "iPad14,3" } }, "tablet"]]) {
    memory(store).apply([online], 10);
    const live = { mac, ...detail };
    memory(store).apply([live], 11);
    check("live evidence at a reused MAC: " + expected, live._c.ic, expected);
    memory(store).apply([gone], 12);
    check("the old type cannot reappear offline: " + expected, gone._c.ic, expected === "tablet" ? "tablet" : "unknown");
  }
  check("offline evidence beats a remembered type", classify({ mac, offline: true, host: "iPhone" }, "printer").ic, "phone");
}

{
  const app = read("router/www/app.js");
  const part = (start, end) => app.slice(app.indexOf(start), app.indexOf(end, app.indexOf(start)));
  let now = 0, reads = 0, resolveRead, saved;
  const status = { textContent: "" };
  const ctx = page([], {
    Date: { now: () => now }, $: () => status, S: { sel: "m" }, D: { byMac: { m: { mac: "m", _c: { label: "Device" } } } },
    document: { querySelector: () => null }, prep() {}, render() {}, toast() {}, failed(e) { throw e; },
    ask: async () => ({ name: "Office", device_type: "printer", icon: "local" }),
    call: async (_, op, body) => {
      if (op === "rename") { saved = body; return; }
      if (++reads === 1) throw Error("network");
      return new Promise(resolve => { resolveRead = resolve; });
    }
  });
  const api = vm.runInContext(part("let deviceIcons =", "function customIcon(") +
    part("async function act(kind)", "document.addEventListener('click'") +
    "({ loadDeviceIcons, act, deviceIcons, pending: () => iconRequest })", ctx);
  await api.act("rename");
  check("a failed icon request cannot block a rename", saved?.name, "Office");
  saved = null;
  api.deviceIcons.clear();
  now = 29000; api.loadDeviceIcons();
  check("failed icon reads back off", reads, 1);
  now = 30000; api.loadDeviceIcons();
  check("the next eligible poll retries without sign-in", reads, 2);
  const edit = api.act("rename");
  await new Promise(resolve => setImmediate(resolve));
  check("a pending icon fetch cannot block a rename", saved?.name, "Office");
  check("opening the editor shares an in-flight read", reads, 2);
  resolveRead({ icons: { m: "old", other: "saved" } });
  await edit; await api.pending();
  check("a late response preserves new uploads", [...api.deviceIcons], [["m", "local"], ["other", "saved"]]);
  now += 60000; api.loadDeviceIcons();
  check("successful icon loads stay cached", reads, 2);
}

// a page-like context: window is the global; fetch is whatever the test sets
function page(files, extra = {}) {
  const ctx = { console, setTimeout, clearTimeout, URLSearchParams, Date, ...extra };
  ctx.window = ctx; vm.createContext(ctx);
  for (const f of files) vm.runInContext(read(`router/www/${f}`), ctx, { filename: f });
  return ctx;
}

/* ---------- device refresh and history ---------- */
{
  const app = read("router/www/app.js");
  const part = (start, end) => app.slice(app.indexOf(start), app.indexOf(end, app.indexOf(start)));
  const handlers = {}, timers = new Set();
  const listen = (name, fn) => { handlers[name] = fn; };
  const P = page(["call.js", "model.js"], {
    addEventListener: listen, $: () => ({ addEventListener: listen, hidden: true, querySelector: () => null }),
    setTimeout: fn => { timers.add(fn); return fn; }, clearTimeout: fn => timers.delete(fn),
    AbortController, S: {}, D: { byMac: {} }, DAYC: {}, deviceRates: new Map()
  });
  const pressed = vm.runInContext(part("let pressed =", "function drawList()") + "() => pressed", P);
  handlers.pointerdown({ pointerId: 1 });
  handlers.pointerdown({ pointerId: 2 });
  handlers.pointerup({ pointerId: 1 });
  check("devices: ignore a different pointer's release", pressed(), 2);
  for (const expire of timers) expire();
  check("devices: a lost release eventually allows refresh", pressed(), null);
  for (const event of ["pointerup", "pointercancel", "blur"]) {
    handlers.pointerdown({ pointerId: 3 });
    handlers[event]({ pointerId: 3 });
    check("devices: release and clear timer on " + event, [pressed(), timers.size], [null, 0]);
  }

  P.call = P.LOOKOUT_CALL.call;
  vm.runInContext(part("let historyRequest =", "function deviceRecords("), P);
  for (const phase of ["headers", "body"]) {
    let signal;
    P.fetch = (_, init) => {
      signal = init.signal;
      const stall = () => new Promise((_, reject) => signal.addEventListener("abort", () => reject(signal.reason)));
      return phase === "headers" ? stall() : { ok: true, status: 200, json: stall };
    };
    const pending = P.readDeviceDay(phase);
    await Promise.resolve();
    for (const expire of timers) expire();
    await pending;
    ok("activity: abort stalled " + phase + " without caching empty data", signal.aborted && P.DAYC[phase]._err);
  }
  const reads = [];
  P.fetch = (_, init) => new Promise(resolve => { reads.push({ resolve, signal: init.signal }); });
  const old = P.readDeviceDay("old");
  P.resetRecords();
  ok("activity: changing range cancels the outstanding read", reads[0].signal.aborted);
  const current = P.readDeviceDay("current");
  const response = { ok: true, status: 200, json: async () => ({ dev: { a: 1 } }) };
  reads[0].resolve(response);
  await old;
  check("activity: obsolete responses cannot refill the cache", P.DAYC.old, undefined);
  P.readDeviceDay("duplicate");
  check("activity: an obsolete response cannot release the new request", reads.length, 2);
  reads[1].resolve(response);
  await current;
  check("activity: a new range succeeds after a timeout and cancellation", [P.DAYC.current.dev, timers.size], [{ a: 1 }, 0]);

  const notices = [];
  let polls = 0;
  Object.assign(P, {
    ask: async () => true, drawDetail() {}, identity: { forget() {} }, poll: () => polls++,
    failed: f => notices.push(P.LOOKOUT_CALL.say(f)), toast: message => notices.push(message),
    fetch: async () => ({ ok: false, status: 400, json: async () => ({ error: "erase_days_incomplete" }) })
  });
  vm.runInContext(part("const privacyPending =", "async function act("), P);
  P.LOOKOUT_MODEL.ins.data = { days: { old: {} } };
  await P.devicePrivacy({ mac: "a", _c: { label: "Device" } });
  check("erase: discard the cached Insights and map data", P.LOOKOUT_MODEL.ins.data, null);
  check("erase: partial erasure invalidates cached days and refreshes state", [P.DAYC, polls], [{}, 1]);
  ok("erase: only the incomplete erasure warning appears", notices.length === 1 && notices[0].includes("daily files"));
}

/* ---------- coverage ---------- */
{
  let click, input, now = 10000, resolveRead;
  const chips = { set innerHTML(html) { input = html.includes("wRoomIn") ? { focus() {}, value: "" } : null; } };
  const ctx = page(["wifi.js"], {
    Date: { now: () => now }, setInterval() {}, document: { addEventListener(_, fn) { click = fn; } },
    LK: { D: () => ({}), box: () => "router" },
    LOOKOUT_KIT: { $: id => id === "wChips" ? chips : id === "wRoomIn" ? input : { classList: { contains: () => true } },
      arr: x => x || [], obj: x => x || {}, esc: String, si: () => "" },
    LOOKOUT_CALL: { call: (_, op) => op === "wifi" ? new Promise(resolve => { resolveRead = resolve; }) : { rooms: [{ n: "Office" }] } }
  });
  const w = ctx.LK_WIFI, empty = { mac: "phone", rooms: [] };
  const first = w.load(); resolveRead(empty); await first;
  const late = w.load();
  click({ target: { closest: s => ["#v-wifi", "#wAdd"].includes(s) } });
  input.value = "Off"; now += 3000; resolveRead(empty); await late;
  check("coverage: pending refresh keeps draft", input.value, "Off");
  const previous = resolveRead;
  now += 3000; w.draw();
  ok("coverage: draw does not start a poll while typing", previous === resolveRead);
  input.onkeydown({ key: "Escape" });
  const stale = w.load();
  click({ target: { closest: s => ["#v-wifi", "#wAdd"].includes(s) } });
  input.value = "Office"; input.onkeydown({ key: "Enter" }); await Promise.resolve(); await Promise.resolve();
  resolveRead(empty); await stale;
  check("coverage: stale read cannot undo save or discard live device", [w.data().rooms, w.data().mac], [[{ n: "Office" }], "phone"]);
}

/* ---------- call.js ---------- */
// a fake router: a list of [match, reply]; a reply is { status, body } or "drop" (no answer) or a function
function router(routes) {
  const log = [];
  const fetch = async (url, init = {}) => {
    log.push({ url, method: init.method || "GET", headers: init.headers || {}, body: init.body ? JSON.parse(init.body) : null });
    const i = routes.findIndex(([m]) => typeof m === "string" ? url === m : m.test(url));
    if (i < 0) return { status: 404, ok: false, json: async () => ({ error: "not found" }) };
    let r = routes[i][1]; if (typeof r === "function") r = r(url, log.length);
    if (routes[i][2] === "once") routes.splice(i, 1);
    if (r === "drop") throw new TypeError("Failed to fetch");
    const hdrs = new Map(Object.entries(r.headers || {}).map(([k, v]) => [k.toLowerCase(), v]));
    const st = r.status ?? (r.type === "opaqueredirect" ? 0 : 200);
    return { status: st, type: r.type || "basic", ok: st >= 200 && st < 300,
      headers: { get: k => hdrs.get(String(k).toLowerCase()) ?? null },
      json: async () => { if (r.body === undefined) throw new Error("no json"); return r.body; } };
  };
  return { fetch, log };
}
async function failure(p) { try { await p; return null; } catch (f) { return { kind: f.kind, code: f.code, status: f.status }; } }
function wizard(routes, hash, saved, state = null, tag = null) {
  const R = router(routes), timers = [], events = {}, els = new Map();
  const el = id => {
    if (!els.has(id)) els.set(id, { hidden: true, dataset: {}, style: {},
      classList: { contains: () => false, toggle() {} }, addEventListener() {}, setAttribute() {}, focus() {}, select() {} });
    return els.get(id);
  };
  const location = { hash, pathname: "/setup.html", search: "" };
  // sessionStorage by key: lookout_setup (the saved run) and lookout_setup_code (the tag of the code last signed in with)
  const store = new Map([["lookout_setup", JSON.stringify(saved)]]); if (tag) store.set("lookout_setup_code", tag);
  const P = page(["call.js"], {
    fetch: R.fetch, location, history: { state, replaceState(s, _t, url) { this.state = s; location.hash = url.includes("#") ? url.slice(url.indexOf("#")) : ""; } },
    sessionStorage: { getItem: k => store.get(k) ?? null, setItem(k, v) { store.set(k, String(v)); }, removeItem(k) { store.delete(k); } },
    document: { documentElement: el("root"), querySelector: el, addEventListener(k, f) { events[k] = f; } },
    addEventListener() {}, setTimeout(f) { timers.push(f); return timers.length; }, clearTimeout() {},
    LOOKOUT_KIT: { $: el, esc: s => String(s), plural: (n, w) => `${n} ${w}`, SI: {}, toast() {}, setTheme() {},
      redaction: () => ({ set() {}, names() {} }) },
  });
  vm.runInContext(read("router/www/setup.js").replace(/\bboot\(\);\s*\}\)\(\);\s*$/,
    "window.wizard = { W, boot, detect, render, actionBar, vStorage, vApply, vFirst }; })();"), P);
  return { ...P.wizard, el, events, timers, log: R.log, location, stored: () => store.get("lookout_setup") ?? null, store };
}
{
  const status = { state: "complete", session: true, auth: {} };
  const proposal = { storage: { data_dir: "/flash", mode: "flash", preset: "standard" }, server: { auth: "key", listen: ["lan"] },
    interfaces: [{ name: "lan", role: "lan" }], wifi: [], features: {}, dns: {} };
  const report = { running: false, router: {}, checks: [], proposal };
  let fresh = false;
  const r = wizard([
    ["api/setup/status", { body: status }],
    ["api/setup/interfaces", () => ({ body: { lan: [], wan: [], wifi: [], fresh } })],
    ["api/setup/storage", () => ({ body: { candidates: fresh ? [{ path: "/usb", warnings: [], kind: "usb", persistent: true }] : [] } })],
    ["api/setup/detect?refresh=1", { body: { running: true, checks: [], total: 1 } }],
    ["api/setup/detect", () => ({ body: report })],
    ["api/setup/estimate", { body: { candidates: [] } }],
    ["api/setup/firstdata", { body: {} }],
    ["api/setup/apply", { status: 409, body: { error: "required" } }],
  ], "#step=storage", { v: 1, applied: true, step: "firstdata", draft: { ...proposal, storage: { ...proposal.storage, data_dir: "/stale" } } });
  await r.boot(); await new Promise(setImmediate);
  check("setup: a Settings link starts fresh instead of resuming First Data", [r.W.step, r.W.applied, r.W.draft.storage.data_dir], ["storage", false, "/flash"]);
  const routes = [
    ["api/setup/status", { body: status }],
    ["api/setup/interfaces", { body: { lan: [], wan: [], wifi: [] } }],
    ["api/setup/storage", { body: { candidates: [] } }],
    ["api/setup/detect", { body: { ...report, proposal: { ...proposal, features: { per_device_domains: false } } } }],
    ["api/setup/estimate", { body: { candidates: [] } }],
  ];
  const unfinished = { v: 1, step: "storage", draft: { ...proposal, features: { per_device_domains: true } } };
  const reopened = wizard(routes, "#step=storage", unfinished);
  await reopened.boot(); await new Promise(setImmediate);
  check("setup: reopening Storage from Settings uses current site-list preference", reopened.W.draft.features.per_device_domains, false);
  const reloaded = wizard(routes, "#step=storage", unfinished, { lookoutSetup: true });
  await reloaded.boot(); await new Promise(setImmediate);
  check("setup: reloading an unfinished wizard keeps the draft", reloaded.W.draft.features.per_device_domains, true);
  await r.detect(true);
  check("setup: recheck sends the refresh query and waits for inventory", [r.log.at(-1).url, r.W.report.running, r.W.ifaces.fresh], ["api/setup/detect?refresh=1", true, false]);
  fresh = true;
  await r.timers.shift()(); await new Promise(setImmediate);
  check("setup: completed recheck reloads both inventories", [r.W.ifaces.fresh, r.W.storage.candidates[0].path], [true, "/usb"]);
  for (const available of [true, false]) {
    const drive = { path: "/usb", kind: "usb", offered: true, writable: true, persistent: true, warnings: [], free_bytes: 2 ** 30 };
    const requested = wizard([
      ["api/setup/status", { body: status }],
      ["api/setup/interfaces", { body: { lan: [], wan: [], wifi: [] } }],
      ["api/setup/storage", { body: { candidates: [drive] } }],
      ["api/setup/detect", { body: { ...report, proposal: { ...proposal, storage: { data_dir: "/usb", mode: "usb", preset: "long" } } } }],
      ["api/setup/estimate", { body: { candidates: [{ path: "/usb", presets: { year: { ok: available, space_mb: 475 } } }] } }],
    ], "#step=storage&retention=year");
    await requested.boot(); await new Promise(setImmediate);
    check("setup: the Settings choice is checked against free space and only updates the draft",
      [requested.W.draft.storage.preset, requested.W.step, requested.location.hash, requested.log.some(x => x.url.includes("/apply"))],
      [available ? "year" : "long", "storage", "#step=storage", false]);
  }
  const savedYear = wizard([], "#step=storage");
  Object.assign(savedYear.W, { status, report: structuredClone(report), storage: structuredClone(r.W.storage), draft: structuredClone(proposal) });
  const usb = { data_dir: "/usb", mode: "usb", preset: "year", days: 365, insights_days: 365 };
  Object.assign(savedYear.W.storage.candidates[0], { writable: true, offered: true, free_bytes: 100 * 2 ** 20 });
  savedYear.W.est = { candidates: [{ path: "/usb", presets: { year: { ok: false, why: "Needs 594 MB free.", space_mb: 474.5 } } }] };
  savedYear.W.draft.storage = { ...usb };
  check("setup: a new year on a small drive is disabled with the required space",
    [/value="year"[^>]*disabled/.test(savedYear.vStorage()), savedYear.vStorage().includes("Needs 594 MB free.")], [true, true]);
  savedYear.W.report.proposal.storage = { ...usb };
  check("setup: the saved year still works when the history has used part of the drive",
    [/value="year"[^>]*disabled/.test(savedYear.vStorage()), savedYear.vStorage().includes("Current setting")], [false, true]);
  savedYear.W.storage.candidates[0].writable = false;
  check("setup: the saved year still requires a writable drive", /value="year"[^>]*disabled/.test(savedYear.vStorage()), true);
  r.W.step = "review";
  const failed = { id: "data_dir", text: "Create folder", status: "failed", detail: "Not writable" };
  r.W.run = { done: true, ok: false, steps: [{ ...failed, required: true }] };
  check("setup: required failure offers retry only", [r.actionBar().includes('data-act="retry"'), r.actionBar().includes("skipfail"), r.vApply().includes("continue without")], [true, false, false]);
  r.W.run.steps = [failed];
  ok("setup: optional failure offers skip", r.actionBar().includes("skipfail"));
  await r.events.click({ target: { closest: sel => sel === "[data-act]" ? { dataset: { act: "skipfail" } } : null } });
  check("setup: rejected skip retains failed status and detail", r.W.run, { done: true, ok: false, steps: [failed] });
  r.W.run = { done: true, ok: false, steps: [], error: "invalid" };
  check("setup: failure with no failed step shows error and Back to Review", [
    r.vApply().includes("Some settings are no longer valid."),
    r.actionBar().includes('data-act="backreview"'),
    r.actionBar().includes('data-act="retry"'),
  ], [true, true, false]);
  r.W.job = "0123abcd";
  await r.events.click({ target: { closest: sel => sel === "[data-act]" ? { dataset: { act: "backreview" } } : null } });
  check("setup: Back to Review clears the failed job", [r.W.run, r.W.job], [null, null]);
  r.W.step = "storage";
  r.W.storage = { candidates: [{ path: "/flash", label: "Flash", kind: "flash", persistent: true, free_bytes: 50e6, warnings: [], offered: true }] };
  r.W.draft.storage.days = 60;
  ok("setup: custom history length uses 4-column grid", r.vStorage().includes('class="opts four"'));
  r.W.draft.storage.days = 31;
  ok("setup: standard history length keeps 3-column grid", r.vStorage().includes('class="opts three"'));
  r.W.first = { elapsed_s: 1, wan: { ok: false, hint: "Check the counters." } };
  ok("setup: First Data labels the dashboard destination correctly", r.vFirst().includes('href="./">Open dashboard</a>'));
  r.W.run = null; r.W.applied = false; r.W.step = "router"; r.render();
  check("setup: completed router step offers dashboard return in header and action bar", [
    r.el("backDash").hidden,
    r.actionBar().includes('href="./" data-exit>Back to dashboard</a>'),
  ], [false, true]);
  r.W.step = "storage"; r.render();
  check("setup: completed middle step keeps header dashboard link and Back button", [
    r.el("backDash").hidden,
    r.actionBar().includes('data-act="back"'),
  ], [false, true]);
  r.W.run = { done: false, steps: [] }; r.render();
  check("setup: header dashboard link hides while applying", r.el("backDash").hidden, true);
  r.W.run = null; r.W.step = "firstdata"; r.render();
  check("setup: header dashboard link hides on First Data", r.el("backDash").hidden, true);
  await r.events.click({ target: { closest: sel => sel === "[data-exit]" ? {} : null } });
  check("setup: exiting to dashboard clears saved setup draft", r.stored(), null);

  const code = "7KQ2M9XD4WFPR3TZH8CNV6JEP2";
  const l = wizard([
    ["api/setup/status", { body: { state: "new", session: false, auth: { luci: true } } }],
    ["api/setup/claim", { body: { ok: true } }],
    ["api/setup/detect", { body: report }],
    ["api/setup/interfaces", { body: { lan: [], wan: [], wifi: [] } }],
    ["api/setup/storage", { body: { candidates: [] } }],
  ], "#setup=" + code, null);
  await l.boot(); await new Promise(setImmediate);
  check("setup: LuCI handoff exchanges its code before detection", [l.log[1], l.log.at(-1).url, l.location.hash], [
    { url: "api/setup/claim", method: "POST", headers: l.log[1].headers, body: { token: code } }, "api/setup/detect", "#step=router"]);
  check("setup: first-run router step hides dashboard return links", [
    l.el("backDash").hidden,
    l.actionBar().includes("Back to dashboard"),
  ], [true, false]);

  // `lookout setup --reset`: a new code, and the tab's saved run belongs to the old one
  const tag = l.store.get("lookout_setup_code");
  ok("setup: a claim records a tag of the code, not the code", typeof tag === "string" && tag.length > 0 && !tag.includes(code) && !code.toLowerCase().includes(tag));
  const steps = [];
  const claimR = (session = false) => [
    ["api/setup/status", { body: { state: "new", session, auth: {} } }],
    ["api/setup/claim", { body: { ok: true } }],
    ["api/setup/detect", { body: report }],
    ["api/setup/interfaces", { body: { lan: [], wan: [], wifi: [] } }],
    ["api/setup/storage", { body: { candidates: [] } }],
    ["api/setup/estimate", { body: { candidates: [] } }],
    [/^api\/setup\/apply\?job=/, () => { steps.push("apply"); return { body: { done: false, ok: false, steps: [] } }; }],
    ["api/setup/firstdata", () => { steps.push("firstdata"); return { status: 503, body: { error: "test" } }; }],
  ];
  const stale = { ...proposal, storage: { ...proposal.storage, data_dir: "/stale" } };
  const fresh0 = w => [w.W.step, w.W.applied, w.W.job, w.W.draft.storage.data_dir, w.location.hash, steps.length];
  for (const [what, saved] of [["a finished run", { v: 1, applied: true, step: "firstdata", job: "0123abcd", draft: stale, code: "old" }],
                               ["a run that failed half-way", { v: 1, applied: false, step: "review", seen: 5, job: "0123abcd", draft: stale, code: "old" }],
                               ["a run saved before code tags", { v: 1, applied: true, step: "firstdata", job: "0123abcd", draft: stale }]]) {
    const w = wizard(claimR(), "#setup=" + code, saved, null, "old");
    await w.boot(); await new Promise(setImmediate);
    check(`setup: after a reset, the new code starts clean instead of ${what}`, fresh0(w), ["router", false, null, "/flash", "#step=router", 0]);
    check(`setup: after a reset, ${what} is not saved again under the new code`, JSON.parse(w.stored()).code, tag);
  }
  // another tab signed in with the new code; this tab reloads with a valid session and no claim of its own
  const other = wizard(claimR(true), "#step=firstdata", { v: 1, applied: true, step: "firstdata", job: "0123abcd", draft: stale, code: tag }, { lookoutSetup: true }, tag);
  await other.boot(); await new Promise(setImmediate);
  check("setup: a finished run is dropped while the router is back in setup mode", fresh0(other), ["router", false, null, "/flash", "#step=router", 0]);
  // the setup session expired mid-wizard and the same code is typed again: the draft stays
  const mine = { v: 1, step: "storage", seen: 3, draft: stale, code: tag };
  const again = wizard(claimR(), "#setup=" + code, mine, null, tag);
  await again.boot(); await new Promise(setImmediate);
  check("setup: the same code again keeps the draft and the step", [again.W.step, again.W.draft.storage.data_dir], ["storage", "/stale"]);
  // a reload while applying (no claim): the job is followed again
  const applying = wizard(claimR(true), "#step=review", { ...mine, step: "review", seen: 5, job: "0123abcd" }, { lookoutSetup: true }, tag);
  await applying.boot(); await new Promise(setImmediate);
  check("setup: a reload while applying follows the job again", [applying.W.step, applying.W.job, steps], ["review", "0123abcd", ["apply"]]);
}

/* ---------- Live connections and daily usage ---------- */
{
  const M = page(["model.js"]).LOOKOUT_MODEL;
  const tcp = [1, "192.0.2.1", "example.test", "tcp", 443, 700];
  const udp = [2, "192.0.2.2", "example.test", "UDP", 53, 500];
  const feed = [udp, tcp], name = source => source === tcp[1] ? "Kitchen TV" : undefined;
  check("live: empty filters preserve the feed order", M.filterFlows(feed, " ", "", name), feed);
  check("live: search is case-insensitive and trims spaces", M.filterFlows(feed, "  KITCHEN tv ", "", name), [tcp]);
  check("live: search finds the source address even if a device has a name", M.filterFlows(feed, tcp[1], "", name), [tcp]);
  check("live: destination search and protocol filter combine", M.filterFlows(feed, "example", "udp", name), [udp]);
  check("live: search can match a port", M.filterFlows(feed, "443", "", name), [tcp]);
  check("live: a conflicting search and protocol return no matches", M.filterFlows(feed, "kitchen", "udp", name), []);
  const numeric = [3, "192.0.2.3", "example.test", 47], missing = [4, "192.0.2.4", "example.test", null];
  check("live: filters tolerate non-string or missing protocols", M.filterFlows([missing, numeric], "", "47", name), [numeric]);

  const anchor = { click() { clicked = this.download; } };
  let clicked, blob, revoked;
  const K = page(["kit.js"], { document: { createElement: () => anchor, addEventListener() {} }, Blob, setTimeout: fn => fn(),
    URL: { createObjectURL: b => { blob = b; return "blob:test"; }, revokeObjectURL: url => { revoked = url; } } }).LOOKOUT_KIT;
  const date = "2026-12-01", day = { rx: 1200, tx: 0, dns: 15, dev: { private: { dom: { "example.test": 8 } } } };
  const columns = ["date", "download_bytes", "upload_bytes", "dns_lookups"];
  K.downloadCSV(`lookout-usage-${date}.csv`, columns, [M.dayTotals(date, day, true)]);
  check("logs: download uses the selected date and revokes its URL", [clicked, revoked], ["lookout-usage-2026-12-01.csv", "blob:test"]);
  check("logs: CSV contains only the day's totals in raw units", await blob.text(),
    'date,download_bytes,upload_bytes,dns_lookups\n"2026-12-01","1200","0","15"');
  K.downloadCSV("ap.csv", columns, [M.dayTotals(date, day, false)]);
  check("logs: unavailable DNS is blank, not a fake zero", (await blob.text()).split("\n")[1], '"2026-12-01","1200","0",""');
  K.downloadCSV("events.csv", ["time", "text"], [[1, 'A "quote", and\na line break']]);
  check("logs: shared CSV download still quotes event text", await blob.text(), 'time,text\n"1","A ""quote"", and\na line break"');
  const formula = '=HYPERLINK("https://example.test")';
  K.downloadCSV("events.csv", ["time", "device", "mac", "kind", "text"],
    [[1, formula, "02:00:5e:00:00:01", "join", " \u0001" + formula]]);
  check("events: device names and event text are literal in spreadsheets", await blob.text(),
    "time,device,mac,kind,text\n\"1\",\"'=HYPERLINK(\"\"https://example.test\"\")\",\"02:00:5e:00:00:01\",\"join\",\"' \u0001=HYPERLINK(\"\"https://example.test\"\")\"");
  K.downloadCSV("devices.csv", ["name", "ip", "mac", "status", "connection", "band", "down", "up", "seen"],
    [M.deviceCSVRow({ _c: { label: formula }, ip: "\tdevice", up_bps: -2 })]);
  check("devices: CSV literals are escaped once, without prefixing negative numbers", (await blob.text()).split("\n")[1],
    "\"'=HYPERLINK(\"\"https://example.test\"\")\",\"'\tdevice\",\"\",\"online\",\"\",\"\",\"\",\"-2\",\"\"");
}

{
  const M = page(["model.js"]).LOOKOUT_MODEL;
  const D = M.load(json("tests/golden/airtel-v2/loop/run/state.json"));
  const [a, b] = D.devices;
  check("search and name sort before classification", M.filterDevices([a, b], ":", "name").length, 2);
  const raw = json("tests/golden/airtel-v2/loop/run/state.json");
  Object.assign(raw.devices[0], { private: true, device_type: "camera" });
  check("private devices ignore type overrides from earlier firmware", M.load(raw).devices[0].device_type, null);
  a._c = { label: "Zebra", kind: "Computer" };
  b._c = { label: "Apple", kind: "Phone" };
  a.last_seen = 100; b.last_seen = 50;
  const devices = [a, b];
  check("devices: searches on the Airtel capture are case insensitive", M.filterDevices(devices, "  ZeBRa ", "name").map(d => d.mac), [a.mac]);
  const offline = devices.map(d => ({ ...d, offline: true }));
  check("devices: name and last seen sort offline devices independently", ["name", "seen"].map(sort => M.filterDevices(offline, "", sort).map(d => d.mac)), [[b.mac, a.mac], [a.mac, b.mac]]);
  const online = devices.map((d, i) => ({ ...d, last_seen: null, down_bps: 100 - i }));
  check("devices: last seen sorts online devices by the traffic order before timestamped offline devices",
    M.filterDevices([...offline, ...online].reverse(), "", "seen", (a, b) => b.down_bps - a.down_bps)
      .map(d => [d.offline, d.mac]), [[false, a.mac], [false, b.mac], [true, a.mac], [true, b.mac]]);
  check("devices: unmatched search", M.filterDevices(devices, "no-match", "name"), []);
  check("devices: CSV exports inventory and traffic, not app and site history", M.deviceCSVRow(a),
    ["Zebra", a.ip, a.mac, "online", a.link, a.band, a.down_bps, a.up_bps, 100]);
  a._c.label = "=2+2";
  check("devices: the row leaves spreadsheet escaping to the CSV serializer", M.deviceCSVRow(a)[0], "=2+2");
}
function callPage(routes) {
  const R = router(routes), P = page(["call.js"], { fetch: R.fetch });
  Object.assign(P.LOOKOUT_CALL.config, { QUEUED_EVERY: 0, RETRY_EVERY: 0, REMOTE_EVERY: 0, SETUP_EVERY: 0 });
  const C = P.LOOKOUT_CALL; let auth = 0, session = 0; C.onAuth(() => auth++); C.onSession(() => session++);
  return { C, log: R.log, auth: () => auth, session: () => session };
}
{ // conditional rev / ETag -> 204 No Content, and Cloudflare Access expired session detection
  let rev = null, stale = false;
  const { C, log } = callPage([
    ["api/x?op=state", { body: { schema: 2 }, headers: { ETag: '"100-50"', "X-Lookout-Stale": "1" } }],
    ["api/x?op=state&rev=100-50", { status: 204, headers: { ETag: '"100-50"' } }],
  ]);
  check("call: captures ETag and X-Lookout-Stale", await C.call("x", "state", null, null, { onRev: r => { rev = r; }, onMeta: m => { stale = m.stale; } }), { schema: 2 });
  check("call: rev and stale extracted", [rev, stale], ["100-50", true]);
  check("call: 204 No Content returns null", await C.call("x", "state", null, null, { rev, onRev: r => { rev = r; } }), null);
  check("call: rev passed in query", log[1].url, "api/x?op=state&rev=100-50");

  const { C: CS, session } = callPage([
    ["api/x?op=state", { type: "opaqueredirect", status: 0 }],
    ["api/x?op=ins", { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" }, body: {} }],
  ]);
  check("call: opaque redirect triggers session failure", await failure(CS.call("x", "state")), { kind: "session", code: "session", status: 0 });
  check("call: HTML login page triggers session failure", await failure(CS.call("x", "ins")), { kind: "session", code: "session", status: 200 });
  check("call: onSession fired for both", session(), 2);
  ok("call: session has reload sentence", /Reload/.test(CS.say(new CS.Failure("session"))));
}
{
  const { C, log } = callPage([["api/x?op=state", { body: { schema: 2 } }], ["api/x?op=day&date=2026-12-01", { body: { rx: 1 } }]]);
  check("call: GET api/x returns the reply", await C.call("x", "state"), { schema: 2 });
  check("call: query parameters", await C.call("x", "day", null, { date: "2026-12-01" }), { rx: 1 });
  check("call: GET sends no X-Lookout", log[0].method + (log[0].headers["X-Lookout"] || ""), "GET");
}
{
  const { C, log } = callPage([[/^api\/remote\/apply$/, { status: 202, body: { job: "j1" } }], [/^api\/setup\/detect\?refresh=1$/, { body: { running: true } }], [/^\/lt\/days\?from=/, { body: { days: {} } }]]);
  check("call: remote 202 { job } is the reply (followed with follow())", await C.call("remote", "apply", { kind: "tailscale" }), { job: "j1" });
  check("call: POST is JSON with X-Lookout", [log[0].method, log[0].headers["Content-Type"], log[0].headers["X-Lookout"], log[0].body], ["POST", "application/json", "1", { kind: "tailscale" }]);
  check("call: setup endpoint and query", await C.call("setup", "detect", null, { refresh: 1 }), { running: true });
  check("call: lt endpoint", await C.call("lt", "days", null, { from: "2026-01-01" }), { days: {} });
  check("call: null query values are left out", (await failure(C.call("remote", "check", null, { kind: "x", refresh: null }))) && log.at(-1).url, "api/remote/check?kind=x");
}
{ // 202 { queued } chain: asks op=result until the collector has an answer
  let polls = 0;
  const { C, log } = callPage([["api/x?op=block", { status: 202, body: { queued: "q-1" } }],
    ["api/x?op=result&id=q-1", () => ++polls < 3 ? { status: 202, body: { queued: "q-1" } } : { body: { ok: true } }]]);
  check("call: 202 queued is followed to the answer", await C.call("x", "block", { mac: "aa:bb:cc:dd:ee:ff" }), { ok: true });
  check("call: queued polls op=result", log.map(l => l.url), ["api/x?op=block", "api/x?op=result&id=q-1", "api/x?op=result&id=q-1", "api/x?op=result&id=q-1"]);
}
{ // a queued change refused once the collector ran it
  const { C } = callPage([["api/x?op=rename", { status: 202, body: { queued: "q-2" } }], ["api/x?op=result&id=q-2", { status: 400, body: { error: "mac" } }]]);
  check("call: refusal after queueing", await failure(C.call("x", "rename", {})), { kind: "refused", code: "mac", status: 400 });
}
{ // 401 in the middle of a queued wait: sign-in shows once, the call fails as auth
  const { C, auth } = callPage([["api/x?op=block", { status: 202, body: { queued: "q-3" } }], ["api/x?op=result&id=q-3", { status: 401, body: { error: "key" } }]]);
  check("call: 401 mid-poll is auth", await failure(C.call("x", "block", {})), { kind: "auth", code: "auth", status: 401 });
  check("call: 401 mid-poll opens the sign-in once", auth(), 1);
  check("call: auth has no sentence (the sign-in says it)", C.say(new C.Failure("auth")), "");
}
{ // retry limit: the collector never gets to it
  const { C, log } = callPage([["api/x?op=block", { status: 202, body: { queued: "q-4" } }], ["api/x?op=result&id=q-4", { status: 202, body: { queued: "q-4" } }]]);
  C.config.QUEUED_TRIES = 5;
  const f = await failure(C.call("x", "block", {}));
  check("call: queued wait gives up as timeout", f, { kind: "timeout", code: "queued", status: 0 });
  check("call: queued wait asks QUEUED_TRIES times", log.length, 6);
  ok("call: timeout has a sentence", /lookout status/.test(C.say(Object.assign(new C.Failure("timeout"), {}))));
}
{ // network drop, refusals, sentences
  const { C } = callPage([["api/x?op=state", "drop"], ["api/remote/status", { status: 409, body: { error: "busy" } }],
    ["api/x?op=sync_apply", { status: 400, body: { error: "invalid", detail: "Enter the database token." } }], ["api/x?op=features", { status: 400, body: { error: "op" } }],
    ["api/x?op=weird", { status: 500, body: {} }], ["api/x?op=login", { status: 401, body: { error: "key" } }]]);
  const net = await (C.call("x", "state").catch(f => f));
  check("call: no answer is network", [net.kind, net.code], ["network", "network"]);
  ok("call: network sentence", /isn't answering/.test(C.say(net)));
  const busy = await (C.call("remote", "status").catch(f => f));
  check("call: refusal code", [busy.kind, busy.code, busy.status], ["refused", "busy", 409]);
  check("call: one table for codes", C.say(busy), "Something is already running for this. Wait for it to finish.");
  check("call: the router's own sentence (detail)", C.say(await (C.call("x", "sync_apply", {}).catch(f => f))), "Enter the database token.");
  const op = await (C.call("x", "features", {}).catch(f => f));
  check("call: a page's own sentence for a code", C.say(op, { op: "Not here." }), "Not here.");
  ok("call: op has a default sentence", /older lookout/.test(C.say(op)));
  ok("call: a destination moved, its secret is asked for again", /address changed/.test(C.say(new C.Failure("refused", "secret_again", 400, {}))));
  check("call: unknown code", C.say(await (C.call("x", "weird").catch(f => f))), "That didn't work (500). Try again.");
  const { C: C2, auth } = callPage([["api/x?op=login", { status: 401, body: { error: "key" } }]]);
  check("call: a refused sign-in is auth", (await (C2.login({ key: "x" }).catch(f => f))).kind, "auth");
  check("call: a refused sign-in does not reopen the sign-in", auth(), 0);
}
{ // follow(): remote jobs
  let k = 0;
  const steps = [{ done: false, steps: [{ id: "a", status: "running" }] }, "drop", { done: false, steps: [{ id: "a", status: "ok" }] }, { done: true, ok: true, steps: [{ id: "a", status: "ok" }] }];
  const { C, log } = callPage([[/^api\/remote\/job\?id=j9$/, () => { const s = steps[k++]; return s === "drop" ? "drop" : { body: s }; }]]);
  const seen = [];
  const fin = await C.follow({ endpoint: "remote", id: "j9" }, j => seen.push(j.steps[0].status));
  check("follow: remote job to the end", fin.ok, true);
  check("follow: every step seen, a dropped poll retried", seen, ["running", "ok", "ok"]);
  check("follow: asks job?id=", log[0].url, "api/remote/job?id=j9");
}
{ // follow(): setup apply, 401 mid-follow
  let k = 0;
  const { C, log, auth } = callPage([[/^api\/setup\/apply\?job=/, () => ++k < 2 ? { body: { done: false, steps: [] } } : { status: 401, body: { error: "setup" } }]]);
  check("follow: 401 mid-follow is auth", await failure(C.follow({ endpoint: "setup", id: "abc12345" })), { kind: "auth", code: "auth", status: 401 });
  check("follow: setup asks apply?job=", log[0].url, "api/setup/apply?job=abc12345");
  check("follow: sign-in opened", auth(), 1);
}
{ // follow(): a job the router lost, and too many dropped polls
  const { C } = callPage([[/^api\/remote\/job/, { status: 404, body: { error: "job" } }], [/^api\/setup\/apply/, "drop"]]);
  C.config.GONE_GRACE = 0;
  check("follow: lost job is refused", await failure(C.follow({ endpoint: "remote", id: "gone" })), { kind: "refused", code: "job", status: 404 });
  C.config.RETRIES = 3;
  check("follow: gives up after RETRIES dropped polls", await failure(C.follow({ endpoint: "setup", id: "deadbeef" })), { kind: "timeout", code: "job", status: 0 });
}
{ // follow(): a job the collector has not started yet (404 first) is waited for, within GONE_GRACE
  let k = 0;
  const { C } = callPage([[/^api\/remote\/job/, () => ++k < 3 ? { status: 404, body: { error: "job" } } : { body: { done: true, ok: true } }]]);
  check("follow: 404 before the job starts is still starting", (await C.follow({ endpoint: "remote", id: "q1" })).ok, true);
  check("follow: asked until it started", k, 3);
  let m = 0;
  const { C: C2 } = callPage([[/^api\/remote\/job/, () => ++m < 2 ? { body: { done: false, steps: [] } } : { status: 404, body: { error: "job" } }]]);
  check("follow: 404 after the job was seen is refused at once", await failure(C2.follow({ endpoint: "remote", id: "q2" })), { kind: "refused", code: "job", status: 404 });
  const { C: C3 } = callPage([[/^api\/remote\/job/, { status: 404, body: { error: "job" } }]]);
  C3.config.GONE_GRACE = 20;
  check("follow: a job never seen within GONE_GRACE is refused", await failure(C3.follow({ endpoint: "remote", id: "q3" })), { kind: "refused", code: "job", status: 404 });
}
{ // follow(): paused while the page is not showing
  let live = false;
  const { C, log } = callPage([[/^api\/remote\/job/, { body: { done: true, ok: true } }]]);
  const p = C.follow({ endpoint: "remote", id: "j" }, null, { live: () => live });
  C.config.REMOTE_EVERY = 5;
  await new Promise(r => setTimeout(r, 30));
  check("follow: no request while the page is hidden", log.length, 0);
  live = true;
  check("follow: resumes once the page shows", (await p).ok, true);
}

/* ---------- kit.js: redaction ---------- */
{
  const K = page(["kit.js"]).LOOKOUT_KIT;
  const hid = (t, names) => K.redact(t, names).filter((_, i) => i % 2);
  check("redact: nothing to hide", K.redact("Router restarted after a power cut."), ["Router restarted after a power cut."]);
  check("redact: shape [plain, hidden, plain]", K.redact("from 192.168.1.5 now"), ["from ", "192.168.1.5", " now"]);
  check("redact: IPv4 with a prefix (wizard networks)", hid("LAN 192.168.1.0/24 and 10.0.0.1"), ["192.168.1.0/24", "10.0.0.1"]);
  check("redact: MAC", hid("aa:bb:cc:dd:ee:ff joined"), ["aa:bb:cc:dd:ee:ff"]);
  check("redact: IPv6 compressed, link-local with zone, prefix", hid("wan 2001:db8::1, fe80::1%br-lan, prefix 2001:db8:abcd::/48"), ["2001:db8::1", "fe80::1%br-lan", "2001:db8:abcd::/48"]);
  check("redact: IPv6 full and v4-mapped", hid("2001:0db8:85a3:0000:0000:8a2e:0370:7334 or ::ffff:192.0.2.1"), ["2001:0db8:85a3:0000:0000:8a2e:0370:7334", "::ffff:192.0.2.1"]);
  check("redact: times and ratios are not addresses", hid("at 12:30:45, 4:3, 1:2:3:4"), []);
  check("redact: a bare :: is not an address", hid("a :: b"), []);
  check("redact: domains, not file names", hid("api.example.com, lookout.conf, ins.json, www.youtube.com"), ["api.example.com", "www.youtube.com"]);
  check("redact: names as whole words", hid("Rohit's iPhone left; Rohitson stayed", ["Rohit"]), ["Rohit"]);
  check("redact: name inside a hyphenated host", hid("Family-room-TV is on", ["Family-room-TV"]), ["Family-room-TV"]);
  check("redact: longest name first", hid("Home WiFi 5G is up", ["Home WiFi", "Home WiFi 5G"]), ["Home WiFi 5G"]);
  check("redact: names with regex characters", hid("SSID (guest)+ on", ["(guest)+"]), ["(guest)+"]);
  check("redact: names with letters outside ASCII", hid("Café joined, Cafés left", ["Café"]), ["Café"]);
  check("redact: names shorter than 3 are ignored", hid("TV on", ["TV"]), []);
  check("redact: names and addresses together", K.redact("Pixel (192.168.1.9) asked dns.google", ["Pixel"]), ["", "Pixel", " (", "192.168.1.9", ") asked ", "dns.google", ""]);
  check("kit: plural", [K.plural(1, "device"), K.plural(3, "device"), K.plural(2, "entry", "entries")], ["1 device", "3 devices", "2 entries"]);
  const now = Date.now() / 1000;
  check("kit: ago, one rounding rule", [K.ago(now - 5), K.ago(now - 119), K.ago(now - 7199), K.ago(now - 86400 * 2.9)], ["just now", "1 min ago", "1 h ago", "2 d ago"]);
  check("kit: dkey", K.dkey(new Date(2026, 0, 5)), "2026-01-05");
  check("kit: esc", K.esc(`<a href="x">'&'</a>`), "&lt;a href=&quot;x&quot;&gt;&#39;&amp;&#39;&lt;/a&gt;");
  check("kit: one glyph set", Object.keys(K.SI), ["ok", "slow", "drop", "off"]);
  ok("kit: sized glyph", K.si("ok", 14).includes('style="width:14px;height:14px"'));
}

/* ---------- shared page assets and dashboard interactions ---------- */
{
  const css = read("router/www/design.css"), kit = read("router/www/kit.js"), app = read("router/www/app.js");
  for (const file of ["index.html", "setup.html"]) {
    const html = read("router/www/" + file);
    check(file + " loads only local assets", html.match(/<(?:link|script|img)\b[^>]*\b(?:href|src)\s*=\s*["']?(?:https?:)?\/\/[^>]*>/gi) || [], []);
    ok(file + " loads shared styles", /href="design\.css(?:\?v=[a-f0-9]{8})?"/.test(html));
  }
  ok("ui: shared font uses the system stack", /--font:\s*system-ui,/.test(css));
  ok("ui: reduced motion disables animations and transitions", /@media\s*\(prefers-reduced-motion:\s*reduce\)[^}]*animation:none !important[^}]*transition:none !important/.test(css));
  ok("redact: wrapper blurs and cannot be selected", /\.redact lk-r\{[^}]*filter:blur\(5px\);[^}]*user-select:none/.test(css));
  ok("redact: wrapper is not scanned again", /const SKIP = '[^']*lk-r,/.test(kit));
  ok("redact: custom element lk-r is registered", /customElements\.define\('lk-r'/.test(kit));
  const wrapper = kit.match(/const r = doc\.createElement\('([^']+)'\); r\.textContent = s;/)[1];
  for (const file of ["index.html", "setup.css"]) {
    const blur = read("router/www/" + file).match(/\.redact [^{}]+\{filter:blur\(/g) || [];
    ok(file + " blurs the generated wrapper without shared styles", blur.some(rule => rule.includes(".redact " + wrapper)));
  }
  const rules = read("router/www/device-rules.js");
  check("ui: device prefixes do not identify the ISP", [rules.includes("3c:f7:5d"), /"airtel"/i.test(rules)], [false, false]);

  const events = {}, live = { dataset: {}, style: {} }, raw = { ts: 100, you: { ip: "10.0.0.1" } };
  let loads = 0, paints = 0, held = false, interval;
  const ctx = page([], {
    D: null, S: { view: "dash" }, busy: false, failCount: 0, sessionExpired: false, feederStopped: false,
    call: async () => raw, PM: { sampleRates: () => [], stateId: () => "", applyDelta: () => null }, deviceRates: new Map(),
    LOOKOUT_MODEL: { load() { loads++; return { devices: [], ts: raw.ts }; } },
    apNote() {}, prep() {}, render() { paints++; }, loadBg() {}, loadDeviceIcons() {},
    getSelection: () => held ? { isCollapsed: false } : null,
    $: id => id === "live" ? live : { hidden: true, contains: () => true },
    document: { hidden: false, addEventListener(k, f) { events[k] = f; }, querySelector: () => null },
    navigator: {}, addEventListener() {}, setTimeout(_f, ms) { interval = ms; return 1; }, clearTimeout() {},
  });
  vm.runInContext(app.slice(app.indexOf("const SEL_HOLD"), app.indexOf("const byTraffic")), ctx);
  await ctx.poll(); await ctx.poll();
  check("poll: repeated snapshots skip work at the live cadence", [interval, loads, paints], [2000, 1, 1]);
  raw.ts += 2; held = true; events.selectionchange();
  await ctx.poll(); await ctx.poll();
  check("poll: selection defers paint without repeating preparation", [loads, paints], [2, 1]);
  held = false; await ctx.poll(); await ctx.poll();
  check("poll: a deferred snapshot paints once on release", [loads, paints], [2, 2]);
  raw.you.ip = "10.0.0.2"; await ctx.poll();
  check("poll: a new viewer updates the same snapshot", [loads, paints], [3, 3]);
  await ctx.poll(true);
  check("poll: explicit refresh still works", [loads, paints], [4, 4]);

  /* the delta protocol and the push stream: the page asks with since=<the document it holds>, takes
     what changed, and goes back to the whole document on any doubt */
  {
    const MM = page(["model.js"]).LOOKOUT_MODEL;
    const asked = [], streams = [], shown = { dataset: {}, style: {} };
    let answer, meta = {}, nload = 0, npaint = 0, delay = 0, now = 1e12, hidden = false;
    class ES {
      constructor(url) { this.url = url; this.on = {}; this.closed = false; streams.push(this); }
      addEventListener(k, f) { this.on[k] = f; }
      close() { this.closed = true; }
    }
    const c2 = page([], {
      D: null, S: { view: "dash" }, busy: false, failCount: 0, sessionExpired: false, feederStopped: false,
      call: async (_e, _op, _b, q, o) => {
        asked.push({ ...(q || {}), rev: o.rev || null });
        const a = answer(q || {});
        if (a instanceof Error) throw a;
        if (o.onMeta) o.onMeta(meta);
        return a;
      },
      PM: { sampleRates: () => [], stateId: MM.stateId, applyDelta: MM.applyDelta }, deviceRates: new Map(),
      LOOKOUT_MODEL: { load(r) { nload++; return { devices: [], ts: r.ts, n: r.n, events: r.events }; } },
      apNote() {}, prep() {}, render() { npaint++; }, loadBg() {}, loadDeviceIcons() {},
      getSelection: () => null, EventSource: ES,
      $: id => id === "live" ? shown : { hidden: true, contains: () => true },
      document: { get hidden() { return hidden; }, addEventListener() {}, querySelector: () => null },
      navigator: {}, addEventListener() {}, setTimeout(_f, ms) { delay = ms; return 1; }, clearTimeout() {},
      Date: { now: () => now },
    });
    vm.runInContext(app.slice(app.indexOf("const SEL_HOLD"), app.indexOf("const byTraffic")), c2);
    const doc = (ts, n, you) => ({ schema: 2, ts, router: { uptime_s: ts - 50 }, n, devices: [], events: [[1, "router", "x", "y"]], you: you || { ip: "10.0.0.9", mac: "02:00:5e:00:00:09" } });
    const step = (from, ts, n, extra) => ({ delta: 1, from, to: `${ts}-${ts - 50}`, set: { ts, router: { uptime_s: ts - 50 }, n }, ...extra });
    const last = () => asked[asked.length - 1];
    const settle = () => new Promise(r => setImmediate(r));
    answer = () => doc(100, 1);
    await c2.poll();
    check("delta: the first request names no document", [last().since, last().fast, nload, c2.D.n], [undefined, 1, 1, 1]);
    answer = q => step(q.since, 102, 2, { ev: "ev-2" });
    await c2.poll();
    check("delta: the next names the one the page holds, and what changed is applied", [last().since, nload, npaint, c2.D.n], ["100-50", 2, 2, 2]);
    answer = () => null;
    await c2.poll();
    check("delta: then the one it leads to, with the events revision the delta named", [last().since, last().ev, nload], ["102-52", "ev-2", 2]);
    answer = q => step(q.since, 104, 3, { set: { ts: 104, router: { uptime_s: 54 }, n: 3, events: [[1, "router", "x", "y"], [2, "router", "x", "z"]] } });
    await c2.poll();
    check("delta: new events arrive in it", [c2.D.events.length, c2.D.n], [2, 3]);
    answer = () => { const d = doc(106, 4); delete d.events; return d; };   // the document without its events
    await c2.poll();
    check("delta: a whole document without events keeps the ones a delta brought", [c2.D.events.length, c2.D.n], [2, 4]);
    // a delta that does not start from the page's document: dropped, the whole document asked for at once
    const before = asked.length;
    answer = q => q.since ? step("1-1", 108, 9) : doc(110, 5);
    await c2.poll();
    check("delta: one that does not fit is not applied; the whole document is asked for at once",
      [asked.length - before, asked[before].since, last().since, last().rev, c2.D.n], [2, "106-56", undefined, null, 5]);
    answer = q => step(q.since, 111, 6, { to: "999-1" });
    await c2.poll();
    check("delta: nor one that does not lead where it says", [last().since, c2.D.n], [undefined, 5]);
    answer = () => doc(110, 5);
    await c2.poll();
    check("delta: the next answer is the whole document again", [last().since, last().rev, MM.stateId(vm.runInContext("rawDoc", c2))], [undefined, null, "110-60"]);
    // now and then the whole document (the "You" mark is not in a delta): 5 minutes, 30 s without a MAC
    answer = () => null;
    now += 299000; await c2.poll();
    const within = last().since;
    now += 2000; await c2.poll();
    check("delta: after five minutes the whole document is asked for", [within, last().since], ["110-60", undefined]);
    answer = () => doc(120, 7, { ip: "10.0.0.9" });
    await c2.poll(true);
    answer = () => null;
    now += 29000; await c2.poll();
    const early = last().since;
    now += 2000; await c2.poll();
    check("delta: after 30 s while the router has not found this device", [early, last().since], ["120-70", undefined]);
    check("delta: explicit refresh names nothing", (answer = () => doc(130, 8), await c2.poll(true), [last().since, last().ev, last().rev]), [undefined, undefined, null]);

    // push: only once the router says it can, on a live page
    check("push: no stream until the router offers one", streams.length, 0);
    meta = { push: true };
    answer = () => doc(200, 10);
    await c2.poll(true);
    check("push: a stream opens from the document the page holds", [streams.length, streams[0].url], [1, "api/x?op=events&since=200-150"]);
    const n0 = asked.length, p0 = npaint;
    streams[0].on.delta({ data: JSON.stringify(step("200-150", 202, 11, { ev: "ev-9" })) });
    check("push: a delta from the stream is shown without a request", [c2.D.n, asked.length - n0, npaint - p0, delay], [11, 0, 1, 8000]);
    streams[0].on.delta({ data: JSON.stringify(step("200-150", 202, 11)) });
    check("push: the same delta again changes nothing", [c2.D.n, asked.length - n0], [11, 0]);
    answer = () => doc(206, 12);
    streams[0].on.resync({ data: "{}" }); await settle();
    check("push: resync asks for the document, naming what the page holds", [asked.length - n0, last().since, last().ev, c2.D.n, streams[0].closed], [1, "202-152", "ev-9", 12, false]);
    answer = () => doc(210, 13);
    streams[0].on.delta({ data: JSON.stringify(step("1-1", 208, 99)) }); await settle();
    check("push: a delta that does not fit asks too", [c2.D.n, streams[0].closed], [13, false]);
    streams[0].on.delta({ data: "{not json" }); await settle();
    check("push: so does one that is not JSON", c2.D.n, 13);
    // a quiet stream: asked after PUSH_QUIET. Nothing new: the stream stays. News: it is not getting through.
    answer = () => null;
    now += 9000; await c2.poll();
    check("push: a silent stream with nothing new stays open, and is not asked about every second", [streams[0].closed, delay], [false, 8000]);
    answer = () => doc(230, 14);
    now += 9000; await c2.poll();
    check("push: a silent stream while the router had news is closed", [streams[0].closed, c2.D.n, streams.length], [true, 14, 1]);
    answer = () => null;
    now += 5000; await c2.poll();
    check("push: and not opened again at once", streams.length, 1);
    now += 11000; await c2.poll();
    check("push: but later", [streams.length, streams[1].url], [2, "api/x?op=events&since=230-180"]);
    // a page that changes slowly, or one nobody looks at, holds no stream
    c2.S.view = "settings"; streams[1].on.delta({ data: JSON.stringify(step("230-180", 232, 15)) });
    vm.runInContext("pushStop()", c2);
    now += 20000; await c2.poll();
    check("push: no stream on a page that is not live", [streams[1].closed, streams.length, delay], [true, 2, 6000]);
    c2.S.view = "dash"; hidden = true; await c2.poll();
    check("push: none while the page is hidden", streams.length, 2);
    hidden = false; await c2.poll();
    check("push: one again when it shows", streams.length, 3);
    // a stream that ends after it delivered is opened again; one that never delivered counts against push
    streams[2].on.delta({ data: JSON.stringify(step(MM.stateId(vm.runInContext("rawDoc", c2)), 240, 16)) });
    streams[2].onerror(); now += 1500; await c2.poll();
    check("push: a stream that ended is opened again", [streams[2].closed, streams.length], [true, 4]);
    for (let i = 0; i < 4 && streams.length < 8; i++) { const cur = streams[streams.length - 1]; cur.onerror(); now += 16000; await c2.poll(); }
    const opened = streams.length;
    now += 60000; await c2.poll(); now += 60000; await c2.poll();
    check("push: after three that never delivered the page keeps asking", [opened, streams.length, last().since !== undefined || last().rev !== undefined], [opened, opened, true]);
    check("push: all of them closed", streams.every(x => x.closed), true);
  }

  let visible = true, stopped = 0;
  ctx.xtip = { classList: { contains: () => visible, remove() { visible = false; } } };
  ctx.S = { view: "dash", hi: 1 }; ctx.hover = i => { ctx.S.hi = i; };
  vm.runInContext(app.match(/function dismissTooltip\(e\) \{[\s\S]*?\n\}\ndocument\.addEventListener\([^;]+;/)[0], ctx);
  const escape = { key: "Escape", preventDefault() {}, stopPropagation() { stopped++; } };
  events.keydown(escape); events.keydown(escape);
  check("ui: Escape clears the tooltip and chart cursor, then passes through", [visible, ctx.S.hi, stopped], [false, null, 1]);
  ctx.S.view = "perf"; ctx.Event = Event;
  let dispatched;
  ctx.document.querySelector = () => ({ parentElement: { dispatchEvent(e) { dispatched = e.type; } } });
  events.keydown(escape);
  check("ui: Escape also clears the Performance chart hover state", dispatched, "pointerleave");
}

/* ---------- every page script parses (a name declared twice stops the whole file) ---------- */
for (const f of readdirSync(www || new URL("../router/www/", import.meta.url)).filter(f => /\.js(\.gz)?$/.test(f)).map(f => f.replace(/\.gz$/, "")).sort()) {
  let err = ""; try { new vm.Script(read("router/www/" + f), { filename: f }); } catch (e) { err = e.message; }
  check(`ui: ${f} parses`, err, "");
}

/* ---------- model.js: the state document's delta, against the collector's own run ---------- */
{
  const M = page(["model.js"]).LOOKOUT_MODEL;
  // tests/unit/live_state_test.lua keeps this file equal to what lib/lookout/live_state.lua encodes
  const steps = json("tests/fixtures/delta/steps.json");
  let held = steps[0].full, applied = 0, bad = [];
  for (let i = 1; i < steps.length; i++) {
    const { full, delta } = steps[i];
    if (delta) {
      const before = JSON.stringify(held), next = M.applyDelta(held, delta);
      if (!next || JSON.stringify(next, Object.keys(next).sort()) !== JSON.stringify(full, Object.keys(full).sort()) || !same(next, full)) bad.push(i);
      if (JSON.stringify(held) !== before) bad.push("changed " + i);
      applied++;
    }
    held = full;
  }
  function same(a, b) {
    if (a === b) return true;
    if (!a || !b || typeof a !== "object" || typeof b !== "object" || Array.isArray(a) !== Array.isArray(b)) return false;
    const ka = Object.keys(a), kb = Object.keys(b);
    return ka.length === kb.length && ka.every(k => same(a[k], b[k]));
  }
  check("delta: every delta of the collector's run leads to its document, and leaves the old one as it was", [applied, bad], [26, []]);
  const base = steps[0].full, id = M.stateId(base), d1 = steps[1].delta;
  check("delta: the id is the document's time and the router's uptime", [id, d1.from, M.stateId({ ts: 5 }), M.stateId(null), M.stateId({ ts: 1.5, router: { uptime_s: 2 } })], ["1000-500", "1000-500", "", "", ""]);
  check("delta: not from another document", [M.applyDelta(steps[2].full, d1), M.applyDelta(null, d1), M.applyDelta(base, null), M.applyDelta(base, { ...d1, delta: 2 })], [null, null, null, null]);
  check("delta: not one that leads somewhere else", M.applyDelta(base, { ...d1, to: "1-1" }), null);
  const mk = extra => ({ delta: 1, from: id, to: id, ...extra });
  check("delta: an empty one is the same document", same(M.applyDelta(base, mk({})), base), true);
  check("delta: unchanged members are the same objects", [M.applyDelta(base, d1).devices[0] === base.devices[0], M.applyDelta(base, d1).devices[1] === base.devices[1], M.applyDelta(base, d1).caps === base.caps], [true, false, true]);
  check("delta: malformed parts are refused, not guessed at", [
    M.applyDelta(base, mk({ set: [1] })), M.applyDelta(base, mk({ merge: { history: 1 } })), M.applyDelta(base, mk({ merge: { nothing: { a: 1 } } })),
    M.applyDelta(base, mk({ lists: { devices: { order: "x" } } })), M.applyDelta(base, mk({ lists: { devices: { order: ["02:00:5e:00:00:99"] } } })),
    M.applyDelta(base, mk({ lists: { wan: { order: [] } } })), M.applyDelta(base, mk({ del: "dns" })), M.applyDelta(base, mk({ lists: { devices: { set: [] } } })),
    M.applyDelta(base, JSON.parse(`{"delta":1,"from":"${id}","to":"${id}","set":{"__proto__":{"polluted":1}}}`)),
  ], [null, null, null, null, null, null, null, null, null]);
  // a device's fields, and the members of its object fields
  const m0 = base.devices[1].mac, piece = M.applyDelta(base, mk({ lists: { devices: { merge: { [m0]: { rx: 77, added: [1] } }, sub: { [m0]: { link: { signal: -70, rate: 1 } } } } } }));
  check("delta: a device's fields and its link's members are replaced one by one", [piece.devices[1].rx, piece.devices[1].added, piece.devices[1].link, piece.devices[1].tx, piece.devices[1].name],
    [77, [1], { ...base.devices[1].link, signal: -70, rate: 1 }, base.devices[1].tx, base.devices[1].name]);
  check("delta: the device the page held is left as it was, and its untouched parts are shared", [base.devices[1].rx, base.devices[1].link.signal, piece.devices[1].flows === base.devices[1].flows, piece.devices[0] === base.devices[0]],
    [steps[0].full.devices[1].rx, -50, true, true]);
  check("delta: pieces of a device are refused when they do not fit", [
    M.applyDelta(base, mk({ lists: { devices: { merge: { "02:00:5e:00:00:99": { rx: 1 } } } } })), M.applyDelta(base, mk({ lists: { devices: { sub: { "02:00:5e:00:00:99": { link: {} } } } } })),
    M.applyDelta(base, mk({ lists: { devices: { merge: { [m0]: 5 } } } })), M.applyDelta(base, mk({ lists: { devices: { merge: [] } } })),
    M.applyDelta(base, mk({ lists: { devices: { sub: { [m0]: { rx: { a: 1 } } } } } })), M.applyDelta(base, mk({ lists: { devices: { sub: { [m0]: { link: 5 } } } } })),
    M.applyDelta(base, mk({ lists: { devices: { sub: { [m0]: { nothing: { a: 1 } } } } } })),
    M.applyDelta(base, mk({ lists: { devices: { sub: { [m0]: { flows: { 9: [] } } } } } })), M.applyDelta(base, mk({ lists: { devices: { sub: { [m0]: { flows: { "01": [] } } } } } })),
    M.applyDelta(base, mk({ lists: { devices: { sub: { [m0]: { flows: { length: 0 } } } } } })), M.applyDelta(base, mk({ lists: { devices: { sub: { [m0]: { flows: [] } } } } })),
    M.applyDelta(base, JSON.parse(`{"delta":1,"from":"${id}","to":"${id}","lists":{"devices":{"merge":{"${m0}":{"__proto__":{"polluted":1}}}}}}`)),
    M.applyDelta(base, JSON.parse(`{"delta":1,"from":"${id}","to":"${id}","lists":{"devices":{"sub":{"${m0}":{"link":{"__proto__":{"polluted":1}}}}}}}`)),
    M.applyDelta(base, JSON.parse(`{"delta":1,"from":"${id}","to":"${id}","lists":{"devices":{"sub":{"__proto__":{"link":{}}}}}}`)),
  ], [null, null, null, null, null, null, null, null, null, null, null, null, null, null]);
  const el = M.applyDelta(base, mk({ lists: { devices: { sub: { [m0]: { flows: { 1: ["x", "udp", 1, 2] } } } } } }));
  check("delta: a list's elements are replaced by place; the list the page held is left as it was",
    [el.devices[1].flows[1], el.devices[1].flows.length, el.devices[1].flows[0] === base.devices[1].flows[0], base.devices[1].flows[1][0]], [["x", "udp", 1, 2], 4, true, "203.0.113.10"]);
  check("delta: nothing reached Object.prototype", ({}).polluted, undefined);
  const raw = json("tests/golden/airtel-v2/loop/run/state.json"), text = JSON.stringify(raw);
  M.load(raw);
  check("model: load leaves the document as it came (a delta is applied to it later)", JSON.stringify(raw) === text, true);
}

/* ---------- model.js: the golden state documents ---------- */
{
  const M = page(["model.js"]).LOOKOUT_MODEL;
  const v2 = json("tests/golden/airtel-v2/loop/run/state.json"), v1 = json("tests/golden/airtel/loop/run/state.json");
  const A = M.load(v2), B = M.load(v1);
  check("model: v2 schema", A.schema, 2);
  check("model: the active drive reports its history limit", A.router.storage.find(d => d.role === "data").history_days, 31);
  check("model: missing history limits remain unknown", M.load({ schema: 2, router: {storage: [{ role: "data" }]}}).router.storage[0].history_days, null);
  check("model: v2 devices", A.devices.length + A.offline.length, v2.devices.length + v2.offline.length);
  check("model: events become objects", A.events[0], { ts: v2.events[0][0], who: v2.events[0][1], kind: v2.events[0][2], text: v2.events[0][3] });
  check("model: every event kept, oldest first", [A.events.length, A.events.every((e, i) => !i || A.events[i - 1].ts <= e.ts)], [v2.events.length, true]);
  check("model: vendor ssh guard read through the model", A.ssh_guard, { ok: true, iface: "LAN", port: 22, listening: true, checked: 1796488850, firmware: "AOT5222ZY_V1.0.9" });
  check("model: no raw vendor pass-through", "vendor" in A, false);
  check("model: performance monitoring defaults on and follows the router setting",
    [A.performance, ...[false, true].map(performance => M.load({ schema: 2, features: { performance } }).performance)], [true, false, true]);
  ok("model: caps decide features", typeof A.has("wifi") === "boolean" && A.why("wifi") === "");
  // the schema 1 document of the same run, upgraded, reads the same where both carry the field
  check("model: v1 upgraded", B.schema, 2);
  check("model: v1 and v2 agree on devices", B.devices.map(d => d.mac).sort(), A.devices.map(d => d.mac).sort());
  check("model: v1 and v2 agree on events", B.events, A.events);
  check("model: v1 and v2 agree on the router", [B.router.model, B.router.uptime_s], [A.router.model, A.router.uptime_s]);
  check("model: v1 and v2 agree on the ssh guard", [B.ssh_guard.ok, B.ssh_guard.port, B.ssh_guard.firmware], [A.ssh_guard.ok, A.ssh_guard.port, A.ssh_guard.firmware]);
  check("model: v1 and v2 agree on the WAN address", B.wan.ip4, A.wan.ip4);
  for (const f of ["airtel-v2/oneshot/stdout.json", "airtel-real/loop/run/state.json", "airtel-real/oneshot/stdout.json", "airtel/oneshot/stdout.json"]) {
    const raw = json(`tests/golden/${f}`), D = M.load(raw);
    check(`model: ${f} loads`, [D.schema, D.events.length, D.devices.length], [2, (raw.events || []).length, raw.devices.length]);
  }
  check("model: no vendor extra is null", M.load(json("tests/golden/airtel-v2/oneshot/stdout.json")).ssh_guard, null);
  {
    const ab = M.load({ schema: 2, adblock: { on: true, engine: "adguard", managed: true, lists: ["AdGuard DNS filter", "StevenBlack Unified"], extra_list: true, rss_bytes: 137363456 } }).adblock;
    const of = M.load({ schema: 2, adblock: { on: false, adguard: { can: false, why: "memory", download_bytes: 1, installed_bytes: 2, free_bytes: 3, mem_bytes: 83886080, mem_free_bytes: 74448896 } } }).adblock.adguard;
    check("model: AdGuard Home's memory, its extra list, and the offer's memory figures", [ab.extra_list, ab.rss, of.why, of.mem, of.memFree], [true, 137363456, "memory", 83886080, 74448896]);
    check("ui: the switch to AdGuard Home says what it costs in memory, and why it isn't offered", [/\['Memory', `About \$\{free\(g\.memFree, g\.mem\)\}`\]/.test(read("router/www/app.js")), /memory: g => `It needs about \$\{MBs\(g\.memNeed\)\}/.test(read("router/www/app.js")), /adguard_memory:/.test(read("router/www/call.js")), /id="agDrop"/.test(read("router/www/app.js"))], [true, true, true, true]);
  }
  check("model: dns.upstream keeps valid provider and editable flag, drops invalid",
    [M.load({ schema: 2, dns: { upstream: { provider: "google", editable: true } } }).dns.upstream,
     M.load({ schema: 2, dns: { upstream: { provider: "isp", editable: false } } }).dns.upstream,
     M.load({ schema: 2, dns: { upstream: { provider: "bogus", editable: true } } }).dns.upstream,
     M.load({ schema: 2 }).dns.upstream],
    [{ provider: "google", editable: true }, { provider: "isp", editable: false }, null, null]);
  check("ui: DNS provider dropdown in Router card and active-first Home ping order",
    [/id="dnsProv"/.test(read("router/www/app.js")), /pings\.unshift\(pings\.splice\(actIdx, 1\)\[0\]\)/.test(read("router/www/app.js")), /dns_adguard_readonly:/.test(read("router/www/call.js"))],
    [true, true, true]);
  check("model: odd events are dropped, not shown", M.load({ schema: 2, events: [[1, "router", "reboot", "ok"], "x", [2], [3, "", "warn", "y"]] }).events.length, 1);
  // an access point (docs/schema.md "Access point"): the flag, the uplink, and which devices sit on the main router
  const ap = M.load({ schema: 2, setup: { topology: "ap" }, caps: { flows: { ok: false, why: "ap_mode" } },
    uplink: { ifname: "lan4", counted: "port", ip4: "192.168.1.2", gateway_ip4: "192.168.1.1", gateway_mac: "02:00:5E:20:00:FE", latency_ms: 0.6 },
    devices: [{ mac: "02:00:5e:20:00:01", link: { type: "wifi", band: "5" } }, { mac: "02:00:5e:20:00:40", link: { type: "wired", port: "lan4", via: "uplink" } }, { mac: "02:00:5e:20:00:41", link: { type: "wired", port: "lan2" } }] });
  check("model: access point flag and uplink", [ap.ap, ap.uplink.counted, ap.uplink.gateway_ip4, ap.uplink.gateway_mac], [true, "port", "192.168.1.1", "02:00:5e:20:00:fe"]);
  check("model: only devices behind the uplink are on the main router", ap.devices.map(d => d.upstream), [false, true, false]);
  check("model: the main router's features say why they are missing", [ap.has("flows"), ap.cap("flows").why], [false, "ap_mode"]);
  check("model: a router has no uplink", [A.ap, A.uplink, A.devices.some(d => d.upstream)], [false, null, false]);
  // every network a router serves (docs/schema.md devices[].segment): each device with its network,
  // a device with IPv6 addresses only, a device gone offline on another network
  const ev = M.load({ schema: 2, lan: { segments: [{ id: "lan", role: "lan", ifname: "br-lan.1", ip4: "192.168.1.1", listed: true }, { id: "iot", role: "iot", ifname: "br-lan.20", ip4: "192.168.20.1", cidr4: "192.168.20.0/24", listed: true }, { id: "modem", role: "other", ifname: "eth0.2", ip4: "192.168.100.2" }] },
    devices: [{ mac: "02:00:5e:20:00:01", ip4: "192.168.1.21", segment: "lan" }, { mac: "02:00:5e:20:01:01", ip4: "192.168.20.31", segment: "iot" }, { mac: "02:00:5e:20:01:09", ip6: ["2001:db8:aa:20::9"], segment: "iot" }],
    offline: [{ mac: "02:00:5e:20:01:02", ip4: "192.168.20.32", last_seen: 900, segment: "iot" }] });
  check("model: every network: segments in order, the ones whose devices are listed marked", ev.segments.map(s => [s.id, !!s.listed]), [["lan", true], ["iot", true], ["modem", false]]);
  check("model: every network: devices keep their network", ev.devices.map(d => [d.segment, d.ip]), [["lan", "192.168.1.21"], ["iot", "192.168.20.31"], ["iot", null]]);
  check("model: every network: an IPv6-only device keeps its addresses", ev.byMac["02:00:5e:20:01:09"].ip6, ["2001:db8:aa:20::9"]);
  check("model: every network: an offline device keeps its network", [ev.offline[0].segment, ev.offline[0].ip, ev.offline[0].offline], ["iot", "192.168.20.32", true]);
  // the other lookouts on the network (docs/schema.md "Other lookouts"): what a peer said about itself is not trusted here either
  const peer = { id: "0123456789abcdef", name: "attic", model: "Example AX3000", mode: "ap", url: "http://192.168.1.3:8080/", last_seen: 1000, found: "lan" };
  const pe = (over, ts) => M.load({ schema: 2, ts: ts || 1040, lookouts: [{ ...peer, ...over }] }).lookouts;
  check("model: a lookout is read field by field (a version an older node sends is not kept)", pe({ version: "0.9.4" }), [{ id: "0123456789abcdef", name: "attic", model: "Example AX3000", mode: "ap", url: "http://192.168.1.3:8080/", addr: "192.168.1.3", last_seen: 1000, main: false, quiet: false, same_id: false, twins: [], confirmed: false, confirmed_addr: null }]);
  check("model: the main router, a path, one that stopped answering", [pe({ found: "gateway", mode: "router" })[0].main, pe({ url: "http://10.0.0.2:8081/lookout/" })[0].url, pe({}, 1000 + 601)[0].quiet, pe({ last_seen: null })[0].quiet], [true, "http://10.0.0.2:8081/lookout/", true, true]);
  check("model: finding lookouts switched off, none found, an empty Lua table", [M.load({ schema: 2 }).lookouts, M.load({ schema: 2, lookouts: [] }).lookouts, M.load({ schema: 2, lookouts: {} }).lookouts], [null, [], []]);
  const bad = [{ url: "https://192.168.1.3:8080/" }, { url: "http://example.com:8080/" }, { url: "http://192.168.1.3:8080//example.com" }, { url: "http://192.168.1.3:8080/a/../b" },
    { url: "http://192.168.1.3:8080/?next=http://example.com" }, { url: "http://192.168.1.3:8080/#x" }, { url: "http://192.168.1.3@example.com:8080/" }, { url: "http://192.168.1.3:99999/" },
    { url: "http://192.168.1.3:0/" }, { url: "http://192.168.1.3/" }, { url: "http://203.0.113.5:8080/" }, { url: "http://127.0.0.1:8080/" }, { url: "http://192.168.1.300:8080/" },
    { url: "javascript:alert(1)" }, { url: "http://192.168.1.3:8080/\"onmouseover=alert(1)" }, { url: " http://192.168.1.3:8080/" }, { url: "http://192.168.1.3:8080/\nx" }, { url: 5 }, { url: null },
    { name: "<img src=x onerror=alert(1)>" }, { name: "a\"b" }, { name: "a\nb" }, { name: "abc\u202etxt.exe" }, { name: "" }, { name: "n".repeat(65) }, { name: 7 }, { name: ["attic"] },
    { id: "abc" }, { id: "0123456789ABCDEF" }, { id: "0123456789abcdeg" }, { id: 5 }, { mode: "gateway" }, { mode: null },
    // S1: characters that cannot be seen or that reorder the line, a space at either end
    { name: "att\u200bic" }, { name: "att\u200cic" }, { name: "att\u200dic" }, { name: "\u200eattic" }, { name: "\u200fattic" }, { name: "\u202aattic" }, { name: "\u2066attic" },
    { name: "\u2069attic" }, { name: "\u2060attic" }, { name: "\ufeffattic" }, { name: "\u061cattic" }, { name: "a\u00adttic" }, { name: "attic\u2028" }, { name: " attic" }, { name: "attic " },
    // S11: one spelling of each number in the link
    { url: "http://010.0.0.2:8080/" }, { url: "http://10.00.0.2:8080/" }, { url: "http://10.0.0.02:8080/" }, { url: "http://192.168.1.3:08080/" }, { url: "http://192.168.001.3:8080/" }];
  check("model: a lookout with anything unexpected in its link, name, id or mode is left out", bad.map(o => pe(o).length), bad.map(() => 0));
  check("model: an odd model is dropped, the lookout stays", [pe({ model: "<b>x</b>" })[0].model, pe({ model: "Ex\u202eample" })[0].model, pe({ model: 5 }).length], [null, null, 1]);
  check("model: the link is written out again from its parts", [pe({ url: "http://10.0.0.2:8081/lookout/" })[0].url, pe({ url: "http://10.0.0.0:80/" })[0].url], ["http://10.0.0.2:8081/lookout/", "http://10.0.0.0:80/"]);
  const many = M.load({ schema: 2, ts: 1040, lookouts: [peer, peer, "x", null, 5, ...Array.from({ length: 40 }, (_, i) => ({ ...peer, id: (1000 + i).toString(16).padStart(16, "0"), url: `http://10.1.${i}.2:8080/` }))] }).lookouts;
  check("model: one entry an address, at most 16, junk skipped", [many.length, new Set(many.map(p => p.addr)).size], [16, 16]);
  // S1: two addresses with one id are both kept and marked; the main router first, the quiet last, names in number order
  const two = M.load({ schema: 2, ts: 1040, lookouts: [peer, { ...peer, url: "http://192.168.1.66:8080/" }, { ...peer, id: "1111111111111111", url: "http://192.168.1.9:8080/" }] }).lookouts;
  check("model: one id at two addresses: both listed, both marked, each names the other", two.map(p => [p.addr, p.same_id, p.twins]), [["192.168.1.3", true, ["192.168.1.66"]], ["192.168.1.9", false, []], ["192.168.1.66", true, ["192.168.1.3"]]]);
  // R2: confirmed only when the router says so (the owner confirmed this id at this address)
  check("model: confirmed is the router's true, nothing else", [pe({ confirmed: true })[0].confirmed, pe({ confirmed: "yes" })[0].confirmed, pe({ confirmed: 1 })[0].confirmed, pe({})[0].confirmed], [true, false, false, false]);
  // R3: more answered than the list holds
  check("model: lookouts_more, a positive whole number or 0", [5, 0, -1, 1.5, "3", null, 999].map(v => M.load({ schema: 2, lookouts: [], lookouts_more: v }).lookouts_more), [5, 0, 0, 0, 0, 0, 64]);
  check("model: no lookouts_more without the list", M.load({ schema: 2, lookouts_more: 3 }).lookouts_more, 0);
  // R4: an id confirmed at another address names it (a home network address in its one spelling, never its own)
  check("model: confirmed_addr, a home address that is another one, else null",
    ["192.168.1.9", "192.168.1.3", "8.8.8.8", "010.0.0.2", ["192.168.1.9"], 5, null].map(v => pe({ confirmed_addr: v })[0].confirmed_addr), ["192.168.1.9", null, null, null, null, null, null]);
  check("model: no confirmed_addr on a confirmed entry", pe({ confirmed: true, confirmed_addr: "192.168.1.9" })[0].confirmed_addr, null);
  // R8: the ones turned away from a full list, checked as the list is; at most 8, in the router's order, never the main router or twins
  const un = M.load({ schema: 2, ts: 1040, lookouts: [peer], lookouts_more: 12, lookouts_unlisted: [
    ...Array.from({ length: 10 }, (_, i) => ({ ...peer, id: (2000 + i).toString(16).padStart(16, "0"), name: "ap-" + i, url: `http://10.2.0.${i + 2}:8080/`, found: "gateway" })),
    { ...peer, name: "<b>" }] });
  check("model: lookouts_unlisted", [un.lookouts_unlisted.length, un.lookouts_unlisted[0].name, un.lookouts_unlisted.every(p => !p.main && !p.same_id)], [8, "ap-0", true]);
  check("model: lookouts_unlisted junk and absent", [M.load({ schema: 2, lookouts: [], lookouts_unlisted: [{ ...peer, name: "<b>" }, 5] }).lookouts_unlisted, M.load({ schema: 2, lookouts: [] }).lookouts_unlisted, M.load({ schema: 2, lookouts_unlisted: [peer] }).lookouts_unlisted], [[], [], []]);
  // R5: while the card is held, rows keep their order; newcomers go below, one that left stays
  const r = (id, addr, name) => ({ id, addr, name });
  const was = [r("a", "10.0.0.2", "attic"), r("b", "10.0.0.3", "barn"), r("c", "10.0.0.4", "cellar")];
  const now = [r("n", "10.0.0.9", "aaa-new"), r("c", "10.0.0.4", "cellar-2"), r("a", "10.0.0.2", "attic")];
  check("ui: peerKeep keeps the order drawn, refreshes the data, keeps one that left, puts a newcomer last", M.peerKeep(now, was).map(p => p.id + p.name), ["aattic", "bbarn", "ccellar-2", "naaa-new"]);
  check("ui: peerKeep with nothing drawn yet is the list", M.peerKeep(now, []).map(p => p.id), ["n", "c", "a"]);
  check("ui: one id at a new address is another row", M.peerKeep([r("a", "10.0.0.66", "attic")], [r("a", "10.0.0.2", "attic")]).map(p => p.addr), ["10.0.0.2", "10.0.0.66"]);
  // R4: the button
  const tw = { id: "0123456789abcdef", name: "attic", addr: "192.168.1.66", confirmed_addr: "192.168.1.3" };
  // round 6: a short label that fits the column (the old address in the aria-label and the row's line)
  check("ui: a twin of a confirmed id: Use this address, the old one named to a screen reader", M.peerAction(tw, false), { on: true, replace: "192.168.1.3", label: "Use this address", aria: "Use 192.168.1.66 for attic instead of 192.168.1.3" });
  check("ui: Add to menu and Remove from menu, a pair; Remove alone for a box gone (it is not in the menu)",
    [M.peerAction({ ...tw, confirmed_addr: null }, false), M.peerAction(tw, true), M.peerAction({ ...tw, missing: true }, true)],
    [{ on: true, label: "Add to menu", aria: "Add attic at 192.168.1.66 to the menu" }, { on: false, label: "Remove from menu", aria: "Remove attic at 192.168.1.66 from the menu" },
     { on: false, label: "Remove", aria: "Remove attic at 192.168.1.66 from this list" }]);
  check("ui: no label is wider than Remove from menu (the first button's 11.5em column)", ["Add to menu", "Use this address", "Remove"].every(t => t.length <= "Remove from menu".length), true);
  // round 6: the toast says what happened, once; where the menu is, the line above the rows says (on a page opened anywhere)
  const p1 = { name: "attic", addr: "192.168.1.3" };
  check("ui: toast, added", M.peerToast(p1, { on: true }), "attic added to the menu.");
  // confirmed boxes no longer found: muted rows to remove them from; a name the router did not keep reads as such
  const ms = M.load({ schema: 2, ts: 5000, lookouts: [], lookouts_missing: [{ id: "5555555555555555", name: "garage", mode: "router", url: "http://192.168.1.200:8080/", last_seen: 1000 },
    { id: "6666666666666666", url: "http://192.168.1.201:8081/l/" }, { id: "7777777777777777", name: "<b>", url: "http://8.8.8.8:8080/" }, 5] }).lookouts_missing;
  check("model: lookouts_missing", ms.map(p => [p.name, p.mode, p.addr, p.confirmed, p.quiet, p.missing, p.main]),
    [["garage", "router", "192.168.1.200", true, true, true, false], ["Unnamed lookout", null, "192.168.1.201", true, true, true, false]]);
  check("model: no lookouts_missing without the list", [M.load({ schema: 2, lookouts_missing: [ms[0]] }).lookouts_missing, M.load({ schema: 2, lookouts: [] }).lookouts_missing], [[], []]);
  check("ui: toast, moved, turned away, removed, a box gone removed",
    [M.peerToast(p1, { on: true, replace: "192.168.1.9" }), M.peerToast(p1, { on: true, away: true }), M.peerToast(p1, { on: false }), M.peerToast({ ...p1, missing: true }, { on: false })],
    ["attic at 192.168.1.3 added to the menu.", "attic added to the menu. It joins the list the next time it answers, within two minutes.", "attic removed from the menu", "attic removed"]);
  // R5: names that would look empty or like another are refused, the same cases as lib/lookout/peers.lua (tests/lib/peer-names.json)
  const names = json("tests/lib/peer-names.json");
  check("model: names refused as by the router", names.refused.filter(n => M.peerText(n)), []);
  check("model: names taken as by the router", names.taken.filter(n => !M.peerText(n)), []);
  check("model: a lone surrogate is broken text", [M.peerText("a\ud800b"), M.peerText("\udc00")], [false, false]);
  // access points (nodes[]): this box first, the others checked one by one; D.aps the access points among the others
  const nd = M.load({ schema: 2, ts: 5000, nodes: [
    { id: "self", kind: "router", name: "OpenWrt", ip4: "192.168.1.1", self: true, source: "self", state: "ok", last_ok: 5000 },
    { id: "5ea1ab00", ap_id: "5ea1ab00", kind: "ap", name: "Upstairs", mac: "02:5A:11:3C:00:21", ip4: "192.168.1.230", source: "manual", state: "ok", last_ok: 4998, latency_ms: 1.8 },
    { id: "5ea1ab01", ap_id: "5ea1ab01", kind: "ap", name: "Garage", ip4: "192.168.1.231", source: "manual", state: "down", why: "no_answer", last_ok: 3000 },
    { id: "a11ce00000000000", kind: "router", name: "attic", ip4: "192.168.1.3", source: "lookout", state: "ok" },
    { id: "5ea1ab02", kind: "ap", name: "<b>x</b>", source: "manual", state: "ok" }, { id: "../x", kind: "ap", name: "Loft", source: "manual", state: "ok" },
    { id: "5ea1ab03", kind: "ap", name: "Shed", ip4: "8.8.8.8", source: "manual", state: "ok" }, { id: "5ea1ab04", kind: "switch", name: "Hall", source: "manual", state: "ok" },
    { id: "5ea1ab05", kind: "ap", name: "Porch", source: "manual", state: "up", latency_ms: -1 }] });
  check("model: nodes checked one by one", nd.nodes.map(n => [n.id, n.name, n.mac, n.state, n.latency_ms]),
    [["self", "OpenWrt", null, "ok", null], ["5ea1ab00", "Upstairs", "02:5a:11:3c:00:21", "ok", 1.8], ["5ea1ab01", "Garage", null, "down", null], ["a11ce00000000000", "attic", null, "ok", null], ["5ea1ab05", "Porch", null, "unknown", null]]);
  check("model: the access points are the others of kind ap", nd.aps.map(n => n.name), ["Upstairs", "Garage", "Porch"]);
  check("model: no nodes, no access points", [M.load({ schema: 2 }).nodes, M.load({ schema: 2, nodes: {} }).aps], [[], []]);
  // review 3, 8: one the owner named stays an access point whatever kind it reports; an unnamed lookout access point is listed too
  const nd2 = M.load({ schema: 2, ts: 5000, nodes: [
    { id: "self", kind: "router", name: "OpenWrt", self: true, source: "self", state: "ok" },
    { id: "b0b0000000000000", ap_id: "5ea1ab07", kind: "router", name: "Den", mac: "02:5a:11:3c:00:27", ip4: "192.168.1.7", source: "lookout", state: "ok" },
    { id: "c0c0000000000000", kind: "ap", name: "attic", ip4: "192.168.1.8", source: "lookout", state: "down", why: "no_answer" }] });
  check("model: a named one is an access point; an unnamed lookout one is too (Settings lists both)", nd2.aps.map(n => [n.name, n.ap_id]), [["Den", "5ea1ab07"], ["attic", null]]);
  // review 7a: Logs name an access point's MAC (it left the device list)
  check("model: access points by MAC for Logs", Object.keys(nd2.nodeByMac).map(m => [m, nd2.nodeByMac[m].name]), [["02:5a:11:3c:00:27", "Den"]]);
  // review 2, 7b: the devices offered; nothing preselected unless the page was opened from one that is offered
  const dv = [{ mac: "02:00:00:00:00:01", _c: { label: "Zed" } }, { mac: "02:00:00:00:00:02", _c: { label: "Laptop" }, me: true },
    { mac: "02:00:00:00:00:03", _c: { label: "Blocked TV" }, blocked: true }, { mac: "02:00:00:00:00:04", _c: { label: "Alpha" }, offline: true },
    { mac: "02:00:00:00:00:05", _c: { label: "Beta" } }, { mac: "02:00:00:00:00:06", _c: { label: "Taken" } }];
  const pk = (pre) => { const r = M.apPick(dv, ["02:00:00:00:00:06"], pre); return [r.list.map(d => d._c.label), r.value]; };
  check("ui: Add access point offers no device of yours, none blocked, none taken; online first", pk()[0], ["Beta", "Zed", "Alpha"]);
  check("ui: Add access point preselects only the device it was opened from", [pk()[1], pk({ mac: "02:00:00:00:00:05" })[1], pk({ mac: "02:00:00:00:00:02" })[1], pk({ mac: "02:00:00:00:00:03" })[1]],
    ["", "02:00:00:00:00:05", "", ""]);
  // re-review N1: Fix opens Other lookouts when only router-mode lookouts are down
  const nn = (kind, state, ap_id) => ({ kind, state, ap_id: ap_id || null, self: false });
  check("ui: the banner's Fix goes where the ones down are listed", [M.apFix([nn("router", "down")]), M.apFix([nn("router", "down"), nn("ap", "down")]),
    M.apFix([nn("router", "down", "5ea1ab07")]), M.apFix([nn("router", "down"), nn("ap", "ok")]), M.apFix([])], ["sPeers", "aps", "aps", "sPeers", "aps"]);
  // Round E: the Access points page (model.js parts: channel spans and clashes, what each box needs, the order, look-alikes, room)
  check("model: a radio's span of 20 MHz channels: 2.4 GHz ±2 (±6 at 40 MHz), 5 GHz blocks from 36 and 149, 6 GHz from 1",
    [M.apSpan("5", 36, 160), M.apSpan("5", 44, 80), M.apSpan("5", 149, 80), M.apSpan("5", 100, 20), M.apSpan("2.4", 6, 20), M.apSpan("2.4", 1, 40), M.apSpan("6", 37, 160)],
    [[36, 64], [36, 48], [149, 161], [100, 100], [4, 8], [-5, 7], [33, 61]]);
  {
    const bx = [{ id: "self", name: "This router", radios: [{ band: "5", channel: 36, width_mhz: 160 }, { band: "2.4", channel: 11, width_mhz: 20 }] },
      { id: "a", name: "Upstairs", radios: [{ band: "5", channel: 44, width_mhz: 80 }, { band: "2.4", channel: 6, width_mhz: 20 }] },
      { id: "b", name: "Garage", radios: [{ band: "5", channel: 149, width_mhz: 80 }, { band: "2.4", channel: 8, width_mhz: 20 }] },
      { id: "c", name: "Loft", radios: [{ band: "5", channel: 149, width_mhz: 80 }, { band: "2.4", channel: 1, width_mhz: 20 }] },
      { id: "d", name: "Hall", radios: [{ band: "5", channel: 100, width_mhz: 20 }] }];
    const cl = M.apClash(bx);
    const mesh = ["a", "b", "c"].map(id => ({ id, name: id, radios: [{ band: "5", channel: 149, mesh: true }] }));
    check("mesh peers keep their shared channel", M.apClash(mesh).pairs, []);
    mesh[2].radios[0].mesh = false;
    const mixed = M.apClash(mesh);
    check("mesh plus independent AP still warns without splitting the mesh", [mixed.pairs.length,
      M.apChanFixes(mixed.pairs, mesh, "5").some(s => s.includes("mesh") && !s.includes("Give each"))], [2, true]);
    const pairMix = [{ id: "m", name: "MeshAP", radios: [{ band: "5", channel: 149, width_mhz: 80, mesh: true }] },
      { id: "i", name: "Garage", radios: [{ band: "5", channel: 149, width_mhz: 80 }] }];
    check("single mesh plus independent AP suggests moving only the independent AP",
      M.apChanFix(M.apClash(pairMix).pairs[0], pairMix),
      "MeshAP and Garage share channel 149. MeshAP uses 802.11s mesh; move Garage to channel 36.");
    check("link score: band thresholds, missing band and absent rates", M.fastLinks([
      { band: "2.4", tx_bps: 24e6 }, { band: "2.4", tx_bps: 11e6 }, { band: "5", tx_bps: 72e6 },
      { band: "6", tx_bps: 100e6 }, { band: "5", tx_bps: 0 }, { tx_bps: 20e6 }, { band: "2.4" }
    ]), { fast: 2, total: 4 });
    check("signal score: excludes missing and zero signals instead of counting null/0 > -70 as good", M.goodSignals([
      { sig: -55 }, { sig: -69 }, { sig: -70 }, { sig: -82 }, { sig: null }, { sig: 0 }, {}
    ]), { good: 2, total: 4 });
    check("wifiSummary: empty, all-null, mixed singular/plural, weak, all-good", [
      M.wifiSummary([], "router"),
      M.wifiSummary([{ sig: null }, { sig: 0 }], "router"),
      M.wifiSummary([{ sig: -58 }, { sig: null }], "router"),
      M.wifiSummary([{ sig: -58 }, { sig: null }, { sig: 0 }], "router"),
      M.wifiSummary([{ sig: -75 }, { sig: null }], "router"),
      M.wifiSummary([{ sig: -58 }, { sig: -62 }], "router")
    ], [
      { kind: "none", text: "Scored once a device is on Wi-Fi." },
      { kind: "off", text: "No signal readings yet." },
      { kind: "ok", text: "Every device with a reading has a good signal. 1 has no reading yet." },
      { kind: "ok", text: "Every device with a reading has a good signal. 2 have no reading yet." },
      { kind: "slow", text: "1 device has a weak signal (−70 dBm or weaker), far from the router." },
      { kind: "ok", text: "Every device has a good signal." }
    ]);
    check("model: channel clashes: the same channel, overlapping 5 GHz spans, 2.4 GHz channels closer than 5 apart", cl.pairs.map(p => [p.band, p.a.id, p.b.id, p.same]),
      [["5", "self", "a", false], ["2.4", "self", "b", false], ["2.4", "a", "b", false], ["5", "b", "c", true]]);
    check("model: each box flagged only on the band that clashes; one alone on its channel never", [cl.flag.c, cl.flag.d], [{ "5": true }, undefined]);
    check("model: a clash's fix names the wide one, and a channel no box uses (Hall has 100)", cl.pairs.map(p => M.apChanFix(p, bx)), [
      "This router’s 160 MHz from channel 36 covers Upstairs on 44, so the two take turns on the air. Narrow This router to 80 MHz, or move Upstairs to channel 116.",
      "This router on 11 and Garage on 8 overlap. Use only 1, 6 and 11 on 2.4 GHz.", "Upstairs on 6 and Garage on 8 overlap. Use only 1, 6 and 11 on 2.4 GHz.",
      "Garage and Loft both use channel 149, so they take turns on the air. Move one of them to channel 116."]);
    // one sentence per group: three boxes on one 2.4 GHz channel are one group; two separate clashes on 5 GHz are two
    const b3 = [{ id: "s", name: "This router", radios: [{ band: "2.4", channel: 11 }, { band: "5", channel: 36, width_mhz: 80 }] }, { id: "p", name: "AP 7", radios: [{ band: "2.4", channel: 11 }, { band: "5", channel: 44, width_mhz: 80 }] },
      { id: "q", name: "AP 8", radios: [{ band: "2.4", channel: 11 }, { band: "5", channel: 149, width_mhz: 80 }] }, { id: "r", name: "Garden office", radios: [{ band: "5", channel: 149, width_mhz: 80 }] }];
    const c3 = M.apClash(b3);
    check("model: channel clashes, one sentence per group (three on one channel, two clashes on one band)", [M.apChanFixes(c3.pairs, b3, "2.4"), M.apChanFixes(c3.pairs, b3, "5").length,
      M.apChanFixes(c3.pairs, b3, "5").every(t => /This router and AP 7|AP 8 and Garden office/.test(t))],
      [["This router, AP 7 and AP 8 all use channel 11, so they take turns on the air. Spread them over 1, 6 and 11."], 2, true]);
    check("model: no clash when every box has its own channel", M.apClash([bx[0], { id: "x", name: "X", radios: [{ band: "5", channel: 149, width_mhz: 80 }, { band: "2.4", channel: 1, width_mhz: 20 }] }]).pairs, []);
    const nd = (state, o = {}) => ({ id: "a", ap_id: "5ea1ab00", name: "Upstairs", source: "ubus", state, ip: "192.168.1.230", last_ok: 1000, last_poll: 1000, ts: 2200, ...o });
    const oo = { clk: t => "T" + t, dur: s => s + " s", went: "Kindle moved to Garage.", name: "Upstairs" };
    const need = (st, o) => { const r = M.apNeed(nd(st, o), oo); return r && [r.st, r.k, r.row, r.act]; };
    check("ui: every state is one sentence and one action", ["ok", "down", "setup", "auth", "stale", "https_only", "moved", "old", "invalid", "unsupported", "unknown"].map(st => need(st, st === "old" ? { source: "feed" } : {})), [null,
      ["down", "drop", "Not answering since T1000", ["Check now", "check"]], ["setup", "off", "Not connected yet", ["Finish connecting", "again"]],
      ["auth", "slow", "Sign-in refused", ["Connect again", "again"]], ["stale", "slow", "Device list 20 min old", ["Check now", "check"]],
      ["https_only", "slow", "Its admin page is HTTPS only", ["Install lookout instead", "install"]], ["moved", "slow", "Another device at its address", ["Change address", "addr"]],
      ["old", "slow", "lookout on it is too old", ["Update it", "update"]], ["invalid", "slow", "Answer not readable", ["Change connection", "switch"]],
      ["unsupported", "slow", "Doesn’t share its devices", ["Change connection", "switch"]], ["waiting", "off", "Waiting for its first answer", ["Check now", "check"]]]);
    check("ui: a box down says since when, for how long and where its devices went", M.apNeed(nd("down"), oo).full, "Not answering since T1000 (1200 s). Kindle moved to Garage.");
    check("ui: just watching is a quiet strip, not a problem", (r => [r.watch, r.full, r.act])(M.apNeed({ id: "a", name: "Upstairs", source: "manual", state: "ok", latency_ms: 2 }, oo)),
      [true, "lookout only checks that Upstairs is on.", ["Show its devices", "switch"]]);
    check("ui: Install lookout is never offered as the cure without saying it needs room", /2 MB/.test(M.apNeed(nd("https_only"), oo).fix), true);
    const rows = [{ id: "z", name: "Zed", need: null }, { id: "self", self: true, name: "" }, { id: "b", name: "Beta", need: M.apNeed(nd("auth"), oo) },
      { id: "d", name: "Alpha", need: M.apNeed(nd("down"), oo) }, { id: "w", name: "Aaa", need: M.apNeed({ source: "manual", state: "ok", name: "x" }, oo) }];
    check("ui: the list: this router first, then the ones needing attention (down first), then the rest by name", M.apOrder(rows).map(r => r.id), ["self", "d", "b", "w", "z"]);
    check("ui: a device whose name says access point is suggested, never yours", [M.apLooks({ host: "Archer_A7" }), M.apLooks({ host: "OpenWrt" }), M.apLooks({ host: "iPhone" }), M.apLooks({ host: "Archer_A7", me: true }), M.apLooks({ name: "RT-AX58U" })],
      ["Its name says it is a TP-Link router or access point", "Its name says it runs OpenWrt", null, null, "Its name says it is an ASUS router or access point"]);
    check("ui: lookout is offered for installing only where it fits (about 2 MB free)", [M.apCanHost({ flash_avail_kb: 12288 }), M.apCanHost({ flash_avail_kb: 144 }), M.apCanHost({}).ok],
      [{ ok: true, why: "Has room for lookout (12 MB free)." }, { ok: false, code: "storage", why: "Not enough room for lookout: it needs about 2 MB of free storage and this one has 144 KB." }, null]);
    const L2 = M.load({ schema: 2, ts: 10, nodes: [{ id: "self", kind: "router", name: "R", source: "self", state: "ok", self: true },
      { id: "5ea1ab00", ap_id: "5ea1ab00", kind: "ap", name: "Up", source: "ubus", via: "ubus", state: "ok", flash_avail_kb: 144, flash_total_kb: 384 }] });
    check("model: an access point's free storage is kept", [L2.nodes[1].flash_avail_kb, L2.nodes[1].flash_total_kb], [144, 384]);
    const fd = (id, parent) => ({ id, ap_id: id, kind: "ap", name: "B" + id.slice(-1), source: "feed", via: "lookout", state: "ok", ...(parent ? { parent } : {}) });
    const L3 = M.load({ schema: 2, ts: 10, nodes: [{ id: "self", kind: "router", name: "R", source: "self", state: "ok", self: true },
      fd("5ea1ab01"), fd("5ea1ab02", { node: "5ea1ab01", port: "lan3" }), fd("5ea1ab03", { node: "self", port: "lan3" }), fd("5ea1ab04", { node: "5ea1ab01", port: "<b>x</b>" }),
      fd("5ea1ab05", { node: "5ea1ab01", port: "averyveryverylongportname" }), fd("5ea1ab06", "5ea1ab01")] });
    check("model: a box plugged into another keeps that one's id and port; anything else is dropped", L3.nodes.slice(1).map(n => n.parent),
      [null, { node: "5ea1ab01", port: "lan3" }, null, null, null, null]);
    const L4 = M.load({ schema: 2, ts: 10, nodes: [{ id: "self", kind: "router", name: "R", source: "self", state: "ok", self: true },
      fd("5ea1ab01", { node: "5ea1ab02", port: "lan2" }), fd("5ea1ab02", { node: "5ea1ab01", port: "lan2" }), fd("5ea1ab03", { node: "5ea1ab03", port: "lan2" }),
      fd("5ea1ab04", { node: "5ea1ab09", port: "lan2" }), fd("5ea1ab05", { node: "5ea1ab01", port: "lan4" })] });
    check("model: a parent that is itself or not on the list is dropped; a ring is cut once", L4.nodes.slice(1).map(n => n.parent && n.parent.node), [null, "5ea1ab01", null, null, "5ea1ab01"]);
    const app = read("router/www/app.js"), apsj = read("router/www/aps.js"), idx = read("router/www/index.html");
    const VW = vm.runInNewContext("(" + app.match(/const VIEWS = (\[[^\]]*\]);/)[1] + ")");
    check("ui: Access points is its own page, between Wi-Fi and Devices, at /access-points", [VW.indexOf("aps") === VW.indexOf("radios") + 1, /aps: 'access-points'/.test(app),
      /data-view="radios"[^]*data-view="aps"[^]*data-view="clients"/.test(idx), /id="v-aps"/.test(idx)], [true, true, true, true]);
    check("ui: Performance is its own page at /performance, after Live, opened from Home's health card", [VW.indexOf("perf") === VW.indexOf("flows") + 1, /perf: 'performance'/.test(app),
      /data-view="flows"[^]*data-view="perf"[^]*data-view="logs"/.test(idx), /id="v-perf"/.test(idx), /<script[^>]*src="perf\.js(?:\?v=[a-f0-9]{8})?">/.test(idx), /<link href="perf\.css(?:\?v=[a-f0-9]{8})?"/.test(idx),
      /id="rH2"[^\n]*data-go="perf"/.test(idx), /\|performance\|/.test(idx), /'flows', 'perf', 'logs'/.test(app)], [true, true, true, true, true, true, true, true, true]);
    {
      const pj = read("router/www/perf.js");
      check("ui: Performance colours follow the service, never its rank; text never takes a series colour", [/const SLOT = \{ net: 1, wifi: 2, ads: 3, lookout: 4, dns: 5 \}/.test(pj), !/color:\$\{col\(/.test(pj)], [true, true]);
      check("ui: Performance explains every stretch with no readings, however narrow, and calls the peak the busiest minute",
        [/const hole = holes\(h\)\.find/.test(pj), /function showHole\(/.test(pj), (pj.match(/shade\(f[cm], h\)/g) || []).length, /out\.push\(\[h\.t0, h\.t\[0\]\]\)/.test(pj), /busiest minute \$\{/.test(pj), /peak \$\{Math\.round\(peak\)\}%/.test(pj)], [true, true, 2, true, true, false]);
      check("ui: Performance names no product and leaks no process arguments", [/AdGuard/.test(pj), /cmdline/.test(pj)], [false, false]);
    }
    check("ui: a box's page rides in history like a device's: back and forward work", [/S\.ap = view === 'aps' && st && st\.ap/.test(app), /ap: S\.view === 'aps' \? S\.ap : null/.test(app)], [true, true]);
    check("ui: every link that went to Settings › Access points opens the page", [/'settings', 'sAps'|data-[a-z]+="sAps"/.test(app), (app.match(/data-apgo=/g) || []).length >= 5], [false, true]);
    // real hardware: a main router with no Wi-Fi of its own whose access points share theirs; wired devices and an access point
    check("ui: the Wi-Fi pages stay open when only the access points have Wi-Fi, and say so", [/const wifiAny = \(\) => D\.has\('wifi'\) \|\| D\.apRadios\.length > 0/.test(app),
      /off = !!f && !can\(f\)/.test(app), /has no Wi-Fi of its own; showing your access points/.test(app), /has no Wi-Fi of its own/.test(read("router/www/wifi.js")),
      /has no Wi-Fi of its own/.test(read("router/www/channels.js"))], [true, true, true, true, true]);
    {
      const key = vm.runInNewContext("(" + app.match(/const apKey = (d => [^;]*);/)[1] + ")");
      check("ui: only Wi-Fi devices belong to an access point in the Devices filter", [key({ link: "wifi", node: "5ea1ab00" }), key({ link: "wifi", node: null }), key({ link: "wired", node: null }), key({ link: "unknown", node: null })],
        ["5ea1ab00", "self", null, null]);
    }
    check("ui: the page hides its own banners (ap_down, ap_feed) and the add dialog keeps the 8 limit", [/S\.view === 'aps' && AP_BANNER\.includes/.test(app), /named\(\)\.length >= MAX/.test(apsj)], [true, true]);
  }
  {
    const app = read("router/www/app.js"), css = read("router/www/design.css");
    // re-review N6
    check("ui: a router lookout's events read as an other lookout's; removing a named lookout says it stays", [/lookout: 'Other lookout'/.test(app), /It stays under Other lookouts/.test(read("router/www/aps.js"))], [true, true]);
    check("ui: the quiet Mark as access point link is a 32px target, 36px on phones", [/#detail \.apmk \.linkbtn\{[^}]*min-height:32px/.test(css), /max-width:760px\)\{ \[data-redesign\] #detail \.apmk \.linkbtn\{min-height:36px\}/.test(css)], [true, true]);
    check("ui: Mark as access point is a quiet line, never on your own device", [/data-act="apmark"/.test(app.match(/\$\{d\.me \? '' : `<p class="apmk">[^\n]*/)?.[0] || ''), /class="btn" data-act="apmark"/.test(app)], [true, false]);
    check("ui: marking a device sends its address with its MAC", /'ap_add', p && p\.mac \? \{ name: nm, mac: p\.mac, \.\.\.\(p\.ip && PM\.peerHome\(p\.ip\) \? \{ addr: p\.ip \}/.test(read("router/www/aps.js")), true);
    check("ui: access points have their own glyph in Topology, Home, the Wi-Fi page and their page", [(app.match(/ICON\.ap\b/g) || []).length, (app.match(/svgI\('ap', 16\)/g) || []).length, /L\.svgI\('ap', px\)/.test(read("router/www/aps.js"))], [3, 2, true]);
    // round 6 of Other lookouts: one access point icon (rows and the switcher), the switcher's menu named and its focus ring blue,
    // Tab out of the menu moves on from its button, Settings links match the panels they open
    const ins = read("router/www/insights.js");
    check("ui: Other lookouts and the switcher draw an access point with the access point icon", [/const peerIc = mode => svgI\(mode === 'ap' \? 'ap' : 'gw', 16\)/.test(app), /svgI\(p\.mode === 'ap' \? 'radio'/.test(app), /ic: peerIc\(D\.ap \? 'ap' : 'router'\)/.test(app)], [true, false, true]);
    check("ui: the switcher's menu: named, ArrowDown opens it, Tab leaves it from its button, a blue focus ring",
      [/menu\.setAttribute\('aria-label', 'Switch dashboard'\)/.test(ins), /e\.key === 'ArrowDown' && e\.target\.matches && e\.target\.matches\('\.top \[data-menu="nodes"\]'\)/.test(ins), /if \(e\.key === 'Tab'\) closeMenu\(true\)/.test(ins),
       /menuitem"\]:focus-visible\{outline:2px solid var\(--blue\)/.test(css)], [true, true, true, true]);
    const settings = read("router/www/index.html").split('id="v-settings"')[1].split('</section>')[0];
    const sections = [...settings.matchAll(/class="scol" data-section="([^"]+)"/g)].map(m => m[1]);
    check("ui: Settings section links each have a panel", [...settings.matchAll(/href="#([^"]+)"/g)].map(m => m[1]), sections);
    check("ui: Settings covers the six tasks", sections, ["network", "history", "blocking", "access", "system", "appearance"]);
    check("ui: review opens the Network section", app.includes("go('settings', 'network')"), true);
  }
  check("ui: an access point's name and address before they are sent", [M.apCheck(" Upstairs ", null), M.apCheck("", null), M.apCheck("Bob's AP", null), M.apCheck("x".repeat(49), null),
    M.apCheck("Upstairs", "192.168.1.20"), M.apCheck("Upstairs", "192.168.001.20"), M.apCheck("Upstairs", "203.0.113.5"), M.apCheck("Upstairs", "")], ["", "name", "name", "name", "", "addr", "addr", "addr"]);
  check("ui: an access point's state in words", ["ok", "down", "unknown"].map(state => M.apState({ state })), [{ k: "ok", t: "Answering" }, { k: "drop", t: "Not answering" }, { k: "off", t: "Not checked yet" }]);
  // Round C: access points that share their devices (nodes[] source ubus, devices[].link.node, radios[].node)
  const app = read("router/www/app.js");
  // a named access point that is also a confirmed lookout is one node with the lookout's id; its devices, radios and
  // moves name its ap_id: the pages match them by PM.nodeKey, never by n.id
  check("ui: an access point's devices, radios and moves are matched by its key (ap_id), not by the node's id",
    [/\b[dr]\.node === n\.id\b|\bn\.id === d\.node\b|\.map\(n => n\.id\)\]/.test(app), (app.match(/PM\.nodeKey\b/g) || []).length >= 8,
     M.nodeKey({ id: "b0b0000000000000", ap_id: "5ea1ab07" }), M.nodeKey({ id: "5ea1ab00" })], [false, true, "5ea1ab07", "5ea1ab00"]);
  // a constant named in a template must exist: an undeclared one throws only when that branch
  // renders (the capture button stayed on "Capturing… 1 s" when the Download link drew ${API})
  {
    const www = ["app.js", "kit.js", "model.js", "call.js", "map.js", "insights.js", "icons.js", "sync.js", "remote.js", "setup.js"].map(f => read("router/www/" + f)).join("\n")
      .replace(/\/\*[\s\S]*?\*\//g, "").replace(/(^|[^:"'`\\])\/\/.*$/gm, "$1");   // declarations only, not comments
    const used = new Set([...app.matchAll(/\$\{([A-Z][A-Z0-9_]+)\b/g)].map(m => m[1]));
    const lost = [...used].filter(k => !new RegExp(`(const|let|var|function)\\s+${k}\\b|(?<!\\$)[{,]\\s*${k}\\s*[,}=]`).test(www));
    check("ui: every constant app.js puts in a template is declared", lost, []);
    // ... and every op a page asks api/x for is one api.lua answers (a missing one is 400 "op" on a
    // router, while the mock may still answer it)
    const api = read("router/api.lua"), ops = new Set([...api.slice(api.indexOf("local OPS = {")).matchAll(/(?:^|[\s,{])([a-z_0-9]+) = \{ (?:method|run)/gm)].map(m => m[1]));
    const asked = new Set([...www.matchAll(/call\('x', '([a-z_0-9]+)'/g)].map(m => m[1]));
    check("ui: every api/x op the pages call is in api.lua's OPS", [...asked].filter(o => !ops.has(o)), []);
  }
  {
    const ap = { id: "5ea1ab00", ap_id: "5ea1ab00", kind: "ap", name: "Upstairs", mac: "02:5a:11:3c:00:21", ip4: "192.168.1.230", source: "ubus" };
    const X = M.load({ schema: 2, ts: 10000, radios: [{ id: "radio0", band: "5", channel: 36, bss: [] }, { id: "5ea1ab00:phy1", node: "5ea1ab00", band: "5", channel: 44, busy_pct: 23, bss: [] }, { id: "x:phy0", node: "nope", band: "2.4", busy_pct: 140, bss: [] }],
      nodes: [{ id: "self", kind: "router", name: "Router", source: "self", state: "ok", self: true }, { ...ap, state: "auth", stations: 9, radios: 2, last_poll: 9990, firmware: "OpenWrt 24.10.4" },
        { id: "5ea1ab01", ap_id: "5ea1ab01", kind: "ap", name: "Garage", source: "manual", state: "auth" }],
      devices: [{ mac: "aa:bb:cc:00:00:01", link: { type: "wifi", band: "5", node: "5ea1ab00", radio: "5ea1ab00:phy1", signal_dbm: -60, age_s: 4 }, roams: [[9000, "self", "5ea1ab00", "5", -64], "junk"] },
        { mac: "aa:bb:cc:00:00:02", link: { type: "wifi", band: "2.4", node: "5ea1ab00", held: true } }, { mac: "aa:bb:cc:00:00:03", link: { type: "wifi", band: "5", node: "../x" } }] });
    check("model: this box's radios apart from the access points' (node, busy_pct)", [X.radios.map(r => r.id), X.apRadios.map(r => [r.id, r.node, r.busy_pct])], [["radio0"], [["5ea1ab00:phy1", "5ea1ab00", 23]]]);
    check("model: a shared device list's states only for source ubus", X.nodes.map(n => n.state), ["ok", "auth", "unknown"]);
    check("model: what an access point that shares its devices reports", [X.nodes[1].stations, X.nodes[1].radios, X.nodes[1].last_poll, X.nodes[1].firmware], [9, 2, 9990, "OpenWrt 24.10.4"]);
    check("model: the access point a Wi-Fi device is on", X.devices.map(d => [d.node, d.held, d.age_s, d.roams.length]), [["5ea1ab00", false, 4, 1], ["5ea1ab00", true, null, 0], [null, false, null, 0]]);
    check("ui: a shared device list in one sentence", [M.apFeed({ ...ap, state: "ok", stations: 14, radios: 2 }).t, M.apFeed({ ...ap, state: "ok", stations: 1, radios: 1 }).t, M.apFeed({ ...ap, source: "manual", state: "ok" }),
      ["auth", "unsupported", "https_only", "moved", "invalid", "down"].map(state => M.apFeed({ ...ap, state }).k), M.apFeed({ ...ap, state: "stale", ts: 1000, last_poll: 990, last_ok: 640 }).t],
      ["Connected · 14 devices · 2 radios", "Connected · 1 device · 1 radio", null, ["slow", "slow", "slow", "slow", "slow", "drop"], "Its device list is 6 min old. lookout keeps asking."]);
    // the live join/leave feed (aplive.lua): nodes[].live, a sentence only when the owner must act, offline left_at
    const LV = M.load({ schema: 2, ts: 10000, nodes: [{ ...ap, state: "ok", stations: 3, radios: 2, live: "needs_permission" }, { ...ap, id: "5ea1ab01", ap_id: "5ea1ab01", state: "ok", live: "on" },
      { ...ap, id: "5ea1ab02", ap_id: "5ea1ab02", source: "manual", state: "ok", live: "on" }, { ...ap, id: "5ea1ab03", ap_id: "5ea1ab03", state: "ok", live: "weird" }],
      offline: [{ mac: "aa:bb:cc:00:00:05", last_seen: 9990, left_at: 9970, left_why: "out_of_range" }, { mac: "aa:bb:cc:00:00:06", last_seen: 9990, left_why: "left" }] });
    check("model: the live feed's state only for a shared device list", LV.nodes.map(n => n.live), ["needs_permission", "on", null, null]);
    check("ui: an access point set up before the live feed asks to connect again, and stays OK", [M.apFeed(LV.nodes[0]), M.apFeed(LV.nodes[1]).t, M.apFeed(LV.nodes[1]).live],
      [{ k: "ok", t: "Connected · 3 devices · 2 radios. Connect again to see joins and leaves as they happen.", live: "Connect again to see joins and leaves as they happen." }, "Connected", null]);
    check("model: when and why an offline device left Wi-Fi", LV.offline.map(d => [d.left_at, d.left_why]), [[9970, "out_of_range"], [null, null]]);
    // the private link (aplink.lua): nodes[].transport, this router's ssh, the nudge for a box still on plain HTTP
    const TR = M.load({ schema: 2, ts: 10000, nodes: [{ id: "self", kind: "router", name: "R", source: "self", self: true, state: "ok", ssh: true },
      { ...ap, state: "ok", stations: 3, radios: 2, transport: "http" }, { ...ap, id: "5ea1ab01", ap_id: "5ea1ab01", state: "ok", transport: "ssh", ports: [{ name: "lan2", up: true, n: 1, macs: ["aa:bb:cc:00:00:01"] }] },
      { ...ap, id: "5ea1ab02", ap_id: "5ea1ab02", source: "manual", via: "ping", state: "ok", transport: "ssh" }, { ...ap, id: "5ea1ab03", ap_id: "5ea1ab03", state: "wrong_key", transport: "rot13" }] });
    check("model: how a box's list travels; a stock box over SSH has wired ports", [TR.nodes.map(n => n.transport), TR.nodes[0].ssh, TR.nodes[2].ports.length, TR.nodes[4].state], [[null, "http", "ssh", null, null], true, 1, "wrong_key"]);
    check("ui: a box on plain HTTP asks to connect again (only when this router can make it private)", [M.apFeed(TR.nodes[1]).t, M.apFeed(TR.nodes[2]).live, M.apFeed({ ...TR.nodes[1], can_ssh: false }).live],
      ["Connected · 3 devices · 2 radios. Other devices on your network can read what it sends. Connect again to make the link private.", null, null]);
    check("ui: another key at its address is a problem with a fix", [M.apNeed(TR.nodes[4], { name: "Loft" }).act, M.apState(TR.nodes[4]).t, /reset or replaced/.test(M.apFeed(TR.nodes[4]).t)], [["Connect again", "again"], "Answered with another key", true]);
    check("ui: a failing device list names the fix", [/setup command/.test(M.apFeed({ ...ap, state: "auth" }).t), /HTTPS/.test(M.apFeed({ ...ap, state: "https_only" }).t), /admin page/.test(M.apFeed({ ...ap, state: "unsupported" }).t)], [true, true, true]);
    // Round D: roaming (devices[].roams with the signal before, roam_sig, roaming)
    const RY = M.load({ schema: 2, ts: 10000, radios: [], nodes: [{ id: "self", kind: "router", name: "Router", source: "self", state: "ok", self: true }, { ...ap, state: "ok" }],
      roaming: { since: 3600, moves: 7, nodes: [{ id: "self", moves_in: 3, moves_out: 4 }, { id: "../x", moves_in: 1 }, { id: "5ea1ab00", moves_in: 4, moves_out: -2 }],
        top: [{ mac: "AA:BB:CC:00:00:01", moves: 7, between: ["self", "5ea1ab00", "x"], similar: true }, { mac: "junk", moves: 3 }, { mac: "aa:bb:cc:00:00:02", moves: 0 }] },
      devices: [{ mac: "aa:bb:cc:00:00:01", link: { type: "wifi", band: "5", node: "5ea1ab00" },
        roams: Array.from({ length: 60 }, (_, i) => [5000 + i * 30, i % 2 ? "5ea1ab00" : "self", i % 2 ? "self" : "5ea1ab00", "5", -60, -66]).concat([[9999, "self", "self"], [9999, "self", "../x"]]),
        roams_today: 61, roam_sig: { step: 300, t: 9600, len: 6, nodes: [{ id: "self", v: [-60, 0, "x", -61, 2] }, { id: "5ea1ab00", v: [3, -70, -71] }, { id: "../x", v: [-1] }, { id: "5ea1ab01", v: [6] }] } },
        { mac: "aa:bb:cc:00:00:02", link: { type: "wifi", band: "5" }, roam_sig: { step: 0, t: 1, nodes: [] }, roams_today: -1 }],
      offline: [{ mac: "aa:bb:cc:00:00:03", last_seen: 9000, roams: [[8000, "self", "5ea1ab00"]], roams_today: 1, roam_sig: { step: 300, t: 8700, len: 1, nodes: [{ id: "self", v: [-66] }] } }] });
    const yd = RY.devices[0];
    check("model: a device's moves (24 h, at most 50, the signal before), only real ones", [yd.roams.length, yd.roams[0], yd.roams.every(r => r[1] !== r[2])], [50, [5300, "self", "5ea1ab00", "5", -60, -66], true]);
    check("model: a device's signal on each node, run-length lists decoded, as long as the series, a bad reading or a node with none dropped", [yd.roam_sig.nodes.map(n => [n.id, n.v]), RY.devices[1].roam_sig],
      [[["self", [-60, 0, 0, -61, 0, 0]], ["5ea1ab00", [0, 0, 0, 0, -70, -71]]], null]);
    check("model: today's moves are the router's count; any device with moves has them, offline too", [yd.roams_today, RY.devices[1].roams_today, RY.offline[0].roams.length, RY.offline[0].roams_today, RY.offline[0].roam_sig.nodes[0].v],
      [61, null, 1, 1, [-66]]);
    check("model: a run still going 10 min after it began is cut there, as the router logs it", M.roamRuns(Array.from({ length: 25 }, (_, i) => [1000 + i * 30, i % 2 ? "b" : "a", i % 2 ? "a" : "b"])).map(r => [r.n, !!r.cut]), [[20, true], [5, false]]);
    check("model: today's moves for the Wi-Fi page", [RY.roaming.moves, RY.roaming.nodes, RY.roaming.top], [7, [{ id: "self", moves_in: 3, moves_out: 4 }, { id: "5ea1ab00", moves_in: 4, moves_out: 0 }],
      [{ mac: "aa:bb:cc:00:00:01", moves: 7, between: ["self", "5ea1ab00"], similar: true }]]);
    check("model: no roaming without an access point that shares its devices", [M.load({ schema: 2, ts: 1, devices: [] }).roaming, M.load({ schema: 2, ts: 1, roaming: [] }).roaming], [null, null]);
    check("model: moves under a minute apart are one run, as the router logs them", M.roamRuns([[100, "a", "b", "5", -61, -70], [130, "b", "a", "5", -64], [175, "a", "b", "2.4", -58], [400, "b", "c", null, null, -60]]),
      [{ ts: 100, end: 175, from: "a", to: "b", n: 3, nodes: ["a", "b"], band: "2.4", sig: -58, sig0: -70 }, { ts: 400, end: 400, from: "b", to: "c", n: 1, nodes: ["b", "c"], band: null, sig: null, sig0: -60 }]);
    check("ui: the device page and the Wi-Fi page show moves", [/function roamCard/.test(app), /function drawRadioRoam/.test(app), /id="rRoam"/.test(read("router/www/index.html")), /drawRadioRoam\(\)/.test(app)], [true, true, true, true]);
    const apsj = read("router/www/aps.js");
    check("ui: Settings, Devices and the Wi-Fi page lead to the access point's devices", [/data-apgo/.test(app), /data-apf/.test(app), /function drawRadioAps/.test(app), /'ap_setup'/.test(apsj) && /'ap_check'/.test(apsj) && /'ap_unlink'/.test(apsj)], [true, true, true, true]);
    check("ui: the setup command says what the sign-in can do", /It adds a sign-in for lookout that can only read its devices, radios and system status: it can’t change settings or see Wi‑Fi passwords\./.test(apsj), true);
    // review round: a Check before the command was run, a hiccup on this router's side, the round a Check asked for
    const Y = M.load({ schema: 2, ts: 10000, nodes: [{ ...ap, state: "setup", checked: 9990 }, { ...ap, id: "5ea1ab01", ap_id: "5ea1ab01", state: "stale", why: "helper" },
      { ...ap, id: "5ea1ab02", ap_id: "5ea1ab02", state: "stale", why: "not_asked" }, { ...ap, id: "5ea1ab03", ap_id: "5ea1ab03", source: "manual", state: "setup", why: "helper" }] }).nodes;
    check("model: setup, helper and not_asked only for a shared device list", Y.map(n => [n.state, n.why, n.checked]), [["setup", null, 9990], ["stale", "helper", null], ["stale", "not_asked", null], ["unknown", null, null]]);
    check("ui: a Check before the setup command ran is not a lost sign-in", [M.apFeed(Y[0]).k, /Run the setup command on it, then check again/.test(M.apFeed(Y[0]).t), /firmware upgrade/.test(M.apFeed(Y[0]).t), M.apState(Y[0]).k], ["off", true, false, "off"]);
    check("ui: a hiccup on this router's side does not blame the access point", [M.apFeed(Y[1]).t, /last list is kept/.test(M.apFeed(Y[2]).t), /link unknown/.test(JSON.stringify(Y.map(M.apFeed)))], ["lookout couldn’t ask it this time. Its last list is kept.", true, false]);
    check("ui: Check waits for the round it asked for, not the last poll", [/n\.checked != null && n\.checked >= f\.asked/.test(apsj), /last_poll >= (f\.)?asked/.test(apsj)], [true, false]);
    check("ui: one banner for access points that stopped sharing, its Fix opens the Access points page", [/AP_BANNER = \['ap_down', 'ap_feed'\]/.test(app), /data-apgo="\$\{esc\(apFixId\(h\.id\)\)\}"/.test(app)], [true, true]);
    check("ui: Home's Wi-Fi health, signal and retries count every Wi-Fi device in the home, each tip says which access point; the Radios cards stay this router's",
      [/function drawWifi\(\) \{[^]*?const devs = homeWifi\(\)/.test(app), /function drawRetry\(\) \{[^]*?const devs = homeWifi\(\)/.test(app), /const homeWifi = \(\) => wifiDevs\(\)\.filter\(d => !d\.held\)/.test(app),
       /function drawRetry\(\) \{[^]*?onWhere\(d\)/.test(app), /function drawRadioBands\(\) \{[^]*?devs = ownWifi\(\)/.test(app)], [true, true, true, true, true]);
    check("ui: blocking a device on an access point does not promise to kick it off Wi-Fi or end what it has open",
      [/d\.node \? `It stays on \$\{apName\(d\)\}/.test(app), /What it has open now may carry on for a while\./.test(app), /Nothing reaches the internet until you unblock it\. It stays on its access point\./.test(app)], [true, true, false]);
    // Round E parity audit
    {
      const P = M.load({ schema: 2, ts: 10000, nodes: [{ id: "self", kind: "router", name: "Router", source: "self", state: "ok", self: true },
        { id: "5ea1ab01", ap_id: "5ea1ab01", kind: "ap", name: "Upstairs", mac: "60:32:B1:70:93:89", ip4: "192.168.1.250", source: "manual", via: "ubus", state: "ok", macs: ["60:32:B1:70:93:8A", "nope"] }],
        radios: [{ id: "5ea1ab01:phy1", node: "5ea1ab01", band: "5", channel: 44, bss: [{ ssid: "Home", bssid: "60:32:b1:70:93:c8" }, { ssid: "Guest", bssid: "62:32:b1:70:93:c9" }] }],
        devices: [{ mac: "aa:bb:cc:00:00:01", link: { type: "wired", node: "5ea1ab01", port: "lan2" } }, { mac: "aa:bb:cc:00:00:02", link: { type: "wifi", band: "5", node: "5ea1ab01" } },
          { mac: "aa:bb:cc:00:00:03", link: { type: "unknown", node: "5ea1ab01" } }] });
      check("model: a wired device behind an access point's port carries the access point; an unknown link none; its other MACs are kept",
        [P.devices.map(d => d.node), P.devices[0].port, P.nodes[1].macs], [["5ea1ab01", "5ea1ab01", null], "lan2", ["60:32:b1:70:93:8a"]]);
      const Y = M.yourAps(P);
      check("model: your own access points among nearby networks: a BSSID one reports, its guest network, its MAC give or take the first or last byte; a stranger is not",
        ["60:32:b1:70:93:c8", "62:32:B1:70:93:C9", "60:32:b1:70:93:00", "62:32:b1:70:93:11", "60:32:b1:70:94:89", "02:5e:00:01:10:01", "junk"].map(b => M.yourAp(Y, b)),
        ["Upstairs", "Upstairs", "Upstairs", "Upstairs", null, null, null]);
      const box = { mac: "60:32:b1:70:93:89", ip: "192.168.1.250", link: "wired", apps: [], using: { apps: [] } };
      check("model: a nameless TP-Link box on a cable with no traffic of its own is suggested; what its web page is decides it",
        [M.apLooks(box), M.apLooks(box, "openwrt"), M.apLooks(box, "luci"), M.apLooks(box, "other"), M.apLooks(box, "none"), M.apLooks(box, "unknown")],
        ["A TP-Link box on a cable that uses nothing on the internet itself", "It runs OpenWrt, on a TP-Link box", "It runs OpenWrt, on a TP-Link box", null, null, "A TP-Link box on a cable that uses nothing on the internet itself"]);
      check("model: not by its maker alone: one with a name, on Wi-Fi (a smart plug), on an access point, using an app, another maker, yours",
        [M.apLooks({ ...box, host: "Tapo-Plug" }), M.apLooks({ ...box, link: "wifi" }), M.apLooks({ ...box, link: "unknown", node: "5ea1ab01" }),
         M.apLooks({ ...box, using: { apps: [["YouTube", 1, 0, 0]] } }), M.apLooks({ ...box, apps: [["YouTube", 3]] }), M.apLooks({ ...box, mac: "aa:bb:cc:00:00:01" }), M.apLooks({ ...box, me: true })],
        [null, null, null, null, null, null, null]);
      check("model: Add's Name hint is a room no access point on the list is called yet",
        [M.apHint([]), M.apHint(["upstairs "]), M.apHint(["Upstairs", "Downstairs", "Living room", "Office", "Bedroom", "Kitchen", "Garage", "Garden"])], ["Upstairs", "Downstairs", "Room name"]);
      const chs = read("router/www/channels.js"), wf = read("router/www/wifi.js"), apsJ = read("router/www/aps.js");
      check("ui: Channels counts and warns about the devices on this router's own radio only, and keeps your access points apart from the neighbours",
        [/const devCount = b => \{[^\n]*d\.link === 'wifi' && !d\.node && d\.band === b/.test(chs), /d\.me && d\.link === 'wifi' && !d\.node && d\.band === b/.test(chs),
         /hit = N\.filter/.test(chs) && /N = nbs\(R\)/.test(chs), /Your access points \(\$\{Y\.length\}\)/.test(chs), /uses'\} \$\{c\.cs\.length > 1 \? 'these channels' : 'this channel'\} too/.test(chs)], [true, true, true, true, true]);
      check("ui: the device page names its access point twice at most (the line under the name, the path), a wired one behind it as on it, cable port lan2",
        [/<span>Access point<b>/.test(app), /wired && d\.node \? hop\(svgI\('ap'\), esc\(apName\(d\)\), d\.port \? `Cable, port \$\{esc\(d\.port\)\}`/.test(app), /`Wired\$\{d\.node \? `, on \$\{apName\(d\)\}` : ''\}/.test(app)], [false, true, true]);
      check("ui: the Wi-Fi page measures from the access point a device is on and saves which one", [/W\.meas\.node = s\.node \|\| null/.test(wf), /\.\.\.\(m\.node \? \{ node: m\.node \} : \{\}\)/.test(wf), /measured by \$\{esc\(apNm\(sta\.node\)\)\}/.test(wf)], [true, true, true]);
      check("ui: an access point's Activity lists joins, leaves and drop-outs whose Logs line names it; its radios list their networks; Add's name hint avoids names in use",
        [/e\.kind === 'leave' && \(n\.self \?/.test(apsJ), /dropped off for \$\{dr\[1\]\}, then came back/.test(apsJ), /e\.kind === 'join' && !n\.self && here\.test\(e\.text\)/.test(apsJ),
         /<p class="nets">/.test(apsJ), /placeholder="\$\{esc\(PM\.apHint\(named\(\)\.map\(n => n\.name\)\)\)\}"/.test(apsJ), /placeholder="Upstairs"/.test(apsJ)], [true, true, true, true, true, false]);
      check("ui: a text selection left in the page holds it still for 15 s at most, and not past the tab coming back",
        [/Date\.now\(\) - selAt < SEL_HOLD\)[\s\S]{0,40}if \(!held\) render\(\)/.test(app), /addEventListener\('visibilitychange', \(\) => \{ selAt = 0;/.test(app), /addEventListener\('selectionchange', \(\) => \{ selAt = Date\.now\(\); \}\)/.test(app)], [true, true, true]);
      check("ui: a box only its maker suggests is asked what its web page is, once, one at a time", [/if \(PM\.apOui\(x\) && x\.ip && !WEB\.has\(x\.mac\)\) runsOf\(x\)/.test(apsJ), /PM\.apLooks\(x, WEB\.get\(x\.mac\)\)/.test(apsJ)], [true, true]);
    }
    check("ui: the Wi-Fi page's access point card shows radios, the table the devices", [/class="apd"/.test(app), /<div class="grp">/.test(app)], [false, true]);
    check("ui: Topology draws every access point in one group, devices under each", [/groups\.splice\(/.test(app), /const apTree = /.test(app)], [false, true]);
    // Round E review: lookout on the access point (via lookout)
    // a named access point that is also a confirmed other lookout: one node (the lookout's id and source), its devices name the ap_id
    const F = M.load({ schema: 2, ts: 10000, nodes: [{ id: "self", kind: "router", name: "Router", source: "self", state: "ok", self: true },
      { id: "b0b0000000000000", ap_id: "5ea1ab07", kind: "ap", name: "Den", ip4: "192.168.1.7", source: "lookout", via: "lookout", state: "auth", stations: 3,
        ports: [{ name: "lan1", up: true, speed_mbps: 1000, uplink: true, n: 0, macs: [] }, { name: "<b>", up: true, n: 1, macs: [] }] },
      { ...ap, via: "ubus", state: "newer" }, { ...ap, id: "5ea1ab02", ap_id: "5ea1ab02", source: "feed", via: "lookout", state: "newer" }],
      devices: [{ mac: "aa:bb:cc:00:00:09", link: { type: "wifi", band: "5", node: "5ea1ab07" } }] });
    const den = F.nodes[1];
    check("model: a folded access point shares its devices (via lookout) and is found by its ap_id", [M.apShares(den), F.nodeById["5ea1ab07"] === den, F.nodeById["b0b0000000000000"] === den, M.nodeKey(den), den.state, den.ports.map(p => p.name)],
      [true, true, true, "5ea1ab07", "auth", ["lan1"]]);
    const apsSrc = read("router/www/aps.js");
    check("ui: a folded access point is found on the page by its ap_id; an access point's own Settings says where its devices also show",
      [/\.map\(n => n\.id === n\.ap_id \? n : \{ \.\.\.n, id: n\.ap_id \}\)/.test(apsSrc), /n\.via === 'lookout' \|\| n\.source === 'feed' \? 'lookout'/.test(apsSrc), /esc\(PM\.feedingLine\(f\)\)/.test(app)], [true, true, true]);
    check("model: newer only from lookout's device list", F.nodes.slice(2).map(n => n.state), ["unknown", "newer"]);
    check("ui: lookout's own words for a refused pairing code, and the two version states", [/pairing code/.test(M.apFeed(den).t), /Connect again/.test(M.apFeed(den).t),
      /Update lookout on this router/.test(M.apFeed(F.nodes[3]).t), M.apState(F.nodes[3]).t, /read its device list instead/i.test(M.apFeed({ ...den, state: "old" }).t), M.apState({ state: "old" }).t],
      [true, true, true, "Update lookout on this router", true, "Update lookout on it"]);
    // whether lookout fits on it: the same numbers and words as aps.can_host (tests/unit/aps_test.lua)
    const archer = { flash_total_kb: 384, flash_avail_kb: 144, mem_avail_bytes: 34 * 1048576, os_version: "25.12.6", target: "ath79/generic", rootfs_type: "squashfs" };
    const nand = { flash_total_kb: 113664, flash_avail_kb: 104448, mem_avail_bytes: 180 * 1048576, os_version: "24.10.4", target: "mediatek/filogic", rootfs_type: "ubifs" };
    check("model: apCanHost: the Archer has no room, a 128 MB NAND box fits", [M.apCanHost(archer), M.apCanHost(nand)],
      [{ ok: false, code: "storage", why: "Not enough room for lookout: it needs about 2 MB of free storage and this one has 144 KB." }, { ok: true, why: "Has room for lookout (102 MB free)." }]);
    check("model: apCanHost: low free memory warns, never refuses (as aps.can_host)", [M.apCanHost({ ...nand, mem_avail_bytes: 9 * 1048576 }).ok, M.apCanHost({ ...nand, mem_avail_bytes: 9 * 1048576 }).code, M.apCanHost({ mem_avail_bytes: 9 * 1048576 })],
      [true, "memory", { ok: null, code: "memory", warn: "Its free memory was low when last read (9 MB; lookout needs about 16 MB), so it may run slowly there.", why: "Its free storage is not known yet. The command checks it before it installs anything. Its free memory was low when last read (9 MB; lookout needs about 16 MB), so it may run slowly there." }]);
    check("model: apCanHost: memory, an older OpenWrt, nothing known", [M.apCanHost({ ...nand, mem_avail_bytes: 9 * 1048576 }).why, M.apCanHost({ ...nand, os_version: "23.05.5" }).why, M.apCanHost({}).ok, M.apCanHost(null).ok, M.apCanHost({ flash_avail_kb: 12288 }).why],
      ["Has room for lookout (102 MB free). Its free memory was low when last read (9 MB; lookout needs about 16 MB), so it may run slowly there.", "lookout installs itself on OpenWrt 24.10 or newer; this one runs 23.05.5.", null, null, "Has room for lookout (12 MB free)."]);
    const sp = M.load({ schema: 2, ts: 1, nodes: [{ ...ap, ...archer }, { ...ap, id: "5ea1ab09", ap_id: "5ea1ab09", target: "../x", rootfs_type: "a b", os_version: "<b>", flash_avail_kb: -1 }] }).nodes;
    check("model: an access point's specs, checked", [[sp[0].flash_total_kb, sp[0].flash_avail_kb, sp[0].target, sp[0].rootfs_type, sp[0].os_version], [sp[1].target, sp[1].rootfs_type, sp[1].os_version, sp[1].flash_avail_kb]],
      [[384, 144, "ath79/generic", "squashfs", "25.12.6"], [null, null, null, null]]);
    check("ui: Add offers installing from the specs: the reason when it cannot fit, a warning only for low memory", [/h\.ok === false \? h\.why/.test(apsSrc), /h\.warn \? ' ' \+ h\.warn/.test(apsSrc), /e\.code === 'cannot_host' && h\.ok === false/.test(apsSrc)], [true, true, true]);
    check("ui: Connect again on a paired one makes a new pairing code; an update is the same command", [/renewOf\(f\) \? \{ id: f\.ap, renew: true \}/.test(apsSrc), /update: true/.test(apsSrc), /!f\.setup && !f\.upd/.test(apsSrc)], [true, false, true]);
    check("ui: the Connection card says how joins and leaves are seen, and asks for Connect again when the sign-in lacks the feed", [/Joins and leaves/.test(apsSrc), /fd && fd\.live \? /.test(apsSrc), M.apFeed({ ...ap, state: "ok", live: "needs_permission" }).live], [true, true, "Connect again to see joins and leaves as they happen."]);
    check("ui: the feeder page links to the main router's dashboard at its port", [M.feederLine("192.168.1.1", 8099).href, M.feederLine("192.168.1.1").href, M.feederLine("192.168.1.1", 80).href, M.feederLine("8.8.8.8", 8080).href, M.feederLine(null).href,
      /feederPage\(f\.body && f\.body\.main, f\.body && f\.body\.port\)/.test(app)], ["http://192.168.1.1:8099/", "http://192.168.1.1:8080/", "http://192.168.1.1/", undefined, undefined, true]);
    check("model: an access point with its own dashboard says where its devices also show", [M.feedingLine(M.load({ schema: 2, ts: 1, feeding: { paired: true, router: "192.168.1.1" } }).feeding), M.feedingLine(null)],
      ["This access point's devices also show on your main router (192.168.1.1).", null]);
  }
  check("model: a lookout whose name looks empty is left out", [pe({ name: "\u00a0" }).length, pe({ name: "\u3164" }).length, pe({ name: "a\u0301\u0301\u0301" }).length, pe({ name: "---" }).length], [0, 0, 0, 0]);
  const ord = M.load({ schema: 2, ts: 5000, lookouts: [
    { ...peer, id: "a000000000000001", name: "ap-10", url: "http://10.0.0.10:8080/", last_seen: 4990 }, { ...peer, id: "a000000000000002", name: "ap-9", url: "http://10.0.0.9:8080/", last_seen: 4990 },
    { ...peer, id: "a000000000000003", name: "Attic", url: "http://10.0.0.3:8080/", last_seen: 100 }, { ...peer, id: "a000000000000004", name: "zulu", url: "http://10.0.0.1:8080/", last_seen: 100, found: "gateway", mode: "router" }] }).lookouts;
  check("model: main router first, not answering last, names in number order", ord.map(p => p.name), ["zulu", "ap-9", "ap-10", "Attic"]);
  // S10: links only on a page opened by a home network address
  check("model: peerHome", ["192.168.1.1", "10.0.0.2", "172.16.4.1", "lookout.lan", "203.0.113.5", "127.0.0.1", "010.0.0.2", "192.168.1.256", "", "[::1]"].map(M.peerHome),
    [true, true, true, false, false, false, false, false, false, false]);
  check("model: peerHome rejects non-string hosts", [null, ["10.0.0.1"], {}].map(M.peerHome), [false, false, false]);
  // what the page writes for them: the name as text, the link as it was checked
  const pg = M.load({ schema: 2, ts: 1040, lookouts: [{ ...peer, name: "Tom & Jerry's AP" }] }).lookouts[0];
  check("kit: a lookout's name is escaped where the page prints it", page(["kit.js"]).LOOKOUT_KIT.esc(pg.name), "Tom &amp; Jerry&#39;s AP");
}
{ // Settings: exercise the independent connection without booting the rest of the dashboard.
  const app = read('router/www/app.js'), calls = [], elements = {};
  const $ = id => elements[id] ||= { hidden: true, value: '', querySelectorAll: () => [], reset() {}, setAttribute() {}, focus() {} };
  let answer, confirm = false;
  const ctx = { $, TextEncoder, S: { view: 'dash' }, D: { ap: false }, sessionExpired: false,
    location: { protocol: 'http:' }, window: { addEventListener() {} }, ask: async () => confirm,
    put: (id, html) => { $(id).html = html; }, esc: v => String(v).replaceAll('<', '&lt;'), plural: (n, w) => `${n} ${w}s`,
    call: async (...args) => { calls.push(args); return answer(); }, drawAdSettings: () => ctx.drawAgLink(null) };
  vm.runInNewContext(app.slice(app.indexOf('const AG = '), app.indexOf('const AG_WHY =')) + '\nthis.install = agCanInstall;', ctx);
  const origins = json('tests/fixtures/adguard-origins.json');
  for (const [group, urls] of Object.entries(origins)) for (const url of urls)
    check('connection: address validation ' + url, ctx.agAddress(url), group === 'valid');
  const tick = () => new Promise(resolve => setImmediate(resolve));
  ctx.drawAdSettings(); ctx.S.view = 'settings'; ctx.S.section = 'history'; ctx.drawAdSettings();
  check('connection: opening other Settings sections does not check the server', calls, []);
  ctx.S.section = 'blocking'; ctx.D.ap = true; ctx.drawAdSettings(); ctx.D.ap = false;
  ctx.drawAgLink({ managed: true, engine: 'adguard' });
  check('connection: no request off Settings, on an AP or for a managed install', calls, []);
  answer = () => { throw { code: 'adguard_busy', detail: 'secret' }; };
  ctx.drawAdSettings(); ctx.drawAdSettings(); await tick(); ctx.drawAdSettings();
  check('connection: failed status is not polled and blocks installation', [calls, ctx.install(), $('agError').textContent.includes('secret')],
    [[['x', 'adguard_connection', { action: 'status' }]], false, false]);
  check('connection: unknown status allows manual verification, not removal', [$('agEdit').hidden, $('agForget').hidden], [false, true]);
  $('agPassword').value = 'autofilled'; $('agUser').value = 'old account';
  $('agEdit').onclick();
  check('connection: reopening clears stale sign-in fields', [$('agUser').value, $('agPassword').value], ['', '']);
  check('connection: manual entry starts blank and warns about replacement',
    [$('agForm').hidden, $('agUrl').value, $('agSummary').html.includes('replace'), ctx.install()], [false, '', true, false]);
  answer = () => { throw { code: 'adguard_auth' }; };
  $('agUrl').value = 'http://localhost:3000';
  $('agForm').onsubmit({ preventDefault() {} }); await tick();
  ok('connection: failed manual verification leaves the form available', !$('agForm').hidden && $('agError').textContent);
  $('agCancel').onclick();
  check('connection: cancelling manual entry keeps Connect available', [$('agEdit').hidden, ctx.install(), $('agError').textContent], [false, false, '']);
  answer = () => ({ ok: true, state: 'detected' });
  $('agRefresh').onclick(); await tick(); $('agEdit').onclick();
  check('connection: unknown web binding prompts for manual entry without suggesting a port',
    [$('agSummary').html.includes('enter it manually'), $('agUrl').value, ctx.install()], [true, '', false]);
  $('agCancel').onclick();
  for (const state of ['absent', 'detected', 'unavailable', 'connected']) {
    answer = () => ({ ok: true, state, url: 'http://localhost:3000', version: '<unsafe>', protection: false, rules: 0 });
    $('agRefresh').onclick(); check('connection: checking hides installation', ctx.install(), false); await tick();
    check(`connection: ${state} with no blocker probe`, [$('agLink').hidden, ctx.install(), $('agForget').hidden], [false, state === 'absent', ['absent','detected'].includes(state)]);
    if (state === 'connected') ok('connection: false and zero rendered, escaped version, redacted address', /sen.*&lt;unsafe>.*Protection off.*0 rules/.test($('agSummary').html));
  }
  check('connection: byte limits, colon, control and paired credentials', [['',''], ['a',''], ['a:b','c'], ['a','b\t'], ['é'.repeat(65),'x'], ['a','é'.repeat(257)]].map(a => !!ctx.agCredentials(...a)), [false,true,true,true,true,true]);
  ok('connection: HTTPS requires credentials', !!ctx.agCredentials('', '', 'https://dns.lan'));
  $('agEdit').onclick(); $('agUser').value = 'user'; $('agPassword').value = 'secret';
  answer = () => { throw { code: 'adguard_auth', detail: 'secret' }; };
  $('agForm').onsubmit({ preventDefault() {} }); await tick();
  check('connection: failed reconnect clears password, retains saved link and warns on HTTP',
    [calls.at(-1)[2].action, $('agPassword').value, $('agForget').hidden, $('agHttp').hidden, $('agError').textContent.includes('secret')], ['connect','',false,false,false]);
  ok('connection: rejected replacement identifies the saved endpoint without stale totals',
    $('agSummary').html.includes('Previous connection still saved') && $('agSummary').html.includes('localhost:3000') && !$('agSummary').html.includes('rules'));
  $('agCancel').onclick(); await $('agForget').onclick();
  check('connection: cancelled disconnect does not send', calls.at(-1)[2].action, 'connect');
  $('agEdit').onclick(); $('agUser').value = 'changed'; $('agPassword').value = 'secret';
  answer = () => { throw { kind: 'network' }; };
  $('agForm').onsubmit({ preventDefault() {} }); await tick();
  check('connection: lost reply checks once and keeps the form without resending credentials',
    [calls.slice(-2).map(c => c[2].action), $('agUser').value, $('agPassword').value, $('agForm').hidden, ctx.install()],
    [['connect','status'], 'changed', '', false, false]);
  $('agCancel').onclick();
  check('connection: uncertain state keeps Disconnect and hides unconfirmed totals',
    [$('agForget').hidden, $('agSummary').html.includes('interrupted'), $('agSummary').html.includes('rules')], [false, true, false]);
  answer = () => ({ ok: true, state: 'unavailable', reason: 'adguard_auth' });
  $('agRefresh').onclick(); await tick();
  check('connection: rejected credentials need a new sign-in', [$('agRefresh').hidden, $('agEdit').textContent], [true, 'Reconnect']);
  confirm = true; answer = () => ({ ok: true, state: 'absent' }); await $('agForget').onclick(); await tick();
  check('connection: confirmed disconnect sends no credentials', calls.at(-1)[2], { action: 'disconnect' });
  ctx.drawAgLink({ engine: 'adguard' });
  check('connection: working read-only probe needs no second login', $('agLink').hidden, true);
  for (const retry of [false, true]) {
    answer = () => ({ ok: true, state: 'interrupted', retry });
    $('agRefresh').onclick(); await tick();
    check('connection: only resume a verified unfinished installation', [ctx.install(), $('agEdit').hidden], [retry, retry]);
  }
  $('agRefresh').onclick(); ctx.resetAgLink(); await tick();
  check('connection: stale reply cannot restore state after sign-out', [ctx.install(), $('agLink').hidden], [false,true]);
}

{ // the one insights loader: one cache for Insights and the map
  const ins = json("tests/golden/airtel/loop/run/ins.json"), log = [];
  const P = page(["call.js", "model.js"], { fetch: async url => { log.push(url); return url.includes("op=ins") ? { status: 200, ok: true, json: async () => ins } : { status: 404, ok: false, json: async () => ({ error: "not found" }) }; } });
  const I = P.LOOKOUT_MODEL.ins;
  await I.load({ maxAge: 60000 });
  check("ins: Insights loads op=ins", [log, I.err, Object.keys(I.data)], [["api/x?op=ins"], "", Object.keys(ins)]);
  await I.load({ maxAge: 60000 });
  check("ins: a fresh reply is reused", log.length, 1);
  await I.load({ map: true });
  check("ins: the map always asks, with map=1", log.at(-1), "api/x?op=ins&map=1");
  await I.load({ maxAge: 60000 });
  check("ins: Insights reuses the map's reply", log.length, 2);
  check("ins: no cloud copy here", await I.hello(), false);
  const X = { days: { "2026-12-05": { a: 1 } }, out: [[10, 20, "drop"]] }, H = { days: { "2026-12-05": { a: 0 }, "2026-01-01": { b: 1 } }, out: [[10, 20, "drop"], [5, 6, "power"]] };
  check("ins: router days win, outages joined", I.merge(X, H), { days: { "2026-12-05": { a: 1 }, "2026-01-01": { b: 1 } }, out: [[5, 6, "power"], [10, 20, "drop"]] });
  const P2 = page(["call.js", "model.js"], { fetch: async () => ({ status: 404, ok: false, json: async () => ({ error: "no insights yet" }) }) });
  await P2.LOOKOUT_MODEL.ins.load({});
  check("ins: before the first rollup", [P2.LOOKOUT_MODEL.ins.err, P2.LOOKOUT_MODEL.ins.data], ["none", null]);
}

{ // Long ranges use local data first. A year on USB never probes either cloud endpoint.
  const log = [], fresh = { local_days: 365, archive: true, days: { today: { rx: 4 } }, out: [] };
  let broken = false;
  const P = page(["call.js", "model.js"], { fetch: async url => {
    log.push(url);
    if (url === "api/x?op=ins") return { status: 200, ok: true, json: async () => fresh };
    if (url.includes("op=ins_archive") && !broken) return { status: 200, ok: true, json: async () =>
      url.endsWith("from=2099-01-01") ? { days: { later: { rx: 2 } }, out: [[1, 2, "drop"]] }
        : { days: { earlier: { rx: 1 } }, next: "2099-01-01" } };
    return { status: 503, ok: false, json: async () => ({ error: "storage_read" }) };
  } });
  const I = P.LOOKOUT_MODEL.ins, view = {};
  await I.refresh(view, {}, () => 30);
  check("ins: no archive or cloud request for 30 days on USB", log, ["api/x?op=ins"]);
  check("ins: both local ranges available", [90, 365].map(n => I.available(n, view.source)), [true, true]);
  await I.refresh(view, { maxAge: 60000 }, () => 365);
  check("ins: paged USB history and outages", I.merge(view.data, view.hist).days,
    { earlier: { rx: 1 }, later: { rx: 2 }, today: { rx: 4 } });
  check("ins: older outages retained", view.hist.out, [[1, 2, "drop"]]);
  await I.days(90);
  check("ins: share the larger local range, no cloud calls", [log.length, log.slice(1).every(u => u.startsWith("api/x?op=ins_archive&from="))], [3, true]);
  const now = new Date(2026, 2, 31, 15), start = new Date(2026, 0, 1).getTime() / 1000;
  const full = { data: { days: { "2026-03-31": { rx: 2 } } }, hist: {
    days: { "2025-12-31": { rx: 10 }, "2026-01-01": { rx: 4 } },
    out: [[start - 120, start, "power"], [start - 30, start + 90, "drop"]]
  }, hn: 365 };
  const quarter = I.range(full, 90, now);
  check("ins: after viewing a year, the 90-day picker and download include only matching days and overlapping outages",
    [Object.keys(quarter.days).sort(), quarter.out, Object.keys(I.range(full, 365, now).days).length],
    [["2026-01-01", "2026-03-31"], [[start - 30, start + 90, "drop"]], 3]);
  check("ins: loading and errors are specific to the range, including a map without recent traffic",
    [I.status(full, 365), I.status({ hn: 90, hist: {} }, 365), I.status({ herr: "Unavailable." }, 90), I.status({ herr: "Unavailable." }, 30)],
    ["", "Loading older days…", "Unavailable. Showing recent days only.", ""]);
  I.clear(); I.clearView(view); broken = true;
  await I.refresh(view, {}, () => 365);
  check("ins: failed USB read keeps recent data and reports the error", [view.data.days.today.rx, view.hist, view.herr.includes("storage")], [4, null, true]);
  broken = false; fresh.local_days = 90;
  await I.refresh(view, {}, () => 90);
  check("ins: 90 days on USB, no remote history", [I.available(90, view.source), I.available(365, view.source), view.hist.days.earlier.rx], [true, false, 1]);
}
{
  const calls = [];
  const P = page(["call.js", "model.js"], { fetch: async url => {
    calls.push(url);
    return { status: 200, ok: true, json: async () => url.endsWith("op=ins") ? { days: {} } :
      url.endsWith("history_hello") ? { n: 120 } : { days: { old: { rx: 5 } } } };
  } });
  const I = P.LOOKOUT_MODEL.ins, view = {};
  await I.refresh(view, {}, () => 365);
  check("ins: shorter local retention preserves database read-back", [calls.map(u => u.split("&")[0]), view.hist.days.old.rx],
    [["api/x?op=ins", "api/x?op=history_hello", "api/x?op=history"], 5]);
}

/* ---------- updates: model.js update() (api/x?op=update and this browser's choices) ---------- */
{
  const M = page(["model.js"]).LOOKOUT_MODEL;
  const base = { v: 1, current: "0.9.7", status: "ok", auto: true, newer: true, latest: "0.9.9", more: 1, checked: 1765000000,
    command: "wget -qO- https://lookout.rohitm.dev/install.sh | sh", link: "https://github.com/TheRohit/lookout/releases/tag/v0.9.9",
    notes: [{ version: "0.9.9", title: "next", sections: [{ items: ["a <script>alert(1)</script>", 7, ""] }, { h: "Empty", items: [] }] },
            { version: "0.9.8", sections: [{ h: "Fixed", p: "Para.", items: ["b"] }] }, { version: "0.9.7", sections: [{ items: ["old"] }] }, { version: "x", sections: [] }] };
  let v = M.update(base, {});
  check("update: newer, the header shows it", [v.newer, v.badge, v.latest, v.current, v.status], [true, true, "0.9.9", "0.9.7", "ok"]);
  check("update: notes newer than this install only, strings only, empty sections dropped",
    v.notes.map(r => [r.version, r.sections.map(s => s.items)]), [["0.9.9", [["a <script>alert(1)</script>"]]], ["0.9.8", [["b"]]]]);
  check("update: the first visit remembers this version silently", [v.seen, v.updated], ["0.9.7", null]);
  check("update: skipped here: no header button, still newer", [M.update(base, { updSkip: "0.9.9" }).badge, M.update(base, { updSkip: "0.9.9" }).newer], [false, true]);
  check("update: a newer version than the one skipped shows again", M.update({ ...base, latest: "0.9.10" }, { updSkip: "0.9.9" }).badge, true);
  check("update: a link elsewhere is not followed", M.update({ ...base, link: "https://evil.test/x" }, {}).link, "https://github.com/TheRohit/lookout/releases");
  check("update: notes missing", M.update({ ...base, notes: [] }, {}).missing, true);
  v = M.update({ v: 1, current: "0.9.9", status: "ok", latest: "0.9.9", newer: false, was: { from: "0.9.7", notes: base.notes } }, { updSeen: "0.9.7" });
  check("update: after an update, what changed since the version last seen here",
    [v.newer, v.badge, v.seen, v.updated && v.updated.from, v.updated && v.updated.notes.map(r => r.version)], [false, false, null, "0.9.7", ["0.9.9", "0.9.8"]]);
  check("update: seen already: no line", M.update({ v: 1, current: "0.9.9", status: "ok" }, { updSeen: "0.9.9" }).updated, null);
  check("update: a downgrade is remembered silently", [M.update({ current: "0.9.6", status: "ok" }, { updSeen: "0.9.9" }).seen], ["0.9.6"]);
  check("update: a development copy", [M.update({ current: "dev", status: "dev", newer: true, latest: "1.0.0" }, {}).status, M.update({ current: "dev", newer: true, latest: "1.0.0" }, {}).badge], ["dev", false]);
  check("update: nothing from the router (an older one)", [M.update(null, {}).status, M.update(null, {}).badge, M.update(null, {}).seen], ["dev", false, null]);
  check("update: a 'newer' that is not newer", M.update({ ...base, latest: "0.9.7" }, {}).newer, false);
  check("update: automatic checks off", M.update({ current: "0.9.8", status: "never", auto: false }, {}).auto, false);
  // "Update now" (op=update install: update_install.lua view())
  check("update: install offered only with a newer version", [M.update({ ...base, install: { can: true } }, {}).install.can, M.update({ ...base, newer: false, install: { can: true } }, {}).install.can], [true, false]);
  check("update: no install block (an older router): not offered", [M.update(base, {}).install.can, M.update(base, {}).install.job], [false, null]);
  const job = { id: "u1", done: true, ok: false, from: "0.9.7", to: "0.9.9", error: "install", reason: "not enough flash", rolled_back: true,
    steps: [{ id: "download", text: "Download lookout 0.9.9", status: "ok" }, { id: "install", text: "Install 0.9.9", status: "weird" }], tail: ["a", 3, "b"] };
  v = M.update({ ...base, install: { can: true, job } }, {});
  check("update: the last job, normalised", [v.install.job.ok, v.install.job.rolledBack, v.install.job.reason, v.install.job.steps[1].status, v.install.job.tail],
    [false, true, "not enough flash", "pending", ["a", "b"]]);
  check("update: a job without versions is dropped", M.update({ ...base, install: { job: { ...job, to: "x" } } }, {}).install.job, null);
}

/* ---------- VPN: model.js vpnParse, vpnState, vpnDev, the caps sentences ---------- */
{
  const M = page(["model.js"]).LOOKOUT_MODEL;
  const K1 = "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=", K2 = "xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=", K3 = "UrQiI9ISdPPzd4ARw1NHOPKKvKRKqRyQwfH8gzfQGHg=";
  // the files providers hand out: comments, CRLF, IPv6 next to IPv4, the split default route, lines that run commands
  const PROV = `[Interface]\r\n# Key for router\r\n# Bouncing = 7\r\nPrivateKey = ${K1}\r\nAddress = 10.2.0.2/32, fd7d:76ee:e68f:a993::2/128\r\nDNS = 10.2.0.1, fd7d:76ee:e68f:a993::1\r\nPostUp = iptables -I OUTPUT ! -o %i -j REJECT\r\nPreDown = iptables -D OUTPUT ! -o %i -j REJECT\r\n\r\n[Peer]\r\n# NL#42\r\nPublicKey = ${K2}\r\nAllowedIPs = 0.0.0.0/0, ::/0\r\nEndpoint = nl.example.net:51820\r\n`;
  let r = M.vpnParse(PROV);
  check("vpn parse: a provider's file (CRLF, comments)", r.fields, { private_key: K1, addresses: ["10.2.0.2/32", "fd7d:76ee:e68f:a993::2/128"], dns4: ["10.2.0.1"], public_key: K2, endpoint_host: "nl.example.net", endpoint_port: 51820, allowed_all: true });
  check("vpn parse: the lines that run commands are left out and named", [r.skipped, r.errors], [["PostUp", "PreDown"], []]);
  check("vpn parse: the sentence about them", M.vpnSkipped(r.skipped), "lookout leaves out 2 lines that run commands (PostUp, PreDown).");
  check("vpn parse: one line of what was read", M.vpnSummary(r.fields), "Server nl.example.net, port 51820 · address 10.2.0.2");
  ok("vpn parse: no private key text survives in the summary", !M.vpnSummary(r.fields).includes(K1.slice(0, 8)));
  // a plain LF file with MTU, a preshared key, keepalive, an address without a prefix and lower-case keys
  r = M.vpnParse(`[interface]\nprivatekey=${K1}\naddress=10.66.0.5\nmtu = 1420\nlistenport = 51820\n[peer]\npublickey=${K2}\npresharedkey = ${K3}\nendpoint = 203.0.113.7:443\nallowedips = 0.0.0.0/1, 128.0.0.0/1\npersistentkeepalive = 25\n`);
  check("vpn parse: MTU, preshared key, keepalive, /32 added, split default route", r.fields,
    { private_key: K1, addresses: ["10.66.0.5/32"], dns4: [], mtu: 1420, public_key: K2, preshared_key: K3, endpoint_host: "203.0.113.7", endpoint_port: 443, allowed_all: true, keepalive: 25 });
  check("vpn parse: other settings it doesn't need", [r.skipped, M.vpnSkipped(r.skipped)], [["ListenPort"], "lookout leaves out ListenPort, which it doesn’t need."]);
  check("vpn parse: an IPv6 server address", M.vpnParse(`[Interface]\nPrivateKey=${K1}\nAddress=10.0.0.2/32\n[Peer]\nPublicKey=${K2}\nAllowedIPs=0.0.0.0/0\nEndpoint=[2001:DB8::1]:51820`).fields.endpoint_host, "2001:db8::1");
  const E2 = (ep, extra = "") => M.vpnParse(`[Interface]\nPrivateKey=${K1}\nAddress=10.0.0.2/32\n${extra}\n[Peer]\nPublicKey=${K2}\nAllowedIPs=0.0.0.0/0\n${ep}`).errors;
  // devices go through a VPN over IPv4: an IPv6-only address is refused in a plain sentence
  check("vpn parse: an IPv6-only address is refused", M.vpnParse(`[Interface]\nPrivateKey=${K1}\nAddress=fd00::2/128\n[Peer]\nPublicKey=${K2}\nAllowedIPs=0.0.0.0/0\nEndpoint=a.example:1`).errors, ["v6only"]);
  // IPv6 literals: eight groups, or fewer around one "::"
  const ADR = a => M.vpnParse(`[Interface]\nPrivateKey=${K1}\nAddress=10.0.0.2/32, ${a}\n[Peer]\nPublicKey=${K2}\nAllowedIPs=0.0.0.0/0\nEndpoint=a.example:1`).errors;
  check("vpn parse: IPv6 that isn't an address is refused", ["1:2/64", "1:2:3:4:5:6:7/64", "1::2::3/64", "1:2:3:4:5:6:7:8:9/64", "1:2:3:4::5:6:7:8/64", ":1::2/64", "12345::1/64", "fc00::1/129"].map(ADR),
    Array(8).fill(["address"]));
  check("vpn parse: IPv6 addresses", ["1:2:3:4:5:6:7:8/64", "::1/128", "fc00::/64", "1::8/64", "1:2:3:4:5:6::8/64", "FC00:BBBB::1/64"].map(ADR), Array(6).fill([]));
  check("vpn parse: an IPv6 server address that isn't one", E2(`Endpoint=[1:2]:51820`), ["endpoint"]);
  // keys of an obfuscated WireGuard variant (and sections wg-quick doesn't have) change how it talks: refused, not left out
  check("vpn parse: a file for another kind of WireGuard app", [E2("Endpoint=a.example:1", "Jc = 4\nJmin = 40\nJmax = 70\nH1 = 1234"), E2("Endpoint=a.example:1\n[Obfuscation]\nMode = x")], [["variant"], ["variant"]]);
  check("vpn parse: its sentence", M.VPN_ERR.variant, "This file is for a different kind of WireGuard app, which this router can't use. Ask your provider for a standard WireGuard configuration.");
  // each error
  const E = t => M.vpnParse(t).errors;
  const peer = `[Peer]\nPublicKey=${K2}\nAllowedIPs=0.0.0.0/0\nEndpoint=vpn.example.net:51820\n`;
  check("vpn parse: not a configuration", [E(""), E("hello"), E("client\ndev tun\nremote vpn.example.net 1194"), E(`[Peer]\nPublicKey=${K2}`)], [["not_wg"], ["not_wg"], ["not_wg"], ["not_wg"]]);
  check("vpn parse: two servers", E(`[Interface]\nPrivateKey=${K1}\nAddress=10.0.0.2/32\n${peer}${peer}`), ["peers"]);
  check("vpn parse: no server", E(`[Interface]\nPrivateKey=${K1}\nAddress=10.0.0.2/32\n`), ["no_peer"]);
  check("vpn parse: private key missing", E(`[Interface]\nAddress=10.0.0.2/32\n${peer}`), ["no_key"]);
  check("vpn parse: private key the wrong length", E(`[Interface]\nPrivateKey=${K1.slice(1)}\nAddress=10.0.0.2/32\n${peer}`), ["bad_key"]);
  check("vpn parse: a key kept on the router (edit, or a new key)", M.vpnParse(`[Interface]\nAddress=10.0.0.2/32\n${peer}`, { keyOptional: true }).errors, []);
  check("vpn parse: a key with a quote", E(`[Interface]\nPrivateKey=${K1.slice(0, 42)}'=\nAddress=10.0.0.2/32\n${peer}`), ["bad_key"]);
  check("vpn parse: part of the internet only", E(`[Interface]\nPrivateKey=${K1}\nAddress=10.0.0.2/32\n[Peer]\nPublicKey=${K2}\nAllowedIPs=10.0.0.0/8, 192.168.0.0/16\nEndpoint=a.example:1`), ["partial"]);
  check("vpn parse: IPv6 only is part of the internet", E(`[Interface]\nPrivateKey=${K1}\nAddress=10.0.0.2/32\n[Peer]\nPublicKey=${K2}\nAllowedIPs=::/0\nEndpoint=a.example:1`), ["partial"]);
  check("vpn parse: half of IPv4 is part of the internet", E(`[Interface]\nPrivateKey=${K1}\nAddress=10.0.0.2/32\n[Peer]\nPublicKey=${K2}\nAllowedIPs=0.0.0.0/1\nEndpoint=a.example:1`), ["partial"]);
  // the two half-internet routes some providers write instead of 0.0.0.0/0 (with or without the IPv6 halves) are the whole internet
  const AIP = a => M.vpnParse(`[Interface]\nPrivateKey=${K1}\nAddress=10.0.0.2/32\n[Peer]\nPublicKey=${K2}\n${a}\nEndpoint=a.example:1`);
  check("vpn parse: the half-internet pair is the whole internet", [AIP("AllowedIPs = 0.0.0.0/1, 128.0.0.0/1").fields.allowed_all, AIP("AllowedIPs = 0.0.0.0/1, 128.0.0.0/1, ::/1, 8000::/1").fields.allowed_all,
    AIP("AllowedIPs = 128.0.0.0/1, ::/1, 0.0.0.0/1, 8000::/1").errors, AIP("AllowedIPs = 0.0.0.0/1\nAllowedIPs = 128.0.0.0/1").errors, AIP("AllowedIPs = 0.0.0.0/1,128.0.0.0/2,192.0.0.0/2").errors, AIP("AllowedIPs = 0.0.0.0/0, ::/0").errors],
    [true, true, [], [], [], []]);
  check("vpn parse: a set with a gap is still part of the internet", [AIP("AllowedIPs = 0.0.0.0/1, 192.0.0.0/2").errors, AIP("AllowedIPs = 0.0.0.0/1, 128.0.0.0/2, ::/1, 8000::/1").errors,
    AIP("AllowedIPs = 128.0.0.0/1, ::/0").errors, AIP("AllowedIPs = 0.0.0.0/1, 128.0.0.0/33").errors, AIP("AllowedIPs = ::/1, 8000::/1").errors, AIP("AllowedIPs = 0.0.0.0/1, 128.0.0.0/1").fields.allowed_all === true],
    [["partial"], ["partial"], ["partial"], ["partial"], ["partial"], true]);
  ok("vpn parse: a refused set sends no allowed_all", !("allowed_all" in AIP("AllowedIPs = 0.0.0.0/1, 192.0.0.0/2").fields));
  // a full tunnel that keeps home networks out (the usual calculator output): home networks stay local here anyway
  const NOLAN = "0.0.0.0/5, 8.0.0.0/7, 11.0.0.0/8, 12.0.0.0/6, 16.0.0.0/4, 32.0.0.0/3, 64.0.0.0/2, 128.0.0.0/3, 160.0.0.0/5, 168.0.0.0/6, 172.0.0.0/12, 172.32.0.0/11, 172.64.0.0/10, "
    + "172.128.0.0/9, 173.0.0.0/8, 174.0.0.0/7, 176.0.0.0/4, 192.0.0.0/9, 192.128.0.0/11, 192.160.0.0/13, 192.169.0.0/16, 192.170.0.0/15, 192.172.0.0/14, 192.176.0.0/12, 192.192.0.0/10, "
    + "193.0.0.0/8, 194.0.0.0/7, 196.0.0.0/6, 200.0.0.0/5, 208.0.0.0/4, 224.0.0.0/3, ::/0";
  check("vpn parse: everything public but the home networks (or loopback and 0/8) is the whole internet", [AIP(`AllowedIPs = ${NOLAN}`).errors, AIP(`AllowedIPs = ${NOLAN}`).fields.allowed_all,
    AIP("AllowedIPs = 1.0.0.0/8, 2.0.0.0/7, 4.0.0.0/6, 8.0.0.0/7, 11.0.0.0/8, 12.0.0.0/6, 16.0.0.0/4, 32.0.0.0/3, 64.0.0.0/3, 96.0.0.0/4, 112.0.0.0/5, 120.0.0.0/6, 124.0.0.0/7, 126.0.0.0/8, 128.0.0.0/1").errors],
    [[], true, []]);
  check("vpn parse: a public range left out is part of the internet, and the sentence says what to change", [AIP("AllowedIPs = 0.0.0.0/5, 8.0.0.0/8, 9.0.0.0/8, 10.0.0.0/7, 12.0.0.0/6, 16.0.0.0/4, 32.0.0.0/3, 64.0.0.0/2, 128.0.0.0/1").errors,
    AIP("AllowedIPs = 0.0.0.0/5, 9.0.0.0/8, 10.0.0.0/7, 12.0.0.0/6, 16.0.0.0/4, 32.0.0.0/3, 64.0.0.0/2, 128.0.0.0/1").errors, /AllowedIPs line to 0\.0\.0\.0\/0/.test(M.VPN_ERR.partial)],
    [[], ["partial"], true]);
  check("vpn parse: no address, a bad server key, no endpoint", E(`[Interface]\nPrivateKey=${K1}\n[Peer]\nPublicKey=nope\nAllowedIPs=0.0.0.0/0`), ["address", "peer_key", "endpoint"]);
  check("vpn parse: an endpoint with shell characters", E(`[Interface]\nPrivateKey=${K1}\nAddress=10.0.0.2/32\n[Peer]\nPublicKey=${K2}\nAllowedIPs=0.0.0.0/0\nEndpoint=$(reboot):51820`), ["endpoint"]);
  check("vpn parse: a port out of range", E(`[Interface]\nPrivateKey=${K1}\nAddress=10.0.0.2/32\n[Peer]\nPublicKey=${K2}\nAllowedIPs=0.0.0.0/0\nEndpoint=a.example:70000`), ["endpoint"]);
  ok("vpn parse: every error code has its sentence", Object.values(M.VPN_ERR).every(t => typeof t === "string" && t.endsWith(".")));
  // names
  check("vpn name", ["Home VPN", "  ", "It's mine", "x".repeat(33), "Büro VPN", "a<b"].map(M.vpnName), ["", "name", "name", "name", "", "name"]);
  // a card's health
  const now = 10000;
  check("vpn state: up", M.vpnState({ state: "up", handshake: now - 40, rx_bytes: 1.2e9, tx_bytes: 310e6 }, now), { k: "ok", badge: null, line: "Connected. Last contact 40 seconds ago · 1.2 GB down, 310 MB up", acts: [] });
  check("vpn state: up, no reading yet", M.vpnState({ state: "up" }, now).line, "Connected.");
  check("vpn state: never answered", [M.vpnState({ state: "connecting" }, now).badge, M.vpnState({ state: "connecting" }, now).acts], [{ t: "Not connecting", k: "slow" }, ["edit", "remove"]]);
  check("vpn state: down, no internet", M.vpnState({ state: "down", since: now - 720, devices: 3, down: "block" }, now).line, "Stopped 12 minutes ago. 3 devices have no internet until it is back.");
  check("vpn state: down, normal connection", M.vpnState({ state: "down", since: now - 720, devices: 1, down: "direct" }, now).line, "Stopped 12 minutes ago. 1 device is using the normal connection.");
  check("vpn state: down, the devices' own choices", M.vpnState({ state: "down", since: now - 60 }, now, ["blocked", "direct", "blocked"]).line, "Stopped 1 minute ago. 2 devices have no internet until it is back. 1 device is using the normal connection.");
  check("vpn state: down with no device", M.vpnState({ state: "down", since: now - 7200, devices: 0 }, now).line, "Stopped 2 hours ago.");
  check("vpn state: stalled", [M.vpnState({ state: "stalled", handshake: now - 240, devices: 2 }, now).line, M.vpnState({ state: "stalled" }, now).badge.t], ["The VPN server stopped answering 4 minutes ago. 2 devices have no internet until it is back.", "Not answering"]);
  check("vpn state: firewall and packages", [M.vpnState({ state: "needs_firewall" }, now).badge, M.vpnState({ state: "needs_firewall" }, now).acts, M.vpnState({ state: "missing" }, now).badge, M.vpnState({ state: "missing" }, now).acts],
    [{ t: "Needs a firewall change", k: "slow" }, ["firewall"], { t: "Not installed", k: "drop" }, ["reinstall"]]);
  // set up outside lookout: a tunnel is never restarted from here; an exit node is chosen again
  check("vpn state: a tunnel set up outside lookout, down", [M.vpnState({ state: "down", since: now - 60, owned: false, kind: "tunnel", devices: 1 }, now).line, M.vpnState({ state: "down", owned: false, kind: "wireguard" }, now).acts],
    ["Stopped 1 minute ago. 1 device has no internet until it is back. Start it again where it was set up.", []]);
  check("vpn state: an exit node", [M.vpnState({ state: "down", owned: false, kind: "exit", devices: 0 }, now), M.vpnState({ state: "stalled", owned: false, kind: "exit", server: "lisbon-pi", down: "direct", devices: 1 }, now)],
    [{ k: "drop", badge: { t: "Off", k: "drop" }, line: "Tailscale isn’t using this exit node now.", acts: ["restart"] },
     { k: "slow", badge: { t: "Offline", k: "slow" }, line: "lisbon-pi is offline in your Tailscale network. 1 device is using the normal connection.", acts: [] }]);
  // an exit node that is down: Tailscale off (remote access turns it on) is not "Use it again"
  check("vpn state: an exit node while Tailscale is off, or another one is set", [M.vpnState({ state: "down", owned: false, kind: "exit", why: "ts_off", down: "block", devices: 2 }, now),
      M.vpnState({ state: "down", owned: false, kind: "exit", why: "other_exit", devices: 0 }, now).line],
    [{ k: "drop", badge: { t: "Tailscale is off", k: "drop" }, line: "Tailscale isn’t running on this router. 2 devices have no internet until it is back. Turn it on in remote access.", acts: ["remote"] },
     "Tailscale uses another exit node now."]);
  check("vpn model: why an exit node is down, nothing else", M.load({ schema: 2, caps: { vpn: { ok: true } }, vpn: { max: 4, conns: [
      { id: "c1", name: "Lisbon", kind: "exit", owned: false, why: "ts_off", state: "down", down: "block", dns: false, dns4: [], devices: 0 },
      { id: "c2", name: "Odd", kind: "exit", owned: false, why: "<b>", state: "down", down: "block", dns: false, dns4: [], devices: 0 }] } }).vpn.conns.map(c => c.why), ["ts_off", ""]);
  check("vpn state: set up outside lookout, never answered: only remove", M.vpnState({ state: "connecting", owned: false, kind: "wireguard" }, now).acts, ["remove"]);
  check("vpn state: turned off", [M.vpnState({ state: "off", enabled: false, devices: 2 }, now), M.vpnState({ state: "off", enabled: false, devices: 0 }, now)],
    [{ k: "off", badge: { t: "Off", k: "off" }, line: "Turned off. 2 devices are using the normal connection.", acts: [] },
     { k: "off", badge: { t: "Off", k: "off" }, line: "Turned off.", acts: [] }]);
  check("vpn model: kinds and the device of one set up outside lookout", M.load({ schema: 2, caps: { vpn: { ok: true } }, vpn: { max: 4, conns: [
      { id: "c1", name: "Office", kind: "tunnel", owned: false, dev: "tun0", state: "up", down: "block", dns: false, dns4: [], devices: 0 },
      { id: "c2", name: "Lisbon", kind: "exit", owned: false, dev: "tailscale0", server: "lisbon-pi", state: "up", down: "direct", dns: false, dns4: [], devices: 0 },
      { id: "c3", name: "Odd", kind: "other", state: "up", down: "block", dns: false, dns4: [], devices: 0 }] } }).vpn.conns.map(c => [c.kind, c.owned, c.dev]),
    [["tunnel", false, "tun0"], ["exit", false, "tailscale0"], ["wireguard", true, null]]);
  // caps.vpn.flush: the confirm warns about open connections only when the router can't end them
  check("vpn flush: ends open connections with proc or conntrack, not when absent", [undefined, null, "proc", "conntrack", false, "other"].map(M.vpnCuts), [false, false, true, true, false, false]);
  // the document: state.vpn and devices[].vpn
  const doc = { schema: 2, caps: { vpn: { ok: true } }, vpn: { max: 4, other: true, conns: [{ id: "c2", name: "Work", state: "down", down: "direct", dns: false, dns4: [], devices: 1 }, { id: "c1", name: "Home VPN", state: "up", down: "block", dns: true, dns4: ["10.2.0.1", "x"], server: "nl.example.net", devices: 2 }, { id: "c9x" }] },
    devices: [{ mac: "02:00:5e:10:00:01", vpn: { via: "c1", down: null, dns: null, state: "on" } }, { mac: "02:00:5e:10:00:02", vpn: { via: "c2", down: "block", dns: true, state: "blocked" } }, { mac: "02:00:5e:10:00:03", vpn: { via: "$(x)" } }],
    offline: [{ mac: "02:00:5e:10:00:04", vpn: { via: "c2", state: "direct" } }] };
  const D = M.load(doc);
  check("vpn model: connections by slot, bad ones dropped, DNS addresses checked", [D.vpn.conns.map(c => c.id), D.vpn.conns[0].dns4, D.vpn.other, D.vpn.max], [["c1", "c2"], ["10.2.0.1"], true, 4]);
  check("vpn model: a device's choice", [D.devices[0].vpn, D.devices[1].vpn, D.devices[2].vpn, D.offline[0].vpn.state], [{ via: "c1", down: null, dns: null, state: "on" }, { via: "c2", down: "block", dns: true, state: "blocked" }, null, "direct"]);
  check("vpn model: no vpn without caps.vpn ok", [M.load({ schema: 2 }).vpn, M.load({ schema: 2, caps: { vpn: { ok: false, why: "needs_nftables" } }, vpn: doc.vpn }).vpn], [null, null]);
  check("vpn model: caps ok and no connection yet", M.load({ schema: 2, caps: { vpn: { ok: true } } }).vpn, { max: 4, other: false, conns: [] });
  // a device's words: the list label, the title tag, the path hop
  const dv = d => M.vpnDev(d, D.vpn.conns);
  check("vpn device: through the VPN", [dv(D.devices[0]).tag, dv(D.devices[0]).hop, dv(D.devices[0]).row], [{ t: "Through Home VPN", cls: "" }, { name: "Home VPN", server: "nl.example.net" }, null]);
  check("vpn device: VPN down, no internet", [dv(D.devices[1]).tag, dv(D.devices[1]).row, dv(D.devices[1]).hop], [{ t: "VPN down · no internet", cls: "red" }, "No internet", null]);
  check("vpn device: VPN down, normal connection", [dv(D.offline[0]).tag, dv(D.offline[0]).line], [{ t: "VPN down · normal connection", cls: "" }, "Work isn't working, so this device uses the normal connection until it is back."]);
  check("vpn device: none, or a connection that is gone", [dv(D.devices[2]), M.vpnDev(D.devices[0], [])], [null, null]);
  check("vpn device: connection turned off", M.vpnDev({ vpn: { via: "c1", state: "direct" } }, [{ id: "c1", name: "OCI box", state: "off", enabled: false }]),
    { conn: { id: "c1", name: "OCI box", state: "off", enabled: false }, name: "OCI box", state: "off", row: "Off", tag: { t: "OCI box is off", cls: "" }, hop: null,
      line: "OCI box is turned off, so this device uses the normal connection until you turn it back on." });
  // devices[].fwd: the port forwards that stop working on the VPN (the device page, its confirm, the picker's rows)
  const fw = l => M.load({ schema: 2, devices: [{ mac: "02:00:5e:10:00:09", fwd: l }] }).devices[0];
  check("vpn forwards: the model keeps good entries only", fw([{ proto: "tcp", port: 32400, name: " Plex " }, { proto: "icmp", port: 1 }, { proto: "udp", port: 8000, last: 7000 }, { proto: "both", port: 70000, last: 70010, upnp: 1 }, "x"]).fwd,
    [{ proto: "tcp", port: 32400, last: null, name: "Plex", upnp: false }, { proto: "udp", port: 8000, last: null, name: null, upnp: false }]);
  check("vpn forwards: none, no words", [M.vpnFwdNote(fw(undefined)), M.vpnFwdNote(fw([]), true), M.vpnFwdNote(null), fw(undefined).fwd], ["", "", "", []]);
  check("vpn forwards: one", [M.vpnFwdNote(fw([{ proto: "tcp", port: 8080 }])), M.vpnFwdNote(fw([{ proto: "tcp", port: 8080 }]), true)],
    ["Port forward 8080 stops working while this device uses the VPN.", "Port forward 8080 stops working on the VPN"]);
  check("vpn forwards: a range, two, three; one port for tcp and udp once", [M.vpnFwdNote(fw([{ proto: "udp", port: 8000, last: 8010 }])),
    M.vpnFwdNote(fw([{ proto: "tcp", port: 80 }, { proto: "udp", port: 80 }, { proto: "tcp", port: 443 }])),
    M.vpnFwdNote(fw([{ proto: "tcp", port: 80 }, { proto: "tcp", port: 443 }, { proto: "tcp", port: 8080 }]), true)],
    ["Port forward 8000\u2060–\u20608010 stops working while this device uses the VPN.", "Port forwards 80 and 443 stop working while this device uses the VPN.", "Port forwards 80, 443 and 8080 stop working on the VPN"]);
  check("vpn forwards: up to 3, then how many more", M.vpnFwdNote(fw([22, 80, 443, 8080, 32400].map(port => ({ proto: "tcp", port })))),
    "Port forwards 22, 80, 443 and 2 more stop working while this device uses the VPN.");
  check("vpn forwards: ports an app opened by itself, alone and with the owner's", [M.vpnFwdNote(fw([{ proto: "both", port: 3074, upnp: true }])),
    M.vpnFwdNote(fw([{ proto: "both", port: 3074, upnp: true }, { proto: "udp", port: 3478, last: 3479, upnp: true }])),
    M.vpnFwdNote(fw([{ proto: "both", port: 3074, upnp: true }, { proto: "udp", port: 3478, upnp: true }]), true),
    M.vpnFwdNote(fw([{ proto: "tcp", port: 32400 }, { proto: "both", port: 3074, upnp: true }]))],
    ["Port 3074, which an app on this device opened by itself, stops working while the device uses the VPN.",
     "Ports 3074 and 3478\u2060–\u20603479, which apps on this device opened by themselves, stop working while the device uses the VPN.",
     "Ports 3074 and 3478 stop working on the VPN", "Port forwards 32400 and 3074 stop working while this device uses the VPN."]);
  check("vpn forwards: every port", [M.vpnFwdNote(fw([{ proto: "both" }, { proto: "tcp", port: 80 }])), M.vpnFwdNote(fw([{ proto: "both" }]), true)],
    ["Forwarding all ports to this device stops working while it uses the VPN.", "Forwarding all ports stops working on the VPN"]);
  // the caps sentences: vendor firmware (Airtel), marks in use, an access point
  const A = M.load(json("tests/golden/airtel-v2/oneshot/stdout.json"));
  check("vpn caps: vendor firmware says why in plain words", [A.has("vpn"), A.why("vpn"), A.vpn], [false, "This router's firmware can't send single devices through a VPN. lookout can do that on routers that run OpenWrt 24.10 or newer.", null]);
  check("vpn caps: another tool owns the marks", M.load({ schema: 2, caps: { vpn: { ok: false, why: "marks_in_use" } } }).why("vpn"), "Another tool on this router already chooses the connection each device uses, and lookout can't work alongside it. The VPN page stays off while that tool is on.");
  check("vpn caps: an access point", M.load({ schema: 2, setup: { topology: "ap" }, caps: { vpn: { ok: false, why: "ap_mode" } } }).why("vpn"), "This runs on your main router, the one that connects to the internet.");
  check("vpn caps: an older router that doesn't say", [M.load({ schema: 2 }).has("vpn"), M.load({ schema: 2 }).why("vpn")], [false, "Not available on this router."]);
  // the page: nothing names a provider or another routing tool; the decoder loads only when a picture is chosen
  const vj = read("router/www/vpn.js"), idx = read("router/www/index.html");
  ok("vpn page: the QR decoder is not on the page", !/jsqr/i.test(idx));
  ok("vpn page: the QR decoder is loaded on demand", /jsqr-1\.4\.0\.min\.js/.test(vj) && /createElement\('script'\)/.test(vj));
  ok("vpn page: the configuration never goes to the router as text", !/conf:\s*text|conf:\s*\$\('vpnConf'\)/.test(vj));
  const aj = read("router/www/app.js");
  ok("vpn confirm: both confirms ask model.js about open connections", !/flush\s*===/.test(aj + vj) && (aj + vj).match(/vpnCuts\(D\(?\)?\.cap\('vpn'\)\.flush\)/g).length === 2);
  ok("vpn forwards: the device page, its confirm and the picker's rows say it", (aj.match(/PM\.vpnFwdNote\(d\)/g) || []).length === 2 && /PM\.vpnFwdNote\(d, true\)/.test(vj));
  ok("vpn DNS: the page and the device page say who sees the lookups", /DNS_T = '[^']*internet provider can see them[^']*VPN provider handles them/.test(vj) && /internet provider can see the lookups[^<]*VPN provider handles them/.test(aj));
  ok("vpn key: no Make a new key while WireGuard isn't installed", /installed === false/.test(vj) && /vpn_no_wg'\) F\.nowg = true/.test(vj));
  // a tunnel or an exit node already there: the page never names a tunnel program, says "Stop using", and offers
  // remote access when Tailscale isn't set up
  ok("vpn outside: no tunnel program named in the page's words", !/openvpn/i.test(vj) && !/openvpn/i.test(read("router/www/vpn.css")));
  ok("vpn outside: Remove reads as Stop using, and the tunnel stays", /'Stop using tunnel'/.test(vj) && /'Stop using exit node'/.test(vj) && /The tunnel itself stays on this router/.test(vj));
  ok("vpn outside: no Edit or Restart for a tunnel set up outside lookout", /c\.owned \? \[\{ t: 'Edit'/.test(vj) && /outside\(c\) \? \[\] : \[\{ t: 'Restart connection'/.test(vj));
  ok("vpn exit: without Tailscale the dialog links to remote access", /data-f="toremote"/.test(vj) && /K\.go\('remote'\)/.test(vj));
  ok("vpn exit: the card's Open remote access goes there", /remote: \['Open remote access', 'remote'\]/.test(vj) && /a === 'remote'\) return K\.go\('remote'\)/.test(vj));
  ok("vpn exit: another tool's routing: no exit node offered, said in plain words", /ts\.why === 'other_routing'/.test(vj));
  ok("vpn exit: Tailscale's own word for its network is not in the page's copy", !/tailnet/.test(vj) && !/tailnet/.test(read("router/www/model.js")));
  ok("vpn adopt: the dialog sends op=vpn_adopt with dev or exit, never both", /call\('x', 'vpn_adopt', \{ name: F\.name, \.\.\.\(F\.way === 'exit' \? \{ exit: F\.sel \} : \{ dev: F\.sel \}\)/.test(vj));
  const SAYc = page(["call.js"]).LOOKOUT_CALL;
  ok("vpn errors: the router's refusals have sentences", ["vpn_gone", "vpn_not_ready", "vpn_full", "vpn_unsupported", "vpn_key", "vpn_no_wg"].every(c => !/That didn't work/.test(SAYc.say(new SAYc.Failure("refused", c, 400)))));
}

/* ---------- using now: live per-flow speeds + media-CDN / freshness fallback ---------- */
{
  const M = page(["model.js"]).LOOKOUT_MODEL;
  const now = 2000;
  // 1. Measured flow_bytes: background Netflix (0 bps) + active mirror site (32.8 Mbps) -> picks mirror site, never Netflix
  const tvMirror = {
    down_bps: 33.1e6,
    using: {
      apps: [["Google", 9, now, 0], ["YouTube", 5, now, 0], ["Netflix", 6, now, 0]],
      sites: [["midnightignite.me", 4], ["fortheweak.cloud", 3]],
      media: [],
      rates: [["midnightignite.me", "site", 32.8e6, 4e5], ["Google", "app", 1e5, 2e4]]
    }
  };
  check("usingLead: measured rates pick mirror site over idle Netflix",
    M.usingLead(tvMirror, { flowBytes: true, now }),
    { kind: "site", name: "midnightignite.me", verb: "Pulling from", bps: 32.8e6, measured: true });

  // 2. Measured flow_bytes: TorBox app pulling 32.8 Mbps -> picks TorBox
  const tvTorbox = {
    down_bps: 33.1e6,
    using: {
      apps: [["Netflix", 2, now, 0], ["TorBox", 3, now, 0]],
      sites: [],
      media: ["TorBox"],
      rates: [["TorBox", "app", 32.8e6, 5e5]]
    }
  };
  check("usingLead: measured rates pick TorBox",
    M.usingLead(tvTorbox, { flowBytes: true, now }),
    { kind: "app", name: "TorBox", verb: "Streaming via", bps: 32.8e6, measured: true });

  // 3. Measured flow_bytes: plumbing CDN only -> stays quiet, never falls back to blaming Netflix
  const tvPlumbing = {
    down_bps: 20e6,
    using: {
      apps: [["Netflix", 2, now, 0]],
      sites: [["cloudfront.net", 4]],
      media: [],
      rates: [["cloudfront.net", "site", 19.5e6, 2e5]]
    }
  };
  check("usingLead: measured plumbing CDN does not blame Netflix",
    M.usingLead(tvPlumbing, { flowBytes: true, now }), null);

  // 4. Without flow_bytes: Netflix/YouTube have no media CDN open, TorBox does -> picks TorBox
  check("usingLead: without flow_bytes, media-CDN gate rejects idle Netflix and picks TorBox",
    M.usingLead(tvTorbox, { flowBytes: false, now }),
    { kind: "app", name: "TorBox", verb: "Streaming via", bps: 33.1e6, measured: false });

  // 5. Without flow_bytes: Netflix/YouTube idle (media: []), unknown site opening does not guess unmeasured site
  const tvFreshMirror = {
    down_bps: 33.1e6,
    using: {
      apps: [["Netflix", 6, now, 0], ["YouTube", 5, now, 0]],
      sites: [["midnightignite.me", 4], ["fortheweak.cloud", 3]],
      media: [],
      fresh: [["midnightignite.me", "site"]]
    }
  };
  check("usingLead: without flow_bytes, does not guess an unmeasured site or blame idle Netflix",
    M.usingLead(tvFreshMirror, { flowBytes: false, now }), null);

  // 6. Without flow_bytes: Apple TV VOD stream (media: ["Apple TV"]) beats background Netflix/YouTube and telemetry site
  const tvApple = {
    down_bps: 19.7e6,
    using: {
      apps: [["Apple", 12, now, 0], ["Apple TV", 10, now, 0], ["YouTube", 6, now, 0], ["Netflix", 2, now, 0]],
      sites: [["midnightignite.me", 2]],
      media: ["Apple TV"],
      fresh: [["Apple TV", "app"], ["midnightignite.me", "site"]]
    }
  };
  check("usingLead: without flow_bytes, Apple TV VOD media CDN wins cleanly",
    M.usingLead(tvApple, { flowBytes: false, now }),
    { kind: "app", name: "Apple TV", verb: "Streaming", bps: 19.7e6, measured: false });

  // 7. Without flow_bytes: both Netflix and YouTube have media CDN open, YouTube is fresh -> picks YouTube
  const tvFreshYt = {
    down_bps: 15e6,
    using: {
      apps: [["Netflix", 2, now, 0], ["YouTube", 3, now, 0]],
      sites: [],
      media: ["Netflix", "YouTube"],
      fresh: [["YouTube", "app"]]
    }
  };
  check("usingLead: fresh media app beats stale higher-ranked HEAVY app",
    M.usingLead(tvFreshYt, { flowBytes: false, now }),
    { kind: "app", name: "YouTube", verb: "Watching", bps: 15e6, measured: false });

  // 8. Legacy state doc without using.media: falls back to checking d.flows for media CDN domains
  const legacyBgNetflix = {
    down_bps: 25e6,
    flows: [["www.netflix.com", "tcp", 443, null, "Netflix"], ["rr1.googlevideo.com", "udp", 443, null, "YouTube"]],
    using: { apps: [["Netflix", 2, now, 0], ["YouTube", 3, now, 0]], sites: [] }
  };
  check("usingLead: legacy flows fallback picks YouTube over control-only Netflix",
    M.usingLead(legacyBgNetflix, { flowBytes: false, now }),
    { kind: "app", name: "YouTube", verb: "Watching", bps: 25e6, measured: false });

  // 8b. Legacy flows: eligibility-panelresearch.googlevideo.com is telemetry, not YouTube playback
  check("usingLead: googlevideo telemetry does not pass media gate",
    M.usingLead({ down_bps: 25e6, flows: [["eligibility-panelresearch.googlevideo.com", "tcp", 443, null, "YouTube"]],
      using: { apps: [["YouTube", 1, now, 0]], sites: [] } }, { flowBytes: false, now }), null);

  // 8c. Measured branch requires real share (>= 35% of device down_bps)
  check("usingLead: tiny measured flow on fast device does not claim lead",
    M.usingLead({ down_bps: 33e6, using: { apps: [["Netflix", 2, now, 0]], sites: [], media: [],
      rates: [["Netflix", "app", 6e5, 1e4]] } }, { flowBytes: true, now }), null);

  // 8d. Legacy flows fallback recognizes Apple TV VOD edge (vod-fa-aoc.tv.apple.com)
  check("usingLead: legacy flows fallback recognizes vod-*.tv.apple.com",
    M.usingLead({ down_bps: 19.7e6, flows: [["vod-fa-aoc.tv.apple.com", "tcp", 443, null, "Apple TV"], ["www.netflix.com", "tcp", 443, null, "Netflix"]],
      using: { apps: [["Netflix", 2, now, 0], ["Apple TV", 10, now, 0]], sites: [] } }, { flowBytes: false, now }),
    { kind: "app", name: "Apple TV", verb: "Streaming", bps: 19.7e6, measured: false });

  // 8e. Lua MEDIA table and JS NEEDS_MEDIA stay in exact parity
  const luaMediaBlock = read("router/lib/lookout/analytics/apps.lua").match(/local MEDIA = \{([\s\S]*?)\n\}/)[1];
  const luaMediaApps = [...luaMediaBlock.matchAll(/^\s*(?:\["([^"]+)"\]|([A-Za-z0-9_]+))\s*=/gm)].map(m => m[1] || m[2]).sort();
  check("apps.lua MEDIA and model.js NEEDS_MEDIA stay in sync", [...M.NEEDS_MEDIA].sort(), luaMediaApps);

  // 8f. Upload chip subtitle never passes raw HTML SVG (AUP/ADN) into esc()
  ok("app.js usingNow subFor uses plain arrow text, not SVG HTML",
    !/subFor\s*=.*\$\{A(UP|DN)\}/.test(read("router/www/app.js")));

  // 9. caps.flow_bytes WHY messages cover every doctor/caps reason code
  for (const why of ["hw_fastpath", "hw_offload", "sw_offload", "not_measured", "partial_coverage", "low_coverage", "acct_off", "no_flows"]) {
    const s = M.load({ schema: 2, caps: { flow_bytes: { ok: false, why } } }).why("flow_bytes");
    ok(`flow_bytes WHY covers ${why}`, s && s !== "Not available on this router.");
  }
  ok("flows WHY covers conntrack_unreadable",
    M.load({ schema: 2, caps: { flows: { ok: false, why: "conntrack_unreadable" } } }).why("flows") !== "Not available on this router.");

  // 10. version and hardware-supported radio widths_mhz pass through model.js
  check("model: exposes state.version for stale-HTML detection",
    M.load({ schema: 2, ts: 1, version: "1.0.5" }).version, "1.0.5");
  check("model: preserves hardware-supported radio widths_mhz",
    M.load({ schema: 2, ts: 1, radios: [{ id: "radio0", band: "5", channel: 36, width_mhz: 80, widths_mhz: [20, 40, 80] }] }).radios[0].widths_mhz,
    [20, 40, 80]);
}

/* ---------- page addresses: the copies of app.js's SLUG ---------- */
// index.html's first script sends /devices/ and deeper to /devices before any script loads, so it keeps
// its own list of page names; the shoot scripts map view ids to addresses with slug(). Both must
// follow SLUG, or a new or renamed page loads its scripts from the wrong folder / shoots the wrong page.
{
  const SLUG = vm.runInNewContext("(" + read("router/www/app.js").match(/const SLUG = (\{[^}]*\});/)[1] + ")");
  const pages = Object.values(SLUG).filter(Boolean);
  const guard = (read("router/www/index.html").match(/\(\.\*\?\\\/\)\(([a-z|-]+)\)\\\//) || [])[1];
  check("index.html: its page names are SLUG's (and home)", (guard || "").split("|").sort(), [...pages, "home"].sort());
  for (const f of ["shoot.sh", "shoot-readme.sh", "shoot-extras.sh", "shoot-remote.sh"]) {
    const arms = Object.fromEntries([...read(`dev/${f}`).match(/^slug\(\) \{ case \$1 in (.*) esac; \}$/m)[1].matchAll(/(\S+)\)\s*(?:echo "?([^";]*)"?\s*)?;;/g)].map(m => [m[1], (m[2] || "").trim()]));
    const slug = v => v in arms ? arms[v] : arms["*"] === "$1" ? v : undefined;
    check(`${f}: slug() gives SLUG's address for every view`, Object.keys(SLUG).map(slug), Object.values(SLUG));
  }
}

/* ---------- wifi.js & app.js: 6 GHz room coverage ---------- */
{
  const wj = read("router/www/wifi.js"), aj = read("router/www/app.js"), vc = read("router/www/views.css");
  let body = { innerHTML: "" }, bar = { innerHTML: "" }, lastCols = null;
  const radios2 = [{ band: "5", ssid: "Home-5" }, { band: "2.4", ssid: "Home-24" }];
  const radios3 = [{ band: "6", ssid: "Home-6" }, ...radios2];
  let curRadios = radios3;
  const els = {
    wifiBody: body,
    wifiBar: bar,
    wChips: { innerHTML: "" },
    wRooms: {},
    "v-wifi": { classList: { contains: () => true } },
  };
  let curResp = { mac: "aa:bb:cc:dd:ee:ff", sta: { sig: -58, band: "6", link: 1200 }, rooms: [{ n: "Desk", r: { "6": { sig: -58, link: 1200, rt: 2 }, "5": { sig: -61 }, "2.4": { sig: -52 } } }] };
  const kit = {
    $: id => els[id] || null,
    esc: s => String(s),
    arr: x => Array.isArray(x) ? x : [],
    obj: x => x && typeof x === "object" ? x : {},
    si: (k) => `<i data-k="${k}"></i>`,
    pcols: (_el, items) => { lastCols = items; },
    toast() {},
  };
  const lk = {
    D: () => ({ radios: curRadios, byMac: { "aa:bb:cc:dd:ee:ff": { _c: { label: "Phone" } } }, nodeById: {}, router: { lan_ip: "192.168.1.1" } }),
    box: () => "router",
  };
  const callApi = { call: async () => curResp, say: () => "" };
  const ctx = page([], {
    document: { addEventListener() {} },
    location: { hostname: "192.168.1.1", port: "8080" },
    setInterval() {},
    LK: lk,
    LOOKOUT_KIT: kit,
    LOOKOUT_CALL: callApi,
  });
  Object.assign(ctx.window, { LK: lk, LOOKOUT_KIT: kit, LOOKOUT_CALL: callApi });
  vm.runInContext(wj, ctx);
  await ctx.window.LK_WIFI.load();
  ctx.window.LK_WIFI.draw();
  ok("wifi 6 GHz: renders 3-band grid, legend, and 6 GHz reading", body.innerHTML.includes('class="rl2 b3"') && body.innerHTML.includes("6 GHz") && body.innerHTML.includes("5 or 6 GHz") && body.innerHTML.includes("1200 Mbps"));
  check("wifi 6 GHz: pcols receives 3 bars in 6 / 5 / 2.4 order", lastCols && lastCols[0].pair.map(p => p.c), ["var(--cat-3)", "var(--cat-1)", "var(--cat-2)"]);
  ok("wifi 6 GHz: tooltip includes 6 GHz reading", lastCols && lastCols[0].tip.includes("6 GHz −58 dBm"));

  // Tri-band advice picks the strongest fast band (weak 6 GHz + strong 5 GHz -> no contradiction)
  curRadios = radios3;
  curResp = { mac: "aa:bb:cc:dd:ee:ff", sta: { sig: -55, band: "5", link: 866 }, rooms: [{ n: "Hall", r: { "6": { sig: -82 }, "5": { sig: -55 }, "2.4": { sig: -50 } } }] };
  await ctx.window.LK_WIFI.load();
  ctx.window.LK_WIFI.draw();
  ok("wifi 6 GHz advice: strong 5 GHz + weak 6 GHz does not contradict itself", body.innerHTML.includes("Nothing to do") && !body.innerHTML.includes("is weak here"));

  // 2.4 GHz-only room avoids "0 of 0" copy
  curRadios = radios2;
  curResp = { mac: "aa:bb:cc:dd:ee:ff", sta: { sig: -60, band: "2.4", link: 144 }, rooms: [{ n: "Garage", r: { "2.4": { sig: -60 } } }] };
  await ctx.window.LK_WIFI.load();
  ctx.window.LK_WIFI.draw();
  ok("wifi 2.4-only: avoids 0 of 0 rooms copy", !body.innerHTML.includes("0 of 0") && body.innerHTML.includes("on 2.4 GHz only"));

  // Router with only 2.4/5 GHz radios and no 6 GHz measurements stays 2-band
  curRadios = radios2;
  curResp = { mac: "aa:bb:cc:dd:ee:ff", sta: { sig: -60, band: "5", link: 866 }, rooms: [{ n: "Desk", r: { "5": { sig: -60 }, "2.4": { sig: -55 } } }] };
  await ctx.window.LK_WIFI.load();
  ctx.window.LK_WIFI.draw();
  ok("wifi 2-band: omits 6 GHz column on dual-band routers", !body.innerHTML.includes('class="rl2 b3"') && !body.innerHTML.includes("6 GHz"));
  check("wifi 2-band: pcols receives 2 bars", lastCols && lastCols[0].pair.map(p => p.c), ["var(--cat-1)", "var(--cat-2)"]);
  ok("wifi 6 GHz: responsive 3-band CSS rules exist", /\.rl2\.b3\{/.test(vc) && /\.rl2\.b3 \.rr\{grid-template-areas:/.test(vc));
  ok("app drawRadioCov: handles 6 GHz band readings and ch 2", /c: rd\(r, '6'\)/.test(aj) && /ch === 2 \? \[\[2\], \.\.\.CH6\]/.test(aj));
}

{
  const M = page(["model.js"]).LOOKOUT_MODEL;
  const d = { mac: "aa", roams: [[300, "a", "b"], [900, "b", "a"]] };
  const log = M.deviceLog(d, [{ ts: 301, kind: "roam", who: "aa" }, { ts: 500, who: "bb" }], id => id);
  check("device logs merge the same move once and keep other devices out", log.map(e => e.ts), [900, 301]);
  const days = [{ app: { Music: 2 }, ab: { Music: 400 }, flw: [[25, "Music", "music.example", "203.0.113.2", "tcp", 443, 300, 100]] },
    { app: { Music: 9 }, flw: [[75, "", "", "203.0.113.2", "udp", 443, 70, 20]] }];
  check("historical bytes and lookups have different units", M.deviceActivity(days, "apps"), [{ name: "Music", queries: 11, bytes: 400 }]);
  check("no made-up domain history", M.deviceActivity(days, "domains"), []);
  check("remote destination data totals both directions", M.deviceActivity(days, "destinations"), [{ name: "203.0.113.2", bytes: 490 }]);
  const legacy = [{ dst2: {}, flw: [[25, "", "host.example", "192.168.1.2", "tcp", 443, 7, 5]] }];
  check("legacy source address is not a destination", M.deviceActivity(legacy, "destinations"), [{ name: "host.example", bytes: 12 }]);
  check("legacy source address hidden in connection row", M.deviceActivity(legacy, "flows")[0].ip, "");
  check("sample order and host fallback", M.deviceActivity(days, "flows").map(r => r.name), ["203.0.113.2", "music.example"]);
}

{
  const M = page(["model.js"]).LOOKOUT_MODEL;
  const d = { down_bps: 0, up_bps: 100 };
  const prior = M.sampleRates([], d, 10);
  check("zero download is measured", prior, [{ ts: 10, down: 0, up: 100 }]);
  check("duplicate snapshot replaces one point", M.sampleRates(prior, d, 10), prior);
  check("missing samples leave gaps", M.sampleRates(prior, {}, 70)[1], { ts: 70, down: null, up: null });
  check("discard readings older than a minute", M.sampleRates(prior, d, 71).length, 1);
  for (const state of ["private", "offline"])
    check("forget samples once " + state, M.sampleRates(prior, { ...d, [state]: true }, 11), []);

  const root = { self: true }, garage = { parent: { node: "root" } };
  const office = { parent: { node: "garage", port: "lan3" } };
  const nodes = { office, garage, root };
  check("parent owns the port and router appears only once", M.upstreamAps(office, nodes), [{ node: garage, port: "lan3" }]);
  check("missing upstream AP", M.upstreamAps(office, {}), []);
  garage.parent.node = "office";
  check("ignore AP cycles", M.upstreamAps(office, nodes).length, 1);

  const source = [{ name: "Unmeasured", ts: 3 }, { name: "Host 10", app: "Music", ts: 1, bytes: 0 },
    { name: "Host 2", ip: "192.0.2.5", port: 443, proto: "TCP", ts: 2, bytes: 8 }];
  const names = (q, sort) => M.filterRecords(source, q, sort).map(r => r.name);
  check("sort measured zero above unknown", names("", "bytes"), ["Host 2", "Host 10", "Unmeasured"]);
  check("case insensitive app search", names(" MUSIC ", "name"), ["Host 10"]);
  check("natural ordering", names("host", "name"), ["Host 2", "Host 10"]);
  for (const q of ["443", "tcp", "192.0.2"]) check("search connection " + q, names(q, "name"), ["Host 2"]);
  check("search event text", M.filterRecords([{ text: "Moved to Office" }], "office", "oldest").length, 1);
  check("chronological ordering", names("", "oldest"), ["Host 10", "Host 2", "Unmeasured"]);
  check("paused source order survives sorting", source.map(r => r.ts), [3, 1, 2]);
  const appSrc = read("router/www/app.js");
  // (paint() sits beside the block that takes a new document, not inside it)
  // (staged builds drop indentation and comments: the shape is matched without them)
  const pollSlice = appSrc.slice(appSrc.indexOf("if (doc !== null) {"), appSrc.search(/setLive\(false, 'Live'\);\n\s*loadBg\(/));
  check("app.js renders deferred selection snapshots even on HTTP 204 (raw === null)",
    [/\n\s*\}\n\s*paint\(\);\n\s*$/.test(pollSlice) && !/paint\(\)/.test(pollSlice.slice(0, pollSlice.lastIndexOf("paint();"))),
     /function paint\(\) \{\n\s*if \(!D \|\| lastStateRendered\) return;/.test(appSrc)], [true, true]);
}

console.log(failed ? `ui: ${failed} of ${n} failed` : `ui: ${n} passed`);
process.exit(failed ? 1 : 0);
