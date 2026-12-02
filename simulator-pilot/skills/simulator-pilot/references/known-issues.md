# Known issues (Xcode 27.2, macOS 27)

Other sessions may use booted devices (`sim-pilot claims`): ask before shutdown, reboot or state change; shut down only what you booted. Check before repeating a failing command.

| Symptom | Action |
|---|---|
| Several simulators shut down together; report `XPC_EXIT_REASON_SIGTERM_TIMEOUT`, `coalitionName` `SimDevice.<UDID>` (`ls -t ~/Library/Logs/DiagnosticReports`) | Another session may have booted/shut them. Check `simctl list devices booted` before/after; ask the user, reboot. |
| SpringBoard crash loop after boot (`EXC_BREAKPOINT`, `BKSDisplayServicesStart`/`FBSDisplayMonitor _initWithDisplays`); launch error `FBSOpenApplicationServiceErrorDomain 5`; `devicectl device info displays --device <UDID>` = `No displays found` | Shut down; boot **one** device alone (fixed iPad Pro 13 M5; repeats on iPhone Duo 27.2). |
| Chained `simctl boot`: `NSPOSIXErrorDomain 22 Invalid argument` | One at a time; `simctl bootstatus` between. |
| mac-cu `verify`: `'str' object has no attribute 'to_dict'` | Drop `verify`; use screenshot/devicectl. |
| First `type` after keyboard language change misses | Resend (cause unknown). |
| `describe` stale after same-app screen change | `wait` for a new-screen element. |
