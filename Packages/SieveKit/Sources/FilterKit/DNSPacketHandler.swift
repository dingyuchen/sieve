import Foundation

public protocol DNSTransport {
    /// Completes once, inline or asynchronously. A nil response indicates failure.
    func send(_ query: Data, completion: @escaping (Data?, Error?) -> Void)
}

/// Parses, filters and replies to DNS packets on the supplied serial queue.
public final class DNSPacketHandler {
    public enum Outcome: Equatable { case ignored, blocked, forwarded }

    public var blocklist: DNSBlocklist
    public var allowlist: Set<String>

    private let transport: DNSTransport
    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<Bool>()
    private let upstreamFailed: (String, Error?) -> Void

    public init(queue: DispatchQueue, blocklist: DNSBlocklist = .empty, allowlist: Set<String> = [],
                transport: DNSTransport, upstreamFailed: @escaping (String, Error?) -> Void = { _, _ in }) {
        self.queue = queue
        self.blocklist = blocklist
        self.allowlist = allowlist
        self.transport = transport
        self.upstreamFailed = upstreamFailed
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit {
        queue.setSpecific(key: queueKey, value: nil)
    }

    /// Call on the handler's queue. Replies are serialized on that same queue.
    @discardableResult
    public func handle(_ data: Data, reply: @escaping (Data, UDPPacket.Family) -> Void) -> Outcome {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let packet = UDPPacket([UInt8](data)), packet.destinationPort == 53,
              let query = DNSQuery(packet.payload) else { return .ignored }

        func write(_ payload: [UInt8]) {
            reply(Data(packet.reply(with: payload).serialize()), packet.family)
        }

        if shouldBlock(query.name) {
            write(query.blockedResponse(original: packet.payload))
            return .blocked
        }

        transport.send(Data(packet.payload)) { [weak self] data, error in
            guard let self else { return }
            if DispatchQueue.getSpecific(key: self.queueKey) == true {
                self.finishForward(data, error: error, packet: packet, query: query, write: write)
            } else {
                self.queue.async {
                    self.finishForward(data, error: error, packet: packet, query: query, write: write)
                }
            }
        }
        return .forwarded
    }

    private func shouldBlock(_ name: String) -> Bool {
        guard blocklist.blockedCount > 0 else { return false }
        if !allowlist.isEmpty, Domain.suffixes(of: name).contains(where: { allowlist.contains(String($0)) }) {
            return false
        }
        return blocklist.isBlocked(name)
    }

    private func finishForward(_ data: Data?, error: Error?, packet: UDPPacket, query: DNSQuery,
                               write: ([UInt8]) -> Void) {
        if let data, data.count >= 12 {
            write([UInt8](data))
        } else {
            upstreamFailed(query.name, error)
            write(query.serverFailure(original: packet.payload))
        }
    }
}

/// RFC 8484 DNS-over-HTTPS using POST and application/dns-message.
public final class DoHTransport: DNSTransport {
    /// Update on the same serial queue that calls send.
    public var upstream: URL
    private let session: URLSession

    public init(upstream: URL) {
        self.upstream = upstream
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    public func invalidateAndCancel() {
        session.invalidateAndCancel()
    }

    public func send(_ query: Data, completion: @escaping (Data?, Error?) -> Void) {
        var request = URLRequest(url: upstream)
        request.httpMethod = "POST"
        request.setValue("application/dns-message", forHTTPHeaderField: "Content-Type")
        request.setValue("application/dns-message", forHTTPHeaderField: "Accept")
        request.httpBody = query
        session.dataTask(with: request) { data, response, error in
            let ok = (response as? HTTPURLResponse)?.statusCode == 200
            completion(ok ? data : nil, error)
        }.resume()
    }
}
