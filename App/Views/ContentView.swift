import SieveShared
import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            ProtectionView()
                .tabItem { Label("Protection", systemImage: "shield.lefthalf.filled") }
            FiltersView()
                .tabItem { Label("Filters", systemImage: "line.3.horizontal.decrease.circle") }
            UserRulesView()
                .tabItem { Label("My Rules", systemImage: "text.badge.plus") }
            AllowlistView()
                .tabItem { Label("Allowlist", systemImage: "checkmark.shield") }
        }
        .tint(Color("AccentColor"))
    }
}

/// Shows sync progress at the bottom of a screen.
struct UpdateStatusBar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let progress = model.progress
        if progress.phase != .idle {
            HStack(spacing: 10) {
                if progress.total > 0 {
                    ProgressView(value: Double(progress.completed), total: Double(progress.total))
                } else {
                    ProgressView()
                }
                Text(message(for: progress)).font(.footnote)
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 16)
            .background(.thinMaterial, in: Capsule())
            .padding(.bottom, 8)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func message(for progress: SyncEngine.Progress) -> String {
        switch progress.phase {
        case .idle: return ""
        case .downloading: return "Downloading filter lists…"
        case .building: return "Converting rules…"
        case .reloading:
            let current = min(progress.completed + 1, progress.total)
            return "Updating Safari (\(current)/\(progress.total))…"
        }
    }
}
