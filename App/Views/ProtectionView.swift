import FilterKit
import SafariServices
import SieveShared
import SwiftUI
import UIKit

struct ProtectionView: View {
    @EnvironmentObject private var model: AppModel
    @State private var safariSettingsRequest: UUID?
    @State private var showsSafariSettingsInstructions = false
    /// Set when the instructions are shown because the request budget is spent.
    @State private var directLinkAvailableAt: Date?
    /// Shared by both buttons, and kept across launches: see `SafariSettingsRequestBudget`.
    @State private var settingsRequestBudget = SafariSettingsRequestBudget.load()
    /// Redraws the buttons once the budget frees up again.
    @State private var settingsBudgetRefresh = 0
    /// The button whose request is on its way to Settings during this visit.
    @State private var settingsHandoffTarget: SafariSettingsTarget?
    /// The button whose request handed off to Settings during the previous visit.
    @State private var settingsReturnTarget: SafariSettingsTarget?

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
            settingsReturnTarget = settingsHandoffTarget
            settingsHandoffTarget = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            var budget = settingsRequestBudget
            budget.prune()
            if budget != settingsRequestBudget {
                settingsRequestBudget = budget
                budget.save()
            }
            settingsBudgetRefresh += 1
        }
        .task(id: settingsBudgetRefresh) {
            guard let available = settingsRequestBudget.nextAvailable() else { return }
            try? await Task.sleep(for: .seconds(max(0, available.timeIntervalSinceNow) + 0.5))
            guard !Task.isCancelled else { return }
            settingsBudgetRefresh += 1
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
            if let available = directLinkAvailableAt {
                Text("iOS limits how often apps can open Safari’s extension settings. Open \(Self.manualPath) to manage Sieve’s extensions, or use the button again after \(available.formatted(date: .omitted, time: .standard)).")
            } else {
                Text("Open \(Self.manualPath) to manage Sieve’s extensions.")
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
                openSafariExtensionsButton(target: .contentBlockers, identifiers: BlockerShard.allCases
                    .filter { model.blockerEnabled[$0] != true }
                    .map(AppGroup.contentBlockerIdentifier))
                safariSettingsNote(for: .contentBlockers)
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
                openSafariExtensionsButton(target: .advanced, identifiers: [AppGroup.webExtensionIdentifier])
                    .accessibilityIdentifier("advanced-safari-extension-settings")
                safariSettingsNote(for: .advanced)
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
                if let count = summary.truncatedCount, count > 0 {
                    LabeledContent("Over Safari's limit (skipped)", value: count.formatted())
                }
                LabeledContent("Last updated", value: summary.date.formatted(date: .abbreviated, time: .shortened))
            } else {
                Text("Filters have not been downloaded yet.").foregroundStyle(.secondary)
            }
        }
    }

    private static var manualPath: String {
        if #available(iOS 18, *) { return "Settings → Apps → Safari → Extensions" }
        return "Settings → Safari → Extensions"
    }

    private func openSafariExtensionsButton(target: SafariSettingsTarget, identifiers: [String]) -> some View {
        Button {
            openSafariSettings(target: target, identifiers: identifiers)
        } label: {
            if #available(iOS 26.2, *) {
                Label("Open Safari Extension Settings", systemImage: "gear")
            } else {
                Label("How to Open Safari Extension Settings", systemImage: "gear")
            }
        }
        .disabled(safariSettingsRequest != nil)
    }

    /// Under a settings button: when the direct link is available again once the budget is
    /// spent, or after returning from Settings, that another tap is possible. Sieve can't tell
    /// which page Settings showed, so the person decides whether to tap again.
    @ViewBuilder
    private func safariSettingsNote(for target: SafariSettingsTarget) -> some View {
        if #available(iOS 26.2, *), let available = settingsRequestBudget.nextAvailable() {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let seconds = max(1, Int(available.timeIntervalSince(context.date).rounded(.up)))
                Text("iOS limits how often Sieve can open these settings. The button opens them directly again in \(seconds) s. Until then, go to \(Self.manualPath).")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("safari-settings-limit-note")
        } else if settingsReturnTarget == target, safariSettingsRequest == nil {
            Text("If Settings didn’t show Sieve’s extensions, tap the button again.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("safari-settings-retry-hint")
        }
    }

    private func openSafariSettings(target: SafariSettingsTarget, identifiers: [String]) {
        guard UIApplication.shared.applicationState == .active, safariSettingsRequest == nil else { return }
        directLinkAvailableAt = nil
        guard #available(iOS 26.2, *) else {
            showsSafariSettingsInstructions = true
            return
        }
        // Count the request before sending it: iOS counts it whatever the outcome.
        var budget = settingsRequestBudget
        guard budget.spend() else {
            directLinkAvailableAt = budget.nextAvailable()
            showsSafariSettingsInstructions = true
            return
        }
        budget.save()
        settingsRequestBudget = budget
        settingsBudgetRefresh += 1
        settingsReturnTarget = nil
        settingsHandoffTarget = target
        let request = UUID()
        safariSettingsRequest = request
        SFSafariSettings.openExtensionsSettings(forIdentifiers: identifiers) { error in
            finishOpeningSafariSettings(request, opened: error == nil)
        }
    }

    private func finishOpeningSafariSettings(_ request: UUID, opened: Bool) {
        guard safariSettingsRequest == request else { return }
        safariSettingsRequest = nil
        if !opened {
            settingsHandoffTarget = nil
            if UIApplication.shared.applicationState == .active { showsSafariSettingsInstructions = true }
        }
    }
}

private enum SafariSettingsTarget {
    case contentBlockers, advanced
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
