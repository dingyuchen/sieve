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
    let simulatedTTLS: UInt32
    let simulated: DNSReplayReport
    let simulatedCold: DNSReplayReport
    let simulatedExpired: DNSReplayReport
    let simulatedBurst: DNSReplayReport
    let realUpstream: URL?
    let real: DNSReplayReport?
    let realSecondPass: DNSReplayReport?
    let realCold: [String: [DNSColdRound]]?
    let realWarmLeadMS: Int?
}

func benchmarkDNS(_ args: Arguments) throws {
    let root = URL(fileURLWithPath: try args.required("root"))
    let queryCount = try args.int("queries", default: 200_000)
    let iterations = try args.int("iterations", default: 5)
    let warmup = try args.int("warmup", default: 1)
    guard let ttl = UInt32(exactly: try args.int("ttl-s", default: 60)) else {
        throw BenchError("--ttl-s needs a nonnegative 32-bit integer")
    }
    let realCount = try args.int("real-queries", default: 300)
    let realRounds = try args.int("real-rounds", default: 5)
    let realWarmLeadMS = try args.int("real-warm-lead-ms", default: 100)
    guard realWarmLeadMS >= 0 else { throw BenchError("--real-warm-lead-ms must be nonnegative") }
    let variantNames = (args.one("transport") ?? "baseline,warm,h3,single,lean,warm-h3")
        .split(separator: ",", omittingEmptySubsequences: false)
    let variants = try variantNames.map { name in
        guard let variant = DNSColdVariant(rawValue: String(name)) else {
            throw BenchError("unknown --transport variant: \(name)")
        }
        return variant
    }
    guard realCount > 0, realRounds > 0, Set(variants).count == variants.count else {
        throw BenchError("--real-queries and --real-rounds must be positive and --transport variants must be unique")
    }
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
    let handler = DNSPacketHandler(queue: queue, blocklist: blocklist, allowlist: allowlist, transport: CannedDNS(ttl: ttl))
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

    func simulate(_ packets: [Data], label: String, stageTTL: UInt32? = nil, batchSize: Int = 8,
                  intervalMS: Int = 2) -> DNSReplayReport {
        let session = DNSReplay(queue: queue, blocklist: blocklist, allowlist: allowlist,
                                transport: CannedDNS(queue: queue, delayMS: rtt, ttl: stageTTL ?? ttl))
        let report = session.run(packets, count: packets.count, batchSize: batchSize, intervalMS: intervalMS)
        report.logSummary(String(format: "%@ (%.3f ms RTT)", label, rtt))
        return report
    }

    let simulated = simulate(Array(packets.prefix(5_000)), label: "simulated")
    func synthetic(_ count: Int, nameCount: Int, consecutive: Bool = false) -> [Data] {
        (0..<count).map { index in
            let name = consecutive ? index / 3 : index % nameCount
            return queryPacket(index: index, name: "replay-\(name).sieve-benchmark.invalid", type: 1, ipv6: false)
        }
    }
    let simulatedCold = simulate(synthetic(2_000, nameCount: 2_000), label: "simulated-cold")
    // Fifty batches per lap. Space laps by about 1.3 s so each re-ask follows TTL expiry.
    let simulatedExpired = simulate(synthetic(2_000, nameCount: 400), label: "simulated-expired",
                                    stageTTL: 1, intervalMS: 26)
    let simulatedBurst = simulate(synthetic(1_998, nameCount: 666, consecutive: true),
                                  label: "simulated-burst", batchSize: 3)

    let real = upstream.map { url -> (DNSReplayReport, DNSReplayReport) in
        let transport = DoHTransport(upstream: url)
        defer { transport.invalidateAndCancel() }
        let session = DNSReplay(queue: queue, blocklist: blocklist, allowlist: allowlist, transport: transport)
        let first = session.run(packets, count: realCount)
        first.logSummary("real pass 1")
        let second = session.run(packets, count: realCount)
        second.logSummary("real pass 2")
        return (first, second)
    }

    let realCold = try upstream.map {
        try benchmarkColdDNS(upstream: $0, rounds: realRounds, variants: variants, leadMS: realWarmLeadMS, queue: queue,
                         blocklist: blocklist, allowlist: allowlist)
    }

    try write(DNSReport(blockedDomains: blocklist.blockedCount, queries: queryCount, blockedQueries: blocked.count,
                        localNSPerQuery: local, simulatedRTTMS: rtt, simulatedTTLS: ttl, simulated: simulated,
                        simulatedCold: simulatedCold, simulatedExpired: simulatedExpired, simulatedBurst: simulatedBurst,
                        realUpstream: upstream, real: real?.0, realSecondPass: real?.1, realCold: realCold,
                        realWarmLeadMS: upstream.map { _ in realWarmLeadMS }), to: args.one("out"))
}

private enum DNSColdVariant: String {
    case baseline, warm, h3, single, lean
    case warmH3 = "warm-h3"

