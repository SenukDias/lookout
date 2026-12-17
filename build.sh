#!/bin/sh
# Build dist/lookout.tgz, the tarball bundle (plan 11.2). The OpenWrt packages (.apk, .ipk) are
# built by dev/build-packages.sh instead.
#   ./build.sh                      same as ./build.sh airtel-aot5222zy
#   ./build.sh airtel-aot5222zy     Airtel AOT5222ZY bundle (unpacks into /tmp/app/lookout)
#   ./build.sh generic-tarball      OpenWrt-based firmware without packages: unpack anywhere
#                                   persistent, run ./install.sh (uhttpd if present, else tcpsvd)
# The bundle's files, modes and places are packaging/manifest (the OpenWrt package uses the same
# file): packaging/stage.sh lays them out, renders the lifecycle scripts for the profile (values in
# packaging/tarball/profiles/<profile>.conf) and versions the pages' scripts and stylesheets.
set -e
cd "$(dirname "$0")"
PROFILE=${1:-airtel-aot5222zy}
[ "$PROFILE" = generic ] && PROFILE=generic-tarball   # the name before phase 6
case "$PROFILE" in airtel-aot5222zy|generic-tarball) ;; *) echo "unknown profile: $PROFILE (airtel-aot5222zy, generic-tarball)" >&2; exit 1 ;; esac
mkdir -p dist
[ -s router/geo.bin ] || echo "warning: router/geo.bin is missing; the data map will stay empty (see README, Install)" >&2
STAGE=dist/stage
rm -rf "$STAGE"
sh packaging/stage.sh "$PROFILE" "$STAGE"
# files owned by root in the archive (root unpacks it on the router; GNU tar here, bsdtar on macOS)
if tar --version 2>/dev/null | grep -q GNU; then OWN="--owner=0 --group=0 --numeric-owner"; else OWN="--uid 0 --gid 0"; fi
# shellcheck disable=SC2086
COPYFILE_DISABLE=1 tar czf dist/lookout.tgz $OWN -C "$STAGE" .
rm -rf "$STAGE"
ls -l dist/lookout.tgz | awk -v p="$PROFILE" '{print "dist/lookout.tgz", $5, "bytes (" p ")"}'
