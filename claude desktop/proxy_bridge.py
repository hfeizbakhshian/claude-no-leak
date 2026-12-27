#!/usr/bin/env python3
"""Connect the private loopback HTTP proxy to the host's SOCKS5 proxy."""

import asyncio
import contextlib
import signal
import socket
import struct
import sys


async def connect(client, reply, socks_port):
    async def handshake():
        header = await client.readuntil(b"\r\n\r\n")
        method, target, _ = header.split(b"\r\n", 1)[0].decode("ascii").split(" ", 2)
        if method != "CONNECT":
            raise ValueError("CONNECT required")
        host, separator, port = target.rpartition(":")
        hostname = host.strip("[]").encode("idna")
        if not separator or not 1 <= len(hostname) <= 255 or not 1 <= int(port) <= 65535:
            raise ValueError("Invalid CONNECT target")

        upstream, forward = await asyncio.open_connection("127.0.0.1", socks_port)
        try:
            forward.write(b"\x05\x01\x00")
            await forward.drain()
            if await upstream.readexactly(2) != b"\x05\x00":
                raise ConnectionError("SOCKS5 authentication failed")
            # Ask the proxy to resolve the name. Never use the host resolver.
            forward.write(b"\x05\x01\x00\x03" + bytes([len(hostname)]) + hostname
                          + struct.pack("!H", int(port)))
            await forward.drain()
            version, status, _, address_type = await upstream.readexactly(4)
            if version != 5 or status != 0:
                raise ConnectionError("SOCKS5 connection failed")
            lengths = {1: 4, 4: 16}
            length = (await upstream.readexactly(1))[0] if address_type == 3 else lengths[address_type]
            await upstream.readexactly(length + 2)
            reply.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            await reply.drain()
            return upstream, forward
        except BaseException:
            forward.close()
            raise
    return await asyncio.wait_for(handshake(), 10)


async def copy(source, destination):
    while data := await source.read(65536):
        destination.write(data)
        await destination.drain()
    destination.write_eof()


async def transfer(client, reply, upstream, forward):
    transfers = [asyncio.create_task(copy(client, forward)),
                 asyncio.create_task(copy(upstream, reply))]
    try:
        await asyncio.gather(*transfers)
    except OSError:
        pass
    finally:
        for transfer in transfers:
            transfer.cancel()
        forward.close()
        await asyncio.gather(*transfers, return_exceptions=True)


async def handle(client, reply, path, socks_port):
    try:
        if socks_port is None:
            upstream, forward = await asyncio.wait_for(asyncio.open_unix_connection(path), 5)
        else:
            upstream, forward = await connect(client, reply, socks_port)
        await transfer(client, reply, upstream, forward)
    except (ValueError, KeyError, OSError, asyncio.TimeoutError,
            asyncio.IncompleteReadError, asyncio.LimitOverrunError):
        if socks_port is not None:
            with contextlib.suppress(OSError):
                reply.write(b"HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n")
                await reply.drain()
    finally:
        reply.close()


async def serve(path, port, socks_port=None):
    active = {}
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for signum in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(signum, stop.set)

    def accept(client, reply):
        if stop.is_set():
            reply.close()
            return
        # A half-closed socket may leave both transfer futures waiting. Keep
        # their parent alive until the connection finishes or we shut down.
        task = asyncio.create_task(handle(client, reply, path, socks_port))
        active[task] = reply
        task.add_done_callback(active.pop)

    if socks_port is None:
        server = await asyncio.start_server(accept, "127.0.0.1", port, family=socket.AF_INET)
    else:
        server = await asyncio.start_unix_server(accept, path=path, limit=16384)

    await stop.wait()
    server.close()
    # Python 3.12 waits for active sockets in wait_closed(). Cancel the
    # handlers first so shutdown can close connections that are still open.
    for task, reply in active.items():
        reply.close()
        task.cancel()
    await asyncio.gather(*active, return_exceptions=True)
    await server.wait_closed()


if __name__ == "__main__":
    mode, path, port = sys.argv[1:]
    port = int(port)
    if mode == "host":
        asyncio.run(serve(path, None, socks_port=port))
    elif mode == "relay":
        asyncio.run(serve(path, port))
    else:
        sys.exit(f"Unknown proxy mode: {mode}")
