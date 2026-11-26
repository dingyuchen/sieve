import FilterKit
import SieveShared
import SwiftUI

struct ProtectionView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var safariSettingsLauncher = SafariSettingsLauncher()

    var body: some View {
        NavigationStack {
            List {
                safariSection
                advancedSection
                DNSSection(tunnel: model.tunnel)
                rulesSection
                statusSection
            }
            .navigationTitle("Sieve")
            .refreshable { await model.sync(forceDownload: true) }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await model.sync(forceDownload: true) }
                    } label: {
                        Label("Update filters", systemImage: "arrow.clockwise")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { UpdateStatusBar() }
            .animation(.default, value: model.progress)
        }
        .safariSettingsLauncher(safariSettingsLauncher)
    }

    // MARK: Sections

    @ViewBuilder
    private var statusSection: some View {
        let failedShards = BlockerShard.allCases.filter { model.safari[$0]?.lastError != nil }
        let rejectedShards = BlockerShard.allCases.filter { model.safari[$0]?.rejected != nil }
        if model.settingsIssue != nil || model.buildError != nil || !failedShards.isEmpty || !rejectedShards.isEmpty {
            Section {
                if let issue = model.settingsIssue {
                    statusLabel(settingsMessage(for: issue))
                }
                if let error = model.buildError {
                    statusLabel("Conversion failed: \(error)")
                }
                ForEach(rejectedShards, id: \.self) { shard in
                    if let rejection = model.safari[shard]?.rejected {
                        statusLabel("Safari rejected the new \(shard.displayName) rules and kept the previous ones: \(rejection)")
                    }
                }
                if !failedShards.isEmpty {
                    statusLabel("Safari could not load: \(failedShards.map(\.displayName).joined(separator: ", "))")
                }
            }
        }
    }

    private func statusLabel(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
            .font(.footnote)
    }

    private func settingsMessage(for issue: AppModel.SettingsIssue) -> String {
        switch issue {
        case .unreadable:
            return "Can't read Sieve's settings right now. Unlock your device and reopen Sieve."
        case .damagedReset(let keptAs):
            let message = "Your settings were damaged and have been reset."
            return message + (keptAs.map { " A copy was kept as \($0)." } ?? "")
        case .damagedNotKept(let error):
            return "Your settings are damaged and couldn't be backed up: \(error)"
        case .saveFailed(let error):
            return "Couldn't save settings: \(error)"
        }
    }

    private var safariSection: some View {
        Section {
            HStack(spacing: 14) {
                StatusIcon(active: model.enabledBlockerCount == BlockerShard.allCases.count, symbol: "safari")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Safari content blockers").font(.headline)
                    Text("\(model.enabledBlockerCount) of \(BlockerShard.allCases.count) enabled")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(BlockerShard.allCases, id: \.self) { shard in
                HStack {
                    Text(shard.displayName)
                    Spacer()
                    Image(systemName: model.blockerEnabled[shard] == true ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(model.blockerEnabled[shard] == true ? Color.accentColor : Color.secondary)
                }
            }
            if model.enabledBlockerCount < BlockerShard.allCases.count {
                SafariSettingsButton(
                    target: .contentBlockers,
                    identifiers: BlockerShard.allCases
                        .filter { model.blockerEnabled[$0] != true }
                        .map(AppGroup.contentBlockerIdentifier)
                )
            }
        } footer: {
            if model.enabledBlockerCount < BlockerShard.allCases.count {
                Text("Turn on every \"Sieve\" blocker in Settings → Apps → Safari → Extensions. Safari limits each blocker to 150,000 rules, so Sieve splits its filters across five.")
            }
        }
    }

    private var advancedSection: some View {
        Section {
            HStack(spacing: 14) {
                StatusIcon(active: true, symbol: "wand.and.stars")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Advanced protection").font(.headline)
                    Text("\(model.build?.advancedRuleCount ?? 0) scriptlet & cosmetic rules")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if !model.advancedProtectionConfigured {
                SafariSettingsButton(target: .advanced, identifiers: [AppGroup.webExtensionIdentifier])
            }
        } footer: {
            if model.advancedProtectionConfigured {
                if #available(iOS 18, *) {
                    Text("To review website access, go to Settings → Apps → Safari → Extensions.")
                } else {
                    Text("To review website access, go to Settings → Safari → Extensions.")
                }
                Text("Sieve Advanced runs rules such as YouTube ad scriptlets. Use the Safari toolbar to turn Sieve off for a site.")
            } else {
                Text("Enable \"Sieve Advanced\" in Settings → Apps → Safari → Extensions and allow it on all websites. It runs rules that content blockers cannot express, such as YouTube ad scriptlets. Use its toolbar button to turn Sieve off for a site.")
            }
        }
    }

    private var rulesSection: some View {
        Section("Rules") {
            if let build = model.build {
                ForEach(BlockerShard.allCases, id: \.self) { shard in
                    LabeledContent(shard.displayName, value: (build.ruleCounts[shard.rawValue] ?? 0).formatted())
                }
                LabeledContent("DNS domains", value: build.dnsDomainCount.formatted())
                LabeledContent("Unsupported (skipped)", value: build.unsupportedCount.formatted())
                if build.truncatedCount > 0 {
                    LabeledContent("Over Safari's limit (skipped)", value: build.truncatedCount.formatted())
                }
                LabeledContent("Last updated", value: build.date.formatted(date: .abbreviated, time: .shortened))
            } else {
                Text("Filters have not been downloaded yet.").foregroundStyle(.secondary)
            }
        }
    }
}

private struct StatusIcon: View {
    let active: Bool
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.title2)
            .frame(width: 44, height: 44)
            .foregroundStyle(active ? Color.white : Color.secondary)
            .background(active ? Color.accentColor : Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Observes the tunnel controller directly so status changes re-render this section.
private struct DNSSection: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var tunnel: TunnelController

    var body: some View {
        Section {
            if let error = model.dnsError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.footnote)
            }
            Toggle(isOn: Binding(
                get: { model.settings.dnsEnabled },
                set: { on in Task { await model.setDNSEnabled(on) } }
            )) {
                HStack(spacing: 14) {
                    StatusIcon(active: tunnel.isRunning, symbol: "network.badge.shield.half.filled")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("DNS protection").font(.headline)
                        Text(tunnel.statusText).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            if model.settings.dnsEnabled {
                Picker("Upstream resolver", selection: Binding(
                    get: { model.settings.dnsUpstream },
                    set: { model.setDNSUpstream($0) }  // saved, or left as it was
                )) {
                    ForEach(DNSUpstream.allCases) { Text($0.displayName).tag($0) }
                }
                LabeledContent("Queries", value: model.dnsStats.queries.formatted())
                LabeledContent("Blocked", value: model.dnsStats.blocked.formatted())
                Button("Reset statistics", role: .destructive) { model.resetDNSStats() }
            }
        } footer: {
            Text("Blocks ad and tracker domains in all apps using a local VPN that only handles DNS. Nothing leaves your device except encrypted DNS queries to the resolver you choose. Domain-level only: it cannot remove ads served from the same domain as content.")
        }
    }
}
