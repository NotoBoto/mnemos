#!/usr/bin/env bash
# Starts and stops the Android emulator of the CI job «Integration tests
# (Android emulator)» (.github/workflows/android-emulator.yml) without
# third-party actions. Linux runner with KVM; ANDROID_HOME set.
#
# Usage: tools/ci_emulator.sh start <system image package>
#        tools/ci_emulator.sh stop
set -euo pipefail

sdk=${ANDROID_HOME:?ANDROID_HOME is not set}
export PATH="$sdk/platform-tools:$sdk/emulator:$PATH"
avd=mnemos-ci
log=${RUNNER_TEMP:-/tmp}/emulator.log
# One place for avdmanager and the emulator (on the runner they disagreed:
# «Unknown AVD name»).
export ANDROID_AVD_HOME=${ANDROID_AVD_HOME:-$HOME/.android/avd}
mkdir -p "$ANDROID_AVD_HOME"

case "${1:-}" in
  start)
    image=${2:?usage: $0 start <system image package>}
    echo no | "$sdk/cmdline-tools/latest/bin/avdmanager" create avd \
      --force --name "$avd" --package "$image" --device pixel_6
    if [ ! -f "$ANDROID_AVD_HOME/$avd.ini" ]; then
      # An older avdmanager writes elsewhere: follow it.
      ini=$(find "$HOME" "$sdk" -name "$avd.ini" -print -quit 2>/dev/null || true)
      [ -n "$ini" ] || {
        echo "::error::avdmanager made no $avd.ini"
        ls -la "$ANDROID_AVD_HOME" "$HOME/.android" || true
        exit 1
      }
      export ANDROID_AVD_HOME=$(dirname "$ini")
    fi
    echo "AVD in $ANDROID_AVD_HOME"
    nohup emulator -avd "$avd" -no-window -no-snapshot -gpu swiftshader_indirect \
      -noaudio -no-boot-anim -camera-back none -camera-front none \
      > "$log" 2>&1 &
    pid=$!
    # Boot: at most 10 minutes; a dead emulator ends the wait at once.
    end=$((SECONDS + 600))
    until [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; do
      if ! kill -0 "$pid" 2>/dev/null; then
        echo "::error::the emulator exited"
        tail -50 "$log"
        exit 1
      fi
      if [ "$SECONDS" -ge "$end" ]; then
        echo "::error::the emulator did not boot within 10 minutes"
        tail -50 "$log"
        exit 1
      fi
      sleep 5
    done
    # The package manager answers a little after the boot flag.
    until adb shell pm path android > /dev/null 2>&1; do
      if ! kill -0 "$pid" 2>/dev/null || [ "$SECONDS" -ge "$end" ]; then
        echo "::error::the package manager did not answer"
        tail -50 "$log"
        exit 1
      fi
      sleep 2
    done
    adb shell input keyevent 82 || true
    for a in window_animation_scale transition_animation_scale animator_duration_scale; do
      adb shell settings put global "$a" 0
    done
    echo "booted in ${SECONDS}s: $(adb get-serialno)"
    ;;
  stop)
    adb emu kill > /dev/null 2>&1 || true
    tail -20 "$log" 2>/dev/null || true
    ;;
  *)
    echo "usage: $0 start <system image package> | stop" >&2
    exit 2
    ;;
esac
