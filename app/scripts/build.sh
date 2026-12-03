#!/bin/bash
# Compiles the app with swiftc directly: no Xcode project or SwiftPM needed, only the Command Line
# Tools. main.swift uses top-level code (no @main).
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build-manual
# uname -m lies under Rosetta; hw.optional.arm64 reports the real hardware.
if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = "1" ]; then ARCH=arm64; else ARCH=x86_64; fi
swiftc -O -swift-version 5 \
    -target "${ARCH}-apple-macos14.4" \
    -framework AppKit -framework SwiftUI -framework EventKit -framework Carbon -framework Accelerate -framework ScreenCaptureKit -framework Vision \
    -framework CoreAudio -framework AVFoundation -framework AudioToolbox -framework UserNotifications \
    Sources/GhostNotes/*.swift \
    -o .build-manual/GhostNotes
echo "built .build-manual/GhostNotes"
