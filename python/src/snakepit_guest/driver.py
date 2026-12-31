"""SDK2 one-session effect shell over the protocol4 serial conversation."""
import hashlib
import hmac
import os
import secrets
import struct
import threading
from time import monotonic
from . import decode, encode, require, text, identity, portable, arguments, error, FRAME
from .context import (GuestDescriptor, SessionContext, Complete, Unresolved, Refused,
                      ServeTermination, cleanup_result, principal, custody, limits, thaw, scope)
from .lease import Grant, LeaseError
from .transport import (TransportConfig, TLSServer, DeadlineExpired, open_transport,
                        read_exact, write_all)

# Trusted lifecycle guard, not a hostile-runtime isolation mechanism. PID must
# be inspected before taking any inherited lock, including when another thread
# owned that lock at fork. There is deliberately no reset API.
_PROCESS_PID = os.getpid()
_PERMIT_LOCK = threading.Lock()
_CONSUMED = False
_CACHED_CLEANUP = None


def check_id(value, length=32):
    require(type(value) is str and len(value) == length and value != "0" * length
            and all(c in "0123456789abcdef" for c in value))


def validate_request(request, selected=None):
    require(type(request) is dict and set(request) == {
        "request_id", "attempt_id", "budget_ms", "scope", "trace", "operation"})
    require(type(request["budget_ms"]) is int and 0 < request["budget_ms"] <= 86400000)
    require(all(text(request[k], 256, 1) for k in ("request_id", "attempt_id")))
    scope(request["scope"])
    trace = request["trace"]
    require(type(trace) is dict and set(trace) == {
        "trace_id", "span_id", "parent_span_id", "trace_flags", "tracestate", "metadata"})
    check_id(trace["trace_id"])
    check_id(trace["span_id"], 16)
    if trace["parent_span_id"] is not None:
        check_id(trace["parent_span_id"], 16)
    require(trace["trace_flags"] == "00" and trace["tracestate"] is None)
    metadata = trace["metadata"]
    require(type(metadata) is dict and set(metadata) == {"type", "value"} and metadata["type"] == "map")
    labels = metadata["value"]
    require(type(labels) is list and len(labels) <= 64)
    seen, size = set(), 0
    for pair in labels:
        require(type(pair) is list and len(pair) == 2)
        key, label = pair
        require(text(key) and key not in seen and type(label) is dict and set(label) == {"type", "value"})
        seen.add(key)
        kind, value = label["type"], label["value"]
        require((kind == "string" and text(value)) or (kind == "boolean" and type(value) is bool)
                or (kind == "integer" and type(value) is str and len(value) <= 20
                    and str(int(value)) == value and -(2**63) <= int(value) < 2**63))
        size += len(key.encode()) + (1 if kind == "boolean" else 8 if kind == "integer" else len(value.encode()))
        require(size <= 4096)
    operation = request["operation"]
    require(type(operation) is dict and set(operation) == {"name", "namespace", "ref", "payload"})
    require(text(operation["name"], 256, 1) and text(operation["namespace"], 256, 1))
    ref = operation["ref"]
    from .context import digest
    require(ref is None or type(ref) is dict and set(ref) == {"operation_id", "interface_hash"}
            and text(ref["operation_id"], 256, 1) and digest(ref["interface_hash"]))
    arguments(operation, limits=selected)


def receive(io, end, maximum=FRAME, selected=None, *, linked=False):
    header = read_exact(io, 4, end)
    count, = struct.unpack(">I", header)
    require(5 <= count <= maximum)
    packet = decode(header + read_exact(io, count, end), linked=linked, limits=selected)
    require(packet["kind"] == "request")
    return packet


def response(packet, body, status="ok"):
    return dict(protocol=4, kind="reply", status=status, method=packet["method"],
                call_id=packet["call_id"], delivery_seq=packet["delivery_seq"], body=body)


def _normal_error(code):
    return {"code": code, "message": code, "details": {"type": "map", "value": []}}


