import XCTest

/// Steps of the real-world flow, driven by `scripts/record-flows.sh realworld`.
///
/// Safari loads the real websites from the host (`simctl openurl`) and results are read
/// off screenshots: with XCUITest automation active, heavy ad-laden pages crash the
/// Simulator's WebContent process inside JavaScriptCore (it doesn't happen without
/// automation). So these steps only drive the Sieve app, never Safari.
final class RealWorldSteps: XCTestCase {
    let sieve = SieveDriver()
    let safari = SafariDriver()
    /// Site to allowlist; override with `TEST_RUNNER_SIEVE_SITE=<host>` on the xcodebuild line.
    static var testerHost: String { ProcessInfo.processInfo.environment["SIEVE_SITE"] ?? "adblock-tester.com" }

    override func setUp() { continueAfterFailure = true }

    /// Turns Sieve off for adblock-tester.com from the app's Allowlist tab.
    func testAllowlistTester() {
        let app = sieve.app
        app.launch()
        sieve.tab("Allowlist")
        let field = waitFor(app.textFields["example.com"])
        field.tap()
        field.typeText(Self.testerHost)
        pause()
        app.buttons["Add"].tap()
        waitFor(app.staticTexts[Self.testerHost])
        let t0 = Date()
        sieve.waitForUpdateToFinish(self, timeout: 300)
        print("TIMING allowlist add → Safari reload finished in \(Int(Date().timeIntervalSince(t0)))s")
        XCTAssertFalse(sieve.errorBanner.exists)
        pause(1.5)
    }

    /// Turns Sieve back on for adblock-tester.com.
    func testRemoveTesterFromAllowlist() {
        let app = sieve.app
        app.launch()
        sieve.tab("Allowlist")
        let row = waitFor(app.staticTexts[Self.testerHost])
        row.swipeLeft(); pause(0.8)
        waitFor(app.buttons["Delete"]).tap()
        let t0 = Date()
        sieve.waitForUpdateToFinish(self, timeout: 300)
        print("TIMING allowlist remove → Safari reload finished in \(Int(Date().timeIntervalSince(t0)))s")
        XCTAssertFalse(app.staticTexts[Self.testerHost].exists)
        pause(1.5)
    }
}
