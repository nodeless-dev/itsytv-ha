"""Keep the original Apple TV keyboard actions and their argument contract."""

import probatio

from homeassistant.core import HomeAssistant, ServiceCall, callback
from homeassistant.helpers import config_validation as cv, service

from .const import DOMAIN


@callback
def async_setup_services(hass: HomeAssistant) -> None:
    def register(name: str, action: str) -> None:
        async def handler(call: ServiceCall) -> None:
            entry = service.async_get_config_entry(
                call.hass, DOMAIN, call.data["config_entry_id"]
            )
            fields = {"action": action}
            if "text" in call.data:
                fields["text"] = call.data["text"]
            await entry.runtime_data.async_execute("keyboard", **fields)

        schema = {probatio.Required("config_entry_id"): cv.string}
        if action != "clear":
            schema[probatio.Required("text")] = cv.string
        hass.services.async_register(DOMAIN, name, handler, schema=probatio.Schema(schema))

    register("set_keyboard_text", "set")
    register("append_keyboard_text", "append")
    register("clear_keyboard_text", "clear")
