@testable import FilterKit
import XCTest

final class DNSBlocklistTests: XCTestCase {
    func testFormatsAndSuffixMatching() throws {
        var builder = DNSBlocklistBuilder()
        builder.add(listText: """
        # hosts file
        0.0.0.0 ads.example.com
        127.0.0.1 tracker.net  # inline comment
        0.0.0.0 localhost
        ||doubleclick.net^
        ||important.org^$important
        ||complex.org^$third-party
        @@||ok.doubleclick.net^
        plain-domain.io
        ! comment
        """)
        let list = try DNSBlocklist(data: builder.build())
        XCTAssertEqual(list.blockedCount, 5)
        XCTAssertTrue(list.isBlocked("ads.example.com"))
        XCTAssertTrue(list.isBlocked("x.ads.example.com."))
        XCTAssertFalse(list.isBlocked("example.com"))
        XCTAssertTrue(list.isBlocked("stats.g.DoubleClick.net"))
        XCTAssertFalse(list.isBlocked("ok.doubleclick.net"))
        XCTAssertFalse(list.isBlocked("a.ok.doubleclick.net"))
        XCTAssertTrue(list.isBlocked("important.org"))
        XCTAssertFalse(list.isBlocked("complex.org"), "rules with modifiers are skipped")
        XCTAssertFalse(list.isBlocked("localhost"))
        XCTAssertTrue(list.isBlocked("plain-domain.io"))
    }

    /// Non-ASCII lines take the string path, ASCII lines the byte path; both agree.
    func testNonASCIILinesAndLineEndings() throws {
        let lines = [
            "\u{00A0}ads.example.org\u{3000}",  // Unicode spaces around an ASCII host: trimmed
            "bücher.example",  // not an ASCII hostname: skipped
            "||Track.Example.net^",
            "0.0.0.0 x.example.com",
        ]
        var whole = DNSBlocklistBuilder()
        whole.add(listText: lines.joined(separator: "\r\n"))
        var byLine = DNSBlocklistBuilder()
        for line in lines { byLine.add(line: line) }
        XCTAssertEqual(whole.build(), byLine.build())
        XCTAssertEqual(whole.skipped, 1)
        let list = try DNSBlocklist(data: whole.build())
        XCTAssertEqual(list.blockedCount, 3)
        XCTAssertTrue(list.isBlocked("ads.example.org"))
        XCTAssertTrue(list.isBlocked("track.example.net"))
        XCTAssertTrue(list.isBlocked("x.example.com"))
    }

    /// `#` starts an inline comment only in hosts-file lines; in an adblock rule it's part of
    /// the URL pattern, which then isn't a plain domain and is skipped.
    func testHashInAdblockRuleIsNotAComment() throws {
        var builder = DNSBlocklistBuilder()
        builder.add(listText: "||example.com^#fragment\n||other.org^#\u{0301}x\n0.0.0.0 hosts.example.net # comment")
        let list = try DNSBlocklist(data: builder.build())
        XCTAssertFalse(list.isBlocked("example.com"))
        XCTAssertFalse(list.isBlocked("other.org"))
        XCTAssertTrue(list.isBlocked("hosts.example.net"))
        XCTAssertEqual(builder.skipped, 2)
    }

    func testIndexedBlocklistPreservesSuffixAndExceptionMatching() throws {
        var builder = DNSBlocklistBuilder()
        for index in 0..<17_000 { builder.block("host\(index).example.com") }
        builder.allow("safe.host123.example.com")
        let list = try DNSBlocklist(data: builder.build())
        XCTAssertEqual(list.blockedCount, 17_000)
        XCTAssertTrue(list.isBlocked("host0.example.com"))
        XCTAssertTrue(list.isBlocked("a.HOST16999.example.com."))
        XCTAssertFalse(list.isBlocked("host17000.example.com"))
        XCTAssertFalse(list.isBlocked("a.safe.host123.example.com"))
    }

    func testRejectsUnsortedHashes() {
        for counts in [(UInt32(2), UInt32(0)), (0, 2)] {
            var data = Data(DNSBlocklist.magic)
            data.appendLE(DNSBlocklist.version)
            data.appendLE(counts.0)
            data.appendLE(counts.1)
            data.appendLE(UInt64.max)
            data.appendLE(UInt64.min)
            XCTAssertThrowsError(try DNSBlocklist(data: data)) { error in
                XCTAssertEqual(error as? DNSBlocklist.LoadError, .unsorted)
            }
        }
    }

