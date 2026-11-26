import Foundation

/// One Safari content blocker extension. Each has its own 150k rule budget.
public enum BlockerShard: String, CaseIterable, Codable, Sendable {
    case general, privacy, social, annoyances, custom

    public var displayName: String {
        switch self {
        case .general: return "Ads"
        case .privacy: return "Privacy"
        case .social: return "Social Widgets"
        case .annoyances: return "Annoyances"
        case .custom: return "Custom Rules"
        }
    }
}

public struct FilterSource: Sendable {
    public var id: String
    public var text: String
    public var shard: BlockerShard
    /// Trusted sources (user rules) may use raw JavaScript rules.
    public var trusted: Bool

    public init(id: String, text: String, shard: BlockerShard, trusted: Bool = false) {
        self.id = id
        self.text = text
        self.shard = shard
        self.trusted = trusted
    }
}

public struct ShardOutput: Sendable {
    public var json: Data
    public var ruleCount: Int
    public var skipped: Int
    public var truncated: Int
}

public struct PipelineStats: Sendable, Equatable {
    public var totalLines = 0
    public var networkRules = 0
    public var cosmeticRules = 0
    public var advancedRules = 0
    public var unsupported = 0
    public var badfiltered = 0
    public var unsupportedReasons: [String: Int] = [:]

    mutating func add(_ other: PipelineStats) {
        totalLines += other.totalLines
        networkRules += other.networkRules
        cosmeticRules += other.cosmeticRules
        advancedRules += other.advancedRules
        unsupported += other.unsupported
        badfiltered += other.badfiltered
        unsupportedReasons.merge(other.unsupportedReasons, uniquingKeysWith: +)
    }
}

public struct PipelineOutput: Sendable {
    public var shards: [BlockerShard: ShardOutput]
    public var advanced: AdvancedRuleSet
    public var stats: PipelineStats
}

/// On-device conversion: filter list text → Safari shards + Web Extension rules.
/// This mirrors AdGuard's approach of converting locally, so no server is needed.
public struct FilterPipeline: Sendable {
    /// Bump whenever the same input produces different shards, advanced.json, or dns.bin.
    /// 2: advanced.json has sorted keys.
    public static let compilerVersion = 2

    public var converter: SafariConverter
    /// Lists are parsed in pieces of about this many bytes, in parallel.
    var chunkSize = 128 * 1024

    public init(converter: SafariConverter = SafariConverter()) {
        self.converter = converter
    }

    public func run(sources: [FilterSource]) throws -> PipelineOutput {
        // The byte-level parsing reads UTF-8 in place; a bridged NSString would be re-copied
        // for each search, so copy it once here (free for native strings).
        let sources = sources.map { source in
            var source = source
            source.text.makeContiguousUTF8()
            return source
        }
        // Merged in a function of its own, so the parsed pieces are freed before conversion.
        let (stats, networkByShard, cosmeticByShard, exceptions, advanced) = Self.parseAll(sources, chunkSize: chunkSize)

        // A shard with only exceptions blocks nothing; emit an empty list instead.
        let preparedExceptions = converter.prepare(exceptions)
        let outputs = concurrentMap(BlockerShard.allCases.count) { i in
            let shard = BlockerShard.allCases[i]
            let network = networkByShard[shard] ?? [], cosmetic = cosmeticByShard[shard] ?? []
            let result = !network.isEmpty || !cosmetic.isEmpty
                ? converter.convert(network: network, cosmetic: cosmetic, exceptions: preparedExceptions)
                : SafariConversionResult(rules: [], skipped: preparedExceptions.skipped, truncated: 0)
            return Result {
                ShardOutput(json: try ContentBlockerRule.encode(result.rules), ruleCount: result.rules.count,
                            skipped: result.skipped, truncated: result.truncated)
            }
        }
        let shards = Dictionary(uniqueKeysWithValues: try zip(BlockerShard.allCases, outputs.map { try $0.get() }))

        return PipelineOutput(shards: shards, advanced: advanced, stats: stats)
    }

