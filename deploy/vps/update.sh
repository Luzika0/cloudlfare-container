#!/bin/sh
set -eu

REPO="Luzika0/cloudlfare-container"
BRANCH="${PNCAM_BRANCH:-main}"
INSTALL_DIR="/opt/pncam-vps"
COMPOSE_DIR="$INSTALL_DIR/deploy/vps"

say() { printf '\n[PN-CAM] %s\n' "$*"; }
fail() { printf '\n[PN-CAM] ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail "Run as root."
[ -f "$COMPOSE_DIR/.env" ] || fail "Existing deployment .env was not found at $COMPOSE_DIR/.env. Use install.sh only for a new installation."
command -v docker >/dev/null 2>&1 || fail "Docker is not installed."
docker compose version >/dev/null 2>&1 || fail "Docker Compose is unavailable."

umask 077
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
BACKUP_ROOT="/root/pncam-vps-backups"
BACKUP_DIR="$BACKUP_ROOT/$STAMP"
mkdir -p "$BACKUP_DIR"
chmod 0700 "$BACKUP_ROOT" "$BACKUP_DIR"

say "Backing up deployment configuration (including secrets) to $BACKUP_DIR..."
mkdir -p "$BACKUP_DIR/deploy"
cp -a "$COMPOSE_DIR" "$BACKUP_DIR/deploy/vps"
chmod 0700 "$BACKUP_DIR/deploy" "$BACKUP_DIR/deploy/vps"
tar -czf "$BACKUP_DIR/deploy-vps-before-update.tar.gz" -C "$BACKUP_DIR" deploy/vps
chmod 0600 "$BACKUP_DIR/deploy-vps-before-update.tar.gz"

WORK="$(mktemp -d)"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT HUP INT TERM

say "Downloading repository branch $BRANCH..."
curl -fsSL "https://codeload.github.com/$REPO/tar.gz/refs/heads/$BRANCH" -o "$WORK/repo.tar.gz"
mkdir -p "$WORK/source"
tar -xzf "$WORK/repo.tar.gz" --strip-components=1 -C "$WORK/source"
[ -f "$WORK/source/deploy/vps/docker-compose.yml" ] || fail "Downloaded repository does not contain the VPS Compose file."

say "Updating application files while retaining .env, Caddyfile, and private WARP profile..."
cp -a "$WORK/source/deploy/vps/." "$COMPOSE_DIR/"
cp -p "$BACKUP_DIR/deploy/vps/.env" "$COMPOSE_DIR/.env"
if [ -f "$BACKUP_DIR/deploy/vps/Caddyfile" ]; then
  cp -p "$BACKUP_DIR/deploy/vps/Caddyfile" "$COMPOSE_DIR/Caddyfile"
fi
if [ -f "$BACKUP_DIR/deploy/vps/warp/wg0.conf" ]; then
  mkdir -p "$COMPOSE_DIR/warp"
  cp -p "$BACKUP_DIR/deploy/vps/warp/wg0.conf" "$COMPOSE_DIR/warp/wg0.conf"
  chmod 0600 "$COMPOSE_DIR/warp/wg0.conf"
fi
chmod 0600 "$COMPOSE_DIR/.env"

say "Verifying the existing mandatory WARP profile..."
[ -s "$COMPOSE_DIR/warp/wg0.conf" ] || fail "The existing WARP profile is missing. No production services were recreated."
grep -Eq '^[[:space:]]*PrivateKey[[:space:]]*=' "$COMPOSE_DIR/warp/wg0.conf" || fail "WARP profile is missing PrivateKey."
grep -Eq '^[[:space:]]*Address[[:space:]]*=' "$COMPOSE_DIR/warp/wg0.conf" || fail "WARP profile is missing Address."
grep -Eq '^[[:space:]]*\[Peer\][[:space:]]*

cd "$COMPOSE_DIR"
say "Validating Compose configuration..."
docker compose config -q || fail "Compose validation failed. Existing containers have not been recreated."

say "Pulling the latest Rust VLESS image..."
docker compose pull vpn || fail "Could not pull the latest Rust VLESS image."

say "Building updated support images and recreating changed services (persistent volumes are retained)..."
docker compose up -d --build --remove-orphans || {
  docker compose ps || true
  docker compose logs --tail=80 warp vpn admin caddy || true
  fail "Compose update failed. Existing named volumes were not deleted. Configuration backup: $BACKUP_DIR"
}

say "Waiting for Admin, WARP, VLESS, and Caddy..."
READY=0
ATTEMPT=1
while [ "$ATTEMPT" -le 60 ]; do
  ADMIN_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-admin 2>/dev/null || true)"
  WARP_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-warp 2>/dev/null || true)"
  VPN_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vless 2>/dev/null || true)"
  CADDY_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vps-caddy 2>/dev/null || true)"
  if [ "$ADMIN_STATE" = "healthy" ] && [ "$WARP_STATE" = "healthy" ] && [ "$VPN_STATE" = "running" ] && [ "$CADDY_STATE" = "running" ]; then
    READY=1
    break
  fi
  say "Waiting ($ATTEMPT/60): admin=$ADMIN_STATE warp=$WARP_STATE vpn=$VPN_STATE caddy=$CADDY_STATE"
  sleep 3
  ATTEMPT=$((ATTEMPT + 1))
