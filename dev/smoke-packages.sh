#!/bin/sh
# Install the packages from dev/build-packages.sh in the OpenWrt test images and exercise them
# (dev/openwrt-test/smoke-package.sh: procd, uci-defaults, the web server (httpd.lua) as the web user, api.lua, the
# CLI, geo update, clean stop, setup --reset, uninstall, port selection), then Settings → Remote
# access through the package with fake tailscale/cloudflared (dev/openwrt-test/smoke-remote.sh).
#   dev/smoke-packages.sh             both (.apk in lookout-test:25.12.6, .ipk in :24.10.4)
#   dev/smoke-packages.sh 24.10       one
#   dev/smoke-packages.sh --tarball   also the generic tarball (./build.sh generic-tarball;
#                                     dev/openwrt-test/smoke-tarball.sh) in each image, twice:
#                                     with the image's PATH, and with an Airtel-like busybox-minimal
#                                     PATH (smoke-tarball.log, smoke-tarball-airtel.log)
# Transcripts: dist/packages/<version>/smoke.log (setup codes and keys masked), smoke-remote.log.
set -u
cd "$(dirname "$0")/.."
TARBALL=0
[ "${1:-}" = --tarball ] && { TARBALL=1; shift; }
VERS=${*:-"25.12 24.10"}
if [ $TARBALL = 1 ]; then ./build.sh generic-tarball >/dev/null 2>&1 && mkdir -p dist/packages && cp dist/lookout.tgz dist/packages/lookout-generic.tgz; fi
rc=0
for v in $VERS; do
  case "$v" in
    25.12) img=lookout-test:25.12.6; plat="" ;;
    24.10) img=lookout-test:24.10.4; plat="--platform linux/aarch64_generic" ;;
    *) echo "unknown OpenWrt version $v" >&2; exit 2 ;;
  esac
  pkg=$(ls dist/packages/$v/lookout[-_][0-9]*.apk dist/packages/$v/lookout[-_][0-9]*.ipk 2>/dev/null | head -n 1)
  [ -n "$pkg" ] || { echo "no package in dist/packages/$v (run dev/build-packages.sh $v)"; rc=1; continue; }
  docker image inspect "$img" >/dev/null 2>&1 || LOOKOUT_IMAGES=$img dev/test.sh nothing-matches >/dev/null 2>&1
  echo "== $img: $(basename "$pkg")"
  # shellcheck disable=SC2086
  docker run --rm --init $plat -v "$PWD":/src:ro "$img" sh /src/dev/openwrt-test/smoke-package.sh "/src/$pkg" > "dist/packages/$v/smoke.log" 2>&1 || rc=1
  grep -E "FAIL|^smoke:" "dist/packages/$v/smoke.log" | sed 's/^/  /'
  # Settings → Remote access through the package, with the fakes (dev/openwrt-test/smoke-remote.sh)
  # shellcheck disable=SC2086
  docker run --rm --init $plat -v "$PWD":/src:ro "$img" sh /src/dev/openwrt-test/smoke-remote.sh "/src/$pkg" > "dist/packages/$v/smoke-remote.log" 2>&1 || rc=1
  grep -E "FAIL|^remote smoke:" "dist/packages/$v/smoke-remote.log" | sed 's/^/  /'
  if [ $TARBALL = 1 ]; then
    # shellcheck disable=SC2086
    docker run --rm --init $plat -v "$PWD":/src:ro "$img" sh /src/dev/openwrt-test/smoke-tarball.sh /src/dist/packages/lookout-generic.tgz > "dist/packages/$v/smoke-tarball.log" 2>&1 || rc=1
    grep -E "FAIL|^smoke" "dist/packages/$v/smoke-tarball.log" | sed 's/^/  /'
    # shellcheck disable=SC2086
    docker run --rm --init $plat -v "$PWD":/src:ro "$img" sh /src/dev/openwrt-test/smoke-tarball.sh /src/dist/packages/lookout-generic.tgz airtel-path > "dist/packages/$v/smoke-tarball-airtel.log" 2>&1 || rc=1
    grep -E "FAIL|^smoke" "dist/packages/$v/smoke-tarball-airtel.log" | sed 's/^/  /'
  fi
done
exit $rc
