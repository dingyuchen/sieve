@testable import FilterKit
import XCTest

final class DNSCacheTests: XCTestCase {
    func testCachedCompressedResponseRewritesIDAndTTLsButPreservesOPT() throws {
        try run { fixture in
            let query = fixture.query()
            XCTAssertEqual(fixture.handle(query), .forwarded)
            var response = answer(query)
            response[11] = 2
            response += [0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 55, 0, 4, 192, 0, 2, 2]
            response += [0, 0, 41, 4, 208, 0, 0, 0x80, 0, 0, 0]
            fixture.transport.complete(response)
            fixture.time = fixture.time.advanced(by: .seconds(8))

            let next = fixture.query(id: 1234, port: 50002, name: "TEST")
            XCTAssertEqual(fixture.handle(next), .cached)
            let reply = try XCTUnwrap(fixture.replies.last)
            XCTAssertEqual(reply.destinationPort, next.sourcePort)
            XCTAssertEqual(Array(reply.payload.prefix(2)), [4, 210])
            XCTAssertEqual(Array(reply.payload[12..<17]), [4] + Array("TEST".utf8), "echoes this query's spelling")
            XCTAssertEqual(Array(reply.payload[query.payload.count + 6..<query.payload.count + 10]), [0, 0, 0, 52])
            XCTAssertEqual(Array(reply.payload[query.payload.count + 22..<query.payload.count + 26]), [0, 0, 0, 52])
            XCTAssertEqual(Array(reply.payload.suffix(11)), Array(response.suffix(11)))
            XCTAssertEqual(fixture.transport.sends, 1)
        }
    }

    func testNegativeCachingUsesSOAMinimumAndCap() throws {
        try run { fixture in
            for (rcode, minimum, expected) in [(UInt8(3), UInt32(30), UInt32(30)), (0, 900, 300)] {
                let query = fixture.query(name: "negative\(rcode)")
                XCTAssertEqual(fixture.handle(query), .forwarded)
                var response = query.payload
                response[2] |= 0x80
                response[3] = rcode
                response[9] = 1
                response += [0xc0, 12, 0, 6, 0, 1] + networkBytes(1_000) + [0, 24]
                response += [0xc0, 12, 0xc0, 12] + [UInt8](repeating: 0, count: 16) + networkBytes(minimum)
                fixture.transport.complete(response)
                fixture.time = fixture.time.advanced(by: .seconds(3))
                XCTAssertEqual(fixture.handle(query), .cached)
                let reply = try XCTUnwrap(fixture.replies.last)
                XCTAssertEqual(reply.payload[3] & 15, rcode)
                XCTAssertEqual(Array(reply.payload[query.payload.count + 6..<query.payload.count + 10]),
                               networkBytes(expected - 3))
            }
        }
    }

    func testUncacheableResponsesForwardAgain() {
        run { fixture in
            for (index, flags) in [(UInt8(0x81), UInt8(2)), (0x83, 0), (0x81, 0)].enumerated() {
                let query = fixture.query(name: "uncacheable\(index)")
                XCTAssertEqual(fixture.handle(query), .forwarded)
                var response = answer(query)
                response[2] = flags.0
                response[3] = flags.1
                if index == 2 { response[query.payload.count + 1] = 255 } // Invalid compression target.
                fixture.transport.complete(response)
                XCTAssertEqual(fixture.handle(query), .forwarded)
                fixture.transport.complete(nil)
            }
            XCTAssertEqual(fixture.transport.sends, 6)
        }
    }

    func testUnusualNamesBypassCacheAndCoalescing() {
        run { fixture in
            let first = fixture.query(id: 1, name: "Te.St")
            let second = fixture.query(id: 2, name: "te.st")
            XCTAssertEqual(fixture.handle(first), .forwarded)
            XCTAssertEqual(fixture.handle(second), .forwarded)
            XCTAssertEqual(fixture.transport.sends, 2)
            fixture.transport.complete(answer(first))
            fixture.transport.complete(answer(first))
            XCTAssertEqual(fixture.replies.last?.payload[1], 2)
            XCTAssertEqual(fixture.replies.last?.payload[12..<18], second.payload[12..<18])
            XCTAssertEqual(fixture.handle(first), .forwarded)
            XCTAssertEqual(fixture.transport.sends, 3)
        }
    }

