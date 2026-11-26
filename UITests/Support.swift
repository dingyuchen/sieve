import XCTest

/// Local ad-blocking test page served from the host Mac (see UITests/README.md).
let testSite = ProcessInfo.processInfo.environment["SIEVE_TEST_SITE"] ?? "http://localhost:8765"
var testPageURL: String { testSite + "/" }

/// Expected test-page results when every Sieve layer works.
let allBlocked = ["list": "BLOCKED", "user": "BLOCKED", "css": "HIDDEN", "proc": "REMOVED", "js": "NEUTRALISED"]
/// Expected results with no user rules (only downloaded filter lists).
let listsOnly = ["list": "BLOCKED", "user": "LOADED", "css": "SHOWN", "proc": "SHOWN", "js": "ACTIVE"]
/// Expected results when Sieve is off for the site.
let nothingBlocked = ["list": "LOADED", "user": "LOADED", "css": "SHOWN", "proc": "SHOWN", "js": "ACTIVE"]

let userRules = """
! Sieve UI test rules
/sieve-ad-pixel.gif
localhost##.sieve-test-banner
localhost##p:has-text(Sponsored)
localhost##+js(set-constant, sieveAdsEnabled, false)
"""

extension XCTestCase {
    /// Slows flows down so screen recordings are watchable.
    func pause(_ seconds: Double = 1.2) {
        Thread.sleep(forTimeInterval: seconds)
    }

    func dump(_ app: XCUIApplication, _ title: String) {
        var out = "=== \(title) ===\n"
        guard let snap = try? app.snapshot() else { print(out + "(no snapshot)"); return }
        func walk(_ e: XCUIElementSnapshot) {
            if !(e.label.isEmpty && e.identifier.isEmpty) && e.elementType != .other {
                out += "\(e.elementType.rawValue) id=\(e.identifier) label=\(e.label.prefix(70)) value=\(String(describing: e.value ?? "")) frame=\(e.frame)\n"
            }
            e.children.forEach(walk)
        }
        walk(snap)
        print(out)
    }

    @discardableResult
    func waitFor(_ element: XCUIElement, timeout: TimeInterval = 10, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCTAssertTrue(element.waitForExistence(timeout: timeout), message.isEmpty ? "Missing \(element)" : message, file: file, line: line)
        return element
    }

    @discardableResult
    func waitUntil(timeout: TimeInterval, _ message: @autoclosure () -> String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTFail("Timed out: \(message())", file: file, line: line)
        return false
    }

    func attachScreenshot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}

// MARK: Sieve app

struct SieveDriver {
    let app = XCUIApplication()

    func tab(_ name: String) {
        app.tabBars.buttons[name].tap()
    }

    var busy: XCUIElementQuery {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Downloading' OR label BEGINSWITH 'Converting' OR label BEGINSWITH 'Updating Safari'"))
    }

    /// Waits until the bottom status capsule (Downloading… / Converting… / Updating Safari…) is gone.
    func waitForUpdateToFinish(_ test: XCTestCase, timeout: TimeInterval = 300, file: StaticString = #filePath, line: UInt = #line) {
        Thread.sleep(forTimeInterval: 1)
        test.waitUntil(timeout: timeout, "Filter update did not finish", file: file, line: line) { busy.count == 0 }
    }

    var errorBanner: XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Safari could not load' OR label BEGINSWITH 'Conversion failed' OR label BEGINSWITH 'DNS protection:'")).firstMatch
    }

    /// Value shown in a Protection → Rules row, e.g. "45,539".
    func ruleCount(_ name: String) -> Int? {
        let row = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", name + ", ")).firstMatch
        guard row.exists else { return nil }
        return Int(row.label.dropFirst(name.count + 2).replacingOccurrences(of: ",", with: ""))
    }

    /// Taps the switch part of a SwiftUI Toggle row (tapping the label area does not toggle it).
    func flip(_ toggle: XCUIElement) {
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    }
}

// MARK: Safari

struct SafariDriver {
    let app = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")

    func open(_ url: String) {
        XCUIDevice.shared.system.open(URL(string: url)!)
        _ = app.wait(for: .runningForeground, timeout: 10)
        Thread.sleep(forTimeInterval: 1)
    }

    func reload() {
        dismissMenu()
        app.buttons["ReloadButton"].firstMatch.tap()
    }

    /// The test page's machine-readable summary, e.g. ["list": "BLOCKED", "css": "SHOWN", ...].
    var summary: [String: String] {
        let line = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'summary '")).firstMatch
        guard line.exists else { return [:] }
        var out: [String: String] = [:]
        for pair in line.label.split(separator: " ").dropFirst() {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { out[String(kv[0])] = String(kv[1]) }
        }
        return out
    }

    func matches(_ expected: [String: String]) -> Bool {
        let s = summary
        return expected.allSatisfy { s[$0.key] == $0.value }
    }

