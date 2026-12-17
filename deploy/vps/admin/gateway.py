#!/usr/bin/env python3
"""VLESS WebSocket admission gateway with SQLite account, IP, quota and HWID enforcement."""
import asyncio, datetime, hashlib, ipaddress, os, sqlite3, time, uuid
from websockets.asyncio.client import connect
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

DB = os.path.join(os.environ.get("DATA_DIR", "/data"), "pncam.sqlite3")
UPSTREAM = os.environ.get("VPN_WS_UPSTREAM", "ws://container/ws")
UPSTREAM_CONNECT_HOST = os.environ.get("VPN_WS_CONNECT_HOST", "vpn")
UPSTREAM_CONNECT_PORT = int(os.environ.get("VPN_WS_CONNECT_PORT", "8080"))
sessions = {}
pending_traffic = {}
traffic_locks = {}

def utc_now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="microseconds")

def db():
    con = sqlite3.connect(DB, timeout=10)
    con.row_factory = sqlite3.Row
    return con

def fingerprint(headers):
    raw = ""
    for key in ("X-HWID", "X-Device-Fingerprint", "X-Device-ID"):
        raw = headers.get(key, "").strip()
        if raw:
            break
    if len(raw) < 8:
        return ""
    return hashlib.sha256(raw[:256].encode()).hexdigest()

def meta(headers, key, fallback, limit=80):
    value = headers.get(key, "").strip()
    return "".join(c for c in value if c >= " " and c != "\x7f")[:limit] or fallback

def resolve_client_ip(headers, remote_address=None):
    # This VPS uses a DNS-only origin, not Cloudflare's reverse proxy.
    # Caddy removes incoming forwarding headers and overwrites this value with
    # its TCP peer ({remote_host}); never trust CF-Connecting-IP or X-Real-IP.
    raw = headers.get("X-PNCAM-Client-IP", "").strip()
    try:
        return str(ipaddress.ip_address(raw.strip("[]")))
    except ValueError:
        return ""

def admit(client_uuid, fp, headers, session_id, client_ip):
    con = db()
    try:
        con.execute("BEGIN IMMEDIATE")
        account = con.execute("""SELECT enabled,device_limit,hwid_limit,validity_days,first_used_at,
            expires_at,client_ip_limit,bandwidth_limit_bytes,used_bytes FROM accounts WHERE uuid=?""",
            (client_uuid,)).fetchone()
        if not account or not account["enabled"]:
            return False, "Account disabled or not found", "", None
        now_dt = datetime.datetime.now(datetime.timezone.utc)
        now = now_dt.isoformat(timespec="microseconds")
        expires_at = account["expires_at"]
        if expires_at:
            try:
                if datetime.datetime.fromisoformat(expires_at) <= now_dt:
                    return False, "Account expired", "", None
            except ValueError:
                return False, "Account expiry is invalid", "", None
        active = con.execute("SELECT COUNT(*) FROM active_sessions WHERE uuid=?", (client_uuid,)).fetchone()[0]
        if active >= account["device_limit"]:
            return False, "Simultaneous connection limit reached", "", None
        ip_limit = account["client_ip_limit"] or 0
        # Match main-branch admission semantics: an IP-limited account must have
        # a verified client address. Treating an unknown address as an empty
        # lease would let every connection bypass the configured IP limit.
        if ip_limit > 0 and not client_ip:
            return False, "Unable to determine client IP; connection rejected", "", None
        active_ips = {r[0] for r in con.execute(
            "SELECT DISTINCT client_ip FROM active_sessions WHERE uuid=? AND client_ip<>''", (client_uuid,))}
        if ip_limit > 0 and client_ip not in active_ips and len(active_ips) >= ip_limit:
            return False, "Client IP limit reached; retry after another IP disconnects", "", None
        used = account["used_bytes"] or 0
        pending = pending_traffic.get(client_uuid, 0)
        quota = account["bandwidth_limit_bytes"] or 0
        if quota > 0 and used + pending >= quota:
            return False, "Bandwidth quota reached", "", None
        if fp:
            if con.execute("SELECT 1 FROM device_bans WHERE uuid=? AND fingerprint=?", (client_uuid, fp)).fetchone():
                return False, "Device is banned", "", None
            known = con.execute("SELECT 1 FROM devices WHERE uuid=? AND fingerprint=?", (client_uuid, fp)).fetchone()
            count = con.execute("SELECT COUNT(*) FROM devices WHERE uuid=?", (client_uuid,)).fetchone()[0]
            if not known and account["hwid_limit"] > 0 and count >= account["hwid_limit"]:
                return False, "Registered HWID limit reached", "", None
            con.execute("""INSERT INTO devices(uuid,fingerprint,model,os,client,first_seen,last_seen,last_ip)
                VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(uuid,fingerprint) DO UPDATE SET
                model=excluded.model,os=excluded.os,client=excluded.client,last_seen=excluded.last_seen,last_ip=excluded.last_ip""",
                (client_uuid, fp, meta(headers,"X-Device-Model",meta(headers,"X-Device-Name","Unknown device")),
                 meta(headers,"X-Device-OS",meta(headers,"X-OS","Unknown OS")),
                 (meta(headers,"X-Client-Name","",60) + (("/"+meta(headers,"X-Client-Version","",40)) if headers.get("X-Client-Version") else ""))
                 or meta(headers,"User-Agent","Unknown client",120), now, now, client_ip))
            count = con.execute("SELECT COUNT(*) FROM devices WHERE uuid=?", (client_uuid,)).fetchone()[0]
            con.execute("UPDATE accounts SET peak_devices=MAX(peak_devices,?) WHERE uuid=?", (count,client_uuid))
        if not account["first_used_at"]:
            days = account["validity_days"] or 0
            expires_at = (now_dt + datetime.timedelta(days=days)).isoformat(timespec="microseconds") if days > 0 else None
            con.execute("UPDATE accounts SET first_used_at=?,expires_at=? WHERE uuid=?", (now,expires_at,client_uuid))
        con.execute("INSERT INTO active_sessions(session_id,uuid,fingerprint,connected_at,client_ip) VALUES(?,?,?,?,?)",
                    (session_id,client_uuid,fp,now,client_ip))
        con.commit()
        return True, "", now, {"used_bytes":used,"bandwidth_limit_bytes":quota,"expires_at":expires_at}
    except Exception:
        con.rollback()
        raise
    finally:
        con.close()

