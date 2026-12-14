# Development and releases

The canonical `mac-computer-use/` package lives at the repository root and is delivered without a duplicate mirror. Update both host manifests together, matching marketplace versions and README.md, and record user-visible changes in CHANGELOG.md.

```sh
python3 scripts/validate_distribution.py
TMPDIR=/Volumes/InternalFast/tmp bash scripts/check.sh
```

`check.sh` validates the distribution, runs the native build unit tests, compiles mac-cu and probes MCP `initialize` and `tools/list` in process (exactly `get_app_state`, `act`, `browser`, `tutor`, with no `verify` argument; no daemon socket), runs the security broker, browser safety, app matching, GestureHub route, coordination, tutor and setup self-checks, then the bounded status item check. Compiled checks run with `HOME` redirected into the scratch directory. The status item check uses the real desktop: run it on an unlocked, awake desktop with no system alert in front.

Follow [native check safety](native-check-safety.md) before launching test apps or previews. The shared native runners preserve the permission helper, prove rejected/inherited routes before opening the UI, and enforce parent deadlines and exact executable instance limits. A preview must keep its parent watchdog running; its default lifetime is 30 minutes.

After reviewing and committing main:

```sh
python3 scripts/package_release.py --output dist
```

The packager reads only Git-tracked files under the package directory and rejects runtime/user-state paths. It emits the package zip archive, SHA256SUMS and release.json with the source commit and package versions. Do not add ignored local development data to the index.

Push main and a reviewed project tag, publish the generated assets, then read back remote main, catalog entries, tag and release asset hashes. Source archive verification does not establish installed/enabled status, fresh-session skill exposure or native app behavior.
