#!/bin/bash
# Tests the copying code using a temporary folder and two small disk images.
# Everything it makes is removed at the end.
set -euo pipefail
cd "$(dirname "$0")"

WORK="$(mktemp -d /tmp/copydone-test.XXXXXX)"
cleanup() {
    cd /
    for name in apfs exfat; do
        hdiutil detach -quiet -force "$WORK/$name" 2>/dev/null || true
    done
    # Stop here rather than delete through a disk image that is still attached.
    if mount | grep -F "$WORK/" >/dev/null; then
        echo "Could not detach a test disk image. Left in place: $WORK"
        return
    fi
    chflags -R nouchg "$WORK" 2>/dev/null || true
    chmod -R u+w "$WORK" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

echo "Building the tests..."
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos12.0" \
    ../../Sources/CopyDone/*.swift UnfinishedCopies.swift main.swift -o "$WORK/selftest"

mkdir "$WORK/same" "$WORK/apfs" "$WORK/exfat" "$WORK/files"
hdiutil create -quiet -size 500m -fs APFS -volname CopyDoneTestA "$WORK/a.dmg"
hdiutil create -quiet -size 500m -fs ExFAT -volname CDTESTB "$WORK/b.dmg"
hdiutil attach -quiet -nobrowse -mountpoint "$WORK/apfs" "$WORK/a.dmg"
hdiutil attach -quiet -nobrowse -mountpoint "$WORK/exfat" "$WORK/b.dmg"

"$WORK/selftest" "$WORK/files" "$WORK/same" "$WORK/apfs" "$WORK/exfat"