def _proof(secret, domain, *payloads):
    body = domain + b"\0"
    for payload in payloads:
        body += struct.pack(">I", len(payload)) + payload
    return hmac.new(secret, body, hashlib.sha256).hexdigest()


def _hello(packet, descriptor, config, client, secret, process_origin, incarnation, now):
    require(packet["method"] == "hello" and packet["delivery_seq"] == "0")
    h = packet["body"]
    require(set(h) == {"client_id", "worker_id", "authority_id", "authority_epoch", "access_profile",
        "session_principal", "release_id", "deployment_sha256", "codec_version", "required_capabilities",
        "limits", "custody_ref", "session_grant", "launch_proof"})
    require(identity(h["client_id"]) and identity(h["authority_epoch"]))
    require(text(h["worker_id"], 256, 1) and text(h["authority_id"], 256, 1))
    require(h["access_profile"] in descriptor.allowed_access_profiles)
    principal(h["session_principal"])
    approved = config.principal_policies.get(descriptor.session_principal_policy_ref)
    require(approved is not None and h["session_principal"] == thaw(approved))
    require(h["release_id"] == descriptor.release_id and h["deployment_sha256"] == descriptor.deployment_sha256
            and type(h["codec_version"]) is int and h["codec_version"] == 3)
    required = h["required_capabilities"]
    require(type(required) is list and required == sorted(set(required)) and
            set(required) <= {"copied", "serial", "scoped_buffer"} and {"copied", "serial"} <= set(required))
    require(all(descriptor.capabilities[k] for k in required))
    resources = descriptor.capabilities["scoped_buffer"] and "scoped_buffer" in required
    limits(h["limits"], resources)
    selected = {k: min(v, h["limits"][k]) for k, v in descriptor.supported_limits.items()}
    caps = dict(copied=True, serial=True, scoped_buffer=resources)
    if not resources:
        for key in ("payload_handles", "live_handles", "scopes"):
            selected[key] = 0
    limits(selected, resources)
    require(config.kind == "managed" or h["session_grant"]["mode"] == "fixed")
    require(h["session_grant"]["mode"] != "linked" or config.qualified_linked_custody)
    custody(h["custody_ref"])
    if client is not None:
        require(h["client_id"] == client and h["custody_ref"] is not None)
    if config.kind == "tls" and secret is None:
        require(h["custody_ref"] is None and h["session_grant"]["mode"] == "fixed")
    unsigned = dict(packet, body=dict(h, launch_proof=None))
    transcript = encode(unsigned)[4:]
    use_proof = config.kind == "tls" and secret is not None
    if use_proof:
        require(type(h["launch_proof"]) is str and hmac.compare_digest(
            h["launch_proof"], _proof(secret, b"snakepit-guest/4 hello", transcript)))
    else:
        require(h["launch_proof"] is None)
    grant = Grant(h["session_grant"], process_origin=process_origin,
                  configured_hard_ms=descriptor.configured_hard_ms, now=now)
    session = dict(worker_id=h["worker_id"], authority_id=h["authority_id"], authority_epoch=h["authority_epoch"],
                   domain_epoch=incarnation, session_id=secrets.token_hex(16), incarnation_id=incarnation,
                   custody_ref=h["custody_ref"])
    context = SessionContext(session, descriptor.release_id, descriptor.deployment_sha256,
                             3, 4, h["access_profile"], h["session_principal"], caps, selected)
    return context, grant, transcript, use_proof


class _Owned:
    def __init__(self):
        self.handler = None
        self.factory_entered = False
        self.staged = None
        self.cleanup = None
        self.abort_failure = None
    def abort(self):
        if self.staged is not None:
            staged, self.staged = self.staged, None
            try:
                result = cleanup_result(self.handler.abort(staged))
            except BaseException:
                result = Unresolved("abort_failed")
            if isinstance(result, Unresolved):
                self.abort_failure = result
            return result
        return Complete()
    def close(self):
        if self.cleanup is None:
            self.abort()
            if self.handler is None:
                self.cleanup = Unresolved("cleanup_unknown") if self.factory_entered else Complete()
            else:
                try:
                    self.cleanup = cleanup_result(self.handler.close_all())
                except BaseException:
                    self.cleanup = Unresolved("finalizer_failed")
            if self.abort_failure is not None:
                self.cleanup = self.abort_failure
        return self.cleanup


