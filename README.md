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
- The container uses the `basic` instance (1/4 vCPU and 1 GiB RAM) to provide more headroom for concurrent VPN traffic, and remains warm for five minutes after its Durable Object becomes inactive to reduce repeat cold starts. This uses more provisioned resources than `lite`.
- The Durable Object is created with Cloudflare’s `apac-se` location hint for Southeast Asia. This is best-effort; Cloudflare selects the nearest eligible location and does not relocate an already-created Durable Object.

## Public WebSocket endpoint

`wss://<worker-host>/ws`

Use a standard VLESS profile:

- Address: your Worker hostname
- Port: `443`
- UUID: the value stored in the `VLESS_UUID` Worker secret
- Encryption: `none`
- Network: WebSocket
- Path: `/ws`
- TLS: enabled

Set the UUID as a Worker secret:

```powershell
npx wrangler secret put VLESS_UUID
```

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

- Keep `VLESS_UUID` in Worker secrets; never commit it.
- Use a strong, unique UUID and rotate it if exposed.
- Do not expose container listener ports directly.
- Keep the Trojan-RS upstream commit pinned and retain its license.


## PN-CAM account dashboard (feature branch)

The PN-CAM dashboard is available at `/admin`. Configure the Worker secret before using it:

```powershell
npx wrangler secret put PNCAM_ADMIN_PASSWORD
```

The dashboard administrator login and account creation use only `PNCAM_ADMIN_PASSWORD`; they do not require `VLESS_UUID`. The dashboard generates a separate client UUID and a cryptographically random 256-bit HWID key for each new account, or accepts manually supplied values. Clients must send the assigned HWID key in the WebSocket handshake header `X-HWID`; the edge validates the account UUID from the first VLESS request and validates that header before rewriting the request UUID to the internal runtime UUID. The `VLESS_UUID` Worker secret is still required only when a real VPN WebSocket connection starts the Rust engine, because it remains the engine's internal VLESS identity.

This implementation preserves the Rust container, VLESS WebSocket endpoint, TCP/UDP protocol handling, 1 vCPU, 1000 MiB RAM, 4000 MB disk, and 15-minute inactivity timeout.

**HWID note:** `X-HWID` is a client-supplied identifier, not hardware-backed attestation. A user who can modify their client can copy or spoof it. Use a client that protects its per-device identifier if you need stronger device binding. The dashboard is not production-ready until the branch's CI/build and live connection tests pass.
