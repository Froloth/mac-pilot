# mac-cu operations (index)

Read ONE file for the task. Setup and approval first: [setup.md](setup.md).

| Task | File |
| --- | --- |
| Desktop apps: `get_app_state`, `act`, foreground/chain, menu-bar apps | [apps.md](apps.md) |
| Web pages: `browser` engines, login/cookies | [browser.md](browser.md) |
| `decide`, `verify`, OpenAI key/privacy | [verify-decide.md](verify-decide.md) |
| Install, permissions, modes, several agents, errors | [setup.md](setup.md) |

Xcode Simulator and physical Apple device (iPhone, iPad, Apple Watch, Apple TV, Vision Pro) work is out of scope: use `Froloth/GestureHub`. mac-cu hands such targets off: it starts GestureHub (`open` in the background with `--menubar`) and refuses with a read-only `gesturehub` `next_call`. `MAC_CU_NO_GESTUREHUB_LAUNCH=1` turns the launch off.
