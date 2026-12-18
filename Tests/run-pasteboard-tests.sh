#!/bin/bash
#
# Builds and runs the checks on foobar2000's pasteboard type: which file each
# form of location names, whatever characters are in its path.
#
# No window server and no audio device.  It uses a pasteboard of its own, writes
# its files into $TMPDIR and removes them on the way out.
#
# Usage: Tests/run-pasteboard-tests.sh

set -uo pipefail

cd "$(dirname "$0")/.."

DIR="${TMPDIR:-/tmp}/pasteboard-tests-build"
OUT="$DIR/pasteboard-tests"

rm -rf "$DIR"
mkdir -p "$DIR"

echo "### building"

clang -o "$OUT" \
    Tests/PasteboardTests.m Source/MusicAppManager.m Source/TrackKeys.m Source/Log.m Source/HugUtils.m \
    -fobjc-arc -O1 -g -Wall -Wno-deprecated-declarations -ISource -include Source/Prefix.pch \
    -framework Cocoa -framework AudioToolbox -framework AVFoundation \
    || { echo "build failed"; exit 1; }

echo
echo "### running"
"$OUT"
STATUS=$?

echo
if [ "$STATUS" -eq 0 ]; then
    echo "### passed"
else
    echo "### FAILURES -- see above"
fi
exit "$STATUS"
