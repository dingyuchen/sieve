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
    /// …and timing changes whose Welch's t-test p-value is at least this.
    var alpha: Double = 0.05

    func render() -> String {
        var lines: [String] = []
        lines.append("## DNS list benchmark")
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
        let headSamples = head.flatMap(\.samples)
        let baseSamples = base.flatMap(\.samples)
        let runs = "\(headSamples.count) runs"
        if base.isEmpty {
            lines.append("Results for \(headLabel) (mean of \(runs), lower is better). There was no base result to compare with.")
        } else {
            lines.append("\(baseLabel) → \(headLabel), mean of \(runs) each\(comparable ? " on the same downloaded lists" : ""); lower is better. "
                         + "A change is flagged only if it's at least \(format(threshold))% and \(Int(minimumDelta * 1000)) ms, and significant in Welch's t-test (p < \(alpha)).")
        }
        lines.append("")
        lines.append(base.isEmpty ? "| Stage | Mean ± σ | p99 |" : "| Stage | Base (mean ± σ) | Head (mean ± σ) | Change (mean) | Change (p99) |")
        lines.append(base.isEmpty ? "|---|---:|---:|" : "|---|---:|---:|---:|---:|")

        var regressions = 0
        if base.isEmpty {
            let tail = headSamples.count > 1 ? duration(percentile(headSamples, 99)) : "–"
            lines.append("| DNS blocklist build | \(spread(headSamples)) | \(tail) |")
        } else {
            let baseMean = mean(baseSamples)
            let headMean = mean(headSamples)
            let repeated = min(baseSamples.count, headSamples.count) > 1
            var (text, regressed) = ("–", false)
            var tail = "–"
            if comparable, repeated {
                (text, regressed) = change(from: baseMean, to: headMean, absoluteFloor: minimumDelta,
                                           p: welchTTestPValue(baseSamples, headSamples))
                let (baseP99, headP99) = (percentile(baseSamples, 99), percentile(headSamples, 99))
                tail = "\(duration(baseP99)) → \(duration(headP99)), \(change(from: baseP99, to: headP99, absoluteFloor: .infinity).0)"
            } else if comparable {
                text = change(from: baseMean, to: headMean, absoluteFloor: .infinity).0 + " (1 run)"
            }
            if regressed { regressions += 1 }
            lines.append("| DNS blocklist build | \(spread(baseSamples)) | \(spread(headSamples)) | \(text) | \(tail) |")
        }
        let headMemory = head.map(\.peakMemoryBytes).max() ?? 0
        if base.isEmpty {
            lines.append("| Peak memory | \(megabytes(headMemory)) | – |")
        } else {
            let baseMemory = base.map(\.peakMemoryBytes).max() ?? 0
            let (text, regressed) = comparable ? change(from: Double(baseMemory), to: Double(headMemory), absoluteFloor: 1_048_576) : ("–", false)
            if regressed { regressions += 1 }
            lines.append("| Peak memory | \(megabytes(baseMemory)) | \(megabytes(headMemory)) | \(text) | – |")
        }
        lines.append("")
        if !base.isEmpty, comparable {
            lines.append(regressions == 0 ? "Neither measurement exceeded the regression threshold."
                                          : "**\(regressions) measurement\(regressions == 1 ? "" : "s") got worse beyond the noise threshold.** Shared CI runners are noisy, so rerun the job before acting on a small change.")
            lines.append("")
        }

        lines.append(contentsOf: outputSection())
        if let download { lines.append(contentsOf: downloadSection(download)) }

        lines.append("<details><summary>How measurements are calculated</summary>")
        lines.append("")
        lines.append("- **DNS blocklist build**: `DNSBlocklistBuilder` parses the downloaded lists from memory and serializes the blocklist.")
        lines.append("- **Peak memory**: the benchmark process's peak physical footprint while loading and building the lists.")
        lines.append("- **σ**: the standard deviation of the runs, so mean ± σ shows the typical spread. It's left out for a stage measured once.")
        lines.append("- **p99**: the 99th percentile of the runs, interpolated. With only a few runs per side it is close to the slowest run, so it shows how bad the slow runs got and is never flagged; only the mean change is.")
        lines.append("- **p**: the two-sided p-value of Welch's t-test on the base and head runs: roughly, how likely a difference in means this large is if the PR changed nothing. A change is flagged only when p < \(alpha), as well as being large enough.")
        lines.append("- **(1 run)**: one measurement per side. Its change shows a direction only and is never flagged.")
        lines.append("")
        lines.append("</details>")
        return lines.joined(separator: "\n") + "\n"
    }

    private func outputSection() -> [String] {
        guard let headOutput = head.first else { return [] }
        let heading = "<details><summary>DNS output</summary>"
        if let baseOutput = base.first {
            let rows = [
                ("Blocked domains", baseOutput.dnsDomains, headOutput.dnsDomains),
                ("Binary size (bytes)", baseOutput.dnsBytes, headOutput.dnsBytes),
            ]
            return [heading, "", "| | Base | Head |", "|---|---:|---:|"]
                + rows.map { name, before, after in
                    "| \(name) | \(count(before)) | \(count(after))\(before == after ? "" : " ⚠️") |"
                }
                + ["", "</details>", ""]
        }
        return [heading, "", "| | Count |", "|---|---:|",
                "| Blocked domains | \(count(headOutput.dnsDomains)) |",
                "| Binary size (bytes) | \(count(headOutput.dnsBytes)) |", "", "</details>", ""]
    }

    private func downloadSection(_ report: DownloadReport) -> [String] {
        let bytes = report.lists.reduce(0) { $0 + $1.bytes }
        var lines = [
            "<details><summary>Download: \(report.lists.count) lists, \(megabytes(UInt64(bytes))) in \(duration(report.totalSeconds))</summary>",
            "",
            "Fetched once from the publishers with `FilterUpdater.download`, all lists at once as in the app. "
                + "Network-bound, so it's shown for reference and not compared.",
            "",
            "| List | Size | Time | Rate |",
            "|---|---:|---:|---:|",
        ]
        for list in report.lists {
            if let error = list.error {
                lines.append("| \(list.id) | – | failed after \(list.attempts) attempts: \(error) | |")
                continue
            }
            let rate = list.seconds > 0 ? megabytes(UInt64(Double(list.bytes) / list.seconds)) + "/s" : "–"
            let retried = list.attempts > 1 ? " (\(list.attempts) attempts)" : ""
            lines.append("| \(list.id) | \(megabytes(UInt64(list.bytes))) | \(duration(list.seconds))\(retried) | \(rate) |")
        }
        lines += ["", "</details>", ""]
        return lines
    }

    /// The change as text, and whether it's a regression beyond the noise floor. With a
    /// p-value, the change must also be significant, and the p-value is shown.
    private func change(from base: Double, to head: Double, absoluteFloor: Double, p: Double? = nil) -> (String, Bool) {
        guard base > 0 else { return ("–", false) }
        let percent = (head - base) / base * 100
        let text = (percent >= 0 ? "+" : "−") + format(abs(percent)) + "%"
        let pText = p.map { $0 < 0.001 ? " (p < 0.001)" : String(format: " (p = %.3f)", $0) } ?? ""
        guard abs(percent) >= threshold, abs(head - base) >= absoluteFloor, (p ?? 0) < alpha else { return (text + pText, false) }
        return percent > 0 ? ("**\(text)** 🔺" + pText, true) : ("**\(text)** 🟢" + pText, false)
    }
}

/// "4.73 s ± 0.21 s": the mean and one standard deviation, in the mean's unit.
private func spread(_ values: [Double]) -> String {
    let center = mean(values)
    guard values.count > 1 else { return duration(center) }
    let sigma = standardDeviation(values)
    return center >= 1 ? String(format: "%.2f s ± %.2f s", center, sigma)
                       : String(format: "%.0f ms ± %.0f ms", center * 1000, sigma * 1000)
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
