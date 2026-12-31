"""Real ZIP format regressions; independent of Elixir/SDK compilation."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

VALIDATOR = Path(__file__).resolve().parents[1] / "qualification/packages/fixtures/wheel_metadata.py"
spec = importlib.util.spec_from_file_location("wheel_metadata", VALIDATOR)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class WheelMetadataTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)

    def archive(self, additional=(), metadata=None):
        path = Path(self.temporary.name) / "fixture.whl"
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr("fixture-2.0.0.dist-info/METADATA", metadata or
                             "Name: fixture\nVersion: 2.0.0\nRequires-Python: >=3.13\n")
            archive.writestr("fixture-2.0.0.dist-info/licenses/LICENSE", "MIT fixture")
            archive.writestr("fixture/__init__.py", "value = 3\n")
            for name, content in additional:
                archive.writestr(name, content)
        return path

    def test_actual_zip_and_optimized_cli(self):
        archive = self.archive()
        expected = {"name": "fixture", "version": "2.0.0", "requires_python": ">=3.13", "requirements": []}
        self.assertEqual(module.inspect_wheel(str(archive)), expected)
        result = subprocess.run([sys.executable, "-I", "-O", str(VALIDATOR), str(archive)],
                                capture_output=True, text=True, timeout=10, check=True)
        self.assertEqual(json.loads(result.stdout), expected)

    def test_case_parent_traversal_and_file_parent_collisions(self):
        for entries in [(('Fixture/other.py', ''),), (('../escape', ''),),
                        (('fixture/A', ''), ('fixture/a/value', '')),
                        (('fixture/holder', ''), ('fixture/holder/value', ''))]:
            with self.subTest(entries=entries):
                path = self.archive(entries)
                with self.assertRaises(ValueError):
                    module.inspect_wheel(str(path))
                result = subprocess.run([sys.executable, "-I", "-O", str(VALIDATOR), str(path)],
                                        capture_output=True, text=True, timeout=10)
                self.assertNotEqual(result.returncode, 0)

    def test_symlink_and_repeated_identity_refuse(self):
        linked = zipfile.ZipInfo("fixture/link")
        linked.create_system = 3
        linked.external_attr = 0o120777 << 16
        with self.assertRaises(ValueError):
            module.inspect_wheel(str(self.archive(((linked, "outside"),))))
        with self.assertRaises(ValueError):
            module.inspect_wheel(str(self.archive(metadata=
                "Name: fixture\nName: another\nVersion: 2.0.0\nRequires-Python: >=3.13\n")))

    def test_crc_corruption_refuses(self):
        path = self.archive()
        body = path.read_bytes()
        self.assertIn(b"value = 3\n", body)
        path.write_bytes(body.replace(b"value = 3\n", b"value = 4\n", 1))
        with self.assertRaises(ValueError):
            module.inspect_wheel(str(path))


if __name__ == "__main__":
    unittest.main()
