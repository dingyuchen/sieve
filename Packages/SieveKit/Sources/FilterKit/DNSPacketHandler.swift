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
                let bytes = domain.utf8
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
        let fields: DNSCacheKeyFields
        var waiters: [Waiter]

        init(name: Data, fields: DNSCacheKeyFields, waiters: [Waiter]) {
            self.name = name
            self.fields = fields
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

            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: DecodedName.scratchCapacity) { scratch in
                var decodedName: DecodedName?
                guard let question = DNSWireQuestion(bytes, payload: packet.payloadRange, scratch: scratch,
                                                     decodedName: &decodedName) else {
                    return .ignored
                }

                if blocklist.blockedCount > 0 {
                    let blocked: Bool
                    if let decodedName {
                        blocked = shouldBlock(decodedName)
                    } else {
                        guard let query = DNSQuery(Array(bytes[packet.payloadRange])) else { return .ignored }
                        blocked = shouldBlock(query.name)
                    }
                    if blocked {
                        reply(question.blockedReply(to: bytes, packet: packet), packet.family)
                        return .blocked
                    }
                }

                let waiter = Waiter(original: data, packet: packet, question: question, reply: reply)
                return answerOrForward(bytes, waiter: waiter, decodedName: decodedName)
            }
        }
    }

    private func shouldBlock(_ name: DecodedName) -> Bool {
        withUnsafeTemporaryAllocation(of: UInt64.self, capacity: DecodedName.labelCapacity) { hashes in
            guard name.forEachSuffix({ index, suffix in
                let hash = fnv1a64(suffix)
                // Most suffixes can skip a set probe based on their length.
                if allowlistIndex.lengths & (1 << (suffix.count & 63)) != 0, allowlistIndex.hashes.contains(hash),
                   allowlist.contains(String(decoding: suffix, as: UTF8.self)) {
                    return false
                }
                hashes[index] = hash
                return true
            }) else { return false }
            return blocklist.isBlocked(hashes: UnsafeBufferPointer(start: hashes.baseAddress, count: name.labelCount))
        }
    }

    private func shouldBlock(_ name: String) -> Bool {
        if !allowlist.isEmpty, Domain.suffixes(of: name).contains(where: { allowlist.contains(String($0)) }) {
            return false
        }
        return blocklist.isBlocked(name)
    }

    private func answerOrForward(_ bytes: UnsafeRawBufferPointer, waiter: Waiter,
                                 decodedName: DecodedName?) -> Outcome {
        let question = waiter.question
        let reader = DNSRecordReader(bytes: bytes, start: question.start, end: waiter.packet.payloadRange.upperBound)
        guard let decodedName, let flags = reader.cacheKeyFlags(for: question) else {
            forwardUncached(bytes, waiter: waiter)
            return .forwarded
        }
        let fields = DNSCacheKeyFields(flags: flags, type: question.type, qclass: bytes.uint16BE(at: question.end - 2))
        return lookUpCache(bytes, waiter: waiter, name: decodedName.bytes, fields: fields)
    }

    private func forwardUncached(_ bytes: UnsafeRawBufferPointer, waiter: Waiter) {
        send(Data(bytes[waiter.packet.payloadRange])) { handler, response, error in
            if let response, handler.isValidAnswer(response, for: waiter) {
                handler.writeAnswer(response, to: waiter)
            } else {
                handler.writeServerFailure(to: waiter, error: error)
            }
        }
    }

    private func flight(name: UnsafeRawBufferPointer, fields: DNSCacheKeyFields, hash: Int) -> Flight? {
        guard let flight = flights[hash], fields.matches(flight.fields, name: name, storedName: flight.name) else {
            return nil
        }
        return flight
    }

    private func lookUpCache(_ bytes: UnsafeRawBufferPointer, waiter: Waiter, name: UnsafeRawBufferPointer,
                             fields: DNSCacheKeyFields) -> Outcome {
        // Hash and verify the scratch bytes directly to avoid allocating Data for every lookup.
        var hasher = Hasher()
        hasher.combine(fields)
        hasher.combine(bytes: name)
        let hash = hasher.finalize()
        if let entry = cache.entry(name: name, fields: fields, hash: hash) {
            let time = now()
            if time < entry.staleUntil {
                let ttl = time < entry.expiry ? UInt32(time.duration(to: entry.expiry).components.seconds)
                    : DNSResponseCache.staleAnswerTTL
                writeAnswer(entry.response.data, to: waiter, ttl: (entry.response, ttl))
                if time >= entry.expiry, flights[hash] == nil, cache.entries[hash] === entry {
                    startFlight(payload: Data(bytes[waiter.packet.payloadRange]), hash: hash, name: entry.name,
                                fields: fields, waiters: [])
                }
                return .cached
            }
            cache.remove(entry)
        }
        if let flight = flight(name: name, fields: fields, hash: hash) {
            flight.waiters.append(waiter)
        } else if flights[hash] != nil {
            forwardUncached(bytes, waiter: waiter)
        } else {
            startFlight(payload: Data(bytes[waiter.packet.payloadRange]), hash: hash, name: Data(name),
                        fields: fields, waiters: [waiter])
        }
        return .forwarded
    }

    private func startFlight(payload: Data, hash: Int, name: Data, fields: DNSCacheKeyFields, waiters: [Waiter]) {
        let flight = Flight(name: name, fields: fields, waiters: waiters)
        flights[hash] = flight
        send(payload) { handler, response, error in
            if handler.flights[hash] === flight {
                handler.flights.removeValue(forKey: hash)
                if let response, let cached = DNSCachedResponse(response) {
                    let expiry = handler.now().advanced(by: .seconds(cached.lifetime))
                    handler.cache.insert(.init(hash: hash, name: flight.name, fields: flight.fields,
                                            response: cached, expiry: expiry))
                }
            }
            for waiter in flight.waiters {
                if let response, handler.isValidAnswer(response, for: waiter) {
                    handler.writeAnswer(response, to: waiter)
                } else {
                    handler.writeServerFailure(to: waiter, error: error)
                }
            }
        }
    }

    private func send(_ payload: Data, finish: @escaping (DNSPacketHandler, Data?, Error?) -> Void) {
        transport.send(payload) { [weak self] response, error in
            guard let self else { return }
            // Synchronous transports in tests and sievebench complete inline on this queue.
            if DispatchQueue.getSpecific(key: self.queueKey) == true {
                finish(self, response, error)
            } else {
                self.queue.async { finish(self, response, error) }
            }
        }
    }

    private func isValidAnswer(_ payload: Data, for waiter: Waiter) -> Bool {
        let maxPayload = Int(UInt16.max) - (waiter.packet.family == .ipv4 ? 28 : 8)
        return (DNSWire.headerSize...maxPayload).contains(payload.count)
    }

    private func writeAnswer(_ payload: Data, to waiter: Waiter, ttl: (DNSCachedResponse, UInt32)? = nil) {
        let result = waiter.original.withUnsafeBytes { bytes in
            payload.withUnsafeBytes { payload in
                waiter.packet.reply(to: bytes, payloadCount: payload.count) { out in
                    out.copyMemory(from: payload)
                    out.putBE(bytes.uint16BE(at: waiter.question.start), at: 0)
                    echoQuestionSpelling(from: bytes, question: waiter.question, to: out)
                    if let (cached, seconds) = ttl {
                        cached.rewriteTTLs(in: out, to: seconds)
                    }
                }
            }
        }
        waiter.reply(result, waiter.packet.family)
    }

    // Resolvers using 0x20 randomization validate the exact spelling of the echoed name.
    private func echoQuestionSpelling(from bytes: UnsafeRawBufferPointer, question: DNSWireQuestion,
                                      to out: UnsafeMutableRawBufferPointer) {
        let nameStart = question.start + DNSWire.headerSize
        let nameCount = question.end - 4 - nameStart
        guard out.count >= DNSWire.headerSize + nameCount else { return }
        let asked = bytes.baseAddress! + nameStart
        let echoed = out.baseAddress! + DNSWire.headerSize
        guard memcmp(asked, echoed, nameCount) != 0 else { return }
        var labelStart = 0
        while labelStart < nameCount {
            let length = asked.load(fromByteOffset: labelStart, as: UInt8.self)
            guard length == echoed.load(fromByteOffset: labelStart, as: UInt8.self) else { return }
            let labelEnd = labelStart + 1 + Int(length)
            for index in (labelStart + 1)..<labelEnd {
                let original = asked.load(fromByteOffset: index, as: UInt8.self)
                let answer = echoed.load(fromByteOffset: index, as: UInt8.self)
                if original == answer { continue }
                let lower = original | 0x20
                guard lower == answer | 0x20, (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(lower) else {
                    return
                }
            }
            labelStart = labelEnd
        }
        out.copy(from: bytes, at: nameStart, to: DNSWire.headerSize, count: nameCount)
    }

    private func writeServerFailure(to waiter: Waiter, error: Error?) {
        let packet = waiter.packet
        let result = waiter.original.withUnsafeBytes { bytes in
            if let query = DNSQuery(Array(bytes[packet.payloadRange])) {
                upstreamFailed(query.name, error)
            }
            return waiter.question.serverFailureReply(to: bytes, packet: packet)
        }
        waiter.reply(result, packet.family)
    }
}

