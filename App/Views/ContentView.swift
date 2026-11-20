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

/// Shows progress / errors from the update flow at the bottom of a screen.
struct UpdateStatusBar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let progress = model.progress {
            HStack(spacing: 10) {
                ProgressView()
                Text(progress).font(.footnote)
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 16)
            .background(.thinMaterial, in: Capsule())
            .padding(.bottom, 8)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
