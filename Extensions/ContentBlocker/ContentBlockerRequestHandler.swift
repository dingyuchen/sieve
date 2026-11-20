import FilterKit
import Foundation
import SieveShared

/// Shared by all five content blocker extensions. Each extension's Info.plist
/// names its shard (`SieveShard`); Safari calls this when the app asks it to
/// reload the blocker, then compiles the returned JSON in its own process.
final class ContentBlockerRequestHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let shardName = Bundle.main.object(forInfoDictionaryKey: "SieveShard") as? String
        let shard = shardName.flatMap(BlockerShard.init(rawValue:)) ?? .general
        let paths = SharedPaths.current
        let settings = SettingsStore(paths: paths).load()

        let output = FileManager.default.temporaryDirectory.appendingPathComponent("\(shard.rawValue)-merged.json")
        let url: URL
        do {
            url = try ContentBlockerMerger.merge(base: paths.shard(shard), allowlist: settings.allowlist, output: output)
        } catch {
            NSLog("Sieve: merging \(shard.rawValue) failed: \(error)")
            try? Data(ContentBlockerMerger.placeholderJSON.utf8).write(to: output)
            url = output
        }

        let item = NSExtensionItem()
        item.attachments = [NSItemProvider(contentsOf: url)].compactMap { $0 }
        context.completeRequest(returningItems: [item], completionHandler: nil)
    }
}
