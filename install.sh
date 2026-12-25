#!/bin/bash
# Install plexsat.app and set it to start at login.
#
# Run ./build.sh first. Safe to re-run: it replaces the installed copy and
# reloads the login item.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$REPO/build/plexsat.app"
DEST="${PLEXSAT_DEST:-/Applications/plexsat.app}"
LABEL="io.plexsat.app"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"

[ -d "$SRC" ] || { echo "no app at $SRC — run ./build.sh first" >&2; exit 1; }

echo "==> stopping any running copy"
pkill -f "plexsat.app/Contents/MacOS/plexsat" 2>/dev/null || true
# Give it a moment to clear the menu bar before the bundle is replaced.
sleep 1

echo "==> installing to $DEST"
rm -rf "$DEST"
cp -R "$SRC" "$DEST"

# The Keychain ACL pins to the designated requirement (bundle id + signing
# certificate), not to a path, so moving the bundle does not invalidate the
# token grant -- but an unsigned build has no stable requirement and will
# prompt. Fail loudly rather than install something that nags.
if ! /usr/bin/codesign --verify --strict "$DEST" 2>/dev/null; then
  echo "    WARNING: $DEST is not validly signed." >&2
  echo "    macOS will ask for Keychain access on every launch." >&2
fi

# Expect one Keychain prompt after every install of a self-signed build.
# A certificate with no Apple team ID gives macOS nothing durable to pin the
# grant to except the binary's own hash, which changes with each build -- so
# "Always Allow" lasts until the next rebuild. Observed, not assumed: a rebuild
# installed to the same path with an identical designated requirement still
# prompted. A Developer ID signature is what makes the grant stick.
echo "    note: macOS will ask once for Keychain access after this install."
echo "          Watch-state sync waits until that is answered."

echo "==> writing the login item"
mkdir -p "$(dirname "$AGENT")"
cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$DEST/Contents/MacOS/plexsat</string>
  </array>
  <key>RunAtLoad</key><true/>
  <!-- Not KeepAlive: Quit in the menu must actually quit, rather than being
       undone by launchd a second later. -->
  <key>KeepAlive</key><false/>
  <!-- A menu bar app is meaningless outside a GUI session. -->
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST
plutil -lint "$AGENT" >/dev/null

echo "==> (re)loading it"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$AGENT"
launchctl kickstart "gui/$(id -u)/$LABEL" 2>/dev/null || true

sleep 3
if pgrep -f "plexsat.app/Contents/MacOS/plexsat" >/dev/null; then
  echo "    running"
else
  echo "    WARNING: it did not come up — check: launchctl print gui/$(id -u)/$LABEL" >&2
fi

echo
echo "installed: $DEST"
echo "login item: $AGENT"
