#!/bin/bash
# Build, copy to ~/Applications, and relaunch.
set -euo pipefail
cd "$(dirname "$0")/.."

./scripts/build.sh >/dev/null
target="$HOME/Applications/Silent Dictation.app"
mkdir -p "$HOME/Applications"
if pgrep -x SilentDictation >/dev/null; then
    osascript -e 'quit app "Silent Dictation"' >/dev/null 2>&1 || pkill -x SilentDictation || true
    sleep 1
fi
rm -rf "$target"
ditto "dist/Silent Dictation.app" "$target"
open "$target"
printf 'Installed %s\n' "$target"
