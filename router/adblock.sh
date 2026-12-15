#!/bin/sh
# lookout ad blocker: blocks ad and malware domains for every device by having
# dnsmasq answer them with 0.0.0.0 (IPv4) and :: (IPv6).
# List: StevenBlack Unified hosts (ads + malware), ~80k domains, refreshed daily.
# dnsmasq reads $ACT through addn-hosts and re-reads it on SIGHUP, so turning
# it on/off or updating never restarts DNS (a reload is ~1 s of dnsmasq CPU).
# $ACT is rewritten in place, never replaced (see apply).
# usage: adblock.sh on | off | apply | update
# the bundle dir from $0 (no dirname: minimal vendor busybox builds lack it)
case $0 in */*) H=${0%/*} ;; *) H=. ;; esac
B=${LOOKOUT_BASE:-$(cd "$H" && pwd)}; D=${LOOKOUT_DATA:-$B/data}; R=${LOOKOUT_RUN:-/tmp/lookout}
URL=https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts
LIST=$D/adblock.list     # last good download, one domain per line (flash)
ALLOW=$D/adblock.allow   # domains you unblocked, one per line
DENY=$D/adblock.deny     # custom blocked domains, one per line
ACT=${LOOKOUT_ABHOSTS:-$R/adblock.hosts}  # what dnsmasq reads; empty when off (OpenWrt: /tmp/hosts/)
ST=$R/adblock.status
LOCK=$R/adblock.lock
mkdir -p $R $D "${ACT%/*}"

st() {  # st <busy 0|1> <message>
  printf 'count=%s\nupdated=%s\nbusy=%s\nmsg=%s\n' "$(cat $R/adblock.count 2>/dev/null || echo 0)" \
    "$(cat $D/adblock.updated 2>/dev/null)" "$1" "$2" > $ST.tmp && mv -f $ST.tmp $ST
}
hup() { [ -n "$LOOKOUT_NOHUP" ] && return; for p in $(pidof dnsmasq); do kill -HUP $p; done; }

apply() {
  if { [ -f $D/adblock.on ] && [ -s $LIST ]; } || [ -s $DENY ]; then
    # Keep only custom rules in RAM. Stream the downloaded list straight from disk.
    allow=/dev/null; deny=/dev/null; list=/dev/null
    [ -f "$ALLOW" ] && allow=$ALLOW
    [ -f "$DENY" ] && deny=$DENY
    [ -f "$D/adblock.on" ] && [ -s "$LIST" ] && list=$LIST
    tmp="$R/adblock.hosts.$$"
    if ! awk -v cnt="$tmp.count" '
         !NF { next }
         FILENAME == ARGV[1] { allowed[$1] = 1; next }
         $1 in allowed { next }
         FILENAME == ARGV[2] { if ($1 in custom) next; custom[$1] = 1 }
         FILENAME == ARGV[3] && ($1 in custom) { next }
         { print "0.0.0.0 " $1; print ":: " $1; n++ }
         END { print n + 0 > cnt }' "$allow" "$deny" "$list" > "$tmp"; then
      rm -f "$tmp" "$tmp.count"
      st 0 "Could not build the block list."
      return 1
    fi
    # in place, not mv: where dnsmasq's jail mounts this one file (an addnhosts entry rather than
    # a file in /tmp/hosts), a new inode would stay unseen until dnsmasq restarts
    if ! cat "$tmp" > "$ACT" || ! mv -f "$tmp.count" "$R/adblock.count"; then
      rm -f "$tmp" "$tmp.count"
      st 0 "Could not save the block list."
      return 1
    fi
    rm -f "$tmp"; hup
  elif [ -s $ACT ] || [ ! -f $ACT ]; then
    : > $ACT; echo 0 > $R/adblock.count; hup
  fi
  st 0 "${1:-}"
}

update() {
  if [ -f $LOCK ] && kill -0 "$(cat $LOCK)" 2>/dev/null; then return; fi
  echo $$ > $LOCK
  st 1 ""
  if uclient-fetch -q -T 60 -O $R/adblock.dl "$URL" 2>/dev/null; then
    sed -nE 's/^0\.0\.0\.0[[:space:]]+([A-Za-z0-9][A-Za-z0-9._-]*)[[:space:]]*(#.*)?\r?$/\1/p' $R/adblock.dl |
      grep -v '^0\.0\.0\.0$' | tr 'A-Z' 'a-z' > $R/adblock.new
    if [ "$(wc -l < $R/adblock.new)" -gt 10000 ]; then
      mv -f $R/adblock.new $LIST; date +%s > $D/adblock.updated
      rm -f $R/adblock.dl $LOCK; apply ""; return
    fi
  fi
  rm -f $R/adblock.dl $R/adblock.new $LOCK
  logger -t lookout "adblock: list download failed"
  apply "Could not download the block list.$([ -s $LIST ] && echo ' Still using the last good copy.')"
}

case "$1" in
  on)  touch $D/adblock.on; if [ -s $LIST ]; then apply ""; else update; fi ;;
  off) rm -f $D/adblock.on; apply "" ;;
  apply) apply "" ;;
  update) update ;;
  *) echo "usage: $0 on|off|apply|update"; exit 1 ;;
esac
