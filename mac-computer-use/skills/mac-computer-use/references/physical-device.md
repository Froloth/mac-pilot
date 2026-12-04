# Physical iPhone, iPad and Apple Watch

`device` operates physical iPhones, iPads and paired Apple Watches. App UI automation uses the locally signed **MacPilot Runner** over XCTest (`XCUIApplication`: `xctestStart` … `xctestStop`); `screenshot` captures one still frame over CoreDevice without live screen sharing. No Accessibility or Screen Recording permission needed; the Mac's pointer, keyboard and front window are untouched. Simulators: [simulator.md](simulator.md). USB-device web views: [webinspector.md](webinspector.md).

**Never open or use Xcode Device Hub for physical devices.** Live Device Hub sharing (`avconferenced`) sets `UIScreen.isCaptured` and blanks hardware camera buffers (`Y=0, UV=128`); XCTest plus one-frame screenshots keep live camera input.

## Runner preparation
Paired, unlocked device with Developer Mode. First UI test after a reboot shows **Enable UI Automation** on the device (Touch ID/Face ID/passcode, or **Settings > Developer > Enable UI Automation**). iPhone/iPad over USB or paired on the same network, or Apple Watch selected in Xcode. Needs Xcode and a local development signing identity with a provisioning profile valid for the device. From the skill directory, once; keep the output directory for later sessions:

```sh
python3 scripts/physical-xctest/prepare.py --platform iOS --output "/path/to/build" --team "$DEVELOPMENT_TEAM"
```

Apple Watch: `--platform watchOS`. Registrations: `physical-xctest.json` (iOS/iPadOS, `TARGETED_DEVICE_FAMILY = "1,2"`), `watch-xctest.json` (watchOS). iPhone/iPad over USB: authenticated USB loopback over `usbmuxd`, portrait and landscape. Watch, and iPhone/iPad on the network: authenticated commands in the runner's data container over the paired CoreDevice file service (slower per command). A registration from before network support refuses network XCTest; run `prepare.py --platform iOS` again. Every command checks lock state through CoreDevice. First `xctestStart` runs `xcodebuild test-without-building` to install/launch **MacPilot Runner**. Rebuild after changing Xcode, adding a device to the team provisioning profile, or updating the runner.

Flow on one MCP connection (`DEVICE_UUID` from `device list`; poll `xctestStatus` until `ready`):

```jsonl
{"action":"allow","device":"DEVICE_UUID"}
{"action":"xctestStart","device":"DEVICE_UUID","app":"BUNDLE_ID"}
{"action":"xctestStatus","device":"DEVICE_UUID"}
{"action":"xctestActivate","device":"DEVICE_UUID"}
{"action":"xctestDescribe","device":"DEVICE_UUID"}
{"action":"xctestStop","device":"DEVICE_UUID"}
{"action":"release"}
```

Omit `app` for transport checks (`xctestPing`). Only `xctestActivate` launches/fronts the app. `xctestDescribe`: bounded tree (`depth`, `type`, `identifier`, `label`, `enabled`, `value`). `xctestWait`/`xctestTap`/`xctestType` take an exact accessibility identifier in `target` or exact label in `label`. After input, confirm with `xctestWait`, `xctestDescribe` or `screenshot`; stop the session if delivery is uncertain. Runner expires after 120 s idle or 15 min total.

## Platform scope
- **iPad:** `list`, `allow`, `release`, `screenshot` (portrait/landscape), XCTest (USB or network), [sensor replay](sensor-replay.md). Raw CoreDevice HID coordinate/key/button actions are refused: use XCTest element actions.
- **iPhone:** `list`, `allow`, `release`, XCTest (USB or network), [sensor replay](sensor-replay.md), portrait `screenshot` (a phone lying flat counts by its last upright orientation), and CoreDevice HID `tap`, `swipe`, `key`, `type`, `button` (USB or paired same-network Wi-Fi).
- **Apple Watch:** `list`, `allow`, `release`, watchOS XCTest, [sensor replay](sensor-replay.md), `screenshot`, `tap`, `swipe` in the returned image's point coordinates. Wake the watch if a capture is black. No hardware keyboard, iPhone buttons or Digital Crown HID.

## Actions
| Action | Parameters | Effect |
| --- | --- | --- |
| `list` | | Devices known to Xcode: state, transport (USB/network), OS, allowed. Adds a line when the in-process CoreDevice path is off. |
| `allow` | `device` | Allow by UUID only (never name) for this connection; allowing another ends the previous session. |
| `release` | | Withdraw permission; end device/XCTest sessions of this connection. |
| `screenshot` | `device` | One JPEG frame (iPad portrait/landscape; iPhone portrait; Watch upright). Works while locked. |
| `xctestStart` | `device`, `app`? | Start the runner on the allowed iPhone/iPad (USB or network) or paired Watch. |
| `xctestStatus` | `device` | `starting` or `ready` after authenticated handshake. |
| `xctestPing` | `device` | Round trip, no target app. |
| `xctestActivate` | `device` | Launch/front the bound `app`. |
| `xctestDescribe` | `device` | Foreground app snapshot. |
| `xctestWait` | `device`, `target`\|`label`, `seconds`? | Wait for a match (0–10, default 3). |
| `xctestTap` | `device`, `target`\|`label` | `XCUIElement.tap()` on the one hittable match. |
| `xctestType` | `device`, `target`\|`label`, `text` | Focus the unique plain text field; `typeText` ≤200 chars. |
| `xctestStop` | `device` | Stop session; wait for runner exit. |
| `tap` | `device`,`x`,`y`,`seconds`? | Portrait iPhone/Watch HID touch (0.02–10 s, default 0.05). |
| `swipe` | `device`,`x`,`y`,`to_x`,`to_y`,`seconds`? | Portrait iPhone/Watch HID drag (default 0.3). |
| `key` | `device`,`key` | Portrait iPhone US-layout key/chord (`return`, `delete`, `tab`, `space`, `escape`, arrows, `cmd+a`…). |
| `type` | `device`,`text` | Portrait iPhone US-layout keys, ≤200 chars. |
| `button` | `device`,`button`,`seconds`? | Portrait iPhone `home`, `lock` (`side`), `volumeUp`, `volumeDown`. |

## Refusals
- Device not allowed, or a name instead of an identifier: refused.
- Input and XCTest are refused while a passcode is required. The user unlocks; mac-cu never enters a passcode.
- iPhone coordinate HID needs portrait. `key`/`type` send US-layout codes: for non-US text or landscape apps use `xctestType`.
- CoreDevice is linked weakly and checked once per process. If Xcode differs or is absent, screenshots and lock checks fall back to slower `devicectl`, and `list` says why.
