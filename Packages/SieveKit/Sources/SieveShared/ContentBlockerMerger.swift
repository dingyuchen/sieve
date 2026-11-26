import FilterKit
import Foundation

/// Builds the JSON a content blocker extension hands to Safari:
/// the pre-converted shard plus the user's allowlist appended at the end.
///
/// Doing this at load time (instead of baking the allowlist into each shard)
/// means toggling a site never requires re-converting filter lists — only a
/// Safari reload of the blockers.
public enum ContentBlockerMerger {
    /// Safari rejects some empty lists, so an inert rule stands in for "no rules".
    public static let placeholderJSON = #"[{"action":{"type":"block"},"trigger":{"url-filter":"^sieve-placeholder\\.invalid$"}}]"#

    public struct Merged: Equatable, Sendable {
        /// What to hand Safari.
        public var url: URL
        /// The SHA-256 of the shard bytes this merge read, to record as served. A missing
        /// shard counts as `[]`; `Reconciler` never owes a missing shard, so it doesn't matter.
        public var shardHash: String
    }

    public static func merge(base: URL, allowlist: [String], output: URL) throws -> Merged {
        // No shard yet (before the first conversion) means no rules; an unreadable or
        // inaccessible one is an error, not "no rules", or Safari would silently load an empty
        // blocker. So only a read that fails with "no such file" counts as missing.
        let baseData: Data
        do {
            baseData = try Data(contentsOf: base, options: .alwaysMapped)
        } catch where error.isNoSuchFile {
            baseData = Data("[]".utf8)
        }
        // Hash the bytes read once here, not the file again: the app may publish a new shard
        // at any moment (e.g. while the Safari popup reconciles), and a second read would
        // record the new hash for the old rules, so the stale blocker would never look owed.
        let shardHash = Digest.sha256(baseData)
        let extra = try ContentBlockerRule.allowlistRules(for: allowlist)
        if extra.isEmpty {
            // Nothing to append (the common case): validate in place, without copying a
            // multi-megabyte shard, and hand Safari the file directly. Safari reads it after
            // this returns, so a shard published in between reaches Safari with the older
            // hash recorded. That errs safely: the blocker looks owed and is reloaded again.
            if try !arrayBodyRange(baseData).isEmpty { return Merged(url: base, shardHash: shardHash) }
            try Data(placeholderJSON.utf8).write(to: output, options: .atomic)
            return Merged(url: output, shardHash: shardHash)
        }
        let merged = try merge(baseData: baseData, extraRules: extra)
        if merged.isEmpty {
            try Data(placeholderJSON.utf8).write(to: output, options: .atomic)
        } else {
            try merged.write(to: output, options: .atomic)
        }
        return Merged(url: output, shardHash: shardHash)
    }

    /// Returns the merged JSON array, or empty Data if the result has no rules.
    static func merge(baseData: Data, extraRules: [ContentBlockerRule]) throws -> Data {
        let extraJSON = try ContentBlockerRule.encode(extraRules)
        // Slices share the (mapped) storage: the shard body is copied once, into `out`.
        let baseBody = baseData[try arrayBodyRange(baseData)]
        let extraBody = extraJSON[try arrayBodyRange(extraJSON)]
        if baseBody.isEmpty && extraBody.isEmpty { return Data() }
        var out = Data(capacity: baseBody.count + extraBody.count + 3)
        out.append(UInt8(ascii: "["))
        out.append(baseBody)
        if !baseBody.isEmpty && !extraBody.isEmpty { out.append(UInt8(ascii: ",")) }
        out.append(extraBody)
        out.append(UInt8(ascii: "]"))
        return out
    }

    public struct MalformedShardError: LocalizedError {
        public var errorDescription: String? { "The rules file is damaged (not a JSON array of rules)." }
    }

    /// Where the bytes between the outer `[` and `]` are, trimmed; empty for `[]`. Throws for anything
    /// else (e.g. a truncated or empty file) rather than treating it as "no rules", which
    /// would let Safari load an empty blocker. A structural check only: the extension can't
    /// afford to parse multi-megabyte rule lists, and the app writes shards atomically.
    static func arrayBodyRange(_ data: Data) throws -> Range<Data.Index> {
        let isSpace: (UInt8) -> Bool = { $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }
        guard let open = data.firstIndex(where: { !isSpace($0) }), data[open] == UInt8(ascii: "["),
              let close = data.lastIndex(where: { !isSpace($0) }), data[close] == UInt8(ascii: "]"), close > open
        else { throw MalformedShardError() }
        var start = data.index(after: open)
        var end = close
        while start < end, isSpace(data[start]) { start = data.index(after: start) }
        while end > start, isSpace(data[data.index(before: end)]) { end = data.index(before: end) }
        // A non-empty body must hold objects: `{ ... }`.
        if start < end, data[start] != UInt8(ascii: "{") || data[data.index(before: end)] != UInt8(ascii: "}") {
            throw MalformedShardError()
        }
        return start..<end
    }
}
