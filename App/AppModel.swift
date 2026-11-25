import FilterKit
import Foundation
import SafariServices
import SieveShared

/// App state + the update flow:
///   download lists → convert on device → write App Group files → reload Safari blockers.
@MainActor
final class AppModel: ObservableObject {
    @Published var settings: SieveSettings
    /// Updates, retries and allowlist reloads can overlap (they queue for Safari in
    /// `BlockerReloader`); the app is busy until the last one finishes.
    @Published private(set) var activeOperations = 0
    var isUpdating: Bool { activeOperations > 0 }
    @Published private(set) var progress: String?
    @Published private(set) var blockerEnabled: [BlockerShard: Bool] = [:]
    @Published private(set) var advancedProtectionConfigured = false
    @Published private(set) var dnsStats = (queries: 0, blocked: 0)
    @Published private(set) var dnsError: String?
    @Published var lastError: String?

    let store = SettingsStore()
    let updater = FilterUpdater()
    let tunnel = TunnelController()
    let ledger = LoadLedger()
    private var settingsObservation: DarwinNotification.Observation?
    private var websiteAccessObservation: DarwinNotification.Observation?
    private var advancedStatusRequest: UUID?
    private var advancedExtensionEnabled: Bool?

    /// Settings couldn't be read (e.g. before the first unlock). Until they can, nothing is
    /// saved or converted, so the stored settings are never replaced by defaults.
    private(set) var settingsUnavailable = false

    init() {
        do {
            settings = try store.loadStrict()
        } catch SettingsStore.ReadError.damaged {
            settings = SieveSettings()
            do {
                let kept = try store.setAsideIfDamaged()
                lastError = "Your settings were damaged and have been reset."
                    + (kept.map { " A copy was kept as \($0.lastPathComponent)." } ?? "")
                if kept == nil, let readable = try? store.loadStrict() { settings = readable; lastError = nil }
            } catch {
                // Couldn't keep a copy: don't write anything that would replace it.
                settingsUnavailable = true
                lastError = "Your settings are damaged and couldn't be backed up: \(error.localizedDescription)"
            }
        } catch {
            settings = SieveSettings()
            settingsUnavailable = true
            lastError = "Can't read Sieve's settings right now. Unlock your device and reopen Sieve."
        }
        if !settingsUnavailable, lastError == nil {
            // Problems Safari reported last time stay visible across launches.
            lastError = settings.lastConversion.flatMap(Self.reloadErrorMessage)
        }
        // The web extension can change the allowlist; pick that up.
        settingsObservation = DarwinNotification.settingsChanged.observe { [weak self] in
            Task { @MainActor in self?.reloadSettingsFromDisk() }
        }
        websiteAccessObservation = DarwinNotification.safariWebsiteAccessChanged.observe { [weak self] in
            Task { @MainActor in self?.refreshAdvancedProtectionStatus() }
        }
    }

    static let reloadErrorPrefix = "Safari could not load: "

    var enabledBlockerCount: Int { blockerEnabled.values.filter { $0 }.count }

    /// No completed conversion yet (first launch, or the first one failed part-way).
    var needsInitialUpdate: Bool {
        !settingsUnavailable
            && (settings.lastConversion == nil || !FileManager.default.fileExists(atPath: updater.paths.shard(.general).path))
    }

    /// Applies `edit` to the *stored* settings in one coordinated read-modify-write, so only
    /// the edited fields change (a concurrent Safari popup change isn't overwritten), and
    /// the app then shows what's stored. Changed conversion inputs (lists, user rules) mark
    /// a conversion as owed before they're written, so the rules shown are never newer than
    /// Safari's without a pending conversion. A stray mark only costs one conversion.
    /// - Returns: whether it was saved. Callers must not act on (e.g. convert) edits that
    ///   weren't. If the stored file can't be read or is damaged, nothing is written until it
    ///   can be read again (see `reloadSettingsFromDisk`).
    @discardableResult
    func persist(_ edit: (inout SieveSettings) -> Void) -> Bool {
        guard !settingsUnavailable else { return false }
        let updater = self.updater
        do {
            settings = try store.update { stored -> SieveSettings in
                var edited = stored
                edit(&edited)
                if edited.lists != stored.lists || edited.userRules != stored.userRules {
                    try updater.markConversionPending()
                }
                stored = edited
                return edited
            }
            return true
        } catch let error as SettingsStore.ReadError {
            settingsUnavailable = true
            lastError = "Couldn't save: Sieve's settings file can't be read (\(error)). Reopen Sieve to try again."
            return false
        } catch {
            lastError = "Couldn't save settings: \(error.localizedDescription)"
            return false
        }
    }

