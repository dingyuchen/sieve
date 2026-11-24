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
        if let note {
            lines.append("> \(note)")
            lines.append("")
        }
        let webkitRuns = samples(head, .webkit).count
        let runs = "\(head.reduce(0) { $0 + $1.iterations }) runs" + (webkitRuns > 0 ? " (WebKit: \(webkitRuns))" : "")
        if base.isEmpty {
            lines.append("Results for \(headLabel) (median of \(runs), lower is better). There was no base result to compare with.")
        } else {
            lines.append("\(baseLabel) → \(headLabel), median of \(runs) each on the same downloaded lists; lower is better. "
                         + "Changes under \(format(threshold))% or \(Int(minimumDelta * 1000)) ms count as noise.")
        }
        lines.append("")
        lines.append(base.isEmpty ? "| Stage | Median | Range |" : "| Stage | Base | Head | Change | Head range |")
        lines.append(base.isEmpty ? "|---|---:|---:|" : "|---|---:|---:|---:|---:|")

        var regressions = 0
        for stage in Stage.allCases {
            let headSamples = samples(head, stage)
            guard !headSamples.isEmpty else { continue }
            let range = "\(duration(headSamples.min()!))–\(duration(headSamples.max()!))"
            let headMedian = median(headSamples)
            let baseSamples = samples(base, stage)
            if base.isEmpty {
                lines.append("| \(stage.title) | \(duration(headMedian)) | \(range) |")
            } else if baseSamples.isEmpty {
                lines.append("| \(stage.title) | – | \(duration(headMedian)) | new | \(range) |")
            } else {
                let baseMedian = median(baseSamples)
                let (text, regressed) = change(from: baseMedian, to: headMedian, absoluteFloor: minimumDelta)
                if regressed { regressions += 1 }
                lines.append("| \(stage.title) | \(duration(baseMedian)) | \(duration(headMedian)) | \(text) | \(range) |")
            }
        }
        let headMemory = head.map(\.peakMemoryBytes).max() ?? 0
        if base.isEmpty {
            lines.append("| Peak memory (full update) | \(megabytes(headMemory)) | |")
        } else {
            let baseMemory = base.map(\.peakMemoryBytes).max() ?? 0
            let (text, regressed) = change(from: Double(baseMemory), to: Double(headMemory), absoluteFloor: 1_048_576)
            if regressed { regressions += 1 }
            lines.append("| Peak memory (full update) | \(megabytes(baseMemory)) | \(megabytes(headMemory)) | \(text) | |")
        }
        lines.append("")
        if !base.isEmpty {
            lines.append(regressions == 0 ? "No stage got slower beyond the noise threshold."
                                          : "**\(regressions) measurement\(regressions == 1 ? "" : "s") got worse beyond the noise threshold.** Shared CI runners are noisy, so rerun the job before acting on a small change.")
            lines.append("")
        }

        lines.append(contentsOf: outputSection())
        if let download { lines.append(contentsOf: downloadSection(download)) }

        lines.append("<details><summary>What each stage measures</summary>")
        lines.append("")
        for stage in Stage.allCases { lines.append("- **\(stage.title)**: \(stage.detail).") }
        lines.append("- **Peak memory**: the process's peak physical footprint after its first full update, before any WebKit work.")
        lines.append("")
        lines.append("</details>")
        return lines.joined(separator: "\n") + "\n"
    }

    private func outputSection() -> [String] {
        guard let headOutput = head.first else { return [] }
        let baseOutput = base.first
        var rows: [(String, Int, Int?)] = [("Input lines", headOutput.inputLines, baseOutput?.inputLines)]
        for shard in headOutput.ruleCounts.keys.sorted() {
            rows.append(("Safari rules: \(shard)", headOutput.ruleCounts[shard] ?? 0, baseOutput?.ruleCounts[shard]))
        }
        rows.append(("Advanced rules", headOutput.advancedRules, baseOutput?.advancedRules))
        rows.append(("DNS domains", headOutput.dnsDomains, baseOutput?.dnsDomains))
        rows.append(("Unsupported rules", headOutput.unsupported, baseOutput?.unsupported))

        let changed = rows.filter { $0.2 != nil && $0.2 != $0.1 }.count
        var lines = ["<details><summary>Output\(baseOutput == nil ? "" : changed == 0 ? " (identical)" : " (\(changed) count\(changed == 1 ? "" : "s") changed)")</summary>", ""]
        if let _ = baseOutput {
            lines += ["| | Base | Head |", "|---|---:|---:|"]
            for (name, head, base) in rows {
                let marker = base != nil && base != head ? " ⚠️" : ""
                lines.append("| \(name) | \(base.map(count) ?? "–") | \(count(head))\(marker) |")
            }
        } else {
            lines += ["| | Count |", "|---|---:|"]
            for (name, head, _) in rows { lines.append("| \(name) | \(count(head)) |") }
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
