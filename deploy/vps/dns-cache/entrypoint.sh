#!/bin/sh
set -eu

# Restore the packaged DNSSEC trust anchor because /tmp is a runtime tmpfs.
cp /usr/share/dnssec-root/trusted-key.key /tmp/root.key
unbound-anchor -a /tmp/root.key || [ -s /tmp/root.key ]

unbound -d -c /etc/unbound/unbound.conf &
UNBOUND_PID=$!

shutdown() {
  kill "$UNBOUND_PID" 2>/dev/null || true
  wait "$UNBOUND_PID" 2>/dev/null || true
}
trap shutdown INT TERM

# Wait for the local resolver before warming common app/CDN names.
attempt=0
until dig +time=2 +tries=1 @127.0.0.1 cloudflare.com A >/dev/null 2>&1; do
  attempt=$((attempt + 1))
  if [ "$attempt" -ge 20 ]; then
    echo "[dns-cache] resolver did not become ready" >&2
    exit 1
  fi
  sleep 0.25
done

warm_cache() {
  for domain in \
    youtube.com www.youtube.com youtubei.googleapis.com \
    googlevideo.com ytimg.com googleapis.com \
    facebook.com www.facebook.com fbcdn.net \
    fbsbx.com instagram.com cdninstagram.com whatsapp.net; do
    dig +time=2 +tries=1 @127.0.0.1 "$domain" A >/dev/null 2>&1 || true
  done
}

INTERVAL="${DNS_WARM_INTERVAL:-300}"
case "$INTERVAL" in
  ''|*[!0-9]*) INTERVAL=300 ;;
esac
[ "$INTERVAL" -gt 0 ] || INTERVAL=300

while kill -0 "$UNBOUND_PID" 2>/dev/null; do
  warm_cache
  elapsed=0
  while [ "$elapsed" -lt "$INTERVAL" ]; do
    kill -0 "$UNBOUND_PID" 2>/dev/null || break
    sleep 5
    elapsed=$((elapsed + 5))
  done
done

wait "$UNBOUND_PID"
exit 1
