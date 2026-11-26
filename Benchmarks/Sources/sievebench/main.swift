import Foundation

// Benchmarks downloading lists and building the DNS blocklist with SieveKit's own code paths.
//
//   sievebench download --root DIR [--lists default|all|ID,...] [--retries N] [--out FILE]
//       Fetch lists into DIR (laid out like the App Group container) and time each one.
//   sievebench compile --root DIR [--iterations N] [--warmup N] [--out FILE]
//       Time building the DNS blocklist from the downloaded lists.
//   sievebench queries --root DIR [--queries N] [--iterations N] [--warmup N] [--rtt-ms MS] [--ttl-s SECONDS]
//                     [--real-upstream URL] [--real-queries N] [--real-rounds N] [--real-warm-lead-ms N] [--transport baseline,warm] [--out FILE]
//       Time DNS packet handling with local, simulated and optional live upstream replies.
//   sievebench report --head FILE... [--base FILE...] [--download FILE]
//                     [--queries-head FILE...] [--queries-base FILE...] [--queries-note TEXT]
//                     [--base-label TEXT] [--head-label TEXT] [--threshold PERCENT] [--alpha P] [--note TEXT]
//       Print a Markdown summary, comparing base and head when both are given.
//
// Build with -c release: debug builds are several times slower and not representative.

struct Arguments {
    private var values: [String: [String]] = [:]

    /// Options take every following argument up to the next `--option`.
    init(_ argv: [String]) throws {
        var current: String?
        for arg in argv {
            if arg.hasPrefix("--") {
                let name = String(arg.dropFirst(2))
                current = name
                values[name, default: []] = values[name] ?? []
            } else if let current {
                values[current, default: []].append(arg)
            } else {
                throw BenchError("unexpected argument \(arg)")
            }
        }
    }

    func all(_ name: String) -> [String] { values[name] ?? [] }
    func one(_ name: String) -> String? { values[name]?.last }
    func required(_ name: String) throws -> String {
        guard let value = one(name) else { throw BenchError("missing --\(name)") }
        return value
    }
    func int(_ name: String, default value: Int) throws -> Int {
        guard let raw = one(name) else { return value }
        guard let parsed = Int(raw), parsed >= 0 else { throw BenchError("--\(name) needs a number") }
        return parsed
    }
}

func log(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func readReports<T: Decodable>(_ paths: [String], as type: T.Type) throws -> [T] {
    try paths.map { try JSONDecoder.bench.decode(T.self, from: Data(contentsOf: URL(fileURLWithPath: $0))) }
}

let argv = Array(CommandLine.arguments.dropFirst())
guard let command = argv.first else {
    log("usage: sievebench download|compile|queries|report ... (see Benchmarks/README.md)")
    exit(2)
}

do {
    let args = try Arguments(Array(argv.dropFirst()))
    switch command {
    case "download":
        let root = URL(fileURLWithPath: try args.required("root"))
        let lists = try catalogLists(args.one("lists") ?? "default")
        log("downloading \(lists.count) lists into \(root.path)")
        let report = try await download(lists: lists, root: root, retries: try args.int("retries", default: 2))
        for list in report.lists {
            log(list.error.map { "  \(list.id): FAILED (\($0))" } ?? String(format: "  %@: %.1f MB in %.2fs", list.id, Double(list.bytes) / 1_048_576, list.seconds))
        }
        log(String(format: "total %.2fs", report.totalSeconds))
        try write(report, to: args.one("out"))
        if report.lists.allSatisfy({ $0.error != nil }) { throw BenchError("every download failed") }

    case "compile":
        let root = URL(fileURLWithPath: try args.required("root"))
        let report = try compile(root: root, iterations: max(1, try args.int("iterations", default: 5)),
                                 warmup: try args.int("warmup", default: 1))
        let samples = report.samples
        log(String(format: "  DNS build: mean %.3fs ± %.3fs (p99 %.3fs)",
                   mean(samples), standardDeviation(samples), percentile(samples, 99)))
        log(String(format: "  peak memory %.1f MB", Double(report.peakMemoryBytes) / 1_048_576))
        try write(report, to: args.one("out"))

    case "queries":
        try benchmarkQueries(args)

    case "report":
        let head = try readReports(args.all("head"), as: CompileReport.self)
        guard !head.isEmpty else { throw BenchError("missing --head") }
        let markdown = MarkdownReport(
            base: try readReports(args.all("base"), as: CompileReport.self),
            head: head,
            download: try args.one("download").map { try readReports([$0], as: DownloadReport.self)[0] },
            baseLabel: args.all("base-label").joined(separator: " ").nonEmpty ?? "base",
            headLabel: args.all("head-label").joined(separator: " ").nonEmpty ?? "head",
            threshold: Double(args.one("threshold") ?? "") ?? 10,
            note: args.all("note").joined(separator: " ").nonEmpty,
            alpha: Double(args.one("alpha") ?? "") ?? 0.05,
            queriesHead: try readReports(args.all("queries-head"), as: DNSReport.self),
            queriesBase: try readReports(args.all("queries-base"), as: DNSReport.self),
            queriesNote: args.all("queries-note").joined(separator: " ").nonEmpty
        )
        print(markdown.render(), terminator: "")

    default:
        throw BenchError("unknown command \(command)")
    }
} catch {
    log("error: \(error)")
    exit(1)
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
