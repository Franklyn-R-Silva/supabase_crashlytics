#!/usr/bin/env bash
# Crashes the example app on the connected Android device or emulator with
# each native kind (jvm, signal, anr), relaunches it, and checks that the
# native report became a queued crash item (docs/contract.md sections 4 and
# 5): the reports directory is empty and the shared_preferences queue holds a
# crash of that kind. The APK must be a debug build (for run-as) whose
# SUPABASE_URL reaches nothing, so the items stay queued. Needs adb and
# python3. CI runs it on an emulator in .github/workflows/e2e-android.yaml.
#
# Usage: tool/e2e_android.sh [path/to/app-debug.apk]
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
apk="${1:-$root/example/build/app/outputs/flutter-apk/app-debug.apk}"
pkg=dev.devfrs.supabase_crashlytics_example
reports=files/supabase_crashlytics/reports

fail() {
  echo "::error::$*"
  echo "::group::reports directory"
  adb shell run-as "$pkg" ls -la "$reports" || true
  echo "::endgroup::"
  echo "::group::shared_preferences"
  adb shell run-as "$pkg" cat shared_prefs/FlutterSharedPreferences.xml || true
  echo "::endgroup::"
  echo "::group::exit reasons"
  adb shell dumpsys activity exit-info "$pkg" || true
  echo "::endgroup::"
  echo "::group::logcat"
  adb logcat -d || true
  echo "::endgroup::"
  exit 1
}

# Runs the command in the other arguments once a second until it succeeds, at
# most $1 times.
wait_for() {
  local tries=$1
  shift
  for _ in $(seq "$tries"); do
    "$@" && return 0
    sleep 1
  done
  return 1
}

# Not grep -q: with pipefail, its early exit would fail the pipe on SIGPIPE.
logged() { adb logcat -d | grep -F "$1" >/dev/null; }
dead() { ! adb shell pidof "$pkg" >/dev/null; }
report_written() { adb shell run-as "$pkg" ls "$reports" | grep '\.json$' >/dev/null; }

no_reports() {
  local files
  files="$(adb shell run-as "$pkg" ls -A "$reports")" && [ -z "$files" ]
}

# Whether the queue holds a crash item of kind $1.
queued() {
  adb shell run-as "$pkg" cat shared_prefs/FlutterSharedPreferences.xml 2>/dev/null |
    python3 -c '
import json, sys, xml.etree.ElementTree as ET
try:
    prefs = ET.fromstring(sys.stdin.read())
except ET.ParseError:
    sys.exit(1)
queue = next((e.text for e in prefs if e.get("name") == "flutter.supabase_crashlytics.queue"), None)
crashes = [i for i in json.loads(queue or "[]") if i.get("type") == "crash" and i.get("kind") == sys.argv[1]]
for crash in crashes:
    print("queued:", crash["kind"], crash.get("exception_type"), crash.get("message"))
sys.exit(0 if crashes else 1)
' "$1"
}

adb install -r "$apk"
# An ANR then kills the app, as "Close app" would, instead of showing a dialog.
adb shell settings put global hide_error_dialogs 1

for kind in jvm signal anr; do
  echo "== $kind"
  adb logcat -c || true
  # FlutterActivity hands this extra to main() as its arguments.
  adb shell am start -n "$pkg/.MainActivity" --esal dart_entrypoint_args "$kind"
  wait_for 60 logged "supabase_crashlytics_example: crash $kind" ||
    fail "the app did not reach the $kind crash"
  if [ "$kind" = anr ]; then
    # A blocked main thread is an ANR only once input waits on it.
    for _ in 1 2 3; do
      adb shell input keyevent KEYCODE_SHIFT_LEFT
      sleep 1
    done
  fi
  wait_for 60 dead || fail "the app is still running after the $kind crash"
  # An ANR report is written from ApplicationExitInfo at the next launch.
  if [ "$kind" != anr ]; then
    wait_for 5 report_written || fail "no native report was written for the $kind crash"
  fi

  adb shell am start -n "$pkg/.MainActivity"
  wait_for 60 queued "$kind" ||
    fail "the relaunched app did not queue a crash of kind $kind"
  wait_for 10 no_reports ||
    fail "the relaunched app did not delete the native report of the $kind crash"
  adb shell am force-stop "$pkg"
done

echo "Every native crash was reported, converted and queued."
