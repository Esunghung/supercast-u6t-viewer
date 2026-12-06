#!/bin/zsh
# Build a self-contained SuperCastViewer.app for Apple Silicon (macOS 14+).
#   scripts/build-app.sh          → build/SuperCastViewer.app + dist/SuperCastViewer-<ver>-macos-arm64.zip
# Requires: Command Line Tools (or Xcode), Homebrew libusb (`brew install libusb`).
# libusb is copied into Contents/Frameworks, so the result runs on Macs without Homebrew.
set -euo pipefail
ROOT="${0:A:h:h}"
cd "$ROOT"
VERSION=$(cat VERSION)   # release label, e.g. 0.1.0-alpha (Info.plist keeps the numeric part)
LIBUSB="$(brew --prefix libusb 2>/dev/null || echo /opt/homebrew/opt/libusb)/lib/libusb-1.0.0.dylib"
[[ -f "$LIBUSB" ]] || { echo "libusb not found — brew install libusb"; exit 1; }

echo "• swift build (release, arm64)"
swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/SuperCastViewer"

APP="$ROOT/build/SuperCastViewer.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/SuperCastViewer"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp third_party/libusb/COPYING "$APP/Contents/Resources/libusb-COPYING.txt"

echo "• bundle libusb"
FW="$APP/Contents/Frameworks/libusb-1.0.0.dylib"
cp "$LIBUSB" "$FW"; chmod u+w "$FW"
install_name_tool -id "@rpath/libusb-1.0.0.dylib" "$FW"
OLD=$(otool -L "$APP/Contents/MacOS/SuperCastViewer" | awk '/libusb/ {print $1}')
install_name_tool -change "$OLD" "@rpath/libusb-1.0.0.dylib" "$APP/Contents/MacOS/SuperCastViewer"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/SuperCastViewer" 2>/dev/null || true
# Drop build-machine toolchain rpaths (Swift runtime comes from /usr/lib/swift on macOS 14+).
for rp in $(otool -l "$APP/Contents/MacOS/SuperCastViewer" | awk '/LC_RPATH/{getline;getline;print $2}' | grep -E "^/Library|^/Applications|^/opt"); do
  install_name_tool -delete_rpath "$rp" "$APP/Contents/MacOS/SuperCastViewer"
done
if otool -L "$APP/Contents/MacOS/SuperCastViewer" | grep -q /opt/homebrew; then
  echo "✗ binary still references Homebrew"; exit 1
fi

echo "• sign (ad-hoc)"
codesign --force --sign - "$FW"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"

mkdir -p dist
ZIP="dist/SuperCastViewer-$VERSION-macos-arm64.zip"
rm -f "$ZIP"
ditto -c -k --norsrc --noextattr --noacl --keepParent "$APP" "$ZIP"
echo "✓ $APP"
echo "✓ $ZIP"
