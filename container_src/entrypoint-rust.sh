#!/bin/sh
set -eu

: "${VLESS_UUID:?VLESS_UUID Worker secret is required}"

umask 077
envsubst '${VLESS_UUID}' \
  < /etc/trojan-rs/server.toml.template \
  > /tmp/trojan-rs.toml

/usr/local/bin/trojan-rs --config-file /tmp/trojan-rs.toml --check-config
/usr/local/bin/trojan-rs --config-file /tmp/trojan-rs.toml &
VPN_PID=$!

busybox httpd -f -p 8081 -h /www &
HEALTH_PID=$!

cleanup() {
  kill "$HEALTH_PID" 2>/dev/null || true
  kill "$VPN_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

wait "$VPN_PID"
