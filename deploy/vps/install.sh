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

OS_ID="${ID:-unknown}"
OS_VERSION="${VERSION_ID:-unknown}"
OS_LIKE="${ID_LIKE:-}"

# WARP is mandatory: reject unsupported hosts or missing profiles before installing anything.
say "Cloudflare WARP wrapper is required for this installation."
PROFILE_DEFAULT="/root/warp-setup/wg0.conf"
printf 'WireGuard profile path [%s]: ' "$PROFILE_DEFAULT"
IFS= read -r PROFILE_SOURCE
[ -n "$PROFILE_SOURCE" ] || PROFILE_SOURCE="$PROFILE_DEFAULT"
[ -r "$PROFILE_SOURCE" ] || fail "A readable WARP WireGuard profile is required. Generate wgcf wg0.conf first; installation is blocked."
grep -Eq '^[[:space:]]*PrivateKey[[:space:]]*=' "$PROFILE_SOURCE" || fail "WARP profile is missing PrivateKey."
grep -Eq '^[[:space:]]*Address[[:space:]]*=' "$PROFILE_SOURCE" || fail "WARP profile is missing Address."
grep -Eq '^[[:space:]]*\[Peer\][[:space:]]*
install_docker_systemd() {
  command -v systemctl >/dev/null 2>&1 || fail "This distribution requires systemd for Docker service management."
  systemctl enable --now docker
}

case "$OS_ID" in
  ubuntu)
    say "Installing Docker prerequisites for Ubuntu $OS_VERSION..."
    apt_run -o DPkg::Lock::Timeout=600 update
    DEBIAN_FRONTEND=noninteractive apt_run -o DPkg::Lock::Timeout=600 install -y ca-certificates curl tar python3
    curl -fsSL https://get.docker.com | sh
    install_docker_systemd
    ;;
  debian)
    say "Installing Docker prerequisites for Debian $OS_VERSION..."
    apt_run -o DPkg::Lock::Timeout=600 update
    DEBIAN_FRONTEND=noninteractive apt_run -o DPkg::Lock::Timeout=600 install -y ca-certificates curl tar python3
    curl -fsSL https://get.docker.com | sh
    install_docker_systemd
    ;;
  almalinux|rocky|rhel|ol|oracle)
    say "Installing Docker on ${PRETTY_NAME:-$OS_ID}..."
    if command -v dnf >/dev/null 2>&1; then
      dnf -y install ca-certificates curl tar python3
    elif command -v yum >/dev/null 2>&1; then
      yum -y install ca-certificates curl tar python3
    else
      fail "Neither dnf nor yum is available."
    fi
    curl -fsSL https://get.docker.com | sh
    install_docker_systemd
    ;;
  centos)
    case "${PRETTY_NAME:-}" in *"Stream"*) ;; *) fail "CentOS Stream is supported; classic CentOS is not in the supported list." ;; esac
    say "Installing Docker on $PRETTY_NAME..."
    dnf -y install ca-certificates curl tar python3
    curl -fsSL https://get.docker.com | sh
    install_docker_systemd
    ;;
  fedora)
    say "Installing Docker on Fedora $OS_VERSION..."
    dnf -y install ca-certificates curl tar python3
    curl -fsSL https://get.docker.com | sh
    install_docker_systemd
    ;;
  alpine)
    say "Installing Docker and Compose on Alpine Linux..."
    apk add --no-cache ca-certificates curl tar python3 docker docker-openrc docker-cli-compose
    rc-update add docker default
    rc-service docker start || rc-service docker status
    ;;
  arch|archarm|manjaro)
    say "Installing Docker and Compose on ${PRETTY_NAME:-$OS_ID}..."
    pacman -Sy --noconfirm --needed ca-certificates curl tar python docker docker-compose
    install_docker_systemd
    ;;
  opensuse*|opensuse-tumbleweed|opensuse-leap|sles)
    say "Installing Docker and Compose on $PRETTY_NAME..."
    zypper --non-interactive refresh
    zypper --non-interactive install -y ca-certificates curl tar python3 docker docker-compose
    install_docker_systemd
    ;;
  *)
    case " $OS_LIKE " in
      *" debian "*) fail "Debian-derived distribution '$OS_ID' is not explicitly supported. Use Ubuntu or Debian." ;;
      *" rhel "*) fail "RHEL-derived distribution '$OS_ID' is not explicitly supported. Use AlmaLinux, Rocky Linux, Oracle Linux, or CentOS Stream." ;;
      *) fail "Unsupported Linux distribution: $OS_ID ($OS_VERSION). Supported: Ubuntu, Debian, AlmaLinux, Rocky, CentOS Stream, Fedora, Oracle Linux, Alpine, Arch, and openSUSE." ;;
    esac
    ;;
