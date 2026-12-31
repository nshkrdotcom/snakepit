"""Actual local process identity/refusal tests for the fixed qualification tool."""
from __future__ import annotations
import hashlib
import ctypes
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
RUNNER = ROOT / 'tools/observe_native_process.py'
OBSERVER = ROOT / 'tools/native_process.py'


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def load_observer():
    spec = importlib.util.spec_from_file_location('_test_native_process', OBSERVER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def actual_target():
    module = load_observer()
    suffix = '-pc-windows-msvc' if sys.platform == 'win32' else '-unknown-linux-gnu'
    for arch in ('x86_64', 'aarch64'):
        try:
            process = module.Process(os.getpid(), arch + suffix)
        except ValueError:
            continue
        try:
            return process.observation['target']
        finally:
            process.close()
    raise AssertionError('test interpreter is not native on a supported target')


class NativeProcessTool(unittest.TestCase):
    def config(self):
        return {'schema': 'snakepit.foundation.native-runtime-input/1', 'parent_process_id': os.getpid(),
                'target': actual_target(), 'nonce': '12'*16, 'python_executable_sha256': sha(Path(sys.executable).resolve()),
                'observer_sha256': sha(OBSERVER), 'runner_sha256': sha(RUNNER)}

    def run_probe(self, config):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder).resolve() / 'input.json'
            path.write_text(json.dumps(config), encoding='utf-8')
            with subprocess.Popen([sys.executable, '-I', '-B', '-W', 'error::ResourceWarning', str(RUNNER), str(path)],
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
                try:
                    output, errors = process.communicate(timeout=10)
                except BaseException:
                    process.kill()
                    process.communicate()
                    raise
                return process.pid, process.returncode, output, errors

    def test_actual_parent_and_selected_python_have_pinned_native_images(self):
        config = self.config()
        pid, code, raw, errors = self.run_probe(config)
        self.assertEqual((code, errors), (0, b''))
        report = json.loads(raw)
        self.assertEqual(report['parent']['process_id'], os.getpid())
        self.assertEqual(report['python']['process_id'], pid)
        self.assertEqual(report['nonce'], config['nonce'])
        self.assertEqual(report['python']['observation']['executable_sha256'], config['python_executable_sha256'])
        self.assertTrue(report['observer_handles_closed'])
        self.assertFalse(report['parent_exit_observed'])
        for observation in (report['parent'], report['python']):
            self.assertEqual(observation['target'], config['target'])
            self.assertTrue(observation['native'])
            self.assertFalse(observation['emulated'])

    def test_other_native_architecture_is_refused(self):
        config = self.config()
        config['target'] = ('aarch64' if config['target'].startswith('x86_64') else 'x86_64') + config['target'][config['target'].index('-'):]
        _, code, output, _ = self.run_probe(config)
        self.assertNotEqual(code, 0)
        self.assertEqual(output, b'')

    def test_different_selected_python_image_is_refused(self):
        config = self.config()
        config['python_executable_sha256'] = '0'*64
        _, code, output, _ = self.run_probe(config)
        self.assertNotEqual(code, 0)
        self.assertEqual(output, b'')

    def test_changed_observer_source_is_refused_before_use(self):
        config = self.config()
        config['observer_sha256'] = '0'*64
        _, code, output, _ = self.run_probe(config)
        self.assertNotEqual(code, 0)
        self.assertEqual(output, b'')

    def test_sdk_runner_refuses_an_image_substitution(self):
        source = ROOT / 'tools/qualify_python_sdk.py'
        spec = importlib.util.spec_from_file_location('_test_sdk_native_identity', source)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        target = actual_target()
        # A claimed interpreter image different from the live original process
        # cannot inherit the emulator/host's native coordinate. No substitute
        # binary is executed or supplied as a positive observation.
        with mock.patch.object(module.sys, 'executable', str(source)):
            with self.assertRaises(SystemExit):
                module.native_identity(target)

    def test_actual_original_process_exit_invalidates_its_pinned_handle(self):
        module = load_observer()
        with subprocess.Popen([sys.executable, '-I', '-B', '-c', 'import sys; sys.stdin.buffer.read(1)'],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            observation = None
            try:
                observation = module.Process(child.pid, actual_target())
                observation.require_live()
                output, errors = child.communicate(b'X', timeout=10)
                self.assertEqual((child.returncode, output, errors), (0, b'', b''))
                self.assertTrue(observation.exited())
                with self.assertRaises(ValueError):
                    observation.require_live()
            finally:
                if child.poll() is None:
                    child.kill()
                    child.communicate()
                if observation is not None:
                    observation.close()
                    self.assertTrue(observation.closed)

    def test_observer_refusal_closes_its_original_handle(self):
        module = load_observer()
        target = actual_target()
        if sys.platform == 'win32':
            kernel = ctypes.WinDLL('kernel32', use_last_error=True)
            kernel.GetCurrentProcess.restype = ctypes.c_void_p
            kernel.GetProcessHandleCount.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32)]
            kernel.GetProcessHandleCount.restype = ctypes.c_int
            def count():
                value = ctypes.c_uint32()
                self.assertTrue(kernel.GetProcessHandleCount(kernel.GetCurrentProcess(), ctypes.byref(value)))
                return value.value
            wrong = target.replace('pc-windows-msvc', 'unknown-linux-gnu')
        else:
            count = lambda: len(os.listdir('/proc/self/fd'))
            wrong = target.replace('unknown-linux-gnu', 'pc-windows-msvc')
        baseline = count()
        for _ in range(4):
            with self.assertRaises(ValueError):
                module.Process(os.getpid(), wrong)
        self.assertEqual(count(), baseline)


if __name__ == '__main__':
    unittest.main()
