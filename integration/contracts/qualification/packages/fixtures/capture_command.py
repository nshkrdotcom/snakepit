"""Bounded separate machine-output channels for the packaging coordinator.

Only this tool's source and a closed file input cross the command-script
boundary. A child exit is an observed root fact, not proof about descendants.
"""
from __future__ import annotations

import asyncio
import hashlib
import json
import os
import secrets
import stat
from pathlib import Path
import sys


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique(pairs):
    value = {}
    for key, item in pairs:
        require(key not in value, "duplicate configuration key")
        value[key] = item
    return value


def closed(path):
    require(path.is_absolute() and path.is_file() and not path.is_symlink(), "absolute regular configuration")
    with path.open("rb") as stream:
        raw = stream.read(65537)
    require(len(raw) <= 65536, "bounded configuration")
    result = json.loads(raw, object_pairs_hook=unique)
    require(set(result) == {"schema", "executable", "args", "cwd", "environment", "timeout_ms", "limit", "stdout", "stderr", "receipt"}, "exact configuration keys")
    require(result["schema"] == "snake.packages.command/1", "command schema")
    require(isinstance(result["args"], list) and len(result["args"]) <= 128 and
            all(isinstance(v, str) and len(v.encode()) <= 8192 and "\0" not in v for v in result["args"]), "argument bounds")
    require(isinstance(result["environment"], dict) and len(result["environment"]) <= 128 and
            all(isinstance(k, str) and k and len(k) <= 128 and "=" not in k and "\0" not in k and
                (v is None or isinstance(v, str) and len(v.encode()) <= 8192 and "\0" not in v)
                for k, v in result["environment"].items()), "environment bounds")
    require(type(result["limit"]) is int and 1 <= result["limit"] <= 8388608 and
            type(result["timeout_ms"]) is int and 1 <= result["timeout_ms"] <= 1800000, "command bounds")
    for key in ("executable", "cwd", "stdout", "stderr", "receipt"):
        require(isinstance(result[key], str) and Path(result[key]).is_absolute(), "absolute command paths")
    outputs = [Path(result[key]) for key in ("stdout", "stderr", "receipt")]
    outputs += [Path(result["receipt"] + suffix) for suffix in (".acquisition-intent.json", ".acquisition-pending.json")]
    require(len(set(outputs)) == 5 and all(p.parent == path.parent and not p.exists() for p in outputs), "fresh owned outputs")
    return result, hashlib.sha256(raw).hexdigest()


def executable_pin(path):
    path = Path(path)
    require(path.is_absolute() and ".." not in path.parts, "canonical executable path")
    for ancestor in [path, *path.parents]:
        info = ancestor.lstat()
        require(not stat.S_ISLNK(info.st_mode) and not getattr(info, "st_file_attributes", 0) & 1024,
                "linked/reparse executable route")
    info = path.stat()
    require(stat.S_ISREG(info.st_mode) and info.st_size <= 536870912, "bounded regular executable")
    hasher = hashlib.sha256()
    with path.open("rb") as stream:
        while block := stream.read(1048576):
            hasher.update(block)
    return hasher.hexdigest()


async def retain_owner(future):
    """Repeated caller cancellation cannot abandon an acquired/creating owner."""
    while True:
        try:
            return await asyncio.shield(future)
        except asyncio.CancelledError:
            if future.done():
                return future.result()


def acquisition_record(config, input_sha, attempt, end, executable_sha, phase):
    record = {"schema": "snake.packages.command-acquisition/1", "phase": phase,
              "attempt": attempt, "owner_pid": os.getpid(), "input_sha256": input_sha,
              "executable_sha256": executable_sha, "child_pid": None,
              "original_end_monotonic_ms": int(end * 1000), "original_timeout_ms": config["timeout_ms"],
              "physical_completion": "unresolved", "descendant_cessation": "not_inferred"}
    path = Path(config["receipt"] + ".acquisition-" + phase + ".json")
    if phase == "pending":
        print(json.dumps(record, sort_keys=True), file=sys.stderr, flush=True)
    with path.open("x", encoding="utf-8") as stream:
        json.dump(record, stream, sort_keys=True, separators=(",", ":"))
        stream.flush()
        os.fsync(stream.fileno())
    return str(path)


