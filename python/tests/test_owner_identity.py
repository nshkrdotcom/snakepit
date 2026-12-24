"""Semantic owner labels retain the public Core.Scope contract on the wire."""
import copy
import unittest

from snakepit_guest import decode, encode


def handle(owner):
    return {"type": "handle", "value": {
        "authority_id": "authority", "authority_epoch": "1" * 32,
        "domain_id": "worker", "domain_epoch": "2" * 32,
        "scope_id": "3" * 32, "scope_generation": 0,
        "owner_id": owner, "id": "4" * 32, "kind": "buffer",
    }}


class OwnerIdentity(unittest.TestCase):
    def test_public_owner_labels_roundtrip_unchanged(self):
        for owner in ("owner", "owner-token", "é" * 128, "0" * 32):
            with self.subTest(owner=owner):
                value = handle(owner)
                self.assertEqual(decode(encode(value)), value)

    def test_owner_label_bounds_and_type_remain_strict(self):
        for owner in ("", "x" * 257, "é" * 129, "\ud800", 1, True, None):
            with self.subTest(owner=repr(owner)):
                with self.assertRaises(ValueError):
                    encode(handle(owner))

    def test_owner_label_does_not_relax_random_fences(self):
        value = handle("owner")
        for field in ("authority_epoch", "domain_epoch", "scope_id", "id"):
            changed = copy.deepcopy(value)
            changed["value"][field] = "owner"
            with self.subTest(field=field), self.assertRaises(ValueError):
                encode(changed)
