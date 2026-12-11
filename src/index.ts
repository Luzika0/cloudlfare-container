import { DurableObject } from "cloudflare:workers";
import { Hono } from "hono";

const VLESS_PORT = 8080;
// Keep the Rust process warm briefly after the last request to reduce repeat cold starts.
// Keep the container warm for 15 minutes to avoid cold starts during short idle gaps.
const INACTIVITY_TIMEOUT_MS = 15 * 60 * 1000;
const READINESS_ATTEMPTS = 60;
const READINESS_INTERVAL_MS = 200;

interface Bindings {
	MY_CONTAINER: DurableObjectNamespace<MyContainer>;
	VLESS_UUID: string;
}

export class MyContainer extends DurableObject<Bindings> {
	private starting: Promise<void> | undefined;
	private monitoring: Promise<void> | undefined;
	private ready = false;

	constructor(ctx: DurableObjectState, env: Bindings) {
		super(ctx, env);
		const container = ctx.container;
		if (container?.running) {
			// A Durable Object can restart while its container is still running.
			void ctx.blockConcurrencyWhile(() =>
				container.setInactivityTimeout(INACTIVITY_TIMEOUT_MS),
			);
			this.observeExit();
		}
	}

	async fetch(request: Request): Promise<Response> {
		if (request.method !== "GET") {
			return new Response("WebSocket connections require GET", { status: 405 });
		}
		if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
			return new Response("Expected a WebSocket upgrade", { status: 426 });
		}
		if (!this.env.VLESS_UUID) {
			return new Response("VLESS UUID is not configured", { status: 503 });
		}

		// Concurrent clients share one startup/readiness operation.
		this.starting ??= this.startAndWaitForPort().finally(() => {
			this.starting = undefined;
		});
		await this.starting;

		const url = new URL(request.url);
		url.protocol = "http:";
		url.host = "container";
		const forwarded = new Request(url, request);
		forwarded.headers.delete("host");

		// Do not buffer or retry the upgraded request: preserve the live WebSocket.
		return this.ctx.container!.getTcpPort(VLESS_PORT).fetch(forwarded);
	}

	private async startAndWaitForPort(): Promise<void> {
		const container = this.ctx.container!;
		if (!container.running) {
            container.start({
                image: container.images.base,
                instance: {
                    vcpu: 1,
                    memoryMib: 3072,
                    diskMb: 6000,
                },
                enableInternet: true,
                env: {
                    VLESS_UUID: this.env.VLESS_UUID,
                },
            });
        }
		this.observeExit();
		await container.setInactivityTimeout(INACTIVITY_TIMEOUT_MS);

		// Once this DO has verified the listener, avoid another TCP handshake for
		// every new client session. A container exit clears this cached state.
		if (this.ready && container.running) return;

		// Probe TCP directly. The VLESS WebSocket endpoint is not a health
		// endpoint: a plain HTTP GET can be closed by the protocol server without
		// an HTTP response, even though the TCP listener is healthy.
		// Cloudflare's container port connector targets the container at
		// 10.0.0.1:<port>.
		const port = container.getTcpPort(VLESS_PORT);
		let lastError: unknown;
		for (let attempt = 0; attempt < READINESS_ATTEMPTS; attempt++) {
			const connection = port.connect(`10.0.0.1:${VLESS_PORT}`);
			try {
				await connection.opened;
				connection.close();
				this.ready = true;
				console.log(`Rust VLESS TCP listener ready on port ${VLESS_PORT}`);
				return;
			} catch (error) {
				lastError = error;
				connection.close();
			}
			if (attempt + 1 < READINESS_ATTEMPTS) {
				await scheduler.wait(READINESS_INTERVAL_MS);
			}
		}

		console.error(
			`Rust VLESS readiness failed after ${READINESS_ATTEMPTS} attempts; container.running=${container.running}`,
			lastError,
		);
		throw new Error("Rust VLESS listener did not become ready on port 8080", {
			cause: lastError,
		});
	}

	private observeExit(): void {
		if (this.monitoring) return;
		this.monitoring = this.ctx
			.container!.monitor()
			.then(() => {
				this.ready = false;
				console.log("Rust VLESS container exited successfully");
			})
			.catch((error: unknown) => {
				this.ready = false;
				console.error("Rust VLESS container failed:", error);
			})
			.finally(() => {
				this.monitoring = undefined;
			});
		this.ctx.waitUntil(this.monitoring);
	}
}

const app = new Hono<{ Bindings: Bindings }>();

app.get("/", (c) =>
	c.text(
		"VLESS over WebSocket is running.\n" +
			"WebSocket endpoint: /ws\n" +
			"Engine: Trojan-RS (Rust)\n" +
			"Authentication: standard VLESS UUID (no PQC)\n" +
			"Network: TCP and UDP",
	),
);

// This endpoint checks the edge Worker only; it does not start the VPN container.
app.get("/health", (c) =>
	c.json({ status: "ok", component: "worker", service: "rust-vless-ws" }),
);

app.get("/ws", (c) => {
	if (c.req.header("Upgrade")?.toLowerCase() !== "websocket") {
		return c.text("Expected Upgrade: websocket", 426);
	}
	// This is a new deterministic DO name so its first creation can use the Southeast Asia hint.
	return c.env.MY_CONTAINER.getByName("vless-ws-apac-se", { locationHint: "apac-se" }).fetch(c.req.raw);
});

app.notFound((c) => c.text("Not found. Connect to /ws.", 404));

app.onError((error, c) => {
	console.error("VLESS request failed:", error);
	return c.text("VLESS proxy unavailable. Check Worker and Rust container logs.", 502);
});

export default app;
