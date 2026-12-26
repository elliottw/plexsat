import Foundation
import Core

/// `plexsat-probe files [--dry] [--approve-up] [--approve-down]`
///
/// Runs the file-sync pass outside the app. Everything comes from the app's
/// config unless overridden, which is what lets the tests point it at two
/// scratch folders instead of a real library:
///
///   PLEXSAT_REMOTE      user@host:path, or a local folder
///   PLEXSAT_SSH_KEY     private key for the remote
///   PLEXSAT_LOCAL_ROOT  library folder here (pins to whatever volume holds it)
///   PLEXSAT_PIN_UUID    volume UUID the library must be on
///   PLEXSAT_MANIFEST    where to keep the manifest
///   PLEXSAT_MIRROR      1 to mirror deletions
///   PLEXSAT_TRIPWIRE    deletions allowed without approval
///   PLEXSAT_KEEP_TRASH  1 to move removed files aside, 0 to erase them
///   PLEXSAT_BUDGET_BYTES  most one pass fetches
enum FilesCommand {
    private static func env(_ key: String) -> String? {
        ProcessInfo.processInfo.environment[key].flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("error: \(message)\n".utf8))
        return 1
    }

    static func parseRemote(_ text: String, identity: String?) -> RemoteSpec {
        if let at = text.firstIndex(of: "@"), let colon = text[at...].firstIndex(of: ":") {
            return RemoteSpec(user: String(text[..<at]),
                              host: String(text[text.index(after: at)..<colon]),
                              path: String(text[text.index(after: colon)...]),
                              identityFile: identity)
        }
        return RemoteSpec(user: "", host: "", path: text)
    }

    static func run(arguments: [String]) async -> Int32 {
        let config = ConfigStore.load()
        let dry = arguments.contains("--dry")

        let remote: RemoteSpec
        if let text = env("PLEXSAT_REMOTE") {
            remote = parseRemote(text, identity: env("PLEXSAT_SSH_KEY")
                .map { ($0 as NSString).expandingTildeInPath })
        } else if let configured = config.remote {
            remote = configured
        } else {
            return fail("no remote: set PLEXSAT_REMOTE or configure one in the app")
        }

        let root = env("PLEXSAT_LOCAL_ROOT") ?? config.localRoot
        let pinned: VolumeIdentity
        if let uuid = env("PLEXSAT_PIN_UUID") {
            // Lets a test pin a drive, take it away, and check the refusal.
            pinned = VolumeIdentity(uuid: uuid, name: "pinned", isInternal: false)
        } else if env("PLEXSAT_LOCAL_ROOT") == nil, let stored = config.localVolume {
            pinned = stored
        } else if let found = VolumeProbe.identity(ofPath: root) {
            pinned = found
            print("volume:   not pinned in the config; using what is mounted now")
        } else {
            return fail("\(root) is not there")
        }

        let sync: FileSync
        do {
            sync = FileSync(
                rsync: try SyncEngine.bundledRsync(), remote: remote, localRoot: root,
                pinned: pinned,
                manifestURL: env("PLEXSAT_MANIFEST").map { URL(fileURLWithPath: $0) }
                    ?? ConfigStore.manifestURL,
                mirrorsDeletions: env("PLEXSAT_MIRROR") == "1" || config.mirrorsDeletions,
                tripwire: env("PLEXSAT_TRIPWIRE").flatMap { Int($0) } ?? config.deletionTripwire,
                keepsTrash: env("PLEXSAT_KEEP_TRASH").map { $0 == "1" } ?? config.keepsTrash,
                passBudget: env("PLEXSAT_BUDGET_BYTES").flatMap { Int64($0) }
                    ?? Int64(max(1, config.passBudgetGB)) << 30,
                fetchOrder: env("PLEXSAT_ORDER").flatMap(FetchOrder.init(rawValue:))
                    ?? config.fetchOrder,
                excludes: config.excludedPaths)
        } catch {
            return fail("\(error)")
        }

        print("remote:   \(remote.rsyncSource)")
        print("local:    \(root)")
        print("volume:   \(pinned.name)  \(pinned.uuid)")
        print("mirror:   \(sync.mirrorsDeletions ? "deletions, tripwire \(sync.tripwire)" : "off")")

        do {
            let snap = try await sync.snapshot()
            let plan = snap.plan
            print("")
            print("  on canonical:        \(snap.remote.count)")
            print("  here:                \(snap.local.count)")
            print("  tracked (manifest):  \(snap.manifest.files.count)")
            print("  to fetch:            \(plan.resume.count) (+\(plan.replace.count) to replace), "
                  + ByteCountFormatter.string(fromByteCount: plan.pullBytes, countStyle: .file))
            print("  deleted here:        \(plan.deletedLocally.count)")
            print("  deleted on canonical:\(String(repeating: " ", count: 1))\(plan.deletedOnCanonical.count)")
            if snap.unreadableNames > 0 {
                print("  unreadable names:    \(snap.unreadableNames) (skipped)")
            }
            for (label, paths) in [("fetch", plan.pull), ("deleted here", plan.deletedLocally),
                                   ("deleted on canonical", plan.deletedOnCanonical)] {
                for path in paths.prefix(3) { print("    \(label): \(path)") }
            }
            if dry {
                print("\n(dry run — nothing was changed)")
                return 0
            }

            let outcome = try await sync.run(
                approvedUp: arguments.contains("--approve-up") ? Set(plan.deletedLocally) : [],
                approvedDown: arguments.contains("--approve-down") ? Set(plan.deletedOnCanonical) : [])
            print("")
            print("  fetched:               \(outcome.pulled)")
            print("  removed on canonical:  \(outcome.trashedOnCanonical)")
            print("  removed here:          \(outcome.trashedLocally)")
            print("  held (here→canonical): \(outcome.heldUp.count)")
            print("  held (canonical→here): \(outcome.heldDown.count)")
            print("  tracked now:           \(outcome.tracked)")
            print("  still to fetch:        \(outcome.remainingFiles)")
            return 0
        } catch {
            return fail("\(error)")
        }
    }
}
