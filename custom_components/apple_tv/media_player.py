"""Use HA's standard media player contract for Lovelace and Mushroom."""

import base64
from binascii import Error as Base64Error
from datetime import UTC, datetime

from aiohttp import ClientError, ClientTimeout
from yarl import URL

from homeassistant.components.media_player import (
    BrowseMedia,
    MediaPlayerDeviceClass,
    MediaPlayerEntity,
    MediaPlayerEntityFeature as Feature,
    MediaPlayerState,
    MediaType,
)
from homeassistant.exceptions import HomeAssistantError
from homeassistant.helpers.aiohttp_client import async_get_clientsession

from .entity import AppleTVEntity

PARALLEL_UPDATES = 0
_MAX_ARTWORK_BYTES = 2 * 1024 * 1024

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
        if not self.coordinator.native.homepod and self.app_id:
            return MediaPlayerState.ON
        if self.coordinator.data.get("mrp"):
            return MediaPlayerState.IDLE
        return MediaPlayerState.ON if self.coordinator.data.get("power") == "awake" else None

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
    def media_content_type(self) -> MediaType | None:
        if self._playing.get("content_type") == "video":
            return MediaType.VIDEO
        if self._playing.get("content_type") == "music" or (
            self.coordinator.native.homepod and (self.media_artist or self.media_album_name)
        ):
            return MediaType.MUSIC
        return None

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
        artwork = None
        if encoded := response.get("data"):
            try:
                artwork = base64.b64decode(encoded, validate=True)
            except Base64Error:
                pass
        if kind := _artwork_type(artwork):
            return artwork, kind
        if url := _apple_artwork_url(response.get("url")):
            artwork = await self._async_fetch_artwork(url)
            if kind := _artwork_type(artwork):
                return artwork, kind
        return None, None

    async def _async_fetch_artwork(self, url: URL) -> bytes | None:
        session = async_get_clientsession(self.hass)
        try:
            async with session.get(url, allow_redirects=False, timeout=ClientTimeout(total=4)) as response:
                if response.status != 200 or (response.content_length or 0) > _MAX_ARTWORK_BYTES:
                    return None
                artwork = bytearray()
                async for chunk in response.content.iter_chunked(64 * 1024):
                    artwork.extend(chunk)
                    if len(artwork) > _MAX_ARTWORK_BYTES:
                        return None
                return bytes(artwork)
        except (ClientError, TimeoutError):
            return None

    @property
    def extra_state_attributes(self) -> dict | None:
        attributes = {
            key: value for key in ("audio_outputs", "playback_source")
            if (value := self.coordinator.data.get(key))
        }
        if not self.coordinator.native.homepod and (activity := self.coordinator.activity):
            attributes["activity"] = activity
        return attributes or None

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
        return self.source or self.coordinator.data.get("active_app_name")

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


def _apple_artwork_url(template: object) -> URL | None:
    if not isinstance(template, str) or len(template) > 2048:
        return None
    for token, value in (("w", "600"), ("h", "600"), ("c", "bb"), ("f", "png")):
        template = template.replace(f"{{{token}}}", value)
    if "{" in template or "}" in template:
        return None
    try:
        url = URL(template)
        host = url.raw_host or ""
        if (url.scheme == "https" and host.endswith(".mzstatic.com") and url.port == 443
                and url.user is None and url.password is None):
            return url
    except ValueError:
        pass
    return None


def _artwork_type(artwork: bytes | None) -> str | None:
    if artwork and len(artwork) <= _MAX_ARTWORK_BYTES:
        if artwork.startswith(b"\x89PNG\r\n\x1a\n"):
            return "image/png"
        if artwork.startswith(b"\xff\xd8\xff"):
            return "image/jpeg"
        if artwork.startswith(b"RIFF") and artwork[8:12] == b"WEBP":
            return "image/webp"
    return None
