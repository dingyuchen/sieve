# UI flow tests

End-to-end flows that drive Sieve, Safari and Safari's extension settings on a simulator,
check real blocking against a local test page (`Site/index.html`) and against real
websites, and screen-record each flow.

| Flow | What it does |
|---|---|
| `test01_Onboarding` | Erased device → first launch downloads and converts lists → enable all six extensions from Safari's page menu → grant Sieve Advanced → test page blocked |
| `test02_Filters` | Turn on EasyList and apply → add a custom list (URL validation) → its rule hides an element in Safari → swipe to delete it (built-in lists can't be deleted) |
| `test03_MyRules` | Rules for every layer (network, CSS, `:has-text()`, scriptlet) → Save → all five checks blocked in Safari |
| `test04_Allowlist` | Validate and add a domain → page unprotected → swipe to remove → protected again |
| `test05_SafariPopupToggle` | Sieve Advanced popup → turn off / back on for the site → the app's allowlist follows |
| `test06_DNSAndUpdate` | Manual update → DNS protection (in the Simulator: checks the error path, since packet tunnels can't run there) |
| `test07_DNSPermissionRetry` | Simulated VPN authorization denial → error above the off switch → successful retry turns on DNS protection and clears the error. Uses a launch argument in Debug simulator builds. |
| `realworld` | [adblock-tester.com](https://adblock-tester.com) score with Sieve, with Sieve off for the site, and back on; BBC News, CNN and Wikipedia still render; baseline with Sieve uninstalled |

The flows share one simulator and build on each other's state, so run them in order. They
live in their own `SieveFlows` scheme (not the app's `Sieve` scheme) because they need the
setup below; run them through the script rather than Product › Test.

## Record them

```sh
scripts/record-flows.sh <simulator-udid> recordings            # all flows
scripts/record-flows.sh <simulator-udid> recordings test03_MyRules realworld
```

The script builds, serves `Site/` on `http://localhost:8765`, reboots the simulator before
each flow (erases it before `test01`), records with `simctl io recordVideo`, and writes
`recordings/<flow>.mp4` plus a log. It reports build, simulator, test and movie timings
and exits non-zero if any flow fails. Set `SIEVE_TEST_PORT` to use a different port.

The script builds with Swift optimization enabled and retains Debug features for the
simulator-only tests. Set `XCODEBUILD_EXTRA="SWIFT_OPTIMIZATION_LEVEL=-Onone"` to record an
unoptimized build. Safari still compiles the real rules, so applying filters and editing
the allowlist can take minutes on a busy host.

## Simulator caveats

- **Use an iOS 26.x simulator.** On the iOS 27.0 runtime, `SFContentBlockerManager` can't
  reach `com.apple.SafariServices.ContentBlockerLoader` (launchd: "No such process"), so
  every blocker reload fails.
- **Real websites are driven from the host.** While XCUITest automation is attached, heavy
  ad-laden pages crash the Simulator's WebContent process inside JavaScriptCore; the same
  pages load fine without automation. So `realworld` opens pages with `simctl openurl`,
  reads results from screenshots with Vision (`scripts/ocr.swift`), and uses XCUITest
  (`RealWorldSteps`) only inside the Sieve app.
- Keep host load low: the first boot after an erase and several booted simulators can
  starve the Simulator enough that Safari's web processes fail to launch.
