"""Serial guest serving either inherited streams or one authenticated local peer."""

from time import monotonic
from .lease import Lease
import secrets
import struct
import sys
import os
from . import FrameLimit, decode, encode, require, text, portable, arguments, error, FRAME


def check_id(value, length=32):
    require(
        type(value) is str
        and len(value) == length
        and value != "0" * length
        and all(c in "0123456789abcdef" for c in value)
    )


def validate_request(request):
    require(type(request) is dict)
    require(
        set(request)
        == set(
            "request_id attempt_id budget_ms scope requirements trace operation".split()
        )
    )
    require(
        request["requirements"] is None
        and type(request["budget_ms"]) is int
        and 0 < request["budget_ms"] <= 86400000
    )
    for key in ("request_id", "attempt_id"):
        check_id(request[key])
    trace = request["trace"]
    require(type(trace) is dict)
    require(
        set(trace)
        == set(
            "trace_id span_id parent_span_id trace_flags tracestate metadata".split()
        )
    )
    check_id(trace["trace_id"])
    check_id(trace["span_id"], 16)
    if trace["parent_span_id"] is not None:
        check_id(trace["parent_span_id"], 16)
    require(
        trace["trace_flags"] == "00"
        and trace["tracestate"] is None
        and type(trace["metadata"]) is dict
        and trace["metadata"].get("type") == "map"
    )
    labels = trace["metadata"]["value"]
    require(set(trace["metadata"]) == {"type","value"} and type(labels) is list and len(labels) <= 64)
    seen = set()
    size = 0
    for pair in labels:
        require(type(pair) is list and len(pair) == 2)
        key, label = pair
        require(text(key) and key not in seen and type(label) is dict and set(label) == {"type", "value"})
        seen.add(key)
        kind, value = label["type"], label["value"]
        require((kind == "string" and text(value))
                or (kind == "boolean" and type(value) is bool)
                or (kind == "integer" and type(value) is str and len(value) <= 20
                    and str(int(value)) == value and -(2**63) <= int(value) < 2**63))
        size += len(key.encode()) + (1 if kind == "boolean" else len(value.encode()))
    require(size <= 4096)
    require(type(request["operation"]) is dict and
            set(request["operation"]) == {"name", "namespace", "ref", "payload"})
    arguments(request["operation"])


def read_exact(source, size):
    parts = bytearray()
    while len(parts) < size:
        part = source.read(size - len(parts))
        require(type(part) is bytes and 0 < len(part) <= size - len(parts))
        parts.extend(part)
    return bytes(parts)


def send(sink, data):
    pending = memoryview(data)
    while pending:
        written = sink.write(pending)
        require(type(written) is int and 0 < written <= len(pending))
        pending = pending[written:]
    sink.flush()


def receive(source, header=None):
    if header is None:
        header = read_exact(source, 4)
    require(len(header) == 4)
    (size,) = struct.unpack(">I", header)
    require(4 < size <= FRAME)
    packet = decode(header + read_exact(source, size), linked=True)
    require(
        set(packet) == {"protocol", "kind", "method", "body", "call_id"}
        and packet["kind"] == "request"
    )
    check_id(packet["call_id"])
    return packet


def response(packet, body):
    return encode(
        dict(
            protocol=2,
            kind="reply",
            status="ok",
            method=packet["method"],
            call_id=packet["call_id"],
            body=body,
        )
    )


def private_stream(descriptor, mode):
    """Own a private duplicate, including Windows standard-stream duplicates."""
    duplicate = os.dup(descriptor)
    try:
        os.set_inheritable(duplicate, False)
        return os.fdopen(duplicate, mode)
    except BaseException:
        os.close(duplicate)
        raise


def serve(factory):
    # Keep protocol pipes private before importing any workload or C extension.
    with private_stream(0, "rb") as source, private_stream(1, "wb") as sink:
        with open(os.devnull, "rb") as empty:
            os.dup2(empty.fileno(), 0)
        os.dup2(2, 1)
        sys.stdout = sys.stderr
        header = read_exact(source, 4)
        if header != b"PITL":
            return run(factory(), source, sink, header)
        bootstrap = read_exact(source, 80)
        require(len(bootstrap) == 80)
    name = "snakepit-" + bootstrap[:16].hex()
    if os.name == "nt":
        import _winapi
        import msvcrt
        # SECURITY_SQOS_PRESENT with SECURITY_ANONYMOUS.
        handle = _winapi.CreateFile(r"\\.\pipe" + "\\" + name, 0xC0000000, 0, 0, 3, 0x00100000, 0)
        with os.fdopen(msvcrt.open_osfhandle(handle, os.O_RDWR | os.O_BINARY), "r+b", buffering=0) as pipe:
            with private_stream(pipe.fileno(), "rb") as reader, private_stream(pipe.fileno(), "wb") as writer:
                local(factory, reader, writer, bootstrap)
    else:
        import socket
        with socket.socket(socket.AF_UNIX) as peer:
            peer.connect("\0" + name)
            with peer.makefile("rb") as reader, peer.makefile("wb") as writer:
                local(factory, reader, writer, bootstrap)


