"""Read the native apple_tv entry without replacing its identifiers or credentials."""

from collections.abc import Mapping, Sequence
from dataclasses import dataclass, field
from ipaddress import ip_address

COMPANION = "_companion-link._tcp.local."
AIRPLAY = "_airplay._tcp.local."
# Numeric protocol keys persisted by Home Assistant's official Apple TV integration.
AIRPLAY_CREDENTIALS = "3"
COMPANION_CREDENTIALS = "4"
TRANSIENT_AIRPLAY = "7472616e7369656e74:::"


def is_homepod(model: str | None) -> bool:
    return bool(model and model.casefold().startswith(("audioaccessory", "homepod")))


class IncompatibleEntry(ValueError):
    """The native entry lacks a permanent pairing that ItsyTV can import."""


class CompanionPairingRequired(IncompatibleEntry):
    """The device can be reauthenticated while retaining its config entry."""


def permanent_pairing(value: object) -> str | None:
    if not isinstance(value, str) or len(value) > 2048:
        return None
    parts = value.split(":")
    if len(parts) != 4 or any(
        not part or len(part) % 2 or any(c not in "0123456789abcdefABCDEF" for c in part)
        for part in parts
    ):
        return None
    if len(parts[0]) != 64 or len(parts[1]) != 64:
        return None
    try:
        for encoded in parts[2:]:
            identifier = bytes.fromhex(encoded).decode()
            if not identifier.isprintable():
                return None
    except UnicodeError:
        return None
    return value


@dataclass(frozen=True)
class NativeEntry:
    """The metadata independent of both native and replacement runtimes."""

    unique_id: str
    name: str
    address: str
    identifiers: frozenset[str]
    companion: str | None = field(repr=False)
    airplay: str | None = field(repr=False)

    homepod: bool = False

    @classmethod
    def from_data(
        cls, unique_id: str | None, data: Mapping, *, require_companion: bool = True, homepod: bool = False
    ) -> "NativeEntry":
        name = data.get("name")
        address = data.get("address")
        if not unique_id or not isinstance(name, str) or not name or not isinstance(address, str):
            raise IncompatibleEntry("Invalid native Apple TV configuration entry")
        try:
            ip_address(address)
        except ValueError as err:
            raise IncompatibleEntry("Invalid address in the native Apple TV configuration entry") from err
        credentials = data.get("credentials")
        credentials = credentials if isinstance(credentials, Mapping) else {}
        companion = permanent_pairing(credentials.get(COMPANION_CREDENTIALS))
        homepod = homepod or data.get("homepod") is True
        if require_companion and companion is None and not homepod:
            raise CompanionPairingRequired("A permanent Companion pairing is required")
        raw_airplay = credentials.get(AIRPLAY_CREDENTIALS)
        airplay = permanent_pairing(raw_airplay)
        if homepod and (raw_airplay is None or raw_airplay == TRANSIENT_AIRPLAY):
            airplay = TRANSIENT_AIRPLAY
        identifiers = data.get("identifiers")
        return cls(
            unique_id,
            name,
            address,
            frozenset(
                normalize_identifier(value)
                for value in (unique_id, *(identifiers if isinstance(identifiers, (list, tuple, set)) else ()))
                if isinstance(value, str)
            ),
            companion,
            airplay,
            homepod,
        )


def normalize_identifier(value: str) -> str:
    """Normalize native TXT identifiers for comparison only."""
    return value.casefold().replace(":", "").replace("-", "")


@dataclass(frozen=True)
class Service:
    """Resolved Bonjour endpoint and protocol-specific device identifier."""

    protocol: str
    identifier: str | None
    addresses: tuple[str, ...]
    port: int
    model: str | None = None
    name: str | None = None

    def host(self, preferred: str) -> str:
        return preferred if preferred in self.addresses else self.addresses[0]


def resolve_services(
    entry: NativeEntry, services: Sequence[Service], *, require_identity: bool = False
) -> tuple[Service | None, Service | None]:
    """Match the services by paired identity, or by cached IP for pair-verify."""
    addresses = {
        host
        for service in services
        if service.protocol in (COMPANION, AIRPLAY)
        and service.identifier and normalize_identifier(service.identifier) in entry.identifiers
        for host in service.addresses
    }
    if require_identity and not addresses:
        return None, None
    trusted_addresses = addresses or {entry.address}
    companion = _select_service(services, COMPANION, entry, trusted_addresses)
    if companion is not None:
        trusted_addresses |= set(companion.addresses)
    return companion, _select_service(services, AIRPLAY, entry, trusted_addresses)


def connection_parameters(entry: NativeEntry, services: Sequence[Service]) -> dict | None:
    """Build the engine request from discovered addresses and existing credentials."""
    companion, airplay = resolve_services(entry, services, require_identity=entry.homepod)
    if entry.homepod:
        if airplay is None or entry.airplay is None:
            return None
        return {
            "airPlay": entry.airplay, "airPlayHost": airplay.host(entry.address),
            "airPlayPort": airplay.port,
        }
    if companion is None or entry.companion is None:
        return None

    host = companion.host(entry.address)
    options = {
        "device": {
            "id": entry.unique_id,
            "name": entry.name,
            "host": host,
            "port": companion.port,
            "modelName": companion.model,
        },
        "companion": entry.companion,
    }
    if entry.airplay and airplay:
        options.update(airPlay=entry.airplay, airPlayHost=airplay.host(host), airPlayPort=airplay.port)
    return options


def _select_service(
    services: Sequence[Service], protocol: str, entry: NativeEntry, addresses: set[str]
) -> Service | None:
    candidates = [
        service
        for service in services
        if service.protocol == protocol and 0 < service.port <= 65535
        and addresses.intersection(service.addresses)
    ]
    identified = [
        service for service in candidates
        if service.identifier and normalize_identifier(service.identifier) in entry.identifiers
    ]
    matches = identified or candidates
    return matches[0] if len(matches) == 1 else None
