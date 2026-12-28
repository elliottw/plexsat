import Foundation
import AppKit

public enum MirrorError: Error, CustomStringConvertible {
    case notConfigured(String)
    case olderHere(local: String, canonical: String)
    case playing(Int)
    case remote(String)
    case rewrite(String)
    case pathsDoNotResolve(found: Int, of: Int)
    case wouldNotStop
    case didNotComeBack(String)
    case cancelled

    public var description: String {
        switch self {
        case let .notConfigured(what): return "library copy is not set up: \(what)"
        case let .olderHere(local, canonical):
            return "Plex here (\(local)) is older than the canonical server (\(canonical)); "
                 + "update it before copying the library"
        case let .playing(n): return "\(n) thing\(n == 1 ? " is" : "s are") playing here; library copy put off"
        case let .remote(message): return "could not snapshot the canonical library: \(message)"
        case let .rewrite(message): return "could not prepare the copied library: \(message)"
        case let .pathsDoNotResolve(found, of):
            return "only \(found) of \(of) sampled files in the copied library exist here; left alone"
        case .wouldNotStop: return "Plex here would not stop; library left alone"
        case let .didNotComeBack(why):
            return "Plex did not come back on the copied library (\(why)); previous library restored"
        case .cancelled: return "library copy stopped"
        }
    }
}

public struct MirrorReport: Sendable {
    public var sections = 0
    public var artworkCopied = false
    public var seconds = 0
    public var dryRun = false
    public var describing: String {
        (dryRun ? "library copy checked" : "library copied from canonical")
            + " · \(sections) libraries" + (artworkCopied ? " · artwork updated" : "")
            + " · \(seconds)s"
    }
}

/// Replaces the Plex library here with a copy of the canonical server's.
///
/// Field-by-field copying cannot carry how albums were merged, split or
/// re-matched, nor playlists and collections; the database can. Plex does not
/// support moving a database between operating systems, so everything here is
/// defensive: the copy is taken with Plex's own SQLite, checked, tried against
/// the files on this drive, and the previous library is kept and put back if
/// Plex does not come up on the new one.
public struct DatabaseMirror: Sendable {
    public static let names = ["com.plexapp.plugins.library.db",
                               "com.plexapp.plugins.library.blobs.db"]
    /// Where the snapshot is written on the canonical server, under its home.
    public static let remoteFolder = ".plexsat-db"

    public let rsync: URL
    public let remote: RemoteSpec
    public let canonicalRoot: String
    public let localRoot: String
    public let canonical: PlexClient
    public let local: PlexClient
    public var plexApp = "/Applications/Plex Media Server.app"
    public var dataDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Plex Media Server")
    public var cacheDirectory: URL
    public var copiesArtwork = true
    /// Overrides discovery of the canonical server's data folder.
    public var remoteDataDirectory: String?
    private let box = ProcessBox()

    public init(rsync: URL, remote: RemoteSpec, canonicalRoot: String, localRoot: String,
                canonical: PlexClient, local: PlexClient, cacheDirectory: URL) {
        self.rsync = rsync; self.remote = remote
        self.canonicalRoot = canonicalRoot; self.localRoot = localRoot
        self.canonical = canonical; self.local = local
        self.cacheDirectory = cacheDirectory
    }

    public func cancel() { box.terminate() }

    // MARK: - Pure pieces

