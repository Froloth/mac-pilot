# Changelog

## 3.3.0 — 2026-12-19

- MacPilot이 조작을 거부하거나 일부만 실행하면 `structuredContent.recovery`와 텍스트로 다음 행동을 안내한다. 전경 재시도 전에 같은 창을 다시 읽지 않은 경우와 기대한 결과·관찰한 결과가 불충분한 경우를 구분한다.
- 인증이 필요하면 사용자가 직접 완료할 방법과 Tutor 안내 또는 보류를 제안하도록 했다. 승인 거절·취소 시에는 재시도를 중단한다. 기존 인증 보호와 읽기 전용 `next_call` 범위는 유지한다.

## 3.2.0 — 2026-12-16

mac-computer-use 3.2.0.

- 데스크톱 컴패니언 앱용 단방향 상태 채널 Companion Protocol v1(`docs/design/companion-protocol-v1.md`)을 추가했다. 메뉴 막대 데몬만 `~/Library/Application Support/mac-cu/companion-v1.sock`(상위 폴더 `0700`, 소켓 `0600`)을 열고, 같은 사용자이면서 팀 `HY47J4787Q`·식별자 `com.froloth.pacepup`로 Apple 서명된(ad-hoc 제외) 구독자에게만 상태를 보낸다.
  - 보내는 정보는 활동 종류(`idle`·`queued`·`observing`·`operating`·`foreground`·`tutor`·`approval`·`protected`), 위험 표시, 대기 여부, 결과 펄스(`completed`·`failed`·`takeover`·`killswitch`), 튜터 단계 번호·상태, 피해야 할 화면 사각형뿐이다. 입력 문자열, 접근성 값·제목, 앱·창 이름, 번들 ID, PID, URL, 세션·에이전트 이름, 목표, 튜터 문구는 보내지 않는다.
  - 앱 승인 대기(`approval`)와 보호 대상·보안 필드·자격 증명 시트 거부, 보호 화면 위 튜터(`protected`)는 위치·단계 수 없이 보낸다.
  - 전용 직렬 큐와 비차단 소켓으로 동작하며, 위치만 바뀐 상태는 초당 최대 10회로 합치고, 느리거나 끊긴 구독자는 작업 큐를 막지 않고 끊는다. RemoteSudo 승인 경로와 포그라운드 검증 규칙은 바꾸지 않았다.
- `scripts/check.sh`에 `companion-selfcheck`(인코딩·엄격한 디코딩·4바이트 프레이밍·개인정보 투영·범위 토큰 우선순위·피어 정책·socketpair/리스너 배압 검사)를 추가했다.

## 3.1.0 — 2026-12-16

mac-computer-use 3.1.0.

- 포그라운드 체인 실행 중 사용자의 마우스·키보드 개입을 감지(`InputSafety.swift`, listen-only `CGEventTap` + `InputArbiter`, `Esc` 2회 긴급 중지, 보조 포인터 드리프트 허용치)해 체인을 즉시 중지하고, 눌린 마우스 버튼·키를 누른 경로(`.cghidEventTap`) 그대로 역순 해제한다. 데몬 `SIGINT`/`SIGTERM`/`SIGHUP` 종료 시에도 `DispatchSourceSignal`로 눌린 입력을 해제한다.
- Carbon `TIS`/`UCKeyTranslate` 기반 키보드 레이아웃 인식 단축키 매핑(`KeyboardLayout.swift`)을 추가해 비-US 키보드 배열(한글 세벌식·AZERTY 등)에서도 단축키 키코드를 현재 레이아웃에 맞춰 해석하며, 미매핑 문자의 모디파이어 단축키는 키코드 `0` 폴백 대신 오류로 거부한다.
- 실행 직전 요소 신선도 재검증(`ElementGuard.swift`: role·title·description·identifier·frame ±1pt·enabled→disabled 감시, `value` 변경 및 disabled→enabled 허용)을 추가해 목록 재정렬·라벨 변경 시 오래된 요소 번호 클릭을 `stale`로 거부한다.
- 백그라운드 `set_value`·`select_text`·`cmd+a` 전체 선택에 비보안 필드 전용 AX readback 검증을 추가했다(보안 필드·자격 증명 시트 차단은 유지).
- `act` 응답 `structuredContent`에 전송·삭제·결제·자격 증명 대상 및 단축키에 대한 비차단 참고 라벨(`advisoryRisk`)을 추가하고, 백그라운드 마우스 이벤트에 문서화된 `CGEventField` 91·92를 병행 설정했다.
- `scripts/check.sh`에 `input-safety-selfcheck`, `element-guard-selfcheck`, 그리고 감시기 기반 실앱 E2E 픽스처(`tests/desktop-e2e/`) 빌드 및 `--live` 실행을 추가했다.

## 3.0.0 — 2026-12-14

mac-computer-use 3.0.0. 호환성이 깨지는 변경이다.

- `tutor` 패널에서 제목(`title`)과 설명(`detail`)의 2줄 말줄임 제한을 제거하고 자동 줄바꿈과 스크롤 영역을 추가했다. 설명이 길어도 패널 최대 높이(`460pt`) 안에서 하단 버튼이 잘리지 않으며, `detail` 최대 길이를 2,000자(`title` 240자)로 넓혔다.
- 원격 승인 브로커를 kc-secret에서 RemoteSudo로 바꿨다. kc-secret은 더 이상 배포하지 않고 RemoteSudo가 그 역할을 맡는다.
  - mac-cu는 같은 팀(`HY47J4787Q`)의 RemoteSudo Mac 앱(`dev.oozoofrog.RemoteSudoMac`)이 연 소켓에만 승인을 요청한다. 이전 앱의 서명 식별자는 받지 않는다.
  - 소켓 경로(`~/Library/Application Support/kc-secret/ipc.sock`)와 요청·응답 형식(`authorize_action`, `consume_action`)은 RemoteSudo에서도 같다.
  - RemoteSudo Mac 앱 화면(번들 ID와 앱 이름)을 보호 대상에 넣었다. `get_app_state`와 `act`는 승인 앱을 읽거나 조작하지 않는다.
  - 오류 문구의 kc-secret을 RemoteSudo로 바꿨다.
