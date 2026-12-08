---
name: mac-computer-use
description: Operate Mac desktop apps and desktop browser pages with the mac-cu MCP server: accessibility reads and input (get_app_state, act), browser DOM and JavaScript through apple_events, extension or devtools, and opt-in OpenAI decide/verify. Use for Mac UI tasks without a better API or CLI, or for mac-cu setup and modes. Xcode Simulator and physical Apple device (iPhone, iPad, Apple Watch, Apple TV, Vision Pro) automation lives in Froloth/GestureHub.
---

# Mac Computer Use

`mac-cu` (`scripts/mac-cu-src`) is this skill's MCP server (Claude Code `mcp__mac-cu__*`, Codex `mcp__mac_cu__*`). Tools: `get_app_state`, `act`, `browser`, `decide`. Apps run in the background; the user's pointer, keyboard and front window stay untouched.

**Read ONLY the one reference for your task** (setup first if tools are missing):

| Task | Read |
| --- | --- |
| Tools missing, permissions, approval, modes, errors | [setup](references/setup.md) |
| Mac app UI (`get_app_state`, `act`) | [apps](references/apps.md) |
| Web page in a desktop browser (`browser`) | [browser](references/browser.md) |
| `decide`, `verify`, OpenAI key | [verify-decide](references/verify-decide.md) |

Rules:
- Prefer a command, API or file; use UI only without another way in. No AppleScript, `osascript` or System Events for UI.
- Read the tree (`act`/`get_app_state`, `browser page`) before a screenshot; use `act` delta results and `browser` `read:true`. Screenshot only for what the tree omits.
- The first use of an app per session shows mac-cu's approval dialog. Denied or no answer in 3 min: stop and tell the user; no workaround.
- Ask right before deleting, sending, paying, changing settings (browser too), uploading files, or typing passwords/personal data.
- Use only the target the user named; confirm results with a fresh tree or screenshot.
- `decide`/`verify` send screen data to OpenAI: get the user's authorization.
- Xcode Simulator and physical Apple devices (iPhone, iPad, Apple Watch, Apple TV, Vision Pro) are out of scope since 2.0.0: use `Froloth/GestureHub`. Do not drive the Simulator app or Xcode device windows with `act`.
