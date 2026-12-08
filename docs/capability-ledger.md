# Capability ledger

Index of the desktop capability that `mac-computer-use` 2.0.0 delivers and how this repository checks it. Every row cites a check, contract or reference in this repository. `scripts/check.sh` runs every headless/unit check below (and `decision-settings-selfcheck`); `scripts/check.sh --live` adds the live foreground `status-item-popover` check. Update this ledger when a check or contract changes.

Status: `Delivered` = a repository check or release contract covers it; `Refused` = the product deliberately declines it; `Moved` = no longer in this repository; `not measured` = no check covers it.
Evidence: `desktop run` = bounded check against a real AppKit fixture on the user's desktop; `headless` = compiled self-check with fakes or mocks, no GUI and no daemon socket; `unit` = Python unit test; `contract` = design or reference document only.

| Surface / Capability | macOS / Xcode | Status | Evidence | Source |
| --- | --- | --- | --- | --- |
| MCP server surface: `initialize` and `tools/list` expose exactly `get_app_state`, `act`, `browser`, `decide` | macOS 27.2 / Xcode 27.2 | Delivered | headless | [check-mcp-tools.py](../mac-computer-use/tests/check-mcp-tools.py) |
| Desktop AX: windowless status item, popover tree, screenshot, button action and dismissal through `get_app_state` and `act` | same | Delivered | desktop run | [status-item-popover](../mac-computer-use/tests/status-item-popover/check.swift) |
| Desktop AX: tree format, delta output, actions, coordinates and `capture_id` | same | Delivered | contract | [apps reference](../mac-computer-use/skills/mac-computer-use/references/apps.md) |
| Desktop focus: background-first admission, receipt-gated foreground retry, chains with 30 s idle expiry | same | Delivered | contract + desktop run | [desktop act chain](design/desktop-act-chain.md), [status-item-popover](../mac-computer-use/tests/status-item-popover/chain.swift) |
| Security broker: OS security, System Settings, password and approval surfaces refused before any read or input | same | Refused | headless | [security-broker-selfcheck](../mac-computer-use/tests/security-broker-selfcheck.swift) |
| Security broker: focused `AXSecureTextField`/secure subroles and embedded credential sheets refuse input before dispatch | same | Refused | headless | [security-broker-selfcheck](../mac-computer-use/tests/security-broker-selfcheck.swift) |
| Security broker: kc-secret remote approval wire format, lease consumption, revocation, local/remote race, socket path pinning | same | Delivered | headless | [security-broker-selfcheck](../mac-computer-use/tests/security-broker-selfcheck.swift) |
| Security broker: remote approval against a live, Apple-signed kc-secret broker | same | not measured | none | [security-broker-selfcheck](../mac-computer-use/tests/security-broker-selfcheck.swift) |
| Browser `apple_events`: tabs, page, click/fill as page script, JS without `await` | same | Delivered | contract | [browser reference](../mac-computer-use/skills/mac-computer-use/references/browser.md) |
| Browser `extension`/`devtools`: page ranking and cut notice, real click dispatch, covered-element refusal, owned URLs, target selection, native host byte limit | same | Delivered | headless | [browser-safety-selfcheck](../mac-computer-use/tests/browser-safety-selfcheck.swift) |
| Browser `extension` against the user's live Chrome profile; `devtools` against a launched Chrome | same | not measured | none | [browser reference](../mac-computer-use/skills/mac-computer-use/references/browser.md) |
| `decide`/`verify`: request body, settings precedence (Keychain, MCP session, daemon environment), transport errors and cancellation | same | Delivered | headless | [decision-service-selfcheck](../mac-computer-use/tests/decision-service-selfcheck.swift) |
| `decide` Settings window: synthetic connection check showing request, decoded response, elapsed time and failures without credentials | same | Delivered | desktop run | [decision-settings-selfcheck](../mac-computer-use/tests/decision-settings-selfcheck.swift) |
| `decide` answer formatting rejects malformed predicate/choice/score values | same | Delivered | headless | [check-decision-answer.py](../mac-computer-use/tests/check-decision-answer.py) |
| `decide` against the live OpenAI Decisions API | same | not measured | none | [verify-decide reference](../mac-computer-use/skills/mac-computer-use/references/verify-decide.md) |
| Setup: signing identity choice, ad-hoc fallback, build failure reporting, app icon | same | Delivered | unit | [setup-signing-selfcheck](../mac-computer-use/tests/setup-signing-selfcheck.py), [setup-icon-selfcheck](../mac-computer-use/tests/setup-icon-selfcheck.py) |
| Native check launcher guards: helper/unknown/inherited entry, instance budget, deadline, interruption, orphan cleanup | same | Delivered | unit | [test_native_check_safety](../scripts/tests/test_native_check_safety.py) |
| Xcode Simulator, physical iPhone/iPad/Apple Watch/Apple TV/Vision Pro, iOS Web Inspector, sensor replay, 3D view inspection | removed in 2.0.0 | Moved (`Froloth/GestureHub`) | none | [installation and migration](installation.md#migrating-from-1x-to-200) |
| Other macOS or Xcode versions | other than above | not measured | none | none |
