import selectors
import ssl
import unittest
from unittest.mock import patch

from snakepit_guest.transport import SocketIO


class WantDirections(unittest.TestCase):
    def test_want_read_write_and_interruption_preserve_original_end(self):
        class Peer:
            def set_inheritable(self, value): pass
            def setblocking(self, value): pass
            def close(self): pass
            def recv(self, count):
                event = self.reads.pop(0)
                if isinstance(event, BaseException): raise event
                return event
            def send(self, value):
                event = self.writes.pop(0)
                if isinstance(event, BaseException): raise event
                return event
        peer = Peer()
        peer.reads = [ssl.SSLWantWriteError(), InterruptedError(), ssl.SSLWantReadError(), b"a"]
        peer.writes = [ssl.SSLWantReadError(), InterruptedError(), ssl.SSLWantWriteError(), 1]
        io = SocketIO(peer)
        waits = []
        with patch("snakepit_guest.transport.monotonic", return_value=1), patch("snakepit_guest.transport._wait", side_effect=lambda p, direction, end: waits.append((direction, end))):
            self.assertEqual(io.read(1, 2), b"a")
            self.assertEqual(io.write(b"b", 2), 1)
        self.assertEqual(waits, [(selectors.EVENT_WRITE, 2), (selectors.EVENT_READ, 2), (selectors.EVENT_READ, 2), (selectors.EVENT_WRITE, 2)])
