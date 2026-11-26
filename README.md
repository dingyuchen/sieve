# Sieve: an ad blocker for iOS with no server

Sieve blocks ads and trackers on iOS the same way AdGuard for iOS does. It downloads filter lists directly from the people who publish them and converts them on the device. It needs **no backend**.

| Layer | iOS mechanism | Covers |
|---|---|---|
| **Content blockers** (×5) | Safari Content Blocker extensions (`WKContentRuleList` JSON) | Network + CSS blocking in Safari / `SFSafariViewController` |
| **Sieve Advanced** | Safari Web Extension + native messaging | Scriptlets (e.g. YouTube), CSS injection, procedural cosmetics (`:has-text`, `:upward`, `:xpath`…), collapsing the empty space left by blocked ads |
| **DNS protection** | `NEPacketTunnelProvider` (DNS-only split tunnel) | Ad/tracker domains in **all apps** |

## Architecture

```
 Filter list publishers (EasyList, AdGuard, uBO, …)
            │  HTTPS, direct, daily (BGAppRefreshTask) or on demand
            ▼
 ┌──────────────── Sieve.app ────────────────┐
 │ SyncEngine: one loop, state from disk     │
 │   download lists (conditional GET)        │
 │   build if the inputs' fingerprint changed│  Packages/SieveKit (pure Swift, unit tested on macOS)
 │     FilterPipeline → 5 JSON shards,       │
 │       advanced.json; DNSBlocklistBuilder →│
 │       dns.bin; build.json written last    │
 │   reconcile: reload shards Safari owes    │
 │     (roll back to the last accepted shard │
 │      if Safari rejects new rules)         │
 └──────────────────┬────────────────────────┘
                    ▼   App Group container (settings.json, lists/, downloads.json, shards/, advanced.json,
                        dns.bin, build.json, served/, safari.json, good/)
   ┌────────────────┼──────────────────────┬──────────────────────────────┐
   ▼                ▼                      ▼                              ▼
 Blocker×5        Sieve Advanced          Packet tunnel                  Darwin notifications
 shard + user     content.js ⇄ background  198.18.0.2:53 only;            settings / dns-list changed
 allowlist merged  ⇄ native handler        blocked → 0.0.0.0 / ::,
 at load time;    (AdvancedRuleIndex;      others → DoH (1.1.1.1 …)
 records served/   popup toggle reconciles)
```

### Key design decisions

- **One parser, several compilers.** `RuleParser` reads AdGuard, uBlock Origin and Adblock Plus syntax into a typed intermediate representation (IR). Each target takes only the part of the IR it can express:
  - **Safari:** network rules and simple CSS hiding.
  - **Web Extension:** scriptlets, CSS injection and procedural selectors.
  - **DNS:** `||domain^` rules, hosts files and plain domain lists.
- **Shards split by category.** Each Safari content blocker holds at most 150k rules, so the five blockers each take one category: Ads, Privacy, Social, Annoyances and Custom.
  - Safari evaluates each blocker on its own, so **exceptions from every list are copied into every shard**.
  - Rule order within a shard matters, because `ignore-previous-rules` only cancels rules listed before it. The order is: blocks → network exceptions → cosmetic → `$elemhide` exceptions → `$important` → `$document` allowlists.
- **The allowlist is merged when a blocker loads.** Each content blocker extension appends the user's allowlist to its pre-converted shard when Safari asks for it. Turning a site on or off therefore only needs a Safari reload, never a re-conversion. The Web Extension's toolbar popup saves the allowlist and reconciles the blockers itself.
- **Owed work is computed, never stored.** `settings.json` holds only what the user chose (lists, rules, allowlist, DNS). Everything else is derived and written by one process each:
  - The app writes downloaded lists with `downloads.json` (hash, ETag, errors), the build outputs, and `build.json` last. `build.json` holds a fingerprint of the inputs (enabled lists, their text hashes, user rules, a compiler version), so a build interrupted at any point is simply redone: its fingerprint never got written.
  - Each blocker extension records in `served/<shard>.json` what it handed Safari: a counter, the shard's hash and the allowlist it merged in.
  - `safari.json` records what Safari loaded per blocker. A reload counts only if the served counter moved by exactly one, so overlapping reloads from the app and the Safari popup are never mistaken for success; the blocker just stays owed and a later pass reloads it.
  - A blocker is owed when its shard file or the current allowlist differs from what Safari loaded. The app's `SyncEngine` and the popup run the same `Reconciler` over that comparison, so a crash, suspension or edit mid-pass needs no special recovery. No file lock is held across a Safari reload: iOS kills suspended apps that hold locks in the shared container.
