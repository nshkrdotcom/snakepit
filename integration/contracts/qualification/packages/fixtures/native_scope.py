"""Original native child/pipe ownership for Python authoring commands.

One owner at a time uses the current observer process as its Linux subreaper
scope. Windows uses an unnamed, non-breakaway Job attached before the bootstrap
may exec the selected tool. EOF, exact root wait, joined readers and original
scope accounting are separate observations. A failed observation retains the
original objects and blocks this process; no fresh timeout disposes them.
"""
from __future__ import annotations

import ctypes
import hashlib
import json
import os
from pathlib import Path
import queue
import re
import signal
import stat
import subprocess
import sys
import threading
import time

CHANNEL_LIMIT = 8_388_608
COMMAND_LIMIT = 128
_LOCK = threading.Lock()
_FENCED = False
_BOOTSTRAP = """import hashlib,json,os,subprocess,sys
gate=sys.stdin.buffer.read(1)
if gate!=b'1':sys.exit(125)
receipt=sys.argv[1];argv=sys.argv[2:]
def write(path,value):
    data=json.dumps(value,sort_keys=True,separators=(',',':'),allow_nan=False).encode()
    with open(path,'xb') as stream:
        if stream.write(data)!=len(data):raise OSError('target receipt short write')
        stream.flush();os.fsync(stream.fileno())
    return hashlib.sha256(data).hexdigest()
child=subprocess.Popen(argv,stdin=subprocess.DEVNULL)
acquired=dict(schema='snake.native-target.acquired/1',owner_pid=os.getpid(),os_pid=child.pid,
    argv_sha256=hashlib.sha256(json.dumps(argv,separators=(',',':')).encode()).hexdigest())
pin=write(receipt+'.acquired.json',acquired)
code=child.wait()
write(receipt+'.waited.json',dict(schema='snake.native-target.waited/1',owner_pid=os.getpid(),
    os_pid=child.pid,acquisition_sha256=pin,exit_code=code))
sys.exit(code if code>=0 else 126)
"""


def digest(path):
    path = Path(path)
    if not path.is_absolute():
        raise ValueError("native tool route must be absolute")
    for current in (*reversed(path.parents), path):
        info = current.lstat()
        if stat.S_ISLNK(info.st_mode) or getattr(info, "st_file_attributes", 0) & 0x400:
            raise ValueError("linked native tool route")
    before = path.stat()
    if not stat.S_ISREG(before.st_mode) or not 1 <= before.st_size <= 536_870_912:
        raise ValueError("native tool bounds")
    hasher, count = hashlib.sha256(), 0
    with path.open("rb") as stream:
        while part := stream.read(65536):
            count += len(part)
            if count > before.st_size:
                raise ValueError("native tool changed")
            hasher.update(part)
        after = os.fstat(stream.fileno())
    if count != before.st_size or (before.st_dev, before.st_ino, before.st_mtime_ns) != (
            after.st_dev, after.st_ino, after.st_mtime_ns):
        raise ValueError("native tool changed")
    return hasher.hexdigest()


def write(path, value):
    data = json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()
    if len(data) > 262144:
        raise ValueError("native owner receipt bound")
    with Path(path).open("xb") as stream:
        if stream.write(data) != len(data):
            raise OSError("native owner receipt short write")
        stream.flush()
        os.fsync(stream.fileno())


