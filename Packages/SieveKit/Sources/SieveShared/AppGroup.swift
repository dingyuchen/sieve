import Foundation

/// Identifiers shared by the app and packet tunnel. Values come from Info.plist
/// keys populated by build settings (see project.yml), so changing the bundle
/// prefix in one place updates every target.
public enum AppGroup {
    public static var identifier: String {
        Bundle.main.object(forInfoDictionaryKey: "SieveAppGroupIdentifier") as? String ?? "group.com.example.sieve"
    }

    public static var appBundleIdentifier: String {
        Bundle.main.object(forInfoDictionaryKey: "SieveAppBundleIdentifier") as? String ?? "com.example.sieve"
    }

    public static var packetTunnelIdentifier: String { "\(appBundleIdentifier).tunnel" }

    /// The shared container, or a private fallback when the entitlement is missing
    /// (unit tests, unsigned simulator builds).
    public static var containerURL: URL {
        if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) {
            return url
        }
        let fallback = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SieveFallbackGroup", isDirectory: true)
        try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    public static var userDefaults: UserDefaults {
        UserDefaults(suiteName: identifier) ?? .standard
    }
}

/// File layout inside the App Group container.
public struct SharedPaths: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }
    public static var current: SharedPaths { SharedPaths(root: AppGroup.containerURL) }

    public var settings: URL { root.appendingPathComponent("settings.json") }
    public var listsDirectory: URL { root.appendingPathComponent("lists", isDirectory: true) }
    public var dnsBlocklist: URL { root.appendingPathComponent("dns.bin") }

    public func listText(id: String) -> URL { listsDirectory.appendingPathComponent("\(id).txt") }
    func listText(id: String, digest: String) -> URL { listText(id: "\(id)-\(digest)") }
    public var downloads: URL { root.appendingPathComponent("downloads.json") }
    public var build: URL { root.appendingPathComponent("build.json") }

    public func createDirectories() throws {
        try FileManager.default.createDirectory(at: listsDirectory, withIntermediateDirectories: true)
    }

    /// Removes files left by earlier releases that supported Safari extensions.
    public func removeLegacySafariFiles() {
        for name in ["shards", "advanced.json", "served", "good", "safari.json", "safari-website-access"] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }
}
