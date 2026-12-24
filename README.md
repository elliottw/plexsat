# plexsat

A satellite Plex server for your laptop. The canonical server stays canonical;
this keeps a local copy of the library and makes sure what you watch here gets
back there.

Two reasons it exists: playing from local disk is faster than streaming, and a
local copy still works when the internet does not.

## What it does

- **Bridges watch state.** Reads the Plex server running on this machine and
  the canonical one, and brings them into line. Progress, watched state and
  ratings, both directions.
- **Survives an offline canonical server.** Anything owed upward is written to
  a journal on disk before it is attempted, and sent when the server is
  reachable again. Watching with the internet down is a supported case, not an
  error.
- **Matches media Plex itself cannot identify.** Items are paired by Plex's
  `guid` where it exists, and by library-relative path where it does not —
  which is how home videos work here and do not in Trakt-style tools.
- **Optionally moves the files**, with its own bundled rsync.

## Design notes

**`ratingKey` is never used across servers.** It is server-local. The journal
names items by `guid` or relative path and resolves the canonical server's own
ratingKey at the moment it sends.

**Last-writer-wins on `lastViewedAt`.** It is the only clock either server
exposes for watch state. Coarse — it only moves when something is viewed — but
consistent across servers and needing no state of ours to interpret.

**Unwatching is never propagated.** Plex gives "never watched" and
"deliberately marked unwatched" the same representation, so acting on it would
silently reset state that was merely absent. A rare action is not worth that
risk.

**File sync is one-directional and off by default.** Nothing plexsat does can
alter the canonical library — a mistake costs a re-download, never the
library. It is off by default because something else may already be moving the
files, and two movers fighting over one tree is worse than either alone.

**The sync refuses to run on a missing or empty library root.** An unmounted
external drive presents as an empty directory at the same path; without that
check a sync would read 3 TB of absent media as "not downloaded yet".

## Building

```sh
./tools/build-rsync.sh   # once; slow, and rarely needs redoing
./build.sh               # core, CLI probe, tests, and plexsat.app
./build/plexsat-tests    # 49 checks
```

`build.sh` calls `swiftc` directly rather than using `swift build` or
`xcodebuild`. Both are broken on this machine: they load
`CoreDevice.framework`, which references a symbol `Mercury.framework` does not
export, and die before compiling anything. The compiler itself is fine. If
Xcode is ever repaired this can become a normal `Package.swift`.

`tools/build-rsync.sh` carries three more macOS workarounds, documented in the
script — the worst being that Homebrew's gawk 5.4.0 has a broken `gsub()` that
silently generates empty headers.

## Status

Working: the Plex client, cross-server matching, the journal, the reconciler,
the rsync engine, and the menu bar app.

Not done: deciding how deletions should travel (see below), and signing and
notarising the bundle for distribution.

### The open question: deletions

plexsat's file sync is one-directional by design, so **deleting a file here
does not delete it on the canonical server**. If deletions should propagate
upward, that needs either a bidirectional mover (Syncthing does this well) or
an explicit, guarded delete step here — guarded because an unmounted drive
looks exactly like "everything was deleted", and acting on that
unconditionally would destroy the canonical library.
