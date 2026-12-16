# Cloud sync

The router normally keeps 35 days of Insights. A USB drive can hold a year locally. Cloud sync sends copies to places you choose: a database
for longer history, a webhook for your own tools, or a Prometheus scrape. Nothing leaves the
router until you add a destination. Each destination has its own **privacy level**, schedule and
queue. A slow or broken destination never holds the others back.

Set it up in **Settings → Recording & history → Cloud sync → Destinations**, or with `lookout sync`.

Use the switch beside a saved destination to turn it on or off immediately. Turning it on
saves the current form, including the data sharing level. For a database, lookout checks
the connection first and asks before upgrading older tables. Turning it off keeps unfinished
edits in the form. Use **Save changes** to edit a destination without switching it on or off.

## HTTPS client

Under **Cloud sync → Advanced**, choose the HTTPS client for all databases and webhooks on
this router. The choice saves immediately, independently of the destination form. The page
shows which client the next HTTPS request will use.

- **Automatic** (default) uses curl with HTTPS support when available, otherwise OpenSSL.
- **curl** requires an HTTPS-capable `curl`. You can use Turso without installing `openssl-util`.
- **OpenSSL** uses `openssl s_client`, provided by `openssl-util` on OpenWrt.

If OpenSSL is missing on OpenWrt, select **OpenSSL** and click **Install and use OpenSSL**.
The router installs `openssl-util` and checks it before switching. The same option is
available for curl. If installation fails, the previous choice stays in effect. On firmware
without a supported package manager, only installed clients are available.
This choice also applies to connection tests, database setup and history reads. Local HTTP
and Prometheus are unchanged.

## Privacy levels

The level decides which tables, and which parts of them, go to a destination. The page calls
them **Totals only** (`totals`), **Per device** (`devices`) and **Per device and sites** (`full`).
New destinations start at `totals`. `aggregate` is an older name for `totals` and is still accepted.

| Table (columns) | `totals` | `devices` | `full` |
| --- | --- | --- | --- |
| `router` (ts, wan_rx, wan_tx, cpu, mem, conns, clients) | sent | sent | sent |
| `events` (ts, mac, kind, text) | router events only (`mac = "router"`), with MAC and IP addresses in the text replaced by `<mac>` and `<ip>` | all events | all events |
| `days` (day, v, j, ts): one finished day | network-wide figures only: `p pn pl i ia rx tx out` plus `apps` (seconds per app, summed over all devices) | adds `dev` (per-device figures) | the day record unchanged, with `geo` (server countries and networks) |
| `devices` (mac, name, host, ip, first_seen, last_seen) | not sent | sent | sent |
| `traffic` (ts, mac, down, up, sig) | not sent | sent | sent |
| `dns` (ts, mac, ip, domain, app) | not sent | not sent | sent |
| `flows` (ts, mac, ip, dst, proto, port, bytes) | not sent | not sent | sent |

In short:

- **`totals`** sends no MAC address, LAN address, device or host name, Wi-Fi name or domain. The
  tests (`tests/unit/sinks_test.lua`) check this for both sink formats and for the preview.
- **`devices`** adds who is on the network and how much each device moves. It sends no sites and
  no connection destinations.
- **`full`** adds every name each device looked up, its connections and server locations. It
  needs **per-device site lists** to be on (Settings → Recording & history). The one exception is the sink
  moved from `turso.env` (below), which keeps `full` because that is what it already sent.

`/metrics` is always `totals`, whatever its level says.

The page's **Data preview** section shows real rows from this router (up to three
rows per table from the last minute), filtered for the level you pick, the tables that are
never sent at that level, and the raw batch as the destination will receive it.

## Volume

The page shows megabytes per day for each level. After an hour of running it is measured from
what this router actually recorded (scaled to 24 hours). On a new install it is estimated from
the number of devices. The estimates for an hourly schedule:

| Devices | `totals` | `devices` | `full` |
| --- | --- | --- | --- |
| 8 | 0.07 MB, ~1,400 rows | 0.4 MB, ~7,000 rows | 1.6 MB, ~21,000 rows |
| 25 | 0.07 MB, ~1,400 rows | 1.1 MB, ~19,000 rows | 4.9 MB, ~64,000 rows |

Webhook bodies are about 10 % larger than libSQL batches.

## Destinations

The config lives in `/etc/config/lookout` on package installs (UCI) and in `<base>/lookout.conf`
on standalone installs, in the same syntax:

