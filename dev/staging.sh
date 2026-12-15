#!/bin/sh
# Collect the two SDK builds and both bundles in the staging workflow's checkout.
# The fourth version component distinguishes test packages from stable upgrades.
set -eu
cd "$(dirname "$0")/.."
V=$(cat packaging/VERSION)
echo "$V" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || { echo "expected a staging version" >&2; exit 1; }
out=dist/staging
rm -rf "$out"
mkdir -p "$out"
for p in lookout luci-app-lookout; do
  cp "dist/packages/25.12/$p-$V-r1.apk" "dist/packages/24.10/${p}_$V-r1_all.ipk" "$out/"
done
for profile in generic airtel-aot5222zy; do
  sh build.sh "$profile"
  cp dist/lookout.tgz "$out/lookout-$V-$profile.tgz"
done
sed "s/^STAGING=$/STAGING=$V/" install.sh > "$out/install.sh"
grep -Fxq "STAGING=$V" "$out/install.sh"
sh -n "$out/install.sh"
cp packaging/VERSION "$out/"
# Match the publish job's file order regardless of the runner's locale.
(cd "$out" && export LC_ALL=C && sha256sum -- VERSION install.sh *.apk *.ipk *.tgz > SHA256SUMS)
