import Foundation
import CryptoKit

/// What a metadata pass did.
public struct MetadataReport: Sendable, Equatable {
    public var compared = 0
    public var fieldsChanged = 0
    public var tagsChanged = 0
    public var artworkChanged = 0
    /// Albums, seasons and the like whose contents are grouped differently on
    /// the two servers, so that no one counterpart exists.
    public var regrouped = 0
    public var examples: [String] = []

    public var changed: Int { fieldsChanged + tagsChanged + artworkChanged }

    public var describing: String {
        "\(compared) compared · \(fieldsChanged) fields · \(tagsChanged) tag sets · "
        + "\(artworkChanged) images"
        + (regrouped > 0 ? " · \(regrouped) grouped differently" : "")
    }
}

/// Makes the library here read like the canonical one: titles and other
/// descriptive fields, tags, posters and backgrounds.
///
/// A satellite has no opinions of its own about how a library should look.
/// Whatever was edited on the canonical server is copied down and locked, so
/// that a later metadata refresh here does not undo it. Nothing goes up.
///
/// Matching starts from files, because those are the one thing both servers
/// certainly agree on. A film, episode or track is paired by its path (or by
/// Plex's identifier when the path does not line up), and a show, season,
/// artist or album is paired through the items inside it. Where the same
/// tracks are grouped into different albums on the two servers there is no
/// counterpart to copy from, and the entry is counted and left alone:
/// regrouping is not something Plex lets a field edit express.
public struct MetadataSync: Sendable {
    public let canonical: PlexClient
    public let local: PlexClient
    public let canonicalRoots: [String]
    public let localRoots: [String]
    public let excludedSections: Set<String>
    public let cacheURL: URL

    public init(canonical: PlexClient, local: PlexClient, canonicalRoots: [String],
                localRoots: [String], excludedSections: Set<String>, cacheURL: URL) {
        self.canonical = canonical
        self.local = local
        self.canonicalRoots = canonicalRoots
        self.localRoots = localRoots
        self.excludedSections = excludedSections
        self.cacheURL = cacheURL
    }

    // MARK: - What is compared

    /// Levels of each kind of library, outermost first; the last is the one
    /// that has files.
    static func levels(for kind: SectionKind) -> [Int] {
        switch kind {
        case .movie: return [1]
        case .show: return [2, 3, 4]
        case .artist: return [8, 9, 10]
        case .photo: return []
        }
    }

    /// Fields copied whenever the canonical server has a value for them.
    public static let fields = ["title", "titleSort", "originalTitle", "summary", "tagline",
                         "studio", "contentRating", "year", "originallyAvailableAt"]

    /// Levels worth reading in full for tags and artwork. Episodes and tracks
    /// are left out: there are tens of thousands, their images are frame
    /// grabs or their album's cover, and their tags are rarely edited.
    static let deepTypes: Set<Int> = [1, 2, 3, 8, 9]
    static let backgroundTypes: Set<Int> = [1, 2, 8]

    // MARK: - Pure logic

    /// Pair playable items: by file path first, since that is exact, then by
    /// Plex's identifier where it names one item on each side.
    public static func pairLeaves(local: [LibraryEntry], canonical: [LibraryEntry],
                                  localRoots: [String], canonicalRoots: [String])
        -> [(local: LibraryEntry, canonical: LibraryEntry)] {
        var byPath: [String: LibraryEntry] = [:]
        var byGuid: [String: [LibraryEntry]] = [:]
        for entry in canonical {
            for file in entry.files {
                if let rel = ItemIndex.relativePath(file, roots: canonicalRoots) {
                    byPath[rel] = entry
                }
            }
            if let guid = entry.attributes["guid"], guid.hasPrefix("plex://") {
                byGuid[guid, default: []].append(entry)
            }
        }
        var localGuidCount: [String: Int] = [:]
        for entry in local {
            if let guid = entry.attributes["guid"] { localGuidCount[guid, default: 0] += 1 }
        }
        var pairs: [(LibraryEntry, LibraryEntry)] = []
        for entry in local {
            var match: LibraryEntry?
            for file in entry.files {
                if let rel = ItemIndex.relativePath(file, roots: localRoots),
                   let hit = byPath[rel] { match = hit; break }
            }
            if match == nil, let guid = entry.attributes["guid"],
               localGuidCount[guid] == 1, let hits = byGuid[guid], hits.count == 1 {
                match = hits[0]
            }
            if let match { pairs.append((entry, match)) }
        }
        return pairs
    }

