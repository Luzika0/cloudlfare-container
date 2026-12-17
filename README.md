# PN-CAM — VLESS over WebSocket

Deploy a personal or managed VLESS VPN using **one of two deployment methods**. Choose the method that matches where you want the VPN server to run.

## 🧭 Choose your deployment

| | ☁️ Cloudflare Containers | 🖥️ Linux VPS |
|---|---|---|
| Runs on | Cloudflare Workers + Containers | Your own Linux VPS |
| Installation | Wrangler CLI from Windows, macOS, or Linux | One-command Linux installer |
| Server management | Cloudflare dashboard + PN-CAM panel | VPS PN-CAM panel |
| Domain / TLS | Cloudflare custom domain and TLS | DNS-only Cloudflare record + Let's Encrypt |
| Best when | You want a Cloudflare-managed deployment | You want a traditional VPS deployment |

> **Important:** These are separate deployment targets. The VPS installer does not install Cloudflare Containers, and `npm run deploy` deploys the Cloudflare Worker—not the VPS Docker Compose stack.

## 📚 Quick navigation

- [☁️ Install on Cloudflare Containers](#cloudflare-containers-deployment)
- [🖥️ Install on a Linux VPS](#linux-vps-quick-start)
- [🔑 VLESS client setup](#vless-client-setup)
- [🛠️ Cloudflare build and deploy](#build-and-deploy)
- [📖 Full VPS guide](deploy/vps/README.md)

---

## Linux VPS quick start

**Supported distributions:** Ubuntu, Debian, AlmaLinux, Rocky Linux, CentOS Stream, Fedora, Oracle Linux, Alpine, Arch Linux, and openSUSE. The installer checks distribution support and required package/service tools rather than relying on fixed version-number allowlists. See the [full OS compatibility notes](deploy/vps/README.md#supported-linux-distributions).

### Before you install

- A Linux VPS with a public IPv4 address (1 vCPU / 1 GiB RAM or more recommended).
- A domain managed in Cloudflare.
- Root access and outbound HTTPS.
- Inbound **TCP 80 and TCP 443** allowed in both provider and host firewalls.
- A Cloudflare API token with **Zone:Read**, **DNS:Read**, and **DNS:Edit** for the intended zone.
- WARP setup requires `/dev/net/tun`; if a new WARP profile is needed, the installer asks you to accept Cloudflare's Terms of Service.

### 🚀 One-command install

Run this command as `root` on the VPS:

```sh
sh -c "$(curl -fsSL https://raw.githubusercontent.com/Luzika0/cloudlfare-container/main/deploy/vps/install.sh)"
```

Use the **main** branch URL above. It installs and configures the complete VPS deployment; you do not need to run a separate WARP-wrapper or DNS-cache installation command.

The installer:

1. Detects the supported Linux distribution and installs Docker Engine and Docker Compose.
2. Prompts for a Cloudflare API token, zone, and VPN hostname, then creates or updates a DNS-only (grey-cloud) A record.
3. Reuses an existing WARP profile when available, or downloads and checksum-verifies the pinned `wgcf` release, asks for Terms of Service acceptance, and prepares a dual-stack IPv4 + IPv6 WireGuard profile.
4. Downloads the current deployment into `/opt/pncam-vps` and configures the WARP wrapper and private DNS cache.
5. Validates the Compose services, builds and starts the stack, and waits for the required health checks.

The Compose stack includes **WARP, Rust VLESS VPN, DNS cache, admin panel/API, restricted Docker API proxy, and Caddy**. WARP provides the VPN container's outbound network path. The private Unbound DNS cache prewarms common app domains at startup and every five minutes by default.

### Existing installations and persistent data

When updating an existing PN-CAM installation, use the [VPS updater](deploy/vps/update.sh). It creates a root-only backup, preserves `.env` and custom Caddyfile content while migrating the default trusted-header rules, and prefers the currently deployed WARP identity, validates dual-stack WARP, pulls the latest Rust image, recreates `warp` and `vpn` together, reloads Caddy with the hardened client-IP forwarding rules, and verifies WARP egress plus the VLESS WebSocket 101 response. It does not remove named persistent Docker volumes. **Do not run `docker compose down -v`** unless you intentionally want to delete persistent data.

### ✅ Finish setup

1. Open the admin URL printed by the installer.
2. Copy the one-time setup token from the terminal and enter it.
3. Create an administrator password (at least 12 characters).
4. Create a VPN account and copy its VLESS link or QR code.
5. Import the link into a VLESS-compatible client.

> ⚠️ The first Rust image build can use substantial RAM. A 512 MiB VPS may run out of memory while compiling; 1 GiB or more is recommended. The setup token and WARP private key are sensitive—do not share them.

**VPS server defaults:** the VPN container uses 3200 maximum connections, 512 concurrent TLS handshakes, 3200 connections per IP, and a 10-second shutdown timeout. The enabled account UUID list is supplied by the admin service. See the [VPS resource defaults](deploy/vps/README.md#resource-defaults). The admin panel generates the client connection link using VLESS + WebSocket + TLS on TCP 443 with path `/ws`. For architecture, management, backups, operations, and troubleshooting, read the [VPS deployment guide](deploy/vps/README.md).

---

## Cloudflare Containers deployment

This option runs the Rust VLESS engine in a Cloudflare Durable Object Container. You deploy the Worker from your development computer using Wrangler.

### Before you install

- Node.js and npm.
- Docker Desktop (or a compatible local Docker Engine).
- A Cloudflare account with Workers and Containers enabled.
- Wrangler authenticated to the Cloudflare account that owns the Worker.
- A Cloudflare custom domain for the VPN hostname.

### 🚀 Build and deploy

Run from the repository root in PowerShell, Windows Terminal, macOS Terminal, or Linux shell:

```sh
npm ci
npm run cf-typegen
npm run check
npm test
npm run deploy
```

Then configure the required dashboard password secret:

```sh
npx wrangler secret put PNCAM_ADMIN_PASSWORD
```

Set the Worker variables and custom domain in **Cloudflare Dashboard → Workers & Pages → your Worker → Settings**. Open `https://YOUR-DOMAIN/admin`, sign in using the configured dashboard password, create a VPN account, and copy its VLESS link.

> **Deployment distinction:** `npm run deploy` updates the Cloudflare Worker/Container code. It does not update or restart a separately installed Linux VPS. VPS changes are managed with Docker Compose on the VPS.

---

## VLESS client setup

Use the VLESS link or QR code generated by the matching PN-CAM admin panel whenever possible. If entering a profile manually, use:

| Setting | Cloudflare | Linux VPS |
|---|---|---|
| Protocol | VLESS | VLESS |
| Address | Your Cloudflare Worker custom domain | The address in the VPS-generated share link |
| Port | `443` | `443` |
| UUID | Account UUID from Cloudflare panel | Account UUID from VPS panel |
| Encryption | `none` | `none` |
| Transport | WebSocket | WebSocket |
| WebSocket path | `/ws` | `/ws` |
| TLS | Enabled | Enabled |
| SNI / Host | Your Cloudflare custom domain | Hostname selected during VPS setup |

Use a VLESS-compatible client that supports WebSocket and TLS. Do not reuse an account UUID between deployments unless you intentionally created the same account on both systems.

---

# ☁️ Cloudflare Containers deployment

This project can also run the Rust Trojan-RS VLESS engine in a Cloudflare Durable Object Container.

## ⚙️ Runtime

- Rust-only VPN runtime; no Go or Xray process is installed in the container.
- Tokio multithread runtime uses 8 worker threads in the Cloudflare Container build; this does not reserve 8 dedicated vCPUs.
- Multi-stage Docker build with a minimal Alpine runtime.
- Standard VLESS UUID authentication; encryption is `none`; no PQC is configured.
- VLESS over WebSocket listener: container TCP port `8080`, path `/ws`.
- The container has only one long-running process: Trojan-RS. The Worker checks readiness against the actual VLESS listener on port 8080; there is no separate BusyBox health server.
- Worker health endpoint: `/health` (checks the edge Worker only and does not start the container).
- TCP and UDP forwarding are provided by the pinned Trojan-RS build.
- The VPN outbound policy rejects common speed-test destinations for all accounts: Ookla/Speedtest, Fast.com, Cloudflare Speed Test, Measurement Lab, nPerf, SpeedOf.Me, TestMy.net, and OpenSpeedTest. This is a domain-based blocklist, not a guarantee against every speed-test app: tests using unlisted domains, direct IP addresses, or alternate endpoints may still work. It does not block general Cloudflare/CDN traffic.
- Container CPU, memory, and disk are configured at runtime from optional Worker variables: `PNCAM_CONTAINER_VCPU`, `PNCAM_CONTAINER_MEMORY_MIB`, and `PNCAM_CONTAINER_DISK_MB`. Defaults preserve the current allocation: 1 vCPU, 1000 MiB RAM, and 4000 MB disk. Supported ranges are 0.0625–4 vCPU, 256–12288 MiB memory, and 2000–20000 MB disk.
- The Durable Object is created with Cloudflare’s `apac-se` location hint for Southeast Asia. This is best-effort; Cloudflare selects the nearest eligible location and does not relocate an already-created Durable Object.

### ♨️ Scheduled Container warm-up

The Worker has a five-minute Cron Trigger (`*/5 * * * *`, UTC) that calls the same named APAC Durable Object used by `/ws`. It starts the Rust listener when at least one VPN account is enabled, waits for TCP port 8080 readiness, and refreshes the existing 15-minute inactivity timeout. It does not expose a public warm-up URL, create a second Container, or cache VLESS/WebSocket traffic. When there are no enabled accounts, the scheduled warm-up skips startup. This reduces idle cold starts but cannot guarantee that Cloudflare will keep an instance allocated: platform maintenance or other lifecycle events can still stop it. Keeping the Container active more often can increase Container runtime charges.

## 🔌 Public WebSocket endpoint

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

### 📦 Container resource variables

Set these as **Worker Variables** in Cloudflare Dashboard → Workers & Pages → your Worker → Settings → Variables and Secrets. They are non-secret numeric settings:

| Variable | Unit | Default | Allowed range |
|---|---:|---:|---:|
| `PNCAM_CONTAINER_VCPU` | vCPU | `1` | `0.0625`–`4` |
| `PNCAM_CONTAINER_MEMORY_MIB` | MiB | `1000` | `256`–`12288` |
| `PNCAM_CONTAINER_DISK_MB` | MB | `4000` | `2000`–`20000` |

For example, set `PNCAM_CONTAINER_VCPU=0.5`, `PNCAM_CONTAINER_MEMORY_MIB=2048`, and `PNCAM_CONTAINER_DISK_MB=6000`. Invalid values are rejected instead of silently being changed. New resource values take effect the next time the Durable Object starts its Container; changing Worker variables does not resize an already-running Container. Cloudflare Containers do not expose GPU allocation, so there is no GPU variable.

### 🧰 Rust server tuning variables

| Worker variable | Rust `[server]` setting | Default |
|---|---|---:|
| `PNCAM_SERVER_MAX_CONNECTIONS` | `max_connections` | `1024` |
| `PNCAM_SERVER_MAX_TLS_HANDSHAKES` | `max_tls_handshakes` | `2` |
| `PNCAM_SERVER_MAX_CONNECTIONS_PER_IP` | `max_connections_per_ip` | `1024` |
| `PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS` | `shutdown_timeout_secs` | `8` |

All four values must be integers. Limits accept `1–65535`; shutdown timeout accepts `1–3600` seconds. Unset or blank values use defaults. Invalid values prevent container startup.

The Worker fingerprints the UUID allow-list and all resource/server settings. After changing Worker Variables and deploying, the next VPN connection detects a changed configuration, stops the old container, and starts it with the new settings. Existing sessions are interrupted during that restart; running containers cannot be resized live.

## 🧩 Xray-compatible client template

`config.template.json` contains the VLESS-over-WebSocket client profile and local SOCKS inbound. Replace the hostname and UUID placeholders before using it.

This JSON is a client configuration template only. The container runtime uses `container_src/trojan-rs.toml.template`; it does not run Xray.

## 🛠️ Build and deploy

Requirements: Docker Desktop, Node.js/npm, Wrangler authenticated to the correct Cloudflare account, and Cloudflare Containers enabled.

```powershell
npm ci
npm run cf-typegen
npm run check
npm test
npm run deploy
```

## ✅ Verify

```powershell
curl.exe -i https://<worker-host>/
curl.exe -i https://<worker-host>/health
```

A browser GET to `/ws` is not a VLESS test. Verify with an Xray-compatible client using a valid VLESS UUID profile, then test TCP and UDP traffic. The Worker `/health` endpoint is not a VPN data-plane test.

## 📊 Performance testing

Measure cold and warm connection times separately. For each run, record client connection duration, time to first byte, download/upload throughput, ping, jitter, packet loss, container CPU, and memory. Compare results using the same client, destination, network, and instance size.

## 🔒 Security

- Keep `PNCAM_ADMIN_PASSWORD` in Worker secrets; never commit it.
- Use one dashboard-generated UUID per client/account and delete or disable it if exposed.
- Do not expose container listener ports directly.
- Keep the Trojan-RS upstream commit pinned and retain its license.

## 👤 PN-CAM account dashboard

The PN-CAM dashboard is available at `/admin`. Configure the Worker secret before using it:

```powershell
npx wrangler secret put PNCAM_ADMIN_PASSWORD
```

The dashboard administrator login and account creation use only `PNCAM_ADMIN_PASSWORD`. No `VLESS_UUID` secret or shared runtime UUID is used. Each account has two independent limits:

- **Connection limit** (default 1, range 1–100): simultaneous WebSocket sessions. A slot is released when the session closes.
- **Registered HWID limit** (default 0, range 0–1000): persistent device fingerprints. **0 means unlimited.** This is separate from the connection limit.

### 🔑 Production VLESS WebSocket + TLS client template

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

### 📱 Client-independent device metadata protocol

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
