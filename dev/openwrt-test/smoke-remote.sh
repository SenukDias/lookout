#!/bin/sh
# smoke-remote.sh <package file>: Settings → Remote access end to end, through the installed
# package (plan 17.7). dev/smoke-packages.sh runs it in lookout-test:25.12.6 and :24.10.4.
# The fakes from tests/fixtures/remote/ stand in for the package feed, tailscale, tailscaled,
# cloudflared and the anonymous HTTPS check (see their README); apk/opkg/curl hand everything
# that is not theirs to the real program. No network, no account, no real token: the token is
# built from fixture JSON, and the test checks it never shows up in ps, the log, the API or
# lookout's run files.
# Everything goes the way the page goes: HTTP to the web server (httpd.lua) as the web user (/api/remote/*), the
# command spool, the root collector, remote-job.lua, procd services.
PKG=$1
FX=/src/tests/fixtures/remote
fails=0; passes=0
ok() { echo "  ok    $*"; passes=$((passes + 1)); }
bad() { echo "  FAIL  $*"; fails=$((fails + 1)); }
check() { d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
step() { echo; echo "== $*"; }
proc() { ps ww | grep -v grep | grep "$1"; }   # ww: busybox ps w cuts lines at 132 columns
inst() { case "$PKG" in *.apk) apk add --allow-untrusted "$PKG" ;; *) opkg install "$PKG" ;; esac; }
J='Content-Type: application/json'
U=http://127.0.0.1:8080/api/remote
api() {   # api <name> [query] [POST body]
  if [ -n "${3:-}" ]; then curl -s -b "lookout_key=$K" -X POST -H "$J" -H 'X-Lookout: 1' -d "$3" "$U/$1?${2:-}"
  else curl -s -b "lookout_key=$K" "$U/$1?${2:-}"; fi
}
jf() { jsonfilter -s "$1" -e "$2" 2>/dev/null; }
# waitjob <id> [field]: the job once it is done (or once <field> is set), polling like the page
waitjob() {
  i=0; while [ $i -lt 90 ]; do
    W=$(api job "id=$1")
    [ "$(jf "$W" '@.done')" = true ] && break
    [ -n "${2:-}" ] && [ -n "$(jf "$W" "@.$2")" ] && break
    sleep 1; i=$((i + 1))
  done
  echo "$W"
}
stepst() { jf "$1" "@.steps[@.id='$2'].status"; }
fake() { mkdir -p /var/fake; echo "$2" > "/var/fake/$1"; }

mkdir -p /var/run /var/lock /tmp/run
ubusd & sleep 1
procd & sleep 1
logd -S 256 >/dev/null 2>&1 & sleep 1

step "install $(basename "$PKG"), finish setup, listen on 127.0.0.1"
inst >/dev/null 2>&1
check "package installed" test -x /etc/init.d/lookout
check "lookout-tunnel service and tunnel-run installed" eval 'test -x /etc/init.d/lookout-tunnel && test -x /usr/lib/lookout/tunnel-run'
uci -q delete lookout.server.listen; uci add_list lookout.server.listen=127.0.0.1
uci set lookout.setup.state=complete; uci commit lookout
/etc/init.d/lookout reload; sleep 6
lookout key --new >/dev/null; K=$(lookout key)
check "collector running" eval 'proc lookoutd.lua'
check "/api/remote/status answers the web user (200)" [ "$(curl -s -o /dev/null -w '%{http_code}' -b "lookout_key=$K" "$U/status")" = 200 ]
check "/api/remote/status without the key: 401" [ "$(curl -s -o /dev/null -w '%{http_code}' "$U/status")" = 401 ]
check "POST without X-Lookout or JSON type: 403" [ "$(curl -s -o /dev/null -w '%{http_code}' -b "lookout_key=$K" -X POST -H 'Content-Type: text/plain' -d '{"kind":"tailscale"}' "$U/disconnect")" = 403 ]

step "fakes in place of the feed, tailscale, cloudflared and the HTTPS check"
mkdir -p /usr/share/lookout-fakes
cp -r "$FX/bin" "$FX/pm" "$FX/init" /usr/share/lookout-fakes/
case "$PKG" in
  *.apk) mv /usr/bin/apk /usr/bin/apk.real; ln -s /usr/share/lookout-fakes/bin/apk /usr/bin/apk ;;
  *) mv /bin/opkg /bin/opkg.real; ln -s /usr/share/lookout-fakes/bin/opkg /bin/opkg ;;