    func testListConditionsHandleNestingElseAndNegation() throws {
        var builder = DNSBlocklistBuilder()
        builder.add(listText: """
            !#if (env_mobile && !env_firefox) || cap_html_filtering
            ||mobile.example^
            !#if !(env_mobile && env_safari)
            ||never.example^
            !#else
            ||nested.example^
            !#endif
            !#else
            ||desktop.example^
            !#if env_safari
            ||inactive-parent.example^
            !#endif
            !#endif
            !#if env_mobile || env_chromium && ext_ubol
            ||precedence.example^
            !#endif
            !#if !(!env_safari || env_firefox)
            @@||allowed.mobile.example^
            !#endif
            !#if env_chromium
            ||unterminated.example^
            """)
        builder.add(listText: "||next-list.example^")
        let list = try DNSBlocklist(data: builder.build())
        for host in ["mobile", "nested", "precedence", "next-list"] {
            XCTAssertTrue(list.isBlocked("\(host).example"), host)
        }
        for host in ["never", "desktop", "inactive-parent", "unterminated", "allowed.mobile"] {
            XCTAssertFalse(list.isBlocked("\(host).example"), host)
        }
        XCTAssertEqual(builder.blockingEntryCount, 4)
        XCTAssertEqual(builder.skipped, 0)
    }

    func testSyntaxOutsideDNSIsIgnored() throws {
        var builder = DNSBlocklistBuilder()
        builder.add(listText: """
            cosmetic.example##.ad
            exception.example#@#.ad
            scriptlet.example#%#//scriptlet('noop')
            ||partial.example
            ||options.example^$important,
            0.0.0.0 hosts.example ## comment
            """)
        let list = try DNSBlocklist(data: builder.build())
        XCTAssertEqual(list.blockedCount, 1)
        XCTAssertTrue(list.isBlocked("hosts.example"))
    }

    func testRejectsCorruptData() {
        XCTAssertThrowsError(try DNSBlocklist(data: Data("nope".utf8)))
        var data = DNSBlocklistBuilder().build()
        data.append(1)
        XCTAssertThrowsError(try DNSBlocklist(data: data))
        XCTAssertFalse(DNSBlocklist.empty.isBlocked("anything.com"))
    }
}

final class DNSPacketTests: XCTestCase {
    /// Query for `ads.example.com` type A with id 0xBEEF.
    func makeQuery(type: UInt16 = 1) -> [UInt8] {
        var q: [UInt8] = [0xBE, 0xEF, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]
        for label in ["ads", "example", "com"] { q.append(UInt8(label.count)); q += Array(label.utf8) }
        q += [0, UInt8(type >> 8), UInt8(type & 0xFF), 0, 1]
        return q
    }

    func testParseQuery() throws {
        let q = try XCTUnwrap(DNSQuery(makeQuery()))
        XCTAssertEqual(q.id, 0xBEEF)
        XCTAssertEqual(q.name, "ads.example.com")
        XCTAssertEqual(q.type, DNSQuery.typeA)
        XCTAssertNil(DNSQuery(Array(makeQuery().prefix(20))))
    }

    func testBlockedResponses() throws {
        let raw = makeQuery()
        let response = try XCTUnwrap(DNSQuery(raw)).blockedResponse(original: raw)
        XCTAssertEqual(Array(response[0..<2]), [0xBE, 0xEF])
        XCTAssertEqual(response[2] & 0x80, 0x80, "QR bit")
        XCTAssertEqual(response[3] & 0x0F, 0, "NOERROR")
        XCTAssertEqual(Array(response[6..<8]), [0, 1], "one answer")
        XCTAssertEqual(Array(response.suffix(4)), [0, 0, 0, 0], "0.0.0.0")

        let https = makeQuery(type: 65)
        let empty = try XCTUnwrap(DNSQuery(https)).blockedResponse(original: https)
        XCTAssertEqual(Array(empty[6..<8]), [0, 0], "NODATA for other types")
        XCTAssertEqual(empty.count, https.count)

        let fail = try XCTUnwrap(DNSQuery(raw)).serverFailure(original: raw)
        XCTAssertEqual(fail[3] & 0x0F, 2)
    }

