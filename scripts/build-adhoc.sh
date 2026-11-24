#!/usr/bin/env bash
set -euo pipefail

for setting in SIEVE_BUNDLE_ID SIEVE_APP_GROUP APPLE_TEAM_ID \
  APPLE_DISTRIBUTION_P12_BASE64 APPLE_DISTRIBUTION_P12_PASSWORD APPLE_ADHOC_PROFILES_BASE64; do
  if [[ -z "${!setting:-}" ]]; then
    echo "::error::Missing GitHub Actions signing configuration: $setting"
    exit 1
  fi
done

# Signing state is isolated to this GitHub-hosted runner.
umask 077
work_dir=$(mktemp -d "$RUNNER_TEMP/sieve-signing.XXXXXX")
keychain="$work_dir/signing.keychain-db"
cleanup() {
  security delete-keychain "$keychain" >/dev/null 2>&1 || true
  rm -rf "$work_dir"
}
trap cleanup EXIT

mkdir "$work_dir/profiles"
printf '%s' "$APPLE_ADHOC_PROFILES_BASE64" | base64 --decode | tar -xzf - -C "$work_dir/profiles"
printf '%s' "$APPLE_DISTRIBUTION_P12_BASE64" | base64 --decode > "$work_dir/distribution.p12"
unset APPLE_ADHOC_PROFILES_BASE64 APPLE_DISTRIBUTION_P12_BASE64

keychain_password=$(openssl rand -hex 24)
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
security import "$work_dir/distribution.p12" -k "$keychain" \
  -f pkcs12 -P "$APPLE_DISTRIBUTION_P12_PASSWORD" -T /usr/bin/codesign
unset APPLE_DISTRIBUTION_P12_PASSWORD
rm "$work_dir/distribution.p12"
security set-key-partition-list -S apple-tool:,apple: -s -k "$keychain_password" "$keychain" >/dev/null
security list-keychains -d user -s "$keychain"

python3 - "$work_dir" <<'PY'
import os
import plistlib
import re
import shutil
import subprocess
import sys
from pathlib import Path
from uuid import UUID

work_dir = Path(sys.argv[1])
team = os.environ["APPLE_TEAM_ID"]
bundle_id = os.environ["SIEVE_BUNDLE_ID"]
app_group = os.environ["SIEVE_APP_GROUP"]
if not re.fullmatch(r"[A-Z0-9]{10}", team) or not all(
    re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.-]+", value) for value in (bundle_id, app_group)
):
    sys.exit("Invalid Apple team ID, bundle ID, or App Group.")

profile_directory = Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles"
profile_directory.mkdir(parents=True, exist_ok=True)
profiles = {}
for path in sorted((work_dir / "profiles").glob("*.mobileprovision")):
    profile = plistlib.loads(subprocess.check_output(["security", "cms", "-D", "-i", str(path)]))
    entitlements = profile["Entitlements"]
    _, _, identifier = entitlements.get("application-identifier", "").partition(".")
    if (
        team not in profile.get("TeamIdentifier", [])
        or not profile.get("ProvisionedDevices")
        or entitlements.get("get-task-allow", False)
        or app_group not in entitlements.get("com.apple.security.application-groups", [])
        or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.-]+", identifier)
        or not (identifier == bundle_id or identifier.startswith(bundle_id + "."))
    ):
        sys.exit(f"Expected a Sieve ad hoc profile for the configured team and App Group: {path.name}")
    if identifier in profiles:
        sys.exit(f"More than one ad hoc profile for {identifier}.")
    profile_uuid = str(UUID(profile["UUID"])).upper()
    profiles[identifier] = profile_uuid
    shutil.copyfile(path, profile_directory / f"{profile_uuid}.mobileprovision")

if bundle_id not in profiles:
    sys.exit(f"No ad hoc profile found for {bundle_id}.")

with (work_dir / "Signing.xcconfig").open("w") as config:
    config.write(f"SIEVE_BUNDLE_ID = {bundle_id}\n")
    config.write(f"SIEVE_APP_GROUP = {app_group}\n")
    config.write(f"DEVELOPMENT_TEAM = {team}\n")
    config.write("CODE_SIGN_STYLE = Manual\n")
    config.write("CODE_SIGN_IDENTITY = Apple Distribution\n")
    # Xcode expands the target's bundle ID before looking up its profile UUID.
    config.write("PROVISIONING_PROFILE_SPECIFIER = $(SIEVE_PROFILE_$(PRODUCT_BUNDLE_IDENTIFIER:identifier))\n")
    for identifier, profile_uuid in profiles.items():
        setting = re.sub(r"[^A-Za-z0-9]", "_", identifier)
        config.write(f"SIEVE_PROFILE_{setting} = {profile_uuid}\n")

with (work_dir / "ExportOptions.plist").open("wb") as export_options:
    plistlib.dump(
        {
            "method": "release-testing",
            "signingStyle": "manual",
            "teamID": team,
            "signingCertificate": "Apple Distribution",
            "provisioningProfiles": profiles,
        },
        export_options,
    )
PY

xcodegen generate
xcodebuild archive -project Sieve.xcodeproj -scheme Sieve -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$work_dir/Sieve.xcarchive" \
  -xcconfig "$work_dir/Signing.xcconfig"
xcodebuild -exportArchive -archivePath "$work_dir/Sieve.xcarchive" \
  -exportPath "$RUNNER_TEMP/SieveAdHoc" -exportOptionsPlist "$work_dir/ExportOptions.plist"
test -s "$RUNNER_TEMP/SieveAdHoc/Sieve.ipa"
