import io
import os
import struct
import tempfile
import unittest
from unittest.mock import patch
from snakepit_guest import FRAME, decode, encode
from snakepit_guest.driver import local, private_stream, run

SID = "4" * 32
INCARNATION = "5" * 32
SESSION = dict(worker_id="w", authority_epoch="2" * 32, domain_epoch="3" * 32,
               session_id=SID, incarnation_id=INCARNATION)


def packet(method, body):
    return encode(dict(protocol=2, kind="request", method=method, call_id="6" * 32, body=body))


def hello(worker="w", **overrides):
    body = dict(client_id="1" * 32, worker_id=worker, authority_epoch="2" * 32,
                domain_epoch="3" * 32, release_id="r", deployment_sha256="a" * 64,
                session_lifetime="linked", session_ttl_ms=None, max_frame_bytes=FRAME,
                required_capabilities=["copied", "scoped_buffer", "serial"])
    body.update(overrides)
    return packet("hello", body)


def invocation():
    trace = dict(trace_id="7" * 32, span_id="8" * 16, parent_span_id=None,
                 trace_flags="00", tracestate=None, metadata=dict(type="map", value=[]))
    req = dict(request_id="9" * 32, attempt_id="a" * 32, budget_ms=1000,
               scope=None, requirements=None, trace=trace,
               operation=dict(namespace="test", name="call", ref=None, payload=dict(type="null")))
    return packet("invoke", dict(SESSION, request=req))


class Handler:
    def __init__(self, events, fail=None, staged=None):
        self.events, self.fail = events, fail
        self.staged = staged if staged is not None else (dict(type="null"), None)
    def action(self, name):
        self.events.append(name)
        if name == self.fail:
            raise RuntimeError(name)
    def describe(self):
        self.action("describe")
        return "r", "a" * 64
    def prepare(self, operation, scope):
        self.action("prepare")
        return operation
    def invoke(self, prepared, budget):
        self.action("invoke")
        return self.staged
    def commit(self, staged): self.action("commit")
    def abort(self, staged): self.action("abort")
    def close_all(self): self.action("close")


class Sink(io.BytesIO):
    def __init__(self, events, fail=None):
        super().__init__()
        self.events, self.fail = events, fail
    def write(self, data):
        method = decode(bytes(data), linked=True)["method"]
        self.events.append("reply_" + method)
        if method == self.fail:
            raise OSError("sink")
        return super().write(data)


