# Capability ledger

Index of measured capability by OS / Xcode / runtime. Every row cites a source document in this repository; combinations that no document measured are `not measured`. This ledger adds no new measurements. Update it when a validation report changes.

Status: `Delivered` = a report records it working; `Refused` = the product deliberately declines it; `Gap` = a report records it unproven, unverified or unavailable; `not measured` = no report covers it.
Evidence: `device run` = real device; `simulator run` = real Simulator; `ABI metadata` = installed-binary inspection only; `research` = static/documentation only; `headless` = typecheck/synthetic checks.

| Surface / Capability | macOS / Xcode / Runtime | Status | Evidence | Source |
| --- | --- | --- | --- | --- |
| iPhone USB: list, allow, release, screenshot, tap, swipe, Home/volume buttons, digit `type`, `key` delete | macOS 27.2 / Xcode 27.2 / iOS 27.2 (iPhone 14 Pro) | Delivered | device run | [physical-device-validation](physical-device-validation.md) |
| iPhone network (`localNetwork`): same input set | same | Delivered | device run | [physical-device-validation](physical-device-validation.md) |
| iPhone network: Wi-Fi drop and recovery, raising a down tunnel, locked phone, landscape, folder first tap | same | not measured | none | [physical-device-validation](physical-device-validation.md) |
| iPhone `type` letters | same | Gap (only with a Korean hardware keyboard layout, where US key codes give other characters; US layout not verified) | device run | [physical-device-validation](physical-device-validation.md) |
| iPhone lock/side button, landscape refusal, input refusal on a locked device, cancellation | same | not measured | none | [physical-device-validation](physical-device-validation.md) |
| Device Hub `view` | removed in mac-computer-use 1.38.0 | Refused (removed in favor of XCTest UI automation) | device run (earlier rounds) | [physical-device-validation](physical-device-validation.md) |
| Apple Watch: list/allow/screenshot, tap, swipe over CoreDevice | macOS 27.2 / Xcode 27.2 / watchOS 27.2 (Series 11) | Delivered | device run | [physical-device-validation](physical-device-validation.md) |
| Apple Watch: keyboard and USB XCTest commands | same | Refused | device run | [physical-device-validation](physical-device-validation.md) |
| Apple Watch: signed watchOS XCTest runner (Calculator activate, snapshot, find by label) | same; also watchOS 27.2 simulator | Delivered | device run + simulator run | [physical-device-validation](physical-device-validation.md) |
| Apple Watch: visible tap/swipe effect while the backlight was off | same | Gap (first run did not establish an effect; later run after wake delivered) | device run | [physical-device-validation](physical-device-validation.md) |
| Simulator LCD inspector: AX element read, selection, actions, string edit with restore | Xcode 27.2 (27B48) / iOS Simulator 27.2 (24B114), arm64 | Delivered | simulator run | [simulator-inspector](simulator-inspector.md) |
| Simulator 3D view inspection: UIKit hierarchy capture, typed `hidden`/`alpha` edit and restore (also UIKit views inside SwiftUI apps) | same | Delivered | simulator run | [simulator-inspector](simulator-inspector.md) |
| 3D view inspection: system apps, apps with another debugger attached, unsupported entry paths | same | Refused | simulator run | [simulator-inspector](simulator-inspector.md) |
| 3D view inspection: SwiftUI value-type views, SwiftUI text/shape textures, UIKit LCD highlight | same | Gap | simulator run | [simulator-inspector](simulator-inspector.md) |
| SwiftUI recording re-launch button: real product button, terminate/relaunch, new graph | same | Gap (evidence is headless typecheck and synthetic checks; runtime owner follow-up) | headless | [simulator-inspector](simulator-inspector.md) |
| Other Xcode / runtime / architecture combinations for the inspector | other than above | not measured | none | [simulator-inspector](simulator-inspector.md) |
| Simulator AX ABI: typed boundary for reads, press, adjust, setters, point queries | macOS 27.2 (26B123) / Xcode 27.2 (27B48) / AccessibilityPlatformTranslation 591.4.5 | Delivered (metadata only) | ABI metadata | [simulator-ax-abi-probe](design/simulator-ax-abi-probe.md) |
| Simulator AX ABI: guest dispatch and safe value editing | same | Gap (not established by metadata; mutations stay disabled until fixture tests) | ABI metadata | [simulator-ax-abi-probe](design/simulator-ax-abi-probe.md) |
| Simulator AX ABI: other OS/build/architecture | other than above | not measured | none | [simulator-ax-abi-probe](design/simulator-ax-abi-probe.md) |
| Xcode view debugger parity: per-view textures, SwiftUI graph, constraint graph in a general app (at research time) | macOS 27.2 (26B123) / Xcode 27.2 (27B48) | Gap | research | [xcode-view-debugger-research](design/xcode-view-debugger-research.md) |
| Xcode view debugger: external runtime view-property edit API | same | Gap (no documented API or confirmed Xcode setter) | research | [xcode-view-debugger-research](design/xcode-view-debugger-research.md) |
