# iOS Simulator: simulator

`simulator {"action":…,"device"?:…}` on a booted simulator (Xcode 27+). `device` = name or UDID from `list`; omit if only one is booted. First call per simulator is ~1 s slower (virtual keyboard and touch screen connect; kept until session end). Launch, logs, test data, verification: simulator-pilot.

| Action | Fields | Effect |
| --- | --- | --- |
| `list` | | Booted simulators: name, UDID, runtime, screen points, use column. |
| `describe` | `query`? | Front app elements: role, label, id, value, center, size (points). `query` keeps elements whose label/id/value is or contains it. `[partly off screen]`/`[off screen]` = left behind by a screen. |
| `wait` | `target`, `timeout`? | Wait (default 10, max 60 s) for an element whose label/id/value is/contains `target`; returns it. |
| `screenshot` | `guides`? | One pixel per point; use pixels as `x`,`y`. Multi-screen device (iPhone Duo): one picture per screen, off screen black; `tap`, `swipe`, `describe` use the screen marked on. `guides`: rulers, 100 px grid, numbered boxes + element centers/sizes. |
| `tap` | `x`,`y` or `target`; `seconds`?, `timeout`? | Touch; `seconds` = long press. `target` without `x`,`y` taps the element center (waits `timeout`, default 5 s; wholly-on-screen first). |
| `swipe` | `x`,`y`,`to_x`,`to_y`,`seconds`? | One-finger drag (0.3 s). Scroll, page, pull down. |
| `gesture` | `frames` | Up to 3 fingers as touchscreen HID, no test runner. Frame: `time` (s), `touches` [`id` 1–3, `phase` down/move/up, `x`,`y` points]. Multi-tap, hold, long-press drag, pinch, rotation, 2–3 finger pan. |
| `key` | `key` | Hardware key/combo: `Return`, `cmd+l`, `cmd+a`, `delete`, `escape`, `shift+Tab`. |
| `type` | `text` | Hardware keyboard: US chars, or Hangul as two-set keys. |
| `paste` | `text` | Any text (Korean+Latin, emoji). |
| `button` | `button`,`seconds`? | `home`, `lock` (=`side`), `siri`. After `home` waits ≤3 s until the tree leaves the last app; names the front app. |
| `hinge` | `degrees`? or `state`? | Foldable (iPhone Duo): 0 closed…180 open, or `closed`/`open`. Answers with the read-back angle and active screen (cover when closed). Swap hysteresis: opening, 90° keeps cover, 110° → inner; closing, 75° keeps inner, 60° → cover. Moves through intermediate angles at 60 Hz (a jump stops SpringBoard following the hinge until the device sleeps/wakes; answer says cover/inner "did not come on": press `lock` twice). No args = read. One-screen device refuses. |
| `views` | `app`?, `query`? | Legacy schema-1: returns viewCapture.status=unavailable + error; starts no debugger. Capture and hidden/alpha edits: LCD window's separate **3D 뷰 검사**, explicit. Do not bypass validation mode via this action. No UIKit highlight in LCD. |
| `press` | `target` | AXPress on the element (as VoiceOver), no coordinates: works for covered/partly off-screen elements. Uncreated list cells are not in the tree; scroll first. |
| `crown` | `amount`? | Apple Watch Digital Crown (default 60). Positive scrolls down. |
| `window` | `close`? | Opens mac-cu's live LCD window (no Device Hub/Simulator.app). Again = activate/restore/focus; `close:true` closes. Closes on simulator shutdown. Full controls: [device-window.md](device-window.md). |
| `rotate` | `orientation` | `portrait`, `landscape-left`, `landscape-right`, `upside-down`; answers with rotation. Front app turns only to supported orientations (iPhone SpringBoard stays portrait). |

## Token saving
- Prefer `describe` (text) over `screenshot`. Prefer `tap` with `target` (id steadier than label) over coordinates.
- `describe` returns a delta after the first call (`"tree":"full"` forces the whole tree); `"describe":true` on `tap`/`swipe`/`type`/`press`/`button`/`key` folds an AX delta (~250 ms after input) into its result. Use `screenshot` only for color, layout, images, drawn views.

