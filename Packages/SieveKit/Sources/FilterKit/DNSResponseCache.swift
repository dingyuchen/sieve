import Foundation

/// Walks DNS record envelopes. Compression offsets are relative to the DNS message.
struct DNSRecordReader {
    let bytes: UnsafeRawBufferPointer
    let start: Int
    let end: Int

    func nameEnd(at offset: Int, limit: Int) -> Int? {
        var cursor = offset
        var bound = limit
        var next: Int?
        var length = 0
        while cursor < bound {
            let label = Int(bytes[cursor])
            if label == 0 { return next ?? cursor + 1 }
            if label >= 192 {
                guard cursor + 1 < bound else { return nil }
                let target = start + ((label & 63) << 8) + Int(bytes[cursor + 1])
                guard target >= start + 12, target < cursor else { return nil }
                next = next ?? cursor + 2
                bound = cursor
                cursor = target
            } else {
                length += label + 1
                guard label < 64, length < 255, cursor + 1 + label < bound else { return nil }
                cursor += 1 + label
            }
        }
        return nil
    }

    struct Record {
        let type: UInt16
        let ttlOffset: Int
        let end: Int
    }

    func record(at offset: Int) -> Record? {
        guard let header = nameEnd(at: offset, limit: end), header + 10 <= end else { return nil }
        let next = header + 10 + Int(bytes.uint16BE(at: header + 8))
        guard next <= end else { return nil }
        return Record(type: bytes.uint16BE(at: header), ttlOffset: header + 4, end: next)
    }

    func ttl(at offset: Int) -> UInt32 {
        UInt32(bytes.uint16BE(at: offset)) << 16 | UInt32(bytes.uint16BE(at: offset + 2))
    }

    func queryOptions(question: DNSWireQuestion) -> UInt32? {
        guard question.flags & 0x7800 == 0, bytes.uint16BE(at: start + 4) == 1,
              bytes.uint16BE(at: start + 6) == 0, bytes.uint16BE(at: start + 8) == 0 else { return nil }
        var options = UInt32(question.flags & 0x0110)
        let additional = bytes.uint16BE(at: start + 10)
        if additional == 0 { return question.end == end ? options : nil }
        guard additional == 1, question.end < end, bytes[question.end] == 0,
              let opt = record(at: question.end), opt.type == 41, opt.end == end,
              ttl(at: opt.ttlOffset) & 0xffff0000 == 0 else { return nil }
        // EDNS options can change the response (for example ECS and cookies).
        guard opt.ttlOffset + 6 == end else { return nil }
        options |= ttl(at: opt.ttlOffset) & 0x8000
        return options
    }
}

struct DNSCachedResponse {
    let data: Data
    let ttlOffsets: [UInt16]
    let lifetime: UInt32

    init?(_ data: Data) {
        guard (12...(Int(UInt16.max) - 28)).contains(data.count) else { return nil }
        guard let parsed = data.withUnsafeBytes({ bytes -> (UInt32, [UInt16])? in
            let flags = bytes.uint16BE(at: 2)
            let rcode = flags & 15
            guard flags & 0xfa00 == 0x8000, (rcode == 0 || rcode == 3),
                  bytes.uint16BE(at: 4) == 1 else { return nil }
            let reader = DNSRecordReader(bytes: bytes, start: 0, end: bytes.count)
            guard let questionEnd = reader.nameEnd(at: 12, limit: bytes.count),
                  questionEnd + 4 <= bytes.count else { return nil }
            let questionType = bytes.uint16BE(at: questionEnd)
            var cursor = questionEnd + 4
            let answers = Int(bytes.uint16BE(at: 6))
            let authorityEnd = answers + Int(bytes.uint16BE(at: 8))
            let recordCount = authorityEnd + Int(bytes.uint16BE(at: 10))
            var hasMatchingAnswer = false
            var minimum: UInt32?
            var negativeTTL: UInt32?
            var offsets: [UInt16] = []
            for index in 0..<recordCount {
                guard let record = reader.record(at: cursor) else { return nil }
                cursor = record.end
                let ttl = reader.ttl(at: record.ttlOffset)
                switch record.type {
                case 41:
                    guard index >= authorityEnd, ttl >> 16 == 0 else { return nil }
                    continue
                case 249, 250: // TKEY and TSIG
                    return nil
                default:
                    break
                }
                offsets.append(UInt16(record.ttlOffset))
                if index < authorityEnd {
                    minimum = min(minimum ?? ttl, ttl)
                }
                if index < answers, record.type == questionType || questionType == 255 {
                    hasMatchingAnswer = true
                }
                if index >= answers, index < authorityEnd, record.type == 6 {
                    let rdata = record.ttlOffset + 6
                    guard let secondName = reader.nameEnd(at: rdata, limit: record.end),
                          let fields = reader.nameEnd(at: secondName, limit: record.end),
                          fields + 20 == record.end else { return nil }
                    let lifetime = min(ttl, reader.ttl(at: fields + 16), 300)
                    negativeTTL = min(negativeTTL ?? lifetime, lifetime)
                }
            }
            guard cursor == bytes.count, let minimum else { return nil }
            let negative = rcode == 3 || answers == 0 || (!hasMatchingAnswer && negativeTTL != nil)
            let ttl = negative ? min(negativeTTL ?? 0, minimum) : minimum
            guard ttl > 0 else { return nil }
            return (ttl, offsets)
        }) else { return nil }
        self.data = data
        (lifetime, ttlOffsets) = parsed
    }

    func rewriteTTLs(in output: UnsafeMutableRawBufferPointer, to ttl: UInt32) {
        for offset in ttlOffsets {
            output.putBE(UInt16(ttl >> 16), at: Int(offset))
            output.putBE(UInt16(truncatingIfNeeded: ttl), at: Int(offset) + 2)
        }
    }
}

/// FIFO eviction keeps cache hits read-only. The weak link avoids retaining a cycle.
final class DNSResponseCache {
    final class Entry {
        let hash: Int
        let name: Data
        let options: UInt64
        let response: DNSCachedResponse
        let expiry: ContinuousClock.Instant
        let staleUntil: ContinuousClock.Instant
        weak var previous: Entry?
        var next: Entry?

        init(hash: Int, name: Data, options: UInt64, response: DNSCachedResponse, expiry: ContinuousClock.Instant) {
            self.hash = hash
            self.name = name
            self.options = options
            self.response = response
            self.expiry = expiry
            self.staleUntil = expiry.advanced(by: .seconds(3600))
        }
    }

    private(set) var entries: [Int: Entry] = [:]
    private var oldest: Entry?
    private var newest: Entry?
    private var bytes = 0
    let capacity: Int
    let byteLimit: Int

    init(capacity: Int, byteLimit: Int) {
        self.capacity = capacity
        self.byteLimit = byteLimit
    }

    func insert(_ entry: Entry) {
        guard capacity > 0, entry.response.data.count <= byteLimit else { return }
        if let old = entries[entry.hash] { remove(old) }
        while entries.count >= capacity || bytes + entry.response.data.count > byteLimit {
            guard let oldest else { break }
            remove(oldest)
        }
        entry.previous = newest
        newest?.next = entry
        newest = entry
        if oldest == nil { oldest = entry }
        entries[entry.hash] = entry
        bytes += entry.response.data.count
    }

    func remove(_ entry: Entry) {
        entries.removeValue(forKey: entry.hash)
        bytes -= entry.response.data.count
        if let previous = entry.previous { previous.next = entry.next } else { oldest = entry.next }
        if let next = entry.next { next.previous = entry.previous } else { newest = entry.previous }
        entry.next = nil
    }
}
