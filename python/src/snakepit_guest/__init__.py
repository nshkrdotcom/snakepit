"""Bounded PG2 frames. Binary scalars are carried outside JSON."""

import json
import struct

FRAME = 8388608
META = 1048576


def require(condition):
    if not condition:
        raise ValueError("invalid PG2 frame")


def unique(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs))
    return result


def walk(value, convert, depth=0):
    require(depth <= 64)
    if type(value) is list:
        return [walk(v, convert, depth + 1) for v in value]
    if type(value) is dict:
        if value.get("type") == "bytes":
            require(set(value) == {"type", "value"})
            return {"type": "bytes", "value": convert(value["value"])}
        return {k: walk(v, convert, depth + 1) for k, v in sorted(value.items())}
    return value


def encode(value):
    raw = bytearray()

    def pack(data):
        require(
            type(data) is bytes and len(data) <= META and len(raw) + len(data) <= FRAME
        )
        descriptor = dict(offset=len(raw), length=len(data))
        raw.extend(data)
        return descriptor

    meta = json.dumps(
        walk(value, pack), ensure_ascii=False, separators=(",", ":"), allow_nan=False
    ).encode()
    size = 4 + len(meta) + len(raw)
    require(len(meta) <= META and size <= FRAME)
    return struct.pack(">II", size, len(meta)) + meta + raw


def decode(frame, *, linked=False, request=None):
    require(8 <= len(frame) <= FRAME + 4)
    size, n = struct.unpack_from(">II", frame)
    require(size == len(frame) - 4 and 0 < n <= min(size - 4, META))
    pos = n + 8

    def unpack(d):
        nonlocal pos
        require(
            type(d) is dict
            and set(d) == {"offset", "length"}
            and type(d["offset"]) is int
            and d["offset"] == pos - n - 8
            and type(d["length"]) is int
            and 0 <= d["length"] <= META
        )
        start = pos
        pos += d["length"]
        require(pos <= len(frame))
        return frame[start:pos]

    meta = json.loads(
        frame[8:pos].decode(),
        object_pairs_hook=unique,
        parse_constant=lambda _: require(False),
    )
    message = walk(meta, unpack)
    require(pos == len(frame) and type(message) is dict)
    if "method" in message:
        require(message.get("protocol") == 2)
        if message["method"] == "hello":
            body = message["body"]
            ttl = body["session_ttl_ms" if message["kind"] == "request" else "lease_ms"]
            mode = body["session_lifetime"]
            require(
                (mode == "linked" and linked and ttl is None)
                or (mode == "lease" and type(ttl) is int and 300 <= ttl <= 300000)
            )
            if request:
                require(
                    message["call_id"] == request["call_id"]
                    and all(
                        body[k] == request["body"][k]
                        for k in (
                            "worker_id",
                            "authority_epoch",
                            "domain_epoch",
                            "release_id",
                            "deployment_sha256",
                            "session_lifetime",
                        )
                    )
                )
    return message