    /// Picks up changes from the web extension, and settings that couldn't be read before.
    func reloadSettingsFromDisk() {
        // If the file can't be read now (or became damaged), keep the cached settings but stop
        // writing until it can: saving them would replace whatever the file holds. Damaged
        // files are set aside at the next launch.
        let loaded: SieveSettings
        do {
            loaded = try store.loadStrict()
        } catch {
            settingsUnavailable = true
            lastError = "Can't read Sieve's settings right now. Reopen Sieve to try again."
            return
        }
        let recovered = settingsUnavailable
        if recovered {
            settingsUnavailable = false
            lastError = nil
        }
        // Recovering clears the read error, which may have hidden a stored Safari warning:
        // show it again even if the settings didn't change meanwhile.
        guard recovered || loaded != settings else { return }
        settings = loaded
        // E.g. the Safari popup reloaded blockers: keep the Safari warning in step.
        refreshReloadWarning()
    }

    /// Shows the stored Safari problems, without hiding unrelated settings and update errors.
    private func refreshReloadWarning() {
        guard lastError == nil || lastError?.hasPrefix(Self.reloadErrorPrefix) == true else { return }
        lastError = settings.lastConversion.flatMap(Self.reloadErrorMessage)
    }

    private var migration: Task<Void, Never>?

