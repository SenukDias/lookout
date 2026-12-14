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

## Lookout-Mxv

**Lookout-Mxv** is a custom OpenWrt fork/overlay of [TheRohit/lookout](https://github.com/TheRohit/lookout) synced with upstream **`v1.0.5`**.

- **Live Demo**: **[https://rvcool5.github.io/Lookout-Mxv/](https://rvcool5.github.io/Lookout-Mxv/)** (interactive static demo with 30-day history, Insights, Live Activity, manual Home Country selector, and Erase Data)

### Key Enhancements (`lookout-mxv_1.0.5-vr1_all.ipk`)

- **Upstream `v1.0.5` universal backend support**: full `router/api.lua`, `router/lookoutd.lua`, and `router/lib/lookout/` universal router detection, switch port mapping (`switch.lua`), and probe updates.
- **30-day history & flow retention**: 30-day `P.seen` scan and extended per-device daily flow tracking (`Days.rec_flow` in `analytics/days.lua` and `analytics/using.lua`), plus `store.days() * 86400` offline device retention (`analytics/devices.lua`).
- **Device Overview, Live Activity & Multi-Hop Topology**: stacked Device Controls VPN selector, live connection & historical flow **Live Activity** tab, and aligned multi-row serpentine **Connection Topology** supporting 5+ chained hops (router, chained APs, VPN).
- **Insights & Manual Home Country selector**: daily/device Insights reconciliation (`insights.js`) and manual `Home country` picker (`map.js` / `home_cc`) on the globe map.
- **`reset_all` / Erase Data hooks**: full history & device-data reset endpoint (`POST /api/x?op=reset_all` via `api.lua`, `actions.lua`, `commands.lua`, `analytics/privacy.lua`, and `lookoutd.lua`) wired to the **Erase all data** control in Settings.

## First-Time User Installation Guide

### 1. OpenWrt Prerequisites

- **Firmware**: OpenWrt **24.10** or newer (`opkg`-based) with SSH root access.
- **Storage**: ~1 MB free overlay flash for the package, ~5 MB for the GeoIP location map (`geo.bin`), and **10–30+ MB** for 30-day per-device history (a USB flash drive is strongly recommended so flash wear is avoided and history survives upgrades).
- **Internet access** on the router during setup so `opkg` can fetch dependencies and Lookout can fetch `geo.bin`.

### 2. USB `/srv/lookout` Storage Setup (Recommended)

Plug a USB drive formatted as **`ext4`** into your router, verify it is mounted at `/srv/lookout`, and create the persistent data directory:

```sh
# 1. Install USB storage support if not already present
opkg update
opkg install kmod-usb-storage block-mount e2fsprogs

# 2. Identify your USB partition (e.g. /dev/sda1 or /dev/sda2)
block info

# 3. Format if needed (WARNING: erases the selected partition!)
# mkfs.ext4 -L lookout /dev/sda1

# 4. Mount at /srv/lookout permanently via UCI fstab
uci add fstab mount
uci set fstab.@mount[-1].target='/srv/lookout'
uci set fstab.@mount[-1].device='/dev/sda1'   # adjust to match your USB partition/UUID
uci set fstab.@mount[-1].fstype='ext4'
uci set fstab.@mount[-1].options='rw,noatime'
uci set fstab.@mount[-1].enabled='1'
uci commit fstab
/etc/init.d/fstab enable && /etc/init.d/fstab restart

# 5. Create the Lookout data directory and verify space
mkdir -p /srv/lookout/lookout
df -h /srv/lookout
```

### 3. Install `opkg` Dependencies & Base `lookout` Package

`lookout-mxv` overlays and extends the base `lookout` OpenWrt package (`Depends: lookout`). Install the required runtime packages and the base `lookout` package first:

```sh
opkg update
opkg install lua luci-lib-jsonc luci-lib-nixio iw uhttpd ca-bundle

# Optional (recommended for better performance & extra features):
opkg install libubus-lua libuci-lua tcpdump-mini

# Install base lookout (via the upstream installer or base .ipk)
wget -qO- https://lookout.rohitm.dev/install.sh | sh
```

### 4. Download & Install `lookout-mxv_1.0.5-vr1_all.ipk`

Download `lookout-mxv_1.0.5-vr1_all.ipk` directly on the router (or copy it from your computer with `scp -O lookout-mxv_1.0.5-vr1_all.ipk root@192.168.1.1:/tmp/`) and install it:

```sh
wget -O /tmp/lookout-mxv_1.0.5-vr1_all.ipk \
  https://github.com/rvcool5/Lookout-Mxv/releases/download/v1.0.5-mxv/lookout-mxv_1.0.5-vr1_all.ipk

opkg install /tmp/lookout-mxv_1.0.5-vr1_all.ipk
rm -f /tmp/lookout-mxv_1.0.5-vr1_all.ipk
```

> On install, `lookout-mxv` automatically backs up stock files to `/usr/share/lookout/www-stock-bak` and `/usr/share/lookout/backend-stock-bak` and preserves any existing `/etc/config/lookout` or `/srv/lookout/lookout` data.

### 5. Enable & Start `/etc/init.d/lookout`

```sh
/etc/init.d/lookout enable
/etc/init.d/lookout restart

# Verify both the collector and web UI are running cleanly with zero errors
lookout status
lookout doctor
logread -e lookout
```

### 6. Complete the First-Time Web Setup Wizard

1. Print the setup URL and one-time setup token from the router shell:
   ```sh
   lookout url
   lookout setup
   ```
2. Open `http://<router-ip>:8080/` (for example, `http://192.168.1.1:8080/` or `http://192.168.0.1:8080/`) in your browser.
3. In the guided setup wizard:
   - Choose **USB storage** (`/srv/lookout/lookout`) and set retention to **30/31 days** (`option days '31'`).
   - Enable DNS query logging and GeoIP location map download (or run `lookout geo update` over SSH).
   - Review the proposed changes and click **Apply**.
4. Save your dashboard access key (`lookout key` prints it anytime; `lookout key --new` rotates it).

### 7. Upgrading & Uninstalling

- **Upgrading**: Download a newer `lookout-mxv_*.ipk` and run `opkg install /tmp/lookout-mxv_*.ipk`. Your UCI config (`/etc/config/lookout`), access keys (`/etc/lookout/`), and USB history (`/srv/lookout/lookout/`) stay intact.
- **Uninstalling `lookout-mxv` overlay** (reverts cleanly to stock `lookout`):
  ```sh
  opkg remove lookout-mxv
  ```
  This automatically restores the backed-up stock web UI and backend Lua files and restarts `/etc/init.d/lookout`.
- **Uninstalling everything**:
  ```sh
  opkg remove lookout-mxv lookout luci-app-lookout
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
    <td width="33%"><a href="docs/screens/devices.png"><img src="docs/screens/devices.png" alt="Device Controls, multi-hop Connection Topology, and traffic overview"></a></td>
    <td width="33%"><a href="docs/screens/live.png"><img src="docs/screens/live.png" alt="Device Live Activity connections and roaming timeline"></a></td>
    <td width="33%"><a href="docs/screens/insights.png"><img src="docs/screens/insights.png" alt="30-day Insights, evening ping quality, and app breakdown"></a></td>
  </tr>
  <tr>
    <td align="center"><sub>Device controls &amp; 6-hop topology</sub></td>
    <td align="center"><sub>Live Activity &amp; 30-day flows</sub></td>
    <td align="center"><sub>30-day Insights &amp; usage</sub></td>
  </tr>
  <tr>
    <td width="33%"><a href="docs/screens/map.png"><img src="docs/screens/map.png" alt="Globe map with manual Home Country selector"></a></td>
    <td width="33%"><a href="docs/screens/coverage.png"><img src="docs/screens/coverage.png" alt="Wi-Fi signal measured room by room"></a></td>
    <td width="33%"><a href="docs/screens/access-points.png"><img src="docs/screens/access-points.png" alt="Access points page: every box with its devices and channels"></a></td>
  </tr>
  <tr>
    <td align="center"><sub>Map with Home Country selector</sub></td>
    <td align="center"><sub>Wi-Fi coverage by room</sub></td>
    <td align="center"><sub>Every access point on one page</sub></td>
  </tr>
  <tr>
    <td width="33%"><a href="docs/screens/vpn.png"><img src="docs/screens/vpn.png" alt="VPN page: two connections and the devices sent through each"></a></td>
    <td width="33%"><a href="docs/screens/performance.png"><img src="docs/screens/performance.png" alt="Performance page: processor and memory by service"></a></td>
    <td width="33%"><a href="docs/screens/dashboard.png"><img src="docs/screens/dashboard.png" alt="Home overview with 30-day traffic history"></a></td>
  </tr>
  <tr>
    <td align="center"><sub>A VPN for chosen devices</sub></td>
    <td align="center"><sub>Processor and memory by service</sub></td>
    <td align="center"><sub>30-day home traffic overview</sub></td>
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
