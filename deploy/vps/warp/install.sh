#!/bin/sh
set -eu

COMPOSE_DIR=${1:?Usage: install.sh COMPOSE_DIR}
ENV_FILE="$COMPOSE_DIR/.env"
PROFILE_DEFAULT="/root/warp-setup/wg0.conf"
DEFAULT_CHOICE="n"

[ -f "$ENV_FILE" ] || { echo "[PN-CAM] Missing .env file." >&2; exit 1; }
[ -r "$PROFILE_DEFAULT" ] && DEFAULT_CHOICE="Y"
CURRENT="$(sed -n 's/^WARP_ENABLED=//p' "$ENV_FILE" | tail -n 1)"
[ "$CURRENT" = "1" ] && DEFAULT_CHOICE="Y"

printf '\nEnable Cloudflare WARP for all VLESS outbound traffic? [Y/n] '
IFS= read -r CHOICE
[ -n "$CHOICE" ] || CHOICE="$DEFAULT_CHOICE"

case "$CHOICE" in
  y|Y|yes|YES)
    printf 'WireGuard profile path [%s]: ' "$PROFILE_DEFAULT"
    IFS= read -r PROFILE_SOURCE
    [ -n "$PROFILE_SOURCE" ] || PROFILE_SOURCE="$PROFILE_DEFAULT"
    [ -r "$PROFILE_SOURCE" ] || {
      echo "[PN-CAM] WARP profile not found/readable: $PROFILE_SOURCE" >&2
      echo "[PN-CAM] Generate a wgcf profile first. Never paste its private key into chat." >&2
      exit 1
    }

    mkdir -p "$COMPOSE_DIR/warp"
    TARGET="$COMPOSE_DIR/warp/wg0.conf"
    if [ -d "$TARGET" ]; then
      rmdir "$TARGET" 2>/dev/null || {
        echo "[PN-CAM] Unexpected non-empty directory at $TARGET" >&2
        exit 1
      }
    fi
    TEMP="$TARGET.tmp"

    # Keep credentials intact, but remove DNS overrides and IPv6 routes.
    awk '
      /^\[Interface\][[:space:]]*$/ { section="interface"; print; next }
      /^\[Peer\][[:space:]]*$/ { section="peer"; print; next }
      section=="interface" && /^[[:space:]]*DNS[[:space:]]*=/ { next }
      section=="interface" && /^[[:space:]]*Address[[:space:]]*=/ {
        value=$0
        sub(/^[^=]*=[[:space:]]*/, "", value)
        split(value, parts, ",")
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", parts[1])
        if (parts[1] !~ /^[0-9.]+\/[0-9]+$/) exit 2
        print "Address = " parts[1]
        next
      }
      section=="peer" && /^[[:space:]]*AllowedIPs[[:space:]]*=/ {
        print "AllowedIPs = 0.0.0.0/0"
        next
      }
      { print }
    ' "$PROFILE_SOURCE" > "$TEMP" || {
      rm -f "$TEMP"
      echo "[PN-CAM] Could not prepare the IPv4-only WARP profile." >&2
      exit 1
    }

    if ! grep -Eq '^[[:space:]]*PrivateKey[[:space:]]*=' "$TEMP" ||
       ! grep -Eq '^[[:space:]]*Address[[:space:]]*=[[:space:]]*[0-9.]+/[0-9]+' "$TEMP" ||
       ! grep -Eq '^[[:space:]]*\[Peer\][[:space:]]*$' "$TEMP" ||
       ! grep -Eq '^[[:space:]]*PublicKey[[:space:]]*=' "$TEMP" ||
       ! grep -Eq '^[[:space:]]*Endpoint[[:space:]]*=' "$TEMP" ||
       ! grep -Eq '^[[:space:]]*AllowedIPs[[:space:]]*=[[:space:]]*0\.0\.0\.0/0' "$TEMP"; then
      rm -f "$TEMP"
      echo "[PN-CAM] The profile is incomplete or not a supported wgcf WireGuard profile." >&2
      exit 1
    fi

    chmod 600 "$TEMP"
    mv -f "$TEMP" "$TARGET"
    if command -v modprobe >/dev/null 2>&1; then
      modprobe wireguard >/dev/null 2>&1 || {
        echo "[PN-CAM] Could not load the host WireGuard kernel module." >&2
        exit 1
      }
    fi
    [ -c /dev/net/tun ] || {
      echo "[PN-CAM] /dev/net/tun is missing; enable TUN support with your VPS provider." >&2
      exit 1
    }
    ;;
  n|N|no|NO)
    mkdir -p "$COMPOSE_DIR/warp"
    TARGET="$COMPOSE_DIR/warp/wg0.conf"
    if [ -d "$TARGET" ]; then
      rmdir "$TARGET" 2>/dev/null || {
        echo "[PN-CAM] Unexpected non-empty directory at $TARGET" >&2
        exit 1
      }
    fi
    [ -f "$TARGET" ] || : > "$TARGET"
    chmod 600 "$TARGET"
    ;;
  *)
    echo "[PN-CAM] Please answer Y or N for WARP." >&2
    exit 1
    ;;
esac

if grep -q '^WARP_ENABLED=' "$ENV_FILE"; then
  sed -i "s/^WARP_ENABLED=.*/WARP_ENABLED=$([ "$CHOICE" = "n" ] || [ "$CHOICE" = "N" ] || [ "$CHOICE" = "no" ] || [ "$CHOICE" = "NO" ] && printf 0 || printf 1)/" "$ENV_FILE"
else
  case "$CHOICE" in n|N|no|NO) printf 'WARP_ENABLED=0\n' >> "$ENV_FILE" ;; *) printf 'WARP_ENABLED=1\n' >> "$ENV_FILE" ;; esac
fi
chmod 600 "$ENV_FILE"
echo "[PN-CAM] WARP profile prepared; private key was not displayed."