    /// True when a server at `local` can open a database written by `canonical`.
    /// Plex upgrades an older database on start; it cannot read a newer one.
    public static func canOpen(local: String, canonical: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            v.split(separator: "-").first.map { $0.split(separator: ".").map { Int($0) ?? 0 } } ?? []
        }
        let a = parts(local), b = parts(canonical)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return true
    }

    static func sqlText(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// Points every file path at this machine. Only a leading prefix is
    /// replaced, and only up to a path separator, so a folder that merely
    /// starts with the same letters is left alone.
    public static func rewriteSQL(from: String, to: String) -> String {
        let f = from.hasSuffix("/") ? String(from.dropLast()) : from
        let t = to.hasSuffix("/") ? String(to.dropLast()) : to
        func swap(_ table: String, _ column: String, _ head: String = "") -> String {
            let old = head + f, new = head + t, m = old.count
            return "UPDATE \(table) SET \(column) = \(sqlText(new)) || substr(\(column), \(m + 1)) "
                 + "WHERE \(column) = \(sqlText(old)) "
                 + "OR substr(\(column), 1, \(m + 1)) = \(sqlText(old + "/"));"
        }
        return ["BEGIN;",
                swap("section_locations", "root_path"),
                swap("media_parts", "file"),
                swap("media_streams", "url", "file://"),
                "COMMIT;"].joined(separator: "\n")
    }

    /// Runs on the canonical server. Finds its Plex by the running process,
    /// so nothing about that machine's layout has to be configured, and takes
    /// the snapshot with Plex's own SQLite while the server keeps running.
    /// `.backup` overwrites whatever an earlier run left behind.
    public static func snapshotScript(dataDirectory: String?) -> String {
        """
        set -e
        exe=""
        for p in $(pgrep -u "$(id -u)" -f "Plex Media Server" || true); do
          e=$(readlink "/proc/$p/exe" 2>/dev/null || true)
          case "$e" in *"/Plex Media Server") exe="$e"; pid="$p"; break;; esac
        done
        [ -n "$exe" ] || { echo "Plex Media Server is not running there" >&2; exit 3; }
        sqlite="$(dirname "$exe")/Plex SQLite"
        [ -x "$sqlite" ] || { echo "no Plex SQLite beside the server" >&2; exit 3; }
        data=\(dataDirectory.map(Shell.quote) ?? "\"\"")
        if [ -z "$data" ]; then
          base=$(tr '\\0' '\\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^PLEX_MEDIA_SERVER_APPLICATION_SUPPORT_DIR=//p' | head -1)
          [ -n "$base" ] || base="$HOME/Library/Application Support"
          data="$base/Plex Media Server"
        fi
        db="$data/Plug-in Support/Databases"
        [ -f "$db/com.plexapp.plugins.library.db" ] || { echo "no library database found" >&2; exit 3; }
        out="$HOME/\(remoteFolder)"
        mkdir -p "$out"; chmod 700 "$out"
        for n in \(names.joined(separator: " ")); do
          "$sqlite" "file:$db/$n?mode=ro" ".backup '$out/$n'"
        done
        echo "data=$data"
        """
    }

    // MARK: - Running things

    private var ssh: [String] {
        var a = ["-o", "BatchMode=yes"]
        if let i = remote.identityFile { a += ["-i", i] }
        return a
    }
    private var target: String { "\(remote.user)@\(remote.host)" }

    private func run(_ tool: String, _ args: [String], stdin: Data? = nil) async throws -> Subprocess.Output {
        let out = try await Subprocess.run(URL(fileURLWithPath: tool), args, stdin: stdin, box: box)
        if box.wasCancelled { throw MirrorError.cancelled }
        return out
    }

    private func rsyncDown(_ source: String, to destination: String, extra: [String]) async throws {
        let transport = (["ssh"] + ssh).map { $0.contains(" ") ? Shell.quote($0) : $0 }
            .joined(separator: " ")
        // -s: the remote path has spaces in it and must not be split by the
        // remote shell.
        let out = try await run(rsync.path, ["-s", "-z", "--partial", "-e", transport] + extra
                                + ["\(target):\(source)", destination])
        guard out.status == 0 else {
            throw MirrorError.remote("rsync \(out.status): \(out.stderr.suffix(300))")
        }
    }

    private var plexSQLite: String { plexApp + "/Contents/MacOS/Plex SQLite" }

    private func sqlite(_ database: URL, _ sql: String) async throws -> String {
        let out = try await run(plexSQLite, [database.path], stdin: Data(sql.utf8))
        guard out.status == 0 else { throw MirrorError.rewrite(String(out.stderr.suffix(300))) }
        return String(decoding: out.stdout, as: UTF8.self)
    }

    private func plexPIDs() async -> [String] {
        guard let out = try? await run("/usr/bin/pgrep", ["-x", "Plex Media Server"]) else { return [] }
        return String(decoding: out.stdout, as: UTF8.self)
            .split(whereSeparator: \.isNewline).map(String.init)
    }

    private func waitForPlex(up: Bool, seconds: Int) async -> Bool {
        for _ in 0..<seconds {
            if up {
                if (try? await local.identity()) != nil { return true }
            } else if await plexPIDs().isEmpty { return true }
            try? await Task.sleep(for: .seconds(1))
        }
        return false
    }

    // MARK: - The copy

    /// `beforeSwap` runs after everything slow is done and just before Plex
    /// here is stopped: the moment to send up anything watched here, because
    /// the copy replaces this server's own watch state.
    public func run(dryRun: Bool = false,
                    progress: @Sendable (String) -> Void = { _ in },
                    beforeSwap: @Sendable () async -> Void = {}) async throws -> MirrorReport {
        let started = Date()
        var report = MirrorReport(); report.dryRun = dryRun
        guard !remote.isLocal else {
            throw MirrorError.notConfigured("no canonical server to reach over SSH")
        }
        guard !canonicalRoot.isEmpty, !localRoot.isEmpty else {
            throw MirrorError.notConfigured("library folders")
        }
        guard FileManager.default.isExecutableFile(atPath: plexSQLite) else {
            throw MirrorError.notConfigured("no Plex Media Server at \(plexApp)")
        }
        let fm = FileManager.default
        let databases = dataDirectory.appendingPathComponent("Plug-in Support/Databases")

        let here = try await local.identity(), there = try await canonical.identity()
        guard Self.canOpen(local: here.version, canonical: there.version) else {
            throw MirrorError.olderHere(local: here.version, canonical: there.version)
        }

        progress("snapshotting the canonical library")
        let snap = try await run("/usr/bin/ssh", ssh + [target, "sh -s"],
                                 stdin: Data(Self.snapshotScript(dataDirectory: remoteDataDirectory).utf8))
        guard snap.status == 0 else { throw MirrorError.remote(String(snap.stderr.suffix(300))) }
        let remoteData = String(decoding: snap.stdout, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .first { $0.hasPrefix("data=") }.map { String($0.dropFirst(5)) }
        guard let remoteData, !remoteData.isEmpty else {
            throw MirrorError.remote("the snapshot did not say where the server keeps its data")
        }

        // Kept between runs so rsync only has to send what changed. The
        // snapshot on the server is left in place for the same reason.
        let fetched = cacheDirectory.appendingPathComponent("fetched")
        let staged = cacheDirectory.appendingPathComponent("staged")
        try fm.createDirectory(at: fetched, withIntermediateDirectories: true)
        progress("fetching the library database")
        for name in Self.names {
            try await rsyncDown("\(Self.remoteFolder)/\(name)", to: fetched.path + "/", extra: ["-t"])
        }

        try? fm.removeItem(at: staged)
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        for name in Self.names {
            try fm.copyItem(at: fetched.appendingPathComponent(name),
                            to: staged.appendingPathComponent(name))
        }
        let library = staged.appendingPathComponent(Self.names[0])
        progress("pointing the library at this drive")
        _ = try await sqlite(library, Self.rewriteSQL(from: canonicalRoot, to: localRoot))
        let verdict = try await sqlite(library, "PRAGMA integrity_check;")
        guard verdict.trimmingCharacters(in: .whitespacesAndNewlines) == "ok" else {
            throw MirrorError.rewrite("integrity check: \(verdict.prefix(200))")
        }
        // The real test of the path mapping: do the files it names exist?
        let sample = try await sqlite(
            library, "SELECT file FROM media_parts WHERE file <> '' ORDER BY random() LIMIT 200;")
            .split(whereSeparator: \.isNewline).map(String.init)
        let present = sample.filter { fm.fileExists(atPath: $0) }.count
        guard !sample.isEmpty, present * 2 >= sample.count else {
            throw MirrorError.pathsDoNotResolve(found: present, of: sample.count)
        }
        report.sections = Int(try await sqlite(library, "SELECT count(*) FROM library_sections;")
            .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0

        if dryRun {
            report.seconds = Int(Date().timeIntervalSince(started))
            return report
        }

        if copiesArtwork {
            progress("fetching artwork")
            // Additive: nothing here is deleted, and Plex can be running.
            try await rsyncDown("\(remoteData)/Metadata/",
                                to: dataDirectory.appendingPathComponent("Metadata").path + "/",
                                extra: ["-rt", "--omit-dir-times"])
            report.artworkCopied = true
        }

        let playing = (try? await local.activeSessions()) ?? 0
        guard playing == 0 else { throw MirrorError.playing(playing) }
        await beforeSwap()

        progress("restarting Plex on the copied library")
        let wasRunning = !(await plexPIDs()).isEmpty
        if wasRunning {
            // Plex on macOS ignores SIGTERM; it has to be asked to quit the
            // way the Dock would ask.
            let asked = await MainActor.run { () -> Bool in
                let apps = NSRunningApplication.runningApplications(
                    withBundleIdentifier: "com.plexapp.plexmediaserver")
                return !apps.isEmpty && apps.allSatisfy { $0.terminate() }
            }
            if !asked { _ = try? await run("/usr/bin/pkill", ["-TERM", "-x", "Plex Media Server"]) }
            guard await waitForPlex(up: false, seconds: 90) else { throw MirrorError.wouldNotStop }
        }
        let previous = dataDirectory
            .appendingPathComponent("Plug-in Support/Databases.plexsat-previous")
        try? fm.removeItem(at: previous)
        try fm.createDirectory(at: previous, withIntermediateDirectories: true)
        let live = Self.names.flatMap { [$0, $0 + "-wal", $0 + "-shm"] }
        func restore() {
            for name in live {
                try? fm.removeItem(at: databases.appendingPathComponent(name))
                let kept = previous.appendingPathComponent(name)
                if fm.fileExists(atPath: kept.path) {
                    try? fm.copyItem(at: kept, to: databases.appendingPathComponent(name))
                }
            }
        }
        func startPlex() async { _ = try? await run("/usr/bin/open", ["-g", "-a", plexApp]) }

        for name in live where fm.fileExists(atPath: databases.appendingPathComponent(name).path) {
            try fm.moveItem(at: databases.appendingPathComponent(name),
                            to: previous.appendingPathComponent(name))
        }
        do {
            for name in Self.names {
                try fm.copyItem(at: staged.appendingPathComponent(name),
                                to: databases.appendingPathComponent(name))
            }
        } catch {
            restore()
            if wasRunning { await startPlex() }
            throw error
        }
        if wasRunning {
            await startPlex()
            var why: String?
            if !(await waitForPlex(up: true, seconds: 180)) {
                why = "no answer"
            } else if let now = try? await local.identity(),
                      now.machineIdentifier != here.machineIdentifier {
                why = "it came up as a different server"
            } else if ((try? await local.sections().count) ?? 0) == 0 {
                why = "no libraries"
            }
            if let why {
                _ = try? await run("/usr/bin/pkill", ["-TERM", "-x", "Plex Media Server"])
                _ = await waitForPlex(up: false, seconds: 90)
                restore()
                await startPlex()
                throw MirrorError.didNotComeBack(why)
            }
        }
        try? fm.removeItem(at: staged)
        report.seconds = Int(Date().timeIntervalSince(started))
        return report
    }
}

/// When the nightly copy is due: once per calendar day, at or after the hour.
public enum MirrorSchedule {
    public static func isDue(now: Date, last: Date?, hour: Int,
                             calendar: Calendar = .current) -> Bool {
        guard calendar.component(.hour, from: now) >= hour else { return false }
        guard let last else { return true }
        return !calendar.isDate(last, inSameDayAs: now)
    }
}
