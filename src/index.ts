import { internal, type State } from "./authority";
import { DurableObject } from "cloudflare:workers";
import { Hono } from "hono";

const VLESS_PORT = 8080;
const INACTIVITY_TIMEOUT_MS = 15 * 60 * 1000;
const READINESS_ATTEMPTS = 60;
const READINESS_INTERVAL_MS = 200;
const UUIDS_FINGERPRINT_KEY = "vless-uuids-fingerprint";
const ACCOUNTS_KEY = "pncam-accounts";
const VPN_SETTINGS_KEY = "pncam-vpn-settings";
const ADMIN_TOKEN_PREFIX = "pncam-admin-token:";
const ACTIVE_SESSIONS_PREFIX = "pncam-active-session:";

interface Account {
  uuid: string;
  deviceLimit: number;
  name: string;
  enabled: boolean;
  createdAt: string;
  validityDays?: number;
  firstUsedAt?: string | null;
  expiresAt?: string | null;
  bandwidthLimitBytes?: number;
  usedBytes?: number;
  clientIpLimit?: number;
  clientIps?: string[];
}
interface Bindings {
  PROVISION_TOKEN?: string;
  ADMISSION_SECRET?: string;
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
  usedBytesAtStart: number;
  bandwidthLimitBytes: number;
  expiresAt: string | null;
}
interface StoredLiveSession {
  id: string;
  uuid: string;
  connectedAt: string;
  clientIp: string;
}
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export function isClientIpAllowed(account: Pick<Account, "clientIpLimit" | "clientIps">, clientIp: string): boolean {
  const limit = account.clientIpLimit ?? 0;
  if (limit <= 0) return true;
  if (!clientIp) return false;
  const registered = Array.isArray(account.clientIps) ? account.clientIps : [];
  return registered.includes(clientIp) || registered.length < limit;
}
function bytesUuid(value: Uint8Array): string {
  const h = Array.from(value, (b) => b.toString(16).padStart(2, "0")).join("");
  return h.slice(0, 8) + "-" + h.slice(8, 12) + "-" + h.slice(12, 16) + "-" + h.slice(16, 20) + "-" + h.slice(20);
}
function json(data: unknown, status = 200): Response {
  return Response.json(data, { status, headers: { "Cache-Control": "no-store" } });
}
function websocketDataBytes(data: unknown): number {
  if (typeof data === "string") return new TextEncoder().encode(data).byteLength;
  if (data instanceof ArrayBuffer) return data.byteLength;
  if (ArrayBuffer.isView(data)) return data.byteLength;
  return 0;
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
  private pendingTrafficByUuid = new Map<string, number>();
  private trafficFlushes = new Map<string, Promise<boolean>>();
  // Durable Objects are single-writer instances; cache persisted account data locally
  // and refresh it after every write to avoid a storage read on each VPN handshake.
  private accountsCache: Record<string, Account> | undefined;
  private accountsLoading: Promise<Record<string, Account>> | undefined;
  private adminTokens = new Map<string, number>();
  private customDomainsCache: { domains: string[]; expiresAt: number } | undefined;
  private customDomainsLoading: Promise<string[]> | undefined;

  constructor(ctx: DurableObjectState, env: Bindings) {
    super(ctx, env);
    const container = ctx.container;
    if (container?.running) {
      void ctx.blockConcurrencyWhile(() => container.setInactivityTimeout(INACTIVITY_TIMEOUT_MS));
      this.observeExit();
    }
  }

  /**
   * Called by the five-minute Cron Trigger through the same named Durable Object
   * used by /ws. This starts the Rust listener only when at least one account is
   * enabled and waits for the TCP listener before reporting the instance warm.
   */
  async warm(): Promise<void> {
    const enabledUuids = Object.values(await this.getAccounts())
      .filter((account) => account.enabled)
      .map((account) => account.uuid.toLowerCase())
      .sort();
    if (enabledUuids.length === 0) {
      console.log("Skipping scheduled Container warm-up: no enabled VPN accounts");
      return;
    }
    this.starting ??= this.startAndWaitForPort(enabledUuids).finally(() => { this.starting = undefined; });
    await this.starting;
    // Refresh the existing 15-minute idle window without changing its duration.
    await this.ctx.container!.setInactivityTimeout(INACTIVITY_TIMEOUT_MS);
    console.log("Scheduled Rust VLESS Container warm-up completed");
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname.startsWith("/internal/v1/")) return internal(request, this.env, this.ctx, () => this.getAccounts());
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
    let admittedSession: LiveSession | undefined;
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
        const session = this.sessionsBySocket.get(server);
        if (!session || !this.trackTraffic(session, event.data)) {
          closeBoth(1008, "account expired or bandwidth limit reached");
          return;
        }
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
      const admitted = await this.ctx.blockConcurrencyWhile(async () => {
        const accounts = await this.getAccounts();
        const account = accounts[uuid];
        if (!account || !account.enabled) return false;
        const now = new Date();
        if (account.expiresAt && Date.parse(account.expiresAt) <= now.getTime()) return false;
        const clientIp = (request.headers.get("X-PNCAM-Client-IP") ?? request.headers.get("CF-Connecting-IP") ?? "").trim();
        const clientIpLimit = account.clientIpLimit ?? 0;
        const clientIps = Array.isArray(account.clientIps) ? account.clientIps : [];
        const isRegisteredIp = clientIps.includes(clientIp);
        if (!isClientIpAllowed(account, clientIp)) return false;
        const usedBytes = account.usedBytes ?? 0;
        const pendingBytes = this.pendingTrafficByUuid.get(uuid) ?? 0;
        const bandwidthLimitBytes = account.bandwidthLimitBytes ?? 0;
        if (bandwidthLimitBytes > 0 && usedBytes + pendingBytes >= bandwidthLimitBytes) return false;
        const activeCount = Array.from(this.sessions.values()).filter(session => session.uuid === uuid).length;
        if (activeCount >= account.deviceLimit) return false;
        let accountChanged = false;
        if (clientIpLimit > 0 && !isRegisteredIp) {
          account.clientIps = [...clientIps, clientIp];
          accountChanged = true;
        }
        if (!account.firstUsedAt) {
          account.firstUsedAt = now.toISOString();
          account.expiresAt = (account.validityDays ?? 0) > 0
            ? new Date(now.getTime() + (account.validityDays ?? 0) * 86400000).toISOString()
            : null;
          accountChanged = true;
        }
        if (accountChanged) await this.saveAccounts(accounts);
        const session: LiveSession = { client: server, upstream, id: crypto.randomUUID(), uuid,
          connectedAt: now.toISOString(), clientIp,
          usedBytesAtStart: usedBytes, bandwidthLimitBytes, expiresAt: account.expiresAt ?? null };
        // Persist admission before exposing the session as online. Durable Object SQLite storage
        // makes the API/dashboard read the same committed session record.
        await this.ctx.storage.put(ACTIVE_SESSIONS_PREFIX + session.id, {
          id: session.id, uuid: session.uuid, connectedAt: session.connectedAt,
          clientIp: session.clientIp,
        } satisfies StoredLiveSession);
        // A peer can close while the SQLite write is pending. Do not publish a ghost session.
        if (closed || server.readyState !== WebSocket.OPEN || upstream.readyState !== WebSocket.OPEN) {
          await this.ctx.storage.delete(ACTIVE_SESSIONS_PREFIX + session.id);
          return false;
        }
        this.sessions.set(session.id, session);
        this.sessionsBySocket.set(server, session);
        this.sessionsBySocket.set(upstream, session);
        admittedSession = session;
        return true;
      });
      if (!admitted) {
        closeBoth(1013, "account busy; retry connection shortly");
        return;
      }
      // The edge enforces account status and simultaneous sessions. The exact
      // original VLESS request (including the client's UUID) is authenticated
      // unchanged by the Rust engine's multi-UUID allow-list.
      authenticated = true;
      if (!admittedSession || !this.trackTraffic(admittedSession, pending.byteLength)) {
        closeBoth(1008, "account expired or bandwidth limit reached");
        return;
      }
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
      if (closed || server.readyState !== WebSocket.OPEN) return;
      const session = this.sessionsBySocket.get(server);
      if (!session || !this.trackTraffic(session, event.data)) {
        closeBoth(1008, "account expired or bandwidth limit reached");
        return;
      }
      server.send(event.data);
    });
    server.addEventListener("close", () => { void this.removeSession(server); closeBoth(); });
    server.addEventListener("error", () => { void this.removeSession(server); closeBoth(1011, "proxy error"); });
    upstream.addEventListener("close", () => { void this.removeSession(server); closeBoth(); });
    upstream.addEventListener("error", () => { void this.removeSession(server); closeBoth(1011, "upstream error"); });
    return new Response(null, { status: 101, webSocket: client });
  }

  private async removeSession(socket: WebSocket): Promise<void> {
    const session = this.sessionsBySocket.get(socket);
    if (!session) return;
    if (this.sessions.get(session.id) === session) this.sessions.delete(session.id);
    this.sessionsBySocket.delete(session.client);
    this.sessionsBySocket.delete(session.upstream);
    // Release the IP slot immediately after its last active connection closes.
    // Serialize with admission to prevent a reconnect racing slot cleanup.
    await this.ctx.blockConcurrencyWhile(async () => {
      await this.ctx.storage.delete(ACTIVE_SESSIONS_PREFIX + session.id);
      const anotherSessionFromIp = Array.from(this.sessions.values()).some(
        (active) => active.uuid === session.uuid && active.clientIp === session.clientIp,
      );
      if (!anotherSessionFromIp && session.clientIp) {
        const accounts = await this.getAccounts();
        const account = accounts[session.uuid];
        if (account && Array.isArray(account.clientIps) && account.clientIps.includes(session.clientIp)) {
          account.clientIps = account.clientIps.filter((ip) => ip !== session.clientIp);
          await this.saveAccounts(accounts);
        }
      }
    });
    await this.flushTraffic(session.uuid, true);
  }

  private trackTraffic(session: LiveSession, data: unknown): boolean {
    if (session.expiresAt && Date.parse(session.expiresAt) <= Date.now()) {
      this.disconnect(session.uuid);
      void this.flushTraffic(session.uuid);
      return false;
    }
    const bytes = websocketDataBytes(data);
    if (bytes <= 0) return true;
    const pending = (this.pendingTrafficByUuid.get(session.uuid) ?? 0) + bytes;
    this.pendingTrafficByUuid.set(session.uuid, pending);
    const total = session.usedBytesAtStart + pending;
    if (session.bandwidthLimitBytes > 0 && total >= session.bandwidthLimitBytes) {
      this.disconnect(session.uuid);
      void this.flushTraffic(session.uuid);
      return false;
    }
    if (pending >= 256 * 1024) void this.flushTraffic(session.uuid);
    return true;
  }

  private async flushTraffic(uuid: string, force = false): Promise<void> {
    const activeFlush = this.trafficFlushes.get(uuid);
    if (activeFlush) {
      const succeeded = await activeFlush;
      const remaining = this.pendingTrafficByUuid.get(uuid) ?? 0;
      if (succeeded && (remaining >= 256 * 1024 || (force && remaining > 0))) return this.flushTraffic(uuid, force);
      return;
    }
    const bytes = this.pendingTrafficByUuid.get(uuid) ?? 0;
    if (bytes <= 0) return;
    const flush = this.ctx.blockConcurrencyWhile(async () => {
      const accounts = await this.getAccounts();
      const account = accounts[uuid];
      if (!account) {
        this.pendingTrafficByUuid.set(uuid, 0);
        return;
      }
      account.usedBytes = (account.usedBytes ?? 0) + bytes;
      await this.saveAccounts(accounts);
      this.pendingTrafficByUuid.set(uuid, Math.max(0, (this.pendingTrafficByUuid.get(uuid) ?? 0) - bytes));
      for (const session of this.sessions.values()) {
        if (session.uuid === uuid) session.usedBytesAtStart = account.usedBytes;
      }
    }).then(() => true).catch((error: unknown) => {
      console.error("Unable to persist VPN bandwidth usage:", error);
      return false;
    }).finally(() => {
      this.trafficFlushes.delete(uuid);
    });
    this.trafficFlushes.set(uuid, flush);
    const succeeded = await flush;
    const remaining = this.pendingTrafficByUuid.get(uuid) ?? 0;
    if (succeeded && (remaining >= 256 * 1024 || (force && remaining > 0))) return this.flushTraffic(uuid, force);
  }

  private async getAccounts(): Promise<Record<string, Account>> {
    if (this.accountsCache) return this.accountsCache;
    if (this.accountsLoading) return this.accountsLoading;
    const loading = (async () => {
      const stored = await this.ctx.storage.get<Record<string, Account & { hwidLimit?: number; peakDevices?: number; hwid?: string }>>(ACCOUNTS_KEY);
      const accounts = stored ?? {};
      let migrated = false;
    for (const account of Object.values(accounts)) {
      if (!Number.isSafeInteger(account.deviceLimit) || account.deviceLimit < 1) {
        account.deviceLimit = 1;
        migrated = true;
      }
      if (!Number.isInteger(account.validityDays) || (account.validityDays ?? 0) < 0) {
        account.validityDays = 0;
        migrated = true;
      }
      if (!Number.isSafeInteger(account.bandwidthLimitBytes) || (account.bandwidthLimitBytes ?? 0) < 0) {
        account.bandwidthLimitBytes = 0;
        migrated = true;
      }
      if (!Number.isSafeInteger(account.usedBytes) || (account.usedBytes ?? 0) < 0) {
        account.usedBytes = 0;
        migrated = true;
      }
      if (!Number.isInteger(account.clientIpLimit) || (account.clientIpLimit ?? 0) < 0 || (account.clientIpLimit ?? 0) > 65535) {
        account.clientIpLimit = 0;
        migrated = true;
      }
      if (!Array.isArray(account.clientIps)) { account.clientIps = []; migrated = true; }
      else {
        const normalizedIps = Array.from(new Set(account.clientIps.filter((ip): ip is string => typeof ip === "string" && ip.length > 0)));
        if (normalizedIps.length !== account.clientIps.length) { account.clientIps = normalizedIps; migrated = true; }
      }
      if (account.firstUsedAt === undefined) { account.firstUsedAt = null; migrated = true; }
      if (account.expiresAt === undefined) { account.expiresAt = null; migrated = true; }
      // Remove obsolete device-registry fields while preserving VPN account settings.
      for (const field of ["hwidLimit", "peakDevices", "hwid"] as const) {
        if (field in account) {
          delete (account as Account & Record<string, unknown>)[field];
          migrated = true;
        }
      }
    }
      if (migrated) await this.ctx.storage.put(ACCOUNTS_KEY, accounts);
      this.accountsCache = accounts;
      return accounts;
    })();
    this.accountsLoading = loading;
    try {
      return await loading;
    } finally {
      if (this.accountsLoading === loading) this.accountsLoading = undefined;
    }
  }
  private async saveAccounts(accounts: Record<string, Account>): Promise<void> {
    try {
      await this.ctx.storage.put(ACCOUNTS_KEY, accounts);
      this.accountsCache = accounts;
    } catch (error) {
      // Do not keep uncommitted in-memory mutations after a failed storage write.
      this.accountsCache = undefined;
      throw error;
    }
  }
  private async getWorkerCustomDomains(): Promise<string[]> {
    const now = Date.now();
    if (this.customDomainsCache && this.customDomainsCache.expiresAt > now) {
      return this.customDomainsCache.domains;
    }
    if (this.customDomainsLoading) return this.customDomainsLoading;
    const loading = fetchWorkerCustomDomains(this.env).then((domains) => {
      this.customDomainsCache = { domains, expiresAt: Date.now() + 60_000 };
      return domains;
    });
    this.customDomainsLoading = loading;
    try {
      return await loading;
    } finally {
      if (this.customDomainsLoading === loading) this.customDomainsLoading = undefined;
    }
  }
  private async handleAdminApi(request: Request): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === "/api/login" && request.method === "POST") {
      if (!this.env.PNCAM_ADMIN_PASSWORD) return json({ error: "PNCAM_ADMIN_PASSWORD secret is not configured" }, 503);
      const body = (await request.json().catch(() => ({}))) as { password?: string };
      if (body.password !== this.env.PNCAM_ADMIN_PASSWORD) return json({ error: "Invalid password" }, 401);
      const token = Array.from(crypto.getRandomValues(new Uint8Array(32)), (b) => b.toString(16).padStart(2, "0")).join("");
      const expiresAt = Date.now() + 8 * 60 * 60 * 1000;
      for (const [cachedToken, cachedExpiry] of this.adminTokens) {
        if (cachedExpiry <= Date.now()) this.adminTokens.delete(cachedToken);
      }
      await this.ctx.storage.put(`${ADMIN_TOKEN_PREFIX}${token}`, expiresAt);
      this.adminTokens.set(token, expiresAt);
      return json({ token, expiresIn: 28800 });
    }
    const token = request.headers.get("Authorization")?.replace(/^Bearer\s+/i, "") ?? "";
    let expiry = token ? this.adminTokens.get(token) : undefined;
    if (token && expiry === undefined) {
      expiry = await this.ctx.storage.get<number>(`${ADMIN_TOKEN_PREFIX}${token}`);
      if (typeof expiry === "number" && expiry > Date.now()) this.adminTokens.set(token, expiry);
    }
    if (!token || typeof expiry !== "number" || expiry <= Date.now()) {
      if (token) this.adminTokens.delete(token);
      if (token && typeof expiry === "number") {
        await this.ctx.storage.delete(`${ADMIN_TOKEN_PREFIX}${token}`);
      }
      return json({ error: "Unauthorized" }, 401);
    }
    if (url.pathname === "/api/domains" && request.method === "GET") {
      try {
        const domains = await this.getWorkerCustomDomains();
        return json({ domains });
      } catch (error) {
        return json({ error: error instanceof Error ? error.message : "Unable to load Cloudflare custom domains" }, 503);
      }
    }
    if (url.pathname === "/api/settings" && request.method === "GET") {
      const settings = await this.ctx.storage.get<{ addressHost?: string; sniHost?: string; vpnHost?: string }>(VPN_SETTINGS_KEY);
      return json({ addressHost: settings?.addressHost ?? "104.18.36.89", sniHost: settings?.sniHost ?? settings?.vpnHost ?? "" });
    }
    if (url.pathname === "/api/settings" && request.method === "PATCH") {
      const body = await request.json().catch(() => ({})) as { addressHost?: string; sniHost?: string };
      const addressHost = typeof body.addressHost === "string" ? body.addressHost.trim().toLowerCase() : "";
      const sniHost = typeof body.sniHost === "string" ? body.sniHost.trim().toLowerCase() : "";
      const validAddressHost = /^(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)*[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(addressHost);
      if (!validAddressHost) return json({ error: "Enter a valid VPN address hostname or IPv4 address" }, 400);
      let domains: string[];
      try {
        domains = await this.getWorkerCustomDomains();
      } catch (error) {
        return json({ error: error instanceof Error ? error.message : "Unable to verify custom domain" }, 503);
      }
      if (!domains.includes(sniHost)) {
        return json({ error: "Select an enabled custom domain configured for this Worker" }, 400);
      }
      await this.ctx.storage.put(VPN_SETTINGS_KEY, { addressHost, sniHost });
      return json({ ok: true, addressHost, sniHost });
    }
    if (url.pathname === "/api/accounts" && request.method === "GET") {
      const { accounts, online } = await this.ctx.blockConcurrencyWhile(async () => {
        const accounts = await this.getAccounts();
        const storedSessions = await this.ctx.storage.list<StoredLiveSession>({ prefix: ACTIVE_SESSIONS_PREFIX });
        const online: StoredLiveSession[] = [];
        for (const [key, session] of storedSessions) {
          // A persisted row without a live socket belongs to a closed/restarted session.
          if (this.sessions.has(session.id)) online.push(session);
          else await this.ctx.storage.delete(key);
        }
        online.sort((a, b) => a.connectedAt.localeCompare(b.connectedAt));
        return { accounts, online };
      });
      const managed = await this.ctx.storage.list<State>({prefix:"managed:"});
      const summaries = Array.from(managed.values(), ({policy,used}) => ({
        uuid:policy.uuid, name:"Portal · "+policy.planId, enabled:policy.enabled,
        deviceLimit:policy.deviceLimit, clientIpLimit:policy.clientIpLimit,
        expiresAt:policy.expiresAt, bandwidthLimitBytes:policy.bandwidthLimitBytes,
        usedBytes:used, managed:true
      }));
      return json({ accounts: [...Object.values(accounts), ...summaries], online });
    }
    if (url.pathname === "/api/disconnect" && request.method === "POST") {
      const body = (await request.json().catch(() => ({}))) as { uuid?: string };
      if (typeof body.uuid !== "string" || !UUID_RE.test(body.uuid)) return json({ error: "Invalid UUID" }, 400);
      this.disconnect(body.uuid.toLowerCase());
      return json({ ok: true });
    }
    if (url.pathname === "/api/accounts" && request.method === "POST") {
      const body = (await request.json().catch(() => ({}))) as { uuid?: string; name?: string; deviceLimit?: number; validityDays?: number; bandwidthLimitGb?: number; clientIpLimit?: number };
      const requestedUuid = typeof body.uuid === "string" ? body.uuid.trim().toLowerCase() : "";
      const uuid = requestedUuid || crypto.randomUUID().toLowerCase();
      const deviceLimit = body.deviceLimit ?? 1;
      const validityDays = body.validityDays ?? 0;
      const bandwidthLimitGb = body.bandwidthLimitGb ?? 0;
      const clientIpLimit = body.clientIpLimit ?? 0;
      if (!UUID_RE.test(uuid) || !Number.isSafeInteger(deviceLimit) || deviceLimit < 1) {
        return json({ error: "Provide a valid UUID and a positive whole-number simultaneous connection limit" }, 400);
      }
      if (!Number.isInteger(validityDays) || validityDays < 0 || validityDays > 36500) {
        return json({ error: "Validity days must be between 0 and 36500 (0 = unlimited)" }, 400);
      }
      if (!Number.isFinite(bandwidthLimitGb) || bandwidthLimitGb < 0 || bandwidthLimitGb > 1000000) {
        return json({ error: "Bandwidth limit must be between 0 and 1000000 GB (0 = unlimited)" }, 400);
      }
      if (!Number.isInteger(clientIpLimit) || clientIpLimit < 0 || clientIpLimit > 65535) {
        return json({ error: "Allowed client IP count must be an integer from 0 to 65535 (0 = unlimited)" }, 400);
      }
      const accounts = await this.getAccounts();
      if (await this.ctx.storage.get("managed:"+uuid)) return json({error:"Portal-managed UUID"},409);
      if (accounts[uuid]) return json({ error: "UUID already exists" }, 409);
      const name = typeof body.name === "string" ? body.name.trim().slice(0, 64) : "";
      accounts[uuid] = { uuid, deviceLimit, name: name || "VPN user", enabled: true, createdAt: new Date().toISOString(),
        validityDays, firstUsedAt: null, expiresAt: null, bandwidthLimitBytes: Math.round(bandwidthLimitGb * 1_000_000_000), usedBytes: 0,
        clientIpLimit, clientIps: [] };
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
        const body = (await request.json().catch(() => ({}))) as { deviceLimit?: number; name?: string; enabled?: boolean; validityDays?: number; bandwidthLimitGb?: number; clientIpLimit?: number; resetClientIps?: boolean; restartValidity?: boolean };
        if (body.deviceLimit !== undefined) {
          if (!Number.isSafeInteger(body.deviceLimit) || body.deviceLimit < 1) {
            return json({ error: "Simultaneous connection limit must be a positive whole number" }, 400);
          }
          account.deviceLimit = body.deviceLimit;
        }
        if (body.validityDays !== undefined) {
          if (!Number.isInteger(body.validityDays) || body.validityDays < 0 || body.validityDays > 36500) {
            return json({ error: "Validity days must be between 0 and 36500 (0 = unlimited)" }, 400);
          }
          if (body.restartValidity !== undefined && typeof body.restartValidity !== "boolean") {
            return json({ error: "restartValidity must be boolean" }, 400);
          }
          if (body.restartValidity === true && account.firstUsedAt) {
            account.firstUsedAt = new Date().toISOString();
          }
          account.validityDays = body.validityDays;
          account.expiresAt = account.firstUsedAt && body.validityDays > 0
            ? new Date(Date.parse(account.firstUsedAt) + body.validityDays * 86400000).toISOString()
            : null;
        }
        if (body.clientIpLimit !== undefined) {
          if (!Number.isInteger(body.clientIpLimit) || body.clientIpLimit < 0 || body.clientIpLimit > 65535) {
            return json({ error: "Allowed client IP count must be an integer from 0 to 65535 (0 = unlimited)" }, 400);
          }
          account.clientIpLimit = body.clientIpLimit;
        }
        if (body.resetClientIps !== undefined) {
          if (typeof body.resetClientIps !== "boolean") return json({ error: "resetClientIps must be boolean" }, 400);
          if (body.resetClientIps) account.clientIps = [];
        }
        if (body.bandwidthLimitGb !== undefined) {
          if (!Number.isFinite(body.bandwidthLimitGb) || body.bandwidthLimitGb < 0 || body.bandwidthLimitGb > 1000000) {
            return json({ error: "Bandwidth limit must be between 0 and 1000000 GB (0 = unlimited)" }, 400);
          }
          account.bandwidthLimitBytes = Math.round(body.bandwidthLimitGb * 1_000_000_000);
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
        if (!account.enabled || body.validityDays !== undefined || body.bandwidthLimitGb !== undefined || body.resetClientIps === true) this.disconnect(uuid);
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
      this.adminTokens.delete(token);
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
app.all("/internal/v1/*", (c) => c.env.MY_CONTAINER.getByName("vless-ws-apac-se", { locationHint: "apac-se" }).fetch(c.req.raw));
app.all("/api/*", (c) => c.env.MY_CONTAINER.getByName("vless-ws-apac-se", { locationHint: "apac-se" }).fetch(c.req.raw));
app.get("/ws", (c) => {
  if (c.req.header("Upgrade")?.toLowerCase() !== "websocket") return c.text("Expected Upgrade: websocket", 426);
  const forwarded = new Request(c.req.raw);
  // Never trust a client-supplied forwarding header for IP-based account restrictions.
  forwarded.headers.delete("X-PNCAM-Client-IP");
  const clientIp = c.req.header("CF-Connecting-IP");
  if (clientIp) forwarded.headers.set("X-PNCAM-Client-IP", clientIp);
  return c.env.MY_CONTAINER.getByName("vless-ws-apac-se", { locationHint: "apac-se" }).fetch(forwarded);
});
app.notFound((c) => c.text("Not found. Use /ws or /admin.", 404));
app.onError((error, c) => {
  console.error("PN-CAM request failed:", error);
  return c.text("PN-CAM service unavailable. Check Worker and Rust container logs.", 502);
});
export default Object.assign(app, {
  async scheduled(controller: ScheduledController, env: Bindings): Promise<void> {
    // Use the exact same stable name and location hint as /ws and /admin.
    // A separate Durable Object would warm the wrong Container instance.
    const container = env.MY_CONTAINER.getByName("vless-ws-apac-se", { locationHint: "apac-se" });
    await container.warm();
    console.log("Cloudflare Container warm-up cron completed", new Date(controller.scheduledTime).toISOString());
  },
});
