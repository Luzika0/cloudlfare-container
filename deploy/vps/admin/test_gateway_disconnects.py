#!/usr/bin/env python3
"""Verify that ordinary WebSocket disconnects do not raise gateway errors."""
import asyncio
import importlib.util
import pathlib

from websockets.asyncio.client import connect
from websockets.asyncio.server import serve

ROOT = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("pncam_gateway_disconnect_test", ROOT / "gateway.py")
gateway = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gateway)


async def main():
    errors = []

    async def handler(websocket):
        try:
            await gateway.relay(websocket)
        except Exception as exc:
            errors.append(exc)

    async with serve(handler, "127.0.0.1", 0) as server:
        port = server.sockets[0].getsockname()[1]
        # A health check connects and closes without sending a VLESS frame.
        async with connect(f"ws://127.0.0.1:{port}/ws"):
            pass
        # A client may also disconnect while its VLESS header is incomplete.
        async with connect(f"ws://127.0.0.1:{port}/ws") as websocket:
            await websocket.send(b"\\x00")
        await asyncio.sleep(0.05)

    assert not errors, "gateway raised on an ordinary WebSocket disconnect: %r" % errors
    print("Gateway handles early WebSocket disconnects cleanly")


if __name__ == "__main__":
    asyncio.run(main())
