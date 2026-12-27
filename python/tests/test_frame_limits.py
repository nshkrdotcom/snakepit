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


if __name__ == "__main__":
    unittest.main()
