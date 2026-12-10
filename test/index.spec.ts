import { afterEach, describe, expect, it, vi } from "vitest";
import worker, { MyContainer } from "../src/index";

function createEnv() {
	const fetch = vi.fn(async () => new Response("container response"));
	const getByName = vi.fn(() => ({ fetch }));
	const env = {
		MY_CONTAINER: { getByName },
	} as unknown as Env;
	return { env, fetch, getByName };
}

function wsRequest(url = "https://example.com/ws") {
	return new Request(url, { headers: { Upgrade: "websocket" } });
}

function createContainer(running = false) {
	let adminAuth: { salt: string; password_hash: string; iterations: number } | undefined;
	const sessions = new Map<string, number>();
	const loginAttempts = new Map<string, { attempts: number; windowStartedAt: number; lockedUntil: number }>();
	const users: Array<{
		id: string; name: string; uuid: string; enabled: number; max_devices: number;
		active_devices: number; upload_bytes: number; download_bytes: number; created_at: string;
	}> = [];
	const health = vi.fn(async () => new Response(null, { status: 200 }));
	const forward = vi.fn(async (_request: Request) => new Response("upstream"));
	let resolveExit: () => void;
	let rejectExit: (error: Error) => void;
	const container = {
		running,
		images: { base: "registry.cloudflare.com/example/image@sha256:abc" },
		start: vi.fn((options: { env: Record<string, string> }) => {
			expect(options.env.CONTROL_TOKEN).toBe("control-test-token");
			container.running = true;
		}),
		setInactivityTimeout: vi.fn(async () => undefined),
		monitor: vi.fn(() => new Promise<void>((resolve, reject) => {
			resolveExit = resolve;
			rejectExit = reject;
		})),
		getTcpPort: vi.fn(() => ({
			fetch: (request: Request | string) => {
				if (typeof request === "string") return health();
				if (new URL(request.url).pathname === "/internal/config") {
					return Promise.resolve(Response.json({ ok: true }));
				}
				return forward(request);
			},
		})),
	};
	const waitUntil = vi.fn();
	const sql = { exec: vi.fn((statement: string, ...args: unknown[]) => {
		const query = statement.toLowerCase().replace(/\s+/g, " ").trim();
		let rows: unknown[] = [];
		if (query.startsWith("select id,name,uuid,enabled,max_devices,active_devices,upload_bytes,download_bytes,created_at from users order by")) {
			rows = [...users];
		} else if (query.startsWith("select id,name,uuid,enabled,max_devices,active_devices,upload_bytes,download_bytes,created_at from users where id")) {
			const user = users.find((item) => item.id === args[0]);
			rows = user ? [user] : [];
		} else if (query.startsWith("insert into users")) {
			users.push({
				id: args[0] as string,
				name: args[1] as string,
				uuid: args[2] as string,
				enabled: args[3] as number,
				max_devices: args[4] as number,
				active_devices: 0,
				upload_bytes: 0,
				download_bytes: 0,
				created_at: args[7] as string,
			});
		} else if (query.startsWith("update users set active_devices=0")) {
			for (const user of users) user.active_devices = 0;
		} else if (query.startsWith("select id from admin_auth")) {
			rows = adminAuth ? [{ id: 1 }] : [];
		} else if (query.startsWith("select salt,password_hash")) {
			rows = adminAuth ? [adminAuth] : [];
		} else if (query.startsWith("insert or ignore into admin_auth")) {
			if (!adminAuth) {
				adminAuth = {
					salt: args[0] as string,
					password_hash: args[1] as string,
					iterations: args[2] as number,
				};
			}
		} else if (query.startsWith("insert into admin_sessions")) {
			sessions.set(args[0] as string, args[1] as number);
		} else if (query.startsWith("select token_hash from admin_sessions")) {
			const expiresAt = sessions.get(args[0] as string);
			rows = expiresAt !== undefined && expiresAt > (args[1] as number)
				? [{ token_hash: args[0] }]
				: [];
		} else if (query.startsWith("delete from admin_sessions where expires_at")) {
			for (const [hash, expiresAt] of sessions) {
				if (expiresAt <= (args[0] as number)) sessions.delete(hash);
			}
		} else if (query.startsWith("delete from admin_sessions where token_hash")) {
			sessions.delete(args[0] as string);
		} else if (query.startsWith("select locked_until from admin_login_attempts")) {
			const attempt = loginAttempts.get(args[0] as string);
			rows = attempt ? [{ locked_until: attempt.lockedUntil }] : [];
		} else if (query.startsWith("insert into admin_login_attempts")) {
			const hash = args[0] as string;
			const now = args[1] as number;
			const windowStart = args[2] as number;
			const current = loginAttempts.get(hash);
			if (!current || current.windowStartedAt <= windowStart) {
				loginAttempts.set(hash, { attempts: 1, windowStartedAt: now, lockedUntil: 0 });
			} else {
				const attempts = current.attempts + 1;
				loginAttempts.set(hash, {
					attempts,
					windowStartedAt: current.windowStartedAt,
					lockedUntil: attempts >= (args[5] as number) ? args[6] as number : current.lockedUntil,
				});
			}
		} else if (query.startsWith("delete from admin_login_attempts")) {
			loginAttempts.delete(args[0] as string);
		}
		return { toArray: () => rows };
	}) };
	const object: MyContainer = Object.create(MyContainer.prototype);
	Object.defineProperty(object, "ctx", {
		value: {
			container,
			waitUntil,
			id: { toString: () => "test-instance" },
			storage: { sql },
		},
	});
	Object.defineProperty(object, "env", {
		configurable: true,
		value: {},
	});
	Object.defineProperty(object, "ready", { value: Promise.resolve() });
	Object.defineProperty(object, "controlToken", { value: "control-test-token" });
	return {
		object,
		container,
		health,
		forward,
		waitUntil,
		exit: () => {
			container.running = false;
			resolveExit();
		},
		fail: () => {
			container.running = false;
			rejectExit(new Error("exit code 1"));
		},
	};
}

