"""Expose the ItsyTV remote through the native remote entity."""

import asyncio
from collections.abc import Iterable
from typing import Any

from homeassistant.components.remote import (
    ATTR_DELAY_SECS,
    ATTR_HOLD_SECS,
    ATTR_NUM_REPEATS,
    DEFAULT_DELAY_SECS,
    DEFAULT_HOLD_SECS,
    RemoteEntity,
)

from .entity import AppleTVEntity

PARALLEL_UPDATES = 0


async def async_setup_entry(hass, entry, async_add_entities) -> None:
    async_add_entities([AppleTVRemote(entry.runtime_data)])


class AppleTVRemote(AppleTVEntity, RemoteEntity):
    @property
    def is_on(self) -> bool | None:
        data = self.coordinator.data or {}
        power = data.get("power")
        if not self.coordinator.enabled or power == "asleep":
            return False
        if power == "awake" or self.coordinator.activity in {"home", "app", "media"}:
            return True
        return None

    async def async_turn_on(self, **kwargs: Any) -> None:
        await self.coordinator.async_wake()

    async def async_turn_off(self, **kwargs: Any) -> None:
        if self.is_on is not False:
            await self.coordinator.async_remote_command("suspend")

    async def async_send_command(self, command: Iterable[str], **kwargs: Any) -> None:
        commands = tuple(command)
        repeats = kwargs.get(ATTR_NUM_REPEATS, 1)
        delay = kwargs.get(ATTR_DELAY_SECS, DEFAULT_DELAY_SECS)
        hold = kwargs.get(ATTR_HOLD_SECS, DEFAULT_HOLD_SECS) >= 1
        for repeat in range(repeats):
            for index, name in enumerate(commands):
                await self.coordinator.async_remote_command(name, hold)
                if delay and (index + 1 < len(commands) or repeat + 1 < repeats):
                    await asyncio.sleep(delay)
