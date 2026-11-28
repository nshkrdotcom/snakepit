import json
import pathlib
import unittest

from snakepit_guest import Extension, Handle, Route, decode, encode

ROOT = pathlib.Path(__file__).resolve().parents[2]


class ValueTests(unittest.TestCase):
    def test_shared_golden_vectors(self):
        vectors = json.loads((ROOT / "priv/contract/values-v1.json").read_text())
        for node in vectors["valid"]:
            self.assertEqual(encode(decode(node)), node)
        for node in vectors["invalid"]:
            with self.assertRaises(ValueError, msg=repr(node)):
                decode(node)

    def test_foreign_objects_cannot_select_a_decoder(self):
        with self.assertRaises(ValueError):
            encode(object())

    def test_reserved_user_map_keys_are_ordinary_data(self):
        value = {"t": "handle", "v": None}
        self.assertEqual(decode(encode(value)), value)

    def test_nested_handle_identity(self):
        h = Handle(Route("host", "pool", "epoch", "slot", "gen"), "scope", "id", "object")
        v = Extension("test", 1, {"ref": [h], "buffer": b"\x00\xff"})
        self.assertEqual(decode(encode(v)), v)

    def test_bounds_apply_to_tree_before_recursing_unboundedly(self):
        value = None
        for _ in range(40):
            value = [value]
        with self.assertRaises(ValueError):
            encode(value)
        with self.assertRaises(ValueError):
            decode({"t": "list", "v": [{"t": "null"}] * 1024})
