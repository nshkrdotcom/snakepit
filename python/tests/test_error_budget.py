import unittest
from snakepit_guest import META, arguments, encode, decode, error


def failure(details):
    return dict(protocol=2, kind="reply", method="invoke", call_id="1" * 32,
                status="unknown", error=dict(code="test", message="", details=details))


class ErrorBudget(unittest.TestCase):
    def test_global_nodes_include_map_keys(self):
        detail = dict(type="map", value=[[str(n), dict(type="null")] for n in range(5000)])
        with self.assertRaises(ValueError):
            encode(failure(detail))

    def test_global_raw_bytes_include_map_keys(self):
        detail = dict(type="map", value=[
            ["a", dict(type="bytes", value=b"a" * (META // 2))],
            ["b", dict(type="bytes", value=b"b" * (META // 2))]])
        with self.assertRaises(ValueError):
            encode(failure(detail))

    def test_depth_is_semantic_not_just_json(self):
        child = dict(type="null")
        for _ in range(32):
            child = dict(type="extension", namespace="n", name="e", value=child)
        with self.assertRaises(ValueError):
            error(dict(code="test", message="", details=dict(type="map", value=[["k", child]])))

    def test_boundary_and_extension_roundtrip(self):
        detail = dict(type="map", value=[["k", dict(type="extension", namespace="n", name="e",
                                                   value=dict(type="bytes", value=b"x" * (META - 3)))]] )
        self.assertEqual(decode(encode(failure(detail))), failure(detail))

    def test_slots_allow_bounded_handles_extensions_and_u64(self):
        def handle(hid):
            return dict(type="handle", value=dict(
                authority_id="auth", authority_epoch="1" * 32, domain_id="worker",
                domain_epoch="2" * 32, scope_id="3" * 32, scope_generation=0,
                owner_id="owner", id=hid, kind="resource",
            ))

        h1, h2 = handle("4" * 32), handle("5" * 32)
        op = lambda pairs: dict(ref=dict(operation_id="op", interface_id="if"),
                                payload=dict(type="slots", value=pairs))
        arguments(op([
            ["a", h1],
            ["b", h2],
            ["flags", dict(type="integer", value="18446744073709551615")],
            ["nested", dict(type="extension", namespace="sb", name="rec",
                            value=dict(type="list", value=[h1]))],
        ]))
        for bad in (
            [["too_many", dict(type="list", value=[h1] * 65)]],
            [["over", dict(type="integer", value="18446744073709551616")]],
            [["under", dict(type="integer", value="-9223372036854775809")]],
        ):
            with self.assertRaises(ValueError):
                arguments(op(bad))


if __name__ == "__main__":
    unittest.main()
