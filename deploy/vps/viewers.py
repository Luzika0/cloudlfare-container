"""Synthetic VLESS viewers and TCP media origin on a disposable internal network."""
import asyncio
import math
import socket
import ssl
import time
import uuid
from collections import Counter
from websockets.asyncio.client import connect

clock = time.monotonic
chunk = bytes(range(250)) * 50
seconds = 12

async def origin(reader, writer):
    try:
        rate = (await reader.readexactly(1))[0]
        assert rate in (1, 2)
        start = clock()
        for i in range(seconds * rate * 10):
            await asyncio.sleep(max(0, start + i / (rate * 10) - clock()))
            writer.write(chunk)
            await writer.drain()
        await reader.read()
    finally:
        writer.close()

async def run(count, rate):
    ready = asyncio.Event()
    opened, first, delays, errors = [], [], [], []
    results = []
    tls = ssl.create_default_context(cafile="/tmp/ca.crt")
    async def viewer(i):
        size = 0
        try:
            await asyncio.sleep(i * 0.005)
            start = clock()
            async with connect("wss://edge/ws", ssl=tls, compression=None, proxy=None,
                               close_timeout=1, open_timeout=10) as ws:
                opened.append(clock()-start)
                await ready.wait()
                start = clock()
                await ws.send(b'\0'+uuid.UUID(int=i+1).bytes+b'\0\1'+(9090).to_bytes(2,'big')+
                              b'\1'+socket.inet_aton(socket.gethostbyname('viewer'))+bytes([rate]))
                buf = bytearray()
                header = True
                while size < seconds * rate * 125000:
                    buf.extend(await ws.recv())
                    if header:
                        if len(buf)<2:
                            continue
                        assert buf[:2] == b'\0\0'
                        del buf[:2]
                        header = False
                    while len(buf)>=len(chunk):
                        assert buf[:len(chunk)] == chunk
                        del buf[:len(chunk)]
                        if size == 0:
                            first.append(clock()-start)
                        size += len(chunk)
                        if size % (rate*125000)==0:
                            delays.append(clock()-start-size/(rate*125000))
                results.append(size)
        except Exception as e:
            errors.append(str(e)[:130])
    tasks = [asyncio.create_task(viewer(i)) for i in range(count)]
    await asyncio.sleep(2.5)
    start = clock()
    ready.set()
    done, pending = await asyncio.wait(tasks, timeout=30)
    for t in pending:
        t.cancel()
    await asyncio.gather(*tasks, return_exceptions=True)
    def pct(v):
        return [round(1000*sorted(v)[math.ceil(len(v)*p)-1],1) for p in (.5,.95,.99)] if v else []
    print("VIDEO",count,rate,"Mbps each, completed",len(results),"timeouts",len(pending),
          "errors",Counter(errors).most_common(3),"TLS+WS ms",pct(opened),"first chunk ms",pct(first),
          "segments >1s late",sum(d>1 for d in delays),"of",len(delays),
          "aggregate Mbps",round(sum(results)*8/1e6/(clock()-start),2),flush=True)
    return len(results)==count

async def main():
    async with await asyncio.start_server(origin, '0.0.0.0', 9090, backlog=512):
        assert await run(1,1), "handshake failed"
        ok = True
        for n in (100,150,200):
            ok &= await run(n,1)
        ok &= await run(200,2)
        assert ok

if __name__ == "__main__":
    asyncio.run(main())
