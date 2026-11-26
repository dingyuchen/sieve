import Foundation

@usableFromInline
enum DNSWire {
    static let headerSize = 12
    static let a: UInt16 = 1
    static let soa: UInt16 = 6
    static let aaaa: UInt16 = 28
    static let opt: UInt16 = 41
    static let tkey: UInt16 = 249
    static let tsig: UInt16 = 250
    static let any: UInt16 = 255

    static let response: UInt16 = 0x8000
    static let opcode: UInt16 = 0x7800
    static let truncated: UInt16 = 0x0200
    static let recursionDesired: UInt16 = 0x0100
    static let recursionAvailable: UInt16 = 0x0080
    static let checkingDisabled: UInt16 = 0x0010
    static let rcode: UInt16 = 0x000f
    static let dnssecOK: UInt16 = 0x8000
    static let serverFailure: UInt16 = 2
    static let nameError: UInt16 = 3

    static let compressionPointerMask = 0xc0
    static let pointerToQuestion: UInt16 = 0xc00c
    @usableFromInline static let blockedAnswerTTL: UInt16 = 300
}

/// Parses the first DNS question using string operations for unusual names.
public struct DNSQuery: Equatable, Sendable {
    public var id: UInt16
    public var flags: UInt16
    public var name: String
    public var type: UInt16
    public var qclass: UInt16
    /// Byte range of the question section (name + type + class) in the original message.
    public var questionRange: Range<Int>

    public static let typeA = DNSWire.a
    public static let typeAAAA = DNSWire.aaaa

    /// Parses the first question. Returns nil for responses or malformed messages.
    public init?(_ msg: [UInt8]) {
        guard msg.count >= DNSWire.headerSize else { return nil }
        id = UInt16(msg[0]) << 8 | UInt16(msg[1])
        flags = UInt16(msg[2]) << 8 | UInt16(msg[3])
        let qdcount = UInt16(msg[4]) << 8 | UInt16(msg[5])
        guard flags & DNSWire.response == 0, qdcount >= 1 else { return nil }  // must be a query

        var labels: [String] = []
        var i = DNSWire.headerSize
        while true {
            guard i < msg.count else { return nil }
            let len = Int(msg[i])
            if len == 0 { i += 1; break }
            guard len & DNSWire.compressionPointerMask == 0, i + 1 + len <= msg.count else { return nil }  // no compression in queries
            guard let label = String(bytes: msg[(i + 1)..<(i + 1 + len)], encoding: .ascii) else { return nil }
            labels.append(label)
            i += 1 + len
        }
        guard i + 4 <= msg.count else { return nil }
        name = labels.joined(separator: ".").lowercased()
        type = UInt16(msg[i]) << 8 | UInt16(msg[i + 1])
        qclass = UInt16(msg[i + 2]) << 8 | UInt16(msg[i + 3])
        questionRange = DNSWire.headerSize..<(i + 4)
    }

}

/// A lowercase dotted name and its label starts in caller-owned scratch storage.
struct DecodedName {
    // Scratch storage holds the dotted name followed by one byte offset per label.
    static let nameCapacity = 256
    static let labelCapacity = nameCapacity / 2
    static let scratchCapacity = nameCapacity + labelCapacity

    let name: UnsafePointer<UInt8>
    let length: Int
    let labelCount: Int

    var bytes: UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(start: name, count: length)
    }

    @inline(__always)
    func forEachSuffix(_ body: (Int, UnsafeBufferPointer<UInt8>) -> Bool) -> Bool {
        let offsets = name + Self.nameCapacity
        for index in 0..<labelCount {
            let start = Int(offsets[index])
            if !body(index, UnsafeBufferPointer(start: name + start, count: length - start)) {
                return false
            }
        }
        return true
    }
}

