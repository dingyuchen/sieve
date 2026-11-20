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
    private var blocklist = DNSBlocklist.empty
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

        queue.sync {
            reloadBlocklist()
            reloadSettings()
        }
        observations = [
            DarwinNotification.dnsBlocklistChanged.observe { [weak self] in self?.queue.async { self?.reloadBlocklist() } },
            DarwinNotification.settingsChanged.observe { [weak self] in self?.queue.async { self?.reloadSettings() } },
        ]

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

    private func reloadBlocklist() {
        do {
            blocklist = try DNSBlocklist(contentsOf: SharedPaths.current.dnsBlocklist)
            NSLog("Sieve DNS: loaded \(blocklist.blockedCount) blocked domains")
        } catch {
            NSLog("Sieve DNS: no blocklist (\(error)), forwarding everything")
            blocklist = .empty
        }
    }

    private func reloadSettings() {
        let settings = SettingsStore().load()
        allowlist = settings.allowlistSet
        upstream = settings.dnsUpstream.url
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
