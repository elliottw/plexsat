import Foundation
import Observation
import AppKit
import Core

@MainActor
@Observable
final class AppModel {
    enum Status: Equatable {
        case needsSetup([String])
        case idle
        case comparingFiles
        case pullingFiles(RsyncProgress)
        case reconciling
        case failed(String)

        var summary: String {
            switch self {
            case let .needsSetup(missing):
                return "Needs \(missing.first ?? "setup")"
            case .idle:
                return "Idle"
            case .comparingFiles:
                return "Comparing files"
            case let .pullingFiles(p):
                return "Syncing \(p.percent)% · \(p.formattedBytes)"
            case .reconciling:
                return "Checking watch state"
            case let .failed(message):
                return message
            }
        }
    }

    enum FileStatus: Equatable {
        case idle, comparing
        case pulling(RsyncProgress)
        case failed(String)
    }

    enum StateStatus: Equatable {
        case idle, reconciling
        case failed(String)
    }

    /// Files and watch state run independently. A library that is always
    /// behind can spend days fetching, and what was watched tonight must not
    /// wait for that to finish.
    private(set) var fileStatus: FileStatus = .idle
    private(set) var stateStatus: StateStatus = .idle

    var isFileFailure: Bool {
        if case .failed = fileStatus { return true }
        return false
    }

    /// One line for the menu: whatever most needs saying.
    var status: Status {
        let missing = config.missingRequirements
        if !missing.isEmpty { return .needsSetup(missing) }
        if case let .failed(message) = fileStatus { return .failed(message) }
        if case let .failed(message) = stateStatus { return .failed(message) }
        if case let .pulling(progress) = fileStatus { return .pullingFiles(progress) }
        if fileStatus == .comparing { return .comparingFiles }
        if stateStatus == .reconciling { return .reconciling }
        return .idle
    }

    private(set) var lastReconcile: Date?
    private(set) var lastReport: ReconcileReport?
    private(set) var pendingCount: Int = 0
    private(set) var recent: [JournalEntry] = []

    /// Whether the library folder is on the drive it is supposed to be on.
    private(set) var volume: VolumeCheck = .missing
    private(set) var lastFiles: FileSyncOutcome?
    /// Deletions too numerous to make without asking.
    private(set) var heldUp: [String] = []
    private(set) var heldDown: [String] = []

    var config: Config {
        didSet {
            // Choosing a different folder means choosing a different drive.
            if oldValue.localRoot != config.localRoot {
                config.localVolume = VolumeProbe.identity(ofPath: config.localRoot)
                heldUp = []; heldDown = []
            }
            try? ConfigStore.save(config)
            refreshVolume()
            if config.managesFiles && !oldValue.managesFiles { adoptVolumeIfUnpinned() }
        }
    }

    private let journal: Journal
    private var ticker: Task<Void, Never>?
    private var fileTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    private var libraryTask: Task<Void, Never>?
    private var mirrorTask: Task<Void, Never>?
    /// What the library copy is doing, while it runs; what it did, after.
    private(set) var mirrorStatus: String?
    /// What the last pass over titles, tags and artwork did.
    private(set) var lastMetadata: MetadataReport?
    private var activeEngine: SyncEngine?
    private var stopRequested = false
    // Decisions about held deletions, applied at the start of the next pass.
    // Everything that touches the manifest goes through the file loop, so a
    // click can never race a pass that is about to save.
    private var approvedUp: Set<String> = []
    private var approvedDown: Set<String> = []
    private var pendingForget: [String] = []
    private var observers: [NSObjectProtocol] = []

    init() {
        self.config = ConfigStore.load()
        self.journal = Journal(url: ConfigStore.journalURL)
        Task { await start() }
    }

    private func start() async {
        try? await journal.load()
        await refreshJournalView()
        adoptVolumeIfUnpinned()
        refreshVolume()
        watchVolumes()
        Log.write("started")
        startTicker()
    }

    private func refreshJournalView() async {
        pendingCount = await journal.pendingCount
        recent = Array(await journal.all.prefix(8))
    }

    // MARK: - The library drive

    func refreshVolume() {
        volume = VolumeProbe.check(path: config.localRoot, pinned: config.localVolume)
    }

