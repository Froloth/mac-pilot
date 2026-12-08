# Mac Computer Use

Operate Mac desktop apps and desktop browser pages with the mac-cu MCP server: accessibility reads and input (get_app_state, act), browser DOM and JavaScript through apple_events, extension or devtools, opt-in OpenAI decide/verify, and guided step-by-step coaching where the user performs each step (tutor). Use for Mac UI tasks without a better API or CLI, for showing the user where a setting or control is, or for mac-cu setup and modes. Xcode Simulator and physical Apple device (iPhone, iPad, Apple Watch, Apple TV, Vision Pro) automation lives in Froloth/GestureHub.

Version 2.1.0 exposes five MCP tools: `get_app_state`, `act`, `browser`, `decide` and `tutor`. Simulator, physical device, Web Inspector and sensor replay tools were removed; use [Froloth/GestureHub](https://github.com/Froloth/GestureHub) for Xcode Simulator and Apple device work.

See [skill and setup](skills/mac-computer-use/SKILL.md) and [installation](skills/mac-computer-use/README.md).

The source package preserves the supplied layout, author and MIT attribution. This directory is the installable package; there is no duplicate distribution mirror. Releases omit generated executables, caches, development evidence and private runtime state.
