import { afterEach, describe, expect, it, vi } from "vitest";
import worker, { MyContainer } from "../src/index";

function createEnv(uuid = "de305d54-75b4-431b-adb2-eb6b9e546014") {
	const fetch = vi.fn(async () => new Response("container response"));
	const getByName = vi.fn(() => ({ fetch }));
	const env = {
		MY_CONTAINER: { getByName },
		VLESS_UUID: uuid,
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
			expect(options.env.VLESS_UUID).toBe("de305d54-75b4-431b-adb2-eb6b9e546014");
			container.running = true;
		}),
		setInactivityTimeout: vi.fn(async () => {
			expect(container.running).toBe(true);
		}),
		monitor: vi.fn(
			() =>
				new Promise<void>((resolve, reject) => {
					resolveExit = resolve;
					rejectExit = reject;
				}),
		),
		getTcpPort: vi.fn(() => ({
			fetch: (request: Request | string) =>
				typeof request === "string" ? health() : forward(request),
		})),
	};
	const waitUntil = vi.fn();
	const object: MyContainer = Object.create(MyContainer.prototype);
	Object.defineProperty(object, "ctx", {
		value: { container, waitUntil, id: { toString: () => "test-instance" } },
	});
	Object.defineProperty(object, "env", {
		configurable: true,
		value: { VLESS_UUID: "de305d54-75b4-431b-adb2-eb6b9e546014" },
	});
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
		expect(await response.text()).toContain("WebSocket endpoint: /ws");
		expect(getByName).not.toHaveBeenCalled();
	});

	it("routes WebSocket upgrades to one stable VLESS container", async () => {
		const { env, fetch, getByName } = createEnv();
		const response = await worker.request(
			"http://example.com/ws",
			{ headers: { Upgrade: "websocket" } },
			env,
		);
		expect(response.status).toBe(200);
		expect(getByName).toHaveBeenCalledWith("vless-ws");
		expect(fetch).toHaveBeenCalledOnce();
	});

	it("rejects a request to /ws without a WebSocket upgrade", async () => {
		const { env, getByName } = createEnv();
		const response = await worker.request("http://example.com/ws", undefined, env);
		expect(response.status).toBe(426);
		expect(getByName).not.toHaveBeenCalled();
	});

	it("returns 404 for unknown routes without starting a container", async () => {
		const { env, getByName } = createEnv();
		const response = await worker.request("http://example.com/missing", undefined, env);
		expect(response.status).toBe(404);
		expect(getByName).not.toHaveBeenCalled();
	});
});

describe("Container lifecycle and WebSocket forwarding", () => {
	it("starts the image with outbound Internet and the UUID secret", async () => {
		const { object, container } = createContainer();
		await object.fetch(wsRequest());
		expect(container.start).toHaveBeenCalledWith({
			image: container.images.base,
			instance: "lite",
			enableInternet: true,
			env: {
				VLESS_UUID: "de305d54-75b4-431b-adb2-eb6b9e546014",
				GRPC_NAME: "GunService",
			},
		});
		expect(container.setInactivityTimeout).toHaveBeenCalledWith(120_000);
	});

	it("rejects non-WebSocket requests before starting the container", async () => {
		const { object, container } = createContainer();
		const response = await object.fetch(new Request("https://example.com/ws"));
		expect(response.status).toBe(426);
		expect(container.start).not.toHaveBeenCalled();
	});

	it("rejects missing UUID configuration", async () => {
		const { object, container } = createContainer();
		Object.defineProperty(object, "env", { value: { VLESS_UUID: "" } });
		const response = await object.fetch(wsRequest());
		expect(response.status).toBe(503);
		expect(container.start).not.toHaveBeenCalled();
	});

	it("shares startup and does not forward until the health check succeeds", async () => {
		const { object, container, health, forward } = createContainer();
		let ready: (response: Response) => void;
		health.mockImplementation(
			() =>
				new Promise((resolve) => {
					ready = resolve;
				}),
		);
		const first = object.fetch(wsRequest());
		const second = object.fetch(wsRequest("https://example.com/ws?client=2"));
		await vi.waitFor(() => expect(health).toHaveBeenCalledOnce());
		expect(container.start).toHaveBeenCalledOnce();
		expect(forward).not.toHaveBeenCalled();
		ready!(new Response(null, { status: 200 }));
		await Promise.all([first, second]);
		expect(forward).toHaveBeenCalledTimes(2);
	});

	it("retries connection failures and unhealthy responses", async () => {
		vi.spyOn(scheduler, "wait").mockResolvedValue(undefined);
		const { object, health, forward } = createContainer();
		health
			.mockRejectedValueOnce(new Error("not listening"))
			.mockResolvedValueOnce(new Response(null, { status: 503 }));
		await object.fetch(wsRequest());
		expect(health).toHaveBeenCalledTimes(3);
		expect(forward).toHaveBeenCalledOnce();
	});

	it("bounds readiness retries and lets a later request recover", async () => {
		vi.spyOn(scheduler, "wait").mockResolvedValue(undefined);
		const { object, container, health, forward } = createContainer();
		health.mockResolvedValue(new Response(null, { status: 503 }));
		await expect(object.fetch(wsRequest())).rejects.toThrow("did not become ready");
		expect(health).toHaveBeenCalledTimes(100);
		expect(forward).not.toHaveBeenCalled();
		health.mockResolvedValue(new Response(null, { status: 200 }));
		await object.fetch(wsRequest());
		expect(container.start).toHaveBeenCalledOnce();
		expect(forward).toHaveBeenCalledOnce();
	});

	it("preserves the WebSocket upgrade, path, query, and response", async () => {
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

	it("does not replay a failed WebSocket request", async () => {
		const { object, forward } = createContainer();
		forward.mockRejectedValue(new Error("connection closed"));
		await expect(object.fetch(wsRequest())).rejects.toThrow("connection closed");
		expect(forward).toHaveBeenCalledOnce();
	});

	it("observes failure and restarts on the next request", async () => {
		const logged = vi.spyOn(console, "error").mockImplementation(() => {});
		const { object, container, waitUntil, fail } = createContainer();
		await object.fetch(wsRequest());
		fail();
		await waitUntil.mock.calls[0][0];
		expect(logged).toHaveBeenCalledWith("Rust VLESS container failed:", expect.any(Error));
		await object.fetch(wsRequest());
		expect(container.start).toHaveBeenCalledTimes(2);
		expect(container.monitor).toHaveBeenCalledTimes(2);
	});

	it("observes successful container exit", async () => {
		const logged = vi.spyOn(console, "log").mockImplementation(() => {});
		const { object, waitUntil, exit } = createContainer();
		await object.fetch(wsRequest());
		exit();
		await waitUntil.mock.calls[0][0];
		expect(logged).toHaveBeenCalledWith("Rust VLESS container exited successfully");
	});
});