    private static func parseAll(_ sources: [FilterSource], chunkSize: Int) -> (
        PipelineStats, [BlockerShard: [NetworkRule]], [BlockerShard: [CosmeticRule]], GlobalExceptions, AdvancedRuleSet
    ) {
        let badfilters = Self.collectBadfilters(sources)

        // Parse every list in line-aligned pieces on all cores, then merge the pieces in
        // order, so the result is the same as parsing the lists line by line.
        let pieces = sources.flatMap { source in
            source.text.lineAlignedChunks(size: chunkSize).map { (text: $0, source: source) }
        }
        var parsed = concurrentMap(pieces.count) { i in
            Self.parse(pieces[i].text, trusted: pieces[i].source.trusted, badfilters: badfilters)
        }

        var stats = PipelineStats()
        var networkByShard: [BlockerShard: [NetworkRule]] = [:]
        var cosmeticByShard: [BlockerShard: [CosmeticRule]] = [:]
        var exceptions = GlobalExceptions()
        var advanced: [AdvancedRule] = []
        var advancedSeen = Set<AdvancedRule>()
        var cosmeticDisabledHosts = Set<String>()
        var scriptsDisabledHosts = Set<String>()
        for (i, piece) in pieces.enumerated() {
            let chunk = parsed[i]
            parsed[i] = ParsedChunk()  // freed once merged
            stats.add(chunk.stats)
            networkByShard[piece.source.shard, default: []].append(contentsOf: chunk.network)
            cosmeticByShard[piece.source.shard, default: []].append(contentsOf: chunk.cosmetic)
            for rule in chunk.networkExceptions { exceptions.add(rule) }
            for rule in chunk.cosmeticExceptions { exceptions.add(rule) }
            for rule in chunk.advanced where advancedSeen.insert(rule).inserted { advanced.append(rule) }
            cosmeticDisabledHosts.formUnion(chunk.cosmeticDisabledHosts)
            scriptsDisabledHosts.formUnion(chunk.scriptsDisabledHosts)
        }

        let advancedSet = AdvancedRuleSet(
            rules: advanced,
            cosmeticDisabledHosts: cosmeticDisabledHosts.sorted(),
            scriptsDisabledHosts: scriptsDisabledHosts.sorted()
        )
        return (stats, networkByShard, cosmeticByShard, exceptions, advancedSet)
    }

    /// What one piece of a list parsed into, in line order.
    private struct ParsedChunk {
        var stats = PipelineStats()
        var network: [NetworkRule] = []
        var cosmetic: [CosmeticRule] = []
        var networkExceptions: [NetworkRule] = []
        var cosmeticExceptions: [CosmeticRule] = []
        var advanced: [AdvancedRule] = []
        var cosmeticDisabledHosts: [String] = []
        var scriptsDisabledHosts: [String] = []
    }

    private static func parse(_ text: Substring, trusted: Bool, badfilters: Set<String>) -> ParsedChunk {
        let parser = RuleParser(trusted: trusted)
        var chunk = ParsedChunk()
        text.forEachLine { lineSub in
            let line = lineSub.trimmingWhitespace()
            chunk.stats.totalLines += 1
            if !badfilters.isEmpty, badfilters.contains(line) {
                chunk.stats.badfiltered += 1
                return
            }
            switch parser.parse(trimmed: line) {
            case .network(let rule):
                chunk.stats.networkRules += 1
                if rule.isException {
                    chunk.networkExceptions.append(rule)
                    let hosts = rule.plainHostPattern.map { [$0] } ?? (rule.pattern.isEmpty ? rule.domains.include : [])
                    if rule.exceptionScope.contains(.cosmetic) { chunk.cosmeticDisabledHosts += hosts }
                    if rule.exceptionScope.contains(.scripts) { chunk.scriptsDisabledHosts += hosts }
                } else {
                    chunk.network.append(rule)
                }
            case .cosmetic(let rule):
                chunk.stats.cosmeticRules += 1
                if rule.isException { chunk.cosmeticExceptions.append(rule) } else { chunk.cosmetic.append(rule) }
            case .advanced(let rule):
                chunk.stats.advancedRules += 1
                chunk.advanced.append(rule)
            case .unsupported(let reason):
                chunk.stats.unsupported += 1
                chunk.stats.unsupportedReasons[reason, default: 0] += 1
            case .ignored:
                break
            }
        }
        return chunk
    }

    /// `||ads.example^$script,badfilter` disables `||ads.example^$script` in every list.
    static func collectBadfilters(_ sources: [FilterSource]) -> Set<String> {
        var result = Set<String>()
        for source in sources {
            // Only lines containing `badfilter` matter, so find those instead of reading every line.
            for raw in source.text.linesContaining("badfilter") {
                let line = raw.trimmingWhitespace()
                guard let dollar = line.lastIndex(of: "$") else { continue }
                let options = line[line.index(after: dollar)...].split(separator: ",")
                guard options.contains("badfilter") else { continue }
                let remaining = options.filter { $0 != "badfilter" }
                let pattern = line[..<dollar]
                result.insert(remaining.isEmpty ? String(pattern) : pattern + "$" + remaining.joined(separator: ","))
            }
        }
        return result
    }
}
