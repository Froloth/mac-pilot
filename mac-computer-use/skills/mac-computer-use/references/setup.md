# Setup, permissions, modes, troubleshooting

## Install
Tools present (`get_app_state`, `act`, `browser`, `simulator`, `webinspector`, `device`, `sensor_replay`, `decide`; Claude Code `mcp__mac-cu__*`, Codex `mcp__mac_cu__*`) → skip. Otherwise, with `<SKILL_DIR>` = folder of SKILL.md and `<AGENT>` = `claude` or `codex`:

```bash
python3 "<SKILL_DIR>/scripts/setup.py" --agent <AGENT>
```

Builds `mac-cu.app` (`~/Library/Application Support/mac-cu`, signed with the user's Apple Development identity if present) and the focus glow with `swiftc`; registers `mac-cu`. Claude Code: also checks the server connects and adds glow hooks. Codex: writes `~/.codex/config.toml`; if the sandbox blocks it, ask to run outside the sandbox. Then the user restarts the agent (Claude Code: close/reopen; Codex: new chat); MCP tools load at startup. On failure show its message (it names what is missing).

mac-cu is one menu bar app for all sessions: first call starts it; it stays until the user quits it. Menu: version, sessions and current work, permissions, modes, manual update guidance. While an LCD window is open it shows in the Dock (bundled icon); clicking restores the most recent LCD. Closing the last LCD returns to menu-bar-only. After a plugin update the next call quits the old app and starts the new one. Updates are manual: update the plugin via its host, rerun the installed `scripts/setup.py`, start a new session.

## Permissions
mac-cu.app itself (not the agent's host app) needs **Accessibility** (apps) and **Screen Recording** (window `screenshot`, decide `picture`). `simulator`, `webinspector`, `device`, `sensor_replay` need neither. When missing, mac-cu asks macOS, opens System Settings and shows a panel with the mac-cu icon: the user drags it into the list. Recheck + show guides (no build): `python3 "<SKILL_DIR>/scripts/setup.py" --permissions`. The menu shows both and opens the guide. After enabling Screen Recording macOS may ask to quit/reopen mac-cu: user quits it in the menu bar; next call restarts it.

## Approval
First use of an app per session (browsers and devtools Chrome too) shows mac-cu's own dialog *Allow mac-cu to use "App"?* (any client). Holds until session end. Denied or no answer in 3 min → stop and tell the user; no workaround. **Always Allow** writes `~/Library/Application Support/mac-cu/always-allow.txt` (kept across updates). Apps in it or in `always-allow.txt` in the skill folder (one name/bundle ID per line) are not asked.

## Simulator preparation
Menu bar/app menu **시뮬레이터 관리…**: [simulator-preparation.md](simulator-preparation.md). Builds, install, launch, logs: simulator-pilot.

## Modes
Change only when the user asks. mac-cu reads modes on each call (no restart); stored in `~/Library/Application Support/mac-cu/modes.json` (kept across updates).

```bash
"<SKILL_DIR>/scripts/mac-cu" --mode                              # print
"<SKILL_DIR>/scripts/mac-cu" --mode input=background show=steps  # set
```

| Mode | Value | Effect |
| --- | --- | --- |
| `input` | `auto` (default) | `act` works in background; accepts a foreground retry after the matching background attempt and observation ([apps.md](apps.md)). |
| | `background` | `act` refuses `foreground`; if background fails, tell the user. |
| | `foreground` | One-shot act restores the previous app; an explicit chain keeps focus between calls. |
| `show` | `glow` (default) | Glow, pointer, preview. |
| | `steps` | Also goal and current step in a box at the window bottom and preview title, 6 s after last step. Add `goal` to `act`. Typed text shows only length; `wait` not counted. |
| | `off` | No glow, pointer, preview. |

`show` needs Claude Code (Codex: no glow). `simulator`, `device`, `browser`, `webinspector` ignore modes. Claude Code: band above the prompt shows modes and last call; `/mac-cu-modes` moves it to a pane with buttons.

## Several agents
- One `mac-cu` process per agent session; calls in a session (subagents too) run one at a time.
- Element numbers belong to the app (`page` numbers to the tab): two agents on one app overwrite each other's numbers. Give each its own app or re-read before acting.
- Claude Code only: each target window gets a colored glow (per session/subagent) and a pointer for 5 s where mac-cu acted. A mostly covered/minimized/other-Space window gets a small live preview, lower right (draggable, closable, click fronts the window); do not depend on it.
- `guides` shows its boxes/rulers on the window for 8 s (not with `show` `off`; Codex: picture and `@` numbers only).

## Troubleshooting
| Problem | Fix |
| --- | --- |
| No mac-cu tools | Run setup, restart agent (Codex: new chat). |
| "mac-cu could not reach its daemon" | `mac-cu.app` missing/not starting: run setup. User can open `~/Library/Application Support/mac-cu/mac-cu.app` to see the error. |
| "The accessibility API is not allowed" | System Settings opened at Privacy & Security > Accessibility with the icon panel. User drags icon in (or turns mac-cu on), retries; still failing: quit mac-cu in menu bar, retry. |
| "Screen Recording is not allowed" | Opened Privacy & Security > Screen & System Audio Recording, same panel. If macOS asks to quit/reopen, user quits mac-cu in menu bar; next call restarts it. `setup.py --permissions` and the menu re-show the guide. |
| "macOS did not allow Apple Events" | Same, Privacy & Security > Automation (browser under mac-cu). |
| "does not allow JavaScript from Apple Events" | See [browser.md](browser.md); or `"engine":"extension"`/`"devtools"`. |
| "The mac-cu extension host refused …" | Chrome's host is another mac-cu than this one (message names both paths). Allowed one is the newer folder → agent runs old mac-cu (setup ran after agent start): restart agent. Else user reruns setup, reloads mac-cu in chrome://extensions, restarts agent. |
| "The mac-cu Chrome extension does not answer" | Not installed/off, or Chrome uses another profile. Not in chrome://extensions = never loaded: Developer mode > Load unpacked; in the dialog cmd+shift+G and paste `~/Library/Application Support/mac-cu/chrome-extension` (hidden). After a plugin update: rerun setup, reload mac-cu in chrome://extensions, restart agent. |
| "did not answer the approval request" | Dialog may be behind windows. Tell the user; retry when asked. |
| Approval dialog every session | User picks Always Allow. |
| decide fails | [verify-decide.md](verify-decide.md). |
| No glow | Codex has none. Claude Code: hooks missing or point to an old skill folder: rerun setup. |
| A click does nothing / keys do nothing | [apps.md](apps.md) notes. |
| simulator: "has no com.apple.coredevice.feature.remote.hid.digitizer" | Simulator still booting, or Xcode < 27. Wait, retry. |
| simulator: keys/taps do nothing | `screenshot`: a sheet/alert may cover the field. `tap` the field first. After a keyboard change, restart the app. |
| simulator: "No screenshot … Stopped after 15 seconds" | simctl waits while the Mac is very busy. Retry later. |
| webinspector errors | [webinspector.md](webinspector.md). |
