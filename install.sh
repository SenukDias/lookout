#!/bin/sh
# lookout: install or upgrade with one command, run on the router as root:
#
#   wget -qO- https://lookout.rohitm.dev/install.sh | sh
#
# (that address holds the copy published with the latest release; this file on main is the next
# one.) It picks the right build for this router, checks it against SHA256SUMS and installs it:
#   apk (OpenWrt 25.12)             lookout .apk, plus luci-app-lookout when LuCI is installed
#   opkg on OpenWrt 24.10 or newer  lookout .ipk, plus luci-app-lookout when LuCI is installed
#   Airtel AOT5222ZY                the Airtel bundle in /tmp/app/lookout
#   anything else with Lua          the standalone bundle in /opt/lookout (LOOKOUT_DIR to change)
# Running it again upgrades. Options go after "sh -s --":
#   --version X.Y.Z   install that release instead of the latest
#   --no-luci         skip luci-app-lookout
#   --uninstall       remove lookout (packages keep history and settings and say where)
#   --download-to DIR (with --version) download and check that release's files into DIR, change
#                     nothing else (the dashboard's "Update now" keeps both releases this way)
#
# When the router cannot download over HTTPS, run it on a computer instead and name the router:
#   curl -fsSL https://lookout.rohitm.dev/install.sh | sh -s -- --to root@192.168.1.1
# The computer downloads and checks the files, copies them over SSH, and this script runs on the
# router with all its checks. LOOKOUT_SSH_OPTS replaces the default ssh options (which allow the
# old ssh-rsa keys that the Airtel router's dropbear offers).
# LOOKOUT_FROM=/some/dir takes the release files from that folder instead of downloading them
# (what --download-to saved);
# LOOKOUT_KIND=generic installs the standalone bundle even where packages would work.
#
# Downloads: from https://lookout.rohitm.dev (the project's own file store; the release workflow
# puts every release there: /latest/VERSION, /vX.Y.Z/<file>), else the latest release's files from
# the repository's "dist" branch on raw.githubusercontent.com, which has this script as well
# (.../TheRohit/lookout/dist/install.sh), for when the first address cannot be reached.
# Never github.com/.../releases/download/...: that redirect has a header line over 4 KB, and
# uclient-fetch (OpenWrt's wget) hangs on it. Never GitHub's API: it allows 60 requests an hour per
# address, which homes behind one shared address (CGNAT) use up.
# LOOKOUT_SITE and LOOKOUT_RAW name other copies of those two (a mirror, a test).
#
# Safe by design: nothing on the router changes until every file is downloaded and checked and
# every check below passes. The packages change nothing outside lookout (no network, firewall or
# DNS settings); on the Airtel router the bundle turns on DNS logging as docs/airtel.md describes.
# It keeps 1 MB of flash free, asks the package manager for a dry run first and stops if that
# would remove or replace any other package, keeps a standalone install's settings
# (lookout.conf) across upgrades, and puts it back the way it was when an upgrade fails. One
# install at a time: a second one (an SSH install while the dashboard's "Update now" runs) stops.

# Everything is inside main(), called on the last line: a download cut off halfway runs nothing.
main() {
set -eu

# Only the installer built by dev/staging.sh has a test version here.
STAGING=
V=
REPO=https://github.com/TheRohit/lookout
SITE=${LOOKOUT_SITE:-https://lookout.rohitm.dev}                              # every release
RAW=${LOOKOUT_RAW:-https://raw.githubusercontent.com/TheRohit/lookout/dist}   # the latest one
RESERVE=1024   # KB of flash that must stay free after installing
LUCI=1
UNINSTALL=0
TO=
LIST=0
DLTO=
LOCK=/var/run/lookout-install.lock; [ -d /var/run ] || LOCK=/tmp/lookout-install.lock
LOCKED=0
while [ $# -gt 0 ]; do
  case "$1" in
    --to) TO=${2:?--to needs user@router}; shift ;;
    --to=*) TO=${1#*=} ;;
    --list-files) LIST=1 ;;   # (used by --to) print the files this router needs, then stop
    --version) V=${2:?--version needs X.Y.Z}; shift ;;
    --version=*) V=${1#*=} ;;
    --no-luci) LUCI=0 ;;
    --uninstall) UNINSTALL=1 ;;
    --download-to) DLTO=${2:?--download-to needs a folder}; shift ;;
    --download-to=*) DLTO=${1#*=} ;;
    -h|--help) usage; return 0 ;;
    *) die "unknown option $1 (try --help)" ;;
  esac
  shift