async def run(config, input_sha):
    environment = dict(os.environ)
    for key, value in config["environment"].items():
        if value is None:
            environment.pop(key, None)
        else:
            environment[key] = value
    original_executable = executable_pin(config["executable"])
    loop = asyncio.get_running_loop()
    start = loop.time()
    end = start + config["timeout_ms"] / 1000
    attempt = secrets.token_hex(16)
    # Persist the original owner before scheduling create. A native create may
    # block its loop thread, so a later timer alone cannot be the only evidence.
    intent = acquisition_record(config, input_sha, attempt, end, original_executable, "intent")
    child, tasks, channels, failure = None, [], None, None
    observed_eof = {"stdout": False, "stderr": False}
    failed = asyncio.Event()
    state = "spawn_failed"
    creation = asyncio.create_task(asyncio.create_subprocess_exec(
        config["executable"], *config["args"], cwd=config["cwd"], env=environment,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE))

    def fail(error):
        nonlocal state, failure
        # The first logical result is immutable. Later native completion only
        # retires the original owner; it cannot turn a deadline into success.
        if failure is None:
            failure = type(error).__name__
            state = ("deadline" if isinstance(error, TimeoutError) else
                     "output_limit" if isinstance(error, OverflowError) else
                     "cancelled" if isinstance(error, asyncio.CancelledError) else "io_or_process_error")
            failed.set()

    async def drain(reader, name):
        size, hasher, stream, valid, read_failures = 0, hashlib.sha256(), None, True, 0
        try:
            try:
                stream = Path(config[name]).open("xb")
            except (OSError, ValueError) as error:
                valid = False
                fail(error)
            while True:
                try:
                    block = await reader.read(16384)
                except BaseException as error:
                    fail(error)
                    valid = False
                    read_failures += 1
                    if read_failures == 1:
                        # Re-observe this same original stream once. A cancelled
                        # adapter wait is not EOF and does not replace the pipe.
                        continue
                    # An errored original reader has not observed EOF. Keep its
                    # finite owner instead of closing the handle or spinning.
                    await retain_owner(asyncio.get_running_loop().create_future())
                    raise AssertionError("unobserved original reader cannot retire")
                if not block:
                    observed_eof[name] = True
                    break
                if valid:
                    try:
                        if size + len(block) > config["limit"]:
                            raise OverflowError(name)
                        stream.write(block)
                        hasher.update(block)
                        size += len(block)
                    except (OSError, ValueError, OverflowError) as error:
                        valid = False
                        fail(error)
                # After a logical failure discard bounded chunks until the
                # same original reader observes actual EOF. Never cancel it.
            if valid:
                try:
                    stream.flush()
                    os.fsync(stream.fileno())
                except (OSError, ValueError) as error:
                    valid = False
                    fail(error)
        finally:
            if stream is not None:
                try:
                    stream.close()
                except (OSError, ValueError) as error:
                    valid = False
                    fail(error)
        return {"path": config[name], "bytes": size, "sha256": hasher.hexdigest()} if valid else None

    async def original_wait():
        for _ in range(2):
            try:
                return await child.wait()
            except BaseException as error:
                fail(error)
        await retain_owner(asyncio.get_running_loop().create_future())
        raise AssertionError("unobserved original wait cannot retire")

    async def own_original(coroutine):
        try:
            return await coroutine
        except BaseException as error:
            fail(error)
            # A programming/callback error must not make gather abandon the
            # sibling original owners. Retain this finite unresolved owner.
            await retain_owner(asyncio.get_running_loop().create_future())
            raise AssertionError("unobserved original owner cannot retire")

    def start_capture():
        tasks.extend([asyncio.create_task(own_original(drain(child.stdout, "stdout"))),
                      asyncio.create_task(own_original(drain(child.stderr, "stderr"))),
                      asyncio.create_task(own_original(original_wait()))])

    failure_wait = None
    completion = None

    try:
        # Do not cancel creation and lose a late acquired child. Its original
        # deadline is already running, and late acquisition is cleanup-only.
        child = await asyncio.wait_for(asyncio.shield(creation), max(0, end - loop.time()))
        state = "running"
        start_capture()
        completion = asyncio.gather(*tasks, return_exceptions=True)
        failure_wait = asyncio.create_task(failed.wait())
        remaining = end - loop.time()
        if remaining <= 0:
            raise TimeoutError("creation exhausted original command end")
        # asyncio.wait does not cancel these original owners on expiry or
        # cancellation of this waiter. The cleanup join below retains them.
        done, _ = await asyncio.wait([completion, failure_wait], timeout=remaining,
                                     return_when=asyncio.FIRST_COMPLETED)
        if not done:
            raise TimeoutError("original command end")
        if failure is None:
            if loop.time() >= end:
                raise TimeoutError("completion after original command end")
            results = completion.result()
            channels = {"stdout": results[0], "stderr": results[1]}
            state = "exited"
    except BaseException as error:
        fail(error)
    finally:
        if child is None:
            if not creation.done():
                try:
                    acquisition_record(config, input_sha, attempt, end, original_executable, "pending")
                except (OSError, ValueError):
                    # The durable pre-create intent still names this owner.
                    # Receipt I/O failure cannot discard its pending future.
                    pass
            try:
                child = await retain_owner(creation)
            except BaseException as error:
                failure = failure or type(error).__name__
        if child is not None:
            if not tasks:
                start_capture()
            if child.returncode is None:
                try:
                    child.kill()
                except (ProcessLookupError, OSError):
                    pass
            if completion is None:
                completion = asyncio.gather(*tasks, return_exceptions=True)
            # A kill request, accepted cancellation, timeout or helper caller
            # loss cannot discharge the original process/readers. This join has
            # no new deadline. If native completion stays unresolved this one
            # helper and its outer charged command remain original owners.
            retired = await retain_owner(completion)
            if (any(isinstance(value, BaseException) for value in retired) or
                    not all(observed_eof.values()) or type(child.returncode) is not int):
                fail(RuntimeError("original owner retirement remains unobserved"))
                await retain_owner(asyncio.get_running_loop().create_future())
        if failure_wait is not None:
            failure_wait.cancel()
            await retain_owner(asyncio.gather(failure_wait, return_exceptions=True))
    try:
        require(executable_pin(config["executable"]) == original_executable, "executable changed during command")
    except (OSError, ValueError) as error:
        channels = None
        if failure is None:
            state, failure = "executable_changed", type(error).__name__
    receipt = {"schema": "snake.packages.command-result/1", "input_sha256": input_sha,
               "attempt": attempt, "owner_pid": os.getpid(), "acquisition_intent": intent,
               "state": state, "failure": failure, "exit": child.returncode if child else None,
               "os_pid": child.pid if child else None, "executable_sha256": original_executable,
               "root_exit_observed": child is not None and child.returncode is not None,
               "output_complete": child is not None and all(observed_eof.values()),
               "descendant_cessation": "not_inferred", "elapsed_ms": round((loop.time() - start) * 1000),
               "original_timeout_ms": config["timeout_ms"], "channels": channels}
    # Preserve the actual tool PID on the parent's bounded channel even if the
    # owned receipt file cannot be created/flushed (e.g. full disk).
    ownership = {key: receipt[key] for key in ("schema", "state", "os_pid", "root_exit_observed", "output_complete", "descendant_cessation")}
    print(json.dumps(ownership, sort_keys=True), file=sys.stderr, flush=True)
    with Path(config["receipt"]).open("x", encoding="utf-8") as stream:
        json.dump(receipt, stream, sort_keys=True, separators=(",", ":"))
        stream.flush()
        os.fsync(stream.fileno())
    return receipt


if __name__ == "__main__":
    require(sys.version_info >= (3, 13), "Python 3.13 or later is required")
    require(len(sys.argv) == 2, "one command file required")
    configuration, source_sha = closed(Path(sys.argv[1]))
    asyncio.run(run(configuration, source_sha))
