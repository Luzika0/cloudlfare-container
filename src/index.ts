import { DurableObject } from "cloudflare:workers";
import { Hono } from "hono";

const VLESS_PORT = 8080;
const INACTIVITY_TIMEOUT_MS = 15 * 60 * 1000;
const READINESS_ATTEMPTS = 60;
const READINESS_INTERVAL_MS = 200;
const UUIDS_FINGERPRINT_KEY = "vless-uuids-fingerprint";
const ACCOUNTS_KEY = "pncam-accounts";
const VPN_SETTINGS_KEY = "pncam-vpn-settings";
const DEVICES_KEY_PREFIX = "pncam-devices:";
const DEVICE_BANS_KEY_PREFIX = "pncam-device-bans:";
const ADMIN_TOKEN_PREFIX = "pncam-admin-token:";
const ACTIVE_SESSIONS_PREFIX = "pncam-active-session:";

interface Account {
  uuid: string;
  deviceLimit: number;
  hwidLimit: number;
  peakDevices: number;
  name: string;
  enabled: boolean;
  createdAt: string;
}
interface Bindings {
  MY_CONTAINER: DurableObjectNamespace<MyContainer>;
  PNCAM_ADMIN_PASSWORD: string;
  CF_ACCOUNT_ID?: string;
  CF_API_TOKEN?: string;
  PNCAM_CONTAINER_VCPU?: string;
  PNCAM_CONTAINER_MEMORY_MIB?: string;
  PNCAM_CONTAINER_DISK_MB?: string;
  PNCAM_SERVER_MAX_CONNECTIONS?: string;
  PNCAM_SERVER_MAX_TLS_HANDSHAKES?: string;
  PNCAM_SERVER_MAX_CONNECTIONS_PER_IP?: string;
  PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS?: string;
  ASSETS: Fetcher;
}
interface LiveSession {
  client: WebSocket;
  upstream: WebSocket;
  id: string;
  uuid: string;
  connectedAt: string;
  clientIp: string;
  fingerprint?: string;
}
interface StoredLiveSession {
  id: string;
  uuid: string;
  connectedAt: string;
  clientIp: string;
  fingerprint: string | null;
}
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
function bytesUuid(value: Uint8Array): string {
  const h = Array.from(value, (b) => b.toString(16).padStart(2, "0")).join("");
  return h.slice(0, 8) + "-" + h.slice(8, 12) + "-" + h.slice(12, 16) + "-" + h.slice(16, 20) + "-" + h.slice(20);
}
interface RegisteredDevice {
  fingerprint: string; model: string; os: string; client: string;
  firstSeen: string; lastSeen: string; lastIp: string;
}
interface DeviceBan { fingerprint: string; reason: string; bannedAt: string; }
function safeHeader(request: Request, names: string[], max = 120): string {
  for (const name of names) {
    const value = request.headers.get(name)?.trim();
    if (value) return value.replace(/[\r\n\0]/g, "").slice(0, max);
  }
  return "";
}
async function deviceFingerprint(request: Request): Promise<string> {
  const raw = safeHeader(request, ["X-HWID", "X-Device-Fingerprint", "X-Device-ID"], 256);
  if (!raw || raw.length < 8) return "";
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(raw));
  return Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, "0")).join("");
}
function json(data: unknown, status = 200): Response {
  return Response.json(data, { status, headers: { "Cache-Control": "no-store" } });
}

