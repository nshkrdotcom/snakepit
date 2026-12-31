"""Supplied-time grant laws; original native/guest clocks remain unrelated."""
import unittest
from snakepit_guest.lease import Grant, LeaseError


class GrantHistory(unittest.TestCase):
    def lease(self, *, now=1, origin=0, mode="managed_lease", hard=8000):
        return Grant(dict(mode=mode, grant_ms=3000, ttl_ms=3000 if mode == "managed_lease" else None,
                          hard_ms=hard, cleanup_reserve_ms=500),
                     process_origin=origin, configured_hard_ms=8000, now=now)

    def refused(self, code, call):
        with self.assertRaises(LeaseError) as result:
            call()
        self.assertEqual(result.exception.code, code)

    def test_original_origin_duplicate_receipt_and_sequence_are_immutable(self):
        grant = self.lease()
        receipt = grant.renew(1, "original", 2)
        self.assertEqual(receipt, dict(grant_remaining_ms=3000, hard_remaining_ms=6000))
        self.assertEqual(grant.renew(1, "original", 3), receipt)
        self.assertEqual(grant.until, 5)
        self.assertEqual(grant.hard_until, 8)
        self.assertEqual(grant.process_origin, 0)
        receipt["grant_remaining_ms"] = 999999
        self.assertEqual(grant.renew(1, "original", 3)["grant_remaining_ms"], 3000)
        for seq, call in [(1, "changed"), (3, "skip"), (0, "zero"), (2**64, "overflow"), (True, "boolean")]:
            self.refused("renewal_sequence_invalid", lambda seq=seq, call=call: grant.renew(seq, call, 3))
        self.assertEqual(grant.until, 5)
        self.refused("grant_too_short", lambda: grant.check(4.5))
        self.refused("grant_expired", lambda: grant.renew(2, "late", 5))

    def test_bootstrap_age_and_every_renewal_share_the_original_hard_end(self):
        grant = self.lease(now=4)
        self.assertEqual(grant.until, 7)
        receipt = grant.renew(1, "one", 5)
        self.assertEqual(grant.until, 8)
        self.assertEqual(receipt["hard_remaining_ms"], 3000)
        grant.renew(2, "two", 6)
        self.assertEqual(grant.until, 8)
        self.assertEqual(grant.hard_until, 8)
        self.refused("grant_expired", lambda: self.lease(now=8))
        self.refused("grant_too_short", lambda: self.lease(now=7.5))

    def test_fixed_linked_and_budget_equality_cannot_renew_or_extend(self):
        for mode in ("fixed", "linked"):
            grant = self.lease(mode=mode)
            self.refused("renewal_not_allowed", lambda: grant.renew(1, "one", 2))
            grant.check(1, 2499)
            self.refused("grant_too_short", lambda: grant.check(1, 2500))
        reduced = self.lease(hard=5000)
        self.assertEqual(reduced.hard_until, 5)
        grant = self.lease(origin=-100, now=-99)
        self.assertEqual(grant.hard_until, -92)
        self.assertEqual(grant.until, -96)