```
config sync 'sync'
	option https_client 'auto'         # auto | curl | openssl
	option queue_mb '4'               # rows kept in memory for destinations that are behind
	option queue_persist '0'          # 1: outboxes on flash (survive a reboot; more writes)
	option history_source 'auto'      # auto | router | worker | off (below)

config sink 'turso'
	option id 'turso'
	option label 'Turso'              # the name the page and `lookout sync` show
	option type 'libsql'              # libsql | webhook | metrics
	option enabled '1'
	option url 'libsql://my-db.turso.io'
	option token_file '/etc/lookout/sink-turso.token'
	option level 'totals'             # totals | devices | full
	option interval '3600'            # seconds between sends, 60 to 86400
```

The section name is the id: letters, digits and `_`, up to 24 characters. The page makes it from
the label and shows it only under Advanced. Without a `label`, a destination is called Turso (a
`*.turso.io` address), Database, Webhook or Prometheus metrics. Secrets live in files
of mode 600 (`/etc/lookout/sink-<id>.token`, or `<data>/sink-<id>.token` on a standalone install).
The page and `lookout sync` write them; no answer from the router ever contains one.

Paste a `turso://`, `libsql://` or `https://` database URL directly. Lookout connects over HTTPS for all three. Use `https://` for webhooks. Plain `http://` is accepted only for addresses on
your own network (RFC 1918, loopback, link-local, `.lan`, `.local`, `.home.arpa`, `.internal`).

### libSQL: Turso or your own server

