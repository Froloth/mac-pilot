> [!IMPORTANT]
> MacPilot / `mac-computer-use`(`mac-cu`)를 **[Froloth/GestureHub](https://github.com/Froloth/GestureHub)**로 통합했습니다. 이제 GestureHub에서 단일 macOS 네이티브 앱, CLI, MCP 서버를 제공합니다. 설치와 업데이트는 GestureHub에서 진행하세요. 이 저장소는 이전 기록을 확인할 수 있도록 보관합니다.

# Mac Pilot

Codex와 Claude Code용 Mac 데스크톱·데스크톱 브라우저 자동화 독립 프로젝트입니다. `mac-computer-use` 패키지를 이 저장소에서 개발하고 직접 배포합니다.

[English](README.md) | 한국어

> **2.0.0 분리:** Xcode 시뮬레이터와 실물 Apple 기기(iPhone, iPad, Apple Watch, Apple TV, Vision Pro) 자동화는 [Froloth/GestureHub](https://github.com/Froloth/GestureHub)로 옮겼습니다. Simulator Pilot Plugin([이전 안내](docs/installation.md#migrating-from-1x-to-200))과 `simulator`, `device`, `webinspector`, `sensor_replay` MCP 도구는 제거했습니다. 시뮬레이터 실행·로그·입력·예산과 실기기 작업은 GestureHub를 사용합니다.

## 설치

```sh
codex plugin marketplace add Froloth/mac-pilot --ref main
codex plugin add mac-computer-use@mac-pilot
codex plugin list --json
```

Plugin 설치 후 설치된 전체 패키지 안의 setup을 실행하고 필요한 macOS 권한을 허용한 뒤 새 대화를 시작합니다. 기존 앱의 bundle ID와 전역 실행 경로, Keychain 항목은 유지합니다. [설치·이전 절차](docs/installation.md)를 따릅니다.

## 기능

- [mac-computer-use](mac-computer-use/skills/mac-computer-use/SKILL.md) 3.3.0: Mac 데스크톱 앱 접근성 읽기·조작(`get_app_state`, `act`), 데스크톱 브라우저 DOM·JavaScript(`browser`의 `apple_events`, `extension`, `devtools` 엔진), 사용자가 직접 조작하도록 단계별로 안내하는 튜터(`tutor`), 다중 에이전트 세션 대기열·협조 알림.
- OS 보안·시스템 설정·암호·승인 화면, 초점이 있는 보안 입력 필드, 자격 증명 시트에는 입력을 보내지 않습니다.
- `tutor`는 떠 있는 튜터 창과 클릭이 통과하는 스포트라이트로 조작할 위치를 보여 줍니다. 클릭·입력은 하지 않습니다. 시스템 설정 같은 보호 화면도 강조할 수 있지만, 사용자가 직접 조작합니다. 보안 입력 필드와 자격 증명 시트의 값은 읽지 않습니다.
- mac-cu는 화면·페이지·텍스트를 제어하는 에이전트 외의 서비스로 보내지 않습니다. 3.0.0에서 OpenAI `decide` 도구와 `verify` 인자를 제거했습니다. 예전에 저장한 OpenAI API 키는 더 이상 쓰지 않으므로, 원하면 키체인 접근에서 지우세요.

소스 패키지가 곧 배포 경로이며 중복 미러를 만들지 않습니다. 개인 프로필·캡처·생성 실행 파일은 로컬에 보존하고 배포에서 제외합니다. [기능 원장](docs/capability-ledger.md)과 [개발·릴리스 명령](docs/releasing.md)을 참고하세요.

## 라이선스

GNU General Public License v3.0 — [LICENSE](LICENSE)를 참고하세요. 2.3.0까지의 릴리스는 MIT License로 배포했으며, 그 조건으로 받은 사본에는 MIT 조건이 그대로 적용됩니다. 원본 코드 부분의 기존 저작자 표시와 [원본 MIT 라이선스](mac-computer-use/skills/mac-computer-use/LICENSE)는 유지됩니다([고지 사항](NOTICE.md)).