esac
mv /usr/bin/curl /usr/bin/curl.real; ln -s /usr/share/lookout-fakes/bin/curl /usr/bin/curl
fake verify.forward 127.0.0.1:8080   # "public": the check really reaches this dashboard's probe
S=$(api status)
check "status: OpenWrt firmware, the package manager, both absent" eval '[ "$(jf "$S" @.firmware)" = openwrt ] && [ -n "$(jf "$S" @.pkg_manager)" ] && [ "$(jf "$S" @.tailscale.state)" = absent ] && [ "$(jf "$S" @.cloudflare.state)" = absent ]'

step "Tailscale: check, plan, install, sign-in link, serve, SSH zone"
R=$(api check "kind=tailscale&refresh=1"); id=$(jf "$R" @.job)
check "check is a background job" [ -n "$id" ]
waitjob "$id" >/dev/null
C=$(jf "$(api status)" @.checks.tailscale)
echo "    check: $(echo "$C" | cut -c1-200)"
check "check: can install, sizes from the package manager" eval '[ "$(jf "$C" @.can_install)" = true ] && [ "$(jf "$C" @.install.download_bytes)" -gt 0 ]'
P=$(api plan "" '{"kind":"tailscale","options":{"dashboard":true,"ssh":true}}')
check "plan lists the install and the firewall zone, both needing consent" eval '[ -n "$(jf "$P" "@.actions[@.consent=\"install\"]")" ] && [ -n "$(jf "$P" "@.actions[@.consent=\"fw_zone\"]")" ]'
check "plan sentences never name a service; the technical lines do" eval '! jf "$P" "@.actions[*].text" | grep -qi "tailscaled\|lookout-tunnel\|cloudflared"'
R=$(api apply "" '{"kind":"tailscale","options":{"dashboard":true,"ssh":true},"consents":["install"]}')
check "apply without the zone consent is refused" eval 'id=$(jf "$R" @.job); W=$(waitjob "$id"); [ "$(jf "$W" @.ok)" = false ] && [ "$(jf "$W" @.error)" = consent ]'
R=$(api apply "" '{"kind":"tailscale","options":{"dashboard":true,"ssh":true},"consents":["install","fw_zone"]}'); TS=$(jf "$R" @.job)
W=$(waitjob "$TS" auth_url)
check "the job shows the sign-in link" [ "$(jf "$W" @.auth_url)" = https://login.tailscale.com/a/fake0123456789 ]
check "install, firewall zone and service steps done" eval '[ "$(stepst "$W" install)" = ok ] && [ "$(stepst "$W" firewall)" = ok ] && [ "$(stepst "$W" service)" = ok ]'
S=$(api status)
check "status: working on that job" eval '[ "$(jf "$S" @.tailscale.state)" = working ] && [ "$(jf "$S" @.tailscale.job)" = "$TS" ]'
check "tailscaled runs under procd" eval 'proc tailscaled'
echo Running > /var/fake/ts.state   # the owner signs in on their phone
W=$(waitjob "$TS")
check "job ends ok: signed in, dashboard shared" eval '[ "$(jf "$W" @.ok)" = true ] && [ "$(stepst "$W" signin)" = ok ] && [ "$(stepst "$W" dashboard)" = ok ]'
S=$(api status)
check "status: running, https://home-router.tail1234.ts.net/, SSH on" eval '[ "$(jf "$S" @.tailscale.state)" = running ] && [ "$(jf "$S" @.tailscale.url)" = https://home-router.tail1234.ts.net/ ] && [ "$(jf "$S" @.tailscale.ssh)" = true ]'
check "firewall zone lookout_ts: tailscale0, input REJECT, SSH allowed" eval '[ "$(uci -q get firewall.lookout_ts.device)" = tailscale0 ] && [ "$(uci -q get firewall.lookout_ts.input)" = REJECT ] && [ "$(uci -q get firewall.lookout_ts_ssh.dest_port)" = 22 ]'
check "made by lookout (owner)" [ "$(uci -q get lookout.tailscale.owner)" = lookout ]
L=$(api logs kind=tailscale); [ "$(jf "$L" @.pending)" = true ] && { sleep 3; L=$(api logs kind=tailscale); }
check "log: lines, sign-in link and email hidden" eval '[ -n "$(jf "$L" "@.lines[0]")" ] && ! echo "$L" | grep -q "fake0123456789\|someone@example.com"'
R=$(api disconnect "" '{"kind":"tailscale"}'); W=$(waitjob "$(jf "$R" @.job)")
check "disconnect: stopped" eval '[ "$(jf "$W" @.ok)" = true ] && [ "$(jf "$(api status)" @.tailscale.state)" = stopped ]'
R=$(api connect "" '{"kind":"tailscale"}'); W=$(waitjob "$(jf "$R" @.job)")
check "connect: running again" eval '[ "$(jf "$W" @.ok)" = true ] && [ "$(jf "$(api status)" @.tailscale.state)" = running ]'
R=$(api remove "" '{"kind":"tailscale","uninstall":true}'); W=$(waitjob "$(jf "$R" @.job)")
check "remove with uninstall: absent, zone and settings gone, tailscaled stopped" eval '[ "$(jf "$W" @.ok)" = true ] && [ "$(jf "$(api status)" @.tailscale.state)" = absent ] && [ -z "$(uci -q get firewall.lookout_ts)" ] && ! proc tailscaled && [ ! -x /usr/sbin/tailscale ]'
check "the last action is in status for the page" [ "$(jf "$(api status)" @.tailscale.last.verb)" = remove ]

step "Cloudflare Tunnel: token, install from the feed, lookout-tunnel, Access check"
TOKEN=$(printf '%s' '{"a":"fixture0123456789abcdef0123","t":"00000000-0000-0000-0000-000000000000","s":"Zml4dHVyZS1ub3QtYS1yZWFsLXNlY3JldA=="}' | lua -e 'io.write((require("nixio").bin.b64encode(io.read("*a"))))')
NEEDLE=$(echo "$TOKEN" | cut -c4-40)
check "fixture token built (eyJ..., 37 characters to look for)" eval '[ "${TOKEN#eyJ}" != "$TOKEN" ] && [ ${#NEEDLE} = 37 ]'
echo "$NEEDLE" > /tmp/needle   # grep -f: the needle itself never sits on a command line here
check "bad token refused before anything runs (400)" [ "$(curl -s -o /dev/null -w '%{http_code}' -b "lookout_key=$K" -X POST -H "$J" -H 'X-Lookout: 1' -d '{"kind":"cloudflare","token":"nope","hostname":"router.example.com","consents":["install"]}' "$U/apply")" = 400 ]
fake verify access
R=$(api apply "" "{\"kind\":\"cloudflare\",\"token\":\"$TOKEN\",\"hostname\":\"router.example.com\",\"consents\":[\"install\"]}"); CF=$(jf "$R" @.job)
W=$(waitjob "$CF")
echo "    steps: $(jf "$W" '@.steps[*].id' | tr '\n' ' ')/ $(jf "$W" '@.steps[*].status' | tr '\n' ' ')"
check "job ok, verified behind Access" eval '[ "$(jf "$W" @.ok)" = true ] && [ "$(jf "$W" @.result.result)" = verified ]'
S=$(api status)
check "status: running, 4 connections, verified" eval '[ "$(jf "$S" @.cloudflare.state)" = running ] && [ "$(jf "$S" @.cloudflare.connections)" = 4 ] && [ "$(jf "$S" @.cloudflare.verified)" = true ]'
check "cloudflared runs under lookout-tunnel (procd), the package's own service is off" eval 'ubus call service list "{\"name\":\"lookout-tunnel\"}" | grep -q cloudflared && ! ubus call service list "{\"name\":\"cloudflared\"}" | grep -q "\"running\": true"'
check "token file mode 600 root" eval '[ "$(ls -l /etc/lookout/cloudflared.token | cut -c1-10)" = "-rw-------" ] && [ "$(ls -l /etc/lookout/cloudflared.token | awk "{print \$3}")" = root ]'
check "cloudflared got the token from its environment" [ "$(cat /var/fake/cf.token)" = ok ]
L=$(api logs kind=cloudflare); [ "$(jf "$L" @.pending)" = true ] && { sleep 3; L=$(api logs kind=cloudflare); }
leak() { grep -Ff /tmp/needle | sed "s/$NEEDLE/<TOKEN>/g" | cut -c1-200 | sed 's/^/    leak: /'; }
for p in /proc/[0-9]*; do tr '\0' ' ' < "$p/cmdline" 2>/dev/null; echo; done > /tmp/cmdlines
leak < /tmp/cmdlines
check "token not on any command line" eval '! grep -qFf /tmp/needle /tmp/cmdlines'
# the fake cloudflared logs a token= line on purpose (the worst a real one could do); lookout's
# log answer must mask it (checked below), and nothing lookout itself logs may carry the token
logread > /tmp/syslog; grep -v ' cloudflared' /tmp/syslog | leak
check "the fake's token= line is in the raw log (so the masking below is tested)" grep -qFf /tmp/needle /tmp/syslog
check "nothing else in the system log carries the token" eval '! grep -v " cloudflared" /tmp/syslog | grep -qFf /tmp/needle'
check "token not in status, job or log answers" eval '! { api status; api job "id=$CF"; echo "$L"; } | grep -qFf /tmp/needle'
grep -rlFf /tmp/needle /tmp/lookout /etc/config/lookout 2>/dev/null | sed 's/^/    file with the token: /'
check "token not in lookout's run files or its config" eval '! grep -rqFf /tmp/needle /tmp/lookout /etc/config/lookout'
check "private run dir is root-only (0700)" [ "$(ls -ld /tmp/lookout/remote/private | cut -c1-10)" = drwx------ ]
check "the job's request (with the token) is gone from it" eval '[ -z "$(ls /tmp/lookout/remote/private/*.json 2>/dev/null)" ]'

step "a public hostname stops the tunnel; Run anyway; Check again once Access is added"
fake verify public
R=$(api verify "" '{"kind":"cloudflare"}'); W=$(waitjob "$(jf "$R" @.job)")
S=$(api status)
check "the anonymous request reached this dashboard's probe: tunnel stopped, paused_public" eval '[ "$(jf "$S" @.cloudflare.state)" = paused_public ] && ! proc "cloudflared tunnel"'
i=0; while [ $i -lt 30 ]; do   # the collector adds health items on its next write
  H=$(curl -s -b "lookout_key=$K" 'http://127.0.0.1:8080/api/x?op=state'); echo "$H" | grep -q '"remote_public"' && break; sleep 1; i=$((i + 1))
done
check "health item remote_public on the dashboard" eval 'echo "$H" | grep -q "\"remote_public\""'
R=$(api run_anyway "" '{"kind":"cloudflare"}'); W=$(waitjob "$(jf "$R" @.job)")
check "Run anyway: running, allow_public" eval '[ "$(jf "$(api status)" @.cloudflare.state)" = running ] && [ "$(jf "$(api status)" @.cloudflare.allow_public)" = true ]'
fake verify access
R=$(api verify "" '{"kind":"cloudflare"}'); W=$(waitjob "$(jf "$R" @.job)")
check "Access in front again: verified, allow_public cleared" eval '[ "$(jf "$(api status)" @.cloudflare.verified)" = true ] && [ "$(jf "$(api status)" @.cloudflare.allow_public)" = false ]'

step "disconnect, connect, remove"
R=$(api disconnect "" '{"kind":"cloudflare"}'); waitjob "$(jf "$R" @.job)" >/dev/null
check "disconnect: stopped, no cloudflared" eval '[ "$(jf "$(api status)" @.cloudflare.state)" = stopped ] && ! proc "cloudflared tunnel"'
R=$(api connect "" '{"kind":"cloudflare"}'); waitjob "$(jf "$R" @.job)" >/dev/null
check "connect: running" [ "$(jf "$(api status)" @.cloudflare.state)" = running ]
R=$(api remove "" '{"kind":"cloudflare"}'); waitjob "$(jf "$R" @.job)" >/dev/null
check "remove: token file and settings gone, package kept" eval '[ ! -e /etc/lookout/cloudflared.token ] && [ -z "$(uci -q get lookout.cloudflare.owner)" ] && [ -x /usr/bin/cloudflared ]'

step "an install lookout didn't make stays read-only"
S=$(api status)
check "the kept package is now outside lookout" [ "$(jf "$S" @.cloudflare.state)" = outside ]
check "disconnect refused (409 outside)" [ "$(curl -s -o /dev/null -w '%{http_code}' -b "lookout_key=$K" -X POST -H "$J" -H 'X-Lookout: 1' -d '{"kind":"cloudflare"}' "$U/disconnect")" = 409 ]

echo
echo "remote smoke: $passes passed, $fails failed"
[ $fails = 0 ]