esac

command -v docker >/dev/null 2>&1 || fail "Docker CLI was not installed."
docker compose version >/dev/null 2>&1 || fail "Docker Compose plugin is unavailable. Check Docker installation."
command -v python3 >/dev/null 2>&1 || fail "Python 3 is required for the Cloudflare DNS setup step."

# Persist BBR + fair queueing when the running kernel provides BBR.
# This is a host TCP setting; it does not change VLESS or Docker service limits.
configure_tcp_bbr() {
  if ! command -v modprobe >/dev/null 2>&1; then
    say "modprobe is unavailable; keeping the host TCP congestion settings unchanged."
    return 0
  fi
  modprobe tcp_bbr >/dev/null 2>&1 || true
  if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | tr ' ' '\n' | grep -qx bbr; then
    say "This kernel does not expose TCP BBR; keeping existing TCP settings."
    return 0
  fi
  mkdir -p /etc/sysctl.d /etc/modules-load.d
  printf 'tcp_bbr\n' > /etc/modules-load.d/pncam-bbr.conf
  cat > /etc/sysctl.d/99-pncam-network.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
  if command -v sysctl >/dev/null 2>&1; then
    sysctl -w net.core.default_qdisc=fq >/dev/null
    sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null
    say "Enabled TCP BBR + fq and saved the settings across reboots."
  else
    say "BBR is available, but sysctl is missing; saved settings for a later boot."
  fi
}

configure_tcp_bbr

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
  printf 'DOMAIN=%s\nVPN_ADDRESS=104.18.36.89\nACME_EMAIL=\nBOOTSTRAP_UUID=%s\nSETUP_TOKEN=%s\nVPN_CPUS=1\nVPN_MEMORY_LIMIT=512m\nPNCAM_SERVER_MAX_CONNECTIONS=3200\nPNCAM_SERVER_MAX_TLS_HANDSHAKES=6\nPNCAM_SERVER_MAX_CONNECTIONS_PER_IP=3200\nPNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS=10\n' "$DOMAIN" "$BOOTSTRAP_UUID" "$SETUP_TOKEN" > "$COMPOSE_DIR/.env"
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
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS 512 3200
set_resource_default PNCAM_SERVER_MAX_TLS_HANDSHAKES 8 6
set_resource_default PNCAM_SERVER_MAX_TLS_HANDSHAKES 256 6
set_resource_default PNCAM_SERVER_MAX_TLS_HANDSHAKES 32 6
set_resource_default PNCAM_SERVER_MAX_TLS_HANDSHAKES 2 6
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS_PER_IP 16 3200
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS_PER_IP 40 3200
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS_PER_IP 42 3200
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS_PER_IP 60 3200
set_resource_default PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS 25 10
chmod 600 "$COMPOSE_DIR/.env"

# Import and sanitize the mandatory IPv4-only WARP profile.
mkdir -p "$COMPOSE_DIR/warp"
WARP_TARGET="$COMPOSE_DIR/warp/wg0.conf"
[ ! -d "$WARP_TARGET" ] || rmdir "$WARP_TARGET" 2>/dev/null || fail "Unexpected non-empty directory at $WARP_TARGET"
WARP_TEMP="$WARP_TARGET.tmp"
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
' "$PROFILE_SOURCE" > "$WARP_TEMP" || {
  rm -f "$WARP_TEMP"
  fail "Could not prepare the IPv4-only WARP profile."
}
if ! grep -Eq '^[[:space:]]*PrivateKey[[:space:]]*=' "$WARP_TEMP" ||
   ! grep -Eq '^[[:space:]]*Address[[:space:]]*=[[:space:]]*[0-9.]+/[0-9]+' "$WARP_TEMP" ||
   ! grep -Eq '^[[:space:]]*\[Peer\][[:space:]]*
WARP_ENABLED=1

say "Validating Docker Compose configuration..."
cd "$COMPOSE_DIR"
docker compose config -q || fail "Docker Compose configuration validation failed."

