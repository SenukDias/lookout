#!/bin/sh
# Exercise the actual download path, package upgrade and explicit return to stable.
set -eu
cd /src/dist/staging
v=$(cat VERSION)
stable=$(cat ../stable/VERSION)
sha256sum -c SHA256SUMS
uhttpd -f -p 127.0.0.1:8202 -h "$PWD" >/dev/null 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
export LOOKOUT_RAW=http://127.0.0.1:8202 LOOKOUT_SITE=http://127.0.0.1:1
for attempt in 1 2 3 4 5; do
  wget -qO /tmp/test-install.sh "$LOOKOUT_RAW/install.sh" && break
  sleep 1
done
cmp /tmp/test-install.sh install.sh
# Keep setup links and credentials out of CI logs.
diagnose() {
  grep -Ei 'error|fail|refus|downgrad|nothing was changed|^lookout [0-9]|checked against' "$1" || true
  exit 1
}
install_stable() {
  LOOKOUT_FROM=/src/dist/stable sh ../stable/install.sh --version "$stable" > /tmp/stable.log || diagnose /tmp/stable.log
  grep -Fxq "$stable-r1" /usr/lib/lookout/VERSION || { echo "Stable version mismatch"; exit 1; }
}
install_stable
wget -qO- "$LOOKOUT_RAW/install.sh" | sh > /tmp/staging.log || diagnose /tmp/staging.log
grep -Fxq "$v-r1" /usr/lib/lookout/VERSION || { echo "Test version mismatch"; exit 1; }
grep -q "checked against SHA256SUMS" /tmp/staging.log
lookout version | grep -Fx "lookout $v-r1"
if sh install.sh --version "$stable" > /tmp/version.log 2>&1; then exit 1; fi
grep -Fxq "lookout: this test installer only installs $v" /tmp/version.log || diagnose /tmp/version.log
echo "9999.0.0-r1" > /usr/lib/lookout/VERSION
if sh install.sh > /tmp/downgrade.log 2>&1; then exit 1; fi
grep -q "Refusing to downgrade" /tmp/downgrade.log
echo "$v-r1" > /usr/lib/lookout/VERSION
install_stable
echo "Installed stable $stable, staging $v and stable $stable again"
