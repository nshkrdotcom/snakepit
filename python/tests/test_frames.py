import json
import unittest
from pathlib import Path
from snakepit_guest import decode, encode


class Frames(unittest.TestCase):
    def test_corpus_envelope_is_unicode_scalar_json(self):
        corpus = json.loads(
            (Path(__file__).parents[2] / "contracts/frame-vectors.json").read_text(encoding="utf-8")
        )
        # Invalid wire JSON belongs in frame_hex, not the enclosing document.
        json.dumps(corpus, ensure_ascii=False).encode("utf-8")

    def test_contract(self):
        from snakepit_guest.lease import Lease, LeaseError

        lease = Lease(ttl_ms=500)
        session = lease.open("client", 0)["session_id"]
        self.assertEqual(lease.renew(session, 1, "one", 0.25), 500)
        self.assertEqual(lease.renew(session, 1, "one", 0.6), 500)
        with self.assertRaises(LeaseError):
            lease.renew(session, 1, "other", 0.6)
        with self.assertRaises(LeaseError):
            lease.renew(session, 2, "late", 0.75)
        cases = json.loads(
            (Path(__file__).parents[2] / "contracts/frame-vectors.json").read_text()
        )["vectors"]
        requests = {v["name"]: v.get("metadata") for v in cases}
        for v in cases:
            with self.subTest(v["name"]):
                context = v.get("context", {})
                data = bytes.fromhex(v["frame_hex"])
                if v["expected"] == "accept":
                    options = dict(linked=context.get("qualified_linked_custody", True),
                                   request=requests.get(context.get("matching_request")))
                    message = decode(data, **options)
                    self.assertEqual(decode(encode(message), **options), message)
                else:
                    with self.assertRaises(ValueError):
                        decode(
                            data,
                            linked=context.get("qualified_linked_custody", True),
                            request=requests.get(context.get("matching_request")),
                        )
