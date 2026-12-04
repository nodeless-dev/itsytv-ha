"""Constants kept compatible with Home Assistant's Apple TV integration."""

DOMAIN = "apple_tv"
CONF_START_OFF = "start_off"

HID = {
    "up": 1,
    "down": 2,
    "left": 3,
    "right": 4,
    "menu": 5,
    "select": 6,
    "home": 7,
    "volume_up": 8,
    "volume_down": 9,
    "siri": 10,
    "screensaver": 11,
    "suspend": 12,
    "turn_off": 12,
    "wakeup": 13,
    "turn_on": 13,
    "play_pause": 14,
    "channel_up": 15,
    "channel_down": 16,
    "guide": 17,
    "page_up": 18,
    "page_down": 19,
}

MEDIA = {
    "play": "play",
    "pause": "pause",
    "stop": "stop",
    "next": "nextTrack",
    "previous": "previousTrack",
    "skip_forward": "skipForward",
    "skip_backward": "skipBackward",
}
