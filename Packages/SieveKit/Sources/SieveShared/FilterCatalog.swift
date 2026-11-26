import Foundation

public enum FilterListGroup: String, CaseIterable, Codable, Sendable {
    case dns, builtIn, ads, privacy, malware, multipurpose, annoyances, regions, custom

    public var title: String {
        switch self {
        case .dns: return "DNS"
        case .builtIn: return "Built-in"
        case .ads: return "Ads"
        case .privacy: return "Privacy"
        case .malware: return "Malware protection, security"
        case .multipurpose: return "Multipurpose"
        case .annoyances: return "Annoyances"
        case .regions: return "Regions, languages"
        case .custom: return "Custom"
        }
    }
}

extension FilterListConfig {
    public var group: FilterListGroup {
        isCustom ? .custom : FilterCatalog.group(id: id)
    }
}

/// Built-in filter lists from uBlock Origin's catalog, plus two DNS-specific lists.
public enum FilterCatalog {
    private struct Entry: Sendable {
        let list: FilterListConfig
        let group: FilterListGroup
        let languages: [String]
    }

    private static func list(_ id: String, _ group: FilterListGroup, _ name: String, _ url: String,
                             enabled: Bool = false, languages: String = "") -> Entry {
        Entry(list: FilterListConfig(id: id, name: name, url: URL(string: url)!, enabled: enabled),
              group: group, languages: languages.split(separator: " ").map(String.init))
    }

    public static let defaults: [FilterListConfig] = entries.map(\.list)

    public static func entry(id: String) -> FilterListConfig? {
        byID[id]?.list
    }

    fileprivate static func group(id: String) -> FilterListGroup {
        byID[id]?.group ?? .custom
    }

    static func firstLaunchLists(preferredLanguages: [String]) -> [FilterListConfig] {
        let codes = Set(preferredLanguages.compactMap {
            Locale.Language(identifier: $0).languageCode?.identifier.lowercased()
        })
        return entries.map { entry in
            var list = entry.list
            if entry.group == .regions, !codes.isDisjoint(with: entry.languages) {
                list.enabled = true
            }
            return list
        }
    }

