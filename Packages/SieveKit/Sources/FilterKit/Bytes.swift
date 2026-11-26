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
