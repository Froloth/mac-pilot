#!/usr/bin/env python3
"""Build and sign mac-cu.app, register mac-cu with Claude Code / Codex, and check permissions."""
import argparse, json, os, platform, plistlib, re, shutil, subprocess, sys
from pathlib import Path
from native_build import build_view_capture_resources, run_swift

NAME, LEGACY_NAME, HERE = "mac-cu", "codex-cu", Path(__file__).resolve().parent
SUPPORT, SETTINGS = Path.home() / "Library/Application Support", Path.home() / ".claude/settings.json"
BUNDLE, BUNDLE_ID = SUPPORT / "mac-cu/mac-cu.app", "com.kakao.mac-cu"
SERVER, LOCAL = BUNDLE / "Contents/MacOS/mac-cu", HERE / "mac-cu"
ICON_SOURCE, SIGNING_TEAM_VARIABLE = HERE.parent / "assets/mac-cu-icon.png", "MAC_CU_SIGNING_TEAM"
EXTENSION_FOLDER = SUPPORT / "mac-cu/chrome-extension"
HOST_MANIFEST = SUPPORT / "Google/Chrome/NativeMessagingHosts/com.kakao.mac_cu.json"
CODEX_IN_APP = Path("/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex")
APP_NAMES = {"claude": "Claude Code", "codex": "Codex"}
INFO_PLIST = plistlib.dumps({
    "CFBundleExecutable": NAME, "CFBundleIdentifier": BUNDLE_ID, "CFBundleName": NAME,
    "CFBundleIconFile": "AppIcon", "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "{version}",
    "LSUIElement": True, "NSPrincipalClass": "NSApplication", "NSHighResolutionCapable": True,
}).decode()

def _run(cmd, **kw): return subprocess.run(cmd, capture_output=True, text=True, **kw)
def _err(msg: str) -> bool: print(msg, file=sys.stderr); return False
def _ok(res, prefix: str = "") -> bool:
    detail = (res.stderr.strip() or res.stdout.strip()) if prefix else res.stderr.strip()
    return True if res.returncode == 0 else _err(f"{prefix}{detail}")
def fail(message: str) -> None: print(f"\nSetup stopped: {message}", file=sys.stderr); sys.exit(1)

def build(sources: list, output: Path) -> bool:
    tmp = output.with_name(output.name + ".new")
    if not _ok(_run(["swiftc", "-O", *map(str, sources), "-o", str(tmp)])): return False
    os.replace(tmp, output); return True

def installed_team(bundle: Path = BUNDLE):
    if not bundle.exists(): return None
    shown = _run(["codesign", "-dv", str(bundle)])
    m = re.search(r"^TeamIdentifier=(.+)$", f"{shown.stderr or ''}\n{shown.stdout or ''}", re.M)
    team = m[1].strip() if m else ""
    return None if team in ("", "not set") else team

