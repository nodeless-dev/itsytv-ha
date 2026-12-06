"""Home Assistant integration for the bundled ItsyTV engine."""

from homeassistant.config_entries import ConfigEntry
from homeassistant.const import Platform
from homeassistant.core import HomeAssistant
from homeassistant.exceptions import ConfigEntryAuthFailed, ConfigEntryError
from homeassistant.helpers import config_validation as cv
from homeassistant.helpers import device_registry as dr

from .const import DOMAIN
from .coordinator import AppleTVCoordinator
from .discovery import async_discover
from .engine import EngineError, packaged_executable
from .migration import CompanionPairingRequired, IncompatibleEntry, NativeEntry, is_homepod, resolve_services
from .services import async_setup_services

CONFIG_SCHEMA = cv.config_entry_only_config_schema(DOMAIN)
PLATFORMS = [Platform.MEDIA_PLAYER, Platform.REMOTE, Platform.BINARY_SENSOR, Platform.SENSOR]


async def async_setup(hass: HomeAssistant, config: dict) -> bool:
    async_setup_services(hass)
    return True


async def async_setup_entry(hass: HomeAssistant, entry: ConfigEntry) -> bool:
    """Load the original entry and keep its entry ID and entity registrations."""
    try:
        native = NativeEntry.from_data(entry.unique_id, entry.data, require_companion=False)
        if not native.homepod and native.companion is None:
            device = dr.async_get(hass).async_get_device_by_identifier(
                (DOMAIN, native.unique_id), entry.entry_id
            )
            if not (device and (is_homepod(device.model) or is_homepod(device.model_id))):
                _, airplay = resolve_services(native, await async_discover(hass), require_identity=True)
                if airplay is None or not is_homepod(airplay.model):
                    raise CompanionPairingRequired("A permanent Companion pairing is required")
            native = NativeEntry.from_data(entry.unique_id, entry.data, homepod=True)
        if native.homepod and native.airplay is None:
            raise ConfigEntryAuthFailed("AirPlay pairing is required for this HomePod")
        await hass.async_add_executor_job(packaged_executable)
    except CompanionPairingRequired as err:
        raise ConfigEntryAuthFailed(str(err)) from err
    except (IncompatibleEntry, EngineError) as err:
        raise ConfigEntryError(str(err)) from err
    coordinator = AppleTVCoordinator(hass, entry, native)
    entry.runtime_data = coordinator
    entry.async_on_unload(coordinator.async_close)
    await coordinator.async_config_entry_first_refresh()
    platforms = [Platform.MEDIA_PLAYER] if native.homepod else PLATFORMS
    await hass.config_entries.async_forward_entry_setups(entry, platforms)
    return True


async def async_unload_entry(hass: HomeAssistant, entry: ConfigEntry) -> bool:
    """Unload the platforms before releasing the process."""
    platforms = [Platform.MEDIA_PLAYER] if entry.runtime_data.native.homepod else PLATFORMS
    if not await hass.config_entries.async_unload_platforms(entry, platforms):
        return False
    await entry.runtime_data.async_close()
    return True