/// RFC 8484 DNS-over-HTTPS using POST and application/dns-message.
public final class DoHTransport: DNSTransport {
    /// Update on the same serial queue that calls send.
    public var upstream: URL
    private let session: URLSession

    public convenience init(upstream: URL) {
        self.init(upstream: upstream, metricsDelegate: nil)
    }

    @_spi(Benchmark)
    public convenience init(upstream: URL, metricsDelegate: URLSessionTaskDelegate?) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.waitsForConnectivity = false
        self.init(upstream: upstream, configuration: configuration, metricsDelegate: metricsDelegate)
    }

    init(upstream: URL, configuration: URLSessionConfiguration, metricsDelegate: URLSessionTaskDelegate? = nil) {
        self.upstream = upstream
        session = URLSession(configuration: configuration, delegate: metricsDelegate, delegateQueue: nil)
    }

    public func warmConnection() {
        // A single example.com A query opens the same connection used by forwarded
        // queries. Its response is discarded and never enters the handler's cache.
        let query = Data([0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 7]
                         + Array("example".utf8) + [3] + Array("com".utf8) + [0, 0, 1, 0, 1])
        let task = makeTask(for: query) { _, _ in }
        task.taskDescription = "warmup"
        task.resume()
    }

    public func invalidateAndCancel() {
        session.invalidateAndCancel()
    }

    public func send(_ query: Data, completion: @escaping (Data?, Error?) -> Void) {
        makeTask(for: query, completion: completion).resume()
    }

    private func makeTask(for query: Data, completion: @escaping (Data?, Error?) -> Void) -> URLSessionDataTask {
        var request = URLRequest(url: upstream)
        request.httpMethod = "POST"
        request.setValue("application/dns-message", forHTTPHeaderField: "Content-Type")
        request.setValue("application/dns-message", forHTTPHeaderField: "Accept")
        request.httpBody = query
        return session.dataTask(with: request) { data, response, error in
            let ok = (response as? HTTPURLResponse)?.statusCode == 200
            completion(ok ? data : nil, error)
        }
    }
}