def interpreter_image(executable):
    """The selected launcher and the actual native image are separate pins."""
    executable = Path(executable).absolute()
    if (os.name == "nt" and executable.name.lower() in ("python.exe", "pythonw.exe")
            and executable.parent.name.lower() == "scripts"):
        config = executable.parent.parent / "pyvenv.cfg"
        config_sha = digest(config)
        with config.open("rb") as stream:
            raw = stream.read(65537)
        if len(raw) > 65536:
            raise ValueError("Python environment configuration bound")
        text = raw.decode("utf-8")
        homes = re.findall(r"^[\t ]*home[\t ]*=[\t ]*([^\r\n]*)", text, re.MULTILINE)
        sites = re.findall(r"^[\t ]*include-system-site-packages[\t ]*=[\t ]*([^\r\n]*)",
                           text.lower(), re.MULTILINE)
        if len(homes) != 1 or not Path(homes[0].strip()).is_absolute() or sites != ["false"]:
            raise ValueError("closed private Windows environment required")
        program = Path(homes[0].strip()) / "python.exe"
        return dict(path=str(program), sha256=digest(program),
                    pyvenv_cfg=dict(path=str(config), sha256=config_sha))
    return dict(path=str(executable), sha256=digest(executable), pyvenv_cfg=None)


def retain(*originals):
    # Keeping these references is intentional. The charged outer BEAM worker
    # retains this process. A missing original observation never becomes a
    # positive receipt or a replacement owner after a logical timeout.
    event = threading.Event()
    while originals:
        event.wait()


def target_observation(path, bootstrap, argv_sha256):
    """Join the actual bootstrap's Child identity separately from its own PID."""
    def read(suffix, keys):
        selected = Path(str(path) + suffix)
        if not selected.exists():
            return None, None
        with selected.open("rb") as stream:
            raw = stream.read(4097)
        if len(raw) > 4096:
            raise ValueError("target receipt bound")
        def closed(pairs):
            result = {}
            for key, value in pairs:
                if key in result:
                    raise ValueError("duplicate target receipt key")
                result[key] = value
            return result
        value = json.loads(raw, object_pairs_hook=closed)
        if set(value) != set(keys):
            raise ValueError("closed target receipt required")
        return value, hashlib.sha256(raw).hexdigest()
    acquired, acquisition_sha = read(".acquired.json", ("schema", "owner_pid", "os_pid", "argv_sha256"))
    waited, wait_sha = read(".waited.json", ("schema", "owner_pid", "os_pid", "acquisition_sha256", "exit_code"))
    if acquired is None:
        if waited is not None:
            raise ValueError("target wait lacks original acquisition")
        return None
    if (acquired["schema"] != "snake.native-target.acquired/1" or acquired["owner_pid"] != bootstrap
            or type(acquired["os_pid"]) is not int or acquired["os_pid"] <= 0 or acquired["os_pid"] == bootstrap
            or acquired["argv_sha256"] != argv_sha256):
        raise ValueError("target acquisition identity mismatch")
    if waited is not None and (waited["schema"] != "snake.native-target.waited/1"
            or waited["owner_pid"] != bootstrap or waited["os_pid"] != acquired["os_pid"]
            or waited["acquisition_sha256"] != acquisition_sha or type(waited["exit_code"]) is not int):
        raise ValueError("target wait identity mismatch")
    return dict(os_pid=acquired["os_pid"], acquisition_sha256=acquisition_sha,
                wait_sha256=wait_sha, wait_observed=waited is not None,
                exit_code=waited["exit_code"] if waited is not None else None)


