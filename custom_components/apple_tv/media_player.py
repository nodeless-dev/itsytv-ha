"""Use HA's standard media player contract for Lovelace and Mushroom."""

import base64
from datetime import UTC, datetime

from homeassistant.components.media_player import (
    BrowseMedia,
    MediaPlayerDeviceClass,
    MediaPlayerEntity,
    MediaPlayerEntityFeature as Feature,
    MediaPlayerState,
    MediaType,
)
from homeassistant.exceptions import HomeAssistantError

from .entity import AppleTVEntity

PARALLEL_UPDATES = 0

_COMMAND_FEATURES = {
    "play": Feature.PLAY,
    "pause": Feature.PAUSE,
    "stop": Feature.STOP,
    "nextTrack": Feature.NEXT_TRACK,
    "previousTrack": Feature.PREVIOUS_TRACK,
    "seekToPlaybackPosition": Feature.SEEK,
}


async def async_setup_entry(hass, entry, async_add_entities) -> None:
    async_add_entities([AppleTVMediaPlayer(entry.runtime_data)])


class AppleTVMediaPlayer(AppleTVEntity, MediaPlayerEntity):
    def __init__(self, coordinator) -> None:
        super().__init__(coordinator)
        self._attr_device_class = (
            MediaPlayerDeviceClass.SPEAKER if coordinator.native.homepod else MediaPlayerDeviceClass.TV
        )

    @property
    def available(self) -> bool:
        return super().available and (not self.coordinator.native.homepod or self.coordinator.connected)

    @property
    def state(self) -> MediaPlayerState | None:
        if not self.coordinator.enabled or self.coordinator.data.get("power") == "asleep":
            return MediaPlayerState.OFF
        if not self.coordinator.connected:
            return None
        if playing := self._playing:
            return MediaPlayerState.PLAYING if playing["playing"] else MediaPlayerState.PAUSED
        return MediaPlayerState.IDLE if self.coordinator.data.get("mrp") else None

    @property
    def supported_features(self) -> Feature:
        homepod = self.coordinator.native.homepod
        features = Feature(0) if homepod else Feature.TURN_ON | Feature.TURN_OFF
        if self.coordinator.connected and not homepod:
            features |= Feature.VOLUME_STEP
        if self._apps:
            features |= Feature.SELECT_SOURCE | Feature.BROWSE_MEDIA | Feature.PLAY_MEDIA
        for command in self.coordinator.data.get("commands", ()):
            if feature := _COMMAND_FEATURES.get(command):
                features |= feature
        if self.volume_level is not None:
            features |= Feature.VOLUME_SET
        return features

    @property
    def _playing(self) -> dict:
        return self.coordinator.data.get("playing") or {}

    @property
    def media_title(self) -> str | None:
        return self._playing.get("title")

    @property
    def media_artist(self) -> str | None:
        return self._playing.get("artist")

    @property
    def media_album_name(self) -> str | None:
        return self._playing.get("album")

    @property
    def media_duration(self) -> int | None:
        value = self._playing.get("duration")
        return round(value) if value is not None else None

    @property
    def media_position(self) -> int | None:
        value = self._playing.get("position")
        return round(value) if value is not None else None

    @property
    def media_position_updated_at(self) -> datetime | None:
        updated = self._playing.get("updated_at")
        return datetime.fromtimestamp(updated, UTC) if updated is not None else None

    @property
    def media_image_hash(self) -> str | None:
        return self._playing.get("artwork")

    async def async_get_media_image(self) -> tuple[bytes | None, str | None]:
        if not self.coordinator.connected or not self.media_image_hash:
            return None, None
        response = await self.coordinator.async_execute("artwork")
        if not (encoded := response.get("data")):
            return None, None
        artwork = base64.b64decode(encoded, validate=True)
        if artwork.startswith(b"\x89PNG\r\n\x1a\n"):
            return artwork, "image/png"
        if artwork.startswith(b"\xff\xd8\xff"):
            return artwork, "image/jpeg"
        return None, None

    @property
    def volume_level(self) -> float | None:
        return self.coordinator.data.get("volume")

    @property
    def _apps(self) -> dict[str, str]:
        apps = self.coordinator.data.get("apps", ())
        mapping = {app["name"]: app["id"] for app in apps}
        if len(apps) != len(mapping):
            return {
                f"{app['name']} ({app['id']})"
                if mapping[app["name"]] != app["id"] else app["name"]: app["id"]
                for app in apps
            }
        return mapping

    @property
    def app_id(self) -> str | None:
        return self.coordinator.data.get("active_app")

    @property
    def app_name(self) -> str | None:
        return self.source

    @property
    def source(self) -> str | None:
        return next((name for name, app_id in self._apps.items() if app_id == self.app_id), None)

    @property
    def source_list(self) -> list[str]:
        return list(self._apps)

    async def async_turn_on(self) -> None:
        await self.coordinator.async_wake()

    async def async_turn_off(self) -> None:
        await self.coordinator.async_remote_command("suspend")

    async def async_media_play(self) -> None:
        await self.coordinator.async_remote_command("play")

    async def async_media_pause(self) -> None:
        await self.coordinator.async_remote_command("pause")

    async def async_media_play_pause(self) -> None:
        await self.coordinator.async_remote_command("play_pause")

    async def async_media_stop(self) -> None:
        await self.coordinator.async_remote_command("stop")

    async def async_media_next_track(self) -> None:
        await self.coordinator.async_remote_command("next")

    async def async_media_previous_track(self) -> None:
        await self.coordinator.async_remote_command("previous")

    async def async_media_seek(self, position: float) -> None:
        await self.coordinator.async_execute("seek", value=position)

    async def async_volume_up(self) -> None:
        await self.coordinator.async_remote_command("volume_up")

    async def async_volume_down(self) -> None:
        await self.coordinator.async_remote_command("volume_down")

    async def async_set_volume_level(self, volume: float) -> None:
        await self.coordinator.async_execute("volume", value=volume)

    async def async_select_source(self, source: str) -> None:
        if (bundle := self._apps.get(source)) is None:
            raise HomeAssistantError("Apple TV source is unavailable")
        await self.coordinator.async_execute("launch", bundle=bundle)

    async def async_play_media(self, media_type: MediaType | str, media_id: str, **kwargs) -> None:
        if media_type == MediaType.APP:
            await self.coordinator.async_execute("launch", bundle=media_id)
        else:
            raise HomeAssistantError("This ItsyTV build does not support AirPlay or RAOP streaming")

    async def async_browse_media(
        self, media_content_type: str | None = None, media_content_id: str | None = None
    ) -> BrowseMedia:
        return BrowseMedia(
            title="Apple TV apps",
            media_class="directory",
            media_content_type="apps",
            media_content_id="",
            can_play=False,
            can_expand=True,
            children=[
                BrowseMedia(
                    title=name,
                    media_class="app",
                    media_content_type=MediaType.APP,
                    media_content_id=bundle,
                    can_play=True,
                    can_expand=False,
                )
                for name, bundle in self._apps.items()
            ],
        )
