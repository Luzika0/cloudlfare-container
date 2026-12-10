# VLESS WebSocket on Cloudflare Containers

A VLESS TCP and UDP proxy transported over WebSocket, hosted in a Go Cloudflare Container and exposed through a Cloudflare Worker and Durable Object.

## Architecture

```text
VLESS client (VLESS + WebSocket + TLS)
             |
             | wss://<worker-host>/ws
             v
       Cloudflare Worker
             |
             v
     Durable Object (stable name: vless-ws)
             |
             | container port 8080 / WebSocket upgrade
             v
       Go VLESS container
             |
             | outbound TCP
             v
        Destination host
```

The Worker and Durable Object handle routing and container lifecycle. The Go process handles the VLESS request header, UUID authentication, WebSocket stream, and outbound TCP and UDP connections.

## Supported protocol

- Protocol: VLESS
- Transport: WebSocket
- Path: `/ws`
- Authentication: UUID
- Network commands: TCP CONNECT and UDP
- Address types: IPv4, IPv6, and domain names
- TLS: terminate TLS at Cloudflare; clients connect using `wss://`

VLESS UDP is carried over the WebSocket stream using length-prefixed datagrams, then forwarded through an outbound UDP socket. TCP CONNECT remains supported. VLESS XTLS/REALITY are not implemented. This project is not a full Xray-core replacement.

## Requirements

- A Cloudflare account with Containers enabled for the account/region.
- Node.js and npm.
- Docker Desktop (running) for local container builds and Wrangler deployment.
- A Cloudflare API login: `npx wrangler login`.

## Configure the UUID secret

Generate a UUID locally in PowerShell:

```powershell
[guid]::NewGuid().ToString()
```

From the repository root, store it as a Worker secret:

```powershell
npx wrangler secret put VLESS_UUID
```

Paste the UUID when Wrangler prompts. Do not put the UUID in `wrangler.jsonc`, source files, or Git.

For local development, create a `.dev.vars` file in the repository root (it is ignored by Git):

```dotenv
VLESS_UUID=replace-with-your-uuid
```

The Durable Object passes this secret to the container only when it starts. If you rotate the secret, restart existing containers so they receive the new value.

## Install and run locally

Start Docker Desktop, then run:

```powershell
npm ci
Push-Location .\container_src
go test ./...
Pop-Location
npm run cf-typegen
npm run check
npm run dev
```

Wrangler local development with Containers requires a Docker-compatible engine and Wrangler 4.136.0 or later. Open `http://localhost:8787/` for the service information. The WebSocket endpoint is:

```text
ws://localhost:8787/ws
```

Use a VLESS client configured with:
- Address: `127.0.0.1`
- Port: `8787`
- UUID: the value in `.dev.vars`
- Encryption: `none`
- Network/transport: `ws`
- WebSocket path: `/ws`
- TLS: disabled for local development

The first connection can take longer while Wrangler builds and starts the container.

## Deploy

Make sure Docker Desktop is running and Wrangler is authenticated:

```powershell
npx wrangler login
npx wrangler secret put VLESS_UUID
npm run deploy
```

Use the deployed Worker hostname with:
- Address: your Worker hostname
- Port: `443`
- UUID: the same UUID stored as the Worker secret
- Encryption: `none`
- Network/transport: `ws`
- WebSocket path: `/ws`
- TLS: enabled
- SNI/Host: your Worker hostname

Cloudflare terminates TLS at its edge. The Worker forwards the WebSocket upgrade to the container. The container requires outbound Internet access to open destination TCP connections.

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

## Security and operations

- Keep the UUID private and use a long, random UUID.
- The Worker does not expose the container port directly; traffic enters through the Worker route.
- The container uses constant-time UUID comparison.
- VLESS TCP CONNECT and UDP datagrams are supported. UDP availability still depends on Cloudflare Container outbound networking and destination reachability. mKCP, gRPC, and XTLS/REALITY are not supported.
- Monitor Worker and Container logs for failed connections and container restarts.
- Cloudflare Container availability, instance limits, outbound networking rules, and account quotas apply. Review the current Cloudflare Containers limits before production use.
- An open WebSocket keeps its Durable Object active. Container inactivity timeout applies after the Durable Object becomes inactive.
