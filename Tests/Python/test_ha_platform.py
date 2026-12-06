"""Load existing Apple TV registry rows through Home Assistant Core 2026.12."""

import base64
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from types import MappingProxyType
import unittest
from unittest.mock import AsyncMock, patch

from homeassistant import auth, loader
from homeassistant.bootstrap import async_load_base_functionality
from homeassistant.components.media_player import MediaPlayerEntityFeature
from homeassistant.config_entries import ConfigEntries, ConfigEntry, ConfigEntryState
from homeassistant.core import HomeAssistant
from homeassistant.data_entry_flow import FlowResultType
from homeassistant.helpers import device_registry, entity_registry

from custom_components.apple_tv.media_player import _apple_artwork_url
from custom_components.apple_tv.migration import AIRPLAY, COMPANION, Service


class TestExistingEntry(unittest.IsolatedAsyncioTestCase):
    def test_artwork_urls_only_allow_apple_image_hosts(self):
        self.assertEqual(
            str(_apple_artwork_url("https://is1-ssl.mzstatic.com/image/{w}x{h}{c}.{f}")),
            "https://is1-ssl.mzstatic.com/image/600x600bb.png",
        )
        for url in (
            "http://is1-ssl.mzstatic.com/image.png", "https://mzstatic.com.example.org/image.png",
            "https://user@is1-ssl.mzstatic.com/image.png", "https://is1-ssl.mzstatic.com:444/image.png",
            "https://127.0.0.1/image.png", "file:///image.png",
        ):
            with self.subTest(url=url):
                self.assertIsNone(_apple_artwork_url(url))

    async def test_native_override_reuses_entry_and_entity_ids(self):
        with TemporaryDirectory() as config:
            components = Path(os.environ["ITSYTV_TEST_COMPONENTS"]) if "ITSYTV_TEST_COMPONENTS" in os.environ else (
                Path(__file__).resolve().parents[2] / "custom_components"
            )
            (Path(config) / "custom_components").symlink_to(
                components, target_is_directory=True,
            )
            hass = HomeAssistant(config)
            loader.async_setup(hass)
            hass.config_entries = ConfigEntries(hass, {})
            self.assertTrue(await async_load_base_functionality(hass))
            hass.auth = await auth.auth_manager_from_config(hass, [], [])
            entry = ConfigEntry(
                data={
                    "name": "Salon",
                    "address": "192.0.2.1",
                    "credentials": {"4": f"{'11' * 32}:{'22' * 32}:5456:434C"},
                },
                discovery_keys=MappingProxyType({}),
                domain="apple_tv",
                minor_version=1,
                options={"start_off": True},
                source="user",
                subentries_data=(),
                title="Salon",
                unique_id="apple-tv-from-native",
                version=1,
            )
            with patch.object(hass.config_entries, "async_setup", AsyncMock(return_value=True)):
                await hass.config_entries.async_add(entry)
            registry = entity_registry.async_get(hass)
            device = device_registry.async_get(hass).async_get_or_create(
                config_entry_id=entry.entry_id,
                identifiers={("apple_tv", entry.unique_id)},
                name="Salon",
            )
            expected = {}
            for platform in ("media_player", "remote", "binary_sensor"):
                row = registry.async_get_or_create(
                    platform,
                    "apple_tv",
                    entry.unique_id,
                    suggested_object_id=f"{platform}_renomme",
                    config_entry=entry,
                    device_id=device.id,
                )
                expected[platform] = row.entity_id
            try:
                with patch("custom_components.apple_tv.packaged_executable"):
                    await hass.config_entries.async_setup(entry.entry_id)
                await hass.async_block_till_done()
                self.assertEqual(entry.state, ConfigEntryState.LOADED)
                for platform, entity_id in expected.items():
                    self.assertIsNotNone(hass.states.get(entity_id))
                    self.assertEqual(registry.async_get(entity_id).device_id, device.id)
                    self.assertEqual(
                        registry.async_get_entity_id(platform, "apple_tv", entry.unique_id),
                        entity_id,
                    )
                self.assertTrue(hass.services.has_service("apple_tv", "set_keyboard_text"))
                activity_sensor = registry.async_get_entity_id("sensor", "apple_tv", entry.unique_id)
                self.assertIsNotNone(activity_sensor)
                coordinator = entry.runtime_data
                coordinator._with_reported_power({"power": "asleep"})
                coordinator.async_set_updated_data(coordinator._disconnected_state())
                await hass.async_block_till_done()
                self.assertEqual(hass.states.get(expected["media_player"]).state, "off")
                self.assertEqual(hass.states.get(expected["remote"]).state, "off")
                self.assertEqual(registry.async_get(expected["binary_sensor"]).entity_category, "diagnostic")
                coordinator._with_reported_power({"power": "awake"})
                self.assertNotIn("power", coordinator._disconnected_state())
                coordinator.enabled = True
                coordinator.async_set_updated_data({
                    "companion": "connected", "mrp": True, "power": "awake",
                    "active_app": "org.example.television", "active_app_name": "Example TV",
                })
                await hass.async_block_till_done()
                open_app = hass.states.get(expected["media_player"])
                self.assertEqual(open_app.state, "on")
                self.assertEqual(open_app.attributes["app_name"], "Example TV")
                self.assertEqual(open_app.attributes["activity"], "app")
                self.assertEqual(hass.states.get(activity_sensor).state, "app")
                self.assertEqual(hass.states.get(expected["remote"]).state, "on")
                for bundle, activity in (("com.apple.PineBoard", "home"), (None, "idle")):
                    coordinator.async_set_updated_data({
                        "companion": "connected", "mrp": True, "power": "awake", "active_app": bundle,
                    })
                    await hass.async_block_till_done()
                    self.assertEqual(hass.states.get(expected["media_player"]).attributes["activity"], activity)
                    self.assertEqual(hass.states.get(activity_sensor).state, activity)
                coordinator.async_set_updated_data({
                    "companion": "connected",
                    "mrp": True,
                    "commands": ["play", "pause", "nextTrack"],
                    "playing": {"playing": True, "title": "Exemple"},
                    "apps": [{"name": "Music", "id": "com.apple.Music"}],
                    "active_app": "com.apple.Music",
                    "keyboard_focused": True,
                })
                await hass.async_block_till_done()
                state = hass.states.get(expected["media_player"])
                self.assertEqual(state.state, "playing")
                self.assertEqual(state.attributes["activity"], "media")
                self.assertEqual(hass.states.get(activity_sensor).state, "media")
                self.assertEqual(state.attributes["media_title"], "Exemple")
                self.assertEqual(state.attributes["source"], "Music")
                self.assertTrue(state.attributes["supported_features"] & MediaPlayerEntityFeature.PAUSE)
                with (
                    patch.object(
                        coordinator.engine, "request", AsyncMock(return_value=coordinator.data)
                    ) as command,
                    patch.object(coordinator.engine, "start", AsyncMock()),
                    patch(
                        "custom_components.apple_tv.coordinator.async_discover",
                        AsyncMock(return_value=[]),
                    ) as discover,
                ):
                    await hass.services.async_call(
                        "media_player", "media_pause",
                        {"entity_id": expected["media_player"]}, blocking=True,
                    )
                    command.assert_awaited_once_with("media", media="pause")
                    await coordinator.async_refresh()
                    await coordinator.async_refresh()
                    self.assertTrue(coordinator.last_update_success)
                    discover.assert_awaited_once()
                    discover.return_value = [
                        Service(COMPANION, entry.unique_id, ("192.0.2.1",), 49152)
                    ]
                    command.reset_mock()
                    await hass.services.async_call(
                        "media_player", "turn_on",
                        {"entity_id": expected["media_player"]}, blocking=True,
                    )
                    command.assert_awaited_with("button", button=13, action="click")
                    command.reset_mock()
                    await hass.services.async_call(
                        "media_player", "turn_off",
                        {"entity_id": expected["media_player"]}, blocking=True,
                    )
                    command.assert_awaited_once_with("button", button=12, action="click")
                    command.reset_mock()
                    await hass.services.async_call(
                        "remote", "turn_off", {"entity_id": expected["remote"]}, blocking=True,
                    )
                    command.assert_awaited_once_with("button", button=12, action="click")
                    command.reset_mock()
                    await hass.services.async_call(
                        "remote", "send_command",
                        {"entity_id": expected["remote"], "command": "select", "hold_secs": 1},
                        blocking=True,
                    )
                    command.assert_awaited_once_with("button", button=6, action="hold")
                    command.reset_mock()
                    connected = coordinator.data
                    coordinator.async_set_updated_data({"companion": "connecting", "mrp": False})
                    command.side_effect = [connected, {}]
                    await hass.services.async_call(
                        "remote", "send_command",
                        {"entity_id": expected["remote"], "command": "suspend"}, blocking=True,
                    )
                    self.assertEqual(command.await_count, 2)
                    command.assert_any_await("status")
                    command.assert_awaited_with("button", button=12, action="click")

                companion_pairing = entry.data["credentials"]["4"]
                old_entry_id = entry.entry_id
                apple_tv = Service(AIRPLAY, entry.unique_id, ("192.0.2.2",), 7001)
                new_pairing = {
                    "serverLTPK": base64.b64encode(b"\x33" * 32).decode(),
                    "clientLTSK": base64.b64encode(b"\x44" * 32).decode(),
                    "serverID": "TV",
                    "clientID": "Client",
                }
                with (
                    patch("custom_components.apple_tv.packaged_executable"),
                    patch(
                        "custom_components.apple_tv.config_flow.async_discover",
                        AsyncMock(return_value=[apple_tv]),
                    ),
                    patch("custom_components.apple_tv.config_flow.Engine") as engine_class,
                ):
                    engine = engine_class.return_value
                    engine.start = AsyncMock()
                    engine.close = AsyncMock()
                    engine.request = AsyncMock(side_effect=[{}, new_pairing])
                    form = await hass.config_entries.flow.async_init(
                        "apple_tv", context={"source": "reconfigure", "entry_id": entry.entry_id}
                    )
                    self.assertEqual(form["step_id"], "reconfigure")
                    form = await hass.config_entries.flow.async_configure(form["flow_id"], {})
                    self.assertEqual(form["step_id"], "airplay_pin")
                    result = await hass.config_entries.flow.async_configure(form["flow_id"], {"pin": "0001"})
                    self.assertEqual(result["type"], FlowResultType.ABORT)
                    self.assertEqual(result["reason"], "reconfigure_successful")
                    await hass.async_block_till_done()
                    engine.request.assert_any_await(
                        "airplay_pair_begin", airPlayHost="192.0.2.2", airPlayPort=7001
                    )
                self.assertEqual(entry.entry_id, old_entry_id)
                self.assertEqual(entry.data["credentials"]["4"], companion_pairing)
                self.assertTrue(entry.data["credentials"]["3"].startswith("33" * 32))
                self.assertEqual(entry.state, ConfigEntryState.LOADED)
                for platform, entity_id in expected.items():
                    self.assertEqual(
                        registry.async_get_entity_id(platform, "apple_tv", entry.unique_id),
                        entity_id,
                    )

                homepod = ConfigEntry(
                    data={"name": "Enceinte", "address": "192.0.2.3", "credentials": {}},
                    discovery_keys=MappingProxyType({}), domain="apple_tv", minor_version=1,
                    options={}, source="zeroconf", subentries_data=(), title="Enceinte",
                    unique_id="AA:00:00:00:00:03", version=1,
                )
                endpoint = Service(AIRPLAY, homepod.unique_id, ("192.0.2.3",), 7000, "AudioAccessory5,1")
                with patch.object(hass.config_entries, "async_setup", AsyncMock(return_value=True)):
                    await hass.config_entries.async_add(homepod)
                with (
                    patch("custom_components.apple_tv.packaged_executable"),
                    patch("custom_components.apple_tv.async_discover", AsyncMock(return_value=[endpoint])),
                    patch("custom_components.apple_tv.coordinator.async_discover", AsyncMock(return_value=[endpoint])),
                    patch("custom_components.apple_tv.coordinator.Engine") as engine_class,
                ):
                    engine = engine_class.return_value
                    engine.start = AsyncMock()
                    engine.close = AsyncMock()
                    engine.request = AsyncMock(return_value={
                        "companion": "disconnected", "mrp": True, "commands": ["play", "pause"],
                        "playing": {"playing": True, "title": "Musique", "artist": "Artiste", "content_type": "music", "artwork": "picture"},
                    })
                    try:
                        await hass.config_entries.async_setup(homepod.entry_id)
                        await hass.async_block_till_done()
                        self.assertEqual(homepod.state, ConfigEntryState.LOADED)
                        self.assertEqual(engine.request.await_args.args, ("connect_airplay",))
                        player = registry.async_get_entity_id("media_player", "apple_tv", homepod.unique_id)
                        self.assertEqual(hass.states.get(player).attributes["media_title"], "Musique")
                        self.assertEqual(hass.states.get(player).attributes["media_artist"], "Artiste")
                        self.assertEqual(hass.states.get(player).attributes["media_content_type"], "music")
                        self.assertIn("/api/media_player_proxy/", hass.states.get(player).attributes["entity_picture"])
                        self.assertEqual(hass.states.get(player).attributes["device_class"], "speaker")
                        self.assertIsNone(registry.async_get_entity_id("remote", "apple_tv", homepod.unique_id))
                        self.assertIsNone(registry.async_get_entity_id("sensor", "apple_tv", homepod.unique_id))
                    finally:
                        if homepod.state is ConfigEntryState.LOADED:
                            await hass.config_entries.async_unload(homepod.entry_id)
            finally:
                if entry.state is ConfigEntryState.LOADED:
                    await hass.config_entries.async_unload(entry.entry_id)
                await hass.async_stop(force=True)
