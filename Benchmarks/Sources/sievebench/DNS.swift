import FilterKit
import Foundation
import SieveShared

private struct DNSReplayReport: Encodable {
    let upstreamSends: Int
    let failures: Int
    let samplesMS: [Double]

    func logSummary(_ stage: String) {
        guard !samplesMS.isEmpty else { return }
        log(String(format: "  %@: %d queries, mean %.3f ms, p50 %.3f ms, p95 %.3f ms, p99 %.3f ms, %d upstream sends, %d failures",
                   stage, samplesMS.count, mean(samplesMS), percentile(samplesMS, 50), percentile(samplesMS, 95),
                   percentile(samplesMS, 99), upstreamSends, failures))
    }
}

private struct DNSReport: Encodable {
    let date = Date()
    let blockedDomains: Int
    let queries: Int
    let blockedQueries: Int
    let localNSPerQuery: [String: [Double]]
    let simulatedRTTMS: Double
    let simulated: DNSReplayReport
    let realUpstream: URL?
    let real: DNSReplayReport?
}

func benchmarkDNS(_ args: Arguments) throws {
    let root = URL(fileURLWithPath: try args.required("root"))
    let queryCount = try args.int("queries", default: 200_000)
    let iterations = try args.int("iterations", default: 5)
    let warmup = try args.int("warmup", default: 1)
    let realCount = try args.int("real-queries", default: 300)
    guard queryCount > 0, iterations > 0 else { throw BenchError("--queries and --iterations must be positive") }
    guard let rtt = Double(args.one("rtt-ms") ?? "25"), rtt.isFinite, rtt >= 0 else {
        throw BenchError("--rtt-ms needs a finite nonnegative number")
    }
    let upstream = try args.one("real-upstream").map { raw in
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https", url.host != nil else {
            throw BenchError("--real-upstream needs an HTTPS URL")
        }
        return url
    }

    let paths = SharedPaths(root: root)
    let manifest = try Manifest.load(from: root)
    let texts = try manifest.lists.filter { $0.target == "dns" }.map {
        String(decoding: try Data(contentsOf: paths.listText(id: $0.id)), as: UTF8.self)
    }
    guard !texts.isEmpty else { throw BenchError("no DNS lists in \(root.path)") }
    var builder = DNSBlocklistBuilder()
    for text in texts { builder.add(listText: text) }
    let blocklist = try DNSBlocklist(data: builder.build())

    var settings = manifest.settings
    settings.allowlist = ["google.com", "wikipedia.org", "apple.com"]
    let allowlist = settings.allowlistSet
    let trace = try makeTrace(count: queryCount, texts: texts, blocklist: blocklist, allowlist: allowlist)
    let packets = trace.map(\.packet)
    let blocked = trace.filter(\.blocked).map(\.packet)
    let forwarded = trace.filter { !$0.blocked }.map(\.packet)
    let queue = DispatchQueue(label: "sievebench.dns")
    let handler = DNSPacketHandler(queue: queue, blocklist: blocklist, allowlist: allowlist, transport: CannedDNS())
    let groups = [("mixed", packets), ("blocked", blocked), ("forwarded", forwarded)]
    var local: [String: [Double]] = [:]

    log("DNS benchmark: \(queryCount) queries (\(blocked.count) blocked, \(forwarded.count) forwarded), \(blocklist.blockedCount) blocked domains")
    for (label, group) in groups where !group.isEmpty {
        let samples = queue.sync {
            func run() -> Double {
                let start = DispatchTime.now().uptimeNanoseconds
                for packet in group { handler.handle(packet) { _, _ in } }
                return Double(DispatchTime.now().uptimeNanoseconds - start) / Double(group.count)
            }
            for _ in 0..<warmup { _ = run() }
            return (0..<iterations).map { _ in run() }
        }
        local[label] = samples
        log(String(format: "  local %@: %.1f ± %.1f ns/query", label, mean(samples), standardDeviation(samples)))
    }

    let simulated = replay(packets, count: min(5_000, packets.count), queue: queue, blocklist: blocklist,
                           allowlist: allowlist, transport: CannedDNS(queue: queue, delayMS: rtt))
    simulated.logSummary(String(format: "simulated (%.3f ms RTT)", rtt))
    let real = upstream.map { url in
        let transport = DoHTransport(upstream: url)
        defer { transport.invalidateAndCancel() }
        let report = replay(packets, count: realCount, queue: queue, blocklist: blocklist,
                            allowlist: allowlist, transport: transport)
        report.logSummary("real")
        return report
    }

    try write(DNSReport(blockedDomains: blocklist.blockedCount, queries: queryCount, blockedQueries: blocked.count,
                        localNSPerQuery: local, simulatedRTTMS: rtt, simulated: simulated,
                        realUpstream: upstream, real: real), to: args.one("out"))
}

