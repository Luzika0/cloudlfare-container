#!/bin/sh
set -eu

if [ "${WARP_ENABLED:-0}" != "1" ]; then
  exit 0
fi

ip link show wg0 >/dev/null 2>&1 || exit 1
ip -4 route get 1.1.1.1 >/dev/null 2>&1 || exit 1
ip -6 route get 2606:4700:4700::1111 >/dev/null 2>&1 || exit 1

TRACE4="$(curl -4fsS --connect-timeout 5 --max-time 10 https://www.cloudflare.com/cdn-cgi/trace)" || exit 1
printf '%s\n' "$TRACE4" | grep -qx 'warp=on'

TRACE6="$(curl -6fsS --connect-timeout 5 --max-time 10 https://www.cloudflare.com/cdn-cgi/trace)" || exit 1
printf '%s\n' "$TRACE6" | grep -qx 'warp=on'
