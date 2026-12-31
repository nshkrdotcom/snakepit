import json
import struct
import unittest
from snakepit_guest import FRAME, META, decode, encode


def physical_limit():
    lengths = [META] * 7 + [META - 1024]
    while True:
        offset, descriptors = 0, []
        for size in lengths:
            descriptors.append(dict(type="bytes", value=dict(offset=offset, length=size)))
            offset += size
        meta = json.dumps(dict(type="list", value=descriptors), separators=(",", ":")).encode()
        last = FRAME - 4 - len(meta) - 7 * META
        if last == lengths[-1]:
            return struct.pack(">II", FRAME, len(meta)) + meta + b"x" * offset
        lengths[-1] = last


class FrameLimits(unittest.TestCase):
    def test_full_physical_maximum_roundtrips(self):
        frame = physical_limit()
        self.assertEqual(len(frame), FRAME + 4)
        value = decode(frame)
        self.assertEqual(encode(value), frame)

    def test_maximum_plus_one_and_partial_frame_are_rejected(self):
        frame = physical_limit()
        for invalid in (struct.pack(">I", FRAME + 1) + frame[4:] + b"x", frame[:-1]):
            with self.assertRaises(ValueError):
                decode(invalid)

    def test_metadata_bytes_and_utf8_message_are_bounded(self):
        root = dict(type="string", value="\0" * META)
        self.assertEqual(decode(encode(root)), root)
        with self.assertRaises(ValueError):
            encode(dict(type="string", value="x" * (META + 1)))
        failure = dict(protocol=2, kind="reply", method="invoke", call_id="1" * 32,
                       status="unknown", error=dict(code="test", message="é" * 2049,
                                                    details=dict(type="map", value=[])))
        with self.assertRaises(ValueError):
            encode(failure)
        failure["error"]["message"] = "é" * 2048
        self.assertEqual(decode(encode(failure)), failure)

    def test_adversarial_7mib_json_aborts_before_materialization(self):
        import tracemalloc

        def framed(raw_bytes):
            return struct.pack(">II", len(raw_bytes) + 4, len(raw_bytes)) + raw_bytes

        # 1. Dense 7 MiB array (~3.5M integer elements) must reject with bounded peak RAM
        dense = (b"[" + b"0," * 3_500_000 + b"0]")
        self.assertLessEqual(len(dense), 7 * META)
        frame = framed(dense)
        tracemalloc.start()
        try:
            with self.assertRaises(ValueError):
                decode(frame)
            _, peak = tracemalloc.get_traced_memory()
        finally:
            tracemalloc.stop()
        # 7 MiB decoded UTF-8 str + bounded 131K int list stays well under 24 MiB (vs ~107 MiB pre-Slice-3)
        self.assertLess(peak, 24 * 1024 * 1024, f"peak={peak}")

        # 2. Deep nesting > 112
        deep = b"[" * 200 + b"0" + b"]" * 200
        with self.assertRaises(ValueError):
            decode(framed(deep))

        # 3. Duplicate key
        with self.assertRaises(ValueError):
            decode(framed(b'{"type":"null","type":"null"}'))

        # 4. Giant 2.5 MiB string
        giant = b'{"type":"string","value":"' + b"a" * 2_500_000 + b'"}'
        with self.assertRaises(ValueError):
            decode(framed(giant))


if __name__ == "__main__":
    unittest.main()
