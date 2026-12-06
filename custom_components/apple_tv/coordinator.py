"""Track the local engine and reconnect after actual connection loss."""

import asyncio
from datetime import timedelta
import logging
from typing import Any

from homeassistant.config_entries import ConfigEntry
from homeassistant.core import HomeAssistant
from homeassistant.exceptions import HomeAssistantError
from homeassistant.helpers.update_coordinator import DataUpdateCoordinator, UpdateFailed

from .const import CONF_START_OFF, HID, MEDIA
from .discovery import async_discover
from .engine import Engine, EngineError, EngineRejected
from .migration import NativeEntry, connection_parameters

_LOGGER = logging.getLogger(__name__)
_DISCONNECTED = {"companion": "disconnected", "mrp": False}
_STANDBY_GRACE_SECONDS = 300


class AppleTVCoordinator(DataUpdateCoordinator[dict[str, Any]]):
    """Own one engine and preserve the original config entry."""

    def __init__(self, hass: HomeAssistant, entry: ConfigEntry, native: NativeEntry) -> None:
        super().__init__(
            hass,
            _LOGGER,
            name=entry.title,
            config_entry=entry,
            update_interval=timedelta(seconds=2),
            always_update=False,
        )
        self.native = native
        self.enabled = not entry.options.get(CONF_START_OFF, False)
        self.engine = Engine()
        self._lock = asyncio.Lock()
        self._connection_started: float | None = None
        self._connected_since: float | None = None
        self._reconnect_at = 0.0
        self._failures = 0
        self._airplay_retry_after = 0.0
        self._closing = False
        self._standby_until = 0.0

    @property
    def connected(self) -> bool:
        return bool(self.data and self._is_connected(self.data))

    @property
    def activity(self) -> str | None:
        data = self.data or {}
        power = data.get("power")
        if not self.enabled or power == "asleep":
            return "idle"
        if not self.connected:
            return None
        if data.get("active_app") == "com.apple.PineBoard":
            return "home"
        if data.get("playing"):
            return "media"
        if data.get("active_app"):
            return "app"
        if data.get("mrp") or power == "awake":
            return "idle"
        return None

    def _is_connected(self, state: dict[str, Any]) -> bool:
        return bool(state.get("mrp")) if self.native.homepod else state.get("companion") == "connected"

    async def _async_update_data(self) -> dict[str, Any]:
        async with self._lock:
            if not self.enabled or self._closing:
                return _DISCONNECTED
            try:
                return await self._refresh()
            except EngineError as err:
                self._delay_retry()
                raise UpdateFailed(str(err)) from err

    async def _refresh(self) -> dict[str, Any]:
        now = self.hass.loop.time()
        if self._connection_started is None:
            if now < self._reconnect_at:
                return self._disconnected_state()
            return await self._connect()
        state = self._with_reported_power(await self.engine.request("status"))
        if self._is_connected(state):
            if self._connected_since is None:
                self._connected_since = now
            elif now - self._connected_since > 120:
                self._failures = 0
            if state.get("mrp"):
                self._airplay_retry_after = now + 30
            elif (
                self.native.airplay and state.get("power") != "asleep"
                and now >= self._airplay_retry_after
            ):
                self._airplay_retry_after = now + 30
                params = connection_parameters(self.native, await async_discover(self.hass))
                if params and params.get("airPlay"):
                    try:
                        return self._with_reported_power(await self.engine.request("reopen_airplay", **{
                            key: params[key] for key in ("airPlay", "airPlayHost", "airPlayPort")
                        }))
                    except EngineRejected:
                        return state
            return state
        if (state["companion"] == "connecting" or state.get("mrp_connecting")) and now - self._connection_started < 15:
            return state
        await self.engine.close()
        self._delay_retry()
        return self._disconnected_state()

    def _with_reported_power(self, state: dict[str, Any]) -> dict[str, Any]:
        now = self.hass.loop.time()
        power = state.get("power")
        if power == "asleep":
            self._standby_until = now + _STANDBY_GRACE_SECONDS
        elif power == "awake" or (state.get("playing") or {}).get("playing"):
            self._standby_until = 0.0
        elif now < self._standby_until:
            return {**state, "power": "asleep"}
        return state

    def _disconnected_state(self) -> dict[str, Any]:
        return self._with_reported_power(_DISCONNECTED)

    async def _connect(self) -> dict[str, Any]:
        services = await async_discover(self.hass)
        params = connection_parameters(self.native, services)
        if params is None:
            self._delay_retry()
            return self._disconnected_state()
        await self.engine.start()
        self._connection_started = self.hass.loop.time()
        self._airplay_retry_after = self._connection_started + 30
        state = await self.engine.request("connect_airplay" if self.native.homepod else "connect", **params)
        return self._with_reported_power(state)

    def _delay_retry(self) -> None:
        self._connection_started = self._connected_since = None
        self._failures = min(self._failures + 1, 5)
        self._reconnect_at = self.hass.loop.time() + min(15 * 2 ** (self._failures - 1), 240)

    async def async_enable(self) -> None:
        self.enabled = True
        self._reconnect_at = 0
        await self.async_request_refresh()

    async def async_wake(self) -> None:
        self._standby_until = 0.0
        await self.async_enable()
        await self.async_remote_command("wakeup")

    async def _async_wait_for_connection(self) -> None:
        deadline = self.hass.loop.time() + 16
        async with self._lock:
            try:
                while not self.connected:
                    if not self.enabled or self._closing:
                        raise HomeAssistantError("Apple TV remote is disabled")
                    state = await self._refresh()
                    self.async_set_updated_data(state)
                    if self.connected or state.get("companion") != "connecting":
                        break
                    if self.hass.loop.time() >= deadline:
                        break
                    await asyncio.sleep(0.25)
            except EngineError as err:
                self._delay_retry()
                raise HomeAssistantError("Could not connect to the Apple TV") from err

    async def async_disable(self) -> None:
        async with self._lock:
            self.enabled = False
            self._connection_started = self._connected_since = None
            self._reconnect_at = 0
            self._failures = 0
            await self.engine.close()
        self.async_set_updated_data(_DISCONNECTED)

    async def async_close(self) -> None:
        self._closing = True
        await self.async_disable()

    async def async_execute(self, command: str, /, **fields: Any) -> dict[str, Any]:
        async with self._lock:
            if not self.connected or self._closing:
                raise HomeAssistantError("Apple TV is not connected")
            try:
                return await self.engine.request(command, **fields)
            except EngineRejected as err:
                raise HomeAssistantError(f"Apple TV command rejected ({err})") from err
            except EngineError as err:
                self._delay_retry()
                self.async_set_update_error(UpdateFailed(str(err)))
                raise HomeAssistantError("Apple TV connection interrupted") from err

    async def async_remote_command(self, command: str, hold: bool = False) -> None:
        if command in {"wakeup", "turn_on"}:
            self._standby_until = 0.0
        if not self.connected and self.enabled and not self.native.homepod:
            # A command can arrive while a restart or reconnect is still in progress.
            await self._async_wait_for_connection()
        if command == "play_pause" and self.native.homepod:
            await self.async_execute("media", media="togglePlayPause")
        elif command in HID:
            await self.async_execute("button", button=HID[command], action="hold" if hold else "click")
        elif command in MEDIA:
            await self.async_execute("media", media=MEDIA[command])
        else:
            raise HomeAssistantError(f"Unsupported Apple TV remote command: {command}")
