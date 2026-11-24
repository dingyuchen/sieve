import FilterKit
import Foundation
import SieveShared

/// Fetches the lists with the app's own `FilterUpdater.download` into `root` (laid out like
/// the App Group container) and times each one. All lists are fetched at once, as in the app.
func download(lists: [FilterListConfig], root: URL, retries: Int) async throws -> DownloadReport {
    let paths = SharedPaths(root: root)
    try paths.createDirectories()
    let updater = FilterUpdater(paths: paths)
    let session = URLSession(configuration: .ephemeral)

    let clock = ContinuousClock()
    let start = clock.now
    let results = await withTaskGroup(of: DownloadReport.List.self) { group in
        for list in lists {
            group.addTask {
                var attempt = 0
                while true {
                    attempt += 1
                    let began = clock.now
                    // One list per call so each gets its own timing; the code path is the app's.
                    let error = await updater.download([list], session: session)[list.id] ?? "not attempted"
                    let elapsed = seconds(of: clock.now - began)
                    if error == nil || attempt > retries {
                        let bytes = (try? FileManager.default.attributesOfItem(atPath: paths.listText(id: list.id).path)[.size] as? Int) ?? 0
                        return DownloadReport.List(id: list.id, target: Manifest.name(of: list.target), seconds: elapsed,
                                                   bytes: error == nil ? bytes : 0, attempts: attempt, error: error)
                    }
                }
            }
        }
        var results: [DownloadReport.List] = []
        for await result in group { results.append(result) }
        return results
    }
    let total = seconds(of: clock.now - start)

    let order = Dictionary(uniqueKeysWithValues: lists.enumerated().map { ($1.id, $0) })
    let sorted = results.sorted { order[$0.id, default: 0] < order[$1.id, default: 0] }
    let manifest = Manifest(date: Date(), lists: sorted.filter { $0.error == nil }.compactMap { result in
        guard let list = lists.first(where: { $0.id == result.id }) else { return nil }
        return Manifest.Entry(id: list.id, target: result.target, url: list.url.absoluteString, bytes: result.bytes)
    })
    try JSONEncoder.bench.encode(manifest).write(to: Manifest.url(in: root), options: .atomic)
    return DownloadReport(date: Date(), totalSeconds: total, lists: sorted)
}

/// `default` = the lists the app enables out of the box, `all` = the whole catalog,
/// otherwise a comma-separated list of catalog ids.
func catalogLists(_ selection: String) throws -> [FilterListConfig] {
    switch selection {
    case "default": return FilterCatalog.defaults.filter(\.enabled)
    case "all": return FilterCatalog.defaults.map(enabled)
    default:
        var seen = Set<String>()
        return try selection.split(separator: ",").map(String.init).filter { seen.insert($0).inserted }.map { id in
            guard let list = FilterCatalog.defaults.first(where: { $0.id == id }) else {
                throw BenchError("unknown list \(id); known: \(FilterCatalog.defaults.map(\.id).joined(separator: ", "))")
            }
            return enabled(list)
        }
    }
}

/// `FilterUpdater.download` skips disabled lists, and the catalog disables some by default.
private func enabled(_ list: FilterListConfig) -> FilterListConfig {
    var list = list
    list.enabled = true
    return list
}

struct BenchError: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}
