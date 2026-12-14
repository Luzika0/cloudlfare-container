#!/bin/sh
set -eu

: "${VLESS_UUIDS:?VLESS_UUIDS account allow-list is required}"

umask 077
sed "s|VLESS_UUIDS_PLACEHOLDER|${VLESS_UUIDS}|g" \
  /etc/trojan-rs/server.toml.template \
  > /tmp/trojan-rs.toml

echo "[entrypoint] validating Rust VPN configuration"
/usr/local/bin/trojan-rs --config-file /tmp/trojan-rs.toml --check-config

echo "[entrypoint] starting Rust VLESS listener on 0.0.0.0:8080"
# Run the VPN engine as PID 1 so SIGTERM/SIGINT are delivered directly.
exec /usr/local/bin/trojan-rs --config-file /tmp/trojan-rs.toml
