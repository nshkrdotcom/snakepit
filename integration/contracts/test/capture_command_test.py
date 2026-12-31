"""Actual subprocess-channel regression tests, independent of Cargo availability."""
from __future__ import annotations

import asyncio
import errno
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest

HELPER = Path(__file__).absolute().parents[1] / "qualification/packages/fixtures/capture_command.py"


class CapturedChannels(unittest.TestCase):
    def run_child(self, source, *, limit=8192, timeout=10000, environment=None):
        temporary = tempfile.TemporaryDirectory(prefix="package-channel-")
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name).absolute()
        child = root / "child.py"
        child.write_text(source, encoding="utf-8")
        config = {"schema": "snake.packages.command/1", "executable": sys.executable,
                  "args": ["-I", str(child)], "cwd": str(root), "environment": environment or {},
                  "limit": limit, "timeout_ms": timeout, "stdout": str(root / "stdout"),
                  "stderr": str(root / "stderr"), "receipt": str(root / "receipt.json")}
        input_path = root / "input.json"
        input_path.write_text(json.dumps(config), encoding="utf-8")
        executed = subprocess.run([sys.executable, "-I", str(HELPER), str(input_path)],
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=20)
        self.assertEqual(executed.returncode, 0, executed.stderr.decode())
        result = json.loads((root / "receipt.json").read_text())
        self.assertEqual(result["input_sha256"], hashlib.sha256(input_path.read_bytes()).hexdigest())
        return root, result

    def test_warning_cannot_corrupt_machine_json_or_disappear(self):
        root, result = self.run_child('import sys\nprint(\'{"packages":[]}\')\nprint("warning: real diagnostic", file=sys.stderr)\n')
        self.assertEqual(json.loads((root / "stdout").read_text()), {"packages": []})
        self.assertEqual((root / "stderr").read_text(), "warning: real diagnostic\n")
        self.assertEqual((result["state"], result["exit"]), ("exited", 0))
        for name in ("stdout", "stderr"):
            self.assertEqual(result["channels"][name]["sha256"], hashlib.sha256((root / name).read_bytes()).hexdigest())

    def test_nonzero_exit_retains_separate_machine_channel(self):
        root, result = self.run_child('import sys\nprint("src/lib.rs")\nprint("package failure", file=sys.stderr)\nsys.exit(7)\n')
        self.assertEqual((result["state"], result["exit"]), ("exited", 7))
        self.assertTrue(result["root_exit_observed"])
        self.assertEqual((root / "stdout").read_text(), "src/lib.rs\n")
        self.assertEqual(result["descendant_cessation"], "not_inferred")

    def test_output_limit_fails_and_never_returns_partial_success(self):
        root, result = self.run_child('import sys\nsys.stdout.write("x" * 65536)\nsys.stdout.flush()\n', limit=32)
        self.assertEqual(result["state"], "output_limit")
        self.assertIsNone(result["channels"])
        self.assertLessEqual((root / "stdout").stat().st_size, 32)

    def test_deadline_is_failed_even_after_owned_root_is_killed(self):
        _root, result = self.run_child('import threading\nprint("started", flush=True)\nthreading.Event().wait()\n', timeout=250)
        self.assertEqual(result["state"], "deadline")
        self.assertTrue(result["root_exit_observed"])
        self.assertIsNone(result["channels"])
        self.assertEqual(result["descendant_cessation"], "not_inferred")


