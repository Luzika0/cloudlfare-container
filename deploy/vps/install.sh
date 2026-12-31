#!/bin/sh
set -eu

REPO="Luzika0/cloudlfare-container"
BRANCH="${PNCAM_BRANCH:-feature/pncam-v4-vps-only}"
INSTALL_DIR="/opt/pncam-vps"
COMPOSE_DIR="$INSTALL_DIR/deploy/vps"
DEPLOYMENT_MODE="${PNCAM_MODE:-standalone}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --mode)
      [ "$#" -ge 2 ] || fail "--mode requires standalone, controller, or node"
      DEPLOYMENT_MODE="$2"
      shift 2
      ;;
    *)
      fail "Unknown installer argument: $1"
      ;;
  esac
done

case "$DEPLOYMENT_MODE" in
  standalone|controller|node) ;;
  *) fail "Unsupported deployment mode: $DEPLOYMENT_MODE" ;;
esac

say() { printf '\n[PN-CAM] %s\n' "$*"; }
fail() { printf '\n[PN-CAM] ERROR: %s\n' "$*" >&2; exit 1; }

case "$BRANCH" in
  vps|main|feature/pncam-v4-vps-only) ;;
  *) fail "Unsupported implementation branch: $BRANCH" ;;
esac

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


install_docker_systemd() {
  command -v systemctl >/dev/null 2>&1 || fail "This distribution requires systemd for Docker service management."
  systemctl enable --now docker
}

install_docker_if_missing() {
  if command -v docker >/dev/null 2>&1; then
    say "Docker is already installed; skipping the Docker installer."
  else
    say "Docker is missing; installing Docker Engine and Compose plugin."
    curl -fsSL https://get.docker.com | sh
  fi
  install_docker_systemd
}

case "$OS_ID" in
  ubuntu)
    say "Installing Docker prerequisites for Ubuntu $OS_VERSION..."
    apt_run -o DPkg::Lock::Timeout=600 update
    DEBIAN_FRONTEND=noninteractive apt_run -o DPkg::Lock::Timeout=600 install -y ca-certificates curl tar python3
    install_docker_if_missing
    ;;
  debian)
    say "Installing Docker prerequisites for Debian $OS_VERSION..."
    apt_run -o DPkg::Lock::Timeout=600 update
    DEBIAN_FRONTEND=noninteractive apt_run -o DPkg::Lock::Timeout=600 install -y ca-certificates curl tar python3
    install_docker_if_missing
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
    install_docker_if_missing
    ;;
  centos)
    case "${PRETTY_NAME:-}" in *"Stream"*) ;; *) fail "CentOS Stream is supported; classic CentOS is not in the supported list." ;; esac
    say "Installing Docker on $PRETTY_NAME..."
    dnf -y install ca-certificates curl tar python3
    install_docker_if_missing
    ;;
  fedora)
    say "Installing Docker on Fedora $OS_VERSION..."
    dnf -y install ca-certificates curl tar python3
    install_docker_if_missing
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
ensure_docker_compose() {
  if docker compose version >/dev/null 2>&1; then return 0; fi
  say "Docker is installed but the Compose plugin is missing; installing it."
  case "$OS_ID" in
    ubuntu|debian)
      apt_run -o DPkg::Lock::Timeout=600 update
      if ! DEBIAN_FRONTEND=noninteractive apt_run -o DPkg::Lock::Timeout=600 install -y docker-compose-plugin; then
        DEBIAN_FRONTEND=noninteractive apt_run -o DPkg::Lock::Timeout=600 install -y docker-compose-v2 ||
          fail "Could not install the Docker Compose plugin."
      fi
      ;;
    almalinux|rocky|rhel|ol|oracle|centos|fedora)
      if command -v dnf >/dev/null 2>&1; then dnf -y install docker-compose-plugin
      elif command -v yum >/dev/null 2>&1; then yum -y install docker-compose-plugin
      else fail "Cannot install Docker Compose: neither dnf nor yum is available."; fi
      ;;
    alpine) apk add --no-cache docker-cli-compose ;;
    arch|archarm|manjaro) pacman -Sy --noconfirm --needed docker-compose ;;
    opensuse*|opensuse-tumbleweed|opensuse-leap|sles) zypper --non-interactive install -y docker-compose ;;
    *) fail "Docker Compose is missing and automatic installation is unsupported for $OS_ID." ;;
  esac
  docker compose version >/dev/null 2>&1 || fail "Docker Compose plugin is still unavailable after installation."
}
ensure_docker_compose
command -v python3 >/dev/null 2>&1 || fail "Python 3 is required for the Cloudflare DNS setup step."

