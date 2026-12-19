#!/bin/sh
# Build the OpenWrt packages with the official SDK images (plan sections 11.1 and 13):
#   dev/build-packages.sh              .apk with the 25.12 SDK and .ipk with the 24.10 SDK
#   dev/build-packages.sh 25.12        one of them
# Output: dist/packages/<version>/{lookout,luci-app-lookout}*.apk or .ipk. Both
# are architecture "all", so the armsr-armv8 SDK's output installs on every target.
#
# The SDK images (openwrt/sdk:armsr-armv8-25.12.6, -24.10.4) are amd64 only; on an arm64 Mac they
# run under emulation (OrbStack/Docker Desktop do this by themselves), about a minute each.
# The repository is mounted read-only and used as a feed (src-link), so this script only reads it.
# Only the lookout feed is set up: the dependencies (lua, luci-lib-*, libubus-lua, iw) come from the
# router's own package feeds at install time, and the SDK merely warns that it does not have
# their recipes (luci-app-lookout is a plain package, not luci.mk, so it needs no LuCI feed).
# CI can do the same with openwrt/gh-action-sdk (FEEDNAME=lookout,
# PACKAGES="lookout luci-app-lookout").
set -eu
cd "$(dirname "$0")/.."
VERS=${*:-"25.12 24.10"}
sdk() { case "$1" in 25.12) echo "openwrt/sdk:armsr-armv8-25.12.6" ;; 24.10) echo "openwrt/sdk:armsr-armv8-24.10.4" ;; *) return 1 ;; esac; }
rc=0
for v in $VERS; do
  img=$(sdk "$v") || { echo "unknown OpenWrt version $v (25.12, 24.10)" >&2; exit 2; }
  docker image inspect "$img" >/dev/null 2>&1 || docker pull -q --platform linux/amd64 "$img" >/dev/null
  out=dist/packages/$v
  rm -rf "$out"; mkdir -p "$out"; chmod 777 "$out"
  echo "== $img"
  if docker run --rm -i --platform linux/amd64 -v "$PWD":/src:ro -v "$PWD/$out":/out "$img" sh -s >"$out/build.log" 2>&1 <<'EOF'
set -e
cd /builder
[ -x ./scripts/feeds ] || ./setup.sh
echo "src-link lookout /src/packaging/openwrt" > feeds.conf
./scripts/feeds update lookout
./scripts/feeds install lookout luci-app-lookout
printf 'CONFIG_PACKAGE_lookout=m\nCONFIG_PACKAGE_luci-app-lookout=m\n' >> .config
make defconfig
for p in lookout luci-app-lookout; do make package/$p/compile V=s; done
find bin -type f \( -name 'lookout*.apk' -o -name 'lookout*.ipk' -o -name 'luci-app-lookout*.apk' -o -name 'luci-app-lookout*.ipk' \) -exec cp {} /out/ \;
ls -l /out
EOF
  then
    for f in "$out"/lookout* "$out"/luci-app-lookout*; do [ -f "$f" ] && ls -l "$f" | awk '{print "  " $NF, $5, "bytes"}'; done
    ls "$out"/lookout* >/dev/null 2>&1 || { echo "  no package produced; see $out/build.log"; rc=1; }
  else
    echo "  SDK build failed; last lines of $out/build.log:"; tail -n 25 "$out/build.log" | sed 's/^/    /'; rc=1
  fi
done
exit $rc
