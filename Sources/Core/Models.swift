import Foundation

/// Which library a section holds, as Plex reports it.
public enum SectionKind: String, Sendable {
    case movie, show, artist, photo
}

public struct Section: Sendable, Equatable {
    public let key: String
    public let kind: SectionKind
    public let title: String
}

/// The watch state plexsat moves between servers.
///
/// Everything here is per-user on the Plex side, so a journal entry is only
/// ever meaningful for the account whose token produced it.
public struct WatchState: Sendable, Equatable {
    /// Times watched to completion. Plex omits the attribute when zero.
    public var viewCount: Int
    /// Resume position in milliseconds; nil when the item is not in progress.
    public var viewOffset: Int?
    /// Unix seconds, or nil if never watched.
    public var lastViewedAt: Int?
    /// 0...10 in Plex's scale (it renders as five stars).
    public var userRating: Double?

    public init(viewCount: Int = 0, viewOffset: Int? = nil,
                lastViewedAt: Int? = nil, userRating: Double? = nil) {
        self.viewCount = viewCount
        self.viewOffset = viewOffset
        self.lastViewedAt = lastViewedAt
        self.userRating = userRating
    }

    /// True when there is nothing worth syncing.
    public var isEmpty: Bool {
        viewCount == 0 && viewOffset == nil && lastViewedAt == nil && userRating == nil
    }
}

/// One playable item on one server.
///
/// `ratingKey` is server-local and must never be used to match across servers.
/// `guid` is Plex's own cross-server identity and is absent for unmatched
/// media (home videos, anything the agents could not place). `files` is the
/// fallback, and the reason plexsat works at all for unmatched media.
public struct Item: Sendable {
    public let ratingKey: String
    public let guid: String?
    public let title: String
    public let sectionKey: String
    public let duration: Int?
    public let files: [String]
    public var state: WatchState

    public init(ratingKey: String, guid: String?, title: String, sectionKey: String,
                duration: Int?, files: [String], state: WatchState) {
        self.ratingKey = ratingKey
        self.guid = guid
        self.title = title
        self.sectionKey = sectionKey
        self.duration = duration
        self.files = files
        self.state = state
    }
}

/// Anything in a library that carries a "date added": a film, a show, a
/// season, an episode. Unlike `Item` it need not be playable.
public struct DatedEntry: Sendable, Equatable {
    public let ratingKey: String
    public let guid: String?
    public let title: String
    public let addedAt: Int?
    public let files: [String]

    public init(ratingKey: String, guid: String?, title: String, addedAt: Int?,
                files: [String] = []) {
        self.ratingKey = ratingKey
        self.guid = guid
        self.title = title
        self.addedAt = addedAt
        self.files = files
    }
}

/// The order in which outstanding files are fetched.
public enum FetchOrder: String, Codable, Sendable, CaseIterable {
    case newestFirst, oldestFirst, smallestFirst, alphabetical

    public var label: String {
        switch self {
        case .newestFirst: return "Newest first"
        case .oldestFirst: return "Oldest first"
        case .smallestFirst: return "Smallest first"
        case .alphabetical: return "By folder, A to Z"
        }
    }
}

/// A library entry as Plex describes it, attribute for attribute.
public struct LibraryEntry: Sendable, Equatable {
    public let attributes: [String: String]
    public let files: [String]

    public init(attributes: [String: String], files: [String] = []) {
        self.attributes = attributes
        self.files = files
    }

    public var ratingKey: String { attributes["ratingKey"] ?? "" }
    public var title: String { attributes["title"] ?? "(untitled)" }
}