def disconnected(session_id):
    con = db()
    try:
        con.execute("DELETE FROM active_sessions WHERE session_id=?", (session_id,))
        con.commit()
    finally:
        con.close()

def _flush_traffic_sync(client_uuid, amount):
    con = db()
    try:
        con.execute("UPDATE accounts SET used_bytes=used_bytes+? WHERE uuid=?", (amount,client_uuid))
        con.commit()
    finally:
        con.close()

async def flush_traffic(client_uuid):
    # Serialize per-account flushes so concurrent relay directions cannot
    # persist the same pending byte count twice.
    lock = traffic_locks.setdefault(client_uuid, asyncio.Lock())
    async with lock:
        amount = pending_traffic.get(client_uuid, 0)
        if amount <= 0:
            return
        await asyncio.to_thread(_flush_traffic_sync, client_uuid, amount)
        pending_traffic[client_uuid] = max(0, pending_traffic.get(client_uuid, 0) - amount)
        for session in sessions.values():
            if session["uuid"] == client_uuid:
                session["used_bytes"] += amount

def _read_monitor_state():
    con = db()
    try:
        requests = [dict(row) for row in con.execute(
            "SELECT id,uuid,fingerprint,created_at FROM disconnect_requests").fetchall()]
        expired = {row["uuid"] for row in con.execute(
            "SELECT uuid FROM accounts WHERE expires_at IS NOT NULL AND expires_at<=?", (utc_now(),))}
        return requests, expired
    finally:
        con.close()

def _delete_disconnect_request(request_id):
    con = db()
    try:
        con.execute("DELETE FROM disconnect_requests WHERE id=?", (request_id,))
        con.execute("DELETE FROM disconnect_requests WHERE datetime(created_at) < datetime('now','-2 minutes')")
        con.commit()
    finally:
        con.close()

async def monitor_disconnects():
    while True:
        await asyncio.sleep(1.0)
        # Keep SQLite I/O off the WebSocket event loop.
        requests, expired = await asyncio.to_thread(_read_monitor_state)
        for session in list(sessions.values()):
            if session["uuid"] in expired:
                for socket in (session["client"], session["upstream"]):
                    try: await socket.close(code=4003, reason="Account expired")
                    except Exception: pass
        for client_uuid, amount in list(pending_traffic.items()):
            if amount >= 262144:
                await flush_traffic(client_uuid)
        for request in requests:
            try:
                created = datetime.datetime.fromisoformat(request["created_at"]).timestamp()
            except ValueError:
                created = 0
            if time.time() - created < 1.5:
                continue
            for session in list(sessions.values()):
                if (session["uuid"] == request["uuid"] and request["created_at"] >= session["connected_at"]
                    and (not request["fingerprint"] or request["fingerprint"] == session["fingerprint"])):
                    for socket in (session["client"], session["upstream"]):
                        try: await socket.close(code=4002, reason="Disconnected by administrator")
                        except Exception: pass
            await asyncio.to_thread(_delete_disconnect_request, request["id"])