    var warmsConnection: Bool { self == .warm || self == .warmH3 }
    var racesHTTP3: Bool { self == .h3 || self == .warmH3 }
}

private struct DNSColdRound: Encodable {
    let first: DNSReplayReport
    let rest: DNSReplayReport
    let metrics: [DNSConnectionMetric]
}

private struct DNSConnectionMetric: Encodable {
    let protocolName: String
    let reused: Bool
    let handshake: Bool
    let warmup: Bool
}

private final class DNSMetrics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [DNSConnectionMetric] = []

    var snapshot: [DNSConnectionMetric] {
        lock.lock()
        defer { lock.unlock() }
        return collected
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.lock()
        defer { lock.unlock() }
        for transaction in metrics.transactionMetrics {
            guard let protocolName = transaction.networkProtocolName else { continue }
            collected.append(DNSConnectionMetric(protocolName: protocolName,
                                                 reused: transaction.isReusedConnection,
                                                 handshake: transaction.secureConnectionStartDate != nil,
                                                 warmup: task.taskDescription == "warmup"))
        }
    }
}

/// Mirrors the production baseline so the benchmark can also build against earlier versions of FilterKit.
private final class DNSColdTransport: DNSTransport {
    let metrics = DNSMetrics()
    private let session: URLSession
    private let upstream: URL
    private let variant: DNSColdVariant
    private let template: URLRequest

    init(upstream: URL, variant: DNSColdVariant) {
        self.upstream = upstream
        self.variant = variant
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.httpMaximumConnectionsPerHost = variant == .single ? 1 : 4
        configuration.waitsForConnectivity = false
        if variant == .lean {
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
        }
        template = Self.request(for: upstream, racesHTTP3: variant.racesHTTP3)
        session = URLSession(configuration: configuration, delegate: metrics, delegateQueue: nil)
    }

    private static func request(for url: URL, racesHTTP3: Bool) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/dns-message", forHTTPHeaderField: "Content-Type")
        request.setValue("application/dns-message", forHTTPHeaderField: "Accept")
        if racesHTTP3 { request.assumesHTTP3Capable = true }
        return request
    }

    func send(_ query: Data, completion: @escaping (Data?, Error?) -> Void) {
        task(for: query, completion: completion).resume()
    }

    func warmConnection() {
        let query = queryPayload(index: 0, name: "example.com", type: DNSQuery.typeA)
        let task = task(for: Data(query)) { _, _ in }
        task.taskDescription = "warmup"
        task.resume()
    }

    private func task(for query: Data, completion: @escaping (Data?, Error?) -> Void) -> URLSessionDataTask {
        var request = variant == .lean ? template : Self.request(for: upstream, racesHTTP3: variant.racesHTTP3)
        request.httpBody = query
        return session.dataTask(with: request) { data, response, error in
            let ok = (response as? HTTPURLResponse)?.statusCode == 200
            completion(ok ? data : nil, error)
        }
    }

    func invalidateAndCancel() { session.invalidateAndCancel() }
}

private func benchmarkColdDNS(upstream: URL, rounds: Int, variants: [DNSColdVariant], leadMS: Int, queue: DispatchQueue,
                              blocklist: DNSBlocklist, allowlist: Set<String>) throws -> [String: [DNSColdRound]] {
    let domains = popularDomains.split(whereSeparator: \.isWhitespace).map(String.init)
    let names = ["", "www."].flatMap { prefix in domains.map { prefix + $0 } }
    let packets = names.filter { name in
        !blocklist.isBlocked(name) || allowlist.contains(where: { Domain.host(name, isOrIsSubdomainOf: $0) })
    }.prefix(150).enumerated().map { index, name in
        queryPacket(index: index, name: name, type: DNSQuery.typeA, ipv6: false)
    }
    guard packets.count >= 2 else { throw BenchError("real-cold needs at least two non-blocked names") }
    let rest = Array(packets.dropFirst())
    var results: [String: [DNSColdRound]] = [:]
    log("  real-cold: \(rounds) rounds/variant, \(packets.count) distinct queries/round, \(leadMS) ms startup lead")
    for _ in 0..<rounds {
        for variant in variants {
            let transport = DNSColdTransport(upstream: upstream, variant: variant)
            defer { transport.invalidateAndCancel() }
            let replay = DNSReplay(queue: queue, blocklist: blocklist, allowlist: allowlist, transport: transport)
            if variant.warmsConnection { transport.warmConnection() }
            if leadMS > 0 { Thread.sleep(forTimeInterval: Double(leadMS) / 1_000) }
            let first = replay.run(packets, count: 1)
            let remaining = replay.run(rest, count: rest.count)
            guard first.upstreamSends + remaining.upstreamSends == packets.count else {
                throw BenchError("real-cold did not forward every query")
            }
            results[variant.rawValue, default: []].append(
                DNSColdRound(first: first, rest: remaining, metrics: transport.metrics.snapshot))
        }
    }
    for variant in variants {
        let results = results[variant.rawValue, default: []]
        for (label, reports) in [("first", results.map(\.first)), ("rest", results.map(\.rest))] {
            DNSReplayReport(upstreamSends: reports.reduce(0) { $0 + $1.upstreamSends },
                            failures: reports.reduce(0) { $0 + $1.failures },
                            samplesMS: reports.flatMap(\.samplesMS)).logSummary("real-cold \(variant.rawValue) \(label)")
        }
        let metrics = results.flatMap(\.metrics)
        let protocols = Dictionary(grouping: metrics, by: \.protocolName)
            .sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.count)" }.joined(separator: " ")
        let requests = metrics.filter { !$0.warmup }
        log("    \(protocols), \(requests.filter(\.reused).count)/\(requests.count) reused network transactions, \(metrics.filter(\.handshake).count) handshakes including warmups")
    }
    return results
}

