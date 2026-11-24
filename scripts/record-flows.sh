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

boot() {
  xcrun simctl boot "$UDID" 2>/dev/null
  xcrun simctl bootstatus "$UDID" -b >/dev/null
}

# Heavy host load makes the simulator's Safari web processes crash; wait for it to settle.
wait_for_quiet_host() {
  local cores=$(sysctl -n hw.ncpu)
  for _ in {1..90}; do
    (( $(sysctl -n vm.loadavg | awk '{print int($2)}') < cores )) && return
    sleep 10
  done
}

xcrun simctl shutdown "$UDID" 2>/dev/null
boot

echo "Building…"
: >"$OUT/.build-start"
xcodebuild -project Sieve.xcodeproj -scheme SieveFlows -destination "id=$UDID" -derivedDataPath "$DERIVED" \
  "${EXTRA[@]}" build-for-testing >"$OUT/build.log" 2>&1 || { echo "Build failed, see $OUT/build.log"; exit 1; }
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
# in progress (SIGINT; xcrun forwards nothing, so signal simctl itself) and stop the server.
REC=
stop_recorder() {
  [[ -n $REC ]] || return 0
  pkill -INT -f "simctl io $UDID recordVideo"; wait $REC 2>/dev/null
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

now() { python3 -c 'import time; print(f"{time.time():.3f}")'; }

# Runs one XCUITest (Class/method), appending to the flow's log. Returns its exit status.
run_test() {
  xcodebuild -xctestrun "$XCTESTRUN" -destination "id=$UDID" \
    test-without-building -only-testing:"SieveUITests/$1" >>"$LOG" 2>&1
}

# Reads text off the simulator screen with Vision (scripts/ocr.swift). Prints nothing
# and fails if the capture or OCR fails, so a stale screenshot can never be read.
screen_text() {
  local png="$OUT/.$FLOW.$1.png"
  rm -f "$png"
  xcrun simctl io "$UDID" screenshot "$png" >/dev/null 2>&1 && [[ -s $png ]] || return 1
  swift "$ROOT/scripts/ocr.swift" "$png" 2>/dev/null
}

# Opens a URL in a freshly started Safari from the host and lets it load undisturbed.
# (After a while the Simulator's Safari stops rendering pages; a restart fixes it and
# also guarantees a real page load instead of refocusing an existing tab.)
# Fails (and logs) if Safari never accepted the URL, so callers don't read a stale screen.
open_page() {
  xcrun simctl terminate "$UDID" com.apple.mobilesafari 2>/dev/null
  sleep 1
  local attempt
  for attempt in 1 2 3; do
    if xcrun simctl openurl "$UDID" "$1" 2>/dev/null; then
      sleep "${2:-35}"
      return 0
    fi
    sleep 5
  done
  echo "error: -[realworld] : could not open $1" >>"$LOG"
  return 1
}

# Runs an open command, then reads the screen into variable <var>; empty on any failure.
read_page() {  # read_page <var> <screenshot-name> <open command...>
  local _var=$1 _name=$2 _text=
  shift 2
  "$@" && _text=$(screen_text "$_name")
  : ${(P)_var::=$_text}
}

# A fresh load of adblock-tester.com (new query string, so Safari doesn't just refocus the
# tab), scrolled by a text fragment to the static text right under the final score.
TESTER_URL='https://adblock-tester.com/?run=%s#:~:text=Want%%20a%%20stronger%%20result'
RUN=0
open_tester() { (( RUN++ )); open_page "$(printf "$TESTER_URL" "$RUN$(date +%s)")"; }

score_of() { grep -oE '[0-9]+ points out of 100' <<<"$1" | head -1 | cut -d' ' -f1; }

# Real websites, driven from the host. Under XCUITest automation, heavy ad-laden pages
# crash the Simulator's WebContent process inside JavaScriptCore (not reproducible
# without automation), so XCUITest never touches Safari here: it only drives the Sieve
# app (allowlist), and results are read off screenshots with OCR.
crash_count() { ls ~/Library/Logs/DiagnosticReports 2>/dev/null | grep -c '^com.apple.WebKit.WebContent'; }

run_realworld() {
  local ok=0 text on off back base c0
  read_page text tester-on open_tester; on=$(score_of "$text")
  echo "REALWORLD adblock-tester.com score with Sieve: ${on:-none}" | tee -a "$LOG"

  run_test RealWorldSteps/testAllowlistTester || ok=1
  c0=$(crash_count)
  read_page text tester-off open_tester; off=$(score_of "$text")
  echo "REALWORLD adblock-tester.com score with Sieve off for the site: ${off:-none} (WebContent crashes: $(( $(crash_count) - c0 )))" | tee -a "$LOG"

  run_test RealWorldSteps/testRemoveTesterFromAllowlist || ok=1
  read_page text tester-back open_tester; back=$(score_of "$text")
  echo "REALWORLD adblock-tester.com score with Sieve back on: ${back:-none}" | tee -a "$LOG"

  # Everyday sites still load and render with Sieve on: enough text, the page's own
  # marker (the address bar alone also shows on error pages, so it isn't used), and no
  # consent wall or Safari error page standing in for the content. CNN's first screen is
  # just a headline, with no fixed text to look for, so it relies on the other checks.
  # BBC's boxed logo often defeats OCR (read as "в в С"), so its stories' timestamps count too.
  local site url marker words
  local blocker='cookie|consent|accept all|reject all|privacy (choices|settings)|can.t open the page|cannot open the page|not connected to the internet|server stopped responding|a problem repeatedly occurred'
  for site in "https://www.bbc.com/news|BBC|NEWS|[0-9]+ (min|hr|hour|day)s? ago" "https://edition.cnn.com/|." "https://en.wikipedia.org/wiki/Main_Page|Welcome to Wikipedia|free encyclopedia"; do
    url=${site%%|*} marker=${site#*|}
    c0=$(crash_count)
    read_page text "$(cut -d/ -f3 <<<"$url")" open_page "$url" 30
    words=$(wc -w <<<"$text" | tr -d ' ')
    echo "REALWORLD $url rendered $words words on screen (WebContent crashes: $(( $(crash_count) - c0 )))" | tee -a "$LOG"
    if (( words <= 20 )) || ! grep -qE "$marker" <<<"$text"; then
      echo "error: -[realworld] : $url did not render its content" >>"$LOG"; ok=1
    elif grep -qiE "$blocker" <<<"$text"; then
      echo "error: -[realworld] : $url showed a consent or error screen instead of its content" >>"$LOG"; ok=1
    fi
  done

  # Baseline: the same page with Sieve removed entirely (last flow, so this is safe).
  if ! xcrun simctl uninstall "$UDID" "$BUNDLE_ID"; then
    echo "error: -[realworld] : could not uninstall Sieve, so there's no baseline" >>"$LOG"
    return 1
  fi
  read_page text tester-none open_tester; base=$(score_of "$text")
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
  # Fresh boot per flow (state persists): after long automated sessions the simulator's
  # Safari starts failing to launch pages or crashing its web processes.
  xcrun simctl shutdown "$UDID" 2>/dev/null
  if [[ $FLOW == test01_* ]]; then
    # A new user: Safari keeps extension switches across reinstalls, so erase the device.
    xcrun simctl erase "$UDID" || { echo "Could not erase the simulator; onboarding needs a fresh device" >&2; exit 1; }
    boot
    wait_for_quiet_host  # first boot compiles shaders and indexes for minutes
  else
    boot
  fi

  raw="$OUT/.$FLOW.raw.mp4"
  rm -f "$raw" "$OUT/$FLOW.mp4"
  xcrun simctl io "$UDID" recordVideo --codec=h264 --force "$raw" 2>"$OUT/.$FLOW.rec.log" &
  REC=$!
  sleep 1.5
  if ! kill -0 $REC 2>/dev/null; then
    echo "$FLOW: recorder failed to start (reboot the simulator if a recording is stuck):"; cat "$OUT/.$FLOW.rec.log"; exit 1
  fi
  rec_start=$(now)
  if [[ $FLOW == realworld ]]; then
    run_realworld
  else
    run_test "SieveFlowTests/$FLOW"
  fi
  if (( $? == 0 )); then result=PASSED; else result=FAILED; flow_exit_code=1; fi
  sleep 1
  stop_recorder

  # Trim the xcodebuild/launch idle time before the first test starts.
  offset=0
  if [[ $FLOW != realworld ]]; then
    started=$(grep -m1 "Test Suite 'Selected tests' started at" "$LOG" | sed -E "s/.*started at ([0-9-]+ [0-9:]+\.[0-9]+).*/\1/")
    [[ -n $started ]] && offset=$(python3 -c "import datetime as d; s=d.datetime.strptime('$started','%Y-%m-%d %H:%M:%S.%f').timestamp(); print(max(0, s-$rec_start-0.5))")
  fi
  # Each candidate is checked once: the trimmed movie, else the untrimmed one.
  recorded=0
  if avconvert --source "$raw" --preset PresetHighestQuality --output "$OUT/$FLOW.mp4" --start "$offset" --replace >/dev/null 2>&1 \
      && movie_ok "$OUT/$FLOW.mp4"; then
    rm -f "$raw"; recorded=1
  elif mv -f "$raw" "$OUT/$FLOW.mp4" 2>/dev/null && movie_ok "$OUT/$FLOW.mp4"; then
    recorded=1  # untrimmed is better than nothing
  fi
  if (( ! recorded )); then
    echo "error: -[$FLOW] : no playable recording was produced (see $OUT/.$FLOW.rec.log)" >>"$LOG"
    result="FAILED (no recording)"; flow_exit_code=1
  fi
  echo "$FLOW: $result  → $OUT/$FLOW.mp4"
  grep -E "error: -\[" "$LOG" | sed -E 's/.*error: -\[[^]]+\] : /    ✗ /'
done
exit $flow_exit_code
