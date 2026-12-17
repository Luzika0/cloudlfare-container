#!/bin/sh
set -eu

REPO="Luzika0/cloudlfare-container"
BRANCH="main"
INSTALL_DIR="/opt/pncam-vps"
COMPOSE_DIR="$INSTALL_DIR/deploy/vps"

say() { printf '\n[PN-CAM] %s\n' "$*"; }
fail() { printf '\n[PN-CAM] ERROR: %s\n' "$*" >&2; exit 1; }

# Ubuntu cloud-init/unattended-upgrades may hold APT locks during first boot.
# Retry lock contention safely; never remove lock files or kill package processes.
apt_run() {
  APT_LOG="$(mktemp)"
  APT_ATTEMPT=1
  while :; do
    if apt-get "$@" >"$APT_LOG" 2>&1; then
      cat "$APT_LOG"
      rm -f "$APT_LOG"
      return 0
    else
      APT_STATUS=$?
    fi
    cat "$APT_LOG"
    if ! grep -Eqi 'Could not get lock|Unable to acquire.*lock|is another process using it' "$APT_LOG"; then
      rm -f "$APT_LOG"
      return "$APT_STATUS"
    fi
    if [ "$APT_ATTEMPT" -ge 60 ]; then
      rm -f "$APT_LOG"
      fail "APT is still locked after 10 minutes. Let Ubuntu's first-boot updates finish, then rerun this installer."
    fi
    say "APT is busy with another system update; waiting 10 seconds before retry ($APT_ATTEMPT/60)..."
    APT_ATTEMPT=$((APT_ATTEMPT + 1))
    sleep 10
  done
}

[ "$(id -u)" -eq 0 ] || fail "Run this installer as root (sudo -i, then run it again)."
[ -r /etc/os-release ] || fail "Cannot identify this Linux distribution."
. /etc/os-release

case "${ID:-}" in
  ubuntu)
    case "${VERSION_ID:-}" in
      22.04|24.04) ;;
      *) fail "Supported Ubuntu versions are 22.04 LTS and 24.04 LTS. Found ${VERSION_ID:-unknown}." ;;
    esac
    say "Installing Docker prerequisites for Ubuntu ${VERSION_ID}..."
    apt_run -o DPkg::Lock::Timeout=600 update
    DEBIAN_FRONTEND=noninteractive apt_run -o DPkg::Lock::Timeout=600 install -y ca-certificates curl tar python3
    if ! command -v docker >/dev/null 2>&1; then
      curl -fsSL https://get.docker.com | sh
    fi
    systemctl enable --now docker
    ;;
  alpine)
    case "$(cut -d. -f1,2 /etc/alpine-release)" in
      3.25) ;;
      *) fail "Supported Alpine version is 3.25. Found $(cat /etc/alpine-release)." ;;
    esac
    say "Installing Docker and Compose for Alpine 3.25..."
    apk add --no-cache ca-certificates curl tar python3 docker docker-openrc docker-cli-compose
    rc-update add docker default
    rc-service docker start || rc-service docker status
    ;;
  *)
    fail "Supported operating systems: Ubuntu 22.04/24.04 LTS or Alpine 3.25. Found ${ID:-unknown}."
    ;;
esac

command -v docker >/dev/null 2>&1 || fail "Docker CLI was not installed."
docker compose version >/dev/null 2>&1 || fail "Docker Compose plugin is unavailable. Check Docker installation."
command -v python3 >/dev/null 2>&1 || fail "Python 3 is required for the Cloudflare DNS setup step."

say "Cloudflare DNS setup (DNS-only / grey cloud)."
printf 'Create an API token with Zone:Read, DNS:Read, and DNS:Edit permissions.\n'
printf 'The token is used only now and is not written to disk.\n'
printf 'Cloudflare API token: '
stty -echo
IFS= read -r CF_API_TOKEN
stty echo
printf '\n'
[ -n "$CF_API_TOKEN" ] || fail "Cloudflare API token is required."
export CF_API_TOKEN

ZONE_DATA="$(python3 - <<'PY'
import json, os, sys, urllib.request
req=urllib.request.Request("https://api.cloudflare.com/client/v4/zones?per_page=50&status=active",
    headers={"Authorization":"Bearer "+os.environ["CF_API_TOKEN"],"Accept":"application/json"})
try:
    with urllib.request.urlopen(req,timeout=25) as r: data=json.loads(r.read())
    if not data.get("success"): raise RuntimeError(json.dumps(data.get("errors",[])))
    zones=data.get("result",[])
    if not zones: raise RuntimeError("No active Cloudflare zones found for this API token.")
    for z in zones: print(z["id"]+"|"+z["name"])
except Exception as e:
    print("Cloudflare zone lookup failed: "+str(e),file=sys.stderr)
    sys.exit(1)
