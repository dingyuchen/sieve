import FilterKit
import Foundation
import NetworkExtension
import SieveShared

/// System-wide DNS filtering ("split tunnel" mode, like AdGuard's default).
///
/// Only DNS enters the tunnel: the device is told to use a virtual resolver at
/// 198.18.0.2, and that single address is the tunnel's only route. All other
/// traffic keeps flowing over the normal interfaces, untouched.
///
///   app ──DNS──▶ utun (198.18.0.2:53) ──▶ PacketTunnelProvider
///                                          ├─ blocked → synthesize 0.0.0.0 / ::
///                                          └─ allowed → DNS-over-HTTPS upstream
final class PacketTunnelProvider: NEPacketTunnelProvider {
    static let tunnelAddress = "198.18.0.1"
    static let dnsAddress = "198.18.0.2"

    private let queue = DispatchQueue(label: "sieve.tunnel")
    private var transport: DoHTransport!
    private var handler: DNSPacketHandler!
    /// Which dns.bin file is loaded (file number + modification date), so a replacement whose
    /// change notification was missed (e.g. the app was killed first) is still picked up.
    private var loadedBlocklistIdentity: String?
    private var isRunning = false
    private var observations: [DarwinNotification.Observation] = []
    private var statsTimer: DispatchSourceTimer?
    private var pendingQueries = 0
    private var pendingBlocked = 0

    override func startTunnel(options: [String: NSObject]?) async throws {
        queue.sync {
            // Subscribe before reading settings so a concurrent change triggers a reload.
            observations = [
                DarwinNotification.dnsBlocklistChanged.observe { [weak self] in self?.queue.async {
                    guard let self, self.isRunning else { return }
                    self.reloadBlocklist()
                } },
                DarwinNotification.settingsChanged.observe { [weak self] in self?.queue.async { self?.reloadSettings() } },
            ]
            let saved = try? SettingsStore().load()
            // A restart can reuse the last settings if the store is temporarily unavailable.
            let upstream = saved?.dnsUpstream.url ?? transport?.upstream ?? DNSUpstream.cloudflare.url
            let blocklist = handler?.blocklist ?? .empty
            let allowlist = saved?.allowlistSet ?? handler?.allowlist ?? []
            transport?.invalidateAndCancel()
            transport = DoHTransport(upstream: upstream)
            transport.warmConnection()
            handler = DNSPacketHandler(queue: queue, blocklist: blocklist, allowlist: allowlist,
                                       transport: transport) { name, error in
                NSLog("Sieve DNS: upstream failed for \(name): \(error?.localizedDescription ?? "bad response")")
            }
            isRunning = true
            reloadBlocklistIfReplaced()
        }

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: [Self.tunnelAddress], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: Self.dnsAddress, subnetMask: "255.255.255.255")]
        settings.ipv4Settings = ipv4
        let dns = NEDNSSettings(servers: [Self.dnsAddress])
        dns.matchDomains = [""]  // route every DNS query to our resolver
        settings.dnsSettings = dns
        settings.mtu = 1500
        try await setTunnelNetworkSettings(settings)

        startStatsTimer()
        readPackets()
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        statsTimer?.cancel()
        queue.sync {
            isRunning = false
            observations = []
            flushStats()
            transport?.invalidateAndCancel()
        }
    }

    // MARK: Configuration

    /// Loads the memory-mapped dns.bin.
    private func reloadBlocklist() {
        let identity = Self.fileIdentity(SharedPaths.current.dnsBlocklist)
        do {
            handler.blocklist = try DNSBlocklist(contentsOf: SharedPaths.current.dnsBlocklist)
            loadedBlocklistIdentity = identity  // only once loaded: a failed load is retried
            NSLog("Sieve DNS: loaded \(handler.blocklist.blockedCount) blocked domains")
        } catch {
            NSLog("Sieve DNS: no blocklist (\(error)), forwarding everything")
            handler.blocklist = .empty
            loadedBlocklistIdentity = nil
        }
    }

    private func reloadSettings() {
        // Exemptions live only in settings (not in dns.bin), so a failed read must not drop
        // them: keep the last settings read successfully.
        guard isRunning, let settings = try? SettingsStore().load() else { return }
        handler.allowlist = settings.allowlistSet
        if transport.upstream != settings.dnsUpstream.url {
            transport.upstream = settings.dnsUpstream.url
            handler.clearCache()
            transport.warmConnection()
        }
        // Also pick up replacements whose change notification was missed.
        reloadBlocklistIfReplaced()
    }

    private func reloadBlocklistIfReplaced() {
        let current = Self.fileIdentity(SharedPaths.current.dnsBlocklist)
        if current == nil || current != loadedBlocklistIdentity { reloadBlocklist() }
    }

    private static func fileIdentity(_ url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attributes[.systemFileNumber] as? NSNumber else { return nil }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(number):\(modified)"
    }

    // MARK: Packet loop

    private func readPackets() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            self.queue.async {
                for packet in packets { self.handle(packet) }
            }
            self.readPackets()
        }
    }

    private func handle(_ data: Data) {
        let outcome = handler.handle(data) { [weak self] reply, family in
            let protocolFamily = family == .ipv4 ? AF_INET : AF_INET6
            self?.packetFlow.writePackets([reply], withProtocols: [NSNumber(value: protocolFamily)])
        }
        if outcome != .ignored { pendingQueries += 1 }
        if outcome == .blocked { pendingBlocked += 1 }
    }

    // MARK: Stats

    private func startStatsTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in self?.flushStats() }
        timer.resume()
        statsTimer = timer
    }

    private func flushStats() {
        guard pendingQueries > 0 else { return }
        DNSStats.add(queries: pendingQueries, blocked: pendingBlocked)
        pendingQueries = 0
        pendingBlocked = 0
    }
}