def certificate_teams() -> dict:
    listed = _run(["security", "find-certificate", "-a", "-Z", "-p", "-c", "Apple Development"]).stdout or ""
    teams = {}
    for block in listed.split("SHA-1 hash:")[1:]:
        digest, pem = block.splitlines()[0].strip().upper(), re.search(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", block, re.S)
        if digest and pem:
            subj = _run(["/usr/bin/openssl", "x509", "-noout", "-subject", "-nameopt", "RFC2253"], input=pem[0] + "\n").stdout or ""
            if m := re.search(r"(?:^|[,=\s])OU=([A-Za-z0-9]+)", subj): teams[digest] = m[1]
    return teams

def signing_identity(bundle: Path = BUNDLE, environ=os.environ) -> str:
    found = _run(["security", "find-identity", "-v", "-p", "codesigning"]).stdout or ""
    ids = [p[1].upper() for l in found.splitlines() if "Apple Development" in l and len(p := l.split()) > 1]
    if not ids: return "-"
    if len(ids) > 1:
        teams, wanted = certificate_teams(), environ.get(SIGNING_TEAM_VARIABLE, "").strip()
        for team in (installed_team(bundle), wanted or None):
            if match := next((i for i in ids if team and teams.get(i) == team), None): return match
        if wanted: print(f"No Apple Development identity of team {wanted} ({SIGNING_TEAM_VARIABLE}) was found; using the first one.")
    return ids[0]

def build_app_icon(resources: Path) -> bool:
    if not ICON_SOURCE.is_file(): return _err(f"App icon is missing: {ICON_SOURCE}")
    iconset = resources.parent / "AppIcon.iconset"
    shutil.rmtree(iconset, ignore_errors=True); iconset.mkdir()
    try:
        for size in (16, 32, 128, 256, 512):
            for scale in (1, 2):
                px, target = str(size * scale), iconset / f"icon_{size}x{size}{'@2x' if scale == 2 else ''}.png"
                if not _ok(_run(["/usr/bin/sips", "--resampleHeightWidth", px, px, str(ICON_SOURCE), "--out", str(target)]), "Could not resize app icon: "):
                    return False
        output = resources / "AppIcon.icns"
        packed = _run(["/usr/bin/iconutil", "--convert", "icns", "--output", str(output), str(iconset)])
        if packed.returncode != 0 or not output.is_file() or not output.stat().st_size:
            return _err(f"Could not build AppIcon.icns: {packed.stderr.strip() or packed.stdout.strip()}")
        return True
    except OSError as error: return _err(f"Could not build app icon: {error}")
    finally: shutil.rmtree(iconset, ignore_errors=True)

def build_app() -> bool:
    tmp = BUNDLE.with_name(BUNDLE.name + ".new")
    shutil.rmtree(tmp, ignore_errors=True)
    contents, resources = tmp / "Contents", tmp / "Contents/Resources"
    for sub in ("MacOS", "Resources", "Helpers"): (contents / sub).mkdir(parents=True)
    version = json.loads((HERE.parents[2] / ".claude-plugin/plugin.json").read_text())["version"]
    (contents / "Info.plist").write_text(INFO_PLIST.format(version=version))
    if not build_app_icon(resources): return False
    if (allow := HERE.parent / "always-allow.txt").exists(): shutil.copy(allow, resources)
    build_view_capture_resources(resources / "view-capture")
    sources = sorted((HERE / "mac-cu-src").glob("*.swift"))
    if not _ok(run_swift(["swiftc", "-O", *map(str, sources), "-o", str(contents / "MacOS/mac-cu")], capture_output=True, text=True)):
        return False
    identity, replay, helper = signing_identity(), HERE.parent / "sensor-replay", contents / "Helpers/macpilot-sensor-replay"
    helper_srcs = [replay / "Sources/MacPilotSensorReplay/SensorReplay.swift", HERE / "mac-cu-src/SimulatorPreparation.swift",
                   replay / "Tools/SensorReplayStage.swift", replay / "Tools/main.swift"]
    if not build(helper_srcs, helper): return False
    codesign = lambda signer, *extra: _run(["codesign", "--force", "--sign", signer, *extra])
    for signer in ((identity, "-") if identity != "-" else ("-",)):
        signed = codesign(signer, str(helper))
        if signed.returncode == 0: signed = codesign(signer, "--identifier", BUNDLE_ID, str(tmp))
        if signed.returncode == 0: identity = signer; break
        if signer != "-": print(f"Could not sign with the Apple Development identity ({signed.stderr.strip()}); signing ad-hoc.")
    if not _ok(signed): return False
    shutil.rmtree(BUNDLE, ignore_errors=True); os.rename(tmp, BUNDLE); shutil.copy2(SERVER, LOCAL); codesign("-", str(LOCAL))
    note = ("ad-hoc: after an update you may have to turn the Accessibility permission of mac-cu on again."
            if identity == "-" else "with your Apple Development identity.")
    print(f"Built {BUNDLE} ({version}), signed {note}")
    return True

def update_hooks(install: bool, dry_run: bool) -> None:
    cmd = f'python3 "{HERE / "focus.py"}"'
    add = {"PostToolUse": [{"matcher": f"mcp__{NAME}__.*", "hooks": [{"type": "command", "command": f"{cmd} post"}]}],
           "Stop": [{"hooks": [{"type": "command", "command": f"{cmd} stop"}]}],
           "SubagentStop": [{"hooks": [{"type": "command", "command": f"{cmd} subagent-stop"}]}]} if install else {}
    is_ours = lambda e: any("focus.py" in h.get("command", "") or "approvals.py" in h.get("command", "")
                            or (h.get("type") == "mcp_tool" and h.get("server") == LEGACY_NAME and h.get("tool") == "turn_ended")
                            for h in e.get("hooks", []))
    settings = json.loads(SETTINGS.read_text()) if SETTINGS.exists() else {}
    old = settings.get("hooks", {})
    hooks = {ev: k for ev in set(old) | set(add) if (k := [e for e in old.get(ev, []) if not is_ours(e)] + add.get(ev, []))}
    if hooks: settings["hooks"] = hooks
    else: settings.pop("hooks", None)
    if dry_run: print(f"Would {'replace' if install else 'remove'} the hooks of this skill in {SETTINGS}."); return
    if SETTINGS.exists(): SETTINGS.with_name("settings.json.backup-mac-cu").write_text(SETTINGS.read_text())
    SETTINGS.parent.mkdir(parents=True, exist_ok=True); SETTINGS.write_text(json.dumps(settings, indent=2) + "\n")
    print(f"{'Updated' if install else 'Removed'} the hooks in {SETTINGS} (backup: settings.json.backup-mac-cu).")

def find_cli(agent: str): return shutil.which(agent) or (str(CODEX_IN_APP) if agent == "codex" and CODEX_IN_APP.exists() else None)

def register_agent(agent: str, cli: str, uninstall: bool) -> None:
    is_claude = agent == "claude"
    for name in ((LEGACY_NAME, NAME) if is_claude else (NAME,)):
        _run([cli, "mcp", "remove", name, *(["--scope", "user"] if is_claude else [])])
    if uninstall:
        print(f'{APP_NAMES[agent]}: removed the MCP server "{NAME}".')
        if is_claude: update_hooks(install=False, dry_run=False)
        return
    spec = json.dumps({"type": "stdio", "command": str(SERVER), "args": []})
    added = _run([cli, "mcp", "add-json", NAME, spec, "--scope", "user"] if is_claude else [cli, "mcp", "add", NAME, "--", str(SERVER)])
    if is_claude and added.returncode != 0: fail(f"`claude mcp add-json` failed:\n{added.stderr.strip() or added.stdout.strip()}")
    check = _run([cli, "mcp", "get", NAME], timeout=60)
    if is_claude:
        status = next((l.strip() for l in check.stdout.splitlines() if l.strip().startswith("Status:")), "")
        print(f'Claude Code: registered "{NAME}" for all your projects. {status}')
        if "Connected" not in status: fail(f"The server did not connect. Run `claude mcp get {NAME}` to see why.")
        update_hooks(install=True, dry_run=False)
    elif added.returncode != 0 or str(SERVER) not in check.stdout:
        fail(f"`codex mcp add` failed:\n{added.stderr.strip() or added.stdout.strip()}")
    else: print(f'Codex: registered "{NAME}" in ~/.codex/config.toml.')

def install_chrome_extension(uninstall: bool) -> None:
    if uninstall:
        HOST_MANIFEST.unlink(missing_ok=True); shutil.rmtree(EXTENSION_FOLDER, ignore_errors=True)
        print("Chrome: removed the mac-cu extension files and native messaging host. Remove the extension in chrome://extensions."); return
    if not HOST_MANIFEST.parent.parent.exists():
        print("Chrome: no Google Chrome profile was found, so the extension engine is not set up."); return
    shutil.copytree(HERE.parent / "chrome-extension", EXTENSION_FOLDER, dirs_exist_ok=True)
    HOST_MANIFEST.parent.mkdir(parents=True, exist_ok=True)
    HOST_MANIFEST.write_text(json.dumps({"name": "com.kakao.mac_cu", "description": "mac-cu", "path": str(SERVER), "type": "stdio",
                                         "allowed_origins": ["chrome-extension://ifkhldnpkcfdbegecenabmnkjonmddng/"]}, indent=2) + "\n")
    print(f"Chrome: copied the mac-cu extension to {EXTENSION_FOLDER} and registered its native messaging host.\n"
          '  Once, to use the browser tool with engine "extension": chrome://extensions > Developer mode on >'
          " Load unpacked > that folder. After a plugin update, click the reload button of mac-cu in chrome://extensions.")

def request_permissions() -> None:
    client = subprocess.Popen([str(SERVER)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    client.stdin.write('{"mac-cu":"permissions"}\n'); client.stdin.flush()
    reply = client.stdout.readline(); client.stdin.close(); client.wait(timeout=15)
    try: print(json.loads(reply)["text"])
    except (ValueError, KeyError): fail(f"the mac-cu daemon did not answer the permissions request. Run `{SERVER} --daemon` to see why.")

def main() -> int:
    parser = argparse.ArgumentParser(description="Connect mac-cu to Claude Code and/or Codex.")
    parser.add_argument("--agent", action="append", choices=sorted(APP_NAMES),
                        help="The agent to connect (repeat for both). Default: every agent whose CLI is found.")
    for flag, help_text in (("--dry-run", "Show what would change; change nothing."),
                            ("--uninstall", "Remove the server (and the Claude Code hooks)."),
                            ("--permissions", "Only check Accessibility and Screen Recording for this app, and show the guides.")):
        parser.add_argument(flag, action="store_true", help=help_text)
    args = parser.parse_args()
    if platform.system() != "Darwin": fail("mac-cu works on macOS only.")
    if args.permissions:
        if not SERVER.exists(): fail("mac-cu is not built yet. Run this script without --permissions first.")
        return request_permissions() or 0
    agents = args.agent or [a for a in APP_NAMES if find_cli(a)]
    if not agents: fail("Neither the `claude` nor the `codex` command was found. Install Claude Code or Codex first.")
    clis = {a: find_cli(a) or fail(f"The `{a}` command was not found. Install {APP_NAMES[a]} first.") for a in agents}
    if args.dry_run:
        action = "remove" if args.uninstall else "build mac-cu.app and focus-overlay, then register"
        print(f'Would {action} the user MCP server "{NAME}" ({SERVER}) for: {", ".join(APP_NAMES[a] for a in agents)}.')
        if "claude" in agents: update_hooks(install=not args.uninstall, dry_run=True)
        print(f"Would {'remove' if args.uninstall else 'write'} {EXTENSION_FOLDER} and {HOST_MANIFEST}."); return 0
    names = " and ".join(APP_NAMES[a] for a in agents)
    quit_daemon = lambda: SERVER.exists() and subprocess.run([str(SERVER), "--quit-daemon"], timeout=15)
    if not args.uninstall:
        if not shutil.which("swiftc"): fail("swiftc was not found. Install the Xcode command line tools: xcode-select --install")
        quit_daemon()
        if not build_app(): fail("mac-cu-src did not build (see the messages above).")
        glow = build([HERE / "focus-overlay.swift"], HERE / "focus-overlay")
        print("Built the focus glow." if glow else "The focus glow did not build. mac-cu still works, with no glow.")
    for agent, cli in clis.items(): register_agent(agent, cli, uninstall=args.uninstall)
    install_chrome_extension(uninstall=args.uninstall)
    if args.uninstall:
        quit_daemon(); shutil.rmtree(BUNDLE, ignore_errors=True); LOCAL.unlink(missing_ok=True)
        print(f"\nDone. Close {names} and open it again."); return 0
    print(f"\nDone. Close {names} and open it again (in Codex, a new chat is enough), so it loads the new tools.\n"
          "mac-cu runs as a menu bar app (mac-cu.app) that the first call starts. It needs the Accessibility "
          "permission, Screen Recording for screenshots, and Automation for the browser tool: System Settings > Privacy & Security.")
    return request_permissions() or 0

if __name__ == "__main__": sys.exit(main())
