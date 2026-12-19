# MacPilot MCP 거부 이후의 안내와 작업 재개

3.3.0 응답 계약. 아래 JSON은 주요 필드와 동작을 설명하는 예시다.

## 사용자에게 보일 동작

에이전트가 안전하게 확인할 수 있는 상태는 직접 확인한다. 사용자가 직접 해야 하는 단계에서는 **무슨 작업이 남았는지, 어디에서 무엇을 해야 하는지, 완료 후 어떻게 이어갈지** 알려 준다. 사용자가 거절하면 해당 작업을 중단한다.

예를 들어 로그인 화면을 확인한 에이전트는 이렇게 안내한다.

> 프로모션 코드 발급을 계속하려면 App Store Connect 로그인이 필요합니다. Mac의 Chrome 창에서 직접 로그인해 주세요. 비밀번호나 인증 코드는 채팅에 보내지 마세요. 원격으로 이 창을 조작할 수 없다면 지금은 작업을 보류할 수 있습니다. 화면 안내가 필요하면 “안내”, 로그인하셨으면 “완료”라고 알려 주세요. 로그인 상태를 확인한 뒤 발급을 이어가겠습니다.

앱 이름과 후속 작업은 확인한 사실과 사용자 요청에서 가져온다. 원격 채팅만으로 Mac의 화면을 보거나 조작할 수 있다고 가정하지 않는다. 화면을 볼 수 없다면 같은 Mac에 표시되는 Tutor의 한계를 설명하고 보류를 제안한다. 완료를 기다리는 기능이 없는 호스트는 사용자 답변으로 재개한다.

## 3.2.0에서 확인한 문제

| 경로 | 현재 결과 | 보완점 |
|---|---|---|
| [Support.swift](../../mac-computer-use/skills/mac-computer-use/scripts/mac-cu-src/Support.swift) | `textResult`는 텍스트와 선택적 `isError`를 만든다. `withEffect`는 기존 구조에 `effect`, 최대 200자의 `hint`, 거부 시 읽기 전용 `next_call`을 병합한다. | 실행 결과와 후속 행동을 별도로 표현한다. |
| [DesktopFocus.swift](../../mac-computer-use/skills/mac-computer-use/scripts/mac-cu-src/DesktopFocus.swift) | 백그라운드 작업의 응답과 필터 조회는 전경 재시도에 필요한 관찰로 인정되지 않는다. 관찰 누락, 설명 누락, 동일한 설명이 한 문구로 반환된다. | 어느 조건이 부족한지 발급 지점에서 구분한다. |
| [main.swift](../../mac-computer-use/skills/mac-computer-use/scripts/mac-cu-src/main.swift) | `ToolError`에는 메시지와 `stale`만 있다. 실행 전 예외는 대체로 `refused`이며 접근성 권한이 없으면 텍스트 오류만 반환한다. | 오류를 만든 코드가 원인을 지정한다. |
| [Accessibility.swift](../../mac-computer-use/skills/mac-computer-use/scripts/mac-cu-src/Accessibility.swift) | 실행 중 예외는 메시지로 축약된다. 일부 실행은 `partial`, 성공한 배치도 의도 달성 여부는 `unverifiable`이다. | 단계별 원인과 기존 진행 수치를 함께 보존한다. |
| [Daemon.swift](../../mac-computer-use/skills/mac-computer-use/scripts/mac-cu-src/Daemon.swift) | 자원 대기 거부와 `tutor wait` 오류는 일반 호출 경로를 통과하지 않는다. | 공통 변환기를 각각 호출한다. 정상 대기 만료를 실패로 바꾸지 않는다. |

스크린샷의 빨간 오류는 전경 재시도 조건 미충족을 뜻한다. 해당 호출은 영수증 유효성 검사를 통과했다. 화면에는 재조회가 실패 뒤에 나온다. 생략된 요청 인자까지는 알 수 없다. 이후 인증을 사용자가 맡아야 하는 상황은 별도다. **에이전트가 인증 정보 입력을 시도하지 않아도** 같은 안내를 제공해야 한다.

## 응답 계약

기존 도구 이름과 입력 스키마는 유지한다. 도구 결과의 `structuredContent`에 선택적 `recovery` 객체만 추가한다. JSON-RPC 프로토콜 오류와 정상 성공 응답은 변경하지 않는다. 기존 `effect` 네 값과 `isError`를 그대로 둔다. `refused`는 이번 호출의 거부이며 이전 호출의 실패를 증명하지 않는다.

