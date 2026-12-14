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
- UUID: an account UUID created in the PN-CAM dashboard
- Encryption: `none`
- Network: WebSocket
- Path: `/ws`
- TLS: enabled

Create a VPN account at `/admin` and use its generated UUID in the client profile. The only required Worker secret is `PNCAM_ADMIN_PASSWORD`:

```powershell
npx wrangler secret put PNCAM_ADMIN_PASSWORD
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

This implementation preserves the Rust container, VLESS WebSocket endpoint, TCP/UDP protocol handling, 1 vCPU, 1000 MiB RAM, 4000 MB disk, and 15-minute inactivity timeout.

**Session counting note:** Device Limit counts concurrent WebSocket sessions, not permanently registered devices. A slot is released when the WebSocket closes. The feature branch must pass CI/build and live VLESS client tests before production deployment.
