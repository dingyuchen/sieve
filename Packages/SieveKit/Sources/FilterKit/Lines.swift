import Foundation

extension String {
    /// Calls `body` for each line (split on `\n`, `\r\n` or `\r`) without building an array.
    @inlinable
    func forEachLine(_ body: (Substring) throws -> Void) rethrows {
        var start = startIndex
        var idx = startIndex
        while idx < endIndex {
            let c = self[idx]
            if c == "\n" || c == "\r" || c == "\r\n" {
                try body(self[start..<idx])
                idx = index(after: idx)
                start = idx
            } else {
                idx = index(after: idx)
            }
        }
        if start < endIndex { try body(self[start..<endIndex]) }
    }
}
