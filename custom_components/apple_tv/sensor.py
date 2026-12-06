"""Expose the activity reported by the Apple TV."""

from homeassistant.components.sensor import SensorDeviceClass, SensorEntity

from .entity import AppleTVEntity


async def async_setup_entry(hass, entry, async_add_entities) -> None:
    async_add_entities([AppleTVActivity(entry.runtime_data)])


class AppleTVActivity(AppleTVEntity, SensorEntity):
    _attr_device_class = SensorDeviceClass.ENUM
    _attr_options = ["idle", "home", "app", "media"]
    _attr_translation_key = "activity"

    @property
    def native_value(self) -> str | None:
        return self.coordinator.activity
