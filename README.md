# VLESS WebSocket on Cloudflare Containers

A Go VLESS proxy over WebSocket, routed by a Cloudflare Worker and Durable Object. Includes TCP and UDP commands, multiple UUID accounts, per-account traffic counters, concurrent connection limits, and a browser-based admin panel.

## Architecture

```text
VLESS client (VLESS + WebSocket + TLS)
             |
             | wss://<worker-host>/ws
             v
       Cloudflare Worker
          |          \
          |           \ /admin + /api/admin/*
          v            v
  Durable Object     Browser admin panel
  (SQLite account DB)
          |
          | WebSocket forwarding + private control API
          v
       Go VLESS container
          |
          +---- outbound TCP
          |
          +---- outbound UDP (requires container Internet egress)
```

The Durable Object stores accounts in SQLite and sends the current account list to the container over its private container port. The Go server enforces UUID authentication and simultaneous connection limits, forwards TCP/UDP traffic, and tracks upload/download bytes. The Durable Object periodically collects counters and persists usage totals.

## Features

- VLESS over WebSocket at `/ws`.
- TCP CONNECT and UDP ASSOCIATE command handling (UDP datagrams are length-prefixed in the VLESS stream).
- Multiple independent UUID accounts.
- Create, enable/disable, rotate, and delete client accounts.
- Per-account upload and download byte totals.
- Configurable simultaneous connection limit per account.
- Admin panel at `/admin`; admin API at `/api/admin/*`.
- Durable Object SQLite storage for account records and collected usage.
- Admin password authentication and an automatically managed internal container token.

## Important device-limit semantics

VLESS over WebSocket does not provide a trustworthy hardware/device identifier. The configured device limit therefore counts simultaneous authenticated VLESS connections per UUID. It does not identify a physical phone or prevent one device from opening multiple connections below the limit. Disabling or deleting an account blocks new connections; existing sessions close when their current connection ends.

## Requirements

- Cloudflare account with Workers and Containers enabled. Containers are available on Workers Paid plans; account/region limits apply.
- Node.js and npm.
- Docker Desktop running for Wrangler container image builds/deploys.
- Go 1.24.3 or compatible for local Go tests.
- Wrangler login: `npx wrangler login`.

## Authentication

No Cloudflare secret is required. The Durable Object creates a random token, persists it in its SQLite-backed storage, and passes it to the private container API. This token is internal only; users authenticate to the admin panel with the password they set on first visit, and VPN clients use their individual UUIDs.
The first deployment of this change may restart an already-running container once so it can receive the generated token.

The previous single-account `VLESS_UUID` secret is no longer used. After deploying this version, you may remove it with `npx wrangler secret delete VLESS_UUID`.

## Install, test, and run locally

Start Docker Desktop, then from the repository root:

```powershell
npm ci
npm run cf-typegen
npm run check
npm test
Push-Location .\container_src
go test ./...
Pop-Location
npm run dev
```

Open `http://localhost:8787/admin`, create an admin password on first visit, and then create a client. The VLESS endpoint is `ws://localhost:8787/ws` (TLS disabled locally).

## Deploy

Make sure Docker Desktop is running:

```powershell
npx wrangler login
npm run deploy
```

Open the admin panel and create your admin password on first visit:

```text
https://<your-worker-host>/admin
```

Create one UUID per client. Use **Copy VLESS link** in the client table to import a ready-to-use profile, or copy the UUID and enter it manually:

| Client setting | Value |
|---|---|
| Protocol | VLESS |
| Address | Your Worker/custom domain |
| Port | 443 |
| UUID | UUID created in the admin panel |
| Encryption | none |
| Network | WebSocket |
| Path | `/ws` |
| TLS | Enabled |
| SNI | Your Worker/custom domain |

## Bandwidth accounting

The Go process maintains upload/download counters per account. The Durable Object polls the internal stats endpoint every 30 seconds and accumulates deltas in SQLite. The panel shows the last collected totals. Because usage is polled, the final uncollected interval can be lost if the container stops unexpectedly. These are byte counters, not a bandwidth speed cap or monthly quota enforcement.

## UDP and Cloudflare networking

The VLESS UDP command is implemented as UDP datagrams carried inside the WebSocket stream. The Go process opens outbound UDP sockets to the requested destination. The container is started with `enableInternet: true`, which permits direct Internet egress; Cloudflare's outbound HTTP/HTTPS intercept mechanism does not proxy arbitrary UDP. UDP must be tested from the deployed account/region and may be affected by platform/account networking restrictions. DNS and QUIC use UDP and depend on successful UDP egress.

This does not implement XTLS/REALITY, mKCP, gRPC transport, or a complete Xray-core feature set.

## Security and operations

- Create an admin password of 8 to 128 characters on first visit; no special characters are required. The first person to complete setup becomes the admin, so deploy only when you are ready to initialize it.
- Admin passwords are stored as salted PBKDF2 hashes. Admin browser sessions are stored as hashes and expire after 12 hours.
- Sign-in is temporarily rate-limited after five incorrect passwords from the same IP.
- Use HTTPS for the admin panel and do not share your password with client users.
- Rotate a client's UUID from the panel to revoke its old credential.
- The admin page is publicly reachable, but all admin API operations require the bearer token.
- The internal control token is generated and persisted by the Durable Object, and is only sent to the container over its private port.
- The panel's device count means simultaneous connections, not hardware identity.
- Traffic counters are periodically persisted; they are not a real-time billing ledger.
- Cloudflare Container instance sizes, quotas, pricing, outbound networking, and availability apply. Check the current Cloudflare documentation before production use.

## Useful commands

```powershell
npm run cf-typegen
npm run check
npm test
Push-Location .\container_src
go test ./...
Pop-Location
npm run dev
npm run deploy
```
