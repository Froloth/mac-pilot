#!/bin/bash
# Repository check for the desktop-only mac-computer-use package: distribution, native build routing,
# a headless MCP tools/list probe, security/browser/tutor self-checks and the bounded status item check.
# Scratch output stays under TMPDIR (default /Volumes/InternalFast/tmp). Nothing here contacts the installed
# mac-cu daemon or its daemon.sock; HOME is redirected for every compiled check.
set -euo pipefail
cd "$(dirname "$0")/.."
export TMPDIR="${TMPDIR:-/Volumes/InternalFast/tmp}"
mkdir -p "$TMPDIR"
python3 scripts/validate_distribution.py
python3 -m unittest discover -s scripts/tests -v
python3 -B mac-computer-use/tests/test_native_build.py
src=mac-computer-use/skills/mac-computer-use/scripts/mac-cu-src
tests=mac-computer-use/tests
out="$(mktemp -d "$TMPDIR/mac-pilot-check.XXXXXX")"
trap 'rm -rf "$out"' EXIT
mkdir -p "$out/home"
isolated() { CFFIXED_USER_HOME="$out/home" HOME="$out/home" "$@"; }

# Full mac-cu compile plus in-process initialize and tools/list: exactly the four desktop tools.
python3 -B "$tests/check-mcp-tools.py" --output-parent "$out"

# main.swift without its command-line dispatch, for self-checks that link production definitions.
sed -n '1,/^\/\/ Chrome starts mac-cu as the native messaging host/p' "$src/main.swift" | sed '$d' > "$out/main-definitions.swift"
products=()
for file in "$src"/*.swift; do [[ "$(basename "$file")" == main.swift ]] || products+=("$file"); done
swiftc -parse-as-library "${products[@]}" "$out/main-definitions.swift" "$tests/security-broker-selfcheck.swift" -o "$out/security-broker"
(cd "$out" && isolated ./security-broker)
swiftc -parse-as-library "$src/Browser.swift" "$src/Support.swift" "$tests/browser-safety-selfcheck.swift" -o "$out/browser-safety"
isolated "$out/browser-safety"
swiftc -parse-as-library "$src/AppMatching.swift" "$tests/app-matching-selfcheck.swift" -o "$out/app-matching"
isolated "$out/app-matching"
swiftc -parse-as-library "$src/GestureHubRoute.swift" "$src/AppMatching.swift" "$src/Support.swift" "$tests/gesturehub-route-selfcheck.swift" -o "$out/gesturehub-route"
MAC_CU_NO_GESTUREHUB_LAUNCH=1 isolated "$out/gesturehub-route"
swiftc -parse-as-library "$src/Support.swift" "$src/CoordinationQueue.swift" "$tests/coordination-selfcheck.swift" -o "$out/coordination"
isolated "$out/coordination"
swiftc -parse-as-library "$src/InputSafety.swift" "$src/KeyboardLayout.swift" "$tests/input-safety-selfcheck.swift" -o "$out/input-safety"
isolated "$out/input-safety"
swiftc -parse-as-library "$src/ElementGuard.swift" "$tests/element-guard-selfcheck.swift" -o "$out/element-guard"
isolated "$out/element-guard"
# Companion Protocol v1: codec, privacy projection, scope reduction, peer policy and socketpair/listener publisher.
# The listener binds only under a fresh TMPDIR directory; the daemon's companion-v1.sock is never touched.
swiftc -parse-as-library "$src/CompanionProtocol.swift" "$src/CompanionPublisher.swift" "$tests/companion-selfcheck.swift" -o "$out/companion"
isolated "$out/companion" "$src"
python3 -B "$tests/desktop-e2e/run.py" --build-only --output-parent "$out"
# mac-tutor: pure model/layout/security rules headlessly (plus a source scan of the Tutor files), then the pane and
# spotlight panels offscreen under the bounded watchdog. Neither links the runtime, so no AX read or target app is involved.
swiftc -parse-as-library "$src/Recovery.swift" "$src/TutorModel.swift" "$src/TutorLayout.swift" "$src/SecurityBroker.swift" "$tests/tutor-model-selfcheck.swift" -o "$out/tutor-model"
isolated "$out/tutor-model" "$src"
swiftc -parse-as-library "$src/Recovery.swift" "$src/TutorModel.swift" "$src/TutorLayout.swift" "$src/TutorOverlay.swift" "$src/Support.swift" "$src/SecurityBroker.swift" \
    "$tests/native-selfcheck-entry.swift" "$tests/tutor-ui-selfcheck.swift" -o "$out/tutor-ui"
isolated python3 "$tests/native_check_support.py" --selfcheck "$out/tutor-ui" --timeout 30
python3 -B "$tests/setup-signing-selfcheck.py"
python3 -B "$tests/setup-icon-selfcheck.py"
if [[ "${1:-}" == "--live" || "${MAC_PILOT_LIVE_DESKTOP_CHECKS:-0}" == "1" ]]; then
    python3 -B "$tests/status-item-popover/run.py" --output-parent "$out"
    python3 -B "$tests/desktop-e2e/run.py" --output-parent "$out"
fi
git diff --check
echo "check.sh: all desktop checks passed"
