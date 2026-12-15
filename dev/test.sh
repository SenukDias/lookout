#!/bin/sh
# Run the whole lookout test suite inside both OpenWrt test images (25.12 apk, 24.10 opkg).
#   dev/test.sh                 all tests, both images
#   dev/test.sh golden config   only test files matching these words
#   LOOKOUT_IMAGES="lookout-test:25.12.6" dev/test.sh    one image
# Builds the images on first use (dev/openwrt-test/). Needs Docker (OrbStack is fine).
# The router's Lua is 5.1; the Mac's lua is not, so tests never run on the host.
set -u
cd "$(dirname "$0")/.."
NARGS=$#
IMAGES=${LOOKOUT_IMAGES:-"lookout-test:25.12.6 lookout-test:24.10.4"}
plat() { case "$1" in *24.10*) echo "--platform linux/aarch64_generic" ;; *) echo "" ;; esac; }
image_ready() {
  docker image inspect "$1" >/dev/null 2>&1 || return 1
  # Earlier 24.10 images silently skipped the live AP tests. Refresh only our
  # default tag, leaving custom LOOKOUT_IMAGES alone.
  [ "$1" = lookout-test:24.10.4 ] || return 0
  docker run --rm --platform linux/aarch64_generic "$1" sh -c \
    'ucode -e "require(\"uloop\")" && opkg list-installed' 2>/dev/null |
    awk '$1 == "uhttpd" { server = $3 }
         $1 == "uhttpd-mod-ubus" { plugin = $3 }
         END { exit !(server && server == plugin) }'
}
build() {
  case "$1" in
    *25.12*) docker build -q -t "$1" -f dev/openwrt-test/Dockerfile.25.12 dev/openwrt-test >/dev/null ;;
    *24.10*) docker pull -q --platform linux/aarch64_generic openwrt/rootfs:armsr-armv8-24.10.4 >/dev/null &&
             docker build -q --platform linux/aarch64_generic -t "$1" -f dev/openwrt-test/Dockerfile.24.10 dev/openwrt-test >/dev/null ;;
  esac
}
GENERIC="generic-synthetic generic/jio-pppoe generic/jio-ap generic/jio-adguard generic/container-25.12.6 generic/container-24.10.4"
also=$(mktemp -d)
# a local libSQL stand-in (SQLite behind the Hrana HTTP API) for the cloud-layout migration tests
# (tests/unit/turso_test.lua); the containers reach it as host.docker.internal. Never a real database.
# On Linux host.docker.internal is the bridge gateway, not the host's loopback: listen there too.
BIND=127.0.0.1; WBIND=127.0.0.1
if [ "$(uname -s)" = Linux ]; then
  BIND=$(docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null || true); BIND=${BIND:-127.0.0.1}; WBIND=$BIND
fi
python3 dev/libsql-standin.py --bind "$BIND" --db "$also/standin.db" --portfile "$also/standin.port" --token test-token &
standin=$!
# a webhook receiver that checks lookout's HMAC signatures (tests/unit/sinks_test.lua); local only
python3 dev/webhook-receiver.py --secret test-secret --portfile "$also/hook.port" &
hook=$!
trap 'kill $standin $hook 2>/dev/null; wait $standin $hook 2>/dev/null; rm -rf "$also"' EXIT
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$also/standin.port" ] && [ -f "$also/hook.port" ] && break; sleep 0.2; done
LIBSQL=""; HOOK=""
[ -f "$also/standin.port" ] && LIBSQL="http://host.docker.internal:$(cat "$also/standin.port")"
[ -f "$also/hook.port" ] && HOOK="http://host.docker.internal:$(cat "$also/hook.port")"
rc=0
first=1
for img in $IMAGES; do
  if ! image_ready "$img"; then
    echo "building $img ..."
    if ! build "$img" || ! image_ready "$img"; then echo "could not prepare $img"; rc=1; continue; fi
  fi
  echo "== $img"
  # --init: a real init reaps exited background processes (the rename test starts some)
  # shellcheck disable=SC2046
  out=$(docker run --rm --init $(plat "$img") --add-host host.docker.internal:host-gateway -e LOOKOUT_LIBSQL_URL="$LIBSQL" -e LOOKOUT_WEBHOOK_URL="$HOOK" \
         -v "$PWD":/src -w /src "$img" lua tests/run.lua "$@" 2>&1); r=$?
  printf '%s\n' "$out" | tail -n 60
  [ $r -eq 0 ] || rc=1
  # lookoutd --oneshot on the generic fixtures, for the schema check below (one image is enough)
  if [ $first -eq 1 ] && [ $# -eq 0 ]; then
    first=0
    for fx in $GENERIC; do
      # shellcheck disable=SC2046
      docker run --rm $(plat "$img") -v "$PWD":/src -w /src "$img" sh dev/oneshot.sh "tests/fixtures/$fx" \
        > "$also/$(echo "$fx" | tr / _).json" || { echo "oneshot failed: $fx"; rc=1; }
    done
  fi
done
# repository-wide guards (old name, Airtel-only strings) and the state schema check (Airtel goldens,
# dev/fixture.json, dev/mock.py, and the generic fixtures' one-shot output from above)
[ -f dev/check-names.sh ] && { sh dev/check-names.sh || rc=1; }
set -- "$also"/*.json
if [ -f "$1" ]; then python3 dev/check-schema.py --also "$@" || rc=1; else python3 dev/check-schema.py || rc=1; fi
# the API contract against the dev mock (tests/unit/contract_test.lua replays it against api.lua above)
python3 dev/contract_test.py || rc=1
# the history Worker's layout 1 / layout 2 queries against the same stand-in (Node 22+ runs .ts)
if [ -n "$LIBSQL" ] && command -v node >/dev/null && [ "$NARGS" -eq 0 ]; then
  node dev/test-worker.mjs "http://$WBIND:$(cat "$also/standin.port")" || rc=1
fi
# the browser modules (www/call.js, kit.js redaction, model.js on the goldens) in Node; no npm packages
if command -v node >/dev/null && [ "$NARGS" -eq 0 ]; then
  node dev/test-ui.mjs || rc=1
fi
exit $rc
