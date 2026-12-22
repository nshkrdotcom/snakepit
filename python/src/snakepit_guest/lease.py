"""Exclusive, monotonic client lease; Python execution is never cancelled here."""

import threading
from uuid import uuid4


class LeaseError(ValueError):
    def __init__(self, code):
        self.code = code
        super().__init__(code)


class Lease:
    def __init__(self, *, ttl_ms=30_000):
        if type(ttl_ms) is not int or not 300 <= ttl_ms <= 300_000:
            raise ValueError("session TTL must be between 300 and 300000 milliseconds")
        self.ttl_ms = ttl_ms
        self._lock = threading.Lock()
        self._session = None
        self._unsafe = False

    def open(self, client_id, now):
        with self._lock:
            if self._unsafe:
                raise LeaseError("incarnation_retired")
            if self._session is not None:
                if self._session["client_id"] != client_id:
                    raise LeaseError("session_busy")
                # Hello is idempotent only for the same random claim nonce.
                # A duplicate cannot extend or revive a claim.
                session = self._live(self._session["session_id"], now)
                return {"session_id": session["session_id"], "lease_ms": self.ttl_ms}
            self._session = dict(
                session_id=uuid4().hex,
                client_id=client_id,
                sequence=0,
                call=None,
                deadline=now + self.ttl_ms / 1000,
                active=False,
                closing=False,
                cleaning=False,
                quarantined=False,
            )
            return {"session_id": self._session["session_id"], "lease_ms": self.ttl_ms}

    def _live(self, session_id, now):
        session = self._session
        if session is None or session["session_id"] != session_id:
            raise LeaseError("session_lost")
        if now >= session["deadline"]:
            session["closing"] = True
            self._unsafe = True
        if session["closing"] or session["quarantined"]:
            raise LeaseError("session_lost")
        return session

    def renew(self, session_id, sequence, call_id, now):
        with self._lock:
            session = self._live(session_id, now)
            if type(sequence) is not int or not 1 <= sequence < 2**64 or not call_id:
                raise LeaseError("sequence")
            if sequence == session["sequence"] and call_id == session["call"]:
                return self.ttl_ms
            if sequence != session["sequence"] + 1:
                raise LeaseError("sequence")
            session.update(
                sequence=sequence, call=call_id, deadline=now + self.ttl_ms / 1000
            )
            return self.ttl_ms

    def begin(self, session_id, now):
        with self._lock:
            session = self._live(session_id, now)
            if session["active"]:
                raise LeaseError("worker_busy")
            session["active"] = True

    def finish(self, session_id, now=None):
        with self._lock:
            if self._session and self._session["session_id"] == session_id:
                self._session["active"] = False
                if now is not None:
                    self._live(session_id, now)

    def close(self, session_id, *, unsafe=False, now=None):
        with self._lock:
            if self._session is None or self._session["session_id"] != session_id:
                raise LeaseError("session_lost")
            self._unsafe |= (
                unsafe
                or self._session["active"]
                or (now is not None and now >= self._session["deadline"])
            )
            self._session["closing"] = True

    def claim_cleanup(self, now):
        with self._lock:
            session = self._session
            if session is None:
                return None
            if now >= session["deadline"]:
                session["closing"] = True
                self._unsafe = True
            if session["closing"] and not any(
                session[k] for k in ("active", "cleaning", "quarantined")
            ):
                session["cleaning"] = True
                return session["session_id"]
            return None

    def cleanup_finished(self, session_id, success):
        with self._lock:
            session = self._session
            if session and session["session_id"] == session_id:
                if success:
                    self._session = None
                else:
                    # A failed finalizer retains ownership obligations. A hung
                    # finalizer never gets here; both cases prevent re-admission.
                    self._unsafe = True
                    session["quarantined"] = True
