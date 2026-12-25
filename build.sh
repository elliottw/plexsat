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
  Sources/CLI/*.swift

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
  <!-- Shown by macOS the first time file sync reads the library folder. -->
  <key>NSRemovableVolumesUsageDescription</key>
  <string>plexsat keeps the library folder on this drive in step with your canonical Plex server.</string>
  <key>NSNetworkVolumesUsageDescription</key>
  <string>plexsat keeps the library folder on this volume in step with your canonical Plex server.</string>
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

# Sign the bundle, rsync included (--deep covers nested code).
#
# This is not about Gatekeeper -- a self-signed certificate does not satisfy
# it. It is about the Keychain. An ACL pins to the designated requirement, and
# an ad-hoc signature's requirement is the binary's own hash, so every rebuild
# looks like a different program and macOS re-prompts for token access. Signing
# with a certificate makes the requirement
#     identifier "io.plexsat.app" and certificate leaf = H"..."
# which is stable across rebuilds.
#
# Shipping to anyone else needs a Developer ID and notarisation instead.
SIGN_ID="${PLEXSAT_SIGN_ID:-plexsat dev}"
if /usr/bin/security find-certificate -c "$SIGN_ID" >/dev/null 2>&1; then
  /usr/bin/codesign --force --deep -s "$SIGN_ID" "$APP" 2>&1 | sed 's/^/    /'
  echo "    signed with: $SIGN_ID"
  /usr/bin/codesign --verify --strict "$APP" || {
    echo "    WARNING: the signature does not verify" >&2; }
else
  echo "    not signed: no certificate named '$SIGN_ID'." >&2
  echo "    The app works, but macOS will ask for Keychain access after each build." >&2
  echo "    Make one in Keychain Access > Certificate Assistant (Code Signing, self-signed)." >&2
fi

echo "built: $BUILD/plexsat-probe, $BUILD/plexsat-tests, $APP"
