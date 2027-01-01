"""Concrete TLS1.3/mTLS and absolute-deadline production adapter witnesses.

Certificates are fresh case-local fixtures. No private key is checked into source
or printed. Native Linux/Windows execute the same socket/SSL code; receipts are
scoped to the actual host, never another architecture.
"""
from dataclasses import replace
from pathlib import Path
import queue
import socket
import sys
import threading
import time
import unittest
from unittest.mock import patch

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from snakepit_guest.transport import (ALPN, DeadlineExpired, SocketIO, TLSCredentials,
    TransportConfig, _context, _tls, read_exact, write_all)


class TLSNative(unittest.TestCase):
    root: Path

    def setUp(self):
        self.opened = []
        self.addCleanup(self.retire)
    def retire(self):
        for io in self.opened:
            io.close(time.monotonic())
    def config(self, name, role):
        credentials = TLSCredentials(str(self.root / (name + ".pem")),
            str(self.root / (name + ".key")), str(self.root / "ca.pem"))
        return TransportConfig(kind="tls", role=role, credentials=credentials,
            endpoint_host="127.0.0.1" if role == "dial" else None,
            bind_address="127.0.0.1" if role == "accept" else None,
            advertised_host="127.0.0.1" if role == "accept" else None, port=1 if role == "dial" else 0,
            peer_name="service.invalid" if role == "dial" else "controller.invalid",
            principal_policies={"fixture": {"kind": "authenticated", "subject": "controller", "tenant": None, "delegation_id": None}})
    def pair(self, *, wrong_identity=False, wrong_alpn=False):
        left, right = socket.socketpair()
        server, client = self.config("service", "accept"), self.config("controller", "dial")
        if wrong_identity:
            server = replace(server, peer_name="unapproved-controller.invalid")
        server_ctx, client_ctx = _context(server), _context(client)
        if wrong_alpn:
            client_ctx.set_alpn_protocols(["unapproved/1"])
        replies = queue.Queue(maxsize=1)
        end = time.monotonic() + 2
        def accept():
            try:
                replies.put(_tls(left, server, server_ctx, end))
            except BaseException as failure:
                replies.put(failure)
        worker = threading.Thread(target=accept)
        worker.start()
        try:
            try:
                outgoing = _tls(right, client, client_ctx, end)
            except BaseException as failure:
                outgoing = failure
            incoming = replies.get(timeout=3)
        finally:
            worker.join(timeout=3)
            self.assertFalse(worker.is_alive(), "handshake ownership has not retired")
        for io in (outgoing, incoming):
            if isinstance(io, SocketIO):
                self.opened.append(io)
        return outgoing, incoming

    def test_actual_mtls13_and_buffered_plaintext_before_socket_wait(self):
        with patch.object(socket, "getaddrinfo", side_effect=AssertionError("SDK attempted DNS")):
            client, server = self.pair()
            self.assertIsInstance(client, SocketIO)
            self.assertIsInstance(server, SocketIO)
            self.assertEqual(client.peer.version(), "TLSv1.3")
            self.assertEqual(server.peer.selected_alpn_protocol(), ALPN)
            write_all(server, b"abcdef", time.monotonic() + 1)
            self.assertEqual(read_exact(client, 1, time.monotonic() + 1), b"a")
            self.assertEqual(client.peer.pending(), 5)
            with patch("snakepit_guest.transport._wait", side_effect=AssertionError("buffered plaintext waited on socket")):
                self.assertEqual(read_exact(client, 5, time.monotonic() + 1), b"bcdef")

    def test_valid_ca_wrong_controller_identity_and_wrong_alpn_refuse(self):
        for options in ({"wrong_identity": True}, {"wrong_alpn": True}):
            with self.subTest(options=options):
                client, server = self.pair(**options)
                self.assertIsInstance(server, BaseException)
                self.assertNotIsInstance(server, SocketIO)
                if isinstance(client, SocketIO):
                    with self.assertRaises((EOFError, OSError)):
                        read_exact(client, 1, time.monotonic() + 1)

    def test_tls_partial_body_and_nonreading_writer_share_absolute_end(self):
        client, server = self.pair()
        write_all(server, b"x", time.monotonic() + 1)
        with self.assertRaises(DeadlineExpired):
            read_exact(client, 4, time.monotonic() + 0.03)
        client.peer.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
        with self.assertRaises(DeadlineExpired):
            write_all(client, b"z" * (8 * 1024 * 1024), time.monotonic() + 0.03)
        self.assertFalse(client.closed)
        client.close(time.monotonic())
        self.assertTrue(client.closed)

    def test_tls_close_does_not_wait_for_peer_eof_after_original_end(self):
        client, server = self.pair()
        client.close(time.monotonic() + 0.03)
        self.assertTrue(client.closed)
        self.assertEqual(client.peer.fileno(), -1)
        self.assertFalse(server.closed)
        # Closing the adapter is not a claim that its external peer ceased.
        self.assertGreaterEqual(server.peer.fileno(), 0)


if __name__ == "__main__":
    TLSNative.root = Path(sys.argv.pop(1))
    unittest.main()
