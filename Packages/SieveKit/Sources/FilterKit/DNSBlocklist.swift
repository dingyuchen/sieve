import Foundation

/// Compact on-disk domain blocklist for the packet tunnel.
///
/// Network extensions are limited to ~50 MB of memory, so domains are stored as
/// sorted 64-bit FNV-1a hashes (8 bytes each: 1M domains ≈ 8 MB) and the file is
/// memory-mapped. Lookups binary-search each suffix of the queried name.
///
/// Layout (little endian):
///   "SVDN" | u32 version | u32 blockedCount | u32 allowedCount | u64[blocked] | u64[allowed]
///
/// Version 2 leaves the user allowlist to the tunnel, which applies live settings.
public struct DNSBlocklist: Sendable {
    public static let magic: [UInt8] = Array("SVDN".utf8)
    public static let version: UInt32 = 2
    static let headerSize = 16

    private let data: Data
    public let blockedCount: Int
    public let allowedCount: Int

    public enum LoadError: Error { case badHeader, truncated }

    public init(data: Data) throws {
        guard data.count >= Self.headerSize, Array(data.prefix(4)) == Self.magic else { throw LoadError.badHeader }
        guard data.readUInt32LE(at: 4) == Self.version else { throw LoadError.badHeader }
        blockedCount = Int(data.readUInt32LE(at: 8))
        allowedCount = Int(data.readUInt32LE(at: 12))
        guard data.count == Self.headerSize + 8 * (blockedCount + allowedCount) else { throw LoadError.truncated }
        self.data = data
    }

    public init(contentsOf url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .alwaysMapped))
    }

    public static let empty = try! DNSBlocklist(data: DNSBlocklistBuilder().build())

    /// True if the name or any parent domain is blocked and none is allowlisted.
    public func isBlocked(_ name: String) -> Bool {
        let host = Domain.normalize(name)
        guard !host.isEmpty else { return false }
        let hashes = Domain.suffixes(of: host).map { fnv1a64($0.utf8) }
        if hashes.contains(where: { contains($0, offset: Self.headerSize + 8 * blockedCount, count: allowedCount) }) {
            return false
        }
        return hashes.contains(where: { contains($0, offset: Self.headerSize, count: blockedCount) })
    }

    private func contains(_ hash: UInt64, offset: Int, count: Int) -> Bool {
        var lo = 0, hi = count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let value = data.readUInt64LE(at: offset + mid * 8)
            if value == hash { return true }
            if value < hash { lo = mid + 1 } else { hi = mid - 1 }
        }
        return false
    }
}

/// Builds a `DNSBlocklist` from hosts files, plain domain lists and `||domain^` adblock rules.
public struct DNSBlocklistBuilder: Sendable {
    private var blocked = Set<UInt64>()
    private var allowed = Set<UInt64>()
    public private(set) var skipped = 0

    public init() {}

    public var blockedCount: Int { blocked.count }

    public mutating func block(_ domain: String) { blocked.insert(fnv1a64(Domain.normalize(domain).utf8)) }
    public mutating func allow(_ domain: String) { allowed.insert(fnv1a64(Domain.normalize(domain).utf8)) }

    private static let hostsSinks: Set<String> = ["0.0.0.0", "127.0.0.1", "::", "::1", "0", "::0"]
    private static let ignoredHosts: Set<String> = [
        "localhost", "localhost.localdomain", "local", "broadcasthost", "ip6-localhost",
        "ip6-loopback", "0.0.0.0",
    ]

    public mutating func add(listText: String) {
        listText.forEachLine { line in
            let handled = line.utf8.withContiguousStorageIfAvailable { addASCII(line: $0) } ?? false
            if !handled { add(line: String(line)) }
        }
    }

    public mutating func add(line raw: String) {
        var raw = raw
        if raw.withUTF8({ addASCII(line: $0) }) { return }
        var line = Substring(raw.trimmingCharacters(in: .whitespaces))
        if line.isEmpty || line.hasPrefix("!") || line.hasPrefix("#") || line.hasPrefix("[") { return }
        if let hash = line.firstIndex(of: "#") { line = line[..<hash] }  // inline hosts comments

        var isException = false
        if line.hasPrefix("@@") { isException = true; line = line.dropFirst(2) }

        if line.hasPrefix("||") {
            var body = line.dropFirst(2)
            if let dollar = body.firstIndex(of: "$") {
                let options = body[body.index(after: dollar)...].split(separator: ",")
                // Only plain blocking modifiers keep the rule's meaning at the DNS level.
                guard options.allSatisfy({ $0 == "important" }) else { skipped += 1; return }
                body = body[..<dollar]
            }
            if body.hasSuffix("^|") { body = body.dropLast(2) } else if body.hasSuffix("^") { body = body.dropLast() }
            insert(String(body), exception: isException)
            return
        }
        if isException { skipped += 1; return }

        let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        if parts.count >= 2, Self.hostsSinks.contains(String(parts[0])) {
            for host in parts.dropFirst() { insert(String(host), exception: false) }
        } else if parts.count == 1 {
            insert(String(parts[0]), exception: false)
        } else {
            skipped += 1
        }
    }