say "Pulling the prebuilt Rust VPN image from GitHub Container Registry..."
docker compose pull vpn || fail "Could not pull the prebuilt VPN image. Check that the GitHub Actions image build completed and the GHCR package is public."

say "Building the small admin image and starting all services..."
docker compose up -d --build --remove-orphans || fail "Compose startup failed. Check: cd $COMPOSE_DIR && docker compose logs"

say "Waiting for the admin, VPN, mandatory WARP wrapper, and Caddy to become ready..."
READY=0
ATTEMPT=1
while [ "$ATTEMPT" -le 60 ]; do
  ADMIN_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-admin 2>/dev/null || true)"
  VPN_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vless 2>/dev/null || true)"
  CADDY_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vps-caddy 2>/dev/null || true)"
  WARP_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-warp 2>/dev/null || true)"
  if [ "$ADMIN_STATE" = "healthy" ] && [ "$VPN_STATE" = "running" ] && [ "$CADDY_STATE" = "running" ] && [ "$WARP_STATE" = "healthy" ]; then
    READY=1
    break
  fi
  say "Waiting ($ATTEMPT/60): admin=$ADMIN_STATE vpn=$VPN_STATE warp=$WARP_STATE caddy=$CADDY_STATE"
  sleep 3
  ATTEMPT=$((ATTEMPT + 1))
done

if [ "$READY" -ne 1 ]; then
  docker compose ps || true
  docker compose logs --tail=80 warp admin vpn docker-proxy caddy || true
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
 "$WARP_TEMP" ||
   ! grep -Eq '^[[:space:]]*PublicKey[[:space:]]*=' "$WARP_TEMP" ||
   ! grep -Eq '^[[:space:]]*Endpoint[[:space:]]*=' "$WARP_TEMP" ||
   ! grep -Eq '^[[:space:]]*AllowedIPs[[:space:]]*=[[:space:]]*0\.0\.0\.0/0' "$WARP_TEMP"; then
  rm -f "$WARP_TEMP"
  fail "The WARP profile is incomplete or unsupported."
fi
chmod 600 "$WARP_TEMP"
mv -f "$WARP_TEMP" "$WARP_TARGET"
if grep -q '^WARP_ENABLED=' "$COMPOSE_DIR/.env"; then
  sed -i 's/^WARP_ENABLED=.*/WARP_ENABLED=1/' "$COMPOSE_DIR/.env"
else
  printf 'WARP_ENABLED=1\n' >> "$COMPOSE_DIR/.env"
fi
chmod 600 "$COMPOSE_DIR/.env"
WARP_ENABLED=1
say "Mandatory WARP wrapper configured; profile key was not displayed."
WARP_ENABLED="$(sed -n 's/^WARP_ENABLED=//p' "$COMPOSE_DIR/.env" | tail -n 1)"

say "Validating Docker Compose configuration..."
cd "$COMPOSE_DIR"
docker compose config -q || fail "Docker Compose configuration validation failed."

say "Pulling the prebuilt Rust VPN image from GitHub Container Registry..."
docker compose pull vpn || fail "Could not pull the prebuilt VPN image. Check that the GitHub Actions image build completed and the GHCR package is public."

say "Building the small admin image and starting all services..."
docker compose up -d --build --remove-orphans || fail "Compose startup failed. Check: cd $COMPOSE_DIR && docker compose logs"

say "Waiting for the admin health check, VPN container, and Caddy to become ready..."
READY=0
ATTEMPT=1
while [ "$ATTEMPT" -le 60 ]; do
  ADMIN_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-admin 2>/dev/null || true)"
  VPN_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vless 2>/dev/null || true)"
  CADDY_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vps-caddy 2>/dev/null || true)"
  WARP_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-warp 2>/dev/null || true)"
  if [ "$ADMIN_STATE" = "healthy" ] && [ "$VPN_STATE" = "running" ] && [ "$CADDY_STATE" = "running" ] && { [ "$WARP_ENABLED" = "0" ] || [ "$WARP_STATE" = "healthy" ]; }; then
    READY=1
    break
  fi
  say "Waiting ($ATTEMPT/60): admin=$ADMIN_STATE vpn=$VPN_STATE warp=$WARP_STATE caddy=$CADDY_STATE"
  sleep 3
  ATTEMPT=$((ATTEMPT + 1))
done

