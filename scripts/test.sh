#!/bin/bash
# Runs all tests side by side. They use made up devices and leave the Mac's audio alone.
set -uo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
logs="$(mktemp -d)"

make -C driver -j2 test > "$logs/driver" 2>&1 & driver=$!
make -C Tests/RouterRTTests -j3 test > "$logs/engine" 2>&1 & engine=$!
swift test > "$logs/logic" 2>&1 & logic=$!

status=0
wait "$driver" || { status=1; echo "driver: FAILED"; tail -40 "$logs/driver"; }
wait "$engine" || { status=1; echo "engine: FAILED"; tail -40 "$logs/engine"; }
wait "$logic" || { status=1; echo "logic: FAILED"; tail -60 "$logs/logic"; }
grep -h -E 'checks passed|Test run with' "$logs"/*
rm -rf "$logs"
exit "$status"
