---
name: mac-computer-use
description: Operate Mac desktop apps and desktop browser pages with the mac-cu MCP server for accessibility reads and input (get_app_state, act), browser DOM and JavaScript through apple_events, extension or devtools, and guided step-by-step coaching where the user performs each step (tutor). Use for Mac UI tasks without a better API or CLI, for showing the user where a setting or control is, or for mac-cu setup, modes, and multi-session queue coordination. 맥 앱·데스크톱 브라우저 조작, 화면 확인, 단계별 따라하기(tutor)와 다중 에이전트 세션 대기열·협조에 사용한다. Xcode Simulator and physical Apple device (iPhone, iPad, Apple Watch, Apple TV, Vision Pro) automation lives in Froloth/GestureHub.
---

# Mac Computer Use

`mac-cu` (`scripts/mac-cu-src`) is this skill's MCP server (Claude Code `mcp__mac-cu__*`, Codex `mcp__mac_cu__*`). Tools: `get_app_state`, `act`, `browser`, `tutor`. Apps run in the background; the user's pointer, keyboard and front window stay untouched. `tutor` instead brings the app forward and guides the user, who performs each step.

Start with the relevant reference. Follow [recovery](references/recovery.md) for a refusal, partial effect or sign-in prompt, even if the tool returned success.

| Task | Read |
| --- | --- |
| Tools missing, permissions, approval, modes, errors | [setup](references/setup.md) |
| Mac app UI (`get_app_state`, `act`) | [apps](references/apps.md) |
| Web page in a desktop browser (`browser`) | [browser](references/browser.md) |
| Show the user where to click; the user acts (`tutor`) | [tutor](references/tutor.md) |

Rules:
- Prefer a command, API or file; use UI only without another way in. No AppleScript, `osascript` or System Events for UI.
- Read the tree (`act`/`get_app_state`, `browser page`) before a screenshot; use `act` delta results and `browser` `read:true`. Screenshot only for what the tree omits.
- The first use of an app per session shows mac-cu's approval dialog. Denied or no answer in 3 min: stop and tell the user; no workaround.
- Ask right before deleting, sending, paying, changing settings (browser too), uploading files, or typing non-credential personal data.
- Use only the target the user named; confirm results with a fresh tree or screenshot.
- On failure check `structuredContent.effect` and `recovery` or the text hint. Reconcile partial effects first. Stop on denial, timeout of approval or cancellation. See [recovery](references/recovery.md).
- Even without an error, never automate credentials or request secrets in chat. For authentication and protected steps, explain where the user should act, offer [Tutor](references/tutor.md) if they can see the Mac, or pause. Release your focus chain first. After confirmation check a non-sensitive success signal before continuing.
- When asked for guidance, use `tutor`. It never acts. Do not follow it with `act` on the protected step.
- Multiple agent sessions and projects share `mac-cu.app` through per-resource FIFO queues (`act`, mutating `browser`, `tutor start`); inspect live sessions and queues with `mac-cu --status [--json]` or the menu bar. If `coordination.waiting` reports another session waiting, finish or release foreground chains (`act end:true`) promptly.
- Xcode Simulator and physical Apple devices (iPhone, iPad, Apple Watch, Apple TV, Vision Pro) are out of scope since 2.0.0: use `Froloth/GestureHub`. Since 2.3.0, `get_app_state` and `act` on Simulator, iPhone Mirroring, a device UDID or a non-running iPhone/iPad/Watch name start GestureHub in the menu bar and refuse with `structuredContent.next_call` (`gesturehub` `device`/`physical` `list`); continue there.