# Create or reuse a WARP profile. New registrations require explicit ToS acceptance.
prepare_warp_profile() {
  PROFILE_DEFAULT=/root/warp-setup/wg0.conf
  WGCF_DIR=/root/warp-setup
  WGCF_ACCOUNT=$WGCF_DIR/wgcf-account.toml
  WGCF_PROFILE=$WGCF_DIR/wgcf-profile.conf
  WGCF_BIN=$WGCF_DIR/wgcf
  WGCF_VERSION=2.3.1
  PROFILE_EXPLICIT=0
  mkdir -p "$WGCF_DIR"
  chmod 700 "$WGCF_DIR"

  if [ -n "${PNCAM_WARP_PROFILE:-}" ]; then
    PROFILE_SOURCE=$PNCAM_WARP_PROFILE
    PROFILE_EXPLICIT=1
    [ -r "$PROFILE_SOURCE" ] || fail "PNCAM_WARP_PROFILE is not readable."
  elif [ -r "$WGCF_PROFILE" ]; then
    PROFILE_SOURCE=$WGCF_PROFILE
  elif [ -r "$PROFILE_DEFAULT" ]; then
    PROFILE_SOURCE=$PROFILE_DEFAULT
  elif [ -r "$COMPOSE_DIR/warp/wg0.conf" ]; then
    PROFILE_SOURCE=$COMPOSE_DIR/warp/wg0.conf
  else
    PROFILE_SOURCE=
  fi

  download_wgcf() {
    case "$(uname -m)" in
      x86_64|amd64) WGCF_ARCH=amd64 ;;
      aarch64|arm64) WGCF_ARCH=arm64 ;;
      armv7l|armv7*) WGCF_ARCH=armv7 ;;
      *) fail "Automatic wgcf setup does not support CPU architecture $(uname -m)." ;;
    esac
    WGCF_ASSET=wgcf_${WGCF_VERSION}_linux_${WGCF_ARCH}
    WGCF_RELEASE_URL=https://github.com/ViRb3/wgcf/releases/download/v${WGCF_VERSION}
    WGCF_CHECKSUMS=$(mktemp)
    WGCF_DOWNLOAD=$(mktemp)
    curl -fsSL "$WGCF_RELEASE_URL/checksums.txt" -o "$WGCF_CHECKSUMS" || fail "Could not download wgcf checksums."
    curl -fL "$WGCF_RELEASE_URL/$WGCF_ASSET" -o "$WGCF_DOWNLOAD" || fail "Could not download wgcf for $WGCF_ARCH."
    WGCF_EXPECTED=$(awk -v asset="$WGCF_ASSET" '$2 == asset {print $1}' "$WGCF_CHECKSUMS")
    rm -f "$WGCF_CHECKSUMS"
    [ -n "$WGCF_EXPECTED" ] || { rm -f "$WGCF_DOWNLOAD"; fail "No published SHA-256 checksum found for $WGCF_ASSET."; }
    printf '%s  %s\n' "$WGCF_EXPECTED" "$WGCF_DOWNLOAD" | sha256sum -c - >/dev/null || { rm -f "$WGCF_DOWNLOAD"; fail "wgcf checksum verification failed."; }
    install -m 700 "$WGCF_DOWNLOAD" "$WGCF_BIN"
    rm -f "$WGCF_DOWNLOAD"
  }

  generate_wgcf_profile() {
    [ -x "$WGCF_BIN" ] || download_wgcf
    if [ ! -s "$WGCF_ACCOUNT" ]; then
      printf '\nCloudflare WARP registration requires accepting Cloudflare Terms of Service:\n'
      printf 'https://www.cloudflare.com/application/terms/\n'
      printf 'Accept these terms and register a WARP device? [y/N] '
      IFS= read -r WARP_TOS_ACCEPT
      case "$WARP_TOS_ACCEPT" in y|Y|yes|YES) ;; *) fail "Cloudflare Terms of Service were not accepted; registration cancelled." ;; esac
      (cd "$WGCF_DIR" && ./wgcf register --accept-tos) || fail "wgcf registration failed; check connectivity or registration rate limits."
    else
      say "Reusing the existing wgcf account; no new device registration is needed."
    fi
    (cd "$WGCF_DIR" && ./wgcf generate) || fail "wgcf could not generate the WireGuard profile."
    [ ! -f "$WGCF_ACCOUNT" ] || chmod 600 "$WGCF_ACCOUNT"
    [ ! -f "$WGCF_PROFILE" ] || chmod 600 "$WGCF_PROFILE"
    PROFILE_SOURCE=$WGCF_PROFILE
  }

  if [ -z "$PROFILE_SOURCE" ]; then
    generate_wgcf_profile
  fi

  PROFILE_NORMALIZED=$WGCF_DIR/wg0-dualstack.conf
  if ! python3 "$COMPOSE_DIR/warp/prepare-profile.py" "$PROFILE_SOURCE" "$PROFILE_NORMALIZED"; then
    if [ "$PROFILE_EXPLICIT" = "1" ]; then
      fail "The supplied WARP profile is not dual-stack. Supply a wgcf profile with both IPv4/IPv6 addresses and AllowedIPs 0.0.0.0/0, ::/0."
    fi
    if [ -s "$WGCF_ACCOUNT" ]; then
      say "The saved profile is IPv4-only; regenerating it from the existing WARP account (no new registration)."
      generate_wgcf_profile
      python3 "$COMPOSE_DIR/warp/prepare-profile.py" "$PROFILE_SOURCE" "$PROFILE_NORMALIZED" ||
        fail "wgcf did not generate a dual-stack profile. Existing WARP account and deployment files were preserved."
    else
      fail "The available profile is IPv4-only and no reusable wgcf account exists. Restore /root/warp-setup/wgcf-account.toml or provide a dual-stack PNCAM_WARP_PROFILE; no new account was registered."
    fi
  fi

  chmod 600 "$PROFILE_NORMALIZED"
  PROFILE_SOURCE=$PROFILE_NORMALIZED
  say "Dual-stack WARP profile is ready; private key will not be displayed."
}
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