    private static let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.list.id, $0) })

    // uAssets CDN copies inline includes. The malware feeds use their DNS-compatible variants.
    private static let entries: [Entry] = [
        list("ublock-filters", .builtIn, "uBlock filters – Ads",
             "https://ublockorigin.github.io/uAssetsCDN/filters/filters.min.txt", enabled: true),
        list("ublock-badware", .builtIn, "uBlock filters – Badware risks",
             "https://ublockorigin.github.io/uAssetsCDN/filters/badware.min.txt", enabled: true),
        list("ublock-privacy", .builtIn, "uBlock filters – Privacy",
             "https://ublockorigin.github.io/uAssetsCDN/filters/privacy.min.txt", enabled: true),
        list("ublock-unbreak", .builtIn, "uBlock filters – Unbreak",
             "https://ublockorigin.github.io/uAssetsCDN/filters/unbreak.min.txt", enabled: true),
        list("ublock-quick-fixes", .builtIn, "uBlock filters – Quick fixes",
             "https://ublockorigin.github.io/uAssetsCDN/filters/quick-fixes.min.txt", enabled: true),
        list("ublock-experimental", .builtIn, "uBlock filters – Experimental",
             "https://ublockorigin.github.io/uAssetsCDN/filters/experimental.min.txt"),
        list("adguard-generic", .ads, "AdGuard – Ads",
             "https://filters.adtidy.org/extension/ublock/filters/2_without_easylist.txt"),
        list("adguard-mobile", .ads, "AdGuard – Mobile Ads",
             "https://filters.adtidy.org/extension/ublock/filters/11.txt"),
        list("easylist", .ads, "EasyList",
             "https://ublockorigin.github.io/uAssets/thirdparties/easylist.txt", enabled: true),
        list("adguard-spyware-url", .privacy, "AdGuard/uBO – URL Tracking Protection",
             "https://ublockorigin.github.io/uAssetsCDN/filters/privacy-removeparam.txt"),
        list("block-lan", .privacy, "Block Outsider Intrusion into LAN",
             "https://ublockorigin.github.io/uAssetsCDN/filters/lan-block.txt"),
        list("easyprivacy", .privacy, "EasyPrivacy",
             "https://ublockorigin.github.io/uAssets/thirdparties/easyprivacy.txt", enabled: true),
        list("urlhaus-1", .malware, "Online Malicious URL Blocklist",
             "https://malware-filter.gitlab.io/urlhaus-filter/urlhaus-filter-domains-online.txt", enabled: true),
        list("curben-phishing", .malware, "Phishing URL Blocklist",
             "https://malware-filter.gitlab.io/phishing-filter/phishing-filter-hosts.txt"),
        list("adguard-cookies", .annoyances, "AdGuard – Cookie Notices",
             "https://filters.adtidy.org/extension/ublock/filters/18.txt"),
        list("ublock-cookies-adguard", .annoyances, "uBlock filters – Cookie Notices",
             "https://ublockorigin.github.io/uAssetsCDN/filters/annoyances-cookies.txt"),
        list("fanboy-cookiemonster", .annoyances, "EasyList – Cookie Notices",
             "https://ublockorigin.github.io/uAssets/thirdparties/easylist-cookies.txt"),
        list("adguard-social", .annoyances, "AdGuard – Social Widgets",
             "https://filters.adtidy.org/extension/ublock/filters/4.txt"),
        list("fanboy-social", .annoyances, "EasyList – Social Widgets",
             "https://ublockorigin.github.io/uAssets/thirdparties/easylist-social.txt"),
        list("fanboy-thirdparty_social", .annoyances, "Fanboy – Anti-Facebook",
             "https://secure.fanboy.co.nz/fanboy-antifacebook.txt"),
        list("adguard-popup-overlays", .annoyances, "AdGuard – Popup Overlays",
             "https://filters.adtidy.org/extension/ublock/filters/19.txt"),
        list("adguard-mobile-app-banners", .annoyances, "AdGuard – Mobile App Banners",
             "https://filters.adtidy.org/extension/ublock/filters/20.txt"),
        list("adguard-other-annoyances", .annoyances, "AdGuard – Other Annoyances",
             "https://filters.adtidy.org/extension/ublock/filters/21.txt"),
        list("adguard-widgets", .annoyances, "AdGuard – Widgets",
             "https://filters.adtidy.org/extension/ublock/filters/22.txt"),
        list("easylist-annoyances", .annoyances, "EasyList – Other Annoyances",
             "https://ublockorigin.github.io/uAssets/thirdparties/easylist-annoyances.txt"),
        list("easylist-chat", .annoyances, "EasyList – Chat Widgets",
             "https://ublockorigin.github.io/uAssets/thirdparties/easylist-chat.txt"),
        list("fanboy-ai-suggestions", .annoyances, "EasyList – AI Widgets",
             "https://ublockorigin.github.io/uAssets/thirdparties/easylist-ai.txt"),
        list("easylist-newsletters", .annoyances, "EasyList – Newsletter Notices",
             "https://ublockorigin.github.io/uAssets/thirdparties/easylist-newsletters.txt"),
        list("easylist-notifications", .annoyances, "EasyList – Notifications",
             "https://ublockorigin.github.io/uAssets/thirdparties/easylist-notifications.txt"),
        list("ublock-annoyances", .annoyances, "uBlock filters – Annoyances",
             "https://ublockorigin.github.io/uAssetsCDN/filters/annoyances.min.txt"),
        list("dpollock-0", .multipurpose, "Dan Pollock’s hosts file",
             "https://someonewhocares.org/hosts/hosts"),
        list("plowe-0", .multipurpose, "Peter Lowe’s Ad and tracking server list",
             "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=hosts&showintro=1&mimetype=plaintext", enabled: true),
        list("ALB-0", .regions, "🇦🇱al 🇽🇰xk: Adblock List for Albania",
             "https://raw.githubusercontent.com/AnXh3L0/blocklist/master/albanian-easylist-addition/Albania.txt", languages: "sq"),
        list("ara-0", .regions, "🇪🇬eg 🇸🇦sa 🇲🇦ma 🇩🇿dz: Liste AR",
             "https://easylist-downloads.adblockplus.org/Liste_AR.txt", languages: "ar kab"),
        list("BGR-0", .regions, "🇧🇬bg: Bulgarian Adblock list",
             "https://stanev.org/abp/adblock_bg.txt", languages: "bg mk"),
        list("CHN-0", .regions, "🇨🇳cn 🇹🇼tw: AdGuard Chinese (中文)",
             "https://filters.adtidy.org/extension/ublock/filters/224.txt", languages: "ug zh"),
        list("CZE-0", .regions, "🇨🇿cz 🇸🇰sk: EasyList Czech and Slovak",
             "https://raw.githubusercontent.com/tomasko126/easylistczechandslovak/master/filters.txt", languages: "cs sk"),
        list("DEU-0", .regions, "🇩🇪de 🇨🇭ch 🇦🇹at: EasyList Germany",
             "https://easylist.to/easylistgermany/easylistgermany.txt", languages: "de dsb hsb lb rm"),
        list("EST-0", .regions, "🇪🇪ee: Eesti saitidele kohandatud filter",
             "https://ubo-et.lepik.io/list.txt", languages: "et"),
        list("FIN-0", .regions, "🇫🇮fi: Adblock List for Finland",
             "https://raw.githubusercontent.com/finnish-easylist-addition/finnish-easylist-addition/gh-pages/Finland_adb.txt", languages: "fi"),
        list("FRA-0", .regions, "🇫🇷fr 🇧🇪be 🇨🇦ca: AdGuard Français",
             "https://filters.adtidy.org/extension/ublock/filters/16.txt", languages: "ar br ff fr kab lb oc son"),
        list("GRC-0", .regions, "🇬🇷gr 🇨🇾cy: Greek AdBlock Filter",
             "https://www.void.gr/kargig/void-gr-filters.txt", languages: "el"),
        list("HRV-0", .regions, "🇭🇷hr 🇷🇸rs: Dandelion Sprout's Serbo-Croatian filters",
             "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/SerboCroatianList.txt", languages: "bs hr sr"),
        list("HUN-0", .regions, "🇭🇺hu: hufilter",
             "https://cdn.jsdelivr.net/gh/hufilter/hufilter@gh-pages/hufilter-ublock.txt", languages: "hu"),
        list("IDN-0", .regions, "🇮🇩id 🇲🇾my: ABPindo",
             "https://raw.githubusercontent.com/ABPindo/indonesianadblockrules/master/subscriptions/abpindo.txt", languages: "id ms"),
        list("IND-0", .regions, "🇮🇳in 🇱🇰lk 🇳🇵np: IndianList",
             "https://easylist-downloads.adblockplus.org/indianlist.txt", languages: "as bn gu hi kn ml mr ne pa sat si ta te"),
        list("IRN-0", .regions, "🇮🇷ir: فارسی (Persian)",
             "https://raw.githubusercontent.com/PersianBlocker/PersianBlocker/main/PersianBlocker.txt", languages: "fa ps tg"),
        list("ISL-0", .regions, "🇮🇸is: Icelandic ABP List",
             "https://raw.githubusercontent.com/brave/adblock-lists/master/custom/is.txt", languages: "is"),
        list("ISR-0", .regions, "🇮🇱il: EasyList Hebrew",
             "https://raw.githubusercontent.com/easylist/EasyListHebrew/master/EasyListHebrew.txt", languages: "he"),
        list("ITA-0", .regions, "🇮🇹it: EasyList Italy",
             "https://easylist-downloads.adblockplus.org/easylistitaly.txt", languages: "fur it lij sc"),
        list("JPN-1", .regions, "🇯🇵jp: AdGuard Japanese",
             "https://filters.adtidy.org/extension/ublock/filters/7.txt", languages: "ja"),
        list("KOR-1", .regions, "🇰🇷kr: 한국어 (Korean)",
             "https://cdn.jsdelivr.net/npm/@filteringdev/filterslists-ko@latest/dist/filterslist-uBlockOrigin-classic.txt", languages: "ko"),
        list("LTU-0", .regions, "🇱🇹lt: EasyList Lithuania",
             "https://raw.githubusercontent.com/EasyList-Lithuania/easylist_lithuania/master/easylistlithuania.txt", languages: "lt"),
        list("LVA-0", .regions, "🇱🇻lv: Latvian List",
             "https://raw.githubusercontent.com/Latvian-List/adblock-latvian/master/lists/latvian-list.txt", languages: "lv"),
        list("MKD-0", .regions, "🇲🇰mk: Macedonian adBlock Filters",
             "https://raw.githubusercontent.com/DeepSpaceHarbor/Macedonian-adBlock-Filters/master/Filters", languages: "mk"),
        list("NLD-0", .regions, "🇳🇱nl 🇧🇪be: AdGuard Dutch",
             "https://filters.adtidy.org/extension/ublock/filters/8.txt", languages: "af fy nl"),
        list("NOR-0", .regions, "🇳🇴no 🇩🇰dk 🇮🇸is: Dandelion Sprouts nordiske filtre",
             "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/NorwegianList.txt", languages: "nb nn no da is"),
        list("POL-0", .regions, "🇵🇱pl: Oficjalne Polskie Filtry do uBlocka Origin",
             "https://raw.githubusercontent.com/MajkiIT/polish-ads-filter/master/polish-adblock-filters/adblock.txt", languages: "szl pl _"),
        list("POL-3", .regions, "🇵🇱pl: CERT.PL's Warning List",
             "https://hole.cert.pl/domains/v2/domains_ublock.txt", languages: "szl pl"),
        list("ROU-1", .regions, "🇷🇴ro 🇲🇩md: Romanian Ad (ROad) Block List Light",
             "https://raw.githubusercontent.com/tcptomato/ROad-Block/master/road-block-filters-light.txt", languages: "ro"),
        list("RUS-0", .regions, "🇷🇺ru 🇺🇦ua 🇺🇿uz 🇰🇿kz: RU AdList",
             "https://raw.githubusercontent.com/easylist/ruadlist/master/RuAdList-uBO.txt", languages: "be kk tt ru uz"),
        list("RUS-1", .regions, "🇷🇺ru 🇺🇦ua 🇺🇿uz 🇰🇿kz: RU AdList: Counters",
             "https://raw.githubusercontent.com/easylist/ruadlist/master/cntblock.txt"),
        list("spa-0", .regions, "🇪🇸es 🇦🇷ar 🇲🇽mx 🇨🇴co: EasyList Spanish",
             "https://easylist-downloads.adblockplus.org/easylistspanish.txt", languages: "an ast ca cak es eu gl gn trs quz"),
        list("spa-1", .regions, "🇪🇸es 🇦🇷ar 🇧🇷br 🇵🇹pt: AdGuard Spanish/Portuguese",
             "https://filters.adtidy.org/extension/ublock/filters/9.txt", languages: "an ast ca cak es eu gl gn trs pt quz"),
        list("SVN-0", .regions, "🇸🇮si: Slovenian List",
             "https://raw.githubusercontent.com/betterwebleon/slovenian-list/master/filters.txt", languages: "sl"),
        list("SWE-1", .regions, "🇸🇪se: Frellwit's Swedish Filter",
             "https://raw.githubusercontent.com/lassekongo83/Frellwits-filter-lists/master/Frellwits-Swedish-Filter.txt", languages: "sv"),
        list("THA-0", .regions, "🇹🇭th: EasyList Thailand",
             "https://raw.githubusercontent.com/easylist-thailand/easylist-thailand/master/subscription/easylist-thailand.txt", languages: "th"),
        list("TUR-0", .regions, "🇹🇷tr: AdGuard Turkish",
             "https://filters.adtidy.org/extension/ublock/filters/13.txt", languages: "tr"),
        list("UKR-0", .regions, "🇺🇦ua: AdGuard Ukrainian",
             "https://filters.adtidy.org/extension/ublock/filters/23.txt", languages: "uk"),
        list("VIE-1", .regions, "🇻🇳vn: ABPVN List",
             "https://raw.githubusercontent.com/abpvn/abpvn/master/filter/abpvn_ublock.txt", languages: "vi"),
        list("adguard-dns", .dns, "AdGuard DNS filter",
             "https://adguardteam.github.io/AdGuardSDNSFilter/Filters/filter.txt", enabled: true),
        list("stevenblack-hosts", .dns, "StevenBlack Unified Hosts",
             "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts"),
    ]
}
