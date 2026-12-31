"""Closed native-runtime observation for the still-live qualification owner.

The source-owned observer is loaded from this directory by an exact source pin.
It is a standalone tool dependency, never an SDK or sibling-checkout import.
"""
from __future__ import annotations
import hashlib
from types import ModuleType
import json
import os
from pathlib import Path
import re
import sys


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def unique(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, 'duplicate native observation input key')
        result[key] = value
    return result


def bounded(path, limit):
    require(path.is_absolute() and path.is_file() and not path.is_symlink(), 'absolute regular observation input/source')
    with path.open('rb') as stream:
        content = stream.read(limit + 1)
    require(len(content) <= limit, 'bounded observation input/source')
    return content


def digest(value):
    return hashlib.sha256(value).hexdigest()


def configuration(path):
    raw = bounded(path, 16_384)
    value = json.loads(raw, object_pairs_hook=unique)
    require(type(value) is dict and set(value) == {
        'schema', 'parent_process_id', 'target', 'nonce', 'python_executable_sha256',
        'observer_sha256', 'runner_sha256'}, 'closed native observation input')
    require(value['schema'] == 'snakepit.foundation.native-runtime-input/1', 'native observation input schema')
    require(type(value['parent_process_id']) is int and value['parent_process_id'] > 0, 'original parent OS PID')
    require(value['target'] in {'x86_64-unknown-linux-gnu', 'aarch64-unknown-linux-gnu',
                               'x86_64-pc-windows-msvc', 'aarch64-pc-windows-msvc'}, 'finite native target')
    require(isinstance(value['nonce'], str) and re.fullmatch('[0-9a-f]{32}', value['nonce']), 'exact fresh observation nonce')
    for field in ('python_executable_sha256', 'observer_sha256', 'runner_sha256'):
        require(isinstance(value[field], str) and re.fullmatch('[0-9a-f]{64}', value[field]), 'exact source/executable pin')
    return value, digest(raw)


def observe(config, input_sha256):
    require(sys.version_info[:2] == (3, 13), 'selected Python3.13 required')
    runner = Path(__file__).resolve()
    observer = runner.with_name('native_process.py')
    runner_bytes, observer_bytes = bounded(runner, 65_536), bounded(observer, 65_536)
    require(digest(runner_bytes) == config['runner_sha256'], 'native observation runner pin changed')
    require(digest(observer_bytes) == config['observer_sha256'], 'native process observer pin changed')
    module = ModuleType('_snakepit_native_process')
    module.__file__ = str(observer)
    # Execute the exact bytes whose pin was checked, without a second import
    # read that could substitute a different tool source after verification.
    exec(compile(observer_bytes, str(observer), 'exec'), module.__dict__)
    parent = python = None
    try:
        parent = module.Process(config['parent_process_id'], config['target'])
        python = module.Process(os.getpid(), config['target'])
        require(python.observation['observation']['executable_sha256'] == config['python_executable_sha256'],
                'selected Python executable differs from actual running process image')
        require(digest(bounded(runner, 65_536)) == config['runner_sha256'] and
                digest(bounded(observer, 65_536)) == config['observer_sha256'], 'observer source changed during execution')
        parent.require_live()
        python.require_live()
        report = {'schema': 'snakepit.foundation.native-runtime/1', 'input_sha256': input_sha256,
                  'nonce': config['nonce'], 'target': config['target'],
                  'parent': parent.observation, 'python': python.observation,
                  'python_version': list(sys.version_info[:3]), 'python_executable': str(Path(sys.executable).resolve()),
                  'runner_sha256': config['runner_sha256'], 'observer_sha256': config['observer_sha256'],
                  'parent_exit_observed': False, 'observer_handles_closed': False}
    finally:
        # Closing an observer's pidfd/process handle does not terminate its
        # subject or supply a subject cleanup receipt. The parent remains live.
        if python is not None:
            python.close()
        if parent is not None:
            parent.close()
    require(parent.closed and python.closed, 'both original observation handles closed')
    report['observer_handles_closed'] = True
    return report


def main():
    require(len(sys.argv) == 2, 'one closed observation input file required')
    config, input_sha = configuration(Path(sys.argv[1]))
    report = observe(config, input_sha)
    encoded = json.dumps(report, sort_keys=True, separators=(',', ':'))
    require(len(encoded.encode()) <= 16_384, 'bounded native runtime observation')
    print(encoded, flush=True)


if __name__ == '__main__':
    main()
