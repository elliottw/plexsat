import Foundation

public enum SyncError: Error, CustomStringConvertible {
    case rsyncMissing(String)
    case volumeMissing(String)
    case volumeUnpinned(String)
    case wrongVolume(path: String, expected: String, found: String)
    case scanFailed(String)
    case unsafePath(String)
    case failed(tool: String, code: Int32, message: String)
    case cancelled

    public var description: String {
        switch self {
        case let .rsyncMissing(where_):
            return "plexsat's bundled rsync is missing (looked in \(where_))"
        case let .volumeMissing(path):
            return "the library drive is not attached (\(path) is not there)"
        case let .volumeUnpinned(path):
            return "\(path) has not been pinned to a drive yet; open Settings"
        case let .wrongVolume(path, expected, found):
            return "refusing to touch \(path): it is on “\(found)”, "
                 + "not the library drive “\(expected)”"
        case let .scanFailed(why):
            return "could not read the library: \(why)"
        case let .unsafePath(path):
            return "refusing to act on a path outside the library: \(path)"
        case let .failed(tool, code, message):
            return "\(tool) exited \(code): \(message)"
        case .cancelled:
            return "cancelled"
        }
    }
}

/// Where the canonical library lives.
public struct RemoteSpec: Sendable, Equatable, Codable {
    public let user: String
    /// Empty means a folder on this machine, which is how the tests exercise
    /// the whole pipeline without a server.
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

    public var isLocal: Bool { host.isEmpty }

    /// rsync's remote argument, always with a trailing slash so rsync copies
    /// the contents of the directory rather than the directory itself.
    public var rsyncSource: String {
        let p = path.hasSuffix("/") ? path : path + "/"
        return isLocal ? p : "\(user)@\(host):\(p)"
    }
}

