import CryptoKit
import FilterKit
import Foundation
import SieveShared

/// Times the DNS builder over filter text already fetched by `download`.
func compile(root: URL, iterations: Int, warmup: Int) throws -> CompileReport {
    let manifest = try Manifest.load(from: root)
    let paths = SharedPaths(root: root)
    guard !manifest.listIDs.isEmpty else { throw BenchError("no lists in \(root.path); run download first") }

    var fingerprint = SHA256()
    let texts = try manifest.listIDs.sorted().map { id in
        let data = try Data(contentsOf: paths.listText(id: id))
        fingerprint.update(data: Data("\(id)\u{0}\(data.count)\u{0}".utf8))
        fingerprint.update(data: data)
        return String(decoding: data, as: UTF8.self)
    }

    let clock = ContinuousClock()
    var samples: [Double] = []
    var dnsDomains = 0
    var dnsBytes = 0
    for iteration in 0..<(warmup + iterations) {
        let start = clock.now
        var builder = DNSBlocklistBuilder()
        for text in texts { builder.add(listText: text) }
        dnsBytes = builder.build().count
        let elapsed = seconds(of: clock.now - start)
        if iteration >= warmup { samples.append(elapsed) }
        dnsDomains = builder.blockedCount
    }

    return CompileReport(
        date: Date(),
        inputFingerprint: fingerprint.finalize().map { String(format: "%02x", $0) }.joined(),
        samples: samples,
        peakMemoryBytes: peakFootprint(),
        dnsDomains: dnsDomains,
        dnsBytes: dnsBytes
    )
}
