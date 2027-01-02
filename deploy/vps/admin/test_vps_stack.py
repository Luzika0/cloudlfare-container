"""Local Go API + gateway integration. The engine peer only echoes WS payloads."""
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import tempfile
import time
import uuid
from contextlib import ExitStack
from threading import Thread
from urllib.request import urlopen
from websockets.sync.server import serve
from websockets.sync.client import connect
from websockets.exceptions import ConnectionClosed


def port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def echo(ws):
    for message in ws:
        ws.send(message)


def stop(process):
    process.terminate()
    process.wait(timeout=10)


def main():
    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        peer = stack.enter_context(serve(echo, "127.0.0.1", 0))
        Thread(target=peer.serve_forever, daemon=True).start()
        stack.callback(peer.shutdown)
        account = uuid.uuid4()
        api = f"127.0.0.1:{port()}"
        gateway = f"127.0.0.1:{port()}"
        env = dict(os.environ, DATA_DIR=str(root), BOOTSTRAP_UUID=str(account),
                   ENGINE_UUID_FILE=str(root / "engine"), ADMIN_API_ADDR=api,
                   GATEWAY_ADDR=gateway, VPN_WS_UPSTREAM=f"ws://127.0.0.1:{peer.socket.getsockname()[1]}/ws")
        for service, addr in [("api", api), ("gateway", gateway)]:
            binary = root / service
            subprocess.run(["go", "build", "-o", binary, "."], check=True,
                           cwd=Path(__file__).resolve().parent / service)
            proc = subprocess.Popen([binary], env=env)
            stack.callback(stop, proc)
            for _ in range(100):
                try:
                    with socket.create_connection(("127.0.0.1", int(addr.split(":")[1])), timeout=1):
                        break
                except OSError:
                    time.sleep(.05)
            assert proc.poll() is None
        with urlopen(f"http://{api}/health",timeout=3) as response:
            assert json.load(response)["status"] == "ok"
        db = sqlite3.connect(root / "pncam.sqlite3")
        stack.callback(db.close)
        db.execute("UPDATE accounts SET device_limit=4, client_ip_limit=1, expires_at='2099-01-01T00:00:00+00:00'")
        db.commit()
        engine = uuid.UUID((root / "engine").read_text())
        assert engine != account
        url = f"ws://{gateway}/ws"
        for cmd in (1, 2):
            ws = stack.enter_context(connect(url, proxy=None))
            tail = bytes([0,cmd,0,53,1,127,0,0,1])
            ws.send(bytes(1)+account.bytes)
            ws.send(tail)
            assert ws.recv(timeout=3) == bytes(1)+engine.bytes
            assert ws.recv(timeout=3) == tail
            ws.send(b"ping")
            assert ws.recv(timeout=3) == b"ping"
        for host,identity in [("127.0.0.2",account),("127.0.0.1",uuid.uuid4())]:
            with connect(url,proxy=None,source_address=(host,0),
                         additional_headers={"X-PNCAM-Client-IP":"127.0.0.1"}) as bad:
                bad.send(bytes(1)+identity.bytes+tail)
                try:
                    bad.recv(timeout=3)
                except ConnectionClosed as exc:
                    assert exc.rcvd.code == 1013
                else:
                    raise AssertionError("unauthorized admission")
        assert db.execute("SELECT expires_at FROM accounts").fetchone()[0] == "2099-01-01T00:00:00+00:00"
        time.sleep(5.2)
        status = json.loads((root / "gateway-status.json").read_text())
        assert status["engine"] and status["tcp"] == status["udp"] == 1
        assert status["uploadBps"] > 0 and status["downloadBps"] > 0
        print("Go API, gateway, private UUID, IP leases and metrics passed")


if __name__ == "__main__":
    main()
