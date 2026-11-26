import Foundation

/// Compact on-disk domain blocklist for the packet tunnel.
///
/// Network extensions are limited to ~50 MB of memory, so domains are stored as
/// sorted 64-bit FNV-1a hashes (8 bytes each: 1M domains ≈ 8 MB) and the file is
/// memory-mapped. Lookups use a prefix index and binary-search each suffix.
///
/// Layout (little endian):
///   "SVDN" | u32 version | u32 blockedCount | u32 allowedCount | u64[blocked] | u64[allowed]
///
/// Version 2 leaves the user allowlist to the tunnel, which applies live settings.
public struct DNSBlocklist: Sendable {
    public static let magic: [UInt8] = Array("SVDN".utf8)
    public static let version: UInt32 = 2
    static let headerSize = 16

    private static let bucketBits = 12
    private static let bucketCount = 1 << bucketBits
    private let data: Data
    private let blockedBuckets: [Int]
    public let blockedCount: Int
    public let allowedCount: Int

    public enum LoadError: Error { case badHeader, truncated, unsorted }

    public init(data: Data) throws {
        guard data.count >= Self.headerSize, Array(data.prefix(4)) == Self.magic else { throw LoadError.badHeader }
        guard data.readUInt32LE(at: 4) == Self.version else { throw LoadError.badHeader }
        blockedCount = Int(data.readUInt32LE(at: 8))
        allowedCount = Int(data.readUInt32LE(at: 12))
        guard data.count == Self.headerSize + 8 * (blockedCount + allowedCount) else { throw LoadError.truncated }
        self.data = data
        let count = blockedCount
        let allowed = allowedCount
        blockedBuckets = try data.withUnsafeBytes { bytes in
            // bounds[b] is the first index whose top 12 bits are ≥ b.
            var bounds = [Int](repeating: count, count: Self.bucketCount + 1)
            var bucket = 0
            var previous: UInt64 = 0
            for index in 0..<count {
                let hash = Self.hash(at: index, offset: Self.headerSize, in: bytes)
                guard hash >= previous else { throw LoadError.unsorted }
                previous = hash
                let prefix = Self.bucket(for: hash)
                while bucket <= prefix {
                    bounds[bucket] = index
                    bucket += 1
                }
            }
            previous = 0
            let allowedOffset = Self.headerSize + 8 * count
            for index in 0..<allowed {
                let hash = Self.hash(at: index, offset: allowedOffset, in: bytes)
                guard hash >= previous else { throw LoadError.unsorted }
                previous = hash
            }
            return bounds
        }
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
        return hashes.withUnsafeBufferPointer { isBlocked(hashes: $0) }
    }

    func isBlocked(hashes: UnsafeBufferPointer<UInt64>) -> Bool {
        data.withUnsafeBytes { bytes in
            if allowedCount > 0 {
                let offset = Self.headerSize + 8 * blockedCount
                for hash in hashes where Self.contains(hash, offset: offset, in: bytes, low: 0, high: allowedCount) {
                    return false
                }
            }
            return blockedBuckets.withUnsafeBufferPointer { buckets in
                for hash in hashes {
                    let bucket = Self.bucket(for: hash)
                    let low = buckets[bucket]
                    let high = buckets[bucket + 1]
                    if Self.contains(hash, offset: Self.headerSize, in: bytes, low: low, high: high) {
                        return true
                    }
                }
                return false
            }
        }
    }

    @inline(__always)
    private static func bucket(for hash: UInt64) -> Int {
        Int(hash >> (UInt64.bitWidth - bucketBits))
    }

    @inline(__always)
    private static func hash(at index: Int, offset: Int, in bytes: UnsafeRawBufferPointer) -> UInt64 {
        UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + index * 8, as: UInt64.self))
    }

    @inline(__always)
    private static func contains(_ hash: UInt64, offset: Int, in bytes: UnsafeRawBufferPointer,
                                 low: Int, high: Int) -> Bool {
        var low = low
        var high = high - 1
        while low <= high {
            let mid = (low + high) / 2
            let value = Self.hash(at: mid, offset: offset, in: bytes)
            if value == hash { return true }
            if value < hash { low = mid + 1 } else { high = mid - 1 }
        }
        return false
    }
}

