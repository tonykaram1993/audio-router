#!/bin/bash
# Removes the driver, after asking. Quit Audio Router first, so that macOS is back on a real
# output and microphone.
set -euo pipefail

target="/Library/Audio/Plug-Ins/HAL/AudioRouter.driver"
if [[ ! -e "$target" ]]; then
    echo "The driver is not installed."
    exit 0
fi
found="$(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist" || true)"
if [[ "$found" != "local.audio-router.driver" ]]; then
    echo "$target belongs to something else ($found). Nothing was changed." >&2
    exit 1
fi
read -r -p "Remove $target? [y/N] " answer
[[ "$answer" == [yY] ]] || { echo "Nothing was changed."; exit 1; }
sudo rm -rf "$target"
echo "Removed. Restart the Mac to unload it."
