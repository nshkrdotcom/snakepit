"""Installed SDK witnesses; run with -I in a fresh, hash-installed Python 3.13+ venv.

This is an actual process/pipe conversation, including both Bridge handler profiles.
It is a package-consumption witness, not native custody, TLS or blind-FFI evidence.
"""
import argparse
import asyncio
import hashlib
import importlib.metadata
import json
import os
from pathlib import Path
import sys
import tempfile
import time

from snakepit_guest import Complete, GuestDescriptor, TransportConfig, decode, encode, serve
from snakepit_guest.context import LIMITS

PRINCIPAL = dict(kind="local_host", subject="package-consumer", tenant=None, delegation_id=None)
DEPLOYMENT = "d" * 64
REF = dict(operation_id=hashlib.sha256(b"package-bytes-io").hexdigest(), interface_hash="b" * 64)


def installed(prefix):
    assert sys.version_info >= (3, 13), "required runtime is Python 3.13 or newer"
    root = Path(prefix).resolve()
    assert Path(sys.prefix).resolve() == root
    for distribution, version in (("snakepit-guest", "0.15.0"), ("snakebridge-guest", "0.19.0")):
        module = distribution.replace("-", "_")
        imported = __import__(module)
        assert importlib.metadata.version(distribution) == version
        assert Path(imported.__file__).resolve().is_relative_to(root), "checkout import refused"
    assert not any(".egg-link" in str(p) for p in root.rglob("*.egg-link"))


def descriptor(profile, release):
    return GuestDescriptor(release, DEPLOYMENT, 3, 4, (profile,),
        dict(copied=True, serial=True, scoped_buffer=True), dict(LIMITS), 60_000, "controller")


def child(kind, exports, prefix):
    installed(prefix)
    profile = "trusted_dynamic" if kind == "reflection" else "contract_bound"
    release = hashlib.sha256(Path(exports).read_bytes()).hexdigest() if kind == "linked" else "a" * 64
    description = descriptor(profile, release)
    calls = []

    class Neutral:
        def prepare(self, operation, scope):
            assert scope is None and operation["namespace"] == "package"
            return operation["payload"]

        def invoke(self, value, budget_ms):
            assert budget_ms > 0
            calls.append("invoke")
            return value, None

        def commit(self, staged):
            calls.append("commit")

        def abort(self, staged):
            calls.append("abort")
            return Complete()

        def close_all(self):
            calls.append("close")
            return Complete()

    def factory(context):
        calls.append("factory")
        try:
            context.fence["worker_id"] = "mutation"
        except TypeError:
            pass
        else:
            raise AssertionError("mutable session context")
        if kind == "neutral":
            return Neutral()
        if kind == "linked":
            from snakebridge_guest.linked import Handler
            return Handler(exports, context)
        from snakebridge_guest.reflection import Handler
        return Handler(context)

    config = TransportConfig(principal_policies={"controller": PRINCIPAL}, cleanup_ms=2000)
    result = serve(description, factory, transport=config)
    assert result.reason == "closed" and result.cleanup == Complete(), repr(result)
    second = serve(description, factory, transport=config)
    assert second.reason == "initialization_failed" and calls.count("factory") == 1
    if kind == "neutral":
        assert calls == ["factory", "invoke", "commit", "close"]
    print("FOUNDATION_CHILD=" + json.dumps(dict(kind=kind, one_use=True, cleanup="complete")), file=sys.stderr)


def request(method, body, sequence):
    return dict(protocol=4, kind="request", method=method, delivery_seq=str(sequence),
                call_id=f"{sequence + 1:032x}", body=body)


