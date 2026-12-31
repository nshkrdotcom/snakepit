import struct
import tracemalloc
import unittest
from snakepit_guest import FRAME, MAGIC, META, decode, encode


def physical_limit():
    # 4 (magic) + 1 (V_LIST) + 4 (count=8) + 8 * 5 (V_BYTES headers) = 49 bytes overhead
    last = FRAME - 49 - 7 * META
    lengths = [META] * 7 + [last]
    return encode(dict(type="list", value=[dict(type="bytes", value=b"x" * n) for n in lengths]))


def framed(body):
    return struct.pack(">I", len(body) + 4) + MAGIC + body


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
        failure = dict(protocol=3, kind="reply", method="invoke", call_id="1" * 32,
                       status="unknown", error=dict(code="test", message="é" * 2049,
                                                    details=dict(type="map", value=[])))
        with self.assertRaises(ValueError):
            encode(failure)
        failure["error"]["message"] = "é" * 2048
        self.assertEqual(decode(encode(failure)), failure)

    def test_adversarial_7mib_pg3_aborts_before_allocation(self):
        # Dense 7 MiB list claiming 7,000,000 elements (> MAX_NODES) rejected in O(1) with ~0 peak RAM
        dense = framed(b"\x07" + struct.pack(">I", 7_000_000) + b"\x00" * 7_000_000)
        tracemalloc.start()
        try:
            with self.assertRaises(ValueError):
                decode(dense)
            _, peak = tracemalloc.get_traced_memory()
        finally:
            tracemalloc.stop()
        # O(1) pre-allocation rejection allocates virtually nothing (< 64 KiB)
        self.assertLess(peak, 64 * 1024, f"peak={peak}")

        # Oversized u32 count in tiny frame
        for tag in (b"\x07", b"\x08", b"\x19", b"\x1a", b"\x1d"):
            with self.assertRaises(ValueError):
                decode(framed(tag + struct.pack(">I", 0xFFFFFFFF)))

        # Deep nesting > 112
        deep = b"\x07\x00\x00\x00\x01" * 150 + b"\x00"
        with self.assertRaises(ValueError):
            decode(framed(deep))

        # Duplicate / unsorted object keys
        dup = b"\x08" + struct.pack(">II", 2, 1) + b"a\x00" + struct.pack(">I", 1) + b"a\x00"
        with self.assertRaises(ValueError):
            decode(framed(dup))

        # Giant 2.5 MiB string
        giant = b"\x17" + struct.pack(">I", 2_500_000) + b"a" * 2_500_000
        with self.assertRaises(ValueError):
            decode(framed(giant))


if __name__ == "__main__":
    unittest.main()
