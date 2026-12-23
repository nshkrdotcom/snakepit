"""Serial guest serving either inherited streams or one authenticated local peer."""

from time import monotonic
from .lease import Lease
import secrets
import struct
import sys
import os
from . import decode, encode, require, FRAME


def check_id(value, length=32):
    require(
        type(value) is str
        and len(value) == length
        and value != "0" * length
        and all(c in "0123456789abcdef" for c in value)
    )


def validate_request(request):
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
        and trace["metadata"]["type"] == "map"
    )
    labels = trace["metadata"]["value"]
    require(set(trace["metadata"]) == {"type","value"} and type(labels) is list and len(labels) <= 64)
    seen = set()
    size = 0
    for key, label in labels:
        require(type(key) is str and key not in seen and set(label) == {"type", "value"})
        seen.add(key)
        kind, value = label["type"], label["value"]
        require((kind == "string" and type(value) is str)
                or (kind == "boolean" and type(value) is bool)
                or (kind == "integer" and type(value) is str and len(value) <= 20
                    and str(int(value)) == value and -(2**63) <= int(value) < 2**63))
        size += len(key.encode()) + (1 if kind == "boolean" else len(value.encode()))
    require(size <= 4096)
    require(set(request["operation"]) == {"name", "namespace", "ref", "payload"})


def receive(source, header=None):
    if header is None:
        header = source.read(4)
    require(len(header) == 4)
    (size,) = struct.unpack(">I", header)
    require(4 < size <= FRAME)
    packet = decode(header + source.read(size), linked=True)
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


def serve(factory):
    # Keep protocol pipes private before importing any workload or C extension.
    with os.fdopen(os.dup(0), "rb") as source, os.fdopen(os.dup(1), "wb") as sink:
        with open(os.devnull, "rb") as empty:
            os.dup2(empty.fileno(), 0)
        os.dup2(2, 1)
        sys.stdout = sys.stderr
        header = source.read(4)
        if header != b"PITL":
            return run(factory(), source, sink, header)
        bootstrap = source.read(80)
        require(len(bootstrap) == 80)
    name = "snakepit-" + bootstrap[:16].hex()
    if os.name == "nt":
        import _winapi
        import msvcrt
        # SECURITY_SQOS_PRESENT with SECURITY_ANONYMOUS.
        handle = _winapi.CreateFile(r"\\.\pipe" + "\\" + name, 0xC0000000, 0, 0, 3, 0x00100000, 0)
        with os.fdopen(msvcrt.open_osfhandle(handle, os.O_RDWR | os.O_BINARY), "r+b", buffering=0) as pipe:
            with os.fdopen(os.dup(pipe.fileno()), "rb") as reader, os.fdopen(os.dup(pipe.fileno()), "wb") as writer:
                local(factory, reader, writer, bootstrap)
    else:
        import socket
        with socket.socket(socket.AF_UNIX) as peer:
            peer.connect("\0" + name)
            with peer.makefile("rb") as reader, peer.makefile("wb") as writer:
                local(factory, reader, writer, bootstrap)


def local(factory, reader, writer, bootstrap):
    writer.write(bootstrap[16:48])
    writer.flush()
    require(secrets.compare_digest(reader.read(32), bootstrap[48:]))
    run(factory(), reader, writer)


def run(handler, source, sink, header=None):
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
        type(hello["worker_id"]) is str and 0 < len(hello["worker_id"].encode()) <= 128
    )
    release, digest = handler.describe()
    require(
        packet["method"] == "hello"
        and hello["session_lifetime"] in ("linked", "lease")
        and hello["release_id"] == release
        and hello["deployment_sha256"] == digest
        and hello["max_frame_bytes"] == FRAME
        and hello["required_capabilities"] == ["copied", "scoped_buffer", "serial"]
    )
    session = {k: hello[k] for k in ("worker_id", "authority_epoch", "domain_epoch")}
    ttl = hello["session_ttl_ms"]
    lease = Lease(ttl_ms=ttl) if ttl is not None else None
    sid = lease.open(hello["client_id"], monotonic())["session_id"] if lease else secrets.token_hex(16)
    session.update(session_id=sid, incarnation_id=secrets.token_hex(16))
    sink.write(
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
    sink.flush()
    try:
        while True:
            packet = receive(source)
            body = packet["body"]
            if packet["method"] == "renew":
                seq = body.pop("renewal_seq")
                require(lease and body == session and type(seq) is str and len(seq) <= 20 and str(int(seq)) == seq)
                lease.renew(sid, int(seq), packet["call_id"], monotonic())
                sink.write(response(packet, dict(session, renewal_seq=seq, lease_ms=ttl)))
                sink.flush()
                continue
            if packet["method"] == "close":
                require(body == session)
                sink.write(response(packet, dict(session, closing=True)))
                sink.flush()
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
                result = {k: request[k] for k in ("trace", "request_id", "attempt_id")}
                result.update(
                    status="completed",
                    worker=None,
                    value=staged[0],
                    error=staged[1],
                    resource_safety="unassessed",
                    result_validity="unchecked",
                )
                frame = response(packet, dict(session, outcome=result))
                if lease:
                    lease.finish(sid, monotonic())
                handler.commit(staged)
            except BaseException:
                handler.abort(staged)
                raise
            sink.write(frame)
            sink.flush()
    finally:
        handler.close_all()