    func testQueryFlagsTypeAndClassSeparateCacheAndFlights() {
        run { fixture in
            let query = fixture.query()
            var dnssec = query
            dnssec.payload[11] = 1
            dnssec.payload += [0, 0, 41, 4, 208, 0, 0, 0x80, 0, 0, 0]
            var cd = query
            cd.payload[3] = 0x10
            var noRD = query
            noRD.payload[2] = 0
            var aaaa = query
            aaaa.payload[aaaa.payload.count - 3] = 28
            var otherClass = query
            otherClass.payload[otherClass.payload.count - 1] = 3
            for variant in [query, dnssec, cd, noRD, aaaa, otherClass] {
                XCTAssertEqual(fixture.handle(variant), .forwarded)
            }
            XCTAssertEqual(fixture.transport.sends, 6)
            for variant in [query, dnssec, cd, noRD, aaaa, otherClass] {
                var responseQuery = variant
                if variant == dnssec {
                    responseQuery.payload.removeLast(11)
                    responseQuery.payload[11] = 0
                }
                fixture.transport.complete(answer(responseQuery))
                XCTAssertEqual(fixture.handle(variant), .cached)
            }
        }
    }

    func testStaleRepliesShareOneRefreshAndStopAtHardExpiry() throws {
        try run { fixture in
            let query = fixture.query()
            XCTAssertEqual(fixture.handle(query), .forwarded)
            fixture.transport.complete(answer(query, ttl: 1))
            fixture.time = fixture.time.advanced(by: .seconds(2))
            for id in 90...94 {
                XCTAssertEqual(fixture.handle(fixture.query(id: UInt16(id))), .cached)
                let reply = try XCTUnwrap(fixture.replies.last)
                XCTAssertEqual(reply.payload[1], UInt8(id))
                XCTAssertEqual(Array(reply.payload[query.payload.count + 6..<query.payload.count + 10]), [0, 0, 0, 10])
            }
            XCTAssertEqual(fixture.transport.sends, 2)
            fixture.transport.complete(answer(query, ttl: 6))
            XCTAssertEqual(fixture.replies.count, 6)
            XCTAssertEqual(fixture.handle(query), .cached)
            let reply = try XCTUnwrap(fixture.replies.last)
            XCTAssertEqual(reply.payload[query.payload.count + 9], 6)

            fixture.time = fixture.time.advanced(by: .seconds(3606))
            XCTAssertEqual(fixture.handle(query), .forwarded)
            XCTAssertEqual(fixture.replies.count, 7)
            XCTAssertEqual(fixture.transport.sends, 3)
        }
    }

    func testCoalescedWaitersGetTheirOwnAddressesAndIDsOnSuccessAndFailure() {
        for fails in [false, true] {
            run { fixture in
                let queries = (1...5).map { id -> UDPPacket in
                    var query = fixture.query(id: UInt16(id), port: UInt16(50_000 + id))
                    if id.isMultiple(of: 2) {
                        query.family = .ipv6
                        query.source = [0xfd] + [UInt8](repeating: 0, count: 14) + [UInt8(id)]
                        query.destination = [0xfd] + [UInt8](repeating: 0, count: 14) + [99]
                    }
                    return query
                }
                for query in queries { XCTAssertEqual(fixture.handle(query), .forwarded) }
                XCTAssertEqual(fixture.transport.sends, 1)
                XCTAssertTrue(fixture.replies.isEmpty)
                fixture.transport.complete(fails ? nil : answer(queries[0]))
                XCTAssertEqual(fixture.replies.count, queries.count)
                for (reply, query) in zip(fixture.replies, queries) {
                    XCTAssertEqual(reply.family, query.family)
                    XCTAssertEqual(reply.source, query.destination)
                    XCTAssertEqual(reply.destination, query.source)
                    XCTAssertEqual(reply.sourcePort, query.destinationPort)
                    XCTAssertEqual(reply.destinationPort, query.sourcePort)
                    XCTAssertEqual(Array(reply.payload.prefix(2)), Array(query.payload.prefix(2)))
                    XCTAssertEqual(reply.payload[3] & 15, fails ? 2 : 0)
                }
            }
        }
    }

    func testEvictsOldestUnderBothLimits() {
        for (capacity, byteLimit) in [(2, 2_048), (10, answer(CacheFixture.queryTemplate).count * 2)] {
            run(capacity: capacity, byteLimit: byteLimit) { fixture in
                let queries = ["a", "b", "c"].map { fixture.query(name: $0) }
                for query in queries {
                    XCTAssertEqual(fixture.handle(query), .forwarded)
                    fixture.transport.complete(answer(query))
                }
                XCTAssertEqual(fixture.handle(queries[1]), .cached)
                XCTAssertEqual(fixture.handle(queries[2]), .cached)
                XCTAssertEqual(fixture.handle(queries[0]), .forwarded)
                XCTAssertEqual(fixture.transport.sends, 4)
            }
        }
    }

