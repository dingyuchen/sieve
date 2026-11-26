import Foundation

extension StringProtocol where SubSequence == Substring {
    /// Calls `body` for each line (split on `\n`, `\r\n` or `\r`) without building an array.
    @inlinable
    func forEachLine(_ body: (Substring) throws -> Void) rethrows {
        let bytes = utf8
        let end = bytes.endIndex
        var start = bytes.startIndex
        var index = start
        while index < end {
            let byte = bytes[index]
            if byte != 0x0A && byte != 0x0D {
                bytes.formIndex(after: &index)
                continue
            }

            // CR and LF are ASCII, so their UTF-8 indices can delimit a String slice.
            try body(self[start..<index])
            bytes.formIndex(after: &index)
            if byte == 0x0D && index < end && bytes[index] == 0x0A {
                bytes.formIndex(after: &index)
            }
            start = index
        }
        if start < end { try body(self[start..<end]) }
    }
}

extension String {
    /// Consecutive pieces of about `size` bytes, each cut just after a `\n` so no line is
    /// split. `forEachLine` over the pieces in order sees the same lines as over the string.
    func lineAlignedChunks(size: Int) -> [Substring] {
        var chunks: [Substring] = []
        var start = startIndex
        while utf8.distance(from: start, to: endIndex) > size {
            let target = utf8.index(start, offsetBy: size)
            guard let newline = utf8[target...].firstIndex(of: 0x0A) else { break }
            let end = utf8.index(after: newline)
            chunks.append(self[start..<end])
            start = end
        }
        if start < endIndex { chunks.append(self[start...]) }
        return chunks
    }

    /// The lines (as `forEachLine` splits them) that contain the ASCII `needle`, each once.
    func linesContaining(_ needle: StaticString) -> [Substring] {
        var lines: [Substring] = []
        var rest = self[...]
        while let match = rest.utf8Range(of: needle) {
            let isBreak = { (byte: UInt8) in byte == 0x0A || byte == 0x0D }
            let start = utf8[..<match.lowerBound].lastIndex(where: isBreak).map { utf8.index(after: $0) } ?? startIndex
            let end = utf8[match.upperBound...].firstIndex(where: isBreak) ?? endIndex
            lines.append(self[start..<end])
            rest = self[end...]
        }
        return lines
    }
}
