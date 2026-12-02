# Missing tools

| Case | Do |
|---|---|
| mac-cu absent | mac-computer-use `setup.py` (needs `swiftc`); restart agent. |
| Xcode < 27, input fails ("has no com.apple.coredevice.feature.remote.hid.digitizer") | `describe`/`wait`/`screenshot` work; input via Claude desktop iOS simulator tool, else the user. |
| Booting | `xcrun simctl bootstatus <UDID> -b`, retry. |
| `describe` misses front app | Check app runs, retry; else `screenshot` coordinates. |
| Screenshot only | `xcrun simctl io <UDID> screenshot ~/Documents/claude-outputs/simulator-pilot/<name>.png` |
| No `swiftc` | `xcode-select --install`. |
| `decide` unavailable | Show screenshot; user judges. |