PY
)" || fail "Could not retrieve Cloudflare zones. Check token permissions."

printf '\n'
printf '%s\n' 'Available Cloudflare zones:'
printf '%s\n' "$ZONE_DATA" | awk -F '|' '{ printf "%d) %s\n", NR, $2 }'
printf '%s' 'Choose zone number: '
IFS= read -r ZONE_CHOICE
case "$ZONE_CHOICE" in ''|*[!0-9]*) fail "Enter a valid zone number." ;; esac
SELECTED_ZONE="$(printf '%s\n' "$ZONE_DATA" | sed -n "${ZONE_CHOICE}p")"
ZONE_ID="${SELECTED_ZONE%%|*}"
ZONE_NAME="${SELECTED_ZONE#*|}"
[ -n "$ZONE_ID" ] && [ -n "$ZONE_NAME" ] || fail "Invalid zone selection."

printf '\n'
printf 'VPN hostname (e.g. vpn.%s, or @ for root): ' "$ZONE_NAME"
IFS= read -r VPN_HOST
[ -n "$VPN_HOST" ] || fail "VPN hostname is required."
export CF_ZONE_ID="$ZONE_ID" CF_ZONE_NAME="$ZONE_NAME" CF_VPN_HOST="$VPN_HOST"
DNS_RESULT="$(python3 - <<'PY'
import json, os, re, sys, urllib.request, urllib.error, urllib.parse, ipaddress
token=os.environ["CF_API_TOKEN"]
zone_id=os.environ["CF_ZONE_ID"]
suffix=os.environ["CF_ZONE_NAME"]
host=os.environ["CF_VPN_HOST"].strip().lower().rstrip(".")
if host=="@": host=suffix
elif "." not in host: host=host+"."+suffix
if host!=suffix and not host.endswith("."+suffix):
    raise SystemExit("Hostname must be inside the selected Cloudflare zone "+suffix)
if len(host)>253 or any(not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", p) for p in host.split(".")):
    raise SystemExit("Invalid DNS hostname.")
base="https://api.cloudflare.com/client/v4"
def call(method,path,payload=None):
    data=None if payload is None else json.dumps(payload).encode()
    req=urllib.request.Request(base+path,data=data,method=method,
      headers={"Authorization":"Bearer "+token,"Content-Type":"application/json","Accept":"application/json"})
    try:
        with urllib.request.urlopen(req,timeout=25) as r: result=json.loads(r.read())
    except urllib.error.HTTPError as e:
        raise RuntimeError("Cloudflare API HTTP %s: %s"%(e.code,e.read().decode("utf-8","replace")[:500]))
    if not result.get("success"): raise RuntimeError("Cloudflare API error: "+json.dumps(result.get("errors",[])))
    return result
try:
    with urllib.request.urlopen("https://api.ipify.org",timeout=15) as r: ip=r.read().decode().strip()
    ipaddress.IPv4Address(ip)
    query=urllib.parse.urlencode({"name":host,"per_page":100})
    records=call("GET","/zones/%s/dns_records?%s"%(zone_id,query))["result"]
    if any(item.get("type")=="CNAME" for item in records):
        raise RuntimeError("A CNAME record already exists for this hostname. Remove it or choose another hostname.")
    a_records=[item for item in records if item.get("type")=="A"]
    body={"type":"A","name":host,"content":ip,"ttl":1,"proxied":False}
    if a_records:
        for existing in a_records:
            rec=call("PUT","/zones/%s/dns_records/%s"%(zone_id,existing["id"]),body)["result"]
        action="updated"
    else:
        rec=call("POST","/zones/%s/dns_records"%zone_id,body)["result"]
        action="created"
    if rec.get("proxied") is not False: raise RuntimeError("Cloudflare did not confirm DNS-only mode.")
    print("%s|%s|%s"%(host,ip,action))
except Exception as e:
    print("Cloudflare DNS update failed: "+str(e),file=sys.stderr)
    sys.exit(1)
PY
)" || fail "Cloudflare DNS configuration failed. Verify token permissions and hostname."
unset CF_API_TOKEN CF_ZONE_ID CF_ZONE_NAME CF_VPN_HOST
unset CF_API_TOKEN
DOMAIN="$(printf '%s' "$DNS_RESULT" | cut -d'|' -f1)"
VPS_IP="$(printf '%s' "$DNS_RESULT" | cut -d'|' -f2)"
DNS_ACTION="$(printf '%s' "$DNS_RESULT" | cut -d'|' -f3)"
[ -n "$DOMAIN" ] && [ -n "$VPS_IP" ] || fail "Could not read Cloudflare DNS result."
say "DNS record $DNS_ACTION: $DOMAIN -> $VPS_IP (DNS-only)."

