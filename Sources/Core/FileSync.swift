import Foundation

public struct FileSyncOutcome: Sendable, Equatable {
    public var pulled = 0
    public var trashedOnCanonical = 0
    public var trashedLocally = 0
    /// Deletions made here that exceed the tripwire and wait for a decision.
    public var heldUp: [String] = []
    /// Deletions made on the canonical server, likewise.
    public var heldDown: [String] = []
    /// Files now known to be present on both sides.
    public var tracked = 0
    public var unreadableNames = 0

    public init() {}

    public var describing: String {
        var parts: [String] = []
        if pulled > 0 { parts.append("\(pulled) fetched") }
        if trashedOnCanonical > 0 { parts.append("\(trashedOnCanonical) removed from canonical") }
        if trashedLocally > 0 { parts.append("\(trashedLocally) removed here") }
        parts.append("\(tracked) files in step")
        return parts.joined(separator: " · ")
    }
}

/// One pass of file sync: compare, mirror deletions, fetch.
///
/// The order of the safeguards matters more than any one of them.
///
/// 1. The library folder must be on the pinned volume. Checked before reading
///    anything, again after the scan, and again before each destructive step,
///    because a drive can leave at any moment.
/// 2. Both listings must complete without a single error. A partial listing
///    is indistinguishable from a deletion.
/// 3. Only files in the manifest can ever be deleted, on either side. A file
///    that merely has not arrived yet is not in it.
/// 4. More deletions than the tripwire allows are held for a person to
///    confirm, and are not re-fetched in the meantime.
/// 5. Nothing is destroyed. Both sides move files into a dated
///    `.plexsat-trash` folder.
public struct FileSync: Sendable {
    public static let trashFolder = ".plexsat-trash"
    /// plexsat's own folders, and the ones macOS keeps on every volume.
    static let internalExcludes = [trashFolder, ".plexsat-partial", ".Trashes", ".fseventsd",
                                   ".Spotlight-V100", ".TemporaryItems",
                                   ".DocumentRevisions-V100", ".DS_Store"]

    public let engine: SyncEngine
    public let localRoot: String
    public let pinned: VolumeIdentity
    public let manifestURL: URL
    public let mirrorsDeletions: Bool
    public let tripwire: Int
    public let excludedNames: Set<String>

    public init(rsync: URL, remote: RemoteSpec, localRoot: String, pinned: VolumeIdentity,
                manifestURL: URL, mirrorsDeletions: Bool, tripwire: Int,
                excludes: [String]) {
        let all = Array(Set(excludes + Self.internalExcludes)).sorted()
        self.engine = SyncEngine(rsync: rsync, remote: remote, excludes: all)
        self.localRoot = localRoot
        self.pinned = pinned
        self.manifestURL = manifestURL
        self.mirrorsDeletions = mirrorsDeletions
        self.tripwire = max(0, tripwire)
        self.excludedNames = Set(all)
    }

    public struct Snapshot: Sendable {
        public let plan: SyncPlan
        public let remote: [String: Int64]
        public let local: [String: Int64]
        public let manifest: Manifest
        public let unreadableNames: Int
    }

    func verifyVolume() throws {
        switch VolumeProbe.check(path: localRoot, pinned: pinned) {
        case .attached: return
        case .missing: throw SyncError.volumeMissing(localRoot)
        case .unpinned: throw SyncError.volumeUnpinned(localRoot)
        case let .wrongVolume(expected, found):
            throw SyncError.wrongVolume(path: localRoot, expected: expected.name,
                                        found: found.name)
        }
    }

    /// Read both sides and work out what a pass would do. Changes nothing.
    public func snapshot() async throws -> Snapshot {
        try verifyVolume()
        let listing = try await engine.listRemote()
        let scan: LocalScanner.Result
        do {
            scan = try LocalScanner.scan(root: localRoot, excludedNames: excludedNames)
        } catch {
            throw SyncError.scanFailed("\(error)")
        }
        let local = scan.files
        // The scan can take a while on a big library. If the drive left during
        // it, what was read is a fragment and must not be believed.
        try verifyVolume()
        let manifest = ManifestStore.load(from: manifestURL, volumeUUID: pinned.uuid,
                                          remote: engine.remote.rsyncSource)
        // A folder that could not be read is tolerable only if nothing we
        // track or expect lives in it. Otherwise its files would read as
        // deleted, or be fetched over copies that are really there.
        if !scan.unreadable.isEmpty {
            let affected = manifest.files.keys.first(where: scan.isUnknown)
                ?? listing.files.keys.first(where: scan.isUnknown)
            if let affected {
                throw SyncError.scanFailed(
                    "no permission to read part of the library (\(affected))")
            }
        }
        let plan = SyncPlan.make(manifest: manifest.files, remote: listing.files,
                                 local: local, mirrorsDeletions: mirrorsDeletions)
        return Snapshot(plan: plan, remote: listing.files, local: local,
                        manifest: manifest, unreadableNames: listing.unreadableNames)
    }

