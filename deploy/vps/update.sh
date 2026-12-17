#!/bin/sh
set -eu

REPO="Luzika0/cloudlfare-container"
BRANCH="${PNCAM_BRANCH:-main}"
INSTALL_DIR="/opt/pncam-vps"
COMPOSE_DIR="$INSTALL_DIR/deploy/vps"

say() { printf '\n[PN-CAM] %s\n' "$*"; }
fail() { printf '\n[PN-CAM] ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail "Run as root."
[ -f "$COMPOSE_DIR/.env" ] || fail "Existing deployment .env was not found. This updater is only for an existing installation."
[ -f "$COMPOSE_DIR/Caddyfile" ] || fail "Existing Caddyfile is missing."
[ -s "$COMPOSE_DIR/warp/wg0.conf" ] || fail "Mandatory WARP profile is missing. Update blocked."
command -v docker >/dev/null 2>&1 || fail "Docker is not installed."
docker compose version >/dev/null 2>&1 || fail "Docker Compose is unavailable."
command -v curl >/dev/null 2>&1 || fail "curl is unavailable."
command -v tar >/dev/null 2>&1 || fail "tar is unavailable."
command -v python3 >/dev/null 2>&1 || fail "Python 3 is required for dual-stack profile validation."
command -v modprobe >/dev/null 2>&1 || fail "modprobe is required for the mandatory WARP wrapper."
[ -c /dev/net/tun ] || fail "/dev/net/tun is unavailable. Update blocked."
modprobe wireguard >/dev/null 2>&1 || fail "Host WireGuard support is unavailable. Update blocked."

say "Checking the existing WARP profile..."
grep -Eq '^[[:space:]]*PrivateKey[[:space:]]*=' "$COMPOSE_DIR/warp/wg0.conf" || fail "WARP profile is missing PrivateKey."
grep -Eq '^[[:space:]]*Address[[:space:]]*=' "$COMPOSE_DIR/warp/wg0.conf" || fail "WARP profile is missing Address."
grep -Eq '^[[:space:]]*\[Peer\][[:space:]]*$' "$COMPOSE_DIR/warp/wg0.conf" || fail "WARP profile is missing [Peer]."
grep -Eq '^[[:space:]]*PublicKey[[:space:]]*=' "$COMPOSE_DIR/warp/wg0.conf" || fail "WARP profile is missing Peer PublicKey."
grep -Eq '^[[:space:]]*Endpoint[[:space:]]*=' "$COMPOSE_DIR/warp/wg0.conf" || fail "WARP profile is missing Peer Endpoint."

chmod 0600 "$COMPOSE_DIR/.env" "$COMPOSE_DIR/warp/wg0.conf"

umask 077
BACKUP_ROOT="/root/pncam-vps-backups"
mkdir -p "$BACKUP_ROOT"
chmod 0700 "$BACKUP_ROOT"
BACKUP_DIR="$(mktemp -d "$BACKUP_ROOT/update.XXXXXX")"
say "Backing up deployment configuration and secrets to $BACKUP_DIR..."
cp -a "$COMPOSE_DIR" "$BACKUP_DIR/deploy-vps"
tar -czf "$BACKUP_DIR/deploy-vps-before-update.tar.gz" -C "$BACKUP_DIR" deploy-vps
chmod 0600 "$BACKUP_DIR/deploy-vps-before-update.tar.gz"

WORK="$(mktemp -d)"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT HUP INT TERM

say "Downloading repository branch $BRANCH..."
curl -fsSL "https://codeload.github.com/$REPO/tar.gz/refs/heads/$BRANCH" -o "$WORK/repo.tar.gz"
mkdir -p "$WORK/source"
tar -xzf "$WORK/repo.tar.gz" --strip-components=1 -C "$WORK/source"
[ -f "$WORK/source/deploy/vps/docker-compose.yml" ] || fail "Downloaded repository does not contain the VPS Compose file."
[ -f "$WORK/source/deploy/vps/warp/Dockerfile" ] || fail "Downloaded repository does not contain the WARP wrapper."

say "Updating application files while preserving local secrets and persistent data..."
cp -a "$WORK/source/deploy/vps/." "$COMPOSE_DIR/"
cp -p "$BACKUP_DIR/deploy-vps/.env" "$COMPOSE_DIR/.env"
cp -p "$BACKUP_DIR/deploy-vps/Caddyfile" "$COMPOSE_DIR/Caddyfile"
# Migrate the previous DNS-only Caddy template away from spoofable CF-Connecting-IP.
python3 - "$COMPOSE_DIR/Caddyfile" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
content = path.read_text(encoding="utf-8")
content = content.replace(
    "# Match the main Worker: forward Cloudflare's original visitor IP, not the proxy TCP peer.",
    "# DNS-only VPS: discard client-supplied forwarding headers and trust the TCP peer.",
)
content = content.replace("{http.request.header.CF-Connecting-IP}", "{remote_host}")
old_admin = (
    "\t@admin path /admin* /api/*\n"
    "\thandle @admin {\n"
    "\t\treverse_proxy admin:8081\n"
    "\t}\n"
)
new_admin = (
    "\t@admin path /admin* /api/*\n"
    "\thandle @admin {\n"
    "\t\treverse_proxy admin:8081 {\n"
    "\t\t\t# DNS-only origin: trust the TCP peer for login rate limiting.\n"
    "\t\t\theader_up -X-Forwarded-For\n"
    "\t\t\theader_up -X-Real-IP\n"
    "\t\t\theader_up -CF-Connecting-IP\n"
    "\t\t\theader_up X-Forwarded-For {remote_host}\n"
    "\t\t\theader_up X-Real-IP {remote_host}\n"
    "\t\t}\n"
    "\t}\n"
)
content = content.replace(old_admin, new_admin)
old_websocket = (
    "\t@websocket path /ws\n"
    "\thandle @websocket {\n"
    "\t\treverse_proxy admin:8082 {\n"
    "\t\t\t# DNS-only VPS: discard client-supplied forwarding headers and trust the TCP peer.\n"
    "\t\t\theader_up X-PNCAM-Client-IP {remote_host}\n"
    "\t\t\theader_up X-Real-IP {remote_host}\n"
    "\t\t}\n"
    "\t}\n"
)
new_websocket = (
    "\t@websocket path /ws\n"
    "\thandle @websocket {\n"
    "\t\treverse_proxy admin:8082 {\n"
    "\t\t\t# DNS-only VPS: trust only Caddy's TCP peer address.\n"
    "\t\t\theader_up -CF-Connecting-IP\n"
    "\t\t\theader_up -X-PNCAM-Client-IP\n"
    "\t\t\theader_up -X-Real-IP\n"
    "\t\t\theader_up X-PNCAM-Client-IP {remote_host}\n"
    "\t\t\theader_up X-Real-IP {remote_host}\n"
    "\t\t}\n"
    "\t}\n"
)
content = content.replace(old_websocket, new_websocket)
path.write_text(content, encoding="utf-8")
PY
mkdir -p "$COMPOSE_DIR/warp"
cp -p "$BACKUP_DIR/deploy-vps/warp/wg0.conf" "$COMPOSE_DIR/warp/wg0.conf"
chmod 0600 "$COMPOSE_DIR/.env" "$COMPOSE_DIR/warp/wg0.conf"

# Normalize the existing profile before any service is restarted.
# Prefer the active deployment identity; fall back only to saved local profiles.
PROFILE_NORMALIZED="$WORK/wg0-dualstack.conf"
PROFILE_READY=0
if python3 "$COMPOSE_DIR/warp/prepare-profile.py" "$COMPOSE_DIR/warp/wg0.conf" "$PROFILE_NORMALIZED"; then
  PROFILE_READY=1
else
  for candidate in /root/warp-setup/wgcf-profile.conf /root/warp-setup/wg0.conf; do
    if [ -r "$candidate" ] && python3 "$COMPOSE_DIR/warp/prepare-profile.py" "$candidate" "$PROFILE_NORMALIZED"; then
      say "Using a saved dual-stack WARP profile from $candidate."
      PROFILE_READY=1
      break
    fi
  done
fi
[ "$PROFILE_READY" -eq 1 ] || fail "No dual-stack WARP profile is available. Update blocked before container recreation. Provide a profile with IPv4 + IPv6 addresses and 0.0.0.0/0 + ::/0, or regenerate one from the existing /root/warp-setup/wgcf-account.toml using the installer."
install -m 0600 "$PROFILE_NORMALIZED" "$COMPOSE_DIR/warp/wg0.conf"
grep -Eq '^[[:space:]]*PrivateKey[[:space:]]*=' "$COMPOSE_DIR/warp/wg0.conf" || fail "Prepared WARP profile is missing PrivateKey."
grep -Eq '^[[:space:]]*\[Peer\][[:space:]]*sed -i '/^WARP_ENABLED=/d' "$COMPOSE_DIR/.env"
chmod 0600 "$COMPOSE_DIR/.env" "$COMPOSE_DIR/warp/wg0.conf"

cd "$COMPOSE_DIR"
say "Validating Docker Compose configuration..."
docker compose config -q || fail "Compose validation failed. No containers have been recreated. Backup: $BACKUP_DIR"
SERVICES="$(docker compose config --services)"
for required in warp dns-cache vpn admin docker-proxy caddy; do
  printf '%s\n' "$SERVICES" | grep -Fxq "$required" || fail "Compose is missing required service: $required."
done

say "Pulling the latest Rust VLESS image..."
docker compose pull vpn || fail "Could not pull the latest Rust VLESS image. Backup: $BACKUP_DIR"

say "Building and updating application services. Named persistent volumes will be retained..."
if ! docker compose up -d --build --remove-orphans; then
  docker compose ps || true
  docker compose logs --tail=100 warp vpn admin dns-cache docker-proxy caddy || true
  fail "Compose update failed. Named volumes were not deleted. Configuration backup: $BACKUP_DIR"
fi

# A bind-mounted WireGuard file changing does not itself recreate the namespace.
# Recreate both services so wg0 and the VPN's shared namespace use the new profile.
say "Recreating WARP and VPN together to apply the dual-stack namespace..."
if ! docker compose up -d --force-recreate warp vpn; then
  docker compose ps || true
  docker compose logs --tail=100 warp vpn || true
  fail "WARP/VPN recreation failed. Named volumes were retained. Configuration backup: $BACKUP_DIR"
fi
if ! docker compose up -d --force-recreate caddy; then
  docker compose ps || true
  docker compose logs --tail=100 caddy || true
  fail "Caddy recreation failed. Named volumes were retained. Configuration backup: $BACKUP_DIR"
fi

say "Waiting for Admin, DNS cache, WARP, VLESS, and Caddy..."
READY=0
ATTEMPT=1
while [ "$ATTEMPT" -le 60 ]; do
  ADMIN_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-admin 2>/dev/null || true)"
  DNS_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-dns-cache 2>/dev/null || true)"
  WARP_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-warp 2>/dev/null || true)"
  VPN_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vless 2>/dev/null || true)"
  CADDY_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vps-caddy 2>/dev/null || true)"
  if [ "$ADMIN_STATE" = "healthy" ] && [ "$DNS_STATE" = "healthy" ] && [ "$WARP_STATE" = "healthy" ] && [ "$VPN_STATE" = "running" ] && [ "$CADDY_STATE" = "running" ]; then
    READY=1
    break
  fi
  say "Waiting ($ATTEMPT/60): admin=$ADMIN_STATE dns=$DNS_STATE warp=$WARP_STATE vpn=$VPN_STATE caddy=$CADDY_STATE"
  sleep 3
  ATTEMPT=$((ATTEMPT + 1))
