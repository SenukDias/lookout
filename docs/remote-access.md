# Reaching lookout from outside your home

lookout listens on your LAN only, and nothing in it opens a port to the internet. To see the
dashboard from elsewhere, put one of these in front of it. On OpenWrt with a package manager,
**Settings → Access & security → Remote access** sets either one up for you (below). You can also set them up by hand
(the sections after that); lookout then shows them as "Set up outside lookout" and only reads their
status.

| | Tailscale | Cloudflare Tunnel + Access |
|---|---|---|
| Who can open the dashboard | your own devices, signed in to your tailnet | anyone you allow by email, from any browser |
| Address | `http://192.168.1.1:8080/` (the LAN address, through the tailnet) | `https://dash.example.com/` (a hostname you own) |
| Needs | the `tailscale` package (`kmod-tun`, `ca-bundle`) | the `cloudflared` package, a domain on Cloudflare |
| Memory on the router | tens of MB (not yet measured on OpenWrt) | about 34 MB, measured |
| Long-term history Worker | no | yes ([worker/README.md](../worker/README.md)) |

Rules that hold for both:

- **The lookout access key is still required.** Remote access is a second lock, not a
  replacement. Requests that arrive through either tool look like local ones to the router;
  lookout gives them no extra trust.
- **Never forward port 8080 on your WAN**, and do not use Cloudflare "quick tunnels"
  (`trycloudflare.com`): they have no login in front and a public address.
- After a **sysupgrade** OpenWrt removes added packages. lookout's settings survive
  (`/etc/config/lookout`, `/etc/lookout/`), but Tailscale or cloudflared must be installed again.
  Attended sysupgrade, which reinstalls packages, avoids this.
- Run the commands below over SSH on the router. Replace `192.168.1.1` and `8080` with what
  `lookout url` prints.

## Set up from the dashboard

Open **Settings → Access & security → Remote access** and choose **Set up** on a card. lookout checks the router first
(free memory, flash space, the package feed, the TUN driver, the clock) and refuses with a reason
when something is missing: under 64 MB of RAM it won't install anything. Before it changes
anything it lists each step, with the download and installed size from your package manager, and
asks you to tick the ones that need your OK (installing a package, adding a firewall zone). The
steps then run in the background on the router and the card follows them; you can leave the page.

**Tailscale.** Choose what to reach:

- *Dashboard* (on by default): shared at `https://<router>.<tailnet>.ts.net/` with
  `tailscale serve`, which forwards to a loopback listener the dashboard gains. No firewall change.
  If your tailnet doesn't allow HTTPS certificates yet, the card says where to turn them on and
  waits. If `serve` fails, the card offers the router's Tailscale address instead, which needs the
  firewall zone.
- *SSH from your tailnet*: the router's own SSH server, reached over Tailscale. Needs the firewall
  zone.
- *Home network*: advertises your LAN ranges. Needs the firewall zone, and approval of the route in
  the Tailscale admin console; the card shows "Waiting for approval" until then.

The firewall zone (`lookout_ts`, device `tailscale0`) rejects everything by default and lets in only
what you chose. lookout always passes `--accept-dns=false`. Signing in: the card shows **Sign in to
Tailscale**, which opens the sign-in page; or paste an auth key (it is passed once, through a file,
and kept nowhere).

**Cloudflare Tunnel.** Create the tunnel and the Access application in Cloudflare first (steps 1 to
3 of the by-hand section; the service URL is `http://localhost:8080`). Then paste the public
hostname and the tunnel token. The token is checked for shape, saved in
`/etc/lookout/cloudflared.token` (mode 600, root only), never shown again and never put on a
command line: lookout runs cloudflared under its own service, `lookout-tunnel`, which hands it the
token in the environment and limits its memory (`GOMEMLIMIT`, 32 MiB). The package's own
`cloudflared` service stays off. Where the feed has no cloudflared, lookout downloads the official
static binary and installs it only if its SHA-256 matches the one pinned in this release.

**The Access check.** When the tunnel is up, the router opens a one-time test address on your
hostname without signing in. A Cloudflare Access sign-in page means the dashboard is protected. If
the test reaches lookout itself, **anyone on the internet can reach your dashboard's sign-in
page**: lookout stops the tunnel, shows a red banner and raises a health item. Add the Access
application and choose **Check again**, or **Run anyway** if you accept the risk. The check runs
again every day.

**Afterwards.** Each card has Turn off / Turn on, Change options, a redacted log, and Remove
(which can also uninstall the package). After a sysupgrade removes the packages, the dashboard
shows "no longer installed" with **Reinstall**; your settings were kept. lookout never changes an
install it didn't make.

## Tailscale (by hand)

Tailscale connects the router to your own devices over WireGuard. The setup below makes the router
a *subnet router* for your LAN, so from any device signed in to your tailnet the dashboard is at
its usual address.

1. Install and start it:

   ```sh
   apk update && apk add tailscale                 # OpenWrt 25.12
   opkg update && opkg install tailscale           # OpenWrt 24.10
   /etc/init.d/tailscale enable
   /etc/init.d/tailscale start
   ```

