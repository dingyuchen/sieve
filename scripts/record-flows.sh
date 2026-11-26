#!/bin/zsh
# Runs the end-to-end UI flows on a simulator and screen-records each one.
#
#   scripts/record-flows.sh <simulator-udid> [output-dir] [flow ...]
#
# Flows default to every test in UITests/SieveFlowTests.swift, in order, followed by
# `realworld` (real websites; see run_realworld below). test01 starts from an erased
# device, so the others must run after it.
# Needs: Xcode, XcodeGen, python3 (serves UITests/Site on localhost:8765).
set -uo pipefail
zmodload zsh/datetime

UDID=${1:?usage: record-flows.sh <simulator-udid> [output-dir] [flow ...]}
OUT=${2:-recordings}
shift $(( $# >= 2 ? 2 : 1 ))
ALL_FLOWS=(test01_Onboarding test02_Filters test03_MyRules test04_Allowlist test05_SafariPopupToggle test06_DNSAndUpdate test07_DNSPermissionRetry realworld)
if (( $# )); then
  FLOWS=("$@")
else
  FLOWS=("${ALL_FLOWS[@]}")
fi
# Flow names become file names and test identifiers: accept only known ones.
for flow in "${FLOWS[@]}"; do
  (( ${ALL_FLOWS[(Ie)$flow]} )) || { echo "Unknown flow '$flow'. Flows: ${ALL_FLOWS[*]}" >&2; exit 2; }
done

ROOT=${0:A:h:h}
DERIVED=${DERIVED_DATA:-$ROOT/build/DerivedData}
TEST_PORT=${SIEVE_TEST_PORT:-8765}
EXTRA=(${=XCODEBUILD_EXTRA:-})  # e.g. XCODEBUILD_EXTRA="ENABLE_DEBUG_DYLIB=NO"
mkdir -p "$OUT"
OUT=${OUT:A}

cd "$ROOT"
xcodegen generate >/dev/null || { echo "xcodegen generate failed" >&2; exit 1; }
SIMCTL=$(xcrun --find simctl) || exit 1

# bootstatus handles the simulator's boot and migration work. Give the host a
# short window to recover CPU headroom after an erase. The one-minute load average can
# stay high long after the host is ready, especially on a Mac with other simulators.
wait_for_quiet_host() {
  local deadline=$(( SECONDS + 60 ))
  while (( SECONDS < deadline )); do
    if LC_ALL=C top -l 2 -s 1 -n 0 | awk -F, '
      /^CPU usage:/ { idle = $NF + 0 }
      END { exit (idle < 20) }
    '; then
      return
    fi
    sleep 2
  done
  echo "Host is still busy after 60s; starting the flow" >&2
}

echo "Building…"
phase_start=$SECONDS
: >"$OUT/.build-start"
# Optimize filter conversion while keeping Debug simulator features used by the tests.
xcodebuild -project Sieve.xcodeproj -scheme SieveFlows -destination "id=$UDID" -derivedDataPath "$DERIVED" \
  SWIFT_OPTIMIZATION_LEVEL=-O "${EXTRA[@]}" build-for-testing >"$OUT/build.log" 2>&1 || { echo "Build failed, see $OUT/build.log"; exit 1; }
echo "Built in $(( SECONDS - phase_start ))s"
# The app under test's real identifier, from the app this build's test run uses
# (XCODEBUILD_EXTRA may override SIEVE_BUNDLE_ID, the configuration or product paths).
# Exactly one test run from this build; the tests below run from it too, so they and the
# baseline uninstall use the same product. (Use DERIVED_DATA to isolate concurrent builds.)
XCTESTRUNS=("${(@f)$(find "$DERIVED" -name 'SieveFlows_*.xctestrun' -newer "$OUT/.build-start" 2>/dev/null)}")
XCTESTRUNS=(${XCTESTRUNS:#})
(( ${#XCTESTRUNS} == 1 )) || { echo "Expected one fresh SieveFlows test run in $DERIVED, found ${#XCTESTRUNS}" >&2; exit 1; }
XCTESTRUN=${XCTESTRUNS[1]}
APP_PATH=${XCTESTRUN:+$(plutil -extract SieveUITests.UITargetAppPath raw -o - "$XCTESTRUN" 2>/dev/null)}
APP_PATH=${APP_PATH/__TESTROOT__/${XCTESTRUN:h}}
BUNDLE_ID=$([[ -n $APP_PATH ]] && /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Info.plist" 2>/dev/null)
[[ -n $BUNDLE_ID ]] || { echo "Couldn't find the built app under test (or its bundle identifier)" >&2; exit 1; }

# Local test page (see UITests/Site/index.html).
if [[ $TEST_PORT != 8765 ]]; then
  plutil -insert SieveUITests.EnvironmentVariables.SIEVE_TEST_SITE \
    -string "http://localhost:$TEST_PORT" "$XCTESTRUN" || exit 1
fi
SERVER_LOG="$OUT/.server.log"
python3 -I -u -m http.server "$TEST_PORT" --bind 127.0.0.1 --directory "$ROOT/UITests/Site" >"$SERVER_LOG" 2>&1 &
SERVER=$!
# One cleanup for every way out (including Ctrl-C or kill mid-flow): finalise a recording
# in progress (SIGINT sent directly to simctl) and stop the server.
REC=
stop_recorder() {
  [[ -n $REC ]] || return 0
  kill -INT "$REC" 2>/dev/null
  wait "$REC" 2>/dev/null
  REC=
}
cleanup() {
  stop_recorder
  kill $SERVER 2>/dev/null; wait $SERVER 2>/dev/null
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
# Make sure *this* server owns the port (it prints "Serving HTTP" only after binding; a
# server from another checkout would make it exit) and serves this checkout's fixtures.
for _ in {1..40}; do
  grep -q "Serving HTTP" "$SERVER_LOG" 2>/dev/null || ! kill -0 $SERVER 2>/dev/null && break
  sleep 0.25
done
if ! grep -q "Serving HTTP" "$SERVER_LOG" || ! kill -0 $SERVER 2>/dev/null \
   || ! curl -fsS http://127.0.0.1:$TEST_PORT/custom-list.txt | cmp -s - "$ROOT/UITests/Site/custom-list.txt"; then
  echo "Could not serve UITests/Site on port $TEST_PORT (is another server using it?)" >&2; exit 1
fi

# A non-empty file isn't enough: a recorder that died mid-way leaves an unreadable one.
movie_ok() { [[ -s $1 ]] && swift "$ROOT/scripts/check-movie.swift" "$1" >/dev/null 2>&1; }

# Runs one XCUITest (Class/method), appending to the flow's log. Returns its exit status.
run_test() {
  xcodebuild -xctestrun "$XCTESTRUN" -destination "id=$UDID" \
    -parallel-testing-enabled NO test-without-building -only-testing:"SieveUITests/$1" >>"$LOG" 2>&1
}

# Reads text off the simulator screen with Vision (scripts/ocr.swift). Prints nothing
# and fails if the capture or OCR fails, so a stale screenshot can never be read.
screen_text() {
  local png="$OUT/.$FLOW.$1.png"
  rm -f "$png"
  "$SIMCTL" io "$UDID" screenshot "$png" >/dev/null 2>&1 && [[ -s $png ]] || return 1
  swift "$ROOT/scripts/ocr.swift" "$png" 2>>"$LOG"
}

# Restart Safari to guarantee a fresh load and recover from web process crashes.
# A successful openurl means Safari accepted the URL; page readiness is checked separately.
open_page() {
  "$SIMCTL" terminate "$UDID" com.apple.mobilesafari 2>/dev/null
  local attempt
  for attempt in 1 2 3; do
    if "$SIMCTL" openurl "$UDID" "$1" 2>/dev/null; then
      return 0
    fi
    if (( attempt < 3 )); then sleep 5; fi
  done
  echo "error: -[realworld] : could not open $1" >>"$LOG"
  return 1
}

article_visible() {
  local text=$1 marker=$2
  local blocker='cookie|consent|accept all|reject all|privacy (choices|settings)|can.t open the page|cannot open the page|not connected to the internet|server stopped responding|a problem repeatedly occurred'
  (( $(wc -w <<<"$text") > 20 )) && grep -qE "$marker" <<<"$text" && ! grep -qiE "$blocker" <<<"$text"
}

# Let the article appear on two consecutive captures so a late consent wall or
# a Safari error can replace the first render. Keep the original load budget.
read_article() {
  local url=$1 marker=$2 name=$3 text= deadline visible=0
  open_page "$url" || return 1
  deadline=$(( SECONDS + 30 ))
  while true; do
    sleep 3
    text=$(screen_text "$name")
    if article_visible "$text" "$marker"; then
      if (( visible )); then break; fi
      visible=1
    else
      visible=0
    fi
    if (( SECONDS >= deadline )); then break; fi
  done
  print -r -- "$text"
}

# A fresh load of adblock-tester.com (new query string, so Safari doesn't just refocus the
# tab), scrolled by a text fragment to the static text right under the final score.
TESTER_URL='https://adblock-tester.com/?run=%s#:~:text=Want%%20a%%20stronger%%20result'
read_tester_score() {
  local name=$1
  open_page "$(printf "$TESTER_URL" "$EPOCHREALTIME")" || return 1
  # The score can appear before the site's network checks finish.
  sleep 35
  score_of "$(screen_text "$name")"
}

score_of() { grep -oE '[0-9]+ points out of 100' <<<"$1" | head -1 | cut -d' ' -f1; }

# Real websites, driven from the host. Under XCUITest automation, heavy ad-laden pages
# crash the Simulator's WebContent process inside JavaScriptCore (not reproducible
# without automation), so XCUITest never touches Safari here: it only drives the Sieve
# app (allowlist), and results are read off screenshots with OCR.
crash_count() { ls ~/Library/Logs/DiagnosticReports 2>/dev/null | grep -c '^com.apple.WebKit.WebContent'; }

run_realworld() {
  local ok=0 text on off back base c0
  on=$(read_tester_score tester-on)
  echo "REALWORLD adblock-tester.com score with Sieve: ${on:-none}" | tee -a "$LOG"

  run_test RealWorldSteps/testAllowlistTester || ok=1
  c0=$(crash_count)
  off=$(read_tester_score tester-off)
  echo "REALWORLD adblock-tester.com score with Sieve off for the site: ${off:-none} (WebContent crashes: $(( $(crash_count) - c0 )))" | tee -a "$LOG"

  run_test RealWorldSteps/testRemoveTesterFromAllowlist || ok=1
  back=$(read_tester_score tester-back)
  echo "REALWORLD adblock-tester.com score with Sieve back on: ${back:-none}" | tee -a "$LOG"

  # Everyday sites still load and render with Sieve on: enough text, the page's own
  # marker (the address bar alone also shows on error pages, so it isn't used), and no
  # consent wall or Safari error page standing in for the content. CNN's first screen is
  # just a headline, with no fixed text to look for, so it relies on the other checks.
  # BBC's boxed logo often defeats OCR (read as "в в С"), so its stories' timestamps count too.
  local site url marker words
  for site in "https://www.bbc.com/news|BBC|NEWS|[0-9]+ (min|hr|hour|day)s? ago" "https://edition.cnn.com/|." "https://en.wikipedia.org/wiki/Main_Page|Welcome to Wikipedia|free encyclopedia"; do
    url=${site%%|*} marker=${site#*|}
    c0=$(crash_count)
    text=$(read_article "$url" "$marker" "$(cut -d/ -f3 <<<"$url")")
    words=$(wc -w <<<"$text" | tr -d ' ')
    echo "REALWORLD $url rendered $words words on screen (WebContent crashes: $(( $(crash_count) - c0 )))" | tee -a "$LOG"
    if ! article_visible "$text" "$marker"; then
      echo "error: -[realworld] : $url did not render its content (see the screenshot in $OUT)" >>"$LOG"; ok=1
    fi
  done

  # Baseline: the same page with Sieve removed entirely (last flow, so this is safe).
  if ! "$SIMCTL" uninstall "$UDID" "$BUNDLE_ID"; then
    echo "error: -[realworld] : could not uninstall Sieve, so there's no baseline" >>"$LOG"
    return 1
  fi
  base=$(read_tester_score tester-none)
  echo "REALWORLD adblock-tester.com score without Sieve installed: ${base:-none}" | tee -a "$LOG"

  # Every tester state needs a score; a missing one means the page or OCR failed.
  local state
  for state in on off back base; do
    [[ -n ${(P)state} ]] || { echo "error: -[realworld] : no adblock-tester.com score read for '$state'" >>"$LOG"; ok=1; }
  done
  # Default lists only (EasyList etc. are off by default), so expect a good, not perfect, score.
  (( ${on:-0} >= 60 )) || { echo "error: -[realworld] : score with Sieve ${on:-none} < 60" >>"$LOG"; ok=1; }
  (( ${base:-100} <= ${on:-0} - 20 )) || { echo "error: -[realworld] : score without Sieve ${base:-none} not well below ${on:-none}" >>"$LOG"; ok=1; }
  (( ${off:-100} < ${on:-0} )) || { echo "error: -[realworld] : still blocked with the site allowlisted (score ${off:-none})" >>"$LOG"; ok=1; }
  (( ${back:-0} >= ${on:-100} - 5 )) || { echo "error: -[realworld] : score after turning Sieve back on ${back:-none} < ${on:-none}" >>"$LOG"; ok=1; }
  return $ok
}

flow_exit_code=0  # (`status` is a read-only special parameter in zsh)
for FLOW in "${FLOWS[@]}"; do
  LOG="$OUT/$FLOW.log"
  : >"$LOG"
  echo "$FLOW: preparing simulator…"
  phase_start=$SECONDS
  # Fresh boot per flow (state persists): after long automated sessions the simulator's
  # Safari starts failing to launch pages or crashing its web processes.
  "$SIMCTL" shutdown "$UDID" 2>/dev/null
  if [[ $FLOW == test01_* ]]; then
    # A new user: Safari keeps extension switches across reinstalls, so erase the device.
    "$SIMCTL" erase "$UDID" || { echo "Could not erase the simulator; onboarding needs a fresh device" >&2; exit 1; }
  fi
  "$SIMCTL" bootstatus "$UDID" -b >>"$LOG" 2>&1 || { echo "Simulator boot failed, see $LOG" >&2; exit 1; }
  if [[ $FLOW == test01_* ]]; then wait_for_quiet_host; fi
  echo "$FLOW: simulator ready in $(( SECONDS - phase_start ))s"

  raw="$OUT/.$FLOW.raw.mp4"
  recorder_log="$OUT/.$FLOW.rec.log"
  rm -f "$raw" "$OUT/$FLOW.mp4"
  "$SIMCTL" io "$UDID" recordVideo --codec=h264 --force "$raw" 2>"$recorder_log" &
  REC=$!
  deadline=$(( SECONDS + 15 ))
  until grep -q 'Recording started' "$recorder_log" 2>/dev/null; do
    if ! kill -0 "$REC" 2>/dev/null || (( SECONDS >= deadline )); then
      echo "$FLOW: recorder failed to start:"
      cat "$recorder_log"
      exit 1
    fi
    sleep 0.1
  done
  rec_start=$EPOCHREALTIME
  phase_start=$SECONDS
  if [[ $FLOW == realworld ]]; then
    run_realworld
  else
    run_test "SieveFlowTests/$FLOW"
  fi
  if (( $? == 0 )); then result=PASSED; else result=FAILED; flow_exit_code=1; fi
  test_seconds=$(( SECONDS - phase_start ))
  phase_start=$SECONDS
  sleep 1
  stop_recorder

  # Trim the xcodebuild/launch idle time before the first test starts.
  offset=0
  if [[ $FLOW != realworld ]]; then
    started=$(grep -m1 "Test Suite 'Selected tests' started at" "$LOG" | sed -E "s/.*started at ([0-9-]+ [0-9:]+\.[0-9]+).*/\1/")
    if [[ -n $started ]]; then
      offset=$(python3 -c 'import datetime, sys
started = datetime.datetime.strptime(sys.argv[1], "%Y-%m-%d %H:%M:%S.%f").timestamp()
print(max(0, started - float(sys.argv[2]) - 0.5))' "$started" "$rec_start") || offset=0
    fi
  fi
  # Each candidate is checked once: the trimmed movie, else the untrimmed one.
  recorded=0
  if (( offset > 0 )) \
      && avconvert --source "$raw" --preset PresetPassthrough --output "$OUT/$FLOW.mp4" --start "$offset" --replace >>"$recorder_log" 2>&1 \
      && movie_ok "$OUT/$FLOW.mp4"; then
    rm -f "$raw"; recorded=1
  elif mv -f "$raw" "$OUT/$FLOW.mp4" 2>/dev/null && movie_ok "$OUT/$FLOW.mp4"; then
    recorded=1  # untrimmed is better than nothing
  fi
  if (( ! recorded )); then
    echo "error: -[$FLOW] : no playable recording was produced (see $OUT/.$FLOW.rec.log)" >>"$LOG"
    result="FAILED (no recording)"; flow_exit_code=1
  fi
  echo "$FLOW: $result (test ${test_seconds}s, movie $(( SECONDS - phase_start ))s) → $OUT/$FLOW.mp4"
  grep -E "error: -\[" "$LOG" | sed -E 's/.*error: -\[[^]]+\] : /    ✗ /'
done
exit $flow_exit_code
