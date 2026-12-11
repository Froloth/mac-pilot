---
name: mac-computer-use
description: Operate Mac desktop apps and desktop browser pages with the mac-cu MCP server: accessibility reads and input (get_app_state, act), browser DOM and JavaScript through apple_events, extension or devtools, opt-in OpenAI decide/verify, and guided step-by-step coaching where the user performs each step (tutor). Use for Mac UI tasks without a better API or CLI, for showing the user where a setting or control is, or for mac-cu setup, modes, and multi-session queue coordination. 맥 앱·데스크톱 브라우저 조작, 화면 확인, 단계별 따라하기(tutor)와 다중 에이전트 세션 대기열·협조에 사용한다. Xcode Simulator and physical Apple device (iPhone, iPad, Apple Watch, Apple TV, Vision Pro) automation lives in Froloth/GestureHub.
---

# Mac Computer Use

`mac-cu` (`scripts/mac-cu-src`) is this skill's MCP server (Claude Code `mcp__mac-cu__*`, Codex `mcp__mac_cu__*`). Tools: `get_app_state`, `act`, `browser`, `decide`, `tutor`. Apps run in the background; the user's pointer, keyboard and front window stay untouched. `tutor` instead brings the app forward and guides the user, who performs each step.

**Read ONLY the one reference for your task** (setup first if tools are missing):

| Task | Read |
| --- | --- |
| Tools missing, permissions, approval, modes, errors | [setup](references/setup.md) |
| Mac app UI (`get_app_state`, `act`) | [apps](references/apps.md) |
| Web page in a desktop browser (`browser`) | [browser](references/browser.md) |
| `decide`, `verify`, OpenAI key | [verify-decide](references/verify-decide.md) |
| Show the user where to click; the user acts (`tutor`) | [tutor](references/tutor.md) |

Rules:
- Prefer a command, API or file; use UI only without another way in. No AppleScript, `osascript` or System Events for UI.
- Read the tree (`act`/`get_app_state`, `browser page`) before a screenshot; use `act` delta results and `browser` `read:true`. Screenshot only for what the tree omits.
- The first use of an app per session shows mac-cu's approval dialog. Denied or no answer in 3 min: stop and tell the user; no workaround.
- Ask right before deleting, sending, paying, changing settings (browser too), uploading files, or typing passwords/personal data.
- Use only the target the user named; confirm results with a fresh tree or screenshot.
- `decide`/`verify` send screen data to OpenAI: get the user's authorization.
- When the user wants to do it themselves, or the step is a protected surface (System Settings, privacy approval, password), use `tutor`. It never acts; do not follow it with `act` on the same step.
- Multiple agent sessions and projects share `mac-cu.app` through per-resource FIFO queues (`act`, mutating `browser`, `tutor start`); inspect live sessions and queues with `mac-cu --status [--json]` or the menu bar. If `coordination.waiting` reports another session waiting, finish or release foreground chains (`act end:true`) promptly.
- Xcode Simulator and physical Apple devices (iPhone, iPad, Apple Watch, Apple TV, Vision Pro) are out of scope since 2.0.0: use `Froloth/GestureHub`. Since 2.3.0, `get_app_state`, `act` and `decide` on Simulator, iPhone Mirroring, a device UDID or a non-running iPhone/iPad/Watch name start GestureHub in the menu bar and refuse with `structuredContent.next_call` (`gesturehub` `device`/`physical` `list`); continue there.
