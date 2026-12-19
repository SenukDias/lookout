# lookout state schema

**Version: schema 2** (introduced in phase 3 of `docs/plan-generic-openwrt.md`, 2026-12-07).

`lookoutd.lua` writes this document to `<run_dir>/state.json` every cycle (one-shot mode prints
it on stdout). `api.lua` serves it on `GET /api?op=state`, with `you` added. For one release
`op=state&v=1` serves the old schema 1 document, built from this one (`lib/lookout/v1.lua`).

- JSON Schema: [`docs/schema/state.v2.schema.json`](schema/state.v2.schema.json) (draft 2020-12).
- Produced by `lib/lookout/normalize.lua`; `caps` comes from the doctor report through
  `caps.reduce` (`lib/lookout/caps.lua`), nothing else decides it.
- Validated in the tests (`tests/unit/schema_test.lua`, validator `tests/lib/jsonschema.lua`)
  against the golden v2 documents (`tests/golden/airtel-v2/`) and lookoutd runs on every generic
  fixture; `dev/check-schema.py` (run by `dev/test.sh`) checks the same plus `dev/fixture.json`
  and `dev/mock.py`'s output.

## Deviations from the plan

What phase 3 shipped differs from plan sections 4, 5 and 16.3 in these points. Phases 6 to 8
should read this list rather than assume the plan text. Items marked **Resolved** were closed
when phases 3, 4 and 5 were integrated (see "Integration notes" in `docs/dev-notes.md`).

**Schema (section 5)**

1. `sync` keeps the v1 shape `{ on, queued, last_ok, err }`. The plan's example shows
   `sync: { sinks: [] }` (section 17.5), but its field table lists `sync` as unchanged; sinks
   arrive with phase 8.
2. `setup` has `topology` and `tier` only. `setup.state` (`complete`, ...) needs the onboarding
   wizard (phase 7) and is absent until then (the schema already lists its values).
3. `health` is `[]` unless the storage layer (phase 8, `store.lua`) has something to say:
   `storage_missing` (error: the USB stick holding history is gone, history goes to RAM) and
   `write_budget` (warn: more than the daily write budget written). The rest arrives with phase 7.
4. **Resolved.** `wans[]` is emitted when the net probe sees more than one WAN (`net_ubus`);
   `wan` is the primary one, and both share the schema's `wan` definition. `wan.kind` and
   `wan.gateway` are filled when the probe knows them.
5. **Resolved (phase 8).** `caps.flow_bytes.coverage_pct` is measured every 5 minutes
   (`analytics/coverage.lua`: growth of conntrack bytes on internet-bound connections against
   growth of the WAN counters over the same scans; a window where the WAN moved less than 5 MB is
   skipped). `ok` is true only at 90 % or more; then top-level `app_bytes`, `devices[].app_bytes`
   and `rate_src: "flows"` appear. Below that `why` is `partial_coverage` (30–89 %),
   `low_coverage` or `acct_off` (`nf_conntrack_acct` off); before the first measurement it stays
   the offload reason or `not_measured`. A profile whose quirks say the counters are stale
   (`flow_bytes = false`, Airtel) is never measured and keeps `why: "hw_fastpath"`.
6. **Resolved** where a bridge FDB exists. Devices that are not Wi-Fi stations of this router
   come from the neighbour table. With `hosts_fdb`, one on a wired bridge port is
   `link = { type: "wired", port }`, with the port's rates (`rate_src: "port"`) when it is alone
   on the port, and `caps.wired_hosts.src` ends in `+fdb`. Without an FDB (Airtel) the type is
   still `"unknown"` with no rate, and a MAC seen on this router's Wi-Fi in the last 24 hours is
   not listed again. They are listed only when `caps.wired_hosts.ok`.
7. `caps.mdns`, `caps.ipv6` carry a `src` too (`lookout`, `neigh`); the plan's example has none.
8. Fields added beyond the plan's example: `router.storage[].used_bytes`,
   `router.openwrt`, `router.target`, `devices[].link.channel` (the plan has the channel on
   radios only), `radios[].bss[].stations`.
9. Radios read with `iw` have no `phy`, `noise_dbm`, `standard` or `wifi_tx_bps`: unknown, so
   absent. `bss[].hidden` is absent likewise. (`wifi_hostapd`, phase 5, fills `phy`, `noise_dbm`,
   `standard` and `hidden`; `radios[].id` is then the OpenWrt radio name, `radio0`.)
10. `wan.since`, `wan.proto`, `wan.phys_ifname`, `wan.ip6`, `wan.prefix6` are absent on Airtel
    (`net_proc` cannot tell). **Resolved** on stock OpenWrt: `net_ubus` fills them.
11. `dns.today.queries` still counts A queries only, as v1 did (AAAA and other types are seen but
    not counted), so v1 built from v2 stays byte-identical.
12. `router.cpu_pct` is an integer percentage, as in v1 (`load1` is a number with two decimals).

**Probe interface (section 4)**

13. `ctx` is `{ cfg, vcall, vendor, base, scriptenv, probes }`. There is no `ctx.sys`: modules
    `require "lookout.sys"` themselves (plan section 2 keeps OS access in one module, and replay
    is switched there).
14. `dns_p:poll()` event kinds are `query | answer | cname | blocked | failed | forwarded | other`.
    `cached` is a boolean on `answer`/`cname`/`failed` events (a cached reply is still an
    answer), not a kind of its own. `other` covers lines lookout does not use.
15. `dns_p:seed()` is an extra method: the last part of the existing log, read once at start-up so
    the domain -> IP map is warm (the v1 collector did this).
16. `hosts_p:neighbours{ family, ifname }` takes an optional filter; without one it returns every
    family on every interface as the plan says. **Resolved:** `hosts_p:ports()` is `hosts_fdb`'s
    map (composed in by `caps.select`), still `nil, "no_fdb"` without a bridge FDB.
17. Not every probe method is wrapped in `pcall` by the main loop yet; `detect` is (in
    `caps.select`), and the main `step()` is as a whole.
18. Vendor modules keep their phase 1 interface `init(ctx)`, `tick(t)`, `state()`,
    `firmware()`; `vendor.<cap>` in the state is `state()` of the module whose `cap` is that
    name. The plan's `vendor:tick(t, sample) -> { [name] = table }` was not needed.
19. Probe selection: when no candidate scores above 0 the domain's fallback module is used anyway
    (`caps.FALLBACK`), so the analytics always have an object; the doctor reports the domain
    unavailable with the fallback's own reason. `caps.select` is the only selector (phase 5's
    `probes/select.lua` was folded into it); optional domains (`leases`, `ports`, `dns_setup`,
    `storage`) have no fallback, and a profile can pin a domain to `"none"`.

**Doctor (section 16.3)**

20. There is no 200 ms timing loop: `tier` comes from RAM and CPU count only
    (`full` >= 256 MB and >= 2 CPUs, `standard` >= 128 MB, else `light`).
21. Checks not implemented yet: `storage.*` (the storage step), `server.*` (uhttpd / tcpsvd),
    `dns.clients` (whether every client uses the router for DNS). `sys.runtime` checks only for
    CA certificates.
22. `doctor.json` is written to the run dir at start-up and every 300 s, but not in one-shot or
    replay runs (the golden files pin every file the collector writes; the report is pinned
    separately as `tests/golden/airtel-v2/doctor.json`).
23. `caps.capture` is `true` on Airtel: the real capture (2026-12-07) found `/usr/sbin/tcpdump`, so
    the packet-capture action the pre-refactor dashboard always offered stays available. (Phase 3
    had it `false` because the synthetic fixture lacked the file.) Fixes with a package command
    show none on vendor firmware ("This firmware cannot install packages.").

**Files and process**

24. **Resolved.** The JSON Schema file is `docs/schema/state.v2.schema.json` as the plan names
    it, and it is the only one: phase 4's stricter `docs/schema/state-v2.json` was merged into it
    and deleted.
25. **Resolved.** The dashboard reads v2 through `www/model.js` (phase 4).

**Added at integration**

26. `features` (top level): `{ per_device_domains: bool, performance?: bool }`, the run-time switches, set with
    `POST op=features` (authenticated like the other writes) and applied on the next tick.
27. `segments[].role` is one of `lan`, `guest`, `vpn`, `uplink`, `other`; probe roles outside
    that set (a firewall zone name) are reported as `other`.
28. `adblock` is not required by the JSON Schema. lookoutd always writes it, but
    `dev/mock.py --no-adblock` (and future ad blockers lookout cannot drive) leave it out.

## Conventions

- `schema` is an integer. Adding a field does not change it. Renaming or removing a field, or
  changing its meaning or unit, does.
- **Units are in the name:** `_bps` bits per second, `_bytes`, `_ms`, `_s`, `_dbm`, `_mhz`,
  `_pct` (0 to 100), `_c` (degrees Celsius), `_mbps` (megabits per second, only in sparkline and
  history series kept compact). Times named `ts`, `since`, `first_seen`, `last_seen`, `updated`,
  `checked`, `last_ok` are Unix seconds, UTC, integers.
- **Unknown is `null` or absent, never `0` or `""`.** Consumers treat both the same. `0` is a
  measured zero. (The collector writes absent: Lua has no `null` inside tables.)
- MAC addresses are lower-case, colon-separated. A device's identity is its MAC.
- Bands are the strings `"2.4"`, `"5"`, `"6"`.
- Lua encodes an empty table as `[]` (luci.jsonc). Consumers must accept `[]` and `{}` for any
  collection; `vendor` on a router without vendor modules is `[]`.
- Direction is from the device's point of view: `down_bps` is toward the device. For the WAN,
  `down` is from the internet.
- Compact tuple arrays (history series, events, feed, flows, app counts) keep the v1 layout to
  save bytes; each is documented below.
- Key order carries no meaning.

## Top-level keys

Emitted by the collector, in no particular order:

`schema`, `ts`, `interval_s`, `caps`, `router`, `wan`, `lan`, `radios`, `devices`, `offline`,
`wifi_health`, `dns`, `adblock`, `feed`, `history`, `days`, `events`, `sync`, `setup`,
`health`, `vendor`, `features`, and `wans` when there is more than one WAN. `api.lua` adds `you`.

| Field | Type | Meaning | v1 name |
|---|---|---|---|
| `schema` | int | 2. | `v` (1) |
| `ts` | int | When the document was built. | `ts` |
| `interval_s` | number | Sampling interval in effect (2 with a viewer, 10 idle by default). | new |
| `you` | object | `{ ip, mac }` of the requesting client; added by `api.lua`, `mac` absent when not in the ARP table. | `you` (IP string) |
| `caps` | object | What works on this router, see below. | new |
| `router` | object | The router itself. | `router` |
| `wan` | object | The internet connection (the primary one). | `wan` |
| `wans` | array | Every WAN, primary first, same shape as `wan`; only with more than one. | new |
| `features` | object | Run-time switches: `{ per_device_domains, performance? }`. Performance defaults on. | new |
| `uplink` | object | Access point only: the link to the main router (see "Access point"). Absent on a router. | new |
| `lookouts` | array | The other lookouts found on this network (see "Other lookouts"). `[]` when none; absent when finding them is switched off. | new |
| `lookouts_more` | integer | How many more lookouts answered in the last 10 minutes than `lookouts` holds (16). Absent when none. | new |
| `lookouts_unlisted` | array | The latest of those (at most 8), so the owner can confirm a real one into the list (see "Other lookouts"). Absent when none. | new |
| `lookouts_missing` | array | Boxes the owner confirmed that are not in `lookouts` (see "Other lookouts"). Absent when none. | new |
| `nodes` | array | The boxes of this network: this one, the confirmed lookouts and the access points the owner named (see "Access points"). Absent when there are none of those. | new |
| `vpn` | object | The VPN connections single devices can be sent through (see "VPN"). Present only while `caps.vpn.ok`. | new |
| `lan` | object | `{ segments: [...] }`. | `router.lan_ip` |
| `radios` | array | Wi-Fi radios. | `radios` |
| `devices` | array | Devices online now. | `devices` (Wi-Fi only) |
| `offline` | array | Devices seen in the last 7 days, not online now. | `offline` |
| `wifi_health` | object | `{ retry_hist: { <band>: [7 ints] } }`. | `retry` |
| `dns` | object | DNS source and today's counters. | `dns` + top-level counters |
| `adblock` | object | Ad blocker state. | `adblock` + `ab` |
| `feed` | array | Recent connections. | `feed` |
| `history` | object | Traffic series and totals. | `hist` |
| `days` | array | Days with a per-day record (`YYYY-MM-DD`), oldest first; today last. | `days` |
| `events` | array | Recent events. | `events` |
| `sync` | object | Cloud sync status. | `sync` |
| `setup` | object | `{ topology, tier }`. | new |
| `health` | array | Always `[]` for now. | new |
| `vendor` | object | Per-profile extras, keyed by capability name. | `router.ssh` |

### `caps`

`caps.profile` is the profile id (`generic`, `airtel-aot5222zy`). `caps.vendor` lists the
vendor capability names present (`["ssh_guard", "reboot_log"]` on Airtel). Every other member is
a feature `{ ok, src?, why? }`: `ok` whether the feature has data on this router, `src` which
probe supplies it, `why` a machine-readable reason when `ok` is false (or when it works in a
degraded way). The doctor check each one comes from:

