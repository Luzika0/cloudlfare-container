#!/bin/sh
set -eu

REPO="Luzika0/cloudlfare-container"
BRANCH="${PNCAM_BRANCH:-feature/vps-only}"
INSTALL_DIR="/opt/pncam-vps"
COMPOSE_DIR="$INSTALL_DIR/deploy/vps"
ADMIN_DIR="$COMPOSE_DIR/admin"

say() { printf '\n[PN-CAM] %s\n' "$*"; }
fail() { printf '\n[PN-CAM] ERROR: %s\n' "$*" >&2; exit 1; }

[ "$BRANCH" = feature/vps-only ] || fail "Expected feature/vps-only"
grep -q ENGINE_UUID_FILE "$COMPOSE_DIR/docker-compose.yml" || fail "Migrate the complete stack first. Admin-only upgrades require matching Compose and Caddy."
[ "$(id -u)" -eq 0 ] || fail "Run as root."
[ -f "$COMPOSE_DIR/docker-compose.yml" ] || fail "Existing Docker Compose file was not found."
[ -f "$COMPOSE_DIR/.env" ] || fail "Existing deployment .env was not found."
[ -d "$ADMIN_DIR" ] || fail "Existing Admin source directory was not found."
command -v docker >/dev/null 2>&1 || fail "Docker is not installed."
docker compose version >/dev/null 2>&1 || fail "Docker Compose is unavailable."
command -v curl >/dev/null 2>&1 || fail "curl is unavailable."
command -v tar >/dev/null 2>&1 || fail "tar is unavailable."

cd "$COMPOSE_DIR"
docker compose config -q || fail "Current Docker Compose configuration is invalid."
OLD_ADMIN_IMAGE_ID="$(docker image inspect pncam-vps-admin:local --format '{{.Id}}' 2>/dev/null || true)"
[ -n "$OLD_ADMIN_IMAGE_ID" ] || fail "Current Admin image is unavailable; refusing update without an image rollback point."

umask 077
BACKUP_ROOT="/root/pncam-vps-backups"
mkdir -p "$BACKUP_ROOT"
chmod 0700 "$BACKUP_ROOT"
BACKUP_DIR="$(mktemp -d "$BACKUP_ROOT/admin-update.XXXXXX")"
say "Backing up Admin source and deployment configuration..."
cp -a "$ADMIN_DIR" "$BACKUP_DIR/admin"
cp -p "$COMPOSE_DIR/.env" "$BACKUP_DIR/deployment.env"
[ ! -f "$COMPOSE_DIR/Caddyfile" ] || cp -p "$COMPOSE_DIR/Caddyfile" "$BACKUP_DIR/Caddyfile"
[ ! -f "$COMPOSE_DIR/warp/wg0.conf" ] || cp -p "$COMPOSE_DIR/warp/wg0.conf" "$BACKUP_DIR/wg0.conf"
printf '%s\n' "$OLD_ADMIN_IMAGE_ID" > "$BACKUP_DIR/old-admin-image-id"
chmod 0600 "$BACKUP_DIR/old-admin-image-id"

docker compose exec -T admin python - backup < database.py > "$BACKUP_DIR/pncam.sqlite3" || fail "Database snapshot failed"
[ -s "$BACKUP_DIR/pncam.sqlite3" ] || fail "Empty database snapshot"
WORK="$(mktemp -d)"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT HUP INT TERM

say "Downloading latest source from branch $BRANCH..."
curl -fsSL "https://codeload.github.com/$REPO/tar.gz/refs/heads/$BRANCH" -o "$WORK/repo.tar.gz"
mkdir -p "$WORK/source"
tar -xzf "$WORK/repo.tar.gz" --strip-components=1 -C "$WORK/source"
[ -f "$WORK/source/deploy/vps/admin/Dockerfile" ] || fail "Downloaded branch does not contain the Admin Dockerfile."
[ -f "$WORK/source/deploy/vps/admin/supervisor.py" ] || fail "Downloaded branch does not contain the Admin supervisor."
SOURCE_SHA="$(git -C "$WORK/source" rev-parse HEAD 2>/dev/null || true)"
[ -n "$SOURCE_SHA" ] || SOURCE_SHA="branch archive (commit SHA unavailable)"

say "Updating Admin application files only..."
rm -rf "$ADMIN_DIR"
mkdir -p "$ADMIN_DIR"
cp -a "$WORK/source/deploy/vps/admin/." "$ADMIN_DIR/"

# The Compose file, .env, Caddy, WARP, DNS cache, VPN image and volumes are not changed.
docker compose config -q || {
  rm -rf "$ADMIN_DIR"
  cp -a "$BACKUP_DIR/admin" "$ADMIN_DIR"
  fail "Compose validation failed. Previous Admin source was restored. Backup: $BACKUP_DIR"
}

say "Building the Admin image..."
if ! docker compose build admin; then
  rm -rf "$ADMIN_DIR"
  cp -a "$BACKUP_DIR/admin" "$ADMIN_DIR"
  fail "Admin image build failed. Running containers were not recreated. Previous source restored. Backup: $BACKUP_DIR"
fi

say "Recreating only the Admin container (no dependent services)..."
if ! docker compose up -d --no-deps admin; then
  say "Admin startup failed; restoring previous Admin source and image..."
  rm -rf "$ADMIN_DIR"
  cp -a "$BACKUP_DIR/admin" "$ADMIN_DIR"
  docker tag "$OLD_ADMIN_IMAGE_ID" pncam-vps-admin:local
  docker compose up -d --no-deps admin || true
  fail "Admin update failed. Rollback was attempted. Check 'docker compose ps' and logs. Backup: $BACKUP_DIR"
fi

say "Waiting for Admin health..."
READY=0
ATTEMPT=1
while [ "$ATTEMPT" -le 60 ]; do
  ADMIN_ID="$(docker compose ps -q admin 2>/dev/null || true)"
  if [ -n "$ADMIN_ID" ]; then
    ADMIN_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$ADMIN_ID" 2>/dev/null || true)"
    if [ "$ADMIN_STATE" = "healthy" ]; then
      READY=1
      break
    fi
  else
    ADMIN_STATE="missing"
  fi
  say "Waiting ($ATTEMPT/60): admin=$ADMIN_STATE"
  sleep 2
  ATTEMPT=$((ATTEMPT + 1))
done

if [ "$READY" -ne 1 ]; then
  say "Admin did not become healthy; rolling back..."
  rm -rf "$ADMIN_DIR"
  cp -a "$BACKUP_DIR/admin" "$ADMIN_DIR"
  docker tag "$OLD_ADMIN_IMAGE_ID" pncam-vps-admin:local
  if docker compose up -d --no-deps admin; then
    say "Previous Admin image and source restored. Verify health and logs."
  else
    say "WARNING: automatic Admin rollback restart failed. Manual recovery is required."
  fi
  docker compose ps admin || true
  docker compose logs --tail=100 admin || true
  fail "Update was not successful. Backup retained at $BACKUP_DIR"
fi

say "Admin update successful."
printf 'Source: %s (%s)\n' "$BRANCH" "$SOURCE_SHA"
printf 'Backup: %s\n' "$BACKUP_DIR"
printf 'Admin status: cd %s && docker compose ps admin\n' "$COMPOSE_DIR"
printf 'Admin logs:   cd %s && docker compose logs --tail=100 admin\n' "$COMPOSE_DIR"
say "Only Admin was rebuilt/recreated. VPN, WARP, Caddy, DNS cache, Compose configuration, secrets and named volumes were left unchanged."
