import FilterKit
import Foundation
import SafariServices
import SieveShared

@MainActor
final class AppModel: ObservableObject {
    enum SettingsIssue: Equatable {
        case unreadable
        case damagedReset(keptAs: String?)
        case damagedNotKept(String)
        case saveFailed(String)
    }

    @Published var settings: SieveSettings
    @Published private(set) var settingsIssue: SettingsIssue?
    @Published private(set) var build = BuildRecord.load()
    @Published private(set) var downloads = DownloadsStore().load()
    @Published private(set) var safari = SafariStateStore().load()
    @Published private(set) var buildError: String?
    @Published private(set) var progress: SyncEngine.Progress = .idle
    @Published private(set) var blockerEnabled: [BlockerShard: Bool] = [:]
    @Published private(set) var advancedProtectionConfigured = false
    @Published private(set) var dnsStats = (queries: 0, blocked: 0)
    @Published private(set) var dnsError: String?

    let engine: SyncEngine
    let tunnel = TunnelController()
    private let store = SettingsStore()
    private var progressObservation: Task<Void, Never>?
    private var settingsObservation: DarwinNotification.Observation?
    private var websiteAccessObservation: DarwinNotification.Observation?
    private var advancedStatusRequest: UUID?
    private var advancedExtensionEnabled: Bool?
    private var settingsUnavailable = false

    init() {
        let (updates, continuation) = AsyncStream<SyncEngine.Progress>.makeStream()
        engine = SyncEngine(downloader: URLSessionListDownloader(), compiler: FilterUpdater(),
                            reloader: SafariBlockerReloader()) { progress in
            continuation.yield(progress)
        }

        do {
            settings = try store.load()
        } catch SettingsStore.ReadError.damaged {
            settings = SieveSettings()
            do {
                if let kept = try store.setAsideIfDamaged() {
                    settingsIssue = .damagedReset(keptAs: kept.lastPathComponent)
                } else {
                    reloadSettingsFromDisk()
                }
            } catch {
                settingsUnavailable = true
                settingsIssue = .damagedNotKept(error.localizedDescription)
            }
        } catch {
            settings = SieveSettings()
            settingsUnavailable = true
            settingsIssue = .unreadable
        }

        // Consume engine progress in order on the main actor.
        progressObservation = Task { @MainActor [weak self] in
            for await progress in updates {
                guard let self else { return }
                if progress.phase == .idle { await self.refreshFromDisk() }
                self.progress = progress
            }
        }
        // Another process's write (the Safari popup) is only shown here, never reconciled: the
        // popup reconciles its own change, and reloading the same shards at the same moment
        // would make both serves ambiguous. The app's own edits run via `persist`, and
        // `becameActive` picks up anything left owed.
        settingsObservation = DarwinNotification.settingsChanged.observe { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.reloadSettingsFromDisk()
                await self.refreshFromDisk()
            }
        }
        websiteAccessObservation = DarwinNotification.safariWebsiteAccessChanged.observe { [weak self] in
            Task { @MainActor in self?.refreshAdvancedProtectionStatus() }
        }
    }

    deinit {
        progressObservation?.cancel()
    }

    var enabledBlockerCount: Int { blockerEnabled.values.filter { $0 }.count }

    /// Applies the edit to the latest stored settings so popup changes are preserved.
    @discardableResult
    func persist(_ edit: (inout SieveSettings) -> Void) -> Bool {
        guard !settingsUnavailable else { return false }
        do {
            let (stored, changed) = try store.update { stored in
                let original = stored
                edit(&stored)
                return (stored, stored != original)
            }
            settings = stored
            if case .saveFailed = settingsIssue { settingsIssue = nil }
            if changed { Task { await engine.scheduleRun() } }
            return true
        } catch is SettingsStore.ReadError {
            settingsUnavailable = true
            settingsIssue = .unreadable
            return false
        } catch {
            settingsIssue = .saveFailed(error.localizedDescription)
            return false
        }
    }

    /// Returns whether the settings differ from what the app already shows.
    @discardableResult
    func reloadSettingsFromDisk() -> Bool {
        do {
            let loaded = try store.load()
            if settingsUnavailable {
                settingsUnavailable = false
                settingsIssue = nil
            }
            guard loaded != settings else { return false }
            settings = loaded
            return true
        } catch {
            settingsUnavailable = true
            if case .damagedNotKept = settingsIssue { return false }
            settingsIssue = .unreadable
            return false
        }
    }

    func refreshFromDisk() async {
        buildError = await engine.lastBuildError
        build = BuildRecord.load()
        downloads = DownloadsStore().load()
        safari = SafariStateStore().load()
    }

    func sync(forceDownload: Bool = false) async {
        reloadSettingsFromDisk()
        await engine.run(forceDownload: forceDownload)
        await refreshFromDisk()
        await refreshStatus()
    }

    func becameActive() async {
        refreshAdvancedProtectionStatus()
        await refreshStatus()
        await sync()
    }

    // MARK: Status

    func refreshStatus() async {
        var states: [BlockerShard: Bool] = [:]
        for shard in BlockerShard.allCases {
            let state = try? await SFContentBlockerManager.stateOfContentBlocker(withIdentifier: AppGroup.contentBlockerIdentifier(shard))
            states[shard] = state?.isEnabled ?? false
        }
        blockerEnabled = states
        dnsStats = DNSStats.read()
        await tunnel.load()
    }

    private func refreshAdvancedProtectionStatus() {
        let request = UUID()
        advancedStatusRequest = request
        let allowsAllWebsites = SafariWebsiteAccess.allowsAllWebsites
        guard allowsAllWebsites else {
            advancedProtectionConfigured = false
            return
        }
        guard #available(iOS 26.2, *) else {
            advancedProtectionConfigured = true
            return
        }
        SFSafariExtensionManager.getStateOfExtension(withIdentifier: AppGroup.webExtensionIdentifier) { [weak self] state, _ in
            Task { @MainActor in
                guard let self, self.advancedStatusRequest == request else { return }
                if let state { self.advancedExtensionEnabled = state.isEnabled }
                self.advancedProtectionConfigured = self.advancedExtensionEnabled != false && SafariWebsiteAccess.allowsAllWebsites
            }
        }
        // SafariServices can leave its reply pending in the simulator.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.advancedStatusRequest == request else { return }
            self.advancedProtectionConfigured = self.advancedExtensionEnabled != false && SafariWebsiteAccess.allowsAllWebsites
        }
    }

    // MARK: Allowlist

    @discardableResult
    func addToAllowlist(_ raw: String) -> Bool {
        guard Domain.isValidHostname(SieveSettings.allowlistDomain(for: raw)) else { return false }
        return persist { $0.setAllowlisted(raw, true) }
    }

    func removeFromAllowlist(at offsets: IndexSet) {
        let domains = Set(offsets.map { settings.allowlist[$0] })
        persist { $0.allowlist.removeAll(where: domains.contains) }
    }

    // MARK: DNS

    func setDNSEnabled(_ enabled: Bool) async {
        // Change the system VPN only if the preference was stored, or the two disagree later.
        guard persist({ $0.dnsEnabled = enabled }) else { return }
        do {
            try await tunnel.setEnabled(enabled)
            if enabled { dnsError = nil }
        } catch {
            persist { $0.dnsEnabled = false }
            dnsError = "DNS protection: \(error.localizedDescription)"
        }
    }

    func setDNSUpstream(_ upstream: DNSUpstream) {
        persist { $0.dnsUpstream = upstream }
    }

    func resetDNSStats() {
        DNSStats.reset()
        dnsStats = DNSStats.read()
    }
}
