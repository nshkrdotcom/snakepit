"""Run the actual Python SDK test inventory; this is a language fixture runner."""
from __future__ import annotations
import argparse
import hashlib
import io
import json
from pathlib import Path
from types import ModuleType
import os
import shutil
import subprocess
import sys
import unittest

def native_identity(target):
    source = Path(__file__).resolve().with_name("native_process.py")
    with source.open("rb") as stream:
        payload = stream.read(65_537)
    if len(payload) > 65_536 or sys.version_info[:2] != (3, 13):
        raise SystemExit("bounded fixed observer and Python3.13 required")
    source_sha = hashlib.sha256(payload).hexdigest()
    module = ModuleType("_snakepit_sdk_native_process")
    module.__file__ = str(source)
    exec(compile(payload, str(source), "exec"), module.__dict__)
    observed = module.Process(os.getpid(), target)
    try:
        observed.require_live()
        executable = Path(sys.executable).resolve()
        actual = hashlib.sha256()
        total = 0
        with executable.open("rb") as stream:
            while block := stream.read(65_536):
                total += len(block)
                if total > 536_870_912:
                    raise SystemExit("bounded selected interpreter image required")
                actual.update(block)
        if actual.hexdigest() != observed.observation["observation"]["executable_sha256"]:
            raise SystemExit("selected Python is not the actual native running process image")
        report = {"process": observed.observation, "observer_sha256": source_sha,
                  "selected_executable": str(executable), "selected_executable_sha256": actual.hexdigest()}
    finally:
        observed.close()
    if not observed.closed:
        raise SystemExit("native observer handle remains unresolved")
    report["observer_handle_closed"] = True
    return report

def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--target", required=True)
    parser.add_argument("--openssl", type=Path)
    args = parser.parse_args()
    if args.output.exists() or args.output.with_suffix(".log").exists():
        raise SystemExit("qualification rounds are immutable; choose fresh output and log paths")
    root = Path(__file__).resolve().parents[1]
    openssl = str(args.openssl) if args.openssl else shutil.which("openssl")
    if openssl is None or not Path(openssl).is_absolute() or not Path(openssl).is_file():
        raise SystemExit("TLS fixtures require an explicit or discoverable actual OpenSSL executable")
    os.environ["SNAKEPIT_TEST_OPENSSL"] = openssl
    openssl_version = subprocess.run([openssl, "version"], check=True, capture_output=True, text=True, timeout=10).stdout.strip()
    native = native_identity(args.target)
    native_os = native["process"]["os"]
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
                    "test_transport_deadline_cancel_before_syscall_entry_retains_original_generation",
                    "test_startup_expiry_retains_exact_worker_until_real_join",
                    "test_expired_startup_does_not_allocate_a_worker"])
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
    report["runner_sha256"] = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    if hashlib.sha256((root / "tools/native_process.py").read_bytes()).hexdigest() != native["observer_sha256"]:
        raise SystemExit("native observer source changed during qualification")
    report["native_identity"] = native
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    args.output.with_suffix(".log").write_text(output.getvalue(), encoding="utf-8")
    sys.stdout.write(output.getvalue())
    return 0 if passed else 1

if __name__ == "__main__":
    raise SystemExit(main())