| Feature | From check | Extra fields | Typical `why` |
|---|---|---|---|
| `wifi` | `wifi.stations` | | `no_wifi_ifaces`, `iw_no_answer` |
| `wifi_retries` | `wifi.stations` (`retries`) | | `not_reported` |
| `wired_hosts` | `hosts.neigh` | | `no_proc_net_arp` |
| `host_rates` | `wifi.stations`, `hosts.ports` | `wired` (`"port"` or absent) | `no_rate_source` |
| `flows` | `flows.table` | | `conntrack_unreadable` |
| `flow_bytes` | `flows.offload` | `coverage_pct` (absent: not measured), `measured` (ts), `offload { software, hardware, wed }` | `hw_fastpath`, `not_measured`, `no_flows`, `partial_coverage`, `low_coverage`, `acct_off` |
| `dns` | `dns.source` | `all_clients` (absent: unknown; false: AdGuard sees only the router, or anonymises clients) | `no_dns_source`, `no_dnsmasq`, `logging_off`, `no_adguard`, `adguard_auth`, `querylog_off`, `adguard_not_on_53` |
| `dns_blocked` | `dns` and `adblock` | | `no_dns`, `no_adblock` |
| `adblock` | `adblock.engine` | `managed` (false: read-only, AdGuard Home) | `needs_dnsmasq`, `no_adguard` |
| `block` | `fw.block` | | `iptables_missing` |
| `capture` | `capture.tool` | | `tcpdump_missing` |
| `crash` | `crash.pstore` | | `no_pstore`, `pstore_not_mounted` (degraded) |
| `mdns` | `mdns.socket` | | `off` |
| `geo` | `geo.db` | | `geo_db_missing` |
| `sync` | `sync.config` | | `not_configured` |
| `ipv6` | `net.ipv6` | | `no_ipv6` |
| `aps` | (`nodes`) | | `ap_mode` (an access point's lookout never asks other access points). Present only with `nodes[]`. |
| `vpn` | (lookoutd: the firewall probe and the topology) | `flush` (only with `ok`: how a device's open connections are deleted when its path changes: `"proc"` through `/proc/net/nf_conntrack`, `"conntrack"` with the conntrack tool, `false` no way, so they may stay on the old path for a few minutes) | `needs_nftables` (the firewall is not nftables: vendor firmware, iptables), `ap_mode` (an access point), `marks_in_use` (another tool's rules use the packet-mark bits lookout needs, or a multi-WAN balancer is enabled and no connection exists yet). Present in every document lookoutd writes. |

### `router`

| Field | Type | Meaning | v1 name |
|---|---|---|---|
| `model`, `vendor`, `soc`, `kernel`, `hostname` | string | Board identity (profile strings on vendor firmware). | `model`, `soc` |
| `firmware` | string | Firmware version (vendor hook, else the OpenWrt release). | `fw` |
| `openwrt`, `target` | string | OpenWrt release and target, when OpenWrt. | new |
| `uptime_s` | int | | `uptime` |
| `cpu_pct` | int | CPU use over the last interval. | `cpu` |
| `load1` | number | 1-minute load average. | `load` (string) |
| `temp_c` | number | SoC temperature, when a thermal zone exists. | new |
| `mem_total_bytes`, `mem_avail_bytes` | int | | `mem_total`, `mem_avail` (kB) |
| `conntrack` | object | `{ count, max }` connection-tracking entries. | `conntrack`, `conntrack_max` |
| `cpu_hist`, `mem_hist` | number[] | Recent samples, percent. | `cpu_hist`, `mem_hist` |
| `storage[]` | array | `{ role: "data" \| "run", path, tier, total_bytes, used_bytes, free_bytes }`; `tier` from config (`flash`, `ram`, ...), absent when unknown. The `data` entry has `mode` (`flash` \| `usb` \| `ram`, phase 8 `store.lua`), `history_days` (the current daily usage limit) and `fallback: true` while a missing USB stick has sent history to RAM. | `flash`, `ramdisk` (kB) |
| `self` | object | `{ collector_rss_bytes, httpd_rss_bytes, data_bytes, run_bytes, written_today_bytes, write_budget_bytes }`. `written_today_bytes` counts writes that reach the storage (in RAM mode only the snapshots); `write_budget_bytes` is the daily budget (`storage.write_budget_mb`). | `nd { collector_kb, httpd_kb, data_kb, tmp_kb }` (rename-shim: v1 name) |

### `wan`

| Field | Type | Meaning | v1 name |
|---|---|---|---|
| `ifname` | string | Configured WAN interface. | `ifname` |
| `l3_ifname` | string | Interface carrying the IP (PPP device etc.). | new |
| `phys_ifname`, `proto`, `since`, `ip6`, `prefix6` | | Absent until `net_ubus` (phase 5). | new |
| `up` | bool | | new |
| `ip4`, `peer` | string | WAN address and the PPP peer / gateway. | `ip`, `peer` |
| `isp` | string | `isp_name` from config or profile; else detected: the `geo.bin` owner of the WAN's public IPv4, global IPv6 or delegated prefix, else a known IPv6 range, else the PPPoE login's domain. Absent when none matches. | hard-coded in the UI |
| `home_cc` | string | Home country, ISO 3166 alpha-2: config `home_cc`, else the `geo.bin` country of the WAN's public IPv4 address (not private or CGNAT), else of its global IPv6 address or delegated prefix; absent when unknown. The data map's "home". | hard-coded `IN` in the map |
| `down_bps`, `up_bps` | int | Current rate. | `down`, `up` (Mbps) |
| `today_rx_bytes`, `today_tx_bytes` | int | Since local midnight. | `today_rx`, `today_tx` |
| `spark_down_mbps` | number[] | Recent samples, Mbps. | `spark` |
| `latency_ms` | object | `{ cloudflare, google, isp }`; a member is absent when the ping failed. | `lat { cf, g, isp }` |

### Access point (`setup.topology = "ap"`)

A box whose default route leaves through its LAN side: another router has the internet link,
hands out addresses and answers DNS. The document keeps its shape; these parts change:

- `uplink`: `{ ifname, counted, bridge, ip4, gateway_ip4, gateway_mac, latency_ms, shared? }`. `ifname` is
  the bridge port that leads to the main router, found from the main router's MAC in the
  bridge's table (or `config interface` with `role 'uplink'`); `null` until it is known.
  `counted` says where the byte figures come from: `"port"` (that port: received = down), or
  `"wifi"` when no port is known (the Wi-Fi interfaces, so wired devices are left out).
  `shared: true` when that port is the box's only wired interface (no switch that shows each
  port): its own cabled devices are behind it as well.
- Bridge mode (`uplink.kind = "bridge"`): a modem that passes the internet line through to another
  router (vendor firmware with no default route, whose internet-side device is a port of the LAN
  bridge: profile `wan_bridge` patterns). `uplink.ifname` is that port and `counted` is `"port"`:
  `wan` is then the whole home's internet traffic. It has no route out, so it pings nothing
  beyond the LAN (`latency_ms` null), and `gateway_ip4` is there only when `option gateway`
  names the router. The checks `wan.detect` and `wan.counters` say `bridge_mode`.
- `wan`: only the figures. `down_bps`, `up_bps`, `today_*`, `spark_down_mbps` and `history` are
  what passed through this access point, not internet traffic; `latency_ms.isp` is the ping to
  the main router. `ifname`, `ip4`, `up`, `peer`, `proto`, `kind` and `gateway` are absent.
- `caps`: `flows`, `flow_bytes`, `dns`, `dns_blocked`, `adblock`, `block` and `geo` are
  `{ ok: false, why: "ap_mode" }` whatever this box could read: they belong to the main router.
- `devices[]`: the main router is not listed. A host behind the uplink port has
  `link: { type: "wired", port, via: "uplink" }`: it is connected to the main router (or beyond),
  not to this box, and has no rate. With `uplink.shared` it may also be on a cable of this box.
  When the way to the main router is a Wi-Fi link, such a host is `{ type: "unknown", via: "uplink" }`.
  A bridge only learns addresses of hosts that talk to it, so on an access point most devices have
  no `ip4` or `host` yet.
- Outages (`ins.json`): cause `"uplink"` when the main router stopped answering too, `"noinet"`
  when it still answers. No `"line"` cause: there is no line here. An access point that has not
  reached the internet since it started (a management network with no way out) records no
  `"noinet"` outage.

### Other lookouts (`lookouts`)

A home with a router and access points can run lookout on each. Every node finds the others on
its LAN segments (never a guest network, never the internet side) and lists them here, so the
dashboard can link to them. Nothing else is shared in this version: each node keeps its own
data and its own sign-in.

- `lookouts[]`: `{ id, name, model?, mode, url, last_seen, found, same_id?, confirmed?, confirmed_addr? }`, at most
  16, an access point's main router first, the ones not heard for 10 minutes last, then by name.
  - `id`: the other node's own random id, 16 to 32 hex digits. Stable across restarts and
    upgrades. Not a secret, and not proof of anything: a device can repeat another node's id.
  - `name`, `model`: as that node gave them, after this node checked type, length (64 bytes) and
    alphabet: no control characters, no `<`, `>`, `"`, backtick or backslash, no character that
    cannot be seen or that reorders the line, none drawn as a space or as nothing (U+00A0,
    U+2000..200A, U+202F, U+205F, U+3000, Hangul fillers, the Braille blank, tag characters), no
    space at either end, no more than two combining marks in a row, and at least one letter or
    digit. Show them as text. Names are not unique: show the address beside them.
  - `mode`: `"router"` or `"ap"`.
  - `url`: `http://<IPv4>:<port><path>`. This node builds it from the address the answer came
    from (a private address, always inside one of its own LAN segments, written without leading
    zeros), the port and the path; the other node cannot put a host name or another address in it.
  - `last_seen`: Unix seconds of its last answer. A node not heard for a day is dropped; the
    dashboard shows the time for one not heard in the last 10 minutes.
  - `found`: `"gateway"` when it is this access point's main router, else `"lan"`. The main
    router's entry is always kept.
  - `same_id`: `true` when another listed address gives the same `id`. All of them are listed,
    each marked, until the others are forgotten (a day without an answer): one of them may be a
    device repeating the other's id, or the node moved; nothing tells which.
  - `confirmed`: `true` when the owner confirmed this `id` at this address (Settings, `POST
    op=peer_confirm { id, addr, on, url }`, `url` being the entry's link as the page showed it:
    refused with `gone` when the box now answers with another port or path; kept in `<data
    dir>/peers.json` with that port and path, so it holds across restarts and for every browser;
    the collector makes the change at the end of its cycle and the answer says `queued`). The
    same `id` from another address is not confirmed. One that answers at this address with
    another port or path is no longer confirmed (the entry is removed), and so is one the
    collector has not heard for 30 days of its own running time (a clock stepped forward does
    not count; a collector restarted more often never removes one this way: see
    `lookouts_missing`). Nothing here holds keys: a device that takes a confirmed box's address
    while that box is off, and repeats its id, port and path, is confirmed as that box. The dashboard puts only confirmed ones in its header
    menu. When the list is full, a confirmed one takes the place of one that is not (even one that
    still answers), and one that is not confirmed only takes the place of another that is not and
    stopped answering; those turned away are counted in `lookouts_more` and the latest 8 are in
    `lookouts_unlisted`.
  - `confirmed_addr`: present when this `id` is confirmed at another address: that address. The
    dashboard offers "Use this address" for it, and the request names the old
    address (`replace`).
- `lookouts_unlisted[]`: `{ id, name, model?, mode, url, last_seen, confirmed_addr? }`, the boxes
  turned away from a full list in the last 10 minutes, the most recent first, at most 8. Checked as
  `lookouts[]` is. A box confirmed from here gets a place the next time it answers.
- `lookouts_missing[]`: `{ id, name?, mode?, url, last_seen? }`, the boxes the owner confirmed
  that are not in `lookouts`: the collector has not heard them for 10 minutes of its own running
  time (forgotten after a day without an answer, or not heard since it started), by name, at
  most 32. `name` and `mode` are what the box said when it was confirmed or last heard (absent
  when the file holds none that passes the checks); `url` is the address, port and path it was
  confirmed at; `last_seen` is when it was last heard, to within a day (absent when that was
  before the clock was set). The dashboard shows them muted with Remove
  (`op=peer_confirm { on: false }`), so one that is gone for good can be taken off.
- Absent (not `[]`) when `option discovery '0'` is set, and in replay and one-shot runs.
- The list is kept in memory: it starts empty after a restart and fills again within two minutes.

### Access points (`nodes`)

The boxes that make up this network (`lib/lookout/nodes.lua`), at most 25: this one first, then
the other lookouts the owner confirmed (`lookouts[]` with `confirmed`, the first 16), then the
access points the owner named in Settings › Access points (`config ap` sections, at most 8).