    private func allowed(_ paths: [String], approved: Set<String>) -> Bool {
        paths.count <= tripwire || Set(paths).isSubset(of: approved)
    }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }

    private func localSize(_ path: String) -> Int64? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: localRoot + "/" + path)
        guard attrs?[.type] as? FileAttributeType == .typeRegular else { return nil }
        return (attrs?[.size] as? NSNumber)?.int64Value
    }

    private func trashLocal(_ paths: [String], stamp: String) throws -> Int {
        var moved = 0
        for path in paths {
            guard RelativePath.isSafe(path) else { throw SyncError.unsafePath(path) }
            let source = URL(fileURLWithPath: localRoot + "/" + path)
            let target = URL(fileURLWithPath: localRoot + "/\(Self.trashFolder)/\(stamp)/" + path)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: source, to: target)
            moved += 1
        }
        return moved
    }

    /// Run a pass. `approvedUp` and `approvedDown` are deletions a person has
    /// confirmed; they let a set larger than the tripwire through, but only if
    /// what is found now is no more than what was confirmed.
    public func run(approvedUp: Set<String> = [], approvedDown: Set<String> = [],
                    progress: @Sendable @escaping (RsyncProgress) -> Void = { _ in })
    async throws -> FileSyncOutcome {
        let snap = try await snapshot()
        let plan = snap.plan
        var manifest = snap.manifest
        var outcome = FileSyncOutcome()
        outcome.unreadableNames = snap.unreadableNames
        let stamp = Self.stamp()

        for path in plan.forget { manifest.files[path] = nil }

        func save() throws {
            manifest.updatedAt = Date()
            try ManifestStore.save(manifest, to: manifestURL)
        }

        // Deletions made here, going up.
        if !plan.deletedLocally.isEmpty {
            if allowed(plan.deletedLocally, approved: approvedUp) {
                try verifyVolume()
                // Look once more: anything that has reappeared is not deleted.
                let gone = plan.deletedLocally.filter { localSize($0) == nil }
                try await engine.trashRemote(gone, stamp: stamp)
                for path in plan.deletedLocally { manifest.files[path] = nil }
                outcome.trashedOnCanonical = gone.count
                try save()
            } else {
                outcome.heldUp = plan.deletedLocally
            }
        }

        // Deletions made on the canonical server, coming down.
        if !plan.deletedOnCanonical.isEmpty {
            if allowed(plan.deletedOnCanonical, approved: approvedDown) {
                try verifyVolume()
                outcome.trashedLocally = try trashLocal(plan.deletedOnCanonical, stamp: stamp)
                for path in plan.deletedOnCanonical { manifest.files[path] = nil }
                try save()
            } else {
                outcome.heldDown = plan.deletedOnCanonical
            }
        }

        // Fetch. plan.pull already leaves out everything deleted here, held or
        // not, so a deletion awaiting a decision does not quietly come back.
        var pullError: Error?
        do {
            try verifyVolume()
            try await engine.pull(plan.pull, into: localRoot, progress: progress)
        } catch {
            pullError = error
        }

        // Record what is now demonstrably on both sides. This runs even after
        // a failed transfer, so the files that did arrive are not forgotten --
        // but only while the drive is still the right one.
        if VolumeProbe.check(path: localRoot, pinned: pinned).isAttached {
            for path in plan.pull {
                if let want = snap.remote[path], localSize(path) == want {
                    manifest.files[path] = want
                    outcome.pulled += 1
                }
            }
            for (path, size) in snap.remote where snap.local[path] == size {
                manifest.files[path] = size
            }
            try save()
        }
        outcome.tracked = manifest.files.count

        if let pullError { throw pullError }
        return outcome
    }

    /// Stop tracking these files, so that whatever was decided about them
    /// sticks: a held local deletion that is forgotten gets fetched again, and
    /// a held canonical deletion that is forgotten leaves the local copy alone
    /// for good.
    public func forget(_ paths: [String]) throws {
        var manifest = ManifestStore.load(from: manifestURL, volumeUUID: pinned.uuid,
                                          remote: engine.remote.rsyncSource)
        for path in paths { manifest.files[path] = nil }
        manifest.updatedAt = Date()
        try ManifestStore.save(manifest, to: manifestURL)
    }
}