class WindowsJob:
    """Query the original Job; a notification alone never proves emptiness.

    Win32 documents completion notifications as lossy. If no further event is
    delivered while ActiveProcesses is nonzero, this owner remains retained.
    Query failure also retains the original handles. No timer polls or a Job
    signaled-state assumption converts uncertainty into process cessation.
    """
    def __init__(self):
        from ctypes import wintypes as w
        self.w = w
        self.kernel = k = ctypes.WinDLL("kernel32", use_last_error=True)
        k.CreateJobObjectW.argtypes, k.CreateJobObjectW.restype = (w.LPVOID, w.LPCWSTR), w.HANDLE
        k.CreateIoCompletionPort.argtypes = (w.HANDLE, w.HANDLE, ctypes.c_size_t, w.DWORD)
        k.CreateIoCompletionPort.restype = w.HANDLE
        k.SetInformationJobObject.argtypes = (w.HANDLE, ctypes.c_int, w.LPVOID, w.DWORD)
        k.SetInformationJobObject.restype = w.BOOL
        k.QueryInformationJobObject.argtypes = (w.HANDLE, ctypes.c_int, w.LPVOID, w.DWORD, w.LPVOID)
        k.QueryInformationJobObject.restype = w.BOOL
        k.AssignProcessToJobObject.argtypes, k.AssignProcessToJobObject.restype = (w.HANDLE, w.HANDLE), w.BOOL
        k.TerminateJobObject.argtypes, k.TerminateJobObject.restype = (w.HANDLE, w.UINT), w.BOOL
        k.CloseHandle.argtypes, k.CloseHandle.restype = (w.HANDLE,), w.BOOL
        k.GetQueuedCompletionStatus.argtypes = (w.HANDLE, ctypes.POINTER(w.DWORD),
            ctypes.POINTER(ctypes.c_size_t), ctypes.POINTER(w.LPVOID), w.DWORD)
        k.GetQueuedCompletionStatus.restype = w.BOOL

        class Association(ctypes.Structure):
            _fields_ = [("key", ctypes.c_void_p), ("port", w.HANDLE)]

        class Accounting(ctypes.Structure):
            _fields_ = [("user", ctypes.c_int64), ("kernel", ctypes.c_int64),
                ("period_user", ctypes.c_int64), ("period_kernel", ctypes.c_int64),
                ("faults", w.DWORD), ("total", w.DWORD), ("active", w.DWORD), ("terminated", w.DWORD)]

        class Limits(ctypes.Structure):
            _fields_ = [("process_time", ctypes.c_int64), ("job_time", ctypes.c_int64),
                ("flags", w.DWORD), ("minimum_working_set", ctypes.c_size_t),
                ("maximum_working_set", ctypes.c_size_t), ("active_limit", w.DWORD),
                ("affinity", ctypes.c_size_t), ("priority", w.DWORD), ("scheduling", w.DWORD)]

        class IoCounters(ctypes.Structure):
            _fields_ = [(name, ctypes.c_uint64) for name in
                ("read_operations", "write_operations", "other_operations", "read_bytes", "write_bytes", "other_bytes")]

        class ExtendedLimits(ctypes.Structure):
            _fields_ = [("basic", Limits), ("io", IoCounters), ("process_memory", ctypes.c_size_t),
                ("job_memory", ctypes.c_size_t), ("peak_process_memory", ctypes.c_size_t),
                ("peak_job_memory", ctypes.c_size_t)]

        self.Accounting = Accounting
        self.job = k.CreateJobObjectW(None, None)
        if not self.job:
            raise ctypes.WinError(ctypes.get_last_error())
        self.port = k.CreateIoCompletionPort(w.HANDLE(-1), None, 0, 1)
        if not self.port:
            # No process was ever assigned to this fresh Job.
            k.CloseHandle(self.job)
            raise ctypes.WinError(ctypes.get_last_error())
        association = Association(1, self.port)
        if not k.SetInformationJobObject(self.job, 7, ctypes.byref(association), ctypes.sizeof(association)):
            k.CloseHandle(self.port)
            k.CloseHandle(self.job)
            raise ctypes.WinError(ctypes.get_last_error())
        limits = ExtendedLimits()
        limits.basic.flags = 0x2000  # KILL_ON_JOB_CLOSE; neither breakaway flag is enabled.
        if not k.SetInformationJobObject(self.job, 9, ctypes.byref(limits), ctypes.sizeof(limits)):
            k.CloseHandle(self.port)
            k.CloseHandle(self.job)
            raise ctypes.WinError(ctypes.get_last_error())
        self.assigned = False

    def assign(self, process):
        if not self.kernel.AssignProcessToJobObject(self.job, self.w.HANDLE(process._handle)):
            raise ctypes.WinError(ctypes.get_last_error())
        self.assigned = True

    def terminate(self):
        return bool(self.kernel.TerminateJobObject(self.job, 1))

    def empty(self):
        count = self.Accounting()
        if not self.kernel.QueryInformationJobObject(self.job, 1, ctypes.byref(count), ctypes.sizeof(count), None):
            retain(self)
        return count

    def finish(self):
        count = self.empty()
        while count.active:
            message, key, overlapped = self.w.DWORD(), ctypes.c_size_t(), self.w.LPVOID()
            if not self.kernel.GetQueuedCompletionStatus(self.port, ctypes.byref(message),
                    ctypes.byref(key), ctypes.byref(overlapped), 0xFFFFFFFF):
                retain(self)
            if key.value != 1:
                retain(self)
            # Even ACTIVE_PROCESS_ZERO is only a wakeup to reobserve this Job.
            count = self.empty()
        result = dict(kind="windows_job", active_processes=0, total_processes=count.total,
                      terminated_processes=count.terminated, assigned=self.assigned, original_scope_observed=True)
        if not self.kernel.CloseHandle(self.port) or not self.kernel.CloseHandle(self.job):
            retain(self)
        return result


