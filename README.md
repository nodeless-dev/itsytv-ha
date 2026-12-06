# ItsyTV for Home Assistant

[Français](docs/fr.md) · [Releases](https://github.com/nodeless-dev/itsytv-ha/releases) · [Report an issue](https://github.com/nodeless-dev/itsytv-ha/issues)

ItsyTV is a community integration for local control and playback information on Apple TV and HomePod. It uses standard Home Assistant entities that work with built-in dashboard cards and Mushroom.

## Compatibility

- **Home Assistant** 2026.12 or later on 64-bit Linux (ARM64 or x86-64). The release includes the Swift engine for both architectures. Home Assistant and the devices need to be reachable over the local network with mDNS discovery.
- **Apple TV** uses Companion for remote and power commands and AirPlay 2 for playback information. It exposes a media player, a remote and a keyboard-focus sensor. Apple TV models that expose only DMAP or direct MRP are outside the supported scope.
- **HomePod** uses AirPlay 2 for playback information and the playback commands reported by the speaker. It exposes a media player. Physical HomePod compatibility is still being verified.

AirPlay metadata varies by sending device and app. ItsyTV displays the title, artist, album and artwork when available. It can retrieve artwork from Apple’s image CDN when the device supplies an Apple artwork URL. Apple TV entities expose `audio_outputs` when the Apple TV reports grouped HomePods. Each HomePod keeps its own playback state.

Media streaming from Home Assistant, shuffle and repeat are outside the integration’s scope.

The Apple TV provides an Activity sensor and an `activity` media player attribute for dashboards and automations. Its values are `idle` (no reported activity), `home` (tvOS reports the Home Screen), `app` (tvOS reports a media app without active playback), and `media` (playing or paused). The attribute is absent when activity is unknown. A foreground app that does not report media information may appear as `idle`.

## Install or update

ItsyTV replaces the built-in `apple_tv` integration. Back up Home Assistant before switching and keep existing device entries to retain entity IDs and compatible pairings.

1. Open **Settings → Marketplace** and add `https://github.com/nodeless-dev/itsytv-ha` as a custom **Integration** repository. The Marketplace may require a connected GitHub account.
2. Install **Apple TV (ItsyTV)** and restart Home Assistant. Future updates are available from the same Marketplace entry.
3. For a new device, open **Settings → Devices & services → Add integration**, select **Apple TV (ItsyTV)** and enter the device name or IP address.

For manual installation, extract the contents of `apple_tv.zip` into `custom_components/apple_tv` in the Home Assistant configuration directory, then restart Home Assistant. Keep a copy of the previous directory when updating a manual installation.

## Pairing and troubleshooting

- New Apple TV entries use Companion and AirPlay pairing. If controls work but playback information is missing, use **Reconfigure** on the existing entry to renew AirPlay pairing. If Home Assistant asks for **Re-authentication**, follow the pairing instructions for the device.
- The remote switch reports Apple TV power and sends wake or standby commands. The keyboard-focus sensor is a diagnostic entity disabled by default for new entities.
- When reporting an issue, include the Home Assistant and ItsyTV versions, the device model and software version, the steps to reproduce the issue and relevant log entries. Remove credentials and pairing codes before sharing logs.
- To return to the built-in integration, use the backup taken before switching. For a manual installation, remove the custom component directory and restart Home Assistant.

[Home Assistant Marketplace documentation](https://www.home-assistant.io/integrations/marketplace/)

## Development

- Run `swift test` for the engine tests.
- In a Python environment with Home Assistant 2026.12 installed, run `ITSYTV_TEST_ENGINE=… python -m unittest discover -s Tests/Python`. Set `ITSYTV_TEST_ENGINE` to the path of a locally built engine.
- Build the Linux binaries with `scripts/build-linux-engine.sh <aarch64|x86_64> <output-directory>` and the Swift 6.4.3 static Linux SDK. `ITSYTV_SWIFT` and `ITSYTV_SWIFT_SDKS` select a specific toolchain and SDK directory.
- Create the Marketplace archive with `scripts/package-marketplace.sh <binary-directory> <output-directory>`. The release tag must match the manifest version. Attach `apple_tv.zip` to the GitHub release.

## License

MIT. The engine is based on [ItsyTV Core](https://github.com/nickustinov/itsytv-core/tree/0a09f06f5bd52287ae415d7a210eea7e181bbf27) by Nick Ustinov. See [LICENSE](LICENSE), [third-party notices](LICENSES/README.md) and the [upstream README](docs/upstream-itsytv-core.md).
