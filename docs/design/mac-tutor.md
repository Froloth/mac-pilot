# mac-tutor Product and Technical Specification

> The key words MUST, MUST NOT, SHOULD, SHOULD NOT, and MAY in this document are to be interpreted as described in BCP 14 (RFC 2119 and RFC 8174).

> This specification records the 2.1.0 design. Version 3.0.0 removed the `decide` tool and the `verify` argument, so `mac-cu` now has four tools (`get_app_state`, `act`, `browser`, `tutor`) and sends no window content to OpenAI. References to `decide` below describe 2.x.

## 1. Goal and Problem Statement

When a user asks an agent to perform a macOS workflow, silent end-to-end automation is not always desirable or allowed. Users often want to stay in control, learn where a setting or feature lives, or complete sensitive steps (such as macOS System Settings toggles, privacy approvals, account prompts, or destructive confirmations) themselves.

`mac-tutor` adds a guided, human-in-the-loop coaching mode to `mac-computer-use` (`mac-cu.app`). Instead of acting on the user's behalf, `mac-tutor`:

1. Brings the required target app and window to the front.
2. Opens a compact, floating, non-activating **Tutor Pane** positioned beside the target window without covering the target control.
3. Highlights the exact UI element to interact with through a click-through **UI Focusing Spotlight** (dimmed window cutout + double-stroke high-contrast focus ring + directional callout badge).
4. Guides the user step-by-step with **hybrid progression**: automatic AX state verification detects when a step is completed, while explicit Tutor Pane controls (`이전`, `다시 확인`, `건너뛰기`, `다음`/`완료`, `✕`) keep the user in full control.

## 2. Scope, Packaging, and Non-Goals

- **Package location**: `mac-computer-use` (`2.1.0`) in `Froloth/mac-pilot`.
- **MCP surface**: Adds the 5th MCP tool `tutor` alongside `get_app_state`, `act`, `browser`, and `decide`, plus `mac-computer-use/skills/mac-computer-use/references/tutor.md`.
- **Runtime**: Runs inside the existing `mac-cu.app` AppKit daemon (`mac-cu-src/`), reusing macOS Accessibility (`AXUIElement`), `AppMatching`, `Guides`, and `NSWorkspace` with **zero third-party libraries**.
- **Non-goals**:
  - `mac-tutor` MUST NOT synthesize mouse clicks, keystrokes, `AXPress`, `AXSetValue`, or any mutating action on target apps.
  - `mac-tutor` MUST NOT read or transmit `kAXValueAttribute` from secure text fields (`AXSecureTextField` or `Secure` subroles) or credential sheets.
  - `mac-tutor` MUST NOT send protected-app screenshots or text to OpenAI (`decide`/`verify`).
  - Xcode Simulator and physical Apple devices remain out of scope (`Froloth/GestureHub`).

## 3. Security and Privacy Invariants

1. **Protected surfaces allowed read-only & highlight-only**: Unlike `act` and `get_app_state` (which keep `checkProtectedTarget` hard-blocking System Settings, Keychain, Passwords, and OS approval prompts), `tutor` MAY inspect window/control bounds and foreground protected apps such as System Settings (`com.apple.systempreferences`) purely to position the spotlight and guide the human.
2. **Zero mutation guarantee**: The `tutor` execution path MUST NOT call `CGEvent.post`, `AXUIElementPerformAction` (except `kAXRaiseAction` to raise an existing window to the front), or `AXUIElementSetAttributeValue` on any control value.
3. **Secure-field redaction**: When resolving targets or checking AX expectations on any node where `isSecureTextRole(role:subrole:)` is true or `credentialSheet(containing:)` is non-nil, `tutor` MUST NOT read `kAXValueAttribute`. It MAY read only role, subrole, title/label, identifier, and bounding frame so the spotlight can point to the field with a `"직접 입력"` badge and `protectedSurface = true`.
4. **No remote exfiltration**: `tutor` responses return structured status metadata (step state, resolution status, target frame, protected flag) and never emit raw secure field values or protected-app screenshots.

## 4. Domain Model and State Machine (`TutorModel.swift`)

All core state transitions, docking geometry, target matching, and AX expectation evaluation live in pure Swift types (`TutorModel.swift`, `TutorLayout.swift`) with zero AppKit/AX runtime dependencies so they are 100% unit-testable headlessly.

### 4.1 Core Types

