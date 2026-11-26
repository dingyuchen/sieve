@testable import SieveShared
import XCTest

final class SafariSettingsRequestBudgetTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testAllowsTwoRequestsPerRollingMinute() {
        var budget = SafariSettingsRequestBudget()
        XCTAssertEqual(budget.remaining(at: t0), 2)
        XCTAssertNil(budget.nextAvailable(at: t0))
        XCTAssertTrue(budget.spend(at: t0))
        XCTAssertTrue(budget.spend(at: t0 + 20))
        XCTAssertEqual(budget.remaining(at: t0 + 20), 0)
        XCTAssertFalse(budget.spend(at: t0 + 30), "a third request inside the window is refused")
        XCTAssertEqual(budget.requests.count, 2, "a refused request is not counted")
        XCTAssertEqual(budget.nextAvailable(at: t0 + 30), t0 + 60, "the oldest request leaves first")
        XCTAssertEqual(budget.remaining(at: t0 + 60), 1)
        XCTAssertTrue(budget.spend(at: t0 + 60))
        XCTAssertEqual(budget.nextAvailable(at: t0 + 61), t0 + 80, "rolling, not a fixed minute")
        XCTAssertEqual(budget.remaining(at: t0 + 120), 2)
    }

    func testSpendingPrunesExpiredRequests() {
        var budget = SafariSettingsRequestBudget(requests: [t0, t0 + 1])
        XCTAssertTrue(budget.spend(at: t0 + 500))
        XCTAssertEqual(budget.requests, [t0 + 500])
    }

    func testClockMovingBackDoesNotBlockForLong() {
        // Sent "in the future" relative to a clock that moved back by an hour: ignored.
        let farFuture = SafariSettingsRequestBudget(requests: [t0 + 3600, t0 + 3601])
        XCTAssertEqual(farFuture.remaining(at: t0), 2)
        // Moved back by less than a window: still counted, freed at most a window after its send time.
        let nearFuture = SafariSettingsRequestBudget(requests: [t0 + 10, t0 + 20])
        XCTAssertEqual(nearFuture.remaining(at: t0), 0)
        XCTAssertEqual(nearFuture.nextAvailable(at: t0), t0 + 70)
    }

    func testClockRollbackDiscardsFarFutureRequestsPermanently() throws {
        let suite = "SafariSettingsRequestBudgetTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var budget = SafariSettingsRequestBudget(requests: [t0 + 90, t0 + 91])
        budget.save(defaults: defaults)

        let loaded = SafariSettingsRequestBudget.load(defaults: defaults, at: t0)
        XCTAssertEqual(loaded.remaining(at: t0 + 31), 2)
        XCTAssertEqual(SafariSettingsRequestBudget.load(defaults: defaults, at: t0 + 31), loaded)

        budget.prune(at: t0)
        XCTAssertEqual(budget.remaining(at: t0 + 31), 2)
    }

    func testPersistsAcrossLaunches() throws {
        let suite = "SafariSettingsRequestBudgetTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(SafariSettingsRequestBudget.load(defaults: defaults, at: t0 + 10), SafariSettingsRequestBudget())
        var budget = SafariSettingsRequestBudget()
        _ = budget.spend(at: t0)
        _ = budget.spend(at: t0 + 5)
        budget.save(defaults: defaults)
        let reloaded = SafariSettingsRequestBudget.load(defaults: defaults, at: t0 + 10)
        XCTAssertEqual(reloaded, budget)
        XCTAssertEqual(reloaded.remaining(at: t0 + 10), 0)
    }
}
