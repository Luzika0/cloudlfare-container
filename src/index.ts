import { DurableObject } from "cloudflare:workers";
import { Hono } from "hono";

const VLESS_PORT = 8080;
const HEALTH_PORT = 8081;
const GRPC_PORT = 8082;
const GRPC_SERVICE_NAME = "GunService";
const INACTIVITY_TIMEOUT_MS = 2 * 60 * 1000;

interface Bindings {
	MY_CONTAINER: DurableObjectNamespace<MyContainer>;
	VLESS_UUID: string;
}

export class MyContainer extends DurableObject<Bindings> {
	private starting: Promise<void> | undefined;
	private monitoring: Promise<void> | undefined;

	constructor(ctx: DurableObjectState, env: Bindings) {
		super(ctx, env);
		if (ctx.container?.running) {
			void ctx.blockConcurrencyWhile(() =>
				ctx.container!.setInactivityTimeout(INACTIVITY_TIMEOUT_MS),
			);
			this.observeExit();
		}
	}

	async fetch(request: Request): Promise<Response> {
		if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
			return new Response("Expected a WebSocket upgrade", { status: 426 });
		}
		if (request.method !== "GET") {
			return new Response("WebSocket connections require GET", { status: 405 });
		}
		if (!this.env.VLESS_UUID) {
			return new Response("VLESS UUID is not configured", { status: 503 });
		}

		this.starting ??= this.startAndWaitForPort().finally(() => {
			this.starting = undefined;
		});
		await this.starting;

		const url = new URL(request.url);
		url.protocol = "http:";
		url.host = "container";
		const forwarded = new Request(url, request);
		forwarded.headers.delete("host");

		return this.ctx.container!.getTcpPort(VLESS_PORT).fetch(forwarded);
	}

	private async startAndWaitForPort(): Promise<void> {
		const container = this.ctx.container!;
		if (!container.running) {
			container.start({
				image: container.images.base,
				instance: "lite",
				enableInternet: true,
				env: {
					VLESS_UUID: this.env.VLESS_UUID,
					GRPC_NAME: GRPC_SERVICE_NAME,
				},
			});
		}
		this.observeExit();
		await container.setInactivityTimeout(INACTIVITY_TIMEOUT_MS);

		const healthPort = container.getTcpPort(HEALTH_PORT);
		let lastError: unknown;
		for (let attempt = 0; attempt < 100; attempt++) {
			try {
				const response = await healthPort.fetch("http://container/health", {
					signal: AbortSignal.timeout(1000),
				});
				await response.body?.cancel();
				if (response.ok) return;
				lastError = new Error(`Health check returned ${response.status}`);
			} catch (error) {
				lastError = error;
			}
			await scheduler.wait(200);
		}
		throw new Error("Rust VLESS container did not become ready", { cause: lastError });
	}

	private observeExit(): void {
		if (this.monitoring) return;
		this.monitoring = this.ctx
			.container!.monitor()
			.then(() => console.log("Rust VLESS container exited successfully"))
			.catch((error: unknown) => console.error("Rust VLESS container failed:", error))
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
			"Network: TCP and UDP\n" +
			`gRPC listener: configured internally on port ${GRPC_PORT}; service name: ${GRPC_SERVICE_NAME}; public ingress requires Spectrum TCP`,
	),
);

app.get("/health", (c) => c.json({ status: "ok", service: "rust-vless-hybrid", transports: ["ws", "grpc"], grpcServiceName: GRPC_SERVICE_NAME }));

app.get("/ws", (c) => {
	if (c.req.header("Upgrade")?.toLowerCase() !== "websocket") {
		return c.text("Expected Upgrade: websocket", 426);
	}
	return c.env.MY_CONTAINER.getByName("vless-ws").fetch(c.req.raw);
});

app.notFound((c) => c.text("Not found. Connect to /ws.", 404));

app.onError((error, c) => {
	console.error("VLESS request failed:", error);
	return c.text("VLESS proxy unavailable. Check Worker and Rust container logs.", 502);
});

export default app;