if [ "$READY" -ne 1 ]; then
  docker compose ps || true
  docker compose logs --tail=80 warp admin vpn docker-proxy caddy || true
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
 "$PROFILE_SOURCE" || fail "WARP profile is missing [Peer]."
grep -Eq '^[[:space:]]*PublicKey[[:space:]]*=' "$PROFILE_SOURCE" || fail "WARP profile is missing Peer PublicKey."
grep -Eq '^[[:space:]]*Endpoint[[:space:]]*=' "$PROFILE_SOURCE" || fail "WARP profile is missing Peer Endpoint."
[ -c /dev/net/tun ] || fail "/dev/net/tun is missing; enable TUN support with your VPS provider. Installation is blocked."
command -v modprobe >/dev/null 2>&1 || fail "modprobe is required to load WireGuard. Installation is blocked."
modprobe wireguard >/dev/null 2>&1 || fail "Could not load the host WireGuard kernel module. Installation is blocked."

install_docker_systemd() {
  command -v systemctl >/dev/null 2>&1 || fail "This distribution requires systemd for Docker service management."
  systemctl enable --now docker
}

case "$OS_ID" in
  ubuntu)
    say "Installing Docker prerequisites for Ubuntu $OS_VERSION..."
    apt_run -o DPkg::Lock::Timeout=600 update
    DEBIAN_FRONTEND=noninteractive apt_run -o DPkg::Lock::Timeout=600 install -y ca-certificates curl tar python3
    curl -fsSL https://get.docker.com | sh
    install_docker_systemd
    ;;
  debian)
    say "Installing Docker prerequisites for Debian $OS_VERSION..."
    apt_run -o DPkg::Lock::Timeout=600 update
    DEBIAN_FRONTEND=noninteractive apt_run -o DPkg::Lock::Timeout=600 install -y ca-certificates curl tar python3
    curl -fsSL https://get.docker.com | sh
    install_docker_systemd
    ;;
  almalinux|rocky|rhel|ol|oracle)
    say "Installing Docker on ${PRETTY_NAME:-$OS_ID}..."
    if command -v dnf >/dev/null 2>&1; then
      dnf -y install ca-certificates curl tar python3
    elif command -v yum >/dev/null 2>&1; then
      yum -y install ca-certificates curl tar python3
    else
      fail "Neither dnf nor yum is available."
    fi
    curl -fsSL https://get.docker.com | sh
    install_docker_systemd
    ;;
  centos)
    case "${PRETTY_NAME:-}" in *"Stream"*) ;; *) fail "CentOS Stream is supported; classic CentOS is not in the supported list." ;; esac
    say "Installing Docker on $PRETTY_NAME..."
    dnf -y install ca-certificates curl tar python3
    curl -fsSL https://get.docker.com | sh
    install_docker_systemd
    ;;
  fedora)
    say "Installing Docker on Fedora $OS_VERSION..."
    dnf -y install ca-certificates curl tar python3
    curl -fsSL https://get.docker.com | sh
    install_docker_systemd
    ;;
  alpine)
    say "Installing Docker and Compose on Alpine Linux..."
    apk add --no-cache ca-certificates curl tar python3 docker docker-openrc docker-cli-compose
    rc-update add docker default
    rc-service docker start || rc-service docker status
    ;;
  arch|archarm|manjaro)
    say "Installing Docker and Compose on ${PRETTY_NAME:-$OS_ID}..."
    pacman -Sy --noconfirm --needed ca-certificates curl tar python docker docker-compose
    install_docker_systemd
    ;;
  opensuse*|opensuse-tumbleweed|opensuse-leap|sles)
    say "Installing Docker and Compose on $PRETTY_NAME..."
    zypper --non-interactive refresh
    zypper --non-interactive install -y ca-certificates curl tar python3 docker docker-compose
    install_docker_systemd
    ;;
  *)
    case " $OS_LIKE " in
      *" debian "*) fail "Debian-derived distribution '$OS_ID' is not explicitly supported. Use Ubuntu or Debian." ;;
      *" rhel "*) fail "RHEL-derived distribution '$OS_ID' is not explicitly supported. Use AlmaLinux, Rocky Linux, Oracle Linux, or CentOS Stream." ;;
      *) fail "Unsupported Linux distribution: $OS_ID ($OS_VERSION). Supported: Ubuntu, Debian, AlmaLinux, Rocky, CentOS Stream, Fedora, Oracle Linux, Alpine, Arch, and openSUSE." ;;
    esac
    ;;
