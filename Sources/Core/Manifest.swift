import Foundation

/// What plexsat knows to have been present on both sides.
///
/// This is the piece a one-way copy lacks. Without it, a file that is on the
/// canonical server and not here could be "not downloaded yet" or "deleted
/// here on purpose", and the only safe reading is the first. With it the two
/// are distinguishable: a file in the manifest was here, so its absence is a
/// deletion; a file not in the manifest never arrived, so its absence is not.
///
/// A file enters the manifest only by being observed on both sides at the same
/// size. Nothing is ever inferred from one side alone.
public struct Manifest: Codable, Sendable, Equatable {
    /// The volume this was recorded against. A manifest for another drive
    /// says nothing about this one and is discarded.
    public var volumeUUID: String
    /// The remote it was recorded against, for the same reason.
    public var remote: String
    /// Relative path to size in bytes.
    public var files: [String: Int64]
    public var updatedAt: Date

    public init(volumeUUID: String, remote: String, files: [String: Int64] = [:],
                updatedAt: Date = Date()) {
        self.volumeUUID = volumeUUID
        self.remote = remote
        self.files = files
        self.updatedAt = updatedAt
    }
}

public enum ManifestStore {
    /// The stored manifest, or an empty one when there is none or it was
    /// recorded against a different drive or remote.
    public static func load(from url: URL, volumeUUID: String, remote: String) -> Manifest {
        guard let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.volumeUUID == volumeUUID, manifest.remote == remote
        else { return Manifest(volumeUUID: volumeUUID, remote: remote) }
        return manifest
    }

    public static func save(_ manifest: Manifest, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let tmp = url.appendingPathExtension("tmp")
        try JSONEncoder().encode(manifest).write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }
}

/// What one pass should do, worked out from three listings and nothing else.
public struct SyncPlan: Sendable, Equatable {
    /// Missing or shorter here: fetch.
    public var resume: [String] = []
    /// Longer here than there: the canonical copy replaces it outright.
    public var replace: [String] = []
    /// Were here, are gone, and the canonical copy is unchanged since.
    public var deletedLocally: [String] = []
    /// Were on the canonical server, are gone, and the copy here is unchanged.
    public var deletedOnCanonical: [String] = []
    /// Manifest entries that no longer describe anything.
    public var forget: [String] = []
    public var pullBytes: Int64 = 0

    public var pull: [String] { resume + replace }

    public static func make(manifest: [String: Int64], remote: [String: Int64],
                            local: [String: Int64], mirrorsDeletions: Bool) -> SyncPlan {
        var plan = SyncPlan()
        var deleted = Set<String>()

        for (path, recorded) in manifest {
            switch (remote[path], local[path]) {
            case let (r?, nil):
                // Gone from here. It only counts as a deletion if the canonical
                // copy is still the one that was deleted: a file replaced
                // upstream since (a quality upgrade, say) is new content that
                // nobody here has decided anything about.
                if mirrorsDeletions && r == recorded {
                    plan.deletedLocally.append(path)
                    deleted.insert(path)
                } else {
                    plan.forget.append(path)
                }
            case let (nil, l?):
                // Gone from the canonical server. Only remove the copy here if
                // it is still the one that was synced.
                if mirrorsDeletions && l == recorded {
                    plan.deletedOnCanonical.append(path)
                } else {
                    plan.forget.append(path)
                }
            case (nil, nil):
                plan.forget.append(path)
            default:
                break
            }
        }

        for (path, size) in remote where !deleted.contains(path) {
            guard let have = local[path] else {
                plan.resume.append(path)
                plan.pullBytes += size
                continue
            }
            if have < size {
                plan.resume.append(path)
                plan.pullBytes += size - have
            } else if have > size {
                plan.replace.append(path)
                plan.pullBytes += size
            }
        }

        plan.resume.sort(); plan.replace.sort()
        plan.deletedLocally.sort(); plan.deletedOnCanonical.sort(); plan.forget.sort()
        return plan
    }
}

/// Lists the regular files under a folder.
public enum LocalScanner {
    public struct ScanError: Error, CustomStringConvertible {
        public let path: String
        public let underlying: String
        public var description: String { "could not read \(path): \(underlying)" }
    }

    public struct Result: Sendable {
        public var files: [String: Int64] = [:]
        /// Folders (relative, no trailing slash) that could not be read.
        public var unreadable: [String] = []

        public init() {}

        /// Whether `path` lies inside something that could not be read, and
        /// so cannot be said to exist or not.
        public func isUnknown(_ path: String) -> Bool {
            unreadable.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
    }

    /// Relative path to size for every regular file under `root`.
    ///
    /// A folder that cannot be read is reported rather than skipped silently.
    /// The caller must not conclude anything about files beneath it: a file
    /// that could not be reached would otherwise look deleted.
    public static func scan(root: String, excludedNames: Set<String>) throws -> Result {
        // Walk from the real path, and accept either spelling of it on the
        // way back. Foundation and the kernel disagree about /tmp and
        // /private/tmp, and guessing wrong must not turn into wrong names.
        guard let real = realpath(root, nil) else {
            throw ScanError(path: root, underlying: String(cString: strerror(errno)))
        }
        defer { free(real) }
        let rootURL = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        let prefixes = Set([rootURL.path, rootURL.resolvingSymlinksInPath().path, root])
            .map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        func relative(_ url: URL) -> String? {
            prefixes.first(where: { url.path.hasPrefix($0) })
                .map { String(url.path.dropFirst($0.count)) }
        }

        var result = Result()
        var outside: String?
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(
            at: rootURL, includingPropertiesForKeys: keys, options: [],
            errorHandler: { url, _ in
                if let path = relative(url) { result.unreadable.append(path) }
                else { outside = url.path }
                return true
            })
        else { throw ScanError(path: root, underlying: "cannot enumerate") }

        for case let url as URL in walker {
            if excludedNames.contains(url.lastPathComponent) {
                // Only a folder has descendants to skip. Asking the walker to
                // skip them for a file makes it abandon the rest of the folder
                // the file is in -- so one .DS_Store hid every file beside it.
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                    walker.skipDescendants()
                }
                continue
            }
            guard let path = relative(url) else {
                throw ScanError(path: url.path, underlying: "outside the library folder")
            }
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                result.unreadable.append(path)
                continue
            }
            guard values.isRegularFile == true else { continue }
            result.files[path] = Int64(values.fileSize ?? 0)
        }
        if let outside {
            throw ScanError(path: outside, underlying: "outside the library folder")
        }
        // The root itself being unreadable means nothing was read at all.
        if result.unreadable.contains("") {
            throw ScanError(path: root, underlying: "permission denied")
        }
        return result
    }
}

/// The exact spelling a listing holds for a path.
///
/// Swift compares strings by canonical equivalence, so "é" written as one
/// character and as "e" plus a combining accent are the same dictionary key.
/// macOS volumes agree; a Linux filesystem compares bytes and does not. A Mac
/// that received its files from another tool commonly holds the decomposed
/// form while the server holds the composed one, so a path must be handed to
/// each side in that side's own spelling or it names nothing there.
public enum Spelling {
    public static func asHeld(_ path: String, in listing: [String: Int64]) -> String {
        guard let index = listing.index(forKey: path) else { return path }
        return listing[index].key
    }
}
