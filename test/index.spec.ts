import { afterEach, describe, expect, it, vi } from "vitest";
import worker, { isClientIpAllowed, MyContainer } from "../src/index";

describe("per-account client IP restrictions", () => {
  it("allows the registered IP and blocks a different IP when the limit is one", () => {
    const account = { clientIpLimit: 1, clientIps: ["36.37.142.95"] };
    expect(isClientIpAllowed(account, "36.37.142.95")).toBe(true);
    expect(isClientIpAllowed(account, "203.0.113.8")).toBe(false);
  });

  it("allows a waiting IP to claim a released slot after the active IP is removed", () => {
    const account = { clientIpLimit: 1, clientIps: ["36.37.142.95"] };
    expect(isClientIpAllowed(account, "203.0.113.8")).toBe(false);
    account.clientIps = [];
    expect(isClientIpAllowed(account, "203.0.113.8")).toBe(true);
  });

  it("allows registration up to the configured distinct IP count", () => {
    const account = { clientIpLimit: 2, clientIps: ["36.37.142.95"] };
    expect(isClientIpAllowed(account, "203.0.113.8")).toBe(true);
    expect(isClientIpAllowed(account, "")).toBe(false);
  });

  it("treats zero as unlimited", () => {
    expect(isClientIpAllowed({ clientIpLimit: 0, clientIps: [] }, "203.0.113.8")).toBe(true);
  });
});

function createEnv() {
	const fetch = vi.fn(async (_request?: Request) => new Response("container response"));
	const warm = vi.fn(async () => undefined);
	const getByName = vi.fn(() => ({ fetch, warm }));
	const env = {
		MY_CONTAINER: { getByName },
		PNCAM_ADMIN_PASSWORD: "test-admin-password",
	} as unknown as Env;
	return { env, fetch, getByName, warm };
}

function wsRequest(url = "https://example.com/ws") {
	return new Request(url, { headers: { Upgrade: "websocket" } });
}

