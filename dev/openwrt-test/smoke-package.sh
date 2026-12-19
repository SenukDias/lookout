#!/bin/sh
# smoke-package.sh <package file>: install lookout's .apk/.ipk in an OpenWrt test container and
# exercise it end to end. dev/smoke-packages.sh runs it in lookout-test:25.12.6 and :24.10.4.
# ubusd, procd and logd are started first: procd acts as a plain service manager when it is not
# PID 1, so the real init script, uci-defaults and package scripts run as on a router. There is
# no netifd, so the "lan" listen address cannot be resolved; the test uses 127.0.0.1.
# Setup codes and keys are masked in the output. luci-app-lookout is taken from the same
# directory when it is there (dev/build-packages.sh builds both).
PKG=$1
DIR=$(dirname "$PKG")
HERE=$(cd "${0%/*}" && pwd)
LUCI=$(ls "$DIR"/luci-app-lookout[-_][0-9]* 2>/dev/null | head -n 1)
fails=0; passes=0
ok() { echo "  ok    $*"; passes=$((passes + 1)); }
bad() { echo "  FAIL  $*"; fails=$((fails + 1)); }
check() { d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
mask() { sed -e 's/[0-9a-f]\{32\}/<setup-code>/g' -e 's/[0-9a-f]\{24\}/<key>/g' -e 's/[0-9A-Z]\{26\}/<setup-code>/g' \
             -e 's/[0-9a-z]\{5\}-[0-9a-z]\{5\}-[0-9a-z]\{5\}-[0-9a-z]\{5\}-[0-9a-z]\{6\}/<setup-code>/g'; }
step() { echo; echo "== $*"; }
inst() { case "$PKG" in *.apk) apk add --allow-untrusted "$PKG" ;; *) opkg install "$PKG" ;; esac; }
rem() { case "$PKG" in *.apk) apk del lookout ;; *) opkg remove lookout ;; esac; }
add() { case "$1" in *.apk) apk add --allow-untrusted "$1" ;; *) opkg install "$1" ;; esac; }
del() { case "$PKG" in *.apk) apk del "$@" ;; *) opkg remove "$@" ;; esac; }
J='Content-Type: application/json'
login() { curl -s -o /dev/null -w '%{http_code}' -X POST -H "$J" -H 'X-Lookout: 1' -d "$1" 'http://127.0.0.1:8080/api/x?op=login'; }
hcode() { sed -n 's/.*"code": *"\([0-9A-Za-z]*\)".*/\1/p'; }
proc() { ps ww | grep -v grep | grep "$1"; }   # ww: busybox ps w cuts lines at 132 columns
owner() { ls -ld "$1" | awk '{print $1 " " $3 ":" $4}'; }
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }

mkdir -p /var/run /var/lock /tmp/run
ubusd & sleep 1
procd & sleep 1
logd -S 64 >/dev/null 2>&1 & sleep 1

step "install ($(basename "$PKG"))"
inst 2>&1 | mask
check "init script installed" test -x /etc/init.d/lookout
check "lookout CLI on PATH" test -x /usr/bin/lookout
check "web user lookout (uid 383)" grep -q '^lookout:x:383:383:' /etc/passwd
check "/etc/lookout is root:lookout 0750" [ "$(owner /etc/lookout)" = "drwxr-x--- root:lookout" ]
check "setup code: 26 Crockford base32 characters, mode 600, owned by lookout" eval '[ "$(owner /etc/lookout/setup-token)" = "-rw------- lookout:lookout" ] && grep -qx "[0-9A-HJKMNP-TV-Z]\{26\}" /etc/lookout/setup-token'
check "setup.state is new" [ "$(uci -q get lookout.setup.state)" = new ]
check "port stays 8080 (free)" [ "$(uci -q get lookout.server.port)" = 8080 ]
check "/etc/config/lookout readable by the web user (0644) and keeps its comments" eval '[ "$(owner /etc/config/lookout | cut -c1-10)" = "-rw-r--r--" ] && grep -q "^# lookout settings" /etc/config/lookout'
check "uci-defaults script consumed" test ! -e /etc/uci-defaults/90-lookout
echo "  keep.d/lookout:"; sed 's/^/    /' /lib/upgrade/keep.d/lookout
check "keep.d lists /etc/config/lookout, /etc/lookout/ and /etc/tailscale/" eval 'printf "/etc/config/lookout\n/etc/lookout/\n/etc/tailscale/\n" | cmp -s - /lib/upgrade/keep.d/lookout'
if command -v sysupgrade >/dev/null 2>&1; then
  check "sysupgrade -l would keep config and setup code" eval 'sysupgrade -l 2>/dev/null | grep -q "^/etc/config/lookout$" && sysupgrade -l 2>/dev/null | grep -q "^/etc/lookout/setup-token$"'
