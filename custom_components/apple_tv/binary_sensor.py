"""Preserve the existing Apple TV keyboard-focus binary sensor."""

from homeassistant.components.binary_sensor import BinarySensorEntity

from .entity import AppleTVEntity


async def async_setup_entry(hass, entry, async_add_entities) -> None:
    async_add_entities([AppleTVKeyboardFocused(entry.runtime_data)])


class AppleTVKeyboardFocused(AppleTVEntity, BinarySensorEntity):
    _attr_translation_key = "keyboard_focused"

    @property
    def available(self) -> bool:
        return super().available and self.coordinator.connected

    @property
    def is_on(self) -> bool | None:
        return self.coordinator.data.get("keyboard_focused")
