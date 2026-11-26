import Foundation

/// A rolling budget for `SFSafariSettings.openExtensionsSettings` requests, shared by every
/// button that opens Safari's extension settings.
///
/// iOS refuses these requests once an app makes too many of them. Apple documents neither
/// the limit nor an error code for it; developers and our own probes saw two per 60 seconds,
/// so Sieve stays within that and offers the manual path instead of asking iOS again.
/// Each request counts when it is sent, whatever its outcome, and the count survives a
/// relaunch because relaunching does not restore the system's budget.
public struct SafariSettingsRequestBudget: Equatable {
    public static let limit = 2
    public static let window: TimeInterval = 60
    static let defaultsKey = "safariSettingsRequestTimes"

    /// Send times of the requests that may still count against the limit, oldest first.
    public private(set) var requests: [Date]

    public init(requests: [Date] = []) {
        self.requests = requests.sorted()
    }

    /// Requests still allowed right now.
    public func remaining(at now: Date = Date()) -> Int {
        max(0, Self.limit - counted(at: now).count)
    }

    /// When the next request is allowed, or `nil` if one is allowed now.
    public func nextAvailable(at now: Date = Date()) -> Date? {
        let counted = counted(at: now)
        guard counted.count >= Self.limit else { return nil }
        // Requests leave the window oldest first; this one leaving frees a request.
        return counted[counted.count - Self.limit].addingTimeInterval(Self.window)
    }

    /// Counts a request about to be sent. Returns `false`, counting nothing, when the budget is spent.
    public mutating func spend(at now: Date = Date()) -> Bool {
        prune(at: now)
        guard requests.count < Self.limit else { return false }
        requests = (requests + [now]).sorted()
        return true
    }

    public mutating func prune(at now: Date = Date()) {
        requests = counted(at: now)
    }

    /// Requests sent less than a window ago. A send time more than a window in the future
    /// means the clock moved back a long way; it is dropped rather than blocking for that long.
    private func counted(at now: Date) -> [Date] {
        requests.filter { abs($0.timeIntervalSince(now)) < Self.window }
    }

    // MARK: Persistence

    public static func load(defaults: UserDefaults = .standard, at now: Date = Date()) -> SafariSettingsRequestBudget {
        let times = defaults.array(forKey: defaultsKey) as? [Double] ?? []
        var budget = SafariSettingsRequestBudget(requests: times.map(Date.init(timeIntervalSince1970:)))
        budget.prune(at: now)
        if budget.requests.count != times.count { budget.save(defaults: defaults) }
        return budget
    }

    public func save(defaults: UserDefaults = .standard) {
        defaults.set(requests.map(\.timeIntervalSince1970), forKey: Self.defaultsKey)
    }
}
