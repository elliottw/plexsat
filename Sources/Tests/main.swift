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
    checkEqual(ItemIndex.relativePath("/home/poorlymadepoint/plex/video/shows/Mad Men/s.mkv",
                                      roots: ["/home/poorlymadepoint/plex"]),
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
                         files: ["/home/poorlymadepoint/plex/b.mkv"], state: WatchState())
    let canonicalIndex = ItemIndex(items: [localTwin], roots: ["/home/poorlymadepoint/plex"])
    check(canonicalIndex.byPath["b.mkv"] != nil, "path matching bridges servers with no guid")
}

print("\n\(checks - failures)/\(checks) checks passed")
if failures > 0 {
    print("\(failures) FAILED")
    exit(1)
}
