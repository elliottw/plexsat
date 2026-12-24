import Foundation

/// Matches items between two servers that hold the same media.
///
/// Two keys, tried in order:
///
/// 1. `guid` -- Plex's own cross-server identity ("plex://episode/..."). Exact
///    and cheap, but absent for anything the metadata agents did not match.
/// 2. The media path relative to the library root. Both servers hold the same
///    tree at different absolute prefixes, so stripping the configured root
///    leaves an identical relative path. This is what makes home videos and
///    other unmatched media work, which is precisely where Trakt-style tools
///    give up.
public struct ItemIndex {
    public private(set) var byGuid: [String: Item] = [:]
    public private(set) var byPath: [String: Item] = [:]

    /// Absolute prefixes to strip from file paths, longest first.
    public let roots: [String]

    public init(items: [Item], roots: [String]) {
        self.roots = roots.sorted { $0.count > $1.count }
        for item in items { insert(item) }
    }

    private mutating func insert(_ item: Item) {
        if let guid = item.guid { byGuid[guid] = item }
        for file in item.files {
            if let rel = Self.relativePath(file, roots: self.roots) {
                byPath[rel] = item
            }
        }
    }

    /// Strip the first matching root. Returns nil when no root matches, which
    /// means the caller configured the wrong roots -- better to match nothing
    /// than to match the wrong thing on a coincidental suffix.
    public static func relativePath(_ file: String, roots: [String]) -> String? {
        for root in roots {
            let normalised = root.hasSuffix("/") ? root : root + "/"
            if file.hasPrefix(normalised) {
                return String(file.dropFirst(normalised.count))
            }
        }
        return nil
    }

    /// Find the counterpart of `item` in this index.
    public func match(_ item: Item) -> Item? {
        if let guid = item.guid, let hit = byGuid[guid] { return hit }
        for file in item.files {
            if let rel = Self.relativePath(file, roots: roots), let hit = byPath[rel] {
                return hit
            }
        }
        return nil
    }

    public var count: Int { byGuid.count + byPath.count }
}
