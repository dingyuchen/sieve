import Foundation
import NetworkExtension
import SieveShared

/// Installs and controls the packet tunnel VPN configuration used for DNS filtering.
@MainActor
final class TunnelController: ObservableObject {
    @Published private(set) var status: NEVPNStatus = .invalid
    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?

    #if DEBUG && targetEnvironment(simulator)
    private let simulatesPermissionRetry = ProcessInfo.processInfo.arguments.contains("--simulate-dns-permission-retry")
    private var didDenyPermission = false
    #endif

    var isRunning: Bool { status == .connected || status == .connecting || status == .reasserting }

    var statusText: String {
        switch status {
        case .connected: return "Active"
        case .connecting: return "Connecting…"
        case .disconnecting: return "Stopping…"
        case .reasserting: return "Reconnecting…"
        case .disconnected: return "Off"
        case .invalid: return "Not installed"
        @unknown default: return "Unknown"
        }
    }

    func load() async {
        #if DEBUG && targetEnvironment(simulator)
        if simulatesPermissionRetry { return }
        #endif
        let managers = (try? await NETunnelProviderManager.loadAllFromPreferences()) ?? []
        manager = managers.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == AppGroup.packetTunnelIdentifier }
        observe()
        status = manager?.connection.status ?? .invalid
    }

    func setEnabled(_ enabled: Bool) async throws {
        #if DEBUG && targetEnvironment(simulator)
        if simulatesPermissionRetry {
            if enabled && !didDenyPermission {
                didDenyPermission = true
                throw NEVPNError(.configurationReadWriteFailed, userInfo: [
                    NSLocalizedDescriptionKey: "VPN permission was not granted."
                ])
            }
            status = enabled ? .connected : .disconnected
            return
        }
        #endif
        if enabled {
            let manager = self.manager ?? NETunnelProviderManager()
            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = AppGroup.packetTunnelIdentifier
            proto.serverAddress = "On-device DNS filter"
            manager.protocolConfiguration = proto
            manager.localizedDescription = "Sieve DNS Protection"
            manager.isEnabled = true
            // Reconnect automatically after reboots / network changes.
            let connect = NEOnDemandRuleConnect()
            connect.interfaceTypeMatch = .any
            manager.onDemandRules = [connect]
            manager.isOnDemandEnabled = true
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()  // required before the first start
            try manager.connection.startVPNTunnel()
            self.manager = manager
            observe()
        } else if let manager {
            manager.isOnDemandEnabled = false
            try await manager.saveToPreferences()
            manager.connection.stopVPNTunnel()
        }
        status = manager?.connection.status ?? .invalid
    }

    private func observe() {
        guard statusObserver == nil, let connection = manager?.connection else { return }
        statusObserver = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: connection, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.status = connection.status }
        }
    }
}
