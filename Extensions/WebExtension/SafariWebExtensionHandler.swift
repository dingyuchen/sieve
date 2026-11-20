import FilterKit
import Foundation
import SafariServices
import SieveShared

/// Native side of the "Sieve Advanced" Safari Web Extension.
///
/// The extension's JavaScript cannot read the App Group, so it asks this handler:
///   { action: "getRules", host }     → scriptlets / CSS / procedural rules for the page
///   { action: "getSiteStatus", host } → whether the site is allowlisted
///   { action: "toggleSite", host }    → flip the allowlist entry and reload Safari blockers
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    /// The extension process is reused between messages; cache the parsed index.
    private static var cachedIndex: AdvancedRuleIndex?
    private static var cachedIndexDate: Date?
    private static let lock = NSLock()

    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey] as? [String: Any] ?? [:]
        let action = message["action"] as? String ?? ""
        let host = (message["host"] as? String).map(Domain.normalize) ?? ""

        Task {
            let response: [String: Any]
            switch action {
            case "getRules": response = Self.rules(for: host)
            case "getSiteStatus": response = ["allowlisted": SettingsStore().load().isAllowlisted(host)]
            case "toggleSite": response = await Self.toggle(host)
            default: response = ["error": "unknown action \(action)"]
            }
            let reply = NSExtensionItem()
            reply.userInfo = [SFExtensionMessageKey: response]
            context.completeRequest(returningItems: [reply], completionHandler: nil)
        }
    }

    private static func rules(for host: String) -> [String: Any] {
        guard !host.isEmpty else { return [:] }
        let settings = SettingsStore().load()
        if settings.isAllowlisted(host) { return ["allowlisted": true] }
        guard let index = loadIndex() else { return [:] }
        let match = index.match(host: host, allowlist: settings.allowlistSet)
        guard let data = try? JSONEncoder().encode(match),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    private static func loadIndex() -> AdvancedRuleIndex? {
        let url = SharedPaths.current.advancedRules
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
        lock.lock()
        defer { lock.unlock() }
        if let cachedIndex, cachedIndexDate == modified { return cachedIndex }
        guard let data = try? Data(contentsOf: url), let set = try? AdvancedRuleSet.decode(data) else { return nil }
        cachedIndex = AdvancedRuleIndex(set)
        cachedIndexDate = modified
        return cachedIndex
    }

    private static func toggle(_ host: String) async -> [String: Any] {
        guard !host.isEmpty else { return ["error": "no host"] }
        do {
            let allowlisted = try SettingsStore().update { $0.toggleAllowlist(host) }
            // The allowlist is merged into every shard at load time, so a reload is enough.
            var failures: [String] = []
            for shard in BlockerShard.allCases {
                do {
                    try await SFContentBlockerManager.reloadContentBlocker(withIdentifier: AppGroup.contentBlockerIdentifier(shard))
                } catch {
                    failures.append(shard.rawValue)
                }
            }
            return ["allowlisted": allowlisted, "reloadFailures": failures]
        } catch {
            return ["error": error.localizedDescription]
        }
    }
}