if [ -e "$INSTALL_DIR" ]; then
  say "Existing installation found at $INSTALL_DIR."
  if [ -f "$COMPOSE_DIR/.env" ]; then
    printf 'Keep existing .env and update application files? [y/N] '
    read -r answer
    [ "$answer" = "y" ] || [ "$answer" = "Y" ] || fail "Installation cancelled; existing files were not changed."
  fi
fi
mkdir -p "$INSTALL_DIR"
TMP_WORKDIR="$(mktemp -d)"
TMP_ARCHIVE="$TMP_WORKDIR/source.tar.gz"
PRESERVE_COMPOSE=0
PRESERVE_CADDYFILE=0
trap 'rm -rf "$TMP_WORKDIR"' EXIT HUP INT TERM

# Existing VPS deployments may contain local Compose services and Caddy
# configuration (for example DNS cache or WARP). Preserve those files while
# refreshing the application source from the main branch.
if [ -f "$COMPOSE_DIR/docker-compose.yml" ]; then
  cp -p "$COMPOSE_DIR/docker-compose.yml" "$TMP_WORKDIR/docker-compose.yml"
  PRESERVE_COMPOSE=1
fi
if [ -f "$COMPOSE_DIR/Caddyfile" ]; then
  cp -p "$COMPOSE_DIR/Caddyfile" "$TMP_WORKDIR/Caddyfile"
  PRESERVE_CADDYFILE=1
fi

say "Downloading VPS deployment from GitHub branch $BRANCH..."
curl -fsSL "https://codeload.github.com/$REPO/tar.gz/refs/heads/$BRANCH" -o "$TMP_ARCHIVE"
tar -xzf "$TMP_ARCHIVE" --strip-components=1 -C "$INSTALL_DIR"

if [ "$PRESERVE_COMPOSE" -eq 1 ]; then
  cp -p "$TMP_WORKDIR/docker-compose.yml" "$COMPOSE_DIR/docker-compose.yml"
  # Never let an older local installer silently move the VPN back to :latest.
  sed -i 's|image: ghcr.io/luzika0/pncam-vless:latest|image: ghcr.io/luzika0/pncam-vless:aeed8706640198adab58001366bb5ac940dcd133|' "$COMPOSE_DIR/docker-compose.yml"
  say "Preserved existing Docker Compose topology and pinned VPN image."
fi
if [ "$PRESERVE_CADDYFILE" -eq 1 ]; then
  cp -p "$TMP_WORKDIR/Caddyfile" "$COMPOSE_DIR/Caddyfile"
  say "Preserved existing Caddyfile."
fi

mkdir -p "$COMPOSE_DIR"
if [ ! -f "$COMPOSE_DIR/.env" ]; then
  BOOTSTRAP_UUID="$(python3 -c 'import uuid; print(uuid.uuid4())')"
  SETUP_TOKEN="$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')"
  printf 'DOMAIN=%s\nVPN_ADDRESS=104.18.36.89\nACME_EMAIL=\nBOOTSTRAP_UUID=%s\nSETUP_TOKEN=%s\nVPN_CPUS=1\nVPN_MEMORY_LIMIT=512m\nPNCAM_SERVER_MAX_CONNECTIONS=3200\nPNCAM_SERVER_MAX_TLS_HANDSHAKES=3200\nPNCAM_SERVER_MAX_CONNECTIONS_PER_IP=40\nPNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS=10\n' "$DOMAIN" "$BOOTSTRAP_UUID" "$SETUP_TOKEN" > "$COMPOSE_DIR/.env"
else
  if ! grep -q '^DOMAIN=' "$COMPOSE_DIR/.env"; then printf '\nDOMAIN=%s\n' "$DOMAIN" >> "$COMPOSE_DIR/.env"; fi
  sed -i "s/^DOMAIN=.*/DOMAIN=$DOMAIN/" "$COMPOSE_DIR/.env"
  if ! grep -q '^VPN_ADDRESS=' "$COMPOSE_DIR/.env"; then printf 'VPN_ADDRESS=104.18.36.89\n' >> "$COMPOSE_DIR/.env"; fi
  if ! grep -q '^BOOTSTRAP_UUID=' "$COMPOSE_DIR/.env" || [ -z "$(sed -n 's/^BOOTSTRAP_UUID=//p' "$COMPOSE_DIR/.env")" ]; then
    BOOTSTRAP_UUID="$(python3 -c 'import uuid; print(uuid.uuid4())')"
    sed -i '/^BOOTSTRAP_UUID=/d' "$COMPOSE_DIR/.env"
    printf 'BOOTSTRAP_UUID=%s\n' "$BOOTSTRAP_UUID" >> "$COMPOSE_DIR/.env"
  fi
  if ! grep -q '^SETUP_TOKEN=' "$COMPOSE_DIR/.env" || [ -z "$(sed -n 's/^SETUP_TOKEN=//p' "$COMPOSE_DIR/.env")" ]; then
    SETUP_TOKEN="$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')"
    sed -i '/^SETUP_TOKEN=/d' "$COMPOSE_DIR/.env"
    printf 'SETUP_TOKEN=%s\n' "$SETUP_TOKEN" >> "$COMPOSE_DIR/.env"
  fi
