#!/usr/bin/env python3
"""Tests for gateway traffic bookkeeping and automatic stale-command cleanup."""
import asyncio
import datetime
import importlib.util
import pathlib
import sqlite3
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("pncam_gateway_cleanup_test", ROOT / "gateway.py")
gateway = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gateway)


def test_stale_disconnect_requests_are_pruned_without_removing_recent_requests():
    with tempfile.TemporaryDirectory() as directory:
        gateway.DB = str(pathlib.Path(directory) / "test.sqlite3")
        con = sqlite3.connect(gateway.DB)
        con.execute("""CREATE TABLE disconnect_requests(
            id INTEGER PRIMARY KEY, uuid TEXT, fingerprint TEXT, created_at TEXT
        )""")
        now = datetime.datetime.now(datetime.timezone.utc)
        old = (now - datetime.timedelta(minutes=3)).isoformat(timespec="microseconds")
        recent = now.isoformat(timespec="microseconds")
        con.execute("INSERT INTO disconnect_requests(uuid,fingerprint,created_at) VALUES(?,?,?)",
                    ("old-user", "", old))
        con.execute("INSERT INTO disconnect_requests(uuid,fingerprint,created_at) VALUES(?,?,?)",
                    ("recent-user", "", recent))
        con.commit()
        con.close()

        gateway._cleanup_stale_disconnect_requests()
        con = sqlite3.connect(gateway.DB)
        remaining = con.execute("SELECT uuid FROM disconnect_requests").fetchall()
        con.close()
        assert remaining == [("recent-user",)], remaining

        gateway._delete_disconnect_requests([2])
        con = sqlite3.connect(gateway.DB)
        count = con.execute("SELECT COUNT(*) FROM disconnect_requests").fetchone()[0]
        con.close()
        assert count == 0, count


async def test_traffic_flush_clears_pending_bytes_and_updates_only_indexed_sessions():
    with tempfile.TemporaryDirectory() as directory:
        gateway.DB = str(pathlib.Path(directory) / "test.sqlite3")
        con = sqlite3.connect(gateway.DB)
        con.execute("CREATE TABLE accounts(uuid TEXT PRIMARY KEY, used_bytes INTEGER NOT NULL)")
        con.execute("INSERT INTO accounts(uuid,used_bytes) VALUES(?,?)", ("user-a", 1000))
        con.commit()
        con.close()

        gateway.pending_traffic.clear()
        gateway.traffic_locks.clear()
        gateway.sessions.clear()
        gateway.sessions_by_uuid.clear()
        gateway.pending_traffic["user-a"] = 4096
        gateway.sessions["session-a"] = {"uuid": "user-a", "used_bytes": 100}
        gateway.sessions["session-b"] = {"uuid": "user-b", "used_bytes": 200}
        gateway.sessions_by_uuid["user-a"] = {"session-a"}

        await gateway.flush_traffic("user-a")

        con = sqlite3.connect(gateway.DB)
        used = con.execute("SELECT used_bytes FROM accounts WHERE uuid='user-a'").fetchone()[0]
        con.close()
        assert used == 5096, used
        assert "user-a" not in gateway.pending_traffic, gateway.pending_traffic
        assert gateway.sessions["session-a"]["used_bytes"] == 4196
        assert gateway.sessions["session-b"]["used_bytes"] == 200


def main():
    test_stale_disconnect_requests_are_pruned_without_removing_recent_requests()
    asyncio.run(test_traffic_flush_clears_pending_bytes_and_updates_only_indexed_sessions())
    print("Gateway cleanup and traffic bookkeeping tests passed")


if __name__ == "__main__":
    main()
