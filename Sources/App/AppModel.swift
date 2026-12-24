import Foundation
import Observation
import Core

@MainActor
@Observable
final class AppModel {
    enum Status: Equatable {
        case needsSetup([String])
        case idle
        case pullingFiles(RsyncProgress)
        case reconciling
        case failed(String)

        var summary: String {
            switch self {
            case let .needsSetup(missing):
                return "Needs \(missing.first ?? "setup")"
            case .idle:
                return "Idle"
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

    var config: Config {
        didSet { try? ConfigStore.save(config) }
    }

    private let journal: Journal
    private var ticker: Task<Void, Never>?
    private var work: Task<Void, Never>?

    init() {
        self.config = ConfigStore.load()
        self.journal = Journal(url: ConfigStore.journalURL)
        Task { await start() }
    }

    private func start() async {
        try? await journal.load()
        await refreshJournalView()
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

    // MARK: - Actions

    /// Bring watch state into line in both directions, then send anything the
    /// canonical server is owed.
    func reconcileNow() {
        guard work == nil else { return }
        guard let reconciler = reconciler() else {
            updateIdleStatus()
            return
        }
        work = Task { [weak self] in
            guard let self else { return }
            defer { self.work = nil }
            self.status = .reconciling
            do {
                let report = try await reconciler.reconcile(journal: self.journal)
                _ = try await reconciler.flush(journal: self.journal)
                try? await self.journal.prune()
                self.lastReport = report
                self.lastReconcile = Date()
                await self.refreshJournalView()
                self.updateIdleStatus()
            } catch {
                // A failure here is almost always the box being unreachable,
                // which is expected and not alarming: the queue holds.
                await self.refreshJournalView()
                self.status = .failed(Self.readable(error))
            }
        }
    }

    /// Send only what is queued. Cheap, and the right thing to try when the
    /// box has just come back.
    func flushNow() {
        guard work == nil, let reconciler = reconciler() else { return }
        work = Task { [weak self] in
            guard let self else { return }
            defer { self.work = nil }
            self.status = .reconciling
            do {
                _ = try await reconciler.flush(journal: self.journal)
                await self.refreshJournalView()
                self.updateIdleStatus()
            } catch {
                self.status = .failed(Self.readable(error))
            }
        }
    }

    /// Pull files down. Only available when plexsat is the thing moving them.
    func pullFilesNow() {
        guard work == nil, config.managesFiles, let remote = config.remote else { return }
        work = Task { [weak self] in
            guard let self else { return }
            defer { self.work = nil }
            do {
                let rsync = try SyncEngine.bundledRsync()
                let engine = SyncEngine(rsync: rsync, remote: remote,
                                        localRoot: URL(fileURLWithPath: self.config.localRoot),
                                        excludes: self.config.excludedPaths)
                // Hold the model weakly here: rsync's callback fires for the
                // whole transfer, and a strong capture would keep the model
                // alive past a quit.
                let report: @Sendable (RsyncProgress) -> Void = { [weak self] progress in
                    Task { @MainActor in self?.status = .pullingFiles(progress) }
                }
                _ = try await engine.pull(progress: report)
                self.updateIdleStatus()
            } catch {
                self.status = .failed(Self.readable(error))
            }
        }
    }

    func cancel() {
        work?.cancel()
        work = nil
        updateIdleStatus()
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
                self.reconcileNow()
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
