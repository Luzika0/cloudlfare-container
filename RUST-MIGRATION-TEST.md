# Experimental Rust VLESS migration

This branch replaces the Xray process with [Trojan-RS](https://github.com/willoong9559/trojan-rs), pinned to upstream commit `667b908d4150faf24ad90d99713f58e8a795b5f7`.

## Included

- Standard VLESS UUID authentication; no ML-KEM/PQC or VLESS decryption secret.
- VLESS over WebSocket at container port 8080, path `/ws`.
- VLESS over gRPC configured at container port 8082, service name `GunService`.
- TCP and standard VLESS UDP support from the upstream implementation.
- A tiny BusyBox health endpoint on port 8081.
- The existing Worker WebSocket ingress remains on `/ws`.

## Important ingress limitation

The current Worker only forwards WebSocket upgrades through `getTcpPort(8080).fetch()`. The gRPC listener is built and configured inside the container, but this branch does **not** claim that public gRPC works through the existing Worker. A separate verified HTTP/2 streaming ingress is required before publishing a gRPC client profile. Do not switch clients to gRPC yet.

## Client profile

For the WebSocket profile, use VLESS UUID authentication with encryption set to `none`, transport `ws`, path `/ws`, and TLS/WSS to the Worker hostname. The UUID remains the same. Profiles using `mlkem768x25519plus` must be changed to `none`.

## Safety

This is an experimental branch, not a production cutover. Keep `main` unchanged until the image builds, the container starts, and a real VLESS WS client successfully passes TCP and UDP tests. The upstream project is MIT-licensed; its license must be retained in redistributed builds.
