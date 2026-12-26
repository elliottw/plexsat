import Foundation

public enum PlexError: Error, CustomStringConvertible {
    case badStatus(Int, String)
    case malformedResponse(String)

    public var description: String {
        switch self {
        case let .badStatus(code, path): return "Plex returned HTTP \(code) for \(path)"
        case let .malformedResponse(what): return "Could not read Plex's response: \(what)"
        }
    }
}

/// A read/write client for one Plex Media Server.
///
/// Plex speaks XML on these endpoints. It will emit JSON with an Accept
/// header, but the XML shape is the documented-by-practice one and is what
/// every other tool parses, so we stay with it rather than depend on an
/// undocumented JSON projection.
public struct PlexClient: Sendable {
    public let baseURL: URL
    private let token: String
    private let session: URLSession

    public init(baseURL: URL, token: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    // MARK: - Requests

    private func url(_ path: String, _ query: [String: String] = [:]) -> URL {
        var comps = URLComponents(url: baseURL.appendingPathComponent(path),
                                  resolvingAgainstBaseURL: false)!
        // The token goes in the query because that is the only place Plex
        // accepts it on these endpoints. It is therefore visible in any proxy
        // log in front of the server -- a reason to keep plexsat talking
        // straight to Plex rather than through anything that logs URLs.
        comps.queryItems = (query.map { URLQueryItem(name: $0.key, value: $0.value) }
                            + [URLQueryItem(name: "X-Plex-Token", value: token)])
        return comps.url!
    }

    private func get(_ path: String, _ query: [String: String] = [:],
                     method: String = "GET") async throws -> Data {
        var req = URLRequest(url: url(path, query))
        req.httpMethod = method
        req.timeoutInterval = 120
        req.setValue("plexsat", forHTTPHeaderField: "X-Plex-Product")
        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw PlexError.badStatus(http.statusCode, path)
        }
        return data
    }

    /// Plex's state-mutating endpoints are GETs that return an empty body.
    @discardableResult
    private func command(_ path: String, _ query: [String: String]) async throws -> Data {
        var q = query
        q["identifier"] = "com.plexapp.plugins.library"
        return try await get(path, q)
    }

    // MARK: - Reads

    public func sections() async throws -> [Section] {
        let container = MediaContainerParser.parse(try await get("library/sections"))
        return container.directories.compactMap { d in
            guard let key = d["key"], let title = d["title"],
                  let kind = d["type"].flatMap(SectionKind.init(rawValue:))
            else { return nil }
            return Section(key: key, kind: kind, title: title)
        }
    }

    /// Every item in a section, with its watch state and file paths.
    ///
    /// The `type` filter matters: a section listed without one returns its
    /// top-level containers, which carry no file and so cannot be matched
    /// across servers at all.
    ///
    /// - show sections return series; watch state lives on the episode
    ///   (`type=4`), and series-level counts are derived from it.
    /// - artist sections return artists; state lives on the track
    ///   (`type=10`). Without this an audiobook's position never syncs.
    /// - movie sections already list the playable item.
    public func items(inSection section: Section) async throws -> [Item] {
        var query: [String: String] = [:]
        switch section.kind {
        case .show:   query["type"] = "4"   // episodes
        case .artist: query["type"] = "10"  // tracks
        case .movie, .photo: break
        }
        let data = try await get("library/sections/\(section.key)/all", query)
        return MediaContainerParser.parse(data).items(defaultSectionKey: section.key)
    }

    /// The in-progress set. Much cheaper than walking every section, and it is
    /// exactly the items whose resume position matters.
    public func onDeck() async throws -> [Item] {
        MediaContainerParser.parse(try await get("library/onDeck")).items(defaultSectionKey: "")
    }

    /// Plex's numeric item types for each level of a library that has its own
    /// "date added".
    public static func datedTypes(for kind: SectionKind) -> [Int] {
        switch kind {
        case .movie: return [1]
        case .show: return [2, 3, 4]       // show, season, episode
        case .artist: return [8, 9, 10]    // artist, album, track
        case .photo: return []
        }
    }

    public func datedEntries(inSection section: Section, type: Int) async throws -> [DatedEntry] {
        let data = try await get("library/sections/\(section.key)/all", ["type": String(type)])
        return MediaContainerParser.parse(data).datedEntries()
    }

    // MARK: - Writes

    /// Ask the server to rescan every library for added and removed files.
    public func refreshLibraries() async throws {
        _ = try await get("library/sections/all/refresh")
    }

    /// Set when an item was added, in Unix seconds. This is the field Plex
    /// sorts "Recently Added" by; it is otherwise the moment this server
    /// first scanned the file.
    public func setAddedAt(section: Section, type: Int, ratingKey: String,
                           addedAt: Int) async throws {
        _ = try await get("library/sections/\(section.key)/all",
                          ["type": String(type), "id": ratingKey,
                           "addedAt.value": String(addedAt)], method: "PUT")
    }

    /// Set a resume position, in milliseconds.
    public func setProgress(ratingKey: String, milliseconds: Int) async throws {
        try await command("/:/progress", ["key": ratingKey, "time": String(milliseconds),
                                         "state": "stopped"])
    }

    /// Mark watched. Plex increments viewCount and clears the resume position.
    public func markWatched(ratingKey: String) async throws {
        try await command("/:/scrobble", ["key": ratingKey])
    }

    /// Mark unwatched.
    public func markUnwatched(ratingKey: String) async throws {
        try await command("/:/unscrobble", ["key": ratingKey])
    }

    /// Set a user rating on Plex's 0...10 scale.
    public func rate(ratingKey: String, rating: Double) async throws {
        try await command("/:/rate", ["key": ratingKey,
                                      "rating": String(format: "%.1f", rating)])
    }
}