- `nodes[]`: `{ id, kind, name, model?, mac?, ip4?, self?, source, via?, ap_id?, state, why?, last_ok?, latency_ms? }`,
  and for `source: "ubus"` or `"feed"` `{ last_poll?, checked?, uptime_s?, load1?, mem_total_bytes?, mem_avail_bytes?, firmware?, stations?, radios?,
  flash_total_kb?, flash_avail_kb?, target?, rootfs_type?, os_version? }`, for `"ubus"` also `live?`,
  `ports?` and `transport?`; `uplink?` and `parent?` on any of them; `ssh?` on `self`.
  - `id`: `self` for this box; a lookout's node id (16 to 32 hex digits); else the access
    point's entry (8 hex digits, the same as `ap_id`).
  - `kind`: `router` | `ap`. A lookout's comes from its hello's mode; one the owner named (with
    `ap_id`) is `ap` whatever its mode.
  - `name`: the owner's name for it, else the lookout's host name; for `self` the host name,
    else the model. `model`: a lookout's or this box's.
  - `mac`: the one the owner named it by; for one added by address, the MAC that first answered
    there (latched and written to its entry), then followed wherever it goes; a lookout's: the one
    at its address in the neighbour table. An address now held by another MAC is not it.
    `ip4`: where it answers now, looked up again each round (the neighbour table, the leases,
    the address it last answered at, the typed address); absent while none is known.
  - `source`: `self` | `lookout` | `manual` (named by the owner, pinged) | `ubus` (named, pinged,
    and set up to share which devices are on it: `lib/lookout/apfeed.lua` asks it over its admin
    page's ubus API with a read-only sign-in) | `feed` (named, pinged, and lookout runs on it as a
    feeder: `lib/lookout/feedc.lua` reads its devices, wired ports and joins and leaves from its
    `op=feed`). One source per node: a confirmed lookout at a named access point's MAC or address
    wins and carries that name and `ap_id`; it is never asked over ubus. A feeder wins over that:
    the confirmed lookout it is stays one node, with `source: "feed"`. Switching an access point
    between `ubus` and `feed` (`op=ap_check` with `via`) keeps its node id, so no device is listed
    twice and none moves.
  - `via`: how its devices are learned: `ping` (they are not: it is only pinged) | `ubus` |
    `lookout` (a feeder). Absent for `self`.
  - `ap_id`: its entry in Settings (`op=ap_rename` and `op=ap_remove` take it); absent for a
    lookout the owner did not name.
  - `state`: `ok` (it answered; after `down`, two answers in a row) | `down` (no answer twice in
    a row; a confirmed lookout is pinged the same way, and read from its hellos only until the
    first answer) | `unknown` (not asked yet). `why` with `down`: `no_answer` | `no_address` (no
    address for 30 s). `last_ok`: its last answer. `latency_ms`: that answer's round trip.
    With `source: "ubus"` the state is its last poll's when that says more: `ok` (its device list
    read) | `stale` (pings answered but the list is older than 3 min, or a missed poll whose last
    list is kept; `why` `helper`: this router could not ask it this time (its background helper
    wrote nothing), its last list kept as after a missed poll; `why` `not_asked`: not asked for
    5 min (no address, or idle polling off while nobody looks), its devices then held as for one
    that stopped answering) | `down` | `setup` (its sign-in refused before it ever answered: the
    setup command has not been run on it yet) | `auth` (its sign-in refused after it had
    answered: run the setup command again) |
    `unsupported` (no ubus API on its admin page, no Wi-Fi list there, or pings answered while its admin page does not) | `https_only` (its admin
    page answers over HTTPS only; not read yet) | `moved` (another device answers at its
    address) | `invalid` (an answer that could not be read). Until its first poll lands: the
    ping's state. With `source: "feed"` the same, where `auth` is its token refused (paired with
    another router, or set up again: connect it again), `unsupported` is no lookout answering at
    its port, and there is also `old` (its lookout has no `op=feed`, or answers a document
    version this router does not know: update lookout on it), and `newer` (it answers a document
    version newer than this router knows: update lookout on this router). Over the private link
    (`transport: "ssh"`) there are also `wrong_key` (the box's SSH key is not the one it proved
    at setup: another device answers in its place, or the box was reset; connect it again) and
    `no_ssh` (this router has no SSH client any more: connecting it again sets up the read-only
    sign-in instead); `auth` is then its key refused (the setup command
    not run, or removed).
  - `transport` (`source: "ubus"` or `"feed"`): how this router reads it: `ssh` (the private
    link: SSH with a key, the box's own key checked; `lib/lookout/aplink.lua`) | `http` (the
    read-only sign-in or the feeder's token over plain HTTP). `ssh` on `self`: this router can
    make the private link (dropbear's client 2024.86 or newer), so a box on `http` can be
    connected again to move to it. A box moves to `ssh` once it proves the setup command's secret;
    until then it is read over `http` as before.
  - `ubus` fields, from its last good poll: `last_poll` (ts of the last poll, good or not),
    `checked` (ts the poll the last `op=ap_check` asked for began; absent until one landed),
    `uptime_s`, `load1`, `mem_total_bytes`, `mem_avail_bytes`, `firmware`, `model`, `stations`
    (the Wi-Fi devices it holds now), `radios` (how many).
  - Its specs, from the same sign-in (`system info` and `system board`), kept across restarts:
    `flash_total_kb` and `flash_avail_kb` (its writable storage and how much is free, KB),
    `target` (`ath79/generic`), `rootfs_type` (`squashfs`), `os_version` (`25.12.6`). They say
    whether lookout can be installed on it (`aps.can_host`: about 2 MB free storage, 16 MB free
    memory, OpenWrt 24.10 or newer); `op=ap_pair` answers `cannot_host` when they say it cannot.
  - `ports` (`source: "feed"`, or `"ubus"` over the private link, from its bridge table): its
    wired bridge ports, at most 16:
    `{ name, up, speed_mbps?, uplink?, n, macs }`. `up`: the link; `speed_mbps` while it is up;
    `uplink: true` on the port that leads to the main router (it lists no devices); `n`: how many
    MACs the bridge has behind it; `macs`: the first 64 of them. A box on Wi-Fi to the main
    router has no `uplink` port; one that did not find the way to it at all lists no MACs (counts
    only), since every MAC on the router's side would be listed.
  - `parent`: `{ node, port }`, a box plugged into another one: the access point (`ap_id` or `id`)
    that lists one of its MACs behind its wired `port`. Of several that list it, the nearest one
    (the one all the others list too); only boxes whose list is current (`state: "ok"`) count. Two
    that list each other, no single nearest one, or a ring: absent. The real parent at any depth;
    the page draws at most three levels. A device that boxes on one chain all list is the deepest
    one's (`devices[].link.node`); a box whose list is not current gives way to one whose list is,
    and one whose port lists only part of what it hears cannot place it elsewhere; listed by boxes
    on different branches, nobody's. A device no box lists stays wired behind the last one for 15
    minutes, while that box reports its ports and this router hears the device where it hears the
    box.

  - `live` (`source: "ubus"` only): whether this router follows its joins and leaves as they
    happen (`lib/lookout/aplive.lua`, `ap-listen.lua`): `on` (at least one of its Wi-Fi networks
    followed now) | `off` (not yet, reconnecting, no Wi-Fi network found yet, or the background
    helper not running) | `needs_permission` (its sign-in may read its devices but not follow its
    joins and leaves: it was set up before this release; running the setup command again fixes
    it, polling goes on meanwhile). Polling fills every other field either way.
  - `uplink`: `{ node, band, signal_dbm }`, a repeater's Wi-Fi link: it is a WDS station of node
    `node`.
- The devices of the others are left out of `devices` and `offline` by MAC only, and the Wi-Fi
  station counts in `radios` go down with them.
- Events: `[ts, "router", "ap", "Access point <name> stopped answering."]` (kind `lookout` and
  `Router <name>` for a router-mode lookout) and `"... is back after <duration>."`, at most 6 an
  hour each, then one `"... keeps dropping; its changes are not logged for the rest of this
  hour."`; when that hour is over, `"... is not answering."` or `"... is answering again."` if the
  state differs from the last line logged. Durations on the uptime clock. Health: `ap_down`
  (`warn`) while one or more do not answer, by name up to three ("Den and Main router are not
  answering."), else a count; its `since` moves only when one not down in the last 30 min joins
  the set.
- Absent (not `[]`) while there is neither a named access point nor a confirmed lookout, and in
  replay and one-shot runs.
- API: `POST op=ap_add { name, mac? | addr? }` -> `{ ok, id, name }`, `op=ap_rename { id, name }`
  -> `{ ok, id, name }`, `op=ap_remove { id }` -> `{ ok, id, removed, removal? }`. Refusals (400):
  `name`, `mac`, `ip`, `addr` (not a home network address, or this LAN's network or broadcast
  address), `self`, `need` (neither a MAC nor an address), `exists`, `full` (8), `id`, `gone`.
- API, sharing its devices (a router only; on an access point 400 with the `ap_mode` sentence):
  `POST op=ap_setup { id, renew? }` -> `{ ok, id, command, transport, renewed? }`. When this
  router has dropbear's client (`self.ssh`), `transport: "ssh"`: `command` sets up the private
  link on the box (a user that can only run lookout's read-only report, this router's key, and
  a 128-bit secret whose proof pins the box's own SSH key; the secret is kept in
  `/etc/lookout/ap-<id>.pair` until the box proves it); `renew: true` (after `wrong_key`) makes a
  new secret and forgets the pinned key. Else `transport: "http"`, with `user`: a new read-only sign-in; the password
  goes to `/etc/lookout/ap-<id>.pass` (root only, 600) and `command` is the script (short lines) to paste on the
  access point over SSH (it adds the sign-in with the password's hash and an ACL that reads the
  Wi-Fi device list only). The hash takes seconds: the request is queued (`queued`, then
  `op=result`) and runs in its own process; the settings do not change. Refusals: `id`, `gone`,
  `mac` (no MAC known yet). `op=ap_probe { addr }` -> `{ ok, runs }`: what the box at a home network
  address runs, before Add offers a way to connect it (queued like `ap_setup`: a few seconds of
  network at most). `runs`: `openwrt` (its JSON-RPC answers, so its device list can be read),
  `luci` (OpenWrt without the device list over the web), `https` (its web page is HTTPS only),
  `other` (a web page that is not OpenWrt's), `none` (no web page). Nothing is signed and no
  redirect is followed. Refusals: `ip`, `addr`, `self`. `op=ap_check { id }` -> `{ ok, id, asked }`: sets `source 'ubus'`
  (with `user`, `port`; with the private link set up, `transport 'ssh'` and port 22, and the
  password file goes) and asks at once; the outcome is in once the node's `checked` >= `asked`
  (a poll already out when Check was pressed does not count), then its `state`. Refusals: `setup` (no sign-in made yet), `gone`, `mac`. `op=ap_unlink { id }`
  -> `{ ok, id, removal }`: back to a ping; its password and last answer go; `removal` is the
  line that takes the sign-in off the access point. `op=ap_remove` hands that line back too
  (`removal`) when it had a sign-in.
- API, lookout on the access point (a feeder; a router only, as above):
  `POST op=ap_pair { id, renew? }` -> `{ ok, id, code, command, transport, renewed? }`
  (`transport: "ssh"`: the command also sets up the private link, and the feed is then read over
  it, `lookout _feed` on the box, instead of `op=feed`): a 128-bit token kept
  in `/etc/lookout/ap-<id>.token` (root only, 600; one already there is kept, so the command shown
  again never breaks a pairing that works; `renew: true` makes a new one and answers `renewed`).
  `code` is its SHA-256, the only thing the access point keeps; `command` is the script to paste
  there over SSH (`sh -e <<'EOF'` ... `EOF`, no line over 200 characters; it stops at the first
  step that fails): it checks for OpenWrt, installs lookout when it is missing or too old to pair
  (free space first; this router's release when known) and runs `lookout feeder <code>`. Cheap:
  not queued. Refusals: `id`, `gone`, `mac`, `cannot_host` (its last known storage or system
  cannot hold lookout).
  `op=ap_check { id, via?, port? }`: `via` `"ubus"` | `"lookout"` sets `source 'ubus'` or
  `'lookout'` (port 80 or 8080 unless `port` is given; refusals `via`, `port`). `op=ap_unlink` and
  `op=ap_remove` give a feeder's `removal` as a script of the same form: `lookout feeder off`,
  only on a box that is paired.
- API on the access point: `GET op=feed&since=<seq>&boot=<id>` with
  `Authorization: Bearer <token>` (no cookie): only to a caller on a private IPv4 address (else
  404 `not found`), at most 30 in 10 s (429 `busy`), 403 `unpaired` while no code is stored, 401
  `token` for a wrong token (after a 1 s wait; 5 wrong in a minute close it for a minute), 503
  `collector` when the collector has not written its document for 30 s. The answer:
  `{ v: 1, t, up, boot, seq, seq_lo, node, radios, stations, ports, events }`, `events`
  `{ seq, mac, ev: "join" | "leave", up, band?, radio? }` after `since` (all of them for another
  `boot`), times on the access point's uptime clock (`up`). Additive only; a `v` other than 1 reads
  as `old` on the main router. An access point that runs lookout with its dashboard pairs with
  `POST op=feed_pair { code }` -> `{ ok, paired }` (refusals `code`, `router_mode`) and
  `op=feed_unpair` -> `{ ok, paired: false }`.
- `feeding` (top level, on such an access point): `{ paired: true, router?, last? }`, the address
  that last read its devices and when; absent while it is not paired. In the feeder role (`option
  role 'feeder'`) there is no state document: every op but `feed` answers 403
  `{ error: "feeder", main? }` and the page says in one line where its devices show.

### VPN (`vpn`)

Single devices can be sent through a VPN connection (`lib/lookout/vpn.lua`): on a router whose
firewall is nftables, not on an access point (`caps.vpn`). The top-level `vpn` is present only
while `caps.vpn.ok`; `conns` is empty until a connection is added.

- `vpn`: `{ max, other?, conns }`. `max`: how many connections this router can have (4, one
  packet-mark slot each). `other: true`: another tool on the router also chooses connections for
  devices (an enabled policy-routing service, or another tool's `fwmark` rules; lookout's own
  remote-access mesh rules do not count), from the last check (`GET op=vpn`'s `check.other`); the
  page shows a notice. The tunnels and exit nodes not added yet are in `GET op=vpn` (below).
- `conns[]`: `{ id, name, kind, owned, dev?, state, since?, handshake?, rx_bytes?, tx_bytes?, server?,
  ip4?, endpoint?, down_bps?, up_bps?, down, dns, dns4, has_key?, devices }`.
  - `id`: `c1` to `c4`, the slot (the `config vpn` section's name). Devices and the write calls name it.
  - `kind`: `wireguard` | `tunnel` (another kind of tunnel, set up outside lookout: an OpenVPN
    client's tun device) | `exit` (a Tailscale exit node). `owned`: lookout made it (its network and
    firewall sections); `false`: set up outside lookout, which only routes devices through it and
    never changes, restarts or removes it. `dev` names the interface for managed and external
    connections (`lkvpn1`, `tun0`, `wg0` or `tailscale0`).
  - `state`: `up`; `connecting` (saved, never answered); `down` (its interface is missing or not
    up; a tun device also when its operstate says down; an exit node also when Tailscale no longer
    uses it, as after a sign-in that reset Tailscale's settings, or isn't running: `why` `ts_off`
    (Tailscale not running, or `tailscale0` gone), `other_exit` (another exit node set), `not_set`);
    `stalled` (up, sending, no handshake for 3 minutes; an exit node: offline in its Tailscale
    network); `missing` (WireGuard is no longer
    installed, as after a firmware upgrade); `needs_firewall` (the firewall does not let the home
    network out through it). `since`: when it entered that state.
  - `handshake` (ts) records the most recent WireGuard handshake. `endpoint` is present only
    for a single peer with a known endpoint. Read with `wg show <dev> latest-handshakes`,
    `transfer` and `endpoints`. Never use `dump` or `showconf`, which print the private key.
  - `rx_bytes` and `tx_bytes` come from the interface statistics when available, otherwise from
    WireGuard transfer totals. `down_bps` and `up_bps` need two readings from the same source
    and interface index with increasing timestamps and nondecreasing counters. An exit node
    omits these measurements because its interface carries other traffic.
  - `server`: the server's host name or address (an exit node: its name in Tailscale). `ip4`:
    this router's address in the tunnel.
  - `down`: `block` (its devices have no internet while it is not up) | `direct` (they use the
    normal connection until it is back). `dns`: its devices' lookups go to `dns4` (0 to 2 IPv4
    addresses) through the tunnel. A device can have its own choice of either.
  - `has_key: true`: a private key is stored. No key ever appears in the document or an answer.
  - `devices`: how many devices are assigned to it, online or not.
- `devices[].vpn` and `offline[].vpn` (only on an assigned device): `{ via, down?, dns?, state }`.
  `via` is `conns[].id`; `down` (`block` | `direct`) and `dns` (`true`: through the VPN, `false`:
  through this router) are the device's own choices, absent when it follows the connection's.
  `state` is what is true now: `on` (through the VPN), `blocked` (the connection is not up, or the
  firewall refused the VPN rules, and the device has no internet), `direct` (the same, and it uses
  the normal connection).
- `devices[].fwd` and `offline[].fwd`: the router's port forwards that reach the device, present
  only while a VPN connection exists and only on a device that has one (`lib/lookout/portfwd.lua`).
  A device on the VPN can't be reached by any of them: the guard refuses its answers to a
  connection that came in over the WAN. At most 8 entries `{ proto, port?, last?, name?, upnp? }`:
  the owner's first (`/etc/config/firewall` redirects, target DNAT, from a WAN zone, to an IPv4
  `dest_ip`), then the ports apps opened by themselves (`upnp: true`, miniupnpd's lease file).
  `proto` `tcp` | `udp` | `both`; `port` the internet side's port (absent: every port), `last` a
  range's last port; `name` the forward's name or the app's description.
- Health items, one of each at most, naming every connection concerned: `vpn_down` (`error`: a
  connection is down or not answering while devices on it have no internet; the number in its text
  counts what the connection's card counts: devices connected now, not blocked by the owner, whose
  effective choice is `block`; none, no item), `vpn_missing`
  (`warn`: WireGuard is no longer installed) and `vpn_rules` (`error`: the firewall refused the VPN
  rules, so devices whose connection is up are not going through it; lookoutd tries again every 5
  cycles and the item goes once they load), `action` `view:vpn`.

API (`api.lua`, `lib/lookout/vpn/handlers.lua`, `vpn/api.lua`, `vpn/setup.lua`; examples in
`tests/contract/api.json`):

- `POST op=vpn_device { mac | macs, via?, down?, dns? }` -> `{ ok, vpn: { via, down?, dns? } | null }`
  (`mac`), `{ ok, devices: { <mac>: { via, down?, dns? } } }` (`macs` with `via`) or `{ ok }`
  (`macs` without). `macs`: 1 to 64 MACs, one write and one firewall rebuild for all (the VPN page's
  Add devices). `via` sends the devices through that connection (a move keeps their own choices);
  without it they go back to the normal connection. `down`: `block` | `direct` | `inherit`; `dns`: `vpn`
  | `router` | `inherit` (`inherit`: the connection's). Refusals (400 `error`): `mac` (a malformed
  MAC, or neither or both of `mac` and `macs`), `macs` (not a list of 1 to 64), `id`,
  `down`, `dns`, `vpn_gone` (no such connection), `vpn_not_ready` (it needs a firewall change or
  WireGuard), `vpn_full` (64 devices), `vpn_unsupported`, the access point sentence.
- `POST op=vpn_conn { id, name?, down?, dns?, dns4? }` -> `{ ok }`; `down` `block` | `direct`,
  `dns` a boolean, `dns4` up to 2 IPv4 addresses. Refusals: `id`, `name`, `down`, `dns4` (DNS on
  with no address), `vpn_gone`.
- `POST op=vpn_apply { id?, name, conf, newkey?, down?, dns?, consents? }` -> 202 `{ job }`: add a
  WireGuard connection (or change connection `id`). `conf` holds the fields the page read from the
  provider's file, never the file: `private_key?`, `public_key`, `preshared_key?` (44 characters of
  base64), `addresses` (1 or 2 CIDRs), `dns4?`, `mtu?` (1280-1500), `endpoint_host` (a host name or
  an IPv4 or IPv6 address), `endpoint_port`, `allowed_all: true` (the file's AllowedIPs cover
  `0.0.0.0/0`), `keepalive?` (0-600); any other key (`PostUp`, `Table` ...) is dropped, and a
  value with a quote, a space or a shell character refuses the whole `conf`. `consents`: of
  `install`, `net_restart`, `fw_zone`. Refusals: 400 the argument's name (`conf`,
  `name` ...), `vpn_full` (4 connections), `vpn_key` (a new connection without a key, or
  `newkey` with no key made), `dns4` (DNS through the VPN with no DNS address), `vpn_unsupported`,
  `vpn_gone`; 409 `busy` (another VPN job runs; a running check does not count), `vendor_firmware`.
- `POST op=vpn_adopt { name, dev | exit, down?, dns?, dns4?, consents? }` -> 202 `{ job }`: use
  something already there. `dev`: a tunnel on the router (one of `GET op=vpn`'s `tunnels`, by its
  device name); `exit`: a Tailscale exit node (one of `ts.nodes`, by its Tailscale IPv4 in
  100.64.0.0/10), when lookout set Tailscale up (remote access). lookout never changes the tunnel;
  for an exit node it first adds rules just before Tailscale's own (prefs 5261-5268, also kept as
  netifd sections `network.lookout_vpn_exit<4|6>_<pref>` so they are in place from boot), then runs
  `tailscale set --exit-node=<ip> --exit-node-allow-lan-access=true`, so only the devices sent
  through it leave there and the router and every other device keep the normal connection. `dns4`: 0 to 2 IPv4 addresses typed by
  the owner (`dns` needs one). `consents`: `fw_zone` (a tunnel in no firewall zone: its device
  joins `lookout_vpn`) or `fw_forward` (a tunnel in a zone of its own: forwardings
  `lookout_vpn_c<N>_<k>` from the home zones to that zone, which stays as it is). Refusals: `name`,
  `dev` (neither or both of `dev` and `exit`, a bad device name, or one a connection already uses),
  `exit` (not a Tailscale address), `exit_one` (one exit node connection at a time), `vpn_full`,
  `dns4`, `vpn_unsupported`; 409 `busy`, `vendor_firmware`.
- `POST op=vpn_job { verb, id?, uninstall?, consents? }` -> 202 `{ job }`; `verb` `check` |
  `remove` (`uninstall`: with the last connection, uninstall the packages lookout installed; for
  one set up outside lookout, only lookout's routing, firewall sections and record go, and an exit
  node is turned off with `tailscale set --exit-node= --exit-node-allow-lan-access=false` before
  lookout's rules go: only in lookout's own Tailscale, and only while Tailscale uses that exit
  node; when Tailscale isn't running the `conn` step ends `warn` with a sentence) | `firewall` | `reinstall` | `restart` (an
  exit node: chosen again in Tailscale). Refusals: `verb`, `id`, `vpn_gone`, `outside` (restart of
  a tunnel set up outside lookout), 409 `busy`.
- `POST op=vpn_keygen { forget? }` -> `{ public_key }`: a new key pair on the router (the private
  key stays there, root only, for a day at most, used once by `vpn_apply` with `newkey: true` and
  deleted when that succeeds). `forget: true` -> `{ ok }`: delete the waiting key (the page's
  dialog closed without using it). Refusal: `vpn_no_wg`.
- `POST op=vpn_plan { id?, verb?, conf_has_dns?, dev?, exit? }` (a reader; `verb` `apply` (default) |
  `firewall` | `reinstall` | `adopt` (with `dev` or `exit`, as `vpn_adopt`)) -> `{ actions: [{ id, text, impact, consent, tech }], consents, check? }`:
  what adding a connection (or changing connection `id`, its firewall change, the reinstall)
  changes on the router, as the page lists it before the owner agrees; `consents` are the ones
  `vpn_apply`, `vpn_adopt` or `vpn_job` needs. Action ids: `install`, `net_restart`, `conn`, `exit`,
  `fw_zone`, `fw_forward`. For `adopt`, `check` says what stops using anything here (`adopt_ok`
  below), not the WireGuard install. `check`
  (`{ ok, why?, why_text? }`) is absent until the router has been checked; where the VPN is not
  available `actions` is empty and `check` says why.
- `GET op=vpn` -> `{ check?, job?, last?, tunnels?, ts? }`: the last check of this router (`{ ok, why?,
  why_text?, installed, proto, zone, zones, other, multiwan, guard_off?, slots_free, install?,
  adopt_ok, adopt_why?, adopt_text?, checked_at }`: `adopt_ok` nothing stops using a tunnel or an
  exit node (no WireGuard needed; `adopt_why` `vendor_firmware`, `needs_nftables`, `marks_in_use`,
  `no_lan_zone`), `other` another policy-routing tool, `multiwan` a multi-WAN balancer (then `why`
  is `marks_in_use`), `guard_off` the firewall is set not to load added files, so the boot guard
  is off; where the VPN is not available only `{ ok: false, why, why_text? }`), the running VPN job's id, and the last
  finished job (not a check). With no check in the last 10 minutes and no job running, one starts
  and `job` is its id (its `result` is the check). `tunnels`: `[{ dev, iface?, kind, zone?, up, ok,
  why? }]`, at most 8, the usable ones first: tunnels set up outside lookout that no connection
  uses (netifd WireGuard interfaces without a listen port, devices whose uevent says WireGuard, tun
  and tap devices, the devices of enabled OpenVPN instances; never `lkvpnN`, `tailscale0` or the
  LAN and WAN devices). `ok` only for a point-to-point device; `why` `not_p2p` (a tap device: a
  gateway would be needed) or `server` (an OpenVPN server's device). `up` is read again on each
  answer. `ts`: `{ state, nodes?, why?, current?, used? }`, `state` `none` (no Tailscale) |
  `outside` (set up outside lookout: left alone) | `off` (lookout's, not running or not signed in) |
  `ready`; `nodes`: `[{ ip, name, online }]`, the devices in its Tailscale network that offer to be
  an exit node; `why: "exit_in_use"` with `current: { ip, online }`: Tailscale already sends the
  whole router through an exit node that lookout did not set; `why: "other_routing"`: another tool
  chooses connections for devices (`check.other`), and an exit node's rules would override it for
  every device, so none is offered; `used: true`: an exit node connection exists.
- A job's progress: `GET /api/remote/job?id=<job>` (the remote-access job runner):
  `{ id, kind: "vpn" | "vpn_check", verb, done, ok?, error?, steps: [{ id, text, status, detail?, tech? }], t0,
  t1?, result? }`, `status` `pending` | `running` | `ok` | `warn` | `failed` | `skipped`. Apply's
  steps: `check`, `install`, `network`, `conn`, `firewall`, `contact` (skipped ones say why:
  "Already installed", "Not needed", "Already in place"). A finished apply, reinstall or restart
  has `result: { id, contact }`; `contact: false` with the `contact` step `warn` is the soft end
  (saved, the server has not answered yet). A check runs as kind `vpn_check` (its own lock, so a
  running check never makes `vpn_apply` or `vpn_job` answer `busy`). Remove: `devices`,
  `firewall`, `conn`, `uninstall` (the connection's record goes only after the firewall step, so a
  refused firewall change leaves the connection listed, its devices on the normal connection; set
  up outside lookout: no `uninstall`); firewall: `check`, `firewall`; adopt: `check`, `firewall`,
  `conn`, and `contact` for an exit node (a finished one has `result: { id, contact? }`). Failure codes (`error`): `consent`, `install`, `no_proto`,
  `iface`, `firewall`, `zone_conflict`, `vpn_gone`, `vpn_full`, `vpn_key`, `pkg_busy` (another
  install, lookout's or the owner's, holds the router's package manager), `outside`, adopt's
  `tunnel_gone`, `not_p2p`, `server`, `ts_none`, `ts_outside`, `ts_off`, `exit_in_use`, `other_routing`, `exit_one`,
  `exit_gone`, `exit_set` (Tailscale refused the exit node), and the check's own
  `why` (`no_space`, `clock`, `no_lan_zone`, `offline`, `no_pkg` ...); the failed step carries the
  sentence, and the job leaves nothing behind.

### `lan`, `radios`

`lan.segments[]`: `{ id, ifname, role, ip4, cidr4, prefixes6 }`, `role` one of `lan`, `guest`,
`vpn`, `uplink`, `other`. From the net probe's topology (`net_ubus`: every LAN-side interface);
with `net_proc` (Airtel) one segment, `id` and `role` `"lan"`, from `cfg.lan` / `cfg.lan_ip`.
An access point also lists the networks it only bridges (one per VLAN): `ip4` and `cidr4` are
null there. The first segment is the one that leads to the main router.
`listed: true` marks the networks whose devices are listed (a router on stock firmware that reads
every network it serves); absent on the vendor firmware and on an access point.

`radios[]`: `{ id, band, channel, freq_mhz, width_mhz, widths_mhz?, txpower_dbm, bss[] }` (plus `phy`,
`noise_dbm`, `standard` when a probe knows them). `widths_mhz` lists the channel widths the
radio's hardware actually supports (from `iw phy <phy> info`, e.g. `[20, 40, 80]` on an 802.11ac
Wave 1 radio with no 160 MHz support); absent when unknown. `id` is the AP interface with `iw`, the
OpenWrt radio name (`radio0`) with `wifi_hostapd`.
Optional `mesh: true` means the probe detected an active 802.11s interface on the radio.
Absence is not proof that the radio has no mesh interface. Mesh interfaces are not client BSSs.
`bss[]`: `{ ifname, ssid, bssid, segment, stations }`; `stations` is how many devices are on it.
After this box's own radios, those of the access points that share their devices: `node` (the
`nodes[].id` it belongs to; absent: this box), `id` `"<node>:<phy>"`, `busy_pct` (how busy the
channel is, 0-100, when the access point reports it), `bss[]` without `segment`.
The collector resolves a station's interface or logical radio name to this same `id` for `link.radio`.

### `devices[]` and `offline[]`

| Field | Type | Meaning | v1 name |
|---|---|---|---|
| `mac` | string | Identity. | `mac` |
| `ip4` | string | | `ip` |
| `ip6` | string[] | IPv6 addresses seen for it in the neighbour table. | new |
| `host`, `name` | string | Hostname from DHCP / hosts (on an access point: from the main router's DNS); the owner's name for it. | `host`, `name` |
| `device_type` | string | Owner-selected type, also on `offline[]`. Absent for automatic recognition. | new |
| `segment` | string | `lan.segments[].id`: the network its Wi-Fi name belongs to, or the one this box's own address is on (on a router with stock firmware, the network the router saw it on: guest, IoT and VLAN networks as well as the main LAN); null for a cabled device with no address whose network cannot be told (a VLAN that is none of the listed networks, or several networks on one bridge and a table that gives no VLAN). | new |
| `first_seen` | int | | `first` |
| `blocked` | bool | Internet blocked by lookout. | `blocked` |
| `link` | object | `type` `"wifi"` \| `"wired"` \| `"unknown"`. Wi-Fi: `radio, ifname, ssid, band, channel, signal_dbm, tx_rate_bps, rx_rate_bps, retry_pct, inactive_ms, connected_s, standard`. A device on another access point (one that shares its devices) adds `node` (its `nodes[].id`; absent: on this box), `age_s` (how old that access point's answer is) and, while that access point does not answer or no longer lets lookout read it, `held: true` with no signal, rates or retries (the page says "link unknown"; kept up to 30 min while the device still has an address here). Wired (phase 5): `port, speed_mbps`. | `band, channel, ssid, sig, link_tx, link_rx (Mbps), retry, inactive, conn` |
| `down_bps`, `up_bps` | int | Current rate. | `down`, `up` (Mbps) |
| `rate_src` | string | `station` \| `ap` \| `port` \| `flows` \| `nlbwmon`; absent: no rate. A device on another access point: `ap` (that access point's byte counters, the average between its last two answers: 10 s apart while the dashboard is open, 60 s otherwise; none right after a join, a move, a band change, a reconnect or a restart of the access point, and none once the answer is 2.5 poll windows old), else `flows` or `nlbwmon` (this router's counters). Never `ap` while `link.held`. | new |
| `roams` | array | `[[ts, from, to, band, signal_dbm, signal_before_dbm]]`: its moves between this box (`"self"`) and the access points that share their devices (`nodes[].id`) in the last 24 h, oldest first, at most 50, kept with `hist.json` (a restart keeps them). `ts`: when it associated with the new one (that access point's answer, on this router's clock), else when the move was seen; `signal_dbm` on the new one, `signal_before_dbm` its last reading on the one it left; band and signals null when not known. Only for a device with an address on this router. Absent: none. Also on `offline[]` entries (and on a device on a cable now) with moves in the last 24 h, with `roams_today` and `roam_sig`. | new |
| `roams_today` | int | With `roams`: its moves today (since local midnight on the router, by each move's own time): the count `roaming` adds up, so it can be more than the moves kept. | new |
| `roam_sig` | object | With `roams`: its signal over up to the last 24 h, `{ step: 300, t, len, nodes: [{ id, v }] }`: one list per node it was on (`"self"` first), oldest first, 5-minute buckets (`t` the newest one's start, buckets still filling not included), run-length coded: a negative number is a bucket's reading (dBm), a positive one that many buckets with no reading on that node; each list covers `len` buckets. Buckets no node has a reading in are not kept at the start. | new |
| `spark_down_mbps` | number[] | | `spark` |
| `act` | number[] | Recent activity samples. | `act` |
| `sig_hist` | int[] | Signal samples, dBm. | `sigh` |
| `dns` | object | `domains` `[[domain, lookups]]` (top 10; **absent when per-device site lists are off**, the public default), `apps` `[[app, lookups]]`, `blocked_today`. | `doms`, `apps`, `blk` |
| `flows` | array | `[[destination, proto, port, bytes, app?]]`, current connections. | `flows` |
| `using` | object | `apps` `[[app, conns, last_ts, 0]]`, `sites`, `ips`, `p2p` `[port, peers]`, `cast { from, kind }`, `castto { to, kind }`, `media` (always present on v2 devices: recognized apps with an open media-CDN connection, `[]` when none), `fresh` (`[[name, kind]]` opened in the last 2 min; omitted when empty), and `rates` (`[[name, kind, down_bps, up_bps]]` from the last scan; present only while `caps.flow_bytes.ok`). | `using`, `cast`, `castto` |
| `mdns` | object | `{ name, model, maker, services[], category? }` from mDNS answers. `category` is the numeric accessory category when advertised. | `md { n, m, mf, s }` |
| `app_bytes` | array | `[[app, bytes]]` today, at most 10, from per-connection byte deltas. Only while `caps.flow_bytes.ok`. | new (phase 8) |
| `vpn` | object | `{ via, down?, dns?, state }`: the device is sent through VPN connection `via` (see "VPN"). Only on assigned devices, `offline[]` too. | new |

`offline[]`: `{ mac, last_seen, name, ip4, blocked, mdns }` (v1 `last`, `ip`, `md`).
A router with stock firmware adds `segment`: the network it was last seen on.
A device that left an access point whose joins and leaves are followed (`nodes[].live` `on`)
adds `left_at` (ts: when it left, from the access point; for one that went out of range, when
it was last heard) and `left_why` (`left`: the device ended the connection; `out_of_range`: the
access point stopped hearing it), while this router keeps that leave (24 h; at most 512
devices) and only when it belongs to this visit (no more than 10 min before `last_seen`).
Absent: not known (left this router, or an access point that did not say why).

Every network (stock firmware, not an access point): devices on each network of devices the
router has an address on (`lan.segments[].listed`; at most 16) are listed, at most 512 IPv4
neighbours per network besides the main LAN, the ones listed before kept first. Not a network of
devices: a VPN, an interface in a masquerading (WAN) zone other than the chosen WAN that gets no
DHCP from the router (a modem's address, an IPTV link), a container bridge, and, with firewall
zones known, one in no zone or in a zone other than `lan` that no forwarding connects (none leaves
it, none from a LAN-side zone leads to it) and that gets no DHCP. A device seen over IPv6 only has no
`ip4` (at most 256 of them); its connections and lookups are its own, and `feed` names it by MAC.
A device whose IPv4 entry goes while its IPv6 neighbour stays keeps its `ip4` for 10 minutes.

Per-device site lists: config `option per_device_domains '1'` in the `lookout` section, or the
`features` section. Off by default; the Airtel profile turns it on. `POST op=features` with
`{"per_device_domains": true|false}` (same key auth as the other writes; anything but a known
key with a boolean is a 400) stores it (`uci lookout.features`, else `<base>/lookout.conf`) and
lookoutd applies it on its next tick; the document's `features` shows the value in effect.

### `dns`, `adblock`

`dns`: `{ source, logging, all_clients, upstream?, today: { queries, cached, forwarded, failed, blocked },
apps: [[app, lookups]] }`. `source` is the DNS probe's `src` (`dnsmasq`, `adguard`, `none`).
`upstream` (when detected on a router): `{ provider: "google" | "cloudflare" | "isp" | "custom", editable: bool }`.
`POST op=dns_provider` with `{"provider": "google" | "cloudflare" | "isp"}` switches the router's upstream DNS when `editable` is true.

`adblock`: `{ on, managed, count, updated, busy, msg, allow[], blocked_today, top: [[domain, hits]], link,
engine, lists[], extra_list, rss_bytes, adguard }`. `engine` is `adguard` with AdGuard Home (absent: the built-in list).
There `count` is the rules in AdGuard's enabled lists, `lists` their names, `allow` its
`@@||domain^` user rules, `link` its web interface (127.0.0.1 replaced by the router's LAN
address). An AdGuard Home lookout installed (`adguard_install`) has `managed: true` and the ad
block writes go to its API; one set up some other way has `managed: false`, the card is
read-only and the writes answer 400. `extra_list: true`: that AdGuard Home still has the list lookout
added before 0.9.10 (`adguard_drop_list`); `rss_bytes`: its memory. `adguard`, with the built-in list only: the offer to switch,
`{ can, why, download_bytes, installed_bytes, free_bytes, mem_bytes, mem_free_bytes, mem_need_bytes }` (sizes from the package
feed, `mem_bytes` about what it takes, `mem_free_bytes` MemAvailable now (read every time), `mem_need_bytes` the free memory it is
offered from; `why`
when `can` is false: `flash`, `ram`, `memory` (under 120 MB available; offered again above 135 MB), `firewall`, `dns_port`, `port_3000`); absent where AdGuard
Home can never run (vendor firmware, no package manager, an access point).

`app_bytes` (top level, phase 8): `[[app, bytes]]` today, biggest first, at most 20. Present only
while `caps.flow_bytes.ok`; otherwise per-app figures stay the estimated shares of `insights`.

### `feed`, `history`, `days`, `events`

- `feed`: `[[ts, client_ip, destination, proto, port, bytes]]`, newest first; `client_ip` is the MAC of a device with IPv6 addresses only.
- `history.h1 | d1 | w1 | m1`: `{ d, u, w, c }`, one bar per bucket of the range (hour, day,
  week, month): `d` down Mbps, `u` up Mbps, `w` Wi-Fi Mbps, `c` connections. Same layout as v1
  `hist`.
- `history.totals.<range>`: `{ rx_bytes, tx_bytes, wifi_bytes, span_s }`.
- `events`: `[[ts, mac or "router", kind, text]]`, newest last. Kind `leave` from an access
  point whose joins and leaves are followed: `"Disconnected from Wi-Fi. The device ended the
  connection."` or `"... It went out of range."` when it said why; a leave and a join on the same
  access point within 20 s are one line, `"Dropped off Wi-Fi on <access point> for 9 s, then came
  back."`, at most 6 a device an hour, then `"Keeps dropping off Wi-Fi: not logged for the rest of
  this hour."`. A join from the feed before the next poll has no signal: `"Connected to <SSID> on
  <access point> on channel 36."` (no `at ... dBm`). Kind `roam` (a device's MAC):
  `"Moved from <this router | access point> to <access point | this router> · 5 GHz, -61 dBm."`.
  Moves less than a minute apart are one line when they settle: `"Switched between <A> and <B> 4
  times in 2 min, then stayed on <A>."` or `"Moved from <A> to <C> after switching 3 times in 50 s
  · ..."`. At most 6 a device an hour; the 7th is `"Keeps moving between access points: its moves
  are not logged for the rest of this hour."`, and when that hour is over `"Moved N more times in
  the last hour; on <X> now."` A run still going 10 minutes after it began: `"Switched between <A>
  and <B> 20 times in 10 min and is still switching."`
- `roaming`: today's moves (since local midnight on the router) while an access point shares its
  devices: `{ since, moves, nodes: [{ id, moves_in, moves_out }], top: [{ mac, moves, between:
  [id, id], similar? }] }`. `nodes`: `"self"` first, then each access point, with zeros for one
  nothing moved to or from. `top`: the devices with at least 3 moves today, most first, at most 5;
  `between` the two nodes it moved between most; `similar: true` when, on most of its moves, its
  signal was within 6 dB before and after (two access points it hears about as well).

### `sync`, `setup`, `health`, `vendor`

- `sync`: `{ on, queued, last_ok, err }` (v1 shape, see deviation 1).
- `setup`: `{ topology: "router" | "ap" | "unknown", tier: "full" | "standard" | "light" }`.
- `health`: `[{ id, level: info|warn|error, since, text, fix }]`. Phase 8 raises `storage_missing`,
  `storage_perms` (error: the unprivileged dashboard user cannot traverse a parent folder or read
  the history folder) and `write_budget`; phase 7 adds the rest and `action`. Access points that share their devices:
  `ap_feed` (one item for all of them: `auth`, `unsupported` or `https_only` after it had shared its devices; one never set up is `setup` in `nodes[]` only), `warn`,
  by name. VPN: `vpn_down`, `vpn_missing`, `vpn_rules` (see "VPN").
  `dns_silent` is a warning after two minutes without a fresh query record and two consecutive
  increases in independent resolver counters. It clears on the next query record, or when those
  counters stop increasing. It is not raised for logging turned off, an idle resolver, or a source
  without usable counters (including dnsmasq configurations with more than one instance).
- `vendor`: `{ <cap>: table }`. Airtel: `ssh_guard { ok, listening, iface, type, port, firmware, checked }`.

## Schema 1 compatibility (`op=state&v=1`)

`lib/lookout/v1.lua` builds the v1 document from v2 (`from_v2(doc)`); `api.lua` serves it on
`op=state&v=1` and puts `"you":"<ip>"` first, as before. For the Airtel profile the output is
byte-identical to the pre-refactor collector (`tests/unit/golden_test.lua`, oneshot and 9-tick
loop, and `api_test.lua` through the CGI). v1 lists Wi-Fi devices only. A v1 file left by an
old collector is passed through unchanged. Removed after the dashboard moves to v2 (phase 4).

## The doctor report (`op=doctor`)

`lookoutd.lua` runs `lib/lookout/doctor.lua` at start-up and every 300 s and writes
`<run_dir>/doctor.json`; `api.lua` serves it on `op=doctor` (404 before the first run).
`tests/harness/doctor.lua` prints it for a fixture (phase 6's `lookout doctor` CLI calls
`doctor.run` and `doctor.text` the same way).

```
{ v: 1, ts, running: false, duration_ms,
  router: { board_name, model, release, release_version, target, kernel, hostname, ram_bytes, cpus,
            profile: { id, name, confidence: exact|family|generic|unsupported,
                       matched_by: config|match|<matching field>, tested[] } },   (absent = unknown)
  topology, tier, probes: { <domain>: <module> }, detections: [ { domain, name, score, why, pinned, chosen } ],
  checks: [ { id, group, status: ok|degraded|unavailable, src, why, summary, fix: { text, cmd, consent }, affects[] } ],
  vendor: [ <cap> ] }
```

Check ids: `wan.detect wan.counters lan.segments hosts.neigh hosts.leases hosts.ports wifi.radios
wifi.stations flows.table flows.offload dns.source adblock.engine fw.block capture.tool
mdns.socket crash.pstore geo.db sync.config net.ipv6 sys.ram sys.cpu sys.clock sys.runtime`.

## Reading lookout from another program

This file is the contract for another front end or exporter. Everything goes through one CGI
endpoint, `/api/x?op=<op>` on the dashboard's port (`lookout url` prints the address).

**Signing in.** Send `POST /api/x?op=login` with the header `X-Lookout: 1` and the body
`{"key":"<access key>"}` (`lookout key` prints it). The answer sets the cookie `lookout_key`
(`HttpOnly; SameSite=Strict; Path=/`, a year; `Secure` when the request came through an https
proxy that sets `X-Forwarded-Proto: https`). Send that cookie with every call. A wrong key
answers 401 after a one-second delay. `POST op=logout` clears the cookie. Every `POST` needs
`X-Lookout: 1`, or it is refused with 403 before anything else is looked at. Scripts on the router
itself can read the key file instead of storing the key elsewhere.

**LuCI hand-off.** `lookout _handoff` (root; `luci-app-lookout` calls it through rpcd as
`ubus call lookout handoff`) prints `{ port, code }`: a 32-hex code valid for 60 seconds and one
use. `POST op=login {"handoff":"<code>"}` signs in with it. While setup is unfinished it prints
`{ setup: true, port, code }` with the setup code instead.

| Op | Method | Answer |
|---|---|---|
| `state` | GET | this document, with `you: { ip, mac }` (`&v=1`: schema 1, one release). `&since=<id>`: only what changed (below) |
| `events` | GET | the same changes as a `text/event-stream` (below); `404 {"error":"push"}` where the web server cannot hold a stream open |
| `doctor` | GET | the doctor report (below) |
| `remote` | GET | remote access found on the router (below) |
| `day&date=YYYY-MM-DD` | GET | one stored day (`days/<date>.json`) |
| `ins` | GET | Recent insights rollups (`&map=1` from the map page). `local_days` announces local retention of 90 or more days. `archive: true` enables paged USB reads. |
| `ins_archive` | GET | `&from=YYYY-MM-DD` inclusive. Returns `{ days, out, next? }` with up to 31 completed days within retention. Pass `next` as the next `from`. Requires sign-in and the USB archive. |
| `wifi` | GET | saved coverage rooms and the asking device's link |
| `pcap&mac=` | GET | the last capture, as a `.pcap` file |
| `login`, `logout` | POST | see above |
| `device_icons` | GET | `{ icons }` with URL-safe base64 PNGs keyed by MAC. Requires sign-in. |
| `rename` | POST | `{ mac, name, device_type?, icon? }` → `{ ok, name }`. An empty name restores automatic naming. Omit a type or icon to preserve it. Send `auto` for automatic type detection or an empty icon to remove the uploaded image. See the `device_type` enum in [the state schema](schema/state.v2.schema.json) for all choices. |
| `block`, `unblock` | POST | `{ mac, ... }` → `{ ok }` |
| `capture` | POST | `{ mac, ip? }` → `{ ok }`: with `ip`, on the network that holds it (the main LAN, or another one a router with stock firmware serves); without, by MAC, for a device seen over IPv6 only |
| `adblock`, `adblock_update`, `adblock_allow` | POST | ad blocker switch, list update, allowlist |
| `adguard_connection` | POST | Authenticated, queued. `{action:"status"\|"connect"\|"disconnect"}`; connect also needs `url`, `user` and `password`. Success: `{ok:true,state,url?,reason?,retry?,version?,protection?,filtering?,lists?,rules?}`. State: `absent`, `detected`, `interrupted` (`retry` indicates a resumable first run), `connected`, `unavailable` (saved but not verified now), `managed` or `unsupported`. A rejected saved login pauses checks (`adguard_auth`). Repeated failures return `adguard_wait`. Only enabled blocklists count. No credentials in results. |
| `adblock_deny` | POST | Built-in blocker only. `{ domain, block }` adds an exact name or removes it when `block` is false. The list is `adblock.deny`. |
| `reset_all` | POST | Queue erasure of local network history and unsent uploads, then restart the collector. Empty arguments. |
| `adguard_install`, `adguard_remove` | POST | `{}`, queued, minutes: AdGuard Home from the firmware's package feed in place of the built-in list (dnsmasq to port 54, AdGuard on 53, lookout restarts), or back. Errors `adguard_<why>` (`install_failed`, `no_answer`, `configured`, `flash`, ...) |
| `adguard_login` | POST | `{}` → `{ user, pass, link }`: the sign-in lookout made for AdGuard Home's page (only one lookout installed) |
| `adguard_drop_list` | POST | `{}`: takes the list lookout added before 0.9.10 (StevenBlack Unified) off an AdGuard Home lookout installed (`adblock.extra_list`). Error `adguard_not_managed` |
| `geo_update` | POST | `{}`, queued: download `geo.bin` (`lookout geo update`); errors `geo_failed`, `geo_unpublished` |
| `features` | POST | One or more booleans from `per_device_domains`, `performance`, `update_check`. |
| `wifi_save`, `wifi_del` | POST | coverage rooms |
| `chan_set` | POST | `{ band, ch?, width?, restore? }`: a radio's channel and width (Channels, below) |
| `peer_confirm` | POST | `{ id, addr, on, replace? }`: confirm (`on=1`) another lookout at a private address, or remove it from the header menu. Confirming takes only an `id` at an address the collector lists or turned away right now (`400 gone` otherwise), and its port and path from there; an `id` confirmed at another address moves only with `replace` set to that address (`400 moved`). `400` also for a bad id, a public address, or `full` at 32 |

Errors are `{ "error": "<text>" }` with a 4xx or 5xx status. `503 {"error":"collector not running"}`
means the collector has not written `state.json` (setup unfinished, or stopped).

### Only what changed (`op=state&since=<id>`, `op=events`)

A viewer that holds the document can ask for what changed since. The document's id is
`<ts>-<router.uptime_s>`, both taken from the document itself. `GET op=state&since=<id>` answers:

- `204` when `<id>` is the current document;
- `200` with the header `X-Lookout-Delta: 1` and a delta when `<id>` is the document before the
  current one;
- the whole document in every other case (more than one tick behind, no delta for this tick, a
  server that does not know `since`). A caller must be ready for it every time.

```json
{ "delta": 1, "from": "1765432100-86400", "to": "1765432102-86402", "ev": "<state.ev>",
  "set": { "ts": 1765432102, "vpn": { "…": "…" } },
  "del": ["adblock"],
  "merge": { "router": { "uptime_s": 86402, "cpu_pct": 7 }, "history": { "totals": { "…": "…" } } },
  "lists": { "devices": { "order": ["aa:bb:cc:00:00:01", "aa:bb:cc:00:00:02"],
                          "set": { "aa:bb:cc:00:00:02": { "mac": "aa:bb:cc:00:00:02", "…": "…" } },
                          "merge": { "aa:bb:cc:00:00:01": { "down_bps": 48211, "spark_down_mbps": [0, 0.1] } },
                          "sub": { "aa:bb:cc:00:00:01": { "link": { "signal_dbm": -58, "inactive_ms": 20 },
                                                          "flows": { "0": ["203.0.113.40", "tcp", 443, 9911] } } } } } }
```

Applying it to the document with id `from`, in this order:

1. `set`: each key's value replaces the top-level value.
2. `merge`: for each key, the named members replace the members of that top-level object (the
   other members stay: `history.totals` without the bars, the moving numbers of `router` and
   `wan`).
3. `lists` (`devices`, `offline`), each part optional:
   - `order` is the whole list's new order, by `mac`, left out when membership and order did
     not change. A member that is not in `order` has left the list.
   - `set` holds whole members, by `mac`: new ones, and changed ones the router could not send
     in pieces.
   - `merge` holds, by `mac`, the fields of a member that changed; each replaces that field.
   - `sub` holds, by `mac` and field, what changed inside a field. For a field that is an object
     (`link`): its members by name; each replaces that member, the others stay. For a field that
     is a list (`flows`): its elements by place, counted from 0 (`"0"`, `"1"`, …); each replaces
     that element, and the list keeps its length.

   A `merge` or `sub` entry for a member the list does not hold, a `sub` entry for a field that
   is neither an object nor a list, or a place the list does not have, means the delta was not
   made from this document: throw it away.
4. `del`: top-level keys to remove.

Nothing is ever removed by `merge` or `sub`: when a member or a field goes away, or a list
changes its length, the value around it travels whole (in `set`, or as a whole field in `merge`).

The result must have the id `to`; a caller that finds otherwise, or whose document is not
`from`, throws the delta away and asks for the whole document. `ev` is the events revision of
the document the delta leads to (the `X-Lookout-Ev` value), present while the document has
events. `you` is never part of a delta: it stays as the last whole document gave it.

Every part is optional. A list whose members cannot be told apart by `mac` travels whole in
`set`. A value's first change since the router started keeping deltas travels whole. A tick has
no delta when the delta would be more than a quarter of the document (the document is sent
compressed and is then the shorter answer), when its second is the previous tick's, and while
nobody has asked for the state in the last seconds (the first ticks after a page opens).

`GET op=events` (optionally `&since=<id>`) sends the same deltas as server-sent events, one per
tick: `event: delta` with the delta as `data`, or `event: resync` (`data: {}`) when the tick has
no delta and the caller should ask `op=state`. Comment lines (`: beat`) keep a quiet stream
open. The stream ends after ten minutes; open the next one. It exists only where the web server
is lookout's own daemon (the OpenWrt package): a full `op=state` answer then carries
`X-Lookout-Push: 1`. Anywhere else it answers `404 {"error":"push"}`.

### Remote access (`op=remote`)

Read only: Tailscale and a Cloudflare Tunnel that were set up outside lookout
(`lib/lookout/remote_status.lua`). Command lines, tokens, auth URLs and the tailnet owner are never
included.

```
{ managed: false,
  tailscale:  { installed, running, state?: Running|NeedsLogin|NeedsMachineAuth|Stopped|Starting|NoState,
                name?, ip4?, ip6?, version?, rss_kb? },
  cloudflare: { installed, running, connections?, version?, rss_kb? } }
```

`connections` is cloudflared's open links to Cloudflare's edge (normally 4), from its metrics
endpoint (`127.0.0.1:20241` to `:20245`); absent when that endpoint is off.

### Updates (`op=update`, `POST op=update_check`, `POST op=update_install`)

Is a newer lookout out (`lib/lookout/update.lua` `view()` of `<run>/update.json`, which the
collector's check (every 6 hours) writes; `POST op=update_check` checks now and answers the same document).

```
{ v: 1, current: "0.9.8" | "dev", status: ok|error|never|dev, auto: bool,
  tried?, checked?: unix s, error?: "unreachable", latest?: "0.9.9", newer: bool,
  notes: [ { version, title?, intro?, sections: [ { h?, p?, items: [text] } ], more? } ], more: n,
  notes_missing?: true, was?: { from, notes: [...] },
  command: "wget -qO- https://lookout.rohitm.dev/install.sh | sh", link: <release page>,
  install?: { can: bool, why?: dev|no_update|setup|kind|running,
              job?: { id, done, ok?, from, to, t0, t1?, error?: download|install|start|stopped|kind|spawn|failed,
                      reason?, rolled_back?: true, tail?: [line],
                      steps: [ { id: download|install|start|rollback, text, status, detail?, tech? } ] } } }
```

`current` drops the package's release number (`0.9.8-r1` is `0.9.8`); `dev` (no `VERSION` file)
never checks. `notes` holds the releases newer than `current` up to `latest`, newest first (at
most 6, then `more`; 12 items each, then the release's `more`; 400 characters an item), cut from
the release's `CHANGELOG.md`; `### Development` sections are left out. `status: error` keeps the
last good check's `latest` and `notes`. `was` is what changed in the update this install now
runs (from the collector's start after it), until the next update or a restart of the router
(`<run>` is in RAM); the first check after an update fills it in when the last check had no notes
for that release. `command` is the one for this install: a standalone one (not the package, and not a
profile with `installer_finds`) adds `LOOKOUT_KIND=generic` and, outside `/opt/lookout`, its
`LOOKOUT_DIR`. `auto` is
`features.update_check` (default on).

`install` is "Update now" (`lib/lookout/update_install.lua`): `can` when a newer version is out,
setup is complete, this install is a package or a standalone one, and no update runs. `job` is the
running one, or the last one (a day): its steps, and when it failed, `reason` (the installer's own
message, its last `lookout: ...` line), `tail` (the last 15 lines it printed) and `rolled_back`
(the old version was put back). A job whose runner is gone reads `done`, `error: "stopped"`.
`POST op=update_install` (no arguments: it installs the latest release; the runner asks the
download site again first, so `job.to` can be newer than `latest`) answers `{ ok, id }` once the
runner has started, or refuses with `update_<why>` (and `update_spawn`); then the page asks
`op=update` every 2 s, through the restart.

### Wi-Fi channels (`op=channels`)

The Channels page's document ([schema/channels.v1.schema.json](schema/channels.v1.schema.json)),
built by `lib/lookout/wifienv.lua`. The collector rebuilds `<run>/channels.json` at most once a
minute (every 15 s for 5 min after a change), and only while this op keeps being asked; the
first ask waits up to 3 s for it. Building it scans nothing and changes nothing.

```
{ v: 1, t, unsupported?: true, pending?: true, error?, can_change?: true,
  change?: { at, radio, band, ch, width?, restore?: true, eta_s },
  radios: [ { id, band: "2.4"|"5"|"6", ssid?, channel, width_mhz, width_set_mhz?, widths_mhz?: int[], channel_set?: <ch>|"auto",
              allowed: [ { ch, dfs?: true, barred?: true } ],
              busy: { "<ch>": <% of time busy> }, busy_src?: "survey"|"chan_info",
              nets: [ { bssid, ssid?, ch, width_mhz, below?: true, signal_dbm, gen?: 4|5|6|7 } ],
              scanned_at? } ],
  radar_week: [ { at, radio, ch? } ] }
```

- `width_set_mhz` wider than `width_mhz`: on 5 GHz the radio heard radar and narrowed (many
  drivers stay narrow until the radio restarts); on 2.4 GHz neighbours forced 20/40 MHz
  coexistence.
- Sources: a profile's own module (`wifi_env`; the Airtel AOT5222ZY reads its Realtek driver's
  proc files: `busy` is 100 minus the driver's per-channel clear score; a score of 0 is no reading,
  as after a reboot), else `iw` scan and survey
  dumps, `iw phy` and hostapd's `DFS-RADAR-DETECTED` log lines. A router whose driver must not be
  surveyed (`quirks.wifi_survey = false`) and has no module of its own answers `unsupported`.
- Radar heard is logged to `<data>/radar.json` (a month, at most 100 events) about once a minute
  whatever the page is doing; `radar_week` is the last 7 days of it.
- `nets` is what the driver holds from its own last scan, and many radios only scan when they
  start (hostapd with auto channel, or 2.4 GHz coexistence). An empty `nets` with no `scanned_at`
  may mean no scan, so the page never calls the band clear from it.
- A channel missing from `busy` has no reading. The page lists that choice without a number and
  recommends no move while the channels in use have none.
- Empty lists can arrive as `{}` (Lua cannot tell an empty list from an empty object).

**Changing a channel** (`POST op=chan_set { band, ch?, width?, restore? }`, when `can_change`):
moves a radio to `ch` at `width` (5 GHz: the set width when left out; 2.4 GHz: left alone), or
with `restore: true` back to its set channel and width (the cure for a radio narrowed by radar).
`wifienv.plan` checks it against the last document: every 20 MHz channel of the block must be
allowed and not `barred`, a radar channel is refused for 30 min after radar on that radio
(`radar`), one change per 90 s (`busy`), and a document older than 10 min is `stale`. The answer
`{ ok, ch, width?, restore?, eta_s }` comes back before the radio goes down (the change starts
2 s later in the background); `change` in the document then says it is under way, and that radio
is missing from `radios` while it restarts. Devices on that band lose Wi-Fi for about `eta_s`.
The Airtel AOT5222ZY changes it through the vendor settings service (`ccctest`, auto channel off).
Its Wi-Fi daemon ignores a request that rewrites the same values, so a restore there moves the
primary to another non-radar channel of the same block (36 <-> 40 for 36-64): one restart of that
radio only (checked on the router 2026-12-08: 80 -> 160 MHz, the 2.4 GHz radio kept running).
The router reset itself (watchdog) 3.5 min after that restore, so its profile sets
`wifi_change = false`: no `can_change`, and `chan_set` answers `unsupported`.
Stock OpenWrt changes it through UCI `wireless` and `wifi down/up <radio>`.

### Device activity

`devices[].link.latency_ms` is an optional round-trip reading from the router to the client, less than one minute old. VPN connections may include `ip4`, `endpoint`, `down_bps` and `up_bps` when the interface reports them.

In `op=day`, `dev[mac].flw` contains at most 150 recent traffic samples in time order. A row is `[unix_seconds, app_or_empty, host_or_ip, remote_ip, protocol, port, rx_bytes, tx_bytes]`.
Older records with `dst2` and no `remote_flows` flag stored the client IP in column four. Use the host label alone for those rows. When appending to one of these days, the collector clears the client addresses, orders the rows oldest first and sets `remote_flows` to true. An empty remote IP means the address is unknown. Bytes are measured changes from the device’s perspective. Consecutive observations of one destination and port within a minute may share a row. The list requires site recording and working flow counters. App lookup counts (`app`) and measured app bytes (`ab`) are independent totals.

### Performance (`op=perf`)

Optional fields include `cpu_cores` (percent busy per core), `cpu_split` (user, sys, irq and idle percentages), `intr_s` (interrupts per second) and `mem` counters for buffers, cached pages, slab, reclaimable and non-reclaimable slab, and swap in bytes.

The Performance page's document ([schema/perf.v1.schema.json](schema/perf.v1.schema.json)),
is built by `lib/lookout/analytics/perf.lua`. Monitoring defaults on. To stop the sampler, send
`POST op=features` with `{"performance":false}` or set `option performance '0'` in the
`features` section. When off, `op=perf` returns `{ v: 1, disabled: true }` immediately without
requesting a scan. Clients stop polling until the state reports monitoring is enabled again.

While enabled, the collector scans processes on the first tick due after 30 seconds in the
background or 10 seconds while this page is open. While the page is open it also writes `<run>/perf.json` (at once from the last reading when the page opens). The
first ask waits up to 3 s for it, then answers `{ v: 1, pending: true }`; so does an ask that finds
only a file over 2 min old.
Off in replay and one-shot runs.

```
{ v: 1, t, every, cores?, cpu_pct?, load?: [1 min, 5 min, 15 min], temp_c?,
  mem?: { total, avail, free, cache, files, services, core },            bytes
  groups?: [ { id, svc?, cpu_pct?, mem_bytes?, n?, top: [ { pid, name, cpu_pct?, mem_bytes? } ] } ],
  hist: { h: ring, d: ring } }
ring = { sec: 60|300, t: [bucket start], cpu: [tenths of %], mem: [kB used], g: { <id>: [tenths of %] } }
```

- Shares are percent of the whole processor (every core), over the time since the reading
  before (`cpu_pct`, `groups[].cpu_pct`) or over the bucket (`hist`). `hist` gives them as whole
  tenths of a percent (123 is 12.3%): the JSON encoder writes fractions with 17 digits.
- Group ids: `net` (the kernel's interrupt and softirq time from `/proc/stat`, plus its NAPI and
  threaded-interrupt threads; no memory of its own), `wifi`, `ads`, `lookout`, `dns`, `sys` (the
  router's own system, kernel threads, and programs that came and went between readings), and
  `svc:<name>` for any other procd service. A process belongs to the nearest parent procd started
  as a service (`ubus call service list`, read every 2 min), else to its name, else for a script
  to `lookout` when its command line names lookout, else to its parent's group.
- Process ticks are scaled down (never up) to the busy time less `net`: without IRQ time
  accounting the kernel also charges softirq ticks to the task it interrupted. `ksoftirqd` is
  counted in `net` only. When a parent reaps a child, its waited-for ticks jump by the child's
  whole life: what the reading before already saw of the child is taken back.
- Memory: a process's private memory is `statm` resident minus shared. `services` adds them up,
  `files` is `Shmem` (tmpfs, the RAM disk), `cache` is `Buffers + Cached - Shmem + SReclaimable`,
  `core` is what is left. `hist.*.mem` is `total - avail` in kB, as Home counts it.
- `top` names a process by `comm`, or a script by its file name (the interpreter's first
  argument, only when it is a plain path); never by its arguments.
- `hist.h` is 60 x 1 min, `hist.d` 288 x 5 min. A jump in `t` is a gap (lookout was stopped). The
  history is saved to `<run>/perf-hist.json` (RAM) every minute and on a clean stop: a restart of
  lookout keeps it, losing only the minute it stopped in; a reboot does not. A group that used nothing in the whole ring leaves `g`.
- An empty `g` arrives as `[]` (the encoder writes every empty table as a list).

### The router report (`lookout doctor --report`)

A file people attach to a GitHub issue so a maintainer can add their router
([docs/profiles.md](profiles.md)). Version 1:

```
{ lookout_report: 1, lookout: "<version>", generated: "YYYY-MM-DD", redacted: true,
  redaction: { macs, ipv4, ipv6, names, ssids, domains, secrets },   (counts of replaced values)
  doctor: <the doctor report, redacted>,
  inputs: { "cmd/<command, as a replay file name>": "<output>", "fs/<path>": "<contents>", "fs/<dir>/": "" },
  dropped?: <items left out over the 1 MB limit> }
```

`inputs` uses the replay fixture layout (`lib/lookout/replay.lua`), so
`dev/report-to-fixture.lua` unpacks it into `tests/fixtures/<id>/`. lookout's own files
(key, setup code, tokens, device names, DNS logs) and `/etc/shadow`, `/etc/passwd`,
`/etc/dropbear` are never read into it.

## Example

The Airtel fixture after a 9-tick loop (`tests/golden/airtel-v2/loop/run/state.json`), arrays
cut to two entries and number series to four, keys reordered for reading, `you` added as
`api.lua` does:

```json
{
  "schema": 2,
  "ts": 1796488866,
  "interval_s": 2,
  "you": {"mac": "02:00:5e:10:00:02", "ip": "192.168.1.12"},
  "caps": {
    "dns": {"ok": true, "src": "dnsmasq"},
    "adblock": {"ok": true, "src": "hosts", "managed": true},
    "sync": {"ok": true, "src": "turso"},
    "vendor": ["ssh_guard", "reboot_log"],
    "profile": "airtel-aot5222zy",
    "wifi": {"ok": true, "src": "iw"},
    "wifi_retries": {"ok": true, "src": "iw"},
    "wired_hosts": {"ok": true, "src": "neigh"},
    "host_rates": {"ok": true, "src": "station"},
    "flows": {"ok": true, "src": "procfs"},
    "flow_bytes": {"ok": false, "why": "hw_fastpath", "offload": {"hardware": true}},
    "dns_blocked": {"ok": true},
    "block": {"ok": true, "src": "iptables"},
    "capture": {"ok": true, "src": "tcpdump"},
    "crash": {"ok": true, "src": "pstore"},
    "mdns": {"ok": true, "src": "lookout"},
    "geo": {"ok": false, "why": "geo_db_missing"},
    "ipv6": {"ok": true, "src": "neigh"}
  },
  "router": {
    "vendor": "Airtel",
    "model": "AOT5222ZY",
    "soc": "Realtek RTL9607F",
    "firmware": "AOT5222ZY_V1.0.9",
    "kernel": "5.10.138",
    "uptime_s": 400,
    "cpu_pct": 38,
    "load1": 5.05,
    "mem_total_bytes": 488062976,
    "mem_avail_bytes": 219037696,
    "conntrack": {"count": 34, "max": 30000},
    "cpu_hist": [0, 38, 38, 38],
    "mem_hist": [55.1, 55.1, 55.1, 55.1],
    "storage": [
      {
        "role": "data",
        "path": "/tmp/app/lookout",
        "tier": "flash",
        "total_bytes": 173600768,
        "used_bytes": 19865600,
        "free_bytes": 148783104
      },
      {
        "role": "run",
        "path": "/tmp",
        "tier": "ram",
        "total_bytes": 244031488,
        "used_bytes": 9433088,
        "free_bytes": 234598400
      }
    ],
    "self": {"collector_rss_bytes": 6266880, "data_bytes": 21504, "run_bytes": 4096, "written_today_bytes": 34113}
  },
  "wan": {
    "ifname": "ppp111",
    "l3_ifname": "ppp111",
    "up": true,
    "ip4": "100.64.0.77",
    "peer": "198.51.100.1",
    "isp": "Airtel Fiber",
    "down_bps": 128000000,
    "up_bps": 4480000,
    "today_rx_bytes": 80626349199,
    "today_tx_bytes": 13016607558,
    "spark_down_mbps": [0, 128, 128, 128],
    "latency_ms": {"isp": 2.931, "cloudflare": 4.054, "google": 6.212}
  },
  "lan": {
    "segments": [
      {
        "role": "lan",
        "ifname": "br0",
        "ip4": "192.168.1.1",
        "id": "lan",
        "cidr4": "192.168.1.0/24",
        "prefixes6": []
      }
    ]
  },
  "radios": [
    {
      "id": "wlan0",
      "band": "5",
      "channel": 36,
      "freq_mhz": 5180,
      "width_mhz": 160,
      "txpower_dbm": 12,
      "bss": [{"ifname": "wlan0", "ssid": "ExampleNet-5G", "bssid": "02:00:5e:00:00:f0", "segment": "lan", "stations": 5}]
    },
    {
      "id": "wlan1",
      "band": "2.4",
      "channel": 11,
      "freq_mhz": 2462,
      "width_mhz": 20,
      "txpower_dbm": 12,
      "bss": [{"ifname": "wlan1", "ssid": "ExampleNet-2G", "bssid": "02:00:5e:00:00:f1", "segment": "lan", "stations": 1}]
    }
  ],
  "devices": [
    {
      "dns": {"domains": [["music.youtube.com", 1], ["i.ytimg.com", 1]], "apps": [["YouTube", 2]], "blocked_today": 3},
      "flows": [
        ["rr3---sn-ci5gup-qxa6.googlevideo.com", "tcp", 443, 81290555, "YouTube"],
        ["rr3---sn-ci5gup-qxa6.googlevideo.com", "udp", 443, 21240555, "YouTube"]
      ],
      "ip4": "192.168.1.11",
      "ip6": ["2001:db8:1c30:16fd:82cc:5eff:fe10:1", "fe80::0:5eff:fe10:1"],
      "down_bps": 112000000,
      "up_bps": 3600000,
      "spark_down_mbps": [0, 112, 112, 112],
      "segment": "lan",
      "mac": "02:00:5e:10:00:01",
      "host": "Phone-A",
      "first_seen": 1796402850,
      "blocked": false,
      "link": {
        "ifname": "wlan0",
        "band": "5",
        "channel": 36,
        "ssid": "ExampleNet-5G",
        "type": "wifi",
        "radio": "wlan0",
        "signal_dbm": -52,
        "tx_rate_bps": 600400000,
        "rx_rate_bps": 720600000,
        "retry_pct": 13.5,
        "inactive_ms": 130,
        "standard": "ax"
      },
      "rate_src": "station",
      "act": [0.5, 1.2, 3.4, 0],
      "sig_hist": [-52, -51, -50, -53],
      "using": {"apps": [["YouTube", 4, 1796488866, 0], ["WhatsApp", 1, 1796488866, 0]], "sites": [], "ips": 0}
    },
    {
      "dns": {
        "domains": [["api.github.com", 1], ["cdn.steamcontent.com", 1]],
        "apps": [["GitHub", 1], ["Steam", 1]],
        "blocked_today": 0
      },
      "flows": [["cdn.steamcontent.com", "tcp", 443, 52300000, "Steam"], ["claude.ai", "tcp", 443, 153000, "Claude"]],
      "ip4": "192.168.1.12",
      "ip6": ["2001:db8:1c30:16fd:82cc:5eff:fe10:2", "fe80::0:5eff:fe10:2"],
      "down_bps": 2080000,
      "up_bps": 328000,
      "spark_down_mbps": [0, 2.08, 2.08, 2.08],
      "segment": "lan",
      "mac": "02:00:5e:10:00:02",
      "host": "Laptop-B",
      "first_seen": 1796488850,
      "blocked": false,
      "link": {
        "ifname": "wlan0",
        "band": "5",
        "channel": 36,
        "ssid": "ExampleNet-5G",
        "type": "wifi",
        "radio": "wlan0",
        "signal_dbm": -47,
        "tx_rate_bps": 433300000,
        "rx_rate_bps": 780000000,
        "retry_pct": 13.5,
        "inactive_ms": 1200,
        "standard": "ac"
      },
      "rate_src": "station",
      "act": [],
      "sig_hist": [],
      "using": {
        "apps": [["Claude", 1, 1796488866, 0], ["GitHub", 1, 1796488866, 0]],
        "sites": [],
        "ips": 16,
        "p2p": [6881, 16]
      }
    }
  ],
  "offline": [
    {"ip4": "192.168.1.16", "mac": "02:00:5e:10:00:06", "last_seen": 1796488852, "blocked": false},
    {"ip4": "192.168.1.18", "mac": "02:00:5e:10:00:08", "last_seen": 1796481650, "blocked": true}
  ],
  "wifi_health": {"retry_hist": {"2.4": [0, 0, 0, 0], "5": [0, 0, 0, 0]}},
  "dns": {
    "apps": [["YouTube", 2], ["Netflix", 1]],
    "source": "dnsmasq",
    "logging": true,
    "today": {"blocked": 78, "queries": 4107, "cached": 1203, "forwarded": 2803, "failed": 12}
  },
  "adblock": {
    "managed": true,
    "count": 81234,
    "blocked_today": 78,
    "on": true,
    "updated": 1796480000,
    "busy": false,
    "allow": ["allowed.example.com"],
    "top": [["ads.example.net", 40], ["tracker.example.net", 38]]
  },
  "feed": [
    [1796488860, "192.168.1.12", "cdn.steamcontent.com", "tcp", 443, 52300000],
    [1796488860, "192.168.1.17", "gateway.icloud.com", "tcp", 443, 11000]
  ],
  "history": {
    "totals": {"h1": {"rx_bytes": 32782099389, "tx_bytes": 10199357748, "wifi_bytes": 10026960190, "span_s": 2466}},
    "h1": {
      "d": [12, 13.3, 14.6, 15.9],
      "u": [0.8, 0.9, 1, 1.1],
      "w": [30.1, 32.1, 34.1, 36.1],
      "c": [900, 901, 902, 903]
    },
    "d1": {"d": [9, 9.9, 10.8, 11.7], "u": [0.6, 0.7, 0.8, 0.9], "w": [22, 23.5, 25, 26.5], "c": [850, 851, 852, 853]},
    "w1": {"d": [6, 6.7, 7.4, 8.1], "u": [0.4, 0.5, 0.5, 0.6], "w": [15, 16, 17, 18], "c": [700, 701, 702, 703]},
    "m1": {"d": [8.1, 8.2, 8.3, 8.5], "u": [0.6, 0.6, 0.6, 0.6], "w": [18, 18.2, 18.3, 18.5], "c": [706, 712, 718, 724]}
  },
  "days": ["2026-11-20", "2026-12-04", "2026-12-05"],
  "events": [
    [1795911185, "router", "reboot", "Router restarted remotely by the internet provider."],
    [1795997880, "router", "reboot", "Router restarted after a power cut or a press of the power button."]
  ],
  "sync": {"on": true, "last_ok": 1796485000, "queued": 37},
  "setup": {"tier": "full", "topology": "router"},
  "health": [],
  "vendor": {
    "ssh_guard": {
      "ok": true,
      "firmware": "AOT5222ZY_V1.0.9",
      "type": "all",
      "listening": true,
      "iface": "LAN",
      "port": 22,
      "checked": 1796488850
    }
  }
}
```

## Version history

| Schema | Phase | Change |
|---|---|---|
| 1 | before the refactor | Airtel-only document (`v: 1`); still served on `op=state&v=1`. |
| 2 | 3 (2026-12-07) | This document. |
| 2 | 3 + 5 integration (2026-12-07) | Fields added, no version change: `features`, `wans[]`, wired `link.port` with `rate_src: "port"`, segment roles. |
| 2 | 8 (2026-12-07) | Fields added, no version change: `wan.home_cc`, `app_bytes`, `devices[].app_bytes`, `router.storage[].mode` / `fallback`, `router.self.write_budget_bytes`, `caps.flow_bytes.measured`, `adblock.link`, `health` items `storage_missing` and `write_budget`, `dns.source` `adguard`, `rate_src` `flows` / `nlbwmon` in use. |
| 2 | 9 (2026-12-07) | No change to the state document. API: `op=login`, `op=logout`, `op=remote`, `X-Lookout: 1` on every POST; router report version 1. |
| 2 | Channels (2026-12-08) | No change to the state document. API: `op=channels` (channels document version 1) and `POST op=chan_set`. |
| 2 | Access points (2026-12-09) | Field added, no version change: `nodes[]`, event kind `ap`, health item `ap_down`. API: `POST op=ap_add`, `op=ap_rename`, `op=ap_remove`. |
| 2 | Access points that share their devices (2026-12-09) | Fields added, no version change: `nodes[]` `source: "ubus"`, states `stale`, `auth`, `unsupported`, `https_only`, `moved`, `invalid`, `last_poll`, `uptime_s`, `load1`, `mem_total_bytes`, `mem_avail_bytes`, `firmware`, `stations`, `radios`, `uplink`; `radios[].node`, `busy_pct`; `devices[].link.node`, `age_s`, `held`; `devices[].roams`; event kind `roam`; `caps.aps`; health item `ap_feed`; `nodes[]` state `setup`, `why` `helper` and `not_asked` with `stale`, `checked`. API: `POST op=ap_setup`, `op=ap_check`, `op=ap_unlink`; `op=ap_remove` adds `removal`. |
| 2 | Roaming (2026-12-09) | Fields added, no version change: `devices[].roams` keeps 24 h (at most 50, was 20) with a sixth item `signal_before_dbm`, kept with hist.json; `devices[].roam_sig`; `roaming`. `devices[].roams_today`; `offline[]` gets `roams`, `roams_today`, `roam_sig`. Roam events: one line per run of moves (a run still going after 10 min is logged then), at most 6 a device an hour. API unchanged. |
| 2 | 0.9.6 (2026-12-10) | Fields added, no version change: `adblock.engine`, `adblock.lists`, `adblock.adguard`; `wan.isp` detected when nothing names it. API: `POST op=adguard_install`, `op=adguard_remove`, `op=adguard_login`, `op=geo_update`. |
| 2 | 1.0.1 (2026-12-11) | No change to the state document. API: `op=perf` (performance document version 1). |
| 2 | Bridge mode (2026-12-10) | Fields added, no version change: `uplink.kind` (`bridge`); check reason `bridge_mode` (`wan.detect`, `wan.counters`). |
| 2 | Update notices (0.9.9) | No change to the state document. API: `op=update` (update document version 1, with `install`), `POST op=update_check` and `POST op=update_install`; `features.update_check`. |
| 2 | 0.9.10 (2026-12-10) | Fields added, no version change: `adblock.extra_list`, `adblock.rss_bytes`, `adblock.adguard.mem_bytes`, `mem_free_bytes`, `mem_need_bytes`; `adblock.adguard.why` `memory`. API: `POST op=adguard_drop_list`. |
| 2 | lookout on the access point (2026-12-09) | Fields added, no version change: `nodes[]` `source: "feed"`, `via`, `ports`, states `old` and `newer`, `flash_total_kb`, `flash_avail_kb`, `target`, `rootfs_type`, `os_version`; `feeding`. API: `POST op=ap_pair` (`renew`; error `cannot_host`), `op=feed_pair`, `op=feed_unpair`, `GET op=feed` (bearer token); `op=ap_check` takes `via` and `port`. |
| 2 | Live joins and leaves (2026-12-09) | Fields added, no version change: `nodes[].live` (`on`, `off`, `needs_permission`); `offline[]` `left_at`, `left_why`; `leave` lines with the reason and drop-out lines; a live join line without a signal. API unchanged; the setup command's sign-in may now follow joins and leaves. |
| 2 | Speeds on access points (2026-12-09) | Value added, no version change: `devices[].rate_src` `ap` (a device on an access point that shares its devices, from that access point's byte counters). API unchanged. |
| 2 | Boxes plugged into boxes (2026-12-10) | Field added, no version change: `nodes[].parent` (`node`, `port`). A box that did not find the way to the main router lists no MACs on its ports. API unchanged. |
| 2 | Private link to access points (2026-12-10) | Fields added, no version change: `nodes[].transport` (`ssh`, `http`), `nodes[].ssh` on `self`, states `wrong_key` and `no_ssh`; `nodes[].ports` also for `source: "ubus"` over the private link. API: `op=ap_setup` takes `renew` and answers `transport` (no `user` over SSH); `op=ap_pair` answers `transport`. |
| 2 | Per-device VPN (2026-12-10) | Fields added, no version change: `caps.vpn` (`flush`; `needs_nftables`, `ap_mode`, `marks_in_use`), `vpn` (`max`, `other`, `conns[]`, `found`), `devices[].vpn` and `offline[].vpn`, `devices[].fwd` and `offline[].fwd` (port forwards, while a connection exists), health items `vpn_down`, `vpn_missing` and `vpn_rules`. API: `POST op=vpn_device`, `op=vpn_conn`, `op=vpn_apply`, `op=vpn_job`, `op=vpn_keygen`, `op=vpn_plan`, `GET op=vpn`; VPN jobs through `GET /api/remote/job`. |
