---
name: simulator-pilot
description: Use for iOS Simulator app launch, logs, screen interaction, test data and change verification. Use mac-computer-use for screen controls; follow the project build instructions for compilation. Excludes Mac desktop/browser/web view tasks and account signup.
---

# Simulator Pilot

Tools: mac-cu `simulator`/`sensor_replay` (mac-computer-use plugin), `sim-pilot` CLI (`<SKILL_DIR>/tool/sim-pilot.swift`), `xcrun simctl`, `xcrun devicectl` (Xcode 27+).

Setup: `xcodebuild -version` (mac-cu `simulator` needs Xcode 27+; else [fallbacks](references/fallbacks.md)); `~/.local/bin/sim-pilot --version` missing/older than source → `mkdir -p ~/.local/bin && swiftc -O "<SKILL_DIR>/tool/sim-pilot.swift" -o ~/.local/bin/sim-pilot`. No `simulator` tool: install mac-computer-use, restart agent.

## Device
- Prepare runtimes/devices: mac-cu menu **시뮬레이터 관리…** (no auto-boot; blocks claimed devices). Show `sim-pilot status` once; live view: **시뮬레이터 상태 창 열기…**. Announce each change and how to revert.
- One booted device: use it; several: ask once. Pass its UDID as `device`. None: choose from `simctl list devices available`, boot with `acquire`. User watching: `simulator {"action":"window","device":"<UDID>"}` ([device-hub](references/device-hub.md)).
- Claims: `sim-pilot devices|claims|sessions` (`claimed_by`, `mine`). Mine: `claim --udid <UDID> --note "<task>"` (implicit claim expires after 30 min idle); done: `release --udid <UDID> [--to <session>]`.
- `mine:false`: never shut down, reboot, fold, rotate, change settings or send input. `request --udid <UDID> --note "<why>"` or `acquire --udid <UDID> --wait <s> --note "<task>"` (rejected: exit 4); replies in `requests` `outgoing`. Urgent: ask the user; if OK, `claim --force`.
- Incoming (`요청:`/`Notice:`, `requests` `incoming`): `release [--to]` or `decline --udid <UDID> --note "<until>"`. Requests expire in 30 min.
- Boot budget: before any boot (`simctl boot`, `xcodebuild test`, device panel, Xcode run/preview) run `sim-pilot budget` (`--would-boot [--udid]`; exit 3 = full). `canBoot.default` false: reuse a device with `owned:false`, wait, or tell the user who holds them. Boot only via `acquire --udid <UDID> --note "<task>"` (exit 3 = full). One device per session; finish: `simctl shutdown <UDID>` only if `acquire` returned `booted:"now"` (never shut down `booted:"already"` devices), then `release`. Limit: **시뮬레이터 동시 실행 제한**. mac-cu may shut down unclaimed idle devices.

## Route (read one)
| Request | File |
|---|---|
| Launch, logs, schemes | [launch-and-log](references/launch-and-log.md) |
| Tap, type, scroll, screenshot, Duo | [drive](references/drive.md) |
| Photos, location, permissions, push, Face ID, rotate, record, sensor replay | [test-data](references/test-data.md) |
| Verify a fix | [verify](references/verify.md) |
| Crash, shutdown, boot failure | [known-issues](references/known-issues.md) |
| Account signup, build, unit tests | project instructions |

## Rules
- Real scheme (`com.kakao.talk`): confirm with the user, then `--allow-real`.
- Confirm before `simctl erase`, `privacy reset`, `uninstall`.
- Tools send events only: verify with `describe`/`screenshot`.
- Saved files: `~/Documents/claude-outputs/simulator-pilot/` unless the user chooses.
- Never copy PII or tokens from logs or screens.
