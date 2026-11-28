"""Run directly with Python 3 and Node on PATH. Both bindings carry the same requests."""

import contextlib
import itertools
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import struct
import subprocess
import sys
import unittest
import uuid

from framing import MAX_FRAME, read_frame, write_frame

HERE = Path(__file__).resolve().parent
GUESTS = {"python": [sys.executable, "-B", str(HERE / "guest.py")],
          "javascript": [shutil.which("node") or "node", str(HERE / "guest.mjs")]}
MATRIX = tuple(itertools.product(GUESTS, ("stdio", "tcp")))
VALUE_FIXTURES = json.loads((HERE.parents[1] / "priv/contract/values-v1.json").read_text(encoding="utf-8"))
VECTORS = json.loads((HERE / "vectors.json").read_text(encoding="utf-8"))


@contextlib.contextmanager
def guest(language, binding):
    route = {"authority": "loopback", "pool": "probe", "epoch": "test",
             "slot": "first", "generation": uuid.uuid4().hex}
    with contextlib.ExitStack() as stack:
        args = [*GUESTS[language], json.dumps(route)]
        if binding == "tcp":
            listener = stack.enter_context(socket.socket())
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            listener.settimeout(5)
            args.append(str(listener.getsockname()[1]))
        proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0,
                                env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"})
        def reap():
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)
        stack.callback(reap)
        stack.enter_context(proc.stdin)
        stack.enter_context(proc.stdout)
        if binding == "tcp":
            conn, _ = listener.accept()
            stack.enter_context(conn)
            conn.settimeout(5)
            reader = writer = stack.enter_context(conn.makefile("rwb", buffering=0))
        else:
            reader, writer = proc.stdout, proc.stdin
        yield proc, route, reader, writer


class ProbeMatrix(unittest.TestCase):
    def setUp(self):
        # A blocked reply on a pipe must not hang a CI worker indefinitely.
        def timeout(*_):
            raise TimeoutError("guest did not answer")
        old = signal.signal(signal.SIGALRM, timeout)
        self.addCleanup(signal.signal, signal.SIGALRM, old)
        self.addCleanup(signal.alarm, 0)
        signal.alarm(45)

    def call(self, route, reader, writer, opcode, payload, scope_id="main", version=1):
        request_id = uuid.uuid4().hex
        scope = {k: route[k] for k in ("authority", "pool", "epoch")}
        scope["id"] = scope_id
        operation = {"dialect": "probe", "version": version,
                     "opcode": opcode, "payload": payload}
        write_frame(writer, {"id": request_id, "contract_version": 1,
                             "route": route, "scope": scope, "operation": operation})
        reply = read_frame(reader)
        self.assertEqual(reply["id"], request_id)
        return reply["outcome"]

    def test_same_contract_across_four_real_profiles(self):
        for language, binding in MATRIX:
            with self.subTest(language=language, binding=binding), guest(language, binding) as ch:
                proc, route, reader, writer = ch
                for v in VECTORS:
                    with self.subTest(vector=v["name"]):
                        result = self.call(route, reader, writer, v["opcode"], v["payload"], version=v.get("version", 1))
                        self.assertEqual(result["status"], v["status"])
                        if "code" in v:
                            self.assertEqual(result["error"]["code"], v["code"])
                        else:
                            self.assertIsNone(result["error"])
                            self.assertEqual(result["value"], v["value"])
                # The independent JS probe covers the portable copied-value subset.
                for node in VALUE_FIXTURES["valid"]:
                    if node["t"] not in ("ext", "handle"):
                        result = self.call(route, reader, writer, "echo", node)
                        self.assertEqual(result["value"], node)
                made = self.call(route, reader, writer, "create", VECTORS[0]["payload"])
                self.assertEqual(made["status"], "completed")
                handle = made["value"]
                self.assertEqual(self.call(route, reader, writer, "use", handle)["value"], VECTORS[0]["payload"])
                self.assertEqual(self.call(route, reader, writer, "use", handle, "main:child")["status"], "rejected")
                nested = {"t": "list", "v": [handle]}
                failure = self.call(route, reader, writer, "echo", nested, "main:child")
                self.assertEqual((failure["status"], failure["error"]["code"]),
                                 ("rejected", "invalid_handle"))
                for key in ("authority", "pool", "epoch", "slot", "generation"):
                    with self.subTest(forged=key):
                        altered = {**handle, "route": {**route, key: "foreign"}}
                        failure = self.call(route, reader, writer, "use", altered)
                        self.assertEqual((failure["status"], failure["error"]["code"]),
                                         ("rejected", "invalid_handle"))
                self.assertEqual(self.call(route, reader, writer, "release", handle)["status"], "completed")
                self.assertEqual(self.call(route, reader, writer, "use", handle)["status"], "rejected")
                for _ in range(16):
                    made = self.call(route, reader, writer, "create", VECTORS[0]["payload"])
                    self.assertEqual(made["status"], "completed")
                live_handle = made["value"]
                overflow = self.call(route, reader, writer, "create", {"t": "null"})
                self.assertEqual((overflow["status"], overflow["error"]["code"]),
                                 ("rejected", "resource_limit"))
                self.assertEqual(self.call(route, reader, writer, "use", live_handle)["value"],
                                 VECTORS[0]["payload"])
                proc.kill()
                self.assertIsNotNone(proc.wait(timeout=5))
                self.assertIsNone(read_frame(reader))
            with self.subTest(language=language, binding=binding, restart=True), guest(language, binding) as ch:
                _, new_route, reader, writer = ch
                self.assertNotEqual(route["generation"], new_route["generation"])
                route = new_route
                self.assertEqual(self.call(route, reader, writer, "use", live_handle)["status"], "rejected")

    def test_invalid_length_stops_before_body_read(self):
        for language, binding in MATRIX:
            with self.subTest(language=language, binding=binding), guest(language, binding) as ch:
                proc, _, reader, writer = ch
                writer.write(struct.pack("!I", MAX_FRAME + 1))
                writer.flush()
                self.assertNotEqual(proc.wait(timeout=5), 0)
                self.assertIsNone(read_frame(reader))


if __name__ == "__main__":
    unittest.main(verbosity=2)
