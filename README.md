# Rust VLESS on Cloudflare Containers

This project runs the Rust Trojan-RS VLESS engine in a Cloudflare Durable Object Container. The container is configured with **both WebSocket and gRPC VLESS listeners** using the same VLESS UUID.

## Runtime

- Rust-only VPN runtime; no Go or Xray process is installed in the container.
- Multi-stage Docker build with a minimal Alpine runtime.
- Standard VLESS UUID authentication; encryption is `none` and no PQC is configured.
- WebSocket listener: container TCP port `8080`, path `/ws`.
- gRPC listener: container TCP port `8082`, service name `GunService`.
- Health endpoint: container TCP port `8081`, path `/health`.
- TCP and UDP forwarding are provided by the pinned Trojan-RS build.

The gRPC service name is set by `GRPC_NAME` and defaults to `GunService`. The Worker currently passes `GunService` to the container.

## Public endpoints and transport availability

### WebSocket

The existing public Worker endpoint remains:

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

### gRPC

The Rust container has a gRPC listener on port `8082` with service name `GunService`, but **the existing HTTP Worker route does not expose it publicly yet**. Public gRPC requires Cloudflare's Spectrum Worker-origin TCP ingress and a Worker `connect()` handler that forwards the raw bidirectional TCP stream to the container. It also requires a TLS certificate/key for the gRPC hostname so the container can negotiate TLS and HTTP/2 (ALPN `h2`).

Spectrum Worker origins are currently public beta. Cloudflare documents availability for Pro and Business zones, or Enterprise zones with Spectrum Enterprise enabled; Free zones are not supported for this ingress path. A zone without Spectrum Enterprise is limited to one Worker-origin application on one TCP port. See the [Cloudflare TCP-to-Worker requirements](https://developers.cloudflare.com/spectrum/how-to/route-tcp-traffic-to-a-worker/) and [bidirectional gRPC example](https://developers.cloudflare.com/workers/examples/bidirectional-grpc/).

Do not switch a client to the gRPC profile until the Spectrum application, TCP `connect()` forwarding, TLS certificate, and real client test are complete.

## Xray-compatible client template

`config.template.json` contains two selectable Xray VLESS outbound profiles:
- `vless-ws`: public Worker WebSocket endpoint.
- `vless-grpc`: intended Spectrum TCP endpoint, using `grpcSettings.serviceName = "GunService"`.

Replace the hostname and UUID placeholders before using it. The default routing rule selects WebSocket; change `outboundTag` to `vless-grpc` only after public gRPC ingress has been configured and tested.

This JSON is a **client configuration template only**. The container runtime uses `container_src/trojan-rs.toml.template`; it does not run Xray.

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

A browser GET to `/ws` is not a VLESS test. Verify with an Xray-compatible client using a valid VLESS UUID profile, then test TCP and UDP traffic.

## Security

- Keep `VLESS_UUID` in Worker secrets; never commit it.
- Use a strong, unique UUID and rotate it if exposed.
- Keep gRPC TLS private keys in a secrets system; never commit certificate private keys.
- Do not expose container listener ports directly.
- Keep the Trojan-RS upstream commit pinned and retain its license.
