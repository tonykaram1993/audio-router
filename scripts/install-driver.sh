#!/bin/bash
# Builds the driver and copies it to /Library/Audio/Plug-Ins/HAL, after asking.
#
# macOS loads audio drivers when it starts, so the Mac has to restart afterwards.
set -euo pipefail
cd "$(dirname "$0")/.."

folder="/Library/Audio/Plug-Ins/HAL"
target="$folder/AudioRouter.driver"
# Next to the folder that macOS loads drivers from, so that it never sees half a driver.
new="/Library/Audio/Plug-Ins/AudioRouter.driver.new"
old="/Library/Audio/Plug-Ins/AudioRouter.driver.old"
identifier="local.audio-router.driver"

make -C driver test

if [[ -e "$target" ]]; then
    found="$(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist" || true)"
    if [[ "$found" != "$identifier" ]]; then
        echo "$target belongs to something else ($found). Nothing was changed." >&2
        exit 1
    fi
fi

echo
echo "This copies the Router driver to $target. It needs your password."
read -r -p "Install it? [y/N] " answer
[[ "$answer" == [yY] ]] || { echo "Nothing was changed."; exit 1; }

sudo rm -rf "$new" "$old"
sudo mkdir -p "$folder"
sudo ditto --norsrc --noextattr build/AudioRouter.driver "$new"
sudo chown -R root:wheel "$new"
sudo chmod -R u=rwX,go=rX "$new"
codesign --verify --strict "$new"
if [[ -e "$target" ]]; then sudo mv "$target" "$old"; fi
sudo mv "$new" "$target"
sudo rm -rf "$old"
echo "Installed. Restart the Mac to load it."