interface CloudflareWorkerDomain {
  hostname: string;
  service: string;
  enabled: boolean;
}
async function fetchWorkerCustomDomains(env: Bindings): Promise<string[]> {
  if (!env.CF_ACCOUNT_ID || !env.CF_API_TOKEN) {
    throw new Error("Cloudflare domain discovery is not configured. Set CF_ACCOUNT_ID and CF_API_TOKEN secrets.");
  }
  const domains: string[] = [];
  for (let page = 1; page <= 50; page++) {
    const endpoint = new URL(`https://api.cloudflare.com/client/v4/accounts/${encodeURIComponent(env.CF_ACCOUNT_ID)}/workers/domains`);
    endpoint.searchParams.set("service", "white-violet-2541");
    endpoint.searchParams.set("enabled", "true");
    endpoint.searchParams.set("per_page", "100");
    endpoint.searchParams.set("page", String(page));
    const response = await fetch(endpoint, {
      headers: { Authorization: `Bearer ${env.CF_API_TOKEN}`, Accept: "application/json" },
    });
    const payload = await response.json().catch(() => null) as {
      success?: boolean;
      errors?: Array<{ code?: number; message?: string }>;
      result?: CloudflareWorkerDomain[];
      result_info?: { total_pages?: number };
    } | null;
    if (!response.ok) {
      const details = payload?.errors?.map((item) =>
        item.code ? `${item.code}: ${item.message ?? "Unknown API error"}` : item.message ?? "Unknown API error"
      ).filter(Boolean).join("; ");
      throw new Error(`Cloudflare domain lookup failed (HTTP ${response.status})${details ? `: ${details}` : ""}`);
    }
    if (!payload || !payload.success || !Array.isArray(payload.result)) {
      throw new Error(payload?.errors?.[0]?.message || "Cloudflare domain lookup failed");
    }
    for (const domain of payload.result) {
      if (domain.enabled && domain.service === "white-violet-2541" && typeof domain.hostname === "string") {
        domains.push(domain.hostname.toLowerCase());
      }
    }
    if (page >= (payload.result_info?.total_pages ?? 1)) break;
  }
  return Array.from(new Set(domains)).sort();
}

function containerResourceNumber(
  name: string,
  value: string | undefined,
  fallback: number,
  minimum: number,
  maximum: number,
  integerOnly = false,
): number {
  if (value === undefined || value.trim() === "") return fallback;
  const parsed = Number(value);
  if (
    !Number.isFinite(parsed) ||
    parsed < minimum ||
    parsed > maximum ||
    (integerOnly && !Number.isInteger(parsed))
  ) {
    throw new Error(
      `${name} must be ${integerOnly ? "an integer" : "a number"} between ${minimum} and ${maximum}`,
    );
  }
  return parsed;
}

function containerInstanceFromEnv(env: Bindings): {
  vcpu: number;
  memoryMib: number;
  diskMb: number;
} {
  return {
    vcpu: containerResourceNumber("PNCAM_CONTAINER_VCPU", env.PNCAM_CONTAINER_VCPU, 1, 0.0625, 4),
    memoryMib: containerResourceNumber("PNCAM_CONTAINER_MEMORY_MIB", env.PNCAM_CONTAINER_MEMORY_MIB, 1000, 256, 12288, true),
    diskMb: containerResourceNumber("PNCAM_CONTAINER_DISK_MB", env.PNCAM_CONTAINER_DISK_MB, 4000, 2000, 20000, true),
  };
}

function serverSettingsFromEnv(env: Bindings) {
  return {
    maxConnections: containerResourceNumber("PNCAM_SERVER_MAX_CONNECTIONS", env.PNCAM_SERVER_MAX_CONNECTIONS, 512, 1, 65535, true),
    maxTlsHandshakes: containerResourceNumber("PNCAM_SERVER_MAX_TLS_HANDSHAKES", env.PNCAM_SERVER_MAX_TLS_HANDSHAKES, 32, 1, 65535, true),
    maxConnectionsPerIp: containerResourceNumber("PNCAM_SERVER_MAX_CONNECTIONS_PER_IP", env.PNCAM_SERVER_MAX_CONNECTIONS_PER_IP, 48, 1, 65535, true),
    shutdownTimeoutSecs: containerResourceNumber("PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS", env.PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS, 25, 1, 3600, true),
  };
}

export class MyContainer extends DurableObject<Bindings> {
  private starting: Promise<void> | undefined;
  private monitoring: Promise<void> | undefined;
  private ready = false;
  private sessions = new Map<string, LiveSession>();
  private sessionsBySocket = new WeakMap<WebSocket, LiveSession>();