# Fail closed if the downloaded deployment is incomplete.
[ -f "$COMPOSE_DIR/docker-compose.yml" ] || fail "Downloaded deployment is missing docker-compose.yml."
[ -f "$COMPOSE_DIR/warp/Dockerfile" ] || fail "Downloaded deployment is missing the WARP wrapper Dockerfile."
[ -f "$COMPOSE_DIR/warp/entrypoint.sh" ] || fail "Downloaded deployment is missing the WARP wrapper entrypoint."
[ -f "$COMPOSE_DIR/warp/healthcheck.sh" ] || fail "Downloaded deployment is missing the WARP health check."
[ -f "$COMPOSE_DIR/dns-cache/Dockerfile" ] || fail "Downloaded deployment is missing the DNS cache Dockerfile."
[ -f "$COMPOSE_DIR/dns-cache/entrypoint.sh" ] || fail "Downloaded deployment is missing the DNS cache entrypoint."

mkdir -p "$COMPOSE_DIR"
if [ ! -f "$COMPOSE_DIR/.env" ]; then
  BOOTSTRAP_UUID="$(python3 -c 'import uuid; print(uuid.uuid4())')"
  SETUP_TOKEN="$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')"
  CUSTOMER_SERVICE_HMAC_SECRET="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
  printf 'DEPLOYMENT_MODE=%s\nDOMAIN=%s\nVPN_ADDRESS=%s\nACME_EMAIL=\nBOOTSTRAP_UUID=%s\nSETUP_TOKEN=%s\nCUSTOMER_SERVICE_HMAC_SECRET=%s\nWARP_ENABLED=0\nIPV6_ENABLED=0\nVPN_CPUS=0.85\nVPN_MEMORY_LIMIT=256m\nPNCAM_SERVER_MAX_CONNECTIONS=3200\nPNCAM_SERVER_MAX_TLS_HANDSHAKES=512\nPNCAM_SERVER_MAX_CONNECTIONS_PER_IP=3200\nPNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS=10\nPNCAM_AUTOSCALE_ENABLED=1\nPNCAM_AUTOSCALE_INTERVAL_SECONDS=30\nPNCAM_AUTOSCALE_HOST_RESERVE_MB=256\nPNCAM_AUTOSCALE_HEADROOM_MB=64\nPNCAM_AUTOSCALE_STEP_MB=32\nPNCAM_AUTOSCALE_ADMIN_MIN_MB=112\nPNCAM_AUTOSCALE_ADMIN_MAX_MB=160\nPNCAM_AUTOSCALE_VPN_MAX_MB=320\nPNCAM_AUTOSCALE_CADDY_MIN_MB=160\nPNCAM_AUTOSCALE_CADDY_MAX_MB=192\n' "$DEPLOYMENT_MODE" "$DOMAIN" "$VPS_IP" "$BOOTSTRAP_UUID" "$SETUP_TOKEN" "$CUSTOMER_SERVICE_HMAC_SECRET" > "$COMPOSE_DIR/.env"
