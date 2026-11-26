import Foundation

// Byte-level helpers for the hot paths of parsing and conversion. Filter syntax is ASCII,
// so searching UTF-8 bytes finds the same ASCII needles as searching Characters, without
// grapheme breaking or Foundation's string bridging.

extension StringProtocol {
    /// The first range of the ASCII `needle` in the UTF-8 bytes, as indices into `self`.
    @inlinable
    func utf8Range(of needle: StaticString) -> Range<Index>? {
        let needleCount = needle.utf8CodeUnitCount
        func search(_ bytes: UnsafeBufferPointer<UInt8>) -> Int? {
            guard needleCount <= bytes.count, let base = bytes.baseAddress,
                  let match = memmem(base, bytes.count, needle.utf8Start, needleCount) else { return nil }
            return base.distance(to: match.assumingMemoryBound(to: UInt8.self))
        }
        let offset: Int?
        if let found = utf8.withContiguousStorageIfAvailable(search) {
            offset = found
        } else {
            var copy = String(self)  // bridged strings aren't contiguous
            offset = copy.withUTF8(search)
        }
        guard let offset else { return nil }
        let lower = utf8.index(utf8.startIndex, offsetBy: offset)
        return lower..<utf8.index(lower, offsetBy: needleCount)
    }

    @inlinable
    func utf8Contains(_ needle: StaticString) -> Bool { utf8Range(of: needle) != nil }

    @inlinable
    func utf8Contains(byte: UInt8) -> Bool {
        utf8.withContiguousStorageIfAvailable { memchr($0.baseAddress, Int32(byte), $0.count) != nil }
            ?? utf8.contains(byte)
    }

    @inlinable
    var isASCIIOnly: Bool {
        utf8.withContiguousStorageIfAvailable { $0.allSatisfy { $0 < 0x80 } } ?? utf8.allSatisfy { $0 < 0x80 }
    }
}

extension String {
    /// `trimmingCharacters(in: .whitespaces)`, without its cost when there is nothing to trim.
    @inlinable
    func trimmingWhitespace() -> String {
        guard let first = utf8.first, let last = utf8.last else { return self }
        if (0x21..<0x80).contains(first) && (0x21..<0x80).contains(last) { return self }
        return trimmingCharacters(in: .whitespaces)
    }
}

extension Substring {
    /// `trimmingCharacters(in: .whitespaces)`, without its cost when there is nothing to trim.
    @inlinable
    func trimmingWhitespace() -> String {
        guard let first = utf8.first, let last = utf8.last else { return "" }
        if (0x21..<0x80).contains(first) && (0x21..<0x80).contains(last) { return String(self) }
        return trimmingCharacters(in: .whitespaces)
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