fi
check "service registered with procd" eval 'ubus call service list "{\"name\":\"lookout\"}" | grep -q "\"lookout\""'
sleep 4
check "collector runs in setup mode: the doctor and the inventory for the wizard, nothing recorded" eval 'proc lookoutd.lua && test -s /tmp/lookout/doctor.json && test -s /tmp/lookout/setup/inventory.json && test ! -e /tmp/lookout/state.json && test ! -e /srv/lookout/hist.json'
check "run dir: websetup/ lookout 0700, setup/ root:lookout 0750" eval '[ "$(owner /tmp/lookout/websetup)" = "drwx------ lookout:lookout" ] && [ "$(owner /tmp/lookout/setup)" = "drwxr-x--- root:lookout" ]'
check "no web server: 'lan' has no address here, and it says so" eval 'logread | grep -q "no address found for server.listen"'

step "listen on 127.0.0.1, reload"
uci -q delete lookout.server.listen; uci add_list lookout.server.listen=127.0.0.1; uci commit lookout
/etc/init.d/lookout reload; sleep 2
proc httpd.lua | sed 's/^/    /'
check "the web server (httpd.lua --daemon) runs as lookout, bound to 127.0.0.1:8080" eval 'proc "httpd.lua --daemon" | grep -q "^ *[0-9]* lookout .*--daemon 127.0.0.1:8080"'
check "one web server process, and no uhttpd of lookout's" eval '[ "$(proc "httpd.lua --daemon" | wc -l)" = 1 ] && ! proc "uhttpd.*lookout" | grep -q .'
check "GET / serves the UI (200)" [ "$(code http://127.0.0.1:8080/)" = 200 ]
check "index.html asks for versioned scripts (app.js?v=...)" eval 'curl -s http://127.0.0.1:8080/ | grep -q "src=\"app.js?v=[0-9a-f]\{8\}\""'
check "no directory listing: /api/ is not found (404)" [ "$(code http://127.0.0.1:8080/api/)" = 404 ]
check "the larger scripts are on flash only compressed (app.js.gz, no app.js)" eval 'test -s /usr/share/lookout/www/app.js.gz && test ! -e /usr/share/lookout/www/app.js'
check "app.js: sent compressed to a browser, the same text unpacked to a client without gzip" eval '[ "$(curl -s -H "Accept-Encoding: gzip" http://127.0.0.1:8080/app.js | gzip -dc | md5sum)" = "$(curl -s http://127.0.0.1:8080/app.js | md5sum)" ] && curl -s -D - -o /dev/null -H "Accept-Encoding: gzip" http://127.0.0.1:8080/app.js | grep -qi "^content-encoding: gzip"'
check "the address the page names for app.js never changes (immutable), another one is checked again" eval 'V=$(curl -s http://127.0.0.1:8080/ | sed -n "s/.*src=\"app.js?v=\([0-9a-f]*\)\".*/\1/p" | head -n 1); curl -s -D - -o /dev/null "http://127.0.0.1:8080/app.js?v=$V" | grep -qi "^cache-control: .*immutable" && curl -s -D - -o /dev/null "http://127.0.0.1:8080/app.js?v=0" | grep -qi "^cache-control: no-cache"'
check "a page address (/devices) is the dashboard" eval 'curl -s http://127.0.0.1:8080/devices | grep -q "<title>"'
check "api.lua answers: 403 setup before setup is complete (key or not)" [ "$(code 'http://127.0.0.1:8080/api/x?op=state')" = 403 ]
lookout key --new >/dev/null
K=$(lookout key)
check "key file /etc/lookout/key (server.key_file) root:lookout 0640" [ "$(owner /etc/lookout/key)" = "-rw-r----- root:lookout" ]
check "api.lua with the key, before setup: 403 setup (the page goes to the wizard)" eval "curl -s -b lookout_key=$K 'http://127.0.0.1:8080/api/x?op=state' | grep -q '\"setup\"'"
check "api/setup/status answers (the route /api/setup/<name>)" eval "curl -s http://127.0.0.1:8080/api/setup/status | grep -q '\"state\":\"new\"'"