function adminRequest(path: string, options: { method?: string; token?: string; body?: unknown } = {}) {
	const headers = new Headers();
	if (options.token) headers.set("Authorization", `Bearer ${options.token}`);
	if (options.body !== undefined) headers.set("Content-Type", "application/json");
	return new Request(`https://example.com/__admin${path}`, {
		method: options.method ?? "GET",
		headers,
		body: options.body === undefined ? undefined : JSON.stringify(options.body),
	});
}

afterEach(() => vi.restoreAllMocks());

describe("Worker routes", () => {
	it("shows service information without starting a container", async () => {
		const { env, getByName } = createEnv();
		const response = await worker.request("http://example.com/", undefined, env);
		expect(response.status).toBe(200);
		expect(await response.text()).toContain("Network: TCP + UDP");
		expect(getByName).not.toHaveBeenCalled();
	});

	it("serves the admin panel", async () => {
		const { env, getByName } = createEnv();
		const response = await worker.request("http://example.com/admin", undefined, env);
		expect(response.status).toBe(200);
		const html = await response.text();
		expect(html).toContain("VLESS Control Panel");
		expect(html).toContain("Set up your admin password");
		expect(response.headers.get("content-security-policy")).toContain("frame-ancestors 'none'");
		expect(getByName).not.toHaveBeenCalled();
	});

	it("routes WebSocket upgrades to one stable VLESS container", async () => {
		const { env, fetch, getByName } = createEnv();
		const response = await worker.request("http://example.com/ws", { headers: { Upgrade: "websocket" } }, env);
		expect(response.status).toBe(200);
		expect(getByName).toHaveBeenCalledWith("vless-ws");
		expect(fetch).toHaveBeenCalledOnce();
	});

	it("routes authenticated admin API requests to the Durable Object", async () => {
		const { env, fetch } = createEnv();
		const response = await worker.request("http://example.com/api/admin/users", {
			headers: { Authorization: "Bearer session-token" },
		}, env);
		expect(response.status).toBe(200);
		expect(fetch).toHaveBeenCalledOnce();
	});

	it("requires first-time admin password setup and protects later requests with sessions", async () => {
		const { object } = createContainer();
		const password = "simple123";
		const initialStatus = await object.fetch(adminRequest("/auth/status"));
		expect(await initialStatus.json()).toEqual({ configured: false });

		const shortPassword = await object.fetch(adminRequest("/auth/setup", {
			method: "POST",
			body: { password: "short7" },
		}));
		expect(shortPassword.status).toBe(400);

		const oversizedPassword = await object.fetch(adminRequest("/auth/setup", {
			method: "POST",
			body: { password: "x".repeat(5000) },
		}));
		expect(oversizedPassword.status).toBe(400);

		const setup = await object.fetch(adminRequest("/auth/setup", {
			method: "POST",
			body: { password },
		}));
		expect(setup.status).toBe(201);
		const setupSession = await setup.json() as { token: string };
		expect(setupSession.token).toBeTruthy();

		const repeatSetup = await object.fetch(adminRequest("/auth/setup", {
			method: "POST",
			body: { password: "another-long-password" },
		}));
		expect(repeatSetup.status).toBe(409);

		const unauthorized = await object.fetch(adminRequest("/users"));
		expect(unauthorized.status).toBe(401);

		const badLogin = await object.fetch(adminRequest("/auth/login", {
			method: "POST",
			body: { password: "incorrect-password" },
		}));
		expect(badLogin.status).toBe(401);

		const login = await object.fetch(adminRequest("/auth/login", {
			method: "POST",
			body: { password },
		}));
		expect(login.status).toBe(200);
		const loginSession = await login.json() as { token: string };
		const authorized = await object.fetch(adminRequest("/users", { token: loginSession.token }));
		expect(authorized.status).toBe(200);
		const createUser = await object.fetch(adminRequest("/users", {
			method: "POST",
			token: loginSession.token,
			body: { name: "Panha", maxDevices: 3 },
		}));
		expect(createUser.status).toBe(201);
		const created = await createUser.json() as { user: { maxDevices: number; activeDevices: number } };
		expect(created.user).toMatchObject({ maxDevices: 3, activeDevices: 0 });
		const userList = await object.fetch(adminRequest("/users", { token: loginSession.token }));
		const listed = await userList.json() as { users: Array<{ maxDevices: number; activeDevices: number; max_devices?: number }> };
		expect(listed.users[0]).toMatchObject({ maxDevices: 3, activeDevices: 0 });
		expect(listed.users[0].max_devices).toBeUndefined();

		const logout = await object.fetch(adminRequest("/auth/logout", {
			method: "POST",
			token: loginSession.token,
		}));
		expect(logout.status).toBe(200);
		const expiredSession = await object.fetch(adminRequest("/users", { token: loginSession.token }));
		expect(expiredSession.status).toBe(401);

		for (let attempt = 0; attempt < 5; attempt++) {
			const failedAttempt = await object.fetch(adminRequest("/auth/login", {
				method: "POST",
				body: { password: "incorrect-password" },
			}));
			expect(failedAttempt.status).toBe(401);
		}
		const rateLimited = await object.fetch(adminRequest("/auth/login", {
			method: "POST",
			body: { password },
		}));
		expect(rateLimited.status).toBe(429);
	});

	it("rejects a request to /ws without a WebSocket upgrade", async () => {
		const { env, getByName } = createEnv();
		const response = await worker.request("http://example.com/ws", undefined, env);
		expect(response.status).toBe(426);
		expect(getByName).not.toHaveBeenCalled();
	});

	it("returns 404 for unknown routes", async () => {
		const { env } = createEnv();
		const response = await worker.request("http://example.com/missing", undefined, env);
		expect(response.status).toBe(404);
	});
});