private struct CannedDNS: DNSTransport {
    var queue: DispatchQueue?
    var delayMS: Double = 0

    func send(_ query: Data, completion: @escaping (Data?, Error?) -> Void) {
        var response = query
        response[2] |= 0x80  // QR
        response[7] = 1  // ANCOUNT
        response.append(contentsOf: [0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 192, 0, 2, 1])
        if let queue {
            let response = response
            queue.asyncAfter(deadline: .now() + delayMS / 1_000) { completion(response, nil) }
        } else {
            completion(response, nil)
        }
    }
}

private final class CountingDNS: DNSTransport {
    let transport: DNSTransport
    private(set) var sends = 0

    init(_ transport: DNSTransport) { self.transport = transport }

    func send(_ query: Data, completion: @escaping (Data?, Error?) -> Void) {
        sends += 1
        transport.send(query, completion: completion)
    }
}

private func replay(_ packets: [Data], count: Int, queue: DispatchQueue, blocklist: DNSBlocklist,
                    allowlist: Set<String>, transport: DNSTransport) -> DNSReplayReport {
    let counting = CountingDNS(transport)
    let pending = DispatchGroup()
    var samples = [Double](repeating: 0, count: count)
    var failures = 0
    let handler = DNSPacketHandler(queue: queue, blocklist: blocklist, allowlist: allowlist,
                                   transport: counting) { _, _ in failures += 1 }

    // Keep the group open until every burst has been issued as well as every reply received.
    pending.enter()
    func burst(_ start: Int) {
        let end = start + min(8, count - start)
        for index in start..<end {
            pending.enter()
            let packet = packets[index % packets.count]
            let sent = DispatchTime.now().uptimeNanoseconds
            let outcome = handler.handle(packet) { _, _ in
                samples[index] = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1_000_000
                pending.leave()
            }
            precondition(outcome != .ignored, "invalid DNS trace packet")
        }
        if end < count {
            queue.asyncAfter(deadline: .now() + .milliseconds(2)) { burst(end) }
        } else {
            pending.leave()
        }
    }
    queue.async { burst(0) }
    pending.wait()
    return queue.sync { DNSReplayReport(upstreamSends: counting.sends, failures: failures, samplesMS: samples) }
}

private struct TraceQuery {
    let packet: Data
    let blocked: Bool
}

/// SplitMix64 with a fixed seed for reproducible traces.
private struct TraceRandom: RandomNumberGenerator {
    private var state: UInt64 = 0x519e

    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var value = state
        value = (value ^ (value >> 30)) &* 0xbf58_476d_1ce4_e5b9
        value = (value ^ (value >> 27)) &* 0x94d0_49bb_1331_11eb
        return value ^ (value >> 31)
    }
}

private struct RankedNames {
    let names: [String]
    let cumulativeWeights: [Double]

    init(_ names: [String]) {
        self.names = names
        var total = 0.0
        cumulativeWeights = names.indices.map {
            total += 1 / pow(Double($0 + 1), 0.9)
            return total
        }
    }

    func sample(using random: inout TraceRandom) -> String {
        let target = Double.random(in: 0..<cumulativeWeights[names.count - 1], using: &random)
        var low = 0, high = names.count - 1
        while low < high {
            let middle = (low + high) / 2
            if target < cumulativeWeights[middle] { high = middle }
            else { low = middle + 1 }
        }
        return names[low]
    }
}

