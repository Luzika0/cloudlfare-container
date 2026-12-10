# Rust VLESS over WebSocket on Cloudflare Containers

This project runs the Rust Trojan-RS VLESS engine in a Cloudflare Durable Object Container.

## Runtime

- Rust-only VPN runtime; no Go or Xray process is installed in the container.
- Multi-stage Docker build with a minimal Alpine runtime.
- Standard VLESS UUID authentication; encryption is `none`; no PQC is configured.
- VLESS over WebSocket listener: container TCP port `8080`, path `/ws`.
- Health endpoint: container TCP port `8081`, path `/health`.
- TCP and UDP forwarding are provided by the pinned Trojan-RS build.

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

A browser GET to `/ws` is not a VLESS test. Verify with an Xray-compatible client using a valid VLESS UUID profile, then test TCP and UDP traffic.

## Security

- Keep `VLESS_UUID` in Worker secrets; never commit it.
- Use a strong, unique UUID and rotate it if exposed.
- Do not expose container listener ports directly.
- Keep the Trojan-RS upstream commit pinned and retain its license.
