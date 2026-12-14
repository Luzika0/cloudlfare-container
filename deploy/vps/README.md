# Build and run the Rust VLESS WebSocket server on a VPS

This deployment reuses the repository's existing Rust `trojan-rs` build and multi-UUID patch. It does not run Cloudflare Workers, Durable Objects, or Cloudflare Containers.

## Requirements

- A Linux VPS with a public IPv4 address.
- Docker Engine and the Docker Compose plugin.
- A DNS name with an A record pointing to the VPS public IPv4 address.
- TCP ports 80 and 443 open in the VPS firewall. UDP 443 is optional for HTTP/3 to Caddy; the VPN WebSocket itself uses TCP 443.
- Outbound network access from the VPN container.

## 1. Configure DNS

Create an A record such as `vpn.example.com` pointing to the VPS public IPv4 address. If you use an AAAA record, it must point to a working IPv6 address on this VPS.

## 2. Configure the deployment

From the repository root:

```bash
cd deploy/vps
cp .env.example .env
```

Edit `.env`:

- Set `DOMAIN` to your real DNS name.
- Set `ACME_EMAIL` to an email address you control.
- Replace `VLESS_UUIDS` with one or more real UUIDs, separated by commas.
- Adjust resource limits only after measuring real VPN traffic.

Generate a UUID on Linux with:

```bash
cat /proc/sys/kernel/random/uuid
```

Protect the environment file:

```bash
chmod 600 .env
```

Do not commit `.env`; it contains your VPN credentials.

## 3. Build and start

```bash
docker compose up -d --build
```

Check status and logs:

```bash
docker compose ps
docker compose logs -f vpn
docker compose logs -f caddy
```

Caddy obtains and renews the HTTPS certificate automatically after DNS and firewall configuration are correct.

## 4. VLESS client profile

Use these settings in an Xray-compatible client:

| Setting | Value |
|---|---|
| Protocol | VLESS |
| Address | Your `DOMAIN` value |
| Port | `443` |
| UUID | One UUID from `VLESS_UUIDS` |
| Encryption | `none` |
| Transport | WebSocket |
| WebSocket path | `/ws` |
| TLS | Enabled |
| SNI | Same as `DOMAIN` |
| WebSocket Host | Same as `DOMAIN` |

The WebSocket connection terminates TLS at Caddy and is reverse-proxied to the Rust listener on the private Docker network. Do not publish port 8080 to the public internet.

Example share-link (replace the hostname and UUID):

```text
vless://YOUR-UUID@vpn.example.com:443?encryption=none&security=tls&sni=vpn.example.com&type=ws&host=vpn.example.com&path=%2Fws#VPS-VLESS
```

## 5. Multiple UUIDs

The patched Rust engine accepts a comma-separated UUID allow-list. Example:

```dotenv
VLESS_UUIDS=UUID_ONE,UUID_TWO,UUID_THREE
```

After changing `.env`, recreate the VPN service:

```bash
docker compose up -d --force-recreate vpn
```

All listed UUIDs have the same server-side connection policy. This simple VPS deployment does not include the Cloudflare PN-CAM dashboard, per-account limits, HWID registration, device bans, or persistent account management.

## 6. Resource tuning

Defaults are intentionally conservative:

- VPN process CPU limit: 0.5 CPU.
- VPN process memory limit: 256 MiB.
- Maximum total connections: 128.
- Maximum concurrent TLS handshakes: 8.
- Maximum connections per source IP: 16.
- Graceful shutdown timeout: 10 seconds.

These are starting values, not guaranteed capacity figures. Clients behind the same mobile carrier or NAT can share a public IP, so a low per-IP limit may affect multiple users. Benchmark with your expected concurrent users before lowering CPU or memory. If the process is OOM-killed or connections become unstable, increase the memory/CPU limits.

## 7. Update

From `deploy/vps`:

```bash
docker compose up -d --build
```

## 8. Stop

```bash
docker compose down
```

Persistent Caddy certificate data remains in Docker volumes. To remove the volumes too, use `docker compose down -v`; this deletes stored certificate state.

## Architecture

```text
VLESS client
    |
    | WSS :443
    v
Caddy (automatic TLS)
    |
    | private Docker network, WebSocket proxy
    v
Rust trojan-rs :8080/ws
    |
    +---- outbound TCP/UDP traffic
```

The Rust engine and Docker build are shared with the Cloudflare deployment. The VPS-specific files in this directory replace only the Cloudflare Worker/Container hosting layer.
