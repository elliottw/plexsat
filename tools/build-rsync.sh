#!/bin/bash
# Build a self-contained universal GNU rsync for bundling inside plexsat.app.
#
# Why we bundle rsync at all:
#   macOS ships openrsync (protocol 29), which lacks --info=progress2 and
#   --append-verify.  plexsat needs both: progress2 to drive the UI, and
#   append-verify to resume a part-transferred media file without re-reading
#   the whole thing.  So we ship our own.
#
# Three macOS-specific workarounds, all load-bearing (see README):
#   1. `make`, `otool`, `install_name_tool` on PATH are xcrun shims that invoke
#      xcodebuild.  xcodebuild is broken on this machine (CoreDevice wants a
#      symbol Mercury.framework no longer exports), so we call the real
#      binaries inside Xcode.app directly.
#   2. Homebrew's gawk 5.4.0 has a broken gsub() -- it reports 0 replacements
#      and changes nothing, while sub() works.  rsync generates several headers
#      with gsub-based awk scripts and silently produces empty ones.  We pin
#      AWK=/usr/bin/awk (BSD awk), which is correct.
#   3. CPPFLAGS must carry -isysroot as well as CFLAGS.  configure runs some
#      probes through the preprocessor only; without it they fail to find
#      sys/types.h, and rsync quietly falls back to its bundled getaddrinfo,
#      which no longer compiles under clang 21.
set -euo pipefail

RSYNC_VERSION="${RSYNC_VERSION:-3.5.2}"
# Verified 2026-12-24: byte-identical from download.samba.org and the
# RsyncProject GitHub release, GPG signature valid.
RSYNC_SHA256="a10d591825251e070f74c98df3daad195def4ed81b4a2de16169026aea33f6c8"
MIN_MACOS="${MIN_MACOS:-11.0}"

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${1:-$REPO/.build/rsync}"
OUT="${2:-$REPO/.build/rsync/rsync-universal}"

# Xcode's real tools, bypassing the broken xcrun shims (workaround 1).
unset DEVELOPER_DIR SDKROOT
XC=/Applications/Xcode.app/Contents/Developer
SDK="$XC/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
CLANG="$XC/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"
MAKE="$XC/usr/bin/make"
LIPO="$XC/Toolchains/XcodeDefault.xctoolchain/usr/bin/lipo"
OTOOL="$XC/Toolchains/XcodeDefault.xctoolchain/usr/bin/otool"
for t in "$CLANG" "$MAKE" "$LIPO" "$OTOOL"; do
  [ -x "$t" ] || { echo "missing required tool: $t" >&2; exit 1; }
done
[ -d "$SDK" ] || { echo "missing SDK: $SDK" >&2; exit 1; }

TARBALL="rsync-$RSYNC_VERSION.tar.gz"
mkdir -p "$WORK"

if [ ! -f "$WORK/$TARBALL" ]; then
  echo "==> fetching $TARBALL"
  curl -fsSL "https://download.samba.org/pub/rsync/$TARBALL" -o "$WORK/$TARBALL"
fi

echo "==> verifying checksum"
echo "$RSYNC_SHA256  $WORK/$TARBALL" | shasum -a 256 -c - \
  || { echo "CHECKSUM MISMATCH -- refusing to build" >&2; exit 1; }

ARCHES=(arm64 x86_64)
SLICES=()
for arch in "${ARCHES[@]}"; do
  echo "==> building $arch"
  B="$WORK/build-$arch"
  rm -rf "$B"; mkdir -p "$B"
  tar -xzf "$WORK/$TARBALL" -C "$B" --strip-components=1
  (
    cd "$B"
    FLAGS="-isysroot $SDK -target $arch-apple-macos$MIN_MACOS"
    export CC="$CLANG"
    export CPPFLAGS="$FLAGS"           # workaround 3
    export CFLAGS="$FLAGS -O2"
    export LDFLAGS="$FLAGS"
    ./configure --prefix=/usr/local \
      AWK=/usr/bin/awk \
      --host="$arch-apple-darwin" --build="$(uname -m)-apple-darwin" \
      --with-included-popt --with-included-zlib \
      --disable-zstd --disable-lz4 --disable-xxhash --disable-openssl \
      --disable-md2man --disable-acl-support --disable-xattr-support \
      --disable-idn \
      > configure.log 2>&1

    # Guard against workaround 3 silently regressing.
    grep -q '^#define HAVE_GETADDRINFO' config.h \
      || { echo "configure did not detect getaddrinfo -- CPPFLAGS wrong?" >&2; exit 1; }

    "$MAKE" -j"$(sysctl -n hw.ncpu)" > make.log 2>&1
  )
  SLICES+=("$B/rsync")
done

echo "==> lipo -> universal"
mkdir -p "$(dirname "$OUT")"
"$LIPO" -create "${SLICES[@]}" -output "$OUT"

echo "==> verifying the result"
"$LIPO" -info "$OUT"

# Nothing outside /usr/lib may be linked, or the binary breaks on a Mac
# without Xcode or Homebrew.
# otool -L on a fat binary prints a header line per architecture, so select
# only real dependency lines -- the ones carrying a compatibility version.
BAD=$("$OTOOL" -L "$OUT" \
  | grep 'compatibility version' \
  | awk '{print $1}' \
  | sort -u \
  | grep -v '^/usr/lib/' || true)
if [ -n "$BAD" ]; then
  echo "REFUSING: links against non-system libraries:" >&2
  echo "$BAD" >&2
  exit 1
fi
echo "  links only against /usr/lib -- portable"

"$OUT" --version | head -1
# Capture the help text once.  Piping it straight into `grep -q` makes grep
# exit on first match, rsync take SIGPIPE, and `set -o pipefail` report the
# whole pipeline as failed -- a false negative.
HELP="$("$OUT" --help 2>&1 || true)"
for f in --info=progress2 --append-verify --partial-dir --out-format; do
  case "$HELP" in
    *"${f%%=*}"*) ;;
    *) echo "REFUSING: $f missing from this build" >&2; exit 1 ;;
  esac
done
echo "  all flags plexsat depends on are present"

echo
echo "universal rsync: $OUT"