  constructor(ctx: DurableObjectState, env: Bindings) {
    super(ctx, env);
    const container = ctx.container;
    if (container?.running) {
      void ctx.blockConcurrencyWhile(() => container.setInactivityTimeout(INACTIVITY_TIMEOUT_MS));
      this.observeExit();
    }
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === "/admin" || url.pathname === "/admin/") {
      return this.env.ASSETS.fetch(new Request(new URL("/admin.html", url.origin)));
    }
    if (url.pathname.startsWith("/api/")) return this.handleAdminApi(request);
    if (url.pathname !== "/ws") return new Response("Not found", { status: 404 });
    if (request.method !== "GET") return new Response("WebSocket connections require GET", { status: 405 });
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") return new Response("Expected a WebSocket upgrade", { status: 426 });
    const enabledUuids = Object.values(await this.getAccounts()).filter((account) => account.enabled).map((account) => account.uuid.toLowerCase()).sort();
    if (enabledUuids.length === 0) return new Response("No enabled VPN accounts", { status: 503 });
    this.starting ??= this.startAndWaitForPort(enabledUuids).finally(() => { this.starting = undefined; });
    await this.starting;
    // Avoid forwarding a newly created account to an engine started with a stale list.
    const desiredFingerprint = await this.containerConfigFingerprint(enabledUuids);
    const activeFingerprint = await this.ctx.storage.get<string>(UUIDS_FINGERPRINT_KEY);
    if (activeFingerprint !== desiredFingerprint) {
      this.starting ??= this.startAndWaitForPort(enabledUuids).finally(() => { this.starting = undefined; });
      await this.starting;
    }
    const target = new URL(request.url);
    target.protocol = "http:";
    target.host = "container";
    const forwarded = new Request(target, request);
    forwarded.headers.delete("host");
    const upstreamResponse = await this.ctx.container!.getTcpPort(VLESS_PORT).fetch(forwarded);
    const upstream = upstreamResponse.webSocket;
    if (!upstream || upstreamResponse.status !== 101) return upstreamResponse;

