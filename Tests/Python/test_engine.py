"""Exercise the transport against the compiled Swift executable."""

import asyncio
import os
from pathlib import Path
import unittest

from custom_components.apple_tv.engine import Engine, EngineError, EngineRejected


@unittest.skipUnless(os.environ.get("ITSYTV_TEST_ENGINE"), "set ITSYTV_TEST_ENGINE")
class TestEngine(unittest.IsolatedAsyncioTestCase):
    async def test_real_engine_handshake_and_rejection(self):
        engine = Engine()
        await engine.start(Path(os.environ["ITSYTV_TEST_ENGINE"]))
        self.addAsyncCleanup(engine.close)
        self.assertEqual(await engine.request("hello"), {"version": 1})
        self.assertEqual(
            await engine.request("status"),
            {"companion": "disconnected", "mrp": False},
        )
        with self.assertRaisesRegex(EngineRejected, "^not_connected$"):
            await engine.request("button", button=6)
        replies = await asyncio.gather(engine.request("hello"), engine.request("hello"))
        self.assertEqual(replies, [{"version": 1}, {"version": 1}])
        await engine.close()
        with self.assertRaisesRegex(EngineError, "not running"):
            await engine.request("status")

    async def test_airplay_pairing_reports_http_failure_without_looking_connected(self):
        requests = []

        async def handler(reader, writer):
            try:
                request = await reader.readuntil(b"\r\n\r\n")
                requests.append(request.split(b"\r\n", 1)[0])
                writer.write(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
                await writer.drain()
            finally:
                writer.close()
                await writer.wait_closed()

        server = await asyncio.start_server(handler, "127.0.0.1", 0)
        async with server:
            engine = Engine()
            await engine.start(Path(os.environ["ITSYTV_TEST_ENGINE"]))
            self.addAsyncCleanup(engine.close)
            with self.assertRaisesRegex(EngineRejected, "^airplay_pairing_failed$"):
                await engine.request(
                    "airplay_pair_begin",
                    airPlayHost="127.0.0.1",
                    airPlayPort=server.sockets[0].getsockname()[1],
                )
            self.assertEqual(requests, [b"POST /pair-pin-start HTTP/1.1"])
            self.assertEqual((await engine.request("status"))["companion"], "disconnected")
