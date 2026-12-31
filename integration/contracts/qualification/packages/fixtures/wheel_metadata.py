"""Bounded artifact inspection used by the detached packaging coordinator.

This validates archive/metadata bytes. It does not qualify SDK behavior, a
native target, or a signature. Guards remain active under Python optimization.
"""
from __future__ import annotations

import email
import json
import re
import stat
import sys
import zipfile
from pathlib import PurePosixPath


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def inspect_wheel(path: str) -> dict:
    with zipfile.ZipFile(path) as archive:
        infos = archive.infolist()
        require(0 < len(infos) <= 20_000, "wheel member count exceeds bound")
        require(sum(info.file_size for info in infos) <= 1_073_741_824,
                "wheel expanded size exceeds bound")
        paths: set[str] = set()
        components: set[str] = set()
        files: set[str] = set()
        for info in infos:
            require(0 <= info.file_size <= 134_217_728, "wheel member size exceeds bound")
            require(not info.flag_bits & 1, "encrypted wheel member")
            name = info.filename.rstrip("/") if info.is_dir() else info.filename
            require(0 < len(name) <= 4096 and all(32 <= ord(c) <= 126 for c in name),
                    "unsafe wheel path characters")
            require(not any(c in name for c in '\\:\"<>|?*'), "unsafe wheel path syntax")
            parts = name.split("/")
            require(all(part not in ("", ".", "..") and not part.endswith((".", " "))
                        and not re.fullmatch(r"(?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:[.].*)?", part)
                        for part in parts), "unsafe wheel path component")
            require(name not in paths, "duplicate wheel member")
            paths.add(name)
            components.update("/".join(parts[:count]) for count in range(1, len(parts) + 1))
            kind = stat.S_IFMT(info.external_attr >> 16)
            allowed = (0, stat.S_IFDIR) if info.is_dir() else (0, stat.S_IFREG)
            require(kind in allowed, "linked or special wheel member")
            if info.is_dir():
                require(info.file_size == 0, "directory member carries bytes")
            else:
                files.add(name)
        require(len(paths) == len({name.casefold() for name in paths}), "case-colliding wheel members")
        require(len(components) == len({name.casefold() for name in components}),
                "case-colliding wheel directory components")
        for name in paths:
            require(not any(str(parent) in files for parent in PurePosixPath(name).parents
                            if str(parent) != "."), "wheel file/directory collision")
        require(archive.testzip() is None, "wheel CRC mismatch")
        metadata = [name for name in files if name.endswith(".dist-info/METADATA")]
        require(len(metadata) == 1, "wheel needs one metadata record")
        message = email.message_from_bytes(archive.read(metadata[0]))
        for field in ("Name", "Version", "Requires-Python"):
            require(len(message.get_all(field, [])) == 1, "missing or repeated metadata identity")
        require(any(name.endswith(("/LICENSE", "/LICENSE.txt")) for name in files),
                "wheel omits legal source")
        return {"name": message["Name"], "version": message["Version"],
                "requires_python": message["Requires-Python"],
                "requirements": message.get_all("Requires-Dist", [])}


def main() -> None:
    require(len(sys.argv) == 2, "expected one actual wheel path")
    require(sys.version_info >= (3, 13), "Python >=3.13 is required")
    print(json.dumps(inspect_wheel(sys.argv[1]), sort_keys=True))


if __name__ == "__main__":
    main()
