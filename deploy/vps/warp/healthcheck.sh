#!/bin/sh
set -eu

if [ "${WARP_ENABLED:-0}" != "1" ]; then
  exit 0
fi

ip link show wg0 >/dev/null 2>&1 || exit 1
TRACE="$(curl -4fsS --connect-timeout 5 --max-time 10 https://www.cloudflare.com/cdn-cgi/trace)" || exit 1
printf '%s\n' "$TRACE" | grep -qx 'warp=on'