done

if [ "$READY" -ne 1 ]; then
  docker compose ps || true
  docker compose logs --tail=100 warp vpn admin dns-cache docker-proxy caddy || true
  fail "Services did not become ready. Backup retained at $BACKUP_DIR. Do not run docker compose down -v."
fi

docker exec pncam-vps-warp /usr/local/bin/warp-healthcheck || fail "WARP egress verification failed. Backup retained at $BACKUP_DIR."
say "Update successful. Mandatory WARP is healthy, VLESS is running, and persistent volumes were preserved."
printf 'Backup: %s\n' "$BACKUP_DIR"
printf 'Status: cd %s && docker compose ps\n' "$COMPOSE_DIR"
 "$COMPOSE_DIR/warp/wg0.conf" || fail "Prepared WARP profile is missing [Peer]."
grep -Eq '^[[:space:]]*PublicKey[[:space:]]*=' "$COMPOSE_DIR/warp/wg0.conf" || fail "Prepared WARP profile is missing Peer PublicKey."
grep -Eq '^[[:space:]]*Endpoint[[:space:]]*=' "$COMPOSE_DIR/warp/wg0.conf" || fail "Prepared WARP profile is missing Peer Endpoint."
# Remove the obsolete setting from old .env files; WARP has no direct-egress mode.
sed -i '/^WARP_ENABLED=/d' "$COMPOSE_DIR/.env"
chmod 0600 "$COMPOSE_DIR/.env" "$COMPOSE_DIR/warp/wg0.conf"

