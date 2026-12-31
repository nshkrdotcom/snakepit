import io
import struct
import unittest
from unittest.mock import patch
from snakepit_guest import MAGIC, decode, encode
from snakepit_guest.driver import run


def raw_pg3(body):
    return struct.pack(">I", len(body) + 4) + MAGIC + body


class Boundaries(unittest.TestCase):
    def test_arbitrary_map_is_not_a_frame_root(self):
        # 0x08 (Obj, 1), "x", 0x03 (i64=1)
        body = b"\x08" + struct.pack(">II", 1, 1) + b"x\x03" + struct.pack(">q", 1)
        with self.assertRaises(ValueError):
            decode(raw_pg3(body))

    def test_typed_extra_field_is_rejected(self):
        # 0x08 (Obj, 2), "extra":1, "type":"null"
        body = (
            b"\x08" + struct.pack(">I", 2)
            + struct.pack(">I", 5) + b"extra\x03" + struct.pack(">q", 1)
            + struct.pack(">I", 4) + b"type\x06" + struct.pack(">I", 4) + b"null"
        )
        with self.assertRaises(ValueError):
            decode(raw_pg3(body))

    def test_typed_invalid_utf8_and_surrogate_are_rejected(self):
        # Raw invalid UTF-8 bytes inside V_STR
        with self.assertRaises(ValueError):
            decode(raw_pg3(b"\x17" + struct.pack(">I", 3) + b"\xed\xa0\x80"))
        with self.assertRaises(ValueError):
            encode({"type": "string", "value": "\ud800"})

    def test_root_encoder_validates_same_grammar(self):
        with self.assertRaises(ValueError):
            encode({"x": 1})

    def test_metadata_integer_domain_is_bounded(self):
        value = {
            "protocol": 4, "kind": "request", "method": "invoke",
            "call_id": "1" * 32, "delivery_seq": "1", "body": {"unbounded": 2**80},
        }
        with self.assertRaises(ValueError):
            encode(value)

    def test_pg2_peer_frame_is_rejected(self):
        pg2 = b'{"type":"null"}'
        with self.assertRaises(ValueError):
            decode(struct.pack(">II", len(pg2) + 4, len(pg2)) + pg2)



if __name__ == "__main__":
    unittest.main(verbosity=2)
