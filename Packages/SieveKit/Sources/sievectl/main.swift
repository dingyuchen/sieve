import FilterKit
import Foundation
#if canImport(WebKit)
import WebKit
#endif

// Developer tool for checking the converter against real filter lists on a Mac.
//
//   sievectl convert --out DIR [shard=]FILE ...   Convert lists like the app does on device
//   sievectl validate FILE.json ...               Compile with WebKit (same compiler as Safari)
//   sievectl dns --out FILE LIST ...              Build a DNS blocklist
//   sievectl lookup DNSFILE DOMAIN ...            Query a DNS blocklist

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func readText(_ path: String) -> String {
    guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
    return String(decoding: data, as: UTF8.self)
}

func parseOut(_ args: inout [String]) -> String {
    guard let i = args.firstIndex(of: "--out"), i + 1 < args.count else { fail("missing --out") }
    let out = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return out
}

func convert(_ argv: [String]) throws {
    var args = argv
    let out = URL(fileURLWithPath: parseOut(&args))
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let sources: [FilterSource] = args.map { arg in
        let parts = arg.split(separator: "=", maxSplits: 1).map(String.init)
        if parts.count == 2, let shard = BlockerShard(rawValue: parts[0]) {
            return FilterSource(id: parts[1], text: readText(parts[1]), shard: shard, trusted: shard == .custom)
        }
        return FilterSource(id: arg, text: readText(arg), shard: .general)
    }
    let start = Date()
    let output = try FilterPipeline().run(sources: sources)
    let elapsed = Date().timeIntervalSince(start)
    for (shard, result) in output.shards.sorted(by: { $0.key.rawValue < $1.key.rawValue }) where result.ruleCount > 0 {
        try result.json.write(to: out.appendingPathComponent("\(shard.rawValue).json"))
        print("\(shard.rawValue): \(result.ruleCount) rules (\(result.json.count / 1024) KB), skipped \(result.skipped), truncated \(result.truncated)")
    }
    try output.advanced.encoded().write(to: out.appendingPathComponent("advanced.json"))
    let s = output.stats
    print("lines \(s.totalLines), network \(s.networkRules), cosmetic \(s.cosmeticRules), advanced \(s.advancedRules) (\(output.advanced.rules.count) unique), unsupported \(s.unsupported), badfiltered \(s.badfiltered)")
    print(String(format: "converted in %.2fs", elapsed))
    for (reason, count) in s.unsupportedReasons.sorted(by: { $0.value > $1.value }).prefix(8) {
        print("  unsupported \(reason): \(count)")
    }
}

@MainActor
func validate(_ paths: [String]) async throws {
    #if canImport(WebKit)
    var failed = false
    for path in paths {
        let json = readText(path)
        let start = Date()
        do {
            let store = WKContentRuleListStore.default()!
            let id = "sievectl-" + UUID().uuidString
            _ = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
            try? await store.removeContentRuleList(forIdentifier: id)
            print(String(format: "OK   %@ (%.2fs)", path, Date().timeIntervalSince(start)))
        } catch {
            failed = true
            print("FAIL \(path): \(error)")
        }
    }
    if failed { exit(1) }
    #else
    fail("WebKit is not available on this platform")
    #endif
}

func dns(_ argv: [String]) throws {
    var args = argv
    let out = parseOut(&args)
    var builder = DNSBlocklistBuilder()
    for path in args { builder.add(listText: readText(path)) }
    let data = builder.build()
    try data.write(to: URL(fileURLWithPath: out))
    print("blocked domains \(builder.blockedCount), skipped lines \(builder.skipped), \(data.count / 1024) KB")
}

func lookup(_ args: [String]) throws {
    guard args.count >= 2 else { fail("usage: sievectl lookup DNSFILE DOMAIN ...") }
    let list = try DNSBlocklist(contentsOf: URL(fileURLWithPath: args[0]))
    for domain in args.dropFirst() { print("\(list.isBlocked(domain) ? "BLOCK" : "allow") \(domain)") }
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else {
    fail("usage: sievectl convert|validate|dns|lookup ...")
}
let rest = Array(arguments.dropFirst())
do {
    switch command {
    case "convert": try convert(rest)
    case "validate": try await validate(rest)
    case "dns": try dns(rest)
    case "lookup": try lookup(rest)
    default: fail("unknown command \(command)")
    }
} catch {
    fail("error: \(error)")
}
