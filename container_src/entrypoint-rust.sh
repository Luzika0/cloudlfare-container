#!/bin/sh
set -eu

: "${VLESS_UUID:?VLESS_UUID Worker secret is required}"
: "${GRPC_NAME:=GunService}"

umask 077
envsubst '${VLESS_UUID} ${GRPC_NAME}' \
  < /etc/trojan-rs/server.toml.template \
  > /tmp/trojan-rs.toml

echo "[entrypoint] validating Rust VPN configuration"
/usr/local/bin/trojan-rs --config-file /tmp/trojan-rs.toml --check-config

echo "[entrypoint] starting Rust VPN listeners"
/usr/local/bin/trojan-rs --config-file /tmp/trojan-rs.toml &
VPN_PID=$!

echo "[entrypoint] starting BusyBox health server on 0.0.0.0:8081"
/bin/busybox-extras httpd -f -p 0.0.0.0:8081 -h /www &
HEALTH_PID=$!

cleanup() {
  kill "$HEALTH_PID" 2>/dev/null || true
  kill "$VPN_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

wait "$VPN_PID"
