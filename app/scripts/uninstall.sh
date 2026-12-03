#!/bin/bash
# Undoes `make install`: quits GhostNotes, unloads its crash-relaunch agent and moves the app and the
# agent's plist to the Trash. Recordings, meetings, settings, logs and vault notes are kept.
set -euo pipefail
LABEL=io.github.ritvikdayal.ghostnotes
APP=~/Applications/GhostNotes.app
PLIST=~/Library/LaunchAgents/$LABEL.plist

# A normal quit, so a recording in progress is kept as an unsaved recording rather than cut off.
osascript -e 'tell application id "io.github.ritvikdayal.ghostnotes" to quit' 2>/dev/null || true
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true

to_trash() {
    [ -e "$1" ] || return 0
    local dest
    dest=~/.Trash/"$(basename "$1")-$(date +%Y%m%d-%H%M%S)"
    mv "$1" "$dest"
    echo "moved $1 to the Trash"
}
to_trash "$PLIST"
to_trash "$APP"

cat <<EOF
Kept:
  ~/Library/Application Support/GhostNotes   recordings, meetings, config.yaml
  ~/Library/Logs/GhostNotes                  logs
  your vault                                 notes and key-moment pictures
Optional:
  tccutil reset All $LABEL                   forget the microphone, audio, calendar and screen permissions
  docs/signing.md                            remove the "GhostNotes Dev" signing identity
EOF
