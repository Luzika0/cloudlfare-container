#!/bin/sh
set -eu

if [ "${WARP_ENABLED:-0}" != "1" ]; then
  echo "[warp] WARP disabled; retaining the normal Docker IPv4 route."
  while :; do sleep 3600; done
fi

CONFIG=/etc/wireguard/wg0.conf
[ -r "$CONFIG" ] || { echo "[warp] Missing WireGuard profile: $CONFIG" >&2; exit 1; }

if ! ip link show wg0 >/dev/null 2>&1; then
  echo "[warp] Bringing up the IPv4 WireGuard tunnel..."
  wg-quick up "$CONFIG"
else
  echo "[warp] Reusing the existing wg0 interface in the shared network namespace."
fi

attempt=1
while [ "$attempt" -le 30 ]; do
  if /usr/local/bin/warp-healthcheck; then
    echo "[warp] Cloudflare WARP is connected and verified."
    break
  fi
  echo "[warp] Waiting for WARP egress verification ($attempt/30)..."
  attempt=$((attempt + 1))
  sleep 2
done
[ "$attempt" -le 30 ] || { echo "[warp] WARP did not become healthy; VLESS will remain stopped." >&2; exit 1; }

# Do not run wg-quick down on exit: VLESS shares this namespace and must not
# fall back to the direct default route while the VPN process is running.
failures=0
while :; do
  sleep 20
  if /usr/local/bin/warp-healthcheck; then
    failures=0
  else
    failures=$((failures + 1))
    echo "[warp] Egress health check failed ($failures/3)."
    if [ "$failures" -ge 3 ]; then
      echo "[warp] Exiting for Docker restart; leaving wg0 in place." >&2
      exit 1
    fi
  fi
done
