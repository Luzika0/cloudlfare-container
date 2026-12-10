# Rust VLESS on Cloudflare Containers

This project runs the Rust `trojan-rs` VLESS engine in a Cloudflare Durable Object Container and exposes VLESS over WebSocket through a Cloudflare Worker.

## Runtime

- Rust only: no Go source, Go module, Go compiler, or Go runtime.
- Multi-stage Docker build: Rust/Alpine builder, minimal Alpine runtime.
- VLESS UUID authentication; no VLESS PQC/decryption secret.
- WebSocket transport on container port `8080`, path `/ws`.
- TCP and UDP proxy support provided by the pinned Trojan-RS build.
- Health endpoint on container port `8081`.
- A gRPC VLESS listener is configured inside the container on port `8082`, service name `GunService`.

The runtime image contains only the Rust VPN executable, its required shared libraries, CA certificates, gettext for environment substitution, and the BusyBox health server. The Go implementation and its module files have been removed.

## Current public endpoint

The existing Worker exposes:

- `wss://<worker-host>/ws`

Use a standard VLESS UUID profile with:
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

Do not commit the UUID to Git.

## gRPC status and required Cloudflare ingress

The Rust container has a gRPC listener configured on port `8082` with service name `GunService`. **The public gRPC endpoint is not enabled by the current Worker yet.** The current `fetch()` route only forwards WebSocket HTTP upgrades to port `8080`; it cannot transparently forward a raw bidirectional TCP/gRPC stream.

Cloudflare's supported public path for bidirectional gRPC is Spectrum TCP ingress to a Worker `connect()` handler, then a Durable Object socket, then the container TCP port. This requires:
- A Cloudflare zone and Spectrum Worker-origin application entitlement (currently public beta; plan/zone restrictions apply).
- A TCP Spectrum application targeting the Worker's deployed ID.
- A gRPC hostname and TLS certificate/key available to the container.
- A Worker `connect()` handler and Durable Object `connect()` forwarding both directions with half-close support.
- A verified Rust gRPC listener that terminates TLS and negotiates HTTP/2 (ALPN `h2`).

Do not publish or switch a VPN client to a gRPC profile until that full path is configured and tested. The WebSocket endpoint remains the working transport during this step.

## Build and deploy

Requirements: Docker Desktop, Node.js/npm, Wrangler authenticated to the correct Cloudflare account, and Cloudflare Containers enabled.

```powershell
npm ci
npm run cf-typegen
npm run check
npm test
npm run deploy
```

The Dockerfile builds the pinned Rust engine in a separate builder stage and copies only the executable and required runtime assets into the final Alpine image.

## Verify

```powershell
curl.exe -i https://<worker-host>/
curl.exe -i https://<worker-host>/health
```

A browser GET to `/ws` is not a VLESS test. Verify with an Xray-compatible client using a valid VLESS UUID profile, then test TCP and UDP traffic.

## Security

- Keep `VLESS_UUID` in Worker secrets.
- Use a strong, unique UUID and rotate it if exposed.
- Do not expose the container's internal listener ports directly.
- Keep the Trojan-RS upstream commit pinned and retain its license.
