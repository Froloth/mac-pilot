# Installation and migration

Register `Froloth/mac-pilot` from main and install `mac-computer-use@mac-pilot`, using the [README commands](../README.md#install). For a local checkout, use `codex plugin marketplace add "$PWD"` from this repository root and inspect the selected source before installing.

Previous `@oozoofrog-plugin` installations should be replaced by the corresponding `@mac-pilot` Plugin using the host's Plugin manager. Install one copy of the skill; do not leave duplicate active versions. A marketplace move alone does not remove existing installations or rewrite another account's configuration.

After installation, locate the installed package. Keep `mac-computer-use/` whole because setup reads `.claude-plugin/plugin.json` relative to the skill. Run:

```sh
python3 <INSTALLED_PACKAGE>/skills/mac-computer-use/scripts/setup.py --agent codex
# For Claude Code, use --agent claude.
```

The app remains at `~/Library/Application Support/mac-cu/mac-cu.app`, with its existing bundle ID and Keychain service. Setup preserves user allow lists and profiles. macOS can request app permissions or Keychain access when a signing identity changes; the user grants these through the native system UI. Do not reset permissions or copy the key into source files.

## Migrating to 3.0.0

`mac-computer-use` 3.0.0 removes everything that sent screens, pages or text to OpenAI: the `decide` MCP tool, the `verify` argument of `act` and `browser`, and the menu bar Settings window for OpenAI Decisions. mac-cu now exposes four tools (`get_app_state`, `act`, `browser`, `tutor`) and sends what it reads only to the agent that called it. Remove `decide` calls and `verify` arguments from prompts, hooks and rules; a `verify` argument is now ignored, and `decide` returns `Unknown tool decide.`

mac-cu does not delete the OpenAI API key that an earlier version saved in the Keychain. It is no longer used; delete it in Keychain Access if you like. `OPENAI_API_KEY` and `MAC_CU_DECISION_MODEL` in the agent's environment are no longer read. Rerun setup from the 3.0.0 package and start a fresh agent session.

## Migrating from 1.x to 2.0.0

`mac-computer-use` 2.0.0 is desktop only. The `simulator`, `device`, `webinspector` and `sensor_replay` MCP tools, the simulator menu bar items and LCD windows, and the `simulator-pilot` Plugin are removed. Uninstall `simulator-pilot@mac-pilot` with the host's Plugin manager and use [Froloth/GestureHub](https://github.com/Froloth/GestureHub) for Xcode Simulator and physical Apple device work (iPhone, iPad, Apple Watch, Apple TV, Vision Pro). Removing the Plugin does not delete simulator devices, runtimes or their data. Host hooks or rules that call `~/.local/bin/sim-pilot` must move to GestureHub's own commands before that binary is removed.

Rerun setup from the 2.0.0 or later package so the global app is rebuilt with the desktop tools, then start a fresh agent session and confirm `tools/list` shows `get_app_state`, `act`, `browser` and `tutor` (3.0.0 and later; 2.x also showed `decide`).

The local MCP app, enabled Plugin, installed skill path and fresh-session tool list are separate. Start a new chat after changing Plugins or MCP registration. Confirm the new installed skill path and the four-tool list.

After the installed app is replaced, an idle MCP stdio client must use the new executable for its next connection. The daemon must still verify the executable path of each peer. A restarted daemon starts new app approval sessions. Clients started with an older build that reports `mac-cu could not reach its daemon` need one fresh MCP connection to load this recovery behavior.

## Local delivery after development

The workspace user has given standing authorization to build and replace the global mac-cu app after completed implementation work, so they can verify it. Complete isolated source/UI checks first; this is a delivery step, not a substitute for those checks.

Use the canonical setup build/signing implementation and keep its manifest-relative resources. Prepare and verify a staged app before stopping the installed daemon, back up the previous bundle outside Git, preserve the existing bundle/signing identity, then replace the app and gracefully restart it. When MCP already points at the stable global executable, an app-only replacement need not rewrite agent registrations, Plugin caches or browser configuration. Keep user profiles, allow lists, permissions, Keychain entries, captures and simulator data intact.

Read back both the installed bundle version and the running daemon's MCP version, check existing permissions, and confirm the menu bar status item (version, sessions, permissions, modes, update guidance and Quit). Record the backup path and actual verification results. Local replacement does not imply a commit, push, marketplace release, updated Plugin cache or fresh-session skill exposure.
