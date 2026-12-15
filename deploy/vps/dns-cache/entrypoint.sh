#!/bin/sh
set -eu

unbound -d -c /etc/unbound/unbound.conf &
UNBOUND_PID=$!

shutdown() {
  kill "$UNBOUND_PID" 2>/dev/null || true
  wait "$UNBOUND_PID" 2>/dev/null || true
}
trap shutdown INT TERM

# Wait for the local resolver before warming common app/CDN names.
attempt=0
until drill @127.0.0.1 cloudflare.com A >/dev/null 2>&1; do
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
    drill @127.0.0.1 "$domain" A >/dev/null 2>&1 || true
  done
}

while kill -0 "$UNBOUND_PID" 2>/dev/null; do
  warm_cache
  sleep "${DNS_WARM_INTERVAL:-300}" &
  wait "$!" || true
done

wait "$UNBOUND_PID"
