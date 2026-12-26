import Foundation
import Core

// A self-checking harness rather than XCTest, because swift-test cannot run on
// this machine (xcodebuild is broken; see build.sh). Exits non-zero on the
// first failure so it can gate a build.

var failures = 0
var checks = 0

func check(_ condition: Bool, _ what: String,
           file: StaticString = #file, line: UInt = #line) {
    checks += 1
    if !condition {
        failures += 1
        print("  FAIL  \(what)   (line \(line))")
    }
}

func checkEqual<T: Equatable>(_ got: T, _ want: T, _ what: String, line: UInt = #line) {
    checks += 1
    if got != want {
        failures += 1
        print("  FAIL  \(what)\n          got:  \(got)\n          want: \(want)   (line \(line))")
    }
}

func section(_ name: String) { print("\n\(name)") }

// MARK: - rsync progress parsing

section("RsyncProgress.parse")
do {
    let p = RsyncProgress.parse("      5,242,894B 100%  374MB/s    0:00:00 (xfr#2, to-chk=0/3)")
    check(p != nil, "parses a real progress2 line")
    checkEqual(p?.bytes, 5_242_894, "strips commas and the B suffix")
    checkEqual(p?.percent, 100, "reads the percentage")
    checkEqual(p?.rate, "374MB/s", "keeps the rate verbatim")
    checkEqual(p?.filesRemaining, 0, "reads to-chk remaining")
    checkEqual(p?.filesTotal, 3, "reads to-chk total")

    let mid = RsyncProgress.parse("  1,234,567  45%   12.34MB/s    0:01:23 (xfr#12, to-chk=34/56)")
    checkEqual(mid?.percent, 45, "mid-transfer percent")
    checkEqual(mid?.filesRemaining, 34, "mid-transfer remaining")
    checkEqual(mid?.bytes, 1_234_567, "mid-transfer bytes")

    // Before any file moves, rsync omits the parenthesised part.
    let early = RsyncProgress.parse("            0   0%    0.00kB/s    0:00:00")
    check(early != nil, "parses a line with no xfr/to-chk section")
    checkEqual(early?.filesTotal, nil, "no file counts when rsync omits them")

    check(RsyncProgress.parse("") == nil, "rejects an empty line")
    check(RsyncProgress.parse("sending incremental file list") == nil,
          "rejects rsync's chatter")
    check(RsyncProgress.parse("rsync: connection unexpectedly closed") == nil,
          "rejects an error line")
    // A filename could otherwise be mistaken for a progress line.
    check(RsyncProgress.parse("Mad Men/Season 3/episode.mkv") == nil,
          "rejects a bare filename")

    checkEqual(RsyncProgress(bytes: 0, percent: 0, rate: "", eta: "",
                             filesRemaining: nil, filesTotal: nil).formattedBytes,
               "0 B", "formats zero bytes")
    checkEqual(RsyncProgress(bytes: 5_368_709_120, percent: 0, rate: "", eta: "",
                             filesRemaining: nil, filesTotal: nil).formattedBytes,
               "5.0 GB", "formats gigabytes")
}

// MARK: - which way state should travel

section("Reconciler.direction")
do {
    let never = WatchState()
    checkEqual(Reconciler.direction(local: never, canonical: never), Direction.none,
               "nothing to do when neither side has state")

    let watchedNow = WatchState(viewCount: 1, lastViewedAt: 2000)
    let watchedEarlier = WatchState(viewCount: 1, lastViewedAt: 1000)
    checkEqual(Reconciler.direction(local: watchedNow, canonical: watchedEarlier), .up,
               "satellite ahead travels up")
    checkEqual(Reconciler.direction(local: watchedEarlier, canonical: watchedNow), .down,
               "canonical ahead travels down")
    checkEqual(Reconciler.direction(local: watchedNow, canonical: watchedNow), .none,
               "equal timestamps are left alone")

    // Watching offline then reconnecting: the satellite is the only one that
    // knows, and this is the case the whole journal exists for.
    let offlineView = WatchState(viewCount: 0, viewOffset: 600_000, lastViewedAt: 5000)
    checkEqual(Reconciler.direction(local: offlineView, canonical: never), .up,
               "a view with the box offline travels up")
}

// MARK: - what changes to send

