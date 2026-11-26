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

/// Offsets into an existing packet. The caller owns the backing bytes.
struct UDPWirePacket {
    let family: UDPPacket.Family
    let udpStart: Int
    let payloadRange: Range<Int>

    init?(_ bytes: UnsafeRawBufferPointer) {
        guard let first = bytes.first else { return nil }
        switch first >> 4 {
        case 4:
            let ihl = Int(first & 0x0f) * 4
            guard ihl >= 20, bytes.count >= ihl + 8, bytes[9] == 17,
                  bytes[6] & 0x3f == 0, bytes[7] == 0 else { return nil }
            family = .ipv4
            udpStart = ihl
        case 6:
            guard bytes.count >= 48, bytes[6] == 17 else { return nil }
            family = .ipv6
            udpStart = 40
        default:
            return nil
        }
        let length = Int(bytes.uint16BE(at: udpStart + 4))
        guard length >= 8, udpStart + length <= bytes.count else { return nil }
        payloadRange = (udpStart + 8)..<(udpStart + length)
    }

    func reply(to bytes: UnsafeRawBufferPointer, payloadCount: Int,
               writePayload: (UnsafeMutableRawBufferPointer) -> Void) -> Data {
        let ipv4 = family == .ipv4
        let headerCount = ipv4 ? 20 : 40
        let udpCount = 8 + payloadCount
        let total = headerCount + udpCount
        let udpLength = UInt16(udpCount)
        var result = Data(count: total)
        result.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            let addressStart = ipv4 ? 12 : 8
            let addressCount = ipv4 ? 4 : 16
            out.copy(from: bytes, at: addressStart + addressCount, to: addressStart, count: addressCount)
            out.copy(from: bytes, at: addressStart, to: addressStart + addressCount, count: addressCount)
            let addresses = Self.checksumSum(out, start: addressStart, end: headerCount)
            if ipv4 {
                let ipLength = UInt16(total)
                out[0] = 0x45
                out.putBE(ipLength, at: 2)
                out[6] = 0x40
                out[8] = 64
                out[9] = 17
                // Version/IHL, DF and TTL/protocol are the only other nonzero words.
                let headerSum = addresses + UInt32(ipLength) + 0x4500 + 0x4000 + 0x4011
                out.putBE(Self.foldChecksum(headerSum), at: 10)
            } else {
                out[0] = 0x60
                out.putBE(udpLength, at: 4)
                out[6] = 17
                out[7] = 64
            }
            out.copy(from: bytes, at: udpStart + 2, to: headerCount, count: 2)
            out.copy(from: bytes, at: udpStart, to: headerCount + 2, count: 2)
            out.putBE(udpLength, at: headerCount + 4)
            writePayload(UnsafeMutableRawBufferPointer(rebasing: out[(headerCount + 8)..<total]))

            let udp = Self.checksumSum(out, start: headerCount, end: total)
            let checksum = Self.foldChecksum(addresses + udp + UInt32(udpLength) + 17)
            out.putBE(checksum == 0 ? 0xffff : checksum, at: headerCount + 6)
        }
        return result
    }

    private static func checksumSum(_ bytes: UnsafeMutableRawBufferPointer, start: Int, end: Int) -> UInt32 {
        let base = bytes.baseAddress!
        var sum: UInt32 = 0
        var position = start
        while position + 1 < end {
            sum &+= UInt32(UInt16(bigEndian: base.loadUnaligned(fromByteOffset: position, as: UInt16.self)))
            position += 2
        }
        if position < end { sum &+= UInt32(bytes[position]) << 8 }
        return sum
    }

    private static func foldChecksum(_ initial: UInt32) -> UInt16 {
        var sum = initial
        while sum >> 16 != 0 { sum = (sum & 0xffff) + (sum >> 16) }
        return ~UInt16(sum)
    }
}

extension UnsafeRawBufferPointer {
    @inline(__always)
    func uint16BE(at offset: Int) -> UInt16 {
        UInt16(bigEndian: loadUnaligned(fromByteOffset: offset, as: UInt16.self))
    }
}

extension UnsafeMutableRawBufferPointer {
    @inline(__always)
    func putBE(_ value: UInt16, at offset: Int) {
        self[offset] = UInt8(value >> 8)
        self[offset + 1] = UInt8(truncatingIfNeeded: value)
    }

    @inline(__always)
    func copy(from source: UnsafeRawBufferPointer, at offset: Int, to destination: Int, count: Int) {
        baseAddress!.advanced(by: destination).copyMemory(from: source.baseAddress!.advanced(by: offset),
                                                         byteCount: count)
    }
}
