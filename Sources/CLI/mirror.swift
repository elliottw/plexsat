import Foundation
import Core

/// `plexsat-probe copy-library [--dry]`
///
/// Replaces the Plex library here with the canonical server's. --dry takes
/// the snapshot, fetches it, rewrites and checks it, and stops before
/// touching Plex or its artwork.
enum MirrorCommand {
    static func run(dry: Bool) async -> Int32 {
        let config = ConfigStore.load()
        guard let canonicalURL = config.canonicalBaseURL, let remote = config.remote else {
            print("not configured yet"); return 2
        }
        let environment = ProcessInfo.processInfo.environment
        guard let token = environment["PLEXSAT_TOKEN"].flatMap({ $0.isEmpty ? nil : $0 })
                ?? TokenStore.get(.canonical) else {
            print("no canonical token (Keychain empty and PLEXSAT_TOKEN unset)"); return 2
        }
        let localToken = environment["PLEXSAT_LOCAL_TOKEN"].flatMap { $0.isEmpty ? nil : $0 } ?? token
        do {
            var mirror = DatabaseMirror(
                rsync: try SyncEngine.bundledRsync(), remote: remote,
                canonicalRoot: config.canonicalRoot, localRoot: config.localRoot,
                canonical: PlexClient(baseURL: canonicalURL, token: token),
                local: PlexClient(baseURL: config.localBaseURL, token: localToken),
                cacheDirectory: ConfigStore.mirrorCacheURL)
            mirror.copiesArtwork = config.mirrorsArtwork
            let report = try await mirror.run(dryRun: dry, progress: { print("  \($0)") })
            print(report.describing)
            return 0
        } catch {
            print("error: \(error)")
            return 1
        }
    }
}
