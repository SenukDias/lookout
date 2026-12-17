#!/bin/sh
# Airtel vendor script: keep dnsmasq's upstream DNS on the chosen provider (cloudflare | google | isp),
# plus query logging and the ad block hosts file for lookout. Installed as /etc/cf-dns.sh and started
# from /etc/rc.local (BEGIN_CF_DNS block); it checks /var/fyi/sys/dnsmasq.conf every 15 s and rewrites
# it only when something is missing, which restarts dnsmasq (the firmware regenerates that file at boot).
# Remove: delete this file and the BEGIN_CF_DNS..END_CF_DNS block in /etc/rc.local.
#
# rename-shim (one release): the lines written before the rename name the old run dir. They
# are accepted as correct, so the rename does not restart dnsmasq; while they are there, the old
# run dir is kept as a link to /tmp/lookout. The next boot-time rewrite writes the new paths.
# Test hooks: CF_DNS_CONF, CF_DNS_PIDF, CF_DNS_PROVIDER_FILE, CF_DNS_DNSGW, LOOKOUT_DATA, LOOKOUT_RUN, CF_DNS_ONCE=1.
C=${CF_DNS_CONF:-/var/fyi/sys/dnsmasq.conf}
PIDF=${CF_DNS_PIDF:-/var/run/cf-dns.pid}
R=${LOOKOUT_RUN:-/tmp/lookout}
D=${LOOKOUT_DATA:-/tmp/app/lookout/data}
PF=${CF_DNS_PROVIDER_FILE:-$D/dns-provider}
GW=${CF_DNS_DNSGW:-/var/dnsmasq/dnsgw}
OLDR=${R%/*}/netdash   # rename-shim (no dirname on this busybox)
if [ -z "$CF_DNS_ONCE" ]; then
    if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null; then exit 0; fi
    echo $$ > "$PIDF"
fi
CF='^server=(1\.1\.1\.1|1\.0\.0\.1|2606:4700:4700::1111|2606:4700:4700::1001)@'
GG='^server=(8\.8\.8\.8|8\.8\.4\.4|2001:4860:4860::8888|2001:4860:4860::8844)@'
BOTH='^server=(1\.1\.1\.1|1\.0\.0\.1|2606:4700:4700::1111|2606:4700:4700::1001|8\.8\.8\.8|8\.8\.4\.4|2001:4860:4860::8888|2001:4860:4860::8844)@'
while :; do
    mkdir -p "$R"; [ -f "$R/adblock.hosts" ] || : > "$R/adblock.hosts"
    P=cloudflare
    if [ -f "$PF" ]; then
        P=$(tr -d '\r\n ' < "$PF")
        case "$P" in google|cloudflare|isp) ;; *) P=cloudflare ;; esac
    fi
    if [ -f "$C" ] && grep -q "^addn-hosts=$OLDR/" "$C" && [ ! -e "$OLDR" ]; then ln -s "$R" "$OLDR"; fi
    # remember the firmware's own WAN DNS lines before replacing them, so switching to isp works without a reboot
    if [ -f "$C" ] && grep '^server=' "$C" | grep -qvE "$BOTH"; then
        grep '^server=' "$C" | grep -vE "$BOTH" > "$R/isp-dns.servers"
    fi
    NEED=0
    if [ -f "$C" ] && grep -q '^server=' "$C"; then
        if ! grep -q '^log-queries' "$C" || ! grep -qE "^addn-hosts=($R|$OLDR)/adblock.hosts" "$C"; then
            NEED=1
        elif [ "$P" = cloudflare ] && grep '^server=' "$C" | grep -qvE "$CF"; then
            NEED=1
        elif [ "$P" = google ] && grep '^server=' "$C" | grep -qvE "$GG"; then
            NEED=1
        elif [ "$P" = isp ] && grep '^server=' "$C" | grep -qE "$BOTH" && { [ -s "$R/isp-dns.servers" ] || [ -s "$GW" ]; }; then
            NEED=1
        fi
    fi
    if [ "$NEED" = 1 ]; then
        IF=$(sed -n 's/^server=[^@]*@\(.*\)$/\1/p' "$C" | head -n 1)
        [ -n "$IF" ] || IF=ppp111
        {
            if [ "$P" = google ]; then
                printf 'server=8.8.8.8@%s\nserver=8.8.4.4@%s\nserver=2001:4860:4860::8888@%s\nserver=2001:4860:4860::8844@%s\n' "$IF" "$IF" "$IF" "$IF"
            elif [ "$P" = isp ]; then
                if [ -s "$R/isp-dns.servers" ]; then
                    cat "$R/isp-dns.servers"
                elif [ -s "$GW" ]; then
                    GWS=$(awk -F: 'NF>=4{print $4; exit}' "$GW" | tr ',' '\n')
                    for S in $GWS; do
                        [ -n "$S" ] && printf 'server=%s@%s\n' "$S" "$IF"
                    done
                else
                    grep '^server=' "$C"
                fi
            else
                printf 'server=1.1.1.1@%s\nserver=1.0.0.1@%s\nserver=2606:4700:4700::1111@%s\nserver=2606:4700:4700::1001@%s\n' "$IF" "$IF" "$IF" "$IF"
            fi
            printf 'log-queries\nlog-facility=%s/dns.log\nlog-async=25\naddn-hosts=%s/adblock.hosts\n' "$R" "$R"
        } > "$C.cf" && mv -f "$C.cf" "$C"
        killall dnsmasq 2>/dev/null; sleep 1
        pidof dnsmasq >/dev/null || dnsmasq --interface=br0
        logger -t cf-dns "re-applied $P upstream + query log via $IF"
    fi
    [ -n "$CF_DNS_ONCE" ] && exit 0
    sleep 15
done
