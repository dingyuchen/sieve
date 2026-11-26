import Foundation

extension Error {
    /// Only "no such file" (an unreadable or inaccessible file is not missing).
    var isNoSuchFile: Bool {
        guard let error = self as? CocoaError else { return false }
        return error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
    }
}
