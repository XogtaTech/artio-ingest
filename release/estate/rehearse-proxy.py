#!/usr/bin/env python3
"""A forward proxy for the rehearsal containers, on the rehearsal bridge only.

    python3 rehearse-proxy.py <listen-ip> [port]

Why this exists: on a host that also runs Docker, Docker sets the FORWARD
policy to DROP, so traffic routed from the rehearsal bridge to the internet is
dropped and nothing in a container can install a package. Allowing it is a
firewall change that needs root. Traffic from a container to the bridge
address is INPUT rather than FORWARD, so a proxy listening there works without
root, and the containers are pointed at it with http_proxy and an apt setting.

It speaks CONNECT (https) and absolute-form requests (plain http, which apt
uses), to ports 80 and 443 only. It listens on the bridge address alone, so
only the containers can reach it.
"""
import asyncio
import sys

ALLOWED_PORTS = {80, 443}


async def pipe(reader, writer):
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except (ConnectionError, asyncio.CancelledError):
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


async def handle(client_r, client_w):
    try:
        head = await asyncio.wait_for(client_r.readuntil(b"\r\n\r\n"), 30)
    except Exception:
        client_w.close()
        return
    line, _, rest = head.partition(b"\r\n")
    try:
        method, target, version = line.decode("latin-1").split(" ", 2)
    except ValueError:
        client_w.close()
        return
    if method == "CONNECT":
        host, _, port = target.rpartition(":")
        first = b""
    else:
        if not target.startswith("http://"):
            client_w.write(b"HTTP/1.1 400 Bad Request\r\n\r\n")
            client_w.close()
            return
        hostport, slash, path = target[len("http://"):].partition("/")
        host, sep, port = hostport.partition(":")
        port = port if sep else "80"
        first = ("%s /%s %s\r\n" % (method, path, version)).encode("latin-1") + rest
    try:
        port = int(port)
    except ValueError:
        port = 0
    if port not in ALLOWED_PORTS:
        client_w.write(b"HTTP/1.1 403 Forbidden\r\n\r\n")
        client_w.close()
        return
    try:
        up_r, up_w = await asyncio.wait_for(asyncio.open_connection(host.strip("[]"), port), 30)
    except Exception:
        client_w.write(b"HTTP/1.1 502 Bad Gateway\r\n\r\n")
        client_w.close()
        return
    if method == "CONNECT":
        client_w.write(b"HTTP/1.1 200 Connection established\r\n\r\n")
        await client_w.drain()
    else:
        up_w.write(first)
        await up_w.drain()
    await asyncio.gather(pipe(client_r, up_w), pipe(up_r, client_w))


async def main():
    listen = sys.argv[1]
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 3128
    server = await asyncio.start_server(handle, listen, port)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
