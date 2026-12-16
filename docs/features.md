# Features

A page-by-page tour of the dashboard, and what each feature needs from the router.

Screenshots are taken with **redact mode** on: one button in the header blurs every address, name
and domain, for sharing screenshots. Results for each router are in [hardware.md](hardware.md).

## Tour

### Dashboard
Router status, throughput history (1H / 1D / 1W / 1M), top devices and apps, retries per device, Wi-Fi health, a signal strip with every device on it, router health (CPU, memory, storage, connection table, kernel crashes with their cause, lookout's own footprint), the ad blocker and DNS stats (lookups, cache hit rate, top apps, resolver latency).

![Dashboard](screens/dashboard.png)

### Insights
30 days at a glance: how many days were clean, slow evenings, outages and power cuts with their length, when devices are online across a typical week, evening ping, active time and time in apps.

![Insights](screens/insights.png)

### Where your data goes
A globe with arcs from home to every country your traffic reaches, how much stays in the country, which networks carry it, who runs the servers, and how each server was placed.

![Data map](screens/map.png)

### Wi-Fi coverage by room
Walk around with your phone and measure each room. lookout keeps the median of 10 readings per band, compares rooms against the "good" line and says what to do, like using the 2.4 GHz network in a room where 5 GHz is weak.

![Coverage by room](screens/coverage.png)

### Topology
Internet → router → radios and switch ports → devices, with moving dots for live traffic. Click a device to open it.

![Topology](screens/topology.png)

### Access points
Every access point on one page: this router first, then each box with its devices (and how many have a weak signal) and its channels, with a line when two boxes overlap on the air. Each box has its own page: its devices weakest first, its radios, today's moves to and from it, its activity, and how lookout is connected to it. Add access point takes three steps; on stock OpenWrt, lookout can read the box's device list, follow joins and leaves as they happen, or run on the box itself. These screenshots use made-up example data, so nothing is blurred.

![Access points](screens/access-points.png)

![An access point's page](screens/access-point.png)

<table>
  <tr>
    <td width="70%"><a href="screens/access-points-add.png"><img src="screens/access-points-add.png" alt="Add access point, step 2: what lookout should show about it"></a></td>
    <td width="30%"><a href="screens/access-points-phone.png"><img src="screens/access-points-phone.png" alt="The Access points page on a phone"></a></td>
  </tr>
</table>

### Wi-Fi radios
Both bands with channel, width, transmit power, client count, average signal and traffic right now, a channel map, every device placed by signal strength, retries per device, the room coverage summary, and a table of every Wi-Fi device.

![Wi-Fi radios](screens/radios.png)

### Devices
Filter by status, band and device type, and search by name, IP, MAC or app. The list is sorted by bandwidth. Each device page shows the path to the internet, **Using now** (the apps and sites it is talking to, about 100 known apps, plus a plain line like *"Downloading from Steam, probably."*), a 24-hour signal and activity chart, connectivity logs, connections and who it talks to. You can rename it, capture 30 seconds of traffic as `.pcap`, or block its internet. Devices that advertise themselves over mDNS (AirPlay, Google Cast, HomeKit…) show up by name instead of MAC address. Devices with a private (random) MAC are listed too, and the device you are viewing from gets a **You** badge.

![Devices](screens/devices.png)

### Live connections
New internet connections as they open: device, destination, protocol, port and data.

![Live connections](screens/live.png)

### VPN
Send one device, or a few, through a VPN while the rest of the network keeps the normal connection. Add a WireGuard connection from your provider's file or its QR code (the router can make the key itself, so it never leaves the router), use a tunnel already on the router, or a Tailscale exit node set up through Remote access. Up to 4 connections and 64 devices; each says whether it is up, when it last answered and how much went through it. Choose what its devices do when it stops (no internet, or the normal connection) and where their DNS lookups go. Before anything changes, the page says what will: an install, a short network restart, the firewall change. Needs OpenWrt 24.10 or newer (nftables); WireGuard is installed from the firmware's package feed when you add a connection. On an access point the page says why it is not available.

![VPN](screens/vpn.png)

### Performance
How busy the processor is and where the memory goes, split by service: Wi-Fi, the ad blocker, lookout, DHCP and DNS, the router's own system, any other service, and the kernel's work moving packets. Numbers now, charts of the last hour or 24 hours, each service's programs, the three busiest moments and the service behind each, and a warning when memory runs low.

![Performance](screens/performance.png)

### Logs
Per-device daily usage for the last 30 days (data, apps, top sites), plus the event feed: joins, leaves, weak signal and heavy downloads.
Open **Traffic history** on a device's page to filter daily usage to that device, even when it is offline. Turn on **Offline** in the Devices filters to find recently disconnected devices. For older devices no longer listed there, choose a date in **Logs** and select the device's address.

![Logs](screens/logs.png)

### Settings

Router details and resources, what lookout records and its own footprint, cloud log status, the ad blocker (toggle, [StevenBlack](https://github.com/StevenBlack/hosts) list updates, allowlist), blocked devices, theme and sign-out.

Connect an existing AdGuard Home to check protection, filtering, enabled lists and rule counts. Refresh, reconnect or forget the read-only connection without changing DNS or taking over the installation.

![Settings](screens/settings.png)

## What depends on your router

| Feature | Needs | If missing |
|---|---|---|
| Wi-Fi devices and signal | `iw` and a Wi-Fi driver that reports stations | wired view only |
| Wired devices per port | a bridge with port information (DSA switches) | listed without a port |
| Per-app and per-device data | connection tracking that sees bytes | estimated from connection counts when hardware offload hides them (`nlbwmon` helps) |
| Apps, sites, "Using now" | dnsmasq query logging (setup asks; it restarts DNS for a few seconds) | devices and traffic only |
| Ad blocker | dnsmasq, or a running AdGuard Home (shown read-only) | off |
| Blocking a device | nftables (fw4) or iptables | the button is hidden |
| Crash causes | pstore/ramoops in the kernel | restarts listed without a cause |
| Packet capture | `tcpdump-mini` | the button is hidden |
| VPN for single devices | OpenWrt 24.10 or newer (nftables); `wireguard-tools` is installed when you add a connection | the page says why it is not available |

`lookout doctor` prints each check with what it found and the command that fixes it.

Back to the [README](../README.md); how it works inside: [architecture.md](architecture.md).
