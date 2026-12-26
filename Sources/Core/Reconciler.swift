import Foundation

public struct ReconcileReport: Sendable, Equatable {
    public var localItems = 0
    public var canonicalItems = 0
    public var matched = 0
    public var unmatched = 0
    public var queuedUp = 0
    public var appliedDown = 0

    public var describing: String {
        "\(matched)/\(localItems) matched, \(queuedUp) queued up, "
        + "\(appliedDown) applied locally, \(unmatched) unmatched"
    }
}

/// Which way a difference in watch state should travel.
public enum Direction: Sendable, Equatable {
    case up      // satellite is ahead; canonical needs telling
    case down    // canonical is ahead; satellite needs updating
    case none
}

/// Keeps the satellite's watch state and the canonical server's in step.
///
/// The rule is last-writer-wins on Plex's own `lastViewedAt`, which is the
/// only clock either server exposes for this. It is coarse -- it only moves
/// when something is actually viewed -- but it is consistent across servers
/// and needs no state of our own to interpret.
///
/// Changes owed to the canonical server go through the journal, because it may
/// be unreachable. Changes owed to the satellite are applied at once: the local
/// server is by definition running on the same machine.
public struct Reconciler: Sendable {
    public let canonical: PlexClient
    public let local: PlexClient
    public let canonicalRoots: [String]
    public let localRoots: [String]
    /// Section titles to leave alone entirely.
    public let excludedSections: Set<String>

    public init(canonical: PlexClient, local: PlexClient,
                canonicalRoots: [String], localRoots: [String],
                excludedSections: Set<String> = []) {
        self.canonical = canonical
        self.local = local
        self.canonicalRoots = canonicalRoots
        self.localRoots = localRoots
        self.excludedSections = excludedSections
    }

    // MARK: - Pure decision logic

    /// Which server knows more about this item.
    public static func direction(local: WatchState, canonical: WatchState) -> Direction {
        if local.isEmpty && canonical.isEmpty { return .none }
        let l = local.lastViewedAt ?? 0
        let c = canonical.lastViewedAt ?? 0
        if l > c { return .up }
        if c > l { return .down }
        return .none
    }

    /// The changes needed to make `target` agree with `source`.
    ///
    /// Marking watched is emitted on its own: Plex clears the resume position
    /// when it scrobbles, so sending a progress update alongside would race.
    ///
    /// Unwatching is never propagated. Plex gives "never watched" and
    /// "deliberately marked unwatched" the same representation, so acting on
    /// it would reset state that was merely absent -- a silent data loss we
    /// would rather not risk for a rare action.
    public static func changes(from source: WatchState,
                               to target: WatchState) -> [StateChange] {
        var result: [StateChange] = []

        if source.viewCount > 0 && target.viewCount == 0 {
            result.append(.watched)
        } else if let offset = source.viewOffset, offset > 0,
                  offset != (target.viewOffset ?? -1) {
            result.append(.progress(milliseconds: offset))
        }

        if let rating = source.userRating, rating != target.userRating {
            result.append(.rating(rating))
        }
        return result
    }

    /// The cross-server name for an item, preferring Plex's own identity.
    static func matchKey(for item: Item, roots: [String]) -> MatchKey? {
        if let guid = item.guid { return .guid(guid) }
        for file in item.files {
            if let rel = ItemIndex.relativePath(file, roots: roots) {
                return .relativePath(rel)
            }
        }
        return nil
    }

    // MARK: - Date added

    public struct DateReport: Sendable, Equatable {
        public var compared = 0
        public var changed = 0
        public var examples: [String] = []
    }

    /// The name an entry goes by on both servers, for matching dates. Only
    /// Plex's own identifiers are trusted: an agent that could not place an
    /// item gives it a guid that means something on one server only.
    public static func dateKey(for entry: DatedEntry, roots: [String]) -> String? {
        if let guid = entry.guid, guid.hasPrefix("plex://") { return guid }
        for file in entry.files {
            if let rel = ItemIndex.relativePath(file, roots: roots) { return "path:" + rel }
        }
        return nil
    }

    /// Which local entries should take the canonical server's date.
    public static func dateChanges(local: [DatedEntry], canonical: [DatedEntry],
                            localRoots: [String], canonicalRoots: [String])
        -> (compared: Int, changes: [(entry: DatedEntry, addedAt: Int)]) {
        var wanted: [String: Int] = [:]
        for entry in canonical {
            guard let key = dateKey(for: entry, roots: canonicalRoots),
                  let addedAt = entry.addedAt else { continue }
            // One film in two folders: keep the earlier date, as Plex shows.
            wanted[key] = min(wanted[key] ?? addedAt, addedAt)
        }
        var compared = 0
        var changes: [(DatedEntry, Int)] = []
        for entry in local {
            guard let key = dateKey(for: entry, roots: localRoots),
                  let addedAt = wanted[key] else { continue }
            compared += 1
            if entry.addedAt != addedAt { changes.append((entry, addedAt)) }
        }
        return (compared, changes)
    }

