# Mac Pilot

Mac desktop automation and iOS Simulator workflows for Codex and Claude Code. This independent repository owns the `mac-computer-use` and `simulator-pilot` packages.

English | [한국어](README.ko.md)

## Install

```sh
codex plugin marketplace add Froloth/mac-pilot --ref main
codex plugin add mac-computer-use@mac-pilot
codex plugin add simulator-pilot@mac-pilot
codex plugin list --json
```

For Claude Code:

```text
/plugin marketplace add Froloth/mac-pilot
/plugin install mac-computer-use@mac-pilot
/plugin install simulator-pilot@mac-pilot
```

Installing the Plugin alone does not register mac-cu MCP. Follow [installation and migration](docs/installation.md), run setup from the installed **complete package**, grant the relevant macOS permissions and start a fresh agent session. Existing Keychain items, application permissions, captures, profiles and simulator data are preserved.

## Packages

| Package | Version | Scope |
| --- | --- | --- |
| [Mac Computer Use](mac-computer-use/skills/mac-computer-use/SKILL.md) | 1.40.0 | Mac apps, browsers, web views, native simulator screen controls, physical device XCTest UI automation / input and sensor timeline replay |

`mac-computer-use`: Operate Mac apps, browser pages, iOS web views, and physical iPhones, iPads and Apple Watch with the mac-cu MCP server. Use for desktop UI tasks without a better API or CLI, web view inspection, XCTest UI automation, input and screenshots on connected iPhones, iPads or paired Apple Watch, or mac-cu setup, modes and simulator preparation. Route iOS Simulator app launch, logs, test data and change verification through simulator-pilot.

`simulator-pilot`: Use for iOS Simulator app launch, logs, screen interaction, test data and change verification. Use mac-computer-use for screen controls; follow the project build instructions for compilation. Excludes Mac desktop/browser/web view tasks and account signup.







## Development and release

Each top-level package is also its marketplace delivery directory; no `plugins/` mirror is needed. Keep manifest-relative resources together.

```sh
python3 scripts/validate_distribution.py
bash scripts/check.sh
python3 scripts/package_release.py --output dist
```


Project-specific app schemes in Simulator Pilot must be adapted to the target project.

## License

MIT License — see [LICENSE](LICENSE). Original attribution and the [upstream MIT license](mac-computer-use/skills/mac-computer-use/LICENSE) are retained; see [notices](NOTICE.md).