2. Sign in and advertise the LAN (use your LAN's range; `ip -4 addr show br-lan` shows it). Keep
   `--accept-dns=false` so Tailscale never changes the router's DNS:

   ```sh
   tailscale up --accept-dns=false --advertise-routes=192.168.1.0/24
   ```

   It prints a sign-in link. Open it, sign in, then in the Tailscale admin console open the
   router's machine → **Edit route settings** and approve the route.

3. Let traffic from the tailnet in. This adds an interface and a firewall zone for `tailscale0`
   and reloads the firewall (existing connections continue):

   ```sh
   uci set network.tailscale=interface
   uci set network.tailscale.proto=none
   uci set network.tailscale.device=tailscale0
   uci commit network
   uci add firewall zone
   uci set firewall.@zone[-1].name=tailscale
   uci set firewall.@zone[-1].input=ACCEPT
   uci set firewall.@zone[-1].output=ACCEPT
   uci set firewall.@zone[-1].forward=ACCEPT
   uci add_list firewall.@zone[-1].network=tailscale
   uci add firewall forwarding
   uci set firewall.@forwarding[-1].src=tailscale
   uci set firewall.@forwarding[-1].dest=lan
   uci commit firewall
   /etc/init.d/network reload && /etc/init.d/firewall reload
   ```

4. On a phone or laptop signed in to the same tailnet, with mobile data instead of your Wi-Fi,
   open `http://192.168.1.1:8080/`. lookout asks for its key as usual.

Settings → Access & security → Remote access then shows Tailscale as **Set up outside lookout**, with its state,
address and memory use.

To undo: `tailscale down`, `/etc/init.d/tailscale disable`, delete the `tailscale` zone,
forwarding and interface, then `apk del tailscale` (or `opkg remove tailscale`).

## Cloudflare Tunnel with Cloudflare Access (by hand)

The router keeps an outbound connection to Cloudflare; Cloudflare publishes the dashboard on a
hostname you own and asks every visitor to sign in with Cloudflare Access first. You need a
domain whose DNS is on Cloudflare (a free plan is enough) and a Cloudflare Zero Trust account
(free for up to 50 users).

1. **Create the tunnel.** In the Zero Trust dashboard: **Networks → Tunnels → Create a tunnel**,
   type *Cloudflared*, any name. Copy the token from the install command it shows (the long string
   after `--token`). Keep it private: it lets anyone run your tunnel.

2. **Publish the dashboard.** In the tunnel's **Public hostname** (or *Published application*)
   tab, add `dash.example.com` (your own hostname) with service **HTTP** and URL
   `192.168.1.1:8080`.

3. **Put Access in front.** **Access → Applications → Add an application → Self-hosted**, the same
   hostname, and a policy *Allow* with *Emails* set to your own address (and anyone else who should
   see the dashboard). Then, in the tunnel's hostname settings, turn on **Protect with Access**
   if your dashboard offers it, so the tunnel itself refuses requests without an Access sign-in.

4. **Run cloudflared on the router.**

   ```sh
   apk update && apk add cloudflared               # OpenWrt 25.12
   opkg update && opkg install cloudflared         # OpenWrt 24.10
   uci set cloudflared.config.token='<the token>'
   uci set cloudflared.config.metrics='127.0.0.1:20241'
   uci set cloudflared.config.enabled=1
   uci commit cloudflared
   /etc/init.d/cloudflared enable
   /etc/init.d/cloudflared restart
   ```

   The metrics address lets lookout's Settings card count the open links to Cloudflare (normally
   4). The packaged service passes the token on cloudflared's command line, so any user on the
   router can read it with `ps`; lookout never reads or shows command lines. If memory is tight,
   setting `GOMEMLIMIT=32MiB` in cloudflared's environment keeps it near 34 MB.

5. **Check that Access is in front.** In a private browser window open
   `https://dash.example.com/`. You must land on a Cloudflare Access sign-in page. If you see
   lookout's key prompt straight away, Access is **not** protecting the hostname and anyone on the
   internet can reach the login page: fix step 3 before going further.

After signing in to Access, lookout asks for its key as usual. Settings → Access & security → Remote access shows the
tunnel as **Set up outside lookout** with its connections to Cloudflare, and can run the Access
check for a hostname you type in.

**Longer history.** With a tunnel and Access in place you can deploy the history Worker on the
same hostname, so Insights and Map offer 3 and 12 months: [worker/README.md](../worker/README.md).

**Keeping remote loads fast.** lookout compresses API responses with gzip on the router before they
cross the tunnel, skips re-sending unchanged state (`204 No Content`), slows live polling on
higher-latency links, and loads brand icons and optional pages in the background. On OpenWrt
(`uhttpd`), static scripts and stylesheets carry a content hash (`?v=...`) but `uhttpd` sends no
`Cache-Control` header; if you add a Cloudflare Cache Rule for your dashboard hostname, set
**Bypass cache** for `/api/*` and HTML pages (`/`), and a long **Edge / Browser Cache TTL** (such
as 1 year) for `.js` and `.css` URLs that carry a `v=` query string. Never cache `/` or `/api/*`,
or upgrades and sign-in checks can serve stale responses.

To undo: `/etc/init.d/cloudflared disable && /etc/init.d/cloudflared stop`, remove the package,
then delete the tunnel and the Access application in the Zero Trust dashboard.

## Vendor firmware without packages

Routers that run lookout as a standalone install (no package manager, such as the Airtel AOT5222ZY) cannot
install either package, and Settings → Access & security → Remote access only shows what is already there, read only.
A static cloudflared binary can work there; [docs/airtel.md](airtel.md) describes the setup used on
that router.
