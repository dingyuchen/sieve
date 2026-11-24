import Foundation

/// Renders compile results (and optionally a download report) as Markdown for a PR comment.
/// Several compile files per side are merged, so the workflow can interleave base and head
/// rounds and spread runner drift over both.
struct MarkdownReport {
    var base: [CompileReport]
    var head: [CompileReport]
    var download: DownloadReport?
    var baseLabel: String
    var headLabel: String
    /// Changes smaller than this (percent) are treated as noise.
    var threshold: Double
    /// Shown under the heading, e.g. why there's no base result.
    var note: String?
    /// …and so are changes smaller than this many seconds.
    var minimumDelta: Double = 0.02

    func render() -> String {
        var lines: [String] = []
        lines.append("## List benchmark")
        lines.append("")
        var warnings: [String] = []
        if let note { warnings.append(note) }
        if let failed = download?.lists.filter({ $0.error != nil }), !failed.isEmpty {
            warnings.append("⚠️ \(failed.count) list\(failed.count == 1 ? "" : "s") failed to download and \(failed.count == 1 ? "was" : "were") left out of the measurements: "
                            + failed.map { "`\($0.id)`" }.joined(separator: ", ") + ".")
        }
        // Different inputs (e.g. a re-run that downloaded newer lists) make timings incomparable.
        let fingerprints = Set((base + head).map(\.inputFingerprint))
        let comparable = fingerprints.count == 1
        if !base.isEmpty, !comparable {
            warnings.append("⚠️ Base and head were measured on different list contents, so the changes aren't shown.")
        }
        for warning in warnings {
            lines.append("> \(warning)")
            lines.append("")
        }
        let webkitRuns = samples(head, .webkit).count
        let runs = "\(head.reduce(0) { $0 + $1.iterations }) runs" + (webkitRuns > 0 ? " (WebKit: \(webkitRuns))" : "")
        if base.isEmpty {
            lines.append("Results for \(headLabel) (median of \(runs), lower is better). There was no base result to compare with.")
        } else {
            lines.append("\(baseLabel) → \(headLabel), median of \(runs) each\(comparable ? " on the same downloaded lists" : ""); lower is better. "
                         + "Changes under \(format(threshold))% or \(Int(minimumDelta * 1000)) ms count as noise.")
        }
        lines.append("")
        lines.append(base.isEmpty ? "| Stage | Median ± σ | p99 |" : "| Stage | Base (median ± σ) | Head (median ± σ) | Change (median) | Change (p99) |")
        lines.append(base.isEmpty ? "|---|---:|---:|" : "|---|---:|---:|---:|---:|")

        var regressions = 0
        for stage in Stage.allCases {
            let headSamples = samples(head, stage)
            guard !headSamples.isEmpty else { continue }
            let headMedian = median(headSamples)
            let baseSamples = samples(base, stage)
            if base.isEmpty {
                lines.append("| \(stage.title) | \(spread(headSamples)) | \(headSamples.count > 1 ? duration(percentile(headSamples, 99)) : "–") |")
            } else if baseSamples.isEmpty {
                lines.append("| \(stage.title) | – | \(spread(headSamples)) | new | – |")
            } else {
                let baseMedian = median(baseSamples)
                var (text, regressed) = comparable ? change(from: baseMedian, to: headMedian, absoluteFloor: minimumDelta) : ("–", false)
                // One run each, in a fixed order: a direction, not a measurement to flag.
                if comparable, min(baseSamples.count, headSamples.count) < 2 {
                    text = change(from: baseMedian, to: headMedian, absoluteFloor: .infinity).0 + " (1 run)"
                    regressed = false
                }
                if regressed { regressions += 1 }
                // Shown for the spread of slow runs, never flagged: with a handful of runs p99 is
                // close to the single slowest one, which is mostly runner noise.
                var tail = "–"
                if comparable, min(baseSamples.count, headSamples.count) > 1 {
                    let (baseP99, headP99) = (percentile(baseSamples, 99), percentile(headSamples, 99))
                    tail = "\(duration(baseP99)) → \(duration(headP99)), \(change(from: baseP99, to: headP99, absoluteFloor: .infinity).0)"
                }
                lines.append("| \(stage.title) | \(spread(baseSamples)) | \(spread(headSamples)) | \(text) | \(tail) |")
            }
        }
        let headMemory = head.map(\.peakMemoryBytes).max() ?? 0
        if base.isEmpty {
            lines.append("| Peak memory, before WebKit | \(megabytes(headMemory)) | – |")
        } else {
            let baseMemory = base.map(\.peakMemoryBytes).max() ?? 0
            let (text, regressed) = comparable ? change(from: Double(baseMemory), to: Double(headMemory), absoluteFloor: 1_048_576) : ("–", false)
            if regressed { regressions += 1 }
            lines.append("| Peak memory, before WebKit | \(megabytes(baseMemory)) | \(megabytes(headMemory)) | \(text) | – |")
        }
        lines.append("")
        if !base.isEmpty, comparable {
            lines.append(regressions == 0 ? "No stage got slower beyond the noise threshold."
                                          : "**\(regressions) measurement\(regressions == 1 ? "" : "s") got worse beyond the noise threshold.** Shared CI runners are noisy, so rerun the job before acting on a small change.")
            lines.append("")
        }

        lines.append(contentsOf: outputSection())
        if let download { lines.append(contentsOf: downloadSection(download)) }

        lines.append("<details><summary>What each stage measures</summary>")
        lines.append("")
        for stage in Stage.allCases { lines.append("- **\(stage.title)**: \(stage.detail).") }
        lines.append("- **Peak memory**: the benchmark process's peak physical footprint across every stage above except WebKit. It covers the standalone conversion and DNS build as well as the updates.")
        lines.append("- **σ**: the standard deviation of the runs, so median ± σ shows the typical spread. It's left out for a stage measured once.")
        lines.append("- **p99**: the 99th percentile of the runs, interpolated. With only a few runs per side it is close to the slowest run, so it shows how bad the slow runs got and is never flagged; only the median change is.")
        lines.append("- **(1 run)**: a stage measured once per side, always base first. Its change shows a direction only and is never flagged.")
        lines.append("")
        lines.append("</details>")
        return lines.joined(separator: "\n") + "\n"
    }

