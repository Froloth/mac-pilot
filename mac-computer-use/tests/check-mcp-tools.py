#!/usr/bin/env python3
"""Compile mac-cu and probe its MCP initialize and tools/list replies without a daemon, socket or window.

The production binary is compiled from the canonical sources and never run. A probe built from the same
sources replaces only the command-line dispatch of main.swift (native_check_support.isolated_main) and calls
handle() in process; it never reaches runClient(), runDaemon() or daemon.sock. HOME is redirected into the
output directory, and the probe runs under the bounded parent watchdog.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

tests = Path(__file__).resolve().parent
scripts = tests.parent / 'skills/mac-computer-use/scripts'
sys.path[:0] = [str(tests), str(scripts)]
from native_build import run_swift, sources
from native_check_support import check_routes, isolated_main, run_owned

EXPECTED = ['get_app_state', 'act', 'browser', 'tutor']
REMOVED_PARAMETERS = {'act': 'verify', 'browser': 'verify'}
TUTOR_ACTIONS = ['start', 'update', 'status', 'wait', 'next', 'prev', 'goto', 'focus', 'stop']
TUTOR_EXPECT_KINDS = ['checked', 'value_equals', 'element_appears', 'element_disappears', 'window_title_contains', 'any_change']
PROBE = r'''
for request: [String: Any] in [["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]],
                               ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
                               ["jsonrpc": "2.0", "id": 3, "method": "tools/call",
                                "params": ["name": "get_app_state", "arguments": ["app": "System Settings"]]]] {
    let reply = handle(request) ?? [:]
    let data = try! JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys])
    print("MCP " + String(decoding: data, as: UTF8.self))
}
exit(0)
'''


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output-parent', type=Path, default=None)
    args = parser.parse_args()
    out = Path(tempfile.mkdtemp(prefix='mac-cu-tools-', dir=args.output_parent)).resolve()
    source = out / 'mac-cu-src'
    shutil.copytree(scripts / 'mac-cu-src', source)
    product = sources(source)

    built = run_swift(['swiftc', *product, '-o', out / 'mac-cu'], capture_output=True, text=True, timeout=600)
    if built.returncode:
        sys.exit(f'mac-cu did not compile:\n{built.stderr}')
    print(f'PASS mac-cu compiled from {len(product)} sources: {", ".join(p.name for p in product)}')

    entry = out / 'main.swift'
    entry.write_text(isolated_main((source / 'main.swift').read_text(), PROBE))
    probe = out / 'mcp-probe'
    built = run_swift(['swiftc', *(p for p in product if p.name != 'main.swift'), entry, '-o', probe],
                      capture_output=True, text=True, timeout=600)
    if built.returncode:
        sys.exit(f'The MCP probe did not compile:\n{built.stderr}')

    env = dict(os.environ, CFFIXED_USER_HOME=str(out), HOME=str(out))
    log_path = out / 'probe.log'
    with log_path.open('w') as log:
        check_routes(probe, env, log)
        status = run_owned(probe, ['--native-check'], environment=env, log=log, timeout=30, max_instances=1)
    text = log_path.read_text()
    if status:
        sys.exit(f'The MCP probe exited {status}:\n{text}')
    replies = {r['id']: r for r in (json.loads(line[4:]) for line in text.splitlines() if line.startswith('MCP '))}
    blocked = replies[3]["result"]
    details = blocked["structuredContent"]
    assert blocked["isError"] and details["effect"] == "refused" and "next_call" not in details
    assert details["recovery"] == {"reason": "protected_surface", "action": "ask_user",
                                   "resume_when": "user_confirmed_then_verify", "guidance": ["manual", "tutor", "defer"]}
    assert details["hint"] in blocked["content"][0]["text"] and "Tutor" in details["hint"]
    print("PASS MCP protected-surface refusal with text and structured user guidance")
    info = replies[1]['result']['serverInfo']
    if info.get('name') != 'mac-cu' or 'tools' not in replies[1]['result'].get('capabilities', {}):
        sys.exit(f'Unexpected initialize reply: {replies[1]}')
    names = [tool['name'] for tool in replies[2]['result']['tools']]
    if names != EXPECTED:
        sys.exit(f'tools/list returned {names}, expected {EXPECTED}.')
    by_name = {t['name']: t for t in replies[2]['result']['tools']}
    for tool, parameter in REMOVED_PARAMETERS.items():
        if parameter in by_name[tool]['inputSchema']['properties']:
            sys.exit(f'{tool} still takes {parameter}.')
    instructions = replies[1]['result'].get('instructions', '')
    if any(word in (instructions + json.dumps(replies[2]['result']['tools'])).lower() for word in ('openai', 'decide', 'verify')):
        sys.exit('initialize instructions or tool schemas still mention OpenAI, decide or verify.')
    tutor = by_name['tutor']
    props = tutor['inputSchema']['properties']
    if tutor['inputSchema'].get('required') != ['action'] or props['action'].get('enum') != TUTOR_ACTIONS:
        sys.exit(f'tutor action schema changed: {props["action"]}')
    step = props['steps']['items']
    if step.get('required') != ['title'] or step['properties']['expect']['properties']['kind'].get('enum') != TUTOR_EXPECT_KINDS:
        sys.exit(f'tutor step schema changed: {step}')
    if set(props) != {'action', 'app', 'window', 'title', 'steps', 'step', 'step_patch', 'timeout', 'since_revision', 'wait', 'persist'}:
        sys.exit(f'tutor parameters changed: {sorted(props)}')
    size = len(json.dumps(replies[2]['result']['tools'], separators=(',', ':'), ensure_ascii=False))
    print(f'PASS MCP initialize: serverInfo {json.dumps(info, sort_keys=True)}')
    print(f'PASS MCP tools/list: {json.dumps(names)} ({size} schema chars); act and browser take no verify, no OpenAI/decide/verify text')
    print(f'PASS tutor schema: actions {json.dumps(TUTOR_ACTIONS)}, expect kinds {json.dumps(TUTOR_EXPECT_KINDS)}')
    shutil.rmtree(out)


if __name__ == '__main__':
    main()
