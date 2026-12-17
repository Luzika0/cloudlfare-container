# VPS validation

The GitHub Actions workflow `.github/workflows/vps-validate.yml` checks:

- Python syntax for the standalone admin API and WebSocket gateway.
- SQLite-backed regression tests for active IP leases, first-use expiry, quota rejection, and bandwidth persistence.
- Regression tests proving client-supplied `CF-Connecting-IP` and `X-Real-IP` headers cannot spoof the DNS-only VPS client address.
- Inline dashboard JavaScript syntax validation with Node.js.
- POSIX shell syntax for the installer, updater, WARP entrypoint/health check, DNS cache entrypoint, and Rust container entrypoint.
- Docker Compose interpolation and configuration using a CI-only `.env`.
- Caddy reverse-proxy configuration validation, including the trusted TCP-peer client IP headers.
- Build of the standalone Python/SQLite admin image.

Before a real VPS release, also test the complete interactive installer on clean Ubuntu 22.04, Ubuntu 24.04, and Alpine 3.25 hosts. Confirm Cloudflare DNS is created with `proxied=false`, Caddy obtains a publicly trusted certificate, the admin setup token works once, and account changes restart the VPN container with the updated UUID list.

The companion workflow `.github/workflows/vps-deployment-checks.yml` also runs dual-stack profile unit tests and deployment-contract checks for mandatory fail-closed WARP, profile reuse, WARP/VPN namespace recreation, Caddy client-IP trust, and the documented update flow.
The Rust runtime image itself is built by `.github/workflows/rust-container-build.yml`; the VPS validation workflow avoids compiling that same image a second time without BuildKit cache.

A successful CI run does not replace those live OS, DNS, certificate, and VLESS-client integration tests.
