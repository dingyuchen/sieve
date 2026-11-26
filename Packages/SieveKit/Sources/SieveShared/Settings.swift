import FilterKit
import Foundation

public struct FilterListConfig: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var url: URL
    public var enabled: Bool
    public var isCustom: Bool

    public init(id: String, name: String, url: URL, enabled: Bool, isCustom: Bool = false) {
        self.id = id
        self.name = name
        self.url = url
        self.enabled = enabled
        self.isCustom = isCustom
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, url, enabled, isCustom
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        url = try values.decode(URL.self, forKey: .url)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        isCustom = try values.decodeIfPresent(Bool.self, forKey: .isCustom) ?? false
    }
}

public enum DNSUpstream: String, Codable, CaseIterable, Identifiable, Sendable {
    case cloudflare, quad9, google

    public var id: String { rawValue }

    /// IP-literal DoH endpoints: no bootstrap DNS lookup is needed inside the tunnel.
    public var url: URL {
        switch self {
        case .cloudflare: return URL(string: "https://1.1.1.1/dns-query")!
        case .quad9: return URL(string: "https://9.9.9.9/dns-query")!
        case .google: return URL(string: "https://8.8.8.8/dns-query")!
        }
    }

    public var displayName: String {
        switch self {
        case .cloudflare: return "Cloudflare (1.1.1.1)"
        case .quad9: return "Quad9 (9.9.9.9)"
        case .google: return "Google (8.8.8.8)"
        }
    }
}

public struct SieveSettings: Codable, Hashable, Sendable {
    public var lists: [FilterListConfig]
    public var userRules: String
    public var allowlist: [String]
    public var dnsEnabled: Bool
    public var dnsUpstream: DNSUpstream

    public init(lists: [FilterListConfig] = FilterCatalog.defaults, userRules: String = "", allowlist: [String] = [],
                dnsEnabled: Bool = false, dnsUpstream: DNSUpstream = .cloudflare) {
        self.lists = lists
        self.userRules = userRules
        self.allowlist = allowlist
        self.dnsEnabled = dnsEnabled
        self.dnsUpstream = dnsUpstream
    }

    private enum CodingKeys: String, CodingKey {
        case lists, userRules, allowlist, dnsEnabled, dnsUpstream
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        lists = try values.decode([StoredList].self, forKey: .lists).compactMap(\.list)
        userRules = try values.decode(String.self, forKey: .userRules)
        allowlist = try values.decode([String].self, forKey: .allowlist)
        dnsEnabled = try values.decode(Bool.self, forKey: .dnsEnabled)
        dnsUpstream = try values.decode(DNSUpstream.self, forKey: .dnsUpstream)
    }

    static func legacyLists(from data: Data) throws -> [(config: FilterListConfig, wasDNS: Bool)] {
        struct StoredLists: Decodable { let lists: [StoredList] }
        return try JSONDecoder().decode(StoredLists.self, from: data).lists.compactMap {
            guard let target = $0.target else { return nil }
            if case .dns = target { return ($0.original, true) }
            return ($0.original, false)
        }
    }

    private struct StoredList: Decodable {
        private enum CodingKeys: String, CodingKey { case target }

        // The old target enum encoded its associated shard as a string.
        enum LegacyTarget: Decodable {
            case contentBlocker(String)
            case dns
        }

