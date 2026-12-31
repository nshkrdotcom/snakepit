"""Finite concrete SDK transports with one absolute end for every phase.

Windows pipe cancellation retires logical admission immediately. The exact I/O
worker, buffers and handles stay owned until the original operation completes;
CancelSynchronousIo is never a completion receipt.
"""
from dataclasses import dataclass, field, replace
from collections.abc import Mapping
import errno
import ipaddress
import json
import os
import selectors
import socket
import ssl
import struct
import sys
import threading
from time import monotonic
from . import FRAME, require, identity, text
from .context import freeze, principal

ALPN = "snakepit-guest/4"


class DeadlineExpired(TimeoutError):
    pass


def remaining(end, now=None):
    value = end - (monotonic if now is None else now)()
    if value <= 0:
        raise DeadlineExpired("absolute transport deadline")
    return value


def numeric_address(value, *, bind=False):
    require(type(value) is str and value.isascii() and 1 <= len(value) <= 39)
    require(not any(c in value for c in "%[] "))
    if ":" in value:
        require("." not in value and all(c in "0123456789abcdefABCDEF:" for c in value))
        parsed = ipaddress.IPv6Address(value)
        family, canonical = socket.AF_INET6, parsed.exploded
    else:
        octets = value.split(".")
        require(len(octets) == 4 and all(s and s.isdecimal() and str(int(s)) == s
                                       and 0 <= int(s) <= 255 for s in octets))
        parsed = ipaddress.IPv4Address(value)
        family, canonical = socket.AF_INET, str(parsed)
    require(bind or (not parsed.is_unspecified and not parsed.is_multicast))
    return family, canonical


@dataclass(frozen=True)
class TLSCredentials:
    certificate: str
    private_key: str
    trust_roots: str


@dataclass(frozen=True)
class TransportConfig:
    kind: str = "managed"
    role: str = "dial"
    endpoint_host: str | None = None
    bind_address: str | None = None
    advertised_host: str | None = None
    port: int = 0
    peer_name: str | None = None
    credentials: TLSCredentials | None = None
    readiness_ms: int = 10_000
    connect_timeout_ms: int = 10_000
    handshake_timeout_ms: int = 10_000
    cleanup_ms: int = 8_000
    principal_policies: Mapping = field(default_factory=dict)
    expected_client_id: str | None = None
    launch_secret: bytes | None = None
    local_bootstrap: bytes | None = None
    bootstrap: bool = False
    qualified_linked_custody: bool = False

    def __post_init__(self):
        require(self.kind in ("managed", "local", "tls"))
        for key in ("readiness_ms", "connect_timeout_ms", "handshake_timeout_ms"):
            require(type(getattr(self, key)) is int and 0 < getattr(self, key) <= 10000)
        require(type(self.cleanup_ms) is int and 0 < self.cleanup_ms <= 8000)
        require(isinstance(self.principal_policies, Mapping) and 0 < len(self.principal_policies) <= 64)
        for key, value in self.principal_policies.items():
            require(text(key, 256, 1))
            principal(value)
        object.__setattr__(self, "principal_policies", freeze(self.principal_policies))
        require(self.expected_client_id is None or identity(self.expected_client_id))
        require(self.launch_secret is None or type(self.launch_secret) is bytes and len(self.launch_secret) == 32)
        require((self.launch_secret is None) == (self.expected_client_id is None))
        require(type(self.bootstrap) is bool and type(self.qualified_linked_custody) is bool)
        require(not self.qualified_linked_custody or self.kind == "managed")
        if self.kind == "tls":
            require(self.role in ("dial", "accept") and isinstance(self.credentials, TLSCredentials))
            require(text(self.peer_name, 256, 1) and type(self.port) is int)
            if self.role == "dial":
                numeric_address(self.endpoint_host)
                require(self.bind_address is None and self.advertised_host is None and 0 < self.port <= 65535)
            else:
                numeric_address(self.bind_address, bind=True)
                numeric_address(self.advertised_host)
                require(self.endpoint_host is None and 0 <= self.port <= 65535)
        elif self.kind == "local":
            require(self.bootstrap or type(self.local_bootstrap) is bytes and len(self.local_bootstrap) == 80)


def _wait(fileobj, event, end):
    with selectors.DefaultSelector() as ready:
        ready.register(fileobj, event)
        while True:
            if ready.select(remaining(end)):
                return