esac

command -v docker >/dev/null 2>&1 || fail "Docker CLI was not installed."
docker compose version >/dev/null 2>&1 || fail "Docker Compose plugin is unavailable. Check Docker installation."
command -v python3 >/dev/null 2>&1 || fail "Python 3 is required for the Cloudflare DNS setup step."

# Persist BBR + fair queueing when the running kernel provides BBR.
# This is a host TCP setting; it does not change VLESS or Docker service limits.
configure_tcp_bbr() {
  if ! command -v modprobe >/dev/null 2>&1; then
    say "modprobe is unavailable; keeping the host TCP congestion settings unchanged."
    return 0
  fi
  modprobe tcp_bbr >/dev/null 2>&1 || true
  if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | tr ' ' '\n' | grep -qx bbr; then
    say "This kernel does not expose TCP BBR; keeping existing TCP settings."
    return 0
  fi
  mkdir -p /etc/sysctl.d /etc/modules-load.d
  printf 'tcp_bbr\n' > /etc/modules-load.d/pncam-bbr.conf
  cat > /etc/sysctl.d/99-pncam-network.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
  if command -v sysctl >/dev/null 2>&1; then
    sysctl -w net.core.default_qdisc=fq >/dev/null
    sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null
    say "Enabled TCP BBR + fq and saved the settings across reboots."
  else
    say "BBR is available, but sysctl is missing; saved settings for a later boot."
  fi
}

configure_tcp_bbr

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
  printf 'DOMAIN=%s\nVPN_ADDRESS=104.18.36.89\nACME_EMAIL=\nBOOTSTRAP_UUID=%s\nSETUP_TOKEN=%s\nVPN_CPUS=1\nVPN_MEMORY_LIMIT=512m\nPNCAM_SERVER_MAX_CONNECTIONS=3200\nPNCAM_SERVER_MAX_TLS_HANDSHAKES=6\nPNCAM_SERVER_MAX_CONNECTIONS_PER_IP=3200\nPNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS=10\n' "$DOMAIN" "$BOOTSTRAP_UUID" "$SETUP_TOKEN" > "$COMPOSE_DIR/.env"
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
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS 512 3200
set_resource_default PNCAM_SERVER_MAX_TLS_HANDSHAKES 8 6
set_resource_default PNCAM_SERVER_MAX_TLS_HANDSHAKES 256 6
set_resource_default PNCAM_SERVER_MAX_TLS_HANDSHAKES 32 6
set_resource_default PNCAM_SERVER_MAX_TLS_HANDSHAKES 2 6
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS_PER_IP 16 3200
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS_PER_IP 40 3200
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS_PER_IP 42 3200
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS_PER_IP 60 3200
set_resource_default PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS 25 10
chmod 600 "$COMPOSE_DIR/.env"

# Import and sanitize the mandatory IPv4-only WARP profile.
mkdir -p "$COMPOSE_DIR/warp"
WARP_TARGET="$COMPOSE_DIR/warp/wg0.conf"
[ ! -d "$WARP_TARGET" ] || rmdir "$WARP_TARGET" 2>/dev/null || fail "Unexpected non-empty directory at $WARP_TARGET"
WARP_TEMP="$WARP_TARGET.tmp"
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
' "$PROFILE_SOURCE" > "$WARP_TEMP" || {
  rm -f "$WARP_TEMP"
  fail "Could not prepare the IPv4-only WARP profile."
}
if ! grep -Eq '^[[:space:]]*PrivateKey[[:space:]]*=' "$WARP_TEMP" ||
   ! grep -Eq '^[[:space:]]*Address[[:space:]]*=[[:space:]]*[0-9.]+/[0-9]+' "$WARP_TEMP" ||
   ! grep -Eq '^[[:space:]]*\[Peer\][[:space:]]*
WARP_ENABLED="$(sed -n 's/^WARP_ENABLED=//p' "$COMPOSE_DIR/.env" | tail -n 1)"

say "Validating Docker Compose configuration..."
cd "$COMPOSE_DIR"
docker compose config -q || fail "Docker Compose configuration validation failed."

say "Pulling the prebuilt Rust VPN image from GitHub Container Registry..."
docker compose pull vpn || fail "Could not pull the prebuilt VPN image. Check that the GitHub Actions image build completed and the GHCR package is public."