def linux_subreaper():
    if sys.platform != "linux":
        raise ValueError("native Linux or Windows authoring required")
    library = ctypes.CDLL(None, use_errno=True)
    library.prctl.restype = ctypes.c_int
    selected = ctypes.c_int()
    if library.prctl(36, 1, 0, 0, 0) != 0 or library.prctl(37, ctypes.byref(selected), 0, 0, 0) != 0 or selected.value != 1:
        raise OSError(ctypes.get_errno(), "original authoring subreaper unavailable")
    # This process-private scope must not start around an already unobserved
    # native child. waitid with WNOWAIT never consumes someone else's wait.
    try:
        os.waitid(os.P_ALL, 0, os.WEXITED | os.WNOHANG | os.WNOWAIT)
    except ChildProcessError:
        return
    raise RuntimeError("native children precede original authoring admission")


class Reader:
    def __init__(self, limit):
        self.limit, self.pipe = limit, None
        self.data, self.observed, self.eof = bytearray(), 0, False
        self.hash = hashlib.sha256()
        self.input = queue.Queue(1)
        self.worker = threading.Thread(target=self.run, name="original-authoring-reader")
        self.worker.start()

    def run(self):
        pipe = self.input.get()
        if pipe is None:
            return
        self.pipe = pipe
        try:
            while part := pipe.read1(16384):
                self.observed += len(part)
                self.hash.update(part)
                self.data.extend(part[:max(0, self.limit - len(self.data))])
            self.eof = True
        except BaseException:
            retain(self, pipe)

    def finish(self):
        self.worker.join()
        if self.pipe is not None:
            if not self.eof:
                retain(self)
            self.pipe.close()
        return dict(eof=self.eof, reader_joined=True, limit=self.limit,
                    retained_bytes=len(self.data), observed_bytes=self.observed,
                    output_limit=self.observed > self.limit, sha256=self.hash.hexdigest())