    /// Reloads the page until it shows `expected` (rule changes reach Safari asynchronously).
    @discardableResult
    func expectPage(_ expected: [String: String], timeout: TimeInterval = 30, reloadEvery: TimeInterval = 6,
                    _ test: XCTestCase, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        var lastReload = Date()
        Thread.sleep(forTimeInterval: 2.5)  // let the page's checks settle
        while Date() < end {
            if matches(expected) { return true }
            if Date().timeIntervalSince(lastReload) > reloadEvery {
                reload()
                lastReload = Date()
                Thread.sleep(forTimeInterval: 2.5)
            } else {
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        XCTFail("\(message) Expected \(expected), page shows \(summary)", file: file, line: line)
        return false
    }

    /// A page-menu entry. iOS 26 lists them as cells, iOS 27 as buttons.
    func menuItem(_ key: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "(identifier == %@ OR label == %@) AND (elementType == %d OR elementType == %d)",
            key, key, XCUIElement.ElementType.button.rawValue, XCUIElement.ElementType.cell.rawValue)).firstMatch
    }

    /// Closes the page menu if it is still showing.
    func dismissMenu() {
        if menuItem("ManageExtensions").exists {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
            Thread.sleep(forTimeInterval: 0.6)
        }
    }

    /// Dismisses Safari's first-run tips and prompts so they don't cover the page or menu.
    func dismissTips() {
        // "Close" is also the label of the toolbar's Stop button while a page loads.
        let tips = app.buttons.matching(NSPredicate(format: "(label == 'Close' OR label == 'Not Now') AND identifier != 'StopButton'"))
        for _ in 0..<2 {
            let b = tips.firstMatch
            if b.exists && b.isHittable { b.tap(); Thread.sleep(forTimeInterval: 0.6) } else { break }
        }
    }

    func openPageMenu() {
        let button = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'MoreMenuButton' OR identifier == 'PageFormatMenuButton'")).firstMatch
        for _ in 0..<3 {
            dismissTips()
            if !menuItem("ManageExtensions").exists { button.tap() }
            _ = menuItem("ManageExtensions").waitForExistence(timeout: 5)
            Thread.sleep(forTimeInterval: 0.5)
            // iOS 26 shows a consent card inside the menu; dismissing it can close the menu.
            dismissTips()
            Thread.sleep(forTimeInterval: 0.5)
            if menuItem("ManageExtensions").exists { return }
        }
    }

    static let extensionNames = ["Sieve — Sieve Ads", "Sieve — Sieve Privacy", "Sieve — Sieve Social",
                                 "Sieve — Sieve Annoyances", "Sieve — Sieve Custom", "Sieve Advanced"]

    /// Page menu → Manage Extensions → switch on all five blockers and Sieve Advanced.
    func enableAllExtensions(_ test: XCTestCase) {
        openPageMenu()
        Thread.sleep(forTimeInterval: 0.8)
        menuItem("ManageExtensions").tap()
        for name in Self.extensionNames {
            let toggle = test.waitFor(app.switches[name])
            if (toggle.value as? String) != "1" { toggle.tap() }
            Thread.sleep(forTimeInterval: 0.7)
            XCTAssertEqual(toggle.value as? String, "1", "\(name) did not switch on")
        }
        Thread.sleep(forTimeInterval: 0.8)
        app.buttons["Done"].tap()
        Thread.sleep(forTimeInterval: 0.8)
        dismissMenu()
    }

    /// Opens the Sieve Advanced popup, granting "Always Allow on Every Website" if Safari asks.
    func openSievePopup(_ test: XCTestCase) {
        openPageMenu()
        Thread.sleep(forTimeInterval: 0.8)
        menuItem("Sieve Advanced").tap()
        let always = app.buttons["Always Allow…"]
        if always.waitForExistence(timeout: 3) {
            Thread.sleep(forTimeInterval: 1)
            always.tap()
            Thread.sleep(forTimeInterval: 1)
            test.waitFor(app.buttons["Always Allow on Every Website"]).tap()
            Thread.sleep(forTimeInterval: 1)
        }
    }

    var popupButton: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == 'Turn off on this site' OR label == 'Turn protection back on'")).firstMatch
    }

    /// A failed toggle already has a terminal result. Report it as soon as Safari shows it.
    func waitForPopupConfirmation(_ expected: String, file: StaticString = #filePath,
                                  line: UInt = #line) -> Bool {
        let result = app.staticTexts.matching(NSPredicate(
            format: "label BEGINSWITH %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@",
            expected, "Saved, but Safari hasn't applied it yet.", "Could not update:"
        )).firstMatch
        guard result.waitForExistence(timeout: 300) else {
            XCTFail("Popup did not confirm: \(expected)", file: file, line: line)
            return false
        }
        let reported = result.label
        XCTAssertEqual(reported, expected, "Popup did not finish applying the change", file: file, line: line)
        return reported == expected
    }

    func closePopup() {
        let done = app.buttons["Done"]
        if done.exists { done.tap() }
        Thread.sleep(forTimeInterval: 0.6)
    }
}
