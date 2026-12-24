#!/usr/bin/env python3
"""Corpus and seeded differential checks against all production frame codecs.

Python-only mode is explicit and does not claim cross-language qualification.
Normal mode requires the declared Rust and Elixir toolchains. Runs preserve_order
with --preserve-order, without changing production dependency features.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "python" / "src"))
from snakepit_guest import decode, encode  # noqa: E402


def python_probe(row):
    request = decode(bytes.fromhex(row["request_hex"]), linked=True) if row.get("request_hex") else None
    try:
        value = decode(bytes.fromhex(row["frame_hex"]), linked=row["linked"], request=request)
    except ValueError:
        return dict(accepted=False)
    return dict(accepted=True, frame_hex=encode(value).hex())


def cases(seed, count):
    vectors = json.loads((ROOT / "contracts/frame-vectors.json").read_text())["vectors"]
    by_name = {v["name"]: v for v in vectors}
    rows = []
    for vector in vectors:
        context = vector.get("context", {})
        rows.append(dict(name=vector["name"], frame_hex=vector["frame_hex"],
                         linked=context.get("qualified_linked_custody", True),
                         request_hex=by_name[context["matching_request"]]["frame_hex"]
                         if context.get("matching_request") else None,
                         expected=vector["expected"] == "accept"))
    rng = random.Random(seed)
    originals = list(rows)
    for number in range(count):
        base = rng.choice(originals)
        data = bytearray.fromhex(base["frame_hex"])
        action = rng.randrange(5)
        if action == 0 and data:
            offset = rng.randrange(len(data))
            data[offset] ^= 1 << rng.randrange(8)
        elif action == 1 and data:
            del data[rng.randrange(len(data))]
        elif action == 2:
            data.insert(rng.randrange(len(data) + 1), rng.randrange(256))
        elif action == 3:
            data.extend(bytes([rng.randrange(256)]))
        else:
            offset = rng.randrange(min(8, len(data)))
            data[offset] = rng.randrange(256)
        rows.append(dict(base, name=f"seed-{seed}-mutation-{number}", frame_hex=data.hex(), expected=None))
    return rows


def external(command, rows):
    data = "".join(json.dumps(row, separators=(",", ":")) + "\n" for row in rows)
    result = subprocess.run(command, cwd=ROOT, input=data, text=True, capture_output=True, timeout=180)
    if result.returncode:
        raise RuntimeError(f"{command!r} exited {result.returncode}\n{result.stderr}")
    replies = [json.loads(line) for line in result.stdout.splitlines()]
    if len(replies) != len(rows):
        raise AssertionError(f"{command!r}: expected {len(rows)} replies, got {len(replies)}")
    return replies


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seed", type=int, default=41)
    parser.add_argument("--mutations", type=int, default=512)
    parser.add_argument("--python-only", action="store_true")
    parser.add_argument("--preserve-order", action="store_true")
    args = parser.parse_args()
    if not 0 <= args.mutations <= 10000: parser.error("mutations must be in 0..10000")
    rows = cases(args.seed, args.mutations)
    replies = {"python": [python_probe(row) for row in rows]}
    if not args.python_only:
        cargo = shutil.which("cargo")
        elixir = shutil.which("elixir.bat" if os.name == "nt" else "elixir")
        if not cargo or not elixir:
            raise RuntimeError("full differential qualification requires Cargo and Elixir on PATH")
        rust = [cargo, "run", "--quiet", "--locked", "--manifest-path", "native/Cargo.toml",
                "-p", "snakepit-wire", "--example", "frame_probe"]
        if args.preserve_order: rust.extend(["--features", "serde_json/preserve_order"])
        replies["rust"] = external(rust, rows)
        replies["elixir"] = external([elixir, "scripts/frame_probe.exs"], rows)
    for index, row in enumerate(rows):
        expected = replies["python"][index]["accepted"]
        if row["expected"] is not None and expected != row["expected"]:
            raise AssertionError(f"corpus mismatch: {row['name']}")
        reference = None
        for language, outcomes in replies.items():
            result = outcomes[index]
            if result["accepted"] != expected:
                raise AssertionError(f"{language}: {row['name']} disagrees; frame={row['frame_hex']}")
            if expected:
                req = decode(bytes.fromhex(row["request_hex"]), linked=True) if row["request_hex"] else None
                value = decode(bytes.fromhex(result["frame_hex"]), linked=row["linked"], request=req)
                if reference is None: reference = value
                elif value != reference: raise AssertionError(f"{language}: roundtrip mismatch {row['name']}")
    digest = hashlib.sha256(json.dumps(rows, sort_keys=True).encode()).hexdigest()
    print(f"{','.join(replies)}: {len(rows)} cases; seed={args.seed}; input_sha256={digest}")


if __name__ == "__main__":
    main()
