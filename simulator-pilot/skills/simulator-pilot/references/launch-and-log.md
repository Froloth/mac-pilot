# Launch and logs

Other apps: `--bundle <ID>` instead of `--scheme`. Quote scheme names.

| Scheme | Bundle ID |
|---|---|
| Inhouse(iTeam)-Debug | com.kakao.iPart.Talk |
| Sandbox(iTeam) | com.kakao.iPart.sandbox.Talk |
| Real | com.kakao.talk (confirm; `--allow-real`) |
| Alpha(iTeam) | com.kakao.iPart.alpha.Talk |
| Beta(CI) | com.kakao.iPart.beta.Talk |

```sh
sim-pilot schemes --udid <UDID> [--project-root <repo>]   # installed / built / needs_build; ask user if no scheme given
sim-pilot launch --udid <UDID> --scheme "Sandbox(iTeam)" [--build | --reinstall] [--project-root <repo>]
sim-pilot logs    --udid <UDID> --scheme "<s>" [--filter <w>] [--seconds N] [--debug]   # os_log/NSLog; app untouched
sim-pilot console --udid <UDID> --scheme "<s>" [--filter <w>] [--seconds N]             # +print/stdout/stderr; relaunches, exits at end
```
- Installed: relaunch. Else install DerivedData build; none: `./Scripts/build.sh <scheme>` (minutes; background). `--reinstall`: latest DerivedData build; `--build`: fresh build.
- Install/build needs `--project-root` (repo root with `Scripts/build.sh`; omit if cwd); only builds from this repo copy count. Build errors: project instructions.
- `--seconds` default 30; `0` = until stopped: not for agents. `--filter`: case-insensitive substring.
- Log while driving: `logs` in background, operate ([drive](drive.md)), read output. Report needed lines; mask tokens, phones, accounts.
