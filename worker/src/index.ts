// lookout history: GET /lt/hello  -> { n, first, last, router, routers }   (is the cloud copy reachable, how far back)
//                  GET /lt/days?from=YYYY-MM-DD -> { days: { "YYYY-MM-DD": <day> }, out: [outages] }
// The router uploads one row per finished day to Turso (the collector's cloud sync). Cloudflare
// Access guards the whole hostname; the Worker checks the Access token again before reading, and
// refuses to serve anything until ACCESS_TEAM and ACCESS_AUD are set. See README.md.
//
// Several routers can share one database: newer uploads carry a `router` column. LOOKOUT_ROUTER
// picks one; when it is empty and only one router is present, that one is used. Tables from
// before the column existed are read whole.
interface Env { TURSO_URL: string; TURSO_TOKEN: string; ACCESS_TEAM: string; ACCESS_AUD: string; LOOKOUT_ROUTER?: string }
type Cell = { type: string; value?: string };

// authenticated history and errors are never cached (RFC 9111 section 5.2.2.7), and the
// browser never sniffs a type other than JSON
const json = (b: unknown, status = 200, extra: Record<string, string> = {}) => new Response(JSON.stringify(b), {
  status, headers: {
    "content-type": "application/json",
    "cache-control": "no-store",
    "x-content-type-options": "nosniff",
    ...extra,
  } });

/* ---------- Access token (RS256 JWT signed by the team's keys) ---------- */
let certs: { at: number; keys: Record<string, CryptoKey> } | null = null;
// strict base64url (RFC 4648 section 5, RFC 7515 section 5.2) without padding
const B64U = /^[A-Za-z0-9_-]+$/;
const b64u = (s: string) => {
  if (!B64U.test(s) || s.length % 4 === 1) throw new Error("bad base64url");
  const b = s.replace(/-/g, "+").replace(/_/g, "/");
  return Uint8Array.from(atob(b + "===".slice((b.length + 3) % 4)), c => c.charCodeAt(0));
};
async function keys(team: string) {
  if (certs && Date.now() - certs.at < 3600e3) return certs.keys;
  const r = await fetch(`https://${team}/cdn-cgi/access/certs`);
  const j = await r.json() as { keys: (JsonWebKey & { kid: string })[] };
  const out: Record<string, CryptoKey> = {};
  for (const k of j.keys) out[k.kid] = await crypto.subtle.importKey("jwk", k, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["verify"]);
  certs = { at: Date.now(), keys: out };
  return out;
}
async function accessOk(req: Request, env: Env) {
  const tok = req.headers.get("cf-access-jwt-assertion") || (req.headers.get("cookie") || "").match(/(?:^|;\s*)CF_Authorization=([^;]+)/)?.[1];
  if (!tok) return false;
  const parts = tok.split(".");
  if (parts.length !== 3 || !parts[0] || !parts[1] || !parts[2]) return false;
  const [h, p, s] = parts;
  try {
    const hd = JSON.parse(new TextDecoder().decode(b64u(h))), pl = JSON.parse(new TextDecoder().decode(b64u(p)));
    if (hd.alg !== "RS256") return false;
    let k = (await keys(env.ACCESS_TEAM))[hd.kid];
    if (!k) { certs = null; k = (await keys(env.ACCESS_TEAM))[hd.kid]; }   // keys rotated
    if (!k || !await crypto.subtle.verify("RSASSA-PKCS1-v1_5", k, b64u(s), new TextEncoder().encode(`${h}.${p}`))) return false;
    const aud = Array.isArray(pl.aud) ? pl.aud : [pl.aud], now = Date.now() / 1000;
    return aud.includes(env.ACCESS_AUD) && pl.iss === `https://${env.ACCESS_TEAM}` && pl.exp > now && (!pl.nbf || pl.nbf <= now + 60);
  } catch { return false; }
}

/* ---------- Turso over HTTP ---------- */
async function query(env: Env, sql: string, args: string[] = []) {
  const base = env.TURSO_URL.replace(/^(?:libsql|turso):/i, "https:").replace(/\/+$/, "");
  const r = await fetch(`${base}/v2/pipeline`, {
    method: "POST",
    headers: { authorization: `Bearer ${env.TURSO_TOKEN}`, "content-type": "application/json" },
    body: JSON.stringify({ requests: [{ type: "execute", stmt: { sql, args: args.map(value => ({ type: "text", value })) } }, { type: "close" }] }),
  });
  if (!r.ok) throw new Error(`turso ${r.status}`);
  const res = (await r.json() as { results: { type: string; error?: { message: string }; response?: { result: { rows: Cell[][] } } }[] }).results[0];
  if (res.type === "error") {
    if (/no such table/i.test(res.error?.message || "")) return [];   // nothing uploaded yet
    throw new Error(res.error?.message || "turso error");
  }
  return res.response!.result.rows.map(row => row.map(c => c.value ?? null));
}

