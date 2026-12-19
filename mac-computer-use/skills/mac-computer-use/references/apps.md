# Desktop apps: get_app_state and act

Approval first: [setup.md](setup.md#approval).

1. **Look first.** `get_app_state {"app":"Calculator"}` returns the app's front window as a numbered tree (not running: opens in background). Line = number, role, "title", `desc=`, `value=`, `placeholder=`, actions `[...]`, flags (`focused`, `selected`, `disabled`, `editable`), `id="…"` when exposed.
   - `"screenshot":true` adds a picture. Costs tokens; use only for content the tree omits.
   - `"guides":true` measures: each line ends `@x,y w×h` (with `screenshot`: picture pixels from top left, same as `click_at`; without: window points). Picture gets rulers, 100 px grid, numbered boxes. Compute distances from `@` numbers; the picture only checks. Off otherwise.
   - Delta output: `get_app_state` returns the full tree (stable numbers while the same window stays in front; Button/MenuItem/CheckBox/RadioButton/PopUpButton omit `[Press]` when Press is the only action, and show `[]` when they have no actions). `act` returns only changed lines by default; pass `"tree":"full"` for the whole tree.
   - Menu-bar app: use bundle ID or executable name. Status items are numbered `MenuBarItem` elements even with no window; click by number. If the popover closes when focus returns, retry that item with foreground (step 5). MacPilot keeps the popover in front until `act` dismisses it or the MCP client disconnects; the next state shows `Popover` and its controls (new numbers).
2. **Act by number, in one batch.** `act {"app":"Calculator","actions":[{"type":"click","element":6},{"type":"press_key","key":"Return"}]}` runs in order and returns the new tree.

| Action | Fields | Effect |
| --- | --- | --- |
| `click` | `element`, `count`?, `button`? | Accessibility press; focuses text fields first. No press action: selects list/table row, else mouse events. `"button":"right"` = context menu. |
| `set_value` | `element`, `text` | Replace whole field text. |
| `type_text` | `text` | Key events at focus. `\n` = Return. |
| `press_key` | `key` | `Return`, `Escape`, `Tab`, `cmd+a`, `shift+Tab`, `down`. |
| `select_text` | `element`, `text` | Select that text. |
| `scroll` | `element`, `direction`, `pages`? | Scroll element or its scroll area. |
| `menu` | `path` | Menu bar item, e.g. `["File","New"]` (titles as shown). |
| `perform` | `element`, `action` | Run an action from `[...]`, e.g. `Increment`. |
| `click_at` | `x`,`y`,`count`?,`button`? | Click a point of the latest screenshot (px from top left). For UI the tree omits. |
| `drag` | `x`,`y`,`to_x`,`to_y` | Drag between screenshot points. |
| `wait` | `seconds` | Up to 10. |

`get_app_state` accepts an optional `"query"` filter; filtered reads do not update delta/retry baselines. `click_at`/`drag` accept an optional `capture_id` (from `structuredContent.capture_id`).

3. **Use latest numbers.** Numbers stay stable while the same window stays in front, and reset when the front window changes. Always use numbers from the newest result for that app.
4. **Check** the result in the returned tree before answering.
5. **Foreground retry (auto mode).** Try one reversible action in background. If unclear, read the same window with `get_app_state` without `query`. A filtered result does not count. If the target still needs it, resend with current element number, the returned `receipt`, `foreground:true`, `expected` and `observed`. Receipt: valid once, 30 s, same connection and window. A different control or action needs a new attempt. Save/submit with uncertain outcome: reconcile saved state before acting again.
6. **Chain (keep a window in front across decisions).** Add `"chain":"begin"` to an admitted foreground action (in user foreground mode, start directly). Pass the returned ID to later `act`/`get_app_state` on that window, using current numbers. End: `{"app":"Calculator","chain":"<ID>","end":true}`. Hold expires after 30 s without input; reads do not renew it. If the user changes windows, stop and inspect. Background-only mode: use ordinary background calls.

Notes:
- For a refusal or partial result follow [recovery](recovery.md). Never automate authentication.
- No window → keys go nowhere; open one with `menu` (`["File","New"]`).
- If an app fronts itself (Chrome on new window), `act` restores the previous front app and says so.
- `act` refuses mac-cu's own windows.
- Modes (`input`, `show`): [setup.md](setup.md#modes). Several agents on one app replace each other's numbers: give each its own app or re-read ([setup.md](setup.md#several-agents)).
- A click does nothing: try `perform`, a parent element, `menu`, `click_at` from a screenshot, then step 5. Keys do nothing: `click` the field first, or open a window with `menu`; if a button has focus (`focused`), `click_at` an empty window area first, then step 5.

Rules: no AppleScript/`osascript`/System Events for UI. Prefer a command, API or file over UI. Ask right before deleting, sending messages/forms, payments, changing settings (browser too), uploading files, typing non-credential personal data. Use only the user's target; confirm results with a fresh tree.