    func testIPv4RoundTrip() throws {
        let original = UDPPacket(family: .ipv4, source: [10, 0, 0, 2], destination: [198, 18, 0, 2],
                                 sourcePort: 54321, destinationPort: 53, payload: makeQuery())
        let bytes = original.serialize()
        XCTAssertEqual(UDPPacket.checksum(Array(bytes[0..<20])), 0, "IPv4 header checksum verifies")
        let parsed = try XCTUnwrap(UDPPacket(bytes))
        XCTAssertEqual(parsed, original)
        let reply = parsed.reply(with: [1, 2, 3])
        XCTAssertEqual(reply.destination, [10, 0, 0, 2])
        XCTAssertEqual(reply.sourcePort, 53)
    }

    func testIPv6RoundTripAndUDPChecksum() throws {
        let src = [UInt8](repeating: 0, count: 15) + [1]
        let dst = [0xFD] + [UInt8](repeating: 0, count: 14) + [2]
        let packet = UDPPacket(family: .ipv6, source: src, destination: dst, sourcePort: 1000, destinationPort: 53, payload: [9, 8, 7])
        let bytes = packet.serialize()
        XCTAssertEqual(try XCTUnwrap(UDPPacket(bytes)), packet)
        // Verifying the checksum over pseudo-header + UDP segment must yield 0.
        let udp = Array(bytes[40...])
        let pseudo = src + dst + [0, 0, 0, UInt8(udp.count), 0, 0, 0, 17]
        XCTAssertEqual(UDPPacket.checksum(pseudo + udp), 0)
    }

    func testRejectsNonUDP() {
        var tcp = UDPPacket(family: .ipv4, source: [1, 1, 1, 1], destination: [2, 2, 2, 2], sourcePort: 1, destinationPort: 2, payload: []).serialize()
        tcp[9] = 6
        XCTAssertNil(UDPPacket(tcp))
    }
}

extension DNSPacketTests {
    func testHandlerBlocksAQuerySynchronously() throws {
        let fixture = try handlerFixture()
        let packet = handlerPacket()
        fixture.queue.sync {
            var reply: UDPPacket?
            let outcome = fixture.handler.handle(Data(packet.serialize())) { data, _ in
                reply = UDPPacket([UInt8](data))
            }
            XCTAssertEqual(outcome, .blocked)
            XCTAssertEqual(reply.map { Array($0.payload[6..<8]) }, [0, 1])
            XCTAssertEqual(reply.map { Array($0.payload.suffix(4)) }, [0, 0, 0, 0])
            XCTAssertNil(fixture.transport.query)
        }
    }

    func testHandlerForwardsAllowlistedParent() throws {
        let fixture = try handlerFixture()
        let packet = handlerPacket()
        fixture.queue.sync {
            fixture.handler.allowlist = ["example.com"]
            XCTAssertEqual(fixture.handler.handle(Data(packet.serialize())) { _, _ in }, .forwarded)
            XCTAssertEqual(fixture.transport.query, Data(packet.payload))
        }
    }

    func testHandlerWrapsUpstreamReplyOnHandlerQueue() throws {
        let fixture = try handlerFixture()
        var packet = handlerPacket()
        packet.family = .ipv6
        packet.source = [0xfd] + [UInt8](repeating: 0, count: 14) + [1]
        packet.destination = [0xfd] + [UInt8](repeating: 0, count: 14) + [2]
        var response = packet.payload
        response[2] |= 0x80
        let expected = packet.reply(with: response)
        let replied = expectation(description: "upstream reply")
        let queue = fixture.queue
        fixture.queue.sync {
            fixture.handler.blocklist = .empty
            XCTAssertEqual(fixture.handler.handle(Data(packet.serialize())) { data, family in
                dispatchPrecondition(condition: .onQueue(queue))
                XCTAssertEqual(family, .ipv6)
                XCTAssertEqual(UDPPacket([UInt8](data)), expected)
                replied.fulfill()
            }, .forwarded)
        }
        try XCTUnwrap(fixture.transport.completion)(Data(response), nil)
        wait(for: [replied], timeout: 1)
    }

