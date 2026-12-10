#!/bin/sh
set -eu

: "${VLESS_UUID:?VLESS_UUID Worker secret is required}"
: "${VLESS_DECRYPTION:?VLESS_DECRYPTION Worker secret is required}"

umask 077
envsubst '${VLESS_UUID} ${VLESS_DECRYPTION}' \
  < /etc/xray/config.template.json \
  > /tmp/xray-config.json

/usr/local/bin/xray run -test -config /tmp/xray-config.json
/usr/local/bin/xray run -config /tmp/xray-config.json &
XRAY_PID=$!

busybox httpd -f -p 8081 -h /www &
HEALTH_PID=$!

cleanup() {
  kill "$HEALTH_PID" 2>/dev/null || true
  kill "$XRAY_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

wait "$XRAY_PID"