/* ---------- which router (the `router` column; absent in tables from before it existed) ---------- */
// null: an old table without the column. Otherwise the router ids found.
let idCache: { at: number; ids: string[] | null } | null = null;   // per isolate, five minutes
async function routerIds(env: Env): Promise<string[] | null> {
  if (idCache && Date.now() - idCache.at < 300e3) return idCache.ids;
  let ids: string[] | null;
  try { ids = (await query(env, "SELECT DISTINCT router FROM days WHERE router IS NOT NULL ORDER BY router LIMIT 50")).map(r => String(r[0])); }
  catch (e) {
    const m = (e as Error).message;
    if (/no such table/i.test(m)) ids = [];          // nothing uploaded yet
    else if (/no such column/i.test(m)) ids = null;
    else throw e;
  }
  idCache = { at: Date.now(), ids };
  return ids;
}
// the WHERE clause and its argument for this Worker's router, or an error to answer with.
// ?router=<id> (phase 8) picks one for this request, else LOOKOUT_ROUTER, else the only one.
const ROUTER_ID = /^[\w.-]{1,64}$/;
async function scope(env: Env, u: URL) {
  const ask = u.searchParams.get("router");
  if (ask !== null && !ROUTER_ID.test(ask)) return { ids: null, error: "router=<id>", status: 400 };
  const ids = await routerIds(env), want = (ask || env.LOOKOUT_ROUTER || "").trim();
  if (ids === null) return { ids, where: "", args: [] as string[], router: null };
  const router = want || (ids.length === 1 ? ids[0] : "");
  if (!router && ids.length > 1) return { ids, error: "several routers share this database: set LOOKOUT_ROUTER to one of them", status: 409 };
  return { ids, where: router ? " AND router = ?" : "", args: router ? [router] : [], router: router || null };
}

// placeholders from wrangler.jsonc or an unset variable: the template does not run without Access
const unset = (v?: string) => !v || /example|<|your-/i.test(v);

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const u = new URL(req.url);
    if (unset(env.ACCESS_TEAM) || unset(env.ACCESS_AUD)) return json({ error: "ACCESS_TEAM and ACCESS_AUD are not set: this Worker only runs behind Cloudflare Access (see worker/README.md)" }, 500);
    if (req.method !== "GET") return json({ error: "method" }, 405, { allow: "GET" });
    if (!await accessOk(req, env)) return json({ error: "forbidden" }, 403);
    try {
      if (u.pathname === "/lt/hello") {
        const sc = await scope(env, u);
        if ("error" in sc) return json({ error: sc.error, routers: sc.ids }, sc.status);
        if (sc.ids !== null && !sc.ids.length && !sc.router) return json({ n: 0, first: null, last: null, router: null, routers: [] });
        const [r] = await query(env, "SELECT count(*), min(day), max(day) FROM days WHERE 1 = 1" + sc.where, sc.args);
        return json({ n: Number(r?.[0] || 0), first: r?.[1] || null, last: r?.[2] || null, router: sc.router, routers: sc.ids || [] });
      }
      if (u.pathname === "/lt/days") {
        const from = u.searchParams.get("from") || "";
        if (!/^\d{4}-\d{2}-\d{2}$/.test(from)) return json({ error: "from=YYYY-MM-DD" }, 400);
        const sc = await scope(env, u);
        if ("error" in sc) return json({ error: sc.error, routers: sc.ids }, sc.status);
        if (sc.ids !== null && !sc.ids.length && !sc.router) return json({ days: {}, out: [] });
        const days: Record<string, unknown> = {}, out: unknown[] = [];
        for (const [day, j] of await query(env, "SELECT day, j FROM days WHERE day >= ?" + sc.where + " ORDER BY day LIMIT 400", [from, ...sc.args])) {
          try { const d = JSON.parse(j as string); if (Array.isArray(d.out)) out.push(...d.out); delete d.out; days[day as string] = d; } catch { /* skip a bad row */ }
        }
        return json({ days, out });
      }
      return json({ error: "not found" }, 404);
    } catch (e) {
      // the details (database host, Turso's own message) go to the Worker's log, not the browser
      console.error(e);
      return json({ error: "upstream error" }, 502);
    }
  },
};
