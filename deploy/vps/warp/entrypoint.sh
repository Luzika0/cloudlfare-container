#!/bin/sh
set -eu

if [ "${WARP_ENABLED:-0}" != "1" ]; then
  echo "[warp] WARP disabled; retaining the normal Docker IPv4 route."
  while :; do sleep 3600; done
fi

CONFIG=/etc/wireguard/wg0.conf
[ -r "$CONFIG" ] || { echo "[warp] Missing WireGuard profile: $CONFIG" >&2; exit 1; }

# Keep the original dual-stack profile intact for rollback.
grep -Eq '^[[:space:]]*Address[[:space:]]*=.*[0-9.]+/[0-9]+.*:' "$CONFIG" || {
  echo "[warp] Profile is missing its IPv6 interface address; refusing to start." >&2
  exit 1
}
grep -Eq '^[[:space:]]*AllowedIPs[[:space:]]*=.*0\.0\.0\.0/0.*::/0' "$CONFIG" || {
  echo "[warp] Profile is missing the IPv6 default route; refusing to start." >&2
  exit 1
}

if [ "${PNCAM_IPV4_ONLY:-0}" = 1 ]; then
  # /run is a container-local tmpfs. wg-quick derives wg0 from the filename.
  (umask 077; awk -f /usr/local/lib/pncam-ipv4.awk "$CONFIG" > /run/wg0.conf) || {
    rm -f /run/wg0.conf
    echo "[warp] Cannot derive IPv4 profile. Check the normalized addresses and endpoint." >&2
    exit 1
  }
  CONFIG=/run/wg0.conf
  # Avoid a resolver choosing a peer AAAA before the tunnel is available.
  endpoint=$(awk -F '[=:]' '/^[[:space:]]*Endpoint[[:space:]]*=/ {gsub(/[[:space:]]/, "", $2); print $2}' "$CONFIG")
  if ! printf '%s\n' "$endpoint" | grep -Eq '^[0-9]+(\.[0-9]+){3}$'; then
    ipv4=$(dig -4 +time=3 +tries=2 +short "$endpoint" A |
      awk -F. 'NF == 4 && $0 ~ /^[0-9.]+$/ {print; exit}')
    if [ -z "$ipv4" ]; then
      echo "[warp] Peer A record unavailable. Check IPv4 DNS before starting WARP." >&2
      exit 1
    fi
    sed -i -E "s/^([[:space:]]*Endpoint[[:space:]]*=[[:space:]]*)[^:]+:/\\1${ipv4}:/" "$CONFIG"
  fi
fi

# Compose applies this namespace-scoped sysctl before the container starts.
# In this Docker environment /proc/sys may be read-only, so patch wg-quick
# to skip its redundant write (the value is already set by Compose).
MARK_VALUE="$(cat /proc/sys/net/ipv4/conf/all/src_valid_mark 2>/dev/null || true)"
[ "$MARK_VALUE" = "1" ] || {
  echo "[warp] src_valid_mark must be 1; check the Compose sysctls setting." >&2
  exit 1
}

WG_QUICK="$(command -v wg-quick)"
PATCHED_WG_QUICK=/run/wg-quick
if grep -Fq 'sysctl -q net.ipv4.conf.all.src_valid_mark=1' "$WG_QUICK"; then
  sed '/sysctl -q net\.ipv4\.conf\.all\.src_valid_mark=1/d' "$WG_QUICK" > "$PATCHED_WG_QUICK"
else
  cp "$WG_QUICK" "$PATCHED_WG_QUICK"
fi
chmod 0700 "$PATCHED_WG_QUICK"

if ! ip link show wg0 >/dev/null 2>&1; then
  echo "[warp] Bringing up the WireGuard tunnel..."
  bash "$PATCHED_WG_QUICK" up "$CONFIG"
elif [ "${PNCAM_IPV4_ONLY:-0}" = 1 ]; then
  wg show wg0 allowed-ips | grep -Fq "0.0.0.0/0" || exit 1
  if wg show wg0 allowed-ips | grep -q ":"; then
    echo "[warp] Recreate warp and vpn to clear stale IPv6 routes." >&2
    exit 1
  fi
else
  echo "[warp] Reusing the existing wg0 interface in the shared network namespace."
  # A restarted sidecar can retain its network namespace and old interface.
  # Never report healthy if that retained interface still has IPv4-only policy.
  wg show wg0 allowed-ips | grep -Fq '::/0' || {
    echo "[warp] Existing wg0 is still IPv4-only. Recreate the warp and vpn containers to apply the dual-stack profile." >&2
    exit 1
  }
  ip -6 route get 2606:4700:4700::1111 >/dev/null 2>&1 || {
    echo "[warp] Existing wg0 has no IPv6 route. Recreate the warp and vpn containers to apply the dual-stack profile." >&2
    exit 1
  }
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
