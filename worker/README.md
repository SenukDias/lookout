# lookout history Worker (deploy your own)

An optional Cloudflare Worker that reads lookout's daily summaries back from your Turso (libSQL)
database for the 3- and 12-month ranges in Insights and the map. A year of local USB history
works without a Worker. Consider the Worker if:

- lookout's cloud sync uploads to a Turso database (each finished day becomes a row in `days`), and
- you open the dashboard through a hostname on Cloudflare, behind Cloudflare Access (see
  [docs/remote-access.md](../docs/remote-access.md)).

The Worker answers two paths on that hostname, and nothing else:

| Path | Answer |
|---|---|
| `GET /lt/hello` | `{ n, first, last, router, routers }`: how many days are stored, the first and last, which router id is served and which ones exist |
| `GET /lt/days?from=YYYY-MM-DD` | `{ days: { "YYYY-MM-DD": <day> }, out: [outages] }`, at most 400 days |

It checks the Cloudflare Access token on every request (signature, audience, issuer, expiry), on
top of Access itself, and it refuses to answer at all until `ACCESS_TEAM` and `ACCESS_AUD` are set.

## What you need

- A Cloudflare account with the dashboard's hostname on it (for example `dash.example.com` in the
  zone `example.com`), published through a Cloudflare Tunnel.
- A Cloudflare Access application covering that hostname. From it: the **team domain**
  (`<team>.cloudflareaccess.com`) and the **Application Audience (AUD) tag** (Access → Applications
  → your app → Overview).
- The Turso database URL and a **read-only** token for it (`turso db tokens create <db> --read-only`).
  The Worker only runs `SELECT`.

## Deploy with Wrangler

```sh
cd worker
npm install --no-save wrangler@4
```

Edit `wrangler.jsonc` and replace the example values:

| Key | Example | Your value |
|---|---|---|
| `routes[0].pattern` | `dash.example.com/lt/*` | your dashboard hostname + `/lt/*` |
| `routes[0].zone_name` | `example.com` | its zone |
| `vars.ACCESS_TEAM` | `your-team.cloudflareaccess.com` | your team domain |
| `vars.ACCESS_AUD` | `your-access-aud-tag` | the AUD tag |
| `vars.LOOKOUT_ROUTER` | empty | optional, see below |

Then set the two secrets (they are stored by Cloudflare, never in a file here) and deploy:

```sh
npx wrangler login
npx wrangler secret put TURSO_URL      # libsql://<db>-<org>.turso.io
npx wrangler secret put TURSO_TOKEN    # the read-only token
npx wrangler deploy
```

If you would rather not edit `wrangler.jsonc` (to keep `git pull` clean), copy it to
`wrangler.local.jsonc`, edit the copy, and deploy with `npx wrangler deploy -c wrangler.local.jsonc`.
`*.local.jsonc` is ignored by git.

Check it: open `https://dash.example.com/lt/hello` in a browser that is signed in to Access. It
should show the number of days stored. Without the Access sign-in it answers 403; with the
example values still in place it answers 500 and says so.

## Deploy with the `cf` CLI

`cloudflare.config.ts` is the same Worker for Cloudflare's newer `cf` CLI (pre-release). It
takes every value from the environment:

```sh
cd worker && npm install
printf 'TURSO_URL=libsql://...\nTURSO_TOKEN=...\n' > ../secrets/worker.env   # ../secrets/ is not in git
LOOKOUT_HOST=dash.example.com LOOKOUT_ZONE=example.com \
LOOKOUT_ACCESS_TEAM=your-team.cloudflareaccess.com LOOKOUT_ACCESS_AUD=<AUD tag> \
npm run deploy
```

## Several routers, one database

Uploads from lookout versions with the multi-router layout carry a `router` column, so several
routers can share one database.
`LOOKOUT_ROUTER` picks the router this Worker serves. When it is empty and the database holds
exactly one router, that one is used; with several and no choice, the Worker answers 409 with the
list of ids (`/lt/hello` shows them). Rows uploaded before the column existed are served whole.

## Remove it

```sh
npx wrangler delete lookout-history
```

The dashboard can still use local history and any database read through the router.
