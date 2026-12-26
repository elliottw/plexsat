import Foundation
import Core

/// `plexsat-probe reconcile [--dry]`
///
/// Runs the same bridge the app runs, from the same config and Keychain
/// entries, so the thing being tested is the thing that ships. --dry reports
/// what it would do and writes nothing anywhere.
enum ReconcileCommand {
    static func run(dry: Bool) async -> Int32 {
        let config = ConfigStore.load()

        let missing = config.missingRequirements
        guard missing.isEmpty else {
            print("not configured yet — needs: \(missing.joined(separator: ", "))")
            return 2
        }
        guard let canonicalURL = config.canonicalBaseURL else { return 2 }
        // PLEXSAT_TOKEN exists for verification runs: an unsigned binary
        // loses its Keychain access grant on every rebuild, and clicking
        // through a prompt per build is worse than an explicit opt-out. The
        // app itself always uses the Keychain.
        guard let token = ProcessInfo.processInfo.environment["PLEXSAT_TOKEN"]
                .flatMap({ $0.isEmpty ? nil : $0 }) ?? TokenStore.get(.canonical) else {
            print("no canonical token (Keychain empty and PLEXSAT_TOKEN unset)")
            return 2
        }
        // Same reasoning: never touch the Keychain when a token was supplied
        // explicitly, or the override would still block on a prompt.
        let localToken = ProcessInfo.processInfo.environment["PLEXSAT_LOCAL_TOKEN"]
                .flatMap({ $0.isEmpty ? nil : $0 })
            ?? (ProcessInfo.processInfo.environment["PLEXSAT_TOKEN"].flatMap { $0.isEmpty ? nil : $0 } != nil
                ? token
                : (TokenStore.get(.local) ?? token))

        print("canonical: \(canonicalURL.absoluteString)")
        print("local:     \(config.localBaseURL.absoluteString)")
        print("roots:     \(config.canonicalRoot)  ->  \(config.localRoot)")
        if !config.excludedSections.isEmpty {
            print("excluded:  \(config.excludedSections.joined(separator: ", "))")
        }
        print("")

        let reconciler = Reconciler(
            canonical: PlexClient(baseURL: canonicalURL, token: token),
            local: PlexClient(baseURL: config.localBaseURL, token: localToken),
            canonicalRoots: [config.canonicalRoot],
            localRoots: [config.localRoot],
            excludedSections: Set(config.excludedSections))

        // A dry run must not touch the real journal, or it would leave queued
        // writes behind that a later flush would send for real.
        let journalURL = dry
            ? FileManager.default.temporaryDirectory
                .appendingPathComponent("plexsat-dry-\(UUID().uuidString).json")
            : ConfigStore.journalURL
        let journal = Journal(url: journalURL)
        defer { if dry { try? FileManager.default.removeItem(at: journalURL) } }

        let describing = Reconciler(
            canonical: reconciler.canonical, local: reconciler.local,
            canonicalRoots: [config.canonicalRoot], localRoots: [config.localRoot],
            excludedSections: Set(config.metadataExcludedSections))

        if CommandLine.arguments.contains("--metadata") {
            do {
                let sync = MetadataSync(
                    canonical: reconciler.canonical, local: reconciler.local,
                    canonicalRoots: [config.canonicalRoot], localRoots: [config.localRoot],
                    excludedSections: Set(config.metadataExcludedSections),
                    cacheURL: dry ? FileManager.default.temporaryDirectory
                        .appendingPathComponent("plexsat-dry-seen.json") : ConfigStore.metadataCacheURL)
                let report = try await sync.run(dryRun: dry)
                print("  \(report.describing)\(dry ? "  (dry run)" : "")")
                for line in report.examples { print("    e.g. \(line)") }
                return 0
            } catch {
                print("failed: \(AppErrorText.of(error))")
                return 1
            }
        }

        if CommandLine.arguments.contains("--dates") {
            do {
                let report = try await describing.matchDates(dryRun: dry)
                print("  compared:  \(report.compared)")
                print("  \(dry ? "would set:" : "set:      ") \(report.changed)")
                for title in report.examples { print("    e.g. \(title)") }
                return 0
            } catch {
                print("failed: \(AppErrorText.of(error))")
                return 1
            }
        }

        do {
            try await journal.load()
            let before = await journal.pendingCount
            print("journal: \(before) pending before")

            let report = try await reconciler.reconcile(journal: journal, dryRun: dry)
            print("")
            print("  local items:     \(report.localItems)")
            print("  canonical items: \(report.canonicalItems)")
            print("  matched:         \(report.matched)")
            print("  unmatched:       \(report.unmatched)")
            print("  \(dry ? "would queue up:  " : "queued upward:   ")\(report.queuedUp)")
            print("  \(dry ? "would apply here:" : "applied locally: ")\(report.appliedDown)")

            let queued = await journal.pending
            if !queued.isEmpty {
                print("\nqueued for the canonical server:")
                for entry in queued.prefix(20) {
                    print("  \(entry.change.describing.padding(toLength: 16, withPad: " ", startingAt: 0)) \(entry.title)")
                }
                if queued.count > 20 { print("  … and \(queued.count - 20) more") }
            }

            if dry {
                print("\n(dry run — nothing was sent, nothing was kept)")
            } else {
                let result = try await reconciler.flush(journal: journal)
                print("\nsent upward: \(result.sent), failed: \(result.failed)")
                if result.failed > 0 {
                    for entry in await journal.pending where entry.lastError != nil {
                        print("  still queued: \(entry.title) — \(entry.lastError!)")
                    }
                }
            }
            return 0
        } catch {
            print("failed: \(AppErrorText.of(error))")
            return 1
        }
    }
}

enum AppErrorText {
    static func of(_ error: Error) -> String {
        if let plex = error as? PlexError { return plex.description }
        if let sync = error as? SyncError { return sync.description }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return "server unreachable (\(ns.code))" }
        return ns.localizedDescription
    }
}
