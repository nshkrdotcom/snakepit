#!/usr/bin/env python3
"""Report available tools without fetching or installing anything."""

import argparse
import importlib.util
import json
import shutil
import sys


def module_available(name):
    try:
        return importlib.util.find_spec(name) is not None
    except ModuleNotFoundError:
        return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", choices=["source", "grpc", "generate"], nargs="?", default="source")
    args = parser.parse_args()
    required_tools = ["erl", "elixir", "mix"]
    required_modules = []
    if args.profile in {"grpc", "generate"}:
        required_modules = ["grpc", "google.protobuf"]
    if args.profile == "generate":
        required_tools += ["protoc", "protoc-gen-elixir"]
        required_modules += ["grpc_tools"]

    executables = {name: shutil.which(name) for name in required_tools}
    modules = {name: module_available(name) for name in required_modules}
    missing = [name for name, path in executables.items() if path is None]
    missing += [name for name, present in modules.items() if not present]
    print(json.dumps({
        "profile": args.profile,
        "python": sys.executable,
        "executables": executables,
        "modules": modules,
        "status": "blocked" if missing else "available",
        "missing": missing,
        "qualification": "not run",
    }, indent=2, sort_keys=True))
    return 2 if missing else 0


if __name__ == "__main__":
    raise SystemExit(main())
