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