`type libsql` writes to [Turso](https://turso.tech) or a self-hosted libSQL server (`sqld`) over
its HTTP API (`/v2/pipeline`), with the token as a bearer token. The tables are the ones the
hosted history Worker reads (`worker/`), so the same database serves both.

- **Test connection** runs `SELECT 1` and looks at the tables: none yet (created on save), the
  old layout (no `router` column), or current.
- On save, missing tables are created. A database in the old layout is upgraded in one
  transaction, only after you confirm that you exported it (`sync_migrate`).
- Batches are `INSERT ... ON CONFLICT` statements, 300 rows per statement, sent by
  `turso-send.sh` in the background.

### Webhook

`type webhook` POSTs each batch as one JSON document:

```json
{
  "router_id": "home",
  "schema": 1,
  "seq": 1796488866000,
  "sent_at": 1796488866,
  "level": "totals",
  "tables": {
    "router": { "cols": ["ts", "wan_rx", "wan_tx", "cpu", "mem", "conns", "clients"],
                "rows": [[1796488860, 128000000, 4480000, 30.4, 55.1, 26, 6]] },
    "days":   { "cols": ["day", "v", "j", "ts"],
                "rows": [["2026-12-04", 1, { "rx": 81000, "apps": { "YouTube": 3640 } }, 1796488850]] }
  }
}
```

`seq` increases with every batch. `sent_at` is when the batch was queued for this destination.
`null` stands for a missing value. Headers:

| Header | Value |
| --- | --- |
| `X-Lookout-Timestamp` | unix seconds when this attempt was sent |
| `X-Lookout-Signature` | `sha256=` + hex HMAC-SHA256 of `<timestamp>.<body>` with the shared secret |
| `X-Lookout-Router` | the router id |
| `X-Lookout-Seq` | the batch's `seq` |
| your extra header | optional, one `Name: value` (for example `Authorization: Bearer ...`) |

A receiver should recompute the signature over the raw body, compare it in constant time and
refuse timestamps more than 5 minutes from its own clock (replays):

```python
import hmac, hashlib, time

def verify(secret: bytes, headers, body: bytes, window=300) -> bool:
    ts = headers.get("X-Lookout-Timestamp", "")
    if not ts.isdigit() or abs(time.time() - int(ts)) > window:
        return False
    want = "sha256=" + hmac.new(secret, ts.encode() + b"." + body, hashlib.sha256).hexdigest()
    return hmac.compare_digest(want, headers.get("X-Lookout-Signature", ""))
```

`dev/webhook-receiver.py` is a complete receiver built on this (the tests use it).

Answers: any 2xx is success. 408, 429, 5xx and network errors keep the batch and retry with
backoff. Any other 4xx is retried twice more, then the batch moves to `bad/` in the outbox and the
error is shown. Use **Test connection** to send a signed empty batch (`tables: {}`).

### Prometheus (`/metrics`)

`type metrics` lets Prometheus scrape the router. lookout makes a random token on save and shows
it once. The endpoint is `GET /api/x?op=metrics` with `Authorization: Bearer <token>`; the
dashboard's sign-in cookie does not work there. Without an enabled metrics destination it answers
404. **Test connection** shows the scrape config:

```yaml
scrape_configs:
  - job_name: lookout
    metrics_path: /api/x
    params: { op: [metrics] }
    authorization: { credentials_file: /etc/prometheus/lookout.token }
    static_configs:
      - targets: ['192.168.1.1:8080']
```

Series (text format 0.0.4): `lookout_up`, `lookout_info{router,model,firmware,version}`,
`lookout_state_age_seconds`, `lookout_cpu_percent`, `lookout_load1`,
`lookout_memory_{total,available}_bytes`, `lookout_uptime_seconds`,
`lookout_connections{,_max}`, `lookout_wan_up`, `lookout_wan_{receive,transmit}_bits_per_second`,
`lookout_wan_{receive,transmit}_bytes_today`, `lookout_latency_milliseconds{target}`,
`lookout_clients`, `lookout_clients_by_link{link}`,
`lookout_radio_{stations,channel,txpower_dbm}{radio,band}`, `lookout_collector_rss_bytes`,
`lookout_written_today_bytes`, `lookout_data_bytes`, and per destination
`lookout_sync_{queued_rows,queued_batches,dropped_rows_total,last_success_timestamp_seconds,failing}{sink,type}`.
No label carries a MAC, IP address, device or host name, SSID or domain.

## The queue

The collector puts every row in one queue in memory. Each destination has its own cursor into it:

1. When rows pile up (2,000) or a destination's interval comes round, the rows after its cursor
   are filtered for its level, written to its outbox (`<run>/q-<id>/`) and its sender starts.
2. A destination whose outbox holds 16 MB takes nothing more until it drains, so the others keep
   going.
3. Batches every destination has taken leave the queue. Above `queue_mb` the oldest are dropped;
   the page and `lookout sync` show the count, and the health item `sync_backlog` appears.
4. After a failed send the next try waits 1 minute, doubling up to 1 hour, ±20 %.
5. Lowering a destination's level deletes the batches still in its outbox that were written at
   the higher level; they are never sent. The outbox's `level` file records the highest level
   it holds (no file: `full`).

The collector writes `<run>/sync.json` every minute: each destination's status, the row and byte
counts per table since it started, and the preview sample.

## Older days in Insights and the map

Choose **Settings → Recording & history → Storage → Change**, select a USB drive and choose **12 months** for 365 days of local history. Insights and the map can read both long ranges without a database. With 90 days saved locally, the 3-month range also works without one.

With `history_source auto` (the default), Insights and the map can read longer ranges
**through the router** from the first enabled libSQL destination (`op=history_hello`,
`op=history&from=YYYY-MM-DD`; answers cached for an hour). This works on the router's own address;
no Worker is needed. If the router has none, the page tries the hosted Worker at `/lt/` on the
dashboard's Cloudflare address. `worker` uses only the Worker, `off` neither. Routers on the light
tier skip the read-back.

## Moving from `turso.env`

Earlier versions read `TURSO_URL` and `TURSO_TOKEN` from `<data>/turso.env`. On its first start
the collector moves that to a destination:

```
config sink 'turso'
	option id 'turso'
	option label 'Turso'
	option type 'libsql'
	option enabled '1'
	option url '<TURSO_URL>'
	option token_file '<data>/turso.env'
	option level 'full'
	option interval '3600'
	option migrated_from 'turso.env'
```

The token stays where it was. The destination keeps level `full`, the old outbox `<run>/q`, the
old file names, the old layout file and the old `turso-send.sh` command line, so the database
receives **exactly the same batches**: `tests/unit/sinks_test.lua` runs the Airtel golden
recording with the moved config and compares every queued batch byte for byte. Until the move
happens (or when it can't write the config) `turso.env` is read as that same destination.
`lookout sync migrate --dry-run` shows what it would write.

## `lookout sync`

```
lookout sync [status]                    every destination: level, schedule, queue, last upload, errors
lookout sync test [ID]                   connect and check the tables (or send a signed empty batch)
lookout sync preview [ID] [--level L]    exactly what would be sent, with sample rows
lookout sync estimate [ID]               rows and MB per day at each level
lookout sync migrate [--dry-run]         move turso.env into the config now
lookout sync upgrade [ID] [--yes]        upgrade an old-layout database (export it first)
```