- `TutorSessionStatus`: `.active`, `.completed`, `.cancelled`
- `TutorStepStatus`: `.pending`, `.active`, `.verified`, `.completed`, `.skipped`
- `TutorActionHint`: `.click`, `.toggle`, `.type`, `.select`, `.menu`, `.review`
- `TutorTargetSpec`:
  - `element: Int?` (element ID from a prior `get_app_state` snapshot on non-protected apps)
  - `identifier: String?` (exact `AXIdentifier`, case-insensitive fallback)
  - `title: String?` (exact then substring match against `AXTitle` / `AXDescription` / `AXHelp`)
  - `role: String?` (optional AX role filter, e.g., `AXButton`, `AXCheckBox`, `AXSwitch`, `AXTextField`)
  - `rect: TutorRelativeRect?` (optional window-relative fallback `{x, y, width, height}` in points)
  - `windowOnly: Bool` (highlight the whole window when no single control applies)
- `TutorExpectation`:
  - `kind`: `.checked(Bool)`, `.valueEquals(String)`, `.elementAppears`, `.elementDisappears`, `.windowTitleContains(String)`, `.anyChange`
  - `target: TutorTargetSpec?` (defaults to the step's own target)
  - Note: `.valueEquals` MUST be refused/ignored on secure text roles (`isSecureTextRole == true`).
- `TutorResolutionState`:
  - `.focused(frame: CGRect, clipped: Bool)`
  - `.windowOnly(frame: CGRect)`
  - `.offscreen(edge: TutorEdge, windowFrame: CGRect)`
  - `.windowHidden`
  - `.targetNotFound(windowFrame: CGRect)`
- `TutorStep`:
  - `id: String` (default `"step-1"`, `"step-2"`, ...)
  - `title: String` (concise imperative instruction, 1 line)
  - `detail: String?` (optional supporting explanation, max 2 lines)
  - `targetLabel: String?` (human-readable control name shown in the target chip)
  - `target: TutorTargetSpec`
  - `actionHint: TutorActionHint`
  - `expect: TutorExpectation?`
  - `autoAdvance: Bool` (default `false`; when `true`, advances automatically after a 900 ms confirmation beat once `.verified` is reached)
  - `status: TutorStepStatus`

### 4.2 State Transitions

```text
[idle] --(start)--> [active, step 0 active]
  |--(AX expect satisfied)--> current step -> .verified
  |     |--(autoAdvance == true, 900ms)--> .completed, next step active (or session .completed)
  |     |--(user clicks 다음/완료 or ⌘→)--> .completed, next step active (or session .completed)
  |--(user clicks 다음/완료 or ⌘→)--> current step -> .completed, next step active (or session .completed)
  |--(user clicks 건너뛰기)--> current step -> .skipped, next step active (or session .completed)
  |--(user clicks 이전 or ⌘←, idx > 0)--> current step -> .pending, prev step -> .active
  |--(user clicks 다시 확인 or ⌘R)--> immediate AX re-probe + spotlight re-pulse
  |--(user clicks ✕ or Esc, or stop)--> session -> .cancelled (panels closed)
```

Every transition increments a monotonically increasing `revision: Int` and records `lastEvent` (`"started"`, `"verified"`, `"user_next"`, `"user_prev"`, `"user_skip"`, `"user_close"`, `"agent_update"`, `"agent_stop"`, `"target_lost"`, `"target_restored"`). `tutor wait` blocks until `revision` advances or `timeout` expires.

## 5. UI Design System and Native macOS HIG Contract

> **Figma Design File**: [mac-tutor Figma Design](https://www.figma.com/design/ldpJEydQ0KUFdS9Xl0cyuo) (`file_key: ldpJEydQ0KUFdS9Xl0cyuo`, detailed frame map in Section 10).

### 5.1 Design Tokens (macOS 26/27 Liquid Glass + AppKit Semantic Alignment)

Figma visual contrast verification found that `#007AFF` (`4.0:1`) and `#248A3D` (`4.40:1`) fall below WCAG AA (`4.5:1`) when used as text on light surfaces. Tokens therefore split non-text rings (`accent.*`, >= `3:1`) from text ink (`ink.*`, >= `4.5:1` on tinted and opaque chips) and filled CTA buttons (`fill.*`, >= `4.5:1` with white text):

| Token | Light Mode | Dark Mode | Usage |
| --- | --- | --- | --- |
| `surface.pane` | `NSVisualEffectView(.hudWindow)` + hairline `rgba(0,0,0,0.10)` | `NSVisualEffectView(.hudWindow)` + hairline `rgba(255,255,255,0.16)` | Floating Tutor Pane shell (`cornerRadius: 16pt`, width `340pt`) |
| `surface.chip` | `rgba(0,0,0,0.055)` | `rgba(255,255,255,0.09)` | Target Control Chip & step pill (`cornerRadius: 8pt`) |
| `scrim.spotlight` | `rgba(0,0,0,0.22)` | `rgba(0,0,0,0.34)` | Target-window backdrop outside spotlight cutout (`evenodd` path) |
| `accent.focus` | `#007AFF` (ring/glyph) | `#0A84FF` (ring/glyph) | Active spotlight ring (`2.5pt`), keyline inner white `1.5pt` |
| `accent.verified` | `#248A3D` (ring/glyph) | `#30D158` (ring/glyph) | Verified spotlight ring and non-text check mark |
| `accent.protected` | `#4B48C9` (ring/glyph) | `#7D7AFF` (ring/glyph) | Protected surface (`보호 화면 · 직접 조작`) shield border & spotlight |
| `accent.warning` | `#B25000` (ring/glyph) | `#FF9F0A` (ring/glyph) | Missing/occluded target recovery border & amber edge indicator |
| `ink.focus` | `#0058BC` (`5.35:1` tint / `6.72:1` white) | `#5AA9FF` (`4.69:1` tint / `6.79:1` `#1C1C1E`) | Active status & callout label text |
| `ink.verified` | `#1A6E2E` (`5.08:1` tint / `6.32:1` white) | `#4FE07A` (`5.65:1` tint / `9.65:1` `#1C1C1E`) | Verified status & callout label text |
| `ink.protected` | `#3F3CB8` (`6.37:1` tint / `7.82:1` white) | `#A09EFF` (`4.70:1` tint / `7.16:1` `#1C1C1E`) | Protected status & callout label text |
| `ink.warning` | `#8F4000` (`5.70:1` tint / `7.04:1` white) | `#FFB340` (`5.42:1` tint / `9.76:1` `#1C1C1E`) | Warning status & edge indicator text |
| `fill.verified` | `#1E7B34` (`5.33:1` with `#FFFFFF`) | `#1E7B34` (`5.33:1` with `#FFFFFF`) | Filled primary `다음`/`완료` CTA button once step is verified |
| `type.title` | `15pt Semibold` (`labelColor`) | `15pt Semibold` (`labelColor`) | Current step imperative instruction |
| `type.body` | `12.5pt Regular` (`secondaryLabelColor`) | `12.5pt Regular` (`secondaryLabelColor`) | Supporting 1–2 line detail |
| `type.badge` | `11pt Semibold` (monospaced digits) | `11pt Semibold` (monospaced digits) | Step counter (`2 / 4`), callout pill, shortcut hint |

### 5.2 UI Focusing Spotlight (`TutorSpotlightWindow`)

- Borderless, non-activating `NSPanel` (`ignoresMouseEvents = true`, `level = .floating`, `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]`).
- Positioned strictly over the target window's bounds (expanded by `16pt` margin for outer glow and callout badge) so unrelated monitors/apps are never dimmed.
- **Cutout**: `CAShapeLayer` with `fillRule = .evenOdd` (outer rounded rect matching the target window minus an inner rounded rect inset by `-5pt` around the target element's AX frame, `cornerRadius: 10pt`).
- **Focus Ring**: Double-stroke construction with an inner high-contrast keyline (`1.5pt` white), an outer `2.5pt` semantic ring, and a soft shadow glow (`radius: 10pt`).
- **Non-Color & Reduced Motion Accessibility**:
  - When `NSWorkspace.shared.accessibilityDisplayShouldReduceMotion` is `false`, the outer ring gently breathes (`opacity 0.65 -> 1.0`, `1.4s`) and runs a single `260ms` ease-out scale settle on step changes.
  - When Reduce Motion is `true`, pulsing is disabled and crisp L-shaped corner brackets (`8pt`) remain static around the cutout so focus stays unmistakable without animation.
  - Status differences always pair color with an icon and text label (`● 진행 중`, `✓ 완료 감지됨`, `🛡 보호 화면 · 직접 조작`, `⚠ 창/요소 확인 필요`).
- **Callout Badge**: Compact pill (`[1] 클릭 · 손쉬운 사용`) placed above the cutout (flips below, right, or left automatically to stay inside the target window and never overlap the target rect).

### 5.3 Floating Tutor Pane (`TutorPaneWindow`)

- Borderless, non-activating `NSPanel` (`isMovableByWindowBackground = true`, `level = .floating + 1`, `hidesOnDeactivate = false`, `becomesKeyOnlyIfNeeded = true`).
- **Compact size**: `340pt` wide; default body spans `208pt` to `340pt` tall, expands up to `460pt` tall when the checklist accordion is open (with a scrollable `NSScrollView` capped at `136pt` for long 7–20 step checklists), and collapses to a `340 × 44pt` pill showing app icon, step `2 / 4`, truncated title, and expand chevron.
- **Smart Placement (`TutorLayout.placePane`)**:
  1. Prefer docking `12pt` to the **right** of the target window (top-aligned).
  2. Fall back to **left** (`12pt`), then **bottom-right** (`12pt` below), then **top-right** corner of `screen.visibleFrame`.
  3. Never overlap the highlighted target element's frame when an unobstructed candidate exists.
  4. Once the user drags the pane manually, preserve their chosen origin (clamped to `screen.visibleFrame`) until session end.
- **Keyboard & Interaction Routes**:
  - Clicking **Target Control Chip** raises the target window to front and re-pulses the spotlight.
  - Inside the **Status Strip**, `다시 확인` (`⌘R`) appears on active, verified, and protected states to trigger an immediate AX re-probe, while `창 앞으로` replaces it in warning states to raise the target window and re-probe.
  - The **Footer** keeps only step navigation (`이전` `⌘←`, `건너뛰기`, and right-aligned primary `다음`/`완료` `⌘→`) so controls fit inside `312pt` without horizontal crowding; when the walkthrough finishes, inactive navigation buttons hide and only `닫기` remains.
  - Explicit buttons (`FirstMouseButton` so one click works even when the Tutor Pane is non-key) and SF Symbol vector header controls (`chevron.down`/`chevron.right`, `xmark` / `Esc`) each carry explicit Korean `accessibilityLabel` and `toolTip` metadata.

## 6. MCP Tool Contract (`tutor`)

Tool name: `tutor` (5th tool in `mac-cu`: `get_app_state`, `act`, `browser`, `decide`, `tutor`).

| Parameter | Type | Purpose |
| --- | --- | --- |
| `action` (required) | `enum` | `start`, `update`, `status`, `wait`, `next`, `prev`, `goto`, `focus`, `stop` |
| `app` | `string` | Target app name or bundle ID (required for `start`; protected apps allowed read-only/highlight-only) |
| `window` | `string` | Optional window title substring to foreground |
| `title` | `string` | Walkthrough title shown in header/menu bar |
| `steps` | `array` | Ordered step objects `{id?, title, detail?, target_label?, target?, action_hint?, expect?, auto_advance?}` (1..20 steps for `start`) |
| `step` | `integer` | 1-based step index for `goto` or `update` (defaults to current step for `update`) |
| `step_patch` | `object` | Partial update `{title?, detail?, target_label?, target?, action_hint?, expect?, auto_advance?}` for `update` |
| `timeout` | `number` | Wait timeout in seconds for `wait` (`1...120`, default `30`) |
| `since_revision` | `integer` | Optional revision cursor for `wait` so events that occurred between calls are never missed |
| `persist` | `boolean` | Keep Tutor Pane open if MCP client disconnects (default `false`; daemon quit always closes it) |

### Response Shape

Returns concise human-readable text summary in `content[0].text` plus `structuredContent`:

```json
{
  "sessionId": "uuid",
  "status": "active",
  "revision": 3,
  "lastEvent": "verified",
  "app": "System Settings",
  "bundleId": "com.apple.systempreferences",
  "protectedSurface": true,
  "currentStep": 2,
  "totalSteps": 4,
  "resolution": "focused",
  "steps": [
    {"index": 1, "id": "step-1", "title": "...", "status": "completed"},
    {"index": 2, "id": "step-2", "title": "...", "status": "verified"}
  ]
}
```

## 7. Implementation Layout (`mac-cu-src/`)

1. `TutorModel.swift`: Pure Swift domain model, state machine, target-spec parser, AX expectation evaluator, secure-role redaction rules, and JSON serializer (zero AppKit imports).
2. `TutorLayout.swift`: Pure Swift geometry engine (`placePane`, `placeCallout`, `spotlightCutout`, off-screen edge calculation, collision avoidance, screen clamping) and WCAG AA semantic color tokens (`TutorPalette`).
3. `TutorOverlay.swift`: AppKit `TutorSpotlightWindow` (click-through cutout scrim, double-stroke focus ring, reduced-motion brackets, callout badge) and `TutorPaneWindow` (Liquid Glass HUD panel, collapsible pill, scrollable checklist accordion, live status strip with `다시 확인`/`창 앞으로`, explicit footer controls).
4. `TutorRuntime.swift`: Coordinator wiring `TutorModel`, read-only AX tracker (`0.35s` polling timer + `NSWorkspace` activation observer + `kAXRaiseAction` foregrounding), `wait` condition, and MCP `tutorTool(_:)` dispatch.
5. `main.swift` & `Daemon.swift`: Register 5th tool `tutor`, allow `tutor` read-only protected-app guidance without weakening `get_app_state`/`act`/`decide`, add menu bar status and quick `"튜터 창 앞으로"` / `"튜터 종료"` actions, and clean up on `quitDaemon()` and disconnect.
6. `mac-computer-use/hooks/register.tsx`, `references/tutor.md`, `SKILL.md`, manifests (`2.1.0`), `README.md`, `README.ko.md`, `docs/capability-ledger.md`, and `CHANGELOG.md`.

## 8. Verification Plan

1. **Pure unit self-check (`mac-computer-use/tests/tutor-model-selfcheck.swift`)**:
   - State transitions (`start`, `next`, `prev`, `skip`, `goto`, `update`, `cancel`, `complete`, `revision` monotonicity, `autoAdvance`).
   - Smart pane docking & callout collision avoidance (right/left/bottom/screen-edge clamping, never overlapping target control rect).
   - Security boundary: `AXSecureTextField` & `credentialSheet` value readback refused/redacted; protected app sets `protectedSurface = true` with zero input synthesis paths.
   - AX expectation matching (`checked`, `valueEquals`, `elementAppears`, `elementDisappears`, `windowTitleContains`, `anyChange`).
2. **Watchdog-guarded native UI self-check (`mac-computer-use/tests/tutor-ui-selfcheck.swift`)**:
   - Follows `docs/native-check-safety.md` (`native-selfcheck-entry.swift` + `native_check_support.py --selfcheck --timeout 30`).
   - Instantiates `TutorPaneWindow` and `TutorSpotlightWindow` off-screen/bounded, exercises all 5 states (active, verified, protected, warning/missing target, collapsed pill), verifies button labels/AX names, `ignoresMouseEvents == true` on spotlight, dark & light appearance rendering, contrast ratio >= 4.5:1 on semantic status text, and clean zero-leak teardown.
3. **MCP 5-tool verification (`check-mcp-tools.py`)**:
   - Asserts `tools/list` returns strictly `["get_app_state", "act", "browser", "decide", "tutor"]`.
4. **Full repository checks & standing local install**:
   - `python3 scripts/validate_distribution.py`
   - `TMPDIR=/Volumes/InternalFast/tmp bash scripts/check.sh`
   - Standing local `mac-cu.app` `2.1.0` backup, build, replace (`TeamIdentifier=HY47J4787Q`, `com.kakao.mac-cu`), restart, and live MCP `initialize` + `tools/list` verification.

## 9. Decisions and Rationale

- **5th dedicated MCP tool (`tutor`) instead of overloading `act`**: Keeps `act`'s strict safety contract (hard-blocking protected surfaces and owning foreground input chains) completely separate from `tutor`'s read-only, highlight-only coaching contract (`Boundary Discipline`, `Model the Domain`).
- **Separate `TutorModel.swift` / `TutorLayout.swift` from `TutorOverlay.swift`**: Keeps all state transitions, security redaction, and geometry pure and deterministically tested without touching live windows (`Foundational Thinking`, `Test Behavior, Not Implementation`).
- **Target-window-bounded scrim instead of full-screen blackout**: Dimming only the target window preserves multi-window visibility (such as keeping the user's chat/terminal readable alongside the guided window) while making the highlighted control immediately scannable (`Experience First`, `Interface First Design`).

## 10. Figma Design Reference

- **File URL**: https://www.figma.com/design/ldpJEydQ0KUFdS9Xl0cyuo (`file_key: ldpJEydQ0KUFdS9Xl0cyuo`)
- **Variable Collection**: `mac-tutor / Semantic` (Light and Dark modes, 33 semantic color variables covering surfaces, scrims, `accent.*`, `ink.*`, and `fill.*`)
- **Pages & Top-Level Frames**:
  - `01 Tokens & Components` (`0:1`): Cover (`4:2`), Color Tokens (`4:6`), Typography & Geometry (`4:166`), Spotlight Anatomy (`6:2`), Reusable Components (`7:2` with component sets Status Pill `7:28`, Target Control Chip `7:67`, Step Row `7:115`, Action Button `7:171`, Icon Button `7:210`, Callout Badge `7:239`)
  - `02 Tutor Pane States` (`2:2`): 6 states across Light and Dark modes (`9:71`, rows `9:78`, `9:166`, `9:254`, `9:349`, `9:448`, `9:569`)
  - `03 Desktop Context & UI Focusing` (`2:3`): Scenario A Light System Settings privacy walkthrough (`10:72`), Scenario B Dark desktop app verified step (`11:95`), Spec Notes (`12:116`, `12:122`)