    const pair = new WebSocketPair();
    const client = pair[0];
    const server = pair[1];
    server.accept();
    upstream.accept();
    let pending = new Uint8Array(0);
    let authenticated = false;
    let authenticating = false;
    let closed = false;
    const sendUpstream = (data: ArrayBuffer | string) => {
      if (!closed && upstream.readyState === WebSocket.OPEN) upstream.send(data);
    };
    const closeBoth = (code = 1000, reason = "session closed") => {
      if (closed) return;
      closed = true;
      try { server.close(code, reason); } catch {}
      try { upstream.close(code, reason); } catch {}
    };
    const onClientMessage = async (event: MessageEvent) => {
      if (closed) return;
      if (authenticated) {
        sendUpstream(event.data);
        return;
      }
      if (typeof event.data === "string") { closeBoth(1008, "binary VLESS data required"); return; }
      const chunk = new Uint8Array(event.data as ArrayBuffer);
      const combined = new Uint8Array(pending.length + chunk.length);
      combined.set(pending);
      combined.set(chunk, pending.length);
      pending = combined;
      if (pending.length < 17 || authenticating) return;
      if (pending[0] !== 0) { closeBoth(1008, "invalid VLESS request"); return; }
      authenticating = true;
      const uuid = bytesUuid(pending.slice(1, 17));
      const fingerprint = await deviceFingerprint(request);
      const metadata = {
        model: safeHeader(request, ["X-Device-Model", "X-Device-Name"], 80) || "Unknown device",
        os: safeHeader(request, ["X-Device-OS", "X-OS"], 80) || "Unknown OS",
        client: [safeHeader(request, ["X-Client-Name"], 60), safeHeader(request, ["X-Client-Version"], 40)].filter(Boolean).join("/") || safeHeader(request, ["User-Agent"], 120) || "Unknown client",
      };
      const admitted = await this.ctx.blockConcurrencyWhile(async () => {
        const accounts = await this.getAccounts();
        const account = accounts[uuid];
        if (!account || !account.enabled) return false;
        const activeCount = Array.from(this.sessions.values()).filter(session => session.uuid === uuid).length;
        if (activeCount >= account.deviceLimit) return false;
        if (fingerprint) {
          const bans = await this.getDeviceBans(uuid);
          if (bans[fingerprint]) return false;
          const devices = await this.getDevices(uuid);
          if (!devices[fingerprint] && account.hwidLimit > 0 && Object.keys(devices).length >= account.hwidLimit) return false;
          const now = new Date().toISOString();
          const previous = devices[fingerprint];
          devices[fingerprint] = {
            fingerprint, model: metadata.model, os: metadata.os, client: metadata.client,
            firstSeen: previous?.firstSeen ?? now, lastSeen: now,
            lastIp: request.headers.get("CF-Connecting-IP") ?? "",
          };
          await this.ctx.storage.put(DEVICES_KEY_PREFIX + uuid, devices);
          account.peakDevices = Math.max(account.peakDevices ?? 0, Object.keys(devices).length);
          accounts[uuid] = account;
          await this.saveAccounts(accounts);
        }
        const session: LiveSession = { client: server, upstream, id: crypto.randomUUID(), uuid,
          connectedAt: new Date().toISOString(), clientIp: request.headers.get("CF-Connecting-IP") ?? "", ...(fingerprint ? { fingerprint } : {}) };
        // Persist admission before exposing the session as online. Durable Object SQLite storage
        // makes the API/dashboard read the same committed session record.
        await this.ctx.storage.put(ACTIVE_SESSIONS_PREFIX + session.id, {
          id: session.id, uuid: session.uuid, connectedAt: session.connectedAt,
          clientIp: session.clientIp, fingerprint: session.fingerprint ?? null,
        } satisfies StoredLiveSession);
        // A peer can close while the SQLite write is pending. Do not publish a ghost session.
        if (closed || server.readyState !== WebSocket.OPEN || upstream.readyState !== WebSocket.OPEN) {
          await this.ctx.storage.delete(ACTIVE_SESSIONS_PREFIX + session.id);
          return false;
        }
        this.sessions.set(session.id, session);
        this.sessionsBySocket.set(server, session);
        this.sessionsBySocket.set(upstream, session);
        return true;
      });
      if (!admitted) {
        closeBoth(1013, "account unauthorized or device limit reached");
        return;
      }
      // The edge enforces account status and simultaneous sessions. The exact
      // original VLESS request (including the client's UUID) is authenticated
      // unchanged by the Rust engine's multi-UUID allow-list.
      authenticated = true;
      sendUpstream(pending.slice().buffer as ArrayBuffer);
      pending = new Uint8Array(0);
    };
    server.addEventListener("message", (event) => {
      void onClientMessage(event).catch((error: unknown) => {
        console.error("VLESS client authentication failed:", error);
        closeBoth(1011, "authentication failed");
      });
    });
    upstream.addEventListener("message", (event) => {
      if (!closed && server.readyState === WebSocket.OPEN) server.send(event.data);
    });
    server.addEventListener("close", () => { void this.removeSession(server); closeBoth(); });
    server.addEventListener("error", () => { void this.removeSession(server); closeBoth(1011, "proxy error"); });
    upstream.addEventListener("close", () => { void this.removeSession(server); closeBoth(); });
    upstream.addEventListener("error", () => { void this.removeSession(server); closeBoth(1011, "upstream error"); });
    return new Response(null, { status: 101, webSocket: client });
  }

  private async removeSession(socket: WebSocket): Promise<void> {
    const session = this.sessionsBySocket.get(socket);
    if (!session || this.sessions.get(session.id) !== session) return;
    this.sessions.delete(session.id);
    // Remove the persisted online record as soon as either side closes.
    await this.ctx.storage.delete(ACTIVE_SESSIONS_PREFIX + session.id);
  }

  private async getAccounts(): Promise<Record<string, Account>> {
    const stored = await this.ctx.storage.get<Record<string, Account & { hwid?: string }>>(ACCOUNTS_KEY);
    const accounts = stored ?? {};
    let migrated = false;
    for (const account of Object.values(accounts)) {
      if (!Number.isInteger(account.deviceLimit) || account.deviceLimit < 1) {
        account.deviceLimit = 1;
        migrated = true;
      }
      if (!Number.isInteger(account.hwidLimit) || account.hwidLimit < 0) {
        account.hwidLimit = 0;
        migrated = true;
      }
      if (!Number.isInteger(account.peakDevices) || account.peakDevices < 0) {
        account.peakDevices = 0;
        migrated = true;
      }
      if ("hwid" in account) {
        delete account.hwid;
        migrated = true;
      }
    }
    if (migrated) await this.ctx.storage.put(ACCOUNTS_KEY, accounts);
    return accounts;
  }
  private async getDevices(uuid: string): Promise<Record<string, RegisteredDevice>> {
    return (await this.ctx.storage.get<Record<string, RegisteredDevice>>(DEVICES_KEY_PREFIX + uuid)) ?? {};
  }
  private async getDeviceBans(uuid: string): Promise<Record<string, DeviceBan>> {
    return (await this.ctx.storage.get<Record<string, DeviceBan>>(DEVICE_BANS_KEY_PREFIX + uuid)) ?? {};
  }
  private async saveAccounts(accounts: Record<string, Account>): Promise<void> {
    await this.ctx.storage.put(ACCOUNTS_KEY, accounts);
  }
  private async handleAdminApi(request: Request): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === "/api/login" && request.method === "POST") {
      if (!this.env.PNCAM_ADMIN_PASSWORD) return json({ error: "PNCAM_ADMIN_PASSWORD secret is not configured" }, 503);
      const body = (await request.json().catch(() => ({}))) as { password?: string };
      if (body.password !== this.env.PNCAM_ADMIN_PASSWORD) return json({ error: "Invalid password" }, 401);
      const token = Array.from(crypto.getRandomValues(new Uint8Array(32)), (b) => b.toString(16).padStart(2, "0")).join("");
      const expiresAt = Date.now() + 8 * 60 * 60 * 1000;
      await this.ctx.storage.put(`${ADMIN_TOKEN_PREFIX}${token}`, expiresAt);
      return json({ token, expiresIn: 28800 });
    }
    const token = request.headers.get("Authorization")?.replace(/^Bearer\s+/i, "") ?? "";
    const expiry = token
      ? await this.ctx.storage.get<number>(`${ADMIN_TOKEN_PREFIX}${token}`)
      : undefined;
    if (!token || typeof expiry !== "number" || expiry <= Date.now()) {
      if (token && typeof expiry === "number") {
        await this.ctx.storage.delete(`${ADMIN_TOKEN_PREFIX}${token}`);
      }
      return json({ error: "Unauthorized" }, 401);
    }
    if (url.pathname === "/api/domains" && request.method === "GET") {
      try {
        const domains = await fetchWorkerCustomDomains(this.env);
        return json({ domains });
      } catch (error) {
        return json({ error: error instanceof Error ? error.message : "Unable to load Cloudflare custom domains" }, 503);
      }
    }
    if (url.pathname === "/api/settings" && request.method === "GET") {
      const settings = await this.ctx.storage.get<{ sniHost?: string; vpnHost?: string }>(VPN_SETTINGS_KEY);
      return json({ addressHost: "104.18.36.89", sniHost: settings?.sniHost ?? settings?.vpnHost ?? "" });
    }
    if (url.pathname === "/api/settings" && request.method === "PATCH") {
      const body = await request.json().catch(() => ({})) as { sniHost?: string };
      const sniHost = typeof body.sniHost === "string" ? body.sniHost.trim().toLowerCase() : "";
      let domains: string[];
      try {
        domains = await fetchWorkerCustomDomains(this.env);
      } catch (error) {
        return json({ error: error instanceof Error ? error.message : "Unable to verify custom domain" }, 503);
      }
      if (!domains.includes(sniHost)) {
        return json({ error: "Select an enabled custom domain configured for this Worker" }, 400);
      }
      await this.ctx.storage.put(VPN_SETTINGS_KEY, { sniHost });
      return json({ ok: true, addressHost: "104.18.36.89", sniHost });
    }
    if (url.pathname === "/api/accounts" && request.method === "GET") {
      const accounts = await this.getAccounts();
      const storedSessions = await this.ctx.storage.list<StoredLiveSession>({ prefix: ACTIVE_SESSIONS_PREFIX });
      const online = Array.from(storedSessions.values()).sort((a, b) => a.connectedAt.localeCompare(b.connectedAt));
      return json({ accounts: Object.values(accounts), online });
    }
    if (url.pathname === "/api/devices" && request.method === "GET") {
      const uuid = url.searchParams.get("uuid")?.toLowerCase() ?? "";
      if (!UUID_RE.test(uuid)) return json({ error: "Invalid UUID" }, 400);
      const accounts = await this.getAccounts();
      if (!accounts[uuid]) return json({ error: "Account not found" }, 404);
      const [devices, bans] = await Promise.all([this.getDevices(uuid), this.getDeviceBans(uuid)]);
      const onlineFingerprints = new Set(Array.from(this.sessions.values()).filter(session => session.uuid === uuid && session.fingerprint).map(session => session.fingerprint));
      return json({ devices: Object.values(devices).map(device => ({ ...device, online: onlineFingerprints.has(device.fingerprint) })), bans: Object.values(bans), peakDevices: accounts[uuid].peakDevices ?? 0, hwidLimit: accounts[uuid].hwidLimit ?? 0 });
    }
    if (url.pathname === "/api/devices/ban" && request.method === "POST") {
      const body = await request.json().catch(() => ({})) as { uuid?: string; fingerprint?: string; reason?: string };
      const uuid = typeof body.uuid === "string" ? body.uuid.toLowerCase() : "";
      const fingerprint = typeof body.fingerprint === "string" ? body.fingerprint.toLowerCase() : "";
      if (!UUID_RE.test(uuid) || !/^[a-f0-9]{64}$/.test(fingerprint)) return json({ error: "Invalid UUID or device fingerprint" }, 400);
      const accounts = await this.getAccounts();
      if (!accounts[uuid]) return json({ error: "Account not found" }, 404);
      const bans = await this.getDeviceBans(uuid);
      bans[fingerprint] = { fingerprint, reason: typeof body.reason === "string" ? body.reason.slice(0, 160) : "Blocked by administrator", bannedAt: new Date().toISOString() };
      await this.ctx.storage.put(DEVICE_BANS_KEY_PREFIX + uuid, bans);
      for (const session of this.sessions.values()) if (session.uuid === uuid && session.fingerprint === fingerprint) {
        this.sessions.delete(session.id);
        try { session.client.close(4003, "device banned"); } catch {}
        try { session.upstream.close(4003, "device banned"); } catch {}
      }
      return json({ ok: true, ban: bans[fingerprint] });
    }
    if (url.pathname === "/api/devices/unban" && request.method === "POST") {
      const body = await request.json().catch(() => ({})) as { uuid?: string; fingerprint?: string };
      const uuid = typeof body.uuid === "string" ? body.uuid.toLowerCase() : "";
      const fingerprint = typeof body.fingerprint === "string" ? body.fingerprint.toLowerCase() : "";
      if (!UUID_RE.test(uuid) || !/^[a-f0-9]{64}$/.test(fingerprint)) return json({ error: "Invalid UUID or device fingerprint" }, 400);
      const accounts = await this.getAccounts();
      if (!accounts[uuid]) return json({ error: "Account not found" }, 404);
      const bans = await this.getDeviceBans(uuid);
      delete bans[fingerprint];
      await this.ctx.storage.put(DEVICE_BANS_KEY_PREFIX + uuid, bans);
      return json({ ok: true });
    }
    if (url.pathname === "/api/devices" && request.method === "DELETE") {
      const uuid = url.searchParams.get("uuid")?.toLowerCase() ?? "";
      if (!UUID_RE.test(uuid)) return json({ error: "Invalid UUID" }, 400);
      const accounts = await this.getAccounts();
      if (!accounts[uuid]) return json({ error: "Account not found" }, 404);
      await this.ctx.storage.put(DEVICES_KEY_PREFIX + uuid, {});
      return json({ ok: true, bansPreserved: true });
    }
    if (url.pathname === "/api/disconnect" && request.method === "POST") {
      const body = (await request.json().catch(() => ({}))) as { uuid?: string };
      if (typeof body.uuid !== "string" || !UUID_RE.test(body.uuid)) return json({ error: "Invalid UUID" }, 400);
      this.disconnect(body.uuid.toLowerCase());
      return json({ ok: true });
    }
    if (url.pathname === "/api/accounts" && request.method === "POST") {
      const body = (await request.json().catch(() => ({}))) as { uuid?: string; name?: string; deviceLimit?: number; hwidLimit?: number };
      const requestedUuid = typeof body.uuid === "string" ? body.uuid.trim().toLowerCase() : "";
      const uuid = requestedUuid || crypto.randomUUID().toLowerCase();
      const deviceLimit = body.deviceLimit ?? 1;
      const hwidLimit = body.hwidLimit ?? 0;
      if (!UUID_RE.test(uuid) || !Number.isInteger(deviceLimit) || deviceLimit < 1 || deviceLimit > 100 || !Number.isInteger(hwidLimit) || hwidLimit < 0 || hwidLimit > 1000) {
        return json({ error: "Provide a valid UUID, simultaneous limit 1–100, and HWID limit 0–1000 (0 = unlimited)" }, 400);
      }
      const accounts = await this.getAccounts();
      if (accounts[uuid]) return json({ error: "UUID already exists" }, 409);
      const name = typeof body.name === "string" ? body.name.trim().slice(0, 64) : "";
      accounts[uuid] = { uuid, deviceLimit, hwidLimit, peakDevices: 0, name: name || "VPN user", enabled: true, createdAt: new Date().toISOString() };
      await this.saveAccounts(accounts);
      return json({ account: accounts[uuid] }, 201);
    }
    const match = url.pathname.match(/^\/api\/accounts\/([0-9a-f-]+)$/i);
    if (match) {
      const uuid = match[1].toLowerCase();
      const accounts = await this.getAccounts();
      const account = accounts[uuid];
      if (!account) return json({ error: "Account not found" }, 404);
      if (request.method === "PATCH") {
        const body = (await request.json().catch(() => ({}))) as { deviceLimit?: number; hwidLimit?: number; name?: string; enabled?: boolean };
        if (body.deviceLimit !== undefined) {
          if (!Number.isInteger(body.deviceLimit) || body.deviceLimit < 1 || body.deviceLimit > 100) {
            return json({ error: "Device limit must be an integer from 1 to 100" }, 400);
          }
          account.deviceLimit = body.deviceLimit;
        }
        if (body.hwidLimit !== undefined) {
          if (!Number.isInteger(body.hwidLimit) || body.hwidLimit < 0 || body.hwidLimit > 1000) return json({ error: "HWID limit must be an integer from 0 to 1000 (0 = unlimited)" }, 400);
          account.hwidLimit = body.hwidLimit;
        }
        if (body.name !== undefined) {
          if (typeof body.name !== "string") return json({ error: "Invalid account name" }, 400);
          account.name = body.name.trim().slice(0, 64);
        }
        if (body.enabled !== undefined) {
          if (typeof body.enabled !== "boolean") return json({ error: "enabled must be boolean" }, 400);
          account.enabled = body.enabled;
        }
        accounts[uuid] = account;
        await this.saveAccounts(accounts);
        if (!account.enabled) this.disconnect(uuid);
        return json({ account });
      }
      if (request.method === "DELETE") {
        delete accounts[uuid];
        await this.saveAccounts(accounts);
        this.disconnect(uuid);
        return json({ ok: true });
      }
    }
    if (url.pathname === "/api/logout" && request.method === "POST") {
      await this.ctx.storage.delete(`${ADMIN_TOKEN_PREFIX}${token}`);
      return json({ ok: true });
    }
    return json({ error: "Not found" }, 404);
  }

  private disconnectAll(reason: string): void {
    for (const session of this.sessions.values()) {
      this.sessions.delete(session.id);
      try { session.client.close(1012, reason); } catch {}
      try { session.upstream.close(1012, reason); } catch {}
    }
  }

  private disconnect(uuid: string): void {
    for (const session of this.sessions.values()) {
      if (session.uuid !== uuid) continue;
      this.sessions.delete(session.id);
      try { session.client.close(4002, "disconnected by administrator"); } catch {}
      try { session.upstream.close(4002, "disconnected by administrator"); } catch {}
    }
  }

  private async containerConfigFingerprint(enabledUuids: string[]): Promise<string> {
    const config = { enabledUuids, instance: containerInstanceFromEnv(this.env), server: serverSettingsFromEnv(this.env) };
    const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(JSON.stringify(config)));
    return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
  }
  private async startAndWaitForPort(enabledUuids: string[]): Promise<void> {
    const container = this.ctx.container!;
    const fingerprint = await this.containerConfigFingerprint(enabledUuids);
    const previousFingerprint = await this.ctx.storage.get<string>(UUIDS_FINGERPRINT_KEY);
    if (container.running && previousFingerprint !== fingerprint) {
      this.disconnectAll("account UUID list changed");
      await container.destroy("VLESS account UUID list changed");
      if (this.monitoring) await this.monitoring.catch(() => undefined);
      this.ready = false;
    }
    if (!container.running) {
      container.start({
        image: container.images.base,
        instance: containerInstanceFromEnv(this.env),
        enableInternet: true,
        env: {
          VLESS_UUIDS: enabledUuids.join(","),
          PNCAM_SERVER_MAX_CONNECTIONS: String(serverSettingsFromEnv(this.env).maxConnections),
          PNCAM_SERVER_MAX_TLS_HANDSHAKES: String(serverSettingsFromEnv(this.env).maxTlsHandshakes),
          PNCAM_SERVER_MAX_CONNECTIONS_PER_IP: String(serverSettingsFromEnv(this.env).maxConnectionsPerIp),
          PNCAM_SERVER_SHUTDOWN_TIMEOUT_SECS: String(serverSettingsFromEnv(this.env).shutdownTimeoutSecs),
        },
      });
      await this.ctx.storage.put(UUIDS_FINGERPRINT_KEY, fingerprint);
      await container.setInactivityTimeout(INACTIVITY_TIMEOUT_MS);
    }
    this.observeExit();
    if (this.ready && container.running) return;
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
      if (attempt + 1 < READINESS_ATTEMPTS) await this.waitForReadinessRetry();
    }
    console.error("Rust VLESS readiness failed", lastError);
    throw new Error("Rust VLESS listener did not become ready on port 8080", { cause: lastError });
  }
  private async waitForReadinessRetry(): Promise<void> {
    await scheduler.wait(READINESS_INTERVAL_MS);
  }
  private observeExit(): void {
    if (this.monitoring) return;
    this.monitoring = this.ctx.container!.monitor().then(() => {
      this.ready = false;
      console.log("Rust VLESS container exited successfully");
    }).catch((error: unknown) => {
      this.ready = false;
      console.error("Rust VLESS container failed:", error);
    }).finally(() => { this.monitoring = undefined; });
    this.ctx.waitUntil(this.monitoring);
  }
}

