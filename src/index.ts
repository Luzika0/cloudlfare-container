import { DurableObject } from "cloudflare:workers";
import { Hono } from "hono";
import { ADMIN_HTML } from "./admin";

const PORT = 8080;
const INACTIVITY_TIMEOUT_MS = 2 * 60 * 1000;
const USAGE_POLL_MS = 30 * 1000;

interface Bindings {
	MY_CONTAINER: DurableObjectNamespace<MyContainer>;
	ADMIN_USERNAME: string;
	ADMIN_PASSWORD: string;

}

interface UserRow {
	id: string;
	name: string;
	uuid: string;
	enabled: number;
	max_devices: number;
	active_devices: number;
	upload_bytes: number;
	download_bytes: number;
	created_at: string;
}

interface RuntimeStats {
	bootId: string;
	users: Record<string, { upload: number; download: number; active: number }>;
}

export class MyContainer extends DurableObject<Bindings> {
	private starting: Promise<void> | undefined;
	private monitoring: Promise<void> | undefined;
	private usageSync: Promise<void> | undefined;
	private readonly ready: Promise<void>;
	private controlToken = "";

	constructor(ctx: DurableObjectState, env: Bindings) {
		super(ctx, env);
		this.ready = ctx.blockConcurrencyWhile(async () => {
			let controlToken = await ctx.storage.get<string>("internal_control_token");
			if (!controlToken) {
				const bytes = crypto.getRandomValues(new Uint8Array(32));
				controlToken = Array.from(bytes, (value) => value.toString(16).padStart(2, "0")).join("");
				await ctx.storage.put("internal_control_token", controlToken);
			}
			this.controlToken = controlToken;
			ctx.storage.sql.exec(`
				CREATE TABLE IF NOT EXISTS users (
					id TEXT PRIMARY KEY,
					name TEXT NOT NULL,
					uuid TEXT NOT NULL UNIQUE,
					enabled INTEGER NOT NULL DEFAULT 1,
					max_devices INTEGER NOT NULL DEFAULT 1,
					active_devices INTEGER NOT NULL DEFAULT 0,
					upload_bytes INTEGER NOT NULL DEFAULT 0,
					download_bytes INTEGER NOT NULL DEFAULT 0,
					created_at TEXT NOT NULL
				)
			`);
			ctx.storage.sql.exec(`
				CREATE TABLE IF NOT EXISTS usage_snapshot (
					uuid TEXT PRIMARY KEY,
					boot_id TEXT NOT NULL,
					upload_bytes INTEGER NOT NULL,
					download_bytes INTEGER NOT NULL
				)
			`);
			const alarm = await ctx.storage.getAlarm();
			if (alarm === null) await ctx.storage.setAlarm(Date.now() + USAGE_POLL_MS);
			if (ctx.container?.running) {
				await ctx.container.setInactivityTimeout(INACTIVITY_TIMEOUT_MS);
				this.observeExit();
			}
		});
	}

	async alarm(): Promise<void> {
		await this.ready;
		await this.syncUsage();
		await this.ctx.storage.setAlarm(Date.now() + USAGE_POLL_MS);
	}

	async fetch(request: Request): Promise<Response> {
		await this.ready;
		const url = new URL(request.url);
		if (url.pathname.startsWith("/__admin/")) {
			return this.handleAdmin(request, url);
		}
		if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
			return new Response("Expected a WebSocket upgrade", { status: 426 });
		}
		if (request.method !== "GET") {
			return new Response("WebSocket connections require GET", { status: 405 });
		}
		this.starting ??= this.startAndWaitForPort().finally(() => {
			this.starting = undefined;
		});
		await this.starting;

