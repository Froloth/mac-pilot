# Guided coaching: tutor

Use `tutor` when the user does the steps themselves: they want to learn where something is, or the step is theirs to take (System Settings toggles, privacy approvals, passwords, destructive confirmations). `tutor` brings the app forward, opens a floating Tutor Pane next to the window and highlights the control with a click-through spotlight. It never clicks, types, presses, sets values or reads secure field values.

## Flow

1. **Find the controls.** For an ordinary app, read it first with `get_app_state` and note titles, `id=` identifiers and numbers. For protected apps (System Settings, Keychain Access, Passwords), `get_app_state` refuses; target by `title`/`identifier`/`role` from what the user sees, or use `rect`/`window_only`.
2. **Start.** `tutor {"action":"start","app":"System Settings","title":"mac-cu 손쉬운 사용 허용","steps":[...]}`. 1 to 20 steps.
3. **Wait for the user.** `tutor {"action":"wait","since_revision":<revision>,"timeout":60}` returns when the revision passes `since_revision` (the user pressed a button, an expectation was met, the target was lost) or on timeout (`structuredContent.timedOut`). Pass the last `revision` you saw so nothing is missed between calls.
4. **React.** Read `lastEvent`, `currentStep`, step `status` and `resolution`. Adjust with `update`, move with `next`/`prev`/`goto`, re-show with `focus`, end with `stop`. The session ends `completed` when the last step finishes, or `cancelled` on `✕`, `Esc`, the menu bar's 튜터 종료, `stop`, client disconnect (unless `persist:true`) or daemon quit.

## Steps

```json
{"id":"toggle","title":"mac-cu 스위치를 켭니다","detail":"목록 오른쪽 스위치입니다.","target_label":"mac-cu",
 "target":{"title":"mac-cu","role":"AXSwitch"},"action_hint":"toggle",
 "expect":{"kind":"checked","value":true},"auto_advance":true}
```

| Field | Meaning |
| --- | --- |
| `title` | One imperative line (required). `detail`: up to two short lines. |
| `target_label` | Control name shown in the chip and the callout `[N] <action> · <label>`. |
| `target` | `element` (number from a current `get_app_state` read; non-protected apps), `identifier` (exact `AXIdentifier`, then case-insensitive), `title` (title/description/help, exact then substring), `role` (filter, e.g. `AXButton`, `AXCheckBox`, `AXSwitch`), `rect` (window-relative `{x,y,width,height}` points, fallback), `window_only` (highlight the window). No field: the whole window. |
| `action_hint` | `click`, `toggle`, `type`, `select`, `menu`, `review`. `type` on a protected surface shows 직접 입력. |
| `expect` | Optional AX check (below). Defaults to the step's target; `expect.target` checks another element. |
| `auto_advance` | After the expectation is met, advance after a 0.9 s confirmation beat. Default `false`: the user presses 다음. |

| `expect.kind` | Met when |
| --- | --- |
| `checked` | The target's checked state equals `value` (default `true`). |
| `value_equals` | The target's value equals `value` (trimmed). Refused on secure text fields and credential sheets. |
| `element_appears` | The target exists. |
| `element_disappears` | The target existed when the step began and is now gone. |
| `window_title_contains` | The window title contains `value` (case-insensitive). |
| `any_change` | The target's title, value, flags, position or the window title changed since the step began. |

## Hybrid progression

The pane's controls stay with the user: `이전` (⌘←), `다시 확인` (⌘R), `건너뛰기`, `다음`/`완료` (⌘→, green when the expectation is met), the target chip (brings the window forward and re-pulses the spotlight), `창 앞으로` when the window or control is missing, `▾` collapse and `✕`/`Esc`. Agent moves record `agent_next`, `agent_prev`, `agent_goto`, `agent_update`, `agent_stop`; the user's record `user_next`, `user_prev`, `user_skip`, `user_close`; automatic events are `verified`, `auto_next`, `target_lost`, `target_restored`.

`resolution`: `focused` (spotlight on the control), `window_only`, `offscreen` (outside the window; an edge indicator points at it, `offscreenEdge`), `target_not_found`, `window_hidden`. On the last two, fix the target with `update` or ask the user; do not guess coordinates.

## Safety

- Read-only and highlight-only. `tutor` performs no input, no AX writes and no AX actions except raising the target window; activation uses `NSRunningApplication`.
- Protected surfaces are allowed for guidance only: `protectedSurface:true`, status `🛡 보호 화면 · 직접 조작`. They stay blocked for `get_app_state`, `act` and `decide`.
- Secure text fields and anything inside a credential sheet are never value-read: only role, subrole, labels, identifier and frame. `value_equals` there is refused; ask the user to confirm and use `next`.
- Responses carry step state, resolution, frames and the protected flag, never field values or screenshots. Do not send protected-app content to `decide`.
- One walkthrough at a time; another session's active walkthrough must be stopped first.
