import { afterEach, describe, expect, it, vi } from "vitest";
import worker, { MyContainer } from "../src/index";

function createEnv() {
	const fetch = vi.fn(async () => new Response("container response"));
	const getByName = vi.fn(() => ({ fetch }));
	const env = {
		MY_CONTAINER: { getByName },
		ADMIN_TOKEN: "admin-test-token",
		CONTROL_TOKEN: "control-test-token",
	} as unknown as Env;
	return { env, fetch, getByName };
}

function wsRequest(url = "https://example.com/ws") {
	return new Request(url, { headers: { Upgrade: "websocket" } });
}

function createContainer(running = false) {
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
	const sql = {
		exec: vi.fn(() => ({ toArray: () => [] })),
	};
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
		value: { ADMIN_TOKEN: "admin-test-token", CONTROL_TOKEN: "control-test-token" },
	});
	Object.defineProperty(object, "ready", { value: Promise.resolve() });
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
		expect(await response.text()).toContain("VLESS Control Panel");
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
			headers: { Authorization: "Bearer admin-test-token" },
		}, env);
		expect(response.status).toBe(200);
		expect(fetch).toHaveBeenCalledOnce();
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
	it("starts with the internal control secret and synchronizes the account list", async () => {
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

	it("rejects a missing control secret", async () => {
		const { object, container } = createContainer();
		Object.defineProperty(object, "env", { value: { CONTROL_TOKEN: "" } });
		const response = await object.fetch(wsRequest());
		expect(response.status).toBe(503);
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
