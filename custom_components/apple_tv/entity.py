"""Registry identity for the native Apple TV entity platforms."""

from homeassistant.helpers.device_registry import DeviceInfo
from homeassistant.helpers.update_coordinator import CoordinatorEntity

from .const import DOMAIN
from .coordinator import AppleTVCoordinator


class AppleTVEntity(CoordinatorEntity[AppleTVCoordinator]):
    _attr_has_entity_name = True
    _attr_name = None

    def __init__(self, coordinator: AppleTVCoordinator) -> None:
        super().__init__(coordinator)
        entry = coordinator.native
        # The official integration uses this same unique ID on all three platforms.
        self._attr_unique_id = entry.unique_id
        self._attr_device_info = DeviceInfo(
            identifiers={(DOMAIN, entry.unique_id)},
            manufacturer="Apple",
            name=entry.name,
        )