class SocketIO:
    def __init__(self, peer):
        self.peer = peer
        self.closed = False
        try:
            peer.set_inheritable(False)
            peer.setblocking(False)
        except BaseException:
            peer.close()
            raise

    def read(self, count, end):
        require(type(count) is int and 0 < count <= FRAME + 4)
        while True:
            remaining(end)
            try:
                # Buffered plaintext is attempted before waiting for socket input.
                return self.peer.recv(count)
            except (ssl.SSLWantReadError, BlockingIOError):
                _wait(self.peer, selectors.EVENT_READ, end)
            except ssl.SSLWantWriteError:
                _wait(self.peer, selectors.EVENT_WRITE, end)
            except InterruptedError:
                continue

    def write(self, data, end):
        require(0 < len(data) <= FRAME + 4)
        while True:
            remaining(end)
            try:
                return self.peer.send(data)
            except ssl.SSLWantReadError:
                _wait(self.peer, selectors.EVENT_READ, end)
            except (ssl.SSLWantWriteError, BlockingIOError):
                _wait(self.peer, selectors.EVENT_WRITE, end)
            except InterruptedError:
                continue

    def close(self, end):
        if not self.closed:
            self.closed = True
            if isinstance(self.peer, ssl.SSLSocket):
                try:
                    while True:
                        remaining(end)
                        try:
                            self.peer = self.peer.unwrap()
                            break
                        except ssl.SSLWantReadError:
                            _wait(self.peer, selectors.EVENT_READ, end)
                        except ssl.SSLWantWriteError:
                            _wait(self.peer, selectors.EVENT_WRITE, end)
                except (OSError, DeadlineExpired):
                    pass
            self.peer.close()


class PosixIO:
    def __init__(self, reader, writer=None):
        self.reader, self.writer = reader, writer
        self.owned = set(fd for fd in (reader, writer) if fd is not None)
        for fd in self.owned:
            os.set_inheritable(fd, False)
            os.set_blocking(fd, False)

    def read(self, count, end):
        require(type(count) is int and 0 < count <= FRAME + 4)
        while True:
            remaining(end)
            try:
                return os.read(self.reader, count)
            except BlockingIOError:
                _wait(self.reader, selectors.EVENT_READ, end)
            except InterruptedError:
                continue

    def write(self, data, end):
        require(self.writer is not None and 0 < len(data) <= FRAME + 4)
        while True:
            remaining(end)
            try:
                return os.write(self.writer, data)
            except BlockingIOError:
                _wait(self.writer, selectors.EVENT_WRITE, end)
            except InterruptedError:
                continue

    def close(self, end):
        while self.owned:
            os.close(self.owned.pop())


