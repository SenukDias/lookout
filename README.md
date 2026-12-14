<pre align="center">
    __            __               __
   / /___  ____  / /______  __  __/ /_
  / / __ \/ __ \/ //_/ __ \/ / / / __/
 / / /_/ / /_/ / ,&lt; / /_/ / /_/ / /_
/_/\____/\____/_/|_|\____/\__,_/\__/
</pre>

<p align="center"><b>A network dashboard that runs on your OpenWrt router.</b><br>
Every device, what it's doing, Wi-Fi health, DNS, an ad blocker and a month of history.<br>
Served by the router itself. No extra hardware, no cloud account, no telemetry.</p>

## Lookout-Mxv (`v1.0.5-mxv`)

**Lookout-Mxv** is a custom OpenWrt fork/overlay of [TheRohit/lookout](https://github.com/TheRohit/lookout) synced with upstream **`v1.0.5`**.

- **Live Demo**: **[https://rvcool5.github.io/Lookout-Mxv/](https://rvcool5.github.io/Lookout-Mxv/)** (static browser preview with 30-day history, Insights, Live Activity, manual Home Country selector, and Erase Data)

### What's included in `v1.0.5-mxv` (`lookout-mxv_1.0.5-vr1_all.ipk`)

- **Upstream `v1.0.5` universal backend support**: full `router/api.lua`, `router/lookoutd.lua`, and `router/lib/lookout/` universal router detection, switch port mapping (`switch.lua`), and probe updates.
- **30-day history & flow retention**: 30-day `P.seen` scan and extended per-device daily flow tracking (`Days.rec_flow` in `analytics/days.lua` and `analytics/using.lua`), plus `store.days() * 86400` offline device retention (`analytics/devices.lua`).
- **Insights & Live Activity**: enhanced daily/device Insights reconciliation (`insights.js`) and Live Activity monitoring view (`app.js`).
- **Manual Home Country selector**: `Home country` selector (`map.js` / `home_cc`) for overriding or pinning your home location on the globe map.
- **`reset_all` / Erase Data hooks**: full history & device-data reset endpoint (`POST /api/x?op=reset_all` via `api.lua`, `actions.lua`, `commands.lua`, `analytics/privacy.lua`, and `skip_save_on_restart` / `reset_restart` in `lookoutd.lua`) wired to the **Erase all data** control in Settings.

### OpenWrt `opkg` install (`lookout-mxv_1.0.5-vr1_all.ipk`)

Prerequisite: install the base `lookout` package on OpenWrt 24.10 first, then install the `lookout-mxv` overlay package:

```sh
# Download from GitHub Releases (or scp the .ipk to /tmp on the router)
wget -O /tmp/lookout-mxv_1.0.5-vr1_all.ipk \
  https://github.com/rvcool5/Lookout-Mxv/releases/download/v1.0.5-mxv/lookout-mxv_1.0.5-vr1_all.ipk

opkg install /tmp/lookout-mxv_1.0.5-vr1_all.ipk
```

- Existing `/etc/config/lookout` settings and `/srv/lookout/lookout` history data remain untouched.
- Stock files in `/usr/share/lookout/www` and `/usr/lib/lookout` are backed up automatically on install (`www-stock-bak` / `backend-stock-bak`) and restored cleanly if you run `opkg remove lookout-mxv`.
- Check service status and logs after install:

```sh
lookout status
logread -e lookout
```

---

![lookout dashboard](docs/screens/hero.png)

<p align="center"><b><a href="https://rvcool5.github.io/Lookout-Mxv/">Try the live Lookout-Mxv demo</a></b>: interactive static dashboard with mock 30-day data, nothing to install (upstream demo: <a href="https://try-lookout.rohitm.dev/">try-lookout.rohitm.dev</a>).</p>

> **Supported and tested.** Fully supported and tested on **JioRouter AX6000 (JIDU6101)**,
> **Airtel AOT5222ZY** (Airtel's vendor OpenWrt 22.03 build), and **OpenWrt 24.10 and 25.12**.
> Only the package needs OpenWrt 24.10 or newer; older and vendor OpenWrt builds use the standalone
> install. Other OpenWrt routers work in generic mode and can be added via a
> [router report](#add-your-router).

## What it shows

- **Devices**, sorted by live bandwidth, Wi-Fi and wired, named via mDNS where possible. Search,
  sort and download the list as CSV.
- **Using now**: which apps and sites each device is talking to (about 100 known apps).
- **Wi-Fi health**: signal, retries, link rates, channels, and a room-by-room coverage check.
- **Access points**: one page for every box on your network, with the devices on each, moves
  between them, and joins and leaves as they happen. lookout reads a stock OpenWrt access point
  over a private SSH link, or runs on it and shares its wired ports too.
- **Every network**: guest, IoT and VLAN networks are listed alongside the main LAN.
- **VPN for single devices**: send chosen devices through a WireGuard connection (from your
  provider's file or QR code), an existing tunnel, or a Tailscale exit node, while the rest of the
  network keeps the normal connection. Choose what they do when the VPN stops.
- **Performance**: how busy the processor is and where the memory goes, split by service, over
  the last hour or day.
- **History**: an hour to a month of traffic, daily usage per device (CSV export), insights, a
  map of where data goes.
- **DNS and ad blocker** (the built-in list, or AdGuard Home in one click), router health,
  topology, live connections.
- **Actions**: rename, block a device, 30-second packet capture, pause or erase a device's history.
- **Runs anywhere on the network**: on the main router, on an access point, or on a modem in
  bridge mode. Several lookouts on one network find each other and share one menu.
- **Remote access and updates**: Settings sets up Tailscale or Cloudflare Tunnel, and the
  dashboard says when a new release is out and installs it with Update now.

<table>
  <tr>
    <td width="33%"><a href="docs/screens/devices.png"><img src="docs/screens/devices.png" alt="Devices list with live bandwidth and apps in use"></a></td>
    <td width="33%"><a href="docs/screens/map.png"><img src="docs/screens/map.png" alt="Globe showing which countries your traffic reaches"></a></td>
    <td width="33%"><a href="docs/screens/coverage.png"><img src="docs/screens/coverage.png" alt="Wi-Fi signal measured room by room"></a></td>
  </tr>
  <tr>
    <td align="center"><sub>Devices and what they're using</sub></td>
    <td align="center"><sub>Where your data goes</sub></td>
    <td align="center"><sub>Wi-Fi coverage by room</sub></td>
  </tr>
  <tr>
    <td width="33%"><a href="docs/screens/access-points.png"><img src="docs/screens/access-points.png" alt="Access points page: every box with its devices and channels"></a></td>
    <td width="33%"><a href="docs/screens/vpn.png"><img src="docs/screens/vpn.png" alt="VPN page: two connections and the devices sent through each"></a></td>
    <td width="33%"><a href="docs/screens/performance.png"><img src="docs/screens/performance.png" alt="Performance page: processor and memory by service"></a></td>
  </tr>
  <tr>
    <td align="center"><sub>Every access point on one page</sub></td>
    <td align="center"><sub>A VPN for chosen devices</sub></td>
    <td align="center"><sub>Processor and memory by service</sub></td>
  </tr>
</table>

Full tour with screenshots, and what each feature needs from your router:
[docs/features.md](docs/features.md). Screenshots are taken with redact mode on.

## Install

On the router, as root (over SSH), one command:

```sh
wget -qO- https://lookout.rohitm.dev/install.sh | sh
```

It picks the right build for your router (the `.apk` on OpenWrt 25.12, the `.ipk` on 24.10, the
Airtel bundle on the AOT5222ZY, the standalone bundle elsewhere), checks every file against
`SHA256SUMS`, and prints the setup link. Run it again to upgrade; `sh -s -- --uninstall` removes
lookout, `--version X.Y.Z` picks a release, `--no-luci` skips the LuCI page.

It changes nothing until every download is checked and every check passes: enough flash (1 MB
always stays free), a dry run of the package manager that must not remove or replace any other
package, and no unpacking over a folder that is not lookout's. A failed standalone upgrade puts
the previous version back. Installing a package never touches your network, firewall or DNS
settings; setup shows each change and makes none before you press Apply.

**Router can't download over HTTPS?** Run it on your computer instead and name the router. The
computer downloads and checks the files, copies them over SSH, and the same checks run on the
router:

```sh
curl -fsSL https://lookout.rohitm.dev/install.sh | sh -s -- --to root@192.168.1.1
```

To read the script first: `wget -O install.sh <the link above>`, read it, then `sh install.sh`.
It is [install.sh](install.sh) in this repository; the link is the copy published with the latest
release, tested with that release's files. `lookout.rohitm.dev` is the project's download site
(a storage bucket that holds every release's files, the same ones as on the
[releases page](https://github.com/TheRohit/lookout/releases)); OpenWrt's `wget` cannot follow
GitHub's release-download links. When the site does not answer, the installer downloads the
latest release from this repository's `dist` branch instead, and the same script is there:
`https://raw.githubusercontent.com/TheRohit/lookout/dist/install.sh`.

### Manual install

Pick the route that matches your firmware. Everything is on the
[releases page](https://github.com/TheRohit/lookout/releases/latest).

| Firmware | Install | Guide |
|---|---|---|
| OpenWrt 24.10 / 25.12 | `.ipk` / `.apk` package | [below](#package) |
| Older or vendor OpenWrt with Lua, no 24.10+ packages | standalone install | [below](#standalone-install) |
| Airtel AOT5222ZY (vendor OpenWrt 22.03) | standalone install with Airtel profile | [docs/airtel.md](docs/airtel.md) |

You need about 1 MB of flash for the program, 5 MB for the data map's location table, and
10–30 MB for a month of history (or a USB stick).

#### Package

Copy the files to the router and install (one file fits every router):

```sh
apk add --allow-untrusted ./lookout-1.0.5-r1.apk     # OpenWrt 25.12
opkg update && opkg install ./lookout_1.0.5-r1_all.ipk   # OpenWrt 24.10
```

The package pulls in `lua`, `luci-lib-jsonc`, `luci-lib-nixio`, `iw` and `uhttpd`, so the router
needs internet access. The packages are not signed by OpenWrt; check them against `SHA256SUMS`.
Optional: `luci-app-lookout` (**Status → lookout** in LuCI, signed in with your LuCI login),
`tcpdump-mini` (packet capture), `nlbwmon` (byte counts with hardware offload), `libubus-lua` +
`libuci-lua` (faster).

A sysupgrade removes the package: install it again. Settings are kept, so there is no second
setup; history in `/srv/lookout` is lost unless it is on a USB stick.

#### Standalone install

For firmware without OpenWrt 24.10+ packages. The router needs Lua 5.1, `luci-lib-jsonc`,
`luci-lib-nixio`, and `uhttpd` or busybox `tcpsvd` already installed. Download
`lookout-1.0.5-generic.tgz` and unpack it in a folder that survives a reboot:

```sh
mkdir -p /opt/lookout && { [ ! -x /opt/lookout/stop.sh ] || /opt/lookout/stop.sh; true; } && tar xzf lookout-1.0.5-generic.tgz -C /opt/lookout && /opt/lookout/install.sh
```

The archive already includes the data map's location table. To build it yourself instead:
`./build.sh generic-tarball` (put `router/geo.bin` in place first, see [docs/airtel.md](docs/airtel.md#install)).
`./uninstall.sh` in the same folder undoes everything.

### First run

The installer prints a setup link (`http://192.168.1.1:8080/#setup=…`). Nothing is recorded until
setup is done; if the data map's location table is missing, setup offers to download it.
The Airtel bundle has no setup step: its installer prints the address and the access key, after
checking that the dashboard answers there.

```sh
lookout key        # dashboard access key (--new makes a new one)
lookout doctor     # what works on this router, and how to fix what doesn't
lookout status     # service, setup state, address
lookout setup      # show the setup code, or finish setup from the shell
lookout url        # the dashboard address
lookout logs       # recent log lines
```

On a standalone install, run `./lookout …` from the install folder (Airtel:
`lua /tmp/app/lookout/cli.lua …`).

The dashboard listens on the LAN only. For remote access (Tailscale, Cloudflare Tunnel) see
[docs/remote-access.md](docs/remote-access.md).

## Privacy

lookout records what devices on your network do: which apps and sites they look up, how much they
download, and when they come and go. **Tell the people who use your network that it is
monitored.** The defaults keep it small:

- Nothing is recorded until setup is finished.
- Per-device site lists are off until you turn them on in Settings.
- Packet capture and cloud sync are off. Nothing leaves the router unless you add a destination.
- No telemetry. A router report is a file you send yourself, after reading it.
- Every 6 hours the router asks lookout.rohitm.dev for the newest version number (a plain download:
  no version, id or anything about your network). Settings › Updates turns it off. Nothing is
  installed unless you press "Update now".

## Add your router

```sh
lookout doctor --report > report.json
```

Attach it to a [router report](https://github.com/TheRohit/lookout/issues/new?template=router-report.yml).
It is redacted by default (addresses, names, Wi-Fi names, tokens); [docs/profiles.md](docs/profiles.md)
explains what it contains.

## More

- [How it works](docs/architecture.md): architecture, data retention, security model
- [Cloud log](docs/cloud-sync.md) and [long-term history Worker](worker/README.md), both optional
- Develop: `python3 dev/mock.py` (key `devkey`, `--help` for switches), tests with `dev/test.sh`,
  packages with `dev/build-packages.sh`; see [docs/dev-notes.md](docs/dev-notes.md) and the
  [contributing checklist](.github/pull_request_template.md)
- Security issues: report privately through a [security advisory](https://github.com/TheRohit/lookout/security/advisories/new)

## Licence

MIT with attribution, see [LICENSE](LICENSE). You may use, change and share lookout, but any copy,
fork or derived work must keep the licence and credit this project with a link to
https://github.com/TheRohit/lookout. Location data from DB-IP Lite (CC BY 4.0, "IP Geolocation by DB-IP")
and iptoasn (public domain), shipped as `geo.bin` and fetched by `lookout geo update`. App logos are trademarks of their owners, used only as labels.
