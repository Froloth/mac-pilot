#!/usr/bin/env python3
"""Validate the canonical mac-computer-use Plugin package and its marketplace contracts."""
from __future__ import annotations
import json, re, subprocess
from pathlib import Path
from urllib.parse import unquote, urlsplit

ROOT, NAMES = Path(__file__).resolve().parents[1], ('mac-computer-use',)
REPOSITORY = 'https://github.com/Froloth/mac-pilot'
EXCLUDED = {'__pycache__', 'browser-profile', 'always-allow.txt', '.DS_Store'}

def distributable(path: str) -> bool:
    parts = Path(path).parts
    return (parts[0] in NAMES and not (EXCLUDED & set(parts))
            and not path.startswith('mac-computer-use/docs/development/')
            and not path.endswith(('.pyc', '.pyo', '.new'))
            and path not in ('mac-computer-use/skills/mac-computer-use/scripts/mac-cu',
                             'mac-computer-use/skills/mac-computer-use/scripts/focus-overlay'))

def local_targets(markdown: str):
    lines, fence = [], None
    for line in markdown.splitlines():
        if m := re.match(r'^\s{0,3}(`{3,}|~{3,})', line):
            fence = m[1] if fence is None else (None if m[1][0] == fence[0] and len(m[1]) >= len(fence) else fence)
        elif fence is None: lines.append(line)
    text = re.sub(r'(`+).*?\1', '', '\n'.join(lines))
    for pat in (r'!?\[[^\]\n]*\]\(\s*(<[^>\n]+>|[^\s)]+)', r'(?m)^\s{0,3}\[[^\]\n]+\]:\s*(<[^>\n]+>|\S+)'):
        for dest in re.findall(pat, text):
            url = urlsplit(dest.strip('<>'))
            if not url.scheme and not url.netloc and url.path: yield unquote(url.path)

def validate(root: Path = ROOT):
    rjson = lambda p: json.loads(p.read_text())
    gfiles = lambda *a: [r.decode() for r in subprocess.check_output(['git', *a], cwd=root).split(b'\0') if r]
    catalog, claude = rjson(root / '.agents/plugins/marketplace.json'), rjson(root / '.claude-plugin/marketplace.json')
    assert catalog['name'] == claude['name'] == 'mac-pilot'
    assert [p['name'] for p in catalog['plugins']] == [p['name'] for p in claude['plugins']] == list(NAMES)
    readme = (root / 'README.md').read_text()
    for entry, ce in zip(catalog['plugins'], claude['plugins']):
        name, pkg = entry['name'], root / entry['name']
        assert entry['source'] == {'source': 'local', 'path': f'./{name}'} and ce['source'] == f'./{name}'
        manifest, legacy = rjson(pkg / '.codex-plugin/plugin.json'), rjson(pkg / '.claude-plugin/plugin.json')
        for key in ('name', 'version', 'description'): assert manifest[key] == legacy[key], (name, key)
        assert manifest['repository'] == REPOSITORY and manifest['version'] == ce['version']
        assert manifest['description'] == ce['description'] == manifest['interface']['longDescription']
        skill = pkg / 'skills' / name
        assert (skill / 'SKILL.md').read_text().split('description: ', 1)[1].split('\n', 1)[0] == manifest['description']
        assert manifest['description'] in readme
        meta = dict(l.strip().split(': ', 1) for l in (skill / 'agents/openai.yaml').read_text().splitlines() if l.startswith('  '))
        for field, target in (('display_name', 'displayName'), ('short_description', 'shortDescription')):
            assert json.loads(meta[field]) == manifest['interface'][target]
        prompt = json.loads(meta['default_prompt'])
        assert prompt in manifest['interface']['defaultPrompt'] and f'${name}' in prompt
        assert (pkg / '.claude-plugin/plugin.json').is_file() and (skill / 'SKILL.md').is_file()
    for rel in gfiles('ls-files', '-co', '--exclude-standard', '-z'):
        path = root / rel
        if path.is_symlink(): raise AssertionError(f'Symlink is not distributable: {path}')
        if path.is_file() and path.suffix == '.md':
            for target in local_targets(path.read_text()):
                assert (path.parent / target).exists(), ('Broken local link', path.relative_to(root), target)
    for rel in gfiles('ls-files', '-z'):
        if Path(rel).parts[0] in NAMES: assert distributable(rel), f'User/runtime data in Git: {rel}'
    assert re.fullmatch(r'\d+\.\d+\.\d+', (root / 'VERSION').read_text().strip())
    print('PASS canonical mac-computer-use package, both marketplaces, manifests, trigger/UI metadata, local links and source-only delivery')

if __name__ == '__main__': validate()
