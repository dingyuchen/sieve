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
    /// Slow one-off work (a legacy dns.bin rebuild) runs here, not on the queue answering DNS.
    private let maintenance = DispatchQueue(label: "sieve.tunnel.maintenance", qos: .utility)
    private var blocklist = DNSBlocklist.empty
    /// Which dns.bin file is loaded (file number + modification date), so a replacement whose
    /// change notification was missed (e.g. the app was killed first) is still picked up.
    private var loadedBlocklistIdentity: String?
    private var allowlist = Set<String>()
    private var upstream = DNSUpstream.cloudflare.url
    private var session: URLSession!
    private var observations: [DarwinNotification.Observation] = []
    private var statsTimer: DispatchSourceTimer?
    private var pendingQueries = 0
    private var pendingBlocked = 0

    override func startTunnel(options: [String: NSObject]?) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)

        // Subscribe first, then read: a change made in between is either in the read or
        // triggers a reload (exemptions live only in settings, so none may be missed).
        observations = [
            DarwinNotification.dnsBlocklistChanged.observe { [weak self] in self?.queue.async { self?.reloadBlocklist() } },
            DarwinNotification.settingsChanged.observe { [weak self] in self?.queue.async { self?.reloadSettings() } },
        ]
        queue.sync {
            reloadSettings()            // migrates a legacy dns.bin if settings are readable
            reloadBlocklistIfReplaced() // loads it in any case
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
        queue.sync { flushStats() }
        observations = []
        session?.invalidateAndCancel()
    }

    // MARK: Configuration

    /// Loads dns.bin (cheap: memory-mapped). Never builds; see `reloadSettings`.
    private func reloadBlocklist() {
        let identity = Self.fileIdentity(SharedPaths.current.dnsBlocklist)
        do {
            blocklist = try DNSBlocklist(contentsOf: SharedPaths.current.dnsBlocklist)
            loadedBlocklistIdentity = identity  // only once loaded: a failed load is retried
            NSLog("Sieve DNS: loaded \(blocklist.blockedCount) blocked domains")
        } catch {
            NSLog("Sieve DNS: no blocklist (\(error)), forwarding everything")
            blocklist = .empty
            loadedBlocklistIdentity = nil
        }
    }

    private func reloadSettings() {
        // Exemptions live only in settings (not in dns.bin), so a failed read must not drop
        // them: keep the last settings read successfully.
        guard let settings = try? SettingsStore().loadStrict() else { return }
        allowlist = settings.allowlistSet
        upstream = settings.dnsUpstream.url
        // A dns.bin from before v2 has the user's exemptions baked in, so a site removed from
        // the allowlist (e.g. in the Safari popup, before Sieve was opened after updating)
        // would stay exempt. Rebuild it from the cached lists, as the app would: one attempt
        // per settings event, and only while it's owed (the format is in the file's header).
        // While a conversion is pending the app publishes the new format itself, so don't build
        // it twice here (on the queue that answers DNS); the app migrates if that conversion fails.
        let updater = FilterUpdater()
        if updater.dnsMigrationNeeded, !updater.conversionPending {
            // Off the packet queue; publishing posts dnsBlocklistChanged, which reloads it.
            maintenance.async {
                try? FilterUpdater().migrateDNSBlocklistIfNeeded(settings: settings, deferToConversion: true)
            }
        }
        // Settings changes come with every conversion's summary, so this also catches a
        // replaced dns.bin whose own notification never came.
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
        guard let packet = UDPPacket([UInt8](data)), packet.destinationPort == 53,
              let query = DNSQuery(packet.payload) else { return }
        pendingQueries += 1

        if shouldBlock(query.name) {
            pendingBlocked += 1
            write(packet.reply(with: query.blockedResponse(original: packet.payload)))
            return
        }
        forward(packet, query: query)
    }

    private func shouldBlock(_ name: String) -> Bool {
        guard blocklist.blockedCount > 0 else { return false }
        if !allowlist.isEmpty, Domain.suffixes(of: name).contains(where: { allowlist.contains(String($0)) }) {
            return false
        }
        return blocklist.isBlocked(name)
    }

    /// RFC 8484 DNS-over-HTTPS (POST, application/dns-message).
    private func forward(_ packet: UDPPacket, query: DNSQuery) {
        var request = URLRequest(url: upstream)
        request.httpMethod = "POST"
        request.setValue("application/dns-message", forHTTPHeaderField: "Content-Type")
        request.setValue("application/dns-message", forHTTPHeaderField: "Accept")
        request.httpBody = Data(packet.payload)
        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            self.queue.async {
                let ok = (response as? HTTPURLResponse)?.statusCode == 200
                if let data, ok, data.count >= 12 {
                    self.write(packet.reply(with: [UInt8](data)))
                } else {
                    NSLog("Sieve DNS: upstream failed for \(query.name): \(error?.localizedDescription ?? "bad response")")
                    self.write(packet.reply(with: query.serverFailure(original: packet.payload)))
                }
            }
        }.resume()
    }

    private func write(_ packet: UDPPacket) {
        let family = packet.family == .ipv4 ? AF_INET : AF_INET6
        packetFlow.writePackets([Data(packet.serialize())], withProtocols: [NSNumber(value: family)])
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
