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
        // URLComponents leaves "+" alone and Plex reads it as a space, which
        // would quietly rewrite any title that contains one.
        comps.percentEncodedQuery = comps.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        return comps.url!
    }

    private func get(_ path: String, _ query: [String: String] = [:],
                     method: String = "GET", body: Data? = nil) async throws -> Data {
        var req = URLRequest(url: url(path, query))
        req.httpMethod = method
        req.httpBody = body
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

    // MARK: - Server

    /// Reads one attribute from XML or JSON, whichever the server sends.
    static func attribute(_ name: String, in data: Data) -> String? {
        let text = String(decoding: data, as: UTF8.self)
        let pattern = "\\b" + name + "\"?\\s*[:=]\\s*\"?([^\",\\s}>]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    public func identity() async throws -> (machineIdentifier: String, version: String) {
        let data = try await get("identity")
        guard let id = Self.attribute("machineIdentifier", in: data),
              let version = Self.attribute("version", in: data) else {
            throw PlexError.badStatus(0, "identity")
        }
        return (id, version)
    }

    /// How many things are being played from this server right now.
    public func activeSessions() async throws -> Int {
        Int(Self.attribute("size", in: try await get("status/sessions")) ?? "0") ?? 0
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

    public func libraryEntries(inSection section: Section, type: Int) async throws -> [LibraryEntry] {
        let data = try await get("library/sections/\(section.key)/all", ["type": String(type)])
        return MediaContainerParser.parse(data).libraryEntries()
    }

    /// One item in full, with its tags.
    public func detail(ratingKey: String) async throws
        -> (attributes: [String: String], tags: [String: [String]])? {
        MetadataDetailParser.parse(try await get("library/metadata/\(ratingKey)"))
    }

    /// The bytes of an image the server refers to by path, such as an item's
    /// `thumb` or `art`.
    public func image(path: String) async throws -> Data {
        try await get(path)
    }

    /// The name of the poster or background currently chosen for an item.
    public func selectedImage(_ artwork: Artwork, ratingKey: String) async throws -> String? {
        MetadataDetailParser.selectedImage(
            try await get("library/metadata/\(ratingKey)/\(artwork.rawValue)"))
    }

    // MARK: - Writes

    /// Edit an item's descriptive fields. Keys are Plex's own, for example
    /// `title.value` and `title.locked`.
    public func edit(ratingKey: String, _ fields: [String: String]) async throws {
        _ = try await get("library/metadata/\(ratingKey)", fields, method: "PUT")
    }

    public enum Artwork: String, Sendable { case poster = "posters", background = "arts" }

    /// Give an item this image as its poster or background, and select it.
    public func upload(_ artwork: Artwork, ratingKey: String, image: Data) async throws {
        _ = try await get("library/metadata/\(ratingKey)/\(artwork.rawValue)",
                          method: "POST", body: image)
    }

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
