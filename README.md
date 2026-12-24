# plexsat

A satellite Plex server for your own machine: your seedbox stays canonical,
your laptop holds a local copy for speed and for when the internet is down,
and watch state moves between them — including resume position travelling
back *up* to the canonical server.

## Why not Trakt

Trakt's hard problem is *matching*: deciding that your file is that movie.
plexsat does not have that problem, because both servers hold the same files.
It matches on Plex's cross-server `guid` where one exists, and on the media
path relative to the library root where one does not. That second key is why
home videos and other unmatched media work here and do not work with
Trakt-based tools.

## Status

Working and verified against a real server:

- `PlexClient` — sections, items with watch state, the in-progress set, and
  the write endpoints for progress, watched/unwatched and rating.
- `MediaContainerParser` — Plex's XML, including multi-Part items.
- `ItemIndex` — guid-then-path matching across two servers.
- `build.sh` — builds with `swiftc` directly.

Not built yet: the reconciliation journal, the rsync file transfer, the
menu-bar UI.

## Building

```
./build.sh
```

This calls `swiftc` directly rather than using `swift build` or `xcodebuild`.
Both of those are broken on this machine — they load `CoreDevice.framework`,
which references `_XPCTypeBool`, a symbol the installed `Mercury.framework`
does not export, so they die before compiling anything. The compiler itself is
fine. If Xcode is repaired this can become a normal `Package.swift` build.

## Trying the read-only probe

```
PLEXSAT_URL=https://<server>:32400 \
PLEXSAT_TOKEN=<token> \
PLEXSAT_EXCLUDE="YouTube Channels" \
  ./build/plexsat-probe
```

Reads only. Nothing in the probe writes state.

## Note on rsync

macOS ships `openrsync`, which lacks `--info=progress2` and
`--append-verify`. plexsat will need to ship its own GNU rsync rather than
rely on the system one.
