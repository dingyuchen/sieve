import Foundation

extension String {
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