		url.protocol = "http:";
		url.host = "container";
		const forwarded = new Request(url, request);
		forwarded.headers.delete("host");
		return this.ctx.container!.getTcpPort(PORT).fetch(forwarded);
	}

	private async startAndWaitForPort(): Promise<void> {
		const container = this.ctx.container!;
		if (!container.running) {
			container.start({
				image: container.images.base,
				instance: "lite",
				enableInternet: true,
				env: { CONTROL_TOKEN: this.controlToken },
			});
		}
		this.observeExit();
		await container.setInactivityTimeout(INACTIVITY_TIMEOUT_MS);

		const port = container.getTcpPort(PORT);
		let lastError: unknown;
		for (let attempt = 0; attempt < 100; attempt++) {
			try {
				const response = await port.fetch("http://container/health", {
					signal: AbortSignal.timeout(1000),
				});
				await response.body?.cancel();
				if (response.ok) {
					await this.pushConfig();
					return;
				}
				lastError = new Error(`Health check returned ${response.status}`);
			} catch (error) {
				lastError = error;
			}
			await scheduler.wait(200);
		}
		throw new Error("VLESS container did not become ready on port 8080", { cause: lastError });
	}

	private observeExit(): void {
		if (this.monitoring) return;
		this.monitoring = this.ctx.container!
			.monitor()
			.then(() => console.log("VLESS container exited successfully"))
			.catch((error: unknown) => console.error("VLESS container failed:", error))
			.finally(() => {
				this.monitoring = undefined;
			});
		this.ctx.waitUntil(this.monitoring);
	}

	private authorized(request: Request): boolean {
		const expected = this.env.ADMIN_TOKEN ?? "";
		const provided = request.headers.get("Authorization")?.replace(/^Bearer\s+/i, "") ?? "";
		if (!expected || expected.length !== provided.length) return false;
		let difference = 0;
		for (let i = 0; i < expected.length; i++) difference |= expected.charCodeAt(i) ^ provided.charCodeAt(i);
		return difference === 0;
	}

	private async handleAdmin(request: Request, url: URL): Promise<Response> {
		try {
			if (url.pathname === "/__admin/users" && request.method === "GET") {
				await this.syncUsage();
				return Response.json({ users: this.listUsers() });
			}
			if (url.pathname === "/__admin/users" && request.method === "POST") {
				const body = (await request.json()) as { name?: string; maxDevices?: number };
				const name = String(body.name ?? "").trim().slice(0, 80);
				const maxDevices = Math.max(1, Math.min(100, Number(body.maxDevices) || 1));
				if (!name) return Response.json({ error: "Name is required" }, { status: 400 });
				const user: UserRow = {
					id: crypto.randomUUID(),
					name,
					uuid: crypto.randomUUID(),
					enabled: 1,
					max_devices: maxDevices,
					active_devices: 0,
					upload_bytes: 0,
					download_bytes: 0,
					created_at: new Date().toISOString(),
				};
				this.ctx.storage.sql.exec(
					"INSERT INTO users (id,name,uuid,enabled,max_devices,upload_bytes,download_bytes,created_at) VALUES (?,?,?,?,?,?,?,?)",
					user.id, user.name, user.uuid, user.enabled, user.max_devices, 0, 0, user.created_at,
				);
				await this.pushConfigIfRunning();
				return Response.json({ user: this.toPublicUser(user) }, { status: 201 });
			}

			const match = url.pathname.match(/^\/__admin\/users\/([0-9a-f-]+)$/i);
			if (match && request.method === "PATCH") {
				const id = match[1];
				const current = this.findUser(id);
				if (!current) return Response.json({ error: "User not found" }, { status: 404 });
				const body = (await request.json()) as { name?: string; enabled?: boolean; maxDevices?: number };
				const name = body.name === undefined ? current.name : String(body.name).trim().slice(0, 80);
				const enabled = body.enabled === undefined ? current.enabled : (body.enabled ? 1 : 0);
				const maxDevices = body.maxDevices === undefined
					? current.max_devices
					: Math.max(1, Math.min(100, Number(body.maxDevices) || 1));
				if (!name) return Response.json({ error: "Name cannot be empty" }, { status: 400 });
				this.ctx.storage.sql.exec(
					"UPDATE users SET name=?, enabled=?, max_devices=? WHERE id=?",
					name, enabled, maxDevices, id,
				);
				await this.pushConfigIfRunning();
				return Response.json({ user: this.toPublicUser(this.findUser(id)!) });
			}
			if (match && request.method === "DELETE") {
				const current = this.findUser(match[1]);
				if (!current) return Response.json({ error: "User not found" }, { status: 404 });
				this.ctx.storage.sql.exec("DELETE FROM users WHERE id=?", match[1]);
				this.ctx.storage.sql.exec("DELETE FROM usage_snapshot WHERE uuid=?", current.uuid);
				await this.pushConfigIfRunning();
				return Response.json({ ok: true });
			}
			if (url.pathname === "/__admin/rotate" && request.method === "POST") {
				const body = (await request.json()) as { id?: string };
				if (!body.id) return Response.json({ error: "User ID is required" }, { status: 400 });
				const current = this.findUser(body.id);
				if (!current) return Response.json({ error: "User not found" }, { status: 404 });
				const uuid = crypto.randomUUID();
				this.ctx.storage.sql.exec("UPDATE users SET uuid=? WHERE id=?", uuid, current.id);
				this.ctx.storage.sql.exec("DELETE FROM usage_snapshot WHERE uuid=?", current.uuid);
				await this.pushConfigIfRunning();
				return Response.json({ user: this.toPublicUser(this.findUser(current.id)!) });
			}
			if (url.pathname === "/__admin/stats" && request.method === "GET") {
				await this.syncUsage();
				const rows = this.listUsers();
				return Response.json({
					accounts: rows.length,
					activeConnections: rows.reduce((sum, user) => sum + user.active_devices, 0),
					enabled: rows.filter((user) => user.enabled === 1).length,
					uploadBytes: rows.reduce((sum, user) => sum + user.upload_bytes, 0),
					downloadBytes: rows.reduce((sum, user) => sum + user.download_bytes, 0),
					containerRunning: Boolean(this.ctx.container?.running),
				});
			}
			return Response.json({ error: "Not found" }, { status: 404 });
		} catch (error) {
			console.error("Admin API error:", error);
			return Response.json({ error: "Admin operation failed" }, { status: 500 });
		}
	}

	private listUsers(): UserRow[] {
		return this.ctx.storage.sql
			.exec("SELECT id,name,uuid,enabled,max_devices,active_devices,upload_bytes,download_bytes,created_at FROM users ORDER BY created_at DESC")
			.toArray() as unknown as UserRow[];
	}

	private findUser(id: string): UserRow | undefined {
		return this.ctx.storage.sql
			.exec("SELECT id,name,uuid,enabled,max_devices,active_devices,upload_bytes,download_bytes,created_at FROM users WHERE id=?", id)
			.toArray()[0] as unknown as UserRow | undefined;
	}

	private toPublicUser(user: UserRow) {
		return {
			id: user.id,
			name: user.name,
			uuid: user.uuid,
			enabled: user.enabled,
			maxDevices: user.max_devices,
			activeDevices: user.active_devices,
			uploadBytes: user.upload_bytes,
			downloadBytes: user.download_bytes,
			totalBytes: user.upload_bytes + user.download_bytes,
			createdAt: user.created_at,
		};
	}

	private async pushConfigIfRunning(): Promise<void> {
		if (this.starting) {
			await this.starting;
		} else if (this.ctx.container?.running) {
			await this.pushConfig();
		}
	}

	private async pushConfig(): Promise<void> {
		const users = this.listUsers().map((user) => ({
			id: user.id,
			name: user.name,
			uuid: user.uuid,
			enabled: user.enabled === 1,
			maxDevices: user.max_devices,
		}));
		const response = await this.ctx.container!.getTcpPort(PORT).fetch("http://container/internal/config", {
			method: "PUT",
			headers: {
				"Content-Type": "application/json",
				Authorization: `Bearer ${this.controlToken}`,
			},
			body: JSON.stringify({ users }),
		});
		if (!response.ok) throw new Error(`Container rejected account config: ${response.status}`);
		await response.body?.cancel();
	}

	private syncUsage(): Promise<void> {
		this.usageSync ??= this.collectUsage().finally(() => {
			this.usageSync = undefined;
		});
		return this.usageSync;
	}

	private async collectUsage(): Promise<void> {
		const container = this.ctx.container;
		if (!container?.running) {
			this.ctx.storage.sql.exec("UPDATE users SET active_devices=0");
			return;
		}
		try {
			const response = await container.getTcpPort(PORT).fetch("http://container/internal/stats", {
				headers: { Authorization: `Bearer ${this.controlToken}` },
				signal: AbortSignal.timeout(3000),
			});
			if (!response.ok) return;
			const stats = (await response.json()) as RuntimeStats;
			for (const [uuid, usage] of Object.entries(stats.users ?? {})) {
				const previous = this.ctx.storage.sql
					.exec("SELECT boot_id,upload_bytes,download_bytes FROM usage_snapshot WHERE uuid=?", uuid)
					.toArray()[0] as unknown as { boot_id: string; upload_bytes: number; download_bytes: number } | undefined;
				if (!previous || previous.boot_id !== stats.bootId) {
					this.ctx.storage.sql.exec(
						"INSERT INTO usage_snapshot (uuid,boot_id,upload_bytes,download_bytes) VALUES (?,?,?,?) ON CONFLICT(uuid) DO UPDATE SET boot_id=excluded.boot_id,upload_bytes=excluded.upload_bytes,download_bytes=excluded.download_bytes",
						uuid, stats.bootId, usage.upload, usage.download,
					);
					this.ctx.storage.sql.exec("UPDATE users SET active_devices=? WHERE uuid=?", usage.active, uuid);
					continue;
				}
				const uploadDelta = Math.max(0, usage.upload - previous.upload_bytes);
				const downloadDelta = Math.max(0, usage.download - previous.download_bytes);
				this.ctx.storage.sql.exec(
					"UPDATE users SET upload_bytes=upload_bytes+?,download_bytes=download_bytes+?,active_devices=? WHERE uuid=?",
					uploadDelta, downloadDelta, usage.active, uuid,
				);
				this.ctx.storage.sql.exec(
					"UPDATE usage_snapshot SET upload_bytes=?,download_bytes=? WHERE uuid=?",
					usage.upload, usage.download, uuid,
				);
			}
		} catch (error) {
			console.warn("Unable to collect VLESS usage counters:", error);
		}
	}
}

