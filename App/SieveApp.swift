import BackgroundTasks
import SieveShared
import SwiftUI

@main
struct SieveApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    static let testsManualFilterUpdate: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--test-manual-filter-update")
        #else
        false
        #endif
    }()

    static var refreshTaskIdentifier: String { "\(AppGroup.appBundleIdentifier).refresh" }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .task { await refreshOnActivation() }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: Task { await refreshOnActivation() }
            case .background: Self.scheduleRefresh()
            default: break
            }
        }
        // Daily filter updates without a server: iOS wakes the app, which downloads
        // lists straight from their publishers and converts them on device.
        .backgroundTask(.appRefresh(Self.refreshTaskIdentifier)) {
            guard !Self.testsManualFilterUpdate else { return }
            Self.scheduleRefresh()
            await model.sync(forceDownload: true)
        }
    }

    private func refreshOnActivation() async {
        if Self.testsManualFilterUpdate {
            await model.refreshStatus()
        } else {
            await model.becameActive()
        }
    }

    static func scheduleRefresh() {
        guard !testsManualFilterUpdate else { return }
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 24 * 60 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
