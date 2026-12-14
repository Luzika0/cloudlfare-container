#!/bin/sh
set -eu

REPO="Luzika0/cloudlfare-container"
BRANCH="vps"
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
TMP_ARCHIVE="$(mktemp)"
trap 'rm -f "$TMP_ARCHIVE"' EXIT HUP INT TERM
say "Downloading VPS deployment from GitHub branch $BRANCH..."
curl -fsSL "https://codeload.github.com/$REPO/tar.gz/refs/heads/$BRANCH" -o "$TMP_ARCHIVE"
tar -xzf "$TMP_ARCHIVE" --strip-components=1 -C "$INSTALL_DIR"

mkdir -p "$COMPOSE_DIR"
if [ ! -f "$COMPOSE_DIR/.env" ]; then
  BOOTSTRAP_UUID="$(python3 -c 'import uuid; print(uuid.uuid4())')"
  SETUP_TOKEN="$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')"
  printf 'DOMAIN=%s\nACME_EMAIL=\nBOOTSTRAP_UUID=%s\nSETUP_TOKEN=%s\nVPN_CPUS=0.5\nVPN_MEMORY_LIMIT=128m\nPNCAM_SERVER_MAX_CONNECTIONS=128\nPNCAM_SERVER_MAX_TLS_HANDSHAKES=8\nPNCAM_SERVER_MAX_CONNECTIONS_PER_IP=16\nPNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS=10\n' "$DOMAIN" "$BOOTSTRAP_UUID" "$SETUP_TOKEN" > "$COMPOSE_DIR/.env"
else
  if ! grep -q '^DOMAIN=' "$COMPOSE_DIR/.env"; then printf '\nDOMAIN=%s\n' "$DOMAIN" >> "$COMPOSE_DIR/.env"; fi
  sed -i "s/^DOMAIN=.*/DOMAIN=$DOMAIN/" "$COMPOSE_DIR/.env"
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
chmod 600 "$COMPOSE_DIR/.env"

say "Validating Docker Compose configuration..."
cd "$COMPOSE_DIR"
docker compose config -q || fail "Docker Compose configuration validation failed."

say "Pulling the prebuilt Rust VPN image from GitHub Container Registry..."
docker compose pull vpn || fail "Could not pull the prebuilt VPN image. Check that the GitHub Actions image build completed and the GHCR package is public."

say "Building the small admin image and starting all services..."
docker compose up -d --build || fail "Compose startup failed. Check: cd $COMPOSE_DIR && docker compose logs"

say "Installation started."
printf '\nDomain:       https://%s\n' "$DOMAIN"
printf 'Admin panel:  https://%s/admin\n' "$DOMAIN"
printf 'VLESS path:   /ws over TLS on TCP 443\n'
printf '\nNext: open the admin panel and create your first administrator password.\n'
printf 'One-time setup token: %s\n' "$(sed -n 's/^SETUP_TOKEN=//p' "$COMPOSE_DIR/.env")"
printf "%s\n" "Caddy will obtain a public Let's Encrypt certificate after DNS has propagated and TCP ports 80/443 are reachable."
printf 'Compose directory: %s\n' "$COMPOSE_DIR"
printf '\nUseful commands:\n  cd %s\n  docker compose ps\n  docker compose logs -f\n' "$COMPOSE_DIR"
