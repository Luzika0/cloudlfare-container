# Rust VLESS runtime and readiness

This branch runs [Trojan-RS](https://github.com/willoong9559/trojan-rs), pinned to upstream commit `667b908d4150faf24ad90d99713f58e8a795b5f7`.

## Included

- Standard VLESS UUID authentication; no ML-KEM/PQC or VLESS decryption secret.
- VLESS over WebSocket at container port 8080, path `/ws`.
- TCP and standard VLESS UDP support from the pinned upstream implementation.
- A single Rust VPN process in the container; no BusyBox HTTP health-server process.
- The Worker checks readiness on the actual Rust listener at port 8080. A 4xx response to the non-upgrade readiness request is treated as proof that the HTTP listener is accepting connections.
- The Worker WebSocket ingress at `/ws`.
- Five-minute container inactivity timeout to reduce repeat cold starts while retaining automatic idle shutdown.
- A new deterministic Durable Object name with the `apac-se` location hint to favor Southeast Asia placement on first creation. Location hints are best-effort.

## Client profile

Use VLESS UUID authentication with encryption set to `none`, transport `ws`, path `/ws`, and TLS/WSS to the Worker hostname. The UUID remains the same. Profiles using `mlkem768x25519plus` must be changed to `none`.

## Verification required before production

Run `npm ci`, `npm run cf-typegen`, `npm run check`, and `npm test`; build the container; deploy to a test Worker; then verify a real VLESS WebSocket client with TCP and UDP traffic. Benchmark cold and warm connection times separately. The upstream project is MIT-licensed; its license must be retained in redistributed builds.
