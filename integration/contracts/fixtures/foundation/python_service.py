"""Fresh externally owned Python SDK process with independent effect receipts.

Run with an isolated interpreter (-I) from verified installed wheels. The only
transport instrumentation publishes the actual port after the production TLS
listener binds; it cannot change authentication, candidate budget or any end.
"""
from __future__ import annotations
import json
import os
from pathlib import Path
import struct
import sys
from time import monotonic
from snakepit_guest import require
from snakepit_guest.context import GuestDescriptor, Complete, Unresolved, Refused, thaw
from snakepit_guest.driver import serve
from snakepit_guest.transport import (TransportConfig, TLSCredentials, TLSServer,
                                     PosixIO, WindowsIO, _PipeWorker, write_all)

def main() -> None:
    require(len(sys.argv) == 2)
    config = json.loads(Path(sys.argv[1]).read_bytes())
    require(set(config) == {"descriptor", "transport", "journal", "repeat", "repeat_active", "cleanup", "observe", "factory_failure"})
    journal = Path(config["journal"])
    def mark(kind, value=None):
        line = json.dumps({"kind": kind, "pid": os.getpid(), "value": value}, separators=(",", ":")).encode() + b"\n"
        require(len(line) <= 4096)
        with journal.open("ab", buffering=0) as out:
            out.write(line)
            os.fsync(out.fileno())
    if config["observe"] in ("ready", "blocked"):
        original = TLSServer.__init__
        def observed(self, selected, end):
            original(self, selected, end)
            worker = _PipeWorker(end) if os.name == "nt" else None
            reader = os.open(os.devnull, os.O_RDONLY)
            blocked_reader = None
            if config["observe"] == "blocked":
                blocked_reader, writer = os.pipe()
                os.set_inheritable(blocked_reader, False)
                os.set_blocking(writer, False)
                total = 0
                while True:
                    try:
                        os.write(writer, b"x")
                        total += 1
                        require(total <= 1_048_576)
                    except BlockingIOError:
                        break
                os.set_blocking(writer, True)
            else:
                writer = os.dup(1)
            io = WindowsIO(worker, reader, writer) if worker else PosixIO(reader, writer)
            try:
                write_all(io, b"PRDY" + struct.pack(">H", self.listener.getsockname()[1]), end)
            except BaseException:
                self.close(end)
                raise
            finally:
                try:
                    io.close(end)
                finally:
                    if worker is not None:
                        worker.close()
                    if blocked_reader is not None:
                        os.close(blocked_reader)
        TLSServer.__init__ = observed
    descriptor = GuestDescriptor(**config["descriptor"])
    transport_values = dict(config["transport"])
    transport_values["credentials"] = TLSCredentials(**transport_values["credentials"])
    transport = TransportConfig(**transport_values)
    class Handler:
        def __init__(self, context):
            self.context = context
            self.signal_commit = False
            mark("factory_entered")
            if config["repeat_active"]:
                def forbidden_factory(_):
                    mark("second_factory_entered")
                    raise AssertionError("active one-use guard entered a second factory")
                repeated = serve(descriptor, forbidden_factory, transport=transport)
                mark("repeat_active", {"reason": repeated.reason, "cleanup": repeated.cleanup.to_wire()})
                require(repeated.reason == "initialization_failed" and
                        repeated.cleanup.to_wire() == {"state": "unresolved", "reason_code": "cleanup_unknown"})
            if config["factory_failure"]:
                raise RuntimeError("selected partial factory failure")
            mark("constructed", thaw(context.fence))
        def prepare(self, operation, scope):
            if scope is not None or operation["namespace"] != "app.foundation/1" or operation["name"] not in ("echo", "hold", "fail", "invalid"):
                raise Refused({"code": "unapproved_operation", "message": "", "details": {"type": "map", "value": []}})
            return operation["name"], operation["payload"]
        def invoke(self, prepared, budget_ms):
            name, value = prepared
            mark("effect", {"budget_positive": budget_ms > 0})
            if name == "hold":
                self.signal_commit = True
                os.write(1, b"PEFX")
                require(sys.stdin.buffer.read(1) == b"R")
            if name == "fail":
                return {"type": "null"}, {
                    "code": "foreign_error", "message": "selected foreign error",
                    "details": {"type": "map", "value": []},
                }
            if name == "invalid":
                return object(), None
            return value, None
        def commit(self, staged):
            mark("committed")
            if self.signal_commit:
                os.write(1, b"PCOM")
                self.signal_commit = False
        def abort(self, staged):
            mark("aborted")
            return Complete()
        def close_all(self):
            mark("closed")
            return Complete() if config["cleanup"] == "complete" else Unresolved("finalizer_failed")
    result = serve(descriptor, Handler, transport=transport)
    mark("terminated", {"reason": result.reason, "cleanup": result.cleanup.to_wire()})
    if config["repeat"]:
        repeated = serve(descriptor, Handler, transport=transport)
        mark("repeat", {"reason": repeated.reason, "cleanup": repeated.cleanup.to_wire()})
    packet = json.dumps({"reason": result.reason, "cleanup": result.cleanup.to_wire()}, separators=(",", ":")).encode()
    os.write(1, b"PDON" + struct.pack(">I", len(packet)) + packet)
    # This external owner's wrapper remains alive after SDK close. Only the
    # fixture owner can release it; Endpoint.disconnect has no process authority.
    require(sys.stdin.buffer.read(1) == b"E")

if __name__ == "__main__":
    main()