async def conversation(kind, exports, prefix):
    from snakebridge_guest.values import to_wire, from_wire
    process = await asyncio.create_subprocess_exec(sys.executable, "-I", str(Path(__file__).resolve()),
        "--child", kind, "--exports", str(exports), "--prefix", prefix,
        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        limit=8_388_612)
    end = time.monotonic() + 25
    sequence = 0

    async def bounded(awaitable):
        return await asyncio.wait_for(awaitable, max(0, end - time.monotonic()))

    async def exchange(method, body):
        nonlocal sequence
        packet = request(method, body, sequence)
        process.stdin.write(encode(packet))
        await bounded(process.stdin.drain())
        header = await bounded(process.stdout.readexactly(4))
        count = int.from_bytes(header, "big")
        assert 5 <= count <= 8_388_608
        reply = decode(header + await bounded(process.stdout.readexactly(count)))
        assert reply["method"] == method and reply["call_id"] == packet["call_id"]
        assert reply["delivery_seq"] == str(sequence)
        sequence += 1
        return reply

    try:
        profile = "trusted_dynamic" if kind == "reflection" else "contract_bound"
        release = hashlib.sha256(Path(exports).read_bytes()).hexdigest() if kind == "linked" else "a" * 64
        hello = dict(client_id="1" * 32, worker_id="package-worker", authority_id="package-authority",
            authority_epoch="2" * 32, access_profile=profile, session_principal=PRINCIPAL,
            release_id=release, deployment_sha256=DEPLOYMENT, codec_version=3,
            required_capabilities=["copied", "scoped_buffer", "serial"], limits=dict(LIMITS), custody_ref=None,
            # A package witness owns an ordinary child process, not a verified
            # Sub Local Direct custody route. It therefore selects fixed grant.
            session_grant=dict(mode="fixed", grant_ms=30_000, ttl_ms=None, hard_ms=60_000, cleanup_reserve_ms=500),
            launch_proof=None)
        ready = await exchange("hello", hello)
        assert ready["status"] == "ok"
        fence = ready["body"]["fence"]
        scope = dict(authority_id=fence["authority_id"], authority_epoch=fence["authority_epoch"],
            domain_id=fence["worker_id"], domain_epoch=fence["domain_epoch"], id="3" * 32,
            owner_id="package-owner", generation=0, pool=None)

        async def invoke(namespace, name, payload, *, owned=None, reference=None, refuse=False):
            invocation = dict(request_id="package-request", attempt_id=f"package-attempt-{sequence}",
                budget_ms=4000, scope=owned,
                trace=dict(trace_id="4" * 32, span_id="5" * 16, parent_span_id=None, trace_flags="00",
                    tracestate=None, metadata=dict(type="map", value=[])),
                operation=dict(namespace=namespace, name=name, ref=reference, payload=payload))
            reply = await exchange("invoke", dict(fence=fence, request=invocation))
            assert reply["body"]["fence"] == fence
            if refuse:
                assert reply["status"] == "error" and reply["body"]["dispatch"] == "not_dispatched"
                return reply["body"]["error"]
            assert reply["status"] == "ok", reply
            outcome = reply["body"]["outcome"]
            assert outcome["status"] == "completed" and outcome["error"] is None, outcome
            assert outcome["attempt_id"] == invocation["attempt_id"]
            return outcome["value"]

        if kind == "neutral":
            value = dict(type="integer", value="42")
            assert await invoke("package", "copy", value) == value
        else:
            assert await invoke("snakepit.resource", "open_scope", to_wire(scope)) == to_wire(scope)
            if kind == "linked":
                handle = await invoke("python", "package_bytes", dict(type="slots", value=[
                    ["initial_bytes", dict(type="bytes", value=b"detached-package")]]), owned=scope, reference=REF)
                copied = await invoke("python", "package_bytes_read", dict(type="slots", value=[["self", handle]]), owned=scope, reference=REF)
                assert copied == dict(type="bytes", value=b"detached-package")
                await invoke("snakepit.resource", "release", dict(type="list", value=[handle]), owned=scope)
                error = await invoke("python", "package_bytes_read", dict(type="slots", value=[["self", handle]]), owned=scope, reference=REF, refuse=True)
                assert error["code"] == "invalid_arguments"
            else:
                def call_payload(module, path, args, policy="copy"):
                    return to_wire(dict(module=module, path=path, args=args, kwargs={}, result_policy=dict(mode=policy)))
                copied = await invoke("snakebridge.python/2", "call", call_payload("math", ["sqrt"], [81.0]), owned=scope)
                assert from_wire(copied) == 9.0
                huge = int("7" * 80)
                big = await invoke("snakebridge.python/2", "call", call_payload("builtins", ["int"], [str(huge)]), owned=scope)
                assert from_wire(big) == huge
                handle = await invoke("snakebridge.python/2", "construct", call_payload("builtins", ["list"], [[7, 9]], "ref"), owned=scope)
                assert handle["type"] == "handle"
                await invoke("snakepit.resource", "release", dict(type="list", value=[handle]), owned=scope)
            await invoke("snakepit.resource", "close_scope", dict(type="null"), owned=scope)
        closed = await exchange("close", dict(fence=fence))
        assert closed["body"]["cleanup"] == dict(state="complete")
        process.stdin.close()
        stderr = await bounded(process.stderr.read(65_537))
        assert len(stderr) <= 65_536
        assert await bounded(process.wait()) == 0, stderr.decode(errors="replace")
        assert b'"one_use": true' in stderr and b'"cleanup": "complete"' in stderr
        assert await bounded(process.stdout.read(1)) == b""
        return dict(profile=kind, state="executed_passed", process_exit=0)
    except BaseException as failure:
        if process.returncode is None:
            process.kill()
            # The witness cannot report success from cancellation or a kill request.
            await asyncio.wait_for(process.wait(), 5)
        diagnostic = await asyncio.wait_for(process.stderr.read(65_537), 5)
        assert len(diagnostic) <= 65_536, "child diagnostic exceeded bound"
        raise RuntimeError(f"{kind} installed consumer failed; exit={process.returncode}; "
                           f"child={diagnostic.decode(errors='replace')}") from failure


def exports_file(root):
    from snakebridge_guest.linked import file_digest
    origin = sys._base_executable if sys.platform == "win32" else sys.executable
    common = dict(language="python", library="io", receiver_type="BytesIO", source_sha256=file_digest(origin),
                  binding_id="c" * 64, ref=REF)
    exports = [dict(common, name="package_bytes", symbol="BytesIO", call_kind="construct", finalizer="close",
        parameters=[dict(name="initial_bytes", type="bytes", required=True, nullable=False,
                         mode="copy", kind="positional_or_keyword", passing="keyword")], output={"handle": "package_bytes"}),
        dict(common, name="package_bytes_read", symbol="BytesIO.getvalue", call_kind="method",
        parameters=[dict(name="self", type={"handle": "package_bytes"}, required=True, nullable=False,
                         mode="borrow", kind="positional_only", passing="receiver")], output="bytes")]
    path = Path(root) / "exports.json"
    path.write_text(json.dumps(exports, separators=(",", ":")), encoding="utf-8")
    return path


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--prefix", required=True)
    parser.add_argument("--child", choices=("neutral", "linked", "reflection"))
    parser.add_argument("--exports")
    args = parser.parse_args()
    installed(args.prefix)
    if args.child:
        child(args.child, args.exports, args.prefix)
        return
    with tempfile.TemporaryDirectory(prefix="package-sdk-consumer-") as root:
        path = exports_file(root)
        results = [asyncio.run(conversation(kind, path, args.prefix)) for kind in ("neutral", "linked", "reflection")]
    print("FOUNDATION_WITNESS=" + json.dumps(dict(graph="python", results=results)))


if __name__ == "__main__":
    main()
