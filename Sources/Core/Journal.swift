import Foundation

/// How an item is identified across two servers.
///
/// Never a ratingKey: those are server-local, so a queued change has to name
/// the item in terms both servers agree on and be resolved to the canonical
/// server's own ratingKey at the moment it is sent.
public enum MatchKey: Codable, Hashable, Sendable {
    case guid(String)
    case relativePath(String)

    public var describing: String {
        switch self {
        case let .guid(g): return g
        case let .relativePath(p): return p
        }
    }
}

/// A watch-state change waiting to be applied to the canonical server.
public enum StateChange: Codable, Sendable, Equatable {
    case progress(milliseconds: Int)
    case watched
    case unwatched
    case rating(Double)

    /// Two progress updates for one item are redundant -- only the newest
    /// position matters. Marking watched/unwatched and rating are distinct
    /// facts and each needs its own entry.
    var isCoalescable: Bool {
        if case .progress = self { return true }
        return false
    }

    public var describing: String {
        switch self {
        case let .progress(ms): return "resume \(ms / 1000)s"
        case .watched: return "watched"
        case .unwatched: return "unwatched"
        case let .rating(r): return String(format: "rated %.1f", r)
        }
    }
}

public struct JournalEntry: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let createdAt: Date
    public let key: MatchKey
    /// Only for display. Matching never uses it.
    public let title: String
    public let change: StateChange
    public var attempts: Int
    public var lastError: String?
    public var sentAt: Date?

    public init(key: MatchKey, title: String, change: StateChange,
                createdAt: Date = Date()) {
        self.id = UUID()
        self.createdAt = createdAt
        self.key = key
        self.title = title
        self.change = change
        self.attempts = 0
        self.lastError = nil
        self.sentAt = nil
    }

    public var isPending: Bool { sentAt == nil }
}

/// A durable queue of state changes owed to the canonical server.
///
/// This exists because the satellite is routinely used while the canonical
/// server is unreachable -- that is one of the two reasons it exists at all.
/// Watching something with the internet down has to end with the canonical server knowing
/// about it once the line is back, so every change is written to disk before
/// it is attempted and only cleared once the server has acknowledged it.
///
/// An actor because the UI, the periodic sync and a manual flush can all touch
/// it at once.
public actor Journal {
    private let url: URL
    private var entries: [JournalEntry] = []

    /// Sent entries are kept this long so the UI can show recent activity,
    /// then dropped.
    private let retainSentFor: TimeInterval = 7 * 24 * 3600

    public init(url: URL) {
        self.url = url
    }

    public func load() throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            entries = []
            return
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { entries = []; return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        entries = try decoder.decode([JournalEntry].self, from: data)
    }

    private func save() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(entries)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Write beside the target and rename, so a crash mid-write cannot
        // leave a half-written journal: the queue is the only record that a
        // local view ever happened.
        let tmp = url.appendingPathExtension("tmp")
        try data.write(to: tmp, options: .atomic)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }

    /// Queue a change, replacing a redundant pending one for the same item.
    @discardableResult
    public func append(_ entry: JournalEntry) throws -> Bool {
        if entry.change.isCoalescable,
           let i = entries.firstIndex(where: {
               $0.isPending && $0.key == entry.key && $0.change.isCoalescable
           }) {
            // Keep the older entry's identity but take the newer position, so
            // a long watch does not queue one update per progress report.
            entries[i] = entry
            try save()
            return false
        }
        entries.append(entry)
        try save()
        return true
    }

    public var pending: [JournalEntry] {
        entries.filter(\.isPending).sorted { $0.createdAt < $1.createdAt }
    }

    public var all: [JournalEntry] {
        entries.sorted { $0.createdAt > $1.createdAt }
    }

    public var pendingCount: Int { entries.count(where: \.isPending) }

    public func markSent(_ id: UUID) throws {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].sentAt = Date()
        entries[i].lastError = nil
        try save()
    }

    public func markFailed(_ id: UUID, error: String) throws {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].attempts += 1
        entries[i].lastError = error
        try save()
    }

    /// Drop sent entries past the retention window.
    public func prune(now: Date = Date()) throws {
        let before = entries.count
        entries.removeAll { entry in
            guard let sent = entry.sentAt else { return false }
            return now.timeIntervalSince(sent) > retainSentFor
        }
        if entries.count != before { try save() }
    }
}