section("Reconciler.changes")
do {
    let unseen = WatchState()

    let finished = WatchState(viewCount: 1, lastViewedAt: 100)
    checkEqual(Reconciler.changes(from: finished, to: unseen), [.watched],
               "a finished item sends exactly one scrobble")

    // Plex clears the resume position when it scrobbles, so sending both
    // would race and could leave a watched item with a stale offset.
    let finishedWithOffset = WatchState(viewCount: 1, viewOffset: 500, lastViewedAt: 100)
    checkEqual(Reconciler.changes(from: finishedWithOffset, to: unseen), [.watched],
               "watched suppresses the progress update")

    let partway = WatchState(viewOffset: 1_393_000, lastViewedAt: 100)
    checkEqual(Reconciler.changes(from: partway, to: unseen),
               [.progress(milliseconds: 1_393_000)],
               "a part-watched item sends its resume position")

    checkEqual(Reconciler.changes(from: partway, to: partway), [],
               "an identical position sends nothing")

    let rated = WatchState(viewCount: 1, lastViewedAt: 100, userRating: 8)
    checkEqual(Reconciler.changes(from: rated, to: finished), [.rating(8)],
               "a new rating is sent on its own")

    // Unwatching is indistinguishable from never-watched in Plex's model, so
    // it is deliberately never propagated.
    check(!Reconciler.changes(from: unseen, to: finished).contains(.unwatched),
          "unwatching is never propagated")
    checkEqual(Reconciler.changes(from: unseen, to: finished), [],
          "a cleared item sends nothing at all")

    // Offset 0 is Plex's way of saying "no resume position", not "the start".
    let atZero = WatchState(viewOffset: 0, lastViewedAt: 100)
    checkEqual(Reconciler.changes(from: atZero, to: unseen), [],
               "a zero offset is not a resume position")
}

// MARK: - the journal

