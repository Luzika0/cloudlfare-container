#!/bin/sh
set -eu

if [ "${PNCAM_IPV4_ONLY:-0}" = 1 ]; then
  for scope in all default; do
    [ "$(cat "/proc/sys/net/ipv6/conf/$scope/disable_ipv6")" = 1 ] || exit 1
  done
fi

if [ "${WARP_ENABLED:-0}" != "1" ]; then
  exit 0
fi

ip link show wg0 >/dev/null 2>&1 || exit 1
ip -4 route get 1.1.1.1 | grep -qw wg0 || {
  echo "[warp] IPv4 default traffic is not routed through wg0." >&2
  exit 1
}

TRACE4="$(curl -4fsS --connect-timeout 5 --max-time 10 https://www.cloudflare.com/cdn-cgi/trace)" || exit 1
printf '%s\n' "$TRACE4" | grep -qx 'warp=on' || {
  echo "[warp] IPv4 trace did not confirm WARP." >&2
  exit 1
}

if [ "${PNCAM_IPV4_ONLY:-0}" = 1 ]; then
  exit 0
fi

ip -6 route get 2606:4700:4700::1111 >/dev/null 2>&1 || exit 1
TRACE6="$(curl -6fsS --connect-timeout 5 --max-time 10 https://www.cloudflare.com/cdn-cgi/trace)" || exit 1
printf '%s\n' "$TRACE6" | grep -qx 'warp=on'
