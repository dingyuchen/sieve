import XCTest

/// End-to-end flows, written to be screen-recorded (scripts/record-flows.sh).
///
/// They share one simulator and run in order: test01 expects a fresh install, later
/// tests build on the state it leaves (extensions enabled, filters converted).
/// Every flow checks real blocking in Safari against the local test page.
final class SieveFlowTests: XCTestCase {
    let sieve = SieveDriver()
    let safari = SafariDriver()

    override func setUp() {
        continueAfterFailure = true
    }

    // MARK: 1. Onboarding

    func test01_Onboarding() {
        let app = sieve.app
        app.launch()

        // First launch: lists download from their publishers and convert on device.
        waitFor(app.navigationBars["Sieve"])
        waitFor(sieve.busy.firstMatch, timeout: 20, "Initial update did not start")
        pause()
        sieve.waitForUpdateToFinish(self)
        pause(1.5)
        XCTAssertTrue(app.staticTexts["0 of 5 enabled"].exists, "Blockers should start disabled")

        // The Safari section links to Safari's extension settings.
        let limitNote = app.staticTexts.matching(identifier: "safari-settings-limit-note").firstMatch
        XCTAssertFalse(limitNote.exists, "Fresh onboarding should start with a full request budget")
        let openedSettings = openAndReturnFromSafariExtensionSettings(recording: true)
        XCTAssertFalse(limitNote.exists, "One tap should leave a request available")
        if openedSettings {
            waitFor(app.staticTexts["safari-settings-retry-hint"])
        }
        openAndReturnFromSafariExtensionSettings()
        if #available(iOS 26.2, *) {
            waitFor(limitNote, timeout: 5, "Two taps should use the shared request budget")
        }
        pause()
        app.swipeUp(); pause(0.8); app.swipeUp(); pause(2)
        XCTAssertGreaterThan(sieve.ruleCount("Ads") ?? 0, 1000, "Ads shard should have rules")
        XCTAssertGreaterThan(sieve.ruleCount("Privacy") ?? 0, 1000, "Privacy shard should have rules")
        XCTAssertGreaterThan(sieve.ruleCount("DNS domains") ?? 0, 1000, "DNS list should have domains")
        let firstRunError = sieve.errorBanner.exists ? sieve.errorBanner.label : nil
        attachScreenshot("Protection after first update")
        app.swipeDown(); app.swipeDown(); pause()

        // Before setup the test page is unprotected.
        safari.open(testPageURL)
        safari.expectPage(nothingBlocked, self, "Before enabling extensions:")
        pause(1.5)

        // Turn everything on from Safari's page menu → Manage Extensions.
        safari.enableAllExtensions(self)
        app.activate()
        waitUntil(timeout: 10, "The advanced settings button should remain before granting website access") {
            app.buttons["advanced-safari-extension-settings"].exists && safariExtensionSettingsButtons.count == 1
        }
        attachScreenshot("Advanced settings button before granting access")
        pause()
        safari.app.activate()
        pause()
        safari.openSievePopup(self)  // grants Sieve Advanced access to every website
        waitFor(safari.popupButton)
        pause(1.5)
        safari.closePopup()
        safari.reload()

        // Expected: filter-list blocking works as soon as the blockers are on.
        let protectedRightAway = safari.expectPage(listsOnly, timeout: 20, self,
            "Right after enabling the blockers (first-run error was: \(firstRunError ?? "none")):")
        attachScreenshot("Test page right after enabling blockers")
        pause(1.5)

        // Back in Sieve: every blocker reports enabled.
        app.activate()
        waitUntil(timeout: 10, "Protection should show 5 of 5 enabled") { app.staticTexts["5 of 5 enabled"].exists }
        waitUntil(timeout: 10, "Both settings buttons should hide after setup") {
            safariExtensionSettingsButtons.count == 0
        }
        attachScreenshot("Advanced settings button hidden after granting access")
        pause(2.5)