private func makeTrace(count: Int, texts: [String], blocklist: DNSBlocklist, allowlist: Set<String>) throws -> [TraceQuery] {
    var random = TraceRandom()
    var candidates: [String] = []
    for text in texts {
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("||"), let caret = line.firstIndex(of: "^") else { continue }
            let name = Domain.normalize(String(line[line.index(line.startIndex, offsetBy: 2)..<caret]))
            if Domain.isValidHostname(name) { candidates.append(name) }
        }
    }
    candidates.shuffle(using: &random)
    var blocked: [String] = []
    var seen = Set<String>()
    for domain in candidates {
        let prefix = ["", "", "x.", "cdn."][Int.random(in: 0..<4, using: &random)]
        let name = domain.utf8.count + prefix.utf8.count <= 253 ? prefix + domain : domain
        guard !seen.contains(name), blocklist.isBlocked(name),
              !allowlist.contains(where: { Domain.host(name, isOrIsSubdomainOf: $0) }) else { continue }
        seen.insert(name)
        blocked.append(name)
        if blocked.count == 600 { break }
    }

    let domains = popularDomains.split(whereSeparator: \.isWhitespace)
    let prefixes = ["", "www.", "api.", "cdn.", "static.", "img.", "m.", "assets.", "media.", "support.",
                    "news.", "docs.", "status.", "shop.", "blog.", "sso.", "auth.", "live.", "video.", "community."]
    let allowed = prefixes.lazy.flatMap { prefix in domains.lazy.map { prefix + $0 } }
        .lazy.filter { !blocklist.isBlocked($0) }.prefix(1_400)
    guard !blocked.isEmpty, !allowed.isEmpty else { throw BenchError("could not build blocked and unblocked DNS name pools") }
    let blockedNames = RankedNames(blocked)
    let allowedNames = RankedNames(Array(allowed))

    return (0..<count).map { index in
        let blocked = Int.random(in: 0..<10, using: &random) < 3
        var name = (blocked ? blockedNames : allowedNames).sample(using: &random)
        if Int.random(in: 0..<20, using: &random) == 0 {
            name = String(decoding: name.utf8.enumerated().map { index, byte in
                index.isMultiple(of: 2) && (97...122).contains(byte) ? byte - 32 : byte
            }, as: UTF8.self)
        }
        let type = [DNSQuery.typeA, DNSQuery.typeA, DNSQuery.typeAAAA, DNSQuery.typeAAAA, 65][Int.random(in: 0..<5, using: &random)]
        let ipv6 = Int.random(in: 0..<5, using: &random) == 0
        return TraceQuery(packet: queryPacket(index: index, name: name, type: type, ipv6: ipv6), blocked: blocked)
    }
}

private func queryPacket(index: Int, name: String, type: UInt16, ipv6: Bool) -> Data {
    let id = UInt16(truncatingIfNeeded: index)
    var payload = [UInt8(id >> 8), UInt8(truncatingIfNeeded: id), 1, 0, 0, 1, 0, 0, 0, 0, 0, 0]
    for label in name.split(separator: ".") {
        payload.append(UInt8(label.utf8.count))
        payload.append(contentsOf: label.utf8)
    }
    payload += [0, UInt8(type >> 8), UInt8(truncatingIfNeeded: type), 0, 1]
    let packet = UDPPacket(family: ipv6 ? .ipv6 : .ipv4,
                           source: ipv6 ? [0xfd] + [UInt8](repeating: 0, count: 14) + [1] : [10, 0, 0, 2],
                           destination: ipv6 ? [0xfd] + [UInt8](repeating: 0, count: 14) + [2] : [198, 18, 0, 2],
                           sourcePort: 49_152 + UInt16(index % 16_384), destinationPort: 53, payload: payload)
    return Data(packet.serialize())
}

private let popularDomains = """
google.com youtube.com wikipedia.org apple.com microsoft.com amazon.com reddit.com github.com
instagram.com facebook.com linkedin.com netflix.com yahoo.com bing.com weather.com bbc.com
nytimes.com cnn.com twitch.tv spotify.com stackoverflow.com cloudflare.com mozilla.org adobe.com
salesforce.com zoom.us slack.com notion.so figma.com canva.com dropbox.com icloud.com
office.com outlook.com gmail.com live.com wordpress.com medium.com substack.com quora.com
pinterest.com tiktok.com imdb.com vimeo.com hulu.com disneyplus.com max.com soundcloud.com
steamcommunity.com steampowered.com epicgames.com nintendo.com playstation.com xbox.com
walmart.com target.com ebay.com etsy.com bestbuy.com costco.com ikea.com homedepot.com
booking.com airbnb.com expedia.com tripadvisor.com uber.com lyft.com doordash.com
reuters.com apnews.com theguardian.com washingtonpost.com foxnews.com cnbc.com bloomberg.com
espn.com nba.com nfl.com mlb.com nasa.gov noaa.gov nih.gov usa.gov gov.uk
mit.edu stanford.edu harvard.edu coursera.org khanacademy.org archive.org britannica.com
openstreetmap.org w3.org python.org rust-lang.org npmjs.com docker.com gitlab.com
"""