    /// A settings file from before pinning existed has a folder and no drive.
    /// Pin it once, but only if the folder visibly holds a library: pinning an
    /// empty stand-in folder would bless exactly the wrong disk.
    ///
    /// Only when plexsat moves the files. Looking inside a folder on an
    /// external drive makes macOS ask the user for access, and someone using
    /// plexsat purely for watch state should never see that question.
    ///
    /// And never on the main actor: that same question blocks the read until
    /// it is answered, which would freeze the menu for as long as it sat
    /// there.
    private func adoptVolumeIfUnpinned() {
        guard config.managesFiles, config.localVolume == nil, !config.localRoot.isEmpty
        else { return }
        let root = config.localRoot
        let adopt: @MainActor @Sendable (VolumeIdentity) -> Void = { [weak self] found in
            guard let self, self.config.localRoot == root,
                  self.config.localVolume == nil else { return }
            self.config.localVolume = found
        }
        Task.detached(priority: .utility) {
            guard let found = VolumeProbe.identity(ofPath: root) else { return }
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
            guard contents.contains(where: { !$0.hasPrefix(".") }) else { return }
            await adopt(found)
        }
    }

    /// Pin to whatever is mounted at the library folder right now.
    func repinVolume() {
        config.localVolume = VolumeProbe.identity(ofPath: config.localRoot)
        heldUp = []; heldDown = []
        refreshVolume()
    }

