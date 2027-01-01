#!/bin/bash
# Builds "build/Audio Router.app". Installs nothing.
#
# Without a certificate the app is signed ad hoc, and macOS asks for the microphone permission
# again after every build. scripts/create-certificate.sh makes one. To use another, set
# SIGN_IDENTITY to its name.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product AudioRouter
app="build/Audio Router.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp app/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp app/Info.plist "$app/Contents/Info.plist"
cp "$(swift build -c release --show-bin-path)/AudioRouter" "$app/Contents/MacOS/AudioRouter"
plutil -lint -s "$app/Contents/Info.plist"
identity="${SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    identity="Audio Router Local Signing"
    security find-certificate -c "$identity" >/dev/null 2>&1 || identity="-"
fi
codesign --force --sign "$identity" --timestamp=none "$app"
codesign --verify --strict "$app"
echo "Built $app"
