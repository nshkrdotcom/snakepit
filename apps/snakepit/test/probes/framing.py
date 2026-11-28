"""Four-byte length and UTF-8 JSON. Both bindings in this test use these bounds."""

import json
import struct

MAX_FRAME = 8192


def read_exact(stream, count, *, eof_ok=False):
    parts = bytearray()
    while len(parts) < count:
        part = stream.read(count - len(parts))
        if not part:
            if eof_ok and not parts:
                return None
            raise EOFError("incomplete frame")
        parts.extend(part)
    return parts


def read_frame(stream):
    header = read_exact(stream, 4, eof_ok=True)
    if header is None:
        return None
    size = struct.unpack("!I", header)[0]
    if not 0 < size <= MAX_FRAME:
        raise ValueError("invalid frame length")
    return json.loads(read_exact(stream, size).decode("utf-8"))


def write_frame(stream, value):
    body = json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode()
    if not 0 < len(body) <= MAX_FRAME:
        raise ValueError("invalid frame length")
    remaining = memoryview(struct.pack("!I", len(body)) + body)
    while remaining:
        written = stream.write(remaining)
        if not written:
            raise OSError("closed frame writer")
        remaining = remaining[written:]
    stream.flush()
