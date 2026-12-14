#!/usr/bin/env python3
"""Lightweight VLESS WebSocket admission gateway with SQLite session/HWID tracking."""
import asyncio, datetime, hashlib, os, sqlite3, time, uuid
from websockets.asyncio.client import connect
from websockets.asyncio.server import serve

DB = os.path.join(os.environ.get("DATA_DIR", "/data"), "pncam.sqlite3")
UPSTREAM = os.environ.get("VPN_WS_UPSTREAM", "ws://vpn:8080/ws")
sessions = {}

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

def admit(client_uuid, fp, headers, session_id):
    con = db()
    try:
        con.execute("BEGIN IMMEDIATE")
        account = con.execute("SELECT enabled,device_limit,hwid_limit FROM accounts WHERE uuid=?", (client_uuid,)).fetchone()
        if not account or not account["enabled"]:
            return False, "Account disabled or not found", ""
        active = con.execute("SELECT COUNT(*) FROM active_sessions WHERE uuid=?", (client_uuid,)).fetchone()[0]
        if active >= account["device_limit"]:
            return False, "Simultaneous connection limit reached", ""
        if fp:
            if con.execute("SELECT 1 FROM device_bans WHERE uuid=? AND fingerprint=?", (client_uuid, fp)).fetchone():
                return False, "Device is banned", ""
            known = con.execute("SELECT 1 FROM devices WHERE uuid=? AND fingerprint=?", (client_uuid, fp)).fetchone()
            count = con.execute("SELECT COUNT(*) FROM devices WHERE uuid=?", (client_uuid,)).fetchone()[0]
            if not known and account["hwid_limit"] > 0 and count >= account["hwid_limit"]:
                return False, "Registered HWID limit reached", ""
            now = utc_now()
            con.execute("""INSERT INTO devices(uuid,fingerprint,model,os,client,first_seen,last_seen,last_ip)
                VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(uuid,fingerprint) DO UPDATE SET
                model=excluded.model,os=excluded.os,client=excluded.client,last_seen=excluded.last_seen,last_ip=excluded.last_ip""",
                (client_uuid, fp, meta(headers,"X-Device-Model",meta(headers,"X-Device-Name","Unknown device")),
                 meta(headers,"X-Device-OS",meta(headers,"X-OS","Unknown OS")),
                 (meta(headers,"X-Client-Name","",60) + (("/"+meta(headers,"X-Client-Version","",40)) if headers.get("X-Client-Version") else "")) or meta(headers,"User-Agent","Unknown client",120),
                 now, now, headers.get("X-Forwarded-For","")[:80]))
            count = con.execute("SELECT COUNT(*) FROM devices WHERE uuid=?", (client_uuid,)).fetchone()[0]
            con.execute("UPDATE accounts SET peak_devices=MAX(peak_devices,?) WHERE uuid=?", (count,client_uuid))
        now = utc_now()
        con.execute("INSERT INTO active_sessions(session_id,uuid,fingerprint,connected_at) VALUES(?,?,?,?)",
                    (session_id,client_uuid,fp,now))
        con.commit()
        return True, "", now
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

async def monitor_disconnects():
    while True:
        await asyncio.sleep(0.5)
        con = db()
        try:
            requests = con.execute("SELECT id,uuid,fingerprint,created_at FROM disconnect_requests").fetchall()
            for request in requests:
                try:
                    created = datetime.datetime.fromisoformat(request["created_at"]).timestamp()
                except ValueError:
                    created = 0
                if time.time() - created < 1.5:
                    continue
                for session_uuid, session_fp, connected_at, client, upstream in list(sessions.values()):
                    if (session_uuid == request["uuid"] and request["created_at"] >= connected_at
                        and (not request["fingerprint"] or request["fingerprint"] == session_fp)):
                        try: await client.close(code=4002, reason="Disconnected by administrator")
                        except Exception: pass
                        try: await upstream.close(code=4002, reason="Disconnected by administrator")
                        except Exception: pass
                con.execute("DELETE FROM disconnect_requests WHERE id=?", (request["id"],))
            con.execute("DELETE FROM disconnect_requests WHERE datetime(created_at) < datetime('now','-2 minutes')")
            con.commit()
        finally:
            con.close()

async def relay(client):
    request = client.request
    headers = request.headers
    first = await client.recv()
    if not isinstance(first, bytes):
        await client.close(code=1008, reason="Binary VLESS data required")
        return
    pending = bytearray(first)
    while len(pending) < 17:
        chunk = await client.recv()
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
    session_id = str(uuid.uuid4())
    admitted, reason, connected_at = admit(client_uuid, fp, headers, session_id)
    if not admitted:
        await client.close(code=1013, reason=reason)
        return
    upstream = None
    try:
        upstream = await connect(UPSTREAM, additional_headers={"Host":"container"}, open_timeout=10, max_size=1048576, compression=None, write_limit=65536, ping_interval=30, ping_timeout=30)
        sessions[session_id] = (client_uuid, fp, connected_at, client, upstream)
        await upstream.send(first)
        async def forward(source, target):
            async for message in source:
                await target.send(message)
        tasks = [asyncio.create_task(forward(client, upstream)),
                 asyncio.create_task(forward(upstream, client))]
        done, pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for task in pending:
            task.cancel()
        await asyncio.gather(*pending, return_exceptions=True)
    except Exception:
        try:
            await client.close(code=1011, reason="VPN upstream unavailable")
        except Exception:
            pass
    finally:
        sessions.pop(session_id, None)
        disconnected(session_id)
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
        async with serve(relay, "0.0.0.0", 8082, max_size=1048576, compression=None, write_limit=65536, ping_interval=30, ping_timeout=30):
            await asyncio.Future()
    finally:
        monitor.cancel()
        await asyncio.gather(monitor, return_exceptions=True)

if __name__ == "__main__":
    asyncio.run(main())
