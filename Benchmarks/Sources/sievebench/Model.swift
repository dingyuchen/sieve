import FilterKit
import Foundation
import SieveShared

/// What `download` fetched, stored beside the list text so `compile` doesn't depend on the
/// catalog of the revision being measured (the base branch may list different filters).
struct Manifest: Codable {
    struct Entry: Codable {
        var id: String
        /// A `BlockerShard` raw value, or "dns".
        var target: String
        var url: String
        var bytes: Int
    }

    var date: Date
    var lists: [Entry]

    static func url(in root: URL) -> URL { root.appendingPathComponent("manifest.json") }

    static func load(from root: URL) throws -> Manifest {
        try JSONDecoder.bench.decode(Manifest.self, from: Data(contentsOf: url(in: root)))
    }

    /// The downloaded lists as the app would configure them, all enabled.
    var settings: SieveSettings {
        let lists = self.lists.compactMap { entry -> FilterListConfig? in
            guard let target = Self.target(entry.target), let url = URL(string: entry.url) else { return nil }
            return FilterListConfig(id: entry.id, name: entry.id, url: url, target: target, enabled: true)
        }
        return SieveSettings(lists: lists)
    }

    static func target(_ raw: String) -> FilterListConfig.Target? {
        if raw == "dns" { return .dns }
        return BlockerShard(rawValue: raw).map { .contentBlocker($0) }
    }

    static func name(of target: FilterListConfig.Target) -> String {
        switch target {
        case .dns: return "dns"
        case .contentBlocker(let shard): return shard.rawValue
        }
    }
}

struct DownloadReport: Codable {
    struct List: Codable {
        var id: String
        var target: String
        /// Wall time of the successful attempt (or the last one, if all failed).
        var seconds: Double
        var bytes: Int
        var attempts: Int
        var error: String?
    }

    var date: Date
    /// Wall time to fetch every list concurrently, as `FilterUpdater.download` does in the app.
    var totalSeconds: Double
    var lists: [List]
}

/// The stages `compile` times, in report order.
enum Stage: String, CaseIterable, Codable {
    case convert, dns, update, refresh, webkit

    var title: String {
        switch self {
        case .convert: return "Parse + Safari conversion"
        case .dns: return "DNS blocklist build"
        case .update: return "Update, empty container"
        case .refresh: return "Refresh, no list changed"
        case .webkit: return "WebKit compile (all shards)"
        }
    }

    var detail: String {
        switch self {
        case .convert: return "`FilterPipeline.run` over the content blocker lists, text already in memory"
        case .dns: return "`DNSBlocklistBuilder` over the DNS lists"
        case .update: return "`FilterUpdater.compile` into a container with no previous outputs, as on first launch: read lists, convert, build DNS, write every file"
        case .refresh: return "`FilterUpdater.compile` again on that container with the same lists, as in a routine refresh: everything is reconverted, but no output changed, so nothing is published. No load ledger is passed; the app consults it only for shards that changed"
        case .webkit: return "`WKContentRuleListStore` compiling each non-empty shard, as Safari does on reload"
        }
    }
}

struct CompileReport: Codable {
    var date: Date
    /// Measured iterations of every stage but WebKit, which has its own count.
    var iterations: Int
    /// SHA-256 over the lists measured, so a report can refuse to compare different inputs.
    var inputFingerprint: String
    /// Seconds per measured iteration, keyed by `Stage` raw value.
    var samples: [String: [Double]]
    /// Peak physical footprint of the process over every measured stage, before any WebKit work.
    var peakMemoryBytes: UInt64
    var inputLines: Int
    var ruleCounts: [String: Int]
    var advancedRules: Int
    var dnsDomains: Int
    var unsupported: Int
}

extension JSONEncoder {
    static var bench: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var bench: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

func write<T: Encodable>(_ value: T, to path: String?) throws {
    let data = try JSONEncoder.bench.encode(value)
    if let path {
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    } else {
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }
}

func seconds(of duration: Duration) -> Double {
    let (s, attoseconds) = duration.components
    return Double(s) + Double(attoseconds) / 1e18
}

/// Peak physical footprint of this process so far (what iOS counts against an app's memory limit).
func peakFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? UInt64(max(info.ledger_phys_footprint_peak, 0)) : 0
}