private struct CannedDNS: DNSTransport {
    var queue: DispatchQueue?
    var delayMS: Double = 0
    var ttl: UInt32

    func send(_ query: Data, completion: @escaping (Data?, Error?) -> Void) {
        var response = query
        response[2] |= 0x80  // QR
        let type = query[query.count - 3]
        let rdata: [UInt8]
        let recordType: UInt8
        switch type {
        case 1:
            recordType = type
            rdata = [192, 0, 2, 1]
        case 28:
            recordType = type
            rdata = [0x20, 1, 0x0d, 0xb8] + [UInt8](repeating: 0, count: 11) + [1]
        default:
            recordType = 6
            // Compressed MNAME and RNAME, then serial, refresh, retry, expire and minimum.
            rdata = [0xc0, 12, 0xc0, 12, 0, 0, 0, 1, 0, 0, 14, 16, 0, 0, 2, 88, 0, 1, 81, 128] + ttlBytes
        }
        response[recordType == 6 ? 9 : 7] = 1
        response.append(contentsOf: [0xc0, 12, 0, recordType, 0, 1])
        response.append(contentsOf: ttlBytes)
        response.append(contentsOf: [0, UInt8(rdata.count)])
        response.append(contentsOf: rdata)
        if let queue {
            let response = response
            queue.asyncAfter(deadline: .now() + delayMS / 1_000) { completion(response, nil) }
        } else {
            completion(response, nil)
        }
    }

    private var ttlBytes: [UInt8] {
        [UInt8(ttl >> 24), UInt8(truncatingIfNeeded: ttl >> 16),
         UInt8(truncatingIfNeeded: ttl >> 8), UInt8(truncatingIfNeeded: ttl)]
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

private final class DNSReplay {
    let queue: DispatchQueue
    let counting: CountingDNS
    let handler: DNSPacketHandler

    init(queue: DispatchQueue, blocklist: DNSBlocklist, allowlist: Set<String>, transport: DNSTransport) {
        self.queue = queue
        counting = CountingDNS(transport)
        handler = DNSPacketHandler(queue: queue, blocklist: blocklist, allowlist: allowlist, transport: counting)
    }

    func run(_ packets: [Data], count: Int, batchSize: Int = 8, intervalMS: Int = 2) -> DNSReplayReport {
        let initialSends = queue.sync { counting.sends }
        let pending = DispatchGroup()
        var samples = [Double](repeating: 0, count: count)
        var failures = 0

        // Keep the group open until every burst has been issued as well as every reply received.
        pending.enter()
        func burst(_ start: Int) {
            let end = start + min(batchSize, count - start)
            for index in start..<end {
                pending.enter()
                let packet = packets[index % packets.count]
                let sent = DispatchTime.now().uptimeNanoseconds
                let outcome = handler.handle(packet) { reply, family in
                    samples[index] = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1_000_000
                    let flags = family == .ipv4 ? 31 : 51
                    if reply[flags] & 15 == 2 { failures += 1 }
                    pending.leave()
                }
                precondition(outcome != .ignored, "invalid DNS trace packet")
            }
            if end < count {
                queue.asyncAfter(deadline: .now() + .milliseconds(intervalMS)) { burst(end) }
            } else {
                pending.leave()
            }
        }
        queue.async { burst(0) }
        pending.wait()
        return queue.sync {
            DNSReplayReport(upstreamSends: counting.sends - initialSends, failures: failures, samplesMS: samples)
        }
    }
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

private func queryPayload(index: Int, name: String, type: UInt16) -> [UInt8] {
    let id = UInt16(truncatingIfNeeded: index)
    var payload = [UInt8(id >> 8), UInt8(truncatingIfNeeded: id), 1, 0, 0, 1, 0, 0, 0, 0, 0, 0]
    for label in name.split(separator: ".") {
        payload.append(UInt8(label.utf8.count))
        payload.append(contentsOf: label.utf8)
    }
    payload += [0, UInt8(type >> 8), UInt8(truncatingIfNeeded: type), 0, 1]
    return payload
}

private func queryPacket(index: Int, name: String, type: UInt16, ipv6: Bool) -> Data {
    let payload = queryPayload(index: index, name: name, type: type)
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