section("Journal")
do {
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("plexsat-test-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmp) }

    let journal = Journal(url: tmp)
    try await journal.load()
    checkEqual(await journal.pendingCount, 0, "a fresh journal is empty")

    let key = MatchKey.guid("plex://episode/abc")
    _ = try await journal.append(
        JournalEntry(key: key, title: "The Arrangements", change: .progress(milliseconds: 1000)))
    checkEqual(await journal.pendingCount, 1, "queues a change")

    // A long watch reports progress many times; the queue must not grow.
    _ = try await journal.append(
        JournalEntry(key: key, title: "The Arrangements", change: .progress(milliseconds: 2000)))
    _ = try await journal.append(
        JournalEntry(key: key, title: "The Arrangements", change: .progress(milliseconds: 3000)))
    checkEqual(await journal.pendingCount, 1, "repeated progress coalesces to one entry")
    checkEqual(await journal.pending.first?.change, .progress(milliseconds: 3000),
               "the newest position wins")

    // Distinct facts must not coalesce into each other.
    _ = try await journal.append(
        JournalEntry(key: key, title: "The Arrangements", change: .watched))
    checkEqual(await journal.pendingCount, 2, "watched is its own entry")
    _ = try await journal.append(
        JournalEntry(key: key, title: "The Arrangements", change: .rating(8)))
    checkEqual(await journal.pendingCount, 3, "a rating is its own entry")

    // A different item never coalesces with this one.
    _ = try await journal.append(
        JournalEntry(key: .relativePath("home-videos/birthday.mp4"), title: "Birthday",
                     change: .progress(milliseconds: 500)))
    checkEqual(await journal.pendingCount, 4, "another item queues separately")

    // Survives a restart: this is the entire point of writing it down.
    let reopened = Journal(url: tmp)
    try await reopened.load()
    checkEqual(await reopened.pendingCount, 4, "the queue survives a restart")

    let first = await reopened.pending.first!
    try await reopened.markSent(first.id)
    checkEqual(await reopened.pendingCount, 3, "sending clears an entry")

    let second = await reopened.pending.first!
    try await reopened.markFailed(second.id, error: "box unreachable")
    checkEqual(await reopened.pendingCount, 3, "a failure leaves it queued")
    checkEqual(await reopened.pending.first?.attempts, 1, "a failure is counted")
    check(await reopened.pending.first?.lastError != nil, "the failure is recorded")
}

// MARK: - cross-server matching

section("ItemIndex / match keys")
do {
    checkEqual(ItemIndex.relativePath("/home/media/plex/video/shows/Mad Men/s.mkv",
                                      roots: ["/home/media/plex"]),
               "video/shows/Mad Men/s.mkv", "strips the canonical root")
    checkEqual(ItemIndex.relativePath("/Volumes/plex/video/shows/Mad Men/s.mkv",
                                      roots: ["/Volumes/plex"]),
               "video/shows/Mad Men/s.mkv", "strips the local root to the same path")

    // Refusing to guess matters more than matching: a wrong match writes
    // someone's progress onto the wrong episode.
    checkEqual(ItemIndex.relativePath("/somewhere/else/file.mkv", roots: ["/Volumes/plex"]),
               nil, "returns nil rather than guess when no root matches")

    // The longest root must win, or a nested library resolves against its parent.
    checkEqual(ItemIndex.relativePath("/Volumes/plex/video/a.mkv",
                                      roots: ["/Volumes", "/Volumes/plex"].sorted { $0.count > $1.count }),
               "video/a.mkv", "the longest matching root wins")

    let withGuid = Item(ratingKey: "1", guid: "plex://episode/x", title: "A",
                        sectionKey: "1", duration: 100, files: ["/Volumes/plex/a.mkv"],
                        state: WatchState())
    let unmatched = Item(ratingKey: "2", guid: nil, title: "B",
                         sectionKey: "1", duration: 100, files: ["/Volumes/plex/b.mkv"],
                         state: WatchState())
    let index = ItemIndex(items: [withGuid, unmatched], roots: ["/Volumes/plex"])
    check(index.byGuid["plex://episode/x"] != nil, "indexes by guid")
    check(index.byPath["b.mkv"] != nil, "indexes unmatched media by path")

    // A home video with no guid is exactly the case Trakt-style tools drop.
    let localTwin = Item(ratingKey: "99", guid: nil, title: "B",
                         sectionKey: "1", duration: 100,
                         files: ["/home/media/plex/b.mkv"], state: WatchState())
    let canonicalIndex = ItemIndex(items: [localTwin], roots: ["/home/media/plex"])
    check(canonicalIndex.byPath["b.mkv"] != nil, "path matching bridges servers with no guid")
}

// MARK: - Volume identity

section("VolumeProbe")
do {
    let library = VolumeIdentity(uuid: "AAAA", name: "plex", isInternal: false)
    let boot = VolumeIdentity(uuid: "BBBB", name: "Macintosh HD", isInternal: true)
    checkEqual(VolumeProbe.evaluate(found: library, pinned: library), .attached(library),
               "the pinned drive is attached")
    checkEqual(VolumeProbe.evaluate(found: nil, pinned: library), .missing,
               "no folder at all means the drive is gone")
    // The case the old emptiness check could not see: the mount point
    // survives as an ordinary folder on the boot disk.
    checkEqual(VolumeProbe.evaluate(found: boot, pinned: library),
               .wrongVolume(expected: library, found: boot),
               "a stand-in folder on another disk is refused")
    checkEqual(VolumeProbe.evaluate(found: library, pinned: nil), .unpinned(library),
               "nothing pinned is its own state, not approval")
    // A renamed drive is still the same drive.
    let renamed = VolumeIdentity(uuid: "AAAA", name: "media", isInternal: false)
    check(VolumeProbe.evaluate(found: renamed, pinned: library).isAttached,
          "identity is the UUID, not the name")
    check(VolumeProbe.identity(ofPath: "/") != nil, "probes a real volume")
    check(VolumeProbe.identity(ofPath: "/definitely/not/here") == nil,
          "a missing path has no identity")
}

// MARK: - rsync listing

section("SyncEngine.parseListLine")
do {
    let plain = SyncEngine.parseListLine("-rw-r--r--      1,234,567 2026/12/24 10:10:48 video/shows/Mad Men/Season 1/e01.mkv")
    checkEqual(plain?.path, "video/shows/Mad Men/Season 1/e01.mkv", "keeps spaces in the name")
    checkEqual(plain?.size, 1_234_567, "reads a size with separators")
    checkEqual(SyncEngine.parseListLine("-rw-r--r-- 42 2026/01/02 03:04:05 a")?.size, 42,
               "reads a size without separators")
    check(SyncEngine.parseListLine("drwxr-xr-x          4,096 2026/12/24 10:10:48 video") == nil,
          "ignores directories")
    check(SyncEngine.parseListLine("lrwxrwxrwx             12 2026/12/24 10:10:48 a -> b") == nil,
          "ignores symlinks")
    checkEqual(SyncEngine.parseListLine("-rw-r--r-- 5 2026/01/02 03:04:05  leading space")?.path,
               " leading space", "a name may begin with a space")
    checkEqual(SyncEngine.unescape("caf\\#303\\#251.mkv"), "café.mkv",
               "reassembles a character rsync escaped byte by byte")
    checkEqual(SyncEngine.unescape("a\\#012b"), "a\nb", "restores an escaped newline")
    // Exactly what rsync 3.5.2 emits for an en dash: the first byte raw, the
    // other two escaped. The line is not valid UTF-8 until it is unescaped.
    let dash: [UInt8] = Array("-rw-r--r-- 800 2026/12/25 15:29:29 a ".utf8) + [0xE2]
        + Array("\\#200\\#223 b.mkv".utf8)
    checkEqual(SyncEngine.parseListLine(bytes: dash),
               .file(path: "a – b.mkv", size: 800, modified: "2026/12/25 15:29:29"),
               "decodes a character rsync escaped only in part")
    let broken: [UInt8] = Array("-rw-r--r-- 1 2026/12/25 15:29:29 ".utf8) + [0xFF, 0xFE]
    checkEqual(SyncEngine.parseListLine(bytes: broken), .unreadableName,
               "a name that is not UTF-8 is reported, not guessed at")
    checkEqual(SyncEngine.unescape("plain [1080p] name.mkv"), "plain [1080p] name.mkv",
               "leaves ordinary names alone")
}

section("Shell and path safety")
do {
    checkEqual(Shell.quote("plain"), "'plain'", "quotes a simple word")
    checkEqual(Shell.quote("it's"), "'it'\\''s'", "survives an apostrophe")
    check(RelativePath.isSafe("video/shows/a.mkv"), "accepts a path inside the library")
    check(!RelativePath.isSafe("/etc/passwd"), "rejects an absolute path")
    check(!RelativePath.isSafe("video/../../etc"), "rejects a path that climbs out")
    check(!RelativePath.isSafe(""), "rejects an empty path")
    check(!RelativePath.isSafe("a//b"), "rejects an empty component")
    check(RelativePath.isSafe("-rf/..x/file"), "a leading dash or dots in a name are fine")
}

// MARK: - The plan

section("SyncPlan")
do {
    // Not downloaded yet: on the canonical server, not here, never tracked.
    // This is the case that must never be read as a deletion.
    let fresh = SyncPlan.make(manifest: [:], remote: ["a.mkv": 10, "b.mkv": 20],
                              local: ["a.mkv": 10], mirrorsDeletions: true)
    checkEqual(fresh.resume, ["b.mkv"], "an untracked missing file is fetched")
    checkEqual(fresh.deletedLocally, [], "and is never treated as deleted")

    // A half-synced library: most files simply have not arrived.
    let partial = SyncPlan.make(manifest: ["a.mkv": 10],
                                remote: ["a.mkv": 10, "b.mkv": 20, "c.mkv": 30],
                                local: ["a.mkv": 10], mirrorsDeletions: true)
    checkEqual(partial.deletedLocally, [], "a partial sync yields no deletions")
    checkEqual(partial.resume, ["b.mkv", "c.mkv"], "only fetches")

    // Deleted here: tracked, still on canonical unchanged, gone locally.
    let gone = SyncPlan.make(manifest: ["a.mkv": 10, "b.mkv": 20],
                             remote: ["a.mkv": 10, "b.mkv": 20],
                             local: ["a.mkv": 10], mirrorsDeletions: true)
    checkEqual(gone.deletedLocally, ["b.mkv"], "a tracked file that vanished here is a deletion")
    checkEqual(gone.pull, [], "and is not fetched back")

    // The same situation with mirroring off is the old behaviour.
    let additive = SyncPlan.make(manifest: ["a.mkv": 10, "b.mkv": 20],
                                 remote: ["a.mkv": 10, "b.mkv": 20],
                                 local: ["a.mkv": 10], mirrorsDeletions: false)
    checkEqual(additive.deletedLocally, [], "with mirroring off nothing is deleted")
    checkEqual(additive.resume, ["b.mkv"], "the file is fetched again instead")

    // Replaced upstream since it was deleted here: that is new content.
    let upgraded = SyncPlan.make(manifest: ["b.mkv": 20], remote: ["b.mkv": 99],
                                 local: [:], mirrorsDeletions: true)
    checkEqual(upgraded.deletedLocally, [], "a file replaced upstream is not deleted upward")
    checkEqual(upgraded.resume, ["b.mkv"], "it is fetched as new")

    // Deleted on the canonical server.
    let dropped = SyncPlan.make(manifest: ["a.mkv": 10], remote: [:],
                                local: ["a.mkv": 10], mirrorsDeletions: true)
    checkEqual(dropped.deletedOnCanonical, ["a.mkv"], "a canonical deletion comes down")

    // ...unless the copy here was changed, in which case it is someone's file.
    let edited = SyncPlan.make(manifest: ["a.mkv": 10], remote: [:],
                               local: ["a.mkv": 11], mirrorsDeletions: true)
    checkEqual(edited.deletedOnCanonical, [], "a locally changed file is left alone")
    checkEqual(edited.forget, ["a.mkv"], "and stops being tracked")

    // A file that only ever existed here is invisible to the plan.
    let mine = SyncPlan.make(manifest: [:], remote: [:], local: ["home.mov": 5],
                             mirrorsDeletions: true)
    checkEqual(mine.deletedOnCanonical, [], "a local-only file is never removed")

    let sizes = SyncPlan.make(manifest: [:], remote: ["part.mkv": 100, "big.mkv": 50],
                              local: ["part.mkv": 40, "big.mkv": 80], mirrorsDeletions: true)
    checkEqual(sizes.resume, ["part.mkv"], "a shorter local file is resumed")
    checkEqual(sizes.replace, ["big.mkv"], "a longer local file is replaced")
    checkEqual(sizes.pullBytes, 110, "counts only the bytes still to move")
}

section("Spelling")
do {
    let composed = "movies/Sir\u{0101}t (2025)/caf\u{00E9}.mkv"
    let decomposed = "movies/Sira\u{0304}t (2025)/cafe\u{0301}.mkv"
    check(composed == decomposed, "Swift treats the two forms as one string")
    check(Array(composed.utf8) != Array(decomposed.utf8), "though their bytes differ")
    let remote: [String: Int64] = [composed: 5]
    checkEqual(Array(Spelling.asHeld(decomposed, in: remote).utf8), Array(composed.utf8),
               "a path is handed back in the listing's own bytes")
    checkEqual(Spelling.asHeld("absent.mkv", in: remote), "absent.mkv",
               "a path the listing lacks is returned as given")
    let plan = SyncPlan.make(manifest: [decomposed: 5], remote: remote, local: [:],
                             mirrorsDeletions: true)
    checkEqual(plan.deletedLocally.count, 1, "a deletion is recognised across the two forms")
    checkEqual(plan.pull.count, 0, "and the file is not fetched back")
}

section("FileSync.choose")
do {
    let sizes: [String: Int64] = ["old.mkv": 10, "new.mkv": 10, "mid.mkv": 10, "huge.mkv": 500]
    let dates = ["old.mkv": "2020/01/01 00:00:00", "mid.mkv": "2026/06/01 00:00:00",
                 "new.mkv": "2026/12/25 20:00:00", "huge.mkv": "2026/12/25 21:00:00"]
    checkEqual(FileSync.choose(from: ["old.mkv", "new.mkv", "mid.mkv"], sizes: sizes,
                               modified: dates, budget: 25),
               ["new.mkv", "mid.mkv"], "newest first, stopping at the budget")
    checkEqual(FileSync.choose(from: ["old.mkv", "huge.mkv"], sizes: sizes,
                               modified: dates, budget: 25),
               ["huge.mkv"], "one file larger than the budget still goes")
    checkEqual(FileSync.choose(from: ["old.mkv", "new.mkv", "mid.mkv"], sizes: sizes,
                               modified: dates, budget: 1000).count, 3,
               "a generous budget takes everything")
    checkEqual(FileSync.choose(from: [], sizes: sizes, modified: dates, budget: 25), [],
               "nothing to fetch is nothing to choose")
}

section("FetchOrder")
do {
    let sizes: [String: Int64] = ["b/old.mkv": 30, "a/new.mkv": 20, "c/mid.mkv": 10]
    let dates = ["b/old.mkv": "2020/01/01 00:00:00", "c/mid.mkv": "2026/06/01 00:00:00",
                 "a/new.mkv": "2026/12/25 20:00:00"]
    func order(_ o: FetchOrder) -> [String] {
        FileSync.choose(from: Array(sizes.keys), sizes: sizes, modified: dates,
                        budget: 1000, order: o)
    }
    checkEqual(order(.newestFirst), ["a/new.mkv", "c/mid.mkv", "b/old.mkv"], "newest first")
    checkEqual(order(.oldestFirst), ["b/old.mkv", "c/mid.mkv", "a/new.mkv"], "oldest first")
    checkEqual(order(.smallestFirst), ["c/mid.mkv", "a/new.mkv", "b/old.mkv"], "smallest first")
    checkEqual(order(.alphabetical), ["a/new.mkv", "b/old.mkv", "c/mid.mkv"], "by folder")
    let old = try? JSONDecoder().decode(Config.self, from: Data(#"{"fetchOrder":"sideways"}"#.utf8))
    checkEqual(old?.fetchOrder, .newestFirst, "an unknown order falls back to the default")
}

section("Date added")
do {
    let roots = ["/home/media/plex"], here = ["/Volumes/plex"]
    let canonical = [
        DatedEntry(ratingKey: "1", guid: "plex://show/abc", title: "Show", addedAt: 100),
        DatedEntry(ratingKey: "2", guid: "local://2", title: "Home video", addedAt: 200,
                   files: ["/home/media/plex/home/clip.mp4"]),
        DatedEntry(ratingKey: "3", guid: "plex://movie/dup", title: "Twice", addedAt: 900),
        DatedEntry(ratingKey: "4", guid: "plex://movie/dup", title: "Twice", addedAt: 300),
        DatedEntry(ratingKey: "5", guid: "local://9", title: "Unrelated", addedAt: 555),
    ]
    let local = [
        DatedEntry(ratingKey: "71", guid: "plex://show/abc", title: "Show", addedAt: 999),
        DatedEntry(ratingKey: "72", guid: "local://72", title: "Home video", addedAt: 999,
                   files: ["/Volumes/plex/home/clip.mp4"]),
        DatedEntry(ratingKey: "73", guid: "plex://movie/dup", title: "Twice", addedAt: 300),
        DatedEntry(ratingKey: "9", guid: "local://9", title: "Other thing", addedAt: 1),
        DatedEntry(ratingKey: "74", guid: "plex://movie/only-here", title: "Only here", addedAt: 5),
    ]
    let result = Reconciler.dateChanges(local: local, canonical: canonical,
                                        localRoots: here, canonicalRoots: roots)
    checkEqual(result.compared, 3, "three entries exist on both servers")
    checkEqual(result.changes.map { $0.entry.ratingKey }, ["71", "72"],
               "matched by Plex identity, else by file path")
    checkEqual(result.changes.map { $0.addedAt }, [100, 200], "and given the canonical date")
    check(!result.changes.contains { $0.entry.ratingKey == "9" },
          "a server-local identifier never matches across servers")
    check(!result.changes.contains { $0.entry.ratingKey == "73" },
          "an entry already in step is left alone (earliest of two copies)")
}

section("MetadataSync")
do {
    func leaf(_ key: String, guid: String?, file: String, parent: String, grand: String = "g",
              title: String = "t") -> LibraryEntry {
        var a = ["ratingKey": key, "parentRatingKey": parent, "grandparentRatingKey": grand,
                 "title": title]
        if let guid { a["guid"] = guid }
        return LibraryEntry(attributes: a, files: [file])
    }
    let canonical = [
        leaf("c1", guid: "local://c1", file: "/home/media/plex/a/1.flac", parent: "CA"),
        leaf("c2", guid: "local://c2", file: "/home/media/plex/a/2.flac", parent: "CA"),
        leaf("c3", guid: "plex://track/x", file: "/elsewhere/3.flac", parent: "CB"),
        leaf("c4", guid: "plex://track/dup", file: "/elsewhere/4.flac", parent: "CC"),
        leaf("c5", guid: "plex://track/dup", file: "/elsewhere/5.flac", parent: "CD"),
        leaf("c6", guid: "local://c6", file: "/home/media/plex/b/6.flac", parent: "CE"),
        leaf("c7", guid: "local://c7", file: "/home/media/plex/b/7.flac", parent: "CF"),
    ]
    let local = [
        leaf("l1", guid: "local://c2", file: "/Volumes/plex/a/1.flac", parent: "LA"),
        leaf("l2", guid: "local://l2", file: "/Volumes/plex/a/2.flac", parent: "LA"),
        leaf("l3", guid: "plex://track/x", file: "/Volumes/plex/moved/3.flac", parent: "LB"),
        leaf("l4", guid: "plex://track/dup", file: "/Volumes/plex/moved/4.flac", parent: "LC"),
        leaf("l6", guid: "local://l6", file: "/Volumes/plex/b/6.flac", parent: "LE"),
        leaf("l7", guid: "local://l7", file: "/Volumes/plex/b/7.flac", parent: "LE"),
    ]
    let pairs = MetadataSync.pairLeaves(local: local, canonical: canonical,
                                        localRoots: ["/Volumes/plex"],
                                        canonicalRoots: ["/home/media/plex"])
    checkEqual(pairs.map { $0.local.ratingKey + "=" + $0.canonical.ratingKey },
               ["l1=c1", "l2=c2", "l3=c3", "l6=c6", "l7=c7"],
               "paired by path, then by an identifier that names one item on each side")
    let parents = MetadataSync.pairParents(of: pairs, attribute: "parentRatingKey")
    checkEqual(parents.pairs, ["LA": "CA", "LB": "CB"], "containers are paired through their contents")
    checkEqual(parents.regrouped, 1, "an album split in two upstream has no single counterpart")

    let edits = MetadataSync.fieldEdits(
        local: ["title": "Old", "summary": "kept", "year": "1999", "studio": "Here"],
        canonical: ["title": "New + Improved", "summary": "kept", "year": "", "titleSort": "Improved"])
    checkEqual(edits, ["title.value": "New + Improved", "title.locked": "1",
                       "titleSort.value": "Improved", "titleSort.locked": "1"],
               "differing fields are copied and locked; blanks upstream change nothing")

    checkEqual(MetadataSync.tagEdits(kind: "genre", local: ["Rock", "Pop"], canonical: ["Pop", "Rock"]) == nil,
               true, "the same tags in another order need no edit")
    checkEqual(MetadataSync.tagEdits(kind: "genre", local: ["Rock", "Pop"], canonical: ["Rock", "Jazz", "Dub"]),
               ["genre.locked": "1", "genre[0].tag.tag": "Jazz", "genre[1].tag.tag": "Dub",
                "genre[].tag.tag-": "Pop"], "missing tags are added and extra ones removed")

    let xml = Data("""
    <MediaContainer size="1"><Directory ratingKey="9" title="An Album" thumb="/t/1">
      <Genre tag="Jazz"/><Genre tag="Dub"/><Mood tag="Calm"/><Image type="coverPoster" tag="no"/>
    </Directory></MediaContainer>
    """.utf8)
    let detail = MetadataDetailParser.parse(xml)
    checkEqual(detail?.attributes["title"], "An Album", "an item read in full keeps its attributes")
    checkEqual(detail?.tags, ["genre": ["Jazz", "Dub"], "mood": ["Calm"]], "and its tags, by kind")
}

section("LocalScanner")
do {
    // A real folder, because the bug this guards against lived in how the
    // directory walker behaves, not in any logic that can be faked.
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("plexsat-scan-\(UUID().uuidString)")
    let fm = FileManager.default
    try? fm.createDirectory(at: root.appendingPathComponent("show/Season 1"),
                            withIntermediateDirectories: true)
    try? fm.createDirectory(at: root.appendingPathComponent(".stversions/old"),
                            withIntermediateDirectories: true)
    for name in ["show/.DS_Store", "show/Season 1/.DS_Store", "show/Season 1/e1.mkv",
                 "show/Season 1/e2.mkv", "show/poster.jpg", ".stversions/old/gone.mkv",
                 "top.mkv"] {
        try? Data("x".utf8).write(to: root.appendingPathComponent(name))
    }
    let found = try? LocalScanner.scan(root: root.path,
                                       excludedNames: [".DS_Store", ".stversions"])
    checkEqual(found?.files.keys.sorted(),
               ["show/Season 1/e1.mkv", "show/Season 1/e2.mkv", "show/poster.jpg", "top.mkv"],
               "an excluded file hides only itself, not the files beside it")
    check(found?.files["show/Season 1/.DS_Store"] == nil, "the excluded file is left out")
    check(found?.files.keys.contains { $0.hasPrefix(".stversions") } == false,
          "an excluded folder is skipped whole")
    try? fm.removeItem(at: root)
}
do {
    var scan = LocalScanner.Result()
    scan.unreadable = ["video/locked", ".TemporaryItems"]
    check(scan.isUnknown("video/locked/a.mkv"), "a file under an unreadable folder is unknown")
    check(scan.isUnknown("video/locked"), "as is the folder itself")
    check(!scan.isUnknown("video/locked-other/a.mkv"), "a sibling with a similar name is not")
    check(!scan.isUnknown("video/open/a.mkv"), "nor is anything elsewhere")
}

section("Config compatibility")
do {
    // A settings file from before these keys existed must load intact. If it
    // failed to decode, plexsat would fall back to defaults and forget the
    // user's servers.
    let old = """
    {"canonicalBaseURL":"https://example.plex.direct:32400","canonicalRoot":"/home/media/plex",
     "excludedPaths":[".stfolder"],"excludedSections":["Music"],
     "localBaseURL":"http://127.0.0.1:32400","localRoot":"/Volumes/plex",
     "managesFiles":false,"syncIntervalMinutes":15}
    """
    let config = try? JSONDecoder().decode(Config.self, from: Data(old.utf8))
    check(config != nil, "an older settings file still decodes")
    checkEqual(config?.localRoot, "/Volumes/plex", "and keeps its values")
    checkEqual(config?.mirrorsDeletions, false, "deletion mirroring defaults to off")
    checkEqual(config?.localVolume, nil, "no drive is pinned until one is seen")
    checkEqual(config?.deletionTripwire, 20, "the tripwire has a default")
}

// MARK: - Library copy

section("DatabaseMirror")
do {
    check(DatabaseMirror.canOpen(local: "1.43.6.11212-fa660d0cd", canonical: "1.43.5.11079-b3b13e506"),
          "a newer Plex here can open an older library")
    check(DatabaseMirror.canOpen(local: "1.43.5.1-a", canonical: "1.43.5.1-b"), "the same version can")
    check(!DatabaseMirror.canOpen(local: "1.43.5.11079-x", canonical: "1.43.6.1-y"),
          "an older Plex here must not be handed a newer library")
    check(!DatabaseMirror.canOpen(local: "1.9.0", canonical: "1.10.0"), "versions compare as numbers, not text")

    let script = DatabaseMirror.snapshotScript(dataDirectory: nil)
    check(!script.contains("rm "), "the script run on the canonical server deletes nothing")
    check(script.contains("mode=ro"), "and opens the live library read-only")

    // The rewrite, applied to a real database.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("plexsat-mirror-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = dir.appendingPathComponent("t.db").path
    func sql(_ text: String) -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [db, text]
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        try? p.run(); p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    _ = sql("""
        CREATE TABLE section_locations(root_path TEXT);
        CREATE TABLE media_parts(file TEXT);
        CREATE TABLE media_streams(url TEXT);
        INSERT INTO section_locations VALUES ('/home/u/plex/video/shows'), ('/home/u/plex'), ('/home/u/plex2/x');
        INSERT INTO media_parts VALUES ('/home/u/plex/a/It''s /home/u/plex/ twice.mkv'), ('/home/u/plexother/b.mkv'), (''), ('/elsewhere/c.mkv');
        INSERT INTO media_streams VALUES ('file:///home/u/plex/a/s.srt'), ('https://example.com/home/u/plex/s.srt'), (NULL);
        """)
    _ = sql(DatabaseMirror.rewriteSQL(from: "/home/u/plex/", to: "/Volumes/it's here"))
    checkEqual(sql("SELECT group_concat(root_path, '|') FROM section_locations;"),
               "/Volumes/it's here/video/shows|/Volumes/it's here|/home/u/plex2/x",
               "library folders move; a folder that only shares a prefix does not")
    checkEqual(sql("SELECT group_concat(file, '|') FROM media_parts;"),
               "/Volumes/it's here/a/It's /home/u/plex/ twice.mkv|/home/u/plexother/b.mkv||/elsewhere/c.mkv",
               "only the leading folder of a file path is replaced")
    checkEqual(sql("SELECT group_concat(coalesce(url, 'null'), '|') FROM media_streams;"),
               "file:///Volumes/it's here/a/s.srt|https://example.com/home/u/plex/s.srt|null",
               "subtitle links move; web links are left alone")
}

section("MirrorSchedule.isDue")
do {
    var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
    func at(_ d: Int, _ h: Int) -> Date { cal.date(from: DateComponents(year: 2026, month: 12, day: d, hour: h))! }
    check(!MirrorSchedule.isDue(now: at(26, 3), last: nil, hour: 4, calendar: cal), "not before the hour")
    check(MirrorSchedule.isDue(now: at(26, 4), last: nil, hour: 4, calendar: cal), "due when it has never run")
    check(!MirrorSchedule.isDue(now: at(26, 23), last: at(26, 4), hour: 4, calendar: cal), "once a day only")
    check(MirrorSchedule.isDue(now: at(27, 9), last: at(26, 4), hour: 4, calendar: cal), "due again the next day")
    check(!MirrorSchedule.isDue(now: at(27, 2), last: at(26, 4), hour: 4, calendar: cal), "but not before the hour")
}

print("\n\(checks - failures)/\(checks) checks passed")
if failures > 0 {
    print("\(failures) FAILED")
    exit(1)
}
