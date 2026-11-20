import FilterKit
import Foundation
import SafariServices
import SieveShared

/// App state + the update flow:
///   download lists → convert on device → write App Group files → reload Safari blockers.
@MainActor
final class AppModel: ObservableObject {
    @Published var settings: SieveSettings
    @Published private(set) var isUpdating = false
    @Published private(set) var progress: String?
    @Published private(set) var blockerEnabled: [BlockerShard: Bool] = [:]
    @Published private(set) var dnsStats = (queries: 0, blocked: 0)
    @Published var lastError: String?

    let store = SettingsStore()
    let updater = FilterUpdater()
    let tunnel = TunnelController()
    private var settingsObservation: DarwinNotification.Observation?

    init() {
        settings = store.load()
        // The web extension can change the allowlist; pick that up.
        settingsObservation = DarwinNotification.settingsChanged.observe { [weak self] in
            Task { @MainActor in self?.reloadSettingsFromDisk() }
        }
    }

    var enabledBlockerCount: Int { blockerEnabled.values.filter { $0 }.count }

    var needsInitialUpdate: Bool {
        !FileManager.default.fileExists(atPath: updater.paths.shard(.general).path)
    }

    func save() {
        do { try store.save(settings) } catch { lastError = error.localizedDescription }
    }

    private func reloadSettingsFromDisk() {
        let loaded = store.load()
        if loaded != settings { settings = loaded }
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

    // MARK: Update flow

    /// - Parameter download: fetch lists from the network first; otherwise reuse cached text
    ///   (used after editing user rules or toggling lists that are already downloaded).
    func updateFilters(download: Bool) async {
        guard !isUpdating else { return }
        isUpdating = true
        lastError = nil
        defer { isUpdating = false; progress = nil }

        if download || settings.lists.contains(where: { $0.enabled && !updater.hasCachedText(for: $0) }) {
            progress = "Downloading filter lists…"
            let toFetch = download ? settings.lists : settings.lists.filter { !updater.hasCachedText(for: $0) }
            let results = await updater.download(toFetch)
            for (id, error) in results {
                guard let i = settings.lists.firstIndex(where: { $0.id == id }) else { continue }
                settings.lists[i].lastError = error
                if error == nil { settings.lists[i].lastUpdated = Date() }
            }
            save()
        }

        progress = "Converting rules…"
        let snapshot = settings
        let updater = self.updater
        let result: FilterUpdater.CompileResult
        do {
            result = try await Task.detached(priority: .userInitiated) { try updater.compile(settings: snapshot) }.value
        } catch {
            lastError = "Conversion failed: \(error.localizedDescription)"
            return
        }

        var reloadErrors: [String: String] = [:]
        for (n, shard) in result.changedShards.enumerated() {
            progress = "Updating Safari (\(n + 1)/\(result.changedShards.count))…"
            do {
                try await reload(shard)
            } catch {
                // Safari rejected the new list: put the previous one back so protection continues.
                reloadErrors[shard.rawValue] = error.localizedDescription
                try? updater.restoreBackup(shard)
                try? await reload(shard)
            }
        }

        settings.lastConversion = ConversionSummary(
            date: Date(),
            ruleCounts: Dictionary(uniqueKeysWithValues: result.ruleCounts.map { ($0.key.rawValue, $0.value) }),
            advancedRuleCount: result.advancedRuleCount,
            dnsDomainCount: result.dnsDomainCount,
            unsupportedCount: result.stats.unsupported,
            reloadErrors: reloadErrors
        )
        save()
        if !reloadErrors.isEmpty {
            lastError = "Safari could not load: " + reloadErrors.keys.sorted().joined(separator: ", ")
        }
        await refreshStatus()
    }

    /// Re-sends every shard to Safari. Used after allowlist changes: the allowlist is
    /// merged in by the blocker extensions at load time, so no re-conversion is needed.
    func reloadAllBlockers() async {
        isUpdating = true
        defer { isUpdating = false; progress = nil }
        for (n, shard) in BlockerShard.allCases.enumerated() {
            progress = "Updating Safari (\(n + 1)/\(BlockerShard.allCases.count))…"
            do { try await reload(shard) } catch { lastError = "\(shard.displayName): \(error.localizedDescription)" }
        }
    }

    private func reload(_ shard: BlockerShard) async throws {
        try await SFContentBlockerManager.reloadContentBlocker(withIdentifier: AppGroup.contentBlockerIdentifier(shard))
    }

    // MARK: Allowlist

    func addToAllowlist(_ raw: String) {
        let domain = SieveSettings.allowlistDomain(for: raw)
        guard Domain.isValidHostname(domain), !settings.allowlist.contains(domain) else { return }
        settings.allowlist.append(domain)
        settings.allowlist.sort()
        allowlistChanged()
    }

    func removeFromAllowlist(at offsets: IndexSet) {
        settings.allowlist.remove(atOffsets: offsets)
        allowlistChanged()
    }

    private func allowlistChanged() {
        save()
        Task {
            await reloadAllBlockers()
            // The DNS list bakes in allowlisted domains; the tunnel also checks live settings.
            _ = try? await Task.detached { [updater, settings] in try updater.compile(settings: settings) }.value
        }
    }

    // MARK: DNS

    func setDNSEnabled(_ enabled: Bool) async {
        settings.dnsEnabled = enabled
        save()
        do {
            try await tunnel.setEnabled(enabled)
        } catch {
            settings.dnsEnabled = false
            save()
            lastError = "DNS protection: \(error.localizedDescription)"
        }
    }

    func resetDNSStats() {
        DNSStats.reset()
        dnsStats = DNSStats.read()
    }
}
