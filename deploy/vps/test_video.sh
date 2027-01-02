set -euo pipefail
cd deploy/vps
work=$(mktemp -d)
net="video-$RANDOM-$$"
trap 'for x in edge admin vpn; do docker logs --tail 8 "$net-$x" || true; docker rm -f "$net-$x" || true; done; docker network rm "$net" || true; rm -rf "$work"' EXIT
docker network create --internal "$net"
# The disposable engine can only reach synthetic targets on this network.
sed 's/block_private_addresses = true/block_private_addresses = false/' ../../container_src/trojan-rs.toml.template > "$work/template"
sed '1a\    tls internal' Caddyfile > "$work/Caddyfile"
ids=$(python3 -c 'import uuid; print(",".join(str(uuid.UUID(int=i)) for i in range(1,201)))')
docker run -d --network "$net" --network-alias vpn --name "$net-vpn" --cpus .85 --memory 256m -e VLESS_UUIDS="$ids" -e PNCAM_SERVER_MAX_CONNECTIONS_PER_IP=3200 -e PNCAM_SERVER_MAX_TLS_HANDSHAKES=512 -v "$work/template:/etc/trojan-rs/server.toml.template:ro" video-rust
docker run -d --network "$net" --network-alias admin --name "$net-admin" --cpus "${VIDEO_ADMIN_CPU:-1.5}" --memory "${VIDEO_ADMIN_RAM:-112m}" -e DATA_DIR=/data -e VLESS_UUID_FILE=/data-vpn/vless-uuids -e PNCAM_AUTOSCALE_ENABLED=0 -e DOMAIN=edge -e SETUP_TOKEN=test-only video-admin
docker run -d --network "$net" --network-alias edge --name "$net-edge" --cpus .4 --memory 160m -e DOMAIN=edge -v "$work/Caddyfile:/etc/caddy/Caddyfile:ro" caddy:2-alpine
sleep 5
docker exec "$net-admin" python /app/healthcheck.py
docker exec -i "$net-admin" python - <<'PY'
import sqlite3, uuid
with sqlite3.connect('/data/pncam.sqlite3') as db:
    db.executemany("INSERT INTO accounts(uuid,name,created_at,enabled,client_ip_limit) VALUES(?, 'video', datetime('now'), 1, 1)", [(str(uuid.UUID(int=i)),) for i in range(1,201)])
PY
docker exec -i "$net-admin" python - <<'PY'
import socket
for host in ("container","vpn:8080"):
    with socket.create_connection(("vpn",8080),timeout=3) as s:
        s.sendall(f"GET /ws HTTP/1.1\r\nHost: {host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n".encode())
        try:
            print("PROBE",host,s.recv(512).splitlines()[:1])
        except OSError as exc:
            print("PROBE",host,exc)
PY
docker cp "$net-edge:/data/caddy/pki/authorities/local/root.crt" "$work/ca.crt"
chmod 644 "$work/ca.crt"
docker stats --format '{{.Name}} {{.CPUPerc}} {{.MemUsage}}' "$net-admin" "$net-vpn" "$net-edge" > "$work/stats" &
pid=$!
docker run --rm -i --network "$net" --network-alias viewer --cpus 1.5 --memory 384m -v "$work/ca.crt:/tmp/ca.crt:ro" video-admin python - < viewers.py
kill "$pid" || true
tail -36 "$work/stats"

docker exec -i "$net-admin" python - <<'PY'
import sqlite3, time, uuid
# Each session sends 27 VLESS/request bytes and receives a two-byte response header.
expected = {}
for count, rate in [(1,1),(100,1),(150,1),(200,1),(200,2)]:
    for i in range(count):
        key = str(uuid.UUID(int=i+1))
        expected[key] = expected.get(key,0) + 29 + 12 * rate * 125000
with sqlite3.connect('/data/pncam.sqlite3') as db:
    for _ in range(50):
        totals = dict(db.execute("SELECT uuid,used_bytes FROM accounts"))
        active = db.execute("SELECT COUNT(*) FROM active_sessions").fetchone()[0]
        if totals == expected and not active:
            break
        time.sleep(.1)
    assert totals == expected, (sum(totals.values()),sum(expected.values()))
    assert active == 0, active
    print("Verified exact traffic per account:",len(totals),sum(totals.values()),"bytes; zero stale sessions")
PY

# Reuse this private network after checking exact video-only byte totals.
docker run --rm --network "$net" --network-alias viewer --cpus 1.5 --memory 384m \
  -v "$work/ca.crt:/tmp/ca.crt:ro" -v "$PWD/viewers.py:/tmp/viewers.py:ro" \
  -v "$PWD/game_latency.py:/tmp/game_latency.py:ro" video-admin python /tmp/game_latency.py
