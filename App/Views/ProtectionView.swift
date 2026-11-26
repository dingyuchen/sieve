import SieveShared
import SwiftUI

struct ProtectionView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationStack {
            List {
                DNSSection(tunnel: model.tunnel)
                filterStatusSection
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
    }

    // MARK: Sections

    @ViewBuilder
    private var statusSection: some View {
        if model.settingsIssue != nil || model.buildError != nil {
            Section {
                if let issue = model.settingsIssue {
                    statusLabel(settingsMessage(for: issue))
                }
                if let error = model.buildError {
                    statusLabel("DNS blocklist build failed: \(error)")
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

    private var filterStatusSection: some View {
        Section("Filter lists") {
            if let build = model.build {
                LabeledContent("DNS domains", value: build.dnsDomainCount.formatted())
                    .accessibilityIdentifier("dns-domain-count")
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
            Text("For Safari ad blocking, use uBlock Origin Lite.")
        }
    }
}
