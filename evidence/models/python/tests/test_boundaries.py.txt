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
            "protocol": 3, "kind": "request", "method": "invoke",
            "call_id": "1" * 32, "body": {"unbounded": 2**80},
        }
        with self.assertRaises(ValueError):
            encode(value)

    def test_pg2_peer_frame_is_rejected(self):
        pg2 = b'{"type":"null"}'
        with self.assertRaises(ValueError):
            decode(struct.pack(">II", len(pg2) + 4, len(pg2)) + pg2)

    def test_bad_hello_cleans_constructed_handler(self):
        class Handler:
            closed = 0
            def close_all(self):
                self.closed += 1
        handler = Handler()
        with self.assertRaises(ValueError):
            run(handler, io.BytesIO(b""), io.BytesIO())
        self.assertEqual(handler.closed, 1)

    def test_close_resources_precede_success_reply(self):
        events = []
        class Handler:
            def describe(self): return ("r", "a" * 64)
            def close_all(self): events.append("closed")
        class Sink(io.BytesIO):
            def write(self, data):
                if decode(bytes(data), linked=True).get("method") == "close":
                    events.append("close_reply")
                return super().write(data)
        session = dict(worker_id="w", authority_epoch="2"*32, domain_epoch="3"*32,
                       session_id="4"*32, incarnation_id="5"*32)
        hello = dict(client_id="1"*32, worker_id="w", authority_epoch="2"*32,
                     domain_epoch="3"*32, release_id="r", deployment_sha256="a"*64,
                     session_lifetime="linked", session_ttl_ms=None,
                     max_frame_bytes=8388608, required_capabilities=["copied", "scoped_buffer", "serial"])
        request = lambda method, body: encode(dict(protocol=3, kind="request", method=method, call_id="6"*32, body=body))
        with patch("snakepit_guest.driver.secrets.token_hex", side_effect=["4"*32, "5"*32]):
            run(Handler(), io.BytesIO(request("hello", hello) + request("close", session)), Sink())
        self.assertEqual(events, ["closed", "close_reply"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