    private func watchVolumes() {
        let center = NSWorkspace.shared.notificationCenter
        func observe(_ name: Notification.Name, _ handler: @escaping @MainActor (String) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                let path = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path ?? ""
                Task { @MainActor in handler(path) }
            })
        }
        // Stop before the drive goes, not after: a transfer cut off by the
        // unmount leaves a broken file and makes macOS report the disk busy.
        observe(NSWorkspace.willUnmountNotification) { [weak self] path in
            guard let self, path != "/", !path.isEmpty,
                  self.config.localRoot == path || self.config.localRoot.hasPrefix(path + "/")
            else { return }
            Log.write("library drive is being ejected; stopping the transfer")
            self.stopFiles()
        }
        observe(NSWorkspace.didUnmountNotification) { [weak self] _ in
            self?.refreshVolume()
        }
        // Plugging the drive back in is the moment to catch up.
        observe(NSWorkspace.didMountNotification) { [weak self] _ in
            guard let self else { return }
            let was = self.volume.isAttached
            self.refreshVolume()
            if !was && self.volume.isAttached { self.syncEverythingNow() }
        }
    }

    // MARK: - Clients

    private func clients() async -> (canonical: PlexClient, local: PlexClient)? {
        guard let canonicalURL = config.canonicalBaseURL else { return nil }
        // Off the main actor. macOS can hold a Keychain read open behind a
        // prompt for as long as nobody answers it, and read here it would
        // freeze the menu and file sync, neither of which needs a token.
        let tokens = await Task.detached {
            (TokenStore.get(.canonical), TokenStore.get(.local))
        }.value
        guard let canonicalToken = tokens.0 else { return nil }
        // The local server usually accepts an unauthenticated request from
        // this machine, but use a token when one has been stored.
        return (PlexClient(baseURL: canonicalURL, token: canonicalToken),
                PlexClient(baseURL: config.localBaseURL, token: tokens.1 ?? canonicalToken))
    }

    private func reconciler() async -> Reconciler? {
        guard let (canonical, local) = await clients() else { return nil }
        return Reconciler(canonical: canonical, local: local,
                          canonicalRoots: [config.canonicalRoot],
                          localRoots: [config.localRoot],
                          excludedSections: Set(config.excludedSections))
    }

    private func fileSync() throws -> FileSync? {
        guard config.managesFiles, let remote = config.remote else { return nil }
        guard let pinned = config.localVolume else {
            throw SyncError.volumeUnpinned(config.localRoot)
        }
        return FileSync(rsync: try SyncEngine.bundledRsync(), remote: remote,
                        localRoot: config.localRoot, pinned: pinned,
                        manifestURL: ConfigStore.manifestURL,
                        mirrorsDeletions: config.mirrorsDeletions,
                        tripwire: config.deletionTripwire,
                        keepsTrash: config.keepsTrash,
                        passBudget: Int64(max(1, config.passBudgetGB)) << 30,
                        fetchOrder: config.fetchOrder,
                        excludes: config.excludedPaths)
    }

    // MARK: - Watch state

    private func runState(_ body: @escaping @MainActor (AppModel) async throws -> Void) {
        guard stateTask == nil else { return }
        stateTask = Task { [weak self] in
            guard let self else { return }
            self.stateStatus = .reconciling
            do {
                try await body(self)
                self.stateStatus = .idle
            } catch {
                // Almost always the canonical server being unreachable, which
                // is expected and not alarming: the queue holds.
                let message = Self.readable(error)
                Log.write("watch state: \(message)")
                self.stateStatus = .failed(message)
            }
            await self.refreshJournalView()
            self.stateTask = nil
        }
    }

    /// Bring watch state into line in both directions, then send anything the
    /// canonical server is owed.
    func reconcileNow() {
        runState { model in
            guard let reconciler = await model.reconciler() else { return }
            let report = try await reconciler.reconcile(journal: model.journal)
            let sent = try await reconciler.flush(journal: model.journal)
            try? await model.journal.prune()
            model.lastReport = report
            model.lastReconcile = Date()
            model.describeLibrary(like: reconciler)
            if report.queuedUp > 0 || report.appliedDown > 0 {
                Log.write("watch state: \(report.queuedUp) queued up, "
                          + "\(report.appliedDown) applied here (\(sent))")
            }
        }
    }

    /// Make the library here read like the canonical one: date added, titles,
    /// tags, artwork. Its own task, because the first pass reads thousands of
    /// entries and watch state must not queue behind it.
    private func describeLibrary(like reconciler: Reconciler) {
        // A copied library already reads like the canonical one.
        guard libraryTask == nil, !config.mirrorsDatabase,
              config.matchesLibraryDates || config.syncsMetadata else { return }
        let config = self.config
        let excluded = Set(config.metadataExcludedSections)
        libraryTask = Task { [weak self] in
            do {
                if config.matchesLibraryDates {
                    let dated = Reconciler(canonical: reconciler.canonical, local: reconciler.local,
                                           canonicalRoots: reconciler.canonicalRoots,
                                           localRoots: reconciler.localRoots,
                                           excludedSections: excluded)
                    let dates = try await dated.matchDates()
                    if dates.changed > 0 {
                        Log.write("dates: \(dates.changed) of \(dates.compared) set to the "
                                  + "canonical server's date added")
                    }
                }
                if config.syncsMetadata {
                    let sync = MetadataSync(canonical: reconciler.canonical, local: reconciler.local,
                                            canonicalRoots: reconciler.canonicalRoots,
                                            localRoots: reconciler.localRoots,
                                            excludedSections: excluded,
                                            cacheURL: ConfigStore.metadataCacheURL)
                    let report = try await sync.run()
                    if report.changed > 0 { Log.write("metadata: \(report.describing)") }
                    self?.lastMetadata = report
                }
            } catch {
                Log.write("library details: \(Self.readable(error))")
            }
            self?.libraryTask = nil
        }
    }

    /// Send only what is queued. Cheap, and the right thing to try when the
    /// canonical server has just come back.
    func flushNow() {
        runState { model in
            guard let reconciler = await model.reconciler() else { return }
            _ = try await reconciler.flush(journal: model.journal)
        }
    }

    // MARK: - Files

    private enum PassResult { case done, more, stopped, failed(String) }

    private func filesPass() async -> PassResult {
        do {
            guard let sync = try fileSync() else { return .done }
            activeEngine = sync.engine
            if !pendingForget.isEmpty {
                try sync.forget(pendingForget)
                pendingForget = []
            }
            let up = approvedUp, down = approvedDown
            approvedUp = []; approvedDown = []
            fileStatus = .comparing
            // Held weakly: rsync's callback fires for the whole transfer, and
            // a strong capture would keep the model alive past a quit.
            let report: @Sendable (RsyncProgress) -> Void = { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.fileTask != nil else { return }
                    self.fileStatus = .pulling(progress)
                }
            }
            let outcome = try await sync.run(approvedUp: up, approvedDown: down, progress: report)
            lastFiles = outcome
            heldUp = outcome.heldUp
            heldDown = outcome.heldDown
            Log.write("files: \(outcome.describing)"
                + (outcome.heldUp.isEmpty ? "" : " · \(outcome.heldUp.count) deletions here held")
                + (outcome.heldDown.isEmpty ? "" : " · \(outcome.heldDown.count) canonical deletions held"))
            // Plex here only learns of new and removed files by scanning. The
            // pass has just confirmed the drive is attached, which matters:
            // a scan with the drive missing would read as everything deleted.
            if config.scansAfterChanges && (outcome.pulled > 0 || outcome.trashedLocally > 0) {
                Task { [weak self] in
                    guard let self, let clients = await self.clients() else { return }
                    do {
                        try await clients.local.refreshLibraries()
                        Log.write("asked Plex here to rescan")
                    } catch {
                        Log.write("could not ask Plex here to rescan: \(Self.readable(error))")
                    }
                }
            }
            // Keep going while there is a backlog and the pass made headway.
            return outcome.remainingFiles > 0 && outcome.pulled > 0 ? .more : .done
        } catch SyncError.cancelled {
            return .stopped
        } catch {
            let message = Self.readable(error)
            Log.write("files: \(message)")
            return .failed(message)
        }
    }

    /// Run passes until the backlog is clear, something fails, or it is told
    /// to stop. Does nothing if a run is already under way: that run picks up
    /// any decisions made in the meantime at its next pass.
    func syncFilesNow() {
        guard fileTask == nil, config.managesFiles else { return }
        stopRequested = false
        fileTask = Task { [weak self] in
            guard let self else { return }
            passes: while !self.stopRequested {
                switch await self.filesPass() {
                case .more: continue
                case .done, .stopped: self.fileStatus = .idle; break passes
                case let .failed(message): self.fileStatus = .failed(message); break passes
                }
            }
            if self.stopRequested { self.fileStatus = .idle }
            self.activeEngine = nil
            self.fileTask = nil
            self.refreshVolume()
        }
    }

    func stopFiles() {
        stopRequested = true
        activeEngine?.cancel()
    }

    func syncEverythingNow() {
        syncFilesNow()
        reconcileNow()
        // A failed copy is tried again, but not on every pass: each try
        // snapshots and fetches the whole library.
        if config.mirrorsDatabase,
           lastMirrorAttempt.map({ Date().timeIntervalSince($0) > 3600 }) ?? true,
           MirrorSchedule.isDue(now: Date(), last: Self.lastMirror, hour: config.databaseMirrorHour) {
            copyLibraryNow()
        }
    }

    // MARK: - Library copy

    private var lastMirrorAttempt: Date?

    private static var lastMirror: Date? {
        (try? FileManager.default.attributesOfItem(atPath: ConfigStore.mirrorStampURL.path))?[.modificationDate] as? Date
    }

    /// Replace the Plex library here with the canonical server's.
    func copyLibraryNow() {
        guard mirrorTask == nil, let remote = config.remote else { return }
        lastMirrorAttempt = Date()
        let config = self.config
        mirrorTask = Task { [weak self] in
            defer { self?.mirrorTask = nil }
            guard let self, let (canonical, local) = await self.clients(),
                  let rsync = try? SyncEngine.bundledRsync() else { return }
            var mirror = DatabaseMirror(rsync: rsync, remote: remote,
                                        canonicalRoot: config.canonicalRoot, localRoot: config.localRoot,
                                        canonical: canonical, local: local,
                                        cacheDirectory: ConfigStore.mirrorCacheURL)
            mirror.copiesArtwork = config.mirrorsArtwork
            do {
                let report = try await mirror.run(
                    progress: { text in Task { @MainActor [weak self] in self?.mirrorStatus = text } },
                    beforeSwap: { [weak self] in
                        // Anything watched here goes up first: the copy
                        // replaces this server's own record of it.
                        guard let self, let reconciler = await self.reconciler() else { return }
                        _ = try? await reconciler.reconcile(journal: self.journal)
                        _ = try? await reconciler.flush(journal: self.journal)
                    })
                FileManager.default.createFile(atPath: ConfigStore.mirrorStampURL.path, contents: Data())
                try? FileManager.default.setAttributes([.modificationDate: Date()],
                                                       ofItemAtPath: ConfigStore.mirrorStampURL.path)
                // Its entries are keyed by ids that no longer exist.
                try? FileManager.default.removeItem(at: ConfigStore.metadataCacheURL)
                Log.write(report.describing)
                self.mirrorStatus = report.describing
            } catch {
                let message = Self.readable(error)
                Log.write("library copy: \(message)")
                self.mirrorStatus = message
            }
        }
    }

    /// The held deletions made here are right: remove them from the canonical
    /// server too.
    func applyHeldUp() {
        approvedUp = Set(heldUp)
        heldUp = []
        syncFilesNow()
    }

    /// The held deletions made here were a mistake: fetch the files again.
    func restoreHeldUp() {
        pendingForget += heldUp
        heldUp = []
        syncFilesNow()
    }

    /// The held canonical deletions are right: remove the copies here too.
    func applyHeldDown() {
        approvedDown = Set(heldDown)
        heldDown = []
        syncFilesNow()
    }

    /// Keep the copies here even though the canonical server dropped them.
    func keepHeldDown() {
        pendingForget += heldDown
        heldDown = []
        syncFilesNow()
    }

    // MARK: - Periodic

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            // Sync once at startup before settling into the interval. Launched
            // as a login item, sleeping first would leave the satellite stale
            // for a full interval after exactly the event -- a login or a
            // reboot -- that makes catching up most useful.
            //
            // The short initial delay is for that same case: both Plex
            // servers may still be coming up, and a first pass that fails
            // only shows an error and waits for the next tick.
            try? await Task.sleep(for: .seconds(30))
            while !Task.isCancelled {
                guard let self else { return }
                self.syncEverythingNow()
                let minutes = max(1, self.config.syncIntervalMinutes)
                try? await Task.sleep(for: .seconds(minutes * 60))
            }
        }
    }

    static func readable(_ error: Error) -> String {
        if let plex = error as? PlexError { return plex.description }
        if let sync = error as? SyncError { return sync.description }
        if let mirror = error as? MirrorError { return mirror.description }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return "Canonical server unreachable" }
        return ns.localizedDescription
    }
}
