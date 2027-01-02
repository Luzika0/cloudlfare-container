# IPv4-only VPN egress

Use this option on an isolated staging VPS with the matching Compose and WARP
sources. It affects the network namespace shared by warp and vpn, including
TCP and UDP. It leaves the host, Caddy ingress, Cloudflare edge, client DNS
and phone network settings alone. IPv6-only destinations will fail. Clients
that resolve names themselves may need IPv4-only DNS settings.

Keep the installer's normalized dual-stack wg0.conf. The sidecar derives a
temporary IPv4 profile in /run using the IPv4 address and default route. The
endpoint must have an IPv4 address. Do not disable WARP to switch families.

From deploy/vps, set PNCAM_IPV4_ONLY=1 in .env. First build the sidecar.
Recreating these services disconnects active VPN sessions. Use a maintenance
window for any later rollout. Do not rebuild or pull the VPN image.

```sh
docker compose config --quiet &&
docker compose build warp &&
docker compose up -d --no-deps --no-build --pull never --force-recreate --wait warp vpn &&
docker compose exec -T warp /usr/local/bin/warp-healthcheck &&
docker compose exec -T warp sh -ec 'test "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6)" = 1 && ! ip -6 route get 2606:4700:4700::1111'
```

Compare app startup on the same device and mobile network with the VPN off,
dual stack, then IPv4 only. No transactions are needed. Check ordinary TCP
and UDP clients too. A public website response cannot validate a banking app.

To roll back, set PNCAM_IPV4_ONLY=0 in .env and repeat the commands. The
original profile stays mounted read-only. If startup fails, inspect compose
service status before proceeding. Avoid posting secrets or profiles.