cd "$COMPOSE_DIR"
say "Validating Docker Compose configuration..."
docker compose config -q || fail "Compose validation failed. No containers have been recreated. Backup: $BACKUP_DIR"

say "Pulling the latest Rust VLESS image..."
docker compose pull vpn || fail "Could not pull the latest Rust VLESS image. Backup: $BACKUP_DIR"

say "Building and updating application services. Named persistent volumes will be retained..."
if ! docker compose up -d --build --remove-orphans; then
  docker compose ps || true
  docker compose logs --tail=100 warp vpn admin dns-cache docker-proxy caddy || true
  fail "Compose update failed. Named volumes were not deleted. Configuration backup: $BACKUP_DIR"
fi

# A bind-mounted WireGuard file changing does not itself recreate the namespace.
# Recreate both services so wg0 and the VPN's shared namespace use the new profile.
say "Recreating WARP and VPN together to apply the dual-stack namespace..."
if ! docker compose up -d --force-recreate warp vpn; then
  docker compose ps || true
  docker compose logs --tail=100 warp vpn || true
  fail "WARP/VPN recreation failed. Named volumes were retained. Configuration backup: $BACKUP_DIR"
fi

say "Waiting for Admin, DNS cache, WARP, VLESS, and Caddy..."
READY=0
ATTEMPT=1
while [ "$ATTEMPT" -le 60 ]; do
  ADMIN_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-admin 2>/dev/null || true)"
  DNS_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-dns-cache 2>/dev/null || true)"
  WARP_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-warp 2>/dev/null || true)"
  VPN_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vless 2>/dev/null || true)"
  CADDY_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vps-caddy 2>/dev/null || true)"
  if [ "$ADMIN_STATE" = "healthy" ] && [ "$DNS_STATE" = "healthy" ] && [ "$WARP_STATE" = "healthy" ] && [ "$VPN_STATE" = "running" ] && [ "$CADDY_STATE" = "running" ]; then
    READY=1
    break
  fi
  say "Waiting ($ATTEMPT/60): admin=$ADMIN_STATE dns=$DNS_STATE warp=$WARP_STATE vpn=$VPN_STATE caddy=$CADDY_STATE"
  sleep 3
  ATTEMPT=$((ATTEMPT + 1))
done

if [ "$READY" -ne 1 ]; then
  docker compose ps || true
  docker compose logs --tail=100 warp vpn admin dns-cache docker-proxy caddy || true
  fail "Services did not become ready. Backup retained at $BACKUP_DIR. Do not run docker compose down -v."
fi

docker exec pncam-vps-warp /usr/local/bin/warp-healthcheck || fail "WARP egress verification failed. Backup retained at $BACKUP_DIR."
say "Update successful. Mandatory WARP is healthy, VLESS is running, and persistent volumes were preserved."
printf 'Backup: %s\n' "$BACKUP_DIR"
printf 'Status: cd %s && docker compose ps\n' "$COMPOSE_DIR"