    /// Give everything here the canonical server's "date added", so that
    /// Recently Added and date-sorted libraries read the same on both. A
    /// satellite otherwise dates each item by when it happened to copy it.
    public func matchDates(dryRun: Bool = false) async throws -> DateReport {
        var report = DateReport()
        let canonicalSections = try await sections(of: canonical)
        for section in try await sections(of: local) {
            let peers = canonicalSections.filter { $0.kind == section.kind }
            for type in PlexClient.datedTypes(for: section.kind) {
                var theirs: [DatedEntry] = []
                for peer in peers {
                    theirs += try await canonical.datedEntries(inSection: peer, type: type)
                }
                let mine = try await local.datedEntries(inSection: section, type: type)
                let result = Self.dateChanges(local: mine, canonical: theirs,
                                              localRoots: localRoots,
                                              canonicalRoots: canonicalRoots)
                report.compared += result.compared
                for change in result.changes {
                    if !dryRun {
                        try await local.setAddedAt(section: section, type: type,
                                                   ratingKey: change.entry.ratingKey,
                                                   addedAt: change.addedAt)
                    }
                    report.changed += 1
                    if report.examples.count < 5 { report.examples.append(change.entry.title) }
                }
            }
        }
        return report
    }

    // MARK: - Running

    private func sections(of client: PlexClient) async throws -> [Section] {
        try await client.sections().filter { !excludedSections.contains($0.title) }
    }

    private func allItems(of client: PlexClient) async throws -> [Item] {
        var items: [Item] = []
        for section in try await sections(of: client) {
            items += try await client.items(inSection: section)
        }
        return items
    }

    /// Compare both libraries, apply what the satellite owes itself, and queue
    /// what the canonical server is owed.
    ///
    /// `dryRun` must suppress *both* directions. Suppressing only the journal
    /// would still write the downward half to the local server, which is how
    /// the first version of this quietly applied 330 changes while reporting
    /// itself as a dry run.
    public func reconcile(journal: Journal, dryRun: Bool = false) async throws -> ReconcileReport {
        var report = ReconcileReport()

        let canonicalItems = try await allItems(of: canonical)
        let localItems = try await allItems(of: local)
        report.canonicalItems = canonicalItems.count
        report.localItems = localItems.count

        let canonicalIndex = ItemIndex(items: canonicalItems, roots: canonicalRoots)

        for item in localItems {
            // ItemIndex matches on the item's own paths, so hand it an item
            // whose roots it can strip: the local item carries local paths.
            guard let counterpart = matchInCanonical(item, index: canonicalIndex) else {
                report.unmatched += 1
                continue
            }
            report.matched += 1

            switch Self.direction(local: item.state, canonical: counterpart.state) {
            case .up:
                guard let key = Self.matchKey(for: item, roots: localRoots) else { continue }
                for change in Self.changes(from: item.state, to: counterpart.state) {
                    guard !dryRun else { report.queuedUp += 1; continue }
                    let entry = JournalEntry(key: key, title: item.title, change: change)
                    if try await journal.append(entry) { report.queuedUp += 1 }
                }
            case .down:
                for change in Self.changes(from: counterpart.state, to: item.state) {
                    if !dryRun {
                        try await apply(change, to: item.ratingKey, using: local)
                    }
                    report.appliedDown += 1
                }
            case .none:
                break
            }
        }
        return report
    }

    /// The local item's paths carry the local root, so they must be
    /// re-expressed relative to the library before they can be looked up in an
    /// index built from canonical paths.
    private func matchInCanonical(_ item: Item, index: ItemIndex) -> Item? {
        if let guid = item.guid, let hit = index.byGuid[guid] { return hit }
        for file in item.files {
            if let rel = ItemIndex.relativePath(file, roots: localRoots),
               let hit = index.byPath[rel] {
                return hit
            }
        }
        return nil
    }

    private func apply(_ change: StateChange, to ratingKey: String,
                       using client: PlexClient) async throws {
        switch change {
        case let .progress(ms): try await client.setProgress(ratingKey: ratingKey, milliseconds: ms)
        case .watched:         try await client.markWatched(ratingKey: ratingKey)
        case .unwatched:       try await client.markUnwatched(ratingKey: ratingKey)
        case let .rating(r):   try await client.rate(ratingKey: ratingKey, rating: r)
        }
    }

    /// Send everything the canonical server is owed. Safe to call whenever the
    /// box might be reachable; entries that fail stay queued.
    @discardableResult
    public func flush(journal: Journal) async throws -> (sent: Int, failed: Int) {
        let pending = await journal.pending
        guard !pending.isEmpty else { return (0, 0) }

        // One fetch for all of them -- resolving each entry on its own would
        // mean a full library walk per queued view.
        let index = ItemIndex(items: try await allItems(of: canonical),
                              roots: canonicalRoots)

        var sent = 0, failed = 0
        for entry in pending {
            let target: Item?
            switch entry.key {
            case let .guid(g):         target = index.byGuid[g]
            case let .relativePath(p): target = index.byPath[p]
            }
            guard let target else {
                try await journal.markFailed(entry.id, error: "no matching item on the canonical server")
                failed += 1
                continue
            }
            do {
                try await apply(entry.change, to: target.ratingKey, using: canonical)
                try await journal.markSent(entry.id)
                sent += 1
            } catch {
                try await journal.markFailed(entry.id, error: String(describing: error))
                failed += 1
            }
        }
        return (sent, failed)
    }
}