        let original: FilterListConfig
        let target: LegacyTarget?
        let list: FilterListConfig?

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            target = try values.decodeIfPresent(LegacyTarget.self, forKey: .target)
            original = try FilterListConfig(from: decoder)
            var config = original
            if case .contentBlocker? = target {
                // Keep custom URLs for users to opt back into after checking their DNS rules.
                guard config.isCustom else {
                    list = nil
                    return
                }
                config.enabled = false
            }
            list = config
        }
    }

    public var allowlistSet: Set<String> { Set(allowlist.map(Domain.normalize)) }

    /// Sets whether `host` is allowlisted. Applying the same edit again has no effect.
    /// - Returns: whether the host is allowlisted afterwards.
    @discardableResult
    public mutating func setAllowlisted(_ host: String, _ allowlisted: Bool) -> Bool {
        let domain = Self.allowlistDomain(for: host)
        if allowlisted {
            if !allowlist.contains(domain) { allowlist.append(domain); allowlist.sort() }
        } else {
            allowlist.removeAll { $0 == domain }
        }
        return isAllowlisted(host)
    }

    public func isAllowlisted(_ host: String) -> Bool {
        let normalized = Domain.normalize(host)
        return allowlist.contains { Domain.host(normalized, isOrIsSubdomainOf: $0) }
    }

    public static func allowlistDomain(for host: String) -> String {
        var d = Domain.normalize(host)
        if d.hasPrefix("www.") { d.removeFirst(4) }
        return d
    }

    /// Refreshes catalog metadata while preserving the user's list choices.
    mutating func mergeCatalog() {
        lists = lists.compactMap { list in
            guard !list.isCustom else { return list }
            guard var current = FilterCatalog.entry(id: list.id) else { return nil }
            current.enabled = list.enabled
            return current
        }
        let known = Set(lists.map(\.id))
        lists.append(contentsOf: FilterCatalog.defaults.filter { !known.contains($0.id) })
    }
}

/// Reads and writes `settings.json` in the App Group with file coordination,
/// then notifies other processes (extensions) through a Darwin notification.
public struct SettingsStore: Sendable {
    public let paths: SharedPaths

    public init(paths: SharedPaths = .current) { self.paths = paths }

    public enum ReadError: Error {
        /// The file could not be read. It may become accessible later.
        case unreadable(Error)
        /// The file does not contain valid settings.
        case damaged(Error)
    }

    /// Saves the initial list choices when the settings file is missing.
    public func load() throws -> SieveSettings {
        try load(preferredLanguages: Locale.preferredLanguages)
    }

    func load(preferredLanguages: [String]) throws -> SieveSettings {
        do {
            if let settings = try Coordinated.read(paths.settings, read) {
                return settings
            }
            return try Coordinated.write(paths.settings) { url in
                // Another process may have created settings since the read.
                if let settings = try read(url) { return settings }
                let settings = Self.initialSettings(preferredLanguages: preferredLanguages)
                try JSONFile.write(settings, to: url)
                return settings
            }
        } catch let error as ReadError {
            throw error
        } catch {
            throw ReadError.unreadable(error)
        }
    }

    /// Applies an edit to the latest settings under file coordination.
    @discardableResult
    public func update<T>(_ body: (inout SieveSettings) throws -> T) throws -> T {
        let (result, changed) = try Coordinated.write(paths.settings) { url in
            let original = try read(url)
            var settings = original ?? Self.initialSettings(preferredLanguages: Locale.preferredLanguages)
            let result = try body(&settings)
            guard settings != original else { return (result, false) }
            try JSONFile.write(settings, to: url)
            return (result, true)
        }
        if changed { DarwinNotification.settingsChanged.post() }
        return result
    }

    /// Keeps a copy of damaged settings by moving the file after rechecking it under coordination.
    public func setAsideIfDamaged() throws -> URL? {
        let kept = paths.root.appendingPathComponent("settings.damaged-\(UUID().uuidString).json")
        let movedTo: URL? = try Coordinated.write(paths.settings, options: .forMoving) { url in
            do {
                _ = try read(url)
                return nil
            } catch ReadError.damaged {
                try FileManager.default.moveItem(at: url, to: kept)
                return kept
            }
        }
        if movedTo != nil { DarwinNotification.settingsChanged.post() }
        return movedTo
    }

    private static func initialSettings(preferredLanguages: [String]) -> SieveSettings {
        SieveSettings(lists: FilterCatalog.firstLaunchLists(preferredLanguages: preferredLanguages))
    }

    private func read(_ url: URL) throws -> SieveSettings? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch where error.isNoSuchFile {
            return nil
        } catch {
            throw ReadError.unreadable(error)
        }
        var settings: SieveSettings
        do {
            settings = try JSONDecoder().decode(SieveSettings.self, from: data)
        } catch {
            throw ReadError.damaged(error)
        }
        settings.mergeCatalog()
        try DownloadsStore(paths: paths).migrateLegacySources(SieveSettings.legacyLists(from: data), current: settings.lists)
        return settings
    }
}