function createContainer(running = false, seedAccount = true, resourceEnv: Record<string, string> = {}) {
	const readiness = vi.fn(async () => new Response(null, { status: 404 }));
	const forward = vi.fn(async (_request: Request) => new Response("upstream"));
	const connect = vi.fn(() => ({
		opened: readiness().then((response) => {
			if (response.status >= 500) {
				throw new Error(`Readiness probe returned ${response.status}`);
			}
		}),
		close: vi.fn(),
	}));
	let resolveExit: (() => void) | undefined;
	let rejectExit: ((error: Error) => void) | undefined;
	const container = {
		running,
		images: { base: "registry.cloudflare.com/example/image@sha256:abc" },
		start: vi.fn((_options: { env: Record<string, string>; instance: unknown }) => {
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
		destroy: vi.fn(async () => {
			container.running = false;
			resolveExit?.();
		}),
		getTcpPort: vi.fn((port: number) => {
			expect(port).toBe(8080);
			return {
				connect,
				fetch: (request: Request | string) =>
					typeof request === "string" ? readiness() : forward(request),
			};
		}),
	};
	const storedValues = new Map<string, unknown>();
	if (seedAccount) storedValues.set("pncam-accounts", {
		"de305d54-75b4-431b-adb2-eb6b9e546014": {
			uuid: "de305d54-75b4-431b-adb2-eb6b9e546014", deviceLimit: 1,
			name: "Test account", enabled: true, createdAt: "2026-01-01T00:00:00.000Z",
		},
	});
	const storage = {
		get: vi.fn(async <T>(key: string) => storedValues.get(key) as T | undefined),
		put: vi.fn(async (key: string, value: unknown) => { storedValues.set(key, value); }),
		delete: vi.fn(async (key: string) => storedValues.delete(key)),
		list: vi.fn(async <T>(options?: { prefix?: string }) => new Map(
			Array.from(storedValues.entries())
				.filter(([key]) => key.startsWith(options?.prefix ?? ""))
			.map(([key, value]) => [key, value as T]),
		)),
	};
	const waitUntil = vi.fn();
	const object: MyContainer = Object.create(MyContainer.prototype);
	Object.defineProperty(object, "sessions", { value: new Map(), configurable: true });
	Object.defineProperty(object, "adminTokens", { value: new Map(), configurable: true });
	Object.defineProperty(object, "ctx", {
		value: { container, storage, waitUntil, blockConcurrencyWhile: vi.fn(async (callback: () => Promise<unknown>) => callback()), id: { toString: () => "test-instance" } },
	});
	Object.defineProperty(object, "env", {
		configurable: true,
		value: { PNCAM_ADMIN_PASSWORD: "test-admin-password", ...resourceEnv },
	});
	return {
		object,
		container,
		readiness,
		forward,
		storage,
		waitUntil,
		exit: () => {
			container.running = false;
			resolveExit?.();
		},
		fail: () => {
			container.running = false;
			rejectExit?.(new Error("exit code 1"));
		},
	};
}

afterEach(() => {
	vi.restoreAllMocks();
	vi.unstubAllGlobals();
});

describe("Worker routes", () => {
	it("shows service information without starting a container", async () => {
		const { env, getByName } = createEnv();
		const response = await worker.request("http://example.com/", undefined, env);
		expect(response.status).toBe(200);
		expect(await response.text()).toContain("WebSocket endpoint: /ws");
		expect(getByName).not.toHaveBeenCalled();
	});

	it("runs the scheduled warm-up against the same named APAC Durable Object as VPN traffic", async () => {
		const { env, getByName, warm } = createEnv();
		await worker.scheduled!({ scheduledTime: Date.UTC(2026, 11, 16, 0, 0) } as ScheduledController, env, {} as ExecutionContext);
		expect(getByName).toHaveBeenCalledWith("vless-ws-apac-se", { locationHint: "apac-se" });
		expect(warm).toHaveBeenCalledOnce();
	});

	it("reports Worker health without starting the VPN container", async () => {
		const { env, getByName } = createEnv();
		const response = await worker.request("http://example.com/health", undefined, env);
		expect(response.status).toBe(200);
		expect(await response.json()).toMatchObject({ status: "ok", component: "worker" });
		expect(getByName).not.toHaveBeenCalled();
	});

	it("routes WebSocket upgrades and forwards Cloudflare's trusted client IP", async () => {
		const { env, fetch, getByName } = createEnv();
		const response = await worker.request(
			"http://example.com/ws",
			{ headers: { Upgrade: "websocket", "CF-Connecting-IP": "203.0.113.24", "X-PNCAM-Client-IP": "198.51.100.99" } },
			env,
		);
		expect(response.status).toBe(200);
		expect(getByName).toHaveBeenCalledWith("vless-ws-apac-se", { locationHint: "apac-se" });
		expect(fetch).toHaveBeenCalledOnce();
		const forwarded = fetch.mock.calls[0][0];
		expect(forwarded?.headers.get("X-PNCAM-Client-IP")).toBe("203.0.113.24");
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


it("routes admin API requests from the Worker to the Durable Object", async () => {
  const { env, fetch, getByName } = createEnv();
  const response = await worker.request("https://example.com/api/settings", {
    headers: { Authorization: "Bearer test-token" },
  }, env);
  expect(getByName).toHaveBeenCalledWith("vless-ws-apac-se", { locationHint: "apac-se" });
  expect(fetch).toHaveBeenCalledOnce();
  expect(response.status).toBe(200);
});

describe("Durable Object storage caching", () => {
  it("loads account storage once for repeated VPN handshakes in the same Durable Object instance", async () => {
    const { object, storage } = createContainer();
    await object.fetch(wsRequest());
    await object.fetch(wsRequest("https://example.com/ws?session=2"));
    expect(storage.get.mock.calls.filter(([key]) => key === "pncam-accounts")).toHaveLength(1);
  });

  it("reuses cached custom domains for repeated dashboard lookups", async () => {
    const apiFetch = vi.fn(async () => new Response(JSON.stringify({
      success: true,
      result: [{ hostname: "container.kh-host.site", service: "white-violet-2541", enabled: true }],
      result_info: { total_pages: 1 },
    }), { headers: { "Content-Type": "application/json" } }));
    vi.stubGlobal("fetch", apiFetch);
    const { object } = createContainer(false, false, {
      CF_ACCOUNT_ID: "test-account",
      CF_API_TOKEN: "test-token",
    });
    const login = await object.fetch(new Request("https://example.com/api/login", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ password: "test-admin-password" }),
    }));
    const { token } = await login.json() as { token: string };
    const headers = { Authorization: `Bearer ${token}` };
    const first = await object.fetch(new Request("https://example.com/api/domains", { headers }));
    const second = await object.fetch(new Request("https://example.com/api/domains", { headers }));
    expect(first.status).toBe(200);
    expect(second.status).toBe(200);
    expect(apiFetch).toHaveBeenCalledOnce();
  });
});

describe("scheduled Container warm-up", () => {
	it("starts the existing Rust image, waits for TCP readiness, and preserves the 15-minute timeout", async () => {
		const { object, container, readiness, forward } = createContainer();
		await object.warm();
		expect(container.start).toHaveBeenCalledOnce();
		expect(readiness).toHaveBeenCalledOnce();
		expect(container.setInactivityTimeout).toHaveBeenCalledWith(900_000);
		expect(forward).not.toHaveBeenCalled();
	});

	it("refreshes the timeout on an already-running Container without restarting it", async () => {
		const { object, container, readiness, storage } = createContainer(true);
		const fingerprint = await (object as any).containerConfigFingerprint(["de305d54-75b4-431b-adb2-eb6b9e546014"]);
		await storage.put("vless-uuids-fingerprint", fingerprint);
		await object.warm();
		expect(container.start).not.toHaveBeenCalled();
		expect(readiness).toHaveBeenCalledOnce();
		expect(container.setInactivityTimeout).toHaveBeenCalledWith(900_000);
	});

	it("does not start a Container when there are no enabled VPN accounts", async () => {
		const { object, container, readiness } = createContainer(false, false);
		await object.warm();
		expect(container.start).not.toHaveBeenCalled();
		expect(readiness).not.toHaveBeenCalled();
		expect(container.setInactivityTimeout).not.toHaveBeenCalled();
	});
});

describe("Container lifecycle and WebSocket forwarding", () => {
	it("starts the image with the enabled account UUID allow-list", async () => {
		const { object, container } = createContainer();
		await object.fetch(wsRequest());
		expect(container.start).toHaveBeenCalledWith({
			image: container.images.base,
			instance: {
				vcpu: 1,
				memoryMib: 1000,
				diskMb: 4000,
			},
			enableInternet: true,
			env: {
				VLESS_UUIDS: "de305d54-75b4-431b-adb2-eb6b9e546014",
        PNCAM_SERVER_MAX_CONNECTIONS: "512",
        PNCAM_SERVER_MAX_TLS_HANDSHAKES: "32",
        PNCAM_SERVER_MAX_CONNECTIONS_PER_IP: "48",
        PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS: "25",
			},
		});
		expect(container.setInactivityTimeout).toHaveBeenCalledWith(900_000);
		expect(container.getTcpPort).toHaveBeenCalledWith(8080);
	});

	it("uses custom Cloudflare Worker resource and Rust server variables for the next container start", async () => {
		const { object, container } = createContainer(false, true, {
			PNCAM_CONTAINER_VCPU: "0.5",
			PNCAM_CONTAINER_MEMORY_MIB: "2048",
			PNCAM_CONTAINER_DISK_MB: "6000",
      PNCAM_SERVER_MAX_CONNECTIONS: "1024",
      PNCAM_SERVER_MAX_TLS_HANDSHAKES: "64",
      PNCAM_SERVER_MAX_CONNECTIONS_PER_IP: "80",
      PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS: "30",
		});
		await object.fetch(wsRequest());
		expect(container.start).toHaveBeenCalledWith(expect.objectContaining({
			instance: { vcpu: 0.5, memoryMib: 2048, diskMb: 6000 },
      env: {
        VLESS_UUIDS: "de305d54-75b4-431b-adb2-eb6b9e546014",
        PNCAM_SERVER_MAX_CONNECTIONS: "1024",
        PNCAM_SERVER_MAX_TLS_HANDSHAKES: "64",
        PNCAM_SERVER_MAX_CONNECTIONS_PER_IP: "80",
        PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS: "30",
      },
		}));
	});

	it("rejects out-of-range Cloudflare Worker resource and server variables", async () => {
		const { object, container } = createContainer(false, true, {
			PNCAM_CONTAINER_MEMORY_MIB: "128",
		});
		await expect(object.fetch(wsRequest())).rejects.toThrow("PNCAM_CONTAINER_MEMORY_MIB");
		expect(container.start).not.toHaveBeenCalled();
	});


  it("rejects invalid Rust server tuning variables", async () => {
    const { object, container } = createContainer(false, true, { PNCAM_SERVER_MAX_CONNECTIONS: "0" });
    await expect(object.fetch(wsRequest())).rejects.toThrow("PNCAM_SERVER_MAX_CONNECTIONS");
    expect(container.start).not.toHaveBeenCalled();
  });


	it("restarts Rust with the complete enabled UUID list after account creation", async () => {
		const { object, container } = createContainer();
		await object.fetch(wsRequest());
		const login = await object.fetch(new Request("https://example.com/api/login", {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({ password: "test-admin-password" }),
		}));
		const { token } = await login.json() as { token: string };
		const addedUuid = "00000000-0000-4000-8000-000000000001";
		const created = await object.fetch(new Request("https://example.com/api/accounts", {
			method: "POST",
			headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
			body: JSON.stringify({ uuid: addedUuid, name: "Second account" }),
		}));
		expect(created.status).toBe(201);
		await object.fetch(wsRequest("https://example.com/ws?after-create=1"));
		expect(container.destroy).toHaveBeenCalledOnce();
		expect(container.start).toHaveBeenCalledTimes(2);
		expect(container.start).toHaveBeenLastCalledWith(expect.objectContaining({
			env: {
            VLESS_UUIDS: `${addedUuid},de305d54-75b4-431b-adb2-eb6b9e546014`,
            PNCAM_SERVER_MAX_CONNECTIONS: "512",
            PNCAM_SERVER_MAX_TLS_HANDSHAKES: "32",
            PNCAM_SERVER_MAX_CONNECTIONS_PER_IP: "48",
            PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS: "25",
          },
		}));
	});

	it("reuses the successful listener readiness check for later sessions", async () => {
		const { object, container, readiness, forward } = createContainer();
		await object.fetch(wsRequest());
		await object.fetch(wsRequest("https://example.com/ws?session=2"));
		expect(readiness).toHaveBeenCalledOnce();
		expect(forward).toHaveBeenCalledTimes(2);
		// The timeout is configured once at startup, not on every session.
		expect(container.setInactivityTimeout).toHaveBeenCalledOnce();
	});

	it("keeps admin sessions in Durable Object storage and revokes them on logout", async () => {
    const { object, storage } = createContainer(false, false);
    const login = await object.fetch(new Request("https://example.com/api/login", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ password: "test-admin-password" }),
    }));
    expect(login.status).toBe(200);
    const { token } = await login.json() as { token: string };
    expect(token).toBeTruthy();

    const accounts = await object.fetch(new Request("https://example.com/api/accounts", {
      headers: { Authorization: `Bearer ${token}` },
    }));
    expect(accounts.status).toBe(200);
    expect(await accounts.json()).toMatchObject({ accounts: [], online: [] });
    expect(storage.get.mock.calls.filter(([key]) => String(key).startsWith("pncam-admin-token:"))).toHaveLength(0);

    const logout = await object.fetch(new Request("https://example.com/api/logout", {
      method: "POST",
      headers: { Authorization: `Bearer ${token}` },
    }));
    expect(logout.status).toBe(200);

    const rejected = await object.fetch(new Request("https://example.com/api/accounts", {
      headers: { Authorization: `Bearer ${token}` },
    }));
    expect(rejected.status).toBe(401);
  });

  it("creates VPN accounts with generated UUID without a runtime UUID secret", async () => {
    const { object, container } = createContainer(false, false);
    Object.defineProperty(object, "env", {
      configurable: true,
      value: { PNCAM_ADMIN_PASSWORD: "test-admin-password" },
    });
    const login = await object.fetch(new Request("https://example.com/api/login", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ password: "test-admin-password" }),
    }));
    expect(login.status).toBe(200);
    const { token } = await login.json() as { token: string };

    const created = await object.fetch(new Request("https://example.com/api/accounts", {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
      body: JSON.stringify({ name: "Generated user" }),
    }));
    expect(created.status).toBe(201);
    const { account } = await created.json() as { account: { uuid: string; deviceLimit: number; name: string } };
    expect(account.uuid).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
    expect(account.deviceLimit).toBe(1);
    expect(account.name).toBe("Generated user");
    expect(container.start).not.toHaveBeenCalled();
  });

		it("accepts configurable device limits and rejects invalid values", async () => {
		const { object } = createContainer(false, false);
		const login = await object.fetch(new Request("https://example.com/api/login", {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({ password: "test-admin-password" }),
		}));
		const { token } = await login.json() as { token: string };
		const headers = { "Content-Type": "application/json", Authorization: `Bearer ${token}` };
		const created = await object.fetch(new Request("https://example.com/api/accounts", {
			method: "POST",
			headers,
			body: JSON.stringify({ name: "Two devices", deviceLimit: 101, clientIpLimit: 1, validityDays: 30, bandwidthLimitGb: 5 }),
		}));
		expect(created.status).toBe(201);
		const { account } = await created.json() as { account: { uuid: string; deviceLimit: number; clientIpLimit: number; clientIps: string[]; validityDays: number; bandwidthLimitBytes: number; usedBytes: number } };
		expect(account.deviceLimit).toBe(101);
    expect(account.clientIpLimit).toBe(1);
    expect(account.clientIps).toEqual([]);
		expect(account.validityDays).toBe(30);
		expect(account.bandwidthLimitBytes).toBe(5_000_000_000);
		expect(account.usedBytes).toBe(0);
		const updated = await object.fetch(new Request(`https://example.com/api/accounts/${account.uuid}`, {
			method: "PATCH",
			headers,
			body: JSON.stringify({ deviceLimit: 1000, clientIpLimit: 2, validityDays: 60, bandwidthLimitGb: 10 }),
		}));
		expect(updated.status).toBe(200);
		const updatedAccount = (await updated.json() as { account: { deviceLimit: number; clientIpLimit: number; clientIps: string[]; validityDays: number; bandwidthLimitBytes: number } }).account;
		expect(updatedAccount.deviceLimit).toBe(1000);
    expect(updatedAccount.clientIpLimit).toBe(2);
    expect(updatedAccount.clientIps).toEqual([]);
		expect(updatedAccount.validityDays).toBe(60);
		expect(updatedAccount.bandwidthLimitBytes).toBe(10_000_000_000);
		const reset = await object.fetch(new Request(`https://example.com/api/accounts/${account.uuid}`, {
      method: "PATCH", headers, body: JSON.stringify({ resetClientIps: true }),
    }));
    expect(reset.status).toBe(200);
    const invalidIpLimit = await object.fetch(new Request(`https://example.com/api/accounts/${account.uuid}`, {
      method: "PATCH", headers, body: JSON.stringify({ clientIpLimit: -1 }),
    }));
    expect(invalidIpLimit.status).toBe(400);
    const invalid = await object.fetch(new Request(`https://example.com/api/accounts/${account.uuid}`, {
			method: "PATCH",
			headers,
			body: JSON.stringify({ deviceLimit: 0 }),
		}));
		expect(invalid.status).toBe(400);
    const fractional = await object.fetch(new Request("https://example.com/api/accounts", {
      method: "POST", headers, body: JSON.stringify({ name: "Fractional", deviceLimit: 1.5 }),
    }));
    expect(fractional.status).toBe(400);
	});


