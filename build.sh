#!/bin/bash
# Builds plexsat.
#
# This calls swiftc directly instead of using `swift build` or `xcodebuild`,
# because on this machine both of those are broken: they load
# CoreDevice.framework, which references a symbol (_XPCTypeBool) that the
# installed Mercury.framework does not export, so every invocation dies before
# it compiles anything. The compiler itself is fine -- only the driver wrappers
# that shell out to xcrun are affected. If Xcode is ever repaired, this can
# become a normal Package.swift build.
set -euo pipefail

TOOLCHAIN=/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin
SDK=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
TARGET=arm64-apple-macosx14.0
BUILD=build

[ -x "$TOOLCHAIN/swiftc" ] || { echo "no swiftc at $TOOLCHAIN" >&2; exit 1; }
[ -d "$SDK" ] || { echo "no SDK at $SDK" >&2; exit 1; }

mkdir -p "$BUILD"

echo "==> Core"
env -u DEVELOPER_DIR -u SDKROOT "$TOOLCHAIN/swiftc" \
  -sdk "$SDK" -target "$TARGET" \
  -emit-module -emit-library -static \
  -module-name Core \
  -emit-module-path "$BUILD/Core.swiftmodule" \
  -o "$BUILD/libCore.a" \
  Sources/Core/*.swift

echo "==> plexsat-probe (read-only CLI harness)"
env -u DEVELOPER_DIR -u SDKROOT "$TOOLCHAIN/swiftc" \
  -sdk "$SDK" -target "$TARGET" \
  -I "$BUILD" -L "$BUILD" -lCore \
  -o "$BUILD/plexsat-probe" \
  Sources/CLI/main.swift

echo "==> plexsat-tests"
env -u DEVELOPER_DIR -u SDKROOT "$TOOLCHAIN/swiftc" \
  -sdk "$SDK" -target "$TARGET" \
  -I "$BUILD" -L "$BUILD" -lCore \
  -o "$BUILD/plexsat-tests" \
  Sources/Tests/main.swift

# ---------------------------------------------------------------- app bundle

APP="$BUILD/plexsat.app"
VERSION="0.1.0"

echo "==> plexsat.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"

env -u DEVELOPER_DIR -u SDKROOT "$TOOLCHAIN/swiftc" \
  -sdk "$SDK" -target "$TARGET" \
  -I "$BUILD" -L "$BUILD" -lCore \
  -parse-as-library \
  -o "$APP/Contents/MacOS/plexsat" \
  Sources/App/*.swift

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>plexsat</string>
  <key>CFBundleIdentifier</key><string>io.plexsat.app</string>
  <key>CFBundleName</key><string>plexsat</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <!-- Menu bar only: no Dock icon, no main window. -->
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string></string>
</dict>
</plist>
PLIST
printf 'APPL????' > "$APP/Contents/PkgInfo"

# The bundled rsync. Built separately because it is slow and changes rarely;
# tools/build-rsync.sh produces it and refuses to emit one that is not
# portable.
RSYNC_BIN=".build/rsync/rsync-universal"
if [ -x "$RSYNC_BIN" ]; then
  cp "$RSYNC_BIN" "$APP/Contents/Helpers/rsync"
  chmod 755 "$APP/Contents/Helpers/rsync"
  echo "    bundled rsync: $("$APP/Contents/Helpers/rsync" --version | head -1)"
else
  echo "    WARNING: no rsync at $RSYNC_BIN -- run tools/build-rsync.sh." >&2
  echo "    The app will build, but file transfer will refuse to start." >&2
fi

echo "built: $BUILD/plexsat-probe, $BUILD/plexsat-tests, $APP"
