#!/bin/sh
set -eu

: "${VLESS_UUIDS:=}"
if [ -n "${VLESS_UUIDS_FILE:-}" ] && [ -s "$VLESS_UUIDS_FILE" ]; then
  VLESS_UUIDS="$(cat "$VLESS_UUIDS_FILE")"
fi
: "${VLESS_UUIDS:?No enabled VLESS accounts exist yet}"
: "${PNCAM_SERVER_MAX_CONNECTIONS:=1024}"
: "${PNCAM_SERVER_MAX_TLS_HANDSHAKES:=2}"
: "${PNCAM_SERVER_MAX_CONNECTIONS_PER_IP:=1024}"
: "${PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS:=8}"

umask 077
sed \
  -e "s|VLESS_UUIDS_PLACEHOLDER|${VLESS_UUIDS}|g" \
  -e "s|PNCAM_SERVER_MAX_CONNECTIONS_PLACEHOLDER|${PNCAM_SERVER_MAX_CONNECTIONS}|g" \
  -e "s|PNCAM_SERVER_MAX_TLS_HANDSHAKES_PLACEHOLDER|${PNCAM_SERVER_MAX_TLS_HANDSHAKES}|g" \
  -e "s|PNCAM_SERVER_MAX_CONNECTIONS_PER_IP_PLACEHOLDER|${PNCAM_SERVER_MAX_CONNECTIONS_PER_IP}|g" \
  -e "s|PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS_PLACEHOLDER|${PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS}|g" \
  /etc/trojan-rs/server.toml.template \
  > /tmp/trojan-rs.toml

echo "[entrypoint] validating Rust VPN configuration"
/usr/local/bin/trojan-rs --config-file /tmp/trojan-rs.toml --check-config

echo "[entrypoint] starting Rust VLESS listener on 0.0.0.0:8080"
# Run the VPN engine as PID 1 so SIGTERM/SIGINT are delivered directly.
exec /usr/local/bin/trojan-rs --config-file /tmp/trojan-rs.toml
