# Web pages: browser

`browser {"action":…,"engine":…}`. Approval first: [setup.md](setup.md#approval).

If a page asks for authentication, follow the [user handoff](recovery.md#hand-the-step-to-the-user) even if the read succeeded. Use existing signed-in sessions only within the requested scope. Never automate credentials.

| Engine | Browser | Gives |
| --- | --- | --- |
| `apple_events` (default) | User's own browser and logins: `"browser":"Google Chrome"` (default), other Chromium, or `"Safari"` | Tabs, page, click, fill, JS (no `await`), console and requests since mac-cu first ran in the page, readable cookies, window screenshot |
| `extension` | User's own Chrome and logins via the mac-cu Chrome extension (installed once) | All of `devtools` except `quit`. Chrome shows a debugging bar on the tab while working; removed 5 min after last command |
| `devtools` | Separate Chrome with own profile (`browser-profile` in skill folder), started in background | All of `apple_events`, plus `await` JS, every request with status, response bodies, all cookies (HttpOnly too), page screenshots, `key`, `quit` |

Actions: `tabs`, `open` (`url`, new tab), `navigate` (`url`), `select_tab`/`close_tab` (`tab` from `tabs`), `back`, `forward`, `reload`, `page` (numbered elements + page text; `text_limit`), `click`/`fill` (`element` from `page`, `text`), `key` (`Enter`, `Tab`, `ArrowDown`, `shift+Tab`, `cmd+a`; extension, devtools), `wait` (`selector`?, `seconds`?), `js` (`code` expression; value returns as JSON), `screenshot`, `network` (`filter`?, `limit`?), `response_body` (`request_id`; extension, devtools), `console`, `cookies`, `quit` (devtools).

## Token saving
- `page` returns a delta after the first call on the same document (`"tree":"full"` forces the whole page). Pass `"read":true` on `click`/`fill`/`key`/`navigate`/`select_tab` to fold the post-action page delta into the action result. Prefer `page` and `js` over `screenshot`.
- `screenshot` is 1x CSS px on `extension`/`devtools` (`apple_events` captures the browser window).
- `page` elements: only visible interactive ones of the main page, not frames. For others use `js`, or `get_app_state`/`act` on the browser window.

## Input
- `extension`/`devtools`: `click` sends real mouse events to the element center; `fill` selects the field text and types as real input (React etc. see it). A covering element is named in the `click` result, and `click` refuses covered elements before dispatch. `page` lists in-viewport elements first (up to 500); `devtools` uses an isolated, owned loopback port.
- `apple_events`: both run as page script. A tab not shown takes no mouse events: `click` runs as script and says so. For keys, use `act` on the browser window.

## Engine choice and auth
- User logins needed → `apple_events` or `extension`. For the user's Chrome prefer `extension` (no browser setting; `await`, network, bodies, real input).
- Result says the extension does not answer → not installed: user installs once (chrome://extensions > Developer mode > Load unpacked > `~/Library/Application Support/mac-cu/chrome-extension`, written by `setup.py`). That is a browser setting: ask first. Meanwhile use `apple_events`.
- User chose Cancel on Chrome's debugging bar → mac-cu stops in that tab. Do not retry there; tell the user.
- `apple_events` needs "Allow JavaScript from Apple Events" (Chrome: View > Developer; Safari: Develop menu). Browser setting: when the result says it is off, ask before turning it on (via `act`+`menu`) or let the user do it. `tabs`, `open`, `navigate`, `select_tab`, `close_tab`, `back`, `forward`, `reload` work without it.
- `devtools` = debugging (network, bodies, console, cookies). No logins.
- Do not show or quote cookie values or tokens beyond what the task needs. Ask before submitting, paying, sending or deleting.
- Errors: [setup.md](setup.md#troubleshooting).