class CapturedOwnership(unittest.IsolatedAsyncioTestCase):
    """Real children with bounded faults at the owning helper's effect edges.

    Every case has private paths and an asyncio facade scoped to its freshly
    imported helper. Events/pipe receipts establish order; watchdogs only fail a
    missing causal event. No global environment, clock or subprocess function is
    changed, and no test infers descendant cessation from root exit.
    """

    async def asyncSetUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="package-ownership-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve(strict=True)
        spec = importlib.util.spec_from_file_location("owned_capture_fixture", HELPER)
        self.helper = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.helper)
        self.children = []
        self.invocations = []
        self.release_events = []
        self.stderr = io.StringIO()
        self.helper.sys = SimpleNamespace(**vars(sys))
        self.helper.sys.stderr = self.stderr
        self.effects = SimpleNamespace(**vars(asyncio))
        self.effects.create_subprocess_exec = self.acquire
        self.helper.asyncio = self.effects
        self.python = str(Path(sys.executable).resolve(strict=True))

    async def asyncTearDown(self):
        # A failing ownership assertion must not leave its private fixture alive.
        # This is test cleanup, never evidence that the helper passed the case.
        for event in self.release_events:
            event.set()
        for task in self.invocations:
            if not task.done():
                task.cancel()
        for child in self.children:
            if child.returncode is None:
                try:
                    child.kill()
                except ProcessLookupError:
                    pass
            await asyncio.wait_for(child.wait(), 5)
        if self.invocations:
            await asyncio.wait_for(asyncio.gather(*self.invocations, return_exceptions=True), 5)

    def configuration(self, source, *, timeout=10000):
        script = self.root / "child.py"
        script.write_text(source, encoding="utf-8")
        return {"schema": "snake.packages.command/1", "executable": self.python,
                "args": ["-I", str(script)], "cwd": str(self.root), "environment": {},
                "limit": 8192, "timeout_ms": timeout, "stdout": str(self.root / "stdout"),
                "stderr": str(self.root / "stderr"), "receipt": str(self.root / "receipt.json")}

    async def acquire(self, *args, **kwargs):
        child = await asyncio.create_subprocess_exec(*args, **kwargs)
        self.children.append(child)
        return child

    async def ready_child(self, *args, **kwargs):
        child = await self.acquire(*args, **kwargs)
        self.assertEqual(await asyncio.wait_for(child.stdout.readline(), 5), b"acquired\n")
        self.assertIsNone(child.returncode)
        return child

    def invoke(self, config):
        input_sha = hashlib.sha256(json.dumps(config, sort_keys=True).encode()).hexdigest()
        task = asyncio.create_task(self.helper.run(config, input_sha))
        self.invocations.append(task)
        return task

    async def finish(self, task):
        return await asyncio.wait_for(asyncio.shield(task), 10)

    def path_open(self, selected, action):
        class EffectPath:
            def __init__(self, value):
                self.path = value

            def __getattr__(self, name):
                return getattr(self.path, name)

            def open(self, *args, **kwargs):
                return action(self.path, *args, **kwargs)

        self.helper.Path = lambda value: EffectPath(Path(value)) if Path(value) == selected else Path(value)

    async def observed_root(self, receipt):
        self.assertEqual(len(self.children), 1)
        child = self.children[0]
        self.assertEqual(receipt["os_pid"], child.pid)
        self.assertTrue(receipt["root_exit_observed"])
        self.assertTrue(receipt["output_complete"])
        self.assertIsNotNone(child.returncode)
        self.assertEqual(receipt["exit"], child.returncode)
        self.assertEqual(await asyncio.wait_for(child.wait(), 1), child.returncode)
        self.assertEqual(receipt["descendant_cessation"], "not_inferred")
        if os.name == "posix":
            with self.assertRaises(ChildProcessError):
                os.waitpid(child.pid, os.WNOHANG)

    async def test_post_spawn_output_open_error_kills_and_reaps_owned_child(self):
        config = self.configuration('import threading\nprint("acquired", flush=True)\nthreading.Event().wait()\n')
        self.effects.create_subprocess_exec = self.ready_child
        faulted = []

        def refuse_output(path, mode, *args, **kwargs):
            self.assertEqual(mode, "xb")
            self.assertEqual(len(self.children), 1)
            self.assertIsNone(self.children[0].returncode)
            faulted.append(path)
            raise OSError(errno.EIO, "owned output open fault")

        self.path_open(Path(config["stdout"]), refuse_output)
        receipt = await self.finish(self.invoke(config))
        self.assertEqual(faulted, [Path(config["stdout"])])
        self.assertEqual((receipt["state"], receipt["failure"]), ("io_or_process_error", "OSError"))
        self.assertIsNone(receipt["channels"])
        await self.observed_root(receipt)
        self.assertEqual(json.loads(Path(config["receipt"]).read_text()), receipt)

    async def test_post_spawn_output_fsync_error_kills_live_root(self):
        config = self.configuration('import os, threading\nprint("acquired", flush=True)\nos.close(1)\nthreading.Event().wait()\n')
        self.effects.create_subprocess_exec = self.ready_child
        output_fd, faulted = [], []

        def record_output(path, mode, *args, **kwargs):
            stream = path.open(mode, *args, **kwargs)
            output_fd.append(stream.fileno())
            return stream

        def fail_output_fsync(fd):
            if not faulted and output_fd == [fd]:
                self.assertIsNone(self.children[0].returncode)
                faulted.append(fd)
                raise OSError(errno.EIO, "owned output fsync fault")
            return os.fsync(fd)

        self.path_open(Path(config["stdout"]), record_output)
        self.helper.os = SimpleNamespace(**vars(os))
        self.helper.os.fsync = fail_output_fsync
        receipt = await self.finish(self.invoke(config))
        self.assertEqual(len(faulted), 1)
        self.assertEqual((receipt["state"], receipt["failure"]), ("io_or_process_error", "OSError"))
        self.assertIsNone(receipt["channels"])
        await self.observed_root(receipt)

    async def test_cancellation_during_delayed_create_retains_acquired_child(self):
        config = self.configuration('import threading\nprint("acquired", flush=True)\nthreading.Event().wait()\n')
        acquired, release = asyncio.Event(), asyncio.Event()
        self.release_events.append(release)

        async def delayed(*args, **kwargs):
            child = await self.ready_child(*args, **kwargs)
            acquired.set()
            await release.wait()
            return child

        self.effects.create_subprocess_exec = delayed
        task = self.invoke(config)
        await asyncio.wait_for(acquired.wait(), 5)
        task.cancel()
        release.set()
        receipt = await self.finish(task)
        self.assertEqual(receipt["state"], "cancelled")
        self.assertIsNone(receipt["channels"])
        await self.observed_root(receipt)
        self.assertEqual(json.loads(Path(config["receipt"]).read_text()), receipt)

    async def test_cancellation_after_capture_opens_retains_root_receipt(self):
        config = self.configuration('import threading\nprint("acquired", flush=True)\nthreading.Event().wait()\n')
        self.effects.create_subprocess_exec = self.ready_child
        opened = asyncio.Event()

        def observe_open(path, mode, *args, **kwargs):
            stream = path.open(mode, *args, **kwargs)
            opened.set()
            return stream

        self.path_open(Path(config["stdout"]), observe_open)
        task = self.invoke(config)
        await asyncio.wait_for(opened.wait(), 5)
        task.cancel()
        receipt = await self.finish(task)
        self.assertEqual(receipt["state"], "cancelled")
        await self.observed_root(receipt)

    async def held_termination(self, refuse):
        loop = asyncio.get_running_loop()
        connected = loop.create_future()

        async def accepted(reader, writer):
            self.assertEqual(await reader.readexactly(7), b"entered")
            connected.set_result(writer)

        server = await asyncio.start_server(accepted, "127.0.0.1", 0)
        address = server.sockets[0].getsockname()
        config = self.configuration(
            "import socket\n"
            f"with socket.create_connection({address!r}) as control:\n"
            " print('acquired', flush=True)\n"
            " control.sendall(b'entered')\n"
            " assert control.recv(1) == b'R'\n")
        kill_requested, opened = asyncio.Event(), asyncio.Event()
        actual_kill = []

        async def acquired(*args, **kwargs):
            child = await self.ready_child(*args, **kwargs)
            actual_kill.append(child.kill)

            def incomplete_termination():
                self.assertIsNone(child.returncode)
                kill_requested.set()
                if refuse:
                    raise OSError(errno.EPERM, "original termination not available")

            child.kill = incomplete_termination
            return child

        def output_open(path, mode, *args, **kwargs):
            value = path.open(mode, *args, **kwargs)
            opened.set()
            return value

        self.effects.create_subprocess_exec = acquired
        self.path_open(Path(config["stdout"]), output_open)
        writer = None
        try:
            task = self.invoke(config)
            writer = await asyncio.wait_for(connected, 5)
            await asyncio.wait_for(opened.wait(), 5)
            original = Path(config["receipt"] + ".acquisition-intent.json").read_bytes()
            task.cancel()
            await asyncio.wait_for(kill_requested.wait(), 5)
            # This actual child is held on its independent socket after the
            # original kill call. Neither accepted intent nor failure releases
            # the helper's original wait, pipes or immutable acquisition.
            self.assertIsNone(self.children[0].returncode)
            self.assertFalse(task.done())
            self.assertFalse(Path(config["receipt"]).exists())
            self.assertEqual(Path(config["receipt"] + ".acquisition-intent.json").read_bytes(), original)
            writer.write(b"R")
            await writer.drain()
            receipt = await self.finish(task)
            self.assertEqual((receipt["state"], receipt["failure"]), ("cancelled", "CancelledError"))
            await self.observed_root(receipt)
        finally:
            if actual_kill:
                self.children[0].kill = actual_kill[0]
            if writer is not None:
                writer.close()
                await writer.wait_closed()
            server.close()
            await server.wait_closed()

    async def test_failed_kill_retains_original_child_until_external_release(self):
        await self.held_termination(refuse=True)

    async def test_accepted_kill_without_exit_retains_original_child(self):
        await self.held_termination(refuse=False)

    async def test_observed_root_exit_does_not_release_held_original_reader(self):
        config = self.configuration('print("complete", flush=True)\n')
        root_exited, eof_held, release, joined = (asyncio.Event() for _ in range(4))
        self.release_events.append(release)
        actual_retain = self.helper.retain_owner

        async def retained(future):
            if root_exited.is_set() and eof_held.is_set():
                joined.set()
            return await actual_retain(future)

        async def acquired(*args, **kwargs):
            child = await self.acquire(*args, **kwargs)
            original_reader, original_wait = child.stdout, child.wait

            class HeldReader:
                async def read(self, size):
                    result = await original_reader.read(size)
                    if not result:
                        eof_held.set()
                        await release.wait()
                    return result

            async def observed_wait():
                code = await original_wait()
                root_exited.set()
                return code

            child.stdout, child.wait = HeldReader(), observed_wait
            return child

        self.helper.retain_owner = retained
        self.effects.create_subprocess_exec = acquired
        task = self.invoke(config)
        await asyncio.wait_for(root_exited.wait(), 5)
        await asyncio.wait_for(eof_held.wait(), 5)
        self.assertEqual(self.children[0].returncode, 0)
        task.cancel()
        await asyncio.wait_for(joined.wait(), 5)
        self.assertFalse(task.done())
        self.assertFalse(Path(config["receipt"]).exists())
        release.set()
        receipt = await self.finish(task)
        self.assertEqual(receipt["state"], "cancelled")
        await self.observed_root(receipt)

    async def held_original_observer(self, which, fault):
        """A failed wait edge retains the same actual child and both pipes.

        The first original observer is faulted only after the actual child is
        held on a separate TCP barrier. A second observation of that same
        object is allowed to finish only after the test releases the child.
        """
        connected = asyncio.get_running_loop().create_future()
        entered, release_fault, reobserved, kill_requested = (asyncio.Event() for _ in range(4))
        self.release_events.append(release_fault)
        observers, actual_kill, observations = [], [], []

        async def accepted(reader, writer):
            self.assertEqual(await reader.readexactly(7), b"entered")
            connected.set_result(writer)

        server = await asyncio.start_server(accepted, "127.0.0.1", 0)
        address = server.sockets[0].getsockname()
        config = self.configuration(
            "import socket\n"
            f"with socket.create_connection({address!r}) as control:\n"
            " print('acquired', flush=True)\n"
            " control.sendall(b'entered')\n"
            " assert control.recv(1) == b'R'\n")

        async def acquired(*args, **kwargs):
            child = await self.ready_child(*args, **kwargs)
            original_reader, original_wait = child.stdout, child.wait
            actual_kill.append(child.kill)

            def accepted_termination():
                self.assertIsNone(child.returncode)
                kill_requested.set()

            async def observe(original, *arguments):
                observations.append(original)
                if len(observations) == 1:
                    observers.append(asyncio.current_task())
                    entered.set()
                    await release_fault.wait()
                    raise RuntimeError("bounded original observer failure")
                reobserved.set()
                return await original(*arguments)

            class OriginalReader:
                async def read(self, size):
                    return await observe(original_reader.read, size)

            async def wait_original():
                return await observe(original_wait)

            if which == "reader":
                child.stdout = OriginalReader()
            else:
                child.wait = wait_original
            child.kill = accepted_termination
            return child

        self.effects.create_subprocess_exec = acquired
        writer = None
        try:
            task = self.invoke(config)
            writer = await asyncio.wait_for(connected, 5)
            await asyncio.wait_for(entered.wait(), 5)
            original_intent = Path(config["receipt"] + ".acquisition-intent.json").read_bytes()
            if fault == "cancelled":
                # Cancel the actual original reader task, not the helper waiter
                # and not a fabricated CancelledError returned by a model.
                self.assertTrue(observers[0].cancel())
            else:
                release_fault.set()
            await asyncio.wait_for(reobserved.wait(), 5)
            await asyncio.wait_for(kill_requested.wait(), 5)
            self.assertEqual(len(self.children), 1)
            self.assertEqual(len(observations), 2)
            self.assertEqual(observations[0], observations[1])
            self.assertIsNone(self.children[0].returncode)
            self.assertFalse(task.done())
            self.assertFalse(Path(config["receipt"]).exists())
            self.assertEqual(Path(config["receipt"] + ".acquisition-intent.json").read_bytes(), original_intent)
            writer.write(b"R")
            await writer.drain()
            receipt = await self.finish(task)
            expected = ("cancelled", "CancelledError") if fault == "cancelled" else ("io_or_process_error", "RuntimeError")
            self.assertEqual((receipt["state"], receipt["failure"]), expected)
            self.assertIsNone(receipt["channels"])
            await self.observed_root(receipt)
        finally:
            if actual_kill:
                self.children[0].kill = actual_kill[0]
            if writer is not None:
                writer.close()
                await writer.wait_closed()
            server.close()
            await server.wait_closed()

    async def test_runtime_reader_failure_retains_all_original_owners(self):
        await self.held_original_observer("reader", "runtime")

    async def test_cancelled_original_reader_retains_actual_child_and_sibling(self):
        await self.held_original_observer("reader", "cancelled")

    async def test_runtime_original_wait_failure_retains_actual_child_and_readers(self):
        await self.held_original_observer("wait", "runtime")

    async def test_repeated_cancellation_during_creation_cleanup_keeps_child(self):
        config = self.configuration('import threading\nprint("acquired", flush=True)\nthreading.Event().wait()\n')
        acquired, release, cleanup_waiting = asyncio.Event(), asyncio.Event(), asyncio.Event()
        self.release_events.append(release)
        shields = []

        async def delayed(*args, **kwargs):
            child = await self.ready_child(*args, **kwargs)
            acquired.set()
            await release.wait()
            return child

        def observe_shield(value):
            shields.append(value)
            if len(shields) == 2:
                cleanup_waiting.set()
            return asyncio.shield(value)

        self.effects.create_subprocess_exec = delayed
        self.effects.shield = observe_shield
        task = self.invoke(config)
        await asyncio.wait_for(acquired.wait(), 5)
        task.cancel()
        await asyncio.wait_for(cleanup_waiting.wait(), 5)
        task.cancel()
        release.set()
        receipt = await self.finish(task)
        self.assertEqual(receipt["state"], "cancelled")
        await self.observed_root(receipt)

    async def test_late_create_return_uses_original_end_for_cleanup_only(self):
        config = self.configuration('import threading\nprint("acquired", flush=True)\nthreading.Event().wait()\n', timeout=100)
        loop = asyncio.get_running_loop()
        offset = [0.0]
        self.effects.get_running_loop = lambda: SimpleNamespace(time=lambda: loop.time() + offset[0])

        async def late_return(*args, **kwargs):
            child = await self.ready_child(*args, **kwargs)
            # Controlled clock transition occurs after actual OS acquisition;
            # no sleep or timing race is used as the causal witness.
            offset[0] = 1.0
            return child

        self.effects.create_subprocess_exec = late_return
        receipt = await self.finish(self.invoke(config))
        self.assertEqual((receipt["state"], receipt["original_timeout_ms"]), ("deadline", 100))
        self.assertGreaterEqual(receipt["elapsed_ms"], 1000)
        self.assertIsNone(receipt["channels"])
        await self.observed_root(receipt)
        self.assertNotEqual(receipt["exit"], 0)

    async def test_intent_and_deadline_pending_record_retain_one_late_acquisition(self):
        config = self.configuration('import threading\nprint("acquired", flush=True)\nthreading.Event().wait()\n', timeout=1000)
        intent_path = Path(config["receipt"] + ".acquisition-intent.json")
        pending_path = Path(config["receipt"] + ".acquisition-pending.json")
        final_path = Path(config["receipt"])
        acquired, pending_written, release = asyncio.Event(), asyncio.Event(), asyncio.Event()
        self.release_events.append(release)
        originals, launches, creation_owners = {}, [], []
        actual_record = self.helper.acquisition_record

        def observe_durable_record(*args, **kwargs):
            path = actual_record(*args, **kwargs)
            # The real producer has closed and fsynced the separate file before
            # this barrier. The event does not substitute for its actual bytes.
            raw = Path(path).read_bytes()
            record = json.loads(raw)
            originals[record["phase"]] = raw
            if record["phase"] == "pending":
                pending_written.set()
            return path

        async def hold_acquired_return(*args, **kwargs):
            # This executes before the actual create call: intent must already
            # identify the original attempt and owner, without a fictional PID.
            raw = intent_path.read_bytes()
            intent = json.loads(raw)
            self.assertEqual(raw, originals["intent"])
            self.assertEqual(intent["schema"], "snake.packages.command-acquisition/1")
            self.assertEqual(intent["phase"], "intent")
            self.assertRegex(intent["attempt"], r"\A[0-9a-f]{32}\Z")
            self.assertEqual(intent["owner_pid"], os.getpid())
            self.assertIsNone(intent["child_pid"])
            self.assertEqual(intent["physical_completion"], "unresolved")
            self.assertEqual(intent["original_timeout_ms"], 1000)
            self.assertEqual(intent["descendant_cessation"], "not_inferred")
            self.assertFalse(pending_path.exists())
            self.assertFalse(final_path.exists())
            launches.append(intent["attempt"])
            creation_owners.append(asyncio.current_task())
            child = await self.ready_child(*args, **kwargs)
            acquired.set()
            await release.wait()
            return child

        self.helper.acquisition_record = observe_durable_record
        self.effects.create_subprocess_exec = hold_acquired_return
        task = self.invoke(config)
        await asyncio.wait_for(acquired.wait(), 5)
        self.assertFalse(pending_written.is_set(), "fixture acquisition must precede the deadline cut")
        # Await the actual original timeout's durable record; no test sleep,
        # polling loop or clock substitution determines this history.
        await asyncio.wait_for(pending_written.wait(), 5)
        intent = json.loads(originals["intent"])
        pending = json.loads(originals["pending"])
        self.assertGreaterEqual(asyncio.get_running_loop().time() * 1000,
                                intent["original_end_monotonic_ms"])
        self.assertEqual(pending, dict(intent, phase="pending"))
        self.assertEqual(intent_path.read_bytes(), originals["intent"])
        self.assertEqual(pending_path.read_bytes(), originals["pending"])
        self.assertEqual(launches, [intent["attempt"]])
        self.assertEqual(len(creation_owners), 1)
        self.assertFalse(creation_owners[0].done())
        self.assertFalse(creation_owners[0].cancelled())
        self.assertFalse(task.done())
        self.assertIsNone(self.children[0].returncode)
        self.assertFalse(final_path.exists())
        self.assertFalse(Path(config["stdout"]).exists())
        self.assertFalse(Path(config["stderr"]).exists())

        release.set()
        receipt = await self.finish(task)
        self.assertEqual((receipt["state"], receipt["failure"]), ("deadline", "TimeoutError"))
        self.assertEqual(receipt["attempt"], intent["attempt"])
        self.assertEqual(receipt["owner_pid"], intent["owner_pid"])
        self.assertEqual(receipt["acquisition_intent"], str(intent_path))
        self.assertEqual(receipt["input_sha256"], intent["input_sha256"])
        self.assertEqual(receipt["executable_sha256"], intent["executable_sha256"])
        self.assertEqual(receipt["original_timeout_ms"], intent["original_timeout_ms"])
        self.assertIsNone(receipt["channels"])
        await self.observed_root(receipt)
        self.assertNotEqual(receipt["exit"], 0)
        self.assertEqual(launches, [intent["attempt"]])
        self.assertEqual(intent_path.read_bytes(), originals["intent"])
        self.assertEqual(pending_path.read_bytes(), originals["pending"])
        self.assertEqual(json.loads(final_path.read_text()), receipt)
        self.assertEqual(len({intent_path, pending_path, final_path}), 3)
        ownership = [json.loads(line) for line in self.stderr.getvalue().splitlines()]
        self.assertEqual(ownership[0], pending)
        self.assertEqual(ownership[-1]["os_pid"], self.children[0].pid)
        self.assertEqual(ownership[-1]["state"], "deadline")
        self.assertTrue(ownership[-1]["root_exit_observed"])

    async def test_nonregular_executable_refuses_before_any_child_acquisition(self):
        config = self.configuration('raise AssertionError("must never execute")\n')
        config["executable"] = str(self.root)
        with self.assertRaisesRegex(ValueError, "bounded regular executable"):
            await self.finish(self.invoke(config))
        self.assertEqual(self.children, [])
        self.assertFalse(Path(config["stdout"]).exists())
        self.assertFalse(Path(config["receipt"]).exists())

    async def test_actual_executable_hash_is_pinned_before_launch(self):
        config = self.configuration('print("done")\n')
        actual_hash = hashlib.sha256(Path(self.python).read_bytes()).hexdigest()
        original_pin, order = self.helper.executable_pin, []

        def observe_pin(path):
            value = original_pin(path)
            order.append(("pin", value))
            return value

        async def observed_create(*args, **kwargs):
            self.assertEqual(order, [("pin", actual_hash)])
            order.append(("create", None))
            return await self.acquire(*args, **kwargs)

        self.helper.executable_pin = observe_pin
        self.effects.create_subprocess_exec = observed_create
        receipt = await self.finish(self.invoke(config))
        self.assertEqual(order, [("pin", actual_hash), ("create", None), ("pin", actual_hash)])
        self.assertEqual(receipt["executable_sha256"], actual_hash)
        self.assertEqual((receipt["state"], receipt["exit"]), ("exited", 0))
        await self.observed_root(receipt)

    def copied_python(self):
        executable = self.root / ("owned-python.exe" if os.name == "nt" else "owned-python")
        shutil.copy2(self.python, executable)
        if os.name == "nt":
            # A copied Windows interpreter needs its real runtime DLLs. The
            # fixture uses the provisioned installation; it downloads nothing.
            base = Path(sys.base_prefix)
            names = [f"python{sys.version_info.major}{sys.version_info.minor}.dll", "python3.dll",
                     "vcruntime140.dll", "vcruntime140_1.dll"]
            for name in names:
                source = base / name
                if source.is_file():
                    shutil.copy2(source, self.root / name)
        return executable

    async def test_actual_owned_executable_byte_change_refuses_success(self):
        config = self.configuration('print("done")\n')
        executable = self.copied_python()
        config["executable"] = str(executable)
        config["args"] = [str(self.root / "child.py")]
        config["environment"] = {"PYTHONHOME": sys.base_prefix, "PYTHONPATH": None}
        original_hash = hashlib.sha256(executable.read_bytes()).hexdigest()
        changed = []

        async def change_after_observed_exit(*args, **kwargs):
            child = await self.acquire(*args, **kwargs)
            actual_wait = child.wait

            async def wait_then_change():
                code = await actual_wait()
                if not changed:
                    with executable.open("ab") as stream:
                        stream.write(b"owned causal executable change\n")
                        stream.flush()
                        os.fsync(stream.fileno())
                    changed.append(hashlib.sha256(executable.read_bytes()).hexdigest())
                return code

            child.wait = wait_then_change
            return child

        self.effects.create_subprocess_exec = change_after_observed_exit
        receipt = await self.finish(self.invoke(config))
        self.assertEqual(len(changed), 1)
        self.assertNotEqual(changed[0], original_hash)
        self.assertEqual(receipt["executable_sha256"], original_hash)
        self.assertEqual(receipt["state"], "executable_changed")
        self.assertEqual(receipt["exit"], 0)
        self.assertIsNone(receipt["channels"])
        await self.observed_root(receipt)

    async def test_prior_failure_survives_actual_executable_pin_drift(self):
        config = self.configuration('import sys\nsys.stdout.write("x" * 65536)\nsys.stdout.flush()\n')
        executable = self.copied_python()
        config.update(executable=str(executable), args=[str(self.root / "child.py")],
                      environment={"PYTHONHOME": sys.base_prefix, "PYTHONPATH": None}, limit=32)
        original_hash = hashlib.sha256(executable.read_bytes()).hexdigest()
        changed = []

        async def change_after_observed_exit(*args, **kwargs):
            child = await self.acquire(*args, **kwargs)
            actual_wait = child.wait

            async def wait_then_change():
                code = await actual_wait()
                if not changed:
                    with executable.open("ab") as stream:
                        stream.write(b"owned post-failure executable change\n")
                        stream.flush()
                        os.fsync(stream.fileno())
                    changed.append(hashlib.sha256(executable.read_bytes()).hexdigest())
                return code

            child.wait = wait_then_change
            return child

        self.effects.create_subprocess_exec = change_after_observed_exit
        receipt = await self.finish(self.invoke(config))
        self.assertEqual(len(changed), 1)
        self.assertNotEqual(changed[0], original_hash)
        self.assertEqual(receipt["executable_sha256"], original_hash)
        self.assertEqual((receipt["state"], receipt["failure"]), ("output_limit", "OverflowError"))
        self.assertIsNone(receipt["channels"])
        await self.observed_root(receipt)

    async def test_receipt_open_failure_still_reports_actual_child_ownership(self):
        config = self.configuration('print("done")\n')

        def refuse_receipt(path, mode, *args, **kwargs):
            self.assertEqual(mode, "x")
            self.assertEqual(len(self.children), 1)
            self.assertEqual(self.children[0].returncode, 0)
            raise OSError(errno.ENOSPC, "owned receipt write fault")

        self.path_open(Path(config["receipt"]), refuse_receipt)
        with self.assertRaisesRegex(OSError, "owned receipt write fault"):
            await self.finish(self.invoke(config))
        ownership = json.loads(self.stderr.getvalue())
        self.assertEqual(ownership["os_pid"], self.children[0].pid)
        self.assertTrue(ownership["root_exit_observed"])
        self.assertEqual(ownership["descendant_cessation"], "not_inferred")
        self.assertFalse(Path(config["receipt"]).exists())
        self.assertEqual(await asyncio.wait_for(self.children[0].wait(), 1), 0)


if __name__ == "__main__":
    unittest.main()
