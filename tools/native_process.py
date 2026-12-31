"""Observe the original live process, never an architecture environment label.

A pidfd or Windows process handle pins the queried process until the observer
checks its actual exit. Holding that handle is distinct from a cleanup receipt.
"""
from __future__ import annotations
import asyncio
import ctypes
import hashlib
import os
import select
import stat
import sys

TARGETS = {'linux': {'x86_64': 'x86_64-unknown-linux-gnu', 'aarch64': 'aarch64-unknown-linux-gnu'},
           'windows': {'x86_64': 'x86_64-pc-windows-msvc', 'aarch64': 'aarch64-pc-windows-msvc'}}


def require(value, reason):
    if not value:
        raise ValueError(reason)


class Process:
    def __init__(self, process_id, target):
        require(type(process_id) is int and process_id > 0, 'positive original process PID')
        self.process_id, self.handle, self.closed = process_id, None, False
        self.platform = 'linux' if sys.platform == 'linux' else 'windows' if sys.platform == 'win32' else None
        require(self.platform is not None, 'unsupported native process observer')
        try:
            if self.platform == 'linux':
                self.handle = os.pidfd_open(process_id, 0)
                self.require_live()
                # Read the running process image through its actual proc entry.
                # The pidfd is tested before and after to rule out PID reuse.
                with open(f'/proc/{process_id}/exe', 'rb') as stream:
                    info = os.fstat(stream.fileno())
                    require(20 <= info.st_size <= 536_870_912, 'bounded running process image')
                    header = stream.read(20)
                    require(header[:6] == b'\x7fELF\x02\x01', 'native 64-bit little-endian process image')
                    machine = int.from_bytes(header[18:20], 'little')
                    architecture = {62: 'x86_64', 183: 'aarch64'}.get(machine)
                    require(architecture is not None, 'unsupported ELF process machine')
                    hasher, size = hashlib.sha256(header), len(header)
                    while block := stream.read(65_536):
                        size += len(block)
                        require(size <= info.st_size, 'running image changed during observation')
                        hasher.update(block)
                    require(size == info.st_size, 'running image size changed')
                with open(f'/proc/{process_id}/stat', 'rb') as stream:
                    raw = stream.read(4097)
                require(len(raw) <= 4096 and b') ' in raw, 'bounded original process stat')
                start_ticks = int(raw.rsplit(b') ', 1)[1].split()[19])
                kernel = os.uname()
                require(kernel.machine == architecture and 'microsoft' not in kernel.release.lower(), 'native Linux process/kernel mismatch')
                observation = {'elf_machine': machine, 'elf_header_sha256': hashlib.sha256(header).hexdigest(),
                               'executable_sha256': hasher.hexdigest(), 'executable_bytes': size,
                               'start_ticks': start_ticks, 'kernel_machine': kernel.machine, 'kernel_release': kernel.release}
            else:
                kernel = ctypes.WinDLL('kernel32', use_last_error=True)
                kernel.OpenProcess.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_uint32]
                kernel.OpenProcess.restype = ctypes.c_void_p
                kernel.CloseHandle.argtypes = [ctypes.c_void_p]
                kernel.CloseHandle.restype = ctypes.c_int
                kernel.WaitForSingleObject.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
                kernel.WaitForSingleObject.restype = ctypes.c_uint32
                kernel.IsWow64Process2.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_ushort), ctypes.POINTER(ctypes.c_ushort)]
                kernel.IsWow64Process2.restype = ctypes.c_int
                kernel.GetProcessTimes.argtypes = [ctypes.c_void_p, *([ctypes.POINTER(ctypes.c_uint64)] * 4)]
                kernel.GetProcessTimes.restype = ctypes.c_int
                kernel.QueryFullProcessImageNameW.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_wchar_p, ctypes.POINTER(ctypes.c_uint32)]
                kernel.QueryFullProcessImageNameW.restype = ctypes.c_int
                kernel.CreateFileW.argtypes = [ctypes.c_wchar_p, ctypes.c_uint32, ctypes.c_uint32,
                    ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p]
                kernel.CreateFileW.restype = ctypes.c_void_p
                self.kernel = kernel
                self.handle = kernel.OpenProcess(0x00101000, False, process_id)  # SYNCHRONIZE | QUERY_LIMITED_INFORMATION
                require(bool(self.handle), 'cannot pin original process handle')
                self.require_live()
                process, native = ctypes.c_ushort(), ctypes.c_ushort()
                require(kernel.IsWow64Process2(self.handle, ctypes.byref(process), ctypes.byref(native)), 'actual native-machine query failed')
                require(process.value == 0, 'emulated process cannot fill a native cell')
                architecture = {0x8664: 'x86_64', 0xAA64: 'aarch64'}.get(native.value)
                require(architecture is not None, 'unsupported native Windows machine')
                times = [ctypes.c_uint64() for _ in range(4)]
                require(kernel.GetProcessTimes(self.handle, *(ctypes.byref(value) for value in times)), 'original process creation identity unavailable')
                def image_path():
                    buffer = ctypes.create_unicode_buffer(32768)
                    size = ctypes.c_uint32(len(buffer))
                    require(kernel.QueryFullProcessImageNameW(self.handle, 0, buffer, ctypes.byref(size)) and
                            0 < size.value < len(buffer), 'original process image route unavailable')
                    return buffer.value
                image = image_path()
                # Pin the queried image file against write/delete while its
                # bytes are observed. Never hash a caller-supplied executable.
                file_handle = kernel.CreateFileW(image, 0x80000000, 1, None, 3, 0x08000000, None)
                require(file_handle not in (None, ctypes.c_void_p(-1).value), 'cannot pin actual process image')
                try:
                    import msvcrt
                    descriptor = msvcrt.open_osfhandle(file_handle, os.O_RDONLY | os.O_BINARY)
                except BaseException:
                    kernel.CloseHandle(file_handle)
                    raise
                with os.fdopen(descriptor, 'rb') as stream:
                    info = os.fstat(stream.fileno())
                    require(stat.S_ISREG(info.st_mode) and 64 <= info.st_size <= 536_870_912, 'bounded original image file')
                    dos = stream.read(64)
                    require(dos[:2] == b'MZ', 'original executable DOS header')
                    offset = int.from_bytes(dos[60:64], 'little')
                    require(64 <= offset <= info.st_size - 6, 'bounded original executable PE offset')
                    stream.seek(offset)
                    header = stream.read(6)
                    require(header[:4] == b'PE\0\0', 'original executable PE header')
                    pe_machine = int.from_bytes(header[4:6], 'little')
                    require(pe_machine == native.value, 'original executable PE/native machine mismatch')
                    stream.seek(0)
                    hasher, size = hashlib.sha256(), 0
                    while block := stream.read(65_536):
                        size += len(block)
                        require(size <= info.st_size, 'original image changed during observation')
                        hasher.update(block)
                    after = os.fstat(stream.fileno())
                    fields = ('st_dev', 'st_ino', 'st_mode', 'st_size', 'st_mtime_ns', 'st_ctime_ns')
                    require(size == info.st_size and all(getattr(after, field) == getattr(info, field) for field in fields),
                            'original image file metadata changed')
                    require(image_path() == image, 'original process image route changed')
                observation = {'process_machine': process.value, 'native_machine': native.value,
                               'creation_filetime': times[0].value, 'image_path': image,
                               'pe_machine': pe_machine, 'executable_sha256': hasher.hexdigest(),
                               'executable_bytes': size}
            self.require_live()
            require(TARGETS[self.platform][architecture] == target, 'original process architecture differs from selected native target')
            self.observation = {'schema': 'sub.foundation.native-process/1', 'process_id': process_id,
                                'os': self.platform, 'architecture': architecture, 'target': target,
                                'native': True, 'emulated': False, 'observation': observation}
        except BaseException:
            self.close()
            raise

    def exited(self):
        require(self.handle is not None and not self.closed, 'original process handle remains owned')
        if self.platform == 'linux':
            poll = select.poll()
            poll.register(self.handle, select.POLLIN)
            return bool(poll.poll(0))
        state = self.kernel.WaitForSingleObject(self.handle, 0)
        require(state in (0, 258), 'original process wait query failed')
        return state == 0

    def require_live(self):
        require(not self.exited(), 'original process exited before observation/acknowledgement')

    async def wait_exit(self, ending):
        loop = asyncio.get_running_loop()
        while not self.exited():
            remaining = ending - loop.time()
            if remaining <= 0:
                return False
            # A bounded OS-state observation, not a timing assertion about an
            # assumed exit. Only the pinned handle's signalled state succeeds.
            await asyncio.sleep(min(0.01, remaining))
        return True

    def close(self):
        if self.handle is not None and not self.closed:
            if self.platform == 'linux':
                os.close(self.handle)
            else:
                require(self.kernel.CloseHandle(self.handle), 'original process observer handle close failed')
            self.closed = True
