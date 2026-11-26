#!/bin/zsh
# Runs the end-to-end UI flows on a simulator and screen-records each one.
#
#   scripts/record-flows.sh <simulator-udid> [output-dir] [flow ...]
#
# The default run records all six flows in order, starting from an erased simulator.
# Needs: Xcode, XcodeGen, python3 (trims recording lead-in).
set -uo pipefail
zmodload zsh/datetime

UDID=${1:?usage: record-flows.sh <simulator-udid> [output-dir] [flow ...]}
OUT=${2:-recordings}
shift $(( $# >= 2 ? 2 : 1 ))
ALL_FLOWS=(test01_Onboarding test02_Filters test03_MyRules test04_Allowlist test05_DNSAndUpdate test06_DNSPermissionRetry)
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
# Optimize DNS blocklist builds while keeping Debug simulator features used by the tests.
xcodebuild -project Sieve.xcodeproj -scheme SieveFlows -destination "id=$UDID" -derivedDataPath "$DERIVED" \
  SWIFT_OPTIMIZATION_LEVEL=-O "${EXTRA[@]}" build-for-testing >"$OUT/build.log" 2>&1 || { echo "Build failed, see $OUT/build.log"; exit 1; }
echo "Built in $(( SECONDS - phase_start ))s"
XCTESTRUNS=("${(@f)$(find "$DERIVED" -name 'SieveFlows_*.xctestrun' -newer "$OUT/.build-start" 2>/dev/null)}")
XCTESTRUNS=(${XCTESTRUNS:#})
(( ${#XCTESTRUNS} == 1 )) || { echo "Expected one fresh SieveFlows test run in $DERIVED, found ${#XCTESTRUNS}" >&2; exit 1; }
XCTESTRUN=${XCTESTRUNS[1]}
# Finalize any recording in progress, including on Ctrl-C.
REC=
stop_recorder() {
  [[ -n $REC ]] || return 0
  kill -INT "$REC" 2>/dev/null
  wait "$REC" 2>/dev/null
  REC=
}
trap stop_recorder EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
# A non-empty file isn't enough: a recorder that died mid-way leaves an unreadable one.
movie_ok() { [[ -s $1 ]] && swift "$ROOT/scripts/check-movie.swift" "$1" >/dev/null 2>&1; }

# Runs one XCUITest (Class/method), appending to the flow's log. Returns its exit status.
run_test() {
  xcodebuild -xctestrun "$XCTESTRUN" -destination "id=$UDID" \
    -parallel-testing-enabled NO test-without-building -only-testing:"SieveUITests/$1" >>"$LOG" 2>&1
}

flow_exit_code=0  # (`status` is a read-only special parameter in zsh)
for FLOW in "${FLOWS[@]}"; do
  LOG="$OUT/$FLOW.log"
  : >"$LOG"
  echo "$FLOW: preparing simulator…"
  phase_start=$SECONDS
  if [[ $FLOW == test01_* ]]; then
    "$SIMCTL" shutdown "$UDID" 2>/dev/null
    # Onboarding needs an empty App Group and fresh settings.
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
  if run_test "SieveFlowTests/$FLOW"; then result=PASSED; else result=FAILED; flow_exit_code=1; fi
  test_seconds=$(( SECONDS - phase_start ))
  phase_start=$SECONDS
  sleep 1
  stop_recorder

  # Trim the xcodebuild/launch idle time before the first test starts.
  offset=0
  started=$(grep -m1 "Test Suite 'Selected tests' started at" "$LOG" | sed -E "s/.*started at ([0-9-]+ [0-9:]+\.[0-9]+).*/\1/")
  if [[ -n $started ]]; then
    offset=$(python3 -c 'import datetime, sys
started = datetime.datetime.strptime(sys.argv[1], "%Y-%m-%d %H:%M:%S.%f").timestamp()
print(max(0, started - float(sys.argv[2]) - 0.5))' "$started" "$rec_start") || offset=0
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