    private static let asciiHostsSinks = hostsSinks.map { Array($0.utf8) }
    private static let asciiIgnoredHosts = ignoredHosts.map { Array($0.utf8) }

    /// `add(line:)` for an ASCII line, on its bytes. Returns false, doing nothing, if the
    /// line isn't ASCII: `add(line:)` then handles it with Unicode-aware string operations.
    private mutating func addASCII(line bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard bytes.allSatisfy({ $0 < 0x80 }) else { return false }
        // Trim as `.whitespaces` does: its only ASCII members are space and tab.
        func isBlank(_ byte: UInt8) -> Bool { byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") }
        var lo = 0, hi = bytes.count
        while lo < hi, isBlank(bytes[lo]) { lo += 1 }
        while hi > lo, isBlank(bytes[hi - 1]) { hi -= 1 }
        guard lo < hi else { return true }
        switch bytes[lo] {
        case UInt8(ascii: "!"), UInt8(ascii: "#"), UInt8(ascii: "["): return true
        default: break
        }
        if let hash = bytes[lo..<hi].firstIndex(of: UInt8(ascii: "#")) { hi = hash }  // inline hosts comments

        var isException = false
        if hi - lo >= 2, bytes[lo] == UInt8(ascii: "@"), bytes[lo + 1] == UInt8(ascii: "@") { isException = true; lo += 2 }

        if hi - lo >= 2, bytes[lo] == UInt8(ascii: "|"), bytes[lo + 1] == UInt8(ascii: "|") {
            let start = lo + 2
            var end = hi
            if let dollar = bytes[start..<end].firstIndex(of: UInt8(ascii: "$")) {
                // Only plain blocking modifiers keep the rule's meaning at the DNS level.
                let options = bytes[(dollar + 1)..<end].split(separator: UInt8(ascii: ","))
                guard options.allSatisfy({ $0.elementsEqual("important".utf8) }) else { skipped += 1; return true }
                end = dollar
            }
            if end - start >= 2, bytes[end - 2] == UInt8(ascii: "^"), bytes[end - 1] == UInt8(ascii: "|") {
                end -= 2
            } else if end > start, bytes[end - 1] == UInt8(ascii: "^") {
                end -= 1
            }
            insert(ascii: bytes[start..<end], exception: isException)
            return true
        }
        if isException { skipped += 1; return true }

        let parts = bytes[lo..<hi].split(whereSeparator: isBlank)
        if parts.count >= 2, Self.asciiHostsSinks.contains(where: { $0.elementsEqual(parts[0]) }) {
            for host in parts.dropFirst() { insert(ascii: host, exception: false) }
        } else if parts.count == 1 {
            insert(ascii: parts[0], exception: false)
        } else {
            skipped += 1
        }
        return true
    }

    /// `insert(_:exception:)` for ASCII bytes: normalises, validates and hashes in place.
    private mutating func insert(ascii raw: Slice<UnsafeBufferPointer<UInt8>>, exception: Bool) {
        // Domain.normalize: trim whitespace and newlines, lowercase, drop trailing dots.
        var lo = raw.startIndex, hi = raw.endIndex
        func isSpace(_ byte: UInt8) -> Bool { byte == UInt8(ascii: " ") || (0x09...0x0D).contains(byte) }
        while lo < hi, isSpace(raw[lo]) { lo += 1 }
        while hi > lo, isSpace(raw[hi - 1]) { hi -= 1 }
        while hi > lo, raw[hi - 1] == UInt8(ascii: ".") { hi -= 1 }
        let host = raw[lo..<hi].lazy.map { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) ? $0 | 0x20 : $0 }
        guard Domain.isValidHostname(utf8: host), host.contains(UInt8(ascii: ".")),
              !Self.asciiIgnoredHosts.contains(where: { $0.elementsEqual(host) }) else {
            skipped += 1
            return
        }
        if exception { allowed.insert(fnv1a64(host)) } else { blocked.insert(fnv1a64(host)) }
    }

    private mutating func insert(_ raw: String, exception: Bool) {
        let host = Domain.normalize(raw)
        guard Domain.isValidHostname(host), host.contains("."), !Self.ignoredHosts.contains(host) else {
            skipped += 1
            return
        }
        if exception { allow(host) } else { block(host) }
    }

    public func build() -> Data {
        var data = Data(capacity: DNSBlocklist.headerSize + 8 * (blocked.count + allowed.count))
        data.append(contentsOf: DNSBlocklist.magic)
        data.appendLE(DNSBlocklist.version)
        data.appendLE(UInt32(blocked.count))
        data.appendLE(UInt32(allowed.count))
        for h in blocked.sorted() { data.appendLE(h) }
        for h in allowed.sorted() { data.appendLE(h) }
        return data
    }
}

@inline(__always)
func fnv1a64<S: Sequence>(_ bytes: S) -> UInt64 where S.Element == UInt8 {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for b in bytes {
        hash ^= UInt64(b)
        hash = hash &* 0x0000_0100_0000_01b3
    }
    return hash
}

extension Data {
    func readUInt32LE(at offset: Int) -> UInt32 {
        withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }

    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
