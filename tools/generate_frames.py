#!/usr/bin/env python3
"""Independent specification fixture encoder; never imports a production SDK.

Input is frame-source.json. Raw binary adversaries remain exact source bytes.
Semantic envelope cases are encoded here with the PG3 tag grammar. Consumer
SDKs must independently accept/reject and round-trip the resulting corpus.
"""
import argparse
import json
import struct
from pathlib import Path


def u32(number):
    return struct.pack(">I", number)


def text(value):
    value = value.encode("utf-8")
    return u32(len(value)) + value


def integer(value, base):
    number = int(value)
    if -(2**63) <= number < 2**63:
        return bytes([base]) + struct.pack(">q", number)
    if 2**63 <= number < 2**64:
        return bytes([base + 1]) + struct.pack(">Q", number)
    if base != 0x13:
        raise ValueError("generic integer outside u64")
    return b"\x15" + text(value)


def typed(value):
    kind = value["type"]
    item = value.get("value")
    if kind == "null":
        return b"\x10"
    if kind == "boolean":
        return b"\x12" if item else b"\x11"
    if kind == "integer":
        return integer(item, 0x13)
    if kind == "float":
        return b"\x16" + struct.pack(">d", item)
    if kind == "string":
        return b"\x17" + text(item)
    if kind == "bytes":
        raw = bytes.fromhex(item["hex"])
        return b"\x18" + u32(len(raw)) + raw
    if kind == "list":
        return b"\x19" + u32(len(item)) + b"".join(typed(v) for v in item)
    if kind in ("map", "slots"):
        return bytes([0x1A if kind == "map" else 0x1D]) + u32(len(item)) + b"".join(
            text(key) + typed(v) for key, v in item)
    if kind == "extension":
        return b"\x1C" + text(value["namespace"]) + text(value["name"]) + typed(item)
    if kind == "handle":
        return b"\x1B" + text(item["authority_id"]) + bytes.fromhex(item["authority_epoch"]) + text(
            item["domain_id"]) + bytes.fromhex(item["domain_epoch"]) + bytes.fromhex(
            item["scope_id"]) + u32(item["scope_generation"]) + text(item["owner_id"]) + bytes.fromhex(
            item["id"]) + text(item["kind"])
    raise ValueError("unknown typed fixture")


def generic(value):
    if value is None:
        return b"\0"
    if type(value) is bool:
        return b"\2" if value else b"\1"
    if type(value) is int:
        return integer(str(value), 3)
    if type(value) is float:
        return b"\5" + struct.pack(">d", value)
    if type(value) is str:
        return b"\6" + text(value)
    if type(value) is list:
        return b"\7" + u32(len(value)) + b"".join(generic(v) for v in value)
    if type(value) is dict:
        if "type" in value:
            return typed(value)
        return b"\10" + u32(len(value)) + b"".join(
            text(k) + generic(value[k]) for k in sorted(value))
    raise ValueError("unknown generic fixture")


def frame(value):
    payload = b"PG3\0" + generic(value)
    return u32(len(payload)) + payload


def generate(root):
    source = json.loads((root / "contracts/frame-source.json").read_text(encoding="utf-8"))
    result = dict(source, vectors=[])
    for vector in source["vectors"]:
        case = dict(vector)
        if "message" in case:
            message = case.pop("message")
            case["frame_hex"] = frame(message).hex()
            if message.get("method") == "hello" and message.get("kind") == "request":
                case["metadata"] = message
        else:
            case["frame_hex"] = case.pop("raw_hex")
        result["vectors"].append(case)
    return (json.dumps(result, indent=2, ensure_ascii=False) + "\n").encode("utf-8")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    data = generate(root)
    outputs = [root / "contracts/frame-vectors.json", root / "python/contracts/frame-vectors.json"]
    for path in outputs:
        if args.check:
            if not path.is_file() or path.read_bytes() != data:
                raise SystemExit("stale fixture: " + str(path))
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)


if __name__ == "__main__":
    main()