async def relay(client):
    headers = client.request.headers
    # A normal client disconnect before sending VLESS data is not a gateway error.
    try:
        first = await client.recv()
    except ConnectionClosed:
        return
    if not isinstance(first, bytes):
        await client.close(code=1008, reason="Binary VLESS data required")
        return
    pending = bytearray(first)
    while len(pending) < 17:
        try:
            chunk = await client.recv()
        except ConnectionClosed:
            return
        if not isinstance(chunk, bytes):
            await client.close(code=1008, reason="Invalid VLESS request")
            return
        pending.extend(chunk)
    first = bytes(pending)
    if first[0] != 0:
        await client.close(code=1008, reason="Invalid VLESS request")
        return
    client_uuid = str(uuid.UUID(bytes=first[1:17]))
    fp = fingerprint(headers)
    raw_client_ip_header = headers.get("X-PNCAM-Client-IP", "").strip()
    client_ip = resolve_client_ip(headers, getattr(client, "remote_address", None))
    # Log only presence/validation state; never expose the client IP or VLESS UUID.
    print(
        f"[gateway-ip] header_present={bool(raw_client_ip_header)} "
        f"ip_valid={bool(client_ip)}",
        flush=True,
    )
    session_id = str(uuid.uuid4())
    admitted, reason, connected_at, quota = await asyncio.to_thread(
        admit, client_uuid, fp, headers, session_id, client_ip)
    print(
        f"[gateway-admission] accepted={admitted} "
        f"reason={reason or 'accepted'}",
        flush=True,
    )
    if not admitted:
        await client.close(code=1013, reason=reason)
        return
    upstream = None
    session = None
    try:
        # Keep the HTTP Host header as "container" (required by Rust), while
        # routing the TCP connection to the Docker/WARP network alias "vpn".
        # Supplying Host through additional_headers can create a duplicate Host
        # header alongside the one generated from the URI.
        upstream = await connect(UPSTREAM, host=UPSTREAM_CONNECT_HOST, port=UPSTREAM_CONNECT_PORT,
            open_timeout=10, max_size=1048576, max_queue=4, compression=None,
            write_limit=65536, ping_interval=8, ping_timeout=8)
        session = {"uuid":client_uuid,"fingerprint":fp,"connected_at":connected_at,"client":client,"upstream":upstream,
                   "used_bytes":quota["used_bytes"],"bandwidth_limit_bytes":quota["bandwidth_limit_bytes"],
                   "expires_at":quota["expires_at"]}
        sessions[session_id] = session

        async def account_message(message):
            if session["expires_at"]:
                try:
                    if datetime.datetime.fromisoformat(session["expires_at"]) <= datetime.datetime.now(datetime.timezone.utc):
                        return False
                except ValueError:
                    return False
            size = len(message.encode()) if isinstance(message,str) else len(message)
            if size <= 0:
                return True
            total = pending_traffic.get(client_uuid, 0) + size
            pending_traffic[client_uuid] = total
            limit = session["bandwidth_limit_bytes"]
            if limit > 0 and session["used_bytes"] + total >= limit:
                await flush_traffic(client_uuid)
                return False
            if total >= 262144:
                await flush_traffic(client_uuid)
            return True

        if not await account_message(first):
            await client.close(code=4004, reason="Bandwidth quota reached or account expired")
            return
        await upstream.send(first)

        async def forward(source, target):
            async for message in source:
                if not await account_message(message):
                    for socket in (client, upstream):
                        try: await socket.close(code=4004, reason="Bandwidth quota reached or account expired")
                        except Exception: pass
                    return
                await target.send(message)

        tasks = [asyncio.create_task(forward(client, upstream)),
                 asyncio.create_task(forward(upstream, client))]
        done, pending_tasks = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for task in pending_tasks:
            task.cancel()
        await asyncio.gather(*done, *pending_tasks, return_exceptions=True)
    except Exception:
        try:
            await client.close(code=1011, reason="VPN upstream unavailable")
        except Exception:
            pass
    finally:
        sessions.pop(session_id, None)
        await asyncio.to_thread(disconnected, session_id)
        await flush_traffic(client_uuid)
        if upstream is not None:
            try: await upstream.close()
            except Exception: pass
        try: await client.close()
        except Exception: pass

async def main():
    con = db()
    try:
        # A gateway restart closes its old WebSockets; clear stale runtime rows.
        con.execute("DELETE FROM active_sessions")
        con.execute("DELETE FROM disconnect_requests WHERE datetime(created_at) < datetime('now','-2 minutes')")
        con.commit()
    finally:
        con.close()
    monitor = asyncio.create_task(monitor_disconnects())
    try:
        async with serve(relay, "0.0.0.0", 8082, max_size=1048576, max_queue=4,
                         compression=None, write_limit=65536, ping_interval=8, ping_timeout=8):
            await asyncio.Future()
    finally:
        monitor.cancel()
        await asyncio.gather(monitor, return_exceptions=True)

if __name__ == "__main__":
    asyncio.run(main())