const app = new Hono<{ Bindings: Bindings }>();
app.get("/", (c) => c.text("PN-CAM VLESS over WebSocket is running.\nWebSocket endpoint: /ws\nDashboard: /admin\nEngine: Trojan-RS (Rust)\nNetwork: TCP and UDP"));
app.get("/health", (c) => c.json({ status: "ok", component: "worker", service: "pn-cam-vless-ws" }));
app.get("/admin", (c) => c.env.MY_CONTAINER.getByName("vless-ws-apac-se", { locationHint: "apac-se" }).fetch(c.req.raw));
app.get("/admin/", (c) => c.env.MY_CONTAINER.getByName("vless-ws-apac-se", { locationHint: "apac-se" }).fetch(c.req.raw));
app.all("/api/*", (c) => c.env.MY_CONTAINER.getByName("vless-ws-apac-se", { locationHint: "apac-se" }).fetch(c.req.raw));
app.get("/ws", (c) => {
  if (c.req.header("Upgrade")?.toLowerCase() !== "websocket") return c.text("Expected Upgrade: websocket", 426);
  return c.env.MY_CONTAINER.getByName("vless-ws-apac-se", { locationHint: "apac-se" }).fetch(c.req.raw);
});
app.notFound((c) => c.text("Not found. Use /ws or /admin.", 404));
app.onError((error, c) => {
  console.error("PN-CAM request failed:", error);
  return c.text("PN-CAM service unavailable. Check Worker and Rust container logs.", 502);
});
export default app;
