# Mac Pilot

Codex와 Claude Code용 Mac 자동화·iOS 시뮬레이터 독립 프로젝트입니다. `mac-computer-use`와 `simulator-pilot` 두 패키지를 이 저장소에서 개발하고 직접 배포합니다.

[English](README.md) | 한국어

## 설치

```sh
codex plugin marketplace add Froloth/mac-pilot --ref main
codex plugin add mac-computer-use@mac-pilot
codex plugin add simulator-pilot@mac-pilot
codex plugin list --json
```

Plugin 설치 후 설치된 전체 패키지 안의 setup을 실행하고 필요한 macOS 권한을 허용한 뒤 새 대화를 시작합니다. 기존 앱의 bundle ID와 전역 실행 경로, Keychain 항목은 유지합니다. [설치·이전 절차](docs/installation.md)를 따릅니다.

## 기능

- 선택적 OpenAI Decisions 판단·검증: API 키는 Keychain에 저장합니다. 설정의 연결 확인은 합성 텍스트만 전송하며 요청 본문·검증된 응답·시간·오류를 표시합니다. 일반 AX/HID 조작에는 API 키가 필요하지 않습니다.


## 라이선스

MIT License — [LICENSE](LICENSE)를 참고하세요. 기존 저작자 표시와 [원본 MIT 라이선스](mac-computer-use/skills/mac-computer-use/LICENSE)는 유지됩니다([고지 사항](NOTICE.md)).