    private func outputSection() -> [String] {
        guard let headOutput = head.first else { return [] }
        let baseOutput = base.first
        // (name, head, base): nil means the revision has no such count; the outer nil, no base at all.
        var rows: [(String, Int?, Int??)] = [("Input lines", headOutput.inputLines, baseOutput.map { $0.inputLines })]
        for shard in Set(headOutput.ruleCounts.keys).union(baseOutput.map { Array($0.ruleCounts.keys) } ?? []).sorted() {
            rows.append(("Safari rules: \(shard)", headOutput.ruleCounts[shard], baseOutput.map { $0.ruleCounts[shard] }))
        }
        rows.append(("Advanced rules", headOutput.advancedRules, baseOutput.map { $0.advancedRules }))
        rows.append(("DNS domains", headOutput.dnsDomains, baseOutput.map { $0.dnsDomains }))
        rows.append(("Unsupported rules", headOutput.unsupported, baseOutput.map { $0.unsupported }))

        func cell(_ value: Int?) -> String { value.map(count) ?? "–" }
        var lines: [String]
        if baseOutput != nil {
            let changed = rows.filter { $0.2! != $0.1 }.count
            lines = ["<details><summary>Output counts\(changed == 0 ? " (unchanged)" : " (\(changed) changed)")</summary>", ""]
            lines += ["| | Base | Head |", "|---|---:|---:|"]
            for (name, head, base) in rows {
                lines.append("| \(name) | \(cell(base!)) | \(cell(head))\(base! != head ? " ⚠️" : "") |")
            }
        } else {
            lines = ["<details><summary>Output counts</summary>", "", "| | Count |", "|---|---:|"]
            for (name, head, _) in rows { lines.append("| \(name) | \(cell(head)) |") }
        }
        lines += ["", "</details>", ""]
        return lines
    }

