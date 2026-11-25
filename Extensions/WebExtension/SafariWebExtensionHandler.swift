import FilterKit
import Foundation
import SafariServices
import SieveShared

/// Native side of the "Sieve Advanced" Safari Web Extension.
///
/// The extension's JavaScript cannot read the App Group, so it asks this handler:
///   { action: "getRules", host }     → scriptlets / CSS / procedural rules for the page
///   { action: "getSiteStatus", host } → { allowlisted, pending }
///   { action: "toggleSite", host, allowlisted } → save and reconcile, then reply { allowlisted, pending }
///   { action: "reportWebsiteAccess", allWebsitesAllowed } → share Safari's website grant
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
            case "reportWebsiteAccess":
                if let value = message["allWebsitesAllowed"] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() {
                    SafariWebsiteAccess.report(allWebsitesAllowed: value.boolValue)
                }
                response = [:]
            case "getSiteStatus":
                // Unreadable settings must not read as "not allowlisted": the popup would offer
                // the wrong action. Report an error and let it keep the toggle disabled.
                if let settings = try? SettingsStore().load() {
                    let reconciler = Reconciler(reloader: SafariBlockerReloader())
                    let pending = !(reconciler.owedShards() ?? []).isEmpty
                    response = ["allowlisted": settings.isAllowlisted(host), "pending": pending]
                } else {
                    response = ["error": "Sieve's settings can't be read right now."]
                }
            case "toggleSite":
                // The state the user asked for, not a flip: the popup may be stale.
                // A real boolean only (a number would bridge to Bool and flip the allowlist).
                if let value = message["allowlisted"] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() {
                    response = await Self.toggle(host, allowlisted: value.boolValue)
                } else {
                    response = ["error": "missing desired state"]
                }
            default: response = ["error": "unknown action \(action)"]
            }
            let reply = NSExtensionItem()
            reply.userInfo = [SFExtensionMessageKey: response]
            context.completeRequest(returningItems: [reply], completionHandler: nil)
        }
    }

    private static func rules(for host: String) -> [String: Any] {
        guard !host.isEmpty else { return [:] }
        // Unreadable settings: inject nothing rather than ignore the user's exemptions.
        guard let settings = try? SettingsStore().load() else { return [:] }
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

    private static func toggle(_ host: String, allowlisted desired: Bool) async -> [String: Any] {
        guard !host.isEmpty else { return ["error": "no host"] }
        let store = SettingsStore()
        do {
            try store.update { $0.setAllowlisted(host, desired) }
        } catch {
            return ["error": error.localizedDescription]
        }

        let reconciler = Reconciler(reloader: SafariBlockerReloader())
        let (completion, continuation) = AsyncStream<Void>.makeStream()
        Task {
            await reconciler.reconcile(rollback: false)
            continuation.finish()
        }
        // Every blocker reloads with the new allowlist, one at a time, and Safari compiles each
        // in turn (about 20 s for a large shard in the Simulator), so the popup normally waits
        // for all of them. The limit is only a backstop against a reload that never returns:
        // then it reports "pending" and the app finishes the rest on its next run.
        // Cancelling the stream wait lets the group exit while reconciliation continues.
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await _ in completion {}
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(180))
            }
            await group.next()
            group.cancelAll()
        }

        guard let current = try? store.load() else {
            return ["error": "Saved, but the current state can't be read. Reopen this to check it."]
        }
        return [
            "allowlisted": current.isAllowlisted(host),
            "pending": !(reconciler.owedShards() ?? BlockerShard.allCases).isEmpty,
        ]
    }
}