def run(descriptor, factory, io, *, config, process_origin, incarnation, client=None,
        secret=None, readiness_end, now=monotonic, owned=None, select=None):
    """Private supplied-time driver seam. Production serve supplies concrete I/O."""
    owner = owned if owned is not None else _Owned()
    hello_packet = receive(io, readiness_end, 32768, linked=config.qualified_linked_custody)
    context, grant, transcript, use_proof = _hello(hello_packet, descriptor, config, client, secret,
                                                 process_origin, incarnation, now())
    if select is not None:
        select()
    grant.check(now())
    owner.factory_entered = True
    owner.handler = factory(context)
    require(all(callable(getattr(owner.handler, method, None)) for method in
                ("prepare", "invoke", "commit", "abort", "close_all")))
    grant.check(now())
    fence = thaw(context.fence)
    selected = thaw(context.limits)

    def ready(packet):
        body = dict(client_id=hello_packet["body"]["client_id"], fence=fence,
                    release_id=descriptor.release_id, deployment_sha256=descriptor.deployment_sha256,
                    codec_version=3, access_profile=context.access_profile,
                    session_principal=thaw(context.session_principal), capabilities=thaw(context.capabilities),
                    limits=selected, session_grant=grant.selected, launch_proof=None, **grant.remaining(now()))
        reply = response(packet, body)
        if use_proof:
            body["launch_proof"] = _proof(secret, b"snakepit-guest/4 ready", transcript, encode(reply)[4:])
        write_all(io, encode(reply), min(readiness_end, grant.until, grant.hard_until))

    ready(hello_packet)
    expected, last_attempt = 1, None
    while True:
        packet = receive(io, min(grant.until, grant.hard_until), selected["frame_bytes"], selected, linked=config.qualified_linked_custody)
        if packet == hello_packet and expected == 1:
            ready(packet)
            continue
        require(packet["method"] != "hello" and packet["delivery_seq"] == str(expected))
        body = packet["body"]
        require(body.get("fence") == fence)
        # Delivery is consumed before any preflight, foreign call or destructor.
        exhausted = expected == 2**64 - 1
        expected += 1
        method = packet["method"]
        if method == "close":
            require(set(body) == {"fence"})
            cleanup_end = now() + config.cleanup_ms / 1000
            disposition = owner.close()
            write_all(io, encode(response(packet, dict(fence=fence, cleanup=disposition.to_wire()))), cleanup_end)
            return ServeTermination("closed", disposition), cleanup_end
        try:
            grant.check(now())
            if method == "renew":
                require(set(body) == {"fence", "renewal_seq"})
                seq = body["renewal_seq"]
                require(type(seq) is str and 1 <= len(seq) <= 20 and seq.isascii()
                        and seq.isdecimal() and str(int(seq)) == seq and 0 < int(seq) < 2**64)
                receipt = grant.renew(int(seq), packet["call_id"], now())
                write_all(io, encode(response(packet, dict(fence=fence, renewal_seq=seq,
                          lease_ms=grant.selected["ttl_ms"], **receipt))), min(grant.until, grant.hard_until))
            else:
                require(method == "invoke" and set(body) == {"fence", "request"})
                request = body["request"]
                validate_request(request, selected)
                if request["attempt_id"] == last_attempt:
                    raise Refused(_normal_error("attempt_identity_reused"))
                last_attempt = request["attempt_id"]
                if context.access_profile == "constrained_service" and (
                        request["scope"] is not None or not request["operation"]["namespace"].startswith("app.")):
                    raise Refused(_normal_error("admission_denied"))
                admitted_at = now()
                grant.check(admitted_at, request["budget_ms"])
                end = min(admitted_at + request["budget_ms"] / 1000, grant.until, grant.hard_until)
                prepared = owner.handler.prepare(request["operation"], request["scope"])
                grant.check(now())
                if now() >= end:
                    raise DeadlineExpired("preparation consumed original attempt deadline")
                staged = owner.handler.invoke(prepared, max(1, int((end - now()) * 1000)))
                owner.staged = staged
                try:
                    require(type(staged) is tuple and len(staged) >= 2)
                    portable(staged[0], handles=context.capabilities["scoped_buffer"], limits=selected)
                    failure = staged[1]
                    if failure is not None:
                        require(staged[0] == {"type": "null"})
                        try:
                            error(failure)
                        except ValueError:
                            failure = _normal_error("foreign_error_details_exceeded")
                    result = {k: request[k] for k in ("trace", "request_id", "attempt_id")}
                    result.update(status="completed", worker=None, value=staged[0], error=failure,
                                  resource_safety="unassessed", result_validity="unchecked")
                    frame = encode(response(packet, dict(fence=fence, outcome=result)), limits=selected)
                    grant.check(now())
                    if now() >= end:
                        raise DeadlineExpired("original attempt deadline")
                    owner.handler.commit(staged)
                    owner.staged = None
                except BaseException:
                    owner.abort()
                    raise
                write_all(io, frame, end)
        except (Refused, LeaseError) as exc:
            value = thaw(exc.error) if isinstance(exc, Refused) else _normal_error(exc.code)
            write_all(io, encode(response(packet, dict(fence=fence, dispatch="not_dispatched", error=value), "error")),
                      min(grant.until, grant.hard_until))
            if isinstance(exc, LeaseError) and exc.code == "grant_expired":
                raise
        if exhausted:
            raise ValueError("sequence exhausted")


