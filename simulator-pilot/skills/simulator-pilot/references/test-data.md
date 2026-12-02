# Test data and device simulation

**Photos:** `sim-pilot photos --udid <UDID> [--count 10] [--width 320] [--height 320] [--seed <w>] [--grayscale] [--blur 1-10]` (picsum.photos → `simctl addmedia`; `--seed` repeatable). >100: confirm, add `--yes`; max 2000. No delete: only `erase` (wipes all; confirm).

| simctl item | Command |
|---|---|
| Location | `xcrun simctl location <UDID> set 37.3947,127.1112` / `clear` |
| Grant | `xcrun simctl privacy <UDID> grant photos\|camera\|microphone\|location\|contacts <bundle>` |
| Reset (confirm) | `xcrun simctl privacy <UDID> reset all <bundle>` |
| Push | payload in `~/Documents/claude-outputs/simulator-pilot/`; `xcrun simctl push <UDID> <bundle> <file>` |
| Appearance / size | `xcrun simctl ui <UDID> appearance dark\|light`; `content_size extra-large` (default `large`) |
| Status bar | `xcrun simctl status_bar <UDID> override --time 9:41 --batteryLevel 100 --cellularBars 4` / `clear` |
| URL | `xcrun simctl openurl <UDID> "kakaotalk://..."` |
| Clipboard | mac-cu `paste` |

**devicectl** (Xcode 27+; append `--device <UDID>`). Run `sim-pilot caps --udid <UDID>` first: `-` fails `CoreDeviceError 1001 not supported`.

| Item | Command |
|---|---|
| Face ID | `settings biometrics --enable\|--disable`; `simulate biometrics --success\|--failure` (enrolled, after app asks) |
| Location route | `simulate location route --route-file <f>` / `simulate location clear` |
| Status bar | `simulate statusBar preset screenshot\|low-battery\|no-service\|charging` / `clear` |
| Rotate / record | `orientation set p\|ll\|lr\|pu`; `capture screen-record --destination <f>.mp4 --duration <s>` |
| Memory warning | pid = column 1 of `xcrun simctl spawn <UDID> launchctl list \| grep UIKitApplication:<bundle>`; `process sendMemoryWarning --pid <pid>` |
| Accessibility | `settings appearance --reduce-motion on\|off`, `--increase-contrast`, `--reduce-transparency`, `--text-size`; `info appearance`; `settings voiceover --enable\|--disable`; `info voiceover` |
| Shake | `xcrun simctl spawn <UDID> notifyutil -p com.apple.UIKit.SimulatorShake` |
| Darwin notify | `notifyutil -g <name>` / `-s <name> <value>`: read original first, restore after |
| Root cert | `xcrun simctl keychain <UDID> add-root-cert <pem>`: no removal except `keychain reset`; ask first |
| Keychain reset | `xcrun simctl keychain <UDID> reset`: wipes all app keychain items; **confirm first** |

Route JSON: `{"mode":"interval","interval":1.0,"speed":20.0,"waypoints":[{"latitude":37.3947,"longitude":127.1112},{"latitude":37.4000,"longitude":127.1080}]}`

Read accessibility state before reproducing; restore every changed setting (Face ID, rotation, accessibility, VoiceOver, status bar) afterwards. `settings reset` wipes the device: confirm. Keyboard language: mac-computer-use `simulator.md`.

**iPhone Duo:** biometrics = Touch ID. `capture screenshot|screen-record` need `--display-unique-id` (else "Cannot choose between 2 displays"): `uniqueId` of the `active: true` screen in `info displays`; off screen = black. `orientation set` is a no-op reporting success: use mac-cu `rotate`/`hinge`; read `currentOrientation` in `info displays`. Other items match iPhone 17.

**Sensor timelines:** test app embeds `MacPilotSensorReplay` (Embed & Sign). `sensor_replay` `platform:"simulator"`, booted UDID, `app` bundle ID, absolute `fixture` path (v1): mic, camera, motion, location, workout. Refused if another session claimed the device; unclaimed gets an automatic use record. Format: mac-computer-use `references/sensor-replay.md`.
