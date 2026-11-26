import XCTest

extension XCTestCase {
    /// Slows flows down so screen recordings are watchable.
    func pause(_ seconds: Double = 1.2) {
        Thread.sleep(forTimeInterval: seconds)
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
        app.staticTexts.matching(NSPredicate(format: "label IN {'Downloading filter lists…', 'Building DNS blocklist…'}"))
    }

    /// Waits until the bottom status capsule is gone.
    func waitForUpdateToFinish(_ test: XCTestCase, timeout: TimeInterval = 300, file: StaticString = #filePath, line: UInt = #line) {
        Thread.sleep(forTimeInterval: 1)
        test.waitUntil(timeout: timeout, "Filter update did not finish", file: file, line: line) { busy.count == 0 }
    }

    var buildError: XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'DNS blocklist build failed:'")).firstMatch
    }

    var domainCount: Int {
        let row = app.staticTexts["dns-domain-count"]
        return Int(row.label.filter(\.isNumber)) ?? 0
    }

    func listSwitch(_ name: String) -> XCUIElement {
        app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
    }

    func lastSuccessfulCheck(for list: XCUIElement) -> Date? {
        let label = list.label
        guard let range = label.range(of: #"Updated [0-9-]+T[0-9:.]+Z"#, options: .regularExpression) else {
            return nil
        }
        let timestamp = String(label[range].dropFirst("Updated ".count))
        return try? Date(timestamp, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    /// Taps the switch part of a SwiftUI Toggle row (tapping the label area does not toggle it).
    func flip(_ toggle: XCUIElement) {
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    }
}
