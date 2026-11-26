import Foundation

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
