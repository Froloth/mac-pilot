# Device Hub (`com.apple.dt.Devices`)

Xcode 27 app showing device screens, buttons, settings. Drive with mac-cu `get_app_state`/`act` in background (mac-cu ≥1.17.1; older reads "no window"). No window: `open -b com.apple.dt.Devices` (fronts once; `-g` opens none). Numbers change per call: find by `desc`.

- List `Row`: click selects. `Button desc="Start"` boots (ask user first).
- `Home`, `Screenshot` (Desktop PNG), `Record`→`Stop` (Desktop MP4), `Rotate Right` (90° steps; end with mac-cu `rotate portrait`), foldable `Closed`/`Partially Open`(130°)/`Open`. Check: `devicectl device info displays --device <UDID>` or mac-cu `hinge`.
- Switches: `click`. Sliders: `perform Increment/Decrement`. Verify: `devicectl device info appearance`.
- Not drivable: popups `Appearance`, `Color Filter`, `Location`, `Output`, `Input`; `More Actions`; menu `Device`/`Controls`. Use `devicectl device settings appearance`, `simulate location|biometrics`, `process sendMemoryWarning`, mac-cu `button`.
- Screenshot names hold U+202F before `PM`: glob `*`. Crown without window: mac-cu `crown`.