const app = new Hono<{ Bindings: Bindings }>();

app.get("/", (c) => c.text("VLESS over WebSocket is running.\nWebSocket endpoint: /ws\nTransport: WebSocket\nAuthentication: per-user UUID\nNetwork: TCP + UDP"));
app.get("/health", (c) => c.json({ status: "ok", service: "vless-ws" }));
app.get("/admin", (c) => c.html(ADMIN_HTML));

async function makeSession(username: string, password: string): Promise<string> {
	const timestamp = Date.now().toString();
	const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(password), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
	const signature = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(username + ":" + timestamp));
	const encoded = btoa(String.fromCharCode(...new Uint8Array(signature))).replace(/=/g, "").replace(/\\+/g, "-").replace(/\\//g, "_");
	return timestamp + "." + encoded;
}

async function validSession(cookie: string | undefined, username: string, password: string): Promise<boolean> {
	if (!cookie || !username || !password) return false;
	const [timestamp, signature] = cookie.split(".");
	const issued = Number(timestamp);
	if (!Number.isFinite(issued) || Date.now() - issued > 12 * 60 * 60 * 1000 || issued > Date.now() + 60_000) return false;
	const expected = await makeSession(username, password);
	const expectedSignature = expected.split(".")[1] ?? "";
	return signature === expectedSignature;
}