step "sign-in: HttpOnly cookie, X-Lookout header"
check "a POST a cross-site form could send (text/plain, no X-Lookout) is refused (403)" [ "$(code -X POST -H 'Content-Type: text/plain' -d "{\"key\":\"$K\"}" 'http://127.0.0.1:8080/api/x?op=login')" = 403 ]
check "a wrong key: 401" [ "$(login '{"key":"nope"}')" = 401 ]
HDR=$(curl -s -D - -o /dev/null -X POST -H "$J" -H 'X-Lookout: 1' -d "{\"key\":\"$K\"}" 'http://127.0.0.1:8080/api/x?op=login' | tr -d '\r')
echo "$HDR" | grep -i '^set-cookie' | mask | sed 's/^/    /'
check "op=login sets lookout_key as HttpOnly, SameSite=Strict" eval 'echo "$HDR" | grep -qi "^set-cookie: lookout_key=.*; HttpOnly; SameSite=Strict"'
check "lookout _handoff during setup gives the setup code" eval 'lookout _handoff | grep -q "\"setup\":true" && [ "$(lookout _handoff | hcode)" = "$(cat /etc/lookout/setup-token)" ]'
check "brand logos ship with lookout: icons.js served (200), defines LOOKOUT_APPS" eval '[ "$(code http://127.0.0.1:8080/icons.js)" = 200 ] && curl -s http://127.0.0.1:8080/icons.js | grep -q "window.LOOKOUT_APPS"'
check "index.html asks for icons.js with a content version" eval 'curl -s http://127.0.0.1:8080/ | grep -q "src=\"icons.js?v=[0-9a-f]\{8\}\""'
check "run dir: cmd/ lookout 0750, cmd-done/ root:lookout 0750" eval '[ "$(owner /tmp/lookout/cmd)" = "drwxr-x--- lookout:lookout" ] && [ "$(owner /tmp/lookout/cmd-done)" = "drwxr-x--- root:lookout" ]'

step "lookout CLI"
lookout version
lookout status | mask
echo "  -- lookout doctor"; lookout doctor 2>&1 | mask; echo "  (exit $?)"
check "doctor runs and names the router" eval 'lookout doctor 2>&1 | grep -q "router\\|Router"'
check "doctor --report is redacted JSON" eval 'lookout doctor --report 2>/dev/null | grep -q "\"redacted\": *true"'
echo "  -- lookout setup"; lookout setup | mask
check "setup --show-token prints the code in groups of five" eval '[ "$(lookout setup --show-token | tr -d - | tr a-z A-Z)" = "$(cat /etc/lookout/setup-token)" ] && lookout setup --show-token | grep -qx "[0-9a-z]\{5\}-[0-9a-z]\{5\}-[0-9a-z]\{5\}-[0-9a-z]\{5\}-[0-9a-z]\{6\}"'
echo "  -- lookout logs -n 3"; lookout logs -n 3 | mask
check "lookout url" eval '[ "$(lookout url)" = "http://127.0.0.1:8080/" ]'
check "unknown command exits 2" eval 'lookout frobnicate >/dev/null 2>&1; [ $? = 2 ]'

step "geo update from a local server"
mkdir -p /tmp/geosrv && printf 'LKGEO1\nfake location table for the smoke test\n' > /tmp/geosrv/geo.bin
( cd /tmp/geosrv && sha256sum geo.bin | cut -d' ' -f1 > geo.bin.sha256 )
uhttpd -f -h /tmp/geosrv -p 127.0.0.1:8099 >/dev/null 2>&1 & GEO=$!; sleep 1
lookout geo update --url http://127.0.0.1:8099/geo.bin
check "geo.bin saved in the data dir, checksum verified" cmp -s /tmp/geosrv/geo.bin /srv/lookout/geo.bin
check "no link next to the program (the collector reads the data dir since phase 8)" eval '! test -L /usr/lib/lookout/geo.bin'
check "a wrong checksum is refused" eval '! lookout geo update --url http://127.0.0.1:8099/geo.bin --sha256 0000000000000000000000000000000000000000000000000000000000000000'
printf 'not a geo file\n' > /tmp/geosrv/bad.bin
check "a file that is not a geo database is refused" eval '! lookout geo update --url http://127.0.0.1:8099/bad.bin --no-verify'
kill $GEO

step "setup wizard API, claim to apply (dev/openwrt-test/wizard.lua)"
PW=smoke-pass-0123
CPID=$(cat /tmp/lookout/collector.pid)
lua "$HERE/wizard.lua" http://127.0.0.1:8080 "$(lookout setup --show-token)" "$PW" 2>&1 | mask | tee /tmp/wizard.out
check "the wizard's calls answered as setup.js expects, apply ok" grep -q '^  ok    setup wizard API' /tmp/wizard.out
K=$PW
check "setup.state complete, setup code deleted" eval '[ "$(uci -q get lookout.setup.state)" = complete ] && test ! -e /etc/lookout/setup-token'
check "the password is the dashboard key: /etc/lookout/key root:lookout 0640" eval '[ "$(cat /etc/lookout/key)" = "$PW" ] && [ "$(owner /etc/lookout/key)" = "-rw-r----- root:lookout" ]'
check "settings saved in UCI with config_version 1" eval '[ "$(uci -q get lookout.main.config_version)" = 1 ] && uci -q get lookout.setup.completed >/dev/null'
sleep 3
proc lookoutd.lua | sed 's/^/    /'
check "collector restarted itself in place (same pid), runs as root, niced" eval '[ "$(cat /tmp/lookout/collector.pid)" = "$CPID" ] && proc lookoutd.lua | grep -q "^ *[0-9]* root .* SN "'
check "api.lua serves state.json (200, JSON with you=127.0.0.1)" eval "curl -s -b lookout_key=$K 'http://127.0.0.1:8080/api/x?op=state' | grep -Eq '^\\{\"you\":(\\{\"ip\":)?\"127\\.0\\.0\\.1\"'"
check "the web server kept running across the reload" eval 'proc "httpd.lua --daemon" | grep -q "lookout .*--daemon 127.0.0.1:8080"'
lookout status | mask

step "LuCI hand-off (lookout _handoff, then op=login {handoff})"
C=$(lookout _handoff | hcode)
check "a 32-hex code in a 0700 directory the web user owns" eval '[ ${#C} = 32 ] && [ "$(owner /tmp/lookout/handoff)" = "drwx------ lookout:lookout" ] && test -f /tmp/lookout/handoff/$C'
check "the code signs in once (200)" [ "$(login "{\"handoff\":\"$C\"}")" = 200 ]
check "and not twice (401)" [ "$(login "{\"handoff\":\"$C\"}")" = 401 ]

if [ -n "$LUCI" ]; then
  step "luci-app-lookout ($(basename "$LUCI"))"
  add "$LUCI" 2>&1 | tail -n 2
  check "menu entry Status → lookout (valid JSON)" eval 'jsonfilter -i /usr/share/luci/menu.d/luci-app-lookout.json -e "@[\"admin/status/lookout\"].action.path" | grep -qx lookout/dashboard'
  check "ACL grants ubus lookout.handoff only" eval '[ "$(jsonfilter -i /usr/share/rpcd/acl.d/luci-app-lookout.json -e "@[\"luci-app-lookout\"].write.ubus.lookout[*]")" = handoff ]'
  check "LuCI view installed" test -s /www/luci-static/resources/view/lookout/dashboard.js
  check "rpcd plugin lists handoff" eval '/usr/libexec/rpcd/lookout list | grep -q handoff'
  proc /sbin/rpcd >/dev/null || { rpcd >/dev/null 2>&1 & sleep 2; }
  C=$(ubus call lookout handoff 2>/dev/null | hcode)
  check "ubus call lookout handoff gives a code (rpcd, as root)" [ ${#C} = 32 ]
  check "that code signs in to the dashboard" [ "$(login "{\"handoff\":\"$C\"}")" = 200 ]
  del luci-app-lookout >/dev/null 2>&1
  check "removed cleanly" eval '[ ! -e /usr/libexec/rpcd/lookout ] && [ ! -e /usr/share/luci/menu.d/luci-app-lookout.json ]'
else
  echo "  (no luci-app-lookout package next to $PKG)"
fi

step "dashboard write actions as the web user (api.lua queues, the root collector runs; dev/openwrt-test/actions.lua)"
# the ad block list download would reach the internet: a stub that fails stands in for it
UF=$(command -v uclient-fetch); [ -n "$UF" ] && mv "$UF" "$UF.real" && printf '#!/bin/sh\nexit 1\n' > "$UF" && chmod 755 "$UF"
lua "$HERE/actions.lua" http://127.0.0.1:8080 "$K" > /tmp/actions.out 2>&1
[ -n "$UF" ] && mv -f "$UF.real" "$UF"
while IFS= read -r l; do case "$l" in "PASS "*) ok "${l#PASS }" ;; "FAIL "*) bad "${l#FAIL }" ;; *) echo "    $l" ;; esac; done < /tmp/actions.out
check "the actions driver ran to the end" grep -q "op=result with a path for an id" /tmp/actions.out

step "command spool: the running collector picks requests up"
cat > /tmp/spool.lua <<'EOF'
package.path = "/usr/lib/lookout/lib/?.lua;" .. package.path
local sys = require "lookout.sys"
local spool, actions = require "lookout.spool", require "lookout.actions"
local cfg = require("lookout.config").load({ base = "/usr/lib/lookout" })
local id = assert(spool.submit(cfg.run_dir, "rename", { mac = "02:00:5E:00:00:01", name = "Smoke <test>" }))
local bad = spool.submit(cfg.run_dir, "shell", { cmd = "reboot" })
local r
for _ = 1, 30 do r = spool.result(cfg.run_dir, id); if r then break end; sys.sleep(1) end
print(r and r.ok, r and r.result and r.result.name, bad, actions ~= nil)
EOF
out=$(lua /tmp/spool.lua); echo "  $out"
check "rename request ran in the collector and was recorded" [ "$out" = "true	Smoke test	nil	true" ]
check "names.json updated" grep -q '"02:00:5e:00:00:01":"Smoke test"' /srv/lookout/names.json

step "clean stop"
rm -f /srv/lookout/hist.json
/etc/init.d/lookout stop; sleep 1
check "collector saved history before exiting" test -s /srv/lookout/hist.json
check "collector and web server stopped" eval '! proc lookoutd.lua && ! proc "httpd.lua --daemon"'

step "setup --reset"
/etc/init.d/lookout start; sleep 3
old=$(cat /etc/lookout/setup-token)
lookout setup --reset | mask
sleep 3
check "new setup code" eval "[ \"\$(cat /etc/lookout/setup-token)\" != '$old' ]"
proc lookoutd.lua | sed 's/^/    /'; logread | grep -i lookout | tail -n 5 | mask | sed 's/^/    /'
check "back to setup mode" [ "$(uci get lookout.setup.state)" = new ]
check "the collector runs, for the wizard only" eval 'proc lookoutd.lua'
echo "    op=state answers $(code -b lookout_key=$K 'http://127.0.0.1:8080/api/x?op=state')"
check "the dashboard API is closed (403), the web server up" eval '[ "$(code -b lookout_key=$K "http://127.0.0.1:8080/api/x?op=state")" = 403 ] && proc "httpd.lua --daemon"'

step "uninstall"
rem 2>&1 | mask
sleep 1
check "program files removed" eval '[ ! -e /usr/lib/lookout ] && [ ! -e /etc/init.d/lookout ] && [ ! -e /usr/bin/lookout ] && [ ! -e /usr/share/lookout ]'
check "RAM directory removed" test ! -e /tmp/lookout
check "no lookout process left" eval '! proc lookoutd.lua && ! proc "httpd.lua --daemon"'
check "service gone from procd" eval '! ubus call service list "{\"name\":\"lookout\"}" 2>/dev/null | grep -q instances'
check "history (/srv/lookout) and settings (/etc/lookout) kept" eval 'test -s /srv/lookout/hist.json && test -d /etc/lookout'
echo "  left behind: $(ls -d /etc/config/lookout /etc/lookout /srv/lookout 2>/dev/null | tr '\n' ' ')"

step "fresh install with port 8080 already taken"
rm -rf /etc/lookout /srv/lookout /etc/config/lookout /etc/config/lookout-opkg
uhttpd -f -h /tmp -p 127.0.0.1:8080 >/dev/null 2>&1 & OTHER=$!; sleep 1
inst 2>&1 | mask | grep -E "port|Open"
check "server.port moved to 8081" [ "$(uci -q get lookout.server.port)" = 8081 ]
kill $OTHER
rem >/dev/null 2>&1

echo
echo "smoke: $passes passed, $fails failed ($(. /etc/openwrt_release; echo "$DISTRIB_DESCRIPTION"))"
[ $fails = 0 ]
