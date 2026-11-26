import Combine
import FilterKit
import Foundation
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
    @Published private(set) var buildError: String?
    @Published private(set) var progress: SyncEngine.Progress = .idle
    @Published private(set) var dnsStats = (queries: 0, blocked: 0)
    @Published private(set) var dnsError: String?

    let engine: SyncEngine
    let tunnel = TunnelController()
    private let store = SettingsStore()
    private var progressObservation: Task<Void, Never>?
    private var settingsObservation: DarwinNotification.Observation?
    private var settingsUnavailable = false

    init() {
        let (updates, continuation) = AsyncStream<SyncEngine.Progress>.makeStream()
        engine = SyncEngine(
            downloader: URLSessionListDownloader(),
            compiler: FilterUpdater(),
            onProgress: { progress in continuation.yield(progress) }
        )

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
        settingsObservation = DarwinNotification.settingsChanged.observe { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.reloadSettingsFromDisk()
                await self.refreshFromDisk()
            }
        }
    }

    deinit {
        progressObservation?.cancel()
    }

    /// Applies the edit to the latest stored settings.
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
            // The manual-update UI test needs every sync to come from its Update tap.
            if changed && !SieveApp.testsManualFilterUpdate { Task { await engine.scheduleRun() } }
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
    }

    func sync(forceDownload: Bool = false) async {
        reloadSettingsFromDisk()
        await engine.run(forceDownload: forceDownload)
        await refreshFromDisk()
        await refreshStatus()
    }

    func becameActive() async {
        await refreshStatus()
        await sync()
    }

    // MARK: Status

    func refreshStatus() async {
        dnsStats = DNSStats.read()
        await tunnel.load()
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
