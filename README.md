<pre align="center">
    __            __               __
   / /___  ____  / /______  __  __/ /_
  / / __ \/ __ \/ //_/ __ \/ / / / __/
 / / /_/ / /_/ / ,&lt; / /_/ / /_/ / /_
/_/\____/\____/_/|_|\____/\__,_/\__/
</pre>

<p align="center"><b>Lookout Mxv (v1.0.5.1) — A modern GlassOS network dashboard running directly on your OpenWrt router.</b><br>
Real-time per-device throughput, connection topology, processor &amp; memory telemetry, Wi-Fi health, DNS privacy controls, ad blocking, and 30-day history.<br>
Served locally from the router itself. No external hardware, no cloud account, no tracking telemetry.</p>

<p align="center"><b><a href="https://rvcool5.github.io/Lookout-Mxv/">Try the Live Lookout Mxv Demo</a></b> · <a href="https://github.com/rvcool5/Lookout-Mxv/releases/latest">Download Latest Release (v1.0.5.1)</a></p>

![Lookout Mxv Dashboard](docs/screens/hero.png)

---

## What's New in Lookout Mxv v1.0.5.1

- **GlassOS Floating Bottom Dock & Clean Title-Case Views**: Frosted-glass centered bottom dock across desktop and mobile (`36×36` centered icon buttons with active indicator dots), in-page Title-Case headings, and a clean centered sign-in modal.
- **Unified Device Hero, Sleek Connection Topology & Graph-First Statistics**:
  - Single-device hero displays device name, IP/interface, live status pill, `↓ / ↑` speeds, and a compact rounded-square hop chain (`Internet → VPN → Router → Radio/Wired → Device`) with live ms badges.
  - Structured `2×2` overview graph grid (`Realtime Traffic`, `Traffic History`, `Last 24 Hours`, and graph-first `Device Statistics` with `Throughput Pulse` + `Signal Quality` and a 4-column exact summary row), followed by `Using Now`, `Top Applications`, and equal-height `Device Controls` (`VPN` top-right switch + compact 2-column inline options, `Privacy`, and `Device Management`) at the bottom.
  - Clean mobile (`<= 768px`) DOM stacking order and `2×2` serpentine mobile Connection Topology shown exclusively on the `Overview` tab.
  - Bullet-proof delegated touch/tap navigation on `Client Devices` so live 2-second poll refreshes never swallow mobile row taps.
- **Performance Deep-Dive & Hardware Thermal Telemetry**:
  - Dedicated `[ Processor | Memory ]` segmented views featuring per-core bars, CPU User/System/SoftIRQ split, IRQ rates, `/sys/class/hwmon` + `/sys/class/thermal` live temperature readings (including MediaTek `mt7615` sensors on MT7621 routers), RAM/Slab/`nf_conntrack`, USB swap & `/overlay` flash stats.
  - Aligned **Analytics & History** window selector (`Last hour` / `Last 24 hours`) paired side-by-side (`2fr` / `1fr`) with `Busiest moments` and live 2-second auto-refresh.
