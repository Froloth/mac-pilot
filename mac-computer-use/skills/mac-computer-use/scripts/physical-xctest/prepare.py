#!/usr/bin/env python3
"""Build a physical-device runner using local Xcode signing assets."""
import argparse, hashlib, json, os, plistlib, shutil, subprocess, sys, tempfile
from pathlib import Path

run = lambda *cmd, **kw: subprocess.run(cmd, check=True, **kw)
load_plist = lambda path: plistlib.loads(path.read_bytes())

def apply_runner_icon(host, build, watch):
    catalog, icon = build / "Runner.xcassets", build / "Runner.xcassets/AppIcon.appiconset"
    icon.mkdir(parents=True)
    src = Path(__file__).resolve().parents[2] / "assets/mac-cu-icon.png"
    shutil.copyfile(src, icon / src.name)
    info = {"author": "xcode", "version": 1}
    item = {"filename": src.name, "idiom": "universal", "platform": "watchos" if watch else "ios", "size": "1024x1024"}
    (catalog / "Contents.json").write_text(json.dumps({"info": info}))
    (icon / "Contents.json").write_text(json.dumps({"images": [item], "info": info}))
    plist, partial = host / "Info.plist", build / "AppIcon.plist"
    meta = load_plist(plist)
    devs = ["--target-device", "watch"] if watch else ["--target-device", "iphone", "--target-device", "ipad"]
    run("xcrun", "actool", "--compile", str(host), "--platform", "watchos" if watch else "iphoneos",
        "--minimum-deployment-target", meta["MinimumOSVersion"], *devs,
        "--app-icon", "AppIcon", "--output-partial-info-plist", str(partial), str(catalog), stdout=sys.stderr)
    meta.update(load_plist(partial), CFBundleDisplayName="MacPilot Runner")
    plist.write_bytes(plistlib.dumps(meta, fmt=plistlib.FMT_BINARY))
    run("codesign", "-d", "--extract-certificates", str(host), cwd=build)
    signer = hashlib.sha1((build / "codesign0").read_bytes()).hexdigest()
    run("codesign", "--force", "--sign", signer, "--preserve-metadata=identifier,entitlements,flags,runtime", str(host))

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--output", type=Path, required=True, help="Build root on a volume with space for Xcode outputs")
    p.add_argument("--team", required=True, help="Apple development team identifier")
    p.add_argument("--dry-run", action="store_true", help="Show the output root and registration path without building")
    p.add_argument("--platform", choices=["iOS", "watchOS"], default="iOS", help="Device platform to build and register")
    args = p.parse_args()
    watch, root = args.platform == "watchOS", args.output.expanduser().resolve()
    pointer = Path.home() / "Library/Application Support/mac-cu" / ("watch-xctest.json" if watch else "physical-xctest.json")
    if args.dry_run: return print(json.dumps({"output": str(root), "registration": str(pointer)}))
    root.mkdir(parents=True, exist_ok=True)
    build = Path(tempfile.mkdtemp(prefix="macpilot-runner-", dir=root))
    run("xcodebuild", "-project", str(Path(__file__).resolve().with_name("MacPilot.xcodeproj")),
        "-scheme", "MacPilotRunner", "-configuration", "Debug", "-destination", f"generic/platform={args.platform}",
        "-derivedDataPath", str(build), f"OBJROOT={build / 'Build/Intermediates.noindex'}",
        f"SYMROOT={build / 'Build/Products'}", f"SHARED_PRECOMPS_DIR={build / 'Build/Intermediates.noindex/PrecompiledHeaders'}",
        f"CLANG_MODULE_CACHE_PATH={build / 'ModuleCache.noindex'}", "CODE_SIGN_STYLE=Automatic",
        f"DEVELOPMENT_TEAM={args.team}", "COMPILER_INDEX_STORE_ENABLE=NO", "build-for-testing", stdout=sys.stderr)
    config, = (build / "Build/Products").glob("*.xctestrun")
    target = load_plist(config)["MacPilotRunner"]
    host = Path(target["TestHostPath"].replace("__TESTROOT__", str(config.parent)))
    apply_runner_icon(host, build, watch)
    run("codesign", "--verify", "--deep", "--strict", str(host))
    if load_plist(host / "Info.plist")["CFBundleIdentifier"] != target["TestHostBundleIdentifier"]:
        raise RuntimeError("XCTest host bundle identifier does not match the run configuration")
    if not (host / "embedded.mobileprovision").is_file():
        raise RuntimeError("Physical runner has no embedded provisioning profile")
    pointer.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=pointer.parent, delete=False) as tmp:
        json.dump({"configuration": str(config), "transport": "watch-files-v1" if watch else "usb-socket-v1"} | ({} if watch else {"network": "files-v1"}), tmp)
    os.replace(tmp.name, pointer)
    print(json.dumps({"configuration": str(config), "runner": str(host)}))

if __name__ == "__main__": main()
