"""Exercise the native Apple TV entry format and device matching."""

import unittest

from custom_components.apple_tv.migration import (
    AIRPLAY,
    COMPANION,
    IncompatibleEntry,
    NativeEntry,
    Service,
    TRANSIENT_AIRPLAY,
    connection_parameters,
    resolve_services,
)


class TestMigration(unittest.TestCase):
    def setUp(self):
        self.airplay = f"{'11' * 32}:{'22' * 32}:5456:434C"
        self.companion = f"{'33' * 32}:{'44' * 32}:5456:434C"
        self.data = {
            "name": "Salon",
            "address": "192.0.2.1",
            "identifiers": ["AA:00:00:00:00:01", "LoungeID"],
            "credentials": {"3": self.airplay, "4": self.companion, "5": None},
        }
        self.unique_id = "AA:00:00:00:00:01"

    def test_homepod_reuses_airplay_without_a_companion_pairing(self):
        service = Service(AIRPLAY, self.unique_id, ("192.0.2.2",), 7000, "AudioAccessory5,1")
        for pairing in (self.airplay, TRANSIENT_AIRPLAY, None):
            with self.subTest(pairing=pairing):
                entry = NativeEntry.from_data(
                    self.unique_id, {**self.data, "credentials": {"3": pairing}}, homepod=True
                )
                self.assertEqual(connection_parameters(entry, [service]), {
                    "airPlay": pairing or TRANSIENT_AIRPLAY,
                    "airPlayHost": "192.0.2.2",
                    "airPlayPort": 7000,
                })

    def test_preserves_credentials_and_registry_identity_after_ip_change(self):
        entry = NativeEntry.from_data(self.unique_id, self.data)
        params = connection_parameters(
            entry,
            [
                Service(COMPANION, "loungeid", ("192.0.2.2",), 49171, "AppleTV14,1"),
                Service(AIRPLAY, self.unique_id.lower(), ("192.0.2.2",), 7001),
                Service(COMPANION, "other", ("192.0.2.1",), 49152),
            ],
        )
        self.assertEqual(params["device"]["id"], self.unique_id)
        self.assertEqual(params["device"]["host"], "192.0.2.2")
        self.assertEqual(params["device"]["port"], 49171)
        self.assertEqual(params["companion"], self.companion)
        self.assertEqual(params["airPlay"], self.airplay)
        self.assertEqual(params["airPlayPort"], 7001)

    def test_matches_companion_by_address_when_only_airplay_has_stable_id(self):
        entry = NativeEntry.from_data(self.unique_id, self.data)
        params = connection_parameters(
            entry,
            [
                Service(COMPANION, None, ("192.0.2.2",), 49171),
                Service(AIRPLAY, self.unique_id, ("192.0.2.2",), 7000),
            ],
        )
        self.assertEqual(params["device"]["host"], "192.0.2.2")

    def test_missing_airplay_does_not_prevent_companion_connection(self):
        entry = NativeEntry.from_data(self.unique_id, self.data)
        params = connection_parameters(
            entry, [Service(COMPANION, None, (entry.address,), 49171)]
        )
        self.assertEqual(params["companion"], self.companion)
        self.assertNotIn("airPlay", params)

    def test_ambiguous_endpoint_is_not_selected(self):
        entry = NativeEntry.from_data(self.unique_id, self.data)
        self.assertIsNone(
            connection_parameters(
                entry,
                [
                    Service(COMPANION, None, (entry.address,), 49171),
                    Service(COMPANION, None, (entry.address,), 49172),
                ],
            )
        )

    def test_legacy_airplay_allows_companion_until_airplay_is_repaired(self):
        for invalid in ("00:00", "7472616e7369656e74:::", "zz:00:00:00"):
            with self.subTest(invalid=invalid):
                entry = NativeEntry.from_data(
                    self.unique_id, {**self.data, "credentials": {"3": invalid, "4": self.companion}}
                )
                self.assertEqual(entry.companion, self.companion)
                self.assertIsNone(entry.airplay)

    def test_legacy_companion_requires_pairing(self):
        with self.assertRaises(IncompatibleEntry):
            NativeEntry.from_data(self.unique_id, {**self.data, "credentials": {"4": "00:00"}})

    def test_repair_does_not_match_an_ip_without_a_known_device_id(self):
        entry = NativeEntry.from_data(self.unique_id, self.data)
        self.assertEqual(
            resolve_services(
                entry, [Service(AIRPLAY, "unknown", (entry.address,), 7000)],
                require_identity=True,
            ),
            (None, None),
        )
