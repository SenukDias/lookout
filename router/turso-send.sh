#!/bin/sh
# Push queued batches (oldest first) to Turso or a self-hosted libSQL server (POST /v2/pipeline).
# LOOKOUT_HTTPS_CLIENT selects auto (prefer HTTPS-capable curl), curl or openssl.
# Plain http:// on the LAN goes through nc. One run per sink at a time.
#   turso-send.sh                                    the sink "turso" from <data>/turso.env:
#                                                    queue <run>/q, status <run>/sent.ok|sent.err
#   turso-send.sh <queue dir> <token file> <url> <sink id> <layout file>   any libsql sink
#                                                    (lib/lookout/sync/sink_libsql.lua); status
#                                                    <run>/sent-<id>.ok|.err. The token file is a
#                                                    bare token or an env file with TURSO_TOKEN=.
# Paths: LOOKOUT_DATA / LOOKOUT_RUN when set (lookoutd passes them when not the defaults).
# the bundle dir from $0 (no dirname: minimal vendor busybox builds lack it)
case $0 in */*) H=${0%/*} ;; *) H=. ;; esac
B=${LOOKOUT_BASE:-$(cd "$H" && pwd)}; D=${LOOKOUT_DATA:-$B/data}; RUN=${LOOKOUT_RUN:-/tmp/lookout}
if [ $# -ge 5 ]; then
  Q=$1; LAYOUT=$5; TURSO_URL=$3; ST=$RUN/sent-$4; L=$RUN/send-$4.lock
  [ -f "$2" ] || { echo "$(date +%s) no token file" > $ST.err; exit 0; }
  TURSO_TOKEN=$(sed -n "s/^TURSO_TOKEN=[\"']\{0,1\}\([^\"']*\).*/\1/p" "$2" | head -n 1)
  [ -n "$TURSO_TOKEN" ] || TURSO_TOKEN=$(head -n 1 "$2" | tr -d ' \r\n')
  OK=$ST.ok; ERR=$ST.err
else
  Q=$RUN/q; L=$RUN/send.lock; LAYOUT=$D/turso.layout; OK=$RUN/sent.ok; ERR=$RUN/sent.err
  [ -f $D/turso.env ] || exit 0
  . $D/turso.env
fi
if [ -f $L ] && kill -0 "$(cat $L)" 2>/dev/null; then exit 0; fi
echo $$ > $L
# Probe once, before any POST. A vendor curl can be a broken wrapper. Never
# re-send with another client after an uncertain delivery (sync/https.lua).
CLIENT=${LOOKOUT_HTTPS_CLIENT:-auto}
URL=${TURSO_URL#*://}
SCHEME=https
if [ "$URL" != "$TURSO_URL" ]; then SCHEME=$(printf '%s' "${TURSO_URL%%://*}" | tr 'A-Z' 'a-z'); fi
case $SCHEME in
  http) CLIENT=http; P=80 ;;
  https|libsql|turso)
    P=443
    if [ "$CLIENT" != openssl ] && V=$(curl -q --version </dev/null 2>/dev/null) &&
       echo "$V" | grep -q '^curl ' && echo "$V" | grep -Eq '^Protocols:.* https( |$)'; then
      CLIENT=curl
    elif [ "$CLIENT" != curl ] && V=$(openssl version </dev/null 2>/dev/null) && [ "${V#OpenSSL }" != "$V" ]; then
      CLIENT=openssl
    else
      echo "$(date +%s) HTTPS client unavailable ($CLIENT)" > "$ERR"
      rm -f "$L"; exit 0
    fi ;;
  *) echo "$(date +%s) Invalid database URL" > "$ERR"; rm -f "$L"; exit 0 ;;
esac
HP=${URL%%/*}; H=${HP%%:*}
case $HP in *:*) P=${HP#*:} ;; esac
PREFIX=${URL#"$HP"}; PIPELINE=${PREFIX%/}/v2/pipeline
request() {
  printf 'POST %s HTTP/1.1\r\nHost: %s\r\nAuthorization: Bearer %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n' "$PIPELINE" "$HP" "$TURSO_TOKEN" "$(wc -c < "$f")"
  cat "$f"
}
mkdir -p $Q/bad
for f in $(ls $Q/*.json 2>/dev/null); do
  case $CLIENT in
    curl)
      # The token goes on stdin. curl handles HTTP/2 and chunking. Check its
      # exit code as well as the HTTP status before acknowledging the batch.
      R=$( { printf 'Authorization: Bearer %s\n' "$TURSO_TOKEN" |
        curl -q -s --globoff --proto =https --max-time 30 -H @- -H 'Content-Type: application/json' --data-binary "@$f" \
          -w '\n%{http_code}' "https://$HP$PIPELINE" 2>/dev/null
        printf ' rc=%s' "$?"; } | head -c 65537)
      if [ "${#R}" -gt 65536 ]; then echo "$(date +%s) Response too large" > "$ERR"; break; fi
      case $R in
        *'"results"'*"200 rc=0") ;;
        *"200 rc=0") echo "$(date +%s) Invalid database response" > "$ERR"; break ;;
        *" rc=0") echo "$(date +%s) HTTP $(printf '%s' "$R" | tail -1 | cut -d' ' -f1)" > "$ERR"; break ;;
        *" rc=60"|*" rc=77") echo "$(date +%s) tls_verify" > "$ERR"; break ;;
        *) echo "$(date +%s) curl transfer failed" > "$ERR"; break ;;
      esac ;;
    *)
      if [ "$CLIENT" = http ]; then R=$(request | nc "$H" "$P" 2>/dev/null | head -c 65536)
      else R=$(request | openssl s_client -quiet -connect "$H:$P" -servername "$H" -verify_hostname "$H" -CAfile /etc/ssl/certs/ca-certificates.crt -verify_return_error 2>/dev/null | head -c 65536)
      fi
      case $R in
        "HTTP/1."?" 200"*) ;;
        *) echo "$(date +%s) $(echo "$R" | head -1)" > "$ERR"; break ;;
      esac ;;
  esac
  if echo "$R" | grep -q '"type"[[:space:]]*:[[:space:]]*"error"'; then
    # the database moved to table layout 2 (`lookout sync upgrade` on another router): write
    # layout 2 from now on (the collector rewrites what is still queued at its next save).
    # A day-summary batch (*d.json) is only INSERT OR REPLACE, so it is kept and sent again.
    if [ "$(cat $LAYOUT 2>/dev/null)" != 2 ] && echo "$R" | grep -q -e 'ON CONFLICT clause' -e 'NOT NULL constraint failed: [a-z]*\.router'; then
      echo 2 > $LAYOUT
      logger -t lookout "the cloud database uses table layout 2; switching"
      case "$f" in *d.json) break ;; esac
    fi
    mv "$f" $Q/bad/; ls -t $Q/bad/* 2>/dev/null | tail -n +6 | while read -r x; do rm -f "$x"; done
    logger -t lookout "turso rejected a batch: $(echo "$R" | grep -o '"message":"[^"]*"' | head -1)"
  else rm -f "$f" $ERR; date +%s > $OK; fi
done
rm -f $L
