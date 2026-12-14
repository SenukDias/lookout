#!/bin/sh
# stage.sh <target> <dir>: lay out one build's files in <dir> as packaging/manifest says.
#   target  package            the OpenWrt package's root (openwrt/lookout/Makefile)
#           <tarball profile>  a tarball bundle (build.sh): tarball/profiles/<profile>.conf
#   stage.sh exec <profile>    print the files a tarball's install.sh makes executable
# Runs on the build machine (macOS or the SDK image), never on a router.
set -e
umask 022
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/.." && pwd)
die() { echo "stage.sh: $*" >&2; exit 1; }
T=${1:?usage: stage.sh <package|profile> <dir> | stage.sh exec <profile>}
ONLY_EXEC=0
if [ "$T" = exec ]; then ONLY_EXEC=1; T=${2:?usage: stage.sh exec <profile>}; else OUT=${2:?usage: stage.sh <package|profile> <dir>}; fi

set -a
. "$HERE/values.conf"
if [ "$T" != package ]; then
  [ -f "$HERE/tarball/profiles/$T.conf" ] || die "unknown profile $T (package $(cd "$HERE/tarball/profiles" && ls *.conf | grep -v lookout | sed 's/\.conf$//' | tr '\n' ' '))"
  . "$HERE/tarball/profiles/$T.conf"
fi
set +a

# the manifest's lines for this target: "<source> <mode> <path>", comments and other targets dropped
lines() {
  sed -e 's/#.*//' "$HERE/manifest" | while read -r src pm pp tm tp profs; do
    [ -n "$src" ] || continue
    if [ "$T" = package ]; then m=$pm; p=${pp#/}; else
      m=$tm; p=$tp
      if [ -n "$profs" ]; then case " $profs " in *" $T "*) ;; *) continue ;; esac; fi
    fi
    [ "$m" = - ] && continue
    echo "$src $m $p"
  done
}

# install.sh's chmod list: the 755 files, in manifest order, without install.sh itself
if [ "$T" != package ]; then
  EXEC=$(lines | awk '$2 == "755" && $3 != "install.sh" { printf "%s$B/%s", (n++ ? " " : ""), $3 }')
  export EXEC
fi
[ $ONLY_EXEC = 1 ] && { echo "$EXEC"; exit 0; }

hash8() { { md5sum 2>/dev/null || md5; } < "$1" | cut -c1-8; }
# every *.html: each local script and stylesheet it names gets ?v=<content hash>
stamp() {
  _s=$(mktemp "${TMPDIR:-/tmp}/lookout-stamp.XXXXXX")
  trap 'rm -f "$_s"' EXIT
  trap 'rm -f "$_s"; exit 130' INT
  trap 'rm -f "$_s"; exit 143' TERM
  for f in "$1"/*.js "$1"/*.css; do
    [ -f "$f" ] || continue
    b=${f##*/}; v=$(hash8 "$f"); r=$(printf '%s' "$b" | sed 's/[.]/[.]/g')
    printf 's|src="%s"|src="%s?v=%s"|g\ns|href="%s"|href="%s?v=%s"|g\n' "$r" "$b" "$v" "$r" "$b" "$v" >> "$_s"
  done
  if [ -f "$HERE/VERSION" ]; then
    ver=$(tr -d '\r\n ' < "$HERE/VERSION")
    [ -n "$ver" ] && printf 's|<meta name="lookout-version" content="">|<meta name="lookout-version" content="%s">|g\n' "$ver" >> "$_s"
  fi
  for h in "$1"/*.html; do
    [ -f "$h" ] || continue
    sed -f "$_s" "$h" > "$h.stage"
    mv "$h.stage" "$h"
  done
  rm -f "$_s"
  trap - EXIT INT TERM
}

mkdir -p "$OUT"
lines | while read -r src m p; do
  src=$(echo "$src" | sed "s/{profile}/$T/g")
  opt=0
  case $src in *\?) opt=1; src=${src%?} ;; esac
  f=$REPO/$src; d=$OUT/$p
  if [ ! -e "$f" ]; then
    [ $opt = 1 ] && continue
    die "$src is missing"
  fi
  mkdir -p "$(dirname "$d")"
  case $m in
    tree|www)
      mkdir -p "$d"; cp -R "$f/." "$d/"
      find "$d" -name '._*' -exec rm -f {} +
      if [ $m = www ]; then
        if command -v python3 >/dev/null 2>&1 && [ -f "$HERE/minify.py" ]; then
          python3 "$HERE/minify.py" "$d"
        fi
        stamp "$d"
        if command -v gzip >/dev/null 2>&1; then
          for gz in app.js model.js insights.js map.js channels.js; do
            [ -f "$d/$gz" ] && gzip -kf9 "$d/$gz"
          done
        fi
      fi ;;
    644|755)
      case $src in
        *.in) awk -f "$HERE/tarball/render.awk" "$f" > "$d" ;;
        *) cp "$f" "$d" ;;
      esac
      chmod $m "$d" ;;
    *) die "$src: unknown mode $m" ;;
  esac
done
