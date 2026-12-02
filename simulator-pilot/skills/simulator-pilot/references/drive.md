# Drive the screen (mac-cu `simulator`)

Window may be closed. Coordinates = points = `screenshot` pixels. All actions, Duo, window, `views`: mac-computer-use `references/simulator.md`.

1. **Read:** `describe` (`query` optional; returns a delta after the first call, pass `"tree":"full"` for the whole tree; `"describe":true` on `tap`/`swipe`/`type`/`press`/`button`/`key` folds an AX delta ~250 ms after input). WKWebView content (Kakao Account signup/terms) is absent: use screenshot coordinates. Never tap `[partly off screen]`/`[off screen]` elements (stale).
2. **Tap:** `{"action":"tap","target":"com.apple.settings.general"}` (id beats label; waits `timeout`, default 5 s). Unnamed elements: `x`,`y`.
3. **Wait** after transitions: `{"action":"wait","target":"정보","timeout":10}`.
4. **Check:** `describe` (text) or `screenshot` (color/layout).

| Need | Call |
|---|---|
| Long press | `tap` + `seconds` |
| Scroll down | `swipe` large y → small y |
| Back | `swipe` left edge → right, or tap back |
| Text | `tap` field → `type` (Hangul if keyboard Korean) |
| Mixed text/emoji | `paste` → tap **Allow Paste** (붙여넣기 허용) |
| Key / home / lock | `key`; `button` `home`/`lock` |
| Covered element | `press` `target` |
| Watch Crown | `crown` `amount` |

## gesture (mac-cu 1.21.0)
UniversalHID touch reports; no external tool. Three-finger swipe:
```json
{"action":"gesture","device":"<UDID>","frames":[
 {"time":0,"touches":[{"id":1,"phase":"down","x":100,"y":400},{"id":2,"phase":"down","x":200,"y":400},{"id":3,"phase":"down","x":300,"y":400}]},
 {"time":0.5,"touches":[{"id":1,"phase":"move","x":100,"y":250},{"id":2,"phase":"move","x":200,"y":250},{"id":3,"phase":"move","x":300,"y":250}]},
 {"time":0.6,"touches":[{"id":1,"phase":"up","x":100,"y":250},{"id":2,"phase":"up","x":200,"y":250},{"id":3,"phase":"up","x":300,"y":250}]}]}
```
`time` increasing 0–10 s, ≤1,201 frames; IDs 1–3 `down`→`up`; omitted fingers stay held; `touches:[]` holds. Moves interpolate at 60 Hz; end with all fingers up. Keep orientation fixed. Delivery ≠ app recognition: check with `describe`/`screenshot`. `rotate` = device pose; finger rotation = `gesture`. `sim-pilot caps` checks only that the service exists.

## iPhone Duo
`tap`, `swipe`, `describe`, `wait` use the screen that is on (`LCD` closed, `LCD-1` open; landscape 951×669 pt = pixels of the `(on: …)` screenshot). Fold: `hinge` `state:"closed"|"open"` / `degrees` (cover 0°, inner 180°); rotate: `rotate`. Answer `did not come on` → press `lock` twice, resend. Check: `devicectl device info displays --device <UDID>`. mac-cu ≤1.15 lacks these: update plugin, rerun `setup.py`. Restore the original pose.

## Cautions
- `views` is legacy unavailable (starts no debugger); use the LCD window's **3D 뷰 검사** for hierarchy inspection.
- A few actions at a time; after transitions `wait`/`describe`.
- Irreversible buttons (pay, send, delete, account change) only on user request.
- Never pass passwords as arguments: the user types them, or the project's credential procedure.
- Not `act` on the LCD window (refused); use `simulator`.