    func testHandlerReturnsSERVFAILWhenUpstreamFails() throws {
        let fixture = try handlerFixture()
        let packet = handlerPacket()
        let replied = expectation(description: "SERVFAIL reply")
        fixture.queue.sync {
            fixture.handler.blocklist = .empty
            XCTAssertEqual(fixture.handler.handle(Data(packet.serialize())) { data, _ in
                let reply = UDPPacket([UInt8](data))
                XCTAssertEqual(reply.map { $0.payload[3] & 0x0F }, 2)
                XCTAssertEqual(reply.map { Array($0.payload.prefix(2)) }, Array(packet.payload.prefix(2)))
                replied.fulfill()
            }, .forwarded)
        }
        try XCTUnwrap(fixture.transport.completion)(nil, nil)
        wait(for: [replied], timeout: 1)
    }

    func testHandlerIgnoresNonDNSPacket() throws {
        let fixture = try handlerFixture()
        var packet = handlerPacket()
        packet.destinationPort = 54
        fixture.queue.sync {
            XCTAssertEqual(fixture.handler.handle(Data(packet.serialize())) { _, _ in
                XCTFail("unexpected reply")
            }, .ignored)
            XCTAssertNil(fixture.transport.query)
        }
    }

    private func handlerFixture() throws -> (queue: DispatchQueue, handler: DNSPacketHandler, transport: FakeDNS) {
        let queue = DispatchQueue(label: "dns-handler-tests")
        let transport = FakeDNS()
        var builder = DNSBlocklistBuilder()
        builder.block("example.com")
        let blocklist = try DNSBlocklist(data: builder.build())
        return (queue, DNSPacketHandler(queue: queue, blocklist: blocklist, transport: transport), transport)
    }

    private func handlerPacket() -> UDPPacket {
        UDPPacket(family: .ipv4, source: [10, 0, 0, 2], destination: [198, 18, 0, 2],
                  sourcePort: 54321, destinationPort: 53, payload: makeQuery())
    }
}

private final class FakeDNS: DNSTransport {
    private(set) var query: Data?
    private(set) var completion: ((Data?, Error?) -> Void)?

    func reset() {
        query = nil
        completion = nil
    }

    func send(_ query: Data, completion: @escaping (Data?, Error?) -> Void) {
        self.query = query
        self.completion = completion
    }
}

