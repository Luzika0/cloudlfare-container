# Linux VPS load autoscaling design

Status: design proposal. The current VPS Compose deployment remains unchanged until the implementation and migration steps below are completed.

## Goals and compatibility

- Preserve the public hostname, TLS termination in Caddy, VLESS protocol, WebSocket `/ws` path, Trojan-RS engine, and existing admin UI/API.
- Add load-based scaling of Rust VPN engine replicas, with a hard maximum of 10.
- Keep one authoritative SQLite account database and the existing admin gateway as the global admission/quota enforcement point.
- Keep Cloudflare WARP egress mandatory when enabled by the existing deployment configuration.
- Scale down only idle replicas. Never deliberately terminate a replica with active WebSocket sessions.
- Do not change the separate Cloudflare Workers + Containers deployment.

## Current VPS topology and blockers

The existing Compose stack has one `vpn` service, one `warp` network-namespace sidecar, one `admin` service (SQLite and account management), one `gateway.py` WebSocket admission gateway, and Caddy.

Caddy currently routes `/ws` to `admin:8082`. The gateway validates the initial VLESS UUID, enforces account/device/IP/bandwidth rules in the shared SQLite database, then relays to one fixed upstream, `ws://vpn:8080/ws`.

The current `vpn` service uses `container_name: pncam-vless` and `network_mode: service:warp`. This cannot simply be changed to `docker compose up --scale vpn=10`: fixed container names prevent replica naming, and all replicas sharing one network namespace would compete for the same listening port. The admin service's `restart_vpn()` also targets the single hard-coded container name. A naive Compose scale would therefore break deployment and account-change behavior.

## Proposed topology

```text
VLESS clients
   |
   | TLS + WebSocket /ws
   v
Caddy (unchanged public entrypoint)
   |
   v
Admin WebSocket gateway (single admission / relay tier)
   |       |
   |       +---- authoritative SQLite account/session/quota state
   |
   +---- shard 0 gateway upstream ---> WARP sidecar 0 ---> Trojan-RS 0
   +---- shard 1 gateway upstream ---> WARP sidecar 1 ---> Trojan-RS 1
   |                    ...
   +---- shard 9 gateway upstream ---> WARP sidecar 9 ---> Trojan-RS 9
```

The admin gateway stays in front of all engine replicas. It continues to authenticate each initial VLESS UUID and reserve the account's global session slot in SQLite before opening the selected engine WebSocket. Each engine replica gets its own network namespace/WARP sidecar (or a separately validated equivalent egress design) so every Rust listener can bind port 8080 without port collisions. Do not put all Rust replicas in one shared WARP network namespace.

## Stable routing and global account management

The initial VLESS request contains the UUID in its first binary payload, not in the HTTP WebSocket URL. The gateway already buffers this initial payload before admission. After it extracts and validates the UUID, it should select a ready engine shard using a stable hash of the normalized UUID and the current eligible shard set, then relay the exact original VLESS bytes unchanged.

Do not choose a random engine for every connection. Stable UUID-to-shard routing makes troubleshooting and connection locality predictable. More importantly, the gateway's SQLite database remains the authority for all account state; replicas must not have independent account, quota, IP lease, HWID, or session databases.

The existing gateway admission transaction should continue to enforce simultaneous-session limits globally before the upstream is opened. Session records must include the selected shard ID and be deleted on all close/error paths. Bandwidth counters remain global and continue to aggregate both relay directions. Admin disconnect requests must be broadcast/observed by the single gateway, which closes sessions regardless of their selected engine.

The VLESS engine UUID allow-list must be synchronized to every ready replica. Account create/enable/disable/delete operations must update the allow-list on all replicas without requiring all replicas to restart at once. Prefer a mounted read-only shared allow-list generated atomically by the admin service, plus a safe per-replica reload mechanism supported by Trojan-RS; if the Rust engine cannot reload safely, replace replicas one at a time and keep healthy capacity available.

## Load signals and policy

The first version should use observable gateway metrics rather than claiming CPU autoscaling from unavailable Docker metrics:

- active sessions per engine shard;
- new session arrival rate;
- gateway upstream connect failures and timeouts;
- per-shard readiness/health state;
- host CPU, memory, and disk pressure from a host-level collector.

A small host-side autoscaler/agent may query Docker Engine through a restricted local socket proxy and publish authenticated status to the admin service. Do not expose the Docker socket or a Docker API proxy to the public network. The agent must not have arbitrary container create/exec privileges exposed through the admin HTTP API.

Recommended initial policy (configurable; thresholds are starting points to validate with load tests):

