"""TCP proxy that simulates a network loss for integration tests.

Usage: omnigent-integration-proxy.py LISTEN-PORT TARGET-PORT

SIGUSR1 takes the network down: open connections stop forwarding and
never close, and new connections wait.  SIGUSR2 brings the network
back: new connections forward again, but the old ones stay silent.
"""

import asyncio
import signal
import sys

LISTEN, TARGET = int(sys.argv[1]), int(sys.argv[2])
STATE = {"up": True, "generation": 0}


async def pipe(reader, writer, generation):
    """Copy data until EOF, or go silent after a network loss."""
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            if STATE["generation"] != generation:
                await asyncio.sleep(10**6)
            writer.write(data)
            await writer.drain()
    except OSError:
        pass
    finally:
        if STATE["generation"] == generation:
            writer.close()


async def handle(client_reader, client_writer):
    """Forward one client connection while the network is up."""
    while not STATE["up"]:
        await asyncio.sleep(0.2)
    generation = STATE["generation"]
    try:
        server_reader, server_writer = await asyncio.open_connection(
            "127.0.0.1", TARGET
        )
    except OSError:
        client_writer.close()
        return
    await asyncio.gather(
        pipe(client_reader, server_writer, generation),
        pipe(server_reader, client_writer, generation),
    )


def down():
    """Take the network down."""
    STATE["up"] = False
    STATE["generation"] += 1
    print("DOWN", flush=True)


def up():
    """Bring the network back."""
    STATE["up"] = True
    print("UP", flush=True)


async def main():
    """Serve until killed."""
    loop = asyncio.get_running_loop()
    loop.add_signal_handler(signal.SIGUSR1, down)
    loop.add_signal_handler(signal.SIGUSR2, up)
    server = await asyncio.start_server(handle, "127.0.0.1", LISTEN)
    print("READY", flush=True)
    async with server:
        await server.serve_forever()


asyncio.run(main())
