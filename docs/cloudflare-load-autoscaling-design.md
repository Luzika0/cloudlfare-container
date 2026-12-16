# Cloudflare Container load autoscaling design

Status: architecture proposal; not enabled in production.

## Goals

- Keep the public endpoint `wss://<worker-host>/ws`, VLESS protocol, TLS, WebSocket path `/ws`, Trojan-RS image, and the existing Cloudflare Workers + Containers deployment.
- Add load-based horizontal scaling with a hard cap of 10 Trojan-RS Container instances.
- Preserve account UUIDs, account expiry, bandwidth quotas, simultaneous-connection limits, IP restrictions, admin login, and the existing dashboard/API.
- Scale down only by stopping idle instances. Never terminate an instance that still owns active WebSocket sessions.
- Keep the existing Linux VPS deployment independent.

## Important platform constraint

The current Container uses `scheduling_policy: "durable_object"`. Each named Durable Object controls its own Container lifecycle. The existing `MyContainer` name `vless-ws-apac-se` is one logical instance; it is not a pool. The Durable Object scheduling policy does not provide a `max_instances` autoscaling setting. The pool must be managed by Worker/DO code using stable, explicitly named instances.

This design does not add Kubernetes. Kubernetes cannot manage Cloudflare Durable Object Containers.

## Proposed topology

```text
VLESS clients
     |
     | wss://host/ws (unchanged)
     v
Cloudflare Worker (edge router)
     |
     +---- ControlPlane DO (one authoritative SQLite store)
     |       - accounts, admin tokens, VPN settings
     |       - account admission / global session counters
     |       - bandwidth accounting and IP/device policy
     |       - autoscaler state and pool membership
     |
     +---- WebSocket router
             |
             +---- TrojanShard DO 0 ---- Container 0 (Trojan-RS)
             +---- TrojanShard DO 1 ---- Container 1 (Trojan-RS)
             |             ...
             +---- TrojanShard DO 9 ---- Container 9 (Trojan-RS)
```

The control plane is not in the bulk traffic path. It handles account policy and low-volume control operations. Each established WebSocket carries data directly between the edge-facing shard DO and its own Trojan-RS Container.

## Routing and account consistency

A VLESS UUID is inside the first binary VLESS request, not in the HTTP WebSocket upgrade URL. Therefore the edge Worker cannot select a shard from the request URL alone.

The WebSocket router must buffer only the initial VLESS request bytes, validate the UUID format, ask the control plane for the account's stable shard assignment, and then relay the original bytes unchanged to that shard. The UUID must not be rewritten. Invalid or disabled accounts are rejected before a long-lived upstream session is created.

Use a stable account-to-shard assignment (rendezvous/consistent hashing) so every connection for one UUID reaches the same shard. Do not use random per-connection routing: it would split per-account state and make device/session limits inconsistent. Rebalancing assignments must be explicit and must not move existing sessions.

The control plane remains the single authority for account records and atomically admits/releases sessions. This is required to preserve simultaneous connection limits, registered IP limits, expiry, and bandwidth quotas across all 10 shards. Shards must not maintain independent writable copies of account records.

## Load signal and autoscaling policy

Cloudflare's current Container API does not expose a reliable per-container CPU percentage to this Worker design. The first implementation should therefore use application-level load signals, not pretend to have CPU-based HPA:

- active WebSocket sessions per shard;
- accepted/rejected handshakes and readiness failures;
- connection count divided by a configurable target session capacity;
- recent session arrival rate as a secondary signal.

Recommended conservative initial policy (all thresholds configurable and validated):

| Setting | Initial value | Behavior |
|---|---:|---|
| Maximum instances | 10 | Hard ceiling; never create shard index 10 or higher |
| Minimum instances | 1 | Keep the existing APAC shard as the initial pool member |
| Target active sessions / shard | 50 | Initial planning threshold only; calibrate with load tests for the 256 MiB / 0.0625 vCPU profile |
| Scale out | 70% of target | Require two consecutive 1-minute samples |
| Scale in | Below 30% of target | Require 10 continuous minutes |
| Cooldown | 3 minutes | Prevent rapid oscillation after a scale action |
| Scale-out step | +1 shard | Add capacity gradually; never exceed 10 |
| Scale-in step | -1 shard | Drain one shard at a time |

