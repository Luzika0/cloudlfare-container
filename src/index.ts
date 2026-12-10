import { DurableObject } from "cloudflare:workers";
import { Hono } from "hono";
import { ADMIN_HTML } from "./admin";

const PORT = 8080;
const INACTIVITY_TIMEOUT_MS = 2 * 60 * 1000;
const USAGE_POLL_MS = 30 * 1000;
const PASSWORD_ITERATIONS = 100_000;
const LEGACY_PASSWORD_ITERATIONS = 600_000;
const PASSWORD_MIN_LENGTH = 8;
const SESSION_TTL_MS = 12 * 60 * 60 * 1000;
const LOGIN_WINDOW_MS = 15 * 60 * 1000;
const LOGIN_MAX_ATTEMPTS = 5;
const encoder = new TextEncoder();

interface Bindings {
	MY_CONTAINER: DurableObjectNamespace<MyContainer>;
	CONTROL_TOKEN?: string;
}

interface AdminAuthRow {
	salt: string;
	password_hash: string;
	iterations: number;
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
	private controlToken = "";
	private readonly ready: Promise<void>;

	constructor(ctx: DurableObjectState, env: Bindings) {
		super(ctx, env);
		this.ready = ctx.blockConcurrencyWhile(async () => {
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
			ctx.storage.sql.exec(`
				CREATE TABLE IF NOT EXISTS admin_auth (
					id INTEGER PRIMARY KEY CHECK (id = 1),
					salt TEXT NOT NULL,
					password_hash TEXT NOT NULL,
					iterations INTEGER NOT NULL DEFAULT 100000,
					created_at INTEGER NOT NULL
				)
			`);
			const authColumns = ctx.storage.sql.exec("SELECT * FROM admin_auth LIMIT 0").columnNames;
			if (!authColumns.includes("iterations")) {
				ctx.storage.sql.exec(
					`ALTER TABLE admin_auth ADD COLUMN iterations INTEGER NOT NULL DEFAULT ${LEGACY_PASSWORD_ITERATIONS}`,
				);
			}
			ctx.storage.sql.exec(`
				CREATE TABLE IF NOT EXISTS admin_sessions (
					token_hash TEXT PRIMARY KEY,
					expires_at INTEGER NOT NULL
				)
			`);
			ctx.storage.sql.exec(`
				CREATE TABLE IF NOT EXISTS admin_login_attempts (
					ip_hash TEXT PRIMARY KEY,
					attempts INTEGER NOT NULL,
					window_started_at INTEGER NOT NULL,
					locked_until INTEGER NOT NULL
				)
			`);
			const storedControlToken = await ctx.storage.get<string>("internalControlToken");
			if (storedControlToken) {
				this.controlToken = storedControlToken;
			} else {
				if (ctx.container?.running) {
					await ctx.container.destroy("Restarting container to initialize internal control authentication");
				}
				const legacyToken = this.env.CONTROL_TOKEN?.trim();
				if (legacyToken) {
					this.controlToken = legacyToken;
				} else {
					const tokenBytes = new Uint8Array(32);
					crypto.getRandomValues(tokenBytes);
					this.controlToken = this.base64(tokenBytes).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
				}
				await ctx.storage.put("internalControlToken", this.controlToken);
			}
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
		const controlToken = this.getControlToken();
		if (!controlToken) {
			return new Response("Internal container authentication is unavailable", { status: 503 });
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
				env: { CONTROL_TOKEN: this.getControlToken() },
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
		const error = new Error("VLESS container did not become ready on port 8080");
		Object.defineProperty(error, "cause", { value: lastError });
		throw error;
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

	private base64(bytes: Uint8Array): string {
		return btoa(String.fromCharCode(...bytes));
	}

	private async passwordHash(password: string, salt: Uint8Array, iterations = PASSWORD_ITERATIONS): Promise<Uint8Array> {
		const key = await crypto.subtle.importKey("raw", encoder.encode(password), "PBKDF2", false, ["deriveBits"]);
		const bits = await crypto.subtle.deriveBits(
			{ name: "PBKDF2", salt, iterations, hash: "SHA-256" },
			key,
			256,
		);
		return new Uint8Array(bits);
	}

	private getControlToken(): string {
		return this.controlToken || this.env.CONTROL_TOKEN || "";
	}

	private async sha256(value: string): Promise<string> {
		return this.base64(new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(value))));
	}

	private constantTimeEqual(left: Uint8Array, right: Uint8Array): boolean {
		if (left.length !== right.length) return false;
		let difference = 0;
		for (let i = 0; i < left.length; i++) difference |= left[i] ^ right[i];
		return difference === 0;
	}

	private async readAuthBody(request: Request): Promise<Record<string, unknown> | null> {
		const stream = request.body;
		if (!stream) return null;
		const declaredLength = Number(request.headers.get("Content-Length"));
		if (Number.isFinite(declaredLength) && declaredLength > 4096) {
			await stream.cancel();
			return null;
		}
		const reader = stream.getReader();
		const chunks: Uint8Array[] = [];
		let length = 0;
		while (true) {
			const { done, value } = await reader.read();
			if (done) break;
			length += value.byteLength;
			if (length > 4096) {
				await reader.cancel();
				return null;
			}
			chunks.push(value);
		}
		const bytes = new Uint8Array(length);
		let offset = 0;
		for (const chunk of chunks) {
			bytes.set(chunk, offset);
			offset += chunk.byteLength;
		}
		try {
			const body: unknown = JSON.parse(new TextDecoder().decode(bytes));
			return body !== null && typeof body === "object" && !Array.isArray(body)
				? body as Record<string, unknown>
				: null;
		} catch {
			return null;
		}
	}

	private async createAdminSession(): Promise<Response> {
		const rawToken = new Uint8Array(32);
		crypto.getRandomValues(rawToken);
		const token = this.base64(rawToken).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
		const expiresAt = Date.now() + SESSION_TTL_MS;
		this.ctx.storage.sql.exec("DELETE FROM admin_sessions WHERE expires_at <= ?", Date.now());
		this.ctx.storage.sql.exec(
			"INSERT INTO admin_sessions (token_hash,expires_at) VALUES (?,?)",
			await this.sha256(token),
			expiresAt,
		);
		return Response.json(
			{ token, expiresAt },
			{ headers: { "Cache-Control": "no-store" } },
		);
	}

	private async authorized(request: Request): Promise<boolean> {
		const token = request.headers.get("Authorization")?.replace(/^Bearer\s+/i, "") ?? "";
		if (!token || token.length > 128) return false;
		const session = this.ctx.storage.sql
			.exec("SELECT token_hash FROM admin_sessions WHERE token_hash=? AND expires_at>?", await this.sha256(token), Date.now())
			.toArray()[0] as unknown as { token_hash: string } | undefined;
		return session !== undefined;
	}

	private async loginIpHash(request: Request): Promise<string> {
		return this.sha256(request.headers.get("CF-Connecting-IP") ?? "unknown");
	}

	private async loginIsLocked(ipHash: string): Promise<boolean> {
		const attempt = this.ctx.storage.sql
			.exec("SELECT locked_until FROM admin_login_attempts WHERE ip_hash=?", ipHash)
			.toArray()[0] as unknown as { locked_until: number } | undefined;
		return attempt !== undefined && attempt.locked_until > Date.now();
	}

	private recordLoginFailure(ipHash: string): void {
		const now = Date.now();
		const windowStart = now - LOGIN_WINDOW_MS;
		this.ctx.storage.sql.exec(
			"INSERT INTO admin_login_attempts (ip_hash,attempts,window_started_at,locked_until) VALUES (?,1,?,0) " +
			"ON CONFLICT(ip_hash) DO UPDATE SET " +
			"attempts=CASE WHEN window_started_at<=? THEN 1 ELSE attempts+1 END, " +
			"window_started_at=CASE WHEN window_started_at<=? THEN excluded.window_started_at ELSE window_started_at END, " +
			"locked_until=CASE WHEN window_started_at<=? THEN 0 WHEN attempts+1>=? THEN ? ELSE locked_until END",
			ipHash, now, windowStart, windowStart, windowStart, LOGIN_MAX_ATTEMPTS, now + LOGIN_WINDOW_MS,
		);
	}

	private async handleAdminAuth(request: Request, url: URL): Promise<Response | null> {
		if (url.pathname === "/__admin/auth/status" && request.method === "GET") {
			const configured = this.ctx.storage.sql
				.exec("SELECT id FROM admin_auth WHERE id=1")
				.toArray().length > 0;
			return Response.json({ configured }, { headers: { "Cache-Control": "no-store" } });
		}
		if (url.pathname === "/__admin/auth/setup" && request.method === "POST") {
			const existing = this.ctx.storage.sql.exec("SELECT id FROM admin_auth WHERE id=1").toArray();
			if (existing.length > 0) return Response.json({ error: "Admin password is already set up" }, { status: 409 });
			const body = await this.readAuthBody(request);
			const password = body?.password;
			if (typeof password !== "string" || [...password].length < PASSWORD_MIN_LENGTH || [...password].length > 128) {
				return Response.json({ error: "Password must be 8 to 128 characters" }, { status: 400 });
			}
			const salt = new Uint8Array(16);
			crypto.getRandomValues(salt);
			const saltValue = this.base64(salt);
			const hashValue = this.base64(await this.passwordHash(password, salt));
			this.ctx.storage.sql.exec(
				"INSERT OR IGNORE INTO admin_auth (id,salt,password_hash,iterations,created_at) VALUES (1,?,?,?,?)",
				saltValue, hashValue, PASSWORD_ITERATIONS, Date.now(),
			);
			const stored = this.ctx.storage.sql
				.exec("SELECT salt,password_hash,iterations FROM admin_auth WHERE id=1")
				.toArray()[0] as unknown as AdminAuthRow | undefined;
			if (!stored || stored.salt !== saltValue || stored.password_hash !== hashValue) {
				return Response.json({ error: "Admin password is already set up" }, { status: 409 });
			}
			const response = await this.createAdminSession();
			return new Response(response.body, { status: 201, headers: response.headers });
		}
		if (url.pathname === "/__admin/auth/login" && request.method === "POST") {
			const ipHash = await this.loginIpHash(request);
			if (await this.loginIsLocked(ipHash)) {
				return Response.json(
					{ error: "Too many sign-in attempts. Try again in 15 minutes." },
					{ status: 429, headers: { "Retry-After": "900" } },
				);
			}
			const body = await this.readAuthBody(request);
			const password = body?.password;
			if (typeof password !== "string" || [...password].length > 128) {
				this.recordLoginFailure(ipHash);
				return Response.json({ error: "Invalid password" }, { status: 401 });
			}
			const stored = this.ctx.storage.sql
				.exec("SELECT salt,password_hash,iterations FROM admin_auth WHERE id=1")
				.toArray()[0] as unknown as AdminAuthRow | undefined;
			if (!stored) return Response.json({ error: "Admin password has not been set up" }, { status: 409 });
			const iterations = Number(stored.iterations);
			if (!Number.isSafeInteger(iterations) || iterations < 1 || iterations > LEGACY_PASSWORD_ITERATIONS) {
				throw new Error("Stored admin password hash has an unsupported iteration count");
			}
			const suppliedHash = await this.passwordHash(
				password,
				Uint8Array.from(atob(stored.salt), (character) => character.charCodeAt(0)),
				iterations,
			);
			const expectedHash = Uint8Array.from(atob(stored.password_hash), (character) => character.charCodeAt(0));
			if (!this.constantTimeEqual(suppliedHash, expectedHash)) {
				this.recordLoginFailure(ipHash);
				return Response.json({ error: "Incorrect password" }, { status: 401 });
			}
			this.ctx.storage.sql.exec("DELETE FROM admin_login_attempts WHERE ip_hash=?", ipHash);
			return this.createAdminSession();
		}
		if (url.pathname.startsWith("/__admin/auth/") && url.pathname !== "/__admin/auth/logout") {
			return Response.json({ error: "Not found" }, { status: 404 });
		}
		return null;
	}

	private async handleAdmin(request: Request, url: URL): Promise<Response> {
		try {
			const authResponse = await this.handleAdminAuth(request, url);
			if (authResponse) return authResponse;
			if (!(await this.authorized(request))) return Response.json({ error: "Unauthorized" }, { status: 401 });
		} catch (error) {
			console.error("Admin authentication failed:", error);
			return Response.json({ error: "Authentication failed. Check Worker logs for details." }, { status: 500 });
		}
		if (url.pathname === "/__admin/auth/logout" && request.method === "POST") {
			const token = request.headers.get("Authorization")?.replace(/^Bearer\s+/i, "") ?? "";
			if (token) this.ctx.storage.sql.exec("DELETE FROM admin_sessions WHERE token_hash=?", await this.sha256(token));
			return Response.json({ ok: true });
		}
		const controlToken = this.getControlToken();
		if (!controlToken) return Response.json({ error: "Internal container authentication is unavailable" }, { status: 503 });

		try {
			if (url.pathname === "/__admin/users" && request.method === "GET") {
				await this.syncUsage();
				return Response.json({ users: this.listUsers().map((user) => this.toPublicUser(user)) });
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
			if (url.pathname === "/__admin/live" && request.method === "GET") {
				const live = await this.fetchRuntimeStats();
				if (!live) return Response.json({ available: false, containerRunning: Boolean(this.ctx.container?.running) });
				const activeByUUID = Object.fromEntries(
					Object.entries(live.users ?? {}).map(([uuid, usage]) => [uuid, usage.active]),
				);
				return Response.json({
					available: true,
					observedAt: Date.now(),
					activeConnections: Object.values(live.users ?? {}).reduce((sum, usage) => sum + Math.max(0, Number(usage.active) || 0), 0),
					users: activeByUUID,
					containerRunning: true,
				});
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
			return Response.json(
				{ error: error instanceof Error ? error.message : "Unknown admin operation failure" },
				{ status: 500 },
			);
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
				Authorization: `Bearer ${this.getControlToken()}`,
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

	private async fetchRuntimeStats(): Promise<RuntimeStats | null> {
		const container = this.ctx.container;
		if (!container?.running) return null;
		try {
			const response = await container.getTcpPort(PORT).fetch("http://container/internal/stats", {
				headers: { Authorization: `Bearer ${this.getControlToken()}` },
				signal: AbortSignal.timeout(2500),
			});
			if (!response.ok) {
				await response.body?.cancel();
				return null;
			}
			return await response.json() as RuntimeStats;
		} catch (error) {
			console.warn("Unable to read live VLESS connection stats:", error);
			return null;
		}
	}

	private async collectUsage(): Promise<void> {
		const container = this.ctx.container;
		if (!container?.running) {
			this.ctx.storage.sql.exec("UPDATE users SET active_devices=0");
			return;
		}
		try {
			const stats = await this.fetchRuntimeStats();
			if (!stats) return;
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
app.get("/admin", (c) => {
	c.header("Cache-Control", "no-store");
	c.header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'");
	c.header("X-Content-Type-Options", "nosniff");
	c.header("Referrer-Policy", "no-referrer");
	return c.html(ADMIN_HTML);
});
app.all("/api/admin/*", async (c) => {
	const url = new URL(c.req.url);
	url.pathname = url.pathname.replace(/^\/api\/admin/, "/__admin");
	try {
		return await c.env.MY_CONTAINER.getByName("vless-ws").fetch(new Request(url, c.req.raw));
	} catch (error) {
		console.error("Admin Durable Object request failed:", error);
		return c.json({ error: "Admin service unavailable. Check Worker logs for details." }, 502);
	}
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
