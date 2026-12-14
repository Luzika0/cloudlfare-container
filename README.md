# Rust VLESS over WebSocket on Cloudflare Containers

This project runs the Rust Trojan-RS VLESS engine in a Cloudflare Durable Object Container.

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


## PN-CAM account dashboard (feature branch)

The PN-CAM dashboard is available at `/admin`. Configure the Worker secret before using it:

```powershell
npx wrangler secret put PNCAM_ADMIN_PASSWORD
```

The dashboard administrator login and account creation use only `PNCAM_ADMIN_PASSWORD`. No `VLESS_UUID` secret or shared runtime UUID is used. Each account receives a client UUID and a numeric simultaneous Device Limit (default 1, configurable from 1 to 100). The Worker checks that the UUID belongs to an enabled account and enforces the simultaneous session limit; the original VLESS request, including the exact client UUID, is forwarded unchanged. The patched Rust engine authenticates the client's UUID directly against the enabled account UUID allow-list. No UUID rewriting, assigned HWID key, or `X-HWID` header is used.

The Rust engine receives the enabled UUID allow-list at startup. When the enabled account UUID set changes, the next incoming VPN connection triggers an engine restart so the new allow-list is applied; this will disconnect existing VPN sessions at that moment. Name and Device Limit edits do not require an engine restart. Disabling or deleting an account immediately blocks new sessions at the edge and disconnects its active sessions.

This implementation preserves the Rust container, VLESS WebSocket endpoint, TCP/UDP protocol handling, and 15-minute inactivity timeout. CPU, memory, and disk are read from the optional Cloudflare Worker variables below; omitted values use 1 vCPU, 1000 MiB RAM, and 4000 MB disk.

**Session counting note:** Device Limit counts concurrent WebSocket sessions, not permanently registered devices. A slot is released when the WebSocket closes. The feature branch must pass CI/build and live VLESS client tests before production deployment.
