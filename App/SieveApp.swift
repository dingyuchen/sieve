import BackgroundTasks
import SieveShared
import SwiftUI

@main
struct SieveApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    static var refreshTaskIdentifier: String { "\(AppGroup.appBundleIdentifier).refresh" }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .task {
                    await model.refreshStatus()
                    if model.needsInitialUpdate { await model.updateFilters(download: true) }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: Task { await model.refreshStatus() }
            case .background: Self.scheduleRefresh()
            default: break
            }
        }
        // Daily filter updates without a server: iOS wakes the app, which downloads
        // lists straight from their publishers and converts them on device.
        .backgroundTask(.appRefresh(Self.refreshTaskIdentifier)) {
            Self.scheduleRefresh()
            await model.updateFilters(download: true)
        }
    }

    static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 24 * 60 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