else
  if ! grep -q '^DOMAIN=' "$COMPOSE_DIR/.env"; then printf '\nDOMAIN=%s\n' "$DOMAIN" >> "$COMPOSE_DIR/.env"; fi
  sed -i "s/^DOMAIN=.*/DOMAIN=$DOMAIN/" "$COMPOSE_DIR/.env"
  if ! grep -q '^VPN_ADDRESS=' "$COMPOSE_DIR/.env"; then printf 'VPN_ADDRESS=\n' >> "$COMPOSE_DIR/.env"; fi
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
  if ! grep -q '^CUSTOMER_SERVICE_HMAC_SECRET=' "$COMPOSE_DIR/.env" || [ -z "$(sed -n 's/^CUSTOMER_SERVICE_HMAC_SECRET=//p' "$COMPOSE_DIR/.env")" ]; then
    CUSTOMER_SERVICE_HMAC_SECRET="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
    sed -i '/^CUSTOMER_SERVICE_HMAC_SECRET=/d' "$COMPOSE_DIR/.env"
    printf 'CUSTOMER_SERVICE_HMAC_SECRET=%s\n' "$CUSTOMER_SERVICE_HMAC_SECRET" >> "$COMPOSE_DIR/.env"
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
set_resource_default VPN_CPUS 0.5 0.85
set_resource_default VPN_CPUS 1 0.85
set_resource_default VPN_MEMORY_LIMIT 128m 256m
set_resource_default PNCAM_AUTOSCALE_INTERVAL_SECONDS 15 30
set_resource_default PNCAM_AUTOSCALE_HOST_RESERVE_MB 96 256
set_resource_default PNCAM_AUTOSCALE_HEADROOM_MB 32 64
set_resource_default PNCAM_AUTOSCALE_STEP_MB 64 32
set_resource_default PNCAM_AUTOSCALE_ADMIN_MIN_MB 96 112
set_resource_default PNCAM_AUTOSCALE_ADMIN_MAX_MB 192 160
set_resource_default PNCAM_AUTOSCALE_VPN_MAX_MB 512 320
set_resource_default PNCAM_AUTOSCALE_CADDY_MIN_MB 160 160
set_resource_default PNCAM_AUTOSCALE_CADDY_MAX_MB 256 192
set_resource_default VPN_MEMORY_LIMIT 512m 256m
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS 128 3200
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS 512 3200
set_resource_default PNCAM_SERVER_MAX_TLS_HANDSHAKES 8 512
set_resource_default PNCAM_SERVER_MAX_TLS_HANDSHAKES 256 512
set_resource_default PNCAM_SERVER_MAX_TLS_HANDSHAKES 32 512
set_resource_default PNCAM_SERVER_MAX_TLS_HANDSHAKES 2 512
set_resource_default PNCAM_SERVER_MAX_TLS_HANDSHAKES 6 512
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS_PER_IP 16 3200
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS_PER_IP 40 3200
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS_PER_IP 42 3200
set_resource_default PNCAM_SERVER_MAX_CONNECTIONS_PER_IP 60 3200
set_resource_default PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS 25 10
chmod 600 "$COMPOSE_DIR/.env"

