import SafariServices
import SieveShared
import SwiftUI
import UIKit

@MainActor
final class SafariSettingsLauncher: ObservableObject {
    @Published fileprivate(set) var safariSettingsRequest: UUID?
    @Published fileprivate var showsSafariSettingsInstructions = false
    /// Set when the instructions are shown because the request budget is spent.
    @Published fileprivate(set) var directLinkAvailableAt: Date?
    /// Shared by both buttons, and kept across launches: see `SafariSettingsRequestBudget`.
    @Published fileprivate(set) var settingsRequestBudget = SafariSettingsRequestBudget.load()
    /// Redraws the buttons once the budget frees up again.
    @Published fileprivate var settingsBudgetRefresh = 0
    /// The button whose request is on its way to Settings during this visit.
    private var settingsHandoffTarget: SafariSettingsTarget?
    /// The button whose request handed off to Settings during the previous visit.
    @Published fileprivate(set) var settingsReturnTarget: SafariSettingsTarget?

    fileprivate static var manualPath: String {
        if #available(iOS 18, *) { return "Settings → Apps → Safari → Extensions" }
        return "Settings → Safari → Extensions"
    }

    fileprivate func willResignActive() {
        // Once Sieve leaves the foreground, a late completion belongs to the previous visit.
        safariSettingsRequest = nil
        showsSafariSettingsInstructions = false
        settingsReturnTarget = settingsHandoffTarget
        settingsHandoffTarget = nil
    }

    fileprivate func significantTimeDidChange() {
        var budget = settingsRequestBudget
        budget.prune()
        if budget != settingsRequestBudget {
            settingsRequestBudget = budget
            budget.save()
        }
        settingsBudgetRefresh += 1
    }

    fileprivate func openSafariSettings(target: SafariSettingsTarget, identifiers: [String]) {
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
        SFSafariSettings.openExtensionsSettings(forIdentifiers: identifiers) { [weak self] error in
            // SafariServices doesn't promise to call this on the main thread.
            let opened = error == nil
            Task { @MainActor in
                self?.finishOpeningSafariSettings(request, opened: opened)
            }
        }
    }

    fileprivate func finishOpeningSafariSettings(_ request: UUID, opened: Bool) {
        guard safariSettingsRequest == request else { return }
        safariSettingsRequest = nil
        if !opened {
            settingsHandoffTarget = nil
            if UIApplication.shared.applicationState == .active { showsSafariSettingsInstructions = true }
        }
    }
}

enum SafariSettingsTarget {
    case contentBlockers, advanced
}

struct SafariSettingsButton: View {
    @EnvironmentObject private var launcher: SafariSettingsLauncher
    let target: SafariSettingsTarget
    let identifiers: [String]

    var body: some View {
        if target == .advanced {
            button.accessibilityIdentifier("advanced-safari-extension-settings")
        } else {
            button
        }
        note
    }

    private var button: some View {
        Button {
            launcher.openSafariSettings(target: target, identifiers: identifiers)
        } label: {
            if #available(iOS 26.2, *) {
                Label("Open Safari Extension Settings", systemImage: "gear")
            } else {
                Label("How to Open Safari Extension Settings", systemImage: "gear")
            }
        }
        .disabled(launcher.safariSettingsRequest != nil)
    }

    /// Under a settings button: when the direct link is available again once the budget is
    /// spent, or after returning from Settings, that another tap is possible. Sieve can't tell
    /// which page Settings showed, so the person decides whether to tap again.
    @ViewBuilder
    private var note: some View {
        if #available(iOS 26.2, *), let available = launcher.settingsRequestBudget.nextAvailable() {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let seconds = max(1, Int(available.timeIntervalSince(context.date).rounded(.up)))
                Text("iOS limits how often Sieve can open these settings. The button opens them directly again in \(seconds) s. Until then, go to \(SafariSettingsLauncher.manualPath).")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("safari-settings-limit-note")
        } else if launcher.settingsReturnTarget == target, launcher.safariSettingsRequest == nil {
            Text("If Settings didn’t show Sieve’s extensions, tap the button again.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("safari-settings-retry-hint")
        }
    }
}

private struct SafariSettingsLauncherModifier: ViewModifier {
    @ObservedObject var launcher: SafariSettingsLauncher

    func body(content: Content) -> some View {
        content
            .environmentObject(launcher)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                launcher.willResignActive()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                launcher.significantTimeDidChange()
            }
            .task(id: launcher.settingsBudgetRefresh) {
                guard let available = launcher.settingsRequestBudget.nextAvailable() else { return }
                try? await Task.sleep(for: .seconds(max(0, available.timeIntervalSinceNow) + 0.5))
                guard !Task.isCancelled else { return }
                launcher.settingsBudgetRefresh += 1
            }
            .task(id: launcher.safariSettingsRequest) {
                guard let request = launcher.safariSettingsRequest else { return }
                // SafariServices can leave the completion handler pending indefinitely.
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                launcher.finishOpeningSafariSettings(request, opened: false)
            }
            .alert("Safari Extension Settings", isPresented: $launcher.showsSafariSettingsInstructions) {
                Button("OK", role: .cancel) {}
            } message: {
                if let available = launcher.directLinkAvailableAt {
                    Text("iOS limits how often apps can open Safari’s extension settings. Open \(SafariSettingsLauncher.manualPath) to manage Sieve’s extensions, or use the button again after \(available.formatted(date: .omitted, time: .standard)).")
                } else {
                    Text("Open \(SafariSettingsLauncher.manualPath) to manage Sieve’s extensions.")
                }
            }
    }
}

extension View {
    func safariSettingsLauncher(_ launcher: SafariSettingsLauncher) -> some View {
        modifier(SafariSettingsLauncherModifier(launcher: launcher))
    }
}
