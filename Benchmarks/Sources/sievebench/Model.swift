import Foundation

/// What `download` fetched, stored beside the list text so `compile` doesn't depend on the
/// catalog of the revision being measured (the base branch may list different filters).
struct Manifest: Codable {
    var listIDs: [String]

    static func url(in root: URL) -> URL { root.appendingPathComponent("manifest.json") }

    static func load(from root: URL) throws -> Manifest {
        try JSONDecoder.bench.decode(Manifest.self, from: Data(contentsOf: url(in: root)))
    }
}

struct DownloadReport: Codable {
    struct List: Codable {
        var id: String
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

struct CompileReport: Codable {
    var date: Date
    /// SHA-256 over the lists measured, so a report can refuse to compare different inputs.
    var inputFingerprint: String
    /// DNS build times in seconds, excluding warm-up.
    var samples: [Double]
    var peakMemoryBytes: UInt64
    var dnsDomains: Int
    var dnsBytes: Int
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