| Setting | Initial value | Behavior |
|---|---:|---|
| Maximum engine replicas | 10 | Hard ceiling |
| Minimum engine replicas | 1 | Keep current single-replica baseline |
| Target sessions / replica | 50 | Initial planning threshold; benchmark actual VPS |
| Scale out | 70% of target | Two consecutive 1-minute samples |
| Scale in | Below 30% of target | 10 continuous minutes |
| Cooldown | 3 minutes | Prevent oscillation |
| Scale-out step | +1 replica | One at a time |
| Scale-in step | -1 replica | Drain one at a time |

The target session count must be calibrated to the VPS CPU/RAM/network budget and Trojan-RS load test results. Ten replicas are a maximum, not a recommendation to run ten on a 1 vCPU / 1 GiB VPS. The current Compose limits total more than the host's available resources if replicated; the autoscaler must enforce host resource headroom and refuse scale-out when capacity is insufficient.

## Safe scale-out

1. Collect a fresh sample from the gateway and host agent.
2. If the scale-out condition is met and host capacity is sufficient, allocate the next stable shard ID below 10.
3. Create/start that shard's dedicated WARP sidecar and Trojan-RS container using the existing pinned image/configuration and hardened container settings.
4. Wait for the WARP health check and Rust TCP listener readiness on port 8080.
5. Synchronize the current enabled UUID allow-list.
6. Mark the shard ready and eligible for new gateway sessions only after all checks pass.
7. If any step fails, mark the shard unhealthy, remove it from routing, clean up its partial resources, and leave existing healthy shards serving traffic.

## Safe scale-in and recovery

1. Select only a ready shard with zero active sessions and no pending upstream handshake.
2. Mark it draining so the gateway sends no new sessions to it.
3. Wait for its active-session count to remain zero.
4. Stop the Rust engine, then its dedicated WARP sidecar, and release the shard slot.
5. If no shard is idle, do not scale in. Do not force-close active sessions to satisfy the desired replica count.

When a shard fails health checks, stop routing new sessions to it. Existing WebSockets on a failed process cannot be migrated; clients must reconnect. The gateway should release stale session rows after detecting closed upstream sockets, and it must not count dead sessions indefinitely. Recovery must preserve global quotas and device/IP limits.

## Resource and cost guardrails

- Keep the current single-replica deployment as the default.
- Make the maximum replica count configurable, with a hard upper bound of 10.
- Add host-level minimum free memory and CPU-load guardrails before scale-out.
- Set per-replica CPU/memory limits from actual VPS capacity; do not copy the existing 256 MiB / 1 CPU limit blindly to ten replicas.
- Reserve memory for the host, Docker, Caddy, admin/SQLite, DNS cache, WARP, and monitoring agent.
- Do not automatically scale to ten on the user's current small 1 vCPU / 1 GiB profile. For that profile, additional replicas are likely to increase contention and worsen Cambodia latency rather than improve it.
- Expose current/desired/ready/draining replicas, active sessions per shard, scale reason, last action, cooldown, and host resource headroom in authenticated admin status.

## Implementation and migration sequence

1. Add unit tests for shard selection, max-10 enforcement, cooldown/hysteresis, readiness gating, drain behavior, stale session cleanup, and global account admission.
2. Refactor `gateway.py` from one `UPSTREAM` URL to a registry of healthy shard upstreams. Preserve the current single-upstream default when autoscaling is disabled.
3. Add shard-aware session bookkeeping and tests proving that device limits, IP limits, expiry, bandwidth quotas, disconnects, and admin API output remain global.
4. Replace the single `vpn` Compose service with an explicitly managed shard template/agent and one isolated WARP network namespace per engine replica. Keep the existing single-shard service as a rollback path.
5. Update account UUID synchronization and engine reload/replacement so every ready shard receives account changes safely.
6. Add host-side autoscaler/agent with least-privilege Docker access, authenticated local control channel, resource guardrails, and audit logs.
7. Add admin-only autoscaler status; do not expose scale controls without admin authentication.
8. Test with two replicas first, including simultaneous sessions for the same UUID, quota boundaries, device/IP limits, account disable/delete, WARP loss, replica crash, and active-session drain.
9. Run load tests on the actual VPS and measure CPU, memory, throughput, jitter, packet loss, and Cambodia client latency. Increase the configured ceiling only when host capacity supports it.

## Rollback

Autoscaling must be disableable with one environment setting. On rollback, stop creating new replicas, drain idle replicas, and return routing to the original single `vpn` upstream. Keep the existing SQLite volume, UUID file, WARP profile, Caddy data, and admin configuration unchanged. Never run `docker compose down -v` as part of scaling or rollback.

## Non-goals

- No Kubernetes requirement.
- No protocol, TLS, hostname, VLESS UUID, or `/ws` path changes.
- No independent per-replica account databases.
- No forced termination of healthy active VPN sessions.
- No claim that ten replicas are viable on a 1 vCPU / 1 GiB VPS.
- No change to the Cloudflare deployment.
