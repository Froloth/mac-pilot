# Mac Computer Use

Operate Mac desktop apps and desktop browser pages with the mac-cu MCP server for accessibility reads and input (get_app_state, act), browser DOM and JavaScript through apple_events, extension or devtools, and guided step-by-step coaching where the user performs each step (tutor). Use for Mac UI tasks without a better API or CLI, for showing the user where a setting or control is, or for mac-cu setup, modes, and multi-session queue coordination. 맥 앱·데스크톱 브라우저 조작, 화면 확인, 단계별 따라하기(tutor)와 다중 에이전트 세션 대기열·협조에 사용한다. Xcode Simulator and physical Apple device (iPhone, iPad, Apple Watch, Apple TV, Vision Pro) automation lives in Froloth/GestureHub.

Version 3.3.0 exposes four MCP tools: `get_app_state`, `act`, `browser` and `tutor`. The OpenAI `decide` tool and the `verify` argument of `act` and `browser` were removed in 3.0.0, so mac-cu sends no screen, page or text content to a service other than the controlling agent. Simulator, physical device, Web Inspector and sensor replay tools were removed; use [Froloth/GestureHub](https://github.com/Froloth/GestureHub) for Xcode Simulator and Apple device work.

See [skill and setup](skills/mac-computer-use/SKILL.md) and [installation](skills/mac-computer-use/README.md).

The source package preserves the supplied layout, author and MIT attribution. This directory is the installable package; there is no duplicate distribution mirror. Releases omit generated executables, caches, development evidence and private runtime state.
