"""Run the actual Python SDK test inventory; this is a language fixture runner."""
from __future__ import annotations
import argparse
import hashlib
import io
import json
from pathlib import Path
import os
import subprocess
import sys
import unittest

def native_machine():
    """Observe this interpreter process and native OS, never a target label."""
    if sys.platform == "win32":
        import ctypes
        from ctypes import wintypes
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel.GetCurrentProcess.restype = wintypes.HANDLE
        kernel.IsWow64Process2.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.USHORT), ctypes.POINTER(wintypes.USHORT)]
        kernel.IsWow64Process2.restype = wintypes.BOOL
        process, native = wintypes.USHORT(), wintypes.USHORT()
        if not kernel.IsWow64Process2(kernel.GetCurrentProcess(), ctypes.byref(process), ctypes.byref(native)):
            raise SystemExit("actual Windows process/native-machine observation failed")
        target = {0x8664: "x86_64-pc-windows-msvc", 0xAA64: "aarch64-pc-windows-msvc"}.get(native.value)
        if process.value != 0 or target is None:
            raise SystemExit("emulated or unsupported Windows interpreter is not a native coordinate")
        return target, {"os": "windows", "process_machine": process.value, "native_machine": native.value}
    if sys.platform == "linux":
        with open("/proc/self/exe", "rb") as executable:
            elf = executable.read(64)
        uname = os.uname()
        machine = int.from_bytes(elf[18:20], "little")
        target = {("x86_64", 62): "x86_64-unknown-linux-gnu", ("aarch64", 183): "aarch64-unknown-linux-gnu"}.get((uname.machine, machine))
        if elf[:6] != b"\x7fELF\x02\x01" or target is None or "microsoft" in uname.release.lower():
            raise SystemExit("actual Linux ELF/kernel coordinate differs, is emulated, or is WSL")
        return target, {"os": "linux", "kernel_machine": uname.machine, "elf_machine": machine,
                        "elf_class": elf[4], "elf_endian": elf[5], "kernel_release": uname.release}
    raise SystemExit("unsupported actual native operating system")

def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--target", required=True)
    parser.add_argument("--openssl", type=Path)
    args = parser.parse_args()
    if args.output.exists() or args.output.with_suffix(".log").exists():
        raise SystemExit("qualification keeps every prior round; choose a fresh output path")
    root = Path(__file__).resolve().parents[1]
    sys.path.insert(0, str(root / "python/src"))
    sys.path.insert(0, str(root / "python/tests"))
    from test_tls import TLSNative
    from tls_fixture import find_openssl
    openssl = str(args.openssl) if args.openssl else find_openssl()
    if openssl is None or not Path(openssl).is_absolute() or not Path(openssl).is_file():
        raise SystemExit("TLS fixtures require an explicit or discoverable actual OpenSSL executable")
    TLSNative.openssl = openssl
    openssl_version = subprocess.run([openssl, "version"], check=True, capture_output=True, text=True, timeout=10).stdout.strip()
    target, machine = native_machine()
    native_os = machine["os"]
    if sys.version_info < (3, 13) or target != args.target:
        raise SystemExit("actual Python version/native target does not meet the selected coordinate")
    suite = unittest.defaultTestLoader.discover(str(root / "python/tests"))
    def names(value):
        for test in value:
            if isinstance(test, unittest.TestSuite):
                yield from names(test)
            else:
                yield test.id()
    expected = sorted(names(suite))
    required = ["test_factory_after_validated_hello_and_before_ready", "test_linked_route_qualification_precedes_factory",
                "test_delivery_duplicate_gap_and_stale_fence_do_not_invoke_twice", "test_lost_delivery_after_commit_never_aborts_committed_resources"]
    required += (["test_inherited_sdk_lock_is_never_taken_before_pid_check", "test_idle_real_pipe_expires_and_remains_owned_until_close"]
                 if native_os == "linux" else ["test_transport_deadline_cancel_acceptance_retains_owner_until_completion",
                    "test_transport_deadline_cancel_before_syscall_entry_retains_original_generation",
                    "test_missing_startup_signal_keeps_original_worker_until_actual_join",
                    "test_expired_startup_never_allocates_another_worker",
                    "test_completed_read_observed_after_original_end_retires_exact_worker"])
    if any(not any(name.endswith("." + required_name) for name in expected) for required_name in required):
        raise SystemExit("required native or semantic witness missing from actual test inventory")
    output = io.StringIO()
    result = unittest.TextTestRunner(stream=output, verbosity=2).run(suite)
    passed = result.wasSuccessful() and result.testsRun == len(expected) and not result.skipped
    source = {str(path.relative_to(root)): hashlib.sha256(path.read_bytes()).hexdigest()
              for directory in (root / "python/src", root / "python/tests", root / "python/contracts")
              for path in sorted(directory.rglob("*")) if path.is_file() and "__pycache__" not in path.parts}
    report = {"schema": "snakepit.foundation.python/1", "state": "executed_passed" if passed else "executed_failed",
              "target": args.target, "native_machine": machine,
              "producer": {"path": "tools/qualify_python_sdk.py", "sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest()},
              "interpreter": sys.version, "fixture_tools": {"openssl": {"path": openssl, "version": openssl_version}}, "tests": result.testsRun, "expected_tests": len(expected),
              "skipped": len(result.skipped), "failures": len(result.failures), "errors": len(result.errors),
              "case_ids": expected, "source_files": source, "scope": "Python production SDK source tests on actual selected native target"}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    args.output.with_suffix(".log").write_text(output.getvalue(), encoding="utf-8")
    sys.stdout.write(output.getvalue())
    return 0 if passed else 1

if __name__ == "__main__":
    raise SystemExit(main())