class _PipeWorker:
    """One fixed synchronous Windows I/O owner; never replaced after timeout."""
    def __init__(self, end):
        remaining(end)
        import ctypes
        from ctypes import wintypes
        self.ctypes, self.wintypes = ctypes, wintypes
        self.kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        self.kernel.OpenThread.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
        self.kernel.OpenThread.restype = wintypes.HANDLE
        self.kernel.CancelSynchronousIo.argtypes = [wintypes.HANDLE]
        self.kernel.CancelSynchronousIo.restype = wintypes.BOOL
        self.kernel.CloseHandle.argtypes = [wintypes.HANDLE]
        self.kernel.CloseHandle.restype = wintypes.BOOL
        self.kernel.ReadFile.restype = wintypes.BOOL
        self.kernel.WriteFile.restype = wintypes.BOOL
        self.kernel.ReadFile.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD,
                                         ctypes.POINTER(wintypes.DWORD), ctypes.c_void_p]
        self.kernel.WriteFile.argtypes = list(self.kernel.ReadFile.argtypes)
        self.lock = threading.Condition()
        self.ready, self.completed = threading.Event(), threading.Event()
        self.entered, self.cancel_requested, self.joined = threading.Event(), threading.Event(), threading.Event()
        self.command = self.result = None
        self.generation = 0
        self.retired = False
        self.stopping = False
        self.owned = set()
        self.thread_handle = None
        self.thread = threading.Thread(target=self._run, name="snakepit-pipe-io", daemon=False)
        self.thread.start()
        # Readiness is part of the original bootstrap/Hello phase.  Expiry
        # closes logical admission immediately, but never abandons a live
        # worker or its eventual OpenThread handle.  The join below is physical
        # retirement, not another readiness interval or a successful startup.
        if not self.ready.wait(max(0, end - monotonic())) or monotonic() >= end:
            with self.lock:
                self.retired = self.stopping = True
                self.lock.notify()
            self.cancel_requested.set()
            self.close()
            raise DeadlineExpired("pipe worker startup deadline; original owner retired")
        if self.thread_handle is None:
            self.close()
            raise OSError("cannot own synchronous I/O thread")

    def own(self, fd):
        with self.lock:
            require(not self.retired and not self.stopping)
            os.set_inheritable(fd, False)
            self.owned.add(fd)
        return fd

    def _run(self):
        try:
            import msvcrt
            c, w = self.ctypes, self.wintypes
            # THREAD_TERMINATE is required by CancelSynchronousIo.  The handle
            # belongs to this exact worker even if startup already expired.
            self.thread_handle = self.kernel.OpenThread(0x00100001, False, threading.get_native_id())
            self.ready.set()
            if self.thread_handle is None:
                return
            while True:
                with self.lock:
                    self.lock.wait_for(lambda: self.command is not None or self.stopping)
                    if self.command is None or self.retired:
                        break
                    generation, op, fd, value = self.command
                    self.command = None
                transferred = w.DWORD()
                try:
                    if op == "close":
                        os.close(fd)
                        self.owned.discard(fd)
                        result = None
                    else:
                        buf = c.create_string_buffer(value if op == "write" else value)
                        with self.lock:
                            if self.retired:
                                raise DeadlineExpired("cancelled before operation entry")
                            self.entered.set()
                        handle = msvcrt.get_osfhandle(fd)
                        function = self.kernel.WriteFile if op == "write" else self.kernel.ReadFile
                        count = len(value) if op == "write" else value
                        ok = function(handle, buf, count, c.byref(transferred), None)
                        if not ok:
                            code = c.get_last_error()
                            if op == "read" and code in (109, 232):
                                result = b""
                            else:
                                raise OSError(code, "pipe operation failed")
                        else:
                            result = transferred.value if op == "write" else buf.raw[:transferred.value]
                except BaseException as exc:
                    result = exc
                with self.lock:
                    self.result = (generation, result)
                    self.completed.set()
                    if self.retired:
                        break
        finally:
            self.ready.set()
            for fd in self.owned:
                os.close(fd)
            self.owned.clear()
            self.joined.set()

    def perform(self, op, fd, value, end):
        remaining(end)
        with self.lock:
            require(not self.retired and not self.stopping and self.command is None)
            self.generation += 1
            generation = self.generation
            self.result = None
            self.completed.clear()
            self.entered.clear()
            self.command = (generation, op, fd, value)
            self.lock.notify()
        completed = self.completed.wait(max(0, end - monotonic()))
        with self.lock:
            observed = self.result
        if not completed or monotonic() >= end:
            with self.lock:
                self.retired = True  # logical admission closes before cancellation
                self.stopping = True
                self.lock.notify()
            self.cancel_requested.set()
            # Acceptance and ERROR_NOT_FOUND are both merely cancellation attempts.
            self.kernel.CancelSynchronousIo(self.thread_handle)
            # May remain unresolved indefinitely if the OS cannot complete it.
            # No next command, new worker, returned termination or handle release.
            self.close()
            raise DeadlineExpired("pipe deadline; original operation retired")
        if observed is None or observed[0] != generation:
            with self.lock:
                self.retired = self.stopping = True
                self.lock.notify()
            self.close()
            raise ValueError("pipe completion does not own the original generation")
        if isinstance(observed[1], BaseException):
            raise observed[1]
        return observed[1]

    def close(self):
        with self.lock:
            self.stopping = True
            self.lock.notify()
        self.thread.join()
        if self.thread_handle is not None:
            self.kernel.CloseHandle(self.thread_handle)
            self.thread_handle = None


class WindowsIO:
    def __init__(self, worker, reader, writer=None):
        self.worker = worker
        self.reader = worker.own(reader)
        self.writer = worker.own(writer) if writer is not None else None
        self.owned = set(fd for fd in (reader, writer) if fd is not None)
    def read(self, count, end):
        require(type(count) is int and 0 < count <= FRAME + 4)
        return self.worker.perform("read", self.reader, count, end)
    def write(self, data, end):
        require(self.writer is not None and 0 < len(data) <= FRAME + 4)
        return self.worker.perform("write", self.writer, bytes(data), end)
    def close(self, end):
        if self.worker.retired:
            self.worker.close()
        else:
            for fd in self.owned:
                self.worker.perform("close", fd, None, end)
        self.owned.clear()