app.post("/api/admin/login", async (c) => {
	if (!c.env.ADMIN_USERNAME || !c.env.ADMIN_PASSWORD) return c.json({ error: "Set ADMIN_USERNAME and ADMIN_PASSWORD Worker secrets first" }, 503);
	const body = await c.req.json<{ username?: string; password?: string }>().catch(() => ({}));
	const username = String(body.username ?? "");
	const password = String(body.password ?? "");
	if (username !== c.env.ADMIN_USERNAME || password !== c.env.ADMIN_PASSWORD) return c.json({ error: "Invalid username or password" }, 401);
	const session = await makeSession(c.env.ADMIN_USERNAME, c.env.ADMIN_PASSWORD);
	c.header("Set-Cookie", "vless_admin=" + session + "; Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=43200");
	return c.json({ ok: true });
});

app.post("/api/admin/logout", (c) => {
	c.header("Set-Cookie", "vless_admin=; Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=0");
	return c.json({ ok: true });
});

app.all("/api/admin/*", async (c) => {
	if (c.req.path === "/api/admin/login" || c.req.path === "/api/admin/logout") return c.json({ error: "Not found" }, 404);
	if (!await validSession(c.req.header("Cookie")?.match(/(?:^|;\\s*)vless_admin=([^;]+)/)?.[1], c.env.ADMIN_USERNAME, c.env.ADMIN_PASSWORD)) {
		return c.json({ error: "Please sign in again" }, 401);
	}
	const url = new URL(c.req.url);
	url.pathname = url.pathname.replace(/^\\/api\\/admin/, "/__admin");
	return c.env.MY_CONTAINER.getByName("vless-ws").fetch(new Request(url, c.req.raw));
});
app.get("/ws", (c) => {
	if (c.req.header("Upgrade")?.toLowerCase() !== "websocket") return c.text("Expected Upgrade: websocket", 426);
	return c.env.MY_CONTAINER.getByName("vless-ws").fetch(c.req.raw);
});
app.notFound((c) => c.text("Not found", 404));
app.onError((error, c) => {
	console.error("VLESS request failed:", error);
	return c.text("VLESS proxy unavailable. Check Worker and Container logs.", 502);
});

export default app;
