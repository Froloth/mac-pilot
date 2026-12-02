#!/usr/bin/env python3
"""Show focus glow overlays for windows mac-cu works on (post, stop, subagent-stop, selftest)."""
import hashlib, json, os, re, signal, subprocess, sys, tempfile
from pathlib import Path

OVERLAY = Path(__file__).resolve().parent / "focus-overlay"
STATES = Path(tempfile.gettempdir()) / "codex-cu-focus"
MODES = Path.home() / "Library/Application Support/mac-cu/modes.json"
TARGET = re.compile(r'Window: "(?P<title>.*?)"(?:, App: (?P<app>.+?)\.$|\.$| with ~)', re.MULTILINE)
COLORS = ["339cff", "34c759", "ff9f0a", "bf5af2", "ff375f", "64d2ff"]

def texts(value):
    if isinstance(value, str): yield value
    elif isinstance(value, (dict, list)):
        for item in (value.values() if isinstance(value, dict) else value): yield from texts(item)

def targets(response) -> list: return list(dict.fromkeys(m.group("title", "app") for t in texts(response) for m in TARGET.finditer(t)))
def safe(text: str) -> str: return re.sub(r"[^A-Za-z0-9_-]", "_", text or "unknown")
def owner_prefix(session_id: str, agent_id: str = "") -> str: return f"{safe(session_id)}__{safe(agent_id or 'main')}__"
def load(path: Path) -> dict:
    try: return json.loads(path.read_text())
    except (OSError, ValueError): return {}
def is_overlay(pid) -> bool:
    return isinstance(pid, int) and subprocess.run(["ps", "-p", str(pid), "-o", "comm="], capture_output=True, text=True).stdout.strip().endswith("focus-overlay")

def stop_overlays(prefix: str) -> None:
    for path in (STATES.glob(prefix + "*.json") if STATES.is_dir() else ()):
        if is_overlay(pid := load(path).get("pid")): os.kill(pid, signal.SIGTERM)
        path.unlink(missing_ok=True)

def on_post(event: dict) -> None:
    if not OVERLAY.exists(): return
    prefix = owner_prefix(event.get("session_id", ""), event.get("agent_id", ""))
    if load(MODES).get("show") == "off": stop_overlays(prefix); return
    sha1 = lambda s: hashlib.sha1(s.encode()).hexdigest()
    color = COLORS[int(sha1(prefix), 16) % len(COLORS)]
    for title, app in targets(event.get("tool_response")):
        path = STATES / f"{prefix}{sha1(title)[:10]}.json"
        state = load(path)
        if is_overlay(pid := state.get("pid")):
            if app is None or state.get("app") in (app, None): path.touch(); continue
            os.kill(pid, signal.SIGTERM)
        STATES.mkdir(parents=True, exist_ok=True)
        resolved = app or state.get("app")
        meta = {"app": resolved, "title": title}
        path.write_text(json.dumps(meta))
        cmd = [str(OVERLAY), "--title", title, "--color", color, "--state", str(path), *(["--owner", resolved] if resolved else [])]
        proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        path.write_text(json.dumps({**meta, "pid": proc.pid}))

def selftest() -> None:
    assert targets([{"type": "text", "text": 'docs\nWindow: "계산기", App: 계산기.\n0 window'}]) == [("계산기", "계산기")]
    assert targets('There has been no change in the accessibility tree for Window: "A "q" b".') == [('A "q" b', None)]
    assert targets({"c": ['Window: "One", App: X.', 'Window: "Two", App: Y Z.', 'Window: "One", App: X.']}) == [("One", "X"), ("Two", "Y Z")]
    assert targets('The following is a diff from the previous accessibility tree for Window: "계산기" with ~ and +') == [("계산기", None)]
    assert targets("nothing here") == []
    assert owner_prefix("s-1", "") == "s-1__main__" and owner_prefix("s-1", "a/2") == "s-1__a_2__"
    print("ok")

def main() -> int:
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "selftest": return selftest() or 0
    try:
        ev = json.load(sys.stdin); sid = ev.get("session_id", "")
        if mode == "post": on_post(ev)
        elif mode in ("stop", "subagent-stop"):
            stop_overlays(f"{safe(sid)}__" if mode == "stop" else owner_prefix(sid, ev.get("agent_id", "")))
    except Exception: pass
    return 0

if __name__ == "__main__": sys.exit(main())
