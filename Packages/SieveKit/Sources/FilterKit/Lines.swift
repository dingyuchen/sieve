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
