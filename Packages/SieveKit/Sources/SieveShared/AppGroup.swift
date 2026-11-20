import FilterKit
import Foundation

/// Identifiers shared by the app and all extensions. Values come from Info.plist
/// keys populated by build settings (see project.yml), so changing the bundle
/// prefix in one place updates every target.
public enum AppGroup {
    public static var identifier: String {
        Bundle.main.object(forInfoDictionaryKey: "SieveAppGroupIdentifier") as? String ?? "group.com.example.sieve"
    }

    public static var appBundleIdentifier: String {
        Bundle.main.object(forInfoDictionaryKey: "SieveAppBundleIdentifier") as? String ?? "com.example.sieve"
    }

    public static func contentBlockerIdentifier(_ shard: BlockerShard) -> String {
        "\(appBundleIdentifier).blocker.\(shard.rawValue)"
    }

    public static var webExtensionIdentifier: String { "\(appBundleIdentifier).webextension" }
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
    public var shardsDirectory: URL { root.appendingPathComponent("shards", isDirectory: true) }
    public var advancedRules: URL { root.appendingPathComponent("advanced.json") }
    public var dnsBlocklist: URL { root.appendingPathComponent("dns.bin") }

    public func listText(id: String) -> URL { listsDirectory.appendingPathComponent("\(id).txt") }
    public func shard(_ shard: BlockerShard) -> URL { shardsDirectory.appendingPathComponent("\(shard.rawValue).json") }
    public func shardBackup(_ shard: BlockerShard) -> URL { shardsDirectory.appendingPathComponent("\(shard.rawValue).previous.json") }

    public func createDirectories() throws {
        for dir in [listsDirectory, shardsDirectory] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
