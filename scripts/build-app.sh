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
# Put together aside and swapped in at the end. If macOS looks for the icon while the app is
# missing, it can keep showing a blank one in notifications, also after the next build.
new="build/new/app"
rm -rf build/new
mkdir -p "$new/Contents/MacOS" "$new/Contents/Resources"
cp app/AppIcon.icns "$new/Contents/Resources/AppIcon.icns"
cp app/Info.plist "$new/Contents/Info.plist"
cp "$(swift build -c release --show-bin-path)/AudioRouter" "$new/Contents/MacOS/AudioRouter"
plutil -lint -s "$new/Contents/Info.plist"
identity="${SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    identity="Audio Router Local Signing"
    security find-certificate -c "$identity" >/dev/null 2>&1 || identity="-"
fi
codesign --force --sign "$identity" --timestamp=none "$new"
codesign --verify --strict "$new"
if [[ -e "$app" ]]; then mv "$app" build/new/old; fi
mv "$new" "$app"
rm -rf build/new
echo "Built $app"
