# 🖥️ PN-CAM — Linux VPS deployment

> **VPS only:** this guide installs the standalone Docker Compose deployment on a Linux VPS. For Cloudflare Workers + Containers, follow the [Cloudflare deployment guide](../../README.md#cloudflare-containers-deployment).

## 📚 Quick navigation

- [🚀 Quick installation](#quick-installation)
- [🐧 Supported Linux distributions](#supported-linux-distributions)
- [🌐 DNS, firewall, and TLS](#dns-firewall-and-tls)
- [👤 Admin panel and accounts](#admin-panel-and-account-management)
- [🔑 Client connection settings](#vless-client-connection)
- [🛠️ VPS operations](#vps-operations)
- [📦 Resource defaults](#resource-defaults)
- [🔒 Security](#security-notes)

This is a standalone VPS deployment of the Rust VLESS-over-WebSocket engine. It does not use Cloudflare Workers, Durable Objects, or Cloudflare Containers.

## Supported Linux distributions

The installer detects the Linux distribution from `/etc/os-release` and installs Docker Engine plus Docker Compose using the matching package manager/service manager.

| Operating system | Version policy |
|---|---|
| Ubuntu | All releases with supported APT repositories and Docker Engine compatibility |
| Debian | All releases with supported APT repositories and Docker Engine compatibility |
| AlmaLinux / Rocky Linux | All releases with supported DNF/YUM repositories and Docker Engine compatibility |
| CentOS Stream | All Stream releases with supported DNF repositories and Docker Engine compatibility |
| Fedora | All releases with supported DNF repositories and Docker Engine compatibility |
| Oracle Linux | All releases with supported DNF/YUM repositories and Docker Engine compatibility |
| Alpine Linux | All releases whose APK repositories provide Docker, OpenRC integration, and Compose |
| Arch Linux | Rolling releases with current Pacman repositories |
| openSUSE | Leap and Tumbleweed releases with supported Zypper repositories |

There are no hard-coded OS version-number allowlists in the installer for these distributions. It checks the distribution family and required package/service tools instead. Actual installation still depends on the selected release having working package repositories and being supported by the Docker Engine/Compose packages or Docker's official installation script. End-of-life releases, archived mirrors, and releases no longer supported by Docker cannot be guaranteed to install successfully.

Ubuntu and Debian use APT, RHEL-family systems and Fedora use DNF/YUM with Docker's installation repository, Alpine uses APK/OpenRC, Arch uses Pacman/systemd, and openSUSE uses Zypper/systemd. The installer requires root privileges, Python 3, outbound HTTPS access, and a working init system supported by the distribution. Unsupported derivatives are rejected rather than guessed.

**Windows and macOS are not native installer targets.** Run the installer inside a supported Linux VPS or Linux virtual machine.

The installer installs Docker Engine and the Docker Compose plugin on the host. **All PN-CAM application services are then built and managed by Docker Compose.** SQLite is embedded in the admin service; it does not need a separate database container. The installer also enables persistent TCP BBR with the `fq` queue discipline when the running kernel supports BBR; unsupported kernels retain their existing TCP settings. Cloudflare WARP is mandatory for Rust VLESS outbound traffic. If no profile is found, the installer downloads a pinned `wgcf` release, verifies its published SHA-256 checksum, asks you to accept Cloudflare Terms of Service, registers a WARP device, and generates the WireGuard profile automatically. Existing profiles and wgcf account files are reused when available. The profile private key is stored root-only in the deployment directory.

## What Docker Compose runs

| Service | Purpose |
|---|---|
| `warp` | Mandatory Cloudflare WARP WireGuard egress namespace; provides the private `vpn` network alias |
| `vpn` | Rust VLESS WebSocket engine; shares the mandatory WARP namespace |
| `dns-cache` | Local Unbound DNS cache; prewarms common YouTube, Google, Facebook, Instagram, and WhatsApp hostnames |
| `admin` | Admin API and web panel; SQLite database stored on a persistent volume |
| `docker-proxy` | Private, restricted Docker API proxy used to restart the VPN after account changes |
| `caddy` | Public HTTPS reverse proxy and automatic certificate renewal |

Caddy routes `/admin` and `/api/*` to the admin service. The `/ws` route goes through the admin admission gateway, which validates account access and forwards accepted WebSocket sessions to the Rust VPN engine. Port 8080 is not published publicly. The VPN container sends DNS queries to the private `dns-cache` service; the resolver is not exposed to the public internet.

## DNS, firewall, and TLS

The installer uses your Cloudflare API token to list active zones and create or update an A record pointing to the VPS public IPv4 address. It explicitly sets `proxied=false` (DNS-only / grey cloud).

Required Cloudflare API token permissions:

- Zone → Zone → Read
- Zone → DNS → Read
- Zone → DNS → Edit

The token is used by the installer only and is not written to the deployment files.

Because this deployment is DNS-only, Caddy obtains a normal publicly trusted Let's Encrypt certificate. A Cloudflare Origin CA certificate is not trusted by ordinary VPN clients when they connect directly to a DNS-only VPS; Origin CA is intended for the Cloudflare-proxy-to-origin connection.

The VPS is reached directly, not through Cloudflare's reverse proxy. Caddy removes incoming `CF-Connecting-IP`, `X-Forwarded-For`, `X-Real-IP`, and `X-PNCAM-Client-IP` headers. It sets `X-Forwarded-For` from the TCP peer for admin login throttling and sets `X-PNCAM-Client-IP` from that same peer for VPN per-IP limits. The admission gateway trusts only the Caddy-overwritten `X-PNCAM-Client-IP`; client-supplied forwarding headers are not trusted.

Before installation, allow inbound **TCP 80 and TCP 443** in the VPS provider firewall and host firewall. UDP 443 is optional for HTTP/3; the VLESS WebSocket connection uses TCP 443. The DNS record must resolve to this VPS.

## Quick installation

### Before you start

- A supported Linux VPS with root access and a public IPv4 address.
- A domain/zone managed by Cloudflare.
- Inbound **TCP 80 and TCP 443** open at both your VPS provider and host firewall.
- A Cloudflare API token scoped to the DNS zone with Zone Read, DNS Read, and DNS Edit permissions.
- Recommended: at least 1 vCPU and 1 GiB RAM. The initial Rust image build may need more memory than the running VPN service.

### 1. Run the installer as root

```sh
sh -c "$(curl -fsSL https://raw.githubusercontent.com/Luzika0/cloudlfare-container/main/deploy/vps/install.sh)"
```

### 2. Follow the installer prompts

The installer will:

1. Detects one of the supported Linux distributions listed above and installs Docker/Compose using its package manager and service manager.
2. Requests your Cloudflare API token without echoing it. Use a token scoped to the intended zone with Zone → Zone → Read, Zone → DNS → Read, and Zone → DNS → Edit. The token is used for setup and is not written to disk.
3. Prints active zones as a numbered list, for example `1) kh-host.site`. Enter the number for your zone.
4. Prompts for a hostname, for example `vpn.kh-host.site`, or `@` to use the zone apex.
5. Creates or updates a DNS-only A record to the VPS public IPv4 address.
6. Downloads the VPS deployment into `/opt/pncam-vps`.
7. Generates a bootstrap VPN UUID and a one-time admin setup token.
8. Ensures a complete dual-stack WARP profile exists. On upgrades it first reuses the deployed `warp/wg0.conf`, then checks `/root/warp-setup/wgcf-profile.conf` and `/root/warp-setup/wg0.conf`; otherwise it downloads and checksum-verifies `wgcf`, asks you to accept Cloudflare Terms of Service, registers a WARP device, and generates the profile. You can supply another profile path with `PNCAM_WARP_PROFILE=/path/to/wg0.conf`. The normalizer validates the interface key, peer key, endpoint, IPv4/IPv6 addresses, and both default routes, stores the profile with mode `600`, and never prints the private key. It reuses the existing wgcf account to regenerate an IPv6-enabled profile when the saved deployment copy is IPv4-only; it does not silently register a new account.
9. Validates Compose, builds the stack, recreates `warp` and `vpn` together plus Caddy, waits for the mandatory dual-stack WARP health check, and verifies the VLESS WebSocket listener returns `101 Switching Protocols`.

### 3. Create your administrator account

After the installer finishes, open the admin URL it prints. Enter the one-time setup token shown in the terminal and create an administrator password of at least 12 characters. Keep the token and password private. The admin password is stored as a salted PBKDF2 hash in SQLite.

## Admin panel and account management

- Create accounts with generated or supplied VLESS UUIDs.
- Set simultaneous connection limits, registered HWID limits, active client IP limits, validity days, and bandwidth quotas per account (0 = unlimited for the quota-style limits).
- Enable, disable, rename, and delete accounts.
- View current WebSocket sessions and disconnect all sessions for an account.
- Register device fingerprints when the client sends an `X-HWID`, `X-Device-Fingerprint`, or `X-Device-ID` WebSocket handshake header (with optional `X-Device-Model`/`X-Device-Name`, `X-Device-OS`/`X-OS`, and client-name/version metadata).
- Limit simultaneous active client IPs per account; connections from the same IP share one slot, which is released after its last session closes. The dashboard's **Reset IPs** action disconnects the account's active sessions and releases all its IP slots.
- Set validity in days; the countdown starts on first use, and expiry disconnects/rejects sessions.
- Set upload + download bandwidth quotas in decimal GB and view persisted usage.
- Inspect device metadata, ban/unban fingerprints, and clear registrations while retaining bans.
- Generate VLESS links and QR codes.

The VPS admin container runs a small WebSocket admission gateway in front of the Rust engine. It validates the UUID from the initial VLESS request, enforces account status and simultaneous-session limits, and records device metadata when a client supplies a fingerprint header. SQLite stores account limits, first-use expiry, bandwidth usage, active client-IP leases, device registrations, bans, and active-session rows. Client IP slots are shared by all sessions from the same IP and released when the last session from that IP disconnects. A validity countdown begins on the first accepted VPN connection. Changing validity on an already-used account can restart the countdown from the current time. Bandwidth counts both upload and download WebSocket payload bytes; usage is persisted in batches and flushed when sessions close. Account creation, enable/disable, expiry changes, bandwidth changes, and deletion are enforced by the gateway and synchronized with the VPN engine as needed.

**Client compatibility note:** standard VLESS clients do not all send device fingerprint headers. Simultaneous connection limits, client-IP limits, expiry, bandwidth accounting, and online-session counts work without those headers; HWID registration and HWID-limit enforcement require a client that sends one of the supported headers.

## VLESS client connection

The easiest method is to copy the VLESS share link or scan the QR code from the VPS admin panel, then import it into your VLESS-compatible client. If configuring manually, use these values:

| Setting | Value |
|---|---|
| Protocol | VLESS |
| Address | The Fixed VPN address: 104.18.36.89 |
| Port | 443 |
| UUID | Copy from the admin panel |
| Encryption | none |
| Transport | WebSocket |
| WebSocket path | `/ws` |
| TLS | Enabled |
| SNI | The hostname selected during installation |
| WebSocket Host | The hostname selected during installation |

The admin panel generates a share link using the fixed VPN address `104.18.36.89` as the connection address and the installed hostname for TLS SNI and WebSocket Host:

```text
vless://UUID@104.18.36.89:443?encryption=none&security=tls&sni=vpn.example.com&type=ws&host=vpn.example.com&path=%2Fws#PN-CAM-VPS
```

## Cloudflare WARP outbound wrapper

WARP is mandatory for all outbound traffic created by the Rust VLESS engine. The installer uses a wgcf-generated WireGuard profile and an isolated Docker sidecar; the Rust container shares that sidecar's network namespace. Caddy, the admin gateway, DNS cache, account enforcement, and persistent volumes remain separate.

On upgrades, the installer first reuses the currently deployed `/opt/pncam-vps/deploy/vps/warp/wg0.conf` to preserve the active WARP identity, then checks `/root/warp-setup/wgcf-profile.conf` and `/root/warp-setup/wg0.conf`. If neither exists, it downloads the pinned wgcf release, verifies its SHA-256 checksum, asks you to accept Cloudflare Terms of Service, registers a WARP device, and generates a profile. An existing `/root/warp-setup/wgcf-account.toml` is reused to avoid unnecessary device registrations. You may supply a profile elsewhere with `PNCAM_WARP_PROFILE=/path/to/wg0.conf`. The installer preserves both the IPv4 and IPv6 interface addresses and routes `0.0.0.0/0` plus `::/0` through the same WireGuard tunnel. It removes profile DNS overrides, stores the profile with mode `600`, and enables IPv6 only inside the isolated WARP network namespace. The WARP health check requires successful IPv4 and IPv6 requests to Cloudflare's trace endpoint with `warp=on`; VLESS does not start if either family is unavailable. The VPN shares the WARP namespace, so IPv6 is not allowed to fall back to the VPS's direct network route. When upgrading an existing IPv4-only deployment, recreate both `warp` and `vpn` together so the new network namespace and IPv6 routes are applied: `docker compose up -d --force-recreate warp vpn`.

If the WARP check fails, VLESS will not start. Do not bypass or disable the health check: this deployment has no supported direct-egress mode. WARP can change routing latency and throughput, so measure client performance after deployment. The VPN shares the WARP network namespace and must never be allowed to fall back to the VPS direct route.

## Updating an existing VPS safely

Run this on the VPS as root. The preferred update path is the repository's VPS updater. Download and run it as root; it creates a root-only backup, preserves `.env` and custom Caddyfile content while migrating the default trusted-header rules, and prefers the currently deployed WARP identity, validates a dual-stack profile, pulls the latest Rust image, rebuilds local support services, explicitly recreates `warp` and `vpn` together, recreates Caddy to apply the updated trusted-header rules, and verifies WARP egress plus the VLESS WebSocket 101 response:

```sh
curl -fsSL https://raw.githubusercontent.com/Luzika0/cloudlfare-container/main/deploy/vps/update.sh -o /tmp/pncam-vps-update.sh
sh /tmp/pncam-vps-update.sh
```

The updater refuses to restart services if it cannot prepare a dual-stack profile. It first tries the currently deployed profile, then the saved `/root/warp-setup/wgcf-profile.conf` and `/root/warp-setup/wg0.conf`. If none is dual-stack, resolve that profile prerequisite before retrying; it does not silently create a replacement WARP identity.

The manual overlay procedure below is an alternative when you need to update deployment files without running the updater:

```sh
set -eu
cd /opt/pncam-vps/deploy/vps
umask 077

BACKUP="/root/pncam-vps-before-update-$(date +%Y%m%d-%H%M%S).tar.gz"
tar -czf "$BACKUP" .
chmod 600 "$BACKUP"
echo "Backup saved: $BACKUP"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
curl -fsSL https://github.com/Luzika0/cloudlfare-container/archive/refs/heads/main.tar.gz -o "$TMP/main.tar.gz"
tar -xzf "$TMP/main.tar.gz" -C "$TMP"
SRC="$TMP/cloudlfare-container-main/deploy/vps"

test -f "$SRC/install.sh"
test -f "$SRC/warp/prepare-profile.py"
test -f "$SRC/warp/entrypoint.sh"
test -f "$SRC/warp/healthcheck.sh"

# Overlay tracked deployment files. Existing .env and warp/wg0.conf stay in place.
cp -a "$SRC/." /opt/pncam-vps/deploy/vps/
chmod 600 .env warp/wg0.conf

docker compose config -q
docker compose pull vpn
docker compose up -d --build --remove-orphans
docker compose up -d --force-recreate warp vpn
docker compose up -d --force-recreate caddy
docker compose ps
```

### Upgrade an existing IPv4-only WARP profile

The current deployment requires a dual-stack profile. If `/root/warp-setup/wgcf-profile.conf` already contains both an IPv4 and IPv6 address plus both default routes, prepare and install it as follows:

```sh
cd /opt/pncam-vps/deploy/vps
python3 warp/prepare-profile.py /root/warp-setup/wgcf-profile.conf /tmp/wg0-dualstack.conf
install -m 600 /tmp/wg0-dualstack.conf warp/wg0.conf
docker compose config -q
docker compose up -d --force-recreate warp vpn
docker compose ps
```

If the saved profile is IPv4-only, do not copy it into place. Use the installer to regenerate a dual-stack profile from the existing `/root/warp-setup/wgcf-account.toml`; it will not silently register a new WARP device. If no reusable account or dual-stack profile exists, stop and resolve that prerequisite before restarting the VPN.

### Verify the live WARP tunnel

```sh
# Both addresses must be present.
docker exec pncam-vps-warp ip -4 addr show dev wg0
docker exec pncam-vps-warp ip -6 addr show dev wg0

# Both default routes must be allowed through WireGuard.
docker exec pncam-vps-warp wg show wg0 allowed-ips

# Both commands must print warp=on.
docker exec pncam-vps-warp sh -lc 'curl -4fsS --max-time 15 https://www.cloudflare.com/cdn-cgi/trace | grep -E "^(ip|warp)="'
docker exec pncam-vps-warp sh -lc 'curl -6fsS --max-time 15 https://www.cloudflare.com/cdn-cgi/trace | grep -E "^(ip|warp)="'

# WARP must be healthy and the VPN container must be running.
docker inspect pncam-vps-warp --format '{{.State.Health.Status}}'
docker compose ps
```

The VLESS WebSocket endpoint should also return `HTTP/1.1 101 Switching Protocols` when tested through the private admin-to-VPN network path. Test a real client after the server-side checks pass.

**Data safety:** these update commands do not run `docker compose down -v`. Never use `down -v` for an update; it deletes the persistent account database, UUID data, and Caddy certificate volumes.

## VPS operations

Run these commands on the VPS:

```sh
cd /opt/pncam-vps/deploy/vps

# Status
docker compose ps

# Logs
docker compose logs -f

# DNS cache health and warm-up activity
docker compose ps dns-cache
docker compose logs --tail=100 dns-cache

# Query the local resolver from the VPN container
docker compose exec vpn sh -c 'cat /etc/resolv.conf; getent ahostsv4 youtube.com; getent ahostsv4 facebook.com'

# Pull the latest published Rust VPN image and rebuild local support images
docker compose pull vpn
docker compose up -d --build --remove-orphans

# Stop containers but keep persistent data
docker compose down
```

Persistent SQLite account data, the VLESS UUID list, and Caddy certificates are stored in named Docker volumes. The WARP profile is stored separately at `deploy/vps/warp/wg0.conf` with root-only permissions; do not publish or share it. **Do not run `docker compose down -v`** unless you intend to delete those volumes and all stored data.

## Automatic VPS RAM scaling

The admin container runs a small memory controller for the existing Docker services. It monitors host `MemAvailable` plus the live memory usage of these allow-listed containers:

- `pncam-vps-admin`: admin API and WebSocket admission gateway.
- `pncam-vless`: Trojan-RS / VLESS WebSocket engine.
- `pncam-vps-caddy`: public HTTPS reverse proxy.

When a service stays above 75% of its current memory ceiling for three checks, the controller raises that container's live Docker memory limit by 64 MiB. It does not restart the service, create replicas, change CPU limits, or alter VLESS/WebSocket routing. The controller only grows a limit when the host still has the configured free-memory reserve plus headroom. If the host is short on RAM, it logs that scaling was blocked rather than risking host-wide out-of-memory conditions.
The default 1 GiB VPS policy keeps 96 MiB as a host reserve plus 32 MiB of extra headroom before each 64 MiB increase. If the machine cannot preserve that amount, it deliberately leaves the service limit unchanged.

After a service stays below 35% for 15 minutes, its limit can step down by 64 MiB, never below its configured baseline. A five-minute cooldown prevents rapid oscillation. Defaults cap the admin/gateway at 192 MiB, Trojan-RS at 512 MiB, and Caddy at 256 MiB. These are ceilings, not guaranteed allocations; the VPS provider must supply enough physical RAM.

The autoscaler uses the existing private Docker socket proxy. It only issues stats/inspect/update requests for the three fixed container names; it does not expose a new public API. Host `/proc/meminfo` is mounted read-only so the controller can use `MemAvailable`.

Set `PNCAM_AUTOSCALE_ENABLED=0` in `.env` to disable it. Tune `PNCAM_AUTOSCALE_HOST_RESERVE_MB`, `PNCAM_AUTOSCALE_HEADROOM_MB`, the admin/Caddy `*_MIN_MB` and all `*_MAX_MB` values (the VPN baseline follows `VPN_MEMORY_LIMIT`), and thresholds in `.env` if your VPS has a different RAM size. Increasing a Docker memory ceiling cannot add physical RAM: if the host has no safe headroom, upgrade the VPS memory or reduce workload instead.

## Resource defaults

The default profile targets a **1 vCPU / 1 GiB RAM VPS**. Memory limits are ceilings, not reservations. The six baseline container memory ceilings total 768 MiB, leaving roughly 256 MiB outside those limits for the host OS, Docker Engine, and other overhead. The autoscaler may raise the admin, VPN, and Caddy ceilings only when host memory headroom permits. Actual headroom varies with host usage:

| Service | CPU limit | Memory limit |
|---|---:|---:|
| `warp` (WireGuard sidecar) | 0.10 CPU | 64 MiB |
| `vpn` (Rust VLESS engine) | 1 CPU | 256 MiB |
| `admin` (Python + SQLite + WebSocket gateway) | 1 CPU | 96 MiB baseline; autoscale to 192 MiB |
| `dns-cache` (Unbound resolver + cache) | 0.10 CPU | 64 MiB |
| `docker-proxy` | 0.10 CPU | 128 MiB |
| `caddy` | 0.50 CPU | 160 MiB baseline; autoscale to 256 MiB |

The DNS resolver caches positive answers, refreshes popular records before expiry, serves eligible expired cache entries while refreshing them, and warms common app domains at startup and every five minutes. Set `DNS_WARM_INTERVAL` in `.env` to change the interval in seconds (default `300`). This can reduce repeated DNS lookup delay when opening common apps, but it cannot eliminate the first cold lookup for every unique hostname or the TCP/TLS handshake to a destination. It does not create extra VPN tunnels or change the VLESS protocol. The resolver uses the private Docker network address `172.20.0.53`; keep that subnet available when changing the Compose network configuration.

The VPN server defaults are:

| Environment variable | Default | Purpose |
|---|---:|---|
| `VPN_CPUS` | `1` | CPU limit for the VPN container |
| `VPN_MEMORY_LIMIT` | `256m` | Memory limit for the VPN container |
| `PNCAM_SERVER_MAX_CONNECTIONS` | `3200` | Maximum concurrent connections |
| `PNCAM_SERVER_MAX_TLS_HANDSHAKES` | `512` | Maximum concurrent TLS handshakes |
| `PNCAM_SERVER_MAX_CONNECTIONS_PER_IP` | `3200` | Maximum connections from one IP |
| `PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS` | `10` | Graceful shutdown timeout in seconds |

These are configurable in `.env` at `/opt/pncam-vps/deploy/vps/.env`. Compose uses the defaults above when a variable is unset; explicit values in `.env` take precedence. The installer also updates the previous installer-generated resource defaults when upgrading an existing deployment, while preserving customized values.

Container CPU and memory values are **limits, not reservations**. The listed service limits are independent ceilings and do not mean the VPS has that much physical memory or CPU available. The operating system, Docker Engine, filesystem cache, and image builds need additional resources. The Rust image's first build can use substantial RAM; a 512 MiB VPS may run out of memory during compilation. A 1 GiB-or-larger VPS is recommended, and temporary swap or building the image on a larger machine can help on smaller VPS plans. Measure actual usage before changing limits.

## Security notes

- The VPN engine is not exposed directly to the public internet.
- The Docker API proxy is attached only to the private Compose network and is not published to a host port. It is configured for container operations and POST requests so the admin service can restart the VPN container. Access to Docker's API is highly privileged; keep the admin service and VPS patched and use a strong admin password.
- The installer stores the generated setup token in the root-only `.env` file (mode 600) and prints it once for first-run setup. It does not install unrelated server applications. Docker Engine, its container runtime, and the Compose-managed VPN support services are required for this deployment. On updates, Compose can remove obsolete containers belonging to this PN-CAM Compose project; it must not remove unrelated Docker projects or host packages.
- Do not publish `.env`, the SQLite volume, or the one-time setup token.