- `reason`은 발생 지점에서 정한 안정적인 코드다. 문구나 화면 문자열을 파싱하지 않는다.
- `action`은 `inspect`, `correct_request`, `ask_user`, `reconcile`, `stop` 중 하나다. 에이전트가 할 일을 나타내며 도구 실행 권한을 부여하지 않는다.
- `resume_when`은 재개 전에 충족해야 하는 조건이다. `none`은 해당 작업을 재개하지 않는다는 뜻이다.
- `guidance`는 사용자에게 제시할 수 있는 선택지다. `manual`, `tutor`, `defer` 중 실제로 지원하는 것만 넣는다. 실행 가능한 도구 인자를 담지 않는다.
- `hint`와 첫 텍스트 블록에 같은 의미의 짧은 후속 안내를 넣는다. 기존 진단과 진행 기록은 남긴다. 새 필드와 안내에 입력값, 계정명, URL, 창 제목, 인증 코드, 토큰, 원본 오류 데이터, 캡처를 복사하지 않는다. 코드와 정적 문구를 사용한다.

### 전경 요청을 너무 일찍 보낸 경우

```json
{
  "isError": true,
  "content": [{"type":"text","text":"Read the same window with get_app_state without query. Check the prior effect before considering a reversible retry.\nNo unfiltered observation of the same window after the background action."}],
  "structuredContent": {
    "effect": "refused",
    "hint": "Read the same window with get_app_state without query. Check the prior effect before considering a reversible retry.",
    "recovery": {
      "reason": "foreground_readback_required",
      "action": "inspect",
      "resume_when": "same_window_observed"
    }
  }
}
```

기존 [전경 조작 계약](desktop-act-chain.md)을 유지한다. 영수증이 필요한 재시도에는 `next_call`을 추가하지 않는다. 에이전트는 동일 연결과 창에서 `query` 없이 한 번 조회한다. 이미 목적이 달성됐으면 다음 단계로 간다. 결과가 불확실한 저장·전송·결제는 재실행하지 않는다. 되돌릴 수 있는 동일 조작이 실제로 실패했고 유효한 영수증이 있을 때만 최신 대상과 서로 다른 `expected`, `observed`로 전경 조작을 명시적으로 요청한다. 영수증은 최초 발급 후 30초, 한 번 사용 가능하며 조회로 연장되지 않는다.

### 인증을 직접 완료해야 하는 경우

```json
{
  "isError": true,
  "content": [{"type":"text","text":"Ask the user to authenticate directly in the app. Offer Tutor or pause. Never request secrets in chat. After confirmation, check a non-sensitive success signal.\nStopped: mac-cu cannot set values in secure text fields."}],
  "structuredContent": {
    "effect": "refused",
    "completed": 0,
    "failedStep": 1,
    "skipped": 0,
    "hint": "Ask the user to authenticate directly in the app. Offer Tutor or pause. Never request secrets in chat. After confirmation, check a non-sensitive success signal.",
    "recovery": {
      "reason": "authentication_required",
      "action": "ask_user",
      "resume_when": "user_confirmed_then_verify",
      "guidance": ["manual", "tutor", "defer"]
    }
  }
}
```

### 원인별 결정표

| reason | action | resume_when | 에이전트 행동 |
|---|---|---|---|
| `stale_target` | inspect | fresh_state | 일반 백그라운드 거부에만 기존 안전한 재조회 사용 |
| `foreground_readback_required` | inspect | same_window_observed | 위의 전경 절차 적용 |
| `foreground_explanation_required` | correct_request | distinct_evidence | 실제로 관찰한 차이만 기술. 차이가 없으면 재시도 금지 |
| `receipt_invalid`, `target_changed` | reconcile | outcome_verified | 기존 결과를 확인하고 계획을 다시 세움. 영수증 획득을 위한 입력 반복 금지 |
| `authentication_required`, `protected_surface` | ask_user | user_confirmed_then_verify | 직접 조작 안내. 허용되는 경우에만 Tutor 제안 |
| `accessibility_required` | ask_user | permission_verified | 기존 권한 패널 안내를 보존. 권한 없이 Tutor 실행을 약속하지 않음 |
| `approval_denied`, `approval_timeout`, `cancelled` | stop | none | 거절·무응답·취소를 알리고 중단. 재승인 유도나 우회 금지 |
| `partial_execution` | reconcile | outcome_verified | 완료·실패·건너뛴 단계를 설명하고 외부 결과 확인. 전체 배치 재전송 금지 |
| `resource_busy` | inspect | resource_available | 다른 사용자가 작업을 마친 뒤 상태 확인 |
| `unknown` | stop | none | 확인된 사실과 미완료 범위만 설명. 임의 재시도 금지 |

