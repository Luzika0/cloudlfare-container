#!/usr/bin/env python3
"""Focused SQLite/gateway tests for account IP, expiry and bandwidth controls.

The test runs without starting Docker or opening a public listener.
"""
import importlib.util
import os
import pathlib
import sqlite3
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent
TEMP = tempfile.mkdtemp(prefix="pncam-account-limits-")
os.environ["DATA_DIR"] = TEMP
os.environ["VLESS_UUID_FILE"] = os.path.join(TEMP, "vless-uuids")

def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

load("pncam_server_test", ROOT / "server.py")
gateway = load("pncam_gateway_test", ROOT / "gateway.py")
# The VPS is DNS-only: only the value Caddy overwrites from its TCP peer is trusted.
assert gateway.resolve_client_ip({
    "X-PNCAM-Client-IP": "192.0.2.10",
    "CF-Connecting-IP": "198.51.100.99",
    "X-Real-IP": "203.0.113.99",
}) == "192.0.2.10", "trusted Caddy peer address must win over spoofed forwarding headers"
assert gateway.resolve_client_ip({
    "CF-Connecting-IP": "198.51.100.99",
    "X-Real-IP": "203.0.113.99",
}) == "", "client-supplied forwarding headers must not be trusted"
assert gateway.resolve_client_ip({"X-PNCAM-Client-IP": "not-an-ip"}) == "", "invalid peer address must be rejected"

db_path = os.path.join(TEMP, "pncam.sqlite3")
account_uuid = "11111111-1111-4111-8111-111111111111"

with sqlite3.connect(db_path) as con:
    con.execute("""INSERT INTO accounts(uuid,name,enabled,created_at,device_limit,hwid_limit,
        validity_days,bandwidth_limit_bytes,used_bytes,client_ip_limit)
        VALUES(?,?,1,'2026-01-01T00:00:00+00:00',3,0,1,1000000000,0,1)""",
        (account_uuid, "Test account"))

ok, reason, _, _ = gateway.admit(
    account_uuid, "", {}, "missing-ip", "")
assert not ok and "client ip" in reason.lower(), "IP-limited accounts must reject connections without a verified client IP"

ok, reason, connected_at, quota = gateway.admit(
    account_uuid, "", {}, "session-one", "192.0.2.10")
assert ok, reason
assert quota["expires_at"], "validity must begin on first accepted use"
assert quota["bandwidth_limit_bytes"] == 1000000000

ok, reason, _, _ = gateway.admit(account_uuid, "", {}, "session-two", "192.0.2.10")
assert ok, "multiple connections from the same IP must share one IP slot"
ok, reason, _, _ = gateway.admit(account_uuid, "", {}, "session-three", "198.51.100.20")
assert not ok and "IP limit" in reason, "a second active IP must be rejected"

gateway.disconnected("session-one")
ok, reason, _, _ = gateway.admit(account_uuid, "", {}, "session-four", "198.51.100.20")
assert not ok, "the IP lease remains while another session from the first IP is active"
gateway.disconnected("session-two")
ok, reason, _, _ = gateway.admit(account_uuid, "", {}, "session-five", "198.51.100.20")
assert ok, "the IP slot must be released after the last session from that IP closes"
gateway.disconnected("session-four")
gateway.disconnected("session-five")

with sqlite3.connect(db_path) as con:
    con.execute("UPDATE accounts SET expires_at='2000-01-01T00:00:00+00:00' WHERE uuid=?", (account_uuid,))
ok, reason, _, _ = gateway.admit(account_uuid, "", {}, "expired-session", "192.0.2.10")
assert not ok and "expired" in reason.lower(), "expired accounts must be rejected"

with sqlite3.connect(db_path) as con:
    con.execute("UPDATE accounts SET expires_at=NULL,used_bytes=1000000000 WHERE uuid=?", (account_uuid,))
ok, reason, _, _ = gateway.admit(account_uuid, "", {}, "quota-session", "192.0.2.10")
assert not ok and "quota" in reason.lower(), "accounts at their bandwidth quota must be rejected"

gateway.pending_traffic[account_uuid] = 12345
import asyncio
asyncio.run(gateway.flush_traffic(account_uuid))
with sqlite3.connect(db_path) as con:
    used = con.execute("SELECT used_bytes FROM accounts WHERE uuid=?", (account_uuid,)).fetchone()[0]
assert used == 1000012345, "traffic flush must persist usage to SQLite"
print("VPS account IP, expiry, and bandwidth tests passed")