/// Drives the bundled rsync, and ssh for the one thing rsync cannot do.
public actor SyncEngine {
    private let rsync: URL
    public let remote: RemoteSpec
    private let excludes: [String]
    private let box = ProcessBox()

    public init(rsync: URL, remote: RemoteSpec, excludes: [String] = []) {
        self.rsync = rsync
        self.remote = remote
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

    /// Stop whatever is running. Safe to call from anywhere, at any time:
    /// it does not wait for the actor, which may be mid-transfer.
    public nonisolated func cancel() {
        box.terminate()
    }

    private var sshArguments: [String] {
        var args = ["-o", "BatchMode=yes"]
        if let identity = remote.identityFile { args += ["-i", identity] }
        return args
    }

    private var transportArguments: [String] {
        guard !remote.isLocal else { return [] }
        // rsync splits -e on whitespace but honours quotes.
        let words = (["ssh"] + sshArguments).map { $0.contains(" ") ? Shell.quote($0) : $0 }
        return ["-e", words.joined(separator: " ")]
    }

    private func check(_ output: Subprocess.Output, tool: String,
                       tolerating: Set<Int32> = []) throws {
        if box.wasCancelled { throw SyncError.cancelled }
        guard output.status == 0 || tolerating.contains(output.status) else {
            throw SyncError.failed(tool: tool, code: output.status, message: output.stderr)
        }
    }

    // MARK: - Listing

    public struct Listing: Sendable {
        public var files: [String: Int64] = [:]
        /// Modification time as rsync prints it, `2026/12/24 10:10:48`. Kept
        /// as text: it sorts correctly as it is, and is only ever compared.
        public var modified: [String: String] = [:]
        /// Names that were not valid UTF-8 and so cannot be matched reliably.
        public var unreadableNames = 0
    }

    /// Every regular file on the canonical side, with its size.
    public func listRemote() async throws -> Listing {
        box.reset()
        var args = ["-r", "--list-only", "--no-motd", "--no-h", "-8"]
        args += transportArguments
        for pattern in excludes { args += ["--exclude", pattern] }
        args.append(remote.rsyncSource)
        let output = try await Subprocess.run(rsync, args, box: box)
        try check(output, tool: "rsync")

        var listing = Listing()
        for line in output.stdout.split(separator: 0x0a) {
            guard line.first == UInt8(ascii: "-") else { continue }
            switch Self.parseListLine(bytes: Array(line)) {
            case let .file(path, size, modified):
                listing.files[path] = size
                listing.modified[path] = modified
            case .unreadableName: listing.unreadableNames += 1
            case .notAFile: break
            }
        }
        return listing
    }

    public enum ListLine: Equatable {
        case file(path: String, size: Int64, modified: String)
        /// A regular file whose name is not valid UTF-8 even once unescaped.
        case unreadableName
        case notAFile
    }

    /// One line of `rsync --list-only`:
    /// `-rw-r--r--      1,234 2026/12/24 10:10:48 some/file name.mkv`
    ///
    /// Works on bytes, not text. rsync escapes individual bytes it considers
    /// unprintable as `\#ooo`, and will escape two bytes of a three-byte
    /// character while leaving the first alone, so a line is not valid UTF-8
    /// until the escapes have been undone.
    public static func parseListLine(bytes: [UInt8]) -> ListLine {
        let space = UInt8(ascii: " ")
        guard bytes.first == UInt8(ascii: "-") else { return .notAFile }
        var i = 0
        func field() -> ArraySlice<UInt8>? {
            guard let end = bytes[i...].firstIndex(of: space) else { return nil }
            let value = bytes[i..<end]
            i = end
            while i < bytes.count, bytes[i] == space { i += 1 }
            return value
        }
        guard field() != nil, let sizeBytes = field(), let date = field() else { return .notAFile }
        // After the time comes exactly one space, then the name verbatim. A
        // name may itself begin with spaces, so nothing more is skipped.
        guard let timeEnd = bytes[i...].firstIndex(of: space), timeEnd + 1 < bytes.count,
              date.contains(UInt8(ascii: "/")), bytes[i..<timeEnd].contains(UInt8(ascii: ":")),
              let size = Int64(String(decoding: sizeBytes.filter { $0 != UInt8(ascii: ",") },
                                      as: UTF8.self))
        else { return .notAFile }
        let name = unescape(bytes: bytes[(timeEnd + 1)...])
        guard let path = String(validatingUTF8: name.map { CChar(bitPattern: $0) } + [0]) else {
            return .unreadableName
        }
        let modified = String(decoding: date, as: UTF8.self) + " "
            + String(decoding: bytes[i..<timeEnd], as: UTF8.self)
        return .file(path: path, size: size, modified: modified)
    }

    public static func parseListLine(_ line: String) -> (path: String, size: Int64)? {
        if case let .file(path, size, _) = parseListLine(bytes: Array(line.utf8)) {
            return (path, size)
        }
        return nil
    }

    static func unescape(bytes: ArraySlice<UInt8>) -> [UInt8] {
        let bytes = Array(bytes)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "\\"), i + 4 < bytes.count,
               bytes[i + 1] == UInt8(ascii: "#"),
               let value = UInt8(String(decoding: bytes[(i + 2)...(i + 4)], as: UTF8.self),
                                 radix: 8) {
                out.append(value)
                i += 5
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return out
    }

    public static func unescape(_ name: String) -> String {
        String(decoding: unescape(bytes: ArraySlice(name.utf8)), as: UTF8.self)
    }

    // MARK: - Pulling

    /// Fetch exactly these files. The list is handed to rsync NUL-separated
    /// in a file, so no name can be mistaken for a pattern or an option.
    ///
    /// An interrupted file is kept in `.plexsat-partial` and picked up from
    /// there next time, so a half-transferred episode never appears in the
    /// library where Plex would scan it. (rsync refuses --append-verify
    /// alongside --partial-dir; the partial folder is the better of the two
    /// for exactly that reason.)
    public func pull(_ files: [String], into localRoot: String,
                     progress: @Sendable @escaping (RsyncProgress) -> Void) async throws {
        guard !files.isEmpty else { return }
        box.reset()
        let list = FileManager.default.temporaryDirectory
            .appendingPathComponent("plexsat-files-\(UUID().uuidString)")
        try Data(files.joined(separator: "\0").utf8).write(to: list)
        defer { try? FileManager.default.removeItem(at: list) }

        var args = [
            "-a",
            "--info=progress2",
            "--no-inc-recursive",   // progress2 needs the total up front
            "--partial-dir=.plexsat-partial",
            "--human-readable",
            "--from0",
            "--files-from=\(list.path)",
        ]
        args += transportArguments
        args.append(remote.rsyncSource)
        args.append(localRoot.hasSuffix("/") ? localRoot : localRoot + "/")

        // rsync separates progress updates with \r, so reading by line would
        // show nothing until the transfer ended.
        let splitter = ProgressSplitter(progress)
        let output = try await Subprocess.run(rsync, args, box: box,
                                              onStdout: { splitter.feed($0) })
        // 24 is "some source files vanished", which is ordinary on a server
        // whose library changes while it is being read.
        try check(output, tool: "rsync", tolerating: [24])
    }

    // MARK: - Removing

    /// Remove files on the canonical side.
    ///
    /// With a `trashStamp` they are moved into that dated folder under
    /// `.plexsat-trash`, paths intact, and can be moved back. Without one they
    /// are erased, which is what frees the space.
    public func removeRemote(_ paths: [String], trashStamp: String?) async throws {
        guard !paths.isEmpty else { return }
        for path in paths where !RelativePath.isSafe(path) {
            throw SyncError.unsafePath(path)
        }
        box.reset()
        var root = remote.path
        if root.hasPrefix("~/") { root.removeFirst(2) }
        // xargs -0 and plain sh: available on Linux, BSD and busybox alike,
        // and the names never pass through a shell's parser.
        let action: String
        if let trashStamp {
            let script = #"for p do d="$0/$(dirname -- "$p")"; mkdir -p -- "$d" && mv -- "$p" "$d/" || exit 255; done"#
            action = "xargs -0 sh -c \(Shell.quote(script)) "
                   + Shell.quote(".plexsat-trash/\(trashStamp)")
        } else {
            // Not -f: a name that matches nothing must be an error. Passing
            // over it in silence would report a deletion that never happened,
            // and the next pass would fetch the file straight back.
            action = "xargs -0 rm --"
        }
        let command = "cd -- \(Shell.quote(root)) && \(action)"
        let input = Data((paths.joined(separator: "\0") + "\0").utf8)

        let output: Subprocess.Output
        if remote.isLocal {
            output = try await Subprocess.run(URL(fileURLWithPath: "/bin/sh"),
                                              ["-c", command], stdin: input, box: box)
        } else {
            output = try await Subprocess.run(
                URL(fileURLWithPath: "/usr/bin/ssh"),
                sshArguments + ["\(remote.user)@\(remote.host)", command],
                stdin: input, box: box)
        }
        try check(output, tool: remote.isLocal ? "sh" : "ssh")
    }
}

/// Splits rsync's output on \r and \n and reports each progress line.
private final class ProgressSplitter: @unchecked Sendable {
    private var buffer = Data()
    private let report: @Sendable (RsyncProgress) -> Void

    init(_ report: @Sendable @escaping (RsyncProgress) -> Void) { self.report = report }

    func feed(_ chunk: Data) {
        buffer.append(chunk)
        while let idx = buffer.firstIndex(where: { $0 == 0x0d || $0 == 0x0a }) {
            let lineData = buffer[buffer.startIndex..<idx]
            buffer.removeSubrange(buffer.startIndex...idx)
            if let line = String(data: lineData, encoding: .utf8),
               let parsed = RsyncProgress.parse(line) {
                report(parsed)
            }
        }
    }
}