class Owner:
    def __init__(self, timeout_ms, receipt, tools, *, deadline_ns=None, observer=None):
        self.started_ns = time.monotonic_ns()
        self.started = self.started_ns / 1_000_000_000
        if type(timeout_ms) is not int or not 1 <= timeout_ms <= 1800000:
            raise ValueError("original authoring timeout bound")
        if deadline_ns is not None and (type(deadline_ns) is not int or not 1 <= deadline_ns < 2**63):
            raise ValueError("original native monotonic deadline required")
        self.deadline_ns = min(self.started_ns + timeout_ms * 1_000_000,
                               deadline_ns if deadline_ns is not None else 2**63 - 1)
        self.end, self.timeout_ms = self.deadline_ns / 1_000_000_000, timeout_ms
        self.observer = observer
        self.receipt = Path(receipt)
        if not self.receipt.is_absolute() or self.receipt.exists() or not self.receipt.parent.is_dir():
            raise ValueError("fresh absolute authoring owner receipt required")
        self.tools = {str(Path(path).absolute()): digest(Path(path).absolute()) for path in tools}
        if not 1 <= len(self.tools) <= 4:
            raise ValueError("finite selected authoring tool routes")
        self.images = {path: interpreter_image(path) for path in self.tools}
        self.bootstrap = Path(getattr(sys, "_base_executable", sys.executable)
                              if os.name == "nt" else sys.executable).absolute()
        self.bootstrap_sha = digest(self.bootstrap)
        if os.name == "nt":
            from ctypes import wintypes
            kernel = ctypes.WinDLL("kernel32", use_last_error=True)
            kernel.GetModuleFileNameW.argtypes = (wintypes.HMODULE, wintypes.LPWSTR, wintypes.DWORD)
            kernel.GetModuleFileNameW.restype = wintypes.DWORD
            image = ctypes.create_unicode_buffer(32768)
            size = kernel.GetModuleFileNameW(None, image, len(image))
            if not 0 < size < len(image) or not os.path.samefile(image.value, self.bootstrap):
                raise ValueError("original observer is not the selected native Python image")
        matching = [value for value in self.images.values() if
                    os.path.samefile(value["path"], self.bootstrap) and value["sha256"] == self.bootstrap_sha]
        if not matching:
            raise ValueError("selected authoring bootstrap image is unpinned")
        self.bootstrap = Path(matching[0]["path"])
        if not _LOCK.acquire(blocking=False):
            raise RuntimeError("original authoring owner capacity unavailable")
        global _FENCED
        if _FENCED:
            _LOCK.release()
            raise RuntimeError("original authoring scope remains fenced")
        self.commands, self.failed, self.finished, self.pending = [], False, False, None
        try:
            if os.name != "nt":
                linux_subreaper()
        except BaseException:
            _LOCK.release()
            raise

    def __enter__(self):
        return self

    def __exit__(self, kind, value, traceback):
        self.failed |= kind is not None
        self.finish()

    def event(self, event, pid):
        if self.observer is not None:
            try:
                self.observer(event, pid)
            except BaseException:
                # Fixed bounded diagnostic notifications have no authority to
                # stop original cleanup or turn missing observations into proof.
                pass

    def run(self, argv, *, env=None, cwd=None, limit=CHANNEL_LIMIT):
        if (self.failed or self.finished or self.pending is not None or len(self.commands) >= COMMAND_LIMIT
                or time.monotonic() >= self.end):
            self.failed = True
            raise RuntimeError("original authoring command admission closed")
        if (not isinstance(argv, (list, tuple)) or not 1 <= len(argv) <= 256 or
                any(type(arg) is not str or len(arg.encode()) > 32768 or "\0" in arg for arg in argv)
                or not 1 <= limit <= CHANNEL_LIMIT):
            raise ValueError("native authoring command bounds")
        executable = str(Path(argv[0]).absolute())
        if (executable not in self.tools or digest(executable) != self.tools[executable]
                or interpreter_image(executable) != self.images[executable]):
            raise ValueError("unselected or changed authoring executable")
        ordinal = len(self.commands)
        record = dict(ordinal=ordinal, executable=executable, executable_sha256=self.tools[executable],
                      argv_sha256=hashlib.sha256(json.dumps(list(argv), separators=(",", ":")).encode()).hexdigest(),
                      os_pid=None, state="pending", root_exit_observed=False, exit_code=None,
                      stdout=None, stderr=None, scope=None, target=None, retired=False)
        target_path = str(self.receipt) + f".target-{ordinal}"
        write(str(self.receipt) + f".intent-{ordinal}.json", dict(record, owner_pid=os.getpid()))
        readers = []
        try:
            readers.append(Reader(limit))
            readers.append(Reader(limit))
        except BaseException:
            for reader in readers:
                reader.input.put(None)
                reader.finish()
            self.failed = True
            raise
        job, process, root_waiter, root_event = None, None, None, queue.Queue(1)
        creation_entered = False
        root_observation = None
        failure = None
        try:
            if os.name == "nt":
                job = WindowsJob()
            # Popen may create an OS child and then raise from its constructor
            # before assigning the returned object. Enter the charged creation
            # scope first. Such an exception's original traceback retains the
            # constructor frame/object; it is not evidence of no acquisition.
            self.pending = (record, readers, job)
            creation_entered = True
            process = subprocess.Popen([str(self.bootstrap), "-I", "-S", "-B", "-c", _BOOTSTRAP, target_path, *argv],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                env=env, cwd=cwd, start_new_session=True)
            self.pending = (process, readers, job)
            record["os_pid"] = process.pid
            readers[0].input.put(process.stdout)
            readers[1].input.put(process.stderr)
            if job is not None:
                job.assign(process)
            else:
                def wait_original():
                    try:
                        root_event.put(os.waitid(os.P_PID, process.pid, os.WEXITED | os.WNOWAIT))
                    except BaseException as error:
                        root_event.put(error)
                root_waiter = threading.Thread(target=wait_original, name="original-authoring-wait")
                root_waiter.start()
            write(str(self.receipt) + f".acquired-{ordinal}.json", dict(record, owner_pid=os.getpid()))
            self.event("acquired", process.pid)
            if time.monotonic() >= self.end:
                raise TimeoutError("original authoring end before activation")
            process.stdin.write(b"1")
            process.stdin.close()
            if job is not None:
                process.wait(timeout=max(0, self.end - time.monotonic()))
            else:
                root_observation = root_event.get(timeout=max(0, self.end - time.monotonic()))
                if isinstance(root_observation, BaseException) or root_observation.si_pid != process.pid:
                    retain(process, readers, root_waiter, root_observation)
            record["state"] = "exited"
        except (TimeoutError, subprocess.TimeoutExpired, queue.Empty):
            record["state"], failure = "deadline", RuntimeError("observation_timeout")
        except BaseException as error:
            record["state"], failure = "acquisition_or_io_failed", error
        finally:
            if process is None:
                if creation_entered:
                    # No replacement wait, deadline, directory or exception
                    # category can identify/dispose the unreturned original.
                    # Retain the actual creation traceback, preallocated readers
                    # and original Job. The outer owner must remain charged.
                    self.failed = True
                    self.pending = (record, readers, job, failure)
                    global _FENCED
                    _FENCED = True
                    retain(self, failure)
                for reader in readers:
                    reader.input.put(None)
                    reader.finish()
                if job is not None:
                    record["scope"] = job.finish()
                record.update(state="not_acquired", retired=True)
            else:
                if job is not None:
                    job.terminate()
                    # If assignment failed, bootstrap has never received the
                    # activation byte; kill and wait the original root itself.
                    if not job.assigned:
                        try:
                            process.kill()
                        except OSError:
                            pass
                else:
                    # The leader remains unreaped until this group operation.
                    # A failed request is not retirement; subsequent wait is
                    # against the exact original child and adopted descendants.
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except OSError:
                        pass
                if root_waiter is not None:
                    root_waiter.join()
                if job is None:
                    if root_observation is None:
                        try:
                            root_observation = (root_event.get_nowait() if root_waiter is not None else
                                os.waitid(os.P_PID, process.pid, os.WEXITED | os.WNOWAIT))
                        except BaseException:
                            retain(process, readers, root_waiter)
                    if isinstance(root_observation, BaseException) or root_observation.si_pid != process.pid:
                        retain(process, readers, root_waiter, root_observation)
                try:
                    code = process.wait()
                except BaseException:
                    retain(process, readers, job, root_waiter)
                record.update(root_exit_observed=True, exit_code=code)
                self.event("root_exit", process.pid)
                if job is not None:
                    record["scope"] = job.finish()
                else:
                    adopted, statuses = 0, hashlib.sha256()
                    while True:
                        try:
                            pid, status = os.waitpid(-1, 0)
                        except ChildProcessError:
                            break
                        except BaseException:
                            retain(process, readers, root_waiter)
                        adopted += 1
                        statuses.update(f"{pid}:{status}\n".encode())
                    record["scope"] = dict(kind="linux_subreaper", no_remaining_children=True,
                        adopted_waits=adopted, adopted_waits_sha256=statuses.hexdigest(), original_scope_observed=True)
                record["stdout"], record["stderr"] = (reader.finish() for reader in readers)
                if process.stdin is not None:
                    process.stdin.close()
                if os.name == "nt":
                    process._handle.Close()
                try:
                    record["target"] = target_observation(target_path, process.pid, record["argv_sha256"])
                except BaseException as error:
                    retain(self, process, readers, job, error)
                if failure is None and (record["target"] is None or not record["target"]["wait_observed"]):
                    record["state"], failure = "acquisition_or_io_failed", RuntimeError("original target wait unobserved")
                record["retired"] = True
                self.event("retired", process.pid)
            self.pending = None
            if time.monotonic() >= self.end and record["state"] == "exited":
                record["state"], failure = "deadline", RuntimeError("observation_timeout")
            if failure is None and any(channel and channel["output_limit"] for channel in (record["stdout"], record["stderr"])):
                record["state"], failure = "output_limit", RuntimeError("observation_output_limit")
            if failure is None:
                try:
                    unchanged = digest(executable) == self.tools[executable] and interpreter_image(executable) == self.images[executable]
                except BaseException:
                    unchanged = False
                if not unchanged:
                    record["state"], failure = "executable_changed", RuntimeError("authoring tool changed")
            self.commands.append(record)
            self.failed |= failure is not None
        if failure is not None:
            raise failure
        return subprocess.CompletedProcess(argv, record["exit_code"], bytes(readers[0].data), bytes(readers[1].data))

    def finish(self):
        if self.finished:
            return
        global _FENCED
        if self.pending is not None:
            _FENCED = True
            retain(self)
        retired = all(record["retired"] for record in self.commands)
        record = dict(schema="snakebridge.observer.python-owner/1", owner_pid=os.getpid(), capacity=1,
            original_timeout_ms=self.timeout_ms, logical_success=not self.failed and time.monotonic() < self.end,
            original_end_monotonic_ns=self.deadline_ns,
            state="retired" if retired else "unresolved", tools=self.tools, images=self.images,
            bootstrap=dict(path=str(self.bootstrap), sha256=self.bootstrap_sha), commands=self.commands)
        try:
            write(self.receipt, record)
        except BaseException:
            _FENCED = True
            raise
        self.finished = True
        if retired:
            _LOCK.release()
        else:
            _FENCED = True
            retain(self)


