#!/bin/bash
# Builds "build/Audio Router.app". Installs nothing.
#
# The app is signed ad hoc, so macOS asks for the microphone permission again after every
# build. To avoid that, set SIGN_IDENTITY to the name of a code signing certificate of yours.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product AudioRouter
app="build/Audio Router.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp app/Info.plist "$app/Contents/Info.plist"
cp "$(swift build -c release --show-bin-path)/AudioRouter" "$app/Contents/MacOS/AudioRouter"
plutil -lint -s "$app/Contents/Info.plist"
codesign --force --sign "${SIGN_IDENTITY:--}" --timestamp=none "$app"
codesign --verify --strict "$app"
echo "Built $app"
