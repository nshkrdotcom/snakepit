import unittest
from snakepit_guest import META, encode, decode, error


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


if __name__ == "__main__":
    unittest.main()
