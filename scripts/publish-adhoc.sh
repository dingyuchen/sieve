#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "Usage: bash scripts/publish-adhoc.sh TEAM_ID BUNDLE_ID [APP_GROUP]" >&2
  exit 1
fi

team_id=$1
bundle_id=$2
app_group=${3:-group.$bundle_id}
if [[ ! $team_id =~ ^[A-Z0-9]{10}$ ]]; then
  echo "Expected a 10-character Apple Developer Team ID." >&2
  exit 1
fi

repo=$(git rev-parse --show-toplevel)
git -C "$repo" fetch --no-tags origin refs/heads/main
source_sha=$(git -C "$repo" rev-parse FETCH_HEAD)
if ! git -C "$repo" cat-file -e "$source_sha:scripts/publish-adhoc.sh" 2>/dev/null; then
  echo "Merge the local ad hoc release workflow into origin/main before publishing." >&2
  exit 1
fi

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/sieve-release.XXXXXX")
source_tree="$work_dir/source"
release_tree="$work_dir/release"
cleanup() {
  # These detached worktrees contain only the build and release files made here.
  for tree in "$source_tree" "$release_tree"; do
    if [[ -d "$tree" ]]; then
      git -C "$repo" worktree remove --force "$tree"
    fi
  done
  rm -rf "$work_dir"
}
trap cleanup EXIT

git -C "$repo" worktree add --detach "$source_tree" "$source_sha"
cat > "$work_dir/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>release-testing</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$team_id</string>
</dict>
</plist>
EOF

(
  cd "$source_tree"
  xcodegen generate
  xcodebuild archive -project Sieve.xcodeproj -scheme Sieve -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$work_dir/Sieve.xcarchive" \
    -allowProvisioningUpdates "DEVELOPMENT_TEAM=$team_id" \
    "SIEVE_BUNDLE_ID=$bundle_id" "SIEVE_APP_GROUP=$app_group"
  xcodebuild -exportArchive -archivePath "$work_dir/Sieve.xcarchive" \
    -exportPath "$work_dir/export" -exportOptionsPlist "$work_dir/ExportOptions.plist" \
    -allowProvisioningUpdates
)
ipa="$work_dir/export/Sieve.ipa"
if [[ ! -s "$ipa" ]]; then
  echo "Xcode did not export Sieve.ipa." >&2
  exit 1
fi
if [[ $(wc -c < "$ipa") -gt $((100 * 1024 * 1024)) ]]; then
  echo "Sieve.ipa exceeds GitHub's 100 MiB limit for files stored in Git." >&2
  exit 1
fi

# The first build creates release. Subsequent builds extend its existing history.
if git -C "$repo" ls-remote --exit-code origin refs/heads/release >/dev/null; then
  git -C "$repo" fetch --no-tags origin refs/heads/release
  release_parent=$(git -C "$repo" rev-parse FETCH_HEAD)
else
  status=$?
  if [[ $status -ne 2 ]]; then
    exit "$status"
  fi
  release_parent=$source_sha
fi

git -C "$repo" worktree add --detach "$release_tree" "$release_parent"
(
  cd "$release_tree"
  # Use the exact source tree, including the workflow that will run on this push.
  git restore --source="$source_sha" --staged --worktree -- .
  mkdir -p distribution
  cp "$ipa" distribution/Sieve.ipa
  printf '%s\n' "$source_sha" > distribution/source-commit.txt
  (cd distribution && shasum -a 256 Sieve.ipa > Sieve.ipa.sha256)
  git add -- distribution/Sieve.ipa distribution/Sieve.ipa.sha256 distribution/source-commit.txt
  git commit --allow-empty -m "Publish ad hoc build of ${source_sha:0:12}"
  git push origin HEAD:refs/heads/release
)
