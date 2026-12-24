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

echo "built: $BUILD/plexsat-probe, $BUILD/plexsat-tests"
