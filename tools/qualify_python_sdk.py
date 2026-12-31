"""Run the actual Python SDK test inventory; this is a language fixture runner."""
from __future__ import annotations
import argparse
import hashlib
import io
import json
from pathlib import Path
import platform
import os
import shutil
import subprocess
import sys
import unittest

def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--target", required=True)
    parser.add_argument("--openssl", type=Path)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    openssl = str(args.openssl) if args.openssl else shutil.which("openssl")
    if openssl is None or not Path(openssl).is_absolute() or not Path(openssl).is_file():
        raise SystemExit("TLS fixtures require an explicit or discoverable actual OpenSSL executable")
    os.environ["SNAKEPIT_TEST_OPENSSL"] = openssl
    openssl_version = subprocess.run([openssl, "version"], check=True, capture_output=True, text=True, timeout=10).stdout.strip()
    native_os = "windows" if sys.platform == "win32" else "linux" if sys.platform == "linux" else "unsupported"
    native_arch = {"amd64": "x86_64", "x86_64": "x86_64", "aarch64": "aarch64", "arm64": "aarch64"}.get(platform.machine().lower())
    if sys.version_info < (3, 13) or native_arch is None or native_os not in args.target or not args.target.startswith(native_arch + "-"):
        raise SystemExit("actual Python version/native target does not meet the selected coordinate")
    sys.path.insert(0, str(root / "python/src"))
    sys.path.insert(0, str(root / "python/tests"))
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
                    "test_transport_deadline_cancel_before_syscall_entry_retains_original_generation"])
    if any(not any(name.endswith("." + required_name) for name in expected) for required_name in required):
        raise SystemExit("required native or semantic witness missing from actual test inventory")
    output = io.StringIO()
    result = unittest.TextTestRunner(stream=output, verbosity=2).run(suite)
    passed = result.wasSuccessful() and result.testsRun == len(expected) and not result.skipped
    source = {str(path.relative_to(root)): hashlib.sha256(path.read_bytes()).hexdigest()
              for directory in (root / "python/src", root / "python/tests", root / "python/contracts")
              for path in sorted(directory.rglob("*")) if path.is_file() and "__pycache__" not in path.parts}
    report = {"schema": "snakepit.foundation.python/1", "state": "executed_passed" if passed else "executed_failed",
              "target": args.target, "interpreter": sys.version, "fixture_tools": {"openssl": {"path": openssl, "version": openssl_version}}, "tests": result.testsRun, "expected_tests": len(expected),
              "skipped": len(result.skipped), "failures": len(result.failures), "errors": len(result.errors),
              "case_ids": expected, "source_files": source, "scope": "Python production SDK source tests on actual selected native target"}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    args.output.with_suffix(".log").write_text(output.getvalue(), encoding="utf-8")
    sys.stdout.write(output.getvalue())
    return 0 if passed else 1

if __name__ == "__main__":
    raise SystemExit(main())
