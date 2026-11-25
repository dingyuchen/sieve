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
        // Settings that can't be read must not turn into "no allowlist": fail instead, and
        // Safari keeps the rules it has.
        let settings: SieveSettings
        do {
            settings = try SettingsStore(paths: paths).load()
        } catch {
            NSLog("Sieve: can't read settings for \(shard.rawValue): \(error)")
            context.cancelRequest(withError: error)
            return
        }

        // A file per request: Safari reads the attachment after this returns, and a request it
        // starts itself can overlap one Sieve asked for, so a shared path could hand one
        // request the other's allowlist. Earlier requests' files are long consumed.
        Self.removeOldMergedFiles(for: shard)
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(shard.rawValue)-merged-\(UUID().uuidString).json")
        let url: URL
        do {
            url = try ContentBlockerMerger.merge(base: paths.shard(shard), allowlist: settings.allowlist, output: output)
        } catch {
            // Fail the request rather than hand Safari a stand-in: a "successful" reload of an
            // empty blocker would leave the user unprotected and be recorded as loaded.
            NSLog("Sieve: merging \(shard.rawValue) failed: \(error)")
            context.cancelRequest(withError: error)
            return
        }

        do {
            // The app is the only shard writer and publishes before reconciling, so it
            // does not rewrite the shard while serving its reload.
            let hash = try Digest.sha256(fileAt: paths.shard(shard)) ?? Digest.sha256(Data())
            try ServedStore(paths: paths).recordServe(
                shard, shardHash: hash, allowlistDigest: Digest.allowlist(settings.allowlist)
            )
        } catch {
            NSLog("Sieve: recording serve for \(shard.rawValue) failed: \(error)")
        }
        let item = NSExtensionItem()
        item.attachments = [NSItemProvider(contentsOf: url)].compactMap { $0 }
        context.completeRequest(returningItems: [item], completionHandler: nil)
    }

    /// Merged files older than a few minutes (Safari reads one as soon as it gets it).
    private static func removeOldMergedFiles(for shard: BlockerShard) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-5 * 60)
        guard let files = try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        for file in files where file.lastPathComponent.hasPrefix("\(shard.rawValue)-merged") {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if (modified ?? .distantPast) < cutoff { try? fm.removeItem(at: file) }
        }
    }
}
