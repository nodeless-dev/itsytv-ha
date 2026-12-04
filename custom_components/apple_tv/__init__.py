"""Home Assistant integration for the bundled ItsyTV engine."""

from homeassistant.config_entries import ConfigEntry
from homeassistant.const import Platform
from homeassistant.core import HomeAssistant
from homeassistant.exceptions import ConfigEntryAuthFailed, ConfigEntryError
from homeassistant.helpers import config_validation as cv

from .const import DOMAIN
from .coordinator import AppleTVCoordinator
from .engine import EngineError, packaged_executable
from .migration import CompanionPairingRequired, IncompatibleEntry, NativeEntry
from .services import async_setup_services

CONFIG_SCHEMA = cv.config_entry_only_config_schema(DOMAIN)
PLATFORMS = [Platform.MEDIA_PLAYER, Platform.REMOTE, Platform.BINARY_SENSOR]


async def async_setup(hass: HomeAssistant, config: dict) -> bool:
    async_setup_services(hass)
    return True


async def async_setup_entry(hass: HomeAssistant, entry: ConfigEntry) -> bool:
    """Load the original entry and keep its entry ID and entity registrations."""
    try:
        native = NativeEntry.from_data(entry.unique_id, entry.data)
        await hass.async_add_executor_job(packaged_executable)
    except CompanionPairingRequired as err:
        raise ConfigEntryAuthFailed(str(err)) from err
    except (IncompatibleEntry, EngineError) as err:
        raise ConfigEntryError(str(err)) from err
    coordinator = AppleTVCoordinator(hass, entry, native)
    entry.runtime_data = coordinator
    entry.async_on_unload(coordinator.async_close)
    await coordinator.async_config_entry_first_refresh()
    await hass.config_entries.async_forward_entry_setups(entry, PLATFORMS)
    return True


async def async_unload_entry(hass: HomeAssistant, entry: ConfigEntry) -> bool:
    """Unload the platforms before releasing the process."""
    if not await hass.config_entries.async_unload_platforms(entry, PLATFORMS):
        return False
    await entry.runtime_data.async_close()
    return True
