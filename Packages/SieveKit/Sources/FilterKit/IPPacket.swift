import Foundation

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
            let addresses = Self.checksumSum(UnsafeRawBufferPointer(out), start: addressStart, end: headerCount)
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

            let udp = Self.checksumSum(UnsafeRawBufferPointer(out), start: headerCount, end: total)
            let checksum = Self.foldChecksum(addresses + udp + UInt32(udpLength) + 17)
            out.putBE(checksum == 0 ? 0xffff : checksum, at: headerCount + 6)
        }
        return result
    }

    static func checksumSum(_ bytes: UnsafeRawBufferPointer, start: Int, end: Int) -> UInt32 {
        guard let base = bytes.baseAddress else { return 0 }
        var sum: UInt32 = 0
        var position = start
        while position + 1 < end {
            sum &+= UInt32(UInt16(bigEndian: base.loadUnaligned(fromByteOffset: position, as: UInt16.self)))
            position += 2
        }
        if position < end { sum &+= UInt32(bytes[position]) << 8 }
        return sum
    }

    static func foldChecksum(_ initial: UInt32) -> UInt16 {
        var sum = initial
        while sum >> 16 != 0 { sum = (sum & 0xffff) + (sum >> 16) }
        return ~UInt16(sum)
    }
}
