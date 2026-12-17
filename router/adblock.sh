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
ACT=${LOOKOUT_ABHOSTS:-$R/adblock.hosts}  # what dnsmasq reads; empty when off (OpenWrt: /tmp/hosts/)
ST=$R/adblock.status
LOCK=$R/adblock.lock     # a directory, $LOCK.d, holding the updater's pid
mkdir -p "$R" "$D" "${ACT%/*}"

st() {  # st <busy 0|1> <message>
  printf 'count=%s\nupdated=%s\nbusy=%s\nmsg=%s\n' "$(cat "$R/adblock.count" 2>/dev/null || echo 0)" \
    "$(cat "$D/adblock.updated" 2>/dev/null)" "$1" "$2" > "$ST.tmp.$$" && mv -f "$ST.tmp.$$" "$ST"
}
# SIGHUP every dnsmasq. Without pidof (some minimal busybox builds), the names in /proc, and
# killall when /proc has none.
hup() {
  [ -n "${LOOKOUT_NOHUP:-}" ] && return 0
  p=$(pidof dnsmasq 2>/dev/null)
  if [ $? -eq 127 ]; then
    p=
    for c in /proc/[0-9]*/comm; do
      [ -r "$c" ] && [ "$(cat "$c" 2>/dev/null)" = dnsmasq ] && { c=${c%/comm}; p="$p ${c#/proc/}"; }
    done
    [ -n "$p" ] || { killall -HUP dnsmasq 2>/dev/null; return 0; }
  fi
  for x in $p; do kill -HUP "$x" 2>/dev/null; done
  return 0
}

# one update at a time: mkdir is atomic where "test, then write a pid file" is not. A lock whose
# pid is gone (power cut, kill -9) is taken over.
BUSY_SET=0
lock() {
  if ! mkdir "$LOCK.d" 2>/dev/null; then
    if ! mkdir "$LOCK.rec" 2>/dev/null; then
      rp=$(cat "$LOCK.rec/pid" 2>/dev/null)
      if [ -n "$rp" ] && kill -0 "$rp" 2>/dev/null; then return 1; fi
      sleep 1
      rp=$(cat "$LOCK.rec/pid" 2>/dev/null)
      if [ -n "$rp" ] && kill -0 "$rp" 2>/dev/null; then return 1; fi
      rm -rf "$LOCK.rec"
      mkdir "$LOCK.rec" 2>/dev/null || return 1
    fi
    echo $$ > "$LOCK.rec/pid"
    p=$(cat "$LOCK.d/pid" 2>/dev/null)
    if [ -z "$p" ]; then sleep 1; p=$(cat "$LOCK.d/pid" 2>/dev/null); fi   # just made, pid not yet in
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
      rm -rf "$LOCK.rec"; return 1
    fi
    rm -rf "$LOCK.d"
    if ! mkdir "$LOCK.d" 2>/dev/null; then
      rm -rf "$LOCK.rec"; return 1
    fi
    echo $$ > "$LOCK.d/pid" || { rm -rf "$LOCK.d" "$LOCK.rec"; return 1; }
    rm -rf "$LOCK.rec"
  else
    echo $$ > "$LOCK.d/pid" || { rm -rf "$LOCK.d"; return 1; }
  fi
  trap unlock EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}
unlock() {
  if [ "${BUSY_SET:-0}" = 1 ]; then BUSY_SET=0; st 0 ""; fi
  rm -f "$R/adblock.allow.$$" "$R/adblock.hosts.$$" "$R/adblock.dl.$$" "$R/adblock.new.$$" "$ST.tmp.$$"
  [ "$(cat "$LOCK.d/pid" 2>/dev/null)" = "$$" ] && rm -rf "$LOCK.d"
  [ "$(cat "$LOCK.rec/pid" 2>/dev/null)" = "$$" ] && rm -rf "$LOCK.rec"
  trap - EXIT HUP INT TERM
}

apply() {
  if [ -f "$D/adblock.on" ] && [ -s "$LIST" ]; then
    { echo '#'; cat "$ALLOW" 2>/dev/null; } > "$R/adblock.allow.$$"
    awk -v cnt="$R/adblock.count" 'NR==FNR { a[$1] = 1; next }
         !($1 in a) { print "0.0.0.0 " $1; print ":: " $1; n++ }
         END { print n + 0 > cnt }' "$R/adblock.allow.$$" "$LIST" > "$R/adblock.hosts.$$"
    rm -f "$R/adblock.allow.$$"
    # in place, not mv: where dnsmasq's jail mounts this one file (an addnhosts entry rather than
    # a file in /tmp/hosts), a new inode would stay unseen until dnsmasq restarts
    cat "$R/adblock.hosts.$$" > "$ACT"; rm -f "$R/adblock.hosts.$$"; hup
  elif [ -s "$ACT" ] || [ ! -f "$ACT" ]; then
    : > "$ACT"; echo 0 > "$R/adblock.count"; hup
  fi
  BUSY_SET=0
  st 0 "${1:-}"
}

# the domains of a hosts file's "0.0.0.0 <domain> [# comment]" lines, lowercased. awk, not
# sed -E: busybox builds without FEATURE_SED_REGEXP_EXTENDED reject -E.
domains() {
  awk '{ sub(/\r$/, "") }
       /^0\.0\.0\.0[ \t]/ && NF >= 2 {
         d = $2; c = 0
         i = index(d, "#"); if (i) { d = substr(d, 1, i - 1); c = 1 }
         if (!c && NF > 2 && substr($3, 1, 1) != "#") next
         if (d !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/) next
         d = tolower(d)
         if (d != "0.0.0.0") print d
       }' "$1"
}

update() {
  lock || return 0
  BUSY_SET=1
  st 1 ""
  if uclient-fetch -q -T 60 -O "$R/adblock.dl.$$" "$URL" 2>/dev/null; then
    domains "$R/adblock.dl.$$" > "$R/adblock.new.$$"
    if [ "$(wc -l < "$R/adblock.new.$$")" -gt 10000 ]; then
      mv -f "$R/adblock.new.$$" "$LIST"; date +%s > "$D/adblock.updated"
      rm -f "$R/adblock.dl.$$"; apply ""; unlock; return
    fi
  fi
  rm -f "$R/adblock.dl.$$" "$R/adblock.new.$$"
  logger -t lookout "adblock: list download failed"
  apply "Could not download the block list.$([ -s "$LIST" ] && echo ' Still using the last good copy.')"
  unlock
}

case "${1:-}" in
  on)  touch "$D/adblock.on"; if [ -s "$LIST" ]; then apply ""; else update; fi ;;
  off) rm -f "$D/adblock.on"; apply "" ;;
  apply) apply "" ;;
  update) update ;;
  *) echo "usage: $0 on|off|apply|update"; exit 1 ;;
esac
