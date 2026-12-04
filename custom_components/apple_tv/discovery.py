"""Resolve ItsyTV endpoints through Home Assistant's shared mDNS instance."""

import asyncio

from zeroconf import ServiceStateChange, Zeroconf
from zeroconf.asyncio import AsyncServiceBrowser, AsyncServiceInfo

from homeassistant.components import zeroconf
from homeassistant.core import HomeAssistant

from .migration import AIRPLAY, COMPANION, Service


async def async_discover(hass: HomeAssistant) -> list[Service]:
    """Collect both service records without opening connections to Apple TVs."""
    instance = (await zeroconf.async_get_async_instance(hass)).zeroconf
    lookups: dict[tuple[str, str], asyncio.Task[Service | None]] = {}

    def on_change(
        zeroconf: Zeroconf,
        service_type: str,
        name: str,
        state_change: ServiceStateChange,
    ) -> None:
        key = (service_type, name)
        if state_change is ServiceStateChange.Removed:
            if task := lookups.pop(key, None):
                task.cancel()
            return
        if key not in lookups:
            lookups[key] = asyncio.create_task(_resolve(zeroconf, service_type, name))

    browser = AsyncServiceBrowser(instance, [COMPANION, AIRPLAY], handlers=[on_change])
    try:
        await asyncio.sleep(2)
        await browser.async_cancel()
        records = await asyncio.gather(*lookups.values())
    finally:
        if not browser.done:
            await browser.async_cancel()
        for task in lookups.values():
            task.cancel()
        await asyncio.gather(*lookups.values(), return_exceptions=True)
    return [record for record in records if record is not None]


async def _resolve(zc: Zeroconf, protocol: str, name: str) -> Service | None:
    info = AsyncServiceInfo(protocol, name)
    if not await info.async_request(zc, 1500) or not info.port:
        return None
    addresses = tuple(info.parsed_scoped_addresses())
    if not addresses:
        return None
    properties = {key.casefold(): value for key, value in info.decoded_properties.items()}
    identifier = properties.get("rpmrtid" if protocol == COMPANION else "deviceid")
    model = properties.get("rpmd" if protocol == COMPANION else "model")
    return Service(protocol, identifier, addresses, info.port, model, info.get_name())