    func testBlockingTakesPrecedenceAfterAllowlistChange() throws {
        var builder = DNSBlocklistBuilder()
        builder.block("example")
        try run(blocklist: DNSBlocklist(data: builder.build())) { fixture in
            fixture.handler.allowlist = ["example"]
            let query = fixture.query()
            XCTAssertEqual(fixture.handle(query), .forwarded)
            fixture.transport.complete(answer(query))
            XCTAssertEqual(fixture.handle(query), .cached)
            fixture.handler.allowlist = []
            XCTAssertEqual(fixture.handle(query), .blocked)
            XCTAssertEqual(fixture.transport.sends, 1)
        }
    }

    func testClearCacheSeparatesInFlightUpstreams() {
        run { fixture in
            let query = fixture.query()
            XCTAssertEqual(fixture.handle(query), .forwarded)
            fixture.handler.clearCache()
            XCTAssertEqual(fixture.handle(query), .forwarded)
            fixture.transport.complete(answer(query))
            XCTAssertEqual(fixture.handle(query), .forwarded)
            XCTAssertEqual(fixture.transport.sends, 2)
            fixture.transport.complete(answer(query))
            XCTAssertEqual(fixture.replies.count, 3)
            XCTAssertEqual(fixture.handle(query), .cached)
        }
    }

    private func answer(_ query: UDPPacket, ttl: UInt32 = 60) -> [UInt8] {
        var response = query.payload
        response[2] |= 0x80
        response[7] = 1
        return response + [0xc0, 12, 0, 1, 0, 1] + networkBytes(ttl) + [0, 4, 192, 0, 2, 1]
    }

    private func networkBytes(_ ttl: UInt32) -> [UInt8] {
        [UInt8(ttl >> 24), UInt8(truncatingIfNeeded: ttl >> 16),
         UInt8(truncatingIfNeeded: ttl >> 8), UInt8(truncatingIfNeeded: ttl)]
    }

    private func run(capacity: Int = 4096, byteLimit: Int = 2 * 1024 * 1024, blocklist: DNSBlocklist = .empty,
                     _ body: (CacheFixture) throws -> Void) rethrows {
        let queue = DispatchQueue(label: "dns-cache-tests")
        let fixture = CacheFixture(queue: queue, blocklist: blocklist, capacity: capacity, byteLimit: byteLimit)
        try queue.sync { try body(fixture) }
    }
}

private final class CacheFixture {
    static let queryTemplate = UDPPacket(family: .ipv4, source: [10, 0, 0, 2], destination: [198, 18, 0, 2],
                                         sourcePort: 50000, destinationPort: 53,
                                         payload: [0, 1, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0,
                                                   1, 97, 7] + Array("example".utf8) + [0, 0, 1, 0, 1])
    let queue: DispatchQueue
    let blocklist: DNSBlocklist
    let capacity: Int
    let byteLimit: Int
    let transport = DeferredDNS()
    var time = ContinuousClock.now
    lazy var handler = DNSPacketHandler(queue: queue, blocklist: blocklist,
                                        now: { [unowned self] in time }, cacheCapacity: capacity,
                                        cacheByteLimit: byteLimit, transport: transport)
    var replies: [UDPPacket] = []

    init(queue: DispatchQueue, blocklist: DNSBlocklist, capacity: Int, byteLimit: Int) {
        self.queue = queue
        self.blocklist = blocklist
        self.capacity = capacity
        self.byteLimit = byteLimit
    }

    func query(id: UInt16 = 1, port: UInt16 = 50000, name: String = "test") -> UDPPacket {
        var packet = Self.queryTemplate
        packet.sourcePort = port
        packet.payload[0] = UInt8(id >> 8)
        packet.payload[1] = UInt8(truncatingIfNeeded: id)
        packet.payload.replaceSubrange(12..<14, with: [UInt8(name.utf8.count)] + Array(name.utf8))
        return packet
    }

    func handle(_ packet: UDPPacket) -> DNSPacketHandler.Outcome {
        handler.handle(Data(packet.serialize())) { [unowned self] data, _ in
            if let reply = UDPPacket(Array(data)) { replies.append(reply) }
            else { XCTFail("invalid reply packet") }
        }
    }
}

private final class DeferredDNS: DNSTransport {
    private(set) var sends = 0
    private var pending: [(Data?, Error?) -> Void] = []

    func send(_ query: Data, completion: @escaping (Data?, Error?) -> Void) {
        sends += 1
        pending.append(completion)
    }

    func complete(_ response: [UInt8]?) {
        pending.removeFirst()(response.map { Data($0) }, nil)
    }
}
