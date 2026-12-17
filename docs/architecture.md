# How lookout works

```
 browser ──HTTP──▶ uhttpd (or tcpsvd + httpd.lua) ──┬──▶ www/      the UI: plain HTML and JS, no build step
                    as the lookout user              └──▶ api.lua ──reads──▶ /tmp/lookout/state.json
                                                                                     ▲
 lookoutd.lua (one long-running process, root) ──────────────────────────────────────┘
   probes: counters, Wi-Fi stations, conntrack, DNS log, neighbours, leases, bridge ports, pstore
   ──▶ history in the data folder (hist.json, days/*.json)   ──▶ optional cloud queue
```

| Path | Role |
|---|---|
| `router/lookoutd.lua` | The collector: one 2 s cycle (10 s when nobody is watching), history, events, `state.json` (schema v2, [schema.md](schema.md)). |
| `router/lib/lookout/` | `sys.lua` (the only module that touches the OS, including the monotonic `/proc/uptime` clock and strict HTTP framing), `uci.lua` (pure UCI and `/proc/net/route` parsers), `util.lua` (endianness-aware decoding, counter-wrap deltas, RFC 4291 IPv6 normalization), `probes/` (read the system, IEEE 802.11 through 6 GHz / Wi-Fi 7), `analytics/` (keep the state), `doctor.lua` (what works on this router), `profiles/` (the registry), `vendor/` (vendor-firmware code), `spool.lua` + `actions.lua` (requests from the unprivileged web server, run by the collector). |
| `router/cli.lua` | The `lookout` command. |
| `router/api.lua` | The JSON API behind the access key (resolves IPv4, IPv6, and IPv4-mapped IPv6 viewers). |
| `router/www/` | The UI: fully offline system fonts, zero external CDN/font requests. `icons.js` holds the app and provider logos. |
| `packaging/` | The OpenWrt packages (`lookout`, `luci-app-lookout`) and the standalone install scripts. |
| `worker/` | The optional history Worker (deploy your own). |
| `dev/` | Mock server, test runner, package builds, fixture tools. |

Light on the router: about 4 MB of memory for the collector and under 2 % of one core with the
dashboard open; history is written every 30 minutes and on a clean stop.

## Data kept on the router

| Data | Kept |
|---|---|
| Graphs, 1 hour / 1 day / 1 week / 1 month | 60 × 1 min / 144 × 10 min / 168 × 1 h / 120 × 6 h |
| Daily usage per device (Logs) | 31 days by default, up to 365 on USB |
| Per-device 24-hour chart | 24 hours |
| Events | last 400 |
| Crash records | last 10 |
| Insights and data map, per day | 35 days by default, up to a year on USB or with [cloud sync](cloud-sync.md) |
| Live connections | last 80, in RAM |

## Install details

- **Package:** `/usr/bin/lookout` wraps `cli.lua`; settings in `/etc/config/lookout` (UCI) and
  `/etc/lookout/`, both kept across a sysupgrade; history in `/srv/lookout` by default. uhttpd
  serves the dashboard on the LAN address, port 8080 or the next free one.
  Build the packages yourself with `dev/build-packages.sh` (OpenWrt SDK in Docker).
- **Standalone install:** the unpacked folder is lookout's home: program, settings in
  `lookout.conf` (same syntax as the UCI file), history. A block in `/etc/rc.local` starts it at
  boot. It uses uhttpd if the firmware has it, else busybox `tcpsvd` with `httpd.lua`. `./lookout`
  in that folder is the same command as on a package install.

## Security

- LAN only by default; the WAN is never chosen for you. For remote access see [remote-access.md](remote-access.md).
- Sign-in is a POST that sets an `HttpOnly; SameSite=Strict` cookie; page scripts never see the
  key. Every write needs a JSON body or an `X-Lookout` header, which a page on another site cannot
  send. A wrong key costs a second.
- The web server runs as the unprivileged `lookout` user; privileged actions go through a fixed
  list run by the collector.
- Secrets (access key, setup code, tokens) are mode-600 files on the router and never part of a
  bundle, a report or this repository.
- Everyone with the access key sees everything; there is one role in this release.

Back to the [README](../README.md); the dashboard page by page: [features.md](features.md).