done

if [ "$READY" -ne 1 ]; then
  docker compose ps || true
  docker compose logs --tail=100 warp vpn admin caddy || true
  fail "Services did not become ready. Backup retained at $BACKUP_DIR. Do not run docker compose down -v."
fi

docker exec pncam-vps-warp /usr/local/bin/warp-healthcheck || fail "WARP egress verification failed. Backup retained at $BACKUP_DIR."
say "Update successful. WARP is healthy, VLESS is running, and persistent volumes were preserved."
printf 'Backup: %s\n' "$BACKUP_DIR"
printf 'Status: cd %s && docker compose ps\n' "$COMPOSE_DIR"
 "$COMPOSE_DIR/warp/wg0.conf" || fail "WARP profile is missing [Peer]."
grep -Eq '^[[:space:]]*PublicKey[[:space:]]*=' "$COMPOSE_DIR/warp/wg0.conf" || fail "WARP profile is missing Peer PublicKey."
grep -Eq '^[[:space:]]*Endpoint[[:space:]]*=' "$COMPOSE_DIR/warp/wg0.conf" || fail "WARP profile is missing Peer Endpoint."
[ -c /dev/net/tun ] || fail "/dev/net/tun is unavailable; no production services were recreated."
command -v modprobe >/dev/null 2>&1 || fail "modprobe is unavailable; no production services were recreated."
modprobe wireguard >/dev/null 2>&1 || fail "Host WireGuard support is unavailable; no production services were recreated."
if grep -q '^WARP_ENABLED=' "$COMPOSE_DIR/.env"; then
  sed -i 's/^WARP_ENABLED=.*/WARP_ENABLED=1/' "$COMPOSE_DIR/.env"
else
  printf 'WARP_ENABLED=1\n' >> "$COMPOSE_DIR/.env"
fi
chmod 0600 "$COMPOSE_DIR/.env" "$COMPOSE_DIR/warp/wg0.conf"

cd "$COMPOSE_DIR"
say "Validating Compose configuration..."
docker compose config -q || fail "Compose validation failed. Existing containers have not been recreated."

say "Pulling the latest Rust VLESS image..."
docker compose pull vpn || fail "Could not pull the latest Rust VLESS image."

say "Building updated support images and recreating changed services (persistent volumes are retained)..."
docker compose up -d --build --remove-orphans || {
  docker compose ps || true
  docker compose logs --tail=80 warp vpn admin caddy || true
  fail "Compose update failed. Existing named volumes were not deleted. Configuration backup: $BACKUP_DIR"
}

say "Waiting for Admin, WARP, VLESS, and Caddy..."
READY=0
ATTEMPT=1
while [ "$ATTEMPT" -le 60 ]; do
  ADMIN_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-admin 2>/dev/null || true)"
  WARP_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-warp 2>/dev/null || true)"
  VPN_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vless 2>/dev/null || true)"
  CADDY_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vps-caddy 2>/dev/null || true)"
  if [ "$ADMIN_STATE" = "healthy" ] && [ "$WARP_STATE" = "healthy" ] && [ "$VPN_STATE" = "running" ] && [ "$CADDY_STATE" = "running" ]; then
    READY=1
    break
  fi
  say "Waiting ($ATTEMPT/60): admin=$ADMIN_STATE warp=$WARP_STATE vpn=$VPN_STATE caddy=$CADDY_STATE"
  sleep 3
  ATTEMPT=$((ATTEMPT + 1))
done

if [ "$READY" -ne 1 ]; then
  docker compose ps || true
  docker compose logs --tail=100 warp vpn admin caddy || true
  fail "Services did not become ready. Backup retained at $BACKUP_DIR. Do not run docker compose down -v."
fi

docker exec pncam-vps-warp /usr/local/bin/warp-healthcheck || fail "WARP egress verification failed. Backup retained at $BACKUP_DIR."
say "Update successful. WARP is healthy, VLESS is running, and persistent volumes were preserved."
printf 'Backup: %s\n' "$BACKUP_DIR"
printf 'Status: cd %s && docker compose ps\n' "$COMPOSE_DIR"
