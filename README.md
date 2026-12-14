# Rust VLESS over WebSocket

This repository supports two deployment targets:

- **Cloudflare Containers** — the Worker, Durable Object Container, and PN-CAM account dashboard.
- **Linux VPS** — a simpler Docker Compose deployment using the same Rust VLESS WebSocket engine, with Caddy providing automatic HTTPS.

Choose the deployment guide that matches your server.

## Quick start: Linux VPS

The VPS deployment is maintained in [`deploy/vps/`](deploy/vps/README.md). It runs the Rust VLESS server behind Caddy and does not require Cloudflare Workers or Durable Objects.

### Requirements

- Linux VPS with a public IP address.
- Docker Engine and the Docker Compose plugin.
- A DNS A record pointing your VPN hostname to the VPS.
- TCP ports 80 and 443 open in the VPS firewall. UDP 443 is optional for HTTP/3.

### Install

Clone the VPS branch:

```bash
git clone -b vps --single-branch https://github.com/Luzika0/cloudlfare-container.git
cd cloudlfare-container/deploy/vps
cp .env.example .env
```

Edit `.env` and set your domain and one or more VLESS UUIDs:

```dotenv
DOMAIN=vpn.example.com
VLESS_UUIDS=YOUR-UUID
VPN_CPUS=0.5
VPN_MEMORY_LIMIT=256m
```

Generate a UUID on Linux with:

```bash
cat /proc/sys/kernel/random/uuid
```

Protect the file and build/start the services:

```bash
chmod 600 .env
docker compose up -d --build
docker compose ps
docker compose logs -f vpn
```

Once DNS and firewall settings are correct, Caddy automatically obtains and renews the TLS certificate.

### VPS client settings

| Setting | Value |
|---|---|
| Protocol | VLESS |
| Address | Your `DOMAIN` |
| Port | `443` |
| UUID | One UUID from `VLESS_UUIDS` |
| Encryption | `none` |
| Transport | WebSocket |
| WebSocket path | `/ws` |
| TLS | Enabled |
| SNI and WebSocket Host | Same as `DOMAIN` |

The VPS deployment supports a comma-separated UUID allow-list. It is intentionally a simple server deployment: it does not include the PN-CAM dashboard, per-account connection limits, HWID registration, device bans, or persistent account management.

For full setup, updating, troubleshooting, and resource-tuning instructions, see the [VPS deployment README](deploy/vps/README.md).

---

# Cloudflare Containers deployment

This project can also run the Rust Trojan-RS VLESS engine in a Cloudflare Durable Object Container.

## Runtime

- Rust-only VPN runtime; no Go or Xray process is installed in the container.
- Multi-stage Docker build with a minimal Alpine runtime.
- Standard VLESS UUID authentication; encryption is `none`; no PQC is configured.
- VLESS over WebSocket listener: container TCP port `8080`, path `/ws`.
- The container has only one long-running process: Trojan-RS. The Worker checks readiness against the actual VLESS listener on port 8080; there is no separate BusyBox health server.
- Worker health endpoint: `/health` (checks the edge Worker only and does not start the container).
- TCP and UDP forwarding are provided by the pinned Trojan-RS build.
- Container CPU, memory, and disk are configured at runtime from optional Worker variables: `PNCAM_CONTAINER_VCPU`, `PNCAM_CONTAINER_MEMORY_MIB`, and `PNCAM_CONTAINER_DISK_MB`. Defaults preserve the current allocation: 1 vCPU, 1000 MiB RAM, and 4000 MB disk. Supported ranges are 0.0625–4 vCPU, 256–12288 MiB memory, and 2000–20000 MB disk.
- The Durable Object is created with Cloudflare’s `apac-se` location hint for Southeast Asia. This is best-effort; Cloudflare selects the nearest eligible location and does not relocate an already-created Durable Object.

## Public WebSocket endpoint

`wss://<worker-host>/ws`

Use a standard VLESS profile:

- Address: your Worker hostname
- Port: `443`
- UUID: an account UUID created in the PN-CAM dashboard
- Encryption: `none`
- Network: WebSocket
- Path: `/ws`
- TLS: enabled

Create a VPN account at `/admin` and use its generated UUID in the client profile. The only required Worker secret is `PNCAM_ADMIN_PASSWORD`:

```powershell
npx wrangler secret put PNCAM_ADMIN_PASSWORD
```

### Container resource variables

Set these as **Worker Variables** in Cloudflare Dashboard → Workers & Pages → your Worker → Settings → Variables and Secrets. They are non-secret numeric settings:

| Variable | Unit | Default | Allowed range |
|---|---:|---:|---:|
| `PNCAM_CONTAINER_VCPU` | vCPU | `1` | `0.0625`–`4` |
| `PNCAM_CONTAINER_MEMORY_MIB` | MiB | `1000` | `256`–`12288` |
| `PNCAM_CONTAINER_DISK_MB` | MB | `4000` | `2000`–`20000` |

For example, set `PNCAM_CONTAINER_VCPU=0.5`, `PNCAM_CONTAINER_MEMORY_MIB=2048`, and `PNCAM_CONTAINER_DISK_MB=6000`. Invalid values are rejected instead of silently being changed. New resource values take effect the next time the Durable Object starts its Container; changing Worker variables does not resize an already-running Container. Cloudflare Containers do not expose GPU allocation, so there is no GPU variable.

### Rust server tuning variables

| Worker variable | Rust `[server]` setting | Default |
|---|---|---:|
| `PNCAM_SERVER_MAX_CONNECTIONS` | `max_connections` | `512` |
| `PNCAM_SERVER_MAX_TLS_HANDSHAKES` | `max_tls_handshakes` | `32` |
| `PNCAM_SERVER_MAX_CONNECTIONS_PER_IP` | `max_connections_per_ip` | `48` |
| `PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS` | `shutdown_timeout_secs` | `25` |

