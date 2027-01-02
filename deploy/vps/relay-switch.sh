#!/usr/bin/env bash
# Run on the relay host as root from a terminal. Never removes volumes.
set -Eeuo pipefail
umask 077
release=3fe148b962805070af508c177bd0f1ac07a6007b
root=/opt/pncam-vps
old=(pn-relay-https-1 pn-relay-agent-1 pn-relay-vpn-1 pn-relay-counters-1)
fail() { echo "$*" >&2; exit 1; }
[[ $EUID == 0 && $(uname -m) == x86_64 ]] || fail 'Requires root and Linux x86_64.'
for cmd in docker curl tar python3 ss; do command -v "$cmd" >/dev/null || fail "Missing $cmd"; done
docker compose version
dc() { docker compose -p vps -f "$root/deploy/vps/docker-compose.yml" --env-file "$root/deploy/vps/.env" "$@"; }
restore() {
  dc stop || echo 'Check PN-CAM ports manually.'
  docker start pn-relay-counters-1 pn-relay-vpn-1 pn-relay-agent-1 pn-relay-https-1
}
if [[ ${1:-} == rollback ]]; then
  [[ -f "$root/.relay-cutover" ]] || fail 'No switch marker.'
  restore
  exit
fi
[[ ! -e $root ]] || fail "$root exists. Review it before installation."
for name in "${old[@]}"; do
  [[ $(docker inspect -f '{{.State.Running}} {{index .Config.Labels "com.docker.compose.project"}}' "$name") == 'true pn-relay' ]] || fail "Unexpected relay state: $name"
done
[[ -z $(docker ps -a --filter label=com.docker.compose.project=vps -q) ]] || fail 'Existing vps project.'
[[ -z $(docker volume ls -q --filter name=^vps_) ]] || fail 'Existing vps volumes.'
for name in pncam-vless pncam-vps-{admin,caddy,dns-cache,warp,docker-proxy}; do
  if docker inspect --type container "$name" >/dev/null 2>&1; then fail "$name exists"; fi
done
docker network inspect $(docker network ls -q) | python3 -c '
import json,sys,ipaddress
for net in json.load(sys.stdin):
 for c in net["IPAM"].get("Config") or []:
  if c.get("Subnet") and ipaddress.ip_network(c["Subnet"],strict=False).overlaps(ipaddress.ip_network("172.20.0.0/16")):
   sys.exit("Overlapping Docker network: "+net["Name"])'
free -h
df -h /opt
read -rp 'Direct DNS hostname for this VPS: ' domain
[[ $domain =~ ^([a-zA-Z0-9][a-zA-Z0-9-]*\.)+[a-zA-Z]{2,}$ ]] || fail 'Invalid hostname.'
getent ahostsv4 "$domain" || fail 'No IPv4 DNS result.'
echo 'Only proceed on a drained relay with spare build resources and correct direct DNS.'
echo 'Fresh database. No D1 users are imported. Old relay containers remain stopped for rollback.'
read -rp 'Type DRAINED to confirm zero users and begin: ' answer
[[ $answer == DRAINED ]] || exit 1
archive=$(mktemp)
trap 'rm -f "$archive"' EXIT
curl -fsSL "https://codeload.github.com/Luzika0/cloudlfare-container/tar.gz/$release" -o "$archive"
mkdir -m 700 "$root"
tar -xzf "$archive" --strip-components=1 -C "$root"
cd "$root/deploy/vps"
python3 - "$domain" <<'PY'
import sys,secrets,uuid
with open(".env","x") as f:
 print("DOMAIN="+sys.argv[1],"BOOTSTRAP_UUID="+str(uuid.uuid4()),"SETUP_TOKEN="+secrets.token_hex(32),"WARP_ENABLED=0",sep="\n",file=f)
PY
dc config --quiet
dc pull vpn caddy docker-proxy
COMPOSE_PARALLEL_LIMIT=1 dc build
check_idle() {
  local connections
  connections=$(ss -Htn state established '( sport = :443 or sport = :80 )') || fail 'Cannot check connections.'
  [[ -z $connections ]] || fail 'Active web connections. Check relay before switching.'
}
check_idle
read -rp 'Confirm relay still drained and DNS correct. Type SWITCH to replace service: ' answer
[[ $answer == SWITCH ]] || exit 1
check_idle
touch "$root/.relay-cutover"
trap 'trap - ERR INT TERM HUP; echo "Switch failed. Attempting relay rollback."; restore; exit 1' ERR INT TERM HUP
docker stop "${old[@]}"
dc up -d --no-build --wait --wait-timeout 180
curl --noproxy '*' --resolve "$domain:443:127.0.0.1" --retry 12 --retry-delay 5 --retry-all-errors --max-time 8 -fsS "https://$domain/api/setup/status" | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("configured") is False else 1)'
trap - ERR INT TERM HUP
echo "Open https://$domain/admin and finish setup. Keep this token private."
sed -n 's/^SETUP_TOKEN=//p' .env