    private func downloadSection(_ report: DownloadReport) -> [String] {
        let bytes = report.lists.reduce(0) { $0 + $1.bytes }
        var lines = [
            "<details><summary>Download: \(report.lists.count) lists, \(megabytes(UInt64(bytes))) in \(duration(report.totalSeconds))</summary>",
            "",
            "Fetched once from the publishers with `FilterUpdater.download`, all lists at once as in the app. "
                + "Network-bound, so it's shown for reference and not compared.",
            "",
            "| List | Target | Size | Time | Rate |",
            "|---|---|---:|---:|---:|",
        ]
        for list in report.lists {
            if let error = list.error {
                lines.append("| \(list.id) | \(list.target) | – | failed after \(list.attempts) attempts: \(error) | |")
                continue
            }
            let rate = list.seconds > 0 ? megabytes(UInt64(Double(list.bytes) / list.seconds)) + "/s" : "–"
            let retried = list.attempts > 1 ? " (\(list.attempts) attempts)" : ""
            lines.append("| \(list.id) | \(list.target) | \(megabytes(UInt64(list.bytes))) | \(duration(list.seconds))\(retried) | \(rate) |")
        }
        lines += ["", "</details>", ""]
        return lines
    }

    private func samples(_ reports: [CompileReport], _ stage: Stage) -> [Double] {
        reports.flatMap { $0.samples[stage.rawValue] ?? [] }
    }

    /// The change as text, and whether it's a regression beyond the noise floor.
    private func change(from base: Double, to head: Double, absoluteFloor: Double) -> (String, Bool) {
        guard base > 0 else { return ("–", false) }
        let percent = (head - base) / base * 100
        let text = (percent >= 0 ? "+" : "−") + format(abs(percent)) + "%"
        guard abs(percent) >= threshold, abs(head - base) >= absoluteFloor else { return (text, false) }
        return percent > 0 ? ("**\(text)** 🔺", true) : ("**\(text)** 🟢", false)
    }
}

/// The `p`th percentile, interpolating linearly between the closest ranks.
func percentile(_ values: [Double], _ p: Double) -> Double {
    let sorted = values.sorted()
    let rank = p / 100 * Double(sorted.count - 1)
    let lower = Int(rank.rounded(.down)), upper = Int(rank.rounded(.up))
    return sorted[lower] + (sorted[upper] - sorted[lower]) * (rank - Double(lower))
}

/// Sample standard deviation (n − 1).
func standardDeviation(_ values: [Double]) -> Double {
    guard values.count > 1 else { return 0 }
    let mean = values.reduce(0, +) / Double(values.count)
    return (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count - 1)).squareRoot()
}

/// "4.73 s ± 0.21 s": the median and one standard deviation, in the median's unit.
private func spread(_ values: [Double]) -> String {
    let center = median(values)
    guard values.count > 1 else { return duration(center) }
    let sigma = standardDeviation(values)
    return center >= 1 ? String(format: "%.2f s ± %.2f s", center, sigma)
                       : String(format: "%.0f ms ± %.0f ms", center * 1000, sigma * 1000)
}

func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    let mid = sorted.count / 2
    return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
}

private func format(_ value: Double) -> String { String(format: "%.1f", value) }

private func duration(_ seconds: Double) -> String {
    seconds >= 1 ? String(format: "%.2f s", seconds) : String(format: "%.0f ms", seconds * 1000)
}

private func megabytes(_ bytes: UInt64) -> String { String(format: "%.1f MB", Double(bytes) / 1_048_576) }

private func count(_ value: Int) -> String {
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    formatter.locale = Locale(identifier: "en_US")
    return formatter.string(from: NSNumber(value: value)) ?? String(value)
}
