> [!IMPORTANT]
> MacPilot / `mac-computer-use` (`mac-cu`) is now part of **[Froloth/GestureHub](https://github.com/Froloth/GestureHub)**, which provides a single native macOS app, CLI, and MCP server. Use GestureHub for installation and updates. This standalone repository is archived for historical reference.
>
> MacPilot은 GestureHub로 통합되었습니다. 설치와 업데이트는 GestureHub에서 진행하세요. 이 저장소는 기록 보존용입니다.

# Mac Pilot

Mac desktop and desktop browser automation for Codex and Claude Code. This independent repository owns the `mac-computer-use` package.

English | [한국어](README.ko.md)

> **2.0.0 split:** Xcode Simulator and physical Apple device automation (iPhone, iPad, Apple Watch, Apple TV, Vision Pro) moved to [Froloth/GestureHub](https://github.com/Froloth/GestureHub). The Simulator Pilot plugin ([migration](docs/installation.md#migrating-from-1x-to-200)) and the `simulator`, `device`, `webinspector` and `sensor_replay` MCP tools are removed. Use GestureHub for simulator launch, logs, input, budgets and device work.

## Install

```sh
codex plugin marketplace add Froloth/mac-pilot --ref main
codex plugin add mac-computer-use@mac-pilot
codex plugin list --json
```

For Claude Code:

```text
/plugin marketplace add Froloth/mac-pilot
/plugin install mac-computer-use@mac-pilot
```

Installing the Plugin alone does not register mac-cu MCP. Follow [installation and migration](docs/installation.md), run setup from the installed **complete package**, grant the relevant macOS permissions and start a fresh agent session. Existing Keychain items, application permissions, captures and profiles are preserved.

## Package

| Package | Version | Scope |
| --- | --- | --- |
| [Mac Computer Use](mac-computer-use/skills/mac-computer-use/SKILL.md) | 3.3.0 | Mac desktop apps, desktop browsers and guided user coaching |

`mac-computer-use`: Operate Mac desktop apps and desktop browser pages with the mac-cu MCP server for accessibility reads and input (get_app_state, act), browser DOM and JavaScript through apple_events, extension or devtools, and guided step-by-step coaching where the user performs each step (tutor). Use for Mac UI tasks without a better API or CLI, for showing the user where a setting or control is, or for mac-cu setup, modes, and multi-session queue coordination. 맥 앱·데스크톱 브라우저 조작, 화면 확인, 단계별 따라하기(tutor)와 다중 에이전트 세션 대기열·협조에 사용한다. Xcode Simulator and physical Apple device (iPhone, iPad, Apple Watch, Apple TV, Vision Pro) automation lives in Froloth/GestureHub.

MCP tools: `get_app_state` and `act` (macOS accessibility, background-first input, foreground retry and chains), `browser` (`apple_events` in the user's own browser, `extension` in the user's own Chrome, `devtools` in a separate Chrome profile) and `tutor` (a floating Tutor Pane and a click-through spotlight that guide the user through steps they perform themselves; it never clicks or types). mac-cu sends no screen, page or text content to a service other than the controlling agent; 3.0.0 removed the OpenAI `decide` tool and the `verify` argument.

OS security, System Settings, password and approval surfaces, focused secure text fields and credential sheets are refused before input. `tutor` may highlight a protected surface such as System Settings so the user can act there; it reads only roles, labels and frames there and never reads secure field or credential sheet values. Remote approval through the RemoteSudo broker is available only to an Apple-signed mac-cu build.

## Development and release

The top-level package is also its marketplace delivery directory; no `plugins/` mirror is needed. Keep manifest-relative resources together.

```sh
python3 scripts/validate_distribution.py
TMPDIR=/Volumes/InternalFast/tmp bash scripts/check.sh
python3 scripts/package_release.py --output dist
```

Native checks require a Mac with Xcode. Foreground UI checks run serially on an unlocked desktop under a parent watchdog ([native check safety](docs/native-check-safety.md)). Repository checks, a published catalog, installed/enabled Plugins, fresh-session tool descriptions and verified runtime behavior are separate evidence. See [release procedure](docs/releasing.md) and the [capability ledger](docs/capability-ledger.md).

## License

GNU General Public License v3.0 — see [LICENSE](LICENSE). Releases up to 2.3.0 were published under the MIT License, and copies obtained under those terms keep them. Original attribution and the [upstream MIT license](mac-computer-use/skills/mac-computer-use/LICENSE) are retained for the upstream portions; see [notices](NOTICE.md).