/// The first question's wire layout. Offsets are absolute within the IP packet.
struct DNSWireQuestion {
    let start: Int
    let end: Int
    let flags: UInt16
    let type: UInt16
    /// Decodes ordinary names into caller-provided storage. Unusual ASCII names use
    /// DNSQuery's string operations to preserve normalization and suffix behavior.
    init?(_ packet: UnsafeRawBufferPointer, payload: Range<Int>, scratch: UnsafeMutableBufferPointer<UInt8>,
          decodedName: inout DecodedName?) {
        start = payload.lowerBound
        guard payload.count >= DNSWire.headerSize else { return nil }
        flags = packet.uint16BE(at: start + 2)
        guard flags & DNSWire.response == 0, packet.uint16BE(at: start + 4) != 0 else { return nil }

        var cursor = start + DNSWire.headerSize
        let wire = packet.baseAddress!
        let name = scratch.baseAddress!
        let offsets = name.advanced(by: DecodedName.nameCapacity)
        var length = 0
        var labels = 0
        var ordinary = true
        while cursor < payload.upperBound {
            let labelLength = Int(packet[cursor])
            cursor += 1
            if labelLength == 0 {
                guard cursor + 4 <= payload.upperBound else { return nil }
                end = cursor + 4
                type = packet.uint16BE(at: cursor)
                decodedName = ordinary && length > 0
                    ? DecodedName(name: name, length: length, labelCount: labels) : nil
                return
            }
            let labelEnd = cursor + labelLength
            guard labelLength & DNSWire.compressionPointerMask == 0, labelEnd <= payload.upperBound else { return nil }
            if ordinary, length + labelLength + (labels == 0 ? 0 : 1) <= DecodedName.nameCapacity {
                if labels != 0 {
                    name[length] = UInt8(ascii: ".")
                    length += 1
                }
                offsets[labels] = UInt8(length)
                labels += 1
                while cursor < labelEnd {
                    let byte = wire.load(fromByteOffset: cursor, as: UInt8.self)
                    guard byte < 128 else { return nil }
                    let lower = (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte | 0x20 : byte
                    switch lower {
                    case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                         UInt8(ascii: "-"), UInt8(ascii: "_"):
                        name[length] = lower
                    default:
                        ordinary = false
                    }
                    length += 1
                    cursor += 1
                }
            } else {
                ordinary = false
                while cursor < labelEnd {
                    guard packet[cursor] < 128 else { return nil }
                    cursor += 1
                }
            }
        }
        return nil
    }

    func blockedReply(to bytes: UnsafeRawBufferPointer, packet: UDPWirePacket) -> Data {
        let answerLength = type == DNSWire.a ? 4 : type == DNSWire.aaaa ? 16 : 0
        let questionEnd = end - start
        let count = questionEnd + (answerLength == 0 ? 0 : DNSWire.headerSize + answerLength)
        return packet.reply(to: bytes, payloadCount: count) { out in
            writeQuestion(from: bytes, to: out, rcode: 0)
            if answerLength > 0 {
                out[7] = 1
                out.putBE(DNSWire.pointerToQuestion, at: questionEnd)
                out.putBE(type, at: questionEnd + 2)                        // TYPE
                out.putBE(1, at: questionEnd + 4)                           // CLASS IN
                out.putBE(DNSWire.blockedAnswerTTL, at: questionEnd + 8)     // TTL low word
                out.putBE(UInt16(answerLength), at: questionEnd + 10)       // RDLENGTH
            }
        }
    }

    func serverFailureReply(to bytes: UnsafeRawBufferPointer, packet: UDPWirePacket) -> Data {
        packet.reply(to: bytes, payloadCount: end - start) { out in
            writeQuestion(from: bytes, to: out, rcode: DNSWire.serverFailure)
        }
    }

    private func writeQuestion(from bytes: UnsafeRawBufferPointer, to out: UnsafeMutableRawBufferPointer,
                               rcode: UInt16) {
        out.copy(from: bytes, at: start, to: 0, count: 2)
        let replyFlags = DNSWire.response | DNSWire.recursionAvailable
            | (flags & (DNSWire.opcode | DNSWire.recursionDesired)) | rcode
        out.putBE(replyFlags, at: 2)
        out[5] = 1
        let nameStart = start + DNSWire.headerSize
        out.copy(from: bytes, at: nameStart, to: DNSWire.headerSize, count: end - nameStart)
    }
}
