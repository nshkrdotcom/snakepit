import io
from snakepit_guest import encode, decode
from snakepit_guest.context import GuestDescriptor, Complete, LIMITS
from snakepit_guest.transport import TransportConfig

PRINCIPAL = dict(kind="local_host", subject="application", tenant=None, delegation_id=None)
DESCRIPTOR = GuestDescriptor("a"*64, "b"*64, 3, 4, ("contract_bound",),
    dict(copied=True, serial=True, scoped_buffer=True), dict(LIMITS), 86400000, "controller")
CONFIG = TransportConfig(principal_policies={"controller":PRINCIPAL}, qualified_linked_custody=True)
FENCE = dict(worker_id="w", authority_id="a", authority_epoch="2"*32,
             domain_epoch="5"*32, session_id="4"*32, incarnation_id="5"*32, custody_ref=None)


def packet(method, body, seq=0, call="6"*32):
    return encode(dict(protocol=4, kind="request", method=method, delivery_seq=str(seq), call_id=call, body=body))


def hello(**overrides):
    value = dict(client_id="1"*32, worker_id="w", authority_id="a", authority_epoch="2"*32,
        access_profile="contract_bound", session_principal=dict(PRINCIPAL), release_id="a"*64,
        deployment_sha256="b"*64, codec_version=3,
        required_capabilities=["copied", "scoped_buffer", "serial"], limits=dict(LIMITS), custody_ref=None,
        session_grant=dict(mode="linked", grant_ms=30000, ttl_ms=None, hard_ms=86400000, cleanup_reserve_ms=500),
        launch_proof=None)
    value.update(overrides)
    return packet("hello", value)


def invocation(seq=1, attempt="attempt", **overrides):
    req=dict(request_id="request", attempt_id=attempt, budget_ms=1000, scope=None,
        trace=dict(trace_id="7"*32, span_id="8"*16, parent_span_id=None, trace_flags="00", tracestate=None,
                   metadata=dict(type="map", value=[])),
        operation=dict(namespace="test", name="call", ref=None, payload=dict(type="null")))
    req.update(overrides)
    return packet("invoke", dict(fence=dict(FENCE), request=req), seq)


class MemoryIO:
    def __init__(self, data=b"", *, fragment=2**24, fail=None, events=None):
        self.input, self.output = io.BytesIO(data), io.BytesIO()
        self.fragment, self.fail = fragment, fail
        self.events = events if events is not None else []
    def read(self, n, end):
        return self.input.read(min(n, self.fragment))
    def write(self, data, end):
        if self.fail is not None and decode(bytes(data))["method"] == self.fail:
            raise OSError("withheld delivery")
        return self.output.write(data[:self.fragment])
    def frames(self):
        data=self.output.getvalue(); result=[]
        while data:
            n=int.from_bytes(data[:4],"big"); result.append(decode(data[:n+4]));data=data[n+4:]
        return result
    def close(self, end):
        self.events.append("transport_closed")


class Handler:
    def __init__(self, context, events, fail=None, staged=None, cleanup=None):
        self.context,self.events,self.fail=context,events,fail
        self.staged=staged if staged is not None else (dict(type="null"),None)
        self.cleanup=cleanup if cleanup is not None else Complete()
    def action(self,name):
        self.events.append(name)
        if name == self.fail: raise RuntimeError(name)
    def prepare(self, operation, scope): self.action("prepare");return operation
    def invoke(self, prepared,budget):self.action("invoke");return self.staged
    def commit(self, staged):self.action("commit")
    def abort(self, staged):self.action("abort");return self.cleanup
    def close_all(self):self.action("close");return self.cleanup
