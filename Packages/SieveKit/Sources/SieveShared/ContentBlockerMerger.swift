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

    public static func merge(base: URL, allowlist: [String], output: URL) throws -> URL {
        let baseData = (try? Data(contentsOf: base, options: .alwaysMapped)) ?? Data()
        let extra = try ContentBlockerRule.allowlistRules(for: allowlist)
        let merged = try merge(baseData: baseData, extraRules: extra)
        if merged.isEmpty {
            try Data(placeholderJSON.utf8).write(to: output, options: .atomic)
        } else if extra.isEmpty {
            return base  // nothing to append: hand Safari the shard file directly
        } else {
            try merged.write(to: output, options: .atomic)
        }
        return output
    }

    /// Returns the merged JSON array, or empty Data if the result has no rules.
    static func merge(baseData: Data, extraRules: [ContentBlockerRule]) throws -> Data {
        let extraJSON = try ContentBlockerRule.encode(extraRules)
        let baseBody = arrayBody(baseData)
        let extraBody = arrayBody(extraJSON)
        if baseBody.isEmpty && extraBody.isEmpty { return Data() }
        var out = Data(capacity: baseBody.count + extraBody.count + 3)
        out.append(UInt8(ascii: "["))
        out.append(baseBody)
        if !baseBody.isEmpty && !extraBody.isEmpty { out.append(UInt8(ascii: ",")) }
        out.append(extraBody)
        out.append(UInt8(ascii: "]"))
        return out
    }

    /// The bytes between the outer `[` and `]`, trimmed; empty for `[]` or invalid input.
    static func arrayBody(_ data: Data) -> Data {
        let isSpace: (UInt8) -> Bool = { $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }
        guard let open = data.firstIndex(where: { !isSpace($0) }), data[open] == UInt8(ascii: "["),
              let close = data.lastIndex(where: { !isSpace($0) }), data[close] == UInt8(ascii: "]"), close > open
        else { return Data() }
        var start = data.index(after: open)
        var end = close
        while start < end, isSpace(data[start]) { start = data.index(after: start) }
        while end > start, isSpace(data[data.index(before: end)]) { end = data.index(before: end) }
        return data.subdata(in: start..<end)
    }
}