extension DNSPacketTests {
    func testHandlerMatchesWireReference() throws {
        var builder = DNSBlocklistBuilder()
        builder.block("example.com")
        builder.block("a._service")
        builder.block("com")
        builder.allow("except.example.com")
        let blocklist = try DNSBlocklist(data: builder.build())
        // The public set is case-sensitive and retains trailing dots.
        let allowlist: Set<String> = ["allowed.example.com", "UPPER.example.com", "dot.example.com.", ""]
        let queue = DispatchQueue(label: "dns-wire-reference")
        let transport = FakeDNS()
        var failedName: String?
        let handler = DNSPacketHandler(queue: queue, blocklist: blocklist, allowlist: allowlist,
                                       transport: transport) { name, _ in failedName = name }

        let names: [[[UInt8]]] = [
            ["AdS", "ExAmPlE", "CoM"], ["x", "allowed", "example", "com"],
            ["upper", "example", "com"], ["dot", "example", "com"],
            ["x", "EXCEPT", "EXAMPLE", "COM"], ["a", "_Service"],
            ["a.example.com."], ["  example.com  "], ["a..com"], ["."],
            ["unblocked", "org"], [], Array(repeating: "a", count: 129),
        ].map { $0.map { Array($0.utf8) } }
        // Exhaust the possible byte values in a label, including whitespace and non-ASCII.
        let labels = names + (0...255).map { [[UInt8($0)], Array("com".utf8)] }
        let upstream = Data((0..<17).map(UInt8.init))
        queue.sync {
            for (index, name) in labels.enumerated() {
                let type: UInt16 = [1, 28, 65][index % 3]
                var payload: [UInt8] = [0x12, 0x34, UInt8(index % 128), 0x70, 0, 2, 0, 0, 0, 0, 0, 1]
                for label in name {
                    payload.append(UInt8(label.count))
                    payload.append(contentsOf: label)
                }
                payload += [0, 0, UInt8(type), 0, 3, 1, 2, 3]  // trailing data
                let ipv6 = index % 2 == 0
                var packet = handlerPacket()
                packet.payload = payload
                if ipv6 {
                    packet.family = .ipv6
                    packet.source = [0xfd] + [UInt8](repeating: 0, count: 14) + [1]
                    packet.destination = [0xfd] + [UInt8](repeating: 0, count: 14) + [2]
                }

                var bytes = packet.serialize()
                if !ipv6 && index % 4 == 1 {
                    bytes[0] = 0x46
                    bytes.insert(contentsOf: [1, 2, 3, 4], at: 20)  // IPv4 options
                }
                var malformed = bytes
                malformed[(ipv6 ? 48 : ((Int(bytes[0]) & 15) * 4 + 8)) + 12] = 0xc0
                let upstreamResponse: Data? = index % 2 == 0 ? upstream : Data([1, 2, 3])
                for candidate in [bytes, malformed, Array(bytes.dropLast())] {
                    transport.reset()
                    failedName = nil
                    let expectedOutcome: DNSPacketHandler.Outcome
                    var expectedReply: Data?
                    var expectedPayload: Data?
                    var expectedFailedName: String?
                    if let parsed = UDPPacket(candidate), let query = DNSQuery(parsed.payload) {
                        let allowed = Domain.suffixes(of: query.name).contains { allowlist.contains(String($0)) }
                        let blocked = !allowed && blocklist.isBlocked(query.name)
                        expectedOutcome = blocked ? .blocked : .forwarded
                        let response: [UInt8]
                        if blocked {
                            response = query.blockedResponse(original: parsed.payload)
                        } else {
                            expectedPayload = Data(parsed.payload)
                            if let upstreamResponse, upstreamResponse.count >= 12 {
                                response = Array(parsed.payload.prefix(2)) + Array(upstreamResponse.dropFirst(2))
                            } else {
                                expectedFailedName = query.name
                                response = query.serverFailure(original: parsed.payload)
                            }
                        }
                        expectedReply = Data(parsed.reply(with: response).serialize())
                    } else {
                        expectedOutcome = .ignored
                    }

                    var actualReply: Data?
                    let input = Data([0xff] + candidate).dropFirst()
                    let actualOutcome = handler.handle(input) { response, family in
                        XCTAssertEqual(family, packet.family)
                        actualReply = response
                    }
                    transport.completion?(upstreamResponse, nil)
                    XCTAssertEqual(actualOutcome, expectedOutcome, "case \(index)")
                    XCTAssertEqual(transport.query, expectedPayload, "case \(index)")
                    XCTAssertEqual(actualReply, expectedReply, "case \(index)")
                    XCTAssertEqual(failedName, expectedFailedName, "case \(index)")
                }
            }
        }
    }
}

final class DoHTransportTests: XCTestCase {
    func testExplicitWarmupUsesCurrentDoHUpstream() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WarmupURLProtocol.self]
        let initial = URL(string: "https://first.example/dns-query")!
        let changed = URL(string: "https://second.example/dns-query")!
        let startup = expectation(description: "startup warmup")
        let upstreamChange = expectation(description: "upstream change warmup")

        WarmupURLProtocol.onRequest = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/dns-message")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/dns-message")
            switch request.url {
            case initial: startup.fulfill()
            case changed: upstreamChange.fulfill()
            default: XCTFail("Unexpected warmup URL: \(String(describing: request.url))")
            }
        }
        defer { WarmupURLProtocol.onRequest = nil }

        let transport = DoHTransport(upstream: initial, configuration: configuration)
        defer { transport.invalidateAndCancel() }
        transport.warmConnection()
        wait(for: [startup], timeout: 2)
        transport.upstream = changed
        transport.warmConnection()
        wait(for: [upstreamChange], timeout: 2)
    }
}

private final class WarmupURLProtocol: URLProtocol {
    static var onRequest: ((URLRequest) -> Void)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.onRequest?(request)
        client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
    }

    override func stopLoading() {}
}