it("rejects non-WebSocket requests before starting the container", async () => {
		const { object, container } = createContainer();
		const response = await object.fetch(new Request("https://example.com/ws"));
		expect(response.status).toBe(426);
		expect(container.start).not.toHaveBeenCalled();
	});

	it("rejects non-GET WebSocket requests before starting the container", async () => {
		const { object, container } = createContainer();
		const response = await object.fetch(
			new Request("https://example.com/ws", { method: "POST", headers: { Upgrade: "websocket" } }),
		);
		expect(response.status).toBe(405);
		expect(container.start).not.toHaveBeenCalled();
	});

	it("does not start the Rust engine when there are no enabled accounts", async () => {
		const { object, container } = createContainer(false, false);
		const response = await object.fetch(wsRequest());
		expect(response.status).toBe(503);
		expect(container.start).not.toHaveBeenCalled();
	});

	it("shares startup and does not forward until the Rust listener responds", async () => {
		const { object, container, readiness, forward } = createContainer();
		let ready: (response: Response) => void;
		readiness.mockImplementation(
			() =>
				new Promise((resolve) => {
					ready = resolve;
				}),
		);
		const first = object.fetch(wsRequest());
		const second = object.fetch(wsRequest("https://example.com/ws?client=2"));
		await vi.waitFor(() => expect(readiness).toHaveBeenCalledOnce());
		expect(container.start).toHaveBeenCalledOnce();
		expect(forward).not.toHaveBeenCalled();
		ready!(new Response(null, { status: 404 }));
		await Promise.all([first, second]);
		expect(forward).toHaveBeenCalledTimes(2);
	});

	it("retries connection failures and server errors but accepts an HTTP 4xx listener response", async () => {
		vi.spyOn(MyContainer.prototype as any, "waitForReadinessRetry").mockResolvedValue(undefined);
		const { object, readiness, forward } = createContainer();
		readiness
			.mockRejectedValueOnce(new Error("not listening"))
			.mockResolvedValueOnce(new Response(null, { status: 503 }))
			.mockResolvedValueOnce(new Response(null, { status: 404 }));
		await object.fetch(wsRequest());
		expect(readiness).toHaveBeenCalledTimes(3);
		expect(forward).toHaveBeenCalledOnce();
	});

	it("bounds readiness retries and lets a later request recover", async () => {
		vi.spyOn(MyContainer.prototype as any, "waitForReadinessRetry").mockResolvedValue(undefined);
		const { object, container, readiness, forward } = createContainer();
		readiness.mockResolvedValue(new Response(null, { status: 503 }));
		await expect(object.fetch(wsRequest())).rejects.toThrow("did not become ready");
		expect(readiness).toHaveBeenCalledTimes(60);
		expect(forward).not.toHaveBeenCalled();
		readiness.mockResolvedValue(new Response(null, { status: 404 }));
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
		const { object, container, waitUntil, fail, readiness } = createContainer();
		await object.fetch(wsRequest());
		fail();
		await waitUntil.mock.calls[0][0];
		expect(logged).toHaveBeenCalledWith("Rust VLESS container failed:", expect.any(Error));
		await object.fetch(wsRequest());
		expect(readiness).toHaveBeenCalledTimes(2);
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

  it("returns persisted VPN settings even when Cloudflare domain discovery is not configured", async () => {
    const { object } = createContainer(false, false);
    const login = await object.fetch(new Request("https://example.com/api/login", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ password: "test-admin-password" }),
    }));
    const { token } = await login.json() as { token: string };
    const response = await object.fetch(new Request("https://example.com/api/settings", {
      headers: { Authorization: "Bearer " + token },
    }));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ addressHost: "104.18.36.89", sniHost: "" });
  });

  it("returns a clear 503 when custom-domain discovery is not configured", async () => {
    const { object } = createContainer(false, false);
    const login = await object.fetch(new Request("https://example.com/api/login", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ password: "test-admin-password" }),
    }));
    const { token } = await login.json() as { token: string };
    const response = await object.fetch(new Request("https://example.com/api/domains", {
      headers: { Authorization: "Bearer " + token },
    }));
    expect(response.status).toBe(503);
    expect(await response.json()).toMatchObject({ error: expect.stringContaining("CF_ACCOUNT_ID") });
  });

  it("returns a JSON 404 for an unknown authenticated API endpoint", async () => {
    const { object } = createContainer(false, false);
    const login = await object.fetch(new Request("https://example.com/api/login", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ password: "test-admin-password" }),
    }));
    const { token } = await login.json() as { token: string };
    const response = await object.fetch(new Request("https://example.com/api/not-a-route", {
      headers: { Authorization: "Bearer " + token },
    }));
    expect(response.status).toBe(404);
    expect(response.headers.get("content-type")).toContain("application/json");
    expect(await response.json()).toEqual({ error: "Not found" });
  });

});
