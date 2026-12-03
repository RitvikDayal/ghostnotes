#!/bin/bash
# Assemble + sign GhostNotes.app from the swiftc build (scripts/build.sh).
# One-time cert: Keychain Access → Certificate Assistant → Create a Certificate…
#   Name "GhostNotes Dev", Identity Type: Self-Signed Root, Certificate Type: Code Signing.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${APP:-$HOME/Applications/GhostNotes.app}"  # the release workflow packages into dist/
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build-manual/GhostNotes "$APP/Contents/MacOS/"
cp Info.plist "$APP/Contents/"
# A stable identity keeps macOS microphone and system-audio permissions across rebuilds; ad-hoc
# signing changes the app's identity on every build and silently voids them.
if codesign --force --sign "GhostNotes Dev" "$APP"; then
    echo "signed with GhostNotes Dev identity"
elif [ "${ALLOW_ADHOC:-0}" = "1" ]; then
    echo "WARNING: signing ad-hoc; audio permissions will reset on every rebuild"
    codesign --force --sign - "$APP"
else
    echo "ERROR: 'GhostNotes Dev' signing identity not found (see docs/signing.md), or set ALLOW_ADHOC=1" >&2
    exit 1
fi
echo "installed $APP"
[ "${SKIP_AGENT:-0}" = "1" ] && exit 0  # packaging only, no LaunchAgent

# Crash-relaunch LaunchAgent: restarts GhostNotes if it crashes/is killed (SuccessfulExit=false),
# and does NOT relaunch after a clean quit (exit 0 counts as "successful"). RunAtLoad=false means
# it will NOT launch at login/boot — login-item duty belongs to SMAppService, see LoginItem.swift.
# Quirk: `launchctl bootstrap` of a job that has never run launches it immediately regardless of
# RunAtLoad, so running this script (re)launches the app once as a side effect of install/update.
LABEL=io.github.ritvikdayal.ghostnotes
PLIST=~/Library/LaunchAgents/$LABEL.plist
mkdir -p ~/Library/LaunchAgents
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array><string>$APP/Contents/MacOS/GhostNotes</string></array>
    <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
    <key>RunAtLoad</key><false/>
</dict></plist>
EOF
UID_GUI="gui/$(id -u)"
launchctl bootout "$UID_GUI/$LABEL" 2>/dev/null || true
launchctl bootstrap "$UID_GUI" "$PLIST"
echo "loaded LaunchAgent $LABEL"
