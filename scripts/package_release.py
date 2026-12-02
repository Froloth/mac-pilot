#!/usr/bin/env python3
"""Build source-only Plugin zip assets from committed package files."""
from __future__ import annotations
import argparse, hashlib, json, subprocess, zipfile
from pathlib import Path
from validate_distribution import NAMES, ROOT, distributable, validate

def package(root: Path, output: Path):
    validate(root)
    git = lambda *a, **kw: subprocess.check_output(['git', *a], cwd=root, **kw)
    if git('status', '--porcelain', '--untracked-files=normal').strip():
        raise RuntimeError('Commit the reviewed source before packaging a release.')
    output.mkdir(parents=True, exist_ok=True)
    manifest = {'version': (root / 'VERSION').read_text().strip(),
                'commit': git('rev-parse', 'HEAD', text=True).strip(), 'packages': []}
    records = [r.split(b'\t', 1) for r in git('ls-files', '--stage', '-z').split(b'\0') if r]
    for name in NAMES:
        version = json.loads((root / name / '.codex-plugin/plugin.json').read_text())['version']
        target = output / f'{name}-{version}.zip'
        with zipfile.ZipFile(target, 'w', zipfile.ZIP_DEFLATED) as archive:
            for meta, rawpath in records:
                path, mode = rawpath.decode(), meta.split()[0].decode()
                if not path.startswith(f'{name}/'): continue
                if mode not in ('100644', '100755') or not distributable(path): raise RuntimeError(f'Unsafe release input: {path}')
                entry = zipfile.ZipInfo(path, date_time=(2026, 11, 8, 0, 0, 0))
                entry.create_system, entry.external_attr, entry.compress_type = 3, int(mode, 8) << 16, zipfile.ZIP_DEFLATED
                archive.writestr(entry, (root / path).read_bytes())
        manifest['packages'].append({'name': name, 'version': version, 'file': target.name,
                                     'sha256': hashlib.sha256(target.read_bytes()).hexdigest()})
    (output / 'SHA256SUMS').write_text(''.join(f"{p['sha256']}  {p['file']}\n" for p in manifest['packages']))
    (output / 'release.json').write_text(json.dumps(manifest, indent=2) + '\n')
    print(json.dumps(manifest, indent=2))
    return manifest

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=Path('dist'))
    package(ROOT, parser.parse_args().output.resolve())
