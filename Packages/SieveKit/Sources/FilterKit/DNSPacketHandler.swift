import Foundation

public protocol DNSTransport {
    /// Completes once, inline or asynchronously. A nil response indicates failure.
    func send(_ query: Data, completion: @escaping (Data?, Error?) -> Void)
}

/// Parses, filters and replies to DNS packets on the supplied serial queue.
public final class DNSPacketHandler {
    public enum Outcome: Equatable { case ignored, blocked, forwarded, cached }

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

    private struct Waiter {
        let original: Data
        let packet: UDPWirePacket
        let question: DNSWireQuestion
        let reply: (Data, UDPPacket.Family) -> Void
    }

    private final class Flight {
        let name: Data
        let options: UInt64
        var waiters: [Waiter]

        init(name: Data, options: UInt64, waiters: [Waiter]) {
            self.name = name
            self.options = options
            self.waiters = waiters
        }
    }

    private let now: () -> ContinuousClock.Instant
    private var cache: DNSResponseCache
    private var flights: [Int: Flight] = [:]

    public init(queue: DispatchQueue, blocklist: DNSBlocklist = .empty, allowlist: Set<String> = [],
                now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
                cacheCapacity: Int = 4096, cacheByteLimit: Int = 2 * 1024 * 1024, transport: DNSTransport,
                upstreamFailed: @escaping (String, Error?) -> Void = { _, _ in }) {
        self.queue = queue
        self.blocklist = blocklist
        self.allowlist = allowlist
        self.allowlistIndex = AllowlistIndex(allowlist)
        self.transport = transport
        self.upstreamFailed = upstreamFailed
        self.now = now
        self.cache = DNSResponseCache(capacity: cacheCapacity, byteLimit: cacheByteLimit)
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit {
        queue.setSpecific(key: queueKey, value: nil)
    }

    /// Call on the handler's queue after changing the upstream.
    public func clearCache() {
        dispatchPrecondition(condition: .onQueue(queue))
        cache = DNSResponseCache(capacity: cache.capacity, byteLimit: cache.byteLimit)
        flights.removeAll()
    }

    /// Call on the handler's queue. Replies are serialized on that same queue.
    @discardableResult
    public func handle(_ data: Data, reply: @escaping (Data, UDPPacket.Family) -> Void) -> Outcome {
        dispatchPrecondition(condition: .onQueue(queue))
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Outcome in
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

                let waiter = Waiter(original: data, packet: packet, question: question, reply: reply)
                return resolveQuestion(bytes, waiter: waiter, scratch: scratch)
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

    private func resolveQuestion(_ bytes: UnsafeRawBufferPointer, waiter: Waiter,
                                 scratch: UnsafeMutableBufferPointer<UInt8>) -> Outcome {
        let question = waiter.question
        let packet = waiter.packet
        let reader = DNSRecordReader(bytes: bytes, start: question.start, end: packet.payloadRange.upperBound)
        guard let options = reader.queryOptions(question: question) else {
            forwardDirect(bytes, waiter: waiter)
            return .forwarded
        }
        let attributes = UInt64(options) << 32 | UInt64(question.type) << 16
            | UInt64(bytes.uint16BE(at: question.end - 2))
        if let length = question.nameLength {
            return resolve(bytes, waiter: waiter, name: UnsafeRawBufferPointer(start: scratch.baseAddress, count: length),
                           attributes: attributes)
        }
        // Ordinary names use dotted labels in scratch. Encode unusual labels in
        // their wire form so a literal dot cannot alias a label separator.
        let wireName = bytes[(question.start + 12)..<(question.end - 4)]
        guard wireName.count <= 255 else {
            forwardDirect(bytes, waiter: waiter)
            return .forwarded
        }
        for (index, byte) in wireName.enumerated() {
            scratch[index] = (65...90).contains(byte) ? byte + 32 : byte
        }
        return resolve(bytes, waiter: waiter,
                       name: UnsafeRawBufferPointer(start: scratch.baseAddress, count: wireName.count),
                       attributes: attributes | (1 << 63))
    }

    private func forwardDirect(_ bytes: UnsafeRawBufferPointer, waiter: Waiter) {
        send(Data(bytes[waiter.packet.payloadRange])) { handler, response, error in
            handler.finishForward(response, error: error, waiter: waiter)
        }
    }

    private func nameMatches(_ stored: Data, _ name: UnsafeRawBufferPointer) -> Bool {
        stored.count == name.count && stored.withUnsafeBytes {
            memcmp($0.baseAddress!, name.baseAddress!, name.count) == 0
        }
    }

    private func resolve(_ bytes: UnsafeRawBufferPointer, waiter: Waiter, name: UnsafeRawBufferPointer,
                         attributes: UInt64) -> Outcome {
        var hasher = Hasher()
        hasher.combine(attributes)
        hasher.combine(bytes: name)
        let hash = hasher.finalize()
        let entry = cache.entries[hash]
        // The hash indexes the table. Always verify the complete key before sharing.
        if let entry, entry.options == attributes,
           nameMatches(entry.name, name) {
            let time = now()
            if time < entry.staleUntil {
                let ttl = time < entry.expiry ? UInt32(time.duration(to: entry.expiry).components.seconds) : 10
                finishForward(entry.response.data, error: nil, waiter: waiter, rewriteID: true, cached: entry.response, ttl: ttl)
                if time >= entry.expiry, flights[hash] == nil, cache.entries[hash] === entry {
                    startFlight(bytes, waiter: waiter, hash: hash, name: entry.name, attributes: attributes, refresh: true)
                }
                return .cached
            }
            cache.remove(entry)
        }
        let flight = flights[hash]
        if let flight, flight.options == attributes,
           nameMatches(flight.name, name) {
            flight.waiters.append(waiter)
        } else if flight != nil || cache.entries[hash] != nil {
            forwardDirect(bytes, waiter: waiter)
        } else {
            startFlight(bytes, waiter: waiter, hash: hash, name: Data(name), attributes: attributes, refresh: false)
        }
        return .forwarded
    }

    private func startFlight(_ bytes: UnsafeRawBufferPointer, waiter: Waiter, hash: Int, name: Data,
                             attributes: UInt64, refresh: Bool) {
        let flight = Flight(name: name, options: attributes, waiters: refresh ? [] : [waiter])
        flights[hash] = flight
        send(Data(bytes[waiter.packet.payloadRange])) { handler, response, error in
            if handler.flights[hash] === flight {
                handler.flights.removeValue(forKey: hash)
                if let response, let cached = DNSCachedResponse(response) {
                    let expiry = handler.now().advanced(by: .seconds(cached.lifetime))
                    handler.cache.insert(.init(hash: hash, name: flight.name, options: flight.options,
                                            response: cached, expiry: expiry))
                }
            }
            for waiter in flight.waiters {
                handler.finishForward(response, error: error, waiter: waiter, rewriteID: true)
            }
        }
    }

    private func send(_ payload: Data, finish: @escaping (DNSPacketHandler, Data?, Error?) -> Void) {
        transport.send(payload) { [weak self] response, error in
            guard let self else { return }
            if DispatchQueue.getSpecific(key: self.queueKey) == true {
                finish(self, response, error)
            } else {
                self.queue.async { finish(self, response, error) }
            }
        }
    }

    private func finishForward(_ response: Data?, error: Error?, waiter: Waiter,
                               rewriteID: Bool = false, cached: DNSCachedResponse? = nil, ttl: UInt32 = 0) {
        let packet = waiter.packet
        let question = waiter.question
        let result = waiter.original.withUnsafeBytes { bytes in
            let maxPayload = Int(UInt16.max) - (packet.family == .ipv4 ? 28 : 8)
            if let response, (12...maxPayload).contains(response.count) {
                return response.withUnsafeBytes { payload in
                    packet.reply(to: bytes, payloadCount: payload.count) { out in
                        out.copyMemory(from: payload)
                        if rewriteID {
                            out.putBE(bytes.uint16BE(at: question.start), at: 0)
                            // A shared answer echoes this query's spelling of the name (0x20 case).
                            let nameCount = question.end - 4 - (question.start + 12)
                            if out.count >= 12 + nameCount, (0..<nameCount).allSatisfy({
                                let asked = bytes[question.start + 12 + $0], echoed = out[12 + $0]
                                return asked | 0x20 == echoed | 0x20
                            }) {
                                out.copy(from: bytes, at: question.start + 12, to: 12, count: nameCount)
                            }
                        }
                        cached?.rewriteTTLs(in: out, to: ttl)
                    }
                }
            }
            if let query = DNSQuery(Array(bytes[packet.payloadRange])) {
                upstreamFailed(query.name, error)
            }
            return question.reply(to: bytes, packet: packet, blocked: false)
        }
        waiter.reply(result, packet.family)
    }
}

/// RFC 8484 DNS-over-HTTPS using POST and application/dns-message.
public final class DoHTransport: DNSTransport {
    /// Update on the same serial queue that calls send.
    public var upstream: URL {
        didSet {
            if prewarm, upstream != oldValue { warmConnection() }
        }
    }
    private let session: URLSession
    private let prewarm: Bool

    public convenience init(upstream: URL, prewarm: Bool = false) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.waitsForConnectivity = false
        self.init(upstream: upstream, prewarm: prewarm, configuration: configuration)
    }

    init(upstream: URL, prewarm: Bool, configuration: URLSessionConfiguration) {
        self.upstream = upstream
        self.prewarm = prewarm
        session = URLSession(configuration: configuration)
        if prewarm { warmConnection() }
    }

    private func warmConnection() {
        // A single example.com A query opens the same connection used by forwarded
        // queries. Its response is discarded and never enters the handler's cache.
        let query = Data([0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 7]
                         + Array("example".utf8) + [3] + Array("com".utf8) + [0, 0, 1, 0, 1])
        send(query) { _, _ in }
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
