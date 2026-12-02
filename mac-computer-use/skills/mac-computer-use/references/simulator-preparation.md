# Prepare simulators from mac-cu

Menu bar or app menu **시뮬레이터 관리…** (native). Builds, test-app install, launch, logs: Simulator Pilot and project instructions. Tabs **기기**, **새 기기**, **런타임**; result, cancel, readback recovery and **상세 로그** stay outside tabs.

- **기기:** names, OS, real state, live Simulator Pilot usage. Search (name/UDID/OS/state), filter all/available/booted. A filter that hides the selection clears it. Empty: **새 기기 만들기**; no match: **검색 조건 초기화**. **새로고침** re-reads Xcode.
- **Start/LCD:** **실행 및 LCD 열기** boots only a shut-down available device, verifies the same UDID, opens the LCD. Booting: **부팅 대기 및 LCD 열기** (no second boot). **LCD 열기** on a booted device does not reboot. A live claim blocks these and names its usage record: coordinate with the owner; the UI never forces a claim or shuts down another device.
- **새 기기:** name, OS runtime, compatible model. Invalid name disables **기기 생성**; no runtime shows **런타임 관리**. Runtime IDs distinguish specialized images (Duo) from same-named iOS. Success selects the new UUID in **기기** without booting. Failure keeps the draft; **목록 다시 읽기** does not repeat the create.
- **Download:** pick iOS/watchOS/tvOS/visionOS, **런타임 다운로드…**, confirm the (possibly multi-GB) download. Result confirms an available runtime, not necessarily a new version.
- **Import:** **DMG 가져오기…**. Success needs a new runtime or changed build; else the UI says it may already be installed.

Install uses `xcodebuild -downloadPlatform` / `-importPlatform` ([Apple guide](https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components)); full Xcode required; failures show an official Xcode link; developer directory, licensing, login and admin requirements are never bypassed.

Long operations show spinner, bounded output, cancel. Closing the manager cancels; reopening waits for it to stop. Cancel/timeout kills only that operation's process group; installed runtimes, created and booted devices remain: refresh after cancel/failure. Closing an LCD does not shut down its simulator. The manager shows usage records but claims nothing: agents keep the UDID and follow Simulator Pilot claim/release.

Keyboard: Tab name → runtime → model (Shift-Tab back); Return in a valid name creates; download confirmation defaults to cancel. Checked programmatically: Tab routes, Control-Tab wrapping, confirmation Return. Not checked: physical popups, Escape/file picking, VoiceOver, touch.