        if !protectedRightAway {
            // Diagnostic only: the test has already failed above (protection must work as soon
            // as the blockers are on). Record whether a user could recover by tapping Update
            // filters, once the app's own retry on activation has finished.
            sieve.waitForUpdateToFinish(self)
            let update = app.navigationBars["Sieve"].buttons["Update filters"]
            waitUntil(timeout: 30, "Update filters should become available") { update.isEnabled }
            update.tap()
            sieve.waitForUpdateToFinish(self)
            pause(1.5)
            app.swipeUp(); pause(0.8); app.swipeUp(); pause(1.5)
            XCTAssertFalse(sieve.errorBanner.exists, "Update with blockers enabled still failed: \(sieve.errorBanner.label)")
            app.swipeDown(); app.swipeDown()
            safari.open(testPageURL)
            safari.expectPage(listsOnly, self, "After a manual update:")
            pause(2)
        }
        XCTAssertNil(firstRunError, "First launch showed an error before the user could enable the blockers")
    }

    // MARK: 2. Filters

    func test02_Filters() {
        let app = sieve.app
        app.launch()
        sieve.tab("Filters")
        waitFor(app.navigationBars["Filters"])
        pause(1.5)

        // Turn on EasyList (off by default).
        let easyList = app.switches.matching(NSPredicate(format: "label BEGINSWITH 'EasyList,'")).firstMatch
        waitFor(easyList)
        XCTAssertEqual(easyList.value as? String, "0")
        sieve.flip(easyList)
        XCTAssertEqual(easyList.value as? String, "1", "EasyList did not switch on")
        waitFor(sieve.busy.firstMatch, timeout: 10, "Toggling a list did not start an update")
        sieve.waitForUpdateToFinish(self)
        pause()
        let easyListRow = app.switches.matching(NSPredicate(format: "label BEGINSWITH 'EasyList,'")).firstMatch
        XCTAssertTrue(easyListRow.label.contains("Updated"), "EasyList should show when it was downloaded, shows: \(easyListRow.label)")
        pause(1.5)

        // Add a custom list. Invalid URLs keep Add disabled.
        app.navigationBars["Filters"].buttons["Add list"].tap()
        let sheet = app.navigationBars["Add Filter List"]
        waitFor(sheet)
        let add = sheet.buttons["Add"]
        XCTAssertFalse(add.isEnabled, "Add should start disabled")
        let name = app.textFields["Name"]
        name.tap(); name.typeText("Sieve test list"); pause(0.6)
        let url = app.textFields["https://example.com/filters.txt"]
        url.tap(); url.typeText("not a url"); pause(1)
        XCTAssertFalse(add.isEnabled, "Add should stay disabled for an invalid URL")
        url.doubleTap()
        if let value = url.value as? String {
            url.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count + 2))
        }
        url.typeText(testSite + "/custom-list.txt"); pause(1)
        XCTAssertTrue(add.isEnabled, "Add should enable for a valid URL")
        // Keep the custom-list edit on a separate blocker so applying it doesn't
        // recompile the large Ads shard with EasyList enabled.
        app.buttons["Safari · Annoyances"].firstMatch.tap(); pause(0.8)
        add.tap()
        pause()
        let custom = app.switches.matching(NSPredicate(format: "label BEGINSWITH 'Sieve test list'")).firstMatch
        for _ in 0..<4 where !custom.isHittable { app.swipeUp() }
        waitFor(custom, timeout: 5, "Custom list did not appear under Annoyances")
        pause(2)
        sieve.waitForUpdateToFinish(self)
        pause()
        XCTAssertTrue(custom.label.contains("Updated"), "Custom list should download, shows: \(custom.label)")
        XCTAssertFalse(sieve.errorBanner.exists)
        pause()

        // The custom list hides its banner in Safari.
        safari.open(testPageURL)
        safari.expectPage(["clist": "HIDDEN", "list": "BLOCKED"], timeout: 40, self, "Custom list rule:")
        pause(2)

        // Swipe to delete the custom list.
        app.activate()
        waitFor(custom)
        custom.swipeLeft(); pause(0.8)
        waitFor(app.buttons["Delete"]).tap()
        pause()
        XCTAssertFalse(custom.exists, "Custom list should be deleted")
        // Built-in lists cannot be deleted.
        for _ in 0..<4 where !easyListRow.isHittable { app.swipeDown() }
        easyListRow.swipeLeft(); pause(0.8)
        XCTAssertFalse(app.buttons["Delete"].exists, "Built-in lists should not offer Delete")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        // Turn EasyList back off.
        sieve.flip(easyListRow); pause(0.8)
        pause(2)
        sieve.waitForUpdateToFinish(self)
        pause()

        safari.open(testPageURL)
        safari.expectPage(["clist": "SHOWN", "list": "BLOCKED"], timeout: 40, self, "After deleting the custom list:")
        pause(2)
    }

    // MARK: 3. My Rules

    func test03_MyRules() {
        let app = sieve.app
        app.launch()
        let customBefore = { () -> Int in
            app.swipeUp(); app.swipeUp()
            defer { app.swipeDown(); app.swipeDown() }
            return sieve.ruleCount("Custom Rules") ?? -1
        }()

        sieve.tab("My Rules")
        waitFor(app.navigationBars["My Rules"])
        pause(1.5)
        let editor = app.textViews.firstMatch
        let save = app.navigationBars["My Rules"].buttons["Save"]
        XCTAssertFalse(save.isEnabled, "Save should be disabled with no edits")
        editor.tap()
        editor.typeText(userRules)
        pause()
        XCTAssertTrue(save.isEnabled)
        save.tap()
        waitFor(sieve.busy.firstMatch, timeout: 10, "Saving did not start a conversion")
        sieve.waitForUpdateToFinish(self)
        pause()

        sieve.tab("Protection")
        app.swipeUp(); pause(0.8); app.swipeUp(); pause(1.5)
        let customAfter = sieve.ruleCount("Custom Rules") ?? -1
        XCTAssertGreaterThan(customAfter, max(customBefore, 0), "Custom Rules count should grow (was \(customBefore))")
        XCTAssertFalse(sieve.errorBanner.exists)
        pause(1.5)
        app.swipeDown(); app.swipeDown()

        // Every layer now applies on the test page: network, Safari CSS, procedural, scriptlet.
        safari.open(testPageURL)
        safari.expectPage(allBlocked, timeout: 90, self, "With My Rules:")
        attachScreenshot("Test page with My Rules")
        pause(2.5)
    }

    // MARK: 4. Allowlist (in the app)

    func test04_Allowlist() {
        let app = sieve.app
        app.launch()
        sieve.tab("Allowlist")
        waitFor(app.navigationBars["Allowlist"])
        pause()
        let field = app.textFields["example.com"]
        let add = app.buttons["Add"]
        field.tap()
        field.typeText("not a domain!")
        pause()
        XCTAssertFalse(add.isEnabled, "Invalid domains should not be addable")
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 13))
        field.typeText("www.LocalHost")
        pause()
        XCTAssertTrue(add.isEnabled)
        add.tap()
        // www. is stripped and the domain lowercased.
        waitFor(app.staticTexts["localhost"], timeout: 5, "localhost should be listed")
        XCTAssertTrue(app.staticTexts["Allowed sites"].exists)
        var t0 = Date()
        sieve.waitForUpdateToFinish(self, timeout: 300)
        print("TIMING allowlist add → Safari reload finished in \(Int(Date().timeIntervalSince(t0)))s")
        pause(1.5)

        safari.open(testPageURL)
        safari.expectPage(nothingBlocked, timeout: 90, self, "With localhost allowlisted:")
        attachScreenshot("Test page allowlisted")
        pause(2)

        // Remove it again: protection comes back.
        app.activate()
        let row = app.staticTexts["localhost"]
        waitFor(row).swipeLeft(); pause(0.8)
        waitFor(app.buttons["Delete"]).tap()
        pause()
        XCTAssertFalse(app.staticTexts["localhost"].exists)
        t0 = Date()
        sieve.waitForUpdateToFinish(self, timeout: 300)
        print("TIMING allowlist remove → Safari reload finished in \(Int(Date().timeIntervalSince(t0)))s")
        pause()

        safari.open(testPageURL)
        safari.expectPage(allBlocked, timeout: 90, self, "After removing localhost from the allowlist:")
        pause(2)
    }

    // MARK: 5. Per-site toggle from Safari's toolbar popup

    func test05_SafariPopupToggle() {
        let app = sieve.app
        safari.open(testPageURL)
        safari.expectPage(allBlocked, timeout: 60, self, "Before toggling:")
        pause()

        safari.openSievePopup(self)
        waitFor(safari.app.staticTexts["Protection is on"])
        waitFor(safari.app.staticTexts["localhost"])
        pause(1.5)
        safari.app.buttons["Turn off on this site"].tap()
        var t0 = Date()
        guard safari.waitForPopupConfirmation("Protection is off for this site") else { return }
        print("TIMING popup turn off → confirmed in \(Int(Date().timeIntervalSince(t0)))s")
        pause(1.5)
        safari.closePopup()
        // No manual reloads: the popup reloads the page itself, and that is under test.
        safari.expectPage(nothingBlocked, timeout: 30, reloadEvery: .infinity, self, "After turning Sieve off for the site (popup's own reload):")
        pause(2)

        // The app sees the change (Darwin notification from the extension).
        app.launch()
        sieve.tab("Allowlist")
        waitFor(app.staticTexts["localhost"], timeout: 10, "Allowlist in the app should show localhost")
        pause(2)

        safari.open(testPageURL)
        safari.openSievePopup(self)
        waitFor(safari.app.staticTexts["Protection is off for this site"])
        pause(1.5)
        safari.app.buttons["Turn protection back on"].tap()
        t0 = Date()
        guard safari.waitForPopupConfirmation("Protection is on") else { return }
        print("TIMING popup turn on → confirmed in \(Int(Date().timeIntervalSince(t0)))s")
        pause(1.5)
        safari.closePopup()
        safari.expectPage(allBlocked, timeout: 30, reloadEvery: .infinity, self, "After turning Sieve back on (popup's own reload):")
        pause(2)

        app.activate()
        sieve.tab("Allowlist")
        pause()
        XCTAssertFalse(app.staticTexts["localhost"].exists, "localhost should be gone from the app's allowlist")
        pause(1.5)
    }

    // MARK: 6. DNS protection and manual update

    func test06_DNSAndUpdate() {
        let app = sieve.app
        app.launch()
        waitFor(app.navigationBars["Sieve"])
        pause()

        // Manual update from the toolbar re-downloads every list. With nothing new to convert
        // or reload it can finish in about a second, before the status capsule is seen, so
        // check that the lists were just checked instead.
        app.navigationBars["Sieve"].buttons["Update filters"].tap()
        sieve.waitForUpdateToFinish(self)
        sieve.tab("Filters")
        let base = app.switches.matching(NSPredicate(format: "label BEGINSWITH 'AdGuard Base,'")).firstMatch
        waitFor(base)
        XCTAssertTrue(base.label.contains("Updated now") || base.label.contains("second"),
                      "Update filters did not check the lists, AdGuard Base shows: \(base.label)")
        pause(1.5)
        sieve.tab("Protection")
        waitFor(app.navigationBars["Sieve"])

        let dns = app.switches.matching(NSPredicate(format: "label BEGINSWITH 'DNS protection'")).firstMatch
        app.swipeUp(); pause()
        waitFor(dns)
        XCTAssertEqual(dns.value as? String, "0")
        sieve.flip(dns)

        // iOS asks before adding a VPN configuration.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons["Allow"]
        if allow.waitForExistence(timeout: 8) {
            pause(1.5)
            allow.tap()
        }
        pause(4)
        let status = app.staticTexts.matching(NSPredicate(format: "label IN {'Active', 'Connecting…', 'Off', 'Not installed', 'Stopping…', 'Reconnecting…'}")).firstMatch
        print("DNS STATUS: \(status.exists ? status.label : "?") switch=\(dns.value ?? "")")

        #if targetEnvironment(simulator)
        // The Simulator has no nehelper, so NetworkExtension cannot save a VPN configuration.
        // Check that Sieve fails cleanly: the switch turns back off and the error is shown.
        XCTAssertEqual(dns.value as? String, "0", "DNS switch should revert when the tunnel cannot be installed")
        let dnsError = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'DNS protection:'")).firstMatch
        waitFor(dnsError, timeout: 5, "Expected a DNS protection error message")
        print("DNS ERROR SHOWN: \(dnsError.label)")
        XCTAssertLessThan(dnsError.frame.midY, dns.frame.midY, "DNS error should appear above the switch")
        attachScreenshot("DNS protection error in Simulator")
        pause(3)
        #else
        XCTAssertFalse(sieve.errorBanner.exists, "DNS protection failed: \(sieve.errorBanner.label)")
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

    // MARK: 7. DNS permission retry

    #if targetEnvironment(simulator)
    func test07_DNSPermissionRetry() {
        let app = sieve.app
        app.launchArguments += ["--simulate-dns-permission-retry"]
        app.launch()
        waitFor(app.navigationBars["Sieve"])
        pause()

        let dns = app.switches.matching(NSPredicate(format: "label BEGINSWITH 'DNS protection'")).firstMatch
        let error = app.staticTexts["DNS protection: VPN permission was not granted."]
        app.swipeUp(); pause()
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

    private var safariExtensionSettingsButtons: XCUIElementQuery {
        sieve.app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", "Open Safari Extension Settings"))
    }

    @discardableResult
    private func openAndReturnFromSafariExtensionSettings(recording: Bool = false) -> Bool {
        let app = sieve.app
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        let instructions = app.alerts["Safari Extension Settings"]
        let extensionPage = settings.navigationBars.matching(
            NSPredicate(format: "identifier == %@ OR identifier BEGINSWITH %@", "Extensions", "Sieve ")
        ).firstMatch

        let button = waitFor(safariExtensionSettingsButtons.firstMatch)
        guard waitUntil(timeout: 5, "The settings button should be ready for another tap", { button.isEnabled }) else {
            return false
        }
        button.tap()
        guard waitUntil(timeout: 10, "Expected Safari Extensions or manual instructions", {
            if settings.state == .runningForeground { return extensionPage.exists }
            return instructions.exists
        }) else { return false }

        if recording { attachScreenshot("Safari extension settings from Sieve") }
        let openedSettings = settings.state == .runningForeground
        if openedSettings {
            // Return the way a person would: the system's "Return to Sieve" breadcrumb, which
            // SpringBoard draws in the status bar (seen as "breadcrumb" on the iOS 27 Simulator).
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            let breadcrumb = springboard.buttons["breadcrumb"]
            let legacyBreadcrumb = settings.statusBars.buttons["Sieve"]
            if breadcrumb.waitForExistence(timeout: 3), breadcrumb.isHittable {
                breadcrumb.tap()
            } else if legacyBreadcrumb.exists, legacyBreadcrumb.isHittable {
                legacyBreadcrumb.tap()
            } else {
                XCTFail("Settings should offer the Return to Sieve breadcrumb")
                app.activate()
            }
        } else {
            instructions.buttons["OK"].tap()
        }
        waitFor(app.navigationBars["Sieve"])
        return openedSettings
    }
}
