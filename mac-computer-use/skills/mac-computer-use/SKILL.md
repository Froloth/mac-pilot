---
name: mac-computer-use
description: Operate Mac apps, browser pages, iOS web views, and physical iPhones, iPads and Apple Watch with the mac-cu MCP server. Use for desktop UI tasks without a better API or CLI, web view inspection, XCTest UI automation, input and screenshots on connected iPhones, iPads or paired Apple Watch, or mac-cu setup, modes and simulator preparation. Route iOS Simulator app launch, logs, test data and change verification through simulator-pilot.
---

# Mac Computer Use

`mac-cu` (`scripts/mac-cu-src`) is this skill's MCP server (Claude Code `mcp__mac-cu__*`, Codex `mcp__mac_cu__*`). Tools: `get_app_state`, `act`, `browser`, `simulator`, `webinspector`, `device`, `sensor_replay`, `decide`. Apps run in the background; the user's pointer, keyboard and front window stay untouched. Simulators and USB web views need no AX or Screen Recording permission.

**Read ONLY the one reference for your task** (setup first if tools are missing):

| Task | Read |
| --- | --- |
| Tools missing, permissions, approval, modes, errors | [setup](references/setup.md) |
| Mac app UI (`get_app_state`, `act`) | [apps](references/apps.md) |
| Web page (`browser`) | [browser](references/browser.md) |
| Simulator screen input (`simulator`) | [simulator](references/simulator.md); LCD [device-window](references/device-window.md); **시뮬레이터 관리…** [simulator-preparation](references/simulator-preparation.md) |
| iOS web view (`webinspector`) | [webinspector](references/webinspector.md) |
| `decide`, `verify`, OpenAI key | [verify-decide](references/verify-decide.md) |
| Physical iPhone/iPad/Watch (`device`) | [physical-device](references/physical-device.md) |
| Sensor fixtures in a test app | [sensor-replay](references/sensor-replay.md) |

Rules:
- Prefer a command, API or file; use UI only without another way in. No AppleScript, `osascript` or System Events for UI.
- Read the tree (`act`/`get_app_state`, `browser page`, `simulator describe`) before a screenshot; use `act` delta results, `browser` `read:true`, `simulator` `describe:true`. Screenshot only for what the tree omits.
- The first use of an app per session shows mac-cu's approval dialog. Denied or no answer in 3 min: stop and tell the user; no workaround.
- Ask right before deleting, sending, paying, changing settings (browser too), uploading files, or typing passwords/personal data.
- Use only the target the user named; confirm results with a fresh tree or screenshot. Never open Xcode Device Hub for a physical device.
- `decide`/`verify` send screen data to OpenAI: get the user's authorization.
- Simulator app launch, logs, test data, verification: simulator-pilot.