All four values must be integers. Limits accept `1–65535`; shutdown timeout accepts `1–3600` seconds. Unset or blank values use defaults. Invalid values prevent container startup.

The Worker fingerprints the UUID allow-list and all resource/server settings. After changing Worker Variables and deploying, the next VPN connection detects a changed configuration, stops the old container, and starts it with the new settings. Existing sessions are interrupted during that restart; running containers cannot be resized live.

## Xray-compatible client template

`config.template.json` contains the VLESS-over-WebSocket client profile and local SOCKS inbound. Replace the hostname and UUID placeholders before using it.

This JSON is a client configuration template only. The container runtime uses `container_src/trojan-rs.toml.template`; it does not run Xray.

## Build and deploy

Requirements: Docker Desktop, Node.js/npm, Wrangler authenticated to the correct Cloudflare account, and Cloudflare Containers enabled.

```powershell
npm ci
npm run cf-typegen
npm run check
npm test
npm run deploy
```

## Verify

```powershell
curl.exe -i https://<worker-host>/
curl.exe -i https://<worker-host>/health
```

A browser GET to `/ws` is not a VLESS test. Verify with an Xray-compatible client using a valid VLESS UUID profile, then test TCP and UDP traffic. The Worker `/health` endpoint is not a VPN data-plane test.

## Performance testing

Measure cold and warm connection times separately. For each run, record client connection duration, time to first byte, download/upload throughput, ping, jitter, packet loss, container CPU, and memory. Compare results using the same client, destination, network, and instance size.

## Security

- Keep `PNCAM_ADMIN_PASSWORD` in Worker secrets; never commit it.
- Use one dashboard-generated UUID per client/account and delete or disable it if exposed.
- Do not expose container listener ports directly.
- Keep the Trojan-RS upstream commit pinned and retain its license.

## PN-CAM account dashboard

The PN-CAM dashboard is available at `/admin`. Configure the Worker secret before using it:

```powershell
npx wrangler secret put PNCAM_ADMIN_PASSWORD
```

The dashboard administrator login and account creation use only `PNCAM_ADMIN_PASSWORD`. No `VLESS_UUID` secret or shared runtime UUID is used. Each account has two independent limits:

- **Connection limit** (default 1, range 1–100): simultaneous WebSocket sessions. A slot is released when the session closes.
- **Registered HWID limit** (default 0, range 0–1000): persistent device fingerprints. **0 means unlimited.** This is separate from the connection limit.

### Production VLESS WebSocket + TLS client template

Use the Cloudflare custom domain that you control for the address, TLS SNI, and WebSocket Host. Do not substitute an unrelated third-party domain.

| Setting | Value |
|---|---|
| Address / server | `container.kh-host.site` |
| Port | `443` |
| UUID | The UUID created in the PN-CAM dashboard |
| Encryption | `none` |
| Transport | `WebSocket` |
| TLS | Enabled |
| SNI / Server Name | `container.kh-host.site` |
| WebSocket Host | `container.kh-host.site` |
| WebSocket path | `/ws` |

VLESS share-link template (replace `YOUR-UUID` with an enabled account UUID):

```text
vless://YOUR-UUID@container.kh-host.site:443?encryption=none&security=tls&sni=container.kh-host.site&type=ws&host=container.kh-host.site&path=%2Fws#PN-CAM-Production
```

The client must connect to the custom domain covered by your Cloudflare TLS certificate. The address, SNI, and Host above intentionally match. Optional HWID metadata headers are client-specific; use them only in clients that support custom WebSocket handshake headers.

### Client-independent device metadata protocol

The Worker accepts these optional WebSocket handshake headers from any VLESS-over-WebSocket client that supports custom headers:

| Header | Meaning |
|---|---|
| `X-HWID`, `X-Device-Fingerprint`, or `X-Device-ID` | Stable, random per-installation device identifier (at least 8 characters) |
| `X-Device-Model` or `X-Device-Name` | Device model/name |
| `X-Device-OS` or `X-OS` | Operating system and version |
| `X-Client-Name` or `X-Client-Version` | VPN client name/version |

The Worker hashes the supplied stable identifier with SHA-256 before storing it. It records first seen, last seen, model, OS, client, and the connecting IP. Reconnecting with the same identifier updates last seen rather than creating another device. Device bans are checked before admitting the VLESS session, immediately disconnect matching active sessions, and are stored separately from the registered-device list. Clearing the device list does **not** clear bans. Peak registered-device count is retained as a high-water mark.

**Compatibility and honest identification:** Standard VLESS does not define a hardware-ID or device-metadata field. Clients that cannot send custom WebSocket headers still connect normally and remain subject to the simultaneous connection limit, but are not individually registered, HWID-limited, or individually bannable. The Worker does not fabricate a hardware ID from an IP address or User-Agent. A client must send a stable random installation ID to participate in persistent device tracking. These headers are client-provided identifiers, not cryptographically verified hardware identities; a modified client can spoof them.

The dashboard provides per-account HWID limits and a device registry where administrators can inspect devices, ban/unban fingerprints, and clear registrations while preserving bans. The authenticated API also exposes `GET /api/devices?uuid=<UUID>`, `POST /api/devices/ban`, `POST /api/devices/unban`, and `DELETE /api/devices?uuid=<UUID>`.

The Rust engine, VLESS UUID authentication, WebSocket endpoint, TCP/UDP handling, resource settings, and 15-minute inactivity timeout remain unchanged. The Worker continues forwarding the original VLESS request unchanged. This feature branch must pass CI/build and live tests with representative clients before production deployment.
