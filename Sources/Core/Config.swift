import Foundation
import Security

/// Everything plexsat needs to know, minus the token.
public struct Config: Codable, Sendable, Equatable {
    /// The canonical server, e.g. the seedbox's Plex.
    public var canonicalBaseURL: URL?
    /// The satellite. Plex Media Server on this machine.
    public var localBaseURL: URL
    /// Library root as the *canonical* server sees it.
    public var canonicalRoot: String
    /// Library root as *this* machine sees it.
    public var localRoot: String
    /// Where rsync pulls from, when file sync is plexsat's job.
    public var remote: RemoteSpec?
    /// Section titles to ignore on both sides.
    public var excludedSections: [String]
    /// rsync exclude patterns.
    public var excludedPaths: [String]
    public var syncIntervalMinutes: Int

    /// Whether plexsat moves the files itself.
    ///
    /// Off by default, because something else may already be doing it and two
    /// movers fighting over one tree is worse than either alone. plexsat is
    /// useful with this off: the watch-state bridge is the part nothing else
    /// does.
    public var managesFiles: Bool

    /// The drive the local library folder was on when it was chosen. File
    /// sync refuses to run against anything else.
    public var localVolume: VolumeIdentity?

    /// Whether a deletion on one side is carried to the other. Off by
    /// default: with it off, plexsat only ever adds files here.
    public var mirrorsDeletions: Bool

    /// The most deletions one pass may make without asking.
    public var deletionTripwire: Int

    /// Whether a mirrored deletion moves the file to `.plexsat-trash` instead
    /// of erasing it. Off by default: erasing is what frees the space, and it
    /// is what deleting in Plex itself does.
    public var keepsTrash: Bool

    /// The most one pass fetches, in gigabytes, before looking again for
    /// newer arrivals.
    public var passBudgetGB: Int

    /// Which outstanding files a pass takes first.
    public var fetchOrder: FetchOrder

    /// Whether items here take the canonical server's "date added".
    public var matchesLibraryDates: Bool

    /// Whether the Plex server here is asked to rescan after files change.
    public var scansAfterChanges: Bool

    /// Whether titles, tags and artwork here are made to match the canonical
    /// server's.
    public var syncsMetadata: Bool

    /// Libraries left out of that, and of date matching. Separate from
    /// `excludedSections`: not caring where you are in an album is no reason
    /// to want its cover wrong.
    public var metadataExcludedSections: [String]

    /// Whether the whole Plex library here is replaced, once a day, with a
    /// copy of the canonical server's. Carries what field-by-field matching
    /// cannot: how albums are grouped, playlists, collections.
    public var mirrorsDatabase = false
    /// The hour of the day, local time, from which that copy may run.
    public var databaseMirrorHour = 4
    /// Whether the canonical server's artwork folder comes down with it.
    public var mirrorsArtwork = true

    public static let `default` = Config(
        canonicalBaseURL: nil,
        localBaseURL: URL(string: "http://127.0.0.1:32400")!,
        canonicalRoot: "",
        localRoot: "",
        remote: nil,
        excludedSections: [],
        excludedPaths: [".plexsat-partial", ".plexsat-trash", ".stfolder", ".stversions",
                        ".stignore", ".syncthing.*.tmp", ".bzvol", "._*", "@eaDir"],
        syncIntervalMinutes: 15,
        managesFiles: false
    )

    public init(canonicalBaseURL: URL?, localBaseURL: URL, canonicalRoot: String,
                localRoot: String, remote: RemoteSpec?, excludedSections: [String],
                excludedPaths: [String], syncIntervalMinutes: Int, managesFiles: Bool,
                localVolume: VolumeIdentity? = nil, mirrorsDeletions: Bool = false,
                deletionTripwire: Int = 20, keepsTrash: Bool = false,
                passBudgetGB: Int = 20, fetchOrder: FetchOrder = .newestFirst,
                matchesLibraryDates: Bool = true, scansAfterChanges: Bool = true,
                syncsMetadata: Bool = true, metadataExcludedSections: [String] = []) {
        self.canonicalBaseURL = canonicalBaseURL
        self.localBaseURL = localBaseURL
        self.canonicalRoot = canonicalRoot
        self.localRoot = localRoot
        self.remote = remote
        self.excludedSections = excludedSections
        self.excludedPaths = excludedPaths
        self.syncIntervalMinutes = syncIntervalMinutes
        self.managesFiles = managesFiles
        self.localVolume = localVolume
        self.mirrorsDeletions = mirrorsDeletions
        self.deletionTripwire = deletionTripwire
        self.keepsTrash = keepsTrash
        self.passBudgetGB = passBudgetGB
        self.fetchOrder = fetchOrder
        self.matchesLibraryDates = matchesLibraryDates
        self.scansAfterChanges = scansAfterChanges
        self.syncsMetadata = syncsMetadata
        self.metadataExcludedSections = metadataExcludedSections
    }