/// Builds a `DNSBlocklist` from hosts files, plain domain lists and `||domain^` adblock rules.
public struct DNSBlocklistBuilder: Sendable {
    private var blocked = Set<UInt64>()
    private var allowed = Set<UInt64>()
    public private(set) var skipped = 0
    /// Accepted blocking entries, including duplicates.
    public private(set) var blockingEntryCount = 0

    public init() {}

    public var blockedCount: Int { blocked.count }

    public mutating func block(_ domain: String) {
        blocked.insert(fnv1a64(Domain.normalize(domain).utf8))
        blockingEntryCount += 1
    }
    public mutating func allow(_ domain: String) { allowed.insert(fnv1a64(Domain.normalize(domain).utf8)) }

    private static let hostsSinks: Set<String> = ["0.0.0.0", "127.0.0.1", "::", "::1", "0", "::0"]
    private static let ignoredHosts: Set<String> = [
        "localhost", "localhost.localdomain", "local", "broadcasthost", "ip6-localhost",
        "ip6-loopback", "0.0.0.0",
    ]

    public mutating func add(listText: String) {
        var conditions = ListConditions()
        listText.forEachLine { raw in
            let line = raw.trimmingWhitespace()
            if line.hasPrefix("!#") {
                conditions.apply(line)
            } else if conditions.isActive {
                add(trimmed: line)
            }
        }
    }

    public mutating func add(line raw: String) {
        add(trimmed: raw[...].trimmingWhitespace())
    }

    // Syntax characters are found by byte. Trimming and host normalization are Unicode-aware.
    private mutating func add(trimmed: String) {
        var line = trimmed[...].utf8
        func starts(with prefix: String) -> Bool { line.starts(with: prefix.utf8) }
        if line.isEmpty || starts(with: "!") || starts(with: "#") || starts(with: "[") { return }

        var isException = false
        if starts(with: "@@") { isException = true; line = line.dropFirst(2) }

        if starts(with: "||") {
            var body = line.dropFirst(2)
            if let dollar = body.firstIndex(of: UInt8(ascii: "$")) {
                let options = body[body.index(after: dollar)...].split(separator: UInt8(ascii: ","), omittingEmptySubsequences: false)
                // Only plain blocking modifiers keep the rule's meaning at the DNS level.
                guard options.allSatisfy({ $0.elementsEqual("important".utf8) }) else { skipped += 1; return }
                body = body[..<dollar]
            }
            // AdGuard DNS uses ^| to anchor rules to the whole hostname.
            if body.suffix(2).elementsEqual("^|".utf8) {
                body = body.dropLast(2)
            } else if body.last == UInt8(ascii: "^") {
                body = body.dropLast()
            } else {
                skipped += 1
                return
            }
            insert(String(Substring(body)), exception: isException)
            return
        }
        if isException { skipped += 1; return }

        // Hosts file or plain domain list. Only these have inline `#` comments; in an adblock
        // rule above, `#` is part of the URL pattern.
        if let hash = line.firstIndex(of: UInt8(ascii: "#")) {
            let suffix = line[line.index(after: hash)...]
            // A cosmetic rule such as example.com##.ad is never a plain domain.
            let marker = suffix.prefix { "#@$?%^".utf8.contains($0) }
            let prefix = line[..<hash]
            if marker.contains(UInt8(ascii: "#")), !prefix.contains(where: { $0 == 0x20 || $0 == 0x09 }) {
                skipped += 1
                return
            }
            line = prefix
        }
        let parts = line.split(whereSeparator: { $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") }).map { String(Substring($0)) }
        if parts.count >= 2, Self.hostsSinks.contains(parts[0]) {
            for host in parts.dropFirst() { insert(host, exception: false) }
        } else if parts.count == 1 {
            insert(parts[0], exception: false)
        } else {
            skipped += 1
        }
    }

    private mutating func insert(_ raw: String, exception: Bool) {
        let host = Domain.normalize(raw)
        guard Domain.isValidHostname(host), host.utf8.contains(UInt8(ascii: ".")), !Self.ignoredHosts.contains(host) else {
            skipped += 1
            return
        }
        let hash = fnv1a64(host.utf8)
        if exception {
            allowed.insert(hash)
        } else {
            blocked.insert(hash)
            blockingEntryCount += 1
        }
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

    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