    /// Pair containers through what they contain. `attribute` names the
    /// container on a child, for example `parentRatingKey`. A container whose
    /// children point at more than one counterpart, or which shares its
    /// counterpart with another, is grouped differently and is left out.
    public static func pairParents(of pairs: [(local: LibraryEntry, canonical: LibraryEntry)],
                                   attribute: String)
        -> (pairs: [String: String], regrouped: Int) {
        var forward: [String: Set<String>] = [:]
        var backward: [String: Set<String>] = [:]
        for pair in pairs {
            guard let mine = pair.local.attributes[attribute],
                  let theirs = pair.canonical.attributes[attribute] else { continue }
            forward[mine, default: []].insert(theirs)
            backward[theirs, default: []].insert(mine)
        }
        var result: [String: String] = [:]
        var regrouped = 0
        for (mine, theirs) in forward {
            if theirs.count == 1, let only = theirs.first, backward[only]?.count == 1 {
                result[mine] = only
            } else {
                regrouped += 1
            }
        }
        return (result, regrouped)
    }

    /// The edit that makes `local` read like `canonical`, as Plex's own
    /// parameters. Empty when they already agree. A field the canonical
    /// server has no value for is left as it is here.
    public static func fieldEdits(local: [String: String], canonical: [String: String],
                                  fields: [String] = MetadataSync.fields) -> [String: String] {
        var edits: [String: String] = [:]
        for field in fields {
            guard let want = canonical[field], !want.isEmpty, local[field] != want else { continue }
            edits["\(field).value"] = want
            edits["\(field).locked"] = "1"
        }
        return edits
    }

    /// The edit that makes one kind of tag match, or nil when it already does.
    public static func tagEdits(kind: String, local: [String], canonical: [String]) -> [String: String]? {
        guard Set(local) != Set(canonical) else { return nil }
        var edits: [String: String] = ["\(kind).locked": "1"]
        for (index, tag) in canonical.filter({ !local.contains($0) }).enumerated() {
            edits["\(kind)[\(index)].tag.tag"] = tag
        }
        let extra = local.filter { !canonical.contains($0) }
        if !extra.isEmpty {
            // Plex takes the removals as one comma-separated list, so a tag
            // that itself contains a comma cannot be removed this way.
            edits["\(kind)[].tag.tag-"] = extra.joined(separator: ",")
        }
        return edits
    }

    /// What the canonical server last said about an entry's tags and images.
    /// When this is unchanged since the last pass there is nothing to re-read.
    static func fingerprint(_ attributes: [String: String]) -> String {
        [attributes["updatedAt"], attributes["thumb"], attributes["art"]]
            .map { $0 ?? "" }.joined(separator: "|")
    }

    // MARK: - Running

    private func sections(of client: PlexClient) async throws -> [Section] {
        try await client.sections().filter { !excludedSections.contains($0.title) }
    }

    private struct Job: Sendable {
        let type: Int
        let local: LibraryEntry
        let canonical: LibraryEntry
    }