describe("Container lifecycle and account synchronization", () => {
	it("starts the container with its private internal token and synchronizes accounts", async () => {
		const { object, container, forward } = createContainer();
		await object.fetch(wsRequest());
		expect(container.start).toHaveBeenCalledWith({
			image: container.images.base,
			instance: "lite",
			enableInternet: true,
			env: { CONTROL_TOKEN: "control-test-token" },
		});
		expect(container.setInactivityTimeout).toHaveBeenCalledWith(120_000);
		expect(forward).toHaveBeenCalledOnce();
	});

	it("rejects non-WebSocket requests before starting the container", async () => {
		const { object, container } = createContainer();
		const response = await object.fetch(new Request("https://example.com/ws"));
		expect(response.status).toBe(426);
		expect(container.start).not.toHaveBeenCalled();
	});

	it("preserves WebSocket path, query, upgrade and response", async () => {
		const { object, forward } = createContainer(true);
		const upstream = new Response("upstream");
		forward.mockResolvedValue(upstream);
		const response = await object.fetch(wsRequest("https://example.com/ws?transport=ws"));
		const request = forward.mock.calls[0][0];
		expect(request.url).toBe("http://container/ws?transport=ws");
		expect(request.headers.get("upgrade")).toBe("websocket");
		expect(request.headers.has("host")).toBe(false);
		expect(response).toBe(upstream);
	});

	it("observes container failure and restarts on a later request", async () => {
		const logged = vi.spyOn(console, "error").mockImplementation(() => {});
		const { object, container, waitUntil, fail } = createContainer();
		await object.fetch(wsRequest());
		fail();
		await waitUntil.mock.calls[0][0];
		expect(logged).toHaveBeenCalledWith("VLESS container failed:", expect.any(Error));
		await object.fetch(wsRequest());
		expect(container.start).toHaveBeenCalledTimes(2);
		expect(container.monitor).toHaveBeenCalledTimes(2);
	});

	it("bounds readiness retries and permits recovery", async () => {
		vi.spyOn(scheduler, "wait").mockResolvedValue(undefined);
		const { object, health, forward } = createContainer();
		health.mockResolvedValue(new Response(null, { status: 503 }));
		await expect(object.fetch(wsRequest())).rejects.toThrow("did not become ready");
		expect(health).toHaveBeenCalledTimes(100);
		expect(forward).not.toHaveBeenCalled();
		health.mockResolvedValue(new Response(null, { status: 200 }));
		await object.fetch(wsRequest());
		expect(forward).toHaveBeenCalledOnce();
	});
});
