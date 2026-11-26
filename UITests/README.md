# UI flow tests

These flows exercise the Sieve app and its DNS settings. The recording script runs them on an iOS simulator.

| Flow | Coverage |
|---|---|
| `test01_Onboarding` | First launch downloads filter lists and shows the built DNS domain count. |
| `test02_Filters` | Enable StevenBlack and check its DNS domain count, validate a custom list URL, then add, download, and delete the list. |
| `test03_MyRules` | Save a DNS rule and verify it persists after relaunch. |
| `test04_Allowlist` | Validate a domain, verify normalization, then remove it. |
| `test05_DNSAndUpdate` | Update the DNS lists from the toolbar and check how the app handles an unavailable tunnel in the simulator. |
| `test06_DNSPermissionRetry` | Simulate VPN permission denial, then retry and verify the error clears. This uses a launch argument in Debug simulator builds. |

## Record the flows

```sh
scripts/record-flows.sh <simulator-udid> recordings
scripts/record-flows.sh <simulator-udid> recordings test04_Allowlist test06_DNSPermissionRetry
```

The script builds the `SieveFlows` scheme, erases the selected simulator before onboarding,
and saves an MP4 and log per flow. The default run executes all six flows in order. Individual
flows use the simulator's existing settings. Run from onboarding for a clean state, especially
after an interrupted test that may have left edits behind.

The simulator needs internet access to download DNS lists from their publishers. The script
enables Swift optimization and retains Debug features. Set
`XCODEBUILD_EXTRA="SWIFT_OPTIMIZATION_LEVEL=-Onone"` for an unoptimized build.
A real device is required to verify the system VPN permission prompt and DNS traffic through the tunnel.
