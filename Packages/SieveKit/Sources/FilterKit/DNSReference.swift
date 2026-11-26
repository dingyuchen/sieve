import Foundation

// Straightforward reference implementation used by tests and sievebench to check the wire-level fast path.

extension DNSQuery {
    /// Response for a blocked name: `0.0.0.0` / `::` for A/AAAA, empty NOERROR otherwise.
    public func blockedResponse(original msg: [UInt8], ttl: UInt32 = UInt32(DNSWire.blockedAnswerTTL)) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(questionRange.upperBound + 28)
        out += [UInt8(id >> 8), UInt8(id & 0xFF)]
        let rd = flags & DNSWire.recursionDesired
        let opcode = flags & DNSWire.opcode
        let responseFlags: UInt16 = DNSWire.response | opcode | rd | DNSWire.recursionAvailable  // QR, RA, RCODE=0
        out += [UInt8(responseFlags >> 8), UInt8(responseFlags & 0xFF)]

        let answerLength: Int?
        switch type {
        case Self.typeA: answerLength = 4
        case Self.typeAAAA: answerLength = 16
        default: answerLength = nil
        }
        out += [0, 1]                                   // QDCOUNT
        out += [0, answerLength == nil ? 0 : 1]         // ANCOUNT
        out += [0, 0, 0, 0]                             // NSCOUNT, ARCOUNT
        out += msg[questionRange]
        if let answerLength {
            out += [0xC0, 0x0C]                         // pointer to the question name
            out += [UInt8(type >> 8), UInt8(type & 0xFF), 0, 1]
            out += [UInt8(ttl >> 24), UInt8((ttl >> 16) & 0xFF), UInt8((ttl >> 8) & 0xFF), UInt8(ttl & 0xFF)]
            out += [0, UInt8(answerLength)]
            out += [UInt8](repeating: 0, count: answerLength)
        }
        return out
    }

    /// SERVFAIL, used when the upstream resolver cannot be reached.
    public func serverFailure(original msg: [UInt8]) -> [UInt8] {
        var out = [UInt8(id >> 8), UInt8(id & 0xFF)]
        let responseFlags: UInt16 = DNSWire.response | (flags & (DNSWire.opcode | DNSWire.recursionDesired))
            | DNSWire.recursionAvailable | DNSWire.serverFailure
        out += [UInt8(responseFlags >> 8), UInt8(responseFlags & 0xFF), 0, 1, 0, 0, 0, 0, 0, 0]
        out += msg[questionRange]
        return out
    }
}

/// A UDP datagram carried in an IPv4 or IPv6 packet, as read from the tunnel interface.
public struct UDPPacket: Equatable, Sendable {
    public enum Family: Sendable { case ipv4, ipv6 }

    public var family: Family
    public var source: [UInt8]
    public var destination: [UInt8]
    public var sourcePort: UInt16
    public var destinationPort: UInt16
    public var payload: [UInt8]

    public init(family: Family, source: [UInt8], destination: [UInt8], sourcePort: UInt16, destinationPort: UInt16, payload: [UInt8]) {
        self.family = family
        self.source = source
        self.destination = destination
        self.sourcePort = sourcePort
        self.destinationPort = destinationPort
        self.payload = payload
    }

    /// Parses an IP packet. Returns nil unless it is an unfragmented UDP datagram.
    public init?(_ p: [UInt8]) {
        guard let first = p.first else { return nil }
        let udpStart: Int
        switch first >> 4 {
        case 4:
            let ihl = Int(first & 0x0F) * 4
            guard ihl >= 20, p.count >= ihl + 8, p[9] == 17 else { return nil }
            let fragment = UInt16(p[6] & 0x3F) << 8 | UInt16(p[7])  // MF flag + offset
            guard fragment == 0 else { return nil }
            family = .ipv4
            source = Array(p[12..<16])
            destination = Array(p[16..<20])
            udpStart = ihl
        case 6:
            guard p.count >= 48, p[6] == 17 else { return nil }  // no extension headers
            family = .ipv6
            source = Array(p[8..<24])
            destination = Array(p[24..<40])
            udpStart = 40
        default:
            return nil
        }
        sourcePort = UInt16(p[udpStart]) << 8 | UInt16(p[udpStart + 1])
        destinationPort = UInt16(p[udpStart + 2]) << 8 | UInt16(p[udpStart + 3])
        let udpLength = Int(UInt16(p[udpStart + 4]) << 8 | UInt16(p[udpStart + 5]))
        guard udpLength >= 8, udpStart + udpLength <= p.count else { return nil }
        payload = Array(p[(udpStart + 8)..<(udpStart + udpLength)])
    }

    /// A reply going back the other way, carrying `payload`.
    public func reply(with payload: [UInt8]) -> UDPPacket {
        UDPPacket(family: family, source: destination, destination: source,
                  sourcePort: destinationPort, destinationPort: sourcePort, payload: payload)
    }

    public func serialize() -> [UInt8] {
        let udpLength = 8 + payload.count
        var udp: [UInt8] = [
            UInt8(sourcePort >> 8), UInt8(sourcePort & 0xFF),
            UInt8(destinationPort >> 8), UInt8(destinationPort & 0xFF),
            UInt8(udpLength >> 8), UInt8(udpLength & 0xFF), 0, 0,
        ]
        udp += payload

        // Pseudo-header for the UDP checksum.
        var pseudo = source + destination
        switch family {
        case .ipv4: pseudo += [0, 17, UInt8(udpLength >> 8), UInt8(udpLength & 0xFF)]
        case .ipv6: pseudo += [0, 0, UInt8(udpLength >> 8), UInt8(udpLength & 0xFF), 0, 0, 0, 17]
        }
        var checksum = Self.checksum(pseudo + udp)
        if checksum == 0 { checksum = 0xFFFF }
        udp[6] = UInt8(checksum >> 8)
        udp[7] = UInt8(checksum & 0xFF)

        switch family {
        case .ipv4:
            let total = 20 + udpLength
            var header: [UInt8] = [
                0x45, 0, UInt8(total >> 8), UInt8(total & 0xFF),
                0, 0, 0x40, 0,  // id, DF
                64, 17, 0, 0,   // TTL, UDP, checksum
            ]
            header += source + destination
            let hc = Self.checksum(header)
            header[10] = UInt8(hc >> 8)
            header[11] = UInt8(hc & 0xFF)
            return header + udp
        case .ipv6:
            var header: [UInt8] = [0x60, 0, 0, 0, UInt8(udpLength >> 8), UInt8(udpLength & 0xFF), 17, 64]
            header += source + destination
            return header + udp
        }
    }

    /// RFC 1071 internet checksum.
    static func checksum(_ bytes: [UInt8]) -> UInt16 {
        bytes.withUnsafeBytes {
            UDPWirePacket.foldChecksum(UDPWirePacket.checksumSum($0, start: 0, end: $0.count))
        }
    }
}
