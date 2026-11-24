import FilterKit
import Foundation
import SafariServices
import SieveShared

/// Native side of the "Sieve Advanced" Safari Web Extension.
///
/// The extension's JavaScript cannot read the App Group, so it asks this handler:
///   { action: "getRules", host }     → scriptlets / CSS / procedural rules for the page
///   { action: "getSiteStatus", host } → whether the site is allowlisted
///   { action: "toggleSite", host, allowlisted } → set the allowlist entry and reload blockers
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
            case "getSiteStatus":
                // Unreadable settings must not read as "not allowlisted": the popup would offer
                // the wrong action. Report an error and let it keep the toggle disabled.
                if let settings = try? SettingsStore().loadStrict() {
                    // Also whether Safari still owes a reload (e.g. an earlier toggle's reload
                    // failed), so reopening the popup keeps saying so.
                    let ledger = LoadLedger()
                    let pending = !ledger.needsReload(allowlistDigest: LoadLedger.allowlistDigest(settings.allowlist)).isEmpty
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
        guard let settings = try? SettingsStore().loadStrict() else { return [:] }
        if settings.isAllowlisted(host) { return ["allowlisted": true] }
        // From here the site is known not to be allowlisted; say so explicitly, since the
        // content script only collapses blocked elements on an explicit `false` for both.
        guard let index = loadIndex() else { return ["allowlisted": false] }
        let cosmeticDisabled = index.cosmeticDisabled(host: host)
        let match = index.match(host: host, allowlist: settings.allowlistSet)
        guard let data = try? JSONEncoder().encode(match),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["allowlisted": false, "cosmeticDisabled": cosmeticDisabled]
        }
        object["allowlisted"] = false
        object["cosmeticDisabled"] = cosmeticDisabled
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
        do {
            // If the reloads below fail or never finish, the app still finds them owed: the
            // LoadLedger records which allowlist each shard was last loaded with.
            let (allowlisted, start, revision) = try SettingsStore().update {
                ($0.setAllowlisted(host, desired), $0.lastConversion, $0.allowlistRevision)
            }
            // The allowlist is merged into every shard at load time, so a reload is enough, and
            // only of shards Safari doesn't already have with the current allowlist (none if the
            // request changed nothing and earlier reloads succeeded). That's checked per shard
            // under its lock, so a reload still in flight settles first.
            let shards = BlockerShard.allCases
            let failures: [(BlockerShard, Error)]
            do {
                // Don't keep the popup waiting long on a shard the app holds (e.g. the app was
                // suspended mid-reload): report it as not applied yet; the app retries.
                failures = try await BlockerReloader.reload(shards, lockTimeout: .seconds(20), onlyIfOwed: true)
            } catch {  // cancelled: none confirmed
                failures = shards.map { ($0, error) }
            }
            // Leave failures for the app to retry (on its next activation), otherwise Safari
            // could keep an exemption the user just removed; successes clear stale ones.
            // Merged per shard against the summary as it was before reloading, so a failure
            // the app recorded meanwhile (e.g. a conversion's) isn't cleared by this success.
            if var outcome = start {
                outcome.recordReloads(attempted: shards, failures: failures)
                try? SettingsStore().update { settings in
                    guard let latest = settings.lastConversion else { return }
                    settings.lastConversion = latest.applying(outcome, attempted: shards,
                                                              revisionBefore: start?.reloadRevision)
                }
            }
            // Another edit (e.g. a second popup) replaced this one while the shards reloaded, so
            // they may disagree: report the current state as not fully applied.
            guard let current = try? SettingsStore().loadStrict() else {
                return ["error": "Saved, but the current state can't be read. Reopen this to check it."]
            }
            if current.allowlistRevision != revision {
                return ["allowlisted": current.isAllowlisted(host), "reloadFailures": BlockerShard.allCases.map(\.rawValue)]
            }
            return ["allowlisted": allowlisted, "reloadFailures": failures.map(\.0.rawValue)]
        } catch {
            return ["error": error.localizedDescription]
        }
    }
}
