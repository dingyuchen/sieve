import FilterKit
import Foundation
import SieveShared
#if canImport(WebKit)
import WebKit
#endif

/// Times each compile stage over lists previously fetched by `download` into `root`.
@MainActor
func compile(root: URL, iterations: Int, warmup: Int, webkitIterations: Int) async throws -> CompileReport {
    let manifest = try Manifest.load(from: root)
    let paths = SharedPaths(root: root)
    func text(_ id: String) throws -> String {
        String(decoding: try Data(contentsOf: paths.listText(id: id)), as: UTF8.self)
    }
    var sources: [FilterSource] = []
    var dnsTexts: [String] = []
    for entry in manifest.lists {
        if entry.target == "dns" {
            dnsTexts.append(try text(entry.id))
        } else if let shard = BlockerShard(rawValue: entry.target) {
            sources.append(FilterSource(id: entry.id, text: try text(entry.id), shard: shard))
        }
    }
    guard !sources.isEmpty || !dnsTexts.isEmpty else { throw BenchError("no lists in \(root.path); run download first") }
    let settings = manifest.settings

    let clock = ContinuousClock()
    var samples: [Stage: [Double]] = [:]
    var output: PipelineOutput?
    var dnsDomains = 0
    var peakMemory: UInt64 = 0
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("sievebench-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: scratch) }

    for iteration in 0..<(warmup + iterations) {
        let measured = iteration >= warmup
        func record(_ stage: Stage, _ duration: Duration) {
            if measured { samples[stage, default: []].append(seconds(of: duration)) }
        }

        var result: PipelineOutput?
        record(.convert, try clock.measure { result = try FilterPipeline().run(sources: sources) })
        output = result

        record(.dns, clock.measure {
            var builder = DNSBlocklistBuilder()
            for text in dnsTexts { builder.add(listText: text) }
            _ = builder.build()
            dnsDomains = builder.blockedCount
        })

        // A fresh container each time, holding only the downloaded lists (copying isn't timed).
        let container = SharedPaths(root: scratch.appendingPathComponent("\(iteration)"))
        try container.createDirectories()
        for entry in manifest.lists {
            try FileManager.default.copyItem(at: paths.listText(id: entry.id), to: container.listText(id: entry.id))
        }
        let start = clock.now
        _ = try await FilterUpdater(paths: container).compile(settings: settings)
        record(.update, clock.now - start)
        try? FileManager.default.removeItem(at: container.root)
        if iteration == 0 { peakMemory = peakFootprint() }
    }

    guard let output else { throw BenchError("no iterations ran") }
    // Much slower than the rest (minutes for the default lists), so it gets its own, smaller
    // count and no warm-up: there's nothing of ours to warm, and WebKit caches nothing across ids.
    for _ in 0..<webkitIterations {
        samples[.webkit, default: []].append(seconds(of: try await compileInWebKit(output)))
    }
    return CompileReport(
        date: Date(),
        iterations: iterations,
        samples: Dictionary(uniqueKeysWithValues: samples.map { ($0.key.rawValue, $0.value) }),
        peakMemoryBytes: peakMemory,
        inputLines: output.stats.totalLines,
        ruleCounts: Dictionary(uniqueKeysWithValues: output.shards.map { ($0.key.rawValue, $0.value.ruleCount) }),
        advancedRules: output.advanced.rules.count,
        dnsDomains: dnsDomains,
        unsupported: output.stats.unsupported
    )
}

@MainActor
private func compileInWebKit(_ output: PipelineOutput) async throws -> Duration {
    #if canImport(WebKit)
    guard let store = WKContentRuleListStore.default() else { throw BenchError("WebKit rule list store unavailable") }
    let clock = ContinuousClock()
    var total = Duration.zero
    for shard in BlockerShard.allCases {
        guard let result = output.shards[shard], result.ruleCount > 0 else { continue }
        let json = String(decoding: result.json, as: UTF8.self)
        let id = "sievebench-\(shard.rawValue)-\(UUID().uuidString)"
        let start = clock.now
        do {
            _ = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        } catch {
            throw BenchError("WebKit rejected the \(shard.rawValue) shard: \(error)")
        }
        total += clock.now - start
        try? await store.removeContentRuleList(forIdentifier: id)
    }
    return total
    #else
    throw BenchError("WebKit is not available on this platform")
    #endif
}