def read_exact(io, count, end):
    require(0 <= count <= FRAME + 4)
    data = bytearray()
    while len(data) < count:
        chunk = io.read(count - len(data), end)
        if not chunk:
            raise EOFError("transport closed")
        require(type(chunk) is bytes and len(chunk) <= count - len(data))
        data.extend(chunk)
    return bytes(data)


def write_all(io, data, end):
    pending = memoryview(data)
    while pending:
        written = io.write(pending, end)
        require(type(written) is int and 0 < written <= len(pending))
        pending = pending[written:]


def _context(config):
    creds = config.credentials
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT if config.role == "dial" else ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ctx.maximum_version = ssl.TLSVersion.TLSv1_3
    ctx.verify_mode = ssl.CERT_REQUIRED
    ctx.load_verify_locations(cafile=creds.trust_roots)
    ctx.load_cert_chain(creds.certificate, creds.private_key)
    ctx.set_alpn_protocols([ALPN])
    return ctx


def _tls(peer, config, ctx, end):
    peer.setblocking(False)
    try:
        secure = ctx.wrap_socket(peer, server_side=config.role == "accept",
                                 server_hostname=config.peer_name if config.role == "dial" else None,
                                 do_handshake_on_connect=False)
    except BaseException:
        peer.close()
        raise
    io = SocketIO(secure)
    try:
        while True:
            remaining(end)
            try:
                secure.do_handshake()
                break
            except ssl.SSLWantReadError:
                _wait(secure, selectors.EVENT_READ, end)
            except ssl.SSLWantWriteError:
                _wait(secure, selectors.EVENT_WRITE, end)
        require(secure.version() == "TLSv1.3" and secure.selected_alpn_protocol() == ALPN)
        if config.role == "accept":
            # Controller identity is explicit, in addition to trust-root validation.
            names = secure.getpeercert().get("subjectAltName", ())
            require(any((kind == "DNS" and value.casefold() == config.peer_name.casefold())
                        or (kind == "IP Address" and value == config.peer_name) for kind, value in names))
        return io
    except BaseException:
        secure.close()
        raise


class TLSServer:
    def __init__(self, config, end):
        self.config, self.end, self.ctx = config, end, _context(config)
        family, host = numeric_address(config.bind_address, bind=True)
        self.listener = socket.socket(family, socket.SOCK_STREAM)
        try:
            self.listener.set_inheritable(False)
            self.listener.setblocking(False)
            self.listener.bind((host, config.port))
            self.listener.listen(4)
        except BaseException:
            self.listener.close()
            self.listener = None
            raise
        self.io, self.candidates = None, 0
    def candidate(self):
        require(self.candidates < 4 and self.listener is not None)
        while True:
            remaining(self.end)
            try:
                peer, _ = self.listener.accept()
                break
            except BlockingIOError:
                _wait(self.listener, selectors.EVENT_READ, self.end)
        self.candidates += 1
        self.io = _tls(peer, self.config, self.ctx,
                       min(self.end, monotonic() + self.config.handshake_timeout_ms / 1000))
        return self.io
    def selected(self):
        self.listener.close()
        self.listener = None
    def reject(self):
        if self.io is not None:
            self.io.peer.close()
            self.io = None
    def close(self, end):
        if self.listener is not None:
            self.listener.close()
            self.listener = None
        if self.io is not None:
            self.io.close(end)


def _bootstrap(config, worker, end):
    key = "SUB_BOOTSTRAP_HANDLE" if os.name == "nt" else "SUB_BOOTSTRAP_FD"
    locator = os.environ.pop(key, None)
    require(type(locator) is str and locator.isascii() and locator.isdecimal()
            and str(int(locator)) == locator)
    if os.name == "nt":
        import msvcrt
        handle = int(locator)
        os.set_handle_inheritable(handle, False)
        fd = msvcrt.open_osfhandle(handle, os.O_RDONLY | os.O_BINARY)
        reader = WindowsIO(worker, fd)
    else:
        fd = int(locator)
        require(fd >= 3)
        reader = PosixIO(fd)
    try:
        count, = struct.unpack(">I", read_exact(reader, 4, end))
        require(count <= 4096)
        blob = read_exact(reader, count, end)
        require(reader.read(1, end) == b"")
        return blob
    finally:
        reader.close(end)


