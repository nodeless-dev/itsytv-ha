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


class TestPackagedEngine(unittest.TestCase):
    def test_extracts_next_to_packaged_binary_instead_of_system_tmp(self):
        import gzip
        import os
        from tempfile import TemporaryDirectory
        from unittest.mock import patch

        from custom_components.apple_tv import engine

        with TemporaryDirectory() as test_dir:
            package = Path(test_dir) / "apple_tv"
            assets = package / "bin"
            assets.mkdir(parents=True)
            data = b"example ELF bytes"
            (assets / "itsytv-engine-x86_64.gz").write_bytes(gzip.compress(data))
            with (
                patch.object(engine, "__file__", str(package / "engine.py")),
                patch.object(engine, "_ENGINE_DIRECTORY", None),
                patch.object(engine.platform, "system", return_value="Linux"),
                patch.object(engine.platform, "machine", return_value="x86_64"),
            ):
                executable = engine.packaged_executable()
                self.addCleanup(engine._ENGINE_DIRECTORY.cleanup)
                self.assertEqual(executable.parent.parent, assets)
                self.assertEqual(executable.read_bytes(), data)
                self.assertTrue(os.access(executable, os.X_OK))
                self.assertEqual(engine.packaged_executable(), executable)