def native_command(path):
    """One closed, pinned native command for Rust/BEAM tool owners.

    Payload bytes go to independently bounded files. Stdout carries only three
    fixed diagnostic events; neither those events nor this helper's exit can
    replace the detailed original-scope receipt checked by the parent owner.
    """
    def closed(pairs):
        value = {}
        for key, item in pairs:
            if key in value:
                raise ValueError("duplicate native command key")
            value[key] = item
        return value
    path = Path(path)
    if not path.is_absolute():
        raise ValueError("absolute native command input required")
    with path.open("rb") as stream:
        raw = stream.read(65537)
    if len(raw) > 65536:
        raise ValueError("native command input bound")
    command = json.loads(raw, object_pairs_hook=closed)
    if set(command) != {"schema", "executable", "python", "args", "cwd", "environment", "timeout_ms",
                        "original_end_monotonic_ns", "stdout", "stderr", "receipt"} or command["schema"] != "snake.native-scope.command/1":
        raise ValueError("closed native scope command required")
    for name in ("executable", "python"):
        pin = command[name]
        if set(pin) != {"path", "sha256"} or digest(pin["path"]) != pin["sha256"]:
            raise ValueError("native scope executable identity changed")
    if (not isinstance(command["args"], list) or len(command["args"]) > 255 or
            any(type(arg) is not str or len(arg.encode()) > 32768 or "\0" in arg for arg in command["args"])):
        raise ValueError("bounded native argument list required")
    actual_python = Path(getattr(sys, "_base_executable", sys.executable) if os.name == "nt" else sys.executable).absolute()
    if not os.path.samefile(actual_python, command["python"]["path"]):
        raise ValueError("native scope helper image differs")
    paths = [Path(command[name]) for name in ("stdout", "stderr", "receipt")]
    if len(set(paths)) != 3 or any(not value.is_absolute() or value.exists() or not value.parent.is_dir() for value in paths):
        raise ValueError("fresh native command output paths required")
    environment = command["environment"]
    if (not isinstance(environment, dict) or len(environment) > 32 or
            any(type(key) is not str or not 1 <= len(key.encode()) <= 128 or any(c in key for c in "=\0") or
                (value is not None and (type(value) is not str or len(value.encode()) > 32768 or "\0" in value))
                for key, value in environment.items())):
        raise ValueError("bounded native command environment required")
    if any(key.lower() == "__pyvenv_launcher__" for key in environment):
        raise ValueError("native helper launch environment cannot be redirected")
    env = dict(os.environ)
    for key, value in environment.items():
        if value is None:
            env.pop(key, None)
        else:
            env[key] = value
    cwd = Path(command["cwd"])
    if not cwd.is_absolute() or not cwd.is_dir():
        raise ValueError("absolute native command working directory required")
    owned_path = str(paths[2]) + ".ownership.json"
    failure, result = None, None
    def event(name, pid):
        print(json.dumps(dict(event=name, os_pid=pid), separators=(",", ":")), flush=True)
    owner = Owner(command["timeout_ms"], owned_path,
                  [command["python"]["path"], command["executable"]["path"]],
                  deadline_ns=command["original_end_monotonic_ns"], observer=event)
    try:
        with owner:
            result = owner.run([command["executable"]["path"], *command["args"]], env=env, cwd=str(cwd))
            owner.failed |= result.returncode != 0
    except BaseException as error:
        failure = type(error).__name__
    # A missing/failed ownership write never becomes a replacement result.
    # Retain the original scope object even when its physical facts are known.
    if not owner.finished or owner.pending is not None:
        retain(owner)
    channels = {}
    if result is not None:
        for name, path, value in (("stdout", paths[0], result.stdout), ("stderr", paths[1], result.stderr)):
            with path.open("xb") as stream:
                if stream.write(value) != len(value):
                    raise OSError("native output short write")
                stream.flush()
                os.fsync(stream.fileno())
            channels[name] = dict(path=str(path), bytes=len(value), sha256=hashlib.sha256(value).hexdigest())
    record = dict(schema="snake.native-scope.result/1", state="exited" if result is not None else "failed",
        failure=failure, input_sha256=hashlib.sha256(raw).hexdigest(), owner_pid=os.getpid(),
        python=command["python"], original_timeout_ms=command["timeout_ms"],
        original_end_monotonic_ns=owner.deadline_ns,
        ownership=dict(path=owned_path, sha256=digest(owned_path)),
        stdout=channels.get("stdout"), stderr=channels.get("stderr"))
    write(paths[2], record)
    return 0 if result is not None and result.returncode == 0 and failure is None else 1


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("one absolute native scope input required")
    raise SystemExit(native_command(sys.argv[1]))
