#!/bin/bash
# p2p/android-trial/run.sh — on a running emulator: the app reaches the "PC"
# on this machine (peer.py) directly.
set -u
cd "$(dirname "$0")"
python3 peer.py "$1" > peer.log 2>&1 &
for _ in $(seq 30); do [ -s peer.txt ] && break; sleep 1; done
adb install -r build/outputs/apk/debug/trial-debug.apk || adb install -r build/outputs/apk/debug/*.apk
adb logcat -c
adb shell am start -n io.github.lixuedenon.keepnear.trial/io.github.lixuedenon.keepnear.Trial -e peer "$(cat peer.txt)"
for _ in $(seq 100); do
  r=$(adb logcat -d -s KNTRIAL | grep RESULT) && break
  sleep 2
done
echo "${r:-no answer}"
cat peer.log
case "$r" in *"RESULT OK"*) echo "::notice::Android $(adb shell getprop ro.build.version.release | tr -d '\r'): direct" ;; *) adb logcat -d | grep -iE "rust|panic|AndroidRuntime|DEBUG  |avc.*trial" | tail -80; exit 1 ;; esac