fi
# Upgrade only values written by older installer defaults; preserve explicit user tuning.
set_resource_default() {
  key="$1"; old="$2"; new="$3"
  if grep -q "^$key=" "$COMPOSE_DIR/.env"; then
    current="$(sed -n "s/^$key=//p" "$COMPOSE_DIR/.env" | tail -n 1)"
    if [ "$current" = "$old" ]; then
      sed -i "s|^$key=.*|$key=$new|" "$COMPOSE_DIR/.env"
    fi
  else
    printf '%s=%s\n' "$key" "$new" >> "$COMPOSE_DIR/.env"
  fi
}
set_resource_default VPN_CPUS 0.5 1
set_resource_default VPN_MEMORY_LIMIT 128m 512m
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS 128 3200
set_resource_default PNCAM_SERVER_MAX_TLS_HANDSHAKES 8 3200
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS_PER_IP 16 40
set_resource_default PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS 25 10
chmod 600 "$COMPOSE_DIR/.env"

say "Validating Docker Compose configuration..."
cd "$COMPOSE_DIR"
docker compose config -q || fail "Docker Compose configuration validation failed."

say "Pulling the prebuilt Rust VPN image from GitHub Container Registry..."
docker compose pull vpn || fail "Could not pull the prebuilt VPN image. Check that the GitHub Actions image build completed and the GHCR package is public."

say "Building the small admin image and starting all services..."
docker compose up -d --build || fail "Compose startup failed. Check: cd $COMPOSE_DIR && docker compose logs"

say "Waiting for the admin health check, VPN container, and Caddy to become ready..."
READY=0
ATTEMPT=1
while [ "$ATTEMPT" -le 60 ]; do
  ADMIN_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-admin 2>/dev/null || true)"
  VPN_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vless 2>/dev/null || true)"
  CADDY_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vps-caddy 2>/dev/null || true)"
  if [ "$ADMIN_STATE" = "healthy" ] && [ "$VPN_STATE" = "running" ] && [ "$CADDY_STATE" = "running" ]; then
    READY=1
    break
  fi
  say "Waiting ($ATTEMPT/60): admin=$ADMIN_STATE vpn=$VPN_STATE caddy=$CADDY_STATE"
  sleep 3
  ATTEMPT=$((ATTEMPT + 1))
done

if [ "$READY" -ne 1 ]; then
  docker compose ps || true
  docker compose logs --tail=80 admin vpn docker-proxy caddy || true
  fail "Services did not become ready within 180 seconds. Review the logs above, fix the reported issue, then run: docker compose up -d --build"
fi

ADMIN_CONFIGURED="$(docker compose exec -T admin python -c 'import sqlite3; c=sqlite3.connect("/data/pncam.sqlite3"); print("yes" if c.execute("SELECT 1 FROM admin WHERE id=1").fetchone() else "no")' 2>/dev/null)" || fail "Could not verify first-run administrator setup state."

say "Installation successful. All Compose services are running."
printf '\nDomain:       https://%s\n' "$DOMAIN"
printf 'Admin panel:  https://%s/admin\n' "$DOMAIN"
printf 'Setup page:   https://%s/admin\n' "$DOMAIN"
printf 'VLESS:        %s:443 (TLS + WebSocket /ws)\n' "$DOMAIN"
if [ "$ADMIN_CONFIGURED" = "no" ]; then
  printf '\nFIRST-RUN ADMIN SETUP\n'
  printf 'Open the setup page above, paste this one-time setup token, then create an admin password (minimum 12 characters).\n'
  printf 'One-time setup token: %s\n' "$(sed -n 's/^SETUP_TOKEN=//p' "$COMPOSE_DIR/.env")"
else
  printf '\nAdministrator is already configured. Open the admin panel and sign in with your existing password.\n'
  printf 'The first-run setup token is not displayed again.\n'
fi
printf "\nCaddy will finish obtaining/renewing the public Let's Encrypt certificate automatically. If HTTPS is not ready immediately, wait for DNS propagation and check: docker compose logs -f caddy\n"
printf 'Compose directory: %s\n' "$COMPOSE_DIR"
printf '\nUseful commands:\n  cd %s\n  docker compose ps\n  docker compose logs -f\n' "$COMPOSE_DIR"
