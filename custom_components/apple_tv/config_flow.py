"""Pair Apple TV through ItsyTV and retain the original HA entry format."""

import asyncio
import base64
from collections.abc import Mapping

import probatio

from homeassistant import config_entries
from homeassistant.const import CONF_NAME
from homeassistant.core import callback
from homeassistant.helpers import config_validation as cv

from .const import CONF_START_OFF, DOMAIN
from .discovery import async_discover
from .engine import Engine, EngineError
from .migration import (
    AIRPLAY,
    AIRPLAY_CREDENTIALS,
    COMPANION,
    COMPANION_CREDENTIALS,
    IncompatibleEntry,
    NativeEntry,
    TRANSIENT_AIRPLAY,
    is_homepod,
    normalize_identifier,
    permanent_pairing,
    resolve_services,
)


class AppleTVConfigFlow(config_entries.ConfigFlow, domain=DOMAIN):
    VERSION = 1

    def __init__(self) -> None:
        self._engine: Engine | None = None
        self._data: dict = {}
        self._previous_entry: config_entries.ConfigEntry | None = None
        self._airplay_endpoint: tuple[str, int] | None = None
        self._pairing_timer: asyncio.TimerHandle | None = None

    @staticmethod
    def async_get_options_flow(config_entry):
        return AppleTVOptionsFlow()

    async def async_step_user(self, user_input=None):
        errors = {}
        if user_input:
            name_or_address = user_input["device_input"].strip()
            options = await async_discover(self.hass)
            homepods = [
                service for service in options
                if service.protocol == AIRPLAY and service.identifier and is_homepod(service.model)
                and (name_or_address in service.addresses
                     or (service.name or "").casefold() == name_or_address.casefold())
            ]
            if len(homepods) == 1:
                homepod = homepods[0]
                identity = homepod.identifier
                await self.async_set_unique_id(identity)
                self._abort_if_unique_id_configured()
                for existing in self._async_current_entries(include_ignore=False):
                    native_ids = existing.data.get("identifiers") or (existing.unique_id,)
                    if any(isinstance(value, str) and normalize_identifier(value) == normalize_identifier(identity)
                           for value in native_ids):
                        return self.async_abort(reason="already_configured")
                self._data = {
                    CONF_NAME: homepod.name or name_or_address,
                    "address": homepod.host(name_or_address),
                    "identifiers": [identity],
                    "homepod": True,
                    "credentials": {AIRPLAY_CREDENTIALS: TRANSIENT_AIRPLAY},
                }
                return self._finish()
            matches = [
                service for service in options if service.protocol == COMPANION
                and (
                    name_or_address in service.addresses
                    or (service.name or "").casefold() == name_or_address.casefold()
                )
            ]
            if len(matches) == 1:
                companion = matches[0]
                address = companion.host(name_or_address)
                airplay_services = [
                    device for device in options if device.protocol == AIRPLAY
                    and set(companion.addresses).intersection(device.addresses)
                ]
                if len(airplay_services) != 1:
                    return self.async_abort(reason="airplay_not_found")
                airplay = airplay_services[0]
                self._airplay_endpoint = (airplay.host(address), airplay.port)
                airplay_ids = {airplay.identifier} if airplay.identifier else set()
                identifiers = airplay_ids | ({companion.identifier} if companion.identifier else set())
                identity = next(iter(airplay_ids)) if len(airplay_ids) == 1 else companion.identifier
                if identity:
                    await self.async_set_unique_id(identity)
                    for existing in self._async_current_entries(include_ignore=False):
                        if identifiers.intersection(existing.data.get("identifiers") or (existing.unique_id,)):
                            return self.async_abort(reason="already_configured")
                    self._abort_if_unique_id_configured()
                    self._data = {
                        CONF_NAME: companion.name or name_or_address,
                        "address": address,
                        "identifiers": sorted(identifiers),
                        "credentials": {},
                    }
                    return await self._begin_pairing({
                        "id": identity, "name": self._data[CONF_NAME], "host": address,
                        "port": companion.port, "modelName": companion.model,
                    })
            errors["base"] = "device_not_found"
        return self.async_show_form(
            step_id="user",
            data_schema=probatio.Schema({probatio.Required("device_input"): cv.string}),
            errors=errors,
        )

    async def async_step_reconfigure(self, user_input=None):
        """Refresh only AirPlay when the existing Companion pairing is usable."""
        return await self._restore_entry("reconfigure", self._get_reconfigure_entry(), user_input)

    async def async_step_reauth(self, entry_data):
        """Recover the existing Companion pairing before selecting AirPlay."""
        return await self.async_step_reauth_confirm()

    async def async_step_reauth_confirm(self, user_input=None):
        return await self._restore_entry("reauth_confirm", self._get_reauth_entry(), user_input)

    async def _restore_entry(self, step_id, entry, user_input):
        if user_input is None:
            return self.async_show_form(step_id=step_id)
        try:
            native = NativeEntry.from_data(entry.unique_id, entry.data, require_companion=False)
        except IncompatibleEntry:
            return self.async_abort(reason="device_not_found")
        await self.async_set_unique_id(native.unique_id)
        companion, airplay = resolve_services(
            native, await async_discover(self.hass), require_identity=True
        )
        if native.homepod or (airplay is not None and is_homepod(airplay.model)):
            if airplay is None:
                return self.async_abort(reason="airplay_not_found")
            credentials = entry.data.get("credentials")
            self._data = {
                **entry.data,
                "homepod": True,
                "credentials": dict(credentials) if isinstance(credentials, Mapping) else {},
            }
            self._previous_entry = entry
            self._airplay_endpoint = (airplay.host(native.address), airplay.port)
            return await self._begin_airplay()
        needs_companion = step_id == "reauth_confirm" or native.companion is None
        needs_airplay = step_id == "reconfigure" or native.airplay is None
        if needs_companion and companion is None:
            return self.async_abort(reason="device_not_found")
        if needs_airplay and airplay is None:
            return self.async_abort(reason="airplay_not_found")

        credentials = entry.data.get("credentials")
        self._data = {
            **entry.data,
            "credentials": dict(credentials) if isinstance(credentials, Mapping) else {},
        }
        self._previous_entry = entry
        if needs_airplay and airplay is not None:
            self._airplay_endpoint = (airplay.host(native.address), airplay.port)
        if needs_companion and companion is not None:
            self._data["address"] = companion.host(native.address)
            return await self._begin_pairing({
                "id": native.unique_id, "name": native.name, "host": self._data["address"],
                "port": companion.port, "modelName": companion.model,
            })
        return await self._begin_airplay()

    async def _begin_pairing(self, device: dict):
        self._engine = Engine()
        try:
            await self._engine.start()
            await self._engine.request("connect", device=device)
            await self._wait_for("pairing")
        except asyncio.CancelledError:
            await self._close_pairing()
            raise
        except EngineError:
            await self._close_pairing()
            return self.async_abort(reason="cannot_connect")
        self._start_pairing_timer()
        return await self.async_step_pin()

    async def async_step_pin(self, user_input=None):
        errors = {}
        if user_input:
            pin = user_input["pin"]
            if len(pin) != 4 or not pin.isascii() or not pin.isdigit():
                errors["pin"] = "invalid_pin"
            elif self._engine is None:
                return self.async_abort(reason="cannot_connect")
            else:
                try:
                    await self._engine.request("pin", pin=pin)
                    await self._wait_for("connected")
                    credentials = await self._engine.request("paired_credentials")
                    self._data["credentials"][COMPANION_CREDENTIALS] = _encode_pairing(credentials)
                except (EngineError, KeyError, ValueError):
                    await self._close_pairing()
                    return self.async_abort(reason="cannot_pair")
                except asyncio.CancelledError:
                    await self._close_pairing()
                    raise
                if self._airplay_endpoint is None:
                    await self._close_pairing()
                    return self._finish()
                return await self._begin_airplay()
        return self.async_show_form(
            step_id="pin",
            data_schema=probatio.Schema({probatio.Required("pin"): cv.string}),
            errors=errors,
        )

    async def _begin_airplay(self):
        assert self._airplay_endpoint is not None
        host, port = self._airplay_endpoint
        if self._pairing_timer:
            self._pairing_timer.cancel()
            self._pairing_timer = None
        try:
            if self._engine is None:
                self._engine = Engine()
                await self._engine.start()
            else:
                await self._engine.request("disconnect")
            await self._engine.request("airplay_pair_begin", airPlayHost=host, airPlayPort=port)
        except asyncio.CancelledError:
            await self._close_pairing()
            raise
        except EngineError:
            await self._close_pairing()
            return self.async_abort(reason="cannot_pair_airplay")
        self._start_pairing_timer()
        return await self.async_step_airplay_pin()

    async def async_step_airplay_pin(self, user_input=None):
        errors = {}
        if user_input:
            pin = user_input["pin"]
            if len(pin) != 4 or not pin.isascii() or not pin.isdigit():
                errors["pin"] = "invalid_pin"
            elif self._engine is None:
                return self.async_abort(reason="cannot_pair_airplay")
            else:
                try:
                    credentials = await self._engine.request("airplay_pair_finish", pin=pin)
                    self._data["credentials"][AIRPLAY_CREDENTIALS] = _encode_pairing(credentials)
                except (EngineError, KeyError, ValueError):
                    return self.async_abort(reason="cannot_pair_airplay")
                finally:
                    await self._close_pairing()
                return self._finish()
        return self.async_show_form(
            step_id="airplay_pin",
            data_schema=probatio.Schema({probatio.Required("pin"): cv.string}),
            errors=errors,
        )

    def _finish(self):
        if self._previous_entry is not None:
            return self.async_update_reload_and_abort(self._previous_entry, data=self._data)
        return self.async_create_entry(title=self._data[CONF_NAME], data=self._data)

    @callback
    def _start_pairing_timer(self) -> None:
        self._pairing_timer = self.hass.loop.call_later(90, self._schedule_pairing_cleanup)

    @callback
    def _schedule_pairing_cleanup(self) -> None:
        if self._engine is not None:
            self.hass.async_create_task(self._close_pairing())

    @callback
    def async_remove(self) -> None:
        self._schedule_pairing_cleanup()

    async def _wait_for(self, expected: str) -> None:
        assert self._engine
        deadline = self.hass.loop.time() + 10
        while self.hass.loop.time() < deadline:
            status = (await self._engine.request("status")).get("companion")
            if status == expected:
                return
            if status in {"error", "disconnected"}:
                break
            await asyncio.sleep(0.25)
        raise EngineError("Apple TV pairing did not finish")

    async def _close_pairing(self) -> None:
        if timer := self._pairing_timer:
            timer.cancel()
            self._pairing_timer = None
        engine, self._engine = self._engine, None
        if engine:
            await engine.close()


class AppleTVOptionsFlow(config_entries.OptionsFlowWithReload):
    async def async_step_init(self, user_input=None):
        if user_input is not None:
            return self.async_create_entry(data=user_input)
        return self.async_show_form(
            step_id="init",
            data_schema=probatio.Schema({
                probatio.Required(
                    CONF_START_OFF, default=self.config_entry.options.get(CONF_START_OFF, False)
                ): bool,
            }),
        )


def _encode_pairing(credentials: dict) -> str:
    encoded = ":".join((
        base64.b64decode(credentials["serverLTPK"], validate=True).hex(),
        base64.b64decode(credentials["clientLTSK"], validate=True).hex(),
        credentials["serverID"].encode().hex(),
        credentials["clientID"].encode().hex(),
    ))

    if permanent_pairing(encoded) is None:
        raise ValueError("Invalid pairing returned by the engine")
    return encoded
