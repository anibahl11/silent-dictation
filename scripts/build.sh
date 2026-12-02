#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
bin="$(swift build -c release --show-bin-path)/SilentDictation"
app="$PWD/dist/Silent Dictation.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin" "$app/Contents/MacOS/SilentDictation"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
install -m 644 Resources/whistle.py "$app/Contents/Resources/whistle.py"

identity="${SILENT_DICTATION_SIGNING_IDENTITY:--}"
codesign --force --sign "$identity" "$app"
if [ "$identity" = "-" ]; then
    echo "note: ad-hoc signed. macOS may ask again for Accessibility/Motion/Microphone after each rebuild." >&2
    echo "      Set SILENT_DICTATION_SIGNING_IDENTITY to a stable certificate to keep them (see README)." >&2
fi
printf '%s\n' "$app"
