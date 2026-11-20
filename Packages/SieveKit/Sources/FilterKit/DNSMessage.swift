import Foundation

/// Minimal DNS wire-format support: parse the question of a query and synthesize
/// "blocked" answers. Everything else is forwarded upstream untouched.
public struct DNSQuery: Equatable, Sendable {
    public var id: UInt16
    public var flags: UInt16
    public var name: String
    public var type: UInt16
    public var qclass: UInt16
    /// Byte range of the question section (name + type + class) in the original message.
    public var questionRange: Range<Int>

    public static let typeA: UInt16 = 1
    public static let typeAAAA: UInt16 = 28

    /// Parses the first question. Returns nil for responses or malformed messages.
    public init?(_ msg: [UInt8]) {
        guard msg.count >= 12 else { return nil }
        id = UInt16(msg[0]) << 8 | UInt16(msg[1])
        flags = UInt16(msg[2]) << 8 | UInt16(msg[3])
        let qdcount = UInt16(msg[4]) << 8 | UInt16(msg[5])
        guard flags & 0x8000 == 0, qdcount >= 1 else { return nil }  // must be a query

        var labels: [String] = []
        var i = 12
        while true {
            guard i < msg.count else { return nil }
            let len = Int(msg[i])
            if len == 0 { i += 1; break }
            guard len & 0xC0 == 0, i + 1 + len <= msg.count else { return nil }  // no compression in queries
            guard let label = String(bytes: msg[(i + 1)..<(i + 1 + len)], encoding: .ascii) else { return nil }
            labels.append(label)
            i += 1 + len
        }
        guard i + 4 <= msg.count else { return nil }
        name = labels.joined(separator: ".").lowercased()
        type = UInt16(msg[i]) << 8 | UInt16(msg[i + 1])
        qclass = UInt16(msg[i + 2]) << 8 | UInt16(msg[i + 3])
        questionRange = 12..<(i + 4)
    }

    /// Response for a blocked name: `0.0.0.0` / `::` for A/AAAA, empty NOERROR otherwise.
    public func blockedResponse(original msg: [UInt8], ttl: UInt32 = 300) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(questionRange.upperBound + 28)
        out += [UInt8(id >> 8), UInt8(id & 0xFF)]
        let rd = flags & 0x0100
        let opcode = flags & 0x7800
        let responseFlags: UInt16 = 0x8000 | opcode | rd | 0x0080  // QR, RA, RCODE=0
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
        let responseFlags: UInt16 = 0x8000 | (flags & 0x7900) | 0x0080 | 2
        out += [UInt8(responseFlags >> 8), UInt8(responseFlags & 0xFF), 0, 1, 0, 0, 0, 0, 0, 0]
        out += msg[questionRange]
        return out
    }
}
