import Foundation

public enum SyncError: Error, CustomStringConvertible {
    case rsyncMissing(String)
    case rootUnavailable(String)
    case rootSuspiciouslyEmpty(String)
    case failed(code: Int32, message: String)
    case cancelled

    public var description: String {
        switch self {
        case let .rsyncMissing(where_):
            return "plexsat's bundled rsync is missing (looked in \(where_))"
        case let .rootUnavailable(path):
            return "the library folder is not there: \(path)"
        case let .rootSuspiciouslyEmpty(path):
            return "refusing to sync: \(path) exists but looks empty, "
                 + "which usually means the drive is not mounted"
        case let .failed(code, message):
            return "rsync exited \(code): \(message)"
        case .cancelled:
            return "cancelled"
        }
    }
}

public struct SyncSummary: Sendable, Equatable {
    public let filesConsidered: Int
    public let bytesTransferred: Int64
    public let duration: TimeInterval
    public let dryRun: Bool
}

/// Where the canonical library lives.
public struct RemoteSpec: Sendable, Equatable, Codable {
    public let user: String
    public let host: String
    /// Path on the remote, relative to its home or absolute.
    public let path: String
    /// SSH private key. plexsat never handles a password: if key auth is not
    /// set up, the sync fails loudly rather than prompting anywhere the user
    /// cannot see it.
    public var identityFile: String?

    public init(user: String, host: String, path: String, identityFile: String? = nil) {
        self.user = user
        self.host = host
        self.path = path
        self.identityFile = identityFile
    }

    /// rsync's remote argument, always with a trailing slash so rsync copies
    /// the contents of the directory rather than the directory itself.
    public var rsyncSource: String {
        let p = path.hasSuffix("/") ? path : path + "/"
        return "\(user)@\(host):\(p)"
    }
}

/// Pulls the canonical library down with the bundled rsync.
///
/// Deliberately one-directional. The canonical server cannot be altered by
/// anything this type does, which is the property that makes a satellite safe
/// to run: a mistake here costs a re-download, never the library.
public actor SyncEngine {
    private let rsync: URL
    private let remote: RemoteSpec
    private let localRoot: URL
    private let excludes: [String]
    private var current: Process?

    public init(rsync: URL, remote: RemoteSpec, localRoot: URL, excludes: [String] = []) {
        self.rsync = rsync
        self.remote = remote
        self.localRoot = localRoot
        self.excludes = excludes
    }

    /// Find the rsync plexsat ships. Inside the app it lives in
    /// Contents/Helpers; PLEXSAT_RSYNC overrides for command-line testing.
    public static func bundledRsync(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        if let override = environment["PLEXSAT_RSYNC"], !override.isEmpty {
            let url = URL(fileURLWithPath: override)
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                throw SyncError.rsyncMissing(override)
            }
            return url
        }
        let helper = bundle.bundleURL
            .appendingPathComponent("Contents/Helpers/rsync")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw SyncError.rsyncMissing(helper.path)
        }
        return helper
    }

    /// Refuse to run when the library folder is missing or looks unmounted.
    ///
    /// An external drive that has gone away presents as an empty directory at
    /// the same path. Without this check a sync would happily treat 3 TB of
    /// absent media as "not downloaded yet" and start again from zero.
    private func checkRoot() throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localRoot.path,
                                             isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw SyncError.rootUnavailable(localRoot.path)
        }
        let contents = (try? FileManager.default.contentsOfDirectory(
            atPath: localRoot.path)) ?? []
        let meaningful = contents.filter { !$0.hasPrefix(".") }
        if meaningful.isEmpty {
            throw SyncError.rootSuspiciouslyEmpty(localRoot.path)
        }
    }

    private func arguments(dryRun: Bool) -> [String] {
        var args = [
            "-a",
            "--info=progress2",
            "--no-inc-recursive",   // progress2 needs the total up front
            "--append-verify",      // resume a part-transferred file
            "--partial-dir=.plexsat-partial",
            "--human-readable",
        ]
        if dryRun { args.append("--dry-run") }

        var ssh = ["ssh", "-o", "BatchMode=yes"]
        if let identity = remote.identityFile {
            ssh += ["-i", identity]
        }
        args.append("-e")
        args.append(ssh.joined(separator: " "))

        for pattern in excludes {
            args.append("--exclude")
            args.append(pattern)
        }
        args.append(remote.rsyncSource)
        args.append(localRoot.path.hasSuffix("/") ? localRoot.path : localRoot.path + "/")
        return args
    }

    /// Run a pull. `progress` is called on rsync's own cadence.
    public func pull(dryRun: Bool = false,
                     progress: @Sendable @escaping (RsyncProgress) -> Void)
    async throws -> SyncSummary {
        try checkRoot()

        let started = Date()
        let process = Process()
        process.executableURL = rsync
        process.arguments = arguments(dryRun: dryRun)

        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err

        try process.run()
        current = process

        // rsync separates progress updates with \r, so a line-oriented read
        // would block until the transfer ended.
        var last = RsyncProgress(bytes: 0, percent: 0, rate: "", eta: "",
                                 filesRemaining: nil, filesTotal: nil)
        var buffer = Data()
        let handle = out.fileHandleForReading
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let idx = buffer.firstIndex(where: { $0 == 0x0d || $0 == 0x0a }) {
                let lineData = buffer[buffer.startIndex..<idx]
                buffer.removeSubrange(buffer.startIndex...idx)
                guard let line = String(data: lineData, encoding: .utf8) else { continue }
                if let parsed = RsyncProgress.parse(line) {
                    last = parsed
                    progress(parsed)
                }
            }
        }

        process.waitUntilExit()
        current = nil

        let stderr = String(data: err.fileHandleForReading.readDataToEndOfFile(),
                            encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            if process.terminationReason == .uncaughtSignal {
                throw SyncError.cancelled
            }
            throw SyncError.failed(code: process.terminationStatus,
                                   message: stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        return SyncSummary(filesConsidered: last.filesTotal ?? 0,
                           bytesTransferred: last.bytes,
                           duration: Date().timeIntervalSince(started),
                           dryRun: dryRun)
    }

    public func cancel() {
        current?.terminate()
    }
}