class Driver(unittest.TestCase):
    def run_session(self, data, handler, sink=None, source=None):
        with patch("snakepit_guest.driver.secrets.token_hex", side_effect=[SID, INCARNATION]):
            return run(handler, source if source is not None else io.BytesIO(data),
                       sink if sink is not None else io.BytesIO())

    def test_worker_utf8_byte_boundaries(self):
        for worker in ("w", "a" * 128, "a" * 129, "a" * 256, "é" * 128, "é" * 64 + "a"):
            with self.subTest(bytes=len(worker.encode())):
                events = []
                self.run_session(hello(worker) + packet("close", dict(SESSION, worker_id=worker)), Handler(events))
                self.assertEqual(events, ["describe", "close"])
        for worker in ("", "a" * 257, "é" * 129):
            with self.subTest(bytes=len(worker.encode())):
                events = []
                with self.assertRaises(ValueError):
                    self.run_session(hello(worker), Handler(events))
                self.assertEqual(events.count("close"), 1)

    def test_payload_is_validated_before_preparation(self):
        events = []
        call = decode(invocation(), linked=True)
        call["body"]["request"]["operation"]["payload"]["extra"] = True
        with self.assertRaises(ValueError):
            self.run_session(hello() + encode(call) + packet("close", SESSION), Handler(events))
        self.assertNotIn("prepare", events)
        self.assertEqual(events.count("close"), 1)

    def test_payload_aggregate_budget_precedes_foreign_invocation(self):
        events = []
        call = decode(invocation(), linked=True)
        call["body"]["request"]["operation"]["payload"] = dict(
            type="list", value=[dict(type="null") for _ in range(10000)])
        with self.assertRaises(ValueError):
            self.run_session(hello() + encode(call) + packet("close", SESSION), Handler(events))
        self.assertNotIn("prepare", events)
        self.assertEqual(events.count("close"), 1)

    def test_exact_hello_integer_type(self):
        events = []
        with self.assertRaises(ValueError):
            self.run_session(hello(max_frame_bytes=float(FRAME)) + packet("close", SESSION), Handler(events))
        self.assertEqual(events.count("close"), 1)

    def test_fragmented_source_reads_one_frame(self):
        class Fragment(io.BytesIO):
            def read(self, n=-1): return super().read(min(n, 3))
        events = []
        self.run_session(b"", Handler(events), source=Fragment(hello() + packet("close", SESSION)))
        self.assertEqual(events, ["describe", "close"])

    def test_partial_sink_writes_complete_frames(self):
        class Fragment(io.BytesIO):
            def write(self, data): return super().write(data[:3])
        events, sink = [], Fragment()
        self.run_session(hello() + packet("close", SESSION), Handler(events), sink)
        data = sink.getvalue()
        frames = []
        while data:
            size, = struct.unpack(">I", data[:4])
            frames.append(decode(data[:size + 4], linked=True))
            data = data[size + 4:]
        self.assertEqual([f["method"] for f in frames], ["hello", "close"])

    def test_staged_cleanup_is_once_on_encode_and_commit_failure(self):
        for fail, staged in (("commit", None), (None, (object(), None))):
            with self.subTest(fail=fail):
                events = []
                with self.assertRaises((ValueError, RuntimeError)):
                    self.run_session(hello() + invocation(), Handler(events, fail, staged))
                self.assertEqual(events.count("abort"), 1)
                self.assertEqual(events.count("close"), 1)
                self.assertLess(events.index("abort"), events.index("close"))

    def test_hello_write_and_eof_cleanup_once(self):
        for data, fail in ((b"", None), (hello(), None), (hello(), "hello")):
            events = []
            with self.assertRaises((ValueError, OSError)):
                self.run_session(data, Handler(events), Sink(events, fail))
            self.assertEqual(events.count("close"), 1)

    def test_committed_write_failure_closes_without_aborting_committed_value(self):
        events = []
        with self.assertRaises(OSError):
            self.run_session(hello() + invocation(), Handler(events), Sink(events, "invoke"))
        self.assertEqual(events.count("commit"), 1)
        self.assertEqual(events.count("abort"), 0)
        self.assertEqual(events.count("close"), 1)

    def test_local_close_reply_precedes_controller_eof(self):
        bootstrap = bytes(range(80))
        for trailing in (b"", b"x"):
            events, sink = [], io.BytesIO()
            data = bootstrap[48:] + hello() + packet("close", SESSION)

            class Source(io.BytesIO):
                def read(self, n=-1):
                    if self.tell() >= len(data):
                        self.assert_replied()
                    return super().read(n)
                def assert_replied(self):
                    self_test.assertEqual(events, ["describe", "close"])
                    encoded = sink.getvalue()[32:]
                    size, = struct.unpack(">I", encoded[:4])
                    self_test.assertEqual(decode(encoded[size + 4:], linked=True)["method"], "close")
                    events.append("controller_eof")

            self_test = self
            with patch("snakepit_guest.driver.secrets.token_hex", side_effect=[SID, INCARNATION]):
                if trailing:
                    with self.assertRaises(ValueError):
                        local(lambda: Handler(events), Source(data + trailing), sink, bootstrap)
                else:
                    local(lambda: Handler(events), Source(data), sink, bootstrap)
            self.assertEqual(events, ["describe", "close", "controller_eof"])

    def test_close_failure_cannot_emit_closing_reply(self):
        events = []
        with self.assertRaisesRegex(RuntimeError, "close"):
            self.run_session(hello() + packet("close", SESSION), Handler(events, "close"), Sink(events))
        self.assertEqual(events.count("close"), 1)
        self.assertNotIn("reply_close", events)

    def test_abort_or_close_error_preserves_original_failure(self):
        class Failing(Handler):
            def abort(self, staged):
                self.events.append("abort")
                raise RuntimeError("secondary abort")
            def close_all(self):
                self.events.append("close")
                raise RuntimeError("secondary close")
        events = []
        with self.assertRaises(ValueError):
            self.run_session(hello() + invocation(), Failing(events, staged=(object(), None)))
        self.assertEqual(events.count("abort"), 1)
        self.assertEqual(events.count("close"), 1)

    def test_private_protocol_duplicate_is_not_inheritable(self):
        with tempfile.TemporaryFile() as original:
            os.set_inheritable(original.fileno(), True)
            with private_stream(original.fileno(), "rb") as duplicate:
                self.assertFalse(os.get_inheritable(duplicate.fileno()))
                self.assertTrue(os.get_inheritable(original.fileno()))

    def test_private_standard_duplicates_are_not_inheritable(self):
        for descriptor, mode in ((0, "rb"), (1, "wb")):
            with private_stream(descriptor, mode) as duplicate:
                self.assertFalse(os.get_inheritable(duplicate.fileno()))

    def test_foreign_error_is_correlated_then_next_call_succeeds(self):
        events = []
        class Foreign(Handler):
            def invoke(self, prepared, budget):
                self.action("invoke")
                if self.events.count("invoke") == 1:
                    return dict(type="null"), dict(code="foreign_error", message="expected",
                                                  details=dict(type="map", value=[]))
                return dict(type="integer", value="7"), None
        sink = io.BytesIO()
        self.run_session(hello() + invocation() + invocation() + packet("close", SESSION), Foreign(events), sink)
        data, outcomes = sink.getvalue(), []
        while data:
            size, = struct.unpack(">I", data[:4])
            frame = decode(data[:size + 4], linked=True)
            if frame["method"] == "invoke": outcomes.append(frame["body"]["outcome"])
            data = data[size + 4:]
        self.assertEqual(outcomes[0]["error"]["message"], "expected")
        self.assertEqual(outcomes[1]["value"], dict(type="integer", value="7"))
        self.assertEqual(events.count("close"), 1)


if __name__ == "__main__":
    unittest.main()
