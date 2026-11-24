import CryptoKit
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
    var sources: [FilterSource] = []
    var dnsTexts: [String] = []
    var fingerprint = SHA256()
    for entry in manifest.lists {
        // Every list must be usable by this revision, or base and head would time different work.
        guard let target = Manifest.target(entry.target) else {
            throw BenchError("list \(entry.id) targets \(entry.target), which this revision doesn't have")
        }
        let data = try Data(contentsOf: paths.listText(id: entry.id))
        fingerprint.update(data: Data("\(entry.id)\u{0}\(entry.target)\u{0}\(data.count)\u{0}".utf8))
        fingerprint.update(data: data)
        let text = String(decoding: data, as: UTF8.self)
        switch target {
        case .dns: dnsTexts.append(text)
        case .contentBlocker(let shard): sources.append(FilterSource(id: entry.id, text: text, shard: shard))
        }
    }
    guard !sources.isEmpty || !dnsTexts.isEmpty else { throw BenchError("no lists in \(root.path); run download first") }
    let settings = manifest.settings

    let clock = ContinuousClock()
    var samples: [Stage: [Double]] = [:]
    var output: PipelineOutput?
    var dnsDomains = 0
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
        let updater = FilterUpdater(paths: container)
        var start = clock.now
        _ = try await updater.compile(settings: settings)
        record(.update, clock.now - start)

        // Same inputs again, as in a routine refresh where no list changed: every output is
        // identical, so nothing is published. (No ledger: it's only consulted for changed shards.)
        start = clock.now
        let refresh = try await updater.compile(settings: settings)
        record(.refresh, clock.now - start)
        guard refresh.changedShards.isEmpty, !refresh.dnsChanged else {
            throw BenchError("a second compile of the same lists changed \(refresh.changedShards.map(\.rawValue)); conversion isn't deterministic")
        }
        try? FileManager.default.removeItem(at: container.root)
    }
    // Read after every measured iteration, before WebKit (whose work isn't ours).
    let peakMemory = peakFootprint()

    guard let output else { throw BenchError("no iterations ran") }
    // Much slower than the rest (minutes for the default lists), so it gets its own, smaller
    // count and no warm-up. Each run uses a new, empty store.
    for _ in 0..<webkitIterations {
        samples[.webkit, default: []].append(seconds(of: try await compileInWebKit(output, scratch: scratch)))
    }
    return CompileReport(
        date: Date(),
        iterations: iterations,
        inputFingerprint: fingerprint.finalize().map { String(format: "%02x", $0) }.joined(),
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
private func compileInWebKit(_ output: PipelineOutput, scratch: URL) async throws -> Duration {
    #if canImport(WebKit)
    let storeURL = scratch.appendingPathComponent("webkit-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: storeURL) }
    guard let store = WKContentRuleListStore(url: storeURL) else { throw BenchError("WebKit rule list store unavailable") }
    let clock = ContinuousClock()
    var total = Duration.zero
    for shard in BlockerShard.allCases {
        guard let result = output.shards[shard], result.ruleCount > 0 else { continue }
        let json = String(decoding: result.json, as: UTF8.self)
        let start = clock.now
        do {
            _ = try await store.compileContentRuleList(forIdentifier: "sievebench-\(shard.rawValue)", encodedContentRuleList: json)
        } catch {
            throw BenchError("WebKit rejected the \(shard.rawValue) shard: \(error)")
        }
        total += clock.now - start
    }
    return total
    #else
    throw BenchError("WebKit is not available on this platform")
    #endif
}
