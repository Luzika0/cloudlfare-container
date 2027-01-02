#!/usr/bin/env bash
# Run from the checkout, targeting an installed Compose project.
set -euo pipefail
umask 077
src=$(cd "$(dirname "$0")" && pwd)
cd "${2:-/opt/pncam-vps/deploy/vps}"
[[ ${1:-} == --maintenance && $PWD != "$src" && -f .env && -f docker-compose.yml && -d warp ]] ||
  { echo "Use --maintenance [installed-compose-directory] from a separate checkout." >&2; exit 1; }
unset PNCAM_IPV4_ONLY
docker compose config -q
docker compose up --help | grep -- '--wait-timeout' >/dev/null
for service in warp vpn; do
  id=$(docker compose ps -q "$service")
  [[ -n $id && $(docker inspect -f '{{.State.Running}}' "$id") == true ]]
  tag=$(docker inspect -f '{{.Config.Image}}' "$id")
  image=$(docker inspect -f '{{.Image}}' "$id")
  [[ $(docker image inspect -f '{{.Id}}' "$tag") == "$image" ]] ||
    { echo "Local $service image changed since startup. Stopping." >&2; exit 1; }
  if [[ $service == warp ]]; then
    [[ $tag == pncam-vps-warp:local ]] || { echo "Custom WARP tag, stopping."; exit 1; }
    old=$image
  else
    vpn=$image
  fi
done
backup=$(mktemp -d /root/pncam-ipv4.XXXXXXXX)
echo "Rollback command: bash $backup/rollback.sh"
cp -a .env docker-compose.yml "$backup/"
mkdir "$backup/warp"
files=(Dockerfile entrypoint.sh healthcheck.sh ipv4.awk)
for file in "${files[@]}"; do
  if [[ -f warp/$file ]]; then cp -a "warp/$file" "$backup/warp/"; fi
done
docker tag "$old" "pncam-warp-backup:${backup##*.}"
python3 - "$backup" <<'PY'
import re, sys
from pathlib import Path
b = Path(sys.argv[1])
s = Path("docker-compose.yml").read_text()
if "PNCAM_IPV4_ONLY" not in s:
    s, n = re.subn(r'(?m)^(      net\.ipv6\.conf\.(?:all|default)\.disable_ipv6:) "0"$',
                   r'\1 "${PNCAM_IPV4_ONLY:-0}"', s)
    if n != 2 or s.count("      WARP_ENABLED:") != 1:
        sys.exit("Unexpected Compose layout. No services changed.")
    s = s.replace("      WARP_ENABLED:", '      PNCAM_IPV4_ONLY: "${PNCAM_IPV4_ONLY:-0}"\n      WARP_ENABLED:')
(b/"new.yml").write_text(s)
env = re.sub(r'(?m)^PNCAM_IPV4_ONLY=.*\n?', '', Path(".env").read_text())
(b/"new.env").write_text(env.rstrip('\n')+'\nPNCAM_IPV4_ONLY=1\n')
PY
docker build -t "pncam-warp-ipv4:${backup##*.}" "$src/warp"
{
  printf '#!/usr/bin/env bash\nset -eu\ncd %q\nb=%q\n' "$PWD" "$backup"
  cat <<'ROLLBACK'
unset PNCAM_IPV4_ONLY
cp -a "$b/.env" "$b/docker-compose.yml" .
cp -a "$b"/warp/. warp/
if [[ ! -f $b/warp/ipv4.awk ]]; then rm -f warp/ipv4.awk; fi
docker tag "pncam-warp-backup:${b##*.}" pncam-vps-warp:local
if [[ -f $b/recreating ]]; then
  docker compose up -d --no-deps --force-recreate --pull never --no-build --wait --wait-timeout 180 warp vpn
fi
ROLLBACK
} > "$backup/rollback.sh"
rollback() {
  trap - EXIT
  echo "Update interrupted. Restoring prior configuration." >&2
  bash "$backup/rollback.sh"
  exit 1
}
trap rollback EXIT
for file in "${files[@]}"; do install -m 644 "$src/warp/$file" "warp/$file"; done
install -m 600 "$backup/new.env" .env
install -m 644 "$backup/new.yml" docker-compose.yml
docker compose config --format json | python3 -c '
import json, sys
s=json.load(sys.stdin)["services"]
w=s["warp"]
if (w["environment"]["PNCAM_IPV4_ONLY"]!="1" or
    any(str(w["sysctls"]["net.ipv6.conf."+scope+".disable_ipv6"])!="1" for scope in ("all","default")) or
    w["image"]!="pncam-vps-warp:local" or s["vpn"]["network_mode"]!="service:warp"):
    sys.exit("Unexpected Compose settings")
print(s["vpn"]["image"])
' > "$backup/vpn-tag"
[[ $(docker image inspect -f '{{.Id}}' "$(cat "$backup/vpn-tag")") == "$vpn" ]]
docker tag "pncam-warp-ipv4:${backup##*.}" pncam-vps-warp:local
touch "$backup/recreating"
docker compose up -d --no-deps --force-recreate --pull never --no-build --wait --wait-timeout 180 warp vpn
docker compose exec -T warp /usr/local/bin/warp-healthcheck
docker compose exec -T vpn sh -ec 'test "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6)" = 1'
docker compose exec -T admin python -c 'import socket; socket.create_connection(("vpn",8080),5).close()'
trap - EXIT
echo "IPv4-only VPN mode enabled. Rollback: bash $backup/rollback.sh"
docker compose ps warp vpn
