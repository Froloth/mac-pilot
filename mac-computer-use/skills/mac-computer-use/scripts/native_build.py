"""Canonical mac-cu Swift compilation for macOS (no launch or install)."""
import subprocess, sys
from pathlib import Path

SOURCE = Path(__file__).resolve().parent / 'mac-cu-src'

def sources(source=SOURCE):
    """The mac-cu product sources: every Swift file directly in mac-cu-src, in a stable order."""
    return sorted(Path(source).glob('*.swift'))

def run_swift(command, *, source=SOURCE, **kwargs):
    """Run one swiftc command unchanged. `source` stays for callers that compile a copied tree."""
    return subprocess.run(list(map(str, command)), **kwargs)

if __name__ == '__main__':
    raise SystemExit(run_swift(['swiftc', *sys.argv[1:]]).returncode)
