// The history Worker (worker/src/index.ts) against the local libSQL stand-in (dev/libsql-standin.py),
// in layout 1 and layout 2 (plan 17.5). Node 22+ runs the TypeScript directly (type stripping).
// The Access check is real: a key pair made here signs the token, and the certs fetch is answered
// locally. Nothing leaves the machine.
//   node dev/test-worker.mjs http://127.0.0.1:<stand-in port>      (dev/test.sh runs it)
import { generateKeyPairSync, createSign } from "node:crypto";
import { readFileSync } from "node:fs";

const BASE = process.argv[2];
if (!BASE) { console.error("usage: node dev/test-worker.mjs <stand-in url>"); process.exit(2); }
const TEAM = "team-test.cloudflareaccess.com", AUD = "test-aud";   // not "example": the Worker refuses placeholders
const ctl = (path, body) => fetch(BASE + path, { method: "POST", body }).then(r => { if (!r.ok) throw new Error(path); return r.json(); });

// Access: an RS256 key, its JWK served as the team's certs, a token for AUD
const { publicKey, privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
const jwk = { ...publicKey.export({ format: "jwk" }), kid: "k1", alg: "RS256", use: "sig" };
const b64u = b => Buffer.from(b).toString("base64url");
const now = Math.floor(Date.now() / 1000);
const head = b64u(JSON.stringify({ alg: "RS256", kid: "k1", typ: "JWT" }));
const body = b64u(JSON.stringify({ aud: [AUD], iss: `https://${TEAM}`, exp: now + 600, iat: now }));
const sig = createSign("RSA-SHA256").update(`${head}.${body}`).sign(privateKey);
const TOKEN = `${head}.${body}.${b64u(sig)}`;
const realFetch = globalThis.fetch;
globalThis.fetch = (url, init) => String(url) === `https://${TEAM}/cdn-cgi/access/certs`
  ? Promise.resolve(new Response(JSON.stringify({ keys: [jwk] })))
  : ["https://db.test.turso.io/v2/pipeline", "https://db.test.turso.io:8443/db/v2/pipeline"].includes(String(url)) ? realFetch(BASE + "/v2/pipeline", init)
  : String(url).startsWith(BASE + "/") ? realFetch(url, init)
  : Promise.reject(new Error("Unexpected test URL: " + url));

let n = 0, failed = 0;
function check(what, got, want) {
  n++;
  const g = JSON.stringify(got), w = JSON.stringify(want);
  if (g !== w) { failed++; console.log(`  FAIL  worker: ${what}\n        expected ${w}\n        got      ${g}`); }
}
// a fresh module per layout: the Worker caches the layout for five minutes
let gen = 0;
async function worker() { return (await import(`../worker/src/index.ts?g=${++gen}`)).default; }
async function raw(w, path, env = {}, auth = true) {
  return w.fetch(new Request(`https://dash.example.com${path}`, { headers: auth ? { "cf-access-jwt-assertion": TOKEN } : {} }),
    { TURSO_URL: BASE, TURSO_TOKEN: "test-token", ACCESS_TEAM: TEAM, ACCESS_AUD: AUD, ...env });
}
async function get(w, path, env = {}, auth = true) {
  const r = await raw(w, path, env, auth);
  return [r.status, await r.json()];
}
// status, cache-control and x-content-type-options of one answer
async function heads(w, path, env = {}, auth = true) {
  const r = await raw(w, path, env, auth);
  await r.arrayBuffer();
  return [r.status, r.headers.get("cache-control"), r.headers.get("x-content-type-options")];
}

const schema1 = readFileSync(new URL("../router/schema.sql", import.meta.url), "utf8");
const days1 = `CREATE TABLE days (day TEXT PRIMARY KEY, v INTEGER, j TEXT NOT NULL, ts INTEGER);
INSERT INTO days VALUES ('2026-12-01',1,'{"rx":1,"out":[[1,2]]}',1),('2026-12-02',1,'{"rx":2}',2);`;

// layout 1: as before
await ctl("/_reset", schema1 + days1);
let w = await worker();
check("no Access token: 403", (await get(w, "/lt/hello", {}, false))[0], 403);
check("layout 1 hello", await get(w, "/lt/hello"), [200, { n: 2, first: "2026-12-01", last: "2026-12-02", router: null, routers: [] }]);
check("layout 1 days", await get(w, "/lt/days?from=2026-12-02"), [200, { days: { "2026-12-02": { rx: 2 } }, out: [] }]);

check("Turso dashboard URL over HTTPS", (await get(await worker(), "/lt/hello", { TURSO_URL: "turso://db.test.turso.io" }))[1].n, 2);

for (const url of ["turso://db.test.turso.io/", "turso://db.test.turso.io:8443/db/", "libsql://db.test.turso.io:8443/db///", "https://db.test.turso.io:8443/db/"]) {
  check("pipeline path for " + url, (await get(await worker(), "/lt/hello", { TURSO_URL: url }))[1].n, 2);
}

// layout 2: two routers; ?router= and LOOKOUT_ROUTER pick; with neither the Worker refuses (409)
// rather than guess (phase 9); with one router that one is used
await ctl("/_reset", `CREATE TABLE meta (k TEXT PRIMARY KEY, v TEXT); INSERT INTO meta VALUES ('layout','2');
CREATE TABLE days (router TEXT NOT NULL, day TEXT NOT NULL, v INTEGER, j TEXT NOT NULL, ts INTEGER, PRIMARY KEY (router, day));
INSERT INTO days VALUES ('airtel','2026-12-01',1,'{"rx":1,"out":[[1,2]]}',1),('airtel','2026-12-02',1,'{"rx":2}',2),
                        ('jio1','2026-12-03',1,'{"rx":3}',3);`);
w = await worker();
check("layout 2 hello: several routers and none chosen is a 409", await get(w, "/lt/hello"),
  [409, { error: "several routers share this database: set LOOKOUT_ROUTER to one of them", routers: ["airtel", "jio1"] }]);
check("layout 2 hello ?router=jio1", await get(w, "/lt/hello?router=jio1"),
  [200, { n: 1, first: "2026-12-03", last: "2026-12-03", router: "jio1", routers: ["airtel", "jio1"] }]);
check("layout 2 hello ?router=airtel", (await get(w, "/lt/hello?router=airtel"))[1].n, 2);
check("layout 2 hello LOOKOUT_ROUTER", (await get(w, "/lt/hello", { LOOKOUT_ROUTER: "airtel" }))[1].router, "airtel");
check("layout 2 days for one router", await get(w, "/lt/days?from=2026-12-01&router=airtel"),
  [200, { days: { "2026-12-01": { rx: 1 }, "2026-12-02": { rx: 2 } }, out: [[1, 2]] }]);
check("layout 2 days, LOOKOUT_ROUTER", Object.keys((await get(w, "/lt/days?from=2026-12-01", { LOOKOUT_ROUTER: "jio1" }))[1].days), ["2026-12-03"]);
check("layout 2 days, none chosen: 409", (await get(w, "/lt/days?from=2026-12-01"))[0], 409);
check("layout 2 bad router id", (await get(w, "/lt/days?from=2026-12-01&router=a%27b"))[0], 400);

// an empty database: nothing uploaded yet
await ctl("/_reset", "");
w = await worker();
check("empty database hello", await get(w, "/lt/hello"), [200, { n: 0, first: null, last: null, router: null, routers: [] }]);
check("empty database days", await get(w, "/lt/days?from=2026-12-01"), [200, { days: {}, out: [] }]);

// one router in layout 2: used without being named
await ctl("/_reset", `CREATE TABLE days (router TEXT NOT NULL, day TEXT NOT NULL, v INTEGER, j TEXT NOT NULL, ts INTEGER, PRIMARY KEY (router, day));
INSERT INTO days VALUES ('jio1','2026-12-03',1,'{"rx":3}',3);`);
w = await worker();
check("one router: used by default", (await get(w, "/lt/hello"))[1].router, "jio1");
check("placeholder Access settings: 500", (await get(w, "/lt/hello", { ACCESS_TEAM: "your-team.cloudflareaccess.com" }))[0], 500);

// headers: authenticated history and errors are never stored (RFC 9111), and no answer is
// sniffed as anything but JSON; 405 includes Allow: GET (RFC 9110)
check("200: no-store, nosniff", await heads(w, "/lt/hello"), [200, "no-store", "nosniff"]);
check("403: no-store, nosniff", await heads(w, "/lt/hello", {}, false), [403, "no-store", "nosniff"]);
check("404: no-store", await heads(w, "/lt/nope"), [404, "no-store", "nosniff"]);
check("400: no-store", await heads(w, "/lt/days?from=yesterday"), [400, "no-store", "nosniff"]);
const r405 = await w.fetch(new Request("https://dash.example.com/lt/hello", { method: "POST" }),
  { TURSO_URL: BASE, TURSO_TOKEN: "test-token", ACCESS_TEAM: TEAM, ACCESS_AUD: AUD });
check("405: no-store, Allow: GET", [r405.status, r405.headers.get("cache-control"), r405.headers.get("allow")], [405, "no-store", "GET"]);
check("500: no-store", (await heads(w, "/lt/hello", { ACCESS_TEAM: "your-team.cloudflareaccess.com" }))[1], "no-store");

// the database refuses (a wrong token): 502 with a generic message; the details go to the log only
w = await worker();
const logged = [], realError = console.error;
console.error = (...a) => logged.push(a.map(String).join(" "));
let r502;
try { r502 = await raw(w, "/lt/hello", { TURSO_TOKEN: "wrong-token" }); } finally { console.error = realError; }
const t502 = await r502.text();
check("502 status", r502.status, 502);
check("502 body is generic", JSON.parse(t502), { error: "upstream error" });
check("502 leaks nothing of the cause", /turso|401|127\.0\.0\.1|wrong-token/i.test(t502), false);
check("502: no-store, nosniff", [r502.headers.get("cache-control"), r502.headers.get("x-content-type-options")], ["no-store", "nosniff"]);
check("502: the cause is logged on the Worker", logged.some(l => /turso 401/.test(l)), true);

console.log(`worker tests: ${n - failed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
