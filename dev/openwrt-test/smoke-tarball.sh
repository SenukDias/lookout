#!/bin/sh
# smoke-tarball.sh <lookout.tgz> [airtel-path]: install a `./build.sh generic-tarball` bundle in an
# OpenWrt test container the way plan 11.2 describes (unpack, ./install.sh), check it serves, then
# uninstall. dev/smoke-packages.sh runs it with --tarball, once per mode. Setup codes and keys are masked.
# airtel-path: every lookout script (install, start, stop, the collector and web server they
# start, the CLI, uninstall) runs with PATH set to a directory holding only the programs the
# Airtel AOT5222ZY's busybox-minimal firmware has (tests/lib/minpath.lua): no uhttpd, so start.sh
# takes the tcpsvd + httpd.lua path (tcpsvd-shim.lua stands in for busybox tcpsvd), and no
# sort/dirname/du/readlink/mktemp/md5sum/cmp/... The harness's own checks keep the full PATH.
TGZ=$1
MODE=${2:-}
HERE=$(cd "${0%/*}" && pwd)
fails=0; passes=0
ok() { echo "  ok    $*"; passes=$((passes + 1)); }
bad() { echo "  FAIL  $*"; fails=$((fails + 1)); }
check() { d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
mask() { sed -e 's/[0-9a-f]\{32\}/<setup-code>/g' -e 's/[0-9a-f]\{24\}/<key>/g' -e 's/[0-9A-Z]\{26\}/<setup-code>/g' \
             -e 's/[0-9a-z]\{5\}-[0-9a-z]\{5\}-[0-9a-z]\{5\}-[0-9a-z]\{5\}-[0-9a-z]\{6\}/<setup-code>/g'; }
proc() { ps ww | grep -v grep | grep "$1"; }   # ww: busybox ps w cuts lines at 132 columns
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
B=/opt/lookout
if [ "$MODE" = airtel-path ]; then
  MP=/tmp/airtel-bin
  printf '#!/bin/sh\nexec lua %s/tcpsvd-shim.lua "$@"\n' "$HERE" > /tmp/tcpsvd-shim; chmod 755 /tmp/tcpsvd-shim
  lua "$HERE/../../tests/lib/minpath.lua" $MP tcpsvd=/tmp/tcpsvd-shim
  run() { PATH=$MP "$@"; }
  echo "== mode airtel-path: PATH=$MP ($(ls $MP | wc -l) programs, no uhttpd)"
else
  run() { "$@"; }
fi

echo "== unpack into $B, listen on 127.0.0.1:8088, ./install.sh"
mkdir -p $B && tar xzf "$TGZ" -C $B
sed -i -e "s/list listen 'lan'/list listen '127.0.0.1'/" -e "s/option port '8080'/option port '8088'/" $B/lookout.conf
printf '#!/bin/sh\n# local commands\nexit 0\n' > /etc/rc.local
# The container has no LAN interface; without one the collector stops at a pre-existing nil
# device in probes/hosts_neigh.lua (ip -6 neigh show dev <nil>). Name lo as the LAN segment.
printf "\nconfig interface 'smoke_lan'\n\toption role 'lan'\n\toption name 'lo'\n\toption kind 'device'\n" >> $B/lookout.conf
run $B/install.sh 2>&1 | mask
sleep 1
check "rc.local boot hook above exit 0" eval "grep -q '^# BEGIN_LOOKOUT' /etc/rc.local && grep -q '$B/start.sh' /etc/rc.local && [ \"\$(tail -n 1 /etc/rc.local)\" = 'exit 0' ] && sh -n /etc/rc.local"
check "setup code in the data dir, mode 600, 26 Crockford base32 characters" eval "ls -l $B/data/setup-token | grep -q '^-rw-------' && grep -qx '[0-9A-HJKMNP-TV-Z]\{26\}' $B/data/setup-token"
check "web server serving the UI on 127.0.0.1:8088" [ "$(code http://127.0.0.1:8088/)" = 200 ]
check "api.lua answers through www/api/x (403: setup is not complete)" [ "$(code 'http://127.0.0.1:8088/api/x?op=state')" = 403 ]
sleep 4
check "collector runs in setup mode: inventory for the wizard, nothing recorded" eval "proc lookoutd.lua && test -s /tmp/lookout/setup/inventory.json && test ! -e /tmp/lookout/state.json && test ! -e $B/data/hist.json"
check "api/setup/status answers (state new)" eval "curl -s http://127.0.0.1:8088/api/setup/status | grep -q '\"state\":\"new\"'"
check "./lookout wrapper works" eval "run $B/lookout version | grep -q '^lookout [0-9]'"
if [ "$MODE" = airtel-path ]; then
  check "the web server is tcpsvd + httpd.lua" eval 'proc tcpsvd-shim && ! proc "uhttpd -f -S"'
fi

echo "== setup wizard API, claim to apply (wizard.lua)"
PW=smoke-pass-0123
lua "$HERE/wizard.lua" http://127.0.0.1:8088 "$(run $B/lookout setup --show-token)" "$PW" 2>&1 | mask | tee /tmp/wizard.out
check "the wizard's calls answered as setup.js expects, apply ok" grep -q '^  ok    setup wizard API' /tmp/wizard.out
check "setup complete in lookout.conf, setup code deleted" eval "grep -q \"option state 'complete'\" $B/lookout.conf && test ! -e $B/data/setup-token"
K=$PW
check "the password is the dashboard key ($B/data/key, mode 600)" eval "[ \"\$(cat $B/data/key)\" = '$PW' ] && ls -l $B/data/key | grep -q '^-rw-------'"
sleep 3
check "collector running" eval 'proc lookoutd.lua'
# the collector writes state.json only while someone polls (api.lua touches run_dir/viewer): poll
state() { curl -s -b lookout_key=$K 'http://127.0.0.1:8088/api/x?op=state'; }
for _ in 1 2 3 4 5 6 7 8 9 10; do state | grep -q '^{"you"' && break; sleep 1; done
# schema 2: "you":{"ip":...}; schema 1: "you":"..."
check "state served (200)" eval "state | grep -Eq '^\\{\"you\":(\\{\"ip\":)?\"127\\.0\\.0\\.1\"'"
# Exercise live reload through both web servers, including the cached API handler.
perf_switch() {
  curl -fsS -b lookout_key=$K -H 'Content-Type: application/json' -d "{\"performance\":$1}" \
    'http://127.0.0.1:8088/api/x?op=features' | grep -q '"ok":true' || return 1
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    state | grep -q "\"performance\":$1" && return 0
    sleep 1
  done
  return 1
}
perf_read() { curl -fsS -b lookout_key=$K 'http://127.0.0.1:8088/api/x?op=perf'; }
pid_before=$(cat /tmp/lookout/collector.pid)
check "turn off performance monitoring" perf_switch false
perf_off() { perf_read | grep -q '"disabled":true' && test ! -e /tmp/lookout/perf.json; }
check "performance unavailable while off" perf_off
check "turn performance monitoring back on" perf_switch true
perf_ready() { perf_read | grep -q '"hist"'; }
check "a fresh reading after enabling" perf_ready
check "same collector throughout" test "$pid_before" = "$(cat /tmp/lookout/collector.pid)"
run $B/lookout status | mask
if [ "$MODE" = airtel-path ]; then
  check "no missing-program errors in the run dir logs" eval "! grep -h 'not found' /tmp/lookout/*.log"
  grep -h 'not found' /tmp/lookout/*.log 2>/dev/null | head -n 5 | sed 's/^/    /'
fi

echo "== uninstall"
run $B/uninstall.sh
check "everything removed (dir, run dir, boot hook)" eval "[ ! -e $B ] && [ ! -e /tmp/lookout ] && ! grep -q LOOKOUT /etc/rc.local && grep -q '# local commands' /etc/rc.local"
check "no lookout process left" eval '! proc lookoutd.lua && ! proc "uhttpd -f -S" && ! proc tcpsvd-shim'

echo
echo "smoke (tarball${MODE:+, $MODE}): $passes passed, $fails failed ($(. /etc/openwrt_release; echo "$DISTRIB_DESCRIPTION"))"
[ $fails = 0 ]
