"""Isolated VLESS UDP echo latency under concurrent video traffic."""
import asyncio
import math
import socket
import ssl
import time
import uuid
import sys

from websockets.asyncio.client import connect
from viewers import origin, run

clock = time.monotonic
players = 20
packets = 250


class Echo(asyncio.DatagramProtocol):
    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data, peer):
        self.transport.sendto(data, peer)


async def trial(video_count):
    tls = ssl.create_default_context(cafile="/tmp/ca.crt")
    addr = socket.inet_aton(socket.gethostbyname("viewer"))
    rtts, jitter, frames = [], [], []

    async def play(i):
        await asyncio.sleep(i * .002)
        async with connect("wss://edge/ws", ssl=tls, compression=None,
                           proxy=None, close_timeout=1) as ws:
            header = b"\0" + uuid.UUID(int=i+1).bytes + b"\0\2" + (9091).to_bytes(2,"big") + b"\1" + addr
            buf = bytearray()

            async def take(n):
                while len(buf) < n:
                    buf.extend(await ws.recv())
                    frames.append(1)
                result = bytes(buf[:n])
                del buf[:n]
                return result

            async def receive(payload):
                size = int.from_bytes(await take(2), "big")
                assert size == len(payload) and await take(size) == payload

            def frame(payload):
                return len(payload).to_bytes(2,"big") + payload

            # Exercise initial payload, fragmented length and coalesced datagrams.
            await ws.send(header + frame(b"warm"))
            assert await take(2) == b"\0\0"
            await receive(b"warm")
            large = bytes(range(256))*24
            await ws.send(frame(large)[:1])
            await ws.send(frame(large)[1:] + frame(b"ok"))
            await receive(large)
            await receive(b"ok")
            sent = {}
            start = clock()

            async def send():
                for seq in range(packets):
                    await asyncio.sleep(max(0, start + seq * .032 - clock()))
                    data = seq.to_bytes(4,"big") + bytes([i])*124
                    sent[seq] = clock()
                    await ws.send(frame(data))

            async def read():
                previous = None
                for seq in range(packets):
                    await receive(seq.to_bytes(4,"big") + bytes([i])*124)
                    elapsed = (clock()-sent[seq])*1000
                    rtts.append(elapsed)
                    if previous is not None:
                        jitter.append(abs(elapsed-previous))
                    previous = elapsed

            await asyncio.gather(send(), read())

    # Run the video clients and TCP origin on a separate event loop/process.
    video = await asyncio.create_subprocess_exec(
        sys.executable, __file__, str(video_count)) if video_count else None
    if video:
        await asyncio.sleep(3.5)
    async with asyncio.timeout(20):
        await asyncio.gather(*(play(i) for i in range(players)))
    if video:
        assert await video.wait() == 0
    def pct(values, p):
        return round(sorted(values)[math.ceil(len(values)*p)-1],3)
    assert len(rtts) == players * packets
    print("GAMING video",video_count,"packets",len(rtts),"RTT ms p50/p95/p99",
          [pct(rtts,p) for p in (.5,.95,.99)],"p95 successive RTT delta ms",pct(jitter,.95),
          "WS messages incl warmup",len(frames),flush=True)


async def main():
    if len(sys.argv) == 2:
        async with await asyncio.start_server(origin, '0.0.0.0', 9090, backlog=512):
            assert await run(int(sys.argv[1]),1)
        return
    udp,_ = await asyncio.get_running_loop().create_datagram_endpoint(
        Echo, local_addr=("0.0.0.0",9091))
    try:
        for count in (0,100,200):
            for _ in range(3):
                await trial(count)
    finally:
        udp.close()


asyncio.run(main())
