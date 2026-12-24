#!/bin/bash
# Builds Minder.app next to this script.   ./build.sh        build and open
#   ./build.sh test      run the tests
#   ./build.sh install   test, build, then put it in Applications and open it
set -euo pipefail
# The bundle identifier in Info.plist keeps the old name on purpose, so settings carry over.
cd "$(dirname "$0")"
if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Apple's command line tools are needed. Run:  xcode-select --install"; exit 1
fi
run_tests() {
  local tmp; tmp=$(mktemp -d)
  xcrun swiftc -swift-version 5 Sources/Core/*.swift Sources/NameFixer/Core.swift Sources/NameFixer/ScanSelection.swift Tests/main.swift -o "$tmp/tests"
  "$tmp/tests"
  rm -rf "$tmp"
  bash Tests/CopyDone/test.sh
}
mode=${1:-}
if [ "$mode" = test ]; then run_tests; exit; fi
if [ "$mode" = install ]; then run_tests; fi
app=Minder.app
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
for arch in arm64 x86_64; do
  echo "Building for ${arch}..."
  xcrun swiftc -swift-version 5 -O -parse-as-library -target "$arch-apple-macos13.0" \
    Sources/Core/*.swift Sources/CopyDone/*.swift Sources/NameFixer/*.swift Sources/App/*.swift -o "$work/Minder-$arch"
done
lipo -create "$work/Minder-arm64" "$work/Minder-x86_64" -output "$work/Minder"
cp "$work/Minder" "$app/Contents/MacOS/Minder"
cp Info.plist "$app/Contents/Info.plist"
cp Minder.icns "$app/Contents/Resources/Minder.icns"
xattr -cr "$app"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
rm -f Minder.zip; ditto -c -k --keepParent "$app" Minder.zip      # for sharing
echo "Built $PWD/$app"
if [ "$mode" != install ]; then open "$app"; exit; fi

# Quit whichever version is open, under its present name or an earlier one.
is_open() { pgrep -xi minder >/dev/null || pgrep -xi mfinder >/dev/null || pgrep -x Holdfast >/dev/null; }
if is_open; then
  osascript -e 'quit app id "local.holdfast.app"' >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do is_open || break; sleep 1; done
  if is_open; then echo "The app is still open, so nothing was installed. Quit it, then run this again."; exit 1; fi
fi
target="/Applications/$app"
rm -rf "$target"          # the previous version of this app only
ditto "$app" "$target"
# Two copies sharing one identifier confuse macOS, so remove this app's copy under its earlier name.
old=/Applications/Mfinder.app
if [ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$old/Contents/Info.plist" 2>/dev/null)" = local.holdfast.app ]; then
  rm -rf "$old"; echo "Removed the earlier Mfinder.app"
fi
echo "Installed $target"
open "$target"