먼저 명시적 거절·취소를 적용한다. 다음으로 인증 등 보호 사유를 유지한다. 예를 들어 1단계 성공 후 2단계에서 인증이 막히면 `effect:partial`과 `reason:authentication_required`를 함께 보낸다. 에이전트는 1단계 결과를 대조하고 사용자에게 2단계만 요청한다. 나머지 부분 실행은 `reconcile`을 우선한다. 알 수 없는 코드나 반복되는 동일 거부에서는 자동 재시도를 멈춘다. 안전한 재조회는 원인별 한 번으로 제한한다.

## 서버와 에이전트의 역할

1. **서버**는 `ToolError`에 타입이 있는 사유를 추가한다. `desktopConsumeAttempt`에서 관찰과 설명 검사를 분리한다. 입력 검사, 보호 대상 검사, 승인 결정에서 각각 사유를 지정한다. 실행 도중에도 첫 실패의 타입을 보존한다. 기존 보호 알림과 비밀값 차단을 유지한다.
2. **응답 조립**은 한 함수가 담당한다. 기존 `withEffect` 결과에 안내를 병합하고 `content`의 나머지 블록, 진행 수치, `capture_id`, `receipt`, `chain`, `coordination.waiting`을 보존한다. `next_call` 허용 범위는 기존의 오래된 일반 백그라운드 대상 재조회와 GestureHub 목록 조회로 유지한다. 자동 입력, 전경 전환, Tutor 시작을 넣지 않는다.
3. **에이전트**는 MCP `serverInstructions`와 스킬에서 같은 절차를 따른다. 인증 단계라 판단하면 거부 응답을 얻으려고 입력을 시도하지 않는다. 사용자에게 직접 완료 방법과 보류 방법을 안내한다. 권한 요청과 인증 정보 직접 입력을 구분한다. 사용자가 허락해도 에이전트가 비밀번호를 대신 입력하지 않는다.
4. **사용자에게 넘길 때** 소유한 전경 체인을 정리하고 사용자의 선택을 기다린다. [Tutor](../../mac-computer-use/skills/mac-computer-use/references/tutor.md)는 창을 앞으로 가져오므로 사용자가 안내를 선택한 뒤에만 시작한다. 보호 단계는 직접 조작 안내만 제공한다. 값 비교, 보안 필드 조회, 보호 앱 재조회, 동일 단계의 `act`를 금지한다.
5. **재개할 때** 사용자의 완료 응답이나 명시적인 Tutor 완료 후 허용된 일반 화면에서 로그인 뒤의 메뉴처럼 민감하지 않은 성공 신호를 확인한다. 완료 버튼만으로 인증 성공을 단정하지 않는다. `timedOut`, 건너뛰기, 취소, 대상 유실은 성공이 아니다. 보호 화면만 남아 있으면 사용자에게 현재 진행 상태를 묻는다. 예전 영수증·좌표·요소 번호를 사용하지 않는다. 원래 목표와 마지막으로 확인한 단계는 호출자가 관리한다.

## 검증과 적용 순서

1. 응답 조립 단위 테스트에서 두 예시, 필터 조회, 만료 영수증, 동일 설명, 접근성 미허용, 승인 거절, 2단계 인증 차단을 검사한다. 신규 필드와 안내에 가짜 비밀값이 없는지 확인한다.
2. 기존 [전경 테스트](../../mac-computer-use/tests/status-item-popover/chain.swift)를 확장한다. 누락된 조회 → 필터 조회 → 일반 조회 → 설명 누락 → 유효한 재시도 순으로 거부 코드와 실제 입력 횟수를 확인한다. 부분 성공 후 이미 수행한 효과가 중복되지 않아야 한다.
3. 텍스트만 전달하는 호스트와 구조화 응답을 읽는 호스트에서 각각 안내를 확인한다. MCP 오류 없이 로그인 화면에 이른 경우에도 직접 조작 안내가 나와야 한다. 원격 사용자가 보류하면 호출을 중단한다.
4. 서버와 호출자 지침을 함께 적용한다. 기존 GestureHub 경로, Tutor 대기·취소, 동시 접속 알림, 기존 클라이언트 호환성을 회귀 검사한다. 실제 입력 검증은 [네이티브 검사 안전 절차](../native-check-safety.md)를 따른다.