    /// One-off upgrade of a legacy dns.bin (format in its header; cheap to check). Shared
    /// while running; each later call checks again, so a failed or skipped one is retried.
    /// A conversion publishes the new format itself, and a late migration never overwrites it.
    func migrateIfNeeded() async {
        guard !settingsUnavailable else { return }  // would migrate from default settings
        if let running = migration {
            await running.value
            return
        }
        guard updater.dnsMigrationNeeded else { return }
        let updater = self.updater, settings = self.settings
        let task = Task.detached(priority: .utility) { _ = try? updater.migrateDNSBlocklistIfNeeded(settings: settings) }
        migration = task
        await task.value
        migration = nil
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

    // MARK: Update flow

    /// - Parameter download: fetch lists from the network first; otherwise reuse cached text
    ///   (used after editing user rules or toggling lists that are already downloaded).
    /// - Parameter cacheOnly: never use the network (recovery finishing an interrupted
    ///   conversion shouldn't wait on unreachable list publishers).
    func updateFilters(download: Bool, cacheOnly: Bool = false) async {
        // Settings that couldn't be read earlier (e.g. launched by a background refresh before
        // the first unlock) send no notification once readable: check again before giving up.
        if settingsUnavailable, !isUpdating { reloadSettingsFromDisk() }
        guard !isUpdating, !settingsUnavailable else { return }
        beginOperation()
        lastError = nil
        defer { endOperation() }

        var downloadGeneration: String?
        if !cacheOnly, download || settings.lists.contains(where: { $0.enabled && !updater.hasCachedText(for: $0) }) {
            progress = "Downloading filter lists…"
            // New list text is a conversion input too: owe a conversion before replacing it,
            // and don't replace it if that can't be recorded. This generation covers the lists
            // selected now; one enabled mid-download gets a newer generation, which stays owed.
            do {
                downloadGeneration = try updater.markConversionPending()
            } catch {
                lastError = "Couldn't prepare the update: \(error.localizedDescription)"
                return
            }
            let toFetch = download ? settings.lists : settings.lists.filter { !updater.hasCachedText(for: $0) }
            let results = await updater.download(toFetch)
            for (id, error) in results {
                guard let i = settings.lists.firstIndex(where: { $0.id == id }) else { continue }
                settings.lists[i].lastError = error
                if error == nil { settings.lists[i].lastUpdated = Date() }
            }
        }
        // Don't convert half-downloaded lists if the update was cancelled (e.g. iOS ended
        // the background refresh); the next update downloads again.
        guard !Task.isCancelled, !settingsUnavailable else { return }
        // The generation is taken before the inputs are read, so an edit saved after this point
        // re-marks the conversion as pending and this one won't clear it.
        let generation: String
        do {
            generation = try downloadGeneration ?? updater.beginConversion()
        } catch {
            lastError = "Couldn't prepare the update: \(error.localizedDescription)"
            return
        }
        // Convert only what's stored: persist the inputs (lists, user rules) first, touching
        // only those fields so a concurrent popup allowlist change isn't overwritten.
        let inputs = (lists: settings.lists, userRules: settings.userRules)
        do {
            settings = try store.update { stored -> SieveSettings in
                stored.lists = inputs.lists
                stored.userRules = inputs.userRules
                return stored
            }
        } catch {
            if error is SettingsStore.ReadError { settingsUnavailable = true }
            lastError = "Couldn't save settings, so nothing was converted: \(error.localizedDescription)"
            return
        }

        progress = "Converting rules…"
        // No separate DNS migration first: the conversion publishes the current format itself
        // (and a migration still running elsewhere won't overwrite it; see FilterUpdater).
        guard !Task.isCancelled, !settingsUnavailable else { return }
        let snapshot = settings
        let updater = self.updater
        let ledger = self.ledger
        // Files Safari hasn't loaded are reloaded even if unchanged now, e.g. after the app was
        // killed between writing and loading. (Which become backups is decided per shard by
        // `compile` under the ledger lock.)
        let owed = await Task.detached(priority: .userInitiated) {
            ledger.needsReload(allowlistDigest: ledger.currentAllowlistDigest())
        }.value
        let pending = Set(settings.lastConversion?.retryableShards ?? []).union(owed)
        let revisionBefore = settings.lastConversion?.reloadRevision
        guard !Task.isCancelled, !settingsUnavailable else { return }  // the scan takes a moment
        let result: FilterUpdater.CompileResult
        do {
            // Cancellation (e.g. iOS ending a background refresh) is forwarded, so the compiler
            // stops before publishing anything further.
            let compile = Task.detached(priority: .userInitiated) {
                try await updater.compile(settings: snapshot, ledger: ledger, generation: generation)
            }
            result = try await withTaskCancellationHandler { try await compile.value } onCancel: { compile.cancel() }
        } catch is CancellationError {
            return  // anything already replaced is unloaded per the ledger and gets retried
        } catch {
            // Shards replaced before the failure no longer match what Safari loaded, so the
            // LoadLedger makes the next retry reload them.
            lastError = "Conversion failed: \(error.localizedDescription)"
            return
        }

        // Also retry shards Safari failed to load last time: their files may be unchanged.
        let toReload = BlockerShard.allCases.filter { result.changedShards.contains($0) || pending.contains($0) }
        var summary = ConversionSummary(
            date: Date(),
            ruleCounts: Dictionary(uniqueKeysWithValues: result.ruleCounts.map { ($0.key.rawValue, $0.value) }),
            advancedRuleCount: result.advancedRuleCount,
            dnsDomainCount: result.dnsDomainCount,
            unsupportedCount: result.stats.unsupported,
            truncatedCount: result.truncatedCount,
            reloadErrors: [:]
        )
        do {
            var restored = Set<BlockerShard>()  // the new summary already holds rollback results
            try await settle(toReload, failures: try await reload(toReload), in: &summary, restored: &restored,
                             summaryIsStored: false)  // this conversion's own; committed at its end
        } catch {
            // Cancelled, e.g. iOS ended a background refresh. New files are on disk and not
            // rejected, just maybe not in Safari yet: retry them later, no rollback.
            for shard in toReload where summary.reloadErrors[shard.rawValue] == nil && summary.rejectedRules?[shard.rawValue] == nil {
                summary.reloadErrors[shard.rawValue] = "Update interrupted"
            }
        }
        // Reload outcomes recorded meanwhile (an allowlist edit in the app or the Safari
        // popup) may be newer than this conversion's: keep their failures so they're retried.
        // (Which came last is unknown; an extra retry is cheap, a lost one isn't.) One
        // coordinated read-modify-write, so the popup's concurrent changes aren't lost.
        let finished = summary
        var allowlistChanged = false
        do {
            summary = try store.update { stored -> ConversionSummary in
                var merged = finished
                // The blockers merge the allowlist in when Safari loads them. If it changed
                // since this update started (app or Safari popup), shards loaded before the
                // change may carry the old one, and the edit's own reload may have failed
                // unrecorded. The LoadLedger knows which allowlist each shard was loaded with,
                // so a follow-up retry reloads just those (not every shard, as an error would).
                if stored.allowlistRevision != snapshot.allowlistRevision || stored.allowlist != snapshot.allowlist {
                    allowlistChanged = true
                }
                if let current = stored.lastConversion, current.reloadRevision != revisionBefore {
                    for (shard, error) in current.reloadErrors where merged.reloadErrors[shard] == nil {
                        merged.reloadErrors[shard] = error
                    }
                }
                stored.lastConversion = merged
                return merged
            }
        } catch {
            // Don't fall back to saving the whole in-memory settings: that could undo a popup
            // change. The conversion stays marked pending, so the next recovery redoes it.
            lastError = "Could not save the update: \(error.localizedDescription)"
            settings.lastConversion = summary
            await refreshStatus()
            return
        }
        settings.lastConversion = summary
        // Only now (files published and the summary describing them saved) is the conversion
        // done; if the app ended earlier, the marker makes the next launch finish it.
        try? updater.finishConversion(generation)
        lastError = Self.reloadErrorMessage(summary)
        if allowlistChanged { retryWhenIdle = true }
        await refreshStatus()
    }

    private static func reloadErrorMessage(_ summary: ConversionSummary) -> String? {
        summary.problemShards.isEmpty ? nil : reloadErrorPrefix + summary.problemShards.joined(separator: ", ")
    }

    /// Records a reload attempt in `summary`. Confirmed shards are cleared. A shard whose
    /// rules Safari rejected is rolled back to its last confirmed rules (and recorded as
    /// rejected until the next conversion). Loader trouble leaves the file in place, retryable.
    /// Throws `CancellationError` without rolling anything back.
    /// `restored` collects the shards rolled back, for merging into the stored summary.
    private func settle(_ attempted: [BlockerShard], failures: [(BlockerShard, Error)],
                        in summary: inout ConversionSummary, restored: inout Set<BlockerShard>,
                        summaryIsStored: Bool) async throws {
        summary.recordReloads(attempted: attempted, failures: failures)
        let updater = self.updater
        // Only a file Safari never loaded can be "rejected rules": a loaded file failing (e.g.
        // an allowlist reload) says nothing against the rules, so rolling it back would lose them.
        let ledger = self.ledger
        for (shard, error) in failures where BlockerReloader.isRejection(error) {
            try Task.checkCancellation()
            // Checked and restored in one ledger transaction, so a load the popup confirms
            // meanwhile can't be rolled back. Cancellation is forwarded and checked inside it.
            // The rollback is recorded in the stored summary *before* the file is replaced (see
            // `restoreBackup`). For a retry that summary must be the stored one, or there's
            // nowhere to record it and nothing is restored; a conversion's own summary is
            // committed at its end instead (an unfinished conversion is redone, recording it again).
            let store = self.store
            var journal = summary
            journal.rejectedRules = (journal.rejectedRules ?? [:]).merging([shard.rawValue: "Kept the previous rules: \(error.localizedDescription)"]) { $1 }
            let intent = journal
            let restore = Task.detached(priority: .userInitiated) {
                // Under the shard lock too, so a reload in progress elsewhere (e.g. the popup)
                // is recorded before this decides, rather than lost to the restore.
                try await ShardLock.withLock(shard, paths: ledger.paths) {
                    try ledger.restoreIfUnloaded(shard) {
                        try updater.restoreBackup(shard) { count in
                            var record = intent
                            record.ruleCounts[shard.rawValue] = count
                            // If this record can't be saved, the restore doesn't happen either
                            // (the hook's error aborts it): no rollback goes unrecorded.
                            try store.update { stored in
                                // Cancelled while waiting for the settings file: record nothing,
                                // so nothing is restored either (the hook's error aborts it).
                                try Task.checkCancellation()
                                guard let latest = stored.lastConversion, latest.date == record.date else {
                                    if summaryIsStored { throw RollbackNotRecordedError() }
                                    return
                                }
                                stored.lastConversion = latest.applying(record, attempted: [shard], restored: [shard],
                                                                        revisionBefore: latest.reloadRevision)
                            }
                        }
                    }
                }
            }
            let outcome = await withTaskCancellationHandler { await restore.result } onCancel: { restore.cancel() }
            if case .failure(let error) = outcome, error is CancellationError { throw error }
            // Loaded, nothing confirmed to go back to, or the ledger unreadable: keep it, retryable.
            guard case .success(let restoredCount) = outcome, let count = restoredCount else { continue }
            restored.insert(shard)
            summary.rejectedRules = (summary.rejectedRules ?? [:]).merging([shard.rawValue: "Kept the previous rules: \(error.localizedDescription)"]) { $1 }
            summary.ruleCounts[shard.rawValue] = count
            // The previous file is on disk now; if Safari can't take it right away either,
            // leave it for a later retry (which can't clear the rejection above).
            do {
                try await reload(shard)
                summary.reloadErrors[shard.rawValue] = nil
            } catch {
                if error is CancellationError { throw error }
                summary.reloadErrors[shard.rawValue] = error.localizedDescription
            }
        }
    }

    /// A retry's rollback couldn't be recorded (the stored summary isn't the one it ran
    /// against), so it isn't done; the shard stays retryable.
    private struct RollbackNotRecordedError: Error {}

    /// The one path for launch and returning to the foreground: pick up settings (readable
    /// again after the first unlock?), finish a first update that never completed, then
    /// reload whatever Safari still needs. If busy, it runs again once idle.
    func recover() async {
        refreshAdvancedProtectionStatus()
        // Launch and activation often both ask; overlapping calls share one pass.
        if let recovery {
            await recovery.value
            return
        }
        let pass = Task { await runRecovery() }
        recovery = pass
        await pass.value
        // The pass owner, in one main-actor step: release the pass and start any follow-up
        // queued during it (e.g. the allowlist changed while it was converting).
        recovery = nil
        // Not while settings are unreadable: the pass would just stop again (and loop); the
        // next activation retries the read.
        if retryWhenIdle, !isUpdating, !settingsUnavailable { Task { await recover() } }
    }

    private var recovery: Task<Void, Never>?

    private func runRecovery() async {
        reloadSettingsFromDisk()
        await refreshStatus()
        guard !settingsUnavailable else { return }
        // Busy with something else (e.g. an allowlist reload): run again once idle.
        guard !isUpdating else { retryWhenIdle = true; return }
        retryWhenIdle = false  // handled now (a failing conversion mustn't requeue itself forever)
        // A first update that already started publishing files has its lists downloaded (they
        // come first), so like any interrupted conversion it finishes from cache.
        let publishing = updater.conversionPublishing
        // A conversion reloads what it changed and what's owed, so the reload-only retry runs
        // only when no conversion was needed, or one couldn't finish.
        if needsInitialUpdate && !publishing {
            // Fresh install (or a first update that never got to publishing): fetch only lists
            // not cached yet.
            await updateFilters(download: false)
        } else if updater.conversionPending {
            // An earlier update stopped part-way, or saved inputs were never converted: convert
            // the stored lists and rules. From cache only if it was interrupted while publishing
            // (its lists were downloaded); if it's newer edits, fetch any newly enabled list
            // that isn't cached yet.
            await updateFilters(download: false, cacheOnly: updater.conversionPublishing)
        } else {
            // No conversion this time, so upgrade a legacy dns.bin here if one is left.
            await migrateIfNeeded()
            await retryFailedReloads()
            return
        }
        if updater.conversionPending {
            // The conversion didn't finish (it stays pending for next time). Still get Safari
            // to load what's on disk; a successful load also repairs a damaged ledger, which
            // could be what stopped the conversion. And upgrade a legacy dns.bin, which the
            // tunnel leaves to a pending conversion.
            await migrateIfNeeded()
            await retryFailedReloads()
        }
    }

    /// Reloads shards Safari hasn't confirmed loading, e.g. after the user has since
    /// enabled the blockers. Cheap: no download or conversion. Rejected rules are rolled
    /// back here too; their error stays until the next conversion.
    func retryFailedReloads() async {
        guard !isUpdating, !settingsUnavailable else { return }
        let ledger = self.ledger
        let owed = await Task.detached(priority: .utility) {
            ledger.needsReload(allowlistDigest: ledger.currentAllowlistDigest())
        }.value
        // Checked again after the await; while busy, a queued retry (`retryWhenIdle`) stays queued.
        guard !isUpdating, !settingsUnavailable else { return }
        retryWhenIdle = false
        guard var summary = settings.lastConversion else {
            // No summary yet (e.g. the first update failed part-way): the ledger alone says
            // what Safari still needs. Successes are recorded there; nothing to roll back to.
            guard !owed.isEmpty else { return }
            beginOperation()
            defer { endOperation() }
            _ = try? await reload(BlockerShard.allCases.filter(owed.contains), onlyIfOwed: true)
            return
        }
        let shards = BlockerShard.allCases.filter { summary.retryableShards.contains($0) || owed.contains($0) }
        guard !shards.isEmpty else { return }
        beginOperation()
        defer { endOperation() }
        let revisionBefore = summary.reloadRevision
        var restored = Set<BlockerShard>()
        // Each shard is checked again under its lock and skipped if Safari has it by then (e.g.
        // the popup reloaded it meanwhile). That's safe for stored failures too: every attempt
        // marks the shard's allowlist unknown first, so "current" means the last one succeeded.
        // On cancellation, still store what happened before it (e.g. a completed rollback).
        try? await settle(shards, failures: try await reload(shards, onlyIfOwed: true), in: &summary,
                          restored: &restored, summaryIsStored: true)
        commitReloadOutcome(summary, attempted: shards, restored: restored, revisionBefore: revisionBefore)
        await refreshStatus()
    }

    /// The running allowlist reload, and whether the allowlist changed again since it started.
    private var allowlistReload: Task<Void, Never>?
    private var allowlistChangedAgain = false

    /// Gets the current allowlist to Safari after an edit. One reload runs at a time: edits
    /// made meanwhile (e.g. adding several domains) only ask for one more pass, rather than
    /// a full five-shard reload each, which takes Safari over a minute per pass.
    private func scheduleAllowlistReload() {
        guard allowlistReload == nil else { allowlistChangedAgain = true; return }
        allowlistReload = Task {
            repeat {
                allowlistChangedAgain = false
                await reloadForAllowlist()
            } while allowlistChangedAgain
            allowlistReload = nil
        }
    }

    /// Re-sends the shards Safari doesn't have with the current allowlist (all of them after
    /// an edit; after an edit during a pass, those loaded before it). The allowlist is merged
    /// in by the blocker extensions at load time, so no re-conversion is needed. Failures are
    /// kept for a later retry, or Safari could keep a removed exemption.
    private func reloadForAllowlist() async {
        beginOperation()
        defer { endOperation() }
        // Captured before reloading, so outcomes recorded meanwhile count as concurrent. (If
        // this never finishes, e.g. iOS ends the app, the LoadLedger still shows the reloads
        // as owed: it records which allowlist each shard was loaded with.)
        let start = settings.lastConversion
        // Shards already current are skipped, checked under each shard's lock (see
        // `BlockerReloader.reload(_:ledger:lockTimeout:onlyIfOwed:)`), and count as succeeded.
        let shards = BlockerShard.allCases
        guard let failures = try? await reload(shards, onlyIfOwed: true) else { return }  // cancelled
        guard var summary = start else {
            if let (shard, error) = failures.first { lastError = "\(shard.displayName): \(error.localizedDescription)" }
            return
        }
        // Same files, so there's nothing to roll back to: record only.
        let revisionBefore = summary.reloadRevision
        summary.recordReloads(attempted: shards, failures: failures)
        commitReloadOutcome(summary, attempted: shards, restored: [], revisionBefore: revisionBefore)
    }

    /// Merges a reload outcome, shard by shard, into the latest stored summary (which the
    /// web extension or a newer conversion may have changed meanwhile; see `applying`).
    private func commitReloadOutcome(_ outcome: ConversionSummary, attempted: [BlockerShard],
                                     restored: Set<BlockerShard>, revisionBefore: Int?) {
        let merged: ConversionSummary?
        do {
            merged = try store.update { stored -> ConversionSummary? in
                guard let latest = stored.lastConversion else { return nil }
                stored.lastConversion = latest.applying(outcome, attempted: attempted, restored: restored,
                                                        revisionBefore: revisionBefore)
                return stored.lastConversion
            }
        } catch {
            lastError = error.localizedDescription
            return
        }
        guard let merged else { return }
        settings.lastConversion = merged
        refreshReloadWarning()
    }

    /// Set when shards should be reloaded again as soon as nothing else is running (e.g. the
    /// allowlist changed during an update). Retries skip while busy, so this waits for idle.
    private var retryWhenIdle = false

    private func beginOperation() { activeOperations += 1 }

    private func endOperation() {
        activeOperations -= 1
        guard activeOperations == 0 else { return }
        progress = nil
        if retryWhenIdle, !settingsUnavailable {
            Task { await recover() }  // clears the flag once it actually runs
        }
    }

    /// Reloads shards one at a time (with retries) and returns the ones that still failed.
    /// Throws only `CancellationError`.
    private func reload(_ shards: [BlockerShard], onlyIfOwed: Bool = false) async throws -> [(BlockerShard, Error)] {
        try await BlockerReloader.reload(shards, onlyIfOwed: onlyIfOwed) { [weak self] n, total in
            self?.progress = "Updating Safari (\(n)/\(total))…"
        }
    }

    private func reload(_ shard: BlockerShard) async throws {
        try await BlockerReloader.reload(shard)
    }

    // MARK: Allowlist

    /// - Returns: whether the domain is in the stored allowlist afterwards.
    @discardableResult
    func addToAllowlist(_ raw: String) -> Bool {
        let domain = SieveSettings.allowlistDomain(for: raw)
        guard Domain.isValidHostname(domain) else { return false }
        // Against the stored list (the popup may have changed it), and idempotent.
        return editAllowlist { if !$0.contains(domain) { $0.append(domain); $0.sort() } }
    }

    func removeFromAllowlist(at offsets: IndexSet) {
        let domains = Set(offsets.map { settings.allowlist[$0] })
        editAllowlist { $0.removeAll(where: domains.contains) }
    }

    /// Applies an allowlist edit to the stored list only if it's saved (otherwise the app
    /// would show a list Safari and the DNS tunnel don't use), then reloads Safari; the
    /// tunnel reads it live.
    @discardableResult
    private func editAllowlist(_ edit: (inout [String]) -> Void) -> Bool {
        var changed = false
        guard persist({ settings in
            let before = settings.allowlist
            edit(&settings.allowlist)
            changed = settings.allowlist != before
        }) else { return false }
        if changed { scheduleAllowlistReload() }
        return true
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
