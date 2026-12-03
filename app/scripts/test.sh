#!/bin/bash
# Builds every app source except main.swift together with Tests/*.swift and runs the checks.
# GHOSTNOTES_HOME points at a temp folder so tests never touch real recordings or logs.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build-manual
if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = "1" ]; then ARCH=arm64; else ARCH=x86_64; fi
SOURCES=()
for f in Sources/GhostNotes/*.swift; do
    [ "$(basename "$f")" = "main.swift" ] || SOURCES+=("$f")
done
swiftc -Onone -swift-version 5 \
    -target "${ARCH}-apple-macos14.4" \
    -framework AppKit -framework SwiftUI -framework EventKit -framework Carbon -framework Accelerate -framework ScreenCaptureKit -framework Vision \
    -framework CoreAudio -framework AVFoundation -framework AudioToolbox -framework UserNotifications \
    "${SOURCES[@]}" Tests/*.swift \
    -o .build-manual/GhostNotesTests
HOME_DIR="$(mktemp -d)"
trap 'rm -rf "$HOME_DIR"' EXIT
GHOSTNOTES_HOME="$HOME_DIR" .build-manual/GhostNotesTests
