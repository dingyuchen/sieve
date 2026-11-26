import Foundation

/// Cross-process signals between the app and its extensions (they share no memory).
public struct DarwinNotification: Sendable {
    public let name: String

    public static let settingsChanged = DarwinNotification(name: "sieve.settings-changed")
    public static let safariWebsiteAccessChanged = DarwinNotification(name: "sieve.safari-website-access-changed")
    public static let dnsBlocklistChanged = DarwinNotification(name: "sieve.dns-blocklist-changed")

    public func post() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, CFNotificationName(name as CFString), nil, nil, true)
    }

    /// Calls `handler` (on an arbitrary thread) whenever the notification is posted.
    /// Keep the returned token alive for as long as you want to observe.
    public func observe(_ handler: @escaping @Sendable () -> Void) -> Observation {
        Observation(name: name, handler: handler)
    }

    public final class Observation: @unchecked Sendable {
        private let name: String
        fileprivate let handler: @Sendable () -> Void

        fileprivate init(name: String, handler: @escaping @Sendable () -> Void) {
            self.name = name
            self.handler = handler
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            CFNotificationCenterAddObserver(center, Unmanaged.passUnretained(self).toOpaque(), { _, observer, _, _, _ in
                guard let observer else { return }
                Unmanaged<Observation>.fromOpaque(observer).takeUnretainedValue().handler()
            }, name as CFString, nil, .deliverImmediately)
        }

        deinit {
            CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                               Unmanaged.passUnretained(self).toOpaque(),
                                               CFNotificationName(name as CFString), nil)
        }
    }
}

/// The packet tunnel alone updates cumulative DNS totals. The app resets its
/// displayed counts by saving the current totals to separate baseline keys.
public enum DNSStats {
    private static let queriesKey = "dns.queries"
    private static let blockedKey = "dns.blocked"
    private static let queriesBaselineKey = "dns.queries.baseline"
    private static let blockedBaselineKey = "dns.blocked.baseline"

    public static func add(queries: Int, blocked: Int, defaults: UserDefaults = AppGroup.userDefaults) {
        defaults.set(defaults.integer(forKey: queriesKey) + queries, forKey: queriesKey)
        defaults.set(defaults.integer(forKey: blockedKey) + blocked, forKey: blockedKey)
    }

    public static func read(defaults: UserDefaults = AppGroup.userDefaults) -> (queries: Int, blocked: Int) {
        let queries = defaults.integer(forKey: queriesKey)
        let blocked = defaults.integer(forKey: blockedKey)
        let queriesBaseline = defaults.integer(forKey: queriesBaselineKey)
        let blockedBaseline = defaults.integer(forKey: blockedBaselineKey)

        // A total below its baseline can occur after stored totals are cleared.
        // Show the current total for that counter in this case.
        return (
            queries: max(0, queries >= queriesBaseline ? queries - queriesBaseline : queries),
            blocked: max(0, blocked >= blockedBaseline ? blocked - blockedBaseline : blocked)
        )
    }

    public static func reset(defaults: UserDefaults = AppGroup.userDefaults) {
        defaults.set(defaults.integer(forKey: queriesKey), forKey: queriesBaselineKey)
        defaults.set(defaults.integer(forKey: blockedKey), forKey: blockedBaselineKey)
    }
}
