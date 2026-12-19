# Changelog

All notable changes to lookout. Versions follow `packaging/VERSION`; the packages are
`<version>-r<release>`.

## 2.0.1

- Install the latest release when Update now starts

## Unreleased

### Changed

- **The package runs its own web server, and the dashboard asks for less.** Measured in the
  OpenWrt 25.12 test image against 2.0.0 with its two later fixes, with a recorded 13-device
  network and one page open
  (processor time is the web server's and everything it starts):
  - The OpenWrt package's web server is now lookout's own (`httpd.lua --daemon`), one process
    that keeps the API loaded and serves every connection from one loop. A request no longer
    starts a new program. One refresh of the live page cost 14.0 ms of processor time and two
    new processes; it now costs 0.21 ms and none (67 times less), and is answered in 0.2 ms
    instead of 13.9 ms. A refresh that finds nothing new: 3.9 ms, now 0.02 ms. The server takes
    about 2.5 MB of memory while it runs and no processor time while nobody is connected.
    Changes (saving a setting, the setup steps) and slow requests still get a process of their
    own, so one slow request never holds up another viewer. `uhttpd` is no longer a dependency
    of the package; LuCI keeps using its own. The generic and Airtel tarballs are unchanged.
  - The page asks for what changed since the document it holds (`op=state&since=`). The answer
    names, for each device, only the fields that moved, and inside `link` and the connection
    list only the members that did. It is 0.9 kB on a quiet tick and 2.7 kB with a third of the
    devices busy, where the whole document is 3.7 kB compressed; with every device busy it is
    about the document's size (4.1 kB), and past a quarter of the uncompressed document the
    page gets the document. Nothing is compressed for it, so no process is started. Working
    out the changes costs the collector 0.22 ms a tick while someone is looking (0.29 ms to
    0.51 ms for this network) and nothing while nobody is.
  - On a package install a live page opens one stream (`op=events`) and each tick arrives by
    itself about 0.13 s after the collector wrote it, instead of at the next refresh up to 2 s
    later. This costs the router more than asking does: 0.55 ms of processor time a tick
    against 0.21 ms for a refresh, because the server has to look for the next document. The
    page goes back to asking on any doubt, on slow links, and when hidden.
  - Scripts and stylesheets over 2 kB are stored only compressed in the package and sent as
    they are. The installed files take 951 kB less (3.06 MB to 2.11 MB); on a compressed flash
    filesystem the modelled saving is about 148 kB (1.32 MB to 1.17 MB). The package file itself
    stays the same size (within 1%).
  - A script or stylesheet address now carries a hash of the file, not its time: two releases
    of the package can carry the same file times, and a browser or a cache in front of the
    router would have kept the old file.
  - The CGI entry's short path for the live document (standalone installs behind `uhttpd`)
    never ran: it looked for the setup state in the wrong section of the settings. It runs now
    and takes 3.9 ms where the full path takes 14.0 ms (2.4 ms when only changes are asked for).
- **Lower live CPU, RAM, and flash usage on routers**:
  - Eliminated per-tick `iw`, `bridge fdb`, and `ping | sed | head` shell forks (`wifi_hostapd` reads `ubus iwinfo assoclist`, `hosts_fdb` prefers zero-fork sysfs `brforward`, latency probes parse `ping` in Lua, and the OpenWrt package now depends on `libubus-lua`).
  - Throttled AdGuard Home query-log polling to the connection-scan cadence (10s viewed / 30s idle) and cached credentials by mtime/size.
  - Slowed browser polling on non-live pages to 6s local / 10s remote.
  - Finished Insights days are kept as JSON text, and a save writes the pieces to the file without joining them first. With 35 days of 20 devices: a save takes 0.21 ms instead of 4.5 ms, Insights holds 197 kB instead of 927 kB, and a save leaves 10 kB of garbage instead of 159 kB.
  - A device's connection rows for the day are kept as one flat array instead of one table per row.
  - Stripped Lua debug info in RAM, bounded DNS caches with `low_mem` caps and wall-time decay, compacted sync queue rows with RAM-scaled outbox caps, unloaded idle command handlers, and added on-demand `memdump` census (`touch <run>/memdump`).
  - Token-aware JS compaction in `packaging/stage.sh` shaves ~128 KB raw off staged web scripts.

### Fixed

- **Update now** checks for the latest release again before it downloads anything. A router
  whose last update check came before a newer release installs that newer release instead of
  the one the check found.

## 2.0.0: much faster, half the RAM, smaller on flash

### Changed

- Up to 204x faster storage checks, 136x faster temperature reads, 11x faster interface
  scans, 5x faster live snapshots, and 44% faster connection scanning (95% smaller spikes).
- Built-in dashboard loads 15-41x faster, live API answers 9x faster, and browser skips
  hidden or unchanged redraws.
- 35-55% less router RAM (~3.2 MB idle) with automatic low-memory mode on <=128 MB routers.
- ~570-600 KB smaller on flash, skips unchanged history writes, and uses offline system fonts.

### Added

- 6 GHz Wi-Fi room coverage with tri-band comparison and band-pinned advice.

### Fixed

- Big-endian MIPS IPv4 addresses, NTP clock-jump skew, 32-bit counter wraps, and HT MCS 32 /
  6 GHz Wi-Fi reporting.
- Verified cloud sync replies, upload/ad-blocker locking, IPv6 TLS checks, and HTTP framing.

### Development

- Automated CI across OpenWrt 24.10 & 25.12, UI, Worker, API contract, schema, and docs.

## 1.0.8

### Added

- Turn **Performance monitoring** off or on from **Performance** or **Settings → Recording & history**.
  Turning it off stops background scans and history updates for processor and memory use by service.

## 1.0.7: a year of history on a USB drive, and a deeper device page

### Added

- **History on a USB drive**: keep up to 12 months of daily usage, Insights and Data map
  history on a USB drive, without cloud sync. Setup checks the drive has room first.
- **Settings → Recording & history** shows free space, how many days fit, and how much space
  each history length needs. Without a USB drive you can keep up to 90 days on the router if
  it has room, or 7 days in memory.
- **Use the AdGuard Home you already run** (Settings → Blocking): lookout shows whether it is
  protecting, filtering and how big its lists are, without changing your DNS or reinstalling it.
- **A device's page has four tabs**: Overview (route, apps, live speeds), Activity (lookups and
  connections you can search, sort and pause), Logs (joins, leaves, band and access point
  changes) and Controls (block, VPN, capture, pause recording, erase history).
- **Erase all history** (Settings → Recording) clears saved activity and pending uploads for
  every device. Network settings and privacy choices stay.
- **Blocked domains**: block exact site names with the built-in blocker, even with the
  automatic list off.
- **VPN**: open Connection details on a VPN card for its address, endpoint, last handshake,
  speeds and totals.
- **Performance**: Processor details (each core) and Memory details (free, cache, buffers, swap).
- **Data map**: choose your home country. It sets where the map starts and what counts as
  international.

### Changed

- Settings is split into six sections. Pick one from the sidebar, or from the list on a phone.
- Device names: a name you set comes first, then the router's DHCP name, then names the device
  announces. Garbled names are ignored.
- Router temperature uses the hardware sensors when the router has no thermal zones.

### Fixed

- Cloud sync to Turso said "nothing sent yet" for destinations added in Settings, even while
  uploads worked. It now shows the last upload and any error.
- If an ad blocker install is cut off, you can retry it before setup ends. Packages and settings
  you already had are left alone.
- Connectivity Logs were empty on some routers.
- On phones, tapping a device sometimes did nothing while the list refreshed.
- Data map's Today showed the wrong day when your time zone is ahead of UTC.

### Development

- Test downloads build from the staging branch; stable releases build from main.

## 1.0.6

### Changed

