#!/bin/bash
# Builds and tests the engine, then builds and signs build/Redline.app
set -euo pipefail
cd "$(dirname "$0")"; mkdir -p build/Redline.app/Contents/{MacOS,Resources}
clang++ -std=c++20 -O2 -Wall -Wextra -c Engine.cpp -o build/Engine.o
clang++ -std=c++20 -O2 -Wall test.cpp build/Engine.o -framework CoreAudio -o build/test && build/test
swiftc -O -parse-as-library Watchdog.swift Controls.swift watchdog_test.swift -o build/watchdog_test && build/watchdog_test
swiftc -O -swift-version 5 -target arm64-apple-macosx26.0 -import-objc-header Engine.h main.swift Audio.swift Supervisor.swift Watchdog.swift Apps.swift Calibration.swift Controls.swift Keys.swift Logo.swift UI.swift build/Engine.o -lc++ -o build/Redline.app/Contents/MacOS/Redline
cp Info.plist build/Redline.app/Contents/
cp AppIcon.icns build/Redline.app/Contents/Resources/  # drawn by: Redline icon <folder>, then iconutil
[ -f fit.txt ] && cp fit.txt build/Redline.app/Contents/Resources/
codesign --force --sign "${SIGN_ID:-Apple Development}" build/Redline.app
for n in A B; do  # players for the per-app test
  d=build/Tone$n.app/Contents; mkdir -p $d/MacOS; swiftc -O tools/tone.swift -o $d/MacOS/Tone$n
  sed "s/local.redline.test/local.redline.tone$(echo $n | tr AB ab)/; s/>Redline</>Tone$n</g" Info.plist > $d/Info.plist; codesign --force --sign - build/Tone$n.app
done
echo built