- **Traffic-Gated Network Topology & Auto-Naming**: Smooth moving dots highlight only active links (`> 10 KB/s`) with unclipped hop latency pills; strict device auto-naming strips malformed control characters and prioritizes manual names → DHCP leases → mDNS/SSDP.
- **Browser-Cached Domain & App Icons (Zero Router Overhead)**: Expanded domain rules (`Prime Video`, `Amazon`, `Firebase`, `Google`, `Vewd`, `Nuvio`, `DigiCert`, `Cloudflare`, `Apple`, `GitHub`) plus client-side `localStorage` favicon caching with seamless monogram fallback, icon badges across `Live Connections`, and filtering of favicon lookup domains.
- **Privacy Allowlist, Blocked Domains & Self-Update**: Renamed **Allowed Domains (Privacy Allowlist)** alongside custom **Blocked Domains** (`dnsmasq` integration), plus in-portal self-update checking [`rvcool5/Lookout-Mxv`](https://github.com/rvcool5/Lookout-Mxv/releases/latest) and pre-gzipped `.js.gz` static assets for minimal flash/RAM usage on OpenWrt 24.10.

---

## Screenshots

Screenshots are captured with privacy redact mode enabled (`Eye` toggle in the top-right bar).

<table>
  <tr>
    <td width="33%"><a href="docs/screens/dashboard.png"><img src="docs/screens/dashboard.png" alt="Lookout Mxv Dashboard Overview"></a></td>
    <td width="33%"><a href="docs/screens/devices.png"><img src="docs/screens/devices.png" alt="Single-Device Hero, Connection Topology, and 2x2 Graphs"></a></td>
    <td width="33%"><a href="docs/screens/performance.png"><img src="docs/screens/performance.png" alt="Performance Processor, Temperature, and Memory Deep-Dive"></a></td>
  </tr>
  <tr>
    <td align="center"><sub>Dashboard Overview &amp; GlassOS Dock</sub></td>
    <td align="center"><sub>Device Hero, Sleek Topology &amp; 2×2 Graphs</sub></td>
    <td align="center"><sub>Performance, Thermal &amp; Service Breakdown</sub></td>
  </tr>
  <tr>
    <td width="33%"><a href="docs/screens/topology.png"><img src="docs/screens/topology.png" alt="Network Topology with Live Traffic Dots"></a></td>
    <td width="33%"><a href="docs/screens/live.png"><img src="docs/screens/live.png" alt="Live Connections with Website and App Icons"></a></td>
    <td width="33%"><a href="docs/screens/insights.png"><img src="docs/screens/insights.png" alt="30-Day Insights and Usage Breakdown"></a></td>
  </tr>
  <tr>
    <td align="center"><sub>Traffic-Gated Network Topology</sub></td>
    <td align="center"><sub>Live Connections with Domain Icons</sub></td>
    <td align="center"><sub>30-Day Insights &amp; Latency Quality</sub></td>
  </tr>
  <tr>
    <td width="33%"><a href="docs/screens/map.png"><img src="docs/screens/map.png" alt="Global Traffic Map with Home Country Selector"></a></td>
    <td width="33%"><a href="docs/screens/coverage.png"><img src="docs/screens/coverage.png" alt="Wi-Fi Signal Strength Coverage"></a></td>
    <td width="33%"><a href="docs/screens/vpn.png"><img src="docs/screens/vpn.png" alt="Virtual Private Network Tunnels and Live Statistics"></a></td>
  </tr>
  <tr>
    <td align="center"><sub>Globe Map &amp; Home Country Selector</sub></td>
    <td align="center"><sub>Wi-Fi Coverage &amp; Radio Health</sub></td>
    <td align="center"><sub>Virtual Private Network &amp; Live Stats</sub></td>
  </tr>
</table>

---

## First-Time User Installation Guide (OpenWrt 24.10)

### 1. Prerequisites

- **Firmware**: OpenWrt **24.10** (e.g., D-Link DIR-882 A1 / MT7621, GL.iNet, Linksys, etc.) with `opkg` and root SSH access.
- **Flash Space**: ~1.1 MB free `/overlay` space for `lookout-mxv`.
- **Internet Access**: Needed on the router to install `opkg` runtime dependencies and fetch the GeoIP map (`geo.bin`).

---

### 2. Choose Storage Mode: With USB vs. Without USB (RAM)

#### Option A: With USB Storage (`/srv/lookout`) — **Recommended**

Best for **30-day per-device history**, zero flash wear, and swap support on 128 MB RAM routers:

```sh
# 1. Install USB storage tools
opkg update
opkg install kmod-usb-storage block-mount e2fsprogs

# 2. Identify your USB partition (e.g. /dev/sda1 or /dev/sda2)
block info

# 3. Format as ext4 if needed (WARNING: erases the chosen partition!)
# mkfs.ext4 -L lookout /dev/sda1

# 4. Mount permanently at /srv/lookout via UCI fstab
uci add fstab mount
uci set fstab.@mount[-1].target='/srv/lookout'
uci set fstab.@mount[-1].device='/dev/sda1'   # match your partition/UUID
uci set fstab.@mount[-1].fstype='ext4'
uci set fstab.@mount[-1].options='rw,noatime'
uci set fstab.@mount[-1].enabled='1'
uci commit fstab
/etc/init.d/fstab enable && /etc/init.d/fstab restart

# 5. Create Lookout data directory (and optional 512 MB swap on 128 MB RAM devices)
mkdir -p /srv/lookout/lookout
# Optional swap:
# dd if=/dev/zero of=/srv/lookout/swapfile bs=1M count=512
# chmod 600 /srv/lookout/swapfile && mkswap /srv/lookout/swapfile && swapon /srv/lookout/swapfile
df -h /srv/lookout
```

#### Option B: Without USB (RAM `/tmp/lookout`) — **Light Mode**

No USB drive required. History lives in router RAM (`/tmp/lookout`), leaving internal flash untouched (metrics reset after a reboot):

```sh
mkdir -p /tmp/lookout/data

# During setup (or via UCI), point Lookout's data directory to RAM and keep retention compact:
uci set lookout.main.data_dir='/tmp/lookout/data'
uci set lookout.main.days='3'
uci commit lookout
```

> **Tip for Without-USB routers with tight RAM/flash**: Skip downloading `geo.bin` (~5 MB) unless you have ample `/overlay` or `/tmp` free space, or store `geo.bin` in `/tmp/lookout/` if RAM allows.

---

### 3. Install Dependencies & Base `lookout` Package

`lookout-mxv` overlays and extends the base `lookout` OpenWrt package (`Depends: lookout`):

```sh
opkg update
opkg install lua luci-lib-jsonc luci-lib-nixio iw uhttpd ca-bundle

# Recommended performance & feature packages:
opkg install libubus-lua libuci-lua tcpdump-mini
```

Ensure the base `lookout` package is installed first, then install **Lookout Mxv**.

---

### 4. Download & Install `lookout-mxv_1.0.5.1-vr1_all.ipk`

Download directly onto the router (or copy from your computer via `scp -O` and install):

```sh
wget -O /tmp/lookout-mxv_1.0.5.1-vr1_all.ipk \
  https://github.com/rvcool5/Lookout-Mxv/releases/download/v1.0.5.1/lookout-mxv_1.0.5.1-vr1_all.ipk

opkg install /tmp/lookout-mxv_1.0.5.1-vr1_all.ipk
rm -f /tmp/lookout-mxv_1.0.5.1-vr1_all.ipk
```

> On install, `lookout-mxv` automatically backs up stock files to `/usr/share/lookout/www-stock-bak` and `/usr/share/lookout/backend-stock-bak` while preserving `/etc/config/lookout` and existing `/srv/lookout/lookout` history.

---

### 5. Enable, Start & Verify

```sh
/etc/init.d/lookout enable
/etc/init.d/lookout restart

# Confirm clean startup with zero errors:
lookout status
lookout doctor
logread -e lookout
```

---

### 6. First-Time Web Setup Wizard

1. Print the setup URL and one-time claim token on the router:
   ```sh
   lookout url
   lookout setup
   ```
2. Open `http://<router-ip>:8080/` (for example, `http://192.168.1.1:8080/` or `http://192.168.0.1:8080/`) in your browser.
3. Choose **USB storage** (`/srv/lookout/lookout`, 30/31-day retention) or **RAM storage** (`/tmp/lookout/data` if running without USB), enable DNS logging, and click **Apply**.
4. Retrieve your browser sign-in key anytime via `lookout key` (`lookout key --new` rotates it).

---

### 7. Upgrading & Uninstalling

- **In-Portal Auto Update**: Open **Settings → Updates** in Lookout Mxv to check [`rvcool5/Lookout-Mxv`](https://github.com/rvcool5/Lookout-Mxv/releases/latest) and upgrade directly from the browser.
- **Manual Upgrade via SSH**:
  ```sh
  opkg install /tmp/lookout-mxv_1.0.5.1-vr1_all.ipk
  ```
  Your UCI config, access keys, and USB history are preserved.
- **Revert to Stock `lookout`**:
  ```sh
  opkg remove lookout-mxv
  ```
- **Remove Everything**:
  ```sh
  opkg remove lookout-mxv lookout luci-app-lookout
  ```

---

## CLI Quick Reference

```sh
lookout key        # Print dashboard access key (--new rotates)
lookout doctor     # Check collector, storage, offload, and DNS status
lookout status     # Show running services and web address
lookout setup      # Print setup token or complete setup from shell
lookout url        # Print dashboard URL
lookout logs       # Tail recent Lookout logs
```

---

## Privacy & Architecture

- Nothing is recorded until initial setup is finished.
- Per-device domain lists can be toggled off in **Settings**, and **Device Controls → Privacy Mode** pauses tracking or erases history per device.
- **Erase all data** (`POST /api/x?op=reset_all`) wipes stored daily history, device records, and offline entries immediately.
- Zero external telemetry leaves your router unless you explicitly configure **Cloud Sync** or **Remote Access** (Tailscale / Cloudflare Tunnel). Website icons use client-side browser caching so the router performs zero icon fetches.
- For architecture details see [docs/architecture.md](docs/architecture.md), [docs/cloud-sync.md](docs/cloud-sync.md), and [docs/remote-access.md](docs/remote-access.md).

---

## Credits & Licence

Lookout Mxv is built upon and extends the open-source **[TheRohit/lookout](https://github.com/TheRohit/lookout)** project.

Licensed under MIT with attribution (see [LICENSE](LICENSE)). Any copy, fork, or derived work must retain the licence and attribution to **[https://github.com/TheRohit/lookout](https://github.com/TheRohit/lookout)**. Location lookups use DB-IP Lite (CC BY 4.0, "IP Geolocation by DB-IP") and iptoasn (public domain) shipped via `geo.bin`. App and service logos remain trademarks of their respective owners and are used strictly as UI labels.
