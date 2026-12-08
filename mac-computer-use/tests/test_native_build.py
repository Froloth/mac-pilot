"""Compilation routing and failure propagation without native execution."""
import sys
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'skills/mac-computer-use/scripts'))
from native_build import run_swift, sources, SOURCE


def ok(stderr=''):
    return subprocess.CompletedProcess([], 0, '', stderr)


class NativeBuildTests(unittest.TestCase):
    @patch('native_build.subprocess.run')
    def test_typecheck_is_a_single_plain_swiftc_call(self, run):
        run.return_value = ok()
        run_swift(['swiftc', '-typecheck', Path('main.swift')])
        self.assertEqual(run.call_count, 1)
        command = run.call_args.args[0]
        self.assertEqual(command, ['swiftc', '-typecheck', 'main.swift'])
        for flag in ('-import-objc-header', '-weak_framework', '-F'):
            self.assertNotIn(flag, command)

    @patch('native_build.subprocess.run')
    def test_compile_failure_propagates_and_options_pass_through(self, run):
        run.return_value = subprocess.CompletedProcess([], 9, '', 'swiftc failure')
        result = run_swift(['swiftc', '-g', 'main.swift', '-o', 'unused'], capture_output=True, text=True, timeout=180)
        self.assertEqual((result.returncode, result.stderr, run.call_count), (9, 'swiftc failure', 1))
        self.assertEqual(run.call_args.kwargs, {'capture_output': True, 'text': True, 'timeout': 180})
        self.assertFalse(any(str(p).endswith('.o') for p in run.call_args.args[0]))

    def test_sources_are_only_the_desktop_swift_files(self):
        names = [p.name for p in sources()]
        self.assertEqual(names, sorted(names))
        self.assertIn('main.swift', names)
        self.assertEqual([p for p in SOURCE.iterdir() if p.is_dir()], [])
        self.assertEqual(sorted(p.name for p in SOURCE.iterdir()), names)
        self.assertFalse([n for n in names if n.startswith(('Simulator', 'Physical', 'Device', 'WebInspector', 'SensorReplay', 'XCTest'))])


if __name__ == '__main__':
    unittest.main()