done
if [ -n "$STAGING" ]; then
  [ -z "$V" ] || [ "$V" = "$STAGING" ] || die "this test installer only installs $STAGING"
  V=$STAGING
  RAW=${LOOKOUT_RAW:-https://raw.githubusercontent.com/TheRohit/lookout/staging-dist}
elif [ -n "$V" ]; then
  printf '%s' "$V" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || die "--version wants X.Y.Z, not $V"
fi
PINNED=$V
if [ -n "$DLTO" ]; then
  [ -n "$V" ] || die "--download-to needs --version"
  case "$DLTO" in /*) ;; *) die "--download-to wants an absolute path" ;; esac
fi
if [ -n "$TO" ]; then push; return 0; fi
# root: id -u, or /proc where there is no id (the Airtel firmware's busybox may lack it)
uid=$(id -u 2>/dev/null || awk '/^Uid:/ {print $2; exit}' /proc/$$/status 2>/dev/null || true)
[ "$uid" = 0 ] || die "run this as root on the router"

# ---- what kind of router is this ----
board=$(cat /tmp/sysinfo/board_name 2>/dev/null || true)
rel=$( (. /etc/openwrt_release && printf '%s' "${DISTRIB_RELEASE:-}") 2>/dev/null || true)
major=$(printf '%s' "$rel" | sed -n 's/^\([0-9][0-9]*\)\..*/\1/p')
if [ "${LOOKOUT_KIND:-}" = generic ]; then   # the standalone bundle even where packages work
  kind=generic; dir=${LOOKOUT_DIR:-/opt/lookout}
elif printf '%s' "$board" | grep -qi aot5222zy || [ -e /tmp/app/rebootHistory ]; then
  kind=airtel; dir=/tmp/app/lookout
elif have apk && [ -e /etc/openwrt_release ]; then
  kind=apk
elif have opkg && [ "${major:-0}" -ge 24 ]; then
  kind=ipk
else
  kind=generic; dir=${LOOKOUT_DIR:-/opt/lookout}
fi

# ---- uninstall ----
if [ $UNINSTALL = 1 ]; then
  lock; trap 'unlock' EXIT; trap 'unlock; exit 130' INT TERM
  case $kind in
    apk) apk info -e lookout >/dev/null 2>&1 || die "lookout is not installed as a package (a standalone install: LOOKOUT_KIND=generic)"
         if apk info -e luci-app-lookout >/dev/null 2>&1; then apk del luci-app-lookout lookout; else apk del lookout; fi ;;
    ipk) opkg status lookout 2>/dev/null | grep -q '^Status:.* installed' || die "lookout is not installed as a package (a standalone install: LOOKOUT_KIND=generic)"
         opkg remove luci-app-lookout >/dev/null 2>&1 || true; opkg remove lookout ;;
    *) [ -x "$dir/uninstall.sh" ] || die "no lookout install in $dir"; "$dir/uninstall.sh" ;;
  esac
  say "lookout removed."
  return 0
fi