printf 'Enable Cloudflare WARP egress? [y/N] '
IFS= read -r ENABLE_WARP
WARP_ENABLED=0
case "$ENABLE_WARP" in
  y|Y|yes|YES)
    [ -c /dev/net/tun ] || fail "/dev/net/tun is required for WARP."
    command -v modprobe >/dev/null 2>&1 && modprobe wireguard >/dev/null 2>&1 || true
    prepare_warp_profile
    mkdir -p "$COMPOSE_DIR/warp"
    WARP_TARGET="$COMPOSE_DIR/warp/wg0.conf"
    [ ! -d "$WARP_TARGET" ] || rmdir "$WARP_TARGET" 2>/dev/null || fail "Unexpected non-empty directory at $WARP_TARGET"
    WARP_TEMP="$WARP_TARGET.tmp"
    install -m 600 "$PROFILE_SOURCE" "$WARP_TEMP"
    if ! grep -Eq '^[[:space:]]*Address[[:space:]]*=.*[0-9.]+/[0-9]+.*:' "$WARP_TEMP" ||
       ! grep -Eq '^[[:space:]]*AllowedIPs[[:space:]]*=.*0\.0\.0\.0/0.*::/0' "$WARP_TEMP" ||
       ! grep -Eq '^[[:space:]]*PrivateKey[[:space:]]*=' "$WARP_TEMP" ||
       ! grep -Fq '[Peer]' "$WARP_TEMP" ||
       ! grep -Eq '^[[:space:]]*PublicKey[[:space:]]*=' "$WARP_TEMP" ||
       ! grep -Eq '^[[:space:]]*Endpoint[[:space:]]*=' "$WARP_TEMP"; then
      rm -f "$WARP_TEMP"; fail "Prepared WARP profile failed dual-stack validation."
    fi
    chmod 600 "$WARP_TEMP"
    mv -f "$WARP_TEMP" "$WARP_TARGET"
    WARP_ENABLED=1
    say "Cloudflare WARP egress enabled."
    ;;
  *)
    say "Cloudflare WARP disabled; using direct VPS egress."
    mkdir -p "$COMPOSE_DIR/warp"
    [ -e "$COMPOSE_DIR/warp/wg0.conf" ] || : > "$COMPOSE_DIR/warp/wg0.conf"
    ;;
esac
if grep -q '^WARP_ENABLED=' "$COMPOSE_DIR/.env"; then
  sed -i "s/^WARP_ENABLED=.*/WARP_ENABLED=$WARP_ENABLED/" "$COMPOSE_DIR/.env"
else
  printf 'WARP_ENABLED=%s\n' "$WARP_ENABLED" >> "$COMPOSE_DIR/.env"
fi

say "Validating Docker Compose configuration..."
cd "$COMPOSE_DIR"
docker compose config -q || fail "Docker Compose configuration validation failed."
SERVICES="$(docker compose config --services)"
for REQUIRED_SERVICE in warp dns-cache vpn admin docker-proxy caddy; do
  printf "%s\n" "$SERVICES" | grep -Fxq "$REQUIRED_SERVICE" || fail "Docker Compose is missing required service: $REQUIRED_SERVICE."
done
[ -s "$WARP_TARGET" ] || fail "The mandatory WARP profile is missing."
say "Validated all six services and required WARP/DNS files."

say "Pulling the prebuilt Rust VPN image from GitHub Container Registry..."
docker compose pull vpn || fail "Could not pull the prebuilt VPN image. Check that the GitHub Actions image build completed and the GHCR package is public."

say "Building the small admin image and starting all services..."
docker compose up -d --build --remove-orphans || fail "Compose startup failed. Check: cd $COMPOSE_DIR && docker compose logs"

say "Waiting for admin, VPN, mandatory WARP wrapper, and Caddy readiness..."
READY=0
ATTEMPT=1
while [ "$ATTEMPT" -le 60 ]; do
  ADMIN_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-admin 2>/dev/null || true)"
  VPN_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vless 2>/dev/null || true)"
  CADDY_STATE="$(docker inspect --format '{{.State.Status}}' pncam-vps-caddy 2>/dev/null || true)"
  WARP_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-warp 2>/dev/null || true)"
  DNS_STATE="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' pncam-vps-dns-cache 2>/dev/null || true)"
  if [ "$ADMIN_STATE" = "healthy" ] && [ "$VPN_STATE" = "running" ] && [ "$CADDY_STATE" = "running" ] && [ "$WARP_STATE" = "healthy" ] && [ "$DNS_STATE" = "healthy" ]; then
    READY=1
    break
  fi
  say "Waiting ($ATTEMPT/60): admin=$ADMIN_STATE vpn=$VPN_STATE warp=$WARP_STATE dns-cache=$DNS_STATE caddy=$CADDY_STATE"
  sleep 3
  ATTEMPT=$((ATTEMPT + 1))
done

if [ "$READY" -ne 1 ]; then
  docker compose ps || true
  docker compose logs --tail=80 warp dns-cache admin vpn docker-proxy caddy || true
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