## Rules and pitfalls
- **Focus first.** Keys go to the focused field: `tap` it, or use the app's key command (Safari `cmd+l`).
- **Gesture timelines.** `time` increasing within 0…10 s (≤1,201 frames), end with all fingers up; a missing active finger stays held. Moves interpolate linearly at 60 Hz; add points for curves, repeat a point to hold. Same-frame fingers change together. Keep screen and orientation unchanged. Cancel/failure releases contacts (no UIKit `touchesCancelled` promise). No pressure/Pencil tilt. Example: simulator-pilot `references/drive.md`.
- **`type` follows the keyboard** current when the app started (Korean: Latin keys → Hangul; English the reverse). mac-cu refuses text that would come out wrong → use `paste`. Keyboard-changing keys (Caps Lock, ctrl+space, globe) change the setting, not the running app: do not use. To change: `xcrun simctl spawn <UDID> defaults write com.apple.keyboard.preferences KeyboardLastUsed "ko_KR@sw=Korean;hw=Automatic"` (or `en_US@sw=QWERTY;hw=Automatic`), then `xcrun simctl terminate` + `launch` the app.
- **`paste` asks.** iOS shows *"App" wants to paste from …* (*붙여넣기 허용*): `screenshot`, `tap` **Allow Paste**. Text stays on the Mac pasteboard and all booted simulators until 2 s after that tap (max 60 s), then the user's pasteboard is restored. Accessible native inputs: opens the three-finger editing menu, chooses Paste only if the selection is unchanged (else stops). Others: cmd+V. Verify the result; the app can refuse.
- Events only: the tool does not know what the app did. Check with `describe`/`screenshot`.
- Folds/turns: `tap`, `swipe`, `describe`, `screenshot` read the screen that is on and its rotation per call (also after Device Hub changes). On a turned device `x`,`y` = screenshot pixels as shown.
- Tree omits: other-process views (share sheet shows only `PopoverDismissRegion`; Safari/WKWebView pages → `webinspector`, [webinspector.md](webinspector.md)); tap those from screenshot pixels. Some apps hide elements while the keyboard is up (KakaoTalk search); keys remain. System alerts, keyboard, Control Center, lock screen are in the tree at screenshot pixels.
- Tree can lag a few seconds after a same-app screen change (Control Center edit mode): `wait` for a new-screen element before tapping.
- Agents operate with this tool, not `act` on the window. User can use the LCD directly: click/drag = touch, Option-drag = mirrored two fingers (pinch/rotate), Mac keyboard passes through, scroll drags a finger (Crown on Watch), Shift-Command-H home, Shift-Command-L lock. Touch markers are viewer-only, not in screenshots.
- Tree source: simulator accessibility (AccessibilityPlatformTranslation).
- Known problems (Xcode 27.2): all booted simulators can shut down at once (`SIGTERM_TIMEOUT`, not this tool); a simulator booted together with another can lack displays and crash SpringBoard (shut down, boot alone); `verify` can fail with `'str' object has no attribute 'to_dict'` (use a screenshot). List: simulator-pilot `references/known-issues.md`.

## Device Hub (`com.apple.dt.Devices`)
Shows the simulator and has Home, Screenshot, Record, Rotate Right, Closed/Partially Open/Open, and settings (Appearance, Text Size, Reduce Motion, VoiceOver, Location…). Read/press via `get_app_state`/`act` in background; no Accessibility/Screen Recording needed for the agent's app. No window: `open -b com.apple.dt.Devices` (fronts once).

## Claims, limit, Notice
- Menu bar mac-cu menu lists booted simulators (screen on, rotation, using session); **시뮬레이터 상태 창 열기…** opens a window refreshed every 5 s: point the user there.
- Limit shown as "시뮬레이터 5대 · 제한 3대(자동)"; follows Mac memory/free disk unless the user picks a number under **시뮬레이터 동시 실행 제한**. Over limit: menu shows `⚠ 시뮬레이터 5/3`. With auto shutdown on, mac-cu shuts down default-set devices unused for 15 min while over limit (never Xcode Previews devices) and says which and why. Before booting: `sim-pilot budget`.
- Sessions: menu lists each session as agent · project ("Claude Code · Cards") and each device with its user; `list` adds a use column. Input to an unheld device makes it that session's until 30 min without input; `sim-pilot claim` keeps it for the whole task. Result ends with `Notice:` when another session holds the device you sent input to, or waits for one you hold: follow it (stop and ask, or `sim-pilot request`/`release`/`decline`). Records shared with `sim-pilot` (`~/Library/Application Support/sim-pilot`); `sim-pilot sessions` lists all.
