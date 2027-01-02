#!/bin/bash
# Builds the app, moves it to /Applications and opens it. Run it again to update.
#
# A running Audio Router is asked to quit first, which puts macOS back on real devices.
set -euo pipefail
cd "$(dirname "$0")/.."

built="build/Audio Router.app"
target="/Applications/Audio Router.app"
identifier="local.audio-router.app"
# Aside, but on the same disk, so that swapping takes no time. Without ".app" in the names,
# macOS does not take these for apps.
work="/Applications/.audio-router-install"

if [[ -e "$target" ]]; then
    found="$(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist" || true)"
    if [[ "$found" != "$identifier" ]]; then
        echo "$target belongs to something else ($found). Nothing was changed." >&2
        exit 1
    fi
fi

scripts/build-app.sh

rm -rf "$work"
mkdir "$work"
ditto "$built" "$work/new"
codesign --verify --strict "$work/new"

# Only this app, from any folder. `swift run` and copies started with options are left alone.
running() { ps -xo pid=,command= | awk '/\/Audio Router\.app\/Contents\/MacOS\/AudioRouter$/ { print $1 }'; }
for pid in $(running); do
    echo "Quitting Audio Router ($pid)"
    kill "$pid"
done
for _ in {1..50}; do
    [[ -z "$(running)" ]] && break
    sleep 0.2
done
if [[ -n "$(running)" ]]; then
    rm -rf "$work"
    echo "Audio Router did not quit. Quit it yourself and try again. Nothing was installed." >&2
    exit 1
fi

if [[ -e "$target" ]]; then mv "$target" "$work/old"; fi
mv "$work/new" "$target"
# A second copy would confuse Spotlight and "Open at login".
rm -rf "$work" "$built"

# macOS ties "Open at login" to the folder and the exact build that turned it on, and then refuses
# changes from any other. So when it is on, turn it on again for this build.
osascript - "$target" >/dev/null <<'END' || echo "Could not renew \"Open at login\". Check it in System Settings, under Login Items." >&2
on run {target}
    tell application "System Events"
        if exists login item "Audio Router" then
            delete login item "Audio Router"
            make login item at end with properties {path:target, hidden:false}
        end if
    end tell
end run
END

open "$target"
echo "Installed $target"
