#!/usr/bin/env bash
# Runs inside the Android emulator job on CI. A LocalFiles server (the Kotlin CLI) is already
# listening on the host at port 47999; the emulator reaches the host at 10.0.2.2.
set -uxo pipefail
cd "$(dirname "$0")/.."
mkdir -p ../out/screens
adb wait-for-device
adb shell settings put global window_animation_scale 0
adb shell settings put global transition_animation_scale 0
adb shell settings put global animator_duration_scale 0
adb shell rm -rf /sdcard/Download/lf-screens

./gradlew --no-daemon connectedDebugAndroidTest \
  -Pandroid.testInstrumentationRunnerArguments.lfHost=10.0.2.2 \
  -Pandroid.testInstrumentationRunnerArguments.lfPort=47999 \
  -Pandroid.testInstrumentationRunnerArguments.lfPin=4321
status=$?

adb pull /sdcard/Download/lf-screens ../out/screens/ || true
cp -r app/build/reports/androidTests/connected ../out/screens/test-report 2>/dev/null || true

# Smoke-test the minified release APK: install, launch, check it's still running.
adb install -r app/build/outputs/apk/release/app-release.apk || status=1
adb logcat -c
adb shell am start -W -n app.localfiles/.ui.MainActivity
sleep 8
adb exec-out screencap -p > ../out/screens/release-launch.png
if ! adb shell pidof app.localfiles; then
  echo "::error::The release APK crashed on launch"
  status=1
fi
adb logcat -d -s AndroidRuntime:E > ../out/screens/release-crash-log.txt || true
cat ../out/screens/release-crash-log.txt
# Print the screenshots into the log too (base64), since artifact downloads aren't always reachable.
for f in ../out/screens/lf-screens/*.png ../out/screens/*.png; do
  [ -f "$f" ] && { echo "::group::screenshot $(basename "$f")"; echo "LFSHOT $(basename "$f") $(base64 -w0 "$f")"; echo "::endgroup::"; }
done
exit $status
