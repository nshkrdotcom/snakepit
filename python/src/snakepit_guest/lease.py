"""Pure monotonic grant decisions. Time and identity are supplied by the shell."""
from . import require
from .context import MAX_MS


class LeaseError(ValueError):
    def __init__(self, code):
        self.code = code
        super().__init__(code)


class Grant:
    def __init__(self, request, *, process_origin, configured_hard_ms, now):
        require(type(request) is dict and set(request) == {
            "mode", "grant_ms", "ttl_ms", "hard_ms", "cleanup_reserve_ms"})
        require(request["mode"] in ("linked", "managed_lease", "fixed"))
        for key in ("grant_ms", "hard_ms", "cleanup_reserve_ms"):
            require(type(request[key]) is int and 0 < request[key] <= MAX_MS)
        require(request["cleanup_reserve_ms"] < request["grant_ms"])
        ttl = request["ttl_ms"]
        if request["mode"] == "managed_lease":
            require(type(ttl) is int and 3000 <= ttl <= 300000
                    and request["grant_ms"] == ttl and request["cleanup_reserve_ms"] < ttl)
        else:
            require(ttl is None)
        self.selected = dict(request, hard_ms=min(configured_hard_ms, request["hard_ms"]))
        self.process_origin = process_origin
        self.hard_until = process_origin + self.selected["hard_ms"] / 1000
        self.until = min(self.hard_until, now + request["grant_ms"] / 1000)
        self.last_renewal = None
        self.last_receipt = None
        self.check(now)

    def check(self, now, budget_ms=0):
        reserve = self.selected["cleanup_reserve_ms"] / 1000
        if now >= min(self.until, self.hard_until):
            raise LeaseError("grant_expired")
        if now + budget_ms / 1000 + reserve >= min(self.until, self.hard_until):
            raise LeaseError("grant_too_short")

    def remaining(self, now):
        self.check(now)
        return dict(grant_remaining_ms=int((self.until - now) * 1000),
                    hard_remaining_ms=int((self.hard_until - now) * 1000))

    def renew(self, seq, call_id, now):
        self.check(now)
        if self.selected["mode"] != "managed_lease":
            raise LeaseError("renewal_not_allowed")
        if type(seq) is not int or not 1 <= seq < 2**64:
            raise LeaseError("renewal_sequence_invalid")
        if self.last_renewal is not None:
            old_seq, _ = self.last_renewal
            if (seq, call_id) == self.last_renewal:
                return dict(self.last_receipt)
            if seq != old_seq + 1:
                raise LeaseError("renewal_sequence_invalid")
        elif seq != 1:
            raise LeaseError("renewal_sequence_invalid")
        self.until = min(self.hard_until, now + self.selected["ttl_ms"] / 1000)
        self.last_renewal = (seq, call_id)
        self.last_receipt = self.remaining(now)
        return dict(self.last_receipt)
