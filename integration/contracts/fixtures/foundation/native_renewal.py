"""Installed SDK2 managed guest: actual entered/release barrier for native Q-19.

The approved agent profile fixes this program, configuration and interpreter.
Only the handler, after Hello/factory admission, opens its private numeric TCP
barrier. This socket is qualification evidence, never a custody renewal source.
"""
from __future__ import annotations
import hashlib
import importlib.metadata
import json
import os
from pathlib import Path
import platform
import re
import stat
import socket
import struct
import sys
from time import monotonic
from snakepit_guest import require
from snakepit_guest.context import GuestDescriptor, Complete, Refused, thaw
from snakepit_guest.driver import serve
from snakepit_guest.transport import TransportConfig, numeric_address, remaining


def sha(path):
    path = Path(path)
    size = path.stat().st_size
    require(0 <= size <= 134217728)
    digest, observed = hashlib.sha256(), 0
    with path.open("rb") as source:
        for block in iter(lambda: source.read(65536), b""):
            observed += len(block)
            require(observed <= size)
            digest.update(block)
    require(observed == size)
    return digest.hexdigest()


def unique(pairs):
    value = {}
    for key, item in pairs:
        require(key not in value)
        value[key] = item
    return value


def configuration(path):
    path = Path(path)
    require(path.is_absolute())
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and not getattr(info, "st_file_attributes", 0) & 1024)
    require(info.st_size <= 65536)
    with path.open("rb") as source:
        raw = source.read(65537)
    require(len(raw) == info.st_size and len(raw) <= 65536)
    config = json.loads(raw, object_pairs_hook=unique)
    require(type(config) is dict and set(config) == {"schema", "descriptor", "principal", "barrier", "target"})
    require(config["schema"] == "snakepit.foundation.native-renewal.config/1")
    barrier = config["barrier"]
    require(type(barrier) is dict and set(barrier) == {"address", "port", "token"})
    require(type(barrier["port"]) is int and 1 <= barrier["port"] <= 65535)
    require(type(barrier["token"]) is str and re.fullmatch(r"[0-9a-f]{64}", barrier["token"]) is not None)
    numeric_address(barrier["address"])
    return raw, config


def target():
    require(sys.platform in ("linux", "win32"))
    if sys.platform == "win32":
        import ctypes
        from ctypes import wintypes
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel.GetCurrentProcess.restype = wintypes.HANDLE
        kernel.IsWow64Process2.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.WORD), ctypes.POINTER(wintypes.WORD)]
        kernel.IsWow64Process2.restype = wintypes.BOOL
        process_machine, native_machine = wintypes.WORD(), wintypes.WORD()
        require(kernel.IsWow64Process2(kernel.GetCurrentProcess(), ctypes.byref(process_machine), ctypes.byref(native_machine)))
        require(process_machine.value == 0)
        arch = {0x8664: "x86_64", 0xAA64: "aarch64"}[native_machine.value]
    else:
        with Path("/proc/self/exe").open("rb") as executable:
            header = executable.read(64)
        require(header[:6] == b"\x7fELF\x02\x01")
        machine = int.from_bytes(header[18:20], "little")
        observed = os.uname()
        require("microsoft" not in observed.release.lower())
        arch = {("x86_64", 62): "x86_64", ("aarch64", 183): "aarch64"}[(observed.machine, machine)]
    return arch + ("-pc-windows-msvc" if sys.platform == "win32" else "-unknown-linux-gnu")


def main():
    require(len(sys.argv) == 2 and sys.version_info >= (3, 13))
    raw, config = configuration(sys.argv[1])
    barrier = config["barrier"]
    family, address = numeric_address(barrier["address"])
    require(config["target"] == target())
    distribution = importlib.metadata.distribution("snakepit-guest")
    require(distribution.version == "0.15.0")
    import snakepit_guest
    require(Path(snakepit_guest.__file__).resolve().is_relative_to(Path(sys.prefix).resolve()))
    descriptor = GuestDescriptor(**config["descriptor"])
    transport = TransportConfig(kind="managed", bootstrap=True,
        principal_policies={"foundation-controller": config["principal"]})

    class Handler:
        def __init__(self, context):
            self.context = context
            self.used = False
        def prepare(self, operation, scope):
            if scope is not None or operation["namespace"] != "app.native-renewal/1" or operation["name"] != "hold" or self.used:
                raise Refused({"code": "unapproved_operation", "message": "", "details": {"type": "map", "value": []}})
            value = operation["payload"]
            require(type(value) is str and len(value) == 32)
            return value
        def invoke(self, marker, budget_ms):
            self.used = True
            end = monotonic() + budget_ms / 1000
            receipt = {"schema": "snakepit.foundation.native-renewal.entered/1",
                "language": "python", "target": target(), "pid": os.getpid(),
                "marker": marker, "fence": thaw(self.context.fence), "token": barrier["token"],
                "source_sha256": sha(__file__), "executable_sha256": sha(sys.executable),
                "config_sha256": hashlib.sha256(raw).hexdigest(), "sdk_version": distribution.version,
                "interpreter": platform.python_version(),
                "sdk_files": {"snakepit_guest/" + file.name: sha(file)
                    for file in sorted(Path(snakepit_guest.__file__).parent.glob("*.py"))}}
            packet = json.dumps(receipt, separators=(",", ":")).encode()
            require(len(packet) <= 4096)
            with socket.socket(family, socket.SOCK_STREAM) as peer:
                peer.settimeout(remaining(end))
                peer.connect((address, barrier["port"]))
                peer.settimeout(remaining(end))
                peer.sendall(struct.pack(">I", len(packet)) + packet)
                peer.settimeout(remaining(end))
                require(peer.recv(1) == b"R")
            return marker, None
        def commit(self, _):
            pass
        def abort(self, _):
            return Complete()
        def close_all(self):
            return Complete()
    result = serve(descriptor, Handler, transport=transport)
    require(result.reason == "closed" and result.cleanup.to_wire() == {"state": "complete"})


if __name__ == "__main__":
    main()
