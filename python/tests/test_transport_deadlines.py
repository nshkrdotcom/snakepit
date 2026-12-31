"""Concrete native I/O, causal barriers and original absolute deadlines.

Platform branches are selected by the running native interpreter, never counted
as evidence for another target. Q-18 requires separate Linux/Windows receipts.
"""
import os
import selectors
import socket
import threading
import time
import unittest
from unittest.mock import patch
from snakepit_guest.transport import (DeadlineExpired, PosixIO, SocketIO, _PipeWorker,
                                     WindowsIO, numeric_address, read_exact, write_all)


class NumericRoutes(unittest.TestCase):
    def test_routes_are_parsed_without_resolution(self):
        with patch.object(socket, "getaddrinfo", side_effect=AssertionError("DNS attempted")):
            self.assertEqual(numeric_address("127.0.0.1")[1], "127.0.0.1")
            self.assertEqual(numeric_address("2001:DB8::1")[1], "2001:0db8:0000:0000:0000:0000:0000:0001")
            for address in ("localhost", "127.00.0.1", "[::1]", "fe80::1%3", "::ffff:127.0.0.1", "0.0.0.0", "224.0.0.1"):
                with self.assertRaises(ValueError):numeric_address(address)

    def test_socket_partial_progress_keeps_original_end(self):
        parent, peer=socket.socketpair(); parent.setblocking(False)
        io=SocketIO(parent); clock=[1.0]
        try:
            with patch("snakepit_guest.transport.monotonic", side_effect=lambda:clock[0]):
                peer.sendall(b"x")
                self.assertEqual(io.read(1,2.0),b"x")
                clock[0]=2.0
                peer.sendall(b"y")
                with self.assertRaises(DeadlineExpired):io.read(1,2.0)
                with self.assertRaises(DeadlineExpired):io.write(b"z",2.0)
        finally:io.close(3.0);peer.close()


if os.name != "nt":
    class NativePosixDeadlines(unittest.TestCase):
        def test_private_duplicates_clear_inheritance_without_mutating_original(self):
            import tempfile
            with tempfile.TemporaryFile() as source:
                os.set_inheritable(source.fileno(),True)
                duplicate=os.dup(source.fileno());io=PosixIO(duplicate)
                try:
                    self.assertFalse(os.get_inheritable(duplicate))
                    self.assertTrue(os.get_inheritable(source.fileno()))
                finally:io.close(time.monotonic())
            for fd in (0,1):
                duplicate=os.dup(fd);io=PosixIO(duplicate)
                try:self.assertFalse(os.get_inheritable(duplicate))
                finally:io.close(time.monotonic())

        def test_idle_real_pipe_expires_and_remains_owned_until_close(self):
            reader,writer=os.pipe();io=PosixIO(reader)
            try:
                with self.assertRaises(DeadlineExpired):io.read(1,time.monotonic()+0.03)
                self.assertFalse(os.get_inheritable(reader))
                self.assertEqual(io.owned,{reader})
            finally:io.close(time.monotonic());os.close(writer)
            with self.assertRaises(OSError):os.fstat(reader)

        def test_one_byte_prefix_does_not_refresh_absolute_deadline(self):
            reader,writer=os.pipe();io=PosixIO(reader);clock=[1.0]
            try:
                os.write(writer,b"\0")
                with patch("snakepit_guest.transport.monotonic", side_effect=lambda:clock[0]):
                    self.assertEqual(io.read(1,2.0),b"\0")
                    clock[0]=2.0
                    with self.assertRaises(DeadlineExpired):read_exact(io,3,2.0)
                    self.assertEqual(io.owned,{reader})
            finally:io.close(2.0);os.close(writer)

        def test_nonreading_result_consumer_cannot_extend_write(self):
            reader,writer=os.pipe();io=PosixIO(reader,writer)
            try:
                # A finite pipe fills with an actual unconsumed result. No sleep
                # or throughput assumption establishes the expiry boundary.
                with self.assertRaises(DeadlineExpired):write_all(io,b"x"*(2*1024*1024),time.monotonic()+0.03)
                self.assertEqual(io.owned,{reader,writer})
            finally:io.close(time.monotonic())

        def test_inherited_sdk_lock_is_never_taken_before_pid_check(self):
            import snakepit_guest.driver as driver
            reader,writer=os.pipe();driver._PERMIT_LOCK.acquire()
            pid=os.fork()
            if pid==0:
                os.close(reader)
                result=driver.serve(None,lambda context:os._exit(11),transport=None)
                os.write(writer,result.reason.encode());os._exit(0)
            os.close(writer)
            try:
                with selectors.DefaultSelector() as selector:
                    selector.register(reader,selectors.EVENT_READ)
                    if not selector.select(2):
                        os.kill(pid,9)
                        self.fail("forked child waited for inherited SDK mutex")
                    self.assertEqual(os.read(reader,256),b"initialization_failed")
                _,status=os.waitpid(pid,0);self.assertEqual(status,0)
            finally:driver._PERMIT_LOCK.release();os.close(reader)
