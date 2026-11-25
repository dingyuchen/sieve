import FilterKit
import SafariServices
import SieveShared
import SwiftUI
import UIKit

struct ProtectionView: View {
    @EnvironmentObject private var model: AppModel
    @State private var safariSettingsRequest: UUID?
    @State private var showsSafariSettingsInstructions = false

    var body: some View {
        NavigationStack {
            List {
                safariSection
                advancedSection
                DNSSection(tunnel: model.tunnel)
                rulesSection
                if let error = model.lastError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle("Sieve")
            .refreshable { await model.updateFilters(download: true) }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await model.updateFilters(download: true) }
                    } label: {
                        Label("Update filters", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isUpdating)
                }
            }
            .safeAreaInset(edge: .bottom) { UpdateStatusBar() }
            .animation(.default, value: model.progress)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            // Once Sieve leaves the foreground, a late completion belongs to the previous visit.
            safariSettingsRequest = nil
            showsSafariSettingsInstructions = false
        }
        .task(id: safariSettingsRequest) {
            guard let request = safariSettingsRequest else { return }
            // SafariServices can leave the completion handler pending indefinitely.
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            finishOpeningSafariSettings(request, opened: false)
        }
        .alert("Safari Extension Settings", isPresented: $showsSafariSettingsInstructions) {
            Button("OK", role: .cancel) {}
        } message: {
            if #available(iOS 18, *) {
                Text("Open Settings → Apps → Safari → Extensions to manage Sieve’s extensions.")
            } else {
                Text("Open Settings → Safari → Extensions to manage Sieve’s extensions.")
            }
        }
    }

    // MARK: Sections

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
                openSafariExtensionsButton(identifiers: BlockerShard.allCases
                    .filter { model.blockerEnabled[$0] != true }
                    .map(AppGroup.contentBlockerIdentifier))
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
                    Text("\(model.settings.lastConversion?.advancedRuleCount ?? 0) scriptlet & cosmetic rules")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if !model.advancedProtectionConfigured {
                openSafariExtensionsButton(identifiers: [AppGroup.webExtensionIdentifier])
                    .accessibilityIdentifier("advanced-safari-extension-settings")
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
            if let summary = model.settings.lastConversion {
                ForEach(BlockerShard.allCases, id: \.self) { shard in
                    LabeledContent(shard.displayName, value: (summary.ruleCounts[shard.rawValue] ?? 0).formatted())
                }
                LabeledContent("DNS domains", value: summary.dnsDomainCount.formatted())
                LabeledContent("Unsupported (skipped)", value: summary.unsupportedCount.formatted())
                LabeledContent("Last updated", value: summary.date.formatted(date: .abbreviated, time: .shortened))
            } else {
                Text("Filters have not been downloaded yet.").foregroundStyle(.secondary)
            }
        }
    }

    private func openSafariExtensionsButton(identifiers: [String]) -> some View {
        Button {
            openSafariSettings(identifiers: identifiers)
        } label: {
            if #available(iOS 26.2, *) {
                Label("Open Safari Extension Settings", systemImage: "gear")
            } else {
                Label("How to Open Safari Extension Settings", systemImage: "gear")
            }
        }
        .disabled(safariSettingsRequest != nil)
    }

    private func openSafariSettings(identifiers: [String]) {
        guard UIApplication.shared.applicationState == .active, safariSettingsRequest == nil else { return }
        guard #available(iOS 26.2, *) else {
            showsSafariSettingsInstructions = true
            return
        }
        let request = UUID()
        safariSettingsRequest = request
        SFSafariSettings.openExtensionsSettings(forIdentifiers: identifiers) { error in
            finishOpeningSafariSettings(request, opened: error == nil)
        }
    }

    private func finishOpeningSafariSettings(_ request: UUID, opened: Bool) {
        guard safariSettingsRequest == request else { return }
        safariSettingsRequest = nil
        if !opened, UIApplication.shared.applicationState == .active { showsSafariSettingsInstructions = true }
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
