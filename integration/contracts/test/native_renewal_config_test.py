"""Configuration boundary tests only; these do not run or qualify native Q-19."""
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "python/src"))
SOURCE = Path(__file__).resolve().parents[1] / "fixtures/foundation/native_renewal.py"
SPEC = importlib.util.spec_from_file_location("native_renewal_configuration", SOURCE)
FIXTURE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(FIXTURE)


class ConfigurationTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name) / "config.json"
        self.document = {"schema": "snakepit.foundation.native-renewal.config/1",
                         "descriptor": {}, "principal": {}, "target": "parser-only",
                         "barrier": {"address": "127.0.0.1", "port": 12345, "token": "a" * 64}}

    def test_exact_file_bytes_are_returned_without_normalizing_the_identity(self):
        raw = json.dumps(self.document, indent=2).encode() + b"\n"
        self.path.write_bytes(raw)
        observed, document = FIXTURE.configuration(self.path)
        self.assertEqual(observed, raw)
        self.assertEqual(document, self.document)

    def test_root_and_nested_duplicate_keys_are_refused(self):
        raw = json.dumps(self.document)
        for changed in [raw.replace('"descriptor": {}', '"descriptor": {}, "descriptor": {}'),
                        raw.replace('"port": 12345', '"port": 12345, "port": 12346')]:
            with self.subTest(changed=changed):
                self.path.write_text(changed)
                with self.assertRaises(Exception):
                    FIXTURE.configuration(self.path)

    def test_oversized_and_nonregular_configuration_are_refused(self):
        self.path.write_bytes(b" " * 65537)
        with self.assertRaises(Exception):
            FIXTURE.configuration(self.path)
        with self.assertRaises(Exception):
            FIXTURE.configuration(Path(self.directory.name))

    def test_closed_shape_and_numeric_authorized_barrier_are_enforced(self):
        for mutate in [lambda d: d.update(extra=True),
                       lambda d: d["barrier"].update(extra=True),
                       lambda d: d["barrier"].update(port=True),
                       lambda d: d["barrier"].update(address="example.invalid"),
                       lambda d: d["barrier"].update(token="z" * 64)]:
            document = json.loads(json.dumps(self.document))
            mutate(document)
            self.path.write_text(json.dumps(document))
            with self.assertRaises(Exception):
                FIXTURE.configuration(self.path)


if __name__ == "__main__":
    unittest.main()
