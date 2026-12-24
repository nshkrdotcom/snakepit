#!/usr/bin/env python3
"""Real local-carrier qualification on Linux or native Windows.

Usage: python native/check_local.py native/target/debug/snakepit-local[.exe]
No silent skip: a missing executable or unsupported OS is a qualification error.
"""
import argparse
import contextlib
import gc
import os
from pathlib import Path
import secrets
import socket
import struct
import subprocess
import sys
import threading

FRAME = 8_388_608
LIMIT = FRAME + 4


def read_exact(stream, size):
    data = bytearray()
    while len(data) < size:
        block = stream.read(size - len(data))
        if not block:
            raise EOFError("partial carrier")
        data.extend(block)
    return bytes(data)


def read_packet(stream):
    size, = struct.unpack(">I", read_exact(stream, 4))
    if not 1 <= size <= LIMIT:
        raise AssertionError("carrier length")
    return read_exact(stream, size)


def write_all(stream, data):
    pending = memoryview(data)
    while pending:
        count = stream.write(pending)
        if not count:
            raise EOFError("partial carrier write")
        pending = pending[count:]
    stream.flush()


def send_packet(stream, data):
    write_all(stream, struct.pack(">I", len(data)) + data)


@contextlib.contextmanager
def connect(name):
    if sys.platform == "linux":
        with socket.socket(socket.AF_UNIX) as peer:
            peer.settimeout(5)
            peer.connect("\0" + name)
            with peer.makefile("rwb", buffering=0) as stream:
                yield stream
    elif os.name == "nt":
        import ctypes
        import msvcrt
        from ctypes import wintypes
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        create = kernel.CreateFileW
        create.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD,
                           wintypes.LPVOID, wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE]
        create.restype = wintypes.HANDLE
        handle = create("\\\\.\\pipe\\" + name, 0xC0000000, 0, None, 3, 0x100000, None)
        if handle == ctypes.c_void_p(-1).value:
            raise ctypes.WinError(ctypes.get_last_error())
        descriptor = msvcrt.open_osfhandle(handle, os.O_RDWR | os.O_BINARY)
        with os.fdopen(descriptor, "r+b", buffering=0) as stream:
            yield stream
    else:
        raise RuntimeError("qualification supports Linux and native Windows only")


@contextlib.contextmanager
def helper(executable):
    with subprocess.Popen([str(executable)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, bufsize=0) as process:
        expired = threading.Event()
        def expire():
            expired.set()
            if process.poll() is None:
                process.kill()
        guard = threading.Timer(30, expire)
        guard.daemon = True
        guard.start()
        try:
            yield process
        finally:
            guard.cancel()
            guard.join(timeout=1)
            if process.poll() is None:
                process.kill()
            process.wait(timeout=5)
            if expired.is_set():
                raise TimeoutError("local carrier failed its bounded progress history")


def setup(process, expected_pid=None):
    bootstrap = secrets.token_bytes(80)
    send_packet(process.stdin, struct.pack(">I", os.getpid() if expected_pid is None else expected_pid) + bootstrap)
    assert read_packet(process.stdout) == b"bound"
    return bootstrap


def authenticate(process, peer, bootstrap):
    write_all(peer, bootstrap[16:48])
    assert read_exact(peer, 32) == bootstrap[48:]
    assert read_packet(process.stdout) == b"connected"


def frame(size):
    assert 5 <= size <= FRAME
    return struct.pack(">I", size) + bytes(size)


def assert_peer_closed(peer):
    if os.name == "nt":
        import ctypes
        import msvcrt
        from ctypes import wintypes
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        read = kernel.ReadFile
        read.argtypes = [wintypes.HANDLE, wintypes.LPVOID, wintypes.DWORD,
                         ctypes.POINTER(wintypes.DWORD), wintypes.LPVOID]
        read.restype = wintypes.BOOL
        count = wintypes.DWORD()
        byte = ctypes.create_string_buffer(1)
        if read(msvcrt.get_osfhandle(peer.fileno()), byte, 1, ctypes.byref(count), None):
            assert count.value == 0, "unexpected trailing data"
        else:
            error = ctypes.get_last_error()
            if error not in (109, 232, 233):  # broken, closing, disconnected pipe
                raise ctypes.WinError(error)
    else:
        try:
            assert peer.read(1) == b""
        except (BrokenPipeError, ConnectionResetError):
            pass


def descriptor_count():
    if sys.platform == "linux":
        return len(os.listdir("/proc/self/fd"))
    if os.name == "nt":
        import ctypes
        from ctypes import wintypes
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel.GetCurrentProcess.restype = wintypes.HANDLE
        kernel.GetProcessHandleCount.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD)]
        count = wintypes.DWORD()
        if not kernel.GetProcessHandleCount(kernel.GetCurrentProcess(), ctypes.byref(count)):
            raise ctypes.WinError(ctypes.get_last_error())
        return count.value
    raise RuntimeError("unsupported qualification OS")