def serve(descriptor, factory, *, transport):
    global _CONSUMED, _CACHED_CLEANUP
    if os.getpid() != _PROCESS_PID:
        return ServeTermination("initialization_failed", Unresolved("cleanup_unknown"))
    with _PERMIT_LOCK:
        if _CONSUMED:
            return ServeTermination("initialization_failed", _CACHED_CLEANUP or Unresolved("cleanup_unknown"))
        _CONSUMED = True
        origin = monotonic()
        incarnation = secrets.token_hex(16)
    owner, channel, worker = _Owned(), None, None
    cleanup_end = None
    reason = "initialization_failed"
    try:
        require(type(descriptor) is GuestDescriptor and type(transport) is TransportConfig and callable(factory))
        end = origin + min(transport.readiness_ms, descriptor.configured_hard_ms) / 1000
        channel, worker, client, secret = open_transport(transport, end)
        if isinstance(channel, TLSServer):
            while True:
                try:
                    io = channel.candidate()
                    disposition, cleanup_end = run(descriptor, factory, io, config=transport,
                        process_origin=origin, incarnation=incarnation, client=client, secret=secret,
                        readiness_end=end, owned=owner, select=channel.selected)
                    reason = disposition.reason
                    break
                except (ValueError, OSError, EOFError):
                    if owner.factory_entered or channel.listener is None or channel.candidates >= 4:
                        raise
                    channel.reject()
        else:
            disposition, cleanup_end = run(descriptor, factory, channel, config=transport,
                process_origin=origin, incarnation=incarnation, client=client, secret=secret,
                readiness_end=end, owned=owner)
            reason = disposition.reason
    except (DeadlineExpired, LeaseError):
        reason = "grant_expired" if owner.factory_entered else "initialization_failed"
    except (OSError, EOFError):
        reason = "transport_lost" if owner.factory_entered else "initialization_failed"
    except BaseException:
        reason = "protocol_failed" if owner.handler is not None else "initialization_failed"
    finally:
        if cleanup_end is None:
            cleanup_end = monotonic() + (transport.cleanup_ms / 1000 if type(transport) is TransportConfig else 8)
        cleanup = owner.close()
        # A Windows unresolved operation may prevent return here; never release
        # its charge, replace its worker or fabricate a finite termination.
        try:
            if channel is not None:
                channel.close(cleanup_end)
        finally:
            if worker is not None:
                worker.close()
        with _PERMIT_LOCK:
            _CACHED_CLEANUP = cleanup
    return ServeTermination(reason, cleanup)