else:
    class NativeWindowsDeadlines(unittest.TestCase):
        def test_missing_startup_signal_keeps_original_worker_until_actual_join(self):
            entered, release = threading.Event(), threading.Event()
            original = _PipeWorker._run
            workers, outcomes = [], []
            def delayed(worker):
                workers.append(worker)
                entered.set()
                release.wait()
                original(worker)
            def construct():
                try:
                    _PipeWorker(time.monotonic() + 0.1)
                except BaseException as error:
                    outcomes.append(error)
            with patch.object(_PipeWorker, "_run", delayed):
                caller = threading.Thread(target=construct)
                caller.start()
                try:
                    self.assertTrue(entered.wait(2))
                    worker = workers[0]
                    self.assertTrue(worker.cancel_requested.wait(2))
                    self.assertTrue(worker.retired)
                    self.assertTrue(worker.stopping)
                    self.assertTrue(worker.thread.is_alive())
                    self.assertTrue(caller.is_alive())
                    self.assertFalse(worker.joined.is_set())
                    self.assertEqual(worker.generation, 0)
                    self.assertEqual(outcomes, [])
                    release.set()
                    caller.join(2)
                    self.assertFalse(caller.is_alive())
                    self.assertTrue(worker.joined.is_set())
                    self.assertIsNone(worker.thread_handle)
                    self.assertEqual(len(outcomes), 1)
                    self.assertIsInstance(outcomes[0], DeadlineExpired)
                finally:
                    release.set()
                    caller.join(2)

        def test_expired_startup_never_allocates_another_worker(self):
            with patch.object(threading.Thread, "start", side_effect=AssertionError("thread allocated after expiry")):
                with self.assertRaises(DeadlineExpired):
                    _PipeWorker(time.monotonic())

        def test_completed_read_observed_after_original_end_retires_exact_worker(self):
            reader, writer = os.pipe()
            worker = _PipeWorker(time.monotonic() + 2)
            io = WindowsIO(worker, reader)
            started = time.monotonic()
            try:
                os.write(writer, b"x")
                # The native read really completes. The controlled acceptance
                # clock crosses the same original end before its result can be
                # returned, exercising the queued-completion race separately
                # from cancellation acceptance and worker startup.
                with patch("snakepit_guest.transport.monotonic",
                           side_effect=[started, started, started + 3]):
                    with self.assertRaises(DeadlineExpired):
                        io.read(1, started + 2)
                self.assertTrue(worker.completed.is_set())
                self.assertEqual(worker.result, (1, b"x"))
                self.assertTrue(worker.retired)
                self.assertTrue(worker.joined.is_set())
                self.assertFalse(worker.thread.is_alive())
                self.assertIsNone(worker.thread_handle)
                self.assertEqual(worker.owned, set())
                with self.assertRaises(ValueError):
                    io.read(1, time.monotonic() + 1)
                self.assertEqual(worker.generation, 1)
            finally:
                worker.close()
                os.close(writer)

        def cancellation_history(self, before_entry):
            reader,writer=os.pipe();worker=_PipeWorker(time.monotonic()+2);io=WindowsIO(worker,reader)
            original=worker.kernel.ReadFile;entered=threading.Event();release=threading.Event();outcome=[]
            if before_entry:
                def delayed(*args):
                    entered.set();release.wait();return original(*args)
                worker.kernel.ReadFile=delayed
            else:
                # Model the documented accepted-but-not-completed cancellation
                # result while a real native read and its buffer remain held.
                worker.kernel.CancelSynchronousIo=lambda _:1
            def read():
                try:io.read(1,time.monotonic()+0.15)
                except BaseException as error:outcome.append(error)
            call=threading.Thread(target=read);call.start()
            try:
                self.assertTrue((entered if before_entry else worker.entered).wait(2))
                self.assertTrue(worker.cancel_requested.wait(2))
                self.assertTrue(worker.retired)
                self.assertTrue(worker.thread.is_alive())
                self.assertFalse(worker.joined.is_set())
                self.assertIn(reader,worker.owned)
                generation=worker.generation
                with self.assertRaises(ValueError):worker.perform("read",reader,1,time.monotonic()+1)
                self.assertEqual(worker.generation,generation)
                release.set();os.write(writer,b"x")
                call.join(2);self.assertFalse(call.is_alive())
                self.assertTrue(worker.joined.is_set())
                self.assertEqual(len(outcome),1);self.assertIsInstance(outcome[0],DeadlineExpired)
            finally:
                release.set()
                if call.is_alive():os.write(writer,b"x");call.join(2)
                os.close(writer);worker.close()
            self.assertIsNone(worker.thread_handle)

        def test_transport_deadline_cancel_acceptance_retains_owner_until_completion(self):
            self.cancellation_history(False)

        def test_transport_deadline_cancel_before_syscall_entry_retains_original_generation(self):
            self.cancellation_history(True)


if __name__=="__main__":unittest.main()