- **Rejected rules roll back to the last accepted ones.** After every confirmed load the app keeps a copy of the shard in `good/`. If WebKit refuses to compile a new shard, the app puts the good copy back and reloads it; the rejection is shown until the next build. Without a good copy the new file stays: rules are never emptied because a reload failed. Its rejection is recorded in `safari.json`, so the same rules aren't reloaded again (WebKit would reject them again) until a new build or an allowlist change.
- **Rule budget.** Cosmetic selectors are grouped about 250 per rule. Selectors that are obviously malformed are dropped first, because WebKit discards a whole grouped rule if any one selector in it is invalid.
- **DNS lookups fit within the extension memory limit.** Blocked domains are stored as sorted 64-bit FNV-1a hashes in a memory-mapped file: 1M domains take about 8 MB. A lookup checks the name and each parent domain (`a.b.ads.com` → `b.ads.com` → `ads.com`).
- **Blocked elements are collapsed.** A content blocker or the DNS tunnel stops the request, but the `<img>` or `<iframe>` keeps its size. `collapse.js` hides these elements, plus up to three wrappers that hold nothing else, so a blocked ad leaves no gap. It relies on how WebKit marks a blocked load:
  - A blocked image fires `error` and never gets a Resource Timing entry, while a 404 does, so ordinary broken images stay visible. Once a page fills its 250-entry timing buffer, a 404 gets no entry either, so images are left alone from then on. An image that fails at the network level (offline, DNS failure) is treated like a blocked one.
  - A blocked frame never fires `load` and stays on a readable `about:blank`, while a frame that loaded cross-origin throws. Frames are judged at window load, or 3 s after they are added later; lazy frames are judged only once they are on screen. A frame that loads after being collapsed is shown again.
  - Empty ad placeholders are collapsed too. Sites reserve room for an ad (a `min-height`, so the page doesn't jump), and when the ad's script is blocked nothing fills it. Only elements marked as ad slots count (an `ad`/`ads`/`advert…` id or class token, `div-gpt-ad…`, `data-ad-*`, or a `data-*` attribute set to `ads`), and only when they are still empty 3 s after page load. An "Advertisement" label counts as empty only inside reserved space (less than half the slot's height). Links, images, frames and media are never placeholders, and one still loading counts as content.
  - Nothing is collapsed on allowlisted sites, or when the native rules can't be read. This needs Sieve Advanced to be turned on.
- **Raw JavaScript rules are trusted only from the user.** `#%#` rules from downloaded lists are skipped. Scriptlets come from a fixed built-in library (`scriptlets.js`).

## Repository layout

```
Packages/SieveKit/
  Sources/FilterKit/      Rule IR, parser, Safari converter, advanced-rule index, DNS list + packet code
  Sources/SieveShared/    App Group files and stores, settings, filter catalog, download/build/publish,
                          sync engine and reconciler, blocker merger
  Sources/sievectl/       macOS CLI: convert real lists and validate them with WebKit
  Tests/                  XCTest suites (incl. compiling output with WKContentRuleListStore)
App/                      SwiftUI app (Protection, Filters, My Rules, Allowlist)
Extensions/ContentBlocker Shared handler for the 5 content blocker targets
Extensions/WebExtension   Native handler + Resources/ (manifest, content/background/popup JS)
Extensions/PacketTunnel   DNS filtering tunnel
WebExtensionTests/        Node + jsdom tests for scriptlets.js, procedural.js and collapse.js
Benchmarks/               sievebench: times downloading and compiling the lists (run on every PR)
project.yml               XcodeGen spec (the .xcodeproj is generated, not committed)
```

## Building

Requirements: Xcode 16 or later, iOS 17 or later, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
xcodegen generate
open Sieve.xcodeproj
```

**To run on a device**, edit two settings at the top of `project.yml`:

- `SIEVE_BUNDLE_ID`: a bundle ID you own.
- `SIEVE_APP_GROUP`: `group.` followed by that bundle ID.

Then set `DEVELOPMENT_TEAM` and run `xcodegen generate` again. All 8 targets take their bundle IDs, App Group and Info.plist keys from these two settings.

**The DNS tunnel needs the Network Extension capability.** Packet tunnels don't run in the Simulator. On a device, they need a provisioning profile with the `packet-tunnel-provider` entitlement.

**After installing**, open Sieve once so it downloads and converts the lists. Then go to **Settings → Apps → Safari → Extensions**:

- Turn on all five "Sieve …" blockers.
- Turn on "Sieve Advanced" and choose *Allow → All Websites*.

## Installing an ad hoc build on a device

An ad hoc build (Xcode calls it **Release Testing**) installs on registered devices without TestFlight or the App Store. You can register up to 100 devices of each type per membership year.

### Builds from GitHub Releases

Each push of a local build to the `release` branch publishes `Sieve.ipa` and its SHA-256 checksum to a separate [GitHub release](https://github.com/dingyuchen/sieve/releases). Download the IPA and follow [the installation steps](#4-install) on a device included in the provisioning profiles.

To publish from your Mac, install XcodeGen, sign in to your Apple Developer team in Xcode, and [register the devices](#1-register-the-device) you want to support. Commit the [signing settings](#2-set-your-identifiers) in `project.yml` to `main`. From the repository, run:

```sh
bash scripts/publish-adhoc.sh
```

The script uses the Team ID, bundle ID, and App Group from `origin/main` to archive and sign in a temporary worktree. It creates or advances `release` with the IPA, checksum, and source commit SHA. GitHub Actions verifies the checksum and tags the release commit. Apple signing credentials stay on your Mac.

Keep `release` out of `main`. Each IPA contributes to the repository's Git history, and GitHub limits individual Git files to 100 MiB.

### Local builds

**You need:**

- A paid Apple Developer Program membership. Free accounts can't create ad hoc profiles or use the Network Extension capability that DNS protection needs.
- Xcode, signed in to that account (**Xcode → Settings → Accounts**).
- The UDID of each device you want to install on.

### 1. Register the device

1. Get the UDID. Connect the device to your Mac, select it in Finder, and click the text under its name until the UDID appears. You can also find it in **Xcode → Window → Devices and Simulators** under *Identifier*.
2. Add the UDID at [developer.apple.com → Devices](https://developer.apple.com/account/resources/devices/list). Running a debug build on the device from Xcode once also registers it.

### 2. Set your identifiers

Edit the settings at the top of `project.yml`, then run `xcodegen generate`:

```yaml
SIEVE_BUNDLE_ID: com.yourname.sieve
SIEVE_APP_GROUP: group.com.yourname.sieve
DEVELOPMENT_TEAM: ABCDE12345   # your Team ID, from Membership details
```

With automatic signing, Xcode creates the App IDs, the App Group and the capabilities the first time you archive. If you manage signing manually, create these App IDs yourself:

| Target | Bundle ID | Capabilities |
|---|---|---|
| Sieve (app) | `SIEVE_BUNDLE_ID` | App Groups, Network Extensions |
| Blocker ×5 | `….blocker.general` / `.privacy` / `.social` / `.annoyances` / `.custom` | App Groups |
| SieveWebExtension | `….webextension` | App Groups |
| SievePacketTunnel | `….tunnel` | App Groups, Network Extensions |

All eight targets must belong to the same App Group (`SIEVE_APP_GROUP`).

### 3. Archive and export

**In Xcode:**

1. Choose the **Any iOS Device (arm64)** destination.
2. Choose **Product → Archive**.
3. In the Organizer, click **Distribute App**, then **Release Testing**, then **Export**.

The export folder contains `Sieve.ipa`.

**From the command line** (works in zsh, bash and fish; replace `ABCDE12345` with your Team ID):

```sh
mkdir -p build
xcodebuild archive -project Sieve.xcodeproj -scheme Sieve -configuration Release \
  -destination 'generic/platform=iOS' -archivePath build/Sieve.xcarchive \
  -allowProvisioningUpdates

plutil -create xml1 build/ExportOptions.plist
plutil -insert method -string release-testing build/ExportOptions.plist
plutil -insert signingStyle -string automatic build/ExportOptions.plist
plutil -insert teamID -string ABCDE12345 build/ExportOptions.plist
plutil -insert thinning -string '<none>' build/ExportOptions.plist

xcodebuild -exportArchive -archivePath build/Sieve.xcarchive -exportPath build/adhoc \
  -exportOptionsPlist build/ExportOptions.plist -allowProvisioningUpdates
```

`-allowProvisioningUpdates` lets Xcode create or refresh the ad hoc provisioning profile so it includes every registered device. On Xcode versions before 15.3, use `ad-hoc` instead of `release-testing` as the method.

### 4. Install

Ad hoc builds don't need Developer Mode turned on. Use any of these methods:

- **Finder:** connect the device and drag `build/adhoc/Sieve.ipa` onto it in the Finder window.
- **Apple Configurator:** select the device, then choose **Add → Apps** and pick the `.ipa`.
- **Command line:** `devicectl` installs `.app` bundles, so unzip the `.ipa` first:
  ```sh
  unzip -q -o build/adhoc/Sieve.ipa -d build/adhoc/unzipped
  xcrun devicectl device install app --device "<device name or UDID>" build/adhoc/unzipped/Payload/Sieve.app
  ```
- **Over the air:** in the export dialog, check *Include manifest for over-the-air installation*. Host the `.ipa` and the `manifest.plist` it generates over HTTPS. Then open `itms-services://?action=download-manifest&url=https://your.host/manifest.plist` in Safari on the device.

### 5. First launch

1. Open the app once so it downloads and converts the filter lists.
2. Turn on the blockers and Sieve Advanced, as described under [Building](#building).
3. When you turn on DNS protection, iOS asks to add a VPN configuration. Tap **Allow**.

### Troubleshooting

| Symptom | Fix |
|---|---|
| "Unable to install" or "integrity could not be verified" | The device isn't in the ad hoc profile. Register its UDID, export again with `-allowProvisioningUpdates`, then reinstall. |
| The app stops opening after a year | Ad hoc profiles expire after 12 months. Archive, export and install again. |
| Blockers show 0 rules, or Sieve Advanced does nothing | The targets don't share an App Group. Check each one with `codesign -d --entitlements - build/adhoc/unzipped/Payload/Sieve.app/PlugIns/SieveBlockerGeneral.appex`. |
| The DNS toggle fails right away | The Network Extensions capability is missing from the app's App ID or the tunnel's App ID. |

## Testing

```sh
# Core logic: FilterKit and SieveShared XCTest suites (includes a WebKit compile check)
cd Packages/SieveKit && swift test

# Web extension scripts
cd WebExtensionTests && npm ci && npm test

# Convert real lists and compile them with Safari's engine (macOS)
cd Packages/SieveKit
swift run -c release sievectl convert --out /tmp/sieve general=easylist.txt privacy=easyprivacy.txt
swift run -c release sievectl validate /tmp/sieve/general.json /tmp/sieve/privacy.json
swift run -c release sievectl dns --out /tmp/dns.bin hosts.txt && swift run sievectl lookup /tmp/dns.bin ads.example.com

# Time downloading and compiling the default lists (see Benchmarks/README.md)
cd Benchmarks && swift build -c release
.build/release/sievebench download --root /tmp/sieve-lists && .build/release/sievebench compile --root /tmp/sieve-lists
```

The **Benchmark** workflow runs the same benchmark on every pull request, on both the PR and its base branch, and posts the comparison as a comment.

During development these checks passed:

- **Real lists, on a Mac.** EasyList, AdGuard Base, uBO filters, EasyPrivacy and the Fanboy lists (about 274k lines) converted in about 4.5 s into about 200k Safari rules. Every shard compiled cleanly with `WKContentRuleListStore`.
- **Default lists, in the iOS Simulator.** The default lists downloaded and converted on the device, and all blockers reloaded in Safari without errors.

## Known limitations

These are the same limits AdGuard and 1Blocker face on iOS:

- **Content blockers work only in Safari and `SFSafariViewController`.** Other apps get only DNS-level, domain-level blocking.
- **Safari can't express some rules.** Rules using `$redirect`, `$removeparam`, `$csp`, HTML filtering, `example.*` domains, or regexes with `|` or `{n}` are skipped and counted in the app as "Unsupported". Procedural rules using `:others()`, `:matches-property()`, or `:-abp-properties()` are skipped and counted the same way, because Sieve Advanced doesn't implement them. Where a rule has both `domain=a.com|~b.a.com`, only the included domain is kept.
- **Scriptlets may run late.** They come from a native round-trip and are injected as an inline `<script>`. They can start after a page's own scripts, and pages with a strict CSP can block them. A per-host cache in the background script reduces the delay.
- **The DNS tunnel takes the device's single VPN slot.** It blocks whole domains only, so it can't remove first-party ads such as YouTube or Instagram ads. In Split-Tunnel mode, iOS may fall back to system DNS if the tunnel answers slowly.
- **Updates have to compile within time limits.** iOS gives background refresh only a short time, and Safari can take several seconds per blocker to compile a large shard.

Filter lists are downloaded at runtime and keep their own licenses: EasyList is GPLv3 / CC BY-SA, and the AdGuard and uBO filters are GPLv3. This repository doesn't include them.

## License

Copyright (C) 2026 Ding YuChen

Sieve is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version. This is the same license AdGuard for iOS uses. See [LICENSE](LICENSE) for the full text.

This program is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