def local(factory, reader, writer, bootstrap):
    send(writer, bootstrap[16:48])
    require(secrets.compare_digest(read_exact(reader, 32), bootstrap[48:]))
    run(factory(), reader, writer)
    # Keep the peer alive until the controller has received the close reply.
    # Only transport closure is valid after a successful protocol close.
    try:
        trailing = reader.read(1)
    except OSError:
        # A disconnected Windows pipe need not report ordinary EOF.
        return
    require(trailing == b"")


def run(handler, source, sink, header=None):
    closed = False

    def close():
        nonlocal closed
        if not closed:
            closed = True
            handler.close_all()

    try:
        return _run(handler, source, sink, header, close)
    except BaseException:
        # Cleanup cannot replace the original protocol or execution failure.
        try:
            close()
        except BaseException:
            pass
        raise
    finally:
        close()


def _run(handler, source, sink, header, close):
    packet = receive(source, header)
    hello = packet["body"]
    require(
        set(hello)
        == set(
            "client_id worker_id authority_epoch domain_epoch release_id deployment_sha256 session_lifetime session_ttl_ms max_frame_bytes required_capabilities".split()
        )
    )
    for k in ("authority_epoch", "domain_epoch", "client_id"):
        check_id(hello[k])
    require(
        text(hello["worker_id"], 256, 1)
    )
    release, digest = handler.describe()
    require(text(release, 256, 1) and type(digest) is str and len(digest) == 64
            and all(c in "0123456789abcdef" for c in digest))
    require(
        packet["method"] == "hello"
        and hello["session_lifetime"] in ("linked", "lease")
        and hello["release_id"] == release
        and hello["deployment_sha256"] == digest
        and type(hello["max_frame_bytes"]) is int
        and hello["max_frame_bytes"] == FRAME
        and hello["required_capabilities"] == ["copied", "scoped_buffer", "serial"]
    )
    session = {k: hello[k] for k in ("worker_id", "authority_epoch", "domain_epoch")}
    ttl = hello["session_ttl_ms"]
    lease = Lease(ttl_ms=ttl) if ttl is not None else None
    sid = lease.open(hello["client_id"], monotonic())["session_id"] if lease else secrets.token_hex(16)
    check_id(sid)
    incarnation = secrets.token_hex(16)
    check_id(incarnation)
    session.update(session_id=sid, incarnation_id=incarnation)
    send(sink,
        response(
            packet,
            dict(
                session,
                session_lifetime=hello["session_lifetime"],
                lease_ms=ttl,
                release_id=release,
                deployment_sha256=digest,
                max_frame_bytes=FRAME,
                capabilities=dict(
                    type="map",
                    value=[
                        [k, dict(type="boolean", value=True)]
                        for k in hello["required_capabilities"]
                    ],
                ),
            ),
        )
    )
    while True:
        packet = receive(source)
        body = packet["body"]
        if packet["method"] == "renew":
            seq = body.pop("renewal_seq")
            require(lease and body == session and type(seq) is str and len(seq) <= 20 and str(int(seq)) == seq)
            lease.renew(sid, int(seq), packet["call_id"], monotonic())
            send(sink, response(packet, dict(session, renewal_seq=seq, lease_ms=ttl)))
            continue
        if packet["method"] == "close":
            require(body == session)
            close()
            send(sink, response(packet, dict(session, closing=True)))
            return
        require(packet["method"] == "invoke")
        request = body.pop("request")
        require(body == session)
        validate_request(request)
        if lease:
            lease.begin(sid, monotonic())
        prepared = handler.prepare(request["operation"], request["scope"])
        staged = handler.invoke(prepared, request["budget_ms"])
        try:
            require(type(staged) is tuple and len(staged) >= 2)
            portable(staged[0])
            if staged[1] is not None:
                error(staged[1])
                require(staged[0] == {"type": "null"})
            result = {k: request[k] for k in ("trace", "request_id", "attempt_id")}
            result.update(
                status="completed",
                worker=None,
                value=staged[0],
                error=staged[1],
                resource_safety="unassessed",
                result_validity="unchecked",
            )
            try:
                frame = response(packet, dict(session, outcome=result))
            except FrameLimit:
                # Only a completed, unscoped copy may settle without publication.
                if request["scope"] is not None or staged[1] is not None:
                    raise
                portable(staged[0], handles=False)
                result.update(value=dict(type="null"), error=dict(
                    code="foreign_error", message="Result exceeds guest frame limit",
                    details=dict(type="map", value=[["type", dict(type="string", value="FrameLimit")]])))
                frame = response(packet, dict(session, outcome=result))
                publish = False
            else:
                publish = True
            if lease:
                lease.finish(sid, monotonic())
            if publish:
                handler.commit(staged)
        except BaseException:
            try:
                handler.abort(staged)
            except BaseException:
                pass
            raise
        if not publish:
            handler.abort(staged)
        send(sink, frame)
