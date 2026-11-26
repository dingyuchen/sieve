---
name: attach-flow-videos
description: Record Sieve's UI flows and attach the videos to a GitHub pull request so they play inline. Use when asked to attach, embed or add flow recordings or videos to a PR, or to record the flows for a PR.
---

# Attach flow videos to a PR

GitHub plays a video inline only when it's uploaded as a `user-attachments` asset. The REST API can't do that, but `gh` 2.105 or later can: `gh pr create`, `gh pr edit` and `gh pr comment` take `--attach <file>`. Each upload replaces the matching `![](path)` reference in the body with a player. Don't host the videos on a GitHub release instead: release videos download rather than play, and each release adds a tag to the repo.

## 1. Record

Follow `UITests/README.md`. The points that matter for a PR:

- **Use an iOS 26.x simulator** that no other session is using. Content blockers can't reload on iOS 27.0.
- **Record every flow in one run**: `scripts/record-flows.sh <udid> <out-dir>`. The flows build on each other's state. `test01` erases the device, and `realworld` ends by uninstalling Sieve. So a single later flow can't be re-run on its own after a full run, and neither can a run that was killed partway. Start again from `test01`.
- **Check host load first** with `uptime` and `xcrun simctl list devices booted`. Other recording sessions on the same Mac make Safari's toolbar stop responding to tests, which shows up as `Failed to tap "ReloadButton"` or `Missing "Sieve Advanced"`. When `test01` fails that way, every later flow fails too. Wait for the other session to finish before re-recording. Wait on its PID with `while kill -0 <pid>; do sleep 30; done`, not with `pgrep -f <pattern>`, because the pattern also matches the waiting shell's own command line.
- Run the script in the background. It reports time spent on the build, simulator setup, UI tests and movie processing. Safari rule compilation can take minutes, especially on a busy host.
- Read the script's PASSED/FAILED summary and `<out-dir>/<flow>.log`. The script exits non-zero if any flow fails, but a pipe such as `| grep` hides that exit code.

## 2. Compress

Recordings are 10–95 MB each, and GitHub accepts at most 10 MB per video on free plans. Use `scripts/compress.py` in this skill's folder. It needs an ffmpeg binary. If `ffmpeg` isn't on `PATH`, get one from `uv` without installing anything system-wide:

```sh
FFMPEG=$(command -v ffmpeg || uv run --no-project --with imageio-ffmpeg python -c 'import imageio_ffmpeg; print(imageio_ffmpeg.get_ffmpeg_exe())')
python3 -I .claude/skills/attach-flow-videos/scripts/compress.py "$FFMPEG" <work-dir>/attachments <out-dir>/*.mp4
```

Each output keeps its file name and is usually 0.5–5 MB. Put the work directory in the scratchpad, not the repo. `recordings/` is gitignored, but the compressed copies don't belong in the repo either.

## 3. Get gh 2.105 or later

Check with `gh --version`. If the installed `gh` is older (2.56 has no `--attach`), use `brew upgrade gh`. Or download the release without touching the installed one:

```sh
mkdir -p <work-dir>/gh && cd <work-dir>/gh
curl -fsSLO https://github.com/cli/cli/releases/download/v2.105.0/gh_2.105.0_macOS_arm64.zip
curl -fsSLO https://github.com/cli/cli/releases/download/v2.105.0/gh_2.105.0_checksums.txt
shasum -a 256 -c --ignore-missing gh_2.105.0_checksums.txt && unzip -q gh_2.105.0_macOS_arm64.zip
GH=$PWD/gh_2.105.0_macOS_arm64/bin/gh
```

## 4. Write the body and attach

Write the PR body to `<work-dir>/body.md`. Give each flow a heading with its result, and reference its video by a path relative to the body file:

```markdown
### Onboarding ✅ (the new step is at about 0:18–0:26)

![](attachments/test01_Onboarding.mp4)

### Real-world Safari ❌

Safari didn't accept the first adblock-tester.com load, so there's no "Sieve on" score.

![](attachments/realworld.mp4)
```

Then pass one `--attach` per video:

```sh
cd <work-dir>
A=(); for f in attachments/*.mp4; do A+=(--attach "$f"); done
"$GH" pr edit <number> --body-file body.md "${A[@]}"                     # existing PR
"$GH" pr create --title "..." --body-file body.md "${A[@]}"              # new PR
```

To add videos without replacing the body, leave out `--body-file`. The players are then appended to the end.

## 5. Verify

Check that each video became an asset and that no local paths are left in the body:

```sh
gh api repos/{owner}/{repo}/pulls/<number> --jq '{assets: ([.body | scan("https://github.com/user-attachments/assets/[a-f0-9-]+")] | length), leftover: (.body | contains("attachments/"))}'
```

`assets` should equal the number of videos, and `leftover` should be `false`. If some uploads fail, `gh` still updates the PR with the ones that worked but exits non-zero. Re-run it for the missing ones.

## Reporting results

- Label each flow ✅ or ❌ in the PR, and give the failure reason from its log.
- If you combine flows from different runs, say which run each came from and that the runs were on the same commit.
- Simulator results can't stand in for device-only behaviour, such as Settings deep links or VPN permission prompts. Say what still needs a check on a real device.
