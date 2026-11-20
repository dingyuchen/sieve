import Foundation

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
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < bytes.count {
            sum += UInt32(bytes[i]) << 8 | UInt32(bytes[i + 1])
            i += 2
        }
        if i < bytes.count { sum += UInt32(bytes[i]) << 8 }
        while sum >> 16 != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
        return ~UInt16(sum)
    }
}
