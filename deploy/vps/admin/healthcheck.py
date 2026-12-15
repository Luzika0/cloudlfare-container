#!/usr/bin/env python3
"""Container health check for the admin HTTP API and WebSocket gateway.

Use a real WebSocket handshake instead of a bare TCP connect. A bare TCP
probe is not a valid HTTP/WebSocket request and makes the gateway log
misleading EOF/InvalidMessage errors on every health-check interval.
"""
import asyncio
from urllib.request import urlopen

from websockets.asyncio.client import connect


def check_http():
    with urlopen("http://127.0.0.1:8081/health", timeout=2) as response:
        if response.status != 200:
            raise RuntimeError("admin HTTP health endpoint returned %s" % response.status)


async def check_websocket():
    async with connect(
        "ws://127.0.0.1:8082/ws",
        open_timeout=2,
        close_timeout=1,
        ping_interval=None,
        max_size=1024,
        compression=None,
    ):
        pass


def main():
    check_http()
    asyncio.run(check_websocket())


if __name__ == "__main__":
    main()
