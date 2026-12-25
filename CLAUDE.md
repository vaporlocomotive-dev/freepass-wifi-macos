# freepass-wifi-macos

macOS agent that sends the KT_starbucks captive portal consent request on each join, so the portal window never appears. One Swift file, built by the Homebrew formula in `freepass-wifi/freepass-wifi` and run by `brew services`.

## Layout

- `Sources/freepass-wifi.swift`: the whole program. CLI (`on`, `off`, `status`, hidden `run`), stage watcher, HTTP client, portal flow.
- `Tests/main.swift`: offline unit tests for URL/header guards, HTTP framing, portal parsing, consent result, and service status.
- `README.md`: macOS behavior, log, update and uninstall, in Korean. Install and the terms each request agrees to live in the `freepass-wifi` README.
- `docs/teardown.md`: portal and macOS analysis in Korean.
- `CHANGELOG.md`: user-facing changes in polite Korean (합니다체), `## Unreleased` on top, then one section per version.
- `CONTRIBUTING.md`: the check and the rules below, in Korean for contributors. Change both together.
- The formula and the rules every OS version shares live in `freepass-wifi/freepass-wifi` (`Formula/freepass-wifi.rb`, its `CONTRIBUTING.md`). That repo is the tap.

## Check before each commit

```
swiftc -O -swift-version 5 -module-name FreepassWifi -o "$TMPDIR/freepass-wifi" Sources/freepass-wifi.swift
"$TMPDIR/freepass-wifi" --help
cat Sources/freepass-wifi.swift Tests/main.swift | swiftc -O -swift-version 5 -DTESTING -module-name FreepassWifiTests -o "$TMPDIR/freepass-wifi-tests" -
"$TMPDIR/freepass-wifi-tests"
```

Offline logic is tested by `Tests/main.swift`. The live portal flow can only be verified at a store; the service logs to `$(brew --prefix)/var/log/freepass-wifi.log`.
Do not run `freepass-wifi on` or `off` while developing: they restart or stop the installed service. `status` is read-only.

## Release

Rename `## Unreleased` in `CHANGELOG.md` to `## X.Y.Z`, add an empty `## Unreleased` above it, and commit. Then tag `vX.Y.Z` on main and push the tag. `.github/workflows/release.yml` checks that the section exists and is not blank and computes the tag archive `url` and `sha256` without touching the tap, builds bottles against a locally patched formula on macOS 15 (arm64 and Intel), merges the bottle block locally, creates or updates this repo's GitHub release with those bottles, and then commits `url`, `sha256`, and the `bottle do` block to the tap's `main` together. It writes to the tap with the organization's GitHub App: variable `TAP_APP_CLIENT_ID` and secret `TAP_APP_PRIVATE_KEY` here. To bottle an existing tag, run the workflow by hand with that tag.

## Rules

- Requests match the browser's: header order, cookies, form encoding, HTTP/1.1. Which of these the portal checks is unknown.
- Bind DNS lookup and TCP connections to the Wi-Fi interface (`DNSServiceGetAddrInfo` + `IP_BOUND_IF`). Never call `CNMarkPortalOffline`. On failure, open the portal in the browser.
- Data is only POSTed under `first.wifi.olleh.com/starbucks/`.
- Act only when the stage is `ThirdPartyApp`; that already limits the agent to the claimed SSIDs.
- Handle only what the documented portal flow needs. No general-purpose URL or HTTP features.
- Add a category (enum case, error case, outcome) only where handling differs.
- Output is English system messages only: state, result, error. `on`, `off` and `status` print the resulting state; failures print `error: ...` to stderr. Explanations and terms go in the `freepass-wifi` README.
- Logged URLs mask `ID`, `ip`, `mac` and `ap_mac`.
- A change a user would notice adds a line for that user under `## Unreleased` in `CHANGELOG.md`, in the same commit: what changed, and "전에는 …" when the old behavior helps.
