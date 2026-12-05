"""Private subprocess transport for the packaged ItsyTV engine."""

from __future__ import annotations

import asyncio
import gzip
import json
from pathlib import Path
import platform
import shutil
from tempfile import TemporaryDirectory
from threading import Lock
from typing import Any

_ENGINE_VERSION = 1
_MAX_RESPONSE = 4 * 1024 * 1024
_TIMEOUT = 10
_ARCHITECTURES = {
    "aarch64": "aarch64",
    "arm64": "aarch64",
    "x86_64": "x86_64",
    "amd64": "x86_64",
}


_EXTRACTION_LOCK = Lock()
_ENGINE_DIRECTORY: TemporaryDirectory | None = None


class EngineError(Exception):
    """The local engine could not complete a request."""


class EngineRejected(EngineError):
    """The engine refused a request and remains usable."""


def packaged_executable() -> Path:
    """Locate the packaged ELF for this Home Assistant host."""
    architecture = _ARCHITECTURES.get(platform.machine().lower())
    if platform.system() != "Linux" or architecture is None:
        raise EngineError("ItsyTV supports 64-bit Linux on aarch64 and x86_64")
    global _ENGINE_DIRECTORY
    with _EXTRACTION_LOCK:
        basename = f"itsytv-engine-{architecture}"
        if _ENGINE_DIRECTORY is not None:
            return Path(_ENGINE_DIRECTORY.name) / basename
        compressed = Path(__file__).with_name("bin") / f"{basename}.gz"
        try:
            # HA OS can mount /tmp with noexec. Use the installed package's
            # filesystem, which is also where Marketplace installed the payload.
            directory = TemporaryDirectory(prefix=".itsytv-", dir=compressed.parent)
            try:
                executable = Path(directory.name) / basename
                with gzip.open(compressed, "rb") as source, executable.open("xb") as target:
                    shutil.copyfileobj(source, target)
                executable.chmod(0o700)
            except (OSError, EOFError):
                directory.cleanup()
                raise
        except (OSError, EOFError) as err:
            raise EngineError("ItsyTV binary is missing or could not be unpacked") from err
        _ENGINE_DIRECTORY = directory
        return executable


class Engine:
    """Exchange JSON over anonymous pipes. Pairing keys never go in arguments."""

    def __init__(self) -> None:
        self._process: asyncio.subprocess.Process | None = None
        self._lock = asyncio.Lock()
        self._sequence = 0

    async def start(self, executable: Path | None = None) -> None:
        """Launch one engine process for one HA config entry."""
        async with self._lock:
            if self._process is not None and self._process.returncode is None:
                return
            if executable is None:
                executable = await asyncio.to_thread(packaged_executable)
            try:
                self._process = await asyncio.create_subprocess_exec(
                    executable,
                    stdin=asyncio.subprocess.PIPE,
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.DEVNULL,
                    limit=_MAX_RESPONSE,
                )
            except OSError as err:
                reason = err.strerror or type(err).__name__
                raise EngineError(f"Could not start the packaged ItsyTV engine: {reason}") from err
            try:
                response = await self._exchange("hello")
                if response.get("version") != _ENGINE_VERSION:
                    raise EngineError("Incompatible ItsyTV engine protocol")
            except (EngineError, asyncio.CancelledError):
                await self._stop()
                raise

    async def request(self, command: str, **fields: Any) -> dict[str, Any]:
        """Run one request. A timed-out command is never replayed."""
        async with self._lock:
            try:
                return await self._exchange(command, **fields)
            except EngineRejected:
                raise
            except (EngineError, asyncio.CancelledError):
                await self._stop()
                raise

    async def _exchange(self, command: str, **fields: Any) -> dict[str, Any]:
        process = self._process
        if process is None or process.returncode is not None:
            raise EngineError("ItsyTV engine is not running")
        assert process.stdin is not None and process.stdout is not None
        self._sequence += 1
        seq = self._sequence
        payload = json.dumps(
            {**fields, "id": seq, "command": command}, allow_nan=False, separators=(",", ":")
        ).encode()
        if len(payload) > 64 * 1024:
            raise EngineRejected("request_too_large")

        try:
            async with asyncio.timeout(_TIMEOUT):
                process.stdin.write(payload + b"\n")
                await process.stdin.drain()
                line = await process.stdout.readline()
        except (OSError, ValueError, TimeoutError) as err:
            raise EngineError("ItsyTV engine connection was interrupted") from err

        if not line:
            raise EngineError("ItsyTV engine exited")
        try:
            response = json.loads(line)
        except (UnicodeError, ValueError) as err:
            raise EngineError("Invalid response from the ItsyTV engine") from err
        if not isinstance(response, dict) or response.get("id") != seq:
            raise EngineError("Unmatched response from the ItsyTV engine")
        if isinstance(error := response.get("error"), str):
            raise EngineRejected(error)
        if not isinstance(result := response.get("result"), dict):
            raise EngineError("Invalid result from the ItsyTV engine")
        return result

    async def close(self) -> None:
        """Release all network sessions and the child process."""
        async with self._lock:
            await self._stop()

    async def _stop(self) -> None:
        process, self._process = self._process, None
        if process is None:
            return
        if process.stdin is not None:
            process.stdin.close()
        try:
            async with asyncio.timeout(2):
                await process.wait()
        except TimeoutError:
            try:
                process.kill()
            except ProcessLookupError:
                pass
            await process.wait()
