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

    private(set) var status: Status = .idle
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
    private var work: Task<Void, Never>?
    private var activeEngine: SyncEngine?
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
        updateIdleStatus()
        startTicker()
    }

    private func updateIdleStatus() {
        let missing = config.missingRequirements
        status = missing.isEmpty ? .idle : .needsSetup(missing)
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
            self.activeEngine?.cancel()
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

    private func clients() -> (canonical: PlexClient, local: PlexClient)? {
        guard let canonicalURL = config.canonicalBaseURL,
              let canonicalToken = TokenStore.get(.canonical)
        else { return nil }
        // The local server usually accepts an unauthenticated request from
        // this machine, but use a token when one has been stored.
        let localToken = TokenStore.get(.local) ?? canonicalToken
        return (PlexClient(baseURL: canonicalURL, token: canonicalToken),
                PlexClient(baseURL: config.localBaseURL, token: localToken))
    }

    private func reconciler() -> Reconciler? {
        guard let (canonical, local) = clients() else { return nil }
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
                        excludes: config.excludedPaths)
    }

    // MARK: - Work

    /// One thing at a time. Returns false when something is already running.
    @discardableResult
    private func begin(_ body: @escaping @MainActor (AppModel) async -> String?) -> Bool {
        guard work == nil else { return false }
        work = Task { [weak self] in
            guard let self else { return }
            let failure = await body(self)
            self.work = nil
            self.activeEngine = nil
            await self.refreshJournalView()
            self.refreshVolume()
            if let failure { self.status = .failed(failure) } else { self.updateIdleStatus() }
        }
        return true
    }

    /// Returns a message on failure.
    private func reconcileBody() async -> String? {
        guard let reconciler = reconciler() else { return nil }
        status = .reconciling
        do {
            let report = try await reconciler.reconcile(journal: journal)
            _ = try await reconciler.flush(journal: journal)
            try? await journal.prune()
            lastReport = report
            lastReconcile = Date()
            return nil
        } catch {
            // Almost always the canonical server being unreachable, which is
            // expected and not alarming: the queue holds.
            return Self.readable(error)
        }
    }

    private func filesBody(approvedUp: Set<String> = [], approvedDown: Set<String> = []) async -> String? {
        do {
            guard let sync = try fileSync() else { return nil }
            activeEngine = sync.engine
            status = .comparingFiles
            // Held weakly: rsync's callback fires for the whole transfer, and
            // a strong capture would keep the model alive past a quit.
            let report: @Sendable (RsyncProgress) -> Void = { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.work != nil else { return }
                    self.status = .pullingFiles(progress)
                }
            }
            let outcome = try await sync.run(approvedUp: approvedUp, approvedDown: approvedDown,
                                             progress: report)
            lastFiles = outcome
            heldUp = outcome.heldUp
            heldDown = outcome.heldDown
            return nil
        } catch {
            return Self.readable(error)
        }
    }

    // MARK: - Actions

    /// Files first, so watch state is compared against what is actually here.
    func syncEverythingNow() {
        begin { model in
            let filesFailure = await model.filesBody()
            let stateFailure = await model.reconcileBody()
            return filesFailure ?? stateFailure
        }
    }

    /// Bring watch state into line in both directions, then send anything the
    /// canonical server is owed.
    func reconcileNow() {
        begin { await $0.reconcileBody() }
    }

    /// Send only what is queued. Cheap, and the right thing to try when the
    /// canonical server has just come back.
    func flushNow() {
        begin { model in
            guard let reconciler = model.reconciler() else { return nil }
            model.status = .reconciling
            do {
                _ = try await reconciler.flush(journal: model.journal)
                return nil
            } catch {
                return Self.readable(error)
            }
        }
    }

    func syncFilesNow() {
        begin { await $0.filesBody() }
    }

    /// The held deletions made here are right: remove them from the canonical
    /// server too.
    func applyHeldUp() {
        let approved = Set(heldUp)
        begin { await $0.filesBody(approvedUp: approved) }
    }

    /// The held deletions made here were a mistake: fetch the files again.
    func restoreHeldUp() {
        let paths = heldUp
        begin { model in
            do {
                try model.fileSync()?.forget(paths)
                model.heldUp = []
            } catch { return Self.readable(error) }
            return await model.filesBody()
        }
    }

    /// The held canonical deletions are right: remove the copies here too.
    func applyHeldDown() {
        let approved = Set(heldDown)
        begin { await $0.filesBody(approvedDown: approved) }
    }

    /// Keep the copies here even though the canonical server dropped them.
    func keepHeldDown() {
        let paths = heldDown
        begin { model in
            do {
                try model.fileSync()?.forget(paths)
                model.heldDown = []
                return nil
            } catch { return Self.readable(error) }
        }
    }

    func cancel() {
        activeEngine?.cancel()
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
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return "Canonical server unreachable" }
        return ns.localizedDescription
    }
}