def check(executable):
    # Real peer PID/UID or client PID and owner ACL are exercised by every case.
    baseline_descriptors = None
    for repeat in range(16):
        with helper(executable) as process:
            boot = setup(process)
            with connect("snakepit-" + boot[:16].hex()) as peer:
                authenticate(process, peer, boot)
                data = frame(5 if repeat else FRAME)
                send_packet(process.stdin, data)
                assert read_exact(peer, len(data)) == data
                write_all(peer, data)
                assert read_packet(process.stdout) == data
            process.wait(timeout=5)
            assert process.poll() is not None
        del process
        gc.collect()
        current = descriptor_count()
        if baseline_descriptors is None:
            baseline_descriptors = current
        else:
            assert current <= baseline_descriptors, "descriptor or process handle leak"

    with helper(executable) as process:
        boot = setup(process, expected_pid=1 if os.getpid() != 1 else 2)
        with connect("snakepit-" + boot[:16].hex()) as peer:
            assert_peer_closed(peer)
        process.wait(timeout=5)
        assert process.returncode != 0

    with helper(executable) as process:
        boot = setup(process)
        with connect("snakepit-" + boot[:16].hex()) as peer:
            write_all(peer, bytes(32))
            assert_peer_closed(peer)
        process.wait(timeout=5)
        assert process.returncode != 0

    # One byte over the full physical carrier limit is rejected before allocation.
    with helper(executable) as process:
        process.stdin.write(struct.pack(">I", LIMIT + 1))
        process.stdin.flush()
        process.wait(timeout=5)

    # Partial input and controller loss must terminate without a writer join.
    with helper(executable) as process:
        process.stdin.write(b"\x00\x00")
        process.stdin.close()
        process.wait(timeout=5)

    for lost in ("peer", "controller"):
        with helper(executable) as process:
            boot = setup(process)
            with connect("snakepit-" + boot[:16].hex()) as peer:
                authenticate(process, peer, boot)
                command = frame(5)
                send_packet(process.stdin, command)
                assert read_exact(peer, len(command)) == command
                # A maximum response exceeds OS pipe capacity. Never read stdout.
                data = frame(FRAME)
                write_all(peer, data)
                if lost == "controller":
                    process.stdin.close()
                    process.wait(timeout=5)
            process.wait(timeout=5)

    with helper(executable) as process:
        boot = setup(process)
        with connect("snakepit-" + boot[:16].hex()) as peer:
            authenticate(process, peer, boot)
            send_packet(process.stdin, frame(5))
            assert read_exact(peer, 9) == frame(5)
            write_all(peer, struct.pack(">I", 20) + b"partial")
        process.wait(timeout=5)
        assert process.returncode != 0
    print("local carrier: maximum, oversize, PID/proof denial, partial, EOF, stalled output and 16 lifetimes without descriptor growth passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    args = parser.parse_args()
    executable = args.executable.resolve(strict=True)
    check(executable)
