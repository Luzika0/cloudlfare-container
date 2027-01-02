# IPv4-only PN-CAM

On this branch all six Compose services default to IPv4. The engine shares
the WARP network namespace. Caddy publishes TCP 80/443 and UDP 443 on
0.0.0.0. The other containers have no IPv6 networking either. The host,
external proxies and client devices are outside this scope. Do not point
clients at an IPv6-only origin. Clients that use external DNS can still
receive AAAA records. IPv6-only destinations cannot work through this VPN.

Keep the normalized wgcf profile. A temporary runtime copy uses only IPv4
addresses, routes and the peer A record. The DNS cache uses IPv4 transport.
PNCAM_IPV4_ONLY=0 is a rollback switch for the tunnel only.

## Verification before rollout

Run bash deploy/vps/test-ipv4-network.sh on a disposable Docker test host.
It tests a private WireGuard peer, temporary keys and a simulated trace
response. It does not register or reuse a live WARP account.

Before production, use a drained staging VPS with a separate profile and
matching source. Verify WARP health, real client connectivity and app startup.
The updater requires an explicit --maintenance argument and a separate
source checkout. It recreates all six services, disconnecting active users.
It retains existing images except WARP, backs up configuration under /root,
and attempts rollback on failure. The printed rollback script restores the
previous configuration and WARP tag. Failed startup logs are in warp.log in
the same private directory. Do not post keys or raw profiles.