    public func run(dryRun: Bool = false) async throws -> MetadataReport {
        var report = MetadataReport()
        var cache = Self.loadCache(cacheURL)
        var jobs: [Job] = []

        let canonicalSections = try await sections(of: canonical)
        for section in try await sections(of: local) {
            let levels = Self.levels(for: section.kind)
            guard let leafType = levels.last else { continue }
            let peers = canonicalSections.filter { $0.kind == section.kind }

            func both(_ type: Int) async throws -> (local: [LibraryEntry], canonical: [LibraryEntry]) {
                var theirs: [LibraryEntry] = []
                for peer in peers {
                    theirs += try await canonical.libraryEntries(inSection: peer, type: type)
                }
                return (try await local.libraryEntries(inSection: section, type: type), theirs)
            }

            let leaves = try await both(leafType)
            let leafPairs = Self.pairLeaves(local: leaves.local, canonical: leaves.canonical,
                                            localRoots: localRoots, canonicalRoots: canonicalRoots)
            jobs += leafPairs.map { Job(type: leafType, local: $0.local, canonical: $0.canonical) }

            // Containers, innermost first: the level just above the files is
            // named by `parentRatingKey`, the one above that by `grandparent…`.
            let containerLevels = levels.dropLast().reversed()
            for (distance, type) in containerLevels.enumerated() {
                let attribute = distance == 0 ? "parentRatingKey" : "grandparentRatingKey"
                let paired = Self.pairParents(of: leafPairs, attribute: attribute)
                report.regrouped += paired.regrouped
                let entries = try await both(type)
                let theirs = Dictionary(entries.canonical.map { ($0.ratingKey, $0) },
                                        uniquingKeysWith: { a, _ in a })
                for entry in entries.local {
                    guard let key = paired.pairs[entry.ratingKey], let match = theirs[key] else { continue }
                    jobs.append(Job(type: type, local: entry, canonical: match))
                }
            }
        }
        report.compared = jobs.count

        // Fields, straight from the listings.
        for job in jobs {
            var fields = Self.fields
            if job.type == 10 { fields.append("index") }
            var edits = Self.fieldEdits(local: job.local.attributes,
                                        canonical: job.canonical.attributes, fields: fields)
            // Plex rewrites some values as it stores them (a sort title loses
            // its leading punctuation, say), so the two servers never quite
            // agree. Ask for a given value once, not on every pass.
            for key in edits.keys where key.hasSuffix(".value") {
                let tried = "tried:\(job.local.ratingKey):\(key)"
                if cache[tried] == edits[key] {
                    edits[key] = nil
                    edits[String(key.dropLast(5)) + "locked"] = nil
                } else {
                    cache[tried] = edits[key]
                }
            }
            guard !edits.isEmpty else { continue }
            if !dryRun { try await local.edit(ratingKey: job.local.ratingKey, edits) }
            report.fieldsChanged += edits.count / 2
            if report.examples.count < 8 {
                let names = edits.keys.filter { $0.hasSuffix(".value") }
                    .map { String($0.dropLast(6)) }.sorted().joined(separator: ", ")
                report.examples.append("\(job.canonical.title): \(names)")
            }
        }

        // Tags and images, only where the canonical entry has changed since
        // it was last read. A few at a time: the first pass reads thousands.
        let stale = jobs.filter {
            Self.deepTypes.contains($0.type)
                && cache["\($0.type):\($0.local.ratingKey)"] != Self.fingerprint($0.canonical.attributes)
        }
        let width = 6
        var index = 0
        while index < stale.count {
            try Task.checkCancellation()
            let batch = Array(stale[index..<min(index + width, stale.count)])
            index += batch.count
            let results = await withTaskGroup(of: (Job, Deep?).self) { group in
                for job in batch {
                    group.addTask { (job, try? await self.deep(job, dryRun: dryRun)) }
                }
                var out: [(Job, Deep?)] = []
                for await result in group { out.append(result) }
                return out
            }
            for (job, deep) in results {
                // A failure is not remembered, so the entry is read again.
                guard let deep else { continue }
                report.tagsChanged += deep.tags
                report.artworkChanged += deep.images
                if deep.images > 0 && report.examples.count < 8 {
                    report.examples.append("\(job.canonical.title): artwork")
                }
                cache["\(job.type):\(job.local.ratingKey)"] = Self.fingerprint(job.canonical.attributes)
            }
            if !dryRun && index % (width * 20) == 0 { Self.saveCache(cache, to: cacheURL) }
        }
        if !dryRun { Self.saveCache(cache, to: cacheURL) }
        return report
    }

    private struct Deep: Sendable { var tags = 0; var images = 0 }

    private func deep(_ job: Job, dryRun: Bool) async throws -> Deep {
        var done = Deep()
        guard let theirs = try await canonical.detail(ratingKey: job.canonical.ratingKey),
              let mine = try await local.detail(ratingKey: job.local.ratingKey) else { return done }

        var edits: [String: String] = [:]
        for kind in MetadataDetailParser.tagKinds.map({ $0.lowercased() }) {
            if let change = Self.tagEdits(kind: kind, local: mine.tags[kind] ?? [],
                                          canonical: theirs.tags[kind] ?? []) {
                edits.merge(change) { a, _ in a }
                done.tags += 1
            }
        }
        if !edits.isEmpty && !dryRun {
            try await local.edit(ratingKey: job.local.ratingKey, edits)
        }

        var images: [(String, PlexClient.Artwork)] = [("thumb", .poster)]
        if Self.backgroundTypes.contains(job.type) { images.append(("art", .background)) }
        for (attribute, artwork) in images {
            guard let path = theirs.attributes[attribute] else { continue }
            // Cheap check first. Most entries have the same image chosen on
            // both servers, and saying so takes two small requests instead of
            // two downloads.
            if let a = try await canonical.selectedImage(artwork, ratingKey: job.canonical.ratingKey),
               let b = try? await local.selectedImage(artwork, ratingKey: job.local.ratingKey),
               a == b { continue }
            let wanted = try await canonical.image(path: path)
            guard !wanted.isEmpty else { continue }
            var have = Data()
            if let localPath = mine.attributes[attribute] {
                have = (try? await local.image(path: localPath)) ?? Data()
            }
            guard SHA256.hash(data: wanted) != SHA256.hash(data: have) else { continue }
            if !dryRun {
                try await local.upload(artwork, ratingKey: job.local.ratingKey, image: wanted)
            }
            done.images += 1
        }
        return done
    }

    // MARK: - Cache

    static func loadCache(_ url: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return cache
    }

    static func saveCache(_ cache: [String: String], to url: URL) {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
