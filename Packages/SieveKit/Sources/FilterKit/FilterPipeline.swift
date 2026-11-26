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
    public static let compilerVersion = 1

    public var converter: SafariConverter

    public init(converter: SafariConverter = SafariConverter()) {
        self.converter = converter
    }

    public func run(sources: [FilterSource]) throws -> PipelineOutput {
        var stats = PipelineStats()
        let badfilters = Self.collectBadfilters(sources)

        var networkByShard: [BlockerShard: [NetworkRule]] = [:]
        var cosmeticByShard: [BlockerShard: [CosmeticRule]] = [:]
        var exceptions = GlobalExceptions()
        var advanced: [AdvancedRule] = []
        var advancedSeen = Set<AdvancedRule>()
        var cosmeticDisabledHosts = Set<String>()
        var scriptsDisabledHosts = Set<String>()

        for source in sources {
            let parser = RuleParser(trusted: source.trusted)
            source.text.forEachLine { lineSub in
                let line = lineSub.trimmingWhitespace()
                stats.totalLines += 1
                if !badfilters.isEmpty, badfilters.contains(line) {
                    stats.badfiltered += 1
                    return
                }
                switch parser.parse(line) {
                case .network(let rule):
                    stats.networkRules += 1
                    if rule.isException {
                        exceptions.add(rule)
                        let hosts = rule.plainHostPattern.map { [$0] } ?? (rule.pattern.isEmpty ? rule.domains.include : [])
                        if rule.exceptionScope.contains(.cosmetic) { cosmeticDisabledHosts.formUnion(hosts) }
                        if rule.exceptionScope.contains(.scripts) { scriptsDisabledHosts.formUnion(hosts) }
                    } else {
                        networkByShard[source.shard, default: []].append(rule)
                    }
                case .cosmetic(let rule):
                    stats.cosmeticRules += 1
                    if rule.isException { exceptions.add(rule) } else { cosmeticByShard[source.shard, default: []].append(rule) }
                case .advanced(let rule):
                    stats.advancedRules += 1
                    if advancedSeen.insert(rule).inserted { advanced.append(rule) }
                case .unsupported(let reason):
                    stats.unsupported += 1
                    stats.unsupportedReasons[reason, default: 0] += 1
                case .ignored:
                    break
                }
            }
        }

        var shards: [BlockerShard: ShardOutput] = [:]
        let convertedExceptions = converter.convertExceptions(exceptions)
        for shard in BlockerShard.allCases {
            // A shard with only exceptions blocks nothing; emit an empty list instead.
            let hasBlocking = !(networkByShard[shard]?.isEmpty ?? true) || !(cosmeticByShard[shard]?.isEmpty ?? true)
            let result = hasBlocking
                ? converter.convert(network: networkByShard[shard] ?? [], cosmetic: cosmeticByShard[shard] ?? [],
                                    exceptions: exceptions, converted: convertedExceptions)
                : SafariConversionResult(rules: [], skipped: convertedExceptions.skipped, truncated: 0)
            shards[shard] = ShardOutput(
                json: try ContentBlockerRule.encode(result.rules),
                ruleCount: result.rules.count,
                skipped: result.skipped,
                truncated: result.truncated
            )
        }

        let ruleSet = AdvancedRuleSet(
            rules: advanced,
            cosmeticDisabledHosts: cosmeticDisabledHosts.sorted(),
            scriptsDisabledHosts: scriptsDisabledHosts.sorted()
        )
        return PipelineOutput(shards: shards, advanced: ruleSet, stats: stats)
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