# ---- checks that need nothing downloaded ----
sha_of /dev/null >/dev/null 2>&1 || die "this router has neither sha256sum nor openssl, so downloads cannot be checked; nothing was changed.
  Install from a computer instead (see --to in: $REPO#install)"
case $kind in
  airtel|generic)
    if ! have lua; then
      have opkg && die "this router has no Lua. Install it, then run this again:
  opkg update && opkg install lua luci-lib-jsonc luci-lib-nixio"
      die "this router has no Lua. The standalone install needs Lua 5.1, luci-lib-jsonc and luci-lib-nixio: $REPO#standalone-install"
    fi
    for m in luci.jsonc nixio; do
      lua -e "require('$m')" >/dev/null 2>&1 || die "Lua module $m is missing. The standalone install needs luci-lib-jsonc and luci-lib-nixio${major:+ (opkg install luci-lib-jsonc luci-lib-nixio)}: $REPO#standalone-install"
    done
    have uhttpd || busybox tcpsvd 2>&1 | grep -qi usage || have tcpsvd \
      || die "no web server: the standalone install needs uhttpd or busybox tcpsvd"
    case "$dir" in
      /*) ;; *) die "LOOKOUT_DIR must be an absolute path" ;;
    esac
    case "$dir" in
      /|/bin|/bin/*|/sbin|/sbin/*|/lib|/lib/*|/usr|/usr/bin*|/usr/sbin*|/usr/lib*|/usr/share*|/etc|/etc/*|/www|/www/*|/rom|/rom/*|/overlay|/proc*|/sys*|/dev*|/var|/var/*|/tmp|/root)
        die "$dir is a system folder; pick another with LOOKOUT_DIR" ;;
    esac
    if [ $kind = generic ]; then case "$dir" in /tmp/*) die "$dir is in RAM and empties at reboot; pick a folder on flash or USB with LOOKOUT_DIR" ;; esac; fi
    if [ $kind = airtel ] && [ -d /tmp/app/netdash ]; then   # rename-shim
      die "found the old install in /tmp/app/netdash: rename it first with rename-from-netdash.sh (docs/airtel.md); nothing was changed"   # rename-shim
    fi
    # never unpack over a folder that holds something else
    if [ -d "$dir" ] && [ -n "$(ls -A "$dir" 2>/dev/null)" ] && [ ! -f "$dir/cli.lua" ]; then
      die "$dir exists and is not a lookout install; nothing was changed (set LOOKOUT_DIR to another folder)"
    fi ;;
esac
case $kind in apk|ipk) tmpneed=4096 ;; *) tmpneed=8192 ;; esac
tmpfree=$(kfree /tmp)
[ -z "$tmpfree" ] || [ "$tmpfree" -ge "$tmpneed" ] || die "/tmp has ${tmpfree} KB free; downloading needs about $((tmpneed / 1024)) MB; nothing was changed"
if [ $LIST = 1 ]; then
  [ -n "$V" ] || die "--list-files needs --version"
  set_files; echo $files
  return 0
fi

# ---- which release ----
tmp=$(newtmp /tmp/lookout-get)
# while this file is there, the package's first-install script does not print the setup link
# (apk hands its scripts no environment, so it is a file; in /var/run, which only root writes)
QUIET=/var/run/lookout-installer
trap 'rm -rf "$tmp"; unlock' EXIT
trap 'rm -rf "$tmp"; unlock; exit 130' INT TERM
which_release

# ---- the files this router needs ----
set_files
say "lookout $V for ${board:-this router}${rel:+, OpenWrt $rel}"

# ---- download and check ----
fetch SHA256SUMS
size=0
for f in $files; do
  fetch "$f"
  want=$(awk -v f="$f" '$2 == f || $2 == "*" f {print $1}' "$tmp/SHA256SUMS")
  if [ -z "$want" ] && [ -n "$STAGING" ]; then die "test build $V may have been replaced. Download the test installer again."; fi
  [ -n "$want" ] || die "$f is not listed in SHA256SUMS; nothing was changed"
  got=$(sha_of "$tmp/$f")
  [ "$got" = "$want" ] || die "$f does not match SHA256SUMS (damaged or changed download); nothing was changed"
  size=$(( size + $(wc -c < "$tmp/$f") / 1024 + 1 ))
done
say "  downloaded $(echo $files | sed 's/ /, /g'), checked against SHA256SUMS"
if [ -n "$DLTO" ]; then
  # only a folder of its own: new, or one this option made before (it holds SHA256SUMS)
  if [ -e "$DLTO" ] && [ -n "$(ls -A "$DLTO" 2>/dev/null)" ] && [ ! -f "$DLTO/SHA256SUMS" ]; then die "$DLTO is not empty; nothing was saved"; fi
  rm -rf "$DLTO" && mkdir -m 700 "$DLTO" || die "could not make $DLTO"
  for f in SHA256SUMS $files; do cp "$tmp/$f" "$DLTO/$f" || die "could not save $f in $DLTO"; done
  say "  saved in $DLTO"
  return 0
fi

# ---- flash space: what it unpacks to, plus a reserve that stays free ----
case $kind in
  apk|ipk) where=/overlay; [ -d /overlay ] || where=/; need=$(( size * 3 + RESERVE )) ;;
  *) where=$dir; while [ ! -d "$where" ]; do where=${where%/*}; [ -n "$where" ] || where=/; done
     need=$(( $(gzip -dc "$tmp/$files" | wc -c) / 1024 + RESERVE )) ;;
esac
free=$(kfree "$where")
[ -z "$free" ] || [ "$free" -ge "$need" ] || die "not enough flash: $where has ${free} KB free and lookout needs about ${need} KB (with ${RESERVE} KB kept free); nothing was changed"

# ---- install ----
lock
# The staging URL may still point at an older build after a stable release.
if [ -n "$STAGING" ]; then
  current=${dir:-/usr/lib/lookout}/VERSION
  if [ -f "$current" ] && awk -v v="$V" '
    NR == 1 {
      sub(/-r[0-9]+$/, "")
      split($0, old, /[.]/); split(v, new, /[.]/)
      for (i = 1; i <= 4; i++) {
        if (old[i]+0 > new[i]+0) exit 0
        if (old[i]+0 < new[i]+0) exit 1
      }
      exit 1
    }' "$current"; then
    die "a newer lookout is installed. Refusing to downgrade to test build $V."
  fi
fi
set --; for f in $files; do set -- "$@" "$tmp/$f"; done
case $kind in
  apk)
    lists=new; refresh apk update || lists=old
    # dry run: it must resolve, and must not remove, replace or change anything that is not lookout
    plan=$(apk add --simulate --allow-untrusted "$@" 2>&1) || cannot apk "$plan"
    [ $lists = new ] || say "  note: apk update failed; using the package lists already on the router"
    other=$(printf '%s\n' "$plan" | grep -Ei 'purging|replacing|downgrading|upgrading|removing' | grep -vi lookout || true)
    [ -z "$other" ] || die "installing would change other packages; nothing was changed:
$other"
    : > "$QUIET" 2>/dev/null || true; apk add --allow-untrusted "$@" ;;
  ipk)
    lists=new; refresh opkg update || lists=old
    down=; [ -n "$PINNED" ] && [ -z "$STAGING" ] && down=--force-downgrade   # --version may go back to an older release
    plan=$(opkg install $down --noaction "$@" 2>&1) || cannot opkg "$plan"
    [ $lists = new ] || say "  note: opkg update failed; using the package lists already on the router"
    other=$(printf '%s\n' "$plan" | grep -Ei 'removing|replac|conflict|downgrad|upgrading' | grep -vi lookout || true)
    [ -z "$other" ] || die "installing would change other packages; nothing was changed:
$other"
    : > "$QUIET" 2>/dev/null || true; opkg install $down "$@"
    opkg status lookout 2>/dev/null | grep -q "^Version: $V-" || die "opkg did not install lookout $V (installed: $(opkg status lookout | sed -n 's/^Version: //p'))" ;;
  airtel|generic)
    tgz=$1
    mkdir -p "$dir"
    old=0
    if [ -f "$dir/cli.lua" ]; then
      old=1
      # an upgrade keeps this install's settings, and a copy of the files it replaces, so a failed
      # install can be put back
      [ -f "$dir/lookout.conf" ] && cp -p "$dir/lookout.conf" "$tmp/keep.conf"
      (cd "$dir" && tar tzf "$tgz" | sed 's|^\./||' | while read -r p; do [ -f "$p" ] && printf '%s\n' "$p"; done > "$tmp/prev.list") || true
      (cd "$dir" && tar czf "$tmp/prev.tgz" $(cat "$tmp/prev.list")) || die "could not back up the current install; nothing was changed"
      [ -x "$dir/stop.sh" ] && "$dir/stop.sh" >/dev/null 2>&1 || true
    fi
    if ! { tar xzf "$tgz" -C "$dir" && { [ ! -f "$tmp/keep.conf" ] || cp -p "$tmp/keep.conf" "$dir/lookout.conf"; } && "$dir/install.sh"; }; then
      if [ $old = 1 ]; then
        say "lookout: the install failed; putting the previous version back"
        tar xzf "$tmp/prev.tgz" -C "$dir" && "$dir/start.sh" >/dev/null 2>&1 || true
      else
        say "lookout: the install failed; removing what it unpacked"
        [ -x "$dir/uninstall.sh" ] && "$dir/uninstall.sh" >/dev/null 2>&1 || true
      fi
      die "nothing else on the router was changed"
    fi ;;
esac

# ---- packages: say where to go (the package left the setup link to this, the last lines the
# user sees: $QUIET) ----
case $kind in
  apk|ipk)
    url=$(lookout url 2>/dev/null | head -n 1 || true)
    if [ "$(lookout _get setup.state 2>/dev/null || true)" = complete ]; then
      say "lookout $V is running: ${url:-run: lookout url}"
    else
      code=$(lookout setup --show-token 2>/dev/null || true)
      say "lookout $V is installed and waits for setup; it records nothing until then."
      [ -n "$code" ] && [ -n "$url" ] && say "  Open:        $url#setup=$code"
      [ -n "$code" ] && say "  Setup code:  $code"
      say "  Or run:      lookout setup"
    fi ;;
esac
return 0
}

# set_files: $files, the release files this router needs (from $kind, $V, $LUCI)
set_files() {
  luci=0
  if [ $LUCI = 1 ] && [ -d /www/luci-static ]; then luci=1; fi   # LuCI's web files, not just its Lua libraries
  case $kind in
    apk) files="lookout-$V-r1.apk"; [ $luci = 1 ] && files="$files luci-app-lookout-$V-r1.apk" ;;
    ipk) files="lookout_$V-r1_all.ipk"; [ $luci = 1 ] && files="$files luci-app-lookout_$V-r1_all.ipk" ;;
    airtel) files="lookout-$V-airtel-aot5222zy.tgz" ;;
    generic) files="lookout-$V-generic.tgz" ;;
  esac
  return 0
}
# which_release: sets V (the latest, or the one asked for) and src: site ($SITE, which has every
# release) or raw (GitHub's "dist" branch: the latest release only)
which_release() {
  if [ -n "${LOOKOUT_FROM:-}" ]; then
    [ -n "$V" ] || V=$(ls "$LOOKOUT_FROM" | sed -n 's/^lookout-\([0-9][0-9.]*[0-9]\)-generic\.tgz$/\1/p' | head -n 1)
    [ -n "$V" ] || die "no lookout-X.Y.Z-generic.tgz in $LOOKOUT_FROM to take the version from"
    return 0
  fi
  if [ -n "$STAGING" ]; then
    src=raw; rawv=$STAGING
    return 0
  fi
  src=; rawv=
  if latest_of "$SITE/latest/VERSION"; then
    src=site; [ -n "$V" ] || V=$latest
  elif latest_of "$RAW/VERSION"; then
    rawv=$latest
    [ -z "$V" ] || [ "$V" = "$latest" ] || die "release $V is on $SITE only, and that did not answer (GitHub has the latest, $latest); nothing was changed. Try again later"
    src=raw; V=$latest
  else
    die "could not reach $SITE or GitHub; nothing was changed.
  The router needs internet access over HTTPS (on OpenWrt: the ca-bundle package).
  Or run this on a computer and name the router (--to): $REPO#install"
  fi
}
# latest_of URL: the release number in that file into $latest
latest_of() {
  latest=
  dl "$1" "$tmp/VERSION" 2 || return 1
  latest=$(tr -d ' \r\n' < "$tmp/VERSION")
  if printf '%s' "$latest" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then return 0; fi
  latest=; return 1
}
# have NAME: is that program on PATH? A walk of PATH, because the Airtel firmware's sh has no
# `command` builtin
have() {
  _ifs=$IFS; IFS=:
  for _d in $PATH; do
    if [ -x "${_d:-.}/$1" ] && [ ! -d "${_d:-.}/$1" ]; then IFS=$_ifs; return 0; fi
  done
  IFS=$_ifs; return 1
}
# refresh CMD...: the package lists (apk update, opkg update), three tries. They live in RAM, so a
# router has none after a reboot.
refresh() {
  n=0
  while [ $n -lt 3 ]; do
    n=$((n + 1))
    if "$@" >/dev/null 2>&1; then return 0; fi
    if [ $n -lt 3 ]; then sleep 3; fi
  done
  return 1
}
# cannot MANAGER PLAN: the dry run failed. Without fresh package lists that is the reason.
cannot() {
  [ $lists = new ] || die "the router could not download its package lists ($1 update failed three times), and lookout needs packages from them (lua, luci-lib-jsonc, luci-lib-nixio, iw, uhttpd); nothing was changed.
  Check that the router is online and reaches its package feeds (downloads.openwrt.org), then run this again.
$2"
  die "the package manager cannot install lookout here; nothing was changed:
$2"
}
# newtmp PREFIX: a new private directory (mktemp where there is one; the Airtel firmware has none)
newtmp() {
  d=$(mktemp -d "$1.XXXXXX" 2>/dev/null) && { echo "$d"; return 0; }
  d=$1.$$
  [ ! -e "$d" ] || die "$d is in the way; remove it and run this again"
  mkdir -m 700 "$d" && echo "$d"
}
# sha_of FILE: its SHA-256 in hex (sha256sum, shasum on macOS, or openssl)
sha_of() {
  if have sha256sum; then sha256sum "$1" | cut -d' ' -f1
  elif have shasum; then shasum -a 256 "$1" | cut -d' ' -f1
  elif have openssl; then openssl dgst -sha256 -r "$1" | cut -d' ' -f1
  else return 1; fi
}
# push: run on a computer (--to user@router). Downloads and checks the release files here, copies
# them to the router over SSH, and runs this script there on them (LOOKOUT_FROM).
push() {
  have ssh || die "--to needs ssh on this computer"
  tmp=$(newtmp "${TMPDIR:-/tmp}/lookout-push")
  sock="$tmp/ssh.sock"
  trap 'ssh -o ControlPath="$sock" -O exit "$TO" >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT
  trap 'exit 130' INT TERM
  # shellcheck disable=SC2086
  r() { ssh -o ControlMaster=auto -o ControlPath="$sock" -o ControlPersist=120 \
          ${LOOKOUT_SSH_OPTS--o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa} "$TO" "$@"; }
  # this script, to run on the router (when piped in, $0 is the shell: download it again)
  if [ -f "$0" ] && grep -q '^# lookout: install or upgrade' "$0" 2>/dev/null; then cp "$0" "$tmp/install.sh"
  elif [ -n "$STAGING" ]; then dl "$RAW/install.sh" "$tmp/install.sh" || die "could not download the test installer"
  else dl "$SITE/install.sh" "$tmp/install.sh" 2 || dl "$RAW/install.sh" "$tmp/install.sh" || die "could not download install.sh from $SITE or GitHub"; fi
  nl=; [ $LUCI = 1 ] || nl=--no-luci
  if [ $UNINSTALL = 1 ]; then r "sh -s -- --uninstall" < "$tmp/install.sh"; return 0; fi
  which_release
  say "lookout $V, installing on $TO"
  files=$(r "sh -s -- --list-files --version $V $nl" < "$tmp/install.sh") || {
    [ $? != 255 ] || die "could not reach $TO over SSH (above); nothing was changed"
    die "the router's checks stopped the install (above); nothing was changed"
  }
  [ -n "$files" ] || die "the router did not say which files it needs; nothing was changed"
  fetch SHA256SUMS
  for f in $files; do
    fetch "$f"
    want=$(awk -v f="$f" '$2 == f || $2 == "*" f {print $1}' "$tmp/SHA256SUMS")
    [ -n "$want" ] && [ "$(sha_of "$tmp/$f")" = "$want" ] || die "$f does not match SHA256SUMS; nothing was changed"
  done
  say "  downloaded $(echo $files | sed 's/ /, /g'), checked against SHA256SUMS; copying to the router"
  rd=/tmp/lookout-from
  r "rm -rf $rd && mkdir -m 700 $rd" || die "could not make $rd on the router; nothing was changed"
  for f in SHA256SUMS $files; do r "cat > $rd/$f" < "$tmp/$f" || die "could not copy $f to the router; nothing was changed"; done
  r "LOOKOUT_FROM=$rd sh -s -- --version $V $nl; rc=\$?; rm -rf $rd; exit \$rc" < "$tmp/install.sh"
}
# lock / unlock: one install or uninstall at a time (an atomic mkdir; a lock whose process is gone
# is taken over)
lock() {
  if ! mkdir "$LOCK" 2>/dev/null; then
    p=$(cat "$LOCK/pid" 2>/dev/null || true)
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then die "another lookout install is running (process $p); nothing was changed. Wait for it to finish, then run this again"; fi
    rm -rf "$LOCK"; mkdir "$LOCK" 2>/dev/null || die "another lookout install is starting; nothing was changed"
  fi
  echo $$ > "$LOCK/pid"; LOCKED=1
}
# (the QUIET marker is the lock holder's: a second install stopped at the lock leaves it)
unlock() { if [ "$LOCKED" = 1 ]; then rm -rf "$LOCK" "${QUIET:-/nonexistent}"; LOCKED=0; fi; }
say() { printf '%s\n' "$*"; }
die() { printf 'lookout: %s\n' "$*" >&2; exit 1; }
usage() { cat <<'EOF'
lookout installer. On the router, as root:
  wget -qO- https://lookout.rohitm.dev/install.sh | sh
Options go after "sh -s --", for example: wget -qO- <link> | sh -s -- --uninstall
  --version X.Y.Z   install that release instead of the latest
  --no-luci         skip luci-app-lookout
  --uninstall       remove lookout
  --download-to DIR with --version: download and check that release into DIR, nothing else
  --to USER@ROUTER  run on a computer: download here, install on the router over SSH
EOF
}
# kfree DIR: KB free on DIR's filesystem (-P: one line per filesystem, even with long device names)
kfree() { df -kP "$1" 2>/dev/null | awk 'NR == 2 {print $4}'; }
# dl URL OUT [TRIES]: download with curl, uclient-fetch or wget; three tries unless told, 60 s each
dl() {
  n=0; tries=${3:-3}
  while [ $n -lt $tries ]; do
    n=$((n + 1)); rm -f "$2"
    if have curl && curl --version 2>/dev/null | grep -q '^curl '; then
      curl -fsSL --connect-timeout 20 --max-time 300 -o "$2" "$1" 2>/dev/null && return 0
    elif have uclient-fetch; then
      uclient-fetch -q -T 60 -O "$2" "$1" >/dev/null 2>&1 && [ -s "$2" ] && return 0
    else
      wget -q -T 60 -O "$2" "$1" >/dev/null 2>&1 && [ -s "$2" ] && return 0
    fi
    [ $n -lt $tries ] && sleep 3
  done
  return 1
}
# fetch NAME: a release file into $tmp/NAME, from LOOKOUT_FROM, $SITE, or GitHub's "dist" branch
# when that holds this release
fetch() {
  if [ -n "${LOOKOUT_FROM:-}" ]; then
    cp "$LOOKOUT_FROM/$1" "$tmp/$1" 2>/dev/null || die "$1 is not in $LOOKOUT_FROM; nothing was changed"
    return 0
  fi
  if [ "$src" = site ] && dl "$SITE/v$V/$1" "$tmp/$1"; then return 0; fi
  if [ -z "$rawv" ]; then
    if latest_of "$RAW/VERSION"; then rawv=$latest; else rawv=unknown; fi
  fi
  if [ "$rawv" = "$V" ] && dl "$RAW/$1" "$tmp/$1"; then return 0; fi
  [ -z "$STAGING" ] || die "could not download $1 for test build $V. A newer build may have replaced it. Download the test installer again."
  die "could not download $1 of release $V from $SITE or GitHub; nothing was changed.
  Is there a release $V? $REPO/releases
  The router needs internet access over HTTPS (on OpenWrt: the ca-bundle package).
  Or run this on a computer and name the router (--to): $REPO#install"
}

main "$@"