say "Building the small admin image and starting all services..."
docker compose up -d --build --remove-orphans || fail "Compose startup failed. Check: cd $COMPOSE_DIR && docker compose logs"

say "Waiting for the admin health check, VPN container, and Caddy to become ready..."
READY=0
ATTEMPT=1
while [ "$ATTEMPT" -le 60 ]; do
  ADMIN_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-admin 2>/dev/null || true)"
  VPN_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vless 2>/dev/null || true)"
  CADDY_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vps-caddy 2>/dev/null || true)"
  WARP_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-warp 2>/dev/null || true)"
  if [ "$ADMIN_STATE" = "healthy" ] && [ "$VPN_STATE" = "running" ] && [ "$CADDY_STATE" = "running" ] && { [ "$WARP_ENABLED" = "0" ] || [ "$WARP_STATE" = "healthy" ]; }; then
    READY=1
    break
  fi
  say "Waiting ($ATTEMPT/60): admin=$ADMIN_STATE vpn=$VPN_STATE warp=$WARP_STATE caddy=$CADDY_STATE"
  sleep 3
  ATTEMPT=$((ATTEMPT + 1))
done

if [ "$READY" -ne 1 ]; then
  docker compose ps || true
  docker compose logs --tail=80 warp admin vpn docker-proxy caddy || true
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
 "$WARP_TEMP" ||
   ! grep -Eq '^[[:space:]]*PublicKey[[:space:]]*=' "$WARP_TEMP" ||
   ! grep -Eq '^[[:space:]]*Endpoint[[:space:]]*=' "$WARP_TEMP" ||
   ! grep -Eq '^[[:space:]]*AllowedIPs[[:space:]]*=[[:space:]]*0\.0\.0\.0/0' "$WARP_TEMP"; then
  rm -f "$WARP_TEMP"
  fail "The WARP profile is incomplete or unsupported."
fi
chmod 600 "$WARP_TEMP"
mv -f "$WARP_TEMP" "$WARP_TARGET"
if grep -q '^WARP_ENABLED=' "$COMPOSE_DIR/.env"; then
  sed -i 's/^WARP_ENABLED=.*/WARP_ENABLED=1/' "$COMPOSE_DIR/.env"
else
  printf 'WARP_ENABLED=1\n' >> "$COMPOSE_DIR/.env"
fi
chmod 600 "$COMPOSE_DIR/.env"
WARP_ENABLED=1
say "Mandatory WARP wrapper configured; profile key was not displayed."
WARP_ENABLED="$(sed -n 's/^WARP_ENABLED=//p' "$COMPOSE_DIR/.env" | tail -n 1)"

say "Validating Docker Compose configuration..."
cd "$COMPOSE_DIR"
docker compose config -q || fail "Docker Compose configuration validation failed."

say "Pulling the prebuilt Rust VPN image from GitHub Container Registry..."
docker compose pull vpn || fail "Could not pull the prebuilt VPN image. Check that the GitHub Actions image build completed and the GHCR package is public."

say "Building the small admin image and starting all services..."
docker compose up -d --build --remove-orphans || fail "Compose startup failed. Check: cd $COMPOSE_DIR && docker compose logs"

say "Waiting for the admin health check, VPN container, and Caddy to become ready..."
READY=0
ATTEMPT=1
while [ "$ATTEMPT" -le 60 ]; do
  ADMIN_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-admin 2>/dev/null || true)"
  VPN_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vless 2>/dev/null || true)"
  CADDY_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vps-caddy 2>/dev/null || true)"
  WARP_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-warp 2>/dev/null || true)"
  if [ "$ADMIN_STATE" = "healthy" ] && [ "$VPN_STATE" = "running" ] && [ "$CADDY_STATE" = "running" ] && { [ "$WARP_ENABLED" = "0" ] || [ "$WARP_STATE" = "healthy" ]; }; then
    READY=1
    break
  fi
  say "Waiting ($ATTEMPT/60): admin=$ADMIN_STATE vpn=$VPN_STATE warp=$WARP_STATE caddy=$CADDY_STATE"
  sleep 3
  ATTEMPT=$((ATTEMPT + 1))
done

if [ "$READY" -ne 1 ]; then
  docker compose ps || true
  docker compose logs --tail=80 warp admin vpn docker-proxy caddy || true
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
