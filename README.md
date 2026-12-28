# plexsat

A satellite Plex server for your laptop. The canonical server stays canonical;
this keeps a local copy of the library and makes sure what you watch here gets
back there.

**Site and setup guide: <https://elliottw.github.io/plexsat/>**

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

**File sync is off by default, and additive unless told otherwise.** It is off
because something else may already be moving the files, and two movers
fighting over one tree is worse than either alone. Switched on, it only ever
adds files here until "Mirror deletions" is also switched on.

**The library folder is pinned to a drive, not just a path.** A path says
nothing about what is mounted there: when an external drive is detached,
`/Volumes/name` can survive as an ordinary folder on the boot disk, and macOS
will mount a different disk at the same path without complaint. plexsat records
the volume UUID when the folder is chosen and refuses to transfer or delete
anything unless that volume is the one mounted. It also listens for mount
events: a transfer is stopped *before* the drive unmounts, and plugging the
drive back in starts a catch-up at once.

**An interrupted file never appears in the library.** Transfers land in
`.plexsat-partial` and are moved into place when complete, so Plex never scans
half an episode, and the next pass picks up from the partial copy.

## Building

```sh
./tools/build-rsync.sh   # once; slow, and rarely needs redoing
./build.sh               # core, CLI probe, tests, and plexsat.app
./build/plexsat-tests    # ends with "checks passed"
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

Not done: signing and notarising the bundle for distribution.

## How deletions work

A one-way copy cannot tell "not downloaded yet" from "deleted on purpose". Both
look like a file that is on the canonical server and not here. Acting on the
wrong reading either re-downloads what you threw away or deletes what you
never had, and a detached drive makes *every* file look deleted.

plexsat resolves this with a **manifest**: a record of every file it has seen
present on both sides at the same size. That is the missing base state.

| the file is… | in the manifest | not in the manifest |
| --- | --- | --- |
| on canonical, missing here | deleted here → remove from canonical | never arrived → fetch |
| here, missing on canonical | deleted there → remove here | yours alone → never touched |

With "Mirror deletions" on, each pass applies that table, behind four guards.
Their order matters more than any one of them:

1. **Right drive.** The library folder must be on the pinned volume — checked
   before reading, after the scan, and before each destructive step.
2. **Complete listings.** If any folder holding a tracked or expected file
   cannot be read, the pass stops. A partial listing looks like a deletion.
3. **Manifest only.** A file is only ever removed if plexsat itself saw it on
   both sides. A half-finished initial sync therefore yields no deletions at
   all, however much is missing.
4. **Tripwire.** More deletions than the limit (20 by default) are held and
   shown in the menu for a person to confirm or undo. Held files are not
   re-fetched in the meantime.

A mirrored deletion erases the file, as deleting in Plex does, so the space is
freed at once. "Keep removed files in .plexsat-trash" moves it to
`.plexsat-trash/YYYYMMDD-HHMMSS/` instead, paths intact, where undoing a
deletion is moving the file back; that folder is never emptied for you.

Two cases are deliberately *not* treated as deletions: a file replaced on the
canonical server since you deleted it here (a quality upgrade is new content
nobody has decided about, so it is fetched), and a file you changed here after
it was synced (it is yours now, and is left alone).

Limits worth knowing:

- **Change detection is by size.** A file replaced by another of exactly the
  same length is not noticed.
- **Plex is not told.** A trashed file shows as unavailable on that server
  until its next library scan.

## Libraries that are never finished

A satellite on a home line may always be behind a server that downloads all
day. Two things follow from taking that as the normal state:

- **Files and watch state run independently.** What you watched tonight
  reaches the canonical server on the usual schedule even while a transfer
  that will take days is under way.
- **A pass is bounded and newest-first.** Each pass fetches the most recently
  modified files up to a budget (20 GB by default, `passBudgetGB` in the
  settings file), then looks again. Something that arrived an hour ago is
  fetched in the next pass, not after the backlog. "Newest" is the file's own
  date, which is usually but not always when it arrived.

`plexsat-probe files --dry` prints what a pass would do without changing
anything. The app records what it did in `~/Library/Logs/plexsat.log`.

## Copying the whole library

Matching titles, tags and artwork one field at a time cannot carry everything.
How albums were merged, split or re-matched, and playlists and collections,
live only in Plex's database. With "Copy the whole library from the canonical
server once a day" switched on (Settings → Servers), plexsat replaces the Plex
library here with a copy of the canonical one:

1. It takes a snapshot on the canonical server with Plex's own SQLite, while
   that server keeps running, and fetches it. Later runs send only what changed.
2. It rewrites the file paths to this drive, runs an integrity check, and
   confirms that a sample of the files the library names exist here.
3. It brings down the canonical server's artwork folder. Nothing here is
   deleted.
4. It sends up anything watched here, stops Plex here, swaps the library in,
   and starts Plex again. The previous library is kept beside it as
   `Databases.plexsat-previous`.
5. If Plex does not answer, answers as a different server, or has no
   libraries, the previous library is put back.

It will not run while something is playing here, or when Plex here is older
than the canonical server: Plex upgrades an older library on start but cannot
open a newer one.

Plex does not support moving a library between operating systems. This works
because the server's identity lives in its preferences, not in the library,
but it is the least conventional thing plexsat does. The canonical server must
be Linux, with Plex running as the user plexsat connects as. Edits made in
Plex here are lost at the next copy, by design: the canonical server is the
one to edit.

`plexsat-probe copy-library --dry` does steps 1 and 2 and stops.