def _decode_bootstrap(blob):
    def pairs(items):
        value = {}
        for key, item in items:
            require(key not in value)
            value[key] = item
        return value
    require(len(blob) <= 4096)
    value = json.loads(blob, object_pairs_hook=pairs)
    require(type(value) is dict and set(value) == {"version", "client_id", "launch_secret", "local_bootstrap", "carrier"})
    require(json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8") == blob)
    require(type(value["version"]) is int and value["version"] == 1 and identity(value["client_id"]))
    secret = value["launch_secret"]
    require(type(secret) is str and len(secret) == 64 and all(c in "0123456789abcdef" for c in secret))
    local = value["local_bootstrap"]
    require(local is None or type(local) is str and len(local) == 160 and all(c in "0123456789abcdef" for c in local))
    carrier = value["carrier"]
    require(carrier is None or type(carrier) is dict and set(carrier) == {"kind", "role", "endpoint_host", "port"}
            and carrier["kind"] == "tls" and carrier["role"] == "dial"
            and type(carrier["port"]) is int and 0 < carrier["port"] <= 65535)
    if carrier is not None:
        numeric_address(carrier["endpoint_host"])
    return value["client_id"], bytes.fromhex(secret), bytes.fromhex(local) if local is not None else None, carrier


def open_transport(config, end):
    """Return concrete I/O, owning listener if any, and private launch binding."""
    require(type(config) is TransportConfig)
    worker = _PipeWorker(end) if os.name == "nt" and (config.kind != "tls" or config.bootstrap) else None
    owned = None
    loose_fds = []
    try:
        client, secret, bootstrap = config.expected_client_id, config.launch_secret, config.local_bootstrap
        if config.bootstrap:
            client, secret, bootstrap, carrier = _decode_bootstrap(_bootstrap(config, worker, end))
            if carrier is not None:
                require(config.kind == "tls" and config.role == "dial")
                config = replace(config, endpoint_host=carrier["endpoint_host"], port=carrier["port"])
        if config.kind == "managed":
            reader = os.dup(0)
            loose_fds.append(reader)
            writer = os.dup(1)
            loose_fds.append(writer)
            with open(os.devnull, "rb") as empty:
                os.dup2(empty.fileno(), 0)
            os.dup2(2, 1)
            sys.stdout = sys.stderr
            owned = WindowsIO(worker, reader, writer) if worker else PosixIO(reader, writer)
            loose_fds.clear()
        elif config.kind == "local":
            require(type(bootstrap) is bytes and len(bootstrap) == 80)
            name = "snakepit-" + bootstrap[:16].hex()
            if os.name == "nt":
                import _winapi, msvcrt
                handle = _winapi.CreateFile("\\\\.\\pipe\\" + name, 0xC0000000, 0, 0, 3, 0x00100000, 0)
                try:
                    os.set_handle_inheritable(handle, False)
                    fd = msvcrt.open_osfhandle(handle, os.O_RDWR | os.O_BINARY)
                except BaseException:
                    _winapi.CloseHandle(handle)
                    raise
                loose_fds.append(fd)
                writer = os.dup(fd)
                loose_fds.append(writer)
                owned = WindowsIO(worker, fd, writer)
                loose_fds.clear()
            else:
                peer = socket.socket(socket.AF_UNIX)
                owned = SocketIO(peer)
                result = peer.connect_ex("\0" + name)
                if result not in (0, errno.EISCONN):
                    require(result in (errno.EINPROGRESS, errno.EAGAIN))
                    _wait(peer, selectors.EVENT_WRITE, end)
                    require(peer.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR) == 0)
            write_all(owned, bootstrap[16:48], end)
            import hmac
            require(hmac.compare_digest(read_exact(owned, 32, end), bootstrap[48:]))
        elif config.role == "accept":
            owned = TLSServer(config, end)
        else:
            family, host = numeric_address(config.endpoint_host)
            peer = socket.socket(family, socket.SOCK_STREAM)
            peer.set_inheritable(False)
            peer.setblocking(False)
            try:
                connect_end = min(end, monotonic() + config.connect_timeout_ms / 1000)
                result = peer.connect_ex((host, config.port))
                if result not in (0, errno.EISCONN):
                    require(result in (errno.EINPROGRESS, errno.EWOULDBLOCK, errno.EALREADY,
                                       getattr(errno, "WSAEWOULDBLOCK", 10035)))
                    _wait(peer, selectors.EVENT_WRITE, connect_end)
                    require(peer.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR) == 0)
                owned = _tls(peer, config, _context(config), min(end, monotonic() + config.handshake_timeout_ms / 1000))
            except BaseException:
                peer.close()
                raise
        return owned, worker, client, secret
    except BaseException:
        for fd in loose_fds:
            if worker is None or fd not in worker.owned:
                os.close(fd)
        if owned is not None:
            owned.close(end)
        if worker is not None:
            worker.close()
        raise
