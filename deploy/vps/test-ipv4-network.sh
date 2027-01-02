#!/usr/bin/env bash
# Disposable, isolated Linux test. Never use an installed .env or real WARP keys.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
prefix=pn-ip4-$$
peer=$prefix-peer
client=$prefix-client
net=$prefix-net
img=$prefix-wg
cleanup() {
  if [ "$?" != 0 ]; then docker logs "$client" 2>&1 | tail -40 || true; fi
  docker rm -f "$prefix-dns" "$prefix-echo" "$peer" "$client" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  docker image rm "$img" "$img-dns" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT
cp docker-compose.yml "$tmp/"
cp .env.example "$tmp/.env"
docker compose -f "$tmp/docker-compose.yml" --env-file "$tmp/.env" config --format json > "$tmp/config"
python3 - "$tmp/config" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))['services']
for name, service in s.items():
    if name=='vpn':
        assert service['network_mode']=='service:warp'
        continue
    for scope in ('all','default'):
        assert str(service['sysctls'][f'net.ipv6.conf.{scope}.disable_ipv6'])=='1', name
assert all(p['host_ip']=='0.0.0.0' for p in s['caddy']['ports'])
assert s['warp']['environment']['PNCAM_IPV4_ONLY']=='1'
print("PASS all Compose namespaces and published ports use IPv4")
PY
docker build -t "$img" warp
docker build -t "$img-dns" dns-cache
docker pull python:3.12-alpine
docker network create --internal --subnet 192.0.2.0/24 "$net" >/dev/null
opts=(--network "$net" --cap-drop ALL --cap-add NET_ADMIN --sysctl net.ipv6.conf.all.disable_ipv6=1 --sysctl net.ipv6.conf.default.disable_ipv6=1)
# Serve both families from Unbound over IPv4. No public DNS or WARP credentials.
sed -e '/auto-trust-anchor-file/d' -e '/^forward-zone:/,$d' dns-cache/unbound.conf > "$tmp/unbound.conf"
cat >> "$tmp/unbound.conf" <<'DNS'
  access-control: 192.0.2.0/24 allow
  local-zone: "peer.test." static
  local-data: "peer.test. 60 IN AAAA 2001:db8::2"
  local-data: "peer.test. 60 IN A 192.0.2.2"
DNS
docker run -d "${opts[@]}" --cap-add NET_BIND_SERVICE --ip 192.0.2.4 --name "$prefix-dns" --no-healthcheck \
  -v "$tmp/unbound.conf:/test.conf:ro" --entrypoint unbound "$img-dns" -d -c /test.conf
docker run -d "${opts[@]}" --ip 192.0.2.2 --name "$peer" --entrypoint sleep "$img" 600
docker exec "$peer" sh -ec '
  umask 077
  wg genkey > /tmp/peer
  wg genkey > /tmp/client
  ip link add wg0 type wireguard
  ip addr add 198.51.100.1/32 dev wg0
  wg set wg0 private-key /tmp/peer listen-port 2408 peer "$(wg pubkey </tmp/client)" allowed-ips 198.51.100.2/32
  ip link set wg0 up
  ip route add 198.51.100.2/32 dev wg0
  printf "[Interface]\nPrivateKey = %s\nAddress = 198.51.100.2/32, fd00::2/128\n[Peer]\nPublicKey = %s\nAllowedIPs = 0.0.0.0/0, ::/0\nEndpoint = peer.test:2408\n" "$(cat /tmp/client)" "$(wg pubkey </tmp/peer)"' > "$tmp/wg0.conf"
docker run -d --network "container:$peer" --name "$prefix-echo" --rm python:3.12-alpine python -u -c '
import socket, threading, http.server
def udp():
    s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM)
    s.bind(("198.51.100.1",8081))
    while True:
        data,a=s.recvfrom(2048)
        s.sendto(data,a)
threading.Thread(target=udp,daemon=True).start()
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"warp=on\n")
http.server.HTTPServer(("198.51.100.1",8080),Handler).serve_forever()'
# Only the Cloudflare endpoint is simulated. The probe must traverse real wg0.
cat > "$tmp/curl" <<'SH'
#!/bin/sh
exec /usr/bin/curl -4fsS --max-time 3 http://198.51.100.1:8080/
SH
chmod 755 "$tmp/curl"
docker run -d "${opts[@]}" --ip 192.0.2.3 --dns 192.0.2.4 --name "$client" \
  --read-only --tmpfs /run --tmpfs /tmp --sysctl net.ipv4.conf.all.src_valid_mark=1 \
  -e WARP_ENABLED=1 -e PNCAM_IPV4_ONLY=1 -v "$tmp/wg0.conf:/etc/wireguard/wg0.conf:ro" \
  -v "$tmp/curl:/usr/local/bin/curl:ro" "$img"
for i in {1..15}; do
  if docker exec "$client" /usr/local/bin/warp-healthcheck; then break; fi
  sleep 1
done
docker exec "$client" /usr/local/bin/warp-healthcheck
docker exec "$client" sh -ec 'wg show wg0 endpoints | grep -q "192.0.2.2:2408"; grep -q "peer.test" /etc/wireguard/wg0.conf'
echo "PASS IPv4 peer selected from dual-stack DNS; source profile preserved"
docker exec "$client" sh -ec 'ip -4 route get 1.1.1.1 | grep -w wg0; test -z "$(ip -6 addr show)"; test -z "$(ip -6 route show)"'
docker run --rm --network "container:$client" python:3.12-alpine python -c '
import socket
for proto in (socket.SOCK_STREAM,socket.SOCK_DGRAM):
    s=socket.socket(socket.AF_INET6,proto)
    s.settimeout(2)
    try: s.connect(("2001:db8::1",443))
    except OSError: pass
    else: raise RuntimeError("IPv6 escaped")
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM)
s.settimeout(3)
s.sendto(b"test",("198.51.100.1",8081))
assert s.recv(4)==b"test"
print("PASS WireGuard IPv4 TCP + UDP and IPv6 rejection")'
docker rm -f "$prefix-echo"
if docker exec "$client" /usr/local/bin/warp-healthcheck; then exit 1; fi
echo "PASS stopped peer service fails health check"