    /// Decoded by hand so that a settings file written by an older version,
    /// which lacks the newer keys, still loads. The synthesised decoder would
    /// reject it, and a rejected file is replaced by the defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config.default
        canonicalBaseURL = try c.decodeIfPresent(URL.self, forKey: .canonicalBaseURL)
        localBaseURL = try c.decodeIfPresent(URL.self, forKey: .localBaseURL) ?? d.localBaseURL
        canonicalRoot = try c.decodeIfPresent(String.self, forKey: .canonicalRoot) ?? ""
        localRoot = try c.decodeIfPresent(String.self, forKey: .localRoot) ?? ""
        remote = try c.decodeIfPresent(RemoteSpec.self, forKey: .remote)
        excludedSections = try c.decodeIfPresent([String].self, forKey: .excludedSections) ?? []
        excludedPaths = try c.decodeIfPresent([String].self, forKey: .excludedPaths)
            ?? d.excludedPaths
        syncIntervalMinutes = try c.decodeIfPresent(Int.self, forKey: .syncIntervalMinutes)
            ?? d.syncIntervalMinutes
        managesFiles = try c.decodeIfPresent(Bool.self, forKey: .managesFiles) ?? false
        localVolume = try c.decodeIfPresent(VolumeIdentity.self, forKey: .localVolume)
        mirrorsDeletions = try c.decodeIfPresent(Bool.self, forKey: .mirrorsDeletions) ?? false
        deletionTripwire = try c.decodeIfPresent(Int.self, forKey: .deletionTripwire)
            ?? d.deletionTripwire
        keepsTrash = try c.decodeIfPresent(Bool.self, forKey: .keepsTrash) ?? false
        passBudgetGB = try c.decodeIfPresent(Int.self, forKey: .passBudgetGB) ?? d.passBudgetGB
        // An order this build does not know reads as the default.
        fetchOrder = (try? c.decodeIfPresent(FetchOrder.self, forKey: .fetchOrder)) ?? .newestFirst
        matchesLibraryDates = try c.decodeIfPresent(Bool.self, forKey: .matchesLibraryDates) ?? true
        scansAfterChanges = try c.decodeIfPresent(Bool.self, forKey: .scansAfterChanges) ?? true
        syncsMetadata = try c.decodeIfPresent(Bool.self, forKey: .syncsMetadata) ?? true
        metadataExcludedSections = try c.decodeIfPresent([String].self, forKey: .metadataExcludedSections) ?? []
        mirrorsDatabase = try c.decodeIfPresent(Bool.self, forKey: .mirrorsDatabase) ?? false
        databaseMirrorHour = try c.decodeIfPresent(Int.self, forKey: .databaseMirrorHour) ?? 4
        mirrorsArtwork = try c.decodeIfPresent(Bool.self, forKey: .mirrorsArtwork) ?? true
    }

    /// What still has to be filled in before plexsat can do anything.
    public var missingRequirements: [String] {
        var missing: [String] = []
        if canonicalBaseURL == nil { missing.append("the canonical server's address") }
        if canonicalRoot.isEmpty { missing.append("the canonical library folder") }
        if localRoot.isEmpty { missing.append("the local library folder") }
        if managesFiles && remote == nil { missing.append("the seedbox to pull from") }
        return missing
    }
}

/// Reads and writes the config file.
public enum ConfigStore {
    public static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("plexsat", isDirectory: true)
    }

    public static var configURL: URL { directory.appendingPathComponent("config.json") }
    public static var journalURL: URL { directory.appendingPathComponent("journal.json") }
    public static var manifestURL: URL { directory.appendingPathComponent("manifest.json") }
    public static var metadataCacheURL: URL { directory.appendingPathComponent("metadata-seen.json") }
    public static var mirrorCacheURL: URL { directory.appendingPathComponent("library-copy") }
    public static var mirrorStampURL: URL { directory.appendingPathComponent("library-copy-last") }
    public static var logURL: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/plexsat.log")
    }

    public static func load() -> Config {
        guard let data = try? Data(contentsOf: configURL),
              let config = try? JSONDecoder().decode(Config.self, from: data)
        else { return .default }
        return config
    }

    public static func save(_ config: Config) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let tmp = configURL.appendingPathExtension("tmp")
        try encoder.encode(config).write(to: tmp, options: .atomic)
        _ = try FileManager.default.replaceItemAt(configURL, withItemAt: tmp)
    }
}

/// The Plex token, kept in the Keychain.
///
/// A Plex token is a bearer credential for the whole account, so it does not
/// belong in a plist next to the settings. It is also why plexsat talks to
/// Plex directly rather than through any proxy: Plex only accepts the token as
/// a query parameter, where anything logging URLs would capture it.
public enum TokenStore {
    private static let service = "io.plexsat.token"

    public enum Which: String {
        case canonical, local
    }

    public static func set(_ token: String, for which: Which) throws {
        let account = which.rawValue
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard !token.isEmpty else { return }

        var add = base
        add[kSecValueData as String] = Data(token.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "could not store the \(account) token in the Keychain"
            ])
        }
    }

    public static func get(_ which: Which) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: which.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let token = String(data: data, encoding: .utf8),
              !token.isEmpty
        else { return nil }
        return token
    }
}