- 저장소 라이선스를 MIT에서 GNU GPL v3.0으로 바꿨다. 2.3.0까지의 릴리스는 MIT로 배포됐고, 원본(BrickleRex) 코드 부분은 MIT 라이선스와 저작자 표시를 유지한다.
- mac-cu는 화면·페이지·텍스트를 제어하는 에이전트 외의 서비스로 보내지 않는다. 이를 위해 OpenAI로 내용을 보내던 기능을 모두 제거했다.
  - MCP `decide` 도구를 제거했다. 호출하면 `Unknown tool decide.`를 돌려준다.
  - `act`와 `browser`의 `verify` 인자를 제거했다. 스키마에 없고, 넘겨도 무시한다.
  - 메뉴 막대와 앱 메뉴의 `설정…` 항목과 OpenAI Decisions 설정 창을 제거했다.
  - MCP 클라이언트가 `OPENAI_API_KEY`, `MAC_CU_DECISION_MODEL` 환경 변수를 데몬에 넘기지 않는다.
  - 내부 명령 `mac-cu --pick-request`를 제거했다.
- MCP 도구는 `get_app_state`, `act`, `browser`, `tutor` 네 개다.
- 예전 버전이 키체인에 저장한 OpenAI API 키는 지우지 않는다. 더 이상 쓰지 않으니 원하면 키체인 접근에서 지운다. 사용자 프로필, 권한, 허용 목록, 캡처는 그대로 둔다.
- `scripts/check.sh`에서 Decisions 서비스·설정·답변 검사를 제거했다. `check-mcp-tools.py`는 네 도구, `act`·`browser`에 `verify`가 없는지, `initialize` 안내와 도구 스키마에 OpenAI·decide·verify 문구가 없는지 확인한다.
- 이전 방법은 [설치·이전 절차](docs/installation.md#migrating-to-300)에 적었다.

## 2.3.0 — 2026-12-12

mac-computer-use 2.3.0.

- `get_app_state`, `act`, `decide`가 Xcode 시뮬레이터(`Simulator`, `com.apple.iphonesimulator`), iPhone 미러링(`com.apple.ScreenContinuity`), 기기 식별자(UUID, 하드웨어 UDID), 실행 중인 Mac 앱과 일치하지 않는 iPhone·iPad·Apple Watch·Apple TV·Vision Pro 이름을 받으면 GestureHub에 넘긴다. GestureHub 메뉴 막대 앱이 실행 중이 아니면 백그라운드로 실행하고, `effect: refused`와 읽기 전용 `next_call`(`gesturehub` 서버의 `device list` 또는 `physical list`)을 돌려준다. mac-cu는 여전히 시뮬레이터와 기기를 직접 조작하지 않는다.
- GestureHub가 설치되어 있지 않으면 실행하지 않고 설치 안내와 함께 거부한다. `MAC_CU_NO_GESTUREHUB_LAUNCH=1` 또는 `CI`에서는 자동 실행을 끈다.
- `scripts/check.sh`에 `gesturehub-route-selfcheck`를 추가했다.

## 2.2.0 — 2026-12-09

mac-computer-use 2.2.0.

- `mac-cu` 에이전트 세션 식별(`AgentIdentity`)에 Antigravity, Paseo, Orca 환경 변수와 프로세스 시작 시각 기반 생존 판별(`processStartTime`/`isProcessAlive`)을 추가했다.
- 자원별 FIFO 사용 대기열(`CoordinationQueue.swift`)을 도입해 여러 프로젝트와 에이전트 세션이 `act`(앱·데스크톱 포커스), 쓰기 `browser`, `tutor start`에서 서로를 막지 않고 순서대로 대기하며 점유 주체 응답에 `coordination.waiting` 협조 알림을 붙인다.
- 데몬 메뉴 막대와 `mac-cu --status [--json]`에서 연결된 세션별 프로젝트·PID·실행/대기열 상태, 점유 자원, 대기열 순서를 표시(자기 조회 연결 및 미초기화 연결 제외)하고 `포커스 강제 해제`를 제공한다.
- 한·영 자연어 트리거가 일관되게 매칭되도록 스킬·플러그인 설명을 맞췄다.

## 2.1.0 — 2026-12-08

mac-computer-use 2.1.0.

- 다섯 번째 MCP 도구 `tutor`를 추가했다. 사용자가 직접 조작하도록 단계별로 안내한다. 대상 앱과 창을 앞으로 가져오고, 창 옆에 떠 있는 튜터 창(활성화하지 않는 패널, 340pt)을 열고, 조작할 컨트롤을 클릭이 통과하는 스포트라이트(대상 창만 어둡게, 이중 테두리, 단계 말풍선)로 강조한다.
- 진행은 혼합 방식이다. 접근성 상태(`checked`, `value_equals`, `element_appears`, `element_disappears`, `window_title_contains`, `any_change`)를 0.35초마다 읽어 완료를 감지한다. 사용자는 상태 막대의 `다시 확인`(⌘R)·`창 앞으로`와 하단의 `이전`(⌘←), `건너뛰기`, `다음`/`완료`(⌘→), 접기, `✕`(Esc)로 직접 진행한다. `auto_advance`는 완료 감지 0.9초 뒤 다음 단계로 넘어간다. 에이전트는 `wait`(`since_revision`, 최대 120초)로 사용자의 진행을 기다리며, `wait`는 다른 도구 호출을 막지 않는다.
- `tutor` 안전 경계는 읽기·강조 전용이다. 입력 이벤트, 접근성 값 쓰기, 창 올리기(`kAXRaiseAction`) 외의 접근성 동작을 사용하지 않는다. 시스템 설정 같은 보호 화면은 읽기·강조만 허용하고 `protectedSurface`와 `🛡 보호 화면 · 직접 조작`으로 표시하며, `get_app_state`, `act`, `decide`의 보호 화면 차단은 그대로 유지한다. 보안 입력 필드와 자격 증명 시트의 값은 읽지 않으며, 그곳의 `value_equals`는 거부한다.
- 메뉴 막대에 진행 중인 튜터(`튜터 · <앱> · <단계>/<전체>`)와 `튜터 창 앞으로`, `튜터 종료`를 표시한다. MCP 클라이언트 연결이 끊기면 그 세션의 튜터를 닫고(`persist: true` 제외), mac-cu를 종료하면 항상 닫는다.
- 상태 텍스트 색은 상태 칩 배경에서 WCAG AA 4.5:1 이상을 지킨다. 테두리·아이콘용 `accent`와 텍스트용 `ink`(라이트 `#0058BC`·`#1A6E2E`·`#3F3CB8`·`#8F4000`, 다크 `#5AA9FF`·`#4FE07A`·`#A09EFF`·`#FFB340`), 완료 버튼 배경 `#1E7B34`를 분리해 Figma 디자인 토큰과 일치시켰다. 단계 목록이 길 때는 스크롤 영역(최대 창 높이 460pt)으로 제한하고, Reduce Motion에서는 깜박임 대신 고정 모서리 괄호를 표시한다.
- `scripts/check.sh`에 `tutor-model-selfcheck`(상태 기계, 기대 조건, 보안 불변식, 배치 계산, 대비, Tutor 소스 검사)와 `tutor-ui-selfcheck`(화면에 띄우지 않는 패널 검사, 감시기 아래 실행)를 추가했다. `check-mcp-tools.py`는 다섯 도구와 `tutor`의 action·expect 열거값을 확인한다.

## 2.0.0 — 2026-12-08

mac-computer-use 2.0.0. `simulator-pilot` is removed.

- 호환성 깨지는 역할 분리로 `mac-computer-use`는 Mac 데스크톱 앱, 데스크톱 브라우저(`apple_events`, `extension`, `devtools`)와 선택적 OpenAI `decide`/`verify`만 다룬다. Xcode 시뮬레이터와 실물 Apple 기기(iPhone, iPad, Apple Watch, Apple TV, Vision Pro) 자동화는 `Froloth/GestureHub`로 옮겼다.
- MCP 도구는 `get_app_state`, `act`, `browser`, `decide` 네 개다. `simulator`, `device`, `webinspector`, `sensor_replay` 도구와 그 레퍼런스 문서를 제거했다.
- `simulator-pilot` Plugin과 두 마켓플레이스 항목을 제거했다. 호스트에서 `simulator-pilot@mac-pilot`을 제거하고, `~/.local/bin/sim-pilot`을 호출하는 훅과 규칙은 GestureHub 명령으로 옮겨야 한다.
- mac-cu 메뉴 막대에서 시뮬레이터 실행·관리·동시 실행 제한·LCD 메뉴와 창을 제거했다. 상태 막대 항목은 버전, 설정, 연결된 세션과 현재 작업, 권한, 모드, 업데이트 안내, 종료를 보여 준다.
- `setup.py`는 view-capture 리소스와 센서 재생 도우미를 더 이상 빌드하지 않는다. 번들 ID, Chrome 네이티브 호스트, 서명 신원, 아이콘, 포커스 오버레이, `--permissions`·`--uninstall` 동작은 그대로다. 2.0.0 패키지에서 setup을 다시 실행하고 새 세션을 시작해야 한다.
- `scripts/check.sh`는 mac-cu를 컴파일하고 데몬 소켓 없이 `tools/list`가 네 도구만 반환하는지 확인한다. 보안 브로커, 브라우저 안전, Decisions, setup, 상태 막대 검사를 함께 실행한다.
- 데스크톱·브라우저 안전 가드를 보강했다. 보호 대상 앱은 하드 차단하고, `AXSecureTextField`와 자격 증명 시트에는 입력을 보내지 않는다. 브라우저 `click`은 다른 요소가 가린 요소를 전송 전에 거부한다.
- Chrome 확장에 `storage` 권한을 추가했다. 확장 프로필 ID를 저장하는 데만 쓴다. 확장을 다시 불러와 권한을 승인해야 한다.
- mac-cu MCP 클라이언트는 데몬이 호출 도중 종료되면 대기 중인 요청마다 오류를 반환한다. 이전에는 호출이 끝나지 않았다.
- Codex가 Claude Code 전용 훅 설정(`hooks/hooks.json`의 `modules`)을 읽으면서 시작 경고를 띄우던 문제를 `.codex-plugin/plugin.json`의 빈 인라인 훅 재정의로 수정했다(#1).
- `browser` 도구가 Google Chrome을 안정적으로 찾고 제어하도록 `Info.plist`에 `NSAppleEventsUsageDescription`을 추가하고, 앱 이름 조회 시 보조 프로세스(`AlertNotificationService` 등)보다 일반 앱을 우선 선택(`AppMatching.swift`)하며, `apple_events` `tabs` 구분자를 `character id 9`로 고치고 `setup.py`의 데몬 종료 시점을 번들 교체 직전으로 옮겼다(#2).

## 1.9.0 — 2026-12-03

mac-computer-use 1.40.0, simulator-pilot 1.11.0.

- 동일 동작 기준 에이전트 LLM 토큰 사용량을 절반 이상 절감했다.
  - **MCP 도구 스키마(`tools/list`)**: 8개 도구와 모든 인자·열거값·안전 계약을 보존하면서 스키마 길이를 21,714자 → 약 9K자(BPE 토큰 약 -57% 이상)로 압축했다.
  - **데스크톱 AX(`get_app_state` / `act`)**: 같은 창이 전면에 유지되는 동안 `CFEqual` 기반 안정 요소 번호를 유지하고(가이드 박스 번호도 안정 ID와 일치), Press 단독 버튼류의 중복 `[Press]`를 생략하며, `act`는 기본적으로 클라이언트별 delta만 반환한다(`tree: "full"` 또는 `get_app_state`로 전체 트리 복원).
  - **브라우저(`browser`)**: 안정 DOM ID 기반 `page` delta와 `click`/`fill`/`key`/`navigate`/`select_tab`의 `read: true` 폴딩을 추가했고, `extension`/`devtools` CDP 스크린샷을 2× Retina 대신 1× CSS 픽셀로 축소해 비전 토큰을 75% 절감했다.
  - **시뮬레이터(`simulator`) & `sim-pilot`**: `describe` delta와 `tap`/`swipe`/`type`/`press`/`button`/`key`의 `describe: true` 폴딩(`tree: "full"` 지원)을 추가했고, `sim-pilot` JSON 출력을 compact 포맷으로 전환했다.
  - **실물 기기(`device`) & `webinspector`**: `xctestDescribe`/`xctestStatus`/`xctestWait`의 `content[0].text` 중복 JSON을 요약 텍스트로 대체(전체 `structuredContent` 유지)하고, `webinspector`의 `Location`/`Referer` 헤더 URL 토큰 마스킹을 보강했다.
  - **스킬·레퍼런스 문서**: 거대 단일 문서(`operations.md`, 38.3KB)를 도구별 레퍼런스(`apps.md`, `browser.md`, `simulator.md`, `webinspector.md`, `verify-decide.md`, `setup.md`)로 분리하고 두 `SKILL.md` 및 `simulator-pilot` 문서를 간결하게 재편해 작업별 로드 토큰을 40–86% 절감했다.

## 1.8.0 — 2026-12-03

mac-computer-use 1.39.0, simulator-pilot 1.10.2.

- mac-cu 메뉴 막대에 **시뮬레이터 실행** 서브메뉴를 추가했다. 사용 가능한 시뮬레이터를 런타임별로 고르면 꺼진 기기를 부팅하고 LCD 창을 열며, 이미 열린 LCD 창은 앞으로 가져온다. 다른 세션이 명시적으로 사용 중인 기기는 실행을 막고, 실행 중 취소와 목록 새로고침을 지원한다.
- 기존 동작과 전체 테스트 계약을 유지한 채 프로덕션 코드베이스를 약 34.6%(30,004줄 → 19,611줄, 106개 → 96개 파일) 감축하고 구조를 단순화했다. 공용 유틸·소켓 계층(`Support.swift`)을 분리하고 동반 파일 11개를 통합했으며, 중복 팩토리·검증기·시뮬레이터 준비/드래그/어댑터 경로를 일원화했다.

## 1.7.0 — 2026-11-28

mac-computer-use 1.38.0, simulator-pilot 1.10.1.

- `mac-computer-use`에서 Xcode Device Hub(`device`의 `view` 동작·`focus` 인자·`DeviceHubView.swift`)를 배제하고, 실물 iPhone·iPad(USB)와 페어링된 Apple Watch를 개발 서명한 `MacPilot Runner`의 XCTest(`XCUIApplication`) UI 자동화(`xctestStart`…`xctestStop`)와 단일 프레임 `screenshot`으로 다룬다. 원격 화면 공유(`avconferenced`)를 열지 않으므로 iPadOS·iOS 실기기 카메라 픽셀 버퍼가 마스킹되지 않으며, 가로·세로 방향 iPad에서도 `screenshot`과 XCTest 요소 조회·탭·입력이 동작한다.
- 동적 링크 Swift 패키지 `MacPilotSensorReplay`를 임베드한 iOS·watchOS 테스트 앱에 `sensor_replay` 도구로 센서 타임라인 픽스처를 전달한다. 마이크 PCM, 카메라 프레임, 모션, 위치, 운동 이벤트를 단일 단조 시계 기준으로 순서대로 재생하며, 저장한 바이트를 원본과 대조한 뒤에만 `.ready` 마커를 공개한다.
- `SensorReplay.receiveNext()`는 수령한 픽스처와 마커를 메모리로 읽은 뒤 `Documents/`에서 즉시 삭제해 실기기 백업 대상 파일이 누적되지 않도록 하며, 직접 정리할 수 있도록 `SensorReplay.remove(id:)`를 제공한다. 다른 에이전트 세션이 점유 중인 시뮬레이터에는 스테이징을 거절하고, 빈 시뮬레이터 스테이징은 세션 사용 기록과 인계 알림에 반영한다.
- 실측 범위는 실물 iPad Air(4세대, iPadOS 27.2.1; USB XCTest UI 자동화·단일 프레임 스크린샷·실시간 하드웨어 카메라 및 5채널 센서 재생)와 부팅된 iPhone 17e 시뮬레이터다. watchOS는 패키지 타입체크(`watchos`·`watchsimulator` SDK)와 잠금 상태 폴백 경로만 검증했으며, 실물 Apple Watch에서의 센서 재생은 아직 검증하지 않았다.

## 1.6.0 — 2026-11-21

mac-computer-use 1.36.0, simulator-pilot 1.10.0.

- 데스크톱 자동 입력 모드에서 한 동작을 백그라운드로 시도하고 결과를 확인한 뒤 전면 조작을 요청할 수 있다.
- 여러 전면 조작을 한 작업으로 연결하면 에이전트가 화면을 읽는 동안 대상 창을 유지한다. 작업 종료, 연결 해제, 사용자 창 전환 또는 유휴 만료 시 점유를 해제한다.

## 1.5.0 — 2026-11-21

mac-computer-use 1.35.0, simulator-pilot 1.10.0.

- macOS 메뉴 막대 앱을 실행 파일 이름으로 찾고, 창이 없는 상태에서 상태 항목을 눌러 열린 팝오버의 요소와 화면을 읽고 조작할 수 있다.

- mac-cu 앱을 교체한 뒤에도 기존 MCP 클라이언트가 다음 연결에서 새 실행 파일을 사용한다.

- 실물 Apple Watch에서 개발 서명한 watchOS XCTest 러너로 앱 활성화, 접근성 트리 조회, 요소 대기와 입력을 실행할 수 있다.

- 페어링된 실물 Apple Watch를 `device`에서 선택하고 워치 화면을 캡처하거나 좌표로 탭·스와이프할 수 있다.

- 실측 범위는 Xcode 27.2와 watchOS 27.2의 Apple Watch Series 11이다. Watch 무선 연결이 간헐적으로 끊겼고, iPhone 14 Pro의 iOS 27.2.1에서는 XCTest 자동화 모드 시작이 시간 초과됐다.

## 1.4.0 — 2026-11-21

mac-computer-use 1.34.0, simulator-pilot 1.10.0.

- USB iPhone용 MacPilot Runner와 전용 앱 아이콘을 추가했다. 명령과 응답은 세션별 키로 인증한 USB 소켓 연결 하나로 전달한다. `device`에서 개발 서명한 XCTest 세션을 시작하고 명령 왕복을 확인할 수 있다. 앱 번들 ID를 지정하면 활성화, 접근성 조회, 요소 대기, 탭, 일반 텍스트 입력을 사용할 수 있다.

- iOS 26.5 단일 화면 시뮬레이터에서 백라이트 상태 `unknown`을 화면 꺼짐으로 처리해 스크린샷·접근성 조회·LCD 창·터치 요청을 거부하던 문제를 수정했다. 기기가 명시적으로 꺼짐을 보고하거나 여러 내장 화면 중 입력 대상을 식별할 수 없으면 입력을 차단한다.

## 1.3.0 — 2026-11-19

mac-computer-use 1.33.0, simulator-pilot 1.10.0.

- 시뮬레이터를 쓰는 에이전트와 세션을 기록한다. 사용 기록에 에이전트(Claude Code, Codex, 또는 에이전트를 띄운 앱), 프로젝트 폴더 이름, 세션 ID, T3 스레드가 함께 남고, `sim-pilot devices`·`status`·`claims`와 mac-cu 메뉴의 기기 줄에 "Claude Code · Cards · 로그인 확인"처럼 보인다. mac-cu 메뉴의 연결된 세션 줄도 에이전트와 프로젝트로 표시된다. `sim-pilot sessions`는 mac-cu나 sim-pilot을 쓴 세션 전부와 각자 쓰는 기기, 기다리는 기기를 JSON으로 준다.
- mac-cu `simulator` 도구로 입력(탭·스와이프·글자·버튼·회전·접기)을 보내면, 쓰는 세션이 없던 기기는 그 세션의 것으로 기록된다. 이 자동 기록은 30분 동안 입력이 없으면 사라지고, `sim-pilot claim`으로 남긴 기록은 세션이 끝나거나 놓을 때까지 남는다. 자동 기록은 사용자의 **시뮬레이터 관리…** 창에서 LCD를 여는 것을 막지 않는다. `simulator`의 `list`는 기기마다 쓰는 세션과 기다리는 세션을 함께 보여 준다.
- 다른 세션이 쓰는 기기를 요청하고 넘겨받는 명령을 추가했다. `sim-pilot request --udid U --note 이유`가 요청을 남기면, 쓰던 세션의 다음 `sim-pilot` 명령(stderr)과 mac-cu `simulator` 결과(`Notice:` 줄)에 누가 왜 기다리는지 나온다. 쓰던 세션은 `sim-pilot release --udid U`로 놓거나 `--to 세션`으로 바로 넘기고, 계속 써야 하면 `sim-pilot decline --udid U --note 답`으로 거절한다. `sim-pilot requests`가 받은 요청과 남긴 요청, 거절 답을 보여 준다. 요청은 30분 뒤, 또는 요청한 세션이 끝나면 사라진다.
- `sim-pilot acquire --wait 초`가 다른 세션이 쓰는 기기에서도 기다린다. 기다리는 동안 요청을 남기고, 놓이면 기기를 잡고, 거절당하면 답과 함께 종료 코드 4로 끝난다. 시간이 다 되면 남긴 요청을 거두고 4로 끝난다. `--wait` 없이는 전과 같이 바로 4다.
- 다른 세션이 쓰는 기기에 mac-cu로 입력을 보내면 입력은 전달되고, 결과 끝에 그 기기를 누가 쓰는지와 요청 방법이 `Notice:` 줄로 붙는다(같은 알림은 2분에 한 번). `sim-pilot budget`의 `owners[].kind`에 자동 기록을 뜻하는 `mac-cu`가 추가됐고, `by`는 에이전트 · 프로젝트 · 하는 일로 바뀌었다.
- 기록 파일은 `~/Library/Application Support/sim-pilot`의 `claims.json`·`requests.json`·`sessions.json`이다. `claims.json`은 sim-pilot 1.5 이하가 읽던 필드를 그대로 둔다.

## 1.2.0 — 2026-11-19

mac-computer-use 1.32.0, simulator-pilot 1.9.0.

- 동시에 켜 두는 시뮬레이터 대수에 제한을 둔다. 제한은 이 Mac의 메모리와 시동 디스크 여유 공간에 맞춰 정해진다: 메모리 8GiB마다 한 대, 디스크 여유가 30GiB 아래면 두 대, 15GiB 아래면 한 대까지. 24GiB Mac에서는 세 대이고, 그중 기본 기기 세트는 두 대까지다(한 자리는 Xcode Previews 기기 몫). mac-cu 메뉴 막대의 **시뮬레이터 동시 실행 제한**에서 자동 대신 1~8대를 직접 고를 수 있다. 설정은 `~/Library/Application Support/sim-pilot/budget.json`에 있고 mac-cu와 `sim-pilot`이 함께 읽는다.
- mac-cu가 누가 켰든(Xcode, `xcodebuild`, `simctl`, T3 기기 패널, mac-cu) 켜진 시뮬레이터를 1분마다 세어, 제한을 넘으면 메뉴 막대에 `⚠ 시뮬레이터 5/3`을 띄우고 알림을 한 번 보낸다. 메뉴에는 대수와 제한, Previews 기기, **쓰는 곳 없는 기기 지금 종료**가 나온다.
- 메뉴에서 켜면(기본은 꺼짐) 제한을 넘은 동안 15분 넘게 쓰는 곳이 없던 기본 세트 기기를 자동으로 종료하고, 어느 기기를 왜 껐는지 알림과 메뉴에 남긴다. 다음 중 하나라도 있으면 쓰는 중으로 본다: `sim-pilot` 사용 기록, 소유 프로세스가 살아 있는 T3 기기 패널(agent-device) 기록, 그 기기를 이름으로 가리키는 Mac 쪽 프로세스(`xcodebuild`, `simctl` 등), 기기 안의 UI 테스트 러너, 열린 mac-cu LCD 창. 기기 안에서 앱이 새로 뜨거나 꺼지거나, Simulator 앱이 맨 앞에 있으면 15분을 다시 센다. Previews 기기는 끄지 않는다. 읽지 못한 agent-device 기록이 있으면 아무 기기도 끄지 않는다. 종료는 기기 전원만 끄며 기기와 데이터는 남는다.
- `sim-pilot budget`이 제한, 켜진 기기(기본·Previews 세트), 기기마다 쓰는 쪽을 JSON으로 알려 준다. `--would-boot [--udid U] [--set default|previews]`는 한 대 더 켜도 되는지 답한다(되면 종료 코드 0, 꽉 찼으면 3; 이미 켜진 기기는 항상 0). `sim-pilot acquire (--udid U | --name N) [--note …] [--wait 초]`는 켜져 있는 기기는 그대로 잡고, 꺼진 기기는 자리가 있을 때만 켜고 사용 기록을 남긴다(꽉 찼으면 3, 다른 세션이 쓰는 기기면 4). CoreSimulator에는 부팅을 막는 길이 없어서, 이 명령을 거치지 않은 부팅은 mac-cu가 사후에 경고하거나 정리한다.
- mac-computer-use 1.31.1의 변경:

  - mac-cu 데몬이 큰 응답을 돌려준 뒤에도 메모리를 내놓지 않던 문제를 고쳤다. 스크린샷이나 뷰 계층 캡처(최대 32MB JSON)의 응답 버퍼가 요청이 끝나도 남아 수백 MB까지 쌓였다(실행 7분 된 데몬에서 최고 628MB, 128MB·30MB 버퍼 잔류를 확인). 요청 큐와 연결·확장·웹 인스펙터 스레드가 요청마다 메모리를 비운다.
  - 부팅된 시뮬레이터 상태를 5초마다 읽던 것을, LCD 창·상태 창·시뮬레이터 관리 창·메뉴가 보일 때만 5초마다 읽고 그 밖에는 1분마다 읽도록 바꿨다. 읽을 때마다 시뮬레이터 한 대당 `devicectl` 프로세스가 하나씩 실행되던 부하가 줄어든다. 메뉴나 창을 열면 바로 한 번 읽는다.
  - 데몬과 Chrome 확장 호스트의 연결 수락이 계속 실패할 때(파일 디스크립터 고갈 등) 쉬지 않고 재시도해 CPU 코어 하나를 차지할 수 있던 루프에 대기를 넣었다.

## 1.1.0 — 2026-11-15

- 실기기 iPhone용 `device` 도구를 추가했다. `list`로 기기를 찾아 식별자로 한 대만 허용하고, 스크린샷과 탭·스와이프·키·텍스트 입력·버튼(홈·잠금·음량)을 CoreDevice HID로 보낸다. Mac의 커서·키보드·앞 앱은 바뀌지 않는다. 암호가 필요한 잠금 상태와 가로 방향에서는 입력을 거절하고, `type`은 한 번에 200자까지다. `view`는 Xcode Device Hub를 그 기기 페이지로 열며, 화면은 사용자가 View Screen을 눌러야 시작된다. mac-cu 자체의 실기기 화면 창은 없다. 결과의 "connection drained"는 기기가 처리했다는 보장이 아니므로 스크린샷으로 확인한다. `key`·`type`은 US 배열 키 코드를 보내므로 기기의 하드웨어 키보드 배열이 다르면 다른 글자가 들어간다. iPhone 14 Pro(iOS 27.2) USB 연결에서 홈·음량 버튼, 탭, 스와이프, 폴더 탭, 숫자 입력·삭제, 스크린샷, `view`와 Mac 비간섭을 확인했다. 연결 방식별 확인 상태는 physical-device.md에 있다.
- 설치본을 서명할 Apple Development 인증서가 여러 개면 설치된 mac-cu와 같은 팀의 인증서를 먼저 고른다. 그런 인증서나 설치본이 없으면 환경 변수 `MAC_CU_SIGNING_TEAM`에 지정한 팀을, 그것도 맞지 않으면 이전처럼 처음 나온 인증서를 쓴다. 쓰지 않게 된 카메라 사용 설명(`NSCameraUsageDescription`)을 앱 정보에서 뺐다.

- Fix SwiftUI recording preparation failing to load its sibling Python modules when the inspector launches the helper in isolated mode. Create its request with private permissions so the observer can validate it.

- SwiftUI 기록 준비가 필요한 캡처에 명시적인 “SwiftUI 기록을 켜고 다시 실행” 버튼을 추가했다. 현재 실행 상태와 기존 실행 설정이 유지되지 않음을 표시하고, 검증된 검사 세션 해제와 새 앱 수명 확인을 거친다. 불확실한 실행 결과는 자동 재시도하지 않는다. 실제 제품 재실행 검증은 별도다.
- SwiftUI 기록 재실행에서 helper의 실제 조상 프로세스가 소유한 기기 claim을 허용한다. 다른 프로세스의 claim과 변경된 소유권은 계속 거부하며, 종료·실행 직전에 다시 확인한다. 요청 형식과 대상 수명 검증을 추가했다. 이 변경의 현재 검증 범위는 headless 검사다.

- 대상 앱의 identity 조회를 native 커널 읽기로 옮겨 Python 자식 실행을 제거했다. 기기 ID·수명·실행 경로·상태 검사를 유지하고, 조회 중 관찰한 실행 파일 변경을 거절한다. 캡처 백엔드의 독립 재검사는 유지한다.

- Prepare mac-computer-use 1.31.0 for local delivery. Canonical host manifests and catalog metadata match; marketplace publication remains separate.

- 이미 펼쳐진 LCD에는 Dock 복원을 요청하지 않는다. 비동기 복원 응답이 새 3D 검사 창의 키 포커스를 LCD로 되돌리는 경합을 수정했다.

- LCD 검사에 명시적 AX 새로 읽기, 지원 동작·값 편집과 복원 결과를 추가했다. 확인된 runtime에서 press·증가·감소·서로 다른 custom action·문자열 적용/복원을 실제 guest 상태와 대조했다.
- 별도 native 3D 검사 창에 트리·텍스처·수동 선택과 hidden/alpha 적용·복원을 연결했다. 상세 정렬, 최소 크기, 후보·선택 상태, 스크롤과 닫힘 정리를 수정했다. 실제 LCD→3D 캡처·편집·복원·재열기와 늦은 결과 거부를 검증했다. native 작업 도중의 강제 중단은 이 UI 검증의 범위가 아니다.
- 일반 앱의 schema 2 캡처·편집을 resident helper로 옮겼다. LLDB는 고정 bootstrap 뒤 detach하며, UIKit 작업은 native main-queue callback에서 실행한다. 반복 캡처, 복원, release·새 owner 전환, stale 객체 거절, 예외·취소의 메모리 해제와 실행 권한 차단을 실제 Simulator에서 확인했다.
- arm64 / Xcode 27B48 / iOS Simulator 24B114의 확인된 UIKit·표준 SwiftUI 진입을 지원한다. SwiftUI 내부 UIKit 뷰의 캡처·편집을 검증했으며, hosting texture에서 텍스트·도형이 빠질 수 있다는 제한을 검사 창에 표시한다. SwiftUI 값 타입 노드와 UIKit 뷰의 LCD 강조는 제공하지 않는다.

- Replace the simulator inspector’s initial command forms with an explicitly refreshed accessibility element list, optional filtering, coordinate-linked selection, a read-only screen picker and explicit HID tap or supported AXPress actions. Revalidate the front app and selected geometry before touch; invalidate selection after input, screen changes and closing. Keep specialist tools and drafts behind an explicit entry. Prepare mac-computer-use 1.30.1 for local delivery only.

- Recognize current simulator backlight readback so an active display is available to LCD and input workflows when `devicectl` omits the older active flag.

- Improve the LCD's related tool flows while preserving the compact connected-glass toolbar, opaque LCD and directional rotation. Environment controls display backend-confirmed values, pending requests and retry; View exposes window state and size directly. Input/location retain drafts and show local feedback. Inspection opens directly with labeled fields, guide capture and persistent results; report images, recovery and recent activity share the same result content. Coordinate transient close/Escape/focus, prevent keyboard forwarding from taking focus out of a form, and remove overlapping Watch inspection controls. Preserve manager/preview workflows while clarifying stale inventory, settings drafts and preview names. Prepare mac-computer-use 1.30.0 for local delivery only.

- Remove the standalone LCD design preview app, scenario/feedback UI and runner. Keep the production LCD as the implementation and verification path, preserve existing user feedback, and migrate directional-turn/chrome-restoration regressions into the finite native selfcheck harness. Explicitly lay out and display a newly opened LCD before its first capture. Production live floating previews remain available. Prepare mac-computer-use 1.29.8 for local delivery.

- Animate delivered simulator turns with signed clockwise/counterclockwise travel, continuous bounded retargeting and a physical-top bezel mark. Keep the common container and its layout space while temporarily hiding upper/right/lower controls during the body/LCD turn; restore controls after the final layout settles and reject stale restoration callbacks. Keep capture/guest AX at committed host geometry and guard moving desktop input; fade instead of rotating with Reduce Motion. Preserve ordered HID delivery and asynchronous observation, including the host/guest distinction on Phone and Duo. Prepare mac-computer-use 1.29.7 for local delivery only.

- Simplify the attached simulator toolbars to 44pt icons with tooltips and accessibility names. Remove the persistent ready/response footer, move response history and the last result into menus, and retain visible progress/failure indicators on the fixed device menu.

- Correct the simulator’s raised grip and toolbar silhouette: put the opaque LCD inside a regular-glass enclosure and merge that enclosure with all three raised control surfaces in one window and one shared container. Inset the top/bottom attachments to form shoulders and remove the separate capsule rims at the joins. Keep the cross-arrow grip and independent menu at 44pt, retain scrolling and guest input, and record preview source/binary hashes for build identification. Extend the joining caps into the enclosure so no pinched neck or open notch remains between body and toolbar. Prepare mac-computer-use 1.29.6 for local delivery; publication remains separate.

- Attach the simulator's glass action and task toolbars to the fitted device body, align its movable handle with that body, and keep compact controls scrollable without covering the LCD. The initial 1.29.4 placement alone did not produce a joined silhouette.
- Improve simulator control responsiveness by separating bounded display/angle observation from ordered HID delivery and safe hinge motion. Apply successfully delivered Duo host rotations immediately, admit subsequent controls after delivery/motion, reject stale observations, and skip hinge movement only for a freshly verified same target. Structured setter results explicitly distinguish delivered motion from pending guest confirmation.

- Fix visible iPhone Duo rotation: rotate the live device surface and model mask even when the guest cover stays rot0. Keep host presentation separate from guest orientation, preserve it across fold/app/input-connection changes, and use matching pointer, accessibility, screenshot, guide and preview transforms. Confirm the actual displayed surface before reporting visible rotation. Preserve compact toolbars and the integrated hinge slider.
- Prepare mac-computer-use 1.29.3 for local delivery; simulator-pilot remains 1.8.2. Marketplace publication is separate.

- Tighten native toolbar spacing: content-fit right actions, 60×44pt inline bottom items, compact popovers and resolved legacy-scroller sizing to prevent clipped icons. Preserve keyboard/AX focus, exact angle retry and persistent rotation feedback.

- Fix floating simulator preview dragging with event-based screen anchors instead of late performDrag; retain manual placement through layout updates and guard the real panel event regression under the native watchdog.

- Implement the approved native simulator LCD toolbars with grouped Liquid Glass surfaces, a right action column and bottom task row, while keeping the LCD opaque. Use one hinge slider for exact 0°/90°/180° ticks and arbitrary 1° angles; gate unsupported capabilities with visible reasons.

- Add an interactive LCD toolbar design proposal with a single right-hand column and bottom row, direct clockwise rotation, a single fine-angle hinge slider with clickable 0°/90°/180° detents, and a feature-entry classification based on Apple's Device Hub documentation.
- Prepare mac-computer-use 1.29.0 and simulator-pilot 1.8.2; publication and installed app updates remain separate steps.
- Make the simulator LCD window follow drag events directly from its visible **⠿ 이동**/device capsule. Preserve guest screen input and focus mode, clean up interrupted drags, and verify real borderless-window frame changes with guarded local AppKit events.
- Add a native **시뮬레이터 관리…** menu in mac-cu to list all devices and usage records, create compatible devices, download/import Apple runtimes, and boot a selected UDID into the existing LCD window.
- Verify actual inventory after mutations, distinguish specialized runtimes, block claimed devices and keep existing devices/data on failure or cancellation. Run long operations off the main thread with bounded output, timeout and cancellation limited to their child process group.
- Add backend, subprocess and native manager UI regression checks; document preparation separately from test app builds, installation, launch and logs.
- Apply interface-first UI design to simulator management: separate device/creation/runtime tabs, place confirmed state and actions beside the selected device, add search/state filters and distinct empty/no-match recovery, preserve failed creation drafts, and keep operation feedback outside scrolling pages. Add inline name admission, keyboard field/picker routes, runtime compatibility display and boot-in-progress waiting without duplicate boot commands.
- Finish the native design with a structured selection card, accent-colored primary actions, Control-Tab/Control-Shift-Tab task switching, and tested runtime-consent Return cancellation with focus restoration. Make the watchdog interruption test wait for actual monitoring instead of a startup-time assumption.
- Prevent recursive GUI entry in production-based test apps: preserve permission-helper dispatch, reject inherited test entry and run both LCD/manager harnesses with a parent deadline, exact executable instance budget and owned-process cleanup. Document and test the native-check safety rules.
## 1.0.0 — 2026-11-08

- Extract Mac Computer Use and Simulator Pilot into the independent Mac Pilot repository with their relevant Git history and preserved local development data.
- Deliver canonical packages directly through Codex and Claude Code `mac-pilot` marketplaces; retain manifest-relative setup, user Keychain and existing macOS permissions.
- Release mac-computer-use 1.27.0 with native borderless LCD windows, draggable handles, detachable sidebar modules, focus mode and OpenAI Decisions settings.
- Show actual synthetic connection requests, validated results, timing and errors in Settings without exposing API keys or authentication headers.
- Release simulator-pilot 1.8.1 with the independent installation source and public verification guidance.
- Make gesture checks reproducible from a clean checkout by packaging the required synthetic test helpers under tests/.
