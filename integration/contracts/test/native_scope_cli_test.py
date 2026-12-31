"""Actual command-tree ownership, including descendants with closed output."""
import hashlib
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import unittest

OWNER = Path(__file__).absolute().parents[1] / "qualification/packages/fixtures/native_scope.py"


class NativeScopeCliTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="pit-native-scope-")
        self.root = Path(self.directory.name).absolute()
        self.python = Path(getattr(sys, "_base_executable", sys.executable) if os.name == "nt" else sys.executable).absolute()
        self.children = []
        self.addCleanup(self.cleanup)

    def cleanup(self):
        # Preserve every diagnostic file if the original command still owns
        # resources. A watchdog is failure, never authority to erase that scope.
        if any(child.poll() is None for child in self.children):
            self.directory._finalizer.detach()
        else:
            self.directory.cleanup()

    def start(self, source, end=None, executable=None, name="", environment=None):
        pin = dict(path=str(self.python), sha256=hashlib.sha256(self.python.read_bytes()).hexdigest())
        selected = executable or self.python
        selected_pin = dict(path=str(selected), sha256=hashlib.sha256(selected.read_bytes()).hexdigest())
        value = dict(schema="snake.native-scope.command/1", executable=selected_pin, python=pin,
            args=["-I", "-B", "-c", source], cwd=str(self.root), environment=environment or {}, timeout_ms=20000,
            original_end_monotonic_ns=end or time.monotonic_ns() + 20_000_000_000,
            stdout=str(self.root / (name + "stdout")), stderr=str(self.root / (name + "stderr")),
            receipt=str(self.root / (name + "result.json")))
        path = self.root / (name + "input.json")
        path.write_text(json.dumps(value), encoding="utf-8")
        process = subprocess.Popen([str(self.python), "-I", "-S", "-B", str(OWNER), str(path)],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.children.append(process)
        process.foundation_input = path
        process.foundation_result = Path(value["receipt"])
        return process, value

    def result(self, process, code=0):
        stdout, stderr = process.communicate(timeout=10)
        self.assertEqual(process.returncode, code, stderr.decode())
        self.assertEqual(stderr, b"")
        record = json.loads(process.foundation_result.read_text())
        self.assertEqual(record["owner_pid"], process.pid)
        self.assertEqual(record["input_sha256"], hashlib.sha256(process.foundation_input.read_bytes()).hexdigest())
        ownership = record["ownership"]
        self.assertEqual(ownership["sha256"], hashlib.sha256(Path(ownership["path"]).read_bytes()).hexdigest())
        owned = json.loads(Path(ownership["path"]).read_text())
        self.assertEqual(owned["owner_pid"], process.pid)
        self.assertEqual(owned["original_end_monotonic_ns"], record["original_end_monotonic_ns"])
        self.foundation_observations = dict(result=record, ownership=owned,
            events=[json.loads(line) for line in stdout.splitlines()])
        return record, owned

    def test_closed_output_descendant_cannot_escape_original_command_retirement(self):
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.bind(("127.0.0.1", 0))
        listener.listen(2)
        listener.settimeout(5)
        self.addCleanup(listener.close)
        descendant = ("import socket; s=socket.create_connection(('127.0.0.1'," + str(listener.getsockname()[1]) + "));"
                      "s.sendall(b'D');assert s.recv(1)==b'R';s.close()")
        # STARTED is the root's independent barrier: it waits for its child to
        # establish the TCP route before exiting. All inherited output is shut.
        code = ("import subprocess,sys,socket; p=subprocess.Popen([sys.executable,'-I','-S','-B','-c'," + repr(descendant) + "],"
                "stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True);"
                "s=socket.create_connection(('127.0.0.1'," + str(listener.getsockname()[1]) + "));"
                "s.sendall(b'H');assert s.recv(1)==b'X';s.close();print(p.pid,flush=True)")
        process, _ = self.start(code)
        peers = {}
        for _ in range(2):
            peer, _ = listener.accept()
            peer.settimeout(5)
            self.addCleanup(peer.close)
            kind = peer.recv(1)
            self.assertIn(kind, (b"H", b"D"))
            self.assertNotIn(kind, peers)
            peers[kind] = peer
        peer = peers[b"D"]
        acquired = json.loads(process.stdout.readline())
        peers[b"H"].sendall(b"X")
        root_exit = json.loads(process.stdout.readline())
        self.assertEqual(acquired["event"], "acquired")
        self.assertEqual(root_exit, dict(event="root_exit", os_pid=acquired["os_pid"]))
        if os.name == "nt":
            # No breakaway: native Job termination must close the independently
            # held descendant socket before the helper may publish retirement.
            self.assertEqual(peer.recv(1), b"")
        else:
            self.assertIsNone(process.poll())
            self.assertFalse((self.root / "result.json").exists())
            peer.sendall(b"R")
        record, owned = self.result(process)
        command, = owned["commands"]
        self.assertTrue(command["root_exit_observed"] and command["retired"])
        scope = command["scope"]
        self.assertTrue(scope["original_scope_observed"])
        if os.name == "nt":
            self.assertEqual(scope["active_processes"], 0)
            self.assertGreaterEqual(scope["total_processes"], 3)
        else:
            self.assertTrue(scope["no_remaining_children"])
            self.assertGreaterEqual(scope["adopted_waits"], 1)
        self.foundation_observations["events"][:0] = [acquired, root_exit]
        self.assertEqual(record["state"], "exited")

    def test_inherited_original_expiry_refuses_activation_before_effect(self):
        marker = self.root / "effect"
        process, supplied = self.start("from pathlib import Path;Path(" + repr(str(marker)) + ").write_text('bad')",
                                       time.monotonic_ns() - 1)
        result, owned = self.result(process, 1)
        self.assertFalse(marker.exists())
        self.assertEqual(result["state"], "failed")
        self.assertEqual(owned["commands"], [])
        self.assertEqual(result["original_end_monotonic_ns"], supplied["original_end_monotonic_ns"])
        self.assertFalse(owned["logical_success"])

    def test_selected_private_environment_stays_inside_the_original_scope(self):
        environment = self.root / "private environment"
        prepare, _ = self.start("import venv;venv.EnvBuilder(with_pip=False,symlinks=False).create(" +
                               repr(str(environment)) + ")", name="prepare-")
        preparation, prepared = self.result(prepare)
        selected = environment / ("Scripts/python.exe" if os.name == "nt" else "bin/python")
        source = ("import json,os,sys;print(json.dumps(dict(pid=os.getpid(),executable=sys.executable,"
                  "prefix=sys.prefix,base_prefix=sys.base_prefix)));sys.stderr.write('independent-error-channel')")
        process, supplied = self.start(source, executable=selected)
        result, owned = self.result(process)
        observed = json.loads(Path(result["stdout"]["path"]).read_bytes())
        self.assertEqual(Path(observed["executable"]), selected)
        self.assertEqual(Path(observed["prefix"]), environment)
        self.assertNotEqual(observed["prefix"], observed["base_prefix"])
        self.assertEqual(Path(result["stderr"]["path"]).read_bytes(), b"independent-error-channel")
        command, = owned["commands"]
        self.assertNotEqual(observed["pid"], command["os_pid"])
        self.assertEqual(observed["pid"], command["target"]["os_pid"])
        self.assertTrue(command["target"]["wait_observed"])
        self.assertEqual(command["target"]["exit_code"], 0)
        self.assertEqual(Path(command["executable"]), selected)
        self.assertEqual(command["executable_sha256"], supplied["executable"]["sha256"])
        self.assertTrue(command["retired"] and command["root_exit_observed"])
        image = owned["images"][str(selected)]
        if os.name == "nt":
            self.assertEqual(Path(image["pyvenv_cfg"]["path"]), environment / "pyvenv.cfg")
            self.assertEqual(command["scope"]["active_processes"], 0)
            self.assertGreaterEqual(command["scope"]["total_processes"], 3)
        else:
            self.assertIsNone(image["pyvenv_cfg"])
            self.assertTrue(command["scope"]["no_remaining_children"])
        self.foundation_observations.update(preparation=preparation, prepared=prepared, selected=observed)


if __name__ == "__main__":
    unittest.main()