- **Devices** (#28, #69, #75) uses local names, models and advertised services to
  identify devices. Search by manufacturer or model and open **Name and type** to
  see why a device matched, choose a different type or upload a custom icon.
- **Daily usage** opens logs filtered to the selected device.
- **Privacy mode** hides the saved device type until you turn it off. Renaming a
  private device preserves that choice.
- **Cloud sync** (#70, #80) lets you choose Automatic, curl or OpenSSL for databases
  and webhooks. Automatic prefers curl with HTTPS support and falls back to OpenSSL.
  On supported routers, you can install a missing client directly from **Advanced**.
- Destination switches take effect immediately. Turning a destination on saves the
  current form, including the data sharing level. Turning it off stops uploads and
  keeps unfinished edits in the form.

### Fixed

- Lookout keeps complete records from partial device announcements and can still
  identify a device when it reports a blank manufacturer.
- Only offline devices with a valid MAC address and no current type clues can use a
  remembered type. Failed icon loads retry automatically without blocking edits.
- Dropdown arrows have consistent spacing across the dashboard and setup.
- **Turso** URLs starting with `turso://` work on the router and in the Worker,
  including URLs with a trailing slash. **Test connection** reports invalid addresses
  before asking you to re-enter a saved token.
- **Cloud sync** refreshes status during saves and installs and avoids repeated HTTPS
  client checks. Clicking the status text no longer toggles a destination. The editor
  locks while removing a destination.

## 1.0.5

- **USB history free-space check** (#57): check storage space on the active history drive (`data_dir` / USB mount) instead of router flash, eliminating false "low space" warnings when history is stored on USB.
- **Wired device & WAN speed on `swconfig` routers with flow offloading** (#57): read single-MAC `swconfig` LAN ports via `arl_table` + MIB counters, accumulate daily/minute/sparkline bytes for wired devices, and support optional `wan_port` and `device_ports` in `config network 'network'`.
- **Wi-Fi hardware channel widths** (#57): detect actual HT/VHT/HE/EHT supported widths from `iw phy <phy> info` so unsupported widths (such as 160 MHz on 802.11ac Wave 1 / QCA9880 radios) are hidden from radio cards, excluded from channel suggestions, and rejected by `chan_set`.
- **Dashboard Wi-Fi traffic with Access Points** (#57): include validated client Wi-Fi download bytes from wired-backhaul paired access points in the main dashboard's Wi-Fi traffic history and totals.
- **ISP ping on Static/DHCP IPv4 WAN** (#57): fall back to the WAN default-route gateway when no PPPoE peer address exists.
- **Wi-Fi coverage on the router's own Wi-Fi** (#57): serve 1-second local station readings from the root collector (`wifi-live.json`) so the unprivileged `lookout` web user no longer shows a blank gauge; normalize `::ffff:` IPv4-mapped IPv6 addresses, skip incomplete ARP entries, and resolve IPv6 clients.
- **Stale dashboard HTML after upgrade & transient topology guard** (#57): stamp build version into packaged HTML and emit `version` in `state.json` for a single cache-busting reload when stale HTML is cached; preserve configured router topology across transient missing WAN probes.
- **Setup dnsmasq recovery** (#65): verify a new dnsmasq daemon is running after enabling DNS query logging, recover a stopped dnsmasq automatically, and make **Retry failed step** redo the restart cleanly.

## 1.0.4

### Changed

- **Using now** (device page and Home tiles): ranks apps and sites by live per-destination speed on
  routers where connection byte counters are complete (`caps.flow_bytes.ok`), showing live Mbps on
  each active chip and attributing heavy downloads to whichever app or mirror site actually carries
  the traffic.
- Added domain recognition for `netflix.net`, `ggpht.com` (YouTube), `pvp.net` (Riot Games),
  `claudeusercontent.com`, `t3coderelay.com`, `t.co` (X), `steampipe.akamaized.net` (Steam), TCL TV
  system domains (`leiniao.com`, `tcllauncher.com`, `cedock.com`), and debrid CDNs (TorBox,
  Real-Debrid, AllDebrid, Premiumize).
- Remote access over Cloudflare Tunnel:
  - API responses larger than 1 KB are now gzip-compressed on the router before crossing the tunnel,
    cutting typical `op=state` and `op=ins` uploads by roughly 5×.
  - Conditional polling (`ETag` / `?rev=`) answers `204 No Content` when `state`, `ins`, `perf`,
    `channels` or `doctor` snapshots have not changed, and repeat `op=state` polls omit unchanged
    event history (`state-slim.json`, `?ev=`), shrinking steady-state polls to ~9 KB gzipped.
  - Faster first paint: `index.html` starts `op=state&fast=1` in parallel with page scripts (serving
    recent state immediately while waking the collector), removes the serial `/api/setup/status`
    boot round-trip, defers brand icons and update checks, lazy-loads Performance and VPN styles,
    and loads view scripts and map data in parallel.
  - Adaptive polling slows live refreshes on higher-latency links and non-live pages, pauses
    background remote-status and remote Wi-Fi coverage polls, and detects expired Cloudflare Access
    sessions with a one-click reload prompt instead of showing "Reconnecting" indefinitely.
  - Persistent HTTP/1.1 keep-alive for `httpd.lua` (with cached API module and gzipped static files)
    and a 60 s keep-alive timeout on `uhttpd` (`-k 60`).
  - Documented recommended Cloudflare Cache Rules (1-year cache on `?v=` assets, bypass on HTML and
    `/api/*`).

### Fixed

- **Setup**: turning on DNS query logging now checks that a new dnsmasq is running after the
  restart, instead of trusting the restart's exit code. If a running dnsmasq stops during the
  restart, setup starts it once. **Retry failed step** now restarts or starts dnsmasq again
  where the step left it, rather than reporting query logging as on while the old dnsmasq still
  runs. Failure messages say what state dnsmasq is in and give the command to run on the router.
- The wizard and the DNS check now say a dnsmasq restart stops DNS for a few seconds, not about
  one second.
- **Setup**: after **Continue without it**, a left-out DNS step now says what happened and the one
  command to run on the router, instead of telling you to press a Retry button that is no longer
  there.
- **Setup**: after `lookout setup --reset`, opening the new setup link in the same browser tab now
  starts setup from the first step, instead of showing the earlier run's result or First data.
- **Using now** and **Insights**: idle background apps keeping control sockets open (such as
  Netflix or YouTube on a TV) no longer steal streaming attribution from active apps or mirror
  streams; major streaming and download apps now require an open media-delivery connection when
  per-app speeds are estimated, and Insights drops stale sticky video sessions once the media
  connection closes.
- Per-app daily byte totals (`app_bytes`): retained connection baselines across transient
  `/proc/net/nf_conntrack` `seq_file` skips so long-lived flows are no longer re-counted on every
  missed read, and excluded local ULA IPv6 (`fc00::/7`) destinations from internet flows.
- `caps.flow_bytes`: added plain-language reasons in the UI for every offload/measurement state and
  refreshed `doctor.json` immediately when a coverage measurement completes.
- Remote access: fixed `bad argument #2 to 'format' (integer expected, got number)` on OpenWrt
  Lua 5.1 during daily Cloudflare Tunnel checks.
- Insights and Map: `op=history_hello` returns 404 immediately when no database sync destination is
  configured instead of spooling a background job, and the browser skips the router check altogether
  when cloud sync is off.
- Map: avoided an immediate duplicate `op=ins&map=1` fetch right after the page's parallel prefetch.

## 1.0.3

### Added

- Settings → Router: choose the router's upstream DNS provider (**Google**, **Cloudflare**, or your
  ISP's automatic servers). Works with OpenWrt's built-in `dnsmasq`, Lookout-managed AdGuard Home,
  and the Airtel AOT5222ZY watcher, and preserves the chosen provider when switching between
  AdGuard Home and the built-in blocklist.
- Home: the active DNS provider's ping time now shows first on the left of the ping bar.

### Fixed

- AdGuard Home: new installs now turn off the default 20 queries/sec `/24` LAN rate limit (which
  silently dropped DNS bursts across devices on the network), turn on optimistic caching and EDNS
  Client Subnet, and skip redundant DNSSEC lookups.
- Performance: a restart of lookout lost up to 5 minutes of the page's history, because it was saved
  only every 5 minutes. It is now saved every minute and when lookout stops, so a restart leaves a
  gap of about a minute.
- Stopping or restarting lookout while nobody had the dashboard open could cut it off before it saved
  its history: it now notices the stop within a second instead of finishing a 10-second wait.
- Performance: every stretch with no readings is shaded on both charts, and pointing at one says when
  it started and ended. Before, a gap narrower than its label had nothing to explain it.
- Performance: the note under the processor says **busiest minute** instead of **peak**, so a busy
  moment now that reads higher than it no longer looks like a contradiction.
- Remote access: the daily check of a Cloudflare Tunnel that lookout runs never started on OpenWrt,
  and logged an error every minute instead.

### Development

- `dev/mock.py --perf=restart`: lookout restarted twice in the last hour.

## 1.0.2: Performance charts that keep to their hour or day

### Fixed

- Performance: after lookout stopped for a while, the Last hour chart stretched back to the readings
  from before the stop, and its time labels piled on top of each other. Each chart now always spans
  one hour or one day, ending at the router's last reading; older readings no longer count toward the
  peak, the averages or Busiest moments, and a stretch with no readings says so.

### Development

- `dev/mock.py --perf=gap`: lookout stopped for 10 hours, with readings from before the stop.

## 1.0.1: a VPN for single devices, and a Performance page

Send one device, or a few, through a VPN while the rest of the network keeps the normal
connection. The new VPN page adds a WireGuard connection from your provider's file or its QR code,
says what it changes on the router before anything happens, and shows which devices use it.

- On a device's page, pause its history and cloud sync or erase its saved history. The device
  still shows up while connected. Erasing does not delete copies already sent.
- Up to 4 connections and 64 devices. Each connection says whether it is up, when it last
  answered and how much went through it.
- Choose what a connection's devices do when it stops: no internet until it is back, or the
  normal connection meanwhile. A device can have its own choice, and its own choice of where its
  DNS lookups go.
- Devices that must never leave by the normal connection stay off the internet from the moment
  the router starts until the VPN is up.
- Add devices picks several at once. The device list marks each device on a VPN; on a narrow
  screen the device's name gives way, never the mark.
- A port forward does not reach a device while it uses the VPN. The device page, its confirm and
  Add devices now name the ports that stop working, including ports an app opened by itself.
- The router can make the connection's key itself, so the private key never leaves it. A key made
  for a connection you did not finish is kept for a day at most, and deleted when you close the
  dialog.
- Before adding, the page says what will change: an install, a short network restart, the
  firewall change. Nothing runs until you agree.
- A provider file for a different kind of WireGuard app, one without an IPv4 address, or one that
  leaves part of the internet out is refused with a sentence that says what to change.
- Health says when a connection is down while its devices have no internet, when WireGuard is
  gone (as after a firmware upgrade), and when the router's firewall did not accept the VPN
  settings (lookout tries again every few seconds; its devices are shown as not on the VPN).
- When another tool on the router also chooses the connection some devices use, the VPN page says so.
- Removing a connection that the firewall will not let go leaves it listed, with its devices on
  the normal connection, so you can try again.
- Only one install runs at a time: the VPN, remote access and Update now wait for each other, and
  say so if one is still running after a minute.
- Upgrading lookout keeps every connection and device as it was.
- On an access point, or a router whose firmware cannot send single devices through a VPN, the
  page says why the VPN is not available.
- A tunnel already on the router, set up outside lookout, can carry chosen devices too: Add lists
  the tunnels it finds, and lookout only adds the firewall step it needs (shown before anything
  runs). The card says where the tunnel came from; Stop using tunnel leaves the tunnel itself as it was.
- With remote access set up by lookout, a Tailscale exit node can carry chosen devices while the
  rest of the network, and the router itself, keep the normal connection, from the moment the
  router starts. The card says when the exit node is offline, no longer set, or Tailscale is off,
  and what to do. It isn't offered while another tool chooses the connection some devices use, so that
  tool keeps working.

### Dashboard and router monitoring

- Search Devices, sort by traffic, name or last seen, and download the shown devices as CSV.
- Search live connections and narrow them by protocol.
- Download the selected day's usage totals as CSV.
- See a warning when devices still look up sites but app and site activity stops updating.
- Read Wi-Fi devices and signal through the `iwinfo` fallback when the usual station data is unavailable.

### A Performance page

A new page, Performance, shows how busy the router's processor is and where its memory goes, and
which service is using them: Wi-Fi, the ad blocker, lookout itself, addresses and names (DHCP and
DNS), the router's own system, any other service it runs, and the router's work moving packets.

- Processor, memory used and temperature now, and charts of the last hour (by minute) or the last
  24 hours (by 5 minutes), split by service, with one line across both charts to read any moment.
  The load average sits under the processor figure.
- Services: what each one uses now and on average, sorted by processor or memory, each bar against
  the whole processor or all of the memory. Open one to see its programs.
- Where memory goes: the services, files kept in memory, the core system, and what is available
  (free memory plus cache the router hands back when a program needs it), the same figure as
  Memory used.
- Busiest moments: the three highest peaks of the range, biggest first, and the service behind
  each. Pick one to read it in the chart.
- One warning, only when memory is nearly full, naming the service that holds the most and
  linking to the list.
- Home's Router health card opens the page, and calls the processor "Processor" as the page does.
  On a phone the page is under More.
- The router reads this every 30 s (every 10 s while the page is open) from `/proc`; the history
  stays in memory and survives a restart of lookout, not of the router.

### Also fixed

- With flow offload off, the Hardware offload row (setup page, Settings › Health and
  `lookout doctor`) said byte coverage was not measured yet and per-app data was estimated. It now
  says what is true: with no offload, connection byte counts are complete. Per-app figures still
  switch from estimated to measured after the first few minutes of traffic, as before.

### Development

- `python3 dev/mock.py 8765 --vpn` shows a connection with three devices; `--vpn=` also takes
  `down`, `rules`, `other`, `noflush`, `outside`, `exit`, `exitoff`, `tunnels`, `exitnone`, `exitother` and more
  (`dev/mock_vpn.py`).
- `tests/unit/vpn_conf_test.lua`, `vpn_test.lua` and `vpn_flow_test.lua` cover the configuration
  checks, the engine with a fake system and the setup job in the sandbox; every flow ends with a
  search of the sandbox for the keys.
- `python3 dev/mock.py 8765 --perf=tight` (memory nearly full) or `--perf=pending` (no reading yet)
  shows the Performance page's other states (`dev/mock_perf.py`); `tests/unit/perf_test.lua`
  covers its parsers, grouping, accounting and history.

## 1.0.0: access points with a page of their own

Access points get a page of their own. One can run lookout itself and share its devices,
wired ports and exact join and leave times with the main router; one that only lists its
devices now also says the moment a device joins or leaves, and gives speeds. Their devices
count wherever the router's own do.

### A private link to the access points

lookout now reads an access point over SSH with a key of its own, instead of a password over
plain HTTP. No password or token crosses your network on each read, and the access point proves
it is the box you set up, so another device on your network can no longer read what it sends or
answer in its place. The router needs OpenWrt 24.10 or newer (its SSH client); an older one keeps
the old way.

- On a router with dropbear's SSH client (stock OpenWrt has it), the setup command for an access
  point makes a user there that can only run lookout's read-only report, with this router's key.
  The command carries a one-time secret; on its first answer the access point proves it knows the
  secret for its own SSH key, and that key is then the only one accepted.
- Joins and leaves come over the same link: one session per access point, closed and opened again
  when its Wi-Fi restarts.
- An access point running lookout is paired over the same link too; its token no longer travels
  on the network.
- Access points without lookout now share their wired ports as well, so devices cabled to them,
  and boxes plugged into them, show in the right place.
- An access point running lookout on an older switch (one with no per-port bridge table) reads
  its wired ports from the switch.
- New states: "Answered with another key" (another device answers in its place, or the box
  was reset; Connect again) and "Can’t connect privately" (this router lost its SSH client;
  Connect again uses the read-only sign-in instead). The Connection card says whether the link
  is private, and a box still on the old way is offered Connect again.
- Access points set up before keep working over HTTP until you connect them again, and keep
  working while the new command waits to be run: lookout moves one to the private link only once
  it has proved itself.
- An access point running lookout read over the private link still knows which port leads to the
  main router.

### lookout on the access point

An access point can now run lookout itself and share its devices with the main router, instead
of a sign-in to its admin page. It also shares its wired ports and the exact moment each device
joins or leaves it.

- Adding an access point, or Change connection on its page, offers "See its devices, wired ports
  and exact times" next to "See its devices". It needs about 2 MB of free storage, which most
  access points with 8 MB of flash do not have: lookout reads the access point's free storage,
  memory and OpenWrt version when it can and offers the install only when there is room and the
  version is new enough, else it says why in one sentence. Low free memory is mentioned but does
  not stop it. When nothing is known yet, lookout first adds the read-only sign-in to read the
  storage, then gives the install command if there is room.
- The command, pasted once on the access point over SSH, checks the free space before it
  downloads anything and changes nothing when there is no room; it installs lookout there, or
  updates one too old to pair, and pairs it with this router. lookout notices by itself when it
  prints "lookout: access point ready", or says in one sentence what is wrong (lookout not running
  there, a lookout too old to share its devices: Update it; one newer than this router's: update
  this router; a pairing turned down: Connect again). Connect again makes a new pairing code: the
  old one stops working. Going back to checks only, and Remove, hand back the command that ends
  the pairing there.
- The pairing and unpairing commands are a few short lines, like the sign-in's, so a paste into
  the access point's shell over SSH is never cut short; they stop at the first step that fails
  and say "access point ready" only when everything worked. Unpairing changes nothing on a box
  that is not paired.
- An access point paired this way runs lookout with no dashboard of its own: it reads its radios,
  Wi-Fi devices, wired ports and system figures, keeps the last 256 joins and leaves in memory, and
  writes nothing to flash but its settings and the pairing. Its page says in one line where its
  devices show, with a link. It uses about 3 MB of memory, and its log says every few minutes
  how much CPU each read takes there. An access point that already runs lookout with its dashboard keeps it and also
  shares its devices. Pasting the command on the main router by mistake changes nothing.
- The main router reads it every 10 seconds while the dashboard is open, the same way and with
  the same limits as the device-list sign-in. Moves between access points are timed by the moment
  the device joined, and a trip to another access point and back between two reads is a move
  each way. When lookout restarts on the main router, it picks up the joins and leaves the
  access point kept meanwhile (its last 256). After the main router itself restarts it starts
  from the devices the access point lists then; the joins and leaves from while it was off are
  not counted. A restart on either side never counts a move twice.
- Switching an access point from one way to the other keeps it one entry: no device is listed
  twice.
- Security: the router keeps a 128-bit pairing token readable by root only; the access point keeps
  only its hash and compares it in constant time. The access point answers only callers on its
  own networks and stops counting wrong tokens after 20 in 10 seconds; the right one always works.
- State document: `nodes[]` `source: "feed"`, `via`, `ports`, states `old` and `newer`, and the
  access point's specs (`flash_total_kb`, `flash_avail_kb`, `target`, `rootfs_type`,
  `os_version`); `feeding` on a paired access point (schema 2, additive). API: `op=ap_pair`
  (`renew`, error `cannot_host`), `op=feed` (bearer token), `op=feed_pair`, `op=feed_unpair`;
  `op=ap_check` takes `via`.
- Wi-Fi link rates from stock OpenWrt 23.05 and later are read in the right unit, on the router
  and from access points, also when every device on a radio is slower than 120 Mbit/s.

### Joins and leaves as they happen

An access point that shares its devices now also tells the router the moment a device joins or
leaves it, with nothing installed on it.

- The setup command gives the access point's read-only sign-in one more permission: to follow
  its joins and leaves. It still cannot change settings or read Wi-Fi passwords. Access points
  set up before keep working as they did; the Connection card on the access point's page says
  "Connect again to see joins and leaves as they happen", with Connect again, until the command
  is run on them again, and says whether joins and leaves are seen as they happen.
- A device that joins an access point is listed at once (its signal and link rate follow within
  seconds), and a move between access points is timed to the second it joined the new one.
- A device that drops off Wi-Fi for a few seconds and comes back is no longer a leave and a join:
  Logs reads "Dropped off Wi-Fi on Upstairs for 9 s, then came back." (at most 6 such lines a
  device an hour). A leave says why when the access point tells: "Disconnected from Wi-Fi. The
  device ended the connection." or "It went out of range." Switching between 2.4 and 5 GHz on
  the same access point is neither.
- Phones passing by ask every access point about its networks many times a minute; those
  requests are dropped as they arrive and never stored.
- The router keeps one connection per Wi-Fi network of each access point (at most 8 access
  points), signs in again before the sign-in expires, and reconnects with growing waits when an
  access point restarts, reloads or turns its Wi-Fi off. An access point closes a connection that
  had nothing to say for 30 seconds (a 5 GHz network at night, most of the time): lookout opens it
  again at once and keeps showing joins and leaves as they happen, instead of waiting longer each
  time and missing them. Polling stays for signal, rates and
  radios. With `option ap_poll_idle '0'`, joins and leaves are followed only while the dashboard
  is open, like the polling.
- State document: `nodes[].live` (`on`, `off`, `needs_permission`), `offline[].left_at` and
  `left_why` (schema 2, additive).

### The Access points page

Access points have a page of their own, between Wi-Fi and Devices (under More on phones), at
`/access-points`. Settings keeps one row that opens it.

- The list: this router first, then any box that needs attention, then the rest. Each row shows
  its devices (and how many have a weak signal) and its channels; a box with a problem says it in
  one sentence with one action: not answering (Check now), not connected yet (Finish connecting),
  sign-in refused (Connect again), last device list kept, admin page HTTPS only (Install lookout
  instead), another device at its address (Change address), lookout on it too old (Update it),
  just checking that it is on, waiting for its first answer. The header names the box that is down.
- A line above the rows flags boxes that share a channel or overlap: the same channel, wide 5 GHz
  channels that cover another box's, 2.4 GHz channels closer than 1, 6 and 11. It says which to
  change and to what.
- A line suggests a device whose name says it is a router or access point, or another lookout
  running as an access point, with Add it. A page with none yet explains what adding one gives.
- Each box has a page (back and forward work): its model, address, uptime, memory and firmware;
  its devices weakest first with a weak filter; its radios with how busy each channel is; its wired
  ports when lookout runs on it; today's moves to and from it; its activity from Logs; and how
  lookout is connected to it. When it is down, the fix comes first and its devices say where they
  went: on another box now, or offline.
- Add access point is three steps: pick a device lookout found (or type an address; an address
  nothing answers at is caught), choose what to see ("See its devices" by default, "See its
  devices, wired ports and exact times", or "Only know if it is on"), then paste one command.
  lookout notices by itself when it has run and opens the box's page. A box lookout already pairs
  with as another lookout needs only a pairing code.
- Installing lookout on an access point is offered only where it fits: once lookout can read the
  box, it knows its free storage, and a box without about 2 MB free (one with 8 MB of flash) keeps
  reading its device list instead, with the reason. A box with room gets one quiet line on its page.
- Rename, Change address, Check now, Connect again, Open its admin page and Remove are on the box's
  page. The banners for access points open the box's page and hide while you are on it. Home's
  access points, Topology and the Wi-Fi page's groups open it too.
- Before Add offers a way, lookout asks the box what it runs: OpenWrt with its device list over
  the web (all three ways), OpenWrt without it or an admin page over HTTPS only (installing lookout
  is picked; it checks the room itself), or not OpenWrt (only knowing whether it is on, with "It
  runs OpenWrt" for when you know better). It asks without signing in and follows no redirect.
- Fixes from a design review of the page: the page no longer redraws under the pointer every
  2 seconds (the ⋯ menu, hover and focus stay), Back never gets stuck on a removed box, closing
  Add at its first step takes the box off again while a later step keeps it and says where to
  finish, the dialog moves on by itself from any page (Add from a device's page), and waiting for
  the command to run is never shown as a failure. Three boxes on one 2.4 GHz channel get one
  sentence that spreads them over 1, 6 and 11. Devices on a box down "show as offline"; a box
  whose sign-in is refused keeps no device list.
- API: `op=ap_addr` (Change address), `op=ap_probe` (what the box at an address runs).
- Fixed: a main router with no Wi-Fi of its own whose access points share theirs had its Wi-Fi,
  Radios and Channels pages greyed out and "Not available". They stay open and say that this
  router has no Wi-Fi of its own; Wi-Fi radios shows the access points'.
- Fixed: the Devices filter counted wired devices, and ones whose link is unknown, under "Access
  point › This router". Only Wi-Fi devices belong to an access point; This router is left out of
  that filter when it has no Wi-Fi.

### Access points' devices count everywhere

Devices on an access point now count wherever the router's own Wi-Fi devices do.

- Download and upload speeds for devices on an access point come from the access point's own
  byte counters: the average between two of its answers (every 10 seconds while the dashboard is
  open, every minute otherwise). They feed the device list, the device page, its activity and
  data today. Right after a device joins, moves, changes band or reconnects, or after the access
  point restarts, there is no speed until the next answer; then, and when the answer is too old,
  the router's own connection counters are used as for a device behind a switch (a router whose
  hardware forwards traffic on its own has none to give).
- An access point shows once: its other hardware addresses (each Wi-Fi network's, a second port
  that took an address of its own, the ports of a box that runs lookout) are part of it, not
  devices of their own. Its page lists them under "Also seen as".
- A nameless TP-Link box on a cable is suggested on the Access points page when it answers as
  OpenWrt or not at all on the web. A device with no name is called by its maker where lookout
  knows it ("TP-Link 70:93:89" rather than "Device 70:93:89").
- Devices on an access point that are idle (a plug, a printer) keep their name and address from
  the router's own leases. After lookout restarts, a device on an access point is listed on the
  network, not as offline, until that box answers again.
- Home's Wi-Fi health and retries include the access points' devices and say which box each is on.
  Coverage by room works for a phone on an access point, measured by that box (every 10 seconds).
- Channels shows your own access points apart from routers nearby, says when one uses a channel
  you look at, and counts only this router's devices when you change its own channel.
- Logs and the access point's Activity: a device that joins an access point is logged as it gets
  its address, and a leave names the box ("Disconnected from Wi-Fi on Upstairs.").
- Devices cabled to an access point that runs lookout show on that box, with the port.
- An access point plugged into another one shows under it: on the Access points page, on the
  map (three levels at most), and on its page as "Plugged into" with the port; the other box's
  Wired ports names it on that port. A device that both boxes hear is on the one it is plugged
  into. When two boxes hear the same device and neither is plugged into the other, it stays the
  router's. A device keeps its port on a box for 15 minutes after that box stops hearing it,
  while no other box hears it and the router still hears it in the same place.
- An access point running lookout that cannot tell which port leads to the main router no
  longer lists devices on its ports; before, the router read its whole network as wired behind
  that box.
- The Block dialog for a device on an access point says that it stays connected to that box.
- The Access points page lists each radio's Wi-Fi names, and Add's suggested name is never one
  already in use. The page updates when an access point is added in another tab; a text selection
  holds it still for at most 15 seconds.
- An access point whose sign-in worked once still reads as "sign-in gone" after this router
  restarts, not as never set up.
- Pairing needs lookout 1.0.0 on the access point.
- Empty states sit centred in their card on every page.

### Updates

- After Check now finds a newer version, the update dialog offers Update now straight away, as
  Settings › Updates does. Before, it showed only the command to copy until the page was
  reloaded.

### Development

- `tests/unit/feeder_test.lua` pastes the pairing and unpairing commands into `busybox ash -i` on
  a pseudo-terminal (`tests/lib/pty.lua`, now through `env -i` so the shell gets its whole
  environment), with df, wget, the installer and lookout stood in for.
- `python3 dev/mock.py 8765 --aps=3 --ubus` with `--ap-sibling`, `--ap-quiet`, `--ap-nearby`,
  `--no-hostapd` and `--you-on-ap` show a box with a second address, idle devices on an access
  point, your own access points in the channel scan, a router without hostapd and a phone on an
  access point; `--feeder`, `--live` and `--ap-slow` show lookout on an access point, joins and
  leaves as they happen, and a slow first answer; `--ap-chain` an access point plugged into
  another. `nodes[].macs` and `nodes[].parent` in the state document.
  `tests/lib/fake-ap-http.lua` closes idle streams as an access point does (`idle_s`, `abrupt`).
- `tests/unit/ap_link_test.lua` covers the private link: the setup command, the report's lines,
  pairing and the pinned key, a wrong key or secret, a feeder's feed and joins and leaves over SSH,
  removal; it runs dropbear in the test image. The mock reads access points over SSH by default;
  `--ap-http` shows the old way, and `--ap-states` takes `wrong_key` and `http`.

## 0.9.10: AdGuard Home, with what it costs

- Switching to AdGuard Home no longer adds the built-in blocker's list on top of AdGuard's own
  DNS filter. The two mostly block the same domains, and together they took about 130 MB of
  memory instead of about 80 MB. The ad blocker is one or the other: the built-in list (about
  80,000 domains) or AdGuard Home with its own list (about 200,000).
- On a router switched before, the Ad blocker settings show "Extra list" with Remove it, which
  takes that list off AdGuard Home and frees the memory.
- Switch to AdGuard Home now says what it costs before anything is installed: memory (about
  80 MB, and how much is free now), storage, the download and its daily list, that every
  device's name lookups go through it, and how to switch back. The row's description says the
  same in one line.
- It is offered only while the router has about 120 MB of memory free (it needs more for a
  moment while it refreshes its list); otherwise the row says how much it needs and how much is
  free now. Free memory is read every time, and once refused it is offered again above 135 MB,
  so the row does not flip back and forth.
- Switching back keeps the domains allowed while AdGuard Home was on, also ones allowed on its
  own page.
- With AdGuard Home on, Router memory shows how much it actually uses.
- State document: `adblock.extra_list`, `adblock.rss_bytes`, `adblock.adguard.mem_bytes`,
  `mem_free_bytes` and `mem_need_bytes`, `adblock.adguard.why` `memory` (schema 2, additive). API: `op=adguard_drop_list`.
## 0.9.9: update notices and Update now

The dashboard says when a newer lookout is out, what changed in it, and can install it.

- Every 6 hours the router asks lookout.rohitm.dev, the site the installer downloads from, for the
  newest version number. Nothing else is sent: no version, no id, nothing about your network.
  Settings › Updates turns it off (or `option update_check '0'` under `config features`).
- When a newer version is out, "Update available" shows at the top of every page. It opens that
  release's notes and the one command that updates (run on the router over SSH; settings and
  history are kept). "Skip this version" hides the button in that browser until the next one.
- "Update now" in that dialog (and in Settings › Updates) installs the new version on the router
  itself, with the same installer as the command. Before it changes anything it downloads and
  checks both the new version and the one running now. lookout restarts, the page follows it
  through the restart and reloads on the new version. If the new version doesn't start, the old
  one is put back from the files already downloaded. lookout (and remote access) is started again
  at the end whatever happened. Works on packages, standalone installs and the Airtel bundle; the
  first update it can do is from 0.9.9 to the release after it.
- The installer runs one install at a time: an SSH install while "Update now" runs stops without
  changing anything. `install.sh --version X.Y.Z --download-to DIR` downloads and checks a
  release without installing it.
- Settings › Updates shows the installed version, when the router last checked, and Check now.
- After an update, a line on the dashboard says so, with what changed.
- `lookout update` prints the same; `lookout update check` asks now.
- The Airtel bundle now carries its version number, so `lookout version` and the update check
  work there too.

### Development

- `dev/release.sh` puts `CHANGELOG.md` in the release folder; `dev/publish-r2.sh` uploads it to
  `v<version>/` and the release workflow copies it to the `dist` branch, where the router reads
  the notes. `dev/mock.py --update[=mode]` shows each state (`failed`, `rolledback`, `stuck` for
  "Update now"; with `--update`, Update now runs a simulated update through a restart).

## 0.9.8: remote access fixes

- Setting up Tailscale or Cloudflare Tunnel refreshes the router's package list before it
  installs. An old list named a version the mirror no longer had, and the install failed with
  "Couldn't install".
- A Cloudflare Tunnel set up by lookout makes the dashboard listen on 127.0.0.1 as well, so a
  public hostname that points at `http://localhost:8080` reaches it. Remove takes that out again,
  unless Tailscale still uses it, and removing Tailscale leaves it while the tunnel needs it.
- Adding a listener for remote access keeps the dashboard on the LAN when no listen address was
  set before.
- After a first install that failed, the card says "Not installed" with Try again, instead of
  "Removed" and a note about firmware upgrades.

## 0.9.7: bridge mode

lookout on a modem in bridge mode, which passes the internet line through to another router.

- A modem that passes the internet line through to another router is recognised by itself:
  it has no default route, and the line's own port (on the Airtel modem, the fibre VLAN) is a
  port of its LAN bridge. It runs as an access point that knows it is a modem.
- Its internet traffic is counted on that port, so Home shows the whole home's download and
  upload speed and the data used today, under "Bridge mode". Topology and a device's path
  start at the internet provider; the router behind the modem is one of its cabled devices.
- With no way out of its own it pings nothing beyond the LAN: Insights says uptime, evening
  ping and drops are measured on the router behind it, and keeps power cuts, restarts, busy
  hours, active time and data used. A bridge that does have a default route (a gateway set
  on it) pings as an access point does.
- Health says "Bridge mode" for the internet checks instead of failing them. Settings, Logs,
  Insights and device pages call the box the modem. A change into or out of bridge mode that
  holds for 10 minutes restarts the collector, as for an access point; history is kept. A
  modem that started before its line joined the bridge starts over once, without the wait.

## 0.9.6: access-point mode

lookout now works on a box that is not the router: an access point (bridge mode), where
another router has the internet link.

### Access point

- Recognised by itself: the way out is through the LAN bridge (or a VLAN on it) and this box
  hands out no addresses. `option topology 'router'` or `'ap'` in `config lookout` overrides
  it; `option gateway '<address>'` names the main router when there is no default route. The
  mode seen last is remembered, so an access point that starts before its main router stays
  one. A change that holds for 10 minutes restarts the collector in the other mode; history
  is kept.
- What it shows: its Wi-Fi and cabled devices, traffic through the port that leads to the
  main router (or over Wi-Fi when that port cannot be told), signal, retries, coverage,
  channels, crashes and restarts, and whether the main router and the internet answer.
- What it hides: connections, apps, the map, the ad blocker and device blocking. Those need
  the box that routes; the pages and cards are gone, not greyed out, and Settings says why.
  The API refuses a block or an ad-blocker change on an access point, and a block left from
  its time as a router is not shown as one.
- Devices cabled to the main router, or on its Wi-Fi, are listed apart ("On the main
  router") and are not counted as this box's.
- Addresses and names. An access point leases no addresses, so it asks: one ping to each
  address of the LAN while a device has none, and the main router's DNS for the names.
  `option find_addresses '0'` turns that off. A device on a network where this box has no
  address (another VLAN) shows without one.
- Outages are told apart: "Internet drops" (the main router answers, the internet does not)
  and "Main router not answering".
- VLANs: an access point with its only address on a management VLAN is recognised; the
  networks it bridges without an address are listed, each Wi-Fi device belongs to its Wi-Fi
  name's network, and a device's page names its network when it is not the main one.
- Vendor firmware (Airtel): the same, from the kernel's route table and the bridge's own
  table.

### Other lookouts

A home with a router and access points can run lookout on each one. They now find each other.

- Settings has a new section, Other lookouts, when there are any: every other router or
  access point on this network that runs lookout, with what it is, its model and address, and
  a link to its dashboard. One that stopped answering is marked so, listed last, and stays for
  a day with the time it was last seen.
- Add to menu once: lookout can't check who another box is, so each one starts out of the
  menu, with its address and an Add to menu button in Settings. Once added, the name in the
  header becomes a menu to switch to its dashboard. The boxes in the menu are listed first, the
  others under "Not in the menu". The choice is kept on the router, for every browser, and
  holds for that box at that address and dashboard port: if it turns up at another address,
  that row says the other address answers as the same box and offers "Use this address", and
  if it answers there with another port it has to be added again. A box this router has not
  heard from for 30 days of its own running time is taken off (a clock that jumps ahead at
  start-up does not count). Remove from menu takes it out of the menu. A box you added that is
  no longer found stays in the list, greyed out ("Gone from your network · Last seen 3 d
  ago"), with Remove, so one that is gone for good can be taken off. The header shows this
  box's name (its host name, else its model) either way; on a phone the wordmark shrinks to
  its first letter to leave the name room.
- On Home, one line says when other boxes answer as lookout and none was ever added to the
  menu, with Review and a close button; it shows once per browser and names no box.
- A box that stopped answering, one gone, and one whose identity also answers at another
  address each carry a status glyph with their line, as access points do, in Settings and in
  the menu.
- The list holds still while Settings is open, on touch screens too, so a box that just
  appeared never slides under a tap; it takes its order again when you leave Settings or press
  Show all. A box that left, or now answers on another port, before the click is not confirmed.
- Add to menu and Remove from menu line up in one column, and Open stays beside them on a
  phone.
- The switch menu fits the screen on phones and laptops, a row that does not fit shows that
  there is more, Space opens the focused row, and a box that stopped answering looks muted.
  Screen readers hear it as "Switch dashboard"; the Down arrow opens it, and Tab moves on from
  its button.
- Links to the others appear only when this dashboard was opened by its local address; through
  remote access the line above the list names that address.
- The Settings index marks the section a jump just brought into view.
- The sign-in box says which box it signs in to.
- Each lookout keeps its own password and its own data. Switching is a plain link; nothing is
  shared between them yet.
- How they find each other: every lookout announces itself on its LAN networks about every
  two minutes (rarer while it is alone) and answers a short question from the others, on UDP
  port 28561. An access point also asks its main router directly, and falls back to a web
  request when that router's firewall drops the port. Nothing is sent or answered on a guest
  network, a VPN or the internet side.
- What one lookout tells another: a random id, its host name, model, whether it is a router or
  an access point, and the port of its dashboard. No version, no devices, no addresses, no
  settings. The same answer is at `/api/x?op=hello` without sign-in, for callers on the LAN
  that ask for the box by its LAN address only.
- What another lookout says is checked before it is listed, and the link always points at the
  LAN address the answer came from. A device that only claims to be a lookout can get itself
  listed under its own address and nothing more: two addresses answering as one lookout are
  both listed and marked ("192.168.1.66 answers as this same box"), even after one stops
  answering; every entry shows its address; names need a letter or digit, and names with
  invisible, blank-looking or direction-changing characters, or piled-up accents, are refused;
  the main router always keeps its place.
- A flood of fake announcements cannot crowd out real ones: boxes already listed are always
  answered and asked again after a lost reply, and with 17 lookouts on one network none shows
  as not answering by mistake. Some of the question budget is kept for listed and confirmed
  boxes; addresses that were asked and never answered wait behind new ones, so a device
  announcing from many made-up addresses runs out of new ones and a real box that starts later
  is found within seconds; the random choices differ on every box and every start. When more
  boxes answer than the list holds (16), confirmed ones keep their place, and Settings lists
  the latest 8 that found no place so one that is yours can be added to the menu and so to
  the list.
- Limits, plainly: boxes you confirmed are not affected by such a device, but while it answers
  from many addresses a new, unconfirmed box may take minutes to show up, or not show up; the
  figures above are for a home network of up to 254 addresses, and a wider one gives such a
  device more room. Confirming pins a box to its address, port and identity, not to a key: a
  device that takes a confirmed box's address while that box is off, and repeats its identity
  and port, stays confirmed.
- A router where a socket cannot be tied to its LAN network logs one line saying so.
- A box that hears its own id from another address (a backup restored onto a second box)
  makes itself a new one.
- `option discovery '0'` in `config lookout` turns all of it off: nothing is announced, no
  question is answered, the section is not shown. Any value other than `1`, `on`, `yes`,
  `true` or `enabled` counts as off.
- Known limit: a main router whose firewall drops UDP port 28561 from the LAN is found by its
  access points, but does not list them.

### Every network

A router on stock OpenWrt that serves more than its main LAN (a guest network, an IoT network,
VLANs on the LAN bridge) now lists the devices on all of them.

- Devices on each network the router has an address on are listed with their address, name,
  traffic, apps, lookups and connections, and can be blocked like any other. A VPN, the
  internet side (the modem's address, an IPTV link) and containers are not networks of
  devices (unless the router hands out addresses there); a network the router only bridges
  adds nothing.
- Devices shows a Network filter when devices are on more than one network, each network with
  its subnet under its name. Networks are named the same everywhere: Main, Guest, IoT, any
  other as it is named in the router's settings. Each row names its network when it is not
  the main one. A network with nothing on it right now says so, with a way back to every
  network. A device that went offline keeps the network it was on.
- A device seen over IPv6 only is listed by its MAC, with its IPv6 addresses, its connections
  and its lookups.
- Packet capture works on the network the device is on, and by MAC for a device seen over
  IPv6 only.
- Bounded: at most 16 networks, 512 devices per network besides the main LAN, and 256
  devices seen over IPv6 only; past those, the devices already listed stay listed. Nothing
  new listens on the guest or IoT networks.
- A device that keeps its IPv6 address while its IPv4 entry lapses keeps its address, and its
  traffic and apps, for 10 minutes. So a dual-stack device that has left stays listed with its
  old IPv4 address for up to 10 minutes while the router still holds its IPv6 neighbour entry,
  then as a device seen over IPv6 only until the router drops that entry too.
- Vendor firmware (Airtel) and an access point read their one LAN, as before.

### Access points

- Name the access points on your network, whatever their brand: Settings › Access points ›
  Add picks one from the devices the router sees, or takes a typed address; a device's page
  has Mark as access point. Up to 8. A blocked device has to be unblocked first.
- Home gets an Access points card once one is named: its name, address, whether it answers,
  its delay, and when it last answered. Logs notes when one stops answering and when it is back,
  and the banner says so while one is down.
- Named access points leave the device list and show in Topology under the router. Rename and
  Remove are in Settings; Remove puts it back in the device list and changes nothing on the
  access point.
- lookout only pings them, in the background, every 10 seconds while the dashboard is open
  (every minute otherwise, less often while one is down). An access point is known by its
  hardware address, so a new address from DHCP does not lose it; one added by address is known
  by the hardware address that first answers there. A flapping link notes at most 6 changes an
  hour in Logs.
- Another lookout you confirmed shows the same way, is checked the same way, and keeps the
  name you gave it; one working as an access point is listed in Settings with Name it.
- The state document gains `nodes[]` (schema 2, additive) and the API `op=ap_add`,
  `op=ap_rename` and `op=ap_remove`.

### Access points that share their devices

An access point on stock OpenWrt (21.02 or later, with its web admin page) can now tell the
router which devices are on it, so every Wi-Fi device shows with the access point it is on.

- Settings › Access points › Show which devices are on it gives a short command to run once
  on the access point over SSH. It adds a sign-in that can only read the list of connected
  devices: it cannot change settings or read Wi-Fi passwords. Check then says "Connected" with
  how many devices and radios it has, or in one sentence what is wrong (the sign-in is gone,
  the admin page is off or answers over HTTPS only, it does not answer, another device answers
  at its address). Stop showing its devices, and Remove, hand back the command that takes the
  sign-in off the access point.
- The password stays on the router (`/etc/lookout/ap-<id>.pass`, readable by root only); the
  command holds only its hash, made in the background so the page never waits on it.
- Wi-Fi groups the radios by access point, this router's first, with each radio's devices and
  how busy its channel is. Devices can be filtered by access point; a device's row and page
  name its access point, band and signal. Topology draws each device under its access point,
  and Home's Access points card counts their devices.
- The router asks each one every 10 seconds while the dashboard is open and once a minute
  otherwise (`option ap_poll_idle '0'` in `config lookout`: only while it is open), and waits
  longer, up to 5 minutes, while one fails. A device seen by two radios belongs to the one it
  joined last; a move is noted. When an access point stops answering, or has not been asked
  for 5 minutes, its devices stay listed as "link unknown" for up to 30 minutes while they
  still have an address. A device an access point lists that has no address on the router is
  shown while it is there but leaves no history, events or offline entry, and at most 512 of
  the access points' devices are taken in all.
- Rates for devices on an access point come from the router's own connection counters, as for a
  device behind a switch.
- One banner names the access points that shared their devices and no longer can (often a
  sign-in gone after a firmware upgrade). One whose setup command has not been run yet is not
  in it: Settings says so.
- Not yet: HTTPS-only admin pages, and finding access points by themselves.

### Moves between access points

With an access point sharing its devices, lookout follows each Wi-Fi device from one access
point (or the router's own radios) to another.

- A device's page has a Roaming section once it has moved in the last 24 hours, whether it is
  on Wi-Fi now, on a cable or offline: how many times it moved today and between which, and its
  moves with the time, band and signal before and after (the six newest, then "Show all"); they
  are listed there rather than twice in Connectivity logs. A device that keeps switching between
  two it hears about as well says so. Its Last 24 hours chart draws the signal on each access
  point as a line of its own, with a dBm scale.
- Signal values keep their unit on one line ("-69 dBm" never wraps before "dBm").
- Wi-Fi has a "Moves between access points" card: moves in and out of each today, and the
  devices that moved most, with the same hint. It says so when nothing moved.
- Logs read "Moved from Den to Upstairs · 5 GHz, -61 dBm." Moves less than a minute apart are
  one line ("Switched between Den and Upstairs 4 times in 2 min, then stayed on Den."), and a
  device logs at most 6 lines an hour, then one line saying it keeps moving, then a count when
  the hour is over. A device still switching after 10 minutes is logged then ("... and is still
  switching.").
- A move is timed by when the device joined the new access point. Missing one answer, an access
  point that stops answering, a device that drops off and comes back to the same one, and a
  first sighting are not moves; a device that drops off one and turns up on another within two
  minutes is.
- The last 24 hours of moves (at most 50 a device, 2048 in all) and of signal per access point
  are kept with the rest of the history, written on the same schedule, so a restart keeps them.
  A router with no clock battery that starts on an old date and then sets its clock keeps today's
  counts and the signal history; so does a clock stepping back a few seconds.
- State document: `devices[].roams` keeps 24 hours and gains the signal before; new
  `devices[].roams_today`, `devices[].roam_sig` (run-length coded) and `roaming`, on any device
  with moves, offline ones too (schema 2, additive).

### AdGuard Home in one click

- On OpenWrt with room for it, the Ad blocker card in Settings offers to switch to AdGuard Home.
  The router installs it from the firmware's own package feed (`adguardhome`; lookout ships none
  of it), and the card says how big it is before you confirm: about 11 MB to download and 32 MB
  of storage on OpenWrt 25.12, with the free space next to it. Routers where it can't run don't
  see the offer, and ones short of storage, memory or a closed firewall say why.
- The switch: AdGuard Home answers name lookups on port 53 and its page is on port 3000;
  dnsmasq keeps handing out addresses and the local names on port 54, and AdGuard sends its
  lookups there, so the same upstream servers are used as before. AdGuard's own list and the
  list the built-in blocker used are both on, and the allowed domains come along. If AdGuard
  doesn't answer within 20 seconds, everything goes back as it was.
- Afterwards the card's switch, Update now and allowed domains drive AdGuard Home. Copy password
  gives the sign-in for its page (user `lookout`, a generated password kept on the router).
  Switch back removes it and its settings and turns the built-in list on again.
- The switch is safe to interrupt: the router's DNS and DHCP changes are kept only once AdGuard
  Home answers, and AdGuard starts at boot only from then on, so a power cut halfway brings the
  router back as it was. Devices keep getting the router as their DNS server, and the router's
  own DNS log is turned off while AdGuard keeps one; switching back restores both.
- Copy password shows the password first, so it can be copied by hand where the browser refuses.
- Removing lookout takes its block list out of DNS. An AdGuard Home it installed stays and keeps
  working; the removal says how to take it out too.
- After a reboot AdGuard Home starts with empty lists (it keeps them in memory) and its own
  download runs before the internet is up, then waits a day. lookout asks for them again every
  5 minutes, then less often, until they are in.
- An AdGuard Home somebody set up themselves is still shown read-only and never changed.

### Fixed

- The ad blocker blocked nothing on OpenWrt, though the card said On: dnsmasq never read the
  block list. The list now goes in `/tmp/hosts`, which OpenWrt's dnsmasq reads by itself, so no
  change to dnsmasq's settings and no restart. It is in memory and is built again when lookout
  starts after a reboot (before, it stayed empty until the next daily update).
- Download and upload speed showed almost nothing (under 0.01 Mbps while a download ran) on
  routers with hardware flow offloading on: offloaded traffic skips the counters lookout read.
  The WAN port's own hardware counters are read instead when offloading is on. They need
  `ethtool`; where it is missing, Health says so and setup offers to install it.
- The Channels page stayed on "Reading the channels…" on package installs: the dashboard could
  not ask for a scan.
- Capture 30 seconds stayed on "Capturing… 1 s" and never offered the download.
- The internet provider is found when nothing names it: from the map data's owner of the WAN
  address or its delegated IPv6 prefix (behind carrier-grade NAT the prefix is often the only
  public address), else a known IPv6 range, else the PPPoE login's domain.
- The Map page can download its location table itself (Download map data, 5 MB, checked against
  the published checksum); before, it pointed to a Settings control that did not exist.
- Devices that send their own interface name as their name (`wlan0`, `eth0`, `localhost`; many
  smart plugs and cameras do) are shown as their type on every router, not only the Airtel one.
- Setup offered "Use the router's admin login instead", which the router then refused; it is
  gone, and a saved draft that chose it uses the dashboard password.
- A router with a guest Wi-Fi reported every Wi-Fi device as on `lan`; `devices[].segment`
  now names the network the device's Wi-Fi name belongs to.
- A router whose LAN is a VLAN on the bridge (`br-lan.N`) saw no cabled devices: the bridge's
  table was looked up under the VLAN's name. It is read from the bridge now.
- A device that left the Wi-Fi and was still on the network by cable or through another
  access point was listed twice, once as connected and once as offline.
- The access point setup command, pasted into the access point's shell over SSH, was cut short
  after about 500 characters and left the shell waiting at a `>` prompt: OpenWrt's shell keeps
  at most 511 characters of a line. The setup and removal commands are now a few short lines
  that run only once all of them are in, and stop at the first step that fails.
- Copy in the access point setup dialog copied nothing when the dashboard was opened over plain
  http (as it is at the router's address). It copies now, the "Command copied" message shows
  above the dialog, and if the browser still refuses, the command is selected so Ctrl+C (Cmd+C
  on a Mac) copies it.

### Development

- `python3 dev/mock.py 8765 --device generic --ap` (and `--device airtel --ap`) shows the
  access-point dashboard; `tests/fixtures/generic/jio-ap` is the fixture behind it.
- `state.uplink` (`ifname`, `counted`, `shared`, `gateway_ip4`, `gateway_mac`,
  `latency_ms`) and `caps.*.why = "ap_mode"` in the state document; `docs/schema.md`.
- `python3 dev/mock.py 8765 --nodes=3` (with or without `--ap`) shows a network with several
  lookouts; `--names=dup|long` and `--same-id` show look-alike names, long names and one
  identity at two addresses (`--same-id=N` for the Nth); `--confirmed=mix|all|none` sets
  which are confirmed (Add to menu, "Use this address" and Remove from menu work in the
  mock), `--nodes` above 17 shows the "more" line and the boxes turned away; `--no-discovery`
  turns it off. `POST /api/x?op=peer_confirm` (`replace`; `400 gone`, `400 moved`),
  `state.lookouts[].confirmed`, `state.lookouts[].confirmed_addr`, `state.lookouts_more` and
  `state.lookouts_unlisted`. `state.lookouts` in the state
  document; `docs/schema.md`, "Other lookouts".
- `python3 dev/mock.py 8765 --vlans` shows a router with IoT, guest and camera VLANs and an
  empty one. `tests/fixtures/generic/every-net-bridges`, `every-net-vlans` and
  `every-net-wanside` (`dev/fixtures/gen_every_network.py`) are the fixtures behind it.
  `lan.segments[].listed`, `offline[].segment`; a `feed` row names a device seen over IPv6
  only by its MAC; `op=capture` takes `{ mac }` without `ip`. `sh dev/test-browser.sh` checks
  the dashboard in a browser against the mock.
- `python3 dev/mock.py 8765 --device generic --aps=6 --ubus` shows access points that share
  their devices: two connected, one whose sign-in is gone, one answering over HTTPS only, one
  not set up yet (Show which devices are on it and Check work) and one not answering whose
  devices show as "link unknown". `POST op=ap_setup`, `op=ap_check`, `op=ap_unlink`;
  `nodes[]` `source: "ubus"` with its states and figures, `radios[].node`, `busy_pct`,
  `devices[].link.node`, `age_s`, `held`, `devices[].roams`, event kind `roam`, `caps.aps`,
  health item `ap_feed`, `nodes[]` state `setup`, `why` `helper` / `not_asked`, `checked`;
  `docs/schema.md`.

## 0.9.5

- Wi-Fi: link speeds on OpenWrt 24.10 and 25.12 were 100 times too high
- Remote access: a sign-in key accepted mid-check no longer counts as refused
- Public demo on sample data; a favicon for the dashboard

## 0.9.4

- Smoke tests read whole process lines; page names checked against SLUG
- Dashboard: each page has its own address, so back and forward work

## 0.9.3

- Wi-Fi channels page, channel changes, and a blackbox fix
- Remove the classic design; fix hover tooltips; UI rulebook
- CLAUDE.md: what the UI revamp taught; dev/shoot-readme.sh for the README screenshots

## 0.9.2: downloads from the project's own site, and installer fixes from an install audit

### Downloads

- The one-liner is shorter, `wget -qO- https://lookout.rohitm.dev/install.sh | sh`, and the
  installer downloads the release from that site first. It is a storage bucket (Cloudflare R2)
  behind the project's own address, filled by the release workflow with the same files as the
  GitHub release, and it keeps every release under `/vX.Y.Z/`.
- `--version X.Y.Z` no longer goes through GitHub's API, which answers 60 requests an hour for
  one public address (a whole office or a carrier's shared address counts as one), and whose
  download links OpenWrt's `wget` cannot follow. A pinned version comes from the site.
- An install that starts while a release is being published can no longer stop with a checksum
  mismatch: a release's files on the site never change, and "latest" switches in one step after
  all of them are there. On the `dist` branch every release replaced the files in place.
- When the site does not answer, the installer downloads the latest release from the `dist`
  branch on raw.githubusercontent.com as before, file by file if need be, and only when that
  branch holds the same version. The old one-liner (`.../lookout/dist/install.sh`) keeps working.
- `LOOKOUT_SITE` and `LOOKOUT_RAW` name other download addresses (a mirror, a test).

### Development

- `dev/publish-r2.sh <release dir> <version> [--latest]` uploads a release to the bucket with
  Cloudflare's `cf` CLI and checks that the site serves it; the Release workflow runs it after
  the GitHub release (repository secrets `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID`).
- The Release workflow runs its tests and smoke tests side by side, one job per OpenWrt version
  and suite, instead of ten suites one after another in one job (`dev/release.sh --artifacts`
  collects the files once they have all passed).
- `dev/openwrt-test/smoke-get.sh` tests the download order against two local web servers: the
  site, a pinned version, a version that does not exist, a file missing on the site, the site
  down, and both down.

### Install

- Airtel AOT5222ZY: the one-command installer now runs there. It found programs with
  `command -v`, and that firmware's shell has no `command` builtin, so it stopped with "neither
  sha256sum nor openssl" (on the router and through `--to`). It walks `PATH` itself now.
- Airtel AOT5222ZY, a router fresh from the unlock: the bundle's installer needed an
  `/etc/cf-dns.sh` that only a router set up by hand had, and never started the DNS watcher at
  boot. It now installs the watcher by itself, adds its boot block to `/etc/rc.local` (unless the
  file starts it already), and `uninstall.sh` removes both again. A watcher from before lookout is
  still kept and put back.
- Airtel AOT5222ZY: the dashboard listens on the LAN bridge's address instead of a fixed
  `192.168.1.1` (still the fallback), for routers whose LAN address was changed. The installer
  says what it does to DNS (Cloudflare upstream, query logging, one dnsmasq restart of about a
  second on a first install); docs/airtel.md said it restarted nothing.
- The standalone and Airtel installers check that the dashboard answers before they print its
  address, and show the last lines of the error log when it does not.
- Standalone and Airtel: `start.sh` records the collector's process id as it starts it. Before,
  `stop.sh` could not stop a collector in its first seconds, so an uninstall right after a start
  left it running in a deleted folder, and two quick starts could run two collectors.
- Packages: `apk update` / `opkg update` get three tries, and when they still fail the installer
  says the router could not download its package lists, instead of "the package manager cannot
  install lookout here" with a list of missing packages.
- Packages: `/etc/init.d/lookout reload` (and `stop`) in the collector's first seconds stopped
  nothing, because the collector had not written its pid file yet; it then kept the settings it
  had read at its start, for example it stayed in setup mode after setup was marked complete.
  The init script asks procd for the collector's pid when there is no pid file. A slow release
  runner hit this (the remote access smoke test on 24.10 failed after 22 minutes).
- Standalone and Airtel web server: a client that stopped sending its request was sometimes cut
  off with no answer instead of `408`, when the wait ended a fraction of a millisecond before
  the deadline (the time-out was rounded down). It is rounded up, and a time-out is told apart
  from a client that left.
- `--to user@router`: the temporary folder on the computer is removed when the SSH connection
  fails too, and a failed connection is reported as that, not as the router's checks.
- The one-command link is now the installer published with the latest release
  (`raw.githubusercontent.com/TheRohit/lookout/dist/install.sh`), tested with that release's
  files; before, it was whatever `main` held. The old link keeps working.
- The installer prints the setup link once, as its last lines (the package printed it as well, in
  the middle of the package manager's output).
- Tests: the installer smoke test installs, upgrades and uninstalls the Airtel bundle the way that
  router does (its marker file, its programs, a shell without `command`), on a fresh router and on
  one with a watcher from before.

## 0.9.1: the new design, one-command install

### Install

- One command on the router installs or upgrades lookout:
  `wget -qO- https://raw.githubusercontent.com/TheRohit/lookout/main/install.sh | sh`.
  It picks the `.apk`, `.ipk`, Airtel or standalone build, checks every file against
  `SHA256SUMS`, and changes nothing until every check passes: 1 MB of flash always stays free,
  a package-manager dry run must not remove or replace other packages, it never unpacks over a
  folder that is not lookout's, a standalone upgrade keeps `lookout.conf`, and a failed one puts
  the previous version back. Downloads come from the `dist` branch on raw.githubusercontent.com
  (the release workflow puts the latest release's files there), else GitHub's API: OpenWrt's
  `wget` (uclient-fetch) hangs on the over-4 KB header line of GitHub's release-download redirect.
  `--uninstall`, `--version X.Y.Z` and `--no-luci` after `sh -s --`. Where the router cannot
  download over HTTPS, `--to user@router` runs it from a computer: the computer downloads and
  checks the files, copies them over SSH, and the router runs the same checks. It works with
  the Airtel firmware's programs (no `id`, `mktemp` or `sha256sum`; `openssl` checks the files).
- Releases are built, tested and published by a GitHub workflow, run by hand from Actions →
  Release.
- `lookout geo update` (and setup's location-table download) gets `geo.bin` from the `dist`
  branch, and resolves GitHub release links through the API, so it works with OpenWrt's `wget`.
- Package upgrades: apk now restarts the collector (it kept running the old version until a
  reboot), and opkg no longer runs the uninstall steps in the middle of an upgrade.
- The standalone and Airtel bundles' files belong to root, not the user who built them.

### Dashboard

- The New design is now the default: new colours in light and dark, 12/8/6 corner
  radii, 32px controls (36px on phones), one filled primary button and one style for selected
  items, and a separate data blue for charts and maps. Settings → This browser → New design
  turns it off for the classic look.
- Settings is one column of sections with a sticky index, and each row explains itself under
  its label. Devices panes are cards on the page. On phones the bar is five tabs plus More.
- Text that follows an icon lines up with the text, not the icon (Sync status, Logs events,
  Wi-Fi readings, Wi-Fi health, the ad blocker note). Stacked lines that touched get room.
- Polish in both designs: one blue, green and red; tabular live numbers; quieter selected
  chips; one back chevron; arrows drawn like the icon set; even day bars on phone Insights;
  topology fits its space; empty lists read as one line under their title.
- Cloud sync shows the Turso and Prometheus logos.
- README screenshots show the new design.

## 0.9.0: first public preview (2026-12-08)

lookout used to be a dashboard for one ISP router. This release runs it on OpenWrt 24.10 and
25.12 in general, detects what each router can do, and keeps the original router working as a
vendor profile.

### Install

- OpenWrt packages: `lookout` (`.apk` for 25.12, `.ipk` for 24.10, architecture `all`),
  and `luci-app-lookout`. A standalone install for OpenWrt-based firmware without a package
  manager. Built with the OpenWrt SDK (`dev/build-packages.sh`).
- The web server runs as an unprivileged `lookout` user and listens on the LAN address only.
  Privileged actions go through a fixed list run by the collector (the command spool): every
  dashboard change (rename, block, capture, ad blocker, Wi-Fi rooms, Settings switches, Cloud
  sync destinations, remote access) is checked, queued and run as root; the page waits for
  the answer.
- A new install records nothing until setup is finished; a one-time setup code guards it.
- Setup wizard (`setup.html`): router check, interfaces, storage, features, privacy, review and
  apply, first data. The setup code is 26 characters, shown in groups of five; five wrong tries
  pause it for a minute. Nothing changes on the router before Apply, and every change runs as
  root in the collector from a fixed list of steps.
- Optional packages lookout can install with consent (tcpdump-mini, iw, ca-bundle, block-mount),
  sized by the package manager first; refused offline, without space or on vendor firmware.
- dnsmasq query logging: Now, Tonight at 4:00 (lookout's own schedule, no cron) or Not now.
- `lookout setup` without a browser: questions, `--auto`, `--answers FILE`, `--print-defaults`.
- Existing installs (the Airtel bundle, early packages) are marked set up and never see the
  wizard; the settings file carries a version for later migrations.
- Settings → Setup opens the wizard at a step; the health banner's Fix links do the same.
- When an optional apply step fails (a package, the firewall table, the map download), "Continue
  without it" leaves it out and finishes setup; a reload or a lookout restart during apply is
  picked up instead of spinning.
- `lookout` command: `status`, `doctor`, `setup`, `key`, `url`, `logs`, `config`, `geo update`,
  `version`.

### Works on more routers

- Probes for stock OpenWrt (ubus, hostapd, nftables/fw4, DHCP leases, bridge ports, dnsmasq
  settings, pstore crash records), chosen per router by a detection engine. `lookout doctor`
  says what it found, what is missing and the command that fixes it.
- A supported-router registry in the profiles, with `docs/hardware.md` generated from it.
  JioRouter AX6000 (JIDU6101) is listed, untested.
- `lookout doctor --report`: a redacted file (addresses, names, Wi-Fi names, tokens replaced) to
  attach to a GitHub issue so a router can be added; `dev/report-to-fixture.lua` turns it into a
  test fixture.
- AdGuard Home as a DNS source (query log and a read-only ad-block card), nlbwmon as a flow
  source, and a measured byte coverage: with hardware offload on, per-app figures say they are
  estimated instead of silently under-counting.
- Storage modes (RAM, flash, USB) with a daily write budget, retention presets, a guard for a
  USB stick that disappears (history continues in RAM and merges back), and RAM snapshots.
- The map's home country comes from config or the WAN address instead of a fixed country;
  `geo.bin` is read by seeking instead of loaded whole (`lookout geo update` fetches it).
- State document schema 2 (`docs/schema.md`, with a JSON Schema). Schema 1 stays available for
  one release.

### Dashboard

- Wired devices with their switch port, several WANs, guest networks.
- Apps and providers without a logo get coloured initials (the logos ship with every install).
- Settings → Remote access sets up Tailscale or a Cloudflare Tunnel from the dashboard: a check of
  the router, a plan with sizes and a consent for each change, background steps you can follow,
  a sign-in link or auth key for Tailscale, `tailscale serve` for the dashboard, SSH and the home
  network over an optional firewall zone. For Cloudflare: paste a token (stored mode 600, passed in
  the environment, never shown again), install from the feed or a pinned static binary, run under
  lookout's own `lookout-tunnel` service, and check that Cloudflare Access is in front; a public
  hostname stops the tunnel until Access is added or you choose Run anyway, and the check runs
  daily. Health items `remote_missing` (removed by a sysupgrade) and `remote_public`. Installs
  lookout didn't make, and vendor firmware, are shown read only.
- Settings switch for per-device site lists (off by default on new installs).

### Security

- Sign-in is a POST that sets an `HttpOnly; SameSite=Strict` cookie (`Secure` behind https);
  page scripts no longer hold the key. A wrong key costs a second.
- Every POST needs a JSON body or the `X-Lookout: 1` header, so a form on another site cannot
  trigger an action.
- `luci-app-lookout`: LuCI's Status → lookout signs in with a one-time code (60 seconds, one use)
  made by rpcd as root; no key needed for a LuCI admin.

### Fixes

- A curl that cannot start (some vendor firmware ships a broken one) no longer counts as a
  download tool: uclient-fetch and wget come first, and curl must answer `--version`.

### Docs

- README rewritten for OpenWrt in general; the Airtel walk-through moved to `docs/airtel.md`.
- `docs/remote-access.md` (Tailscale; Cloudflare Tunnel with Access), `docs/profiles.md`,
  `docs/hardware.md`, `docs/schema.md`.
- The history Worker is a deploy-your-own template (`worker/README.md`, `wrangler.jsonc`,
  `LOOKOUT_ROUTER` for several routers in one database).

### Cloud sync

- Turso table layout 2: a `router` column so several routers can share one database.
  `lookout sync test` checks the connection and layout; `lookout sync upgrade` moves a layout 1
  database in one transaction (asks first). The sender switches by itself when another router has
  upgraded the database. The Worker serves one router per request (`LOOKOUT_ROUTER` or `?router=`).
- Destinations: any number of Turso or self-hosted libSQL databases, signed webhooks
  (HMAC-SHA256 with a timestamp) and a Prometheus endpoint, each with its own schedule, queue
  cursor and privacy level: Totals only (the default for new ones), Per device, or Per device and
  sites. A failing destination retries with backoff and never holds the others back.
- Settings → Cloud sync: add, test and remove destinations, see exactly what each one would send
  (sample rows from the router, filtered for its level) and how many megabytes a day.
- Insights and the map read days older than 35 back through the router; no Worker needed.
- `turso.env` moves into the settings on first start, at level Per device and sites, and keeps
  sending exactly the same batches. `lookout sync status|test|preview|estimate|migrate`.
  See `docs/cloud-sync.md`.
- GitHub issue templates (router report, bug) and a pull-request checklist.

### Upgrading from the Airtel bundle

- The project was renamed from `netdash` to `lookout`; `rename-from-netdash.sh` moves an existing
  install once (with `--check` first and an automatic rollback).
- Browsers that still hold the old cookie are signed in once and moved to the new one.

## Before 0.9

A single-router dashboard for the Airtel AOT5222ZY, installed from a tarball. Not versioned.
