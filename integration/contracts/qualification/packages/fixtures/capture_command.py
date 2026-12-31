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


class CapturedProcess(asyncio.SubprocessProtocol):
    """Own the root wait and both pipe transports through public asyncio APIs.

    Process.wait() alone does not close a StreamReader paused after overflow.
    The low-level transport gives this owner an explicit close operation and
    connection_lost acknowledgement without discarding the actual root wait.
    """
    def __init__(self, loop):
        self.transport = None
        self.stdout = asyncio.StreamReader(limit=65536)
        self.stderr = asyncio.StreamReader(limit=65536)
        self.exit_observed = loop.create_future()
        self.closed = loop.create_future()
        self.disconnected = set()

    def connection_made(self, transport):
        self.transport = transport
        self.stdout.set_transport(transport.get_pipe_transport(1))
        self.stderr.set_transport(transport.get_pipe_transport(2))

    def pipe_data_received(self, descriptor, data):
        {1: self.stdout, 2: self.stderr}[descriptor].feed_data(data)

    def pipe_connection_lost(self, descriptor, error):
        self.disconnected.add(descriptor)
        reader = {1: self.stdout, 2: self.stderr}[descriptor]
        if error is None:
            reader.feed_eof()
        else:
            reader.set_exception(error)

    def process_exited(self):
        if not self.exit_observed.done():
            self.exit_observed.set_result(self.transport.get_returncode())

    def connection_lost(self, error):
        if not self.closed.done():
            self.closed.set_result(error)

    @property
    def pid(self):
        return self.transport.get_pid()

    @property
    def returncode(self):
        return self.transport.get_returncode()

    @property
    def pipes_closed(self):
        return self.closed.done() and self.disconnected == {1, 2}

    def kill(self):
        self.transport.kill()

    def close(self):
        self.transport.close()

    def close_pipes(self):
        for descriptor in (1, 2):
            self.transport.get_pipe_transport(descriptor).close()

    async def wait(self):
        return await asyncio.shield(self.exit_observed)

    async def wait_closed(self):
        return await asyncio.shield(self.closed)


async def create_owned_subprocess(*arguments, **options):
    loop = asyncio.get_running_loop()
    require(options.get("stdin") is None, "command capture does not own a stdin pipe")
    options["stdin"] = None
    transport, protocol = await loop.subprocess_exec(lambda: CapturedProcess(loop), *arguments, **options)
    require(protocol.transport is transport, "original subprocess transport identity")
    return protocol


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
    state = "spawn_failed"
    creation = asyncio.create_task(create_owned_subprocess(
        config["executable"], *config["args"], cwd=config["cwd"], env=environment,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE))

    async def drain(reader, name):
        size, hasher = 0, hashlib.sha256()
        with Path(config[name]).open("xb") as stream:
            while block := await reader.read(16384):
                if size + len(block) > config["limit"]:
                    raise OverflowError(name)
                stream.write(block)
                hasher.update(block)
                size += len(block)
            stream.flush()
            os.fsync(stream.fileno())
        return {"path": config[name], "bytes": size, "sha256": hasher.hexdigest()}

    try:
        # Do not cancel creation and lose a late acquired child. Its original
        # deadline is already running, and late acquisition is cleanup-only.
        child = await asyncio.wait_for(asyncio.shield(creation), max(0, end - loop.time()))
        state = "running"
        tasks = [asyncio.create_task(drain(child.stdout, "stdout")),
                 asyncio.create_task(drain(child.stderr, "stderr")), asyncio.create_task(child.wait())]
        remaining = end - loop.time()
        if remaining <= 0:
            raise TimeoutError("creation exhausted original command end")
        results = await asyncio.wait_for(asyncio.gather(*tasks), remaining)
        channels = {"stdout": results[0], "stderr": results[1]}
        state = "exited"
    except BaseException as error:
        failure = type(error).__name__
        state = ("deadline" if isinstance(error, TimeoutError) else
                 "output_limit" if isinstance(error, OverflowError) else
                 "cancelled" if isinstance(error, asyncio.CancelledError) else "io_or_process_error")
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
            if child.returncode is None:
                try:
                    child.kill()
                except (ProcessLookupError, OSError):
                    pass
            # A forced read close is separate from observing root exit. It
            # releases a paused overflow pipe and acknowledges its actual
            # transport disconnection; it never asserts descendant cessation.
            child.close_pipes()
            try:
                completion = asyncio.create_task(asyncio.wait_for(child.wait(), 5))
                await retain_owner(completion)
            except (TimeoutError, asyncio.CancelledError, OSError):
                pass
            # Closing the whole process transport before its exit callback
            # can make Popen.poll reap behind asyncio's child watcher. Only
            # the pipe transports are closed while the root wait is pending.
            if child.returncode is not None:
                child.close()
            try:
                completion = asyncio.create_task(asyncio.wait_for(child.wait_closed(), 5))
                await retain_owner(completion)
            except (TimeoutError, asyncio.CancelledError, OSError):
                pass
        for task in tasks:
            if not task.done():
                task.cancel()
        await retain_owner(asyncio.gather(*tasks, return_exceptions=True))
    if child is not None and not child.pipes_closed:
        failure, channels = failure or "PipeRetirementUnresolved", None
        if state == "exited":
            state = "io_or_process_error"
    try:
        require(executable_pin(config["executable"]) == original_executable, "executable changed during command")
    except (OSError, ValueError) as error:
        state, failure, channels = "executable_changed", type(error).__name__, None
    receipt = {"schema": "snake.packages.command-result/1", "input_sha256": input_sha,
               "attempt": attempt, "owner_pid": os.getpid(), "acquisition_intent": intent,
               "state": state, "failure": failure, "exit": child.returncode if child else None,
               "os_pid": child.pid if child else None, "executable_sha256": original_executable,
               "root_exit_observed": child is not None and child.returncode is not None,
               "pipe_transports_closed": child is not None and child.pipes_closed,
               "descendant_cessation": "not_inferred", "elapsed_ms": round((loop.time() - start) * 1000),
               "original_timeout_ms": config["timeout_ms"], "channels": channels}
    # Preserve the actual tool PID on the parent's bounded channel even if the
    # owned receipt file cannot be created/flushed (e.g. full disk).
    ownership = {key: receipt[key] for key in ("schema", "state", "os_pid", "root_exit_observed", "pipe_transports_closed", "descendant_cessation")}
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
