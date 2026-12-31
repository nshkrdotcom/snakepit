"""Actual original process/reader barriers, independent of authoring results."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import socket
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

SOURCE = Path(__file__).absolute().parents[1] / "qualification/packages/fixtures/native_scope.py"
SPEC = importlib.util.spec_from_file_location("private_native_owner", SOURCE)
native = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(native)


class NativeOwnerTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="pit-native-authoring-")).absolute()
        self.addCleanup(lambda: None if native._LOCK.locked() else shutil.rmtree(self.root))

    def owner(self, timeout=5000, name="owner"):
        return native.Owner(timeout, self.root / (name + ".json"), [sys.executable])

    def test_actual_native_wait_and_both_reader_joins_precede_receipt(self):
        with self.owner() as original:
            result = original.run([sys.executable, "-I", "-B", "-c", "import os,sys;print('out');print(os.getpid());sys.stderr.write('err')"])
            self.assertEqual(result.returncode, 0)
            self.assertEqual(result.stdout.splitlines()[0], b"out")
            self.assertEqual(result.stderr, b"err")
            self.assertFalse((self.root / "owner.json").exists())
        report = json.loads((self.root / "owner.json").read_text())
        self.foundation_observations = report
        self.assertEqual(report["state"], "retired")
        command, = report["commands"]
        self.assertTrue(command["root_exit_observed"])
        self.assertTrue(command["stdout"]["eof"] and command["stdout"]["reader_joined"])
        self.assertTrue(command["stderr"]["eof"] and command["stderr"]["reader_joined"])
        self.assertTrue(command["scope"]["original_scope_observed"])
        self.assertEqual(command["stdout"]["sha256"], hashlib.sha256(result.stdout).hexdigest())
        self.assertEqual(command["target"]["os_pid"], int(result.stdout.splitlines()[1]))
        self.assertNotEqual(command["target"]["os_pid"], command["os_pid"])
        self.assertTrue(command["target"]["wait_observed"])
        self.assertEqual(command["target"]["exit_code"], 0)

    def test_failed_kill_keeps_original_wait_and_capacity_until_actual_native_release(self):
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        listener.settimeout(5)
        self.addCleanup(listener.close)
        requested, returned, errors = threading.Event(), threading.Event(), []
        program = ("import socket; s=socket.create_connection(('127.0.0.1'," + str(listener.getsockname()[1]) + "));"
                   "s.sendall(b'ENTERED');assert s.recv(1)==b'R';s.close();print('native-released')")

        def fail_kill(*_):
            requested.set()
            if os.name == "nt":
                return False
            raise PermissionError("actual kill request refused by fixture")

        def run():
            try:
                with self.owner(1000) as original:
                    original.run([sys.executable, "-I", "-B", "-c", program])
            except RuntimeError as error:
                errors.append(str(error))
            finally:
                returned.set()

        target = (native.WindowsJob, "terminate") if os.name == "nt" else (native.os, "killpg")
        with patch.object(*target, side_effect=fail_kill):
            worker = threading.Thread(target=run)
            worker.start()
            peer, _ = listener.accept()
            peer.settimeout(5)
            try:
                self.assertEqual(peer.recv(7), b"ENTERED")
                self.assertTrue(requested.wait(5))
                self.assertFalse(returned.is_set())
                self.assertFalse((self.root / "owner.json").exists())
                with self.assertRaisesRegex(RuntimeError, "capacity"):
                    self.owner(name="replacement")
                peer.sendall(b"R")
            finally:
                try:
                    peer.sendall(b"R")
                except OSError:
                    pass
                peer.close()
                worker.join(timeout=10)
        self.assertFalse(worker.is_alive(), "actual native release did not retire original owners")
        self.assertEqual(errors, ["observation_timeout"])
        record = json.loads((self.root / "owner.json").read_text())
        self.foundation_observations = record
        self.assertFalse(record["logical_success"])
        command, = record["commands"]
        self.assertEqual(command["state"], "deadline")
        self.assertEqual(command["exit_code"], 0)
        self.assertTrue(command["root_exit_observed"] and command["retired"])
        with self.owner(name="after-retirement"):
            pass

    def test_root_exit_cannot_dispose_an_original_reader_held_at_actual_eof(self):
        entered, release, waited = threading.Event(), threading.Event(), threading.Event()
        results, errors = [], []
        original_reader, original_popen = native.Reader, native.subprocess.Popen
        index = iter(range(2))

        class Pipe:
            def __init__(self, pipe):
                self.pipe = pipe

            def read1(self, size):
                value = self.pipe.read1(size)
                if value == b"":
                    entered.set()
                    if not release.wait(10):
                        raise RuntimeError("original EOF barrier watchdog")
                return value

            def close(self):
                self.pipe.close()

        class Reader(original_reader):
            def __init__(self, limit):
                self.held = next(index) == 0
                super().__init__(limit)

            def run(self):
                peer = self.input.get()
                self.input.put(Pipe(peer) if peer is not None and self.held else peer)
                super().run()

        def popen(*args, **kwargs):
            process = original_popen(*args, **kwargs)
            wait = process.wait

            def observe_wait(*args, **kwargs):
                result = wait(*args, **kwargs)
                waited.set()
                return result

            process.wait = observe_wait
            return process

        def run():
            try:
                with self.owner(15000) as original:
                    results.append(original.run([sys.executable, "-I", "-B", "-c", "print('known')"]))
            except BaseException as error:
                errors.append(error)

        with patch.object(native, "Reader", Reader), patch.object(native.subprocess, "Popen", side_effect=popen):
            worker = threading.Thread(target=run)
            worker.start()
            try:
                self.assertTrue(entered.wait(5))
                self.assertTrue(waited.wait(5))
                self.assertEqual(results, [])
                self.assertFalse((self.root / "owner.json").exists())
                with self.assertRaisesRegex(RuntimeError, "capacity"):
                    self.owner(name="replacement")
            finally:
                release.set()
                worker.join(timeout=10)
        self.assertFalse(worker.is_alive())
        self.assertEqual(errors, [])
        self.assertEqual(results[0].stdout.strip(), b"known")
        self.foundation_observations = json.loads((self.root / "owner.json").read_text())
        command, = self.foundation_observations["commands"]
        self.assertTrue(command["stdout"]["eof"] and command["stdout"]["reader_joined"])

    def test_output_overflow_still_drains_original_streams_and_records_failure(self):
        with self.assertRaisesRegex(RuntimeError, "observation_output_limit"):
            with self.owner() as original:
                original.run([sys.executable, "-I", "-B", "-c",
                    "import sys;sys.stdout.buffer.write(b'x'*8192);sys.stderr.buffer.write(b'y'*8192)"], limit=4096)
        self.foundation_observations = json.loads((self.root / "owner.json").read_text())
        command, = self.foundation_observations["commands"]
        self.assertTrue(command["retired"] and command["root_exit_observed"])
        for name in ("stdout", "stderr"):
            self.assertTrue(command[name]["eof"] and command[name]["reader_joined"])
            self.assertEqual(command[name]["retained_bytes"], 4096)
            self.assertEqual(command[name]["observed_bytes"], 8192)
            self.assertTrue(command[name]["output_limit"])

    def test_actual_private_venv_and_native_image_preserve_selected_environment(self):
        environment = self.root / "prepared-environment"
        with self.owner(30000, "prepare") as prepare:
            result = prepare.run([sys.executable, "-I", "-B", "-m", "venv",
                                  "--without-pip", "--copies", str(environment)])
            self.assertEqual(result.returncode, 0, result.stderr.decode())
        launcher = environment / ("Scripts/python.exe" if os.name == "nt" else "bin/python")
        image = native.interpreter_image(launcher)
        selected_environment = dict(os.environ)
        if os.name == "nt":
            selected_environment["__PYVENV_LAUNCHER__"] = str(launcher)
            self.assertIsNotNone(image["pyvenv_cfg"])
        else:
            self.assertIsNone(image["pyvenv_cfg"])
        program = "import json,sys;print(json.dumps(dict(executable=sys.executable,prefix=sys.prefix,base_prefix=sys.base_prefix)))"
        with native.Owner(10000, self.root / "venv.json", [sys.executable, str(launcher), image["path"]]) as original:
            result = original.run([image["path"], "-I", "-B", "-c", program], env=selected_environment)
            self.assertEqual(result.returncode, 0, result.stderr.decode())
        observed = json.loads(result.stdout)
        self.assertEqual(Path(observed["executable"]), launcher)
        self.assertEqual(Path(observed["prefix"]), environment)
        self.assertNotEqual(observed["prefix"], observed["base_prefix"])
        self.foundation_observations = dict(image=image, observed=observed,
            preparation=json.loads((self.root / "prepare.json").read_text()),
            execution=json.loads((self.root / "venv.json").read_text()))

    def test_failed_acquired_receipt_never_activates_the_selected_native_tool(self):
        marker = self.root / "foreign-effect"
        write = native.write

        def fail_acquired(path, value):
            if ".acquired-" in str(path):
                raise OSError("actual acquisition receipt fault")
            return write(path, value)

        with patch.object(native, "write", side_effect=fail_acquired):
            with self.assertRaisesRegex(OSError, "acquisition receipt fault"):
                with self.owner() as original:
                    original.run([sys.executable, "-I", "-B", "-c",
                        "from pathlib import Path;Path(" + repr(str(marker)) + ").write_text('forbidden')"])
        self.assertFalse(marker.exists())
        self.foundation_observations = json.loads((self.root / "owner.json").read_text())
        command, = self.foundation_observations["commands"]
        self.assertEqual(command["state"], "acquisition_or_io_failed")
        self.assertTrue(command["root_exit_observed"] and command["retired"])
        self.assertTrue(command["stdout"]["eof"] and command["stderr"]["eof"])
        with self.owner(name="after-original-retirement"):
            pass

    def test_constructor_exception_retains_the_original_creation_and_capacity(self):
        # This isolated fixture deliberately strands the production owner at
        # the unknown-acquisition cut. Its supervising thread disposes the
        # exact retained, still-gated bootstrap before the fixture VM exits;
        # it never resets or publishes a successful production owner receipt.
        program = r'''
import importlib.util,json,os,queue,subprocess,sys,threading
from pathlib import Path
spec=importlib.util.spec_from_file_location("owned",sys.argv[1])
native=importlib.util.module_from_spec(spec);spec.loader.exec_module(native)
root=Path(sys.argv[2]);events=queue.Queue();created=[];owners=[]
real_popen=native.subprocess.Popen;real_retain=native.retain
def constructor_fault(*args,**kwargs):
    process=real_popen(*args,**kwargs)
    created.append(process)
    raise RuntimeError("post-creation constructor fault")
def retained(*originals):
    events.put("retained")
    real_retain(*originals)
native.subprocess.Popen=constructor_fault;native.retain=retained
def worker():
    try:
        with native.Owner(5000,root/"owner.json",[sys.executable]) as owner:
            owners.append(owner)
            owner.run([sys.executable,"-I","-S","-B","-c","raise AssertionError('unactivated')"])
    except BaseException:
        pass
    finally:
        events.put("returned")
threading.Thread(target=worker,daemon=True).start()
cut=events.get(timeout=10)
process,=created
alive=process.poll() is None
receipt_exists=(root/"owner.json").exists()
replacement_refused=False
try:
    replacement=native.Owner(1000,root/"replacement.json",[sys.executable])
except RuntimeError:
    replacement_refused=True
else:
    replacement.finish()
# The fixture supervisor observes the original root and pipes. It does not
# discharge the production charge, whose creation result remains unobserved.
process.stdin.close()
code=process.wait(timeout=10)
stdout=process.stdout.read();stderr=process.stderr.read()
process.stdout.close();process.stderr.close()
if os.name=="nt":process._handle.Close()
result=dict(cut=cut,original_pid=process.pid,alive_at_cut=alive,
    production_receipt_exists=receipt_exists,replacement_refused=replacement_refused,
    original_wait_observed=True,exit_code=code,stdout_eof=stdout==b"",stderr_eof=stderr==b"",
    pending_creation_retained=owners[0].pending is not None,helper_pid=os.getpid())
sys.stdout.write(json.dumps(result,separators=(",",":"))+"\n");sys.stdout.flush()
os._exit(0)
'''
        process = subprocess.Popen([sys.executable, "-I", "-S", "-B", "-c", program,
                                    str(SOURCE), str(self.root)],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        stdout, stderr = process.communicate(timeout=20)
        self.assertEqual(process.returncode, 0, stderr.decode())
        self.assertEqual(stderr, b"")
        observed = json.loads(stdout)
        self.foundation_observations = observed
        self.assertEqual(observed["helper_pid"], process.pid)
        self.assertEqual(observed["cut"], "retained")
        self.assertTrue(observed["alive_at_cut"])
        self.assertFalse(observed["production_receipt_exists"])
        self.assertTrue(observed["replacement_refused"] and observed["pending_creation_retained"])
        self.assertTrue(observed["original_wait_observed"] and observed["stdout_eof"] and observed["stderr_eof"])
        self.assertEqual(observed["exit_code"], 125)


if __name__ == "__main__":
    unittest.main()
