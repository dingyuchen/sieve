import XCTest

/// End-to-end app flows recorded by scripts/record-flows.sh.
final class SieveFlowTests: XCTestCase {
    let sieve = SieveDriver()

    override func setUp() {
        continueAfterFailure = false
    }

    func test01_Onboarding() {
        let app = sieve.app
        app.launch()

        waitFor(app.navigationBars["Sieve"])
        let count = app.staticTexts["dns-domain-count"]
        waitUntil(timeout: 20, "First launch should start downloading the filter lists") {
            sieve.busy.firstMatch.exists || count.exists
        }
        waitFor(count, timeout: 120, "First launch should build the DNS blocklist")
        sieve.waitForUpdateToFinish(self)
        XCTAssertGreaterThan(sieve.domainCount, 0, "The DNS blocklist should contain domains")
        XCTAssertFalse(sieve.buildError.exists)
        attachScreenshot("Protection after first update")
        pause()
    }

    func test02_Filters() {
        let app = sieve.app
        app.launch()
        sieve.tab("Filters")

        let hosts = waitFor(app.switches["filter-list-stevenblack-hosts"])
        XCTAssertEqual(hosts.value as? String, "0")
        sieve.flip(hosts)
        XCTAssertEqual(hosts.value as? String, "1")
        waitUntil(timeout: 120, "StevenBlack should show its download status and built domain count") {
            hosts.label.contains("Updated") && hosts.label.contains("DNS domains")
        }
        pause()

        app.navigationBars["Filters"].buttons["Add list"].tap()
        let sheet = waitFor(app.navigationBars["Add Filter List"])
        let add = sheet.buttons["Add"]
        XCTAssertFalse(add.isEnabled)
        let name = app.textFields["Name"]
        name.tap()
        name.typeText("Sieve test list")
        let url = app.textFields["https://example.com/filters.txt"]
        url.tap()
        let invalidURL = "not a url"
        url.typeText(invalidURL)
        XCTAssertFalse(add.isEnabled)
        url.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: invalidURL.count))
        url.typeText("https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts")
        XCTAssertTrue(add.isEnabled)
        add.tap()

        let custom = sieve.listSwitch("Sieve test list")
        for _ in 0..<20 where !custom.isHittable { app.swipeUp() }
        waitFor(custom)
        waitUntil(timeout: 120, "Custom DNS list should finish downloading") { custom.label.contains("Updated") }
        // The last row can sit under the floating tab bar while still counting as hittable; a
        // swipe there would hit the tab bar instead, so scroll until the row is clear of it.
        let tabBar = app.tabBars.firstMatch
        for _ in 0..<5 where tabBar.exists && custom.frame.maxY > tabBar.frame.minY { app.swipeUp() }
        pause()
        custom.swipeLeft()
        waitFor(app.buttons["Delete"]).tap()
        waitUntil(timeout: 10, "Custom list should be removed") { !custom.exists }

        for _ in 0..<20 where !hosts.isHittable { app.swipeDown() }
        sieve.flip(hosts)
        XCTAssertEqual(hosts.value as? String, "0")
        sieve.waitForUpdateToFinish(self)
    }

    func test03_MyRules() {
        let app = sieve.app
        let rule = "||sieve-test-\(UUID().uuidString.lowercased()).example^"
        app.launch()
        sieve.tab("My Rules")

        let editor = waitFor(app.textViews.firstMatch)
        let save = app.navigationBars["My Rules"].buttons["Save"]
        XCTAssertFalse(save.isEnabled)
        let savedRules = editor.value as? String ?? ""
        let separator = savedRules.isEmpty || savedRules.hasSuffix("\n") ? "" : "\n"
        let appendedRule = separator + rule
        editor.tap()
        editor.typeKey(.downArrow, modifierFlags: .command)
        editor.typeText(appendedRule)
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertFalse(save.isEnabled)
        sieve.waitForUpdateToFinish(self)

        app.terminate()
        app.launch()
        sieve.tab("My Rules")
        waitUntil(timeout: 10, "The existing rules and appended DNS rule should persist after relaunch") {
            (editor.value as? String) == savedRules + appendedRule
        }
        pause()
    }

    func test04_Allowlist() {
        let app = sieve.app
        app.launch()
        sieve.tab("Allowlist")

        let field = waitFor(app.textFields["example.com"])
        let add = app.buttons["Add"]
        let invalidDomain = "not a domain!"
        field.tap()
        field.typeText(invalidDomain)
        XCTAssertFalse(add.isEnabled)
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: invalidDomain.count))
        field.typeText("www.Example.com")
        XCTAssertTrue(add.isEnabled)
        add.tap()
        let row = waitFor(app.staticTexts["example.com"], timeout: 5, "The normalized domain should be listed")
        pause()

        row.swipeLeft()
        waitFor(app.buttons["Delete"]).tap()
        waitUntil(timeout: 10, "The domain should be removed") { !row.exists }
        pause()
    }

    // MARK: 5. DNS protection and manual update

    func test05_DNSAndUpdate() throws {
        let app = sieve.app
        app.launchArguments += ["--test-manual-filter-update"]
        app.launch()
        waitFor(app.navigationBars["Sieve"])
        sieve.tab("Filters")

        let check = app.descendants(matching: .any)["filter-list-check-adguard-dns"]
        func updateFilters() {
            sieve.tab("Protection")
            waitFor(app.navigationBars["Sieve"]).buttons["Update filters"].tap()
            sieve.tab("Filters")
        }

        // An independent run on a fresh simulator needs a manual check to establish a baseline.
        if sieve.lastSuccessfulCheck(for: check) == nil {
            updateFilters()
            waitUntil(timeout: 300, "The first manual check should establish a download timestamp") {
                sieve.lastSuccessfulCheck(for: check) != nil
            }
            sieve.waitForUpdateToFinish(self)
        }
        let previousCheck = try XCTUnwrap(sieve.lastSuccessfulCheck(for: check))
        updateFilters()
        waitUntil(timeout: 300, "Manual update should advance the AdGuard DNS filter check timestamp") {
            guard let latestCheck = sieve.lastSuccessfulCheck(for: check) else { return false }
            return latestCheck > previousCheck
        }
        sieve.waitForUpdateToFinish(self)
        pause(1.5)
        sieve.tab("Protection")
        waitFor(app.navigationBars["Sieve"])

        let dns = app.switches.matching(NSPredicate(format: "label BEGINSWITH 'DNS protection'")).firstMatch
        waitFor(dns)
        // On a device the configuration may already be installed and on from an earlier run.
        if dns.value as? String == "1" {
            sieve.flip(dns)
            waitUntil(timeout: 10, "DNS protection should turn off first") { dns.value as? String == "0" }
        }
        XCTAssertEqual(dns.value as? String, "0")
        sieve.flip(dns)

        // iOS asks before adding a VPN configuration.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons["Allow"]
        if allow.waitForExistence(timeout: 8) {
            pause(1.5)
            allow.tap()
        }
        let dnsError = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'DNS protection:'")).firstMatch

        #if targetEnvironment(simulator)
        // The Simulator has no nehelper, so NetworkExtension cannot save a VPN configuration.
        // Check that Sieve fails cleanly: the switch turns back off and the error is shown.
        waitFor(dnsError, timeout: 5, "Expected a DNS protection error message")
        XCTAssertEqual(dns.value as? String, "0", "DNS switch should revert when the tunnel cannot be installed")
        XCTAssertLessThan(dnsError.frame.midY, dns.frame.midY, "DNS error should appear above the switch")
        attachScreenshot("DNS protection error in Simulator")
        pause(3)
        #else
        // On a device with a passcode, iOS asks for it before saving the VPN configuration
        // (only the first time). Give whoever runs the flow time to enter it.
        // Sieve's switch turns on before the configuration is saved, so wait for the tunnel's own
        // status. It reads "Active" only after the passcode sheet is done; touching Sieve while
        // that sheet is up dismisses it and iOS reports the permission as denied.
        waitUntil(timeout: 90, "DNS protection should start, or show why it couldn't") {
            dnsError.exists || dns.label.hasSuffix("Active")
        }
        XCTAssertFalse(dnsError.exists, "DNS protection should start successfully: \(dnsError.label)")
        XCTAssertEqual(dns.value as? String, "1", "DNS switch should stay on")
        // Upstream picker and statistics appear while DNS is on.
        let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Upstream resolver'")).firstMatch
        waitFor(picker).tap(); pause()
        app.buttons["Quad9 (9.9.9.9)"].firstMatch.tap(); pause()
        XCTAssertTrue(picker.label.contains("Quad9"), "Picker should show Quad9, shows \(picker.label)")
        app.buttons["Reset statistics"].tap(); pause()
        sieve.flip(dns); pause(2)
        XCTAssertEqual(dns.value as? String, "0")
        #endif
        pause(1.5)
    }

    // MARK: 6. DNS permission retry

    #if targetEnvironment(simulator)
    func test06_DNSPermissionRetry() {
        let app = sieve.app
        app.launchArguments += ["--simulate-dns-permission-retry"]
        app.launch()
        waitFor(app.navigationBars["Sieve"])
        pause()

        let dns = app.switches.matching(NSPredicate(format: "label BEGINSWITH 'DNS protection'")).firstMatch
        let error = app.staticTexts["DNS protection: VPN permission was not granted."]
        waitFor(dns)
        XCTAssertEqual(dns.value as? String, "0")

        sieve.flip(dns)
        waitFor(error)
        XCTAssertEqual(dns.value as? String, "0")
        XCTAssertLessThan(error.frame.midY, dns.frame.midY, "DNS error should appear above the switch")
        pause(3)

        sieve.flip(dns)
        waitUntil(timeout: 10, "A successful retry should turn DNS on and dismiss the error") {
            dns.value as? String == "1" && !error.exists
        }
        waitFor(app.staticTexts["Active"])
        pause(3)

        sieve.flip(dns)
        waitUntil(timeout: 10, "DNS protection should turn off after verification") {
            dns.value as? String == "0"
        }
    }
    #endif
}
