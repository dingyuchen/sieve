import FilterKit
import Foundation

/// Built-in filter lists, downloaded directly from their publishers (no Sieve server).
/// AdGuard publishes Safari-optimized variants of its lists, which convert faster
/// and fit comfortably within the per-blocker rule limit.
public enum FilterCatalog {
    private static func list(_ id: String, _ name: String, _ url: String, _ target: FilterListConfig.Target, enabled: Bool) -> FilterListConfig {
        FilterListConfig(id: id, name: name, url: URL(string: url)!, target: target, enabled: enabled)
    }

    public static let defaults: [FilterListConfig] = [
        // Ads
        list("adguard-base", "AdGuard Base", "https://filters.adtidy.org/ios/filters/2_optimized.txt", .contentBlocker(.general), enabled: true),
        list("adguard-mobile", "AdGuard Mobile Ads", "https://filters.adtidy.org/ios/filters/11_optimized.txt", .contentBlocker(.general), enabled: true),
        list("ublock-filters", "uBlock filters", "https://ublockorigin.github.io/uAssets/filters/filters.txt", .contentBlocker(.general), enabled: true),
        list("easylist", "EasyList", "https://easylist.to/easylist/easylist.txt", .contentBlocker(.general), enabled: false),
        // Privacy
        list("adguard-tracking", "AdGuard Tracking Protection", "https://filters.adtidy.org/ios/filters/3_optimized.txt", .contentBlocker(.privacy), enabled: true),
        list("easyprivacy", "EasyPrivacy", "https://easylist.to/easylist/easyprivacy.txt", .contentBlocker(.privacy), enabled: false),
        // Social
        list("adguard-social", "AdGuard Social Media", "https://filters.adtidy.org/ios/filters/4_optimized.txt", .contentBlocker(.social), enabled: true),
        list("fanboy-social", "Fanboy's Social Blocking", "https://easylist.to/easylist/fanboy-social.txt", .contentBlocker(.social), enabled: false),
        // Annoyances (off by default: these break sites more often)
        list("adguard-cookies", "AdGuard Cookie Notices", "https://filters.adtidy.org/ios/filters/18_optimized.txt", .contentBlocker(.annoyances), enabled: false),
        list("adguard-popups", "AdGuard Popups", "https://filters.adtidy.org/ios/filters/19_optimized.txt", .contentBlocker(.annoyances), enabled: false),
        list("adguard-app-banners", "AdGuard Mobile App Banners", "https://filters.adtidy.org/ios/filters/20_optimized.txt", .contentBlocker(.annoyances), enabled: false),
        list("adguard-other-annoyances", "AdGuard Other Annoyances", "https://filters.adtidy.org/ios/filters/21_optimized.txt", .contentBlocker(.annoyances), enabled: false),
        // DNS (system-wide, used by the packet tunnel)
        list("adguard-dns", "AdGuard DNS filter", "https://adguardteam.github.io/AdGuardSDNSFilter/Filters/filter.txt", .dns, enabled: true),
        list("stevenblack-hosts", "StevenBlack Unified Hosts", "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts", .dns, enabled: false),
    ]
}
