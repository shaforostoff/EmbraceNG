#!/bin/bash
#
# Builds and runs the checks on what a set depends on from one track to the
# next: that Declick's read-ahead stays the same however many tracks have
# played, and that a file cut short or damaged ends or fails instead of playing
# silence.
#
# No window server and no audio device.  It writes its files into $TMPDIR and
# removes them on the way out.
#
# Usage: Tests/run-playback-tests.sh

set -uo pipefail

cd "$(dirname "$0")/.."

CXX_SRC="Tests/PlaybackTests.mm \
         Source/RestorationAudioUnit.mm \
         Source/declick_core.cpp \
         Source/dehum_core.cpp"

OBJC_SRC="Source/HugAudioSource.m \
          Source/HugAudioFile.m \
          Source/HugProtectedBuffer.m \
          Source/HugAudioSettings.m \
          Source/HugError.m \
          Source/HugUtils.m \
          Source/Log.m \
          Source/ParameterFormView.m"

DIR="${TMPDIR:-/tmp}/playback-tests-build"
OUT="$DIR/playback-tests"

rm -rf "$DIR"
mkdir -p "$DIR"

echo "### building"

OBJECTS=""
PIDS=""

# Side by side, because the cores take a while each
for src in $CXX_SRC; do
    obj="$DIR/$(basename "$src").o"

    # The app gets EmbraceLog() from its prefix header, which brings in more of
    # the app than this links.  The cores are plain C++ and want neither.
    EXTRA=""
    if [ "${src##*.}" = "mm" ]; then EXTRA="-include Source/Log.h"; fi

    clang++ -c -o "$obj" "$src" -fobjc-arc -std=c++17 -O2 -g -Wall -ISource $EXTRA &
    PIDS="$PIDS $!"
    OBJECTS="$OBJECTS $obj"
done

for src in $OBJC_SRC; do
    obj="$DIR/$(basename "$src").o"
    clang -c -o "$obj" "$src" -fobjc-arc -O1 -g -Wall -ISource -include Source/Prefix.pch &
    PIDS="$PIDS $!"
    OBJECTS="$OBJECTS $obj"
done

for pid in $PIDS; do
    wait "$pid" || { echo "build failed"; exit 1; }
done

clang++ -o "$OUT" $OBJECTS \
    -fobjc-arc \
    -framework Cocoa -framework AudioToolbox -framework AVFoundation -framework CoreAudioKit -framework CoreAudio \
    || { echo "link failed"; exit 1; }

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
