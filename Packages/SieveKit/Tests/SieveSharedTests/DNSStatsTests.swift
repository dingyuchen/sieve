import SieveShared
import XCTest

final class DNSStatsTests: XCTestCase {
    private let suiteName = UUID().uuidString
    private lazy var defaults = UserDefaults(suiteName: suiteName)!

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testAddAccumulatesTotals() {
        DNSStats.add(queries: 8, blocked: 3, defaults: defaults)
        DNSStats.add(queries: 2, blocked: 1, defaults: defaults)

        let stats = DNSStats.read(defaults: defaults)
        XCTAssertEqual(stats.queries, 10)
        XCTAssertEqual(stats.blocked, 4)
    }

    func testResetClearsDisplayedCountsAndPreservesTotals() {
        DNSStats.add(queries: 10, blocked: 4, defaults: defaults)
        DNSStats.reset(defaults: defaults)

        let stats = DNSStats.read(defaults: defaults)
        XCTAssertEqual(stats.queries, 0)
        XCTAssertEqual(stats.blocked, 0)
        XCTAssertEqual(defaults.integer(forKey: "dns.queries"), 10)
        XCTAssertEqual(defaults.integer(forKey: "dns.blocked"), 4)
    }

    func testAddAfterResetCountsOnlyNewActivity() {
        DNSStats.add(queries: 10, blocked: 4, defaults: defaults)
        DNSStats.reset(defaults: defaults)
        DNSStats.add(queries: 3, blocked: 1, defaults: defaults)

        let stats = DNSStats.read(defaults: defaults)
        XCTAssertEqual(stats.queries, 3)
        XCTAssertEqual(stats.blocked, 1)
        XCTAssertEqual(defaults.integer(forKey: "dns.queries"), 13)
        XCTAssertEqual(defaults.integer(forKey: "dns.blocked"), 5)
    }

    func testReadUsesCurrentTotalsWhenTheyFallBelowBaseline() {
        DNSStats.add(queries: 10, blocked: 4, defaults: defaults)
        DNSStats.reset(defaults: defaults)
        defaults.removeObject(forKey: "dns.queries")
        defaults.removeObject(forKey: "dns.blocked")
        DNSStats.add(queries: 3, blocked: 2, defaults: defaults)

        let stats = DNSStats.read(defaults: defaults)
        XCTAssertEqual(stats.queries, 3)
        XCTAssertEqual(stats.blocked, 2)
    }
}