These are starting values, not claims about tested Trojan-RS capacity. Load-test the actual instance size before raising the target. A 10-instance ceiling is not a promise that the account has quota or budget for 10 simultaneously running Containers.

## Safe scale-out

1. Autoscaler reads fresh shard heartbeats and active-session counts.
2. If the scale-out condition is met, it reserves the next free stable shard ID, subject to the hard cap of 10.
3. The new shard starts its Container and waits for the TCP listener on port 8080.
4. The shard reports ready; only then may the router assign new accounts/connections to it.
5. New account assignments use stable hashing across the ready shard set. Existing account assignments are not silently changed.

If a shard fails readiness, it is marked unavailable and is not selected. A failed scale-out must not make the current healthy shard unavailable.

## Safe scale-in and failures

1. Select only a shard with zero active sessions and no in-flight handshake.
2. Mark it draining so no new account assignment or connection is routed to it.
3. Wait for its active-session count to remain zero, then stop its Container and release the pool slot.
4. Never force-close active VPN sessions just to meet a scale-in target.

For an unhealthy shard, stop sending new connections to it and mark its accounts for reassignment only after the router/control plane can preserve the global account limits. Existing TCP/WebSocket sessions on a failed Container cannot be migrated; clients must reconnect. Health recovery therefore protects new sessions, not established sessions.

## Account-management migration

The current `MyContainer` class owns both the Container and the account-management SQLite data. Creating ten instances of this class without refactoring would create ten independent account databases and break quotas and dashboard consistency.

Before enabling the pool:

1. Introduce a dedicated control-plane Durable Object with a single authoritative SQLite database.
2. Move account, settings, admin-token, session-admission, IP registration, and bandwidth-accounting operations behind control-plane RPC methods.
3. Add a shard Durable Object class that owns only one Container lifecycle and its local live sockets.
4. Implement a one-time, idempotent migration that copies existing records from the current `vless-ws-apac-se` DO to the control plane and verifies counts/checksums before traffic is switched.
5. Keep the old DO and its data available for rollback until the new control plane has passed account, quota, dashboard, and client tests.
6. Add Wrangler DO bindings and migrations for the new classes. Do not change the existing scheduling policy in place; use the documented replacement-class/namespace migration path where required.

The dashboard endpoints and response shapes should remain unchanged from the browser's perspective. Existing UUIDs and generated VLESS links must remain valid.

## Observability and safeguards

Expose authenticated admin-only autoscaler status with:

- desired/ready/draining/unhealthy shard counts;
- active sessions per shard and total;
- last scale action, reason, and cooldown remaining;
- readiness failures and last heartbeat age.

Never expose internal pool controls publicly. Add structured logs for every scale decision. Fail closed for account admission if the control plane cannot enforce quotas; do not bypass account limits to keep the VPN online.

## Rollout plan

1. **Design and tests:** add unit tests for stable shard assignment, max-10 enforcement, hysteresis, cooldown, drain eligibility, and stale heartbeat handling.
2. **Control-plane extraction:** preserve existing single-instance behavior while moving state behind RPC; run compatibility tests against the current admin API and VLESS client profile.
3. **Two-shard canary:** enable the pool with maximum 2, verify account limits and traffic accounting under concurrent connections.
4. **Load test:** measure Cambodia client latency, jitter, throughput, packet loss, CPU/memory, and Container billing at each tested shard count.
5. **Raise ceiling:** change the configured maximum to 10 only after quota, billing, and failure-recovery tests pass.

## Non-goals

- No Kubernetes cluster.
- No change to VLESS, UUIDs, TLS, WebSocket `/ws`, or Trojan-RS protocol configuration.
- No forced migration of established WebSocket sessions.
- No claim of CPU-percentage autoscaling until a trustworthy CPU metric is available.
- No change to the separate Linux VPS deployment.
