import Foundation

public protocol DNSTransport {
    /// Completes once, inline or asynchronously. A nil response indicates failure.
    func send(_ query: Data, completion: @escaping (Data?, Error?) -> Void)
}

/// Parses, filters and replies to DNS packets on the supplied serial queue.
public final class DNSPacketHandler {
    public enum Outcome: Equatable { case ignored, blocked, forwarded }

    public var blocklist: DNSBlocklist
    public var allowlist: Set<String> {
        didSet { allowlistIndex = AllowlistIndex(allowlist) }
    }

    private struct AllowlistIndex {
        let hashes: Set<UInt64>
        let lengths: UInt64

        init(_ domains: Set<String>) {
            var hashes = Set<UInt64>()
            var lengths: UInt64 = 0
            for domain in domains {
                // Set<String> matches canonically equivalent spellings.
                let bytes = domain.precomposedStringWithCanonicalMapping.utf8
                lengths |= 1 << (bytes.count & 63)
                hashes.insert(fnv1a64(bytes))
            }
            self.hashes = hashes
            self.lengths = lengths
        }
    }

    private var allowlistIndex: AllowlistIndex

    private let transport: DNSTransport
    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<Bool>()
    private let upstreamFailed: (String, Error?) -> Void

    public init(queue: DispatchQueue, blocklist: DNSBlocklist = .empty, allowlist: Set<String> = [],
                transport: DNSTransport, upstreamFailed: @escaping (String, Error?) -> Void = { _, _ in }) {
        self.queue = queue
        self.blocklist = blocklist
        self.allowlist = allowlist
        self.allowlistIndex = AllowlistIndex(allowlist)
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
        return data.withUnsafeBytes { bytes in
            guard let packet = UDPWirePacket(bytes), bytes.uint16BE(at: packet.udpStart + 2) == 53 else {
                return .ignored
            }

            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: DNSWireQuestion.scratchCapacity) { scratch in
                guard let question = DNSWireQuestion(bytes, payload: packet.payloadRange, scratch: scratch) else {
                    return .ignored
                }

                if blocklist.blockedCount > 0 {
                    let blocked: Bool
                    if let length = question.nameLength {
                        blocked = shouldBlock(scratch, nameLength: length, labelCount: question.labelCount)
                    } else {
                        guard let query = DNSQuery(Array(bytes[packet.payloadRange])) else { return .ignored }
                        blocked = shouldBlock(query.name)
                    }
                    if blocked {
                        reply(question.reply(to: bytes, packet: packet, blocked: true), packet.family)
                        return .blocked
                    }
                }

                let payload = Data(bytes: bytes.baseAddress!.advanced(by: packet.payloadRange.lowerBound),
                                   count: packet.payloadRange.count)
                forward(payload, original: data, packet: packet, question: question, reply: reply)
                return .forwarded
            }
        }
    }

    private func shouldBlock(_ scratch: UnsafeMutableBufferPointer<UInt8>, nameLength: Int,
                             labelCount: Int) -> Bool {
        withUnsafeTemporaryAllocation(of: UInt64.self, capacity: DNSWireQuestion.labelCapacity) { hashes in
            let name = scratch.baseAddress!
            let offsets = name.advanced(by: DNSWireQuestion.nameCapacity)
            for index in 0..<labelCount {
                let start = Int(offsets[index])
                let suffix = UnsafeBufferPointer(start: name + start, count: nameLength - start)
                let hash = fnv1a64(suffix)
                // The length mask skips most set probes. Confirm hash matches with the original set.
                if allowlistIndex.lengths & (1 << (suffix.count & 63)) != 0, allowlistIndex.hashes.contains(hash),
                   allowlist.contains(String(decoding: suffix, as: UTF8.self)) {
                    return false
                }
                hashes[index] = hash
            }
            return blocklist.isBlocked(hashes: UnsafeBufferPointer(start: hashes.baseAddress, count: labelCount))
        }
    }

    private func shouldBlock(_ name: String) -> Bool {
        if !allowlist.isEmpty, Domain.suffixes(of: name).contains(where: { allowlist.contains(String($0)) }) {
            return false
        }
        return blocklist.isBlocked(name)
    }

    private func forward(_ payload: Data, original: Data, packet: UDPWirePacket, question: DNSWireQuestion,
                         reply: @escaping (Data, UDPPacket.Family) -> Void) {
        transport.send(payload) { [weak self] response, error in
            guard let self else { return }
            if DispatchQueue.getSpecific(key: self.queueKey) == true {
                self.finishForward(response, error: error, original: original, packet: packet,
                                   question: question, reply: reply)
            } else {
                self.queue.async {
                    self.finishForward(response, error: error, original: original, packet: packet,
                                       question: question, reply: reply)
                }
            }
        }
    }

    private func finishForward(_ response: Data?, error: Error?, original: Data, packet: UDPWirePacket,
                               question: DNSWireQuestion, reply: (Data, UDPPacket.Family) -> Void) {
        let result = original.withUnsafeBytes { bytes in
            if let response, response.count >= 12 {
                return response.withUnsafeBytes { payload in
                    packet.reply(to: bytes, payloadCount: payload.count) { out in
                        out.copyMemory(from: payload)
                    }
                }
            }
            // Only failure logging needs the original parser's String representation.
            let query = DNSQuery(Array(bytes[packet.payloadRange]))!
            upstreamFailed(query.name, error)
            return question.reply(to: bytes, packet: packet, blocked: false)
        }
        reply(result, packet.family)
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
